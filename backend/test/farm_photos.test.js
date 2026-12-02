const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { Readable } = require('node:stream');
const { EventEmitter } = require('node:events');
const sharp = require('sharp');
const { createFarmPhotoRouter } = require('../src/routes/farmPhotoRoutes');

const oldBucket = process.env.FIREBASE_STORAGE_BUCKET;
const base = 'Usuarios/owner/Fincas/general/Predios/field';
const photos = `${base}/Fotos`;
let jpeg;
let png;
before(async () => {
    process.env.FIREBASE_STORAGE_BUCKET = 'local-test-only';
    jpeg = await sharp({ create: { width: 12, height: 9, channels: 3, background: '#185441' } })
        .jpeg().withMetadata({ orientation: 6 }).toBuffer();
    png = await sharp({ create: { width: 20, height: 10, channels: 4, background: '#ffffff80' } })
        .png().toBuffer();
});
after(() => {
    if (oldBucket === undefined) delete process.env.FIREBASE_STORAGE_BUCKET;
    else process.env.FIREBASE_STORAGE_BUCKET = oldBucket;
});

// A serialized local transaction double also enforces Firestore's rule that
// all reads precede writes. No sockets, Firebase apps or external APIs.
function harness({ decode = sharp } = {}) {
    const docs = new Map([[base, { nombre: 'Campo' }]]);
    const objects = new Map();
    const events = [];
    const faults = {};
    let queue = Promise.resolve();
    let time = Date.now();
    const collection = path => ({
        path,
        doc: id => document(`${path}/${id}`),
        limit: count => ({ path, count, query: true }),
    });
    const document = path => ({ path, id: path.split('/').at(-1), collection: name => collection(`${path}/${name}`) });
    const snapshot = ref => {
        const data = docs.get(ref.path);
        return { id: ref.id, exists: docs.has(ref.path), data: () => data };
    };
    const db = {
        collection,
        runTransaction(callback) {
            const result = queue.then(async () => {
                const writes = [];
                let publishing = false;
                const value = await callback({
                    async get(ref) {
                        assert.equal(writes.length, 0, 'all reads before writes');
                        if (!ref.query) return snapshot(ref);
                        const found = [...docs.keys()].filter(path => path.startsWith(`${ref.path}/`) &&
                            !path.slice(ref.path.length + 1).includes('/')).slice(0, ref.count);
                        return { docs: found.map(path => snapshot(document(path))) };
                    },
                    create(ref, data) {
                        assert.ok(!docs.has(ref.path));
                        writes.push(() => docs.set(ref.path, data));
                    },
                    update(ref, data) {
                        assert.ok(docs.has(ref.path));
                        if (data.estado === 'lista' && faults.publish) throw new Error('publish failed');
                        if (data.estado === 'limpieza' && faults.cleanupClaim) throw new Error('cleanup claim failed');
                        if (data.estado === 'lista') publishing = true;
                        writes.push(() => docs.set(ref.path, { ...docs.get(ref.path), ...data }));
                    },
                    delete(ref) {
                        if (faults.databaseDelete) throw new Error('delete commit failed');
                        writes.push(() => docs.delete(ref.path));
                    },
                });
                writes.forEach(write => write());
                if (publishing && faults.publishCommitted) {
                    faults.publishCommitted = false;
                    throw new Error('publish committed but response lost');
                }
                return value;
            });
            queue = result.catch(() => {});
            return result;
        },
    };
    const bucket = {
        file(path) {
            events.push(['file', path]);
            return {
                async save(bytes, options) {
                    // Storage must never be called before a reservation exists.
                    const id = path.split('/').at(-1).replace(/\.jpg$/, '');
                    assert.equal(docs.get(`${photos}/${id}`).estado, 'subiendo');
                    assert.equal(options.metadata.contentType, 'image/jpeg');
                    assert.equal(options.metadata.cacheControl, 'private, no-store');
                    assert.equal(options.preconditionOpts.ifGenerationMatch, 0);
                    assert.ok(options.timeout > 0 && options.timeout <= 60000);
                    assert.equal(options.public, undefined);
                    if (faults.saveGate) await faults.saveGate;
                    objects.set(path, bytes);
                    // Simulates the ambiguous case where save commits then
                    // the client observes a timeout/error.
                    if (faults.save) throw new Error('upload failed');
                },
                async getSignedUrl(options) {
                    assert.equal(options.version, 'v4');
                    assert.equal(options.action, 'read');
                    assert.ok(options.expires - Date.now() <= 900000);
                    assert.ok(options.expires - Date.now() > 890000);
                    events.push(['sign', path]);
                    if (faults.sign) throw new Error('sign failed');
                    return [`https://storage.example/${path}?signature=local`];
                },
                async delete(options) {
                    assert.equal(options.ignoreNotFound, true);
                    if (faults.storageDelete) throw new Error('storage delete failed');
                    events.push(['delete', path]);
                    objects.delete(path);
                },
            };
        },
    };
    const router = createFarmPhotoRouter(db, {
        decode,
        now: () => time,
        bucketFor(name) { assert.equal(name, 'local-test-only'); return bucket; },
    });

    function request(method = 'GET', path = '/predios/field/fotos', {
        uid = 'owner', body, mime = 'image/jpeg', headers = {},
    } = {}) {
        return new Promise((resolve, reject) => {
            const req = Readable.from(body ? [body] : []);
            Object.assign(req, {
                method, url: path, socket: {},
                headers: { 'content-type': mime, 'content-length': String(body?.length || 0), ...headers },
                user: uid === null ? undefined : { uid },
            });
            const res = new EventEmitter();
            let status = 200;
            const responseHeaders = {};
            Object.assign(res, {
                set(name, value) { responseHeaders[name] = value; return res; },
                status(code) { status = code; return res; },
                json(data) { clearTimeout(timer); resolve({ status, data, headers: responseHeaders }); return res; },
            });
            const timer = setTimeout(() => reject(new Error(`route stalled: ${method} ${path}`)), 3000);
            router.handle(req, res, error => {
                clearTimeout(timer);
                if (error) reject(error);
                else resolve({ status: 404, data: {} });
            });
        });
    }
    return { docs, objects, events, faults, request, advance: millis => { time += millis; } };
}

test('requires authentication before parsing an oversized binary body', async () => {
    const h = harness();
    const result = await h.request('POST', '/predios/field/fotos', { uid: null, body: Buffer.alloc(6 * 1024 * 1024) });
    assert.equal(result.status, 401);
    assert.equal(h.events.length, 0);
});

test('rejects malformed user, predio and photo document IDs', async () => {
    const h = harness();
    for (const uid of ['a/b', '../owner']) {
        assert.equal((await h.request('GET', '/predios/field/fotos', { uid })).status, 400);
    }
    for (const path of ['/predios/a%2Fb/fotos', '/predios/%2E%2E/fotos', '/predios/field/fotos/a%2Fb']) {
        assert.equal((await h.request(path.endsWith('a%2Fb') && path.includes('/field/') ? 'DELETE' : 'GET', path)).status, 400);
    }
    assert.equal(h.objects.size, 0);
});

test('missing storage configuration returns 503 without modifying the predio', async () => {
    const h = harness();
    delete process.env.FIREBASE_STORAGE_BUCKET;
    try {
        for (const [method, path] of [['GET', '/predios/field/fotos'], ['POST', '/predios/field/fotos'], ['DELETE', '/predios/field/fotos/photo']]) {
            const result = await h.request(method, path, { body: jpeg });
            assert.equal(result.status, 503);
            assert.match(result.data.message, /predio sigue guardado/);
        }
        assert.equal(h.docs.size, 1);
        assert.equal(h.events.length, 0);
    } finally { process.env.FIREBASE_STORAGE_BUCKET = 'local-test-only'; }
});

test('raw body validation rejects unsupported, empty, corrupt and oversized images', async () => {
    const h = harness();
    for (const [options, status] of [
        [{ body: png, mime: 'image/webp' }, 415],
        [{ body: Buffer.alloc(0) }, 400],
        [{ body: Buffer.from('not an image') }, 400],
        [{ body: png }, 400],
        [{ body: jpeg, mime: 'image/png' }, 400],
        [{ body: Buffer.alloc(5 * 1024 * 1024 + 1) }, 413],
        [{ body: jpeg, headers: { 'content-encoding': 'gzip' } }, 415],
    ]) {
        assert.equal((await h.request('POST', '/predios/field/fotos', options)).status, status);
    }
    assert.equal(h.docs.size, 1);
    assert.equal(h.objects.size, 0);
});

test('limits decoder pixels and rejects multi-page, oversized decoded and output images', async () => {
    for (const [info, outputBytes, expected] of [
        [{ format: 'jpeg', width: 6000, height: 6000 }, 10, 400],
        [{ format: 'jpeg', width: 20, height: 20, pages: 2 }, 10, 400],
        [{ format: 'jpeg', width: 20, height: 20 }, 5 * 1024 * 1024 + 1, 413],
    ]) {
        const decoder = (bytes, options) => {
            assert.equal(options.limitInputPixels, 24 * 1024 * 1024);
            assert.equal(options.failOn, 'warning');
            const image = { metadata: async () => info, toBuffer: async () => Buffer.alloc(outputBytes) };
            for (const name of ['rotate', 'resize', 'flatten', 'jpeg']) image[name] = () => image;
            return image;
        };
        const h = harness({ decode: decoder });
        assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, expected);
        assert.equal(h.objects.size, 0);
        assert.equal(h.docs.size, 1);
    }
});

test('real sharp normalizes JPEG and PNG, strips EXIF and signs private URLs for 15 minutes', async () => {
    const h = harness();
    for (const [body, mime] of [[jpeg, 'image/jpeg'], [png, 'image/png']]) {
        const result = await h.request('POST', '/predios/field/fotos', { body, mime });
        assert.equal(result.status, 201);
        assert.equal(h.docs.get(`${photos}/${result.data.foto.id}`).estado, 'lista');
        const stored = h.objects.get(`${photos}/${result.data.foto.id}.jpg`);
        const info = await sharp(stored).metadata();
        assert.equal(info.format, 'jpeg');
        assert.equal(info.exif, undefined);
        assert.equal(info.icc, undefined);
        assert.equal(info.orientation, undefined);
        assert.equal(info.hasAlpha, false);
        assert.ok(stored.length <= 5 * 1024 * 1024);
        if (mime === 'image/jpeg') assert.deepEqual([info.width, info.height], [9, 12]);
    }
    const listed = await h.request();
    assert.equal(listed.status, 200);
    assert.equal(listed.headers['Cache-Control'], 'no-store');
    assert.equal(listed.data.fotos.length, 2);
    assert.deepEqual(Object.keys(listed.data.fotos[0]).sort(), ['id', 'url']);
});

test('authenticated user and predio scope isolate lists, uploads and deletions', async () => {
    const h = harness();
    const saved = await h.request('POST', '/predios/field/fotos', { body: jpeg });
    h.docs.set('Usuarios/other/Fincas/general/Predios/field', { nombre: 'Other' });
    h.docs.set('Usuarios/owner/Fincas/general/Predios/other-field', { nombre: 'Other' });
    for (const [uid, predio] of [['other', 'field'], ['owner', 'other-field']]) {
        assert.deepEqual((await h.request('GET', `/predios/${predio}/fotos`, { uid })).data.fotos, []);
        assert.equal((await h.request('DELETE', `/predios/${predio}/fotos/${saved.data.foto.id}`, { uid })).status, 200);
    }
    for (const method of ['GET', 'POST', 'DELETE']) {
        const path = `/predios/missing/fotos${method === 'DELETE' ? '/photo' : ''}`;
        assert.equal((await h.request(method, path, { body: jpeg })).status, 404);
    }
    assert.equal(h.objects.size, 1);
    assert.equal(h.docs.get(`${photos}/${saved.data.foto.id}`).estado, 'lista');
});

test('concurrent uploads reserve at most three slots before any Storage save', async () => {
    const h = harness();
    const results = await Promise.all(Array.from({ length: 8 }, () => h.request('POST', '/predios/field/fotos', { body: jpeg })));
    assert.equal(results.filter(result => result.status === 201).length, 3);
    assert.equal(results.filter(result => result.status === 409).length, 5);
    assert.equal(h.objects.size, 3);
    assert.equal(h.docs.size, 4);
});

test('pending uploads are hidden and cannot be deleted while save is in flight', async () => {
    const h = harness();
    let release;
    h.faults.saveGate = new Promise(resolve => { release = resolve; });
    const upload = h.request('POST', '/predios/field/fotos', { body: jpeg });
    for (let i = 0; i < 1000 && h.docs.size === 1; i++) await new Promise(resolve => setImmediate(resolve));
    assert.equal(h.docs.size, 2);
    const path = [...h.docs.keys()].find(path => path.startsWith(`${photos}/`));
    const id = path.split('/').at(-1);
    assert.deepEqual((await h.request()).data.fotos, []);
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 409);
    release();
    assert.equal((await upload).status, 201);
});

test('upload, signing and publish failures remove both object and reservation', async () => {
    for (const fault of ['save', 'sign', 'publish']) {
        const h = harness();
        h.faults[fault] = true;
        assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 503);
        assert.equal(h.objects.size, 0, fault);
        assert.equal(h.docs.size, 1, fault);
        h.faults[fault] = false;
        assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 201);
    }
});

test('an ambiguous successful publish keeps its object and returns the committed photo', async () => {
    const h = harness();
    h.faults.publishCommitted = true;
    const result = await h.request('POST', '/predios/field/fotos', { body: jpeg });
    assert.equal(result.status, 201);
    assert.equal(h.objects.size, 1);
    assert.equal(h.docs.get(`${photos}/${result.data.foto.id}`).estado, 'lista');
    assert.equal(h.events.filter(([event]) => event === 'delete').length, 0);
});

test('a cleanup database failure is retried when photos are listed again', async () => {
    const h = harness();
    h.faults.sign = true;
    h.faults.databaseDelete = true;
    assert.equal((await h.request('POST', '/predios/field/fotos', { body: png, mime: 'image/png' })).status, 503);
    assert.equal(h.objects.size, 0);
    assert.equal(h.docs.size, 2);
    assert.equal([...h.docs.values()].filter(doc => doc.estado === 'limpieza').length, 1);
    h.faults.databaseDelete = false;
    assert.deepEqual((await h.request()).data.fotos, []);
    assert.equal(h.docs.size, 1);
});

test('failed compensation retains the reservation so it cannot bypass the cap', async () => {
    const h = harness();
    h.faults.sign = true;
    h.faults.storageDelete = true;
    for (let i = 0; i < 3; i++) assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 503);
    assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 409);
    assert.equal(h.objects.size, 3);
    assert.equal((await h.request()).status, 503);
    h.faults.storageDelete = false;
    assert.deepEqual((await h.request()).data.fotos, []);
    assert.equal(h.objects.size, 0);
    assert.equal(h.docs.size, 1);
    h.faults.sign = false;
    assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 201);
});

test('GET recovers three failed legacy reservations after five minutes and frees all slots', async () => {
    const h = harness();
    h.faults.save = true;
    h.faults.cleanupClaim = true;
    for (let i = 0; i < 3; i++) {
        assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 503);
    }
    assert.equal([...h.docs.values()].filter(doc => doc.estado === 'subiendo').length, 3);
    assert.equal(h.objects.size, 3);
    assert.deepEqual((await h.request()).data.fotos, []);
    assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 409);
    // Exercise the old schema too: it only persisted creada_en.
    for (const data of h.docs.values()) if (data.estado === 'subiendo') delete data.vence_en_ms;
    h.advance(5 * 60 * 1000 + 1);
    h.faults.cleanupClaim = false;
    h.faults.save = false;
    assert.deepEqual((await h.request()).data.fotos, []);
    assert.equal(h.docs.size, 1);
    assert.equal(h.objects.size, 0);
    for (let i = 0; i < 3; i++) {
        assert.equal((await h.request('POST', '/predios/field/fotos', { body: jpeg })).status, 201);
    }
});

test('DELETE rejects a live upload reservation and cleans it after the lease expires', async () => {
    const h = harness();
    const id = 'stale-photo';
    h.docs.set(`${photos}/${id}`, { estado: 'subiendo', creada_en: new Date(), vence_en_ms: Date.now() + 5 * 60 * 1000 });
    h.objects.set(`${photos}/${id}.jpg`, jpeg);
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 409);
    h.advance(5 * 60 * 1000 + 100);
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 200);
    assert.equal(h.docs.size, 1);
    assert.equal(h.objects.size, 0);
});

test('a late Storage completion after stale cleanup cannot publish or leave an object', async () => {
    const h = harness();
    let release;
    h.faults.saveGate = new Promise(resolve => { release = resolve; });
    const upload = h.request('POST', '/predios/field/fotos', { body: jpeg });
    for (let i = 0; i < 1000 && h.docs.size === 1; i++) await new Promise(resolve => setImmediate(resolve));
    assert.equal(h.docs.size, 2);
    h.advance(5 * 60 * 1000 + 1);
    assert.deepEqual((await h.request()).data.fotos, []);
    assert.equal(h.docs.size, 1);
    release();
    assert.equal((await upload).status, 409);
    assert.equal(h.docs.size, 1);
    assert.equal(h.objects.size, 0);
    assert.equal(h.events.filter(([event]) => event === 'sign').length, 0);
});

test('DELETE derives its object path from scope and safely retries partial failures', async () => {
    const h = harness();
    const upload = await h.request('POST', '/predios/field/fotos', { body: jpeg });
    const id = upload.data.foto.id;
    const ref = `${photos}/${id}`;
    h.docs.get(ref).path = 'Usuarios/victim/Fincas/general/Predios/secret/Fotos/other.jpg';
    h.faults.storageDelete = true;
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 503);
    assert.ok(h.docs.has(ref));
    assert.equal(h.objects.size, 1);
    h.faults.storageDelete = false;
    h.faults.databaseDelete = true;
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 503);
    assert.ok(h.docs.has(ref));
    assert.equal(h.objects.size, 0);
    h.faults.databaseDelete = false;
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 200);
    assert.ok(!h.docs.has(ref));
    assert.equal((await h.request('DELETE', `/predios/field/fotos/${id}`)).status, 200);
    for (const [, path] of h.events) assert.ok(path.startsWith(`${photos}/`));
});
