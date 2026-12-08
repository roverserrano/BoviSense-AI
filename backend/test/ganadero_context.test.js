const { test } = require('node:test');
const assert = require('node:assert/strict');
const { FieldValue, Timestamp } = require('firebase-admin/firestore');
const { sign } = require('../src/services/iotProtocol');

// API Firestore en memoria: verifica el orden de lecturas/escrituras y evalua
// consultas, desempates y startAfter; no usa Firebase ni servicios externos.
function harness() {
    const docs = new Map();
    const reads = [];
    const millis = value => value?.toMillis ? value.toMillis() : value instanceof Date ? value.getTime() : value;
    const snapshot = ref => ({ ref, id: ref.id, exists: docs.has(ref.path), data: () => docs.get(ref.path) });
    const write = (ref, data, merge = false) => {
        const result = merge ? { ...docs.get(ref.path) } : {};
        for (const [key, value] of Object.entries(data)) {
            if (value?.isEqual?.(FieldValue.delete())) delete result[key];
            else if (value?.isEqual?.(FieldValue.serverTimestamp())) result[key] = Timestamp.now();
            else result[key] = value instanceof Date ? Timestamp.fromDate(value) : value;
        }
        docs.set(ref.path, result);
    };
    const document = path => ({
        path, id: path.split('/').at(-1), collection: name => collection(`${path}/${name}`),
        get: async () => snapshot(document(path)),
        set: async (data, options) => write(document(path), data, options?.merge),
        update: async data => write(document(path), data, true),
    });
    const collection = (path, filters = [], order = [], cap = Infinity, after = null) => ({
        path,
        doc: id => document(`${path}/${id}`),
        where: (key, op, value) => {
            assert.equal(op, '==');
            return collection(path, [...filters, [key, value]], order, cap, after);
        },
        orderBy: (key, direction) => collection(path, filters, [...order, [key, direction]], cap, after),
        limit: value => collection(path, filters, order, value, after),
        startAfter: (...values) => collection(path, filters, order, cap, values),
        get: async () => {
            reads.push(path);
            const field = (doc, key) => typeof key === 'string' ? millis(doc.data()[key]) : doc.id;
            const compare = (a, b) => a < b ? -1 : a > b ? 1 : 0;
            let found = [...docs.keys()]
                .filter(key => key.startsWith(`${path}/`) && key.split('/').length === path.split('/').length + 1)
                .map(key => snapshot(document(key)))
                .filter(doc => filters.every(([key, value]) => doc.data()[key] === value));
            found = found.sort((a, b) => {
                for (const [key, dir] of order) {
                    const diff = compare(field(a, key), field(b, key));
                    if (diff) return diff * (dir === 'desc' ? -1 : 1);
                }
                return 0;
            });
            if (after) found = found.filter(doc => {
                for (let index = 0; index < order.length; index += 1) {
                    const [key, direction] = order[index];
                    const diff = compare(field(doc, key), millis(after[index]));
                    if (diff) return direction === 'desc' ? diff < 0 : diff > 0;
                }
                return false;
            });
            return { docs: found.slice(0, cap) };
        },
    });
    const db = {
        collection,
        runTransaction: async callback => {
            const writes = [];
            const result = await callback({
                get: async ref => {
                    assert.equal(writes.length, 0, 'Todas las lecturas preceden a las escrituras');
                    return ref.id ? snapshot(ref) : ref.get();
                },
                create: (ref, data) => {
                    assert.equal(docs.has(ref.path), false, 'create no sobrescribe');
                    writes.push([ref, data]);
                },
                set: (ref, data, options) => writes.push([ref, data, options?.merge]),
                update: (ref, data) => {
                    assert.ok(docs.has(ref.path));
                    writes.push([ref, data, true]);
                },
            });
            for (const args of writes) write(...args);
            return result;
        },
    };
    const configPath = require.resolve('../src/config/firebaseAdmin');
    const controllerPath = require.resolve('../src/controllers/ganaderoController');
    const previousConfig = require.cache[configPath];
    const previousController = require.cache[controllerPath];
    let controller;
    try {
        require.cache[configPath] = { exports: { db, FieldValue } };
        delete require.cache[controllerPath];
        controller = require(controllerPath);
    } finally {
        if (previousConfig) require.cache[configPath] = previousConfig; else delete require.cache[configPath];
        if (previousController) require.cache[controllerPath] = previousController; else delete require.cache[controllerPath];
    }
    const farm = 'Usuarios/user/Fincas/general';
    docs.set('Usuarios/user', { nombre: 'Ana', apellidos: 'Perez' });
    docs.set(farm, { nombre: 'Finca nueva' });
    docs.set(`${farm}/Predios/norte`, {
        nombre: 'Norte', archivado: false, municipio: 'Trinidad', superficie_ha: 25, uso: 'rotacion',
        departamento: 'Beni', comunidad: 'Comunidad', referencia: 'Rio', latitud: -14, longitud: -65,
    });
    docs.set(`${farm}/Tropas/cria`, { nombre: 'Cria' });
    docs.set(`${farm}/Tropas/recria`, { nombre: 'Recria' });
    docs.set(`${farm}/Existencias/norte_cria`, { predio_id: 'norte', tropa_id: 'cria', cantidad: 12 });
    docs.set(`${farm}/Existencias/norte_recria`, { predio_id: 'norte', tropa_id: 'recria', cantidad: 18 });
    docs.set('Usuarios/user/ConfiguracionSistema/general', { nombre_finca: 'Config vieja', cantidad_esperada: 999 });
    let next = 1;
    const call = async (name, { body = {}, query = {}, uid = 'user', params = {} } = {}) => {
        const response = { code: 200, status(value) { this.code = value; return this; }, json(value) { this.body = value; return this; } };
        await controller[name]({ user: { uid }, body, query, params }, response);
        return response;
    };
    const issue = async (command, extra = {}) => {
        const result = await call('emitirComando', { body: {
            command, request_id: (next++).toString(16).padStart(32, '0'),
            ...(command === 'INICIARCONTEO' ? { predio_id: 'norte' } : {}), ...extra,
        } });
        assert.equal(result.code, 200, JSON.stringify(result.body));
        return result.body;
    };
    const reply = (ticket, status, count = '-') => {
        const now = Math.floor(Date.now() / 1000);
        const payload = `R1|${ticket.request_id}|${ticket.session_id}|${status}|${count}|${now}|${['RESULT', 'STOPPED'].includes(status) ? now : '-'}`;
        return `${payload}|${sign(payload)}`;
    };
    return { docs, farm, call, issue, reply, reads };
}

test('saving copies flat immutable context and observations once, including final timestamps', async t => {
    const secret = process.env.IOT_SHARED_SECRET;
    process.env.IOT_SHARED_SECRET = '11'.repeat(32);
    t.after(() => { if (secret === undefined) delete process.env.IOT_SHARED_SECRET; else process.env.IOT_SHARED_SECRET = secret; });
    const h = harness();
    const start = await h.issue('INICIARCONTEO', { tropa_id: 'cria', lugar_paso: 'Corral norte' });
    assert.equal(start.cantidad_esperada, 12);
    const before = h.docs.get(`IotSessions/${start.session_id}`);
    assert.equal((await h.call('guardarConfiguracion', { body: { nombre_finca: 'Config cambiada', cantidad_esperada: 777 } })).code, 200);
    h.docs.set(h.farm, { nombre: 'Renombrada' });
    h.docs.set(`${h.farm}/Predios/norte`, { ...h.docs.get(`${h.farm}/Predios/norte`), nombre: 'Nuevo norte', municipio: 'Otro' });
    h.docs.set(`${h.farm}/Existencias/norte_cria`, { predio_id: 'norte', tropa_id: 'cria', cantidad: 40 });
    h.docs.set('Usuarios/user', { nombre: 'Otra', apellidos: 'Persona' });
    const stop = await h.issue('DETENERCONTEO', { session_id: start.session_id });
    assert.equal(stop.cantidad_esperada, 12);
    const proof = h.reply(stop, 'STOPPED', 10);
    const body = { session_id: start.session_id, proof, observaciones: 'x'.repeat(1000), predio_id: 'sur', nombre_finca: 'Inyectada' };
    const saved = await h.call('registrarConteoReal', { body });
    assert.equal(saved.code, 201);
    const count = saved.body.conteo;
    assert.equal(count.id, start.session_id);
    assert.equal(count.session_id, start.session_id);
    assert.equal(count.device_id, process.env.IOT_DEVICE_ID || 'jetson-01');
    assert.equal(count.predio_id, 'norte');
    assert.equal(count.tropa_id, 'cria');
    assert.equal(count.nombre_finca, 'Finca nueva');
    assert.equal(count.nombre_predio, 'Norte');
    assert.equal(count.municipio, 'Trinidad');
    assert.equal(count.superficie_ha, 25);
    assert.equal(count.uso, 'rotacion');
    assert.equal(count.operador_nombre, 'Ana Perez');
    assert.equal(count.lugar_paso, 'Corral norte');
    assert.equal(count.departamento, 'Beni');
    assert.equal(count.comunidad, 'Comunidad');
    assert.equal(Object.hasOwn(count, 'referencia'), false);
    assert.equal(Object.hasOwn(count, 'latitud'), false);
    assert.equal(Object.hasOwn(count, 'longitud'), false);
    assert.deepEqual(count.tropas_incluidas, ['cria']);
    assert.deepEqual(count.tropas_incluidas_nombres, [{ id: 'cria', nombre: 'Cria', tipo: 'general' }]);
    assert.equal(count.cantidad_esperada, 12);
    assert.equal(count.cantidad_detectada, 10);
    assert.equal(count.diferencia, -2);
    assert.equal(count.resultado_autenticado, true);
    assert.equal(count.estado_sesion, 'STOPPED');
    assert.ok(Number.isSafeInteger(count.duracion_segundos));
    assert.ok(count.duracion_segundos >= 0);
    assert.equal(count.observaciones.length, 1000);
    assert.equal(count.fecha_hora_inicio, before.started_at.toDate().toISOString());
    assert.equal(count.fecha_hora_fin, new Date(Number(proof.split('|')[6]) * 1000).toISOString());
    assert.ok(count.fecha_guardado);
    const repeated = await h.call('registrarConteoReal', { body: { ...body, observaciones: 'Reemplazo' } });
    assert.equal(repeated.code, 200);
    assert.deepEqual(repeated.body.conteo, count);
    assert.equal((await h.call('obtenerConteoDetalle', { params: { id: start.session_id }, uid: 'other' })).code, 404);
    const alerts = await h.call('listarAlertas', { query: { predio_id: 'norte', tropa_id: 'cria' } });
    assert.equal(alerts.body.alertas.length, 1);
    assert.equal(alerts.body.alertas[0].nombre_predio, 'Norte');
    assert.equal(alerts.body.alertas[0].lugar_paso, 'Corral norte');
    const dashboard = await h.call('obtenerDashboard', { query: { predio_id: 'norte', tropa_id: 'cria' } });
    assert.equal(dashboard.code, 200);
    assert.equal(dashboard.body.configuracion.nombre_finca, 'Renombrada');
    assert.equal(dashboard.body.configuracion.cantidad_esperada, 40);
    assert.equal(dashboard.body.ultimo_conteo.nombre_finca, 'Finca nueva');
    assert.equal(dashboard.body.cantidad_conteos, 1);
    assert.equal(dashboard.body.alertas_pendientes, 1);
    assert.equal(dashboard.body.diferencias_pendientes, 1);
    assert.equal(dashboard.body.resumen_predio.ganado_presente, 58);
    assert.deepEqual(dashboard.body.resumen_predio.existencias, [
        { tropa_id: 'cria', tropa_nombre: 'Cria', tropa_tipo: 'general', cantidad: 40 },
        { tropa_id: 'recria', tropa_nombre: 'Recria', tropa_tipo: 'general', cantidad: 18 },
    ]);
    assert.equal(dashboard.body.resumen_predio.ultimo_conteo.id, count.id);
    assert.equal(dashboard.body.resumen_finca, null);
    const farmDashboard = await h.call('obtenerDashboard');
    assert.deepEqual(farmDashboard.body.resumen_finca, {
        id: 'general', nombre: 'Renombrada', total_declarado: 58,
        predios_activos: 1, tropas: 2,
    });
    h.docs.get(`${h.farm}/Existencias/norte_cria`).cantidad = 0;
    assert.equal((await h.call('obtenerDashboard', { query: { predio_id: 'norte', tropa_id: 'cria' } })).body.configuracion.cantidad_esperada, 0);
});

test('saving keeps signature, ownership and final-result guards, and validates optional observations', async t => {
    const secret = process.env.IOT_SHARED_SECRET;
    process.env.IOT_SHARED_SECRET = '11'.repeat(32);
    t.after(() => { if (secret === undefined) delete process.env.IOT_SHARED_SECRET; else process.env.IOT_SHARED_SECRET = secret; });
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    const poll = await h.issue('ESTADOCONTEO', { session_id: start.session_id });
    const partial = h.reply(poll, 'RUNNING', 10);
    assert.equal((await h.call('registrarConteoReal', { body: { session_id: start.session_id, proof: partial } })).code, 400);
    const stop = await h.issue('DETENERCONTEO', { session_id: start.session_id });
    const proof = h.reply(stop, 'RESULT', 30);
    const body = { session_id: start.session_id, proof };
    for (const observaciones of ['x'.repeat(1001), 5, {}, []]) {
        assert.equal((await h.call('registrarConteoReal', { body: { ...body, observaciones } })).code, 400);
    }
    assert.equal((await h.call('registrarConteoReal', { body: { ...body, proof: proof.replace('|30|', '|31|') } })).code, 403);
    assert.equal((await h.call('registrarConteoReal', { body, uid: 'other' })).code, 403);
    assert.equal((await h.call('registrarConteoReal', { body: { ...body, session_id: 'f'.repeat(32) } })).code, 400);
    assert.equal([...h.docs.keys()].filter(key => key.startsWith('Usuarios/user/Conteos/')).length, 0);
    const saved = await h.call('registrarConteoReal', { body });
    assert.equal(saved.code, 201);
    assert.equal(saved.body.conteo.observaciones, '');
    assert.equal(saved.body.conteo.lugar_paso, '');
    assert.equal(saved.body.conteo.tropa_id, null);
    assert.deepEqual(saved.body.conteo.tropas_incluidas, ['cria', 'recria']);
    assert.deepEqual(saved.body.conteo.tropas_incluidas_nombres, [
        { id: 'cria', nombre: 'Cria', tipo: 'general' },
        { id: 'recria', nombre: 'Recria', tipo: 'general' },
    ]);
    assert.equal((await h.call('listarAlertas')).body.alertas.length, 0);
});

test('history and alerts filter before pagination, preserve ties and include legacy only globally', async () => {
    const h = harness();
    const date = Timestamp.fromDate(new Date('2026-11-05T12:00:00Z'));
    const expected = [];
    for (let index = 0; index < 24; index += 1) {
        const id = `record_${String(index).padStart(2, '0')}`;
        const selected = index % 4 === 0;
        const data = {
            predio_id: selected ? 'norte' : 'sur', tropa_id: 'cria', nombre_predio: selected ? 'Norte' : 'Sur',
            fecha_hora_inicio: date, fecha_hora: date, leida: false,
        };
        for (const name of ['Conteos', 'Alertas']) h.docs.set(`Usuarios/user/${name}/${id}`, data);
        if (selected) expected.push(id);
    }
    for (const name of ['Conteos', 'Alertas']) {
        h.docs.set(`${name}/legacy`, { uid: 'user', fecha_hora_inicio: date, fecha_hora: date, leida: false });
        h.docs.set(`${name}/legacy_scoped`, { uid: 'user', predio_id: 'norte', tropa_id: 'cria', fecha_hora_inicio: date, fecha_hora: date, leida: false });
        h.docs.set(`${name}/foreign`, { uid: 'other', predio_id: 'norte', tropa_id: 'cria', fecha_hora_inicio: date, fecha_hora: date });
        // Un duplicado legacy no debe reaparecer por otro contexto.
        h.docs.set(`${name}/record_01`, { uid: 'user', predio_id: 'norte', tropa_id: 'cria', fecha_hora_inicio: date, fecha_hora: date, leida: false });
        for (const [id, stamp] of [['before', '2026-11-04T23:59:59.999Z'], ['after', '2026-11-06T00:00:00Z']]) {
            h.docs.set(`Usuarios/user/${name}/${id}`, { predio_id: 'norte', tropa_id: 'cria', fecha_hora_inicio: Timestamp.fromDate(new Date(stamp)), fecha_hora: Timestamp.fromDate(new Date(stamp)), leida: false });
        }
    }
    const query = { predio_id: 'norte', tropa_id: 'cria', desde: '2026-11-05', hasta: '2026-11-05', limit: '2' };
    for (const [method, key] of [['listarConteos', 'conteos'], ['listarAlertas', 'alertas']]) {
        const ids = [];
        let cursor;
        do {
            const result = await h.call(method, { query: { ...query, ...(cursor ? { cursor } : {}) } });
            assert.equal(result.code, 200);
            assert.ok(result.body[key].length > 0);
            ids.push(...result.body[key].map(doc => doc.id));
            cursor = result.body.next_cursor;
            assert.ok(ids.length <= 7, 'sin repeticiones ni bucles');
        } while (cursor);
        assert.deepEqual(ids, [...expected, 'legacy_scoped'].sort().reverse());
        const global = await h.call(method, { query: { desde: '2026-11-05', hasta: '2026-11-05', limit: '50' } });
        const legacy = global.body[key].find(doc => doc.id === 'legacy');
        assert.equal(legacy.predio_id, null);
        assert.equal(legacy.nombre_predio, 'Histórico anterior · Predio no registrado');
        const herdOnly = await h.call(method, { query: { tropa_id: 'cria', limit: '50' } });
        assert.equal(herdOnly.body[key].some(doc => doc.id === 'legacy'), false);
        const plotOnly = await h.call(method, { query: { predio_id: 'norte', limit: '50' } });
        assert.equal(plotOnly.body[key].some(doc => doc.id === 'legacy'), false);
    }
    const dashboard = await h.call('obtenerDashboard', { query });
    assert.equal(dashboard.code, 200);
    assert.equal(dashboard.body.cantidad_conteos, 7);
    assert.equal(dashboard.body.alertas_pendientes, 7);
    assert.equal(dashboard.body.conteos_recientes.length, 5);
    assert.equal(dashboard.body.configuracion.nombre_finca, 'Finca nueva');
    assert.equal(dashboard.body.configuracion.cantidad_esperada, 12);
});

test('ultimos conteos agrupa predios, desempata, respeta canonicos y aisla usuarios', async () => {
    const h = harness();
    const stamp = Timestamp.fromDate(new Date('2026-11-05T12:00:00Z'));
    const row = (predio_id, cantidad_detectada, fecha_hora_inicio = stamp) => ({
        predio_id, cantidad_detectada, fecha_hora_inicio,
    });
    h.docs.set('Conteos/legacy', { uid: 'user', ...row('sur', 7) });
    h.docs.set('Conteos/duplicate', { uid: 'user', ...row('norte', 99) });
    h.docs.set('Usuarios/user/Conteos/duplicate', row('sur', 8));
    h.docs.set('Usuarios/user/Conteos/a', row('norte', 0));
    h.docs.set('Usuarios/user/Conteos/z', row('norte', 12));
    h.docs.set('Usuarios/user/Conteos/old', row('norte', 50, Timestamp.fromMillis(0)));
    h.docs.set('Usuarios/user/Conteos/no-context', { cantidad_detectada: 100, fecha_hora_inicio: stamp });
    h.docs.set('Usuarios/other/Conteos/private', row('norte', 88));
    h.docs.set('Conteos/foreign', { uid: 'other', ...row('sur', 89) });
    const result = await h.call('ultimosConteosPorPredio');
    assert.equal(result.code, 200);
    assert.deepEqual(h.reads, ['Usuarios/user/Conteos', 'Conteos']);
    const counts = new Map(result.body.conteos.map(doc => [doc.predio_id, doc]));
    assert.equal(counts.size, 2);
    assert.equal(counts.get('norte').id, 'z');
    assert.equal(counts.get('norte').cantidad_detectada, 12);
    assert.equal(counts.get('sur').id, 'legacy');
    assert.equal(counts.get('sur').cantidad_detectada, 7);
    assert.equal((await h.call('ultimosConteosPorPredio', { uid: 'empty' })).body.conteos.length, 0);
    assert.deepEqual((await h.call('ultimosConteosPorPredio', { uid: 'other' })).body.conteos
        .map(doc => doc.cantidad_detectada).sort(), [88, 89]);
});

test('contexto previo y sesion activa permiten confirmar alcance antes de iniciar', async t => {
    const secret = process.env.IOT_SHARED_SECRET;
    process.env.IOT_SHARED_SECRET = '11'.repeat(32);
    t.after(() => {
        if (secret === undefined) delete process.env.IOT_SHARED_SECRET;
        else process.env.IOT_SHARED_SECRET = secret;
    });
    const h = harness();
    const preview = await h.call('obtenerContextoConteo', {
        query: { predio_id: 'norte', tropa_id: 'cria' },
    });
    assert.equal(preview.code, 200);
    assert.equal(preview.body.contexto.cantidad_esperada, 12);
    assert.equal(preview.body.contexto.nombre_predio, 'Norte');
    assert.deepEqual(preview.body.contexto.tropas_incluidas_nombres, [
        { id: 'cria', nombre: 'Cria', tipo: 'general' },
    ]);
    const none = await h.call('obtenerSesionActiva');
    assert.equal(none.body.sesion, null);
    const start = await h.issue('INICIARCONTEO', { tropa_id: 'cria' });
    const active = await h.call('obtenerSesionActiva');
    assert.equal(active.body.sesion.session_id, start.session_id);
    assert.equal(active.body.sesion.predio_id, 'norte');
    assert.equal(active.body.sesion.cantidad_esperada, 12);
    assert.equal((await h.call('obtenerContextoConteo', { query: { predio_id: '../norte' } })).code, 400);
});

test('YYYY-MM-DD bounds include both complete UTC days and reject invalid filters', async () => {
    const h = harness();
    for (const stamp of ['2026-11-05T00:00:00Z', '2026-11-05T23:59:59.999Z']) {
        h.docs.set(`Usuarios/user/Conteos/${stamp.includes('23:') ? 'end' : 'start'}`, { fecha_hora_inicio: Timestamp.fromDate(new Date(stamp)) });
    }
    assert.equal((await h.call('listarConteos', { query: { desde: '2026-11-05', hasta: '2026-11-05' } })).body.conteos.length, 2);
    for (const query of [
        { desde: '2026-02-30' }, { hasta: 'nunca' }, { desde: '2026-11-06', hasta: '2026-11-05' },
        { predio_id: '../norte' }, { tropa_id: ['cria'] }, { desde: ['2026-11-05'] },
    ]) {
        for (const method of ['listarConteos', 'listarAlertas', 'obtenerDashboard']) {
            assert.equal((await h.call(method, { query })).code, 400);
        }
    }
});
