const { test } = require('node:test');
const assert = require('node:assert/strict');
const { sign } = require('../src/services/iotProtocol');
const { createClockSyncService, deviceTag } = require('../src/services/clockSyncService');
const request = 'a'.repeat(32), nonce = 'b'.repeat(32);
const key = Buffer.from('11'.repeat(32), 'hex');
const signed = payload => `${payload}|${sign(payload, key)}`;

function harness() {
    let time = 1796074451000;
    const docs = new Map();
    const db = {
        collection: name => ({ doc: id => ({ path: `${name}/${id}` }) }),
        runTransaction: async work => {
            const writes = [];
            const result = await work({
                get: async ref => {
                    assert.equal(writes.length, 0, 'reads before writes');
                    return { exists: docs.has(ref.path), data: () => docs.get(ref.path) };
                },
                create: (ref, data) => { assert.ok(!docs.has(ref.path)); writes.push([ref, data]); },
                update: (ref, data) => { assert.ok(docs.has(ref.path)); writes.push([ref, { ...docs.get(ref.path), ...data }]); },
            });
            for (const [ref, data] of writes) docs.set(ref.path, data);
            return result;
        },
    };
    return { docs, service: createClockSyncService(db, () => time), advance: ms => { time += ms; } };
}

test('authenticated time handshake preserves ownership, idempotence and creates no count', async () => {
    const old = process.env.IOT_SHARED_SECRET;
    process.env.IOT_SHARED_SECRET = key.toString('hex');
    try {
        const tag = deviceTag(process.env.IOT_DEVICE_ID || 'jetson-01');
        const { service, docs, advance } = harness();
        const begin = await service.synchronize('user', { action: 'begin', request_id: request });
        assert.equal(begin.frame, signed(`A1|${request}|${tag}`));
        assert.deepEqual(await service.synchronize('user', { action: 'begin', request_id: request }), begin);
        await assert.rejects(service.synchronize('other', { action: 'begin', request_id: request }), { status: 403 });
        const challenge = signed(`B1|${request}|${tag}|${nonce}`);
        const grant = await service.synchronize('user', { action: 'grant', frame: challenge });
        advance(1000);
        assert.deepEqual(await service.synchronize('user', { action: 'grant', frame: challenge }), grant);
        const ack = signed(`K1|${request}|${tag}|${nonce}|OK|1796074452000`);
        assert.equal((await service.synchronize('user', { action: 'verify', frame: ack })).synchronized, true);
        assert.equal((await service.synchronize('user', { action: 'verify', frame: ack })).synchronized, true);
        assert.equal(docs.size, 1);
        await assert.rejects(service.synchronize('user', { action: 'grant', frame: signed(`B1|${request}|${tag}|${'c'.repeat(32)}`) }), { status: 409 });
        await assert.rejects(service.synchronize('other', { action: 'verify', frame: ack }), { status: 403 });
        await assert.rejects(service.synchronize('user', { action: 'grant', frame: `${challenge}x` }), { status: 400 });
        const tampered = challenge.slice(0, -1) + (challenge.at(-1) === '0' ? '1' : '0');
        await assert.rejects(service.synchronize('user', { action: 'grant', frame: tampered }), { status: 403 });
        advance(61000);
        await assert.rejects(service.synchronize('user', { action: 'begin', request_id: request }), { status: 409 });
    } finally {
        if (old === undefined) delete process.env.IOT_SHARED_SECRET; else process.env.IOT_SHARED_SECRET = old;
    }
});

test('clock authorization respects active owner even after lease expiry', async () => {
    const { docs, service } = harness();
    const device = process.env.IOT_DEVICE_ID || 'jetson-01';
    docs.set(`IotDevices/${device}`, { uid: 'owner', session_id: nonce, lease_until: 1 });
    docs.set(`IotSessions/${nonce}`, { status: 'RUNNING', saved: false });
    await assert.rejects(service.synchronize('other', { action: 'begin', request_id: request }), { status: 409 });
    assert.equal(docs.size, 2);
});

test('clock grants reject another device, nonce, stale ACK, and preserve a retry without success', async () => {
    const old = process.env.IOT_SHARED_SECRET;
    process.env.IOT_SHARED_SECRET = key.toString('hex');
    try {
        const tag = deviceTag(process.env.IOT_DEVICE_ID || 'jetson-01');
        const { service, docs } = harness();
        await service.synchronize('user', { action: 'begin', request_id: request });
        await assert.rejects(service.synchronize('user', { action: 'grant', frame: signed(`B1|${request}|${'0'.repeat(16)}|${nonce}`) }), { status: 403 });
        await service.synchronize('user', { action: 'grant', frame: signed(`B1|${request}|${tag}|${nonce}`) });
        await assert.rejects(service.synchronize('user', { action: 'verify', frame: signed(`K1|${request}|${tag}|${'c'.repeat(32)}|OK|1796074451000`) }), { status: 403 });
        await assert.rejects(service.synchronize('user', { action: 'verify', frame: signed(`K1|${request}|${tag}|${nonce}|OK|1796074351000`) }), { status: 409 });
        const retry = await service.synchronize('user', { action: 'verify', frame: signed(`K1|${request}|${tag}|${nonce}|RETRY|0`) });
        assert.deepEqual(retry, { synchronized: false, retry: true });
        assert.equal(docs.get(`IotClockSync/${request}`).ack, undefined);
    } finally {
        if (old === undefined) delete process.env.IOT_SHARED_SECRET; else process.env.IOT_SHARED_SECRET = old;
    }
});
