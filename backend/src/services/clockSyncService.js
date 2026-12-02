const { createHash, timingSafeEqual } = require('node:crypto');
const { sign } = require('./iotProtocol');
const { HttpError, object, hexId, documentId } = require('../utils/validation');

const ACTIVE = new Set(['PENDING', 'STARTED', 'RUNNING', 'BUSY']);
const deviceTag = id => createHash('sha256').update(id, 'ascii').digest('hex').slice(0, 16);
const signed = payload => `${payload}|${sign(payload)}`;

function authenticated(raw, kind, length) {
    if (typeof raw !== 'string' || raw.length > 200 || /[^\x20-\x7e]/.test(raw)) {
        throw new HttpError(400, 'Intercambio horario invalido.');
    }
    const parts = raw.split('|');
    if (parts.length !== length || parts[0] !== kind || !/^[a-f0-9]{32}$/.test(parts.at(-1))) {
        throw new HttpError(400, 'Formato horario invalido.');
    }
    const expected = sign(parts.slice(0, -1).join('|'));
    if (!timingSafeEqual(Buffer.from(expected, 'hex'), Buffer.from(parts.at(-1), 'hex'))) {
        throw new HttpError(403, 'No se pudo autenticar la sincronizacion.');
    }
    hexId(parts[1]);
    if (!/^[a-f0-9]{16}$/.test(parts[2])) throw new HttpError(400, 'Equipo invalido.');
    hexId(parts[3]);
    return parts;
}

function createClockSyncService(db, now = Date.now) {
    const deviceId = () => documentId(process.env.IOT_DEVICE_ID || 'jetson-01');

    async function synchronize(uid, input) {
        const body = object(input);
        if (!['begin', 'grant', 'verify'].includes(body.action)) throw new HttpError(400, 'Accion horaria invalida.');
        const parts = body.action === 'begin' ? null
            : authenticated(body.frame, body.action === 'grant' ? 'B1' : 'K1', body.action === 'grant' ? 5 : 7);
        const request = parts ? parts[1] : hexId(body.request_id);
        const id = deviceId();
        const tag = deviceTag(id);
        if (parts && parts[2] !== tag) throw new HttpError(403, 'La sincronizacion pertenece a otro equipo.');
        return db.runTransaction(async tx => {
            const ref = db.collection('IotClockSync').doc(request);
            const prior = await tx.get(ref);
            const device = await tx.get(db.collection('IotDevices').doc(id));
            const active = device.data() || {};
            const timestamp = now();
            if (active.uid && active.uid !== uid) {
                const session = active.session_id
                    ? await tx.get(db.collection('IotSessions').doc(active.session_id)) : null;
                if (active.lease_until * 1000 > timestamp
                    || (session?.exists && session.data().saved !== true && ACTIVE.has(session.data().status))) {
                    throw new HttpError(409, 'El equipo esta ocupado por otro usuario.');
                }
            }
            if (body.action === 'begin') {
                if (prior.exists) {
                    const data = prior.data();
                    if (data.uid !== uid || data.device_id !== id) throw new HttpError(403, 'Solicitud horaria ajena.');
                    if (data.expires_ms < timestamp) throw new HttpError(409, 'Solicitud horaria vencida.');
                    return { frame: data.begin, request_id: request, device_tag: tag };
                }
                const frame = signed(`A1|${request}|${tag}`);
                tx.create(ref, { uid, device_id: id, begin: frame, expires_ms: timestamp + 60000,
                    expires_at: new Date(timestamp + 86400000) });
                return { frame, request_id: request, device_tag: tag };
            }
            const data = prior.data();
            if (!data || data.uid !== uid || data.device_id !== id) throw new HttpError(403, 'Solicitud horaria ajena.');
            if (data.expires_ms < timestamp) throw new HttpError(409, 'Solicitud horaria vencida.');
            if (body.action === 'grant') {
                if (data.challenge && data.challenge !== body.frame) throw new HttpError(409, 'El desafio horario ya fue utilizado.');
                if (data.grant) return { frame: data.grant, request_id: request, device_tag: tag };
                const frame = signed(`F1|${request}|${tag}|${parts[3]}|${timestamp}`);
                tx.update(ref, { challenge: body.frame, grant: frame, nonce: parts[3], issued_ms: timestamp });
                return { frame, request_id: request, device_tag: tag };
            }
            if (!data.grant || parts[3] !== data.nonce) throw new HttpError(403, 'Confirmacion horaria ajena.');
            if (!['OK', 'RETRY', 'BUSY'].includes(parts[4]) || !/^(0|[0-9]{13})$/.test(parts[5])) {
                throw new HttpError(400, 'Confirmacion horaria invalida.');
            }
            if (data.ack && data.ack !== body.frame) throw new HttpError(409, 'La sincronizacion ya tiene otra confirmacion.');
            if (parts[4] !== 'OK') return { synchronized: false, retry: parts[4] === 'RETRY' };
            const observed = Number(parts[5]);
            if (Math.abs(timestamp - observed) > 5000 || observed < data.issued_ms - 4000
                || timestamp - data.issued_ms > 30000) {
                throw new HttpError(409, 'No se pudo confirmar la precision horaria.');
            }
            tx.update(ref, { ack: body.frame });
            return { synchronized: true, device_id: id };
        });
    }
    return { synchronize };
}

module.exports = { createClockSyncService, deviceTag };
