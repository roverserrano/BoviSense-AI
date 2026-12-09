// Firestore en memoria: sin inicializar Firebase, credenciales ni red.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createFarmService, balanceId, MAX_QUANTITY } = require('../src/services/farmService');
const { createFarmRouter } = require('../src/routes/farmRoutes');

const ROOT = 'Usuarios/user/Fincas/general';
const clone = value => value === undefined ? undefined : structuredClone(value);
const requestId = n => n.toString(16).padStart(32, '0');
const compare = (a, b) => a < b ? -1 : a > b ? 1 : 0;

function harness({ trackQueryChanges = true } = {}) {
    const docs = new Map();
    const versions = new Map();
    const generations = new Map();
    let auto = 0;
    let attempts = 0;
    let failCommit = false;
    const parent = path => path.slice(0, path.lastIndexOf('/'));
    function put(path, data) {
        docs.set(path, clone(data));
        versions.set(path, (versions.get(path) || 0) + 1);
        generations.set(parent(path), (generations.get(parent(path)) || 0) + 1);
    }
    const snapshot = (ref, source = docs) => ({
        ref, id: ref.id, exists: source.has(ref.path), data: () => clone(source.get(ref.path)),
    });
    function query(path, filters = [], orders = [], cursor = null, size = Infinity) {
        const result = {
            path, isQuery: true,
            where: (name, op, value) => { assert.equal(op, '=='); return query(path, [...filters, [name, value]], orders, cursor, size); },
            orderBy: (name, direction) => query(path, filters, [...orders, [typeof name === 'string' ? name : '__name__', direction]], cursor, size),
            startAfter: (...values) => query(path, filters, orders, values, size),
            limit: value => { assert.ok(value <= 101); return query(path, filters, orders, cursor, value); },
            read: source => {
                const field = (doc, name) => name === '__name__' ? doc.id : doc.data()[name];
                let values = [...source.keys()].filter(key => parent(key) === path)
                    .map(key => snapshot(document(key), source))
                    .filter(doc => filters.every(([name, value]) => doc.data()[name] === value));
                const order = (doc, other) => {
                    for (let i = 0; i < orders.length; i++) {
                        const [name, direction] = orders[i];
                        const diff = compare(field(doc, name), other(i, name)) * (direction === 'desc' ? -1 : 1);
                        if (diff) return diff;
                    }
                    return 0;
                };
                values.sort((a, b) => order(a, (_i, name) => field(b, name)));
                if (cursor) values = values.filter(doc => order(doc, i => cursor[i]) > 0);
                const page = values.slice(0, size);
                return { docs: page, empty: !page.length, size: page.length };
            },
            get: async () => result.read(docs),
        };
        return result;
    }
    function collection(path) {
        return { ...query(path), doc: id => document(`${path}/${id === undefined ? `auto-${++auto}` : id}`) };
    }
    function document(path) {
        const ref = {
            path, id: path.split('/').at(-1), collection: name => collection(`${path}/${name}`),
            get: async () => snapshot(ref),
            set: async (data, options) => put(path, options?.merge ? { ...docs.get(path), ...data } : data),
            create: async data => { assert.ok(!docs.has(path)); put(path, data); },
        };
        return ref;
    }
    const db = {
        collection,
        runTransaction: async callback => {
            for (let retry = 0; retry < 50; retry++) {
                attempts++;
                const source = new Map([...docs].map(([path, data]) => [path, clone(data)]));
                const startVersions = new Map(versions);
                const startGenerations = new Map(generations);
                const reads = new Map();
                const queryReads = new Map();
                const writes = [];
                const stage = (kind, ref, data) => writes.push({ kind, ref, data: clone(data) });
                const value = await callback({
                    get: async ref => {
                        assert.equal(writes.length, 0, 'Firestore requiere todas las lecturas antes de escribir');
                        if (ref.isQuery) {
                            if (trackQueryChanges) queryReads.set(ref.path, startGenerations.get(ref.path) || 0);
                            return ref.read(source);
                        }
                        reads.set(ref.path, startVersions.get(ref.path) || 0);
                        return snapshot(ref, source);
                    },
                    create: (ref, data) => stage('create', ref, data),
                    set: (ref, data) => stage('set', ref, data),
                    update: (ref, data) => { assert.ok(Object.keys(data).length); stage('update', ref, data); },
                });
                if ([...reads].some(([path, version]) => (versions.get(path) || 0) !== version)
                    || [...queryReads].some(([path, version]) => (generations.get(path) || 0) !== version)) continue;
                if (failCommit) { failCommit = false; throw new Error('commit unavailable'); }
                for (const { kind, ref } of writes) {
                    assert.ok(kind !== 'create' || !docs.has(ref.path));
                    assert.ok(kind !== 'update' || docs.has(ref.path));
                }
                for (const { kind, ref, data } of writes) put(ref.path, kind === 'update' ? { ...docs.get(ref.path), ...data } : data);
                return value;
            }
            throw new Error('transaction contention');
        },
    };
    const service = createFarmService(db);
    let next = 1;
    const move = (data = {}, uid = 'user') => service.createMovement(uid, {
        request_id: requestId(next++), tipo: 'compra', predio_id: 'p1', tropa_id: 't1', cantidad: 10, ...data,
    });
    const seed = (name, id, data, uid = 'user') => put(`Usuarios/${uid}/Fincas/general/${name}/${id}`, data);
    for (const id of ['p1', 'p2', 'p3']) seed('Predios', id, { nombre: id, archivado: false, fotos: [], max_tropas: 2 });
    for (const id of ['t1', 't2']) seed('Tropas', id, { nombre: id });
    function lease({ predio_id = 'p1', tropa_id = 't1', uid = 'user', expires = 900, ...extra } = {}) {
        const session_id = requestId(9999);
        put(`IotDevices/${process.env.IOT_DEVICE_ID || 'jetson-01'}`, { uid, session_id, lease_until: Math.floor(Date.now() / 1000) + expires });
        put(`IotSessions/${session_id}`, { uid, predio_id, tropa_id, status: 'PENDING', ...extra });
    }
    let registrationId = 50000;
    const plotInput = (data = {}) => ({ nombre: 'Nuevo', municipio: 'Local', superficie_ha: 10,
        request_id: requestId(registrationId++), ganado: { cantidad: 1, nueva_tropa: { nombre: 'Inicial', tipo: data.uso === 'engorda' ? 'engorda' : 'general' } }, ...data });
    const herdInput = (data = {}) => ({ request_id: requestId(registrationId++), ganado: { predio_id: 'p1', cantidad: 1 }, ...data });
    const registerPlot = (data) => service.createPlot('user', plotInput(data));
    const registerHerd = (data) => service.createHerd('user', herdInput(data));
    return { docs, db, service, move, seed, put, lease, plotInput, herdInput, registerPlot, registerHerd, attempts: () => attempts, failCommit: () => { failCommit = true; } };
}

const rejects = (promise, status) => assert.rejects(promise, error => error.status === status);
const stock = (h, predioId = 'p1', tropaId = 't1') => h.docs.get(`${ROOT}/Existencias/${balanceId(predioId, tropaId)}`)?.cantidad || 0;

test('altas exigen hectareas y ganado positivos antes de escribir cualquier documento', async () => {
    const h = harness();
    const before = structuredClone([...h.docs]);
    for (const cantidad of [0, -1, 0.5, '5', null, NaN, Infinity, 1000001]) {
        await rejects(h.registerPlot({ ganado: { cantidad, nueva_tropa: { nombre: 'Nueva' } } }), 400);
        await rejects(h.registerHerd({ nombre: 'Nueva', ganado: { cantidad, predio_id: 'p1' } }), 400);
    }
    for (const superficie_ha of [0, -1, null, '10', NaN, Infinity]) await rejects(h.registerPlot({ superficie_ha }), 400);
    await rejects(h.service.createPlot('user', { nombre: 'Vacio', municipio: 'Local', superficie_ha: 10 }), 400);
    await rejects(h.service.createHerd('user', { nombre: 'Vacia', tipo: 'general' }), 400);
    assert.deepEqual([...h.docs], before);
});

test('alta de predio crea tropa, existencia y movimiento una sola vez aunque se reintente', async () => {
    const h = harness();
    const input = h.plotInput({ ganado: { cantidad: 80, nueva_tropa: { nombre: 'Novillos', tipo: 'general' } } });
    const [a, b] = await Promise.all([h.service.createPlot('user', input), h.service.createPlot('user', input)]);
    assert.deepEqual(a, b);
    assert.equal(stock(h, a.id, a.id), 80);
    assert.equal(h.docs.get(`${ROOT}/Tropas/${a.id}`).nombre, 'Novillos');
    assert.equal([...h.docs.keys()].filter(path => path.startsWith(`${ROOT}/Movimientos/`)).length, 1);
    await rejects(h.service.createPlot('user', { ...input, ganado: { ...input.ganado, cantidad: 81 } }), 409);
    await h.move({ tipo: 'venta', predio_id: a.id, tropa_id: a.id, cantidad: 80 });
    assert.equal(stock(h, a.id, a.id), 0, 'Una salida real puede vaciar el predio');
    await h.service.createPlot('user', input);
    assert.equal(stock(h, a.id, a.id), 0, 'El reintento del alta no repone ganado vendido');
});

test('alta rechazada no deja tropas vacias, predios parciales ni movimientos', async () => {
    const h = harness();
    const before = structuredClone([...h.docs]);
    await rejects(h.registerPlot({ uso: 'rotacion', ganado: { cantidad: 5, nueva_tropa: { nombre: 'Engorda', tipo: 'engorda' } } }), 409);
    await rejects(h.registerHerd({ nombre: 'Nueva', ganado: { cantidad: 5, predio_id: 'missing' } }), 404);
    await rejects(h.service.createHerd('other', h.herdInput({ nombre: 'Ajena' })), 404);
    h.failCommit();
    await assert.rejects(h.registerPlot(), /commit unavailable/);
    assert.deepEqual([...h.docs], before);
});

test('crear tropa exige asignacion compatible, cupos y desbloqueo del conteo', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Rotacion', uso: 'rotacion', max_tropas: 1 });
    await rejects(h.registerHerd({ nombre: 'Engorda', tipo: 'engorda' }), 409);
    const herd = await h.registerHerd({ nombre: 'General' });
    assert.equal(stock(h, 'p1', herd.id), 1);
    await rejects(h.registerHerd({ nombre: 'Segunda' }), 409);
    const locked = harness();
    locked.lease({ tropa_id: null });
    await rejects(locked.registerHerd({ nombre: 'Durante conteo' }), 409);
    assert.equal([...locked.docs.keys()].filter(path => path.startsWith(`${ROOT}/Registros/`)).length, 0);
});

test('alta por seleccion para engorda descuenta del origen y conserva el total', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Rotacion', uso: 'rotacion', max_tropas: 1 });
    await h.move({ cantidad: 80 });
    const input = h.plotInput({ uso: 'engorda', ganado: {
        cantidad: 30, origen_predio_id: 'p1', origen_tropa_id: 't1', nueva_tropa: { nombre: 'Seleccion', tipo: 'engorda' },
    } });
    const plot = await h.service.createPlot('user', input);
    await h.service.createPlot('user', input);
    assert.equal(stock(h), 50);
    assert.equal(stock(h, plot.id, plot.id), 30);
    const filter = await h.service.listMovements('user', { tropa_id: plot.id });
    assert.equal(filter.movimientos.length, 1, 'El historial incluye la tropa de destino');
    await rejects(h.registerHerd({ nombre: 'Retorno', tipo: 'general', ganado: {
        cantidad: 5, predio_id: 'p2', origen_predio_id: plot.id, origen_tropa_id: plot.id,
    } }), 409);
});

test('altas concurrentes no sobreocupan ni crean tropas sin saldo', async () => {
    const h = harness({ trackQueryChanges: false });
    h.seed('Predios', 'p1', { nombre: 'Uno', uso: 'mixto', max_tropas: 1 });
    const before = new Set(h.docs.keys());
    const results = await Promise.allSettled([h.registerHerd({ nombre: 'Uno' }), h.registerHerd({ nombre: 'Dos' })]);
    assert.equal(results.filter(result => result.status === 'fulfilled').length, 1);
    assert.equal(results.filter(result => result.status === 'rejected' && result.reason.status === 409).length, 1);
    const created = [...h.docs.keys()].filter(path => path.startsWith(`${ROOT}/Tropas/`) && !before.has(path));
    assert.equal(created.length, 1);
    const id = created[0].split('/').at(-1);
    assert.equal(stock(h, 'p1', id), 1);
});

test('traslados concurrentes al registrar predios no descuentan dos veces el mismo saldo', async () => {
    const h = harness();
    await h.move({ cantidad: 10 });
    const input = () => h.plotInput({ ganado: { cantidad: 10, tropa_id: 't1', origen_tropa_id: 't1', origen_predio_id: 'p1' } });
    const results = await Promise.allSettled([h.service.createPlot('user', input()), h.service.createPlot('user', input())]);
    assert.equal(results.filter(result => result.status === 'fulfilled').length, 1);
    assert.equal(results.filter(result => result.status === 'rejected' && result.reason.status === 409).length, 1);
    assert.equal(stock(h), 0);
    assert.equal([...h.docs].filter(([path]) => path.startsWith(`${ROOT}/Existencias/`)).reduce((sum, [, row]) => sum + row.cantidad, 0), 10);
});

test('cupos: nuevos predios admiten uno por defecto y solo 1 o 2 son validos', async () => {
    const h = harness();
    const input = { nombre: 'Predio', municipio: 'Local', superficie_ha: 10 };
    assert.equal((await h.registerPlot(input)).max_tropas, 1);
    assert.equal((await h.registerPlot({ ...input, max_tropas: 2 })).max_tropas, 2);
    for (const max_tropas of [null, 0, 3, '2', 1.5, false]) await rejects(h.registerPlot({ ...input, max_tropas }), 400);
});

test('cupos cuentan ids positivos: misma tropa suma, segunda requiere permiso, tercera se rechaza', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Uno', archivado: false, max_tropas: 1 });
    await h.move({ cantidad: 20 });
    await h.move({ cantidad: 1 });
    await rejects(h.move({ tropa_id: 't2', cantidad: 4 }), 409);
    await h.service.updatePlot('user', 'p1', { max_tropas: 2 });
    await h.move({ tropa_id: 't2', cantidad: 4 });
    h.seed('Tropas', 't3', { nombre: 'Otra general' });
    await rejects(h.move({ tropa_id: 't3', cantidad: 2 }), 409);
    await h.move({ tipo: 'venta', cantidad: 21 });
    await h.move({ tropa_id: 't3', cantidad: 2 });
    assert.equal(stock(h), 0);
    assert.equal(stock(h, 'p1', 't2'), 4);
    assert.equal(stock(h, 'p1', 't3'), 2);
    await rejects(h.service.updatePlot('user', 'p1', { max_tropas: 1 }), 409);
    await h.move({ tipo: 'venta', tropa_id: 't2', cantidad: 4 });
    assert.equal((await h.service.updatePlot('user', 'p1', { max_tropas: 1 })).max_tropas, 1);
});

test('todo ingreso valida cupos incluso inicial, nacimiento y correccion positiva', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Uno', archivado: false, max_tropas: 1 });
    await h.move();
    for (const tipo of ['compra', 'inicial', 'nacimiento', 'correccion']) await rejects(h.move({ tipo, tropa_id: 't2', cantidad: 1, motivo: 'Prueba' }), 409);
    assert.equal(stock(h, 'p1', 't2'), 0);
    assert.equal(stock(h), 10);
});

test('traslado completo de un cupo, venta previa y traslado parcial de dos cupos', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Uno', archivado: false, max_tropas: 1 });
    await h.move({ cantidad: 80 });
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p2', cantidad: 30 }), 409);
    await h.move({ tipo: 'venta', cantidad: 30 });
    const transfer = { request_id: requestId(881), tipo: 'traslado', predio_id: 'p1', destino_id: 'p2', tropa_id: 't1', cantidad: 50 };
    await h.service.createMovement('user', transfer);
    await h.service.createMovement('user', transfer);
    assert.equal(stock(h), 0);
    assert.equal(stock(h, 'p2'), 50);
    await h.move({ tipo: 'traslado', predio_id: 'p2', destino_id: 'p3', cantidad: 20 });
    assert.equal(stock(h, 'p2'), 30);
    assert.equal(stock(h, 'p3'), 20);
});

test('traslado valida cupos del destino y la tropa de destino antes de descontar', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Destino', archivado: false, max_tropas: 1 });
    await h.move({ cantidad: 8 });
    await h.move({ predio_id: 'p2', tropa_id: 't2', cantidad: 9 });
    await rejects(h.move({ tipo: 'traslado', predio_id: 'p2', tropa_id: 't2', destino_id: 'p1', cantidad: 9 }), 409);
    assert.equal(stock(h, 'p2', 't2'), 9);
    await h.move({ tipo: 'traslado', predio_id: 'p2', tropa_id: 't2', tropa_destino_id: 't1', destino_id: 'p1', cantidad: 9 });
    assert.equal(stock(h), 17);
    assert.equal(stock(h, 'p2', 't2'), 0);
});

test('legacy sobreocupado conserva saldos y permite retirarlos sin autorizar nuevos ingresos', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Antiguo', archivado: false });
    h.seed('Existencias', balanceId('p1', 't1'), { predio_id: 'p1', tropa_id: 't1', cantidad: 8 });
    h.seed('Existencias', balanceId('p1', 't2'), { predio_id: 'p1', tropa_id: 't2', cantidad: 3 });
    await rejects(h.move({ cantidad: 1 }), 409);
    await h.move({ tipo: 'correccion', cantidad: -2, motivo: 'Ajuste' });
    await h.move({ tipo: 'traslado', destino_id: 'p2', tropa_id: 't2', cantidad: 3 });
    assert.equal(stock(h), 6);
    assert.equal(stock(h, 'p2', 't2'), 3);
    await h.move({ tipo: 'venta', cantidad: 6 });
    assert.equal(stock(h), 0);
});

test('concurrencia de tropas distintas serializa el predio aun sin seguimiento de consultas', async () => {
    const h = harness({ trackQueryChanges: false });
    h.seed('Predios', 'p1', { nombre: 'Un cupo', archivado: false, max_tropas: 1 });
    const results = await Promise.allSettled([h.move({ tropa_id: 't1' }), h.move({ tropa_id: 't2' })]);
    assert.equal(results.filter(r => r.status === 'fulfilled').length, 1);
    assert.equal(results.filter(r => r.status === 'rejected' && r.reason.status === 409).length, 1);
    assert.equal(stock(h) + stock(h, 'p1', 't2'), 10);
});

test('reducir cupos compite con ingreso y nunca deja ocupacion excedida', async () => {
    const h = harness({ trackQueryChanges: false });
    await h.move();
    const results = await Promise.allSettled([h.move({ tropa_id: 't2' }), h.service.updatePlot('user', 'p1', { max_tropas: 1 })]);
    assert.equal(results.filter(r => r.status === 'fulfilled').length, 1);
    const plot = h.docs.get(`${ROOT}/Predios/p1`);
    const occupied = [stock(h), stock(h, 'p1', 't2')].filter(n => n > 0).length;
    assert.ok(occupied <= plot.max_tropas);
});

test('finca permite onboarding vacio, guarda nombre y aisla propietarios', async () => {
    const h = harness();
    assert.deepEqual(await h.service.getFarm('user'), { id: 'general', nombre: '' });
    assert.deepEqual(await h.service.updateFarm('user', { nombre: '  Campo  ' }), { id: 'general', nombre: 'Campo' });
    assert.deepEqual(await h.service.getFarm('other'), { id: 'general', nombre: '' });
    await rejects(h.service.updateFarm('user', { nombre: '' }), 400);
    await rejects(h.service.updateFarm('user', { nombre: 'Campo', uid: 'other' }), 400);
    await rejects(h.service.getFarm('../other'), 400);
});

test('predios y tropas: metadatos vigentes y actualizacion parcial', async () => {
    const h = harness();
    const first = await h.registerPlot({ nombre: ' Norte ', municipio: 'Local', superficie_ha: 10 });
    assert.equal(Object.hasOwn(first, 'fotos'), false);
    assert.equal(first.archivado, false);
    assert.equal(first.uso, 'mixto');
    assert.equal(Object.hasOwn(first, 'latitud'), false);
    const metadata = {
        nombre: 'Sur', municipio: 'Trinidad', superficie_ha: 123.5, uso: 'engorda', departamento: 'Beni',
        comunidad: 'Palmar', observaciones: 'Agua disponible',
    };
    const plot = await h.registerPlot(metadata);
    assert.deepEqual(plot, { id: plot.id, ...metadata, archivado: false, max_tropas: 1 });
    const updated = await h.service.updatePlot('user', plot.id, { municipio: 'San Javier' });
    assert.equal(updated.municipio, 'San Javier');
    assert.equal(updated.superficie_ha, metadata.superficie_ha);
    assert.equal(Object.hasOwn(updated, 'fotos'), false);
    assert.deepEqual(await h.service.updatePlot('user', plot.id, {}), updated);
    assert.ok((await h.service.listPlots('user')).some(item => item.id === plot.id));
    assert.deepEqual(await h.service.listPlots('other'), []);
    const herd = await h.registerHerd({ nombre: ' Novillos ' });
    assert.deepEqual(herd, { id: herd.id, nombre: 'Novillos', tipo: 'general' });
    assert.ok((await h.service.listHerds('user')).some(item => item.id === herd.id));
    assert.deepEqual(await h.service.listHerds('other'), []);
    await rejects(h.service.updatePlot('other', plot.id, { nombre: 'Ajeno' }), 404);
    await rejects(h.service.updatePlot('user', 'missing', { nombre: 'Ajeno' }), 404);
});

test('validacion de predios rechaza formatos, coordenadas, fotos, campos extra y archivado directo', async () => {
    const h = harness();
    const invalid = [null, [], {}, { nombre: 'x\n' }, { nombre: 'x'.repeat(121) },
        ...[{ uso: 'otro' }, { municipio: '' }, { superficie_ha: 0 }, { superficie_ha: null }, { superficie_ha: -1 }, { superficie_ha: '12' }, { superficie_ha: Infinity },
            { latitud: 91 }, { longitud: -181 }, { latitud: NaN }, { fotos: null }, { fotos: 'x' },
            { fotos: ['file:///etc/passwd'] }, { fotos: [42] }, { fotos: Array(21).fill('https://x.org') },
            { fotos: ['no-url'] }, { archivado: true }, { archivado: 'false' }, { saldo: 30 },
        ].map(data => ({ nombre: 'Campo', municipio: 'Local', superficie_ha: 10, ...data }))];
    for (const data of invalid) {
        const input = data && !Array.isArray(data) ? { request_id: requestId(999), ganado: { cantidad: 1, nueva_tropa: { nombre: 'Nueva' } }, ...data } : data;
        await rejects(h.service.createPlot('user', input), 400);
    }
    for (const data of [null, {}, { nombre: 'x', propietario: 'other' }]) await rejects(h.service.createHerd('user', data), 400);
    await rejects(h.service.updatePlot('user', 'p1', { archivado: true }), 400);
});

test('los campos retirados se rechazan y los datos heredados se conservan sin publicarse', async () => {
    const h = harness();
    const retired = { latitud: 0, longitud: 0, referencia: 'Camino', fotos: [] };
    h.seed('Predios', 'legacy', { nombre: 'Anterior', municipio: 'Local', superficie_ha: 12,
        uso: 'mixto', archivado: false, max_tropas: 1, ...retired });
    const assertPublic = plot => {
        assert.equal(plot.nombre, 'Anterior');
        for (const key of Object.keys(retired)) assert.equal(Object.hasOwn(plot, key), false);
    };
    assertPublic(await h.service.getPlot('user', 'legacy'));
    assertPublic((await h.service.listPlots('user')).find(plot => plot.id === 'legacy'));
    assertPublic(await h.service.updatePlot('user', 'legacy', { observaciones: 'Actualizado' }));
    assertPublic(await h.service.archivePlot('user', 'legacy'));
    const stored = h.docs.get('Usuarios/user/Fincas/general/Predios/legacy');
    for (const [key, value] of Object.entries(retired)) assert.deepEqual(stored[key], value);
    for (const [key, value] of Object.entries(retired)) {
        await rejects(h.service.createPlot('user', { nombre: 'Nuevo', municipio: 'Local', superficie_ha: 10, [key]: value }), 400);
        await rejects(h.service.updatePlot('user', 'p1', { [key]: value }), 400);
    }
});

test('todos los movimientos aplican deltas exactos y el traslado conserva la suma', async () => {
    const h = harness();
    const initial = await h.move({ tipo: 'inicial', cantidad: 100 });
    assert.equal(initial.id, initial.request_id);
    assert.equal(initial.payload_hash, undefined);
    assert.ok(Number.isFinite(Date.parse(initial.fecha)));
    await h.move({ tipo: 'compra', cantidad: 10 });
    await h.move({ tipo: 'nacimiento', cantidad: 2 });
    await h.move({ tipo: 'venta', cantidad: 3 });
    await h.move({ tipo: 'baja', cantidad: 1 });
    await h.move({ tipo: 'correccion', cantidad: -8, motivo: 'Ajuste documentado' });
    await h.move({ tipo: 'correccion', cantidad: 5, motivo: 'Ingreso omitido' });
    assert.equal(stock(h), 105);
    await h.move({ tipo: 'traslado', destino_id: 'p2', cantidad: 40 });
    assert.equal(stock(h), 65);
    assert.equal(stock(h, 'p2'), 40);
    assert.equal(stock(h) + stock(h, 'p2'), 105);
    assert.deepEqual(await h.service.listBalances('user'), [
        { predio_id: 'p1', tropa_id: 't1', cantidad: 65 },
        { predio_id: 'p2', tropa_id: 't1', cantidad: 40 },
    ]);
    assert.equal((await h.service.listMovements('user')).movimientos.length, 8);
    assert.deepEqual(await h.service.listBalances('other'), []);
});

test('idempotencia compara hash canonico, no reaplica saldos y acepta reintento tras archivar', async () => {
    const h = harness();
    const input = { request_id: requestId(77), tipo: 'compra', predio_id: 'p1', tropa_id: 't1', cantidad: 10 };
    const first = await h.service.createMovement('user', input);
    const replay = await h.service.createMovement('user', { motivo: ' ', ...input }).catch(error => error);
    assert.equal(replay.status, 400); // Un texto presente pero solo de espacios es invalido.
    assert.deepEqual(await h.service.createMovement('user', { cantidad: 10, ...input, motivo: '' }), first);
    assert.equal(stock(h), 10);
    for (const changed of [{ cantidad: 11 }, { tipo: 'nacimiento' }, { predio_id: 'p2' }, { tropa_id: 't2' }, { motivo: 'Otro' }]) {
        await rejects(h.service.createMovement('user', { ...input, ...changed }), 409);
    }
    await h.move({ tipo: 'venta', cantidad: 10 });
    await h.service.archivePlot('user', 'p1');
    h.lease();
    assert.deepEqual(await h.service.createMovement('user', input), first);
    assert.equal(stock(h), 0);
    assert.match(h.docs.get(`${ROOT}/Movimientos/${input.request_id}`).payload_hash, /^[0-9a-f]{64}$/);
});

test('validacion de movimientos no admite ceros, decimales, cantidades inseguras ni destinos invalidos', async () => {
    const h = harness();
    for (const cantidad of [0, -1, 0.1, '10', NaN, Infinity, MAX_QUANTITY + 1, Number.MAX_SAFE_INTEGER + 1]) {
        await rejects(h.move({ cantidad }), 400);
    }
    for (const data of [
        { tipo: 'otro' }, { request_id: 'A'.repeat(32) }, { request_id: 'a'.repeat(31) },
        { predio_id: '../p1' }, { tropa_id: 'x/y' }, { tipo: 'traslado' },
        { tipo: 'traslado', destino_id: 'p1' }, { destino_id: 'p2' },
        { tipo: 'correccion', cantidad: 0, motivo: 'Ajuste' }, { tipo: 'correccion', cantidad: -1 },
        { tipo: 'correccion', cantidad: -MAX_QUANTITY - 1, motivo: 'Ajuste' },
        { saldo: 100 }, { motivo: 'x'.repeat(1001) },
    ]) await rejects(h.move(data), 400);
    await rejects(h.service.createMovement('user', null), 400);
    assert.equal(h.docs.size, 5);
});

test('rechaza referencias ajenas o inexistentes y ambos extremos archivados', async () => {
    const h = harness();
    await rejects(h.move({ predio_id: 'missing' }), 404);
    await rejects(h.move({ tropa_id: 'missing' }), 404);
    await rejects(h.move({}, 'other'), 404);
    await rejects(h.move({ tipo: 'traslado', destino_id: 'missing' }), 404);
    await h.move();
    await h.service.archivePlot('user', 'p2');
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p2', cantidad: 1 }), 409);
    await rejects(h.move({ predio_id: 'p2' }), 409);
    await rejects(h.service.updatePlot('user', 'p2', { nombre: 'Renombrar' }), 409);
    assert.equal(stock(h), 10);
});

test('inicial es unico incluso con saldo cero; cantidades y saldos respetan sus limites', async () => {
    const h = harness();
    await rejects(h.move({ tipo: 'venta' }), 409);
    await rejects(h.move({ tipo: 'correccion', cantidad: -1, motivo: 'Ajuste' }), 409);
    await h.move({ tipo: 'inicial', cantidad: MAX_QUANTITY });
    await rejects(h.move({ cantidad: 1 }), 409);
    await rejects(h.move({ tipo: 'correccion', cantidad: 1, motivo: 'Ajuste' }), 409);
    await h.move({ tipo: 'venta', cantidad: MAX_QUANTITY });
    await rejects(h.move({ tipo: 'inicial' }), 409);
    assert.equal(stock(h), 0);
});

test('traslados insuficientes o con destino lleno no escriben parcialmente', async () => {
    const h = harness();
    await h.move({ cantidad: 10 });
    await h.move({ predio_id: 'p2', cantidad: MAX_QUANTITY });
    const before = clone([...h.docs]);
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p3', cantidad: 11 }), 409);
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p2', cantidad: 1 }), 409);
    assert.deepEqual([...h.docs], before);
    h.failCommit();
    await assert.rejects(h.move({ tipo: 'traslado', destino_id: 'p3', cantidad: 1 }), /commit unavailable/);
    assert.deepEqual([...h.docs], before);
});

test('detecta existencias persistidas corruptas sin redondearlas ni modificarlas', async () => {
    for (const corrupt of [{ cantidad: -1 }, { cantidad: 1.5 }, { cantidad: '5' }, { cantidad: MAX_QUANTITY + 1 }, { tropa_id: 'other' }]) {
        const h = harness();
        h.seed('Existencias', balanceId('p1', 't1'), { predio_id: 'p1', tropa_id: 't1', cantidad: 0, ...corrupt });
        await rejects(h.move(), 409);
    }
    assert.equal(balanceId('norte', 'cria'), 'norte_cria');
});

test('usa el esquema compuesto IoT existente y no permite inicializar una existencia previa', async () => {
    const h = harness();
    h.seed('Existencias', 'p1_t1', { predio_id: 'p1', tropa_id: 't1', cantidad: 12 });
    await rejects(h.move({ tipo: 'inicial', cantidad: 30 }), 409);
    await h.move({ cantidad: 3 });
    assert.equal(stock(h), 15);
    assert.equal(h.docs.get(`${ROOT}/Existencias/p1_t1`).cantidad, 15);
    assert.equal((await h.service.listBalances('user')).length, 1);
});

test('rechaza colisiones del id compuesto sin sobrescribir otra existencia', async () => {
    const h = harness();
    h.seed('Predios', 'p_q', { nombre: 'PQ', archivado: false });
    h.seed('Tropas', 'q_t', { nombre: 'QT' });
    h.seed('Predios', 'p', { nombre: 'P', archivado: false });
    h.seed('Tropas', 't', { nombre: 'T' });
    await h.move({ predio_id: 'p_q', tropa_id: 't', cantidad: 5 });
    const before = clone(h.docs.get(`${ROOT}/Existencias/p_q_t`));
    await rejects(h.move({ predio_id: 'p', tropa_id: 'q_t', tipo: 'inicial' }), 409);
    assert.deepEqual(h.docs.get(`${ROOT}/Existencias/p_q_t`), before);
});

test('lease de tropa bloquea origen, destino y archivo; permite otros predios o tropas', async () => {
    const h = harness();
    await h.move();
    h.lease();
    await rejects(h.move(), 409);
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p2', cantidad: 1 }), 409);
    await h.move({ predio_id: 'p2', cantidad: 20 });
    await rejects(h.move({ predio_id: 'p2', tipo: 'traslado', destino_id: 'p1', cantidad: 1 }), 409);
    await h.move({ tropa_id: 't2', cantidad: 5 });
    h.lease({ predio_id: 'p3' });
    await rejects(h.service.archivePlot('user', 'p3'), 409);
    await h.service.archivePlot('user', 'p2').then(() => assert.fail('saldo no cero'), error => assert.equal(error.status, 409));
});

test('conteo de todo un predio (tropa_id null) bloquea ambas tropas pero no otro predio', async () => {
    const h = harness();
    h.lease({ tropa_id: null });
    await rejects(h.move({ tropa_id: 't1' }), 409);
    await rejects(h.move({ tropa_id: 't2' }), 409);
    await rejects(h.service.archivePlot('user', 'p1'), 409);
    await h.move({ predio_id: 'p2' });
    await h.move({ predio_id: 'p2', tropa_id: 't2' });
    await rejects(h.move({ predio_id: 'p2', tipo: 'traslado', destino_id: 'p1', tropa_id: 't2', cantidad: 1 }), 409);
    assert.equal(stock(h, 'p2'), 10);
    assert.equal(stock(h, 'p2', 't2'), 10);
    await h.service.archivePlot('user', 'p3');
});

test('una sesion activa bloquea aunque el lease BLE expire; terminal o ajena no bloquea', async () => {
    const h = harness();
    // El lease es solo una reserva temporal del equipo: la sesion persistida
    // sigue bloqueando el inventario afectado tras una desconexion.
    h.lease({ expires: -1 });
    await rejects(h.move(), 409);
    await h.move({ predio_id: 'p2' });
    h.put(`IotSessions/${requestId(9999)}`, {
        uid: 'user', predio_id: 'p1', tropa_id: 't1', status: 'STOPPED',
    });
    await h.move();
    // Sesiones de otro usuario o terminales no bloquean.
    h.lease({ uid: 'other' });
    await h.move();
    h.lease({ predio_id: null });
    await rejects(h.move({ predio_id: 'p3' }), 409);
    h.lease();
    h.put(`IotSessions/${requestId(9999)}`, { uid: 'other', predio_id: 'p1', tropa_id: 't1', status: 'PENDING' });
    await rejects(h.move(), 409);
    h.put(`IotDevices/${process.env.IOT_DEVICE_ID || 'jetson-01'}`, { uid: 'user', lease_until: Math.floor(Date.now() / 1000) + 900 });
    await rejects(h.move(), 409);
    assert.equal(stock(h) + stock(h, 'p2'), 30);
});

test('una sesion legacy sin predio no bloquea movimientos del modelo nuevo', async () => {
    const h = harness();
    h.put(`IotSessions/${requestId(9999)}`, {
        uid: 'user', status: 'RUNNING', started_at: new Date(),
    });
    await h.move();
    assert.equal(stock(h), 10);
});

test('archivar requiere cero en todas las tropas, conserva historial y es repetible', async () => {
    const h = harness();
    await h.move({ tropa_id: 't2', cantidad: 5 });
    await rejects(h.service.archivePlot('user', 'p1'), 409);
    await h.move({ tropa_id: 't2', tipo: 'venta', cantidad: 5 });
    const first = await h.service.archivePlot('user', 'p1');
    assert.equal(first.archivado, true);
    assert.deepEqual(await h.service.archivePlot('user', 'p1'), first);
    assert.equal((await h.service.listMovements('user')).movimientos.length, 2);
    assert.equal((await h.service.listBalances('user'))[0].cantidad, 0);
    await rejects(h.service.archivePlot('other', 'p1'), 404);
});

test('concurrencia: reintentos con mismo id registran exactamente un movimiento', async () => {
    const h = harness();
    const payload = { request_id: requestId(222), tipo: 'compra', predio_id: 'p1', tropa_id: 't1', cantidad: 10 };
    const results = await Promise.all(Array.from({ length: 8 }, () => h.service.createMovement('user', payload)));
    assert.ok(h.attempts() > 8, 'El doble debe reproducir y reintentar conflictos');
    for (const result of results) assert.deepEqual(result, results[0]);
    assert.equal(stock(h), 10);
    assert.equal((await h.service.listMovements('user')).movimientos.length, 1);
});

test('concurrencia: ventas simultaneas y reutilizacion de id no sobregiran ni pierden sumas', async () => {
    const h = harness();
    await h.move({ cantidad: 10 });
    const results = await Promise.allSettled(Array.from({ length: 3 }, () => h.move({ tipo: 'venta', cantidad: 6 })));
    assert.equal(results.filter(result => result.status === 'fulfilled').length, 1);
    assert.equal(stock(h), 4);
    const mixed = await Promise.allSettled([h.move({ request_id: requestId(900), cantidad: 2 }), h.move({ request_id: requestId(900), cantidad: 3 })]);
    assert.equal(mixed.filter(result => result.status === 'fulfilled').length, 1);
    assert.equal(mixed.find(result => result.status === 'rejected').reason.status, 409);
    const more = await Promise.all(Array.from({ length: 5 }, () => h.move({ cantidad: 1 })));
    assert.equal(stock(h), 4 + mixed.find(result => result.status === 'fulfilled').value.cantidad + more.length);
});

test('concurrencia: archivar y comprar no pueden dejar saldo en un predio archivado', async () => {
    const h = harness();
    const results = await Promise.allSettled([h.service.archivePlot('user', 'p1'), h.move()]);
    assert.equal(results.filter(result => result.status === 'fulfilled').length, 1);
    const archived = h.docs.get(`${ROOT}/Predios/p1`).archivado;
    assert.ok(archived ? stock(h) === 0 : stock(h) === 10);
});

test('concurrencia: iniciar lease y movimiento fuerza relectura del dispositivo', async () => {
    const h = harness();
    const pending = h.move();
    h.lease({ tropa_id: null });
    await rejects(pending, 409);
    assert.equal(stock(h), 0);
});

test('movimientos pagina por fecha e id sin omisiones cuando las fechas coinciden', async () => {
    const h = harness();
    const date = new Date('2026-11-05T12:00:00.000Z');
    for (let i = 1; i <= 7; i++) h.seed('Movimientos', requestId(i), { request_id: requestId(i), fecha: date, tipo: 'compra', payload_hash: 'secret' });
    const ids = [];
    let cursor;
    do {
        const page = await h.service.listMovements('user', { limit: '2', ...(cursor ? { cursor } : {}) });
        assert.ok(page.movimientos.length <= 2);
        assert.ok(page.movimientos.every(item => !Object.hasOwn(item, 'payload_hash')));
        ids.push(...page.movimientos.map(item => item.id));
        cursor = page.next_cursor;
    } while (cursor);
    assert.deepEqual(ids, [7, 6, 5, 4, 3, 2, 1].map(requestId));
    assert.deepEqual(await h.service.listMovements('other'), { movimientos: [], next_cursor: null });
    for (const limit of [0, -1, 101, 'abc', [], 1.5]) await rejects(h.service.listMovements('user', { limit }), 400);
    for (const cursor of ['', '!', 'a'.repeat(513), Buffer.from('["bad","id"]').toString('base64url')]) {
        await rejects(h.service.listMovements('user', { cursor }), 400);
    }
});

function request(router, method, url, body, uid = 'user') {
    const parsed = new URL(url, 'http://local');
    return new Promise((resolve, reject) => {
        const req = { method, url, body, user: { uid }, query: Object.fromEntries(parsed.searchParams) };
        const res = { statusCode: 200, status(code) { this.statusCode = code; return this; }, json(data) { resolve({ status: this.statusCode, body: data }); return this; } };
        router.handle(req, res, error => reject(error || new Error('Ruta no encontrada')));
    });
}

test('tipo de tropa y uso del predio: general, engorda y mixto', async () => {
    const h = harness();
    for (const [id, uso] of [['rot', 'rotacion'], ['eng', 'engorda'], ['mix', 'mixto']]) {
        h.seed('Predios', id, { nombre: id, archivado: false, uso, max_tropas: 2 });
    }
    h.seed('Tropas', 'general', { nombre: 'General', tipo: 'general' });
    h.seed('Tropas', 'engorda', { nombre: 'Engorda', tipo: 'engorda' });

    await rejects(h.move({ predio_id: 'eng', tropa_id: 'general', cantidad: 1 }), 409);
    await h.move({ predio_id: 'eng', tropa_id: 'engorda', tipo: 'inicial', cantidad: 2 });
    await rejects(h.move({ predio_id: 'rot', tropa_id: 'engorda', tipo: 'inicial', cantidad: 1 }), 409);
    await h.move({ predio_id: 'rot', tropa_id: 'general', cantidad: 3 });
    await h.move({ predio_id: 'mix', tropa_id: 'general', cantidad: 4 });
    await h.move({ predio_id: 'mix', tropa_id: 'engorda', tipo: 'inicial', cantidad: 5 });
    assert.equal(stock(h, 'eng', 'engorda'), 2);
    assert.equal(stock(h, 'rot', 'general'), 3);
    assert.equal(stock(h, 'mix', 'general'), 4);
    assert.equal(stock(h, 'mix', 'engorda'), 5);
});

test('engorda rechaza compras y nacimientos sin alterar existencias ni historial', async () => {
    const h = harness();
    h.seed('Tropas', 'engorda', { nombre: 'Engorda', tipo: 'engorda' });
    await h.move({ tropa_id: 'engorda', tipo: 'inicial', cantidad: 12 });
    for (const tipo of ['compra', 'nacimiento']) {
        await assert.rejects(h.move({ tropa_id: 'engorda', tipo, cantidad: 3 }),
            error => error.status === 409 && /no admiten compras ni nacimientos/.test(error.message));
    }
    assert.equal(stock(h, 'p1', 'engorda'), 12);
    assert.equal((await h.service.listMovements('user')).movimientos.length, 1);
    // General conserva ambas operaciones.
    await h.move({ tipo: 'compra', cantidad: 3 });
    await h.move({ tipo: 'nacimiento', cantidad: 2 });
    assert.equal(stock(h), 5);
});

test('seleccion parcial general a engorda desde un cupo conserva remanente y es idempotente', async () => {
    const h = harness();
    h.seed('Predios', 'p1', { nombre: 'Origen', uso: 'rotacion', archivado: false, max_tropas: 1 });
    h.seed('Predios', 'p2', { nombre: 'Engorda', uso: 'engorda', archivado: false, max_tropas: 1 });
    h.seed('Tropas', 'engorda', { nombre: 'Engorda', tipo: 'engorda' });
    await h.move({ cantidad: 80 });
    const selection = { request_id: requestId(888), tipo: 'traslado', predio_id: 'p1', destino_id: 'p2',
        tropa_id: 't1', tropa_destino_id: 'engorda', cantidad: 30 };
    await h.service.createMovement('user', selection);
    await h.service.createMovement('user', selection);
    assert.equal(stock(h), 50);
    assert.equal(stock(h, 'p2', 'engorda'), 30);
    assert.equal((await h.service.listMovements('user')).movimientos.length, 2);
    await rejects(h.move({ ...selection, request_id: requestId(889), cantidad: 51 }), 409);
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p1', cantidad: 5 }), 400);
    await rejects(h.move({ tipo: 'traslado', destino_id: 'p3', cantidad: 5 }), 409);
    h.seed('Tropas', 'engorda2', { nombre: 'Otra engorda', tipo: 'engorda' });
    await rejects(h.move({ ...selection, request_id: requestId(890), tropa_destino_id: 'engorda2', cantidad: 5 }), 409);
    assert.equal(stock(h) + stock(h, 'p2', 'engorda'), 80);
});

test('traslado general a engorda cambia de tropa; el retorno está prohibido', async () => {
    const h = harness();
    for (const [id, uso] of [['rot', 'rotacion'], ['eng', 'engorda'], ['mix', 'mixto']]) {
        h.seed('Predios', id, { nombre: id, archivado: false, uso, max_tropas: 2 });
    }
    h.seed('Tropas', 'general', { nombre: 'General', tipo: 'general' });
    h.seed('Tropas', 'engorda', { nombre: 'Engorda', tipo: 'engorda' });
    await h.move({ predio_id: 'rot', tropa_id: 'general', tipo: 'inicial', cantidad: 10 });
    const moved = await h.move({
        predio_id: 'rot', destino_id: 'eng', tropa_id: 'general',
        tropa_destino_id: 'engorda', tipo: 'traslado', cantidad: 4,
    });
    assert.equal(moved.tropa_id, 'general');
    assert.equal(moved.tropa_destino_id, 'engorda');
    assert.equal(moved.tropa_origen_tipo, 'general');
    assert.equal(moved.tropa_destino_tipo, 'engorda');
    assert.equal(stock(h, 'rot', 'general'), 6);
    assert.equal(stock(h, 'eng', 'engorda'), 4);
    // La misma tropa no puede ir a un predio de engorda.
    await rejects(h.move({
        predio_id: 'rot', destino_id: 'eng', tropa_id: 'general',
        tipo: 'traslado', cantidad: 1,
    }), 409);
    // Engorda no puede volver a una tropa general.
    await rejects(h.move({
        predio_id: 'eng', destino_id: 'mix', tropa_id: 'engorda',
        tropa_destino_id: 'general', tipo: 'traslado', cantidad: 1,
    }), 409);
    // General a engorda sí puede ir a mixto con tropa de engorda.
    await h.move({
        predio_id: 'rot', destino_id: 'mix', tropa_id: 'general',
        tropa_destino_id: 'engorda', tipo: 'traslado', cantidad: 1,
    });
    assert.equal(stock(h, 'mix', 'engorda'), 1);
});

test('cambiar uso de predio o tipo de tropa exige existencias compatibles', async () => {
    const h = harness();
    h.seed('Predios', 'mix', { nombre: 'Mixto', archivado: false, uso: 'mixto' });
    h.seed('Predios', 'rot', { nombre: 'Rotacion', archivado: false, uso: 'rotacion' });
    h.seed('Tropas', 'general', { nombre: 'General', tipo: 'general' });
    h.seed('Tropas', 'engorda', { nombre: 'Engorda', tipo: 'engorda' });
    await h.move({ predio_id: 'mix', tropa_id: 'general', tipo: 'inicial', cantidad: 5 });
    await h.move({ predio_id: 'rot', tropa_id: 'general', tipo: 'inicial', cantidad: 3 });
    await rejects(h.service.updatePlot('user', 'mix', { uso: 'engorda' }), 409);
    await rejects(h.service.updateHerd('user', 'general', { tipo: 'engorda' }), 409);
    await h.move({ predio_id: 'mix', tropa_id: 'general', tipo: 'venta', cantidad: 5 });
    await h.move({ predio_id: 'rot', tropa_id: 'general', tipo: 'venta', cantidad: 3 });
    assert.equal((await h.service.updateHerd('user', 'general', { tipo: 'engorda' })).tipo, 'engorda');
    assert.equal((await h.service.updatePlot('user', 'mix', { uso: 'engorda' })).uso, 'engorda');
    assert.equal((await h.registerHerd({ nombre: 'Sin tipo' })).tipo, 'general');
    await rejects(h.service.createHerd('user', { nombre: 'Malo', tipo: 'otro' }), 400);
});

test('las salidas y correcciones negativas permiten retirar existencias heredadas incompatibles', async () => {
    const h = harness();
    h.seed('Predios', 'eng', { nombre: 'Engorda', archivado: false, uso: 'engorda' });
    h.seed('Tropas', 'general', { nombre: 'General', tipo: 'general' });
    h.seed('Existencias', balanceId('eng', 'general'), {
        predio_id: 'eng', tropa_id: 'general', cantidad: 7,
    });
    await h.move({ predio_id: 'eng', tropa_id: 'general', tipo: 'venta', cantidad: 2 });
    await h.move({ predio_id: 'eng', tropa_id: 'general', tipo: 'correccion', cantidad: -1, motivo: 'Ajuste' });
    assert.equal(stock(h, 'eng', 'general'), 4);
});

test('consulta un predio propio y filtra movimientos por origen o destino con paginación', async () => {
    const h = harness();
    const date = new Date('2026-11-05T12:00:00.000Z');
    h.seed('Movimientos', requestId(1), { fecha: date, predio_id: 'p1', tropa_id: 't1', tipo: 'compra' });
    h.seed('Movimientos', requestId(2), { fecha: date, predio_id: 'p2', destino_id: 'p3', tropa_id: 't1', tipo: 'traslado' });
    h.seed('Movimientos', requestId(3), { fecha: date, predio_id: 'p3', destino_id: 'p2', tropa_id: 't2', tipo: 'traslado' });
    h.seed('Movimientos', requestId(4), { fecha: date, predio_id: 'p2', tropa_id: 't2', tipo: 'venta' });
    h.seed('Movimientos', requestId(5), { fecha: date, predio_id: 'p1', tropa_id: 't2', tipo: 'compra' });
    const page = await h.service.listMovements('user', { predio_id: 'p2', limit: '2' });
    assert.deepEqual(page.movimientos.map(item => item.id), [requestId(4), requestId(3)]);
    const second = await h.service.listMovements('user', { predio_id: 'p2', limit: '2', cursor: page.next_cursor });
    assert.deepEqual(second.movimientos.map(item => item.id), [requestId(2)]);
    assert.equal(second.next_cursor, null);
    const herd = await h.service.listMovements('user', { tropa_id: 't2', limit: '50' });
    assert.deepEqual(herd.movimientos.map(item => item.id), [requestId(5), requestId(4), requestId(3)]);
    const plot = await h.service.getPlot('user', 'p1');
    assert.equal(plot.id, 'p1');
    assert.equal(plot.nombre, 'p1');
    await rejects(h.service.getPlot('user', 'missing'), 404);
    await rejects(h.service.getPlot('other', 'p1'), 404);
});

test('router cumple rutas, wrappers y status; GET movimientos entrega envelope plano paginado', async () => {
    const h = harness();
    const router = createFarmRouter(h.service);
    assert.deepEqual(await request(router, 'GET', '/finca'), { status: 200, body: { finca: { id: 'general', nombre: '' } } });
    assert.deepEqual((await request(router, 'PUT', '/finca', { nombre: 'Campo' })).body, { finca: { id: 'general', nombre: 'Campo' } });
    const plot = await request(router, 'POST', '/predios', h.plotInput());
    assert.equal(plot.status, 201);
    const id = plot.body.predio.id;
    assert.equal(Object.hasOwn(plot.body.predio, 'fotos'), false);
    assert.equal((await request(router, 'PUT', `/predios/${id}`, { nombre: 'Editado' })).body.predio.nombre, 'Editado');
    assert.equal((await request(router, 'POST', `/predios/${id}/archivar`)).status, 409);
    await h.move({ tipo: 'venta', predio_id: id, tropa_id: id, cantidad: 1 });
    assert.equal((await request(router, 'POST', `/predios/${id}/archivar`)).body.predio.archivado, true);
    assert.ok(Array.isArray((await request(router, 'GET', '/predios')).body.predios));
    assert.equal((await request(router, 'POST', '/tropas', h.herdInput({ nombre: 'Nueva' }))).status, 201);
    assert.ok(Array.isArray((await request(router, 'GET', '/tropas')).body.tropas));
    assert.ok(Array.isArray((await request(router, 'GET', '/existencias')).body.existencias));
    for (const path of h.docs.keys()) if (path.startsWith(`${ROOT}/Movimientos/`)) h.docs.delete(path);
    const movement = await request(router, 'POST', '/movimientos', { request_id: requestId(1), tipo: 'compra', predio_id: 'p1', tropa_id: 't1', cantidad: 3 });
    assert.equal(movement.status, 201);
    assert.equal(movement.body.movimiento.cantidad, 3);
    await h.move({ request_id: requestId(2) });
    const page = await request(router, 'GET', '/movimientos?limit=1');
    assert.equal(page.status, 200);
    assert.equal(page.body.movimientos.length, 1);
    assert.equal(typeof page.body.next_cursor, 'string');
    const second = await request(router, 'GET', `/movimientos?limit=1&cursor=${page.body.next_cursor}`);
    assert.equal(second.body.movimientos.length, 1);
    assert.equal(second.body.next_cursor, null);
    assert.notEqual(second.body.movimientos[0].id, page.body.movimientos[0].id);
    assert.deepEqual((await request(router, 'GET', '/movimientos', undefined, 'other')).body, { movimientos: [], next_cursor: null });
});

test('router usa req.user.uid y respondError sin exponer errores internos', async () => {
    const calls = [];
    const router = createFarmRouter({
        updateFarm: async (...args) => { calls.push(args); throw new Error('secret backend detail'); },
        createMovement: async () => { throw Object.assign(new Error('Saldo insuficiente'), { status: 409 }); },
    });
    const result = await request(router, 'PUT', '/finca', { nombre: 'X', uid: 'intruder' }, 'owner');
    assert.equal(result.status, 503);
    assert.doesNotMatch(result.body.message, /secret/);
    assert.equal(calls[0][0], 'owner');
    const real = createFarmRouter(harness().service);
    assert.equal((await request(real, 'POST', '/movimientos', {})).status, 400);
    assert.equal((await request(real, 'PUT', '/predios/absent', { nombre: 'X' })).status, 404);
    assert.equal((await request(real, 'GET', '/movimientos?limit=101')).status, 400);
});
