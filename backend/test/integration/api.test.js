const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { once } = require('node:events');
const { randomBytes } = require('node:crypto');

if (!process.env.FIRESTORE_EMULATOR_HOST || !process.env.FIREBASE_AUTH_EMULATOR_HOST) {
    throw new Error('Both Firebase emulators are required; production is forbidden.');
}
process.env.NODE_ENV = 'test';
process.env.IOT_SHARED_SECRET = '11'.repeat(32);
// Nunca enviar correos reales desde las pruebas: con la configuracion vacia el
// servicio falla rapido y la API responde con activation_pending.
for (const name of ['SMTP_HOST', 'SMTP_USER', 'SMTP_PASS', 'SMTP_FROM']) process.env[name] = '';
// La suite completa hace muchas peticiones desde la misma IP; se eleva el
// limite para que el resultado no dependa del rate limit.
process.env.RATE_LIMIT_MAX = '100000';
const { auth, db, FieldValue } = require('../../src/config/firebaseAdmin');
const { Timestamp } = require('firebase-admin/firestore');
const { sign } = require('../../src/services/iotProtocol');
const { createUserService } = require('../../src/services/userService');
const app = require('../../src/app');
let server, base, adminToken, userToken, otherToken;
const requestId = () => randomBytes(16).toString('hex');
const profile = (correo, cedula) => ({
    nombre: 'Prueba', apellidos: 'Local', correo,
    cedula_identidad: cedula, telefono: 76543210,
    estado: 'activo', rol: 'usuario',
});

async function account(uid, rol = 'usuario') {
    const email = `${uid}@example.test`;
    await auth.createUser({ uid, email, password: 'Emulator-only-123!' });
    await db.doc(`Usuarios/${uid}`).set({ nombre: 'Prueba', apellidos: 'Local', correo: email, cedula_identidad: 1234567, telefono: 76543210, estado: 'activo', rol });
    const response = await fetch(`http://${process.env.FIREBASE_AUTH_EMULATOR_HOST}/identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=fake`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email, password: 'Emulator-only-123!', returnSecureToken: true }),
    });
    return (await response.json()).idToken;
}

async function call(path, token = userToken, method = 'GET', data) {
    // Existing IoT journeys now use explicit plot/inventory fixtures.
    if (path === '/api/ganadero/iot/comandos' && data?.command === 'INICIARCONTEO' && !data.predio_id) data = { ...data, predio_id: 'plot-test' };
    const response = await fetch(base + path, {
        method,
        headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
        ...(data === undefined ? {} : { body: JSON.stringify(data) }),
    });
    const result = { status: response.status, body: await response.json() };
    if (path === '/api/ganadero/configuracion' && method === 'PUT' && response.ok) {
        const { uid } = await auth.verifyIdToken(token);
        const finca = db.doc(`Usuarios/${uid}/Fincas/general`);
        const batch = db.batch();
        batch.set(finca, { nombre: data.nombre_finca });
        batch.set(finca.collection('Predios').doc('plot-test'), { nombre: 'Predio de prueba', municipio: 'Local', superficie_ha: 10, uso: 'rotacion', archivado: false });
        batch.set(finca.collection('Tropas').doc('herd-test'), { nombre: 'Tropa de prueba' });
        batch.set(finca.collection('Existencias').doc('plot-test_herd-test'), { predio_id: 'plot-test', tropa_id: 'herd-test', cantidad: data.cantidad_esperada });
        await batch.commit();
    }
    return result;
}


// Fixtures heredados: permiten probar retiros, migracion y conteos vacios sin
// usar el contrato nuevo de alta, que exige existencias positivas.
async function legacyEntity(token, name, data) {
    const { uid } = await auth.verifyIdToken(token);
    const id = requestId();
    const value = name === 'Predios' ? { uso: 'mixto', archivado: false, ...data } : data;
    await db.doc(`Usuarios/${uid}/Fincas/general/${name}/${id}`).set(value);
    return { id, ...value };
}

// Igual que response_frame() de la Jetson: completed solo existe en estados finales.
function signResponse(requestId, session, status, count, completedAt = null, stampOverride = null) {
    const stamp = stampOverride ?? Math.floor(Date.now() / 1000);
    const terminal = status === 'STOPPED' || status === 'RESULT';
    const completed = completedAt ?? (terminal ? stamp : '-');
    const payload = `R1|${requestId}|${session}|${status}|${count}|${stamp}|${completed}`;
    return { payload, frame: `${payload}|${sign(payload)}`, stamp };
}

async function issueCommand(token, command, extra = {}) {
    const id = requestId();
    const ticket = await call('/api/ganadero/iot/comandos', token, 'POST', { request_id: id, command, ...extra });
    assert.equal(ticket.status, 200, `ticket ${command}`);
    return ticket.body;
}

function verifyFrame(token, frame) {
    return call('/api/ganadero/iot/respuestas', token, 'POST', { frame });
}

// Guarda un conteo completo usando una fecha de inicio explicita, para poder
// crear varios con fechas distintas en la misma prueba.
async function saveCount(token, count, stamp) {
    const start = await issueCommand(token, 'INICIARCONTEO');
    await verifyFrame(token, signResponse(start.request_id, start.session_id, 'STARTED', '-', null, stamp).frame);
    const stop = await issueCommand(token, 'DETENERCONTEO', { session_id: start.session_id });
    const stopped = signResponse(stop.request_id, start.session_id, 'STOPPED', count, null, stamp + 1);
    await verifyFrame(token, stopped.frame);
    const saved = await call('/api/ganadero/conteos', token, 'POST', { session_id: start.session_id, proof: stopped.frame });
    assert.equal(saved.status, 201, 'guardo el conteo');
    return start.session_id;
}

before(async () => {
    await fetch(`http://${process.env.FIRESTORE_EMULATOR_HOST}/emulator/v1/projects/demo-bovisense/databases/(default)/documents`, { method: 'DELETE' });
    await fetch(`http://${process.env.FIREBASE_AUTH_EMULATOR_HOST}/emulator/v1/projects/demo-bovisense/accounts`, { method: 'DELETE' });
    adminToken = await account('admin-test', 'administrador');
    userToken = await account('user-test');
    otherToken = await account('other-test');
    server = app.listen(0, '127.0.0.1');
    await once(server, 'listening');
    base = `http://127.0.0.1:${server.address().port}`;
});

after(async () => {
    if (server) await new Promise(resolve => server.close(resolve));
    await db.terminate();
    const { deleteApp, getApp } = require('firebase-admin/app');
    await deleteApp(getApp());
});

test('automatic time bootstrap is authenticated, owner scoped and independent of counting', async () => {
    const path = '/api/ganadero/iot/sincronizacion';
    const id = requestId();
    assert.equal((await call(path, null, 'POST', { action: 'begin', request_id: id })).status, 401);
    assert.equal((await call(path, adminToken, 'POST', { action: 'begin', request_id: id })).status, 403);
    const begin = await call(path, userToken, 'POST', { action: 'begin', request_id: id });
    assert.equal(begin.status, 200);
    assert.equal((await call(path, otherToken, 'POST', { action: 'begin', request_id: id })).status, 403);
    const tag = begin.body.device_tag, nonce = requestId();
    const payload = `B1|${id}|${tag}|${nonce}`;
    const grant = await call(path, userToken, 'POST', { action: 'grant', frame: `${payload}|${sign(payload)}` });
    assert.equal(grant.status, 200);
    const stamp = Date.now();
    const ack = `K1|${id}|${tag}|${nonce}|OK|${stamp}`;
    const verified = await call(path, userToken, 'POST', { action: 'verify', frame: `${ack}|${sign(ack)}` });
    assert.equal(verified.status, 200);
    assert.equal(verified.body.synchronized, true);
    assert.equal((await db.doc(`IotSessions/${id}`).get()).exists, false);
    assert.equal((await db.doc(`IotCommands/${id}`).get()).exists, false);
});

test('las rutas de fotografias retiradas no permiten consultar, subir ni eliminar imagenes', async () => {
    for (const [method, path] of [
        ['GET', '/api/ganadero/predios/legacy/fotos'],
        ['POST', '/api/ganadero/predios/legacy/fotos'],
        ['DELETE', '/api/ganadero/predios/legacy/fotos/image'],
    ]) {
        const result = await call(path, userToken, method, method === 'POST' ? {} : undefined);
        assert.equal(result.status, 404);
        assert.equal(result.body.message, 'Ruta no encontrada.');
    }
});

test('health, authentication, roles and pagination', async () => {
    assert.equal((await call('/health', null)).status, 200);
    assert.equal((await call('/api/admin/usuarios', null)).status, 401);
    assert.equal((await call('/api/admin/usuarios', userToken)).status, 403);
    const first = await call('/api/admin/usuarios?limit=2', adminToken);
    assert.equal(first.body.usuarios.length, 2);
    const next = await call(`/api/admin/usuarios?limit=2&cursor=${first.body.next_cursor}`, adminToken);
    assert.equal(next.body.usuarios.length, 1);
    assert.equal((await call('/api/admin/usuarios?limit=2abc', adminToken)).status, 400);
});

test('ultimos conteos por predio exige autenticacion y mantiene el aislamiento', async () => {
    const refs = [
        db.doc('Usuarios/user-test/Conteos/batch-old'),
        db.doc('Usuarios/user-test/Conteos/batch-new'),
        db.doc('Usuarios/other-test/Conteos/batch-foreign'),
    ];
    try {
        await Promise.all(refs.map((ref, index) => ref.set({
            predio_id: 'batch-plot', cantidad_detectada: [5, 0, 99][index],
            fecha_hora_inicio: Timestamp.fromMillis(1000 + index),
        })));
        assert.equal((await call('/api/ganadero/conteos/ultimos-por-predio', null)).status, 401);
        const response = await call('/api/ganadero/conteos/ultimos-por-predio?uid=other-test');
        assert.equal(response.status, 200);
        const plot = response.body.conteos.filter(item => item.predio_id === 'batch-plot');
        assert.equal(plot.length, 1);
        assert.equal(plot[0].id, 'batch-new');
        assert.equal(plot[0].cantidad_detectada, 0);
        const other = await call('/api/ganadero/conteos/ultimos-por-predio', otherToken);
        assert.equal(other.body.conteos.find(item => item.predio_id === 'batch-plot').id, 'batch-foreign');
    } finally {
        await Promise.all(refs.map(ref => ref.delete()));
    }
});

test('signed counting is idempotent and isolated', async () => {
    await call('/api/ganadero/configuracion', userToken, 'PUT', { nombre_finca: 'Campo', cantidad_esperada: 30 });
    assert.equal((await call('/api/ganadero/conteos', userToken, 'POST', { cantidad_detectada: 27 })).status, 400);
    const id = requestId();
    const ticket = await call('/api/ganadero/iot/comandos', userToken, 'POST', { request_id: id, command: 'INICIARCONTEO' });
    assert.equal(ticket.status, 200);
    const now = Math.floor(Date.now() / 1000);
    const raw = `R1|${id}|${id}|RESULT|27|${now}|${now}`;
    const proof = `${raw}|${sign(raw)}`;
    assert.equal((await call('/api/ganadero/iot/respuestas', otherToken, 'POST', { frame: proof })).status, 403);
    const saved = await call('/api/ganadero/conteos', userToken, 'POST', { session_id: id, proof });
    assert.equal(saved.status, 201);
    assert.equal(saved.body.conteo.diferencia, -3);
    assert.equal((await call('/api/ganadero/conteos', userToken, 'POST', { session_id: id, proof })).status, 200);
    assert.equal((await db.collection('Usuarios/user-test/Conteos').get()).size, 1);
    assert.equal((await call(`/api/ganadero/conteos/${id}`, otherToken)).status, 404);
});

// Este recorrido reproduce, contra los emuladores, la mitad servidor del flujo
// completo documentado en AGENTS.md: estado, inicio, consulta, detencion,
// prueba final, guardado, historial y alerta. La Jetson real solo aporta las
// tramas R1 firmadas.
test('full count session issues, verifies and saves a signed result', async () => {
    const flowToken = await account('flow-test');
    const deviceId = process.env.IOT_DEVICE_ID || 'jetson-01';
    await call('/api/ganadero/configuracion', flowToken, 'PUT', { nombre_finca: 'Campo Norte', cantidad_esperada: 40 });

    // H: el equipo todavia no tiene sesion de conteo.
    const statusTicket = await issueCommand(flowToken, 'ESTADO');
    assert.equal(statusTicket.session_id, '-');
    const status = await verifyFrame(flowToken, signResponse(statusTicket.request_id, '-', 'IDLE', '-').frame);
    assert.equal(status.status, 200);
    assert.equal(status.body.status, 'IDLE');
    assert.equal(status.body.proof, null);

    // S: abre la sesion y reserva el dispositivo para ese usuario.
    const startTicket = await issueCommand(flowToken, 'INICIARCONTEO');
    const sessionId = startTicket.session_id;
    assert.equal(sessionId, startTicket.request_id);
    const started = await verifyFrame(flowToken, signResponse(startTicket.request_id, sessionId, 'STARTED', '-').frame);
    assert.equal(started.body.status, 'STARTED');
    assert.equal(started.body.proof, null);
    const lease = await db.doc(`IotDevices/${deviceId}`).get();
    assert.equal(lease.data().session_id, sessionId);
    assert.ok(lease.data().lease_until > Math.floor(Date.now() / 1000));

    // Una sesion ajena no puede consultar ni detener el equipo.
    const foreign = await call('/api/ganadero/iot/comandos', otherToken, 'POST', {
        request_id: requestId(), command: 'ESTADOCONTEO', session_id: sessionId,
    });
    assert.equal(foreign.status, 403);

    // Q: conteo parcial sin prueba final.
    const pollTicket = await issueCommand(flowToken, 'ESTADOCONTEO', { session_id: sessionId });
    const running = await verifyFrame(flowToken, signResponse(pollTicket.request_id, sessionId, 'RUNNING', 12).frame);
    assert.equal(running.body.status, 'RUNNING');
    assert.equal(running.body.count, '12');
    assert.equal(running.body.proof, null);

    // Un conteo parcial no puede guardarse como resultado final.
    const partialTicket = await issueCommand(flowToken, 'ESTADOCONTEO', { session_id: sessionId });
    const partial = signResponse(partialTicket.request_id, sessionId, 'RUNNING', 12);
    assert.equal((await call('/api/ganadero/conteos', flowToken, 'POST', {
        session_id: sessionId, proof: partial.frame,
    })).status, 400);

    // T: cierre de sesion con prueba final firmada.
    const stopTicket = await issueCommand(flowToken, 'DETENERCONTEO', { session_id: sessionId });
    const stopped = signResponse(stopTicket.request_id, sessionId, 'STOPPED', 27);
    const stoppedResult = await verifyFrame(flowToken, stopped.frame);
    assert.equal(stoppedResult.body.status, 'STOPPED');
    assert.equal(stoppedResult.body.count, '27');
    assert.equal(stoppedResult.body.proof, stopped.frame);
    assert.equal((await db.doc(`IotDevices/${deviceId}`).get()).data().lease_until, 0);

    // Guardado del resultado autenticado, historial y alerta por diferencia.
    const saved = await call('/api/ganadero/conteos', flowToken, 'POST', { session_id: sessionId, proof: stopped.frame });
    assert.equal(saved.status, 201);
    assert.equal(saved.body.conteo.cantidad_detectada, 27);
    assert.equal(saved.body.conteo.cantidad_esperada, 40);
    assert.equal(saved.body.conteo.diferencia, -13);
    assert.equal(saved.body.conteo.estado_conteo, 'finalizado');
    assert.equal((await call(`/api/ganadero/conteos/${sessionId}`, flowToken)).status, 200);
    assert.equal((await call('/api/ganadero/conteos', flowToken)).body.conteos.length, 1);

    const alerts = await call('/api/ganadero/alertas', flowToken);
    assert.equal(alerts.body.alertas.length, 1);
    assert.equal(alerts.body.alertas[0].tipo, 'faltante');
    assert.equal(alerts.body.alertas[0].nivel, 'alta');
    assert.equal((await call(`/api/ganadero/alertas/${sessionId}/leer`, flowToken, 'PUT')).status, 200);

    const dashboard = await call('/api/ganadero/dashboard', flowToken);
    assert.equal(dashboard.body.cantidad_conteos, 1);
    assert.equal(dashboard.body.alertas_pendientes, 0);
    assert.equal(dashboard.body.ultimo_conteo.diferencia, -13);
});

// Caso real reportado en campo: la Jetson se reinicia y pierde la sesion en
// memoria, pero el backend conserva el lease. Antes, el siguiente INICIARCONTEO
// se convertia en ESTADOCONTEO contra la sesion muerta y la app mostraba
// "Falla del equipo" sin forma de salir.
test('count history paginates with a real cursor', async () => {
    const token = await account('history-test');
    await call('/api/ganadero/configuracion', token, 'PUT', { nombre_finca: 'Campo Este', cantidad_esperada: 10 });

    const base = Math.floor(Date.now() / 1000) - 4;
    const expected = [];
    for (let index = 0; index < 5; index += 1) {
        expected.push(await saveCount(token, 8 + index, base + index * 20));
    }

    const first = await call('/api/ganadero/conteos?limit=2', token);
    assert.equal(first.body.conteos.length, 2);
    assert.ok(first.body.next_cursor, 'la primera pagina debe traer cursor');

    const second = await call(`/api/ganadero/conteos?limit=2&cursor=${encodeURIComponent(first.body.next_cursor)}`, token);
    assert.equal(second.body.conteos.length, 2);
    assert.ok(second.body.next_cursor, 'la segunda pagina debe traer cursor');

    const third = await call(`/api/ganadero/conteos?limit=2&cursor=${encodeURIComponent(second.body.next_cursor)}`, token);
    assert.equal(third.body.conteos.length, 1);
    assert.equal(third.body.next_cursor, null, 'la ultima pagina cierra la paginacion');

    const ids = [...first.body.conteos, ...second.body.conteos, ...third.body.conteos].map((conteo) => conteo.id);
    assert.equal(ids.length, 5, 'no se repiten ni se pierden conteos');
    assert.equal(new Set(ids).size, 5);
    assert.deepEqual([...ids].sort(), [...expected].sort());

    // Orden descendente: el conteo mas reciente primero.
    assert.equal(first.body.conteos[0].id, expected[4]);
    assert.equal(first.body.conteos[1].id, expected[3]);

    const alertas = await call('/api/ganadero/alertas?limit=50', token);
    assert.equal(alertas.body.alertas.length, 4, 'los conteos exactos no generan alerta');
    assert.equal(alertas.body.next_cursor, null);
});

// BOV-MED-001: con mas registros que la pagina compartiendo la misma fecha,
// el cursor temporal excluia el resto del grupo y la segunda pagina volvia
// vacia. El cursor compuesto (fecha, id) permite recorrer el grupo completo.
test('records sharing a date paginate without loss', async () => {
    const token = await account('tie-test');
    await call('/api/ganadero/configuracion', token, 'PUT', { nombre_finca: 'Campo Igual', cantidad_esperada: 5 });

    const stamp = Math.floor(Date.now() / 1000) - 4;
    const expected = [];
    for (let index = 0; index < 7; index += 1) {
        expected.push(await saveCount(token, 10 + index, stamp));
    }

    const first = await call('/api/ganadero/conteos?limit=3', token);
    assert.equal(first.body.conteos.length, 3);
    assert.ok(first.body.next_cursor, 'queda mas de una pagina');
    const second = await call(`/api/ganadero/conteos?limit=3&cursor=${encodeURIComponent(first.body.next_cursor)}`, token);
    assert.equal(second.body.conteos.length, 3);
    assert.ok(second.body.next_cursor, 'todavia queda un registro');
    const third = await call(`/api/ganadero/conteos?limit=3&cursor=${encodeURIComponent(second.body.next_cursor)}`, token);
    assert.equal(third.body.conteos.length, 1);
    assert.equal(third.body.next_cursor, null);

    const ids = [...first.body.conteos, ...second.body.conteos, ...third.body.conteos].map((conteo) => conteo.id);
    assert.equal(new Set(ids).size, 7, 'ningun id repetido');
    assert.deepEqual([...ids].sort(), [...expected].sort(), 'todos los ids recuperados');
    assert.deepEqual(ids, [...ids].sort().reverse(), 'empate resuelto por id descendente');
});

// BOV-HIGH-001: antes, verificar de nuevo una respuesta IDLE ya cacheada
// volvia a aplicar sus efectos y liberaba la reserva vigente, incluso la de
// otro usuario. Un replay debe devolver el resultado cacheado sin efectos.
test('replaying a verified IDLE does not release another session', async () => {
    const firstToken = await account('replay-a');
    const secondToken = await account('replay-b');
    const deviceId = process.env.IOT_DEVICE_ID || 'jetson-01';
    await call('/api/ganadero/configuracion', secondToken, 'PUT', { nombre_finca: 'Campo Replay', cantidad_esperada: 12 });

    // A consulta H sin sesion y queda verificada como IDLE.
    const statusTicket = await issueCommand(firstToken, 'ESTADO');
    const idle = signResponse(statusTicket.request_id, '-', 'IDLE', '-');
    assert.equal((await verifyFrame(firstToken, idle.frame)).body.status, 'IDLE');

    // B reserva el equipo con una sesion nueva.
    const startTicket = await issueCommand(secondToken, 'INICIARCONTEO');
    const sessionId = startTicket.session_id;
    await verifyFrame(secondToken, signResponse(startTicket.request_id, sessionId, 'STARTED', '-').frame);
    const before = (await db.doc(`IotDevices/${deviceId}`).get()).data();
    assert.equal(before.session_id, sessionId);

    // Replay de la respuesta ya verificada de A: idempotente, sin transiciones.
    const replay = await verifyFrame(firstToken, idle.frame);
    assert.equal(replay.status, 200);
    assert.equal(replay.body.status, 'IDLE');
    const after = (await db.doc(`IotDevices/${deviceId}`).get()).data();
    assert.equal(after.session_id, sessionId, 'el replay no debe liberar la sesion de B');
    assert.ok(after.lease_until > Math.floor(Date.now() / 1000));

    // B conserva el control de su sesion y puede cerrarla con normalidad.
    const pollTicket = await issueCommand(secondToken, 'ESTADOCONTEO', { session_id: sessionId });
    const running = await verifyFrame(secondToken, signResponse(pollTicket.request_id, sessionId, 'RUNNING', 3).frame);
    assert.equal(running.body.status, 'RUNNING');
    const stopTicket = await issueCommand(secondToken, 'DETENERCONTEO', { session_id: sessionId });
    const stopped = await verifyFrame(secondToken, signResponse(stopTicket.request_id, sessionId, 'STOPPED', 3).frame);
    assert.equal(stopped.body.status, 'STOPPED');
});

// BOV-HIGH-004: un cierre forzado (SIGKILL, camara congelada) no debe poder
// guardarse como final. La Jetson responde ERROR sin conteo y el backend no
// emite proof terminal ni permite registrar el conteo.
test('a forced termination is not a saveable final result', async () => {
    const token = await account('forced-stop');
    const deviceId = process.env.IOT_DEVICE_ID || 'jetson-01';
    await call('/api/ganadero/configuracion', token, 'PUT', { nombre_finca: 'Campo Forzado', cantidad_esperada: 9 });

    const start = await issueCommand(token, 'INICIARCONTEO');
    const sessionId = start.session_id;
    await verifyFrame(token, signResponse(start.request_id, sessionId, 'STARTED', '-').frame);

    const stop = await issueCommand(token, 'DETENERCONTEO', { session_id: sessionId });
    const forced = signResponse(stop.request_id, sessionId, 'ERROR', '-');
    const verified = await verifyFrame(token, forced.frame);
    assert.equal(verified.body.status, 'ERROR');
    assert.equal(verified.body.proof, null);
    assert.equal(verified.body.count, 'unknown');

    const session = await db.doc(`IotSessions/${sessionId}`).get();
    assert.equal(session.data().status, 'ERROR');
    assert.equal(session.data().proof, undefined);
    assert.equal((await db.doc(`IotDevices/${deviceId}`).get()).data().lease_until, 0);

    const saved = await call('/api/ganadero/conteos', token, 'POST', { session_id: sessionId, proof: forced.frame });
    assert.equal(saved.status, 400, 'un cierre forzado no es un final valido');
    assert.equal((await call('/api/ganadero/conteos', token)).body.conteos.length, 0);
});

test('admin user list is alphabetical, reports a summary and paginates', async () => {
    const createdNames = ['Ana', 'Bruno', 'Zoe'];
    for (let index = 0; index < createdNames.length; index += 1) {
        const response = await call('/api/admin/usuarios', adminToken, 'POST', {
            request_id: requestId(),
            nombre: createdNames[index],
            apellidos: 'Prueba',
            cedula_identidad: 30000000 + index,
            correo: `${createdNames[index].toLowerCase()}@example.test`,
            telefono: 70000000 + index,
            rol: 'usuario',
            estado: 'activo',
        });
        assert.equal(response.status, 201, `alta de ${createdNames[index]}`);
        // Sin SMTP configurado la cuenta queda recuperable por correo.
        assert.equal(response.body.activation_pending, true);
    }

    const listado = await call('/api/admin/usuarios?limit=100', adminToken);
    const nombres = listado.body.usuarios.map(usuario => usuario.nombre);
    assert.deepEqual([...nombres].sort(), nombres, 'orden alfabetico ascendente');
    for (const nombre of createdNames) assert.ok(nombres.includes(nombre), nombre);

    const resumen = listado.body.resumen;
    assert.equal(resumen.total, listado.body.usuarios.length);
    assert.equal(resumen.activos + resumen.inactivos, resumen.total);
    assert.ok(resumen.activos >= 3);
    assert.ok(resumen.administradores >= 1);

    // Paginacion: cada pagina sigue el mismo orden y el resumen va solo en la primera.
    const primera = await call('/api/admin/usuarios?limit=2', adminToken);
    const segunda = await call(`/api/admin/usuarios?limit=2&cursor=${encodeURIComponent(primera.body.next_cursor)}`, adminToken);
    assert.equal(segunda.body.resumen, undefined);
    const encadenado = [...primera.body.usuarios, ...segunda.body.usuarios].map(usuario => usuario.nombre);
    assert.deepEqual([...encadenado].sort(), encadenado);
});

test('a pending operation blocks access with a distinguishable message', async () => {
    await db.doc('Usuarios/user-test').update({ operacion_pendiente: 'update' });
    const bloqueado = await call('/api/ganadero/dashboard', userToken);
    assert.equal(bloqueado.status, 403);
    assert.match(bloqueado.body.message, /operación pendiente/);

    await db.doc('Usuarios/user-test').update({ operacion_pendiente: FieldValue.delete() });
    assert.equal((await call('/api/ganadero/dashboard', userToken)).status, 200);
});

test('legacy collections are merged without duplicating records', async () => {
    const token = await account('legacy-merge-test');
    await call('/api/ganadero/configuracion', token, 'PUT', { nombre_finca: 'Campo Viejo', cantidad_esperada: 20 });

    // Conteo guardado por la via nueva (subcoleccion del usuario). El timestamp
    // debe caer dentro de la ventana que valida el backend (±5 s del ticket).
    const newCountId = await saveCount(token, 18, Math.floor(Date.now() / 1000) - 4);

    // Datos de la etapa anterior en las colecciones de nivel raiz.
    const legacyStart = new Date(Date.now() - 3600 * 1000);
    await db.doc('Conteos/legacy-count').set({
        uid: 'legacy-merge-test',
        fecha_hora_inicio: Timestamp.fromDate(legacyStart),
        fecha_hora_fin: Timestamp.fromDate(new Date(legacyStart.getTime() + 60000)),
        cantidad_detectada: 15,
        cantidad_esperada: 20,
        diferencia: -5,
        estado_conteo: 'finalizado',
        origen: 'legacy',
        resumen: 'Conteo historico',
    });
    await db.doc('Alertas/legacy-alert').set({
        uid: 'legacy-merge-test',
        mensaje: 'Se detectó un faltante de 5 animales respecto a la cantidad esperada.',
        tipo: 'faltante',
        nivel: 'media',
        leida: false,
        fecha_hora: Timestamp.fromDate(legacyStart),
    });
    // El mismo id en ambas ubicaciones no debe aparecer dos veces.
    await db.doc(`Conteos/${newCountId}`).set({
        uid: 'legacy-merge-test',
        fecha_hora_inicio: Timestamp.fromDate(legacyStart),
        cantidad_detectada: 1,
        cantidad_esperada: 20,
        diferencia: -19,
        estado_conteo: 'finalizado',
        origen: 'legacy_duplicado',
    });

    const listado = await call('/api/ganadero/conteos', token);
    assert.deepEqual(
        listado.body.conteos.map(conteo => conteo.id),
        [newCountId, 'legacy-count'],
        'orden descendente por fecha y sin duplicar el id presente en ambas colecciones',
    );
    assert.equal(listado.body.conteos[0].cantidad_detectada, 18, 'gana la version de la subcoleccion');
    assert.equal(listado.body.next_cursor, null);

    const alertas = await call('/api/ganadero/alertas', token);
    assert.equal(alertas.body.alertas.length, 2, 'alerta nueva mas alerta heredada');
    assert.equal((await call('/api/ganadero/alertas/legacy-alert/leer', token, 'PUT')).status, 200);

    const dashboard = await call('/api/ganadero/dashboard', token);
    // El listado deduplica por id, pero el contador del dashboard suma documentos
    // por coleccion (1 en la subcoleccion + 2 en la heredada). Es el comportamiento
    // actual y queda registrado como observacion C-14 en docs/planning.
    assert.equal(dashboard.body.cantidad_conteos, 3, 'contador por documentos, sin deduplicar ids');
});

test('tracing, rate limit headers, body limit and malformed JSON', async () => {
    const health = await fetch(`${base}/health`, { headers: { 'x-request-id': 'trace-check-1' } });
    assert.equal(health.status, 200);
    assert.equal(health.headers.get('x-request-id'), 'trace-check-1', 'debe respetar el request id recibido');
    assert.equal(health.headers.get('cache-control'), 'no-store');
    const rateHeaders = [
        health.headers.get('ratelimit'),
        health.headers.get('ratelimit-limit'),
        health.headers.get('x-ratelimit-limit'),
    ].filter(Boolean).join(' ');
    assert.match(rateHeaders, /limit=/i, 'debe informar el limite de tasa configurado');

    const generated = await fetch(`${base}/health`);
    assert.ok((generated.headers.get('x-request-id') || '').length > 0, 'debe generar un request id');

    const headers = { 'Content-Type': 'application/json', Authorization: `Bearer ${userToken}` };
    const tooLarge = await fetch(`${base}/api/ganadero/iot/comandos`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ command: 'ESTADO', request_id: 'a'.repeat(32), pad: 'x'.repeat(20000) }),
    });
    assert.equal(tooLarge.status, 413, 'un cuerpo mayor a 16 kb se rechaza');

    const malformed = await fetch(`${base}/api/ganadero/iot/comandos`, { method: 'POST', headers, body: '{' });
    assert.equal(malformed.status, 400, 'un JSON invalido se rechaza con 400');

    assert.equal((await call('/api/ruta/inexistente', userToken)).status, 404);
});

test('an alert from the legacy collection can be marked as read', async () => {
    const token = await account('legacy-alert-test');
    await db.doc('Alertas/legacy-alert').set({
        uid: 'legacy-alert-test',
        mensaje: 'Se detectó un faltante de 5 animales respecto a la cantidad esperada.',
        tipo: 'faltante',
        nivel: 'media',
        leida: false,
        fecha_hora: FieldValue.serverTimestamp(),
    });

    const lista = await call('/api/ganadero/alertas', token);
    assert.equal(lista.body.alertas.length, 1);
    assert.equal(lista.body.alertas[0].leida, false);

    const marcada = await call('/api/ganadero/alertas/legacy-alert/leer', token, 'PUT');
    assert.equal(marcada.status, 200);
    assert.equal(marcada.body.alerta.leida, true);

    // La alerta de otro usuario no se puede modificar.
    assert.equal((await call('/api/ganadero/alertas/legacy-alert/leer', otherToken, 'PUT')).status, 404);
    assert.equal((await call('/api/ganadero/alertas', otherToken)).body.alertas.length, 0);
});

test('a device that lost its session releases the lease and can start again', async () => {
    const token = await account('restart-test');
    const deviceId = process.env.IOT_DEVICE_ID || 'jetson-01';
    await call('/api/ganadero/configuracion', token, 'PUT', { nombre_finca: 'Campo Sur', cantidad_esperada: 15 });

    const startTicket = await issueCommand(token, 'INICIARCONTEO');
    const sessionId = startTicket.session_id;
    await verifyFrame(token, signResponse(startTicket.request_id, sessionId, 'STARTED', '-').frame);
    assert.equal((await db.doc(`IotDevices/${deviceId}`).get()).data().session_id, sessionId);

    // Un segundo INICIARCONTEO del mismo usuario se reutiliza como consulta.
    const reused = await issueCommand(token, 'INICIARCONTEO');
    assert.equal(reused.command, 'Q');
    assert.equal(reused.session_id, sessionId);

    // La Jetson reiniciada responde IDLE: no conoce esa sesion.
    const idle = await verifyFrame(token, signResponse(reused.request_id, sessionId, 'IDLE', '-').frame);
    assert.equal(idle.body.status, 'IDLE');
    assert.equal(idle.body.proof, null);

    const device = await db.doc(`IotDevices/${deviceId}`).get();
    assert.equal(device.data().lease_until, 0);
    assert.equal(device.data().session_id, undefined);

    // Con el equipo liberado, el conteo nuevo si arranca una sesion nueva.
    const restarted = await issueCommand(token, 'INICIARCONTEO');
    assert.equal(restarted.command, 'S');
    assert.notEqual(restarted.session_id, sessionId);
});

test('Firestore rules deny enumeration, foreign reads and writes', async () => {
    const url = `http://${process.env.FIRESTORE_EMULATOR_HOST}/v1/projects/demo-bovisense/databases/(default)/documents/`;
    const headers = { Authorization: `Bearer ${userToken}`, 'Content-Type': 'application/json' };
    assert.equal((await fetch(url + 'Usuarios/user-test', { headers })).status, 200);
    assert.equal((await fetch(url + 'Usuarios/other-test', { headers })).status, 403);
    assert.equal((await fetch(url + 'Usuarios', { headers })).status, 403);
    assert.equal((await fetch(url + 'Usuarios/user-test?updateMask.fieldPaths=rol', {
        method: 'PATCH', headers, body: JSON.stringify({ fields: { rol: { stringValue: 'administrador' } } }),
    })).status, 403);
    await db.doc('Usuarios/user-test').update({ operacion_pendiente: 'update' });
    assert.equal((await fetch(url + 'Usuarios/user-test', { headers })).status, 403);
    await db.doc('Usuarios/user-test').update({ operacion_pendiente: FieldValue.delete() });
});

test('user operations serialize cedulas, survive SMTP failure and delete children', async () => {
    const service = createUserService({
        db, auth, FieldValue,
        enviarActivacion: async () => { throw new Error('smtp unavailable'); },
    });
    const first = requestId();
    const second = requestId();
    const candidates = [
        [first, profile('first@example.test', 2345678)],
        [second, profile('second@example.test', 2345678)],
    ];
    const results = await Promise.allSettled(candidates.map(([uid, data]) =>
        service.execute(uid, 'create', data, 'admin-test')));
    assert.equal(results.filter(result => result.status === 'fulfilled').length, 1);
    const winnerIndex = results.findIndex(result => result.status === 'fulfilled');
    const [winner, data] = candidates[winnerIndex];
    assert.equal(results[winnerIndex].value.activationPending, true);
    await db.doc(`Usuarios/${winner}/Conteos/child`).set({ count: 1 });
    await service.execute(winner, 'delete', null, 'admin-test');
    await service.execute(winner, 'delete', null, 'admin-test');
    assert.equal((await db.doc(`Usuarios/${winner}/Conteos/child`).get()).exists, false);
    assert.equal((await db.doc(`CedulasUsuarios/${data.cedula_identidad}`).get()).exists, false);
});

test('real Firestore transactions protect occupancy and sale before full transfer', async () => {
    const token = await account('occupancy-flow-test');
    await call('/api/ganadero/finca', token, 'PUT', { nombre: 'Cupos' });
    const createPlot = async nombre => legacyEntity(token, 'Predios', { nombre, municipio: 'Local', superficie_ha: 10, uso: 'mixto', max_tropas: 1 });
    const a = await createPlot('A');
    const b = await createPlot('B');
    const t1 = (await legacyEntity(token, 'Tropas', { nombre: 'Uno' }));
    const t2 = (await legacyEntity(token, 'Tropas', { nombre: 'Dos' }));
    const move = input => call('/api/ganadero/movimientos', token, 'POST', { request_id: requestId(), tipo: 'compra', predio_id: a.id, cantidad: 80, motivo: 'Prueba de ocupación', ...input });
    const results = await Promise.all([move({ tropa_id: t1.id }), move({ tropa_id: t2.id })]);
    assert.deepEqual(results.map(r => r.status).sort(), [201, 409]);
    const stocks = (await call('/api/ganadero/existencias', token)).body.existencias;
    assert.equal(stocks.filter(s => s.cantidad > 0).length, 1);
    const winner = stocks.find(s => s.cantidad > 0).tropa_id;
    const other = winner === t1.id ? t2.id : t1.id;
    assert.equal((await move({ tipo: 'traslado', tropa_id: winner, destino_id: b.id, cantidad: 30 })).status, 409);
    assert.equal((await move({ tipo: 'venta', tropa_id: winner, cantidad: 30 })).status, 201);
    assert.equal((await move({ tipo: 'traslado', tropa_id: winner, destino_id: b.id, cantidad: 50 })).status, 201);
    const after = (await call('/api/ganadero/existencias', token)).body.existencias;
    assert.equal(after.find(s => s.predio_id === a.id && s.tropa_id === winner).cantidad, 0);
    assert.equal(after.find(s => s.predio_id === b.id && s.tropa_id === winner).cantidad, 50);
    assert.equal((await move({ predio_id: b.id, tropa_id: other, cantidad: 1 })).status, 409);
    assert.equal((await move({ predio_id: b.id, tropa_id: winner, cantidad: 1 })).status, 201);
    assert.equal((await call(`/api/ganadero/predios/${b.id}`, token, 'PUT', { max_tropas: 2 })).status, 200);
    assert.equal((await move({ predio_id: b.id, tropa_id: other, cantidad: 1 })).status, 201);
    assert.equal((await call(`/api/ganadero/predios/${b.id}`, token, 'PUT', { max_tropas: 1 })).status, 409);
});

test('engorda selection allows partial one-slot transfers and forbids purchases and births', async () => {
    const token = await account('fattening-selection-test');
    await call('/api/ganadero/finca', token, 'PUT', { nombre: 'Selección para engorda' });
    const plot = async (nombre, uso) => legacyEntity(token, 'Predios', { nombre, municipio: 'Local', superficie_ha: 10, uso, max_tropas: 1 });
    const source = await plot('Rotación', 'rotacion');
    const dest = await plot('Terminación', 'engorda');
    const general = (await legacyEntity(token, 'Tropas', { nombre: 'General', tipo: 'general' }));
    const engorda = (await legacyEntity(token, 'Tropas', { nombre: 'Engorda', tipo: 'engorda' }));
    const move = body => call('/api/ganadero/movimientos', token, 'POST', { request_id: requestId(), ...body });
    assert.equal((await move({ tipo: 'inicial', predio_id: source.id, tropa_id: general.id, cantidad: 80 })).status, 201);
    const selection = { request_id: requestId(), tipo: 'traslado', predio_id: source.id,
        destino_id: dest.id, tropa_id: general.id, tropa_destino_id: engorda.id, cantidad: 30 };
    const results = await Promise.all([move(selection), move(selection)]);
    assert.deepEqual(results.map(result => result.status), [201, 201]);
    for (const tipo of ['compra', 'nacimiento']) {
        const rejected = await move({ tipo, predio_id: dest.id, tropa_id: engorda.id, cantidad: 2 });
        assert.equal(rejected.status, 409);
    }
    const stocks = (await call('/api/ganadero/existencias', token)).body.existencias;
    assert.equal(stocks.find(s => s.predio_id === source.id).cantidad, 50);
    assert.equal(stocks.find(s => s.predio_id === dest.id).cantidad, 30);
    assert.equal(stocks.reduce((sum, s) => sum + s.cantidad, 0), 80);
    assert.equal((await call('/api/ganadero/movimientos', token)).body.movimientos.length, 2);
});

test('count starts reject empty plots and incompatible assignments before creating an IoT session', async () => {
    const token = await account('count-assignment-test');
    const device = db.doc(`IotDevices/${process.env.IOT_DEVICE_ID || 'jetson-01'}`);
    await device.delete();
    await call('/api/ganadero/finca', token, 'PUT', { nombre: 'Control de conteo' });
    const createPlot = async uso => legacyEntity(token, 'Predios', { nombre: uso, municipio: 'Local', superficie_ha: 10, uso, max_tropas: 2 });
    const plots = {};
    for (const uso of ['rotacion', 'engorda', 'mixto']) plots[uso] = await createPlot(uso);
    const general = (await legacyEntity(token, 'Tropas', { nombre: 'General', tipo: 'general' }));
    const engorda = (await legacyEntity(token, 'Tropas', { nombre: 'Engorda', tipo: 'engorda' }));
    const start = (predio, tropa) => call('/api/ganadero/iot/comandos', token, 'POST', {
        request_id: requestId(), command: 'INICIARCONTEO', predio_id: predio.id,
        ...(tropa ? { tropa_id: tropa.id } : {}),
    });
    assert.equal((await start(plots.rotacion)).status, 400);
    const initial = async (predio, tropa) => call('/api/ganadero/movimientos', token, 'POST', {
        request_id: requestId(), tipo: 'inicial', predio_id: predio.id, tropa_id: tropa.id, cantidad: 12,
    });
    for (const [uso, tropa] of [['rotacion', general], ['engorda', engorda], ['mixto', general], ['mixto', engorda]]) {
        assert.equal((await initial(plots[uso], tropa)).status, 201);
        const preview = await call(`/api/ganadero/conteo-contexto?predio_id=${plots[uso].id}&tropa_id=${tropa.id}`, token);
        assert.equal(preview.status, 200);
        assert.equal(preview.body.contexto.cantidad_esperada, 12);
    }
    assert.equal((await start(plots.rotacion, engorda)).status, 409);
    assert.equal((await start(plots.engorda, general)).status, 409);
    const wholeMixed = await call(`/api/ganadero/conteo-contexto?predio_id=${plots.mixto.id}`, token);
    assert.equal(wholeMixed.body.contexto.cantidad_esperada, 24);
    // Simula un saldo heredado incompatible únicamente en el emulador.
    const legacy = db.doc(`Usuarios/count-assignment-test/Fincas/general/Existencias/legacy`);
    await legacy.set({ predio_id: plots.rotacion.id, tropa_id: engorda.id, cantidad: 1 });
    assert.equal((await start(plots.rotacion)).status, 409);
    await legacy.update({ cantidad: 0 });
    assert.equal((await call(`/api/ganadero/conteo-contexto?predio_id=${plots.rotacion.id}`, token)).body.contexto.cantidad_esperada, 12);
    assert.equal((await device.get()).exists, false);
    assert.equal((await db.collection('IotSessions').where('uid', '==', 'count-assignment-test').get()).size, 0);
    assert.equal((await db.collection('IotCommands').where('uid', '==', 'count-assignment-test').get()).size, 0);
});

test('altas atomicas exigen ganado positivo y permiten seleccion para engorda sin duplicar', async () => {
    const token = await account('registration-test');
    await call('/api/ganadero/finca', token, 'PUT', { nombre: 'Altas verificadas' });
    const initial = {
        request_id: requestId(), nombre: 'Norte', municipio: 'San Carlos', superficie_ha: 10.5,
        uso: 'rotacion', max_tropas: 1,
        ganado: { cantidad: 80, nueva_tropa: { nombre: 'General', tipo: 'general' } },
    };
    for (const cantidad of [0, -1, 1.5, '5', null]) {
        assert.equal((await call('/api/ganadero/predios', token, 'POST', {
            ...initial, request_id: requestId(), ganado: { ...initial.ganado, cantidad },
        })).status, 400);
    }
    for (const superficie_ha of [0, -1]) assert.equal((await call('/api/ganadero/predios', token, 'POST', { ...initial, superficie_ha })).status, 400);
    assert.equal((await call('/api/ganadero/tropas', token, 'POST', { nombre: 'Sin saldo' })).status, 400);
    assert.equal((await call('/api/ganadero/predios', token)).body.predios.length, 0);
    assert.equal((await call('/api/ganadero/tropas', token)).body.tropas.length, 0);
    const created = await call('/api/ganadero/predios', token, 'POST', initial);
    assert.equal(created.status, 201);
    const source = created.body.predio.id;
    const select = { request_id: requestId(), nombre: 'Engorda', municipio: 'San Carlos', superficie_ha: 5,
        uso: 'engorda', ganado: { cantidad: 30, origen_predio_id: source, origen_tropa_id: source,
            nueva_tropa: { nombre: 'Seleccionados', tipo: 'engorda' } } };
    const results = await Promise.all([call('/api/ganadero/predios', token, 'POST', select), call('/api/ganadero/predios', token, 'POST', select)]);
    assert.deepEqual(results.map(r => r.status), [201, 201]);
    assert.equal(results[0].body.predio.id, results[1].body.predio.id);
    const stock = (await call('/api/ganadero/existencias', token)).body.existencias;
    assert.equal(stock.find(row => row.predio_id === source).cantidad, 50);
    assert.equal(stock.reduce((sum, row) => sum + row.cantidad, 0), 80);
    assert.equal((await call('/api/ganadero/tropas', token)).body.tropas.length, 2);
    const dest = results[0].body.predio.id;
    const newHerd = { request_id: requestId(), nombre: 'Sin cupo', tipo: 'engorda', ganado: { predio_id: dest, cantidad: 1 } };
    assert.equal((await call('/api/ganadero/tropas', token, 'POST', newHerd)).status, 409);
    assert.equal((await call('/api/ganadero/tropas', otherToken, 'POST', newHerd)).status, 404);
    assert.equal((await call('/api/ganadero/tropas', token)).body.tropas.length, 2);
    assert.equal((await call(`/api/ganadero/movimientos?tropa_id=${dest}`, token)).body.movimientos.length, 1);
    assert.equal((await call('/api/ganadero/movimientos', token, 'POST', {
        request_id: requestId(), tipo: 'venta', predio_id: dest, tropa_id: dest, cantidad: 30,
    })).status, 201);
    const assigned = { request_id: requestId(), nombre: 'Nueva engorda', tipo: 'engorda', ganado: { predio_id: dest, cantidad: 3 } };
    assert.equal((await call('/api/ganadero/tropas', token, 'POST', assigned)).status, 201);
    assert.equal((await call('/api/ganadero/tropas', token, 'POST', assigned)).status, 201);
    assert.equal((await call('/api/ganadero/tropas', token)).body.tropas.length, 3);
    assert.equal((await call('/api/ganadero/existencias', token)).body.existencias.reduce((sum, row) => sum + row.cantidad, 0), 53);
});

test('finca inventory transfer and scoped signed count preserve historical context', async () => {
    const token = await account('farm-flow-test');
    await db.collection('IotDevices').doc(process.env.IOT_DEVICE_ID || 'jetson-01').delete();
    assert.equal((await call('/api/ganadero/finca', token, 'PUT', { nombre: 'Finca del recorrido' })).status, 200);
    const plot = async nombre => legacyEntity(token, 'Predios', { nombre, municipio: 'San Carlos', superficie_ha: 12.5, uso: 'mixto', max_tropas: 2 });
    const north = await plot('Norte');
    const south = await plot('Sur');
    const herd = (await legacyEntity(token, 'Tropas', { nombre: 'Tropa A' }));
    const move = { request_id: requestId(), tipo: 'inicial', tropa_id: herd.id, predio_id: north.id, cantidad: 80, motivo: 'Existencia inicial confirmada' };
    assert.equal((await call('/api/ganadero/movimientos', token, 'POST', move)).status, 201);
    assert.equal((await call('/api/ganadero/movimientos', token, 'POST', move)).status, 201);
    assert.equal((await call('/api/ganadero/movimientos', token, 'POST', { ...move, request_id: requestId(), tipo: 'traslado', destino_id: south.id, cantidad: 30 })).status, 201);
    const stocks = (await call('/api/ganadero/existencias', token)).body.existencias;
    assert.equal(stocks.reduce((sum, row) => sum + row.cantidad, 0), 80);
    assert.equal(stocks.find(row => row.predio_id === south.id).cantidad, 30);
    assert.equal((await call(`/api/ganadero/predios/${south.id}`, otherToken, 'PUT', { nombre: 'Ajeno' })).status, 404);
    const start = await issueCommand(token, 'INICIARCONTEO', { predio_id: south.id, tropa_id: herd.id, lugar_paso: 'Portón' });
    assert.equal(start.cantidad_esperada, 30);
    assert.equal((await call('/api/ganadero/movimientos', token, 'POST', { ...move, request_id: requestId(), tipo: 'venta', predio_id: south.id, cantidad: 1 })).status, 409);
    await call(`/api/ganadero/predios/${south.id}`, token, 'PUT', { nombre: 'Sur renombrado' });
    const stop = await issueCommand(token, 'DETENERCONTEO', { session_id: start.session_id });
    const proof = signResponse(stop.request_id, start.session_id, 'STOPPED', 28).frame;
    await verifyFrame(token, proof);
    const saved = await call('/api/ganadero/conteos', token, 'POST', { session_id: start.session_id, proof, observaciones: 'Dos animales no transitaron' });
    assert.equal(saved.status, 201);
    assert.equal(saved.body.conteo.nombre_predio, 'Sur');
    assert.equal(saved.body.conteo.cantidad_esperada, 30);
    assert.equal(saved.body.conteo.diferencia, -2);
    assert.equal(saved.body.conteo.observaciones, 'Dos animales no transitaron');
    assert.equal((await call(`/api/ganadero/conteos?predio_id=${north.id}`, token)).body.conteos.length, 0);
    assert.equal((await call(`/api/ganadero/conteos?predio_id=${south.id}`, token)).body.conteos.length, 1);
    assert.equal((await call('/api/ganadero/existencias', token)).body.existencias.find(row => row.predio_id === south.id).cantidad, 30);
});
