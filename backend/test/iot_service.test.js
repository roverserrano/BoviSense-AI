// Firestore en memoria: sin credenciales, emuladores ni peticiones externas.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { FieldValue } = require('firebase-admin/firestore');
const { createIotService } = require('../src/services/iotService');
const { sign } = require('../src/services/iotProtocol');
const oldSecret = process.env.IOT_SHARED_SECRET;
const oldDevice = process.env.IOT_DEVICE_ID;
before(() => { process.env.IOT_SHARED_SECRET = '11'.repeat(32); process.env.IOT_DEVICE_ID = 'test-jetson'; });
after(() => {
    for (const [name, value] of [['IOT_SHARED_SECRET', oldSecret], ['IOT_DEVICE_ID', oldDevice]]) {
        if (value === undefined) delete process.env[name]; else process.env[name] = value;
    }
});

function harness() {
    const docs = new Map();
    const devicePath = 'IotDevices/test-jetson';
    let next = 1;
    const collection = path => ({
        doc: id => document(`${path}/${id}`),
        where: (field, op, value) => ({ path, field, op, value }),
    });
    const document = path => ({ path, collection: name => collection(`${path}/${name}`) });
    const snapshot = ref => ({
        ref, id: ref.path.split('/').at(-1),
        exists: docs.has(ref.path), data: () => docs.get(ref.path),
    });
    const db = {
        collection,
        runTransaction: async callback => {
            const writes = [];
            const value = await callback({
                get: async ref => {
                    assert.equal(writes.length, 0, 'Firestore exige lecturas antes de escrituras');
                    if (ref.field) {
                        assert.equal(ref.op, '==');
                        return { docs: [...docs.entries()]
                            .filter(([path, data]) => path.startsWith(`${ref.path}/`)
                                && path.split('/').length === ref.path.split('/').length + 1
                                && data[ref.field] === ref.value)
                            .map(([path]) => snapshot(document(path))) };
                    }
                    return snapshot(ref);
                },
                create: (ref, data) => { assert.ok(!docs.has(ref.path)); writes.push([ref, data, false]); },
                set: (ref, data) => writes.push([ref, data, false]),
                update: (ref, data) => { assert.ok(docs.has(ref.path)); writes.push([ref, data, true]); },
            });
            for (const [ref, data, merge] of writes) {
                const result = merge ? { ...docs.get(ref.path) } : {};
                for (const [key, item] of Object.entries(data)) {
                    if (typeof item?.isEqual === 'function' && item.isEqual(FieldValue.delete())) delete result[key];
                    else if (item instanceof Date) result[key] = { toDate: () => item };
                    else result[key] = item;
                }
                docs.set(ref.path, result);
            }
            return value;
        },
    };
    docs.set('Usuarios/user/ConfiguracionSistema/general', { cantidad_esperada: 30, nombre_finca: 'Campo' });
    docs.set('Usuarios/user', { nombre: 'Ana', apellidos: 'Perez' });
    docs.set('Usuarios/user/Fincas/general', { nombre: 'Campo' });
    docs.set('Usuarios/user/Fincas/general/Predios/norte', {
        nombre: 'Norte', archivado: false, municipio: 'Trinidad', superficie_ha: 120,
        uso: 'rotacion', ubicacion: { latitud: -14.8, longitud: -64.9 },
    });
    docs.set('Usuarios/user/Fincas/general/Tropas/cria', { nombre: 'Cria' });
    docs.set('Usuarios/user/Fincas/general/Tropas/recria', { nombre: 'Recria' });
    docs.set('Usuarios/user/Fincas/general/Existencias/norte_cria', { predio_id: 'norte', tropa_id: 'cria', cantidad: 12 });
    docs.set('Usuarios/user/Fincas/general/Existencias/norte_recria', { predio_id: 'norte', tropa_id: 'recria', cantidad: 18 });
    const service = createIotService(db);
    return {
        docs, service, devicePath,
        issue: (command, session_id, extra = {}) => service.issue('user', {
            command, request_id: (next++).toString(16).padStart(32, '0'),
            ...(command === 'INICIARCONTEO' ? { predio_id: 'norte' } : {}),
            ...(session_id ? { session_id } : {}), ...extra,
        }),
        reply: (ticket, status, count = '-') => {
            const now = Math.floor(Date.now() / 1000);
            const completed = ['STOPPED', 'RESULT'].includes(status) ? now : '-';
            const payload = `R1|${ticket.request_id}|${ticket.session_id}|${status}|${count}|${now}|${completed}`;
            return `${payload}|${sign(payload, Buffer.alloc(32, 17))}`;
        },
    };
}

test('signed H/P/S/Q/T/R flow preserves final proof and rejects a foreign user', async () => {
    const h = harness();
    for (const [command, state] of [['ESTADO', 'IDLE'], ['PREPARARCONTEO', 'READY']]) {
        const ticket = await h.issue(command);
        assert.equal((await h.service.verify('user', h.reply(ticket, state))).proof, null);
    }
    const start = await h.issue('INICIARCONTEO');
    const started = h.reply(start, 'STARTED');
    await assert.rejects(h.service.verify('other', started), error => error.status === 403);
    await h.service.verify('user', started);
    const repeatedStart = await h.issue('INICIARCONTEO');
    assert.equal(repeatedStart.command, 'Q');
    assert.equal(repeatedStart.session_id, start.session_id);
    const progress = await h.service.verify('user', h.reply(repeatedStart, 'RUNNING', 12));
    assert.equal(progress.count, '12');
    assert.equal(progress.proof, null);
    const stop = await h.issue('DETENERCONTEO', start.session_id);
    const proof = h.reply(stop, 'STOPPED', 27);
    const final = await h.service.verify('user', proof);
    assert.equal(final.proof, proof);
    assert.equal(h.docs.get(h.devicePath).lease_until, 0);
    assert.deepEqual(await h.service.verify('user', proof), final);
    const result = await h.issue('RESULTADOCONTEO', start.session_id);
    assert.equal((await h.service.verify('user', h.reply(result, 'RESULT', 27))).count, '27');
    const altered = h.reply(result, 'RESULT', 28);
    await assert.rejects(h.service.verify('user', altered), error => error.status === 409);
});

test('late H/IDLE issued before a count cannot release its new lease', async () => {
    const h = harness();
    const old = await h.issue('ESTADO');
    const start = await h.issue('INICIARCONTEO');
    await h.service.verify('user', h.reply(start, 'STARTED'));
    await h.service.verify('user', h.reply(old, 'IDLE'));
    assert.equal(h.docs.get(h.devicePath).session_id, start.session_id);
    assert.ok(h.docs.get(h.devicePath).lease_until > 0);
});

test('H/IDLE only releases the lease that existed when H was issued', async () => {
    const h = harness();
    const first = await h.issue('INICIARCONTEO');
    const old = await h.issue('ESTADO');
    assert.equal(old.lease_session_id, first.session_id);
    h.docs.get(h.devicePath).lease_until = 0;
    // La sesion anterior termino: el siguiente inicio crea una sesion nueva,
    // que el IDLE viejo no debe liberar.
    h.docs.get(`IotSessions/${first.session_id}`).status = 'STOPPED';
    const second = await h.issue('INICIARCONTEO');
    assert.notEqual(second.session_id, first.session_id);
    await h.service.verify('user', h.reply(old, 'IDLE'));
    assert.equal(h.docs.get(h.devicePath).session_id, second.session_id);
    const fresh = await h.issue('ESTADO');
    await h.service.verify('user', h.reply(fresh, 'IDLE'));
    assert.equal(h.docs.get(h.devicePath).session_id, undefined);
    assert.equal(h.docs.get(h.devicePath).lease_until, 0);
});

test('late session poll cannot overwrite a more recent response or release its lease', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    const old = await h.issue('ESTADOCONTEO', start.session_id);
    const recent = await h.issue('ESTADOCONTEO', start.session_id);
    // Simular orden de emision distinto sin sleeps ni depender del reloj real.
    h.docs.get(`IotCommands/${old.request_id}`).issued_at_ms = 1000;
    h.docs.get(`IotCommands/${recent.request_id}`).issued_at_ms = 2000;
    await h.service.verify('user', h.reply(recent, 'RUNNING', 4));
    await h.service.verify('user', h.reply(old, 'IDLE'));
    assert.equal(h.docs.get(`IotSessions/${start.session_id}`).status, 'RUNNING');
    assert.equal(h.docs.get(h.devicePath).session_id, start.session_id);
    assert.ok(h.docs.get(h.devicePath).lease_until > 0);
});

test('late H cannot release the same lease after a newer RUNNING confirmation', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    const old = await h.issue('ESTADO');
    const recent = await h.issue('ESTADOCONTEO', start.session_id);
    h.docs.get(`IotCommands/${old.request_id}`).issued_at_ms = 1000;
    h.docs.get(`IotCommands/${recent.request_id}`).issued_at_ms = 2000;
    await h.service.verify('user', h.reply(recent, 'RUNNING', 4));
    await h.service.verify('user', h.reply(old, 'IDLE'));
    assert.equal(h.docs.get(h.devicePath).session_id, start.session_id);
    assert.ok(h.docs.get(h.devicePath).lease_until > 0);
    const fresh = await h.issue('ESTADO');
    await h.service.verify('user', h.reply(fresh, 'IDLE'));
    assert.equal(h.docs.get(h.devicePath).session_id, undefined);
});

test('worker ERROR never produces proof and frees only its own lease', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    const result = await h.service.verify('user', h.reply(start, 'ERROR'));
    assert.equal(result.count, 'unknown');
    assert.equal(result.proof, null);
    assert.equal(h.docs.get(h.devicePath).lease_until, 0);
});

test('S snapshots the farm context and sums only the selected plot balances', async () => {
    const h = harness();
    h.docs.set('Usuarios/user/Fincas/general', { nombre: 'Finca real' });
    h.docs.set('Usuarios/user/Fincas/general/Existencias/sur_cria', { predio_id: 'sur', tropa_id: 'cria', cantidad: 999 });
    h.docs.set('Usuarios/user/Existencias/norte_cria', { predio_id: 'norte', tropa_id: 'cria', cantidad: 999 });
    const start = await h.issue('INICIARCONTEO', undefined, { lugar_paso: ' Manga norte ' });
    const data = h.docs.get(`IotSessions/${start.session_id}`);
    assert.equal(start.cantidad_esperada, 30);
    assert.equal(data.predio_id, 'norte');
    assert.equal(data.tropa_id, null);
    assert.equal(data.cantidad_esperada, 30);
    assert.equal(data.nombre_finca, 'Finca real');
    assert.equal(data.nombre_predio, 'Norte');
    assert.equal(data.municipio, 'Trinidad');
    assert.equal(data.superficie_ha, 120);
    assert.equal(data.uso, 'rotacion');
    assert.equal(data.operador_nombre, 'Ana Perez');
    assert.equal(data.lugar_paso, 'Manga norte');
    assert.deepEqual(data.ubicacion, { latitud: -14.8, longitud: -64.9 });
    assert.deepEqual(data.tropas_incluidas, ['cria', 'recria']);
    assert.deepEqual(data.tropas_incluidas_nombres, [
        { id: 'cria', nombre: 'Cria', tipo: 'general' },
        { id: 'recria', nombre: 'Recria', tipo: 'general' },
    ]);
    assert.match(start.frame, /^C1\|[a-f0-9]{32}\|\d+\|S\|[a-f0-9]{32}\|[a-f0-9]{32}$/);
});

test('selected herd gets its own expected count, independently of balance document id', async () => {
    const h = harness();
    const path = 'Usuarios/user/Fincas/general/Existencias/norte_cria';
    const stock = h.docs.get(path);
    h.docs.delete(path);
    h.docs.set('Usuarios/user/Fincas/general/Existencias/hashed-balance-id', stock);
    const start = await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' });
    const data = h.docs.get(`IotSessions/${start.session_id}`);
    assert.equal(start.cantidad_esperada, 12);
    assert.equal(data.cantidad_esperada, 12);
    assert.equal(data.tropa_id, 'cria');
    assert.deepEqual(data.tropas_incluidas, ['cria']);
    assert.deepEqual(data.tropas_incluidas_nombres, [{ id: 'cria', nombre: 'Cria', tipo: 'general' }]);
});

test('S requires an owned unarchived plot, a real herd and positive balances', async () => {
    const cases = [
        [{ predio_id: undefined }, () => {}, 400],
        [{ predio_id: '../norte' }, () => {}, 400],
        [{ predio_id: 'ajeno' }, () => {}, 404],
        [{}, h => { h.docs.get('Usuarios/user/Fincas/general/Predios/norte').archivado = true; }, 400],
        [{ tropa_id: 'inexistente' }, () => {}, 404],
        [{ tropa_id: 'cria' }, h => { h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_cria').cantidad = 0; }, 400],
        [{}, h => {
            h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_cria').cantidad = 0;
            h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_recria').cantidad = 0;
        }, 400],
        [{}, h => { h.docs.delete('Usuarios/user/Fincas/general'); }, 400],
        [{ lugar_paso: 'x'.repeat(121) }, () => {}, 400],
    ];
    for (const [extra, setup, status] of cases) {
        const h = harness();
        setup(h);
        await assert.rejects(h.issue('INICIARCONTEO', undefined, extra), error => error.status === status);
        assert.equal([...h.docs.keys()].filter(path => path.startsWith('IotSessions/')).length, 0);
        assert.equal(h.docs.has(h.devicePath), false);
    }
});

test('counting enforces plot use for selected herds and the whole plot before reserving hardware', async () => {
    for (const uso of ['rotacion', 'engorda', 'mixto']) {
        for (const tipo of ['general', 'engorda']) {
            for (const scoped of [true, false]) {
                const h = harness();
                h.docs.get('Usuarios/user/Fincas/general/Predios/norte').uso = uso;
                h.docs.get('Usuarios/user/Fincas/general/Tropas/cria').tipo = tipo;
                h.docs.delete('Usuarios/user/Fincas/general/Existencias/norte_recria');
                const compatible = uso === 'mixto' || (uso === 'rotacion' && tipo === 'general') || (uso === 'engorda' && tipo === 'engorda');
                const extra = scoped ? { tropa_id: 'cria' } : {};
                if (compatible) {
                    assert.equal((await h.issue('INICIARCONTEO', undefined, extra)).cantidad_esperada, 12);
                } else {
                    await assert.rejects(h.issue('INICIARCONTEO', undefined, extra), error => error.status === 409);
                    assert.equal(h.docs.has(h.devicePath), false);
                    assert.equal([...h.docs.keys()].some(path => path.startsWith('IotSessions/') || path.startsWith('IotCommands/')), false);
                }
            }
        }
    }
});

test('zero historical balances do not assign a herd, and orphan or incompatible stock cannot start a whole-plot count', async () => {
    const h = harness();
    h.docs.get('Usuarios/user/Fincas/general/Tropas/recria').tipo = 'engorda';
    await assert.rejects(h.issue('INICIARCONTEO'), error => error.status === 409);
    h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_recria').cantidad = 0;
    assert.equal((await h.service.getContext('user', 'norte')).cantidad_esperada, 12);
    h.docs.delete('Usuarios/user/Fincas/general/Tropas/cria');
    await assert.rejects(h.issue('INICIARCONTEO'), error => error.status === 409);
    assert.equal(h.docs.has(h.devicePath), false);
});

test('active S reuses only its immutable context and expected count', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria', lugar_paso: 'Corral' });
    const original = { ...h.docs.get(`IotSessions/${start.session_id}`) };
    h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_cria').cantidad = 0;
    h.docs.get('Usuarios/user/Fincas/general/Predios/norte').nombre = 'Otro nombre';
    for (const extra of [{ predio_id: 'sur' }, { tropa_id: 'recria' }, { tropa_id: null }, { lugar_paso: 'Otro' }]) {
        await assert.rejects(h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria', ...extra }), error => error.status === 409);
    }
    const repeated = await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' });
    assert.equal(repeated.command, 'Q');
    assert.equal(repeated.session_id, start.session_id);
    assert.equal(repeated.cantidad_esperada, 12);
    assert.deepEqual(h.docs.get(`IotSessions/${start.session_id}`), original);
    await assert.rejects(h.service.issue('other', {
        command: 'INICIARCONTEO', predio_id: 'norte', request_id: 'f'.repeat(32),
    }), error => error.status === 409);
});

test('request replay and Q/T/R retain the session context and expected count', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' });
    const request = { command: 'INICIARCONTEO', request_id: start.request_id, predio_id: 'norte', tropa_id: 'cria' };
    const replay = await h.service.issue('user', request);
    assert.equal(replay.frame, start.frame);
    assert.equal(replay.cantidad_esperada, 12);
    for (const extra of [{ predio_id: 'sur' }, { tropa_id: 'recria' }]) {
        await assert.rejects(h.service.issue('user', { ...request, ...extra }), error => error.status === 409);
    }
    h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_cria').cantidad = 99;
    for (const command of ['ESTADOCONTEO', 'DETENERCONTEO', 'RESULTADOCONTEO']) {
        for (const extra of [{ predio_id: 'sur' }, { tropa_id: null }, { lugar_paso: 'Otro' }]) {
            await assert.rejects(h.issue(command, start.session_id, extra), error => error.status === 409);
        }
        const ticket = await h.issue(command, start.session_id, { predio_id: 'norte', tropa_id: 'cria', cantidad_esperada: 999 });
        assert.equal(ticket.session_id, start.session_id);
        assert.equal(ticket.cantidad_esperada, 12);
    }
    assert.equal(h.docs.get(`IotSessions/${start.session_id}`).cantidad_esperada, 12);
});

test('dashboard context allows zero while a new count rejects zero', async () => {
    const h = harness();
    h.docs.get('Usuarios/user/Fincas/general/Existencias/norte_cria').cantidad = 0;
    assert.equal((await h.service.getContext('user', 'norte', 'cria')).cantidad_esperada, 0);
    await assert.rejects(h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' }), error => error.status === 400);
});

test('signature, expiry and terminal timestamp guards still reject invalid proofs', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    const proof = h.reply(start, 'RESULT', 30);
    await assert.rejects(h.service.verify('user', proof.replace('|30|', '|31|')), error => error.status === 403);
    const now = Math.floor(Date.now() / 1000);
    for (const [timestamp, completed, status] of [[now - 400, now - 400, 409], [now, now + 10, 400], [now, now - 60, 400]]) {
        const payload = `R1|${start.request_id}|${start.session_id}|RESULT|30|${timestamp}|${completed}`;
        await assert.rejects(h.service.verify('user', `${payload}|${sign(payload)}`), error => error.status === status);
    }
    assert.equal(h.docs.get(`IotSessions/${start.session_id}`).proof, undefined);
    assert.equal((await h.service.verify('user', proof)).proof, proof);
});

test('a verified IDLE replay cannot release a later session', async () => {
    const h = harness();
    const status = await h.issue('ESTADO');
    const idle = h.reply(status, 'IDLE');
    await h.service.verify('user', idle);
    const start = await h.issue('INICIARCONTEO');
    await h.service.verify('user', idle);
    assert.equal(h.docs.get(h.devicePath).session_id, start.session_id);
    assert.ok(h.docs.get(h.devicePath).lease_until > 0);
});

test('expired BLE lease recovers the active session instead of creating another', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' });
    h.docs.get(h.devicePath).lease_until = 0;
    const recovered = await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' });
    assert.equal(recovered.command, 'Q');
    assert.equal(recovered.session_id, start.session_id);
    assert.equal(recovered.cantidad_esperada, 12);
    assert.equal([...h.docs.keys()].filter(path => path.startsWith('IotSessions/')).length, 1);
    assert.ok(h.docs.get(h.devicePath).lease_until > 0);
    assert.equal((await h.service.activeSession('user')).session_id, start.session_id);
});

test('expired lease still rejects starting a different context', async () => {
    const h = harness();
    await h.issue('INICIARCONTEO', undefined, { tropa_id: 'cria' });
    h.docs.get(h.devicePath).lease_until = 0;
    await assert.rejects(
        h.issue('INICIARCONTEO', undefined, { tropa_id: 'recria' }),
        error => error.status === 409,
    );
    await assert.rejects(
        h.service.issue('user', {
            command: 'INICIARCONTEO', predio_id: 'sur', request_id: 'f'.repeat(32),
        }),
        error => error.status === 409,
    );
});

test('active session endpoint returns null after the session is saved', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    assert.equal((await h.service.activeSession('user')).predio_id, 'norte');
    h.docs.get(`IotSessions/${start.session_id}`).saved = true;
    assert.equal(await h.service.activeSession('user'), null);
});

test('legacy sessions without predio do not block or appear as active', async () => {
    const h = harness();
    h.docs.set(`IotSessions/${'a'.repeat(32)}`, {
        uid: 'user', status: 'RUNNING', started_at: new Date(),
    });
    assert.equal(await h.service.activeSession('user'), null);
    const start = await h.issue('INICIARCONTEO');
    assert.equal(start.command, 'S');
    assert.notEqual(start.session_id, 'a'.repeat(32));
});

test('authenticated H IDLE reconciles the observed own session and permits a new count', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    await h.service.verify('user', h.reply(start, 'STARTED'));
    const status = await h.issue('ESTADO');
    await h.service.verify('user', h.reply(status, 'IDLE'));
    assert.equal(h.docs.get(`IotSessions/${start.session_id}`).status, 'IDLE');
    assert.equal(await h.service.activeSession('user'), null);
    const next = await h.issue('INICIARCONTEO');
    assert.equal(next.command, 'S');
    assert.notEqual(next.session_id, start.session_id);
});

test('H IDLE cannot replace an already authenticated final result', async () => {
    const h = harness();
    const start = await h.issue('INICIARCONTEO');
    await h.service.verify('user', h.reply(start, 'STARTED'));
    const status = await h.issue('ESTADO');
    const stop = await h.issue('DETENERCONTEO', start.session_id);
    const final = h.reply(stop, 'STOPPED', 7);
    await h.service.verify('user', final);
    await h.service.verify('user', h.reply(status, 'IDLE'));
    assert.equal(h.docs.get(`IotSessions/${start.session_id}`).proof, final);
    assert.equal(h.docs.get(`IotSessions/${start.session_id}`).status, 'STOPPED');
});
