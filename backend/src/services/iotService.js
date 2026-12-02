const { COMMANDS, commandFrame, responseFrame } = require('./iotProtocol');
const { FieldValue } = require('firebase-admin/firestore');
const { HttpError, object, hexId, documentId, integer, text } = require('../utils/validation');

function createIotService(db) {
    const deviceId = () => documentId(process.env.IOT_DEVICE_ID || 'jetson-01');
    const deviceRef = () => db.collection('IotDevices').doc(deviceId());
    const sessions = db.collection('IotSessions');
    const tickets = db.collection('IotCommands');
    const ACTIVE_SESSION_STATUSES = new Set(['PENDING', 'STARTED', 'RUNNING', 'BUSY']);
    const herdType = data => (data?.tipo === 'engorda' ? 'engorda' : 'general');

    function activeSessionData(id, data) {
        return { id, ...data };
    }

    async function findActiveSession(tx, uid, predioId = null, tropaId = null) {
        // El lease puede haber vencido por una desconexion BLE. La sesion
        // persistida sigue siendo la fuente de verdad para impedir que se
        // cambie de contexto o se abra otra sesion silenciosamente.
        const snapshot = await tx.get(sessions.where('uid', '==', uid));
        const active = snapshot.docs
            .map(doc => activeSessionData(doc.id, doc.data()))
            .filter(data => data.saved !== true && ACTIVE_SESSION_STATUSES.has(data.status))
            // Las sesiones antiguas sin predio pertenecen al modelo anterior;
            // no deben recuperarse ni bloquear un conteo del modelo nuevo.
            .filter(data => Boolean(data.predio_id))
            .filter(data => predioId == null || data.predio_id === predioId)
            .filter(data => tropaId == null || (data.tropa_id ?? null) === tropaId)
            .sort((a, b) => {
                const millis = value => value?.toMillis ? value.toMillis() : value instanceof Date ? value.getTime() : 0;
                return millis(b.started_at) - millis(a.started_at);
            });
        return active[0] || null;
    }

    const lugarPaso = value => value == null || value === '' ? '' : text(value, 'Lugar de paso', 120);

    function assertContext(body, session, required = false) {
        if ((required || Object.hasOwn(body, 'predio_id'))
            && documentId(body.predio_id) !== session.predio_id) {
            throw new HttpError(409, 'El predio no coincide con la sesion activa.');
        }
        if ((required || Object.hasOwn(body, 'tropa_id'))
            && (body.tropa_id == null ? null : documentId(body.tropa_id)) !== (session.tropa_id ?? null)) {
            throw new HttpError(409, 'La tropa no coincide con la sesion activa.');
        }
        if (Object.hasOwn(body, 'lugar_paso') && lugarPaso(body.lugar_paso) !== (session.lugar_paso ?? '')) {
            throw new HttpError(409, 'El lugar de paso no coincide con la sesion activa.');
        }
    }

    async function loadContext(tx, uid, predioId, tropaId, minCount = 1) {
        const userRef = db.collection('Usuarios').doc(uid);
        const fincaRef = userRef.collection('Fincas').doc('general');
        const user = await tx.get(userRef);
        const finca = await tx.get(fincaRef);
        const predio = await tx.get(fincaRef.collection('Predios').doc(predioId));
        if (!finca.exists) throw new HttpError(400, 'Configura la finca antes del conteo.');
        if (!predio.exists) throw new HttpError(404, 'Predio no encontrado.');
        const data = predio.data();
        if (data.archivado !== false) throw new HttpError(400, 'El predio debe estar activo.');
        const uso = data.uso ?? 'mixto';
        if (!['rotacion', 'engorda', 'mixto'].includes(uso)) {
            throw new HttpError(409, 'Revisa el uso del predio antes de contar.');
        }
        const assertCompatible = tipo => {
            if (uso === 'mixto' || (uso === 'rotacion' && tipo === 'general')
                || (uso === 'engorda' && tipo === 'engorda')) return;
            throw new HttpError(409, 'Hay una tropa incompatible con el uso del predio. Revisa sus existencias antes de contar.');
        };
        let tropaNombre = null;
        let tropaTipo = null;
        const tropaNombres = new Map();
        const tropaTipos = new Map();
        if (tropaId) {
            const tropa = await tx.get(fincaRef.collection('Tropas').doc(tropaId));
            if (!tropa.exists) throw new HttpError(404, 'Tropa no encontrada.');
            tropaNombre = tropa.data().nombre || tropaId;
            tropaTipo = herdType(tropa.data());
            assertCompatible(tropaTipo);
            tropaNombres.set(tropaId, tropaNombre);
            tropaTipos.set(tropaId, tropaTipo);
        }
        // Los campos permiten consultar tanto ids compuestos como los ids
        // generados por farmService sin acoplar el conteo a su codificacion.
        const balances = await tx.get(fincaRef.collection('Existencias').where('predio_id', '==', predioId));
        const stocks = balances.docs.filter(stock => !tropaId || stock.data().tropa_id === tropaId);
        let cantidad = 0;
        const tropas = new Set();
        for (const stock of stocks) {
            const item = stock.data();
            const id = documentId(item.tropa_id);
            if (item.predio_id !== predioId || (tropaId && id !== tropaId)) {
                throw new HttpError(400, 'La existencia no corresponde al contexto solicitado.');
            }
            const stockQuantity = integer(item.cantidad, 'Existencia');
            cantidad += stockQuantity;
            if (stockQuantity > 0) tropas.add(id);
        }
        // El historico debe conservar nombres legibles, no solo IDs, incluso
        // cuando el conteo abarca todas las tropas del predio.
        for (const id of tropas) {
            if (tropaNombres.has(id)) continue;
            const tropa = await tx.get(fincaRef.collection('Tropas').doc(id));
            if (!tropa.exists) throw new HttpError(409, 'Hay existencias sin una tropa registrada. Revisa el inventario del predio.');
            const tipo = herdType(tropa.data());
            assertCompatible(tipo);
            tropaNombres.set(id, tropa.data().nombre || id);
            tropaTipos.set(id, tipo);
        }
        if (minCount > 0 && tropas.size === 0) {
            throw new HttpError(400, tropaId
                ? 'La tropa no tiene existencias asignadas en este predio.'
                : 'El predio no tiene tropas con existencias para iniciar el conteo.');
        }
        const profile = user.data() || {};
        return {
            predio_id: predioId, tropa_id: tropaId,
            tropa_nombre: tropaNombre,
            tropa_tipo: tropaTipo,
            cantidad_esperada: integer(cantidad, 'Cantidad esperada', minCount),
            nombre_finca: text(finca.data().nombre_finca ?? finca.data().nombre, 'Nombre de finca'),
            nombre_predio: text(data.nombre_predio ?? data.nombre, 'Nombre de predio'),
            municipio: data.municipio ?? null, superficie_ha: data.superficie_ha ?? null,
            uso: data.uso ?? null,
            ...Object.fromEntries(['ubicacion', 'departamento', 'comunidad', 'referencia', 'latitud', 'longitud']
                .filter(key => data[key] !== undefined).map(key => [key, data[key]])),
            operador_nombre: [profile.nombre, profile.apellidos].filter(Boolean).join(' ').trim(),
            tropas_incluidas: [...tropas].sort(),
            tropas_incluidas_nombres: [...tropas].sort().map(id => ({
                id, nombre: tropaNombres.get(id) || id,
                tipo: tropaTipos.get(id) || 'general',
            })),
        };
    }

    async function issue(uid, input) {
        const body = object(input);
        const requestId = hexId(body.request_id);
        const requested = typeof body.command === 'string' && Object.hasOwn(COMMANDS, body.command)
            ? COMMANDS[body.command]
            : null;
        if (!requested) throw new HttpError(400, 'Comando no permitido.');
        const predioId = requested === 'S' ? documentId(body.predio_id) : null;
        const tropaId = requested === 'S' && body.tropa_id != null ? documentId(body.tropa_id) : null;
        const lugar = requested === 'S' ? lugarPaso(body.lugar_paso) : '';
        const issuedAtMs = Date.now();
        const now = Math.floor(issuedAtMs / 1000);
        return db.runTransaction(async tx => {
            const ticketRef = tickets.doc(requestId);
            const prior = await tx.get(ticketRef);
            if (prior.exists) {
                const data = prior.data();
                let expected = null;
                if (data.uid !== uid || data.requested !== requested
                    || (body.session_id && body.session_id !== data.session_id)) {
                    throw new HttpError(409, 'Solicitud ya utilizada.');
                }
                if (['S', 'Q', 'T', 'R'].includes(requested)) {
                    const session = await tx.get(sessions.doc(data.session_id));
                    if (!session.exists || session.data().uid !== uid) throw new HttpError(403, 'Sesion invalida.');
                    assertContext(body, session.data(), requested === 'S');
                    expected = session.data().cantidad_esperada;
                }
                if (data.expires < now) throw new HttpError(409, 'La solicitud vencio. Consulta el estado del equipo.');
                return { ...data, cantidad_esperada: expected };
            }
            let command = requested;
            let sessionId = '-';
            let expected = null;
            const device = await tx.get(deviceRef());
            const active = device.data() || {};
            if (['S', 'T', 'Q', 'R'].includes(command)) {
                if (command === 'S') {
                    if (active.lease_until > now) {
                        if (active.uid !== uid) throw new HttpError(409, 'El equipo esta ocupado por otra sesion.');
                        sessionId = active.session_id;
                        const session = await tx.get(sessions.doc(sessionId));
                        if (!session.exists || session.data().uid !== uid) throw new HttpError(403, 'Sesion invalida.');
                        assertContext(body, session.data(), true);
                        expected = session.data().cantidad_esperada;
                        command = 'Q';
                    } else {
                        const existing = await findActiveSession(tx, uid);
                        if (existing) {
                            if (existing.predio_id !== predioId
                                || (existing.tropa_id ?? null) !== (tropaId ?? null)) {
                                throw new HttpError(409, 'Hay un conteo activo en otro predio o tropa. Termina o recupera esa sesion antes de iniciar otro.');
                            }
                            // Recuperacion tras una desconexion: se reutiliza la
                            // sesion y su cantidad esperada; no se crea otra.
                            sessionId = existing.id;
                            expected = existing.cantidad_esperada;
                            command = 'Q';
                            tx.set(deviceRef(), { uid, session_id: sessionId, lease_until: now + 900 });
                        } else {
                            const context = await loadContext(tx, uid, predioId, tropaId);
                            expected = context.cantidad_esperada;
                            sessionId = requestId;
                            tx.create(sessions.doc(sessionId), {
                                uid, device_id: deviceId(),
                                ...context, lugar_paso: lugar,
                                observaciones_iniciales: body.observaciones_iniciales ? text(body.observaciones_iniciales, 'Observación inicial', 1000) : '',
                                started_at: new Date(), status: 'PENDING',
                            });
                            tx.set(deviceRef(), { uid, session_id: sessionId, lease_until: now + 900 });
                        }
                    }
                } else {
                    sessionId = body.session_id ? hexId(body.session_id) : active.session_id;
                    if (!sessionId) throw new HttpError(409, 'No hay una sesion de conteo.');
                    const session = await tx.get(sessions.doc(sessionId));
                    if (!session.exists || session.data().uid !== uid) throw new HttpError(403, 'La sesion no pertenece al usuario.');
                    if (active.session_id !== sessionId) throw new HttpError(409, 'Esta sesion ya no esta en el equipo.');
                    assertContext(body, session.data());
                    expected = session.data().cantidad_esperada;
                }
            }
            const expires = now + 60;
            const frame = commandFrame({ requestId, expires, command, sessionId });
            const data = { uid, requested, command, request_id: requestId, session_id: sessionId, frame, issued: now,
                cantidad_esperada: expected,
                issued_at_ms: issuedAtMs, lease_session_id: active.session_id || null,
                expires, expires_at: new Date((now + 86400) * 1000) };
            tx.create(ticketRef, data);
            return data;
        });
    }

    async function verify(uid, raw) {
        const result = responseFrame(raw);
        return db.runTransaction(async tx => {
            const ticket = await tx.get(tickets.doc(result.requestId));
            const data = ticket.data();
            if (!data || data.uid !== uid || data.session_id !== result.sessionId) throw new HttpError(403, 'Respuesta ajena a la solicitud.');
            const now = Math.floor(Date.now() / 1000);
            if (data.response && data.response !== raw) throw new HttpError(409, 'La solicitud ya tiene otra respuesta.');
            if (data.response) {
                // Respuesta ya verificada (replay): se devuelve el resultado
                // cacheado sin reaplicar transiciones. Antes se repetian los
                // efectos y un IDLE antiguo podia liberar la reserva de la
                // sesion que estuviera activa en ese momento, incluso de otro
                // usuario.
                const wasTerminal = ['STOPPED', 'RESULT'].includes(result.status) && result.count !== null;
                return {
                    status: result.status,
                    session: result.sessionId,
                    count: result.count === null ? 'unknown' : String(result.count),
                    device_id: deviceId(),
                    proof: wasTerminal ? raw : null,
                };
            }
            if (result.timestamp < data.issued - 5 || result.timestamp > data.expires + 30 || Math.abs(now - result.timestamp) > 300) {
                throw new HttpError(409, 'Respuesta vencida. Consulta de nuevo el resultado.');
            }
            const terminal = ['STOPPED', 'RESULT'].includes(result.status) && result.count !== null;
            let session;
            if (result.sessionId !== '-') session = await tx.get(sessions.doc(result.sessionId));
            const device = await tx.get(deviceRef());
            const deviceData = device.data() || {};
            // H no lleva sesion en la trama, pero no puede invalidar una
            // confirmacion posterior de la reserva que observo al emitirse.
            let leaseSession;
            if (result.sessionId === '-' && deviceData.uid === uid
                && deviceData.session_id && data.lease_session_id === deviceData.session_id) {
                leaseSession = await tx.get(sessions.doc(deviceData.session_id));
            }
            if (session && (!session.exists || session.data().uid !== uid)) throw new HttpError(403, 'Sesion invalida.');
            if (session && terminal && session.data().proof && session.data().count !== result.count) throw new HttpError(409, 'El resultado final ya fue registrado con otra cantidad.');
            if (terminal && (!session || !result.completedAt || result.completedAt > result.timestamp + 5 || result.completedAt * 1000 < session.data().started_at.toDate().getTime() - 5000)) throw new HttpError(400, 'Fecha de finalizacion invalida.');
            tx.update(ticket.ref, { response: raw });
            const issuedAtMs = data.issued_at_ms ?? data.issued * 1000;
            const newerState = session && issuedAtMs < (session.data().last_response_issued_ms || 0);
            if (session && !session.data().proof && (terminal || !newerState)) {
                tx.update(session.ref, terminal
                    ? { status: result.status, count: result.count, proof: raw, finished_at: new Date(result.completedAt * 1000), last_response_issued_ms: issuedAtMs }
                    : { status: result.status, last_response_issued_ms: issuedAtMs, ...(data.command === 'S' && result.status === 'STARTED' ? { started_at: new Date(result.timestamp * 1000) } : {}) });
                if ((terminal || result.status === 'ERROR') && device.data()?.session_id === result.sessionId) {
                    tx.update(device.ref, { lease_until: 0 });
                }
            }
            // El equipo informo que no tiene sesion activa (por ejemplo, se
            // reinicio o el worker termino fuera de la app). Si no se libera
            // aqui, el siguiente INICIARCONTEO se convierte en ESTADOCONTEO
            // contra una sesion que ya no existe y la app queda atascada.
            //
            // Solo se libera la reserva propia: la respuesta debe referirse a
            // la sesion que el backend cree activa, o (en una consulta H sin
            // sesion) pertenecer al uid del lease. Un IDLE de otro usuario, o
            // fuera de orden, no debe tumbar la sesion vigente.
            const ownsLease = deviceData.session_id === result.sessionId
                || (result.sessionId === '-' && deviceData.uid === uid
                    && data.lease_session_id === deviceData.session_id);
            const newerLeaseState = leaseSession && issuedAtMs < (leaseSession.data()?.last_response_issued_ms || 0);
            if (result.status === 'IDLE' && deviceData.session_id && ownsLease && !newerState && !newerLeaseState) {
                // H no lleva sessionId, pero el IDLE autenticado confirma que la
                // sesión propia observada al emitirlo ya no está en ejecución.
                if (leaseSession?.exists && !leaseSession.data().proof) {
                    tx.update(leaseSession.ref, { status: 'IDLE', last_response_issued_ms: issuedAtMs });
                }
                tx.update(device.ref, { lease_until: 0, session_id: FieldValue.delete() });
            }
            return { status: result.status, session: result.sessionId, count: result.count === null ? 'unknown' : String(result.count), device_id: deviceId(), proof: terminal ? raw : null };
        });
    }

    async function getContext(uid, predioId, tropaId = null) {
        const predio = documentId(predioId);
        const tropa = tropaId == null ? null : documentId(tropaId);
        return db.runTransaction(tx => loadContext(tx, uid, predio, tropa, 0));
    }

    async function activeSession(uid) {
        return db.runTransaction(async tx => {
            const session = await findActiveSession(tx, uid);
            if (!session) return null;
            const started = session.started_at;
            return {
                session_id: session.id,
                status: session.status,
                predio_id: session.predio_id ?? null,
                tropa_id: session.tropa_id ?? null,
                tropa_nombre: session.tropa_nombre ?? null,
                tropa_tipo: session.tropa_tipo ?? null,
                nombre_finca: session.nombre_finca ?? '',
                nombre_predio: session.nombre_predio ?? '',
                cantidad_esperada: session.cantidad_esperada ?? 0,
                lugar_paso: session.lugar_paso ?? '',
                started_at: started?.toDate ? started.toDate().toISOString()
                    : started instanceof Date ? started.toISOString() : null,
            };
        });
    }

    return { issue, verify, getContext, activeSession };
}

module.exports = { createIotService };
