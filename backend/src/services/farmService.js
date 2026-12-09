const { createHash } = require('node:crypto');
const { FieldPath } = require('firebase-admin/firestore');
const { HttpError, object, text, integer, documentId, hexId } = require('../utils/validation');

// Mismo limite de cantidades que validation.integer; nunca usar incrementos
// flotantes ni recomputar el saldo a partir de una lectura fuera de la tx.
const MAX_QUANTITY = 1000000;
const TYPES = new Set(['inicial', 'traslado', 'compra', 'venta', 'nacimiento', 'baja', 'correccion']);
const HERD_TYPES = new Set(['general', 'engorda']);
const PLOT_USES = new Set(['rotacion', 'engorda', 'mixto']);
// Estados que representan una sesion que aun puede modificar el inventario
// declarado. Un resultado terminal ya no bloquea; guardarlo es una operacion
// independiente y no altera existencias.
const ACTIVE_SESSION_STATUSES = new Set(['PENDING', 'STARTED', 'RUNNING', 'BUSY']);
const PLOT_FIELDS = new Set(['nombre', 'municipio', 'superficie_ha', 'uso', 'departamento',
    'comunidad', 'observaciones', 'archivado', 'max_tropas']);

// Filtrar datos heredados al responder sin modificar los documentos existentes.
function publicPlot(data, id) {
    return { ...Object.fromEntries(Object.entries(data).filter(([key]) => PLOT_FIELDS.has(key))), id };
}

function plotCapacity(data) {
    const value = data.max_tropas ?? 1;
    if (!Number.isInteger(value) || ![1, 2].includes(value)) throw new HttpError(409, 'La ocupacion autorizada del predio es invalida.');
    return value;
}

function fields(body, allowed) {
    object(body);
    if (Object.keys(body).some(key => !allowed.has(key))) throw new HttpError(400, 'Hay campos no permitidos.');
    return body;
}

function optionalText(value, name, max = 120) {
    return value === undefined || value === null || value === '' ? '' : text(value, name, max);
}

function decimal(value, name, min, max) {
    if (value === undefined || value === null) return null;
    if (typeof value !== 'number' || !Number.isFinite(value) || value < min || value > max) {
        throw new HttpError(400, `${name} debe ser un numero entre ${min} y ${max}.`);
    }
    return value;
}

function herdType(data) {
    const tipo = data?.tipo;
    return HERD_TYPES.has(tipo) ? tipo : 'general';
}

// Un predio mixto acepta ambas clases. Los especializados solo aceptan la
// clase que declaran; esto evita mezclar tropa general con engorda por error.
function acceptsHerd(uso, tipo) {
    if (uso === 'mixto') return true;
    return (uso === 'engorda' && tipo === 'engorda')
        || (uso === 'rotacion' && tipo === 'general');
}

function assertAcceptsHerd(uso, tipo, predioNombre, detail = '') {
    if (acceptsHerd(uso, tipo)) return;
    const usoLabel = uso === 'engorda' ? 'engorda' : uso === 'rotacion' ? 'rotacion' : uso;
    const tipoLabel = tipo === 'engorda' ? 'engorda' : 'general';
    throw new HttpError(409,
        `El predio ${predioNombre || ''} es de ${usoLabel} y no admite tropa ${tipoLabel}.${detail}`);
}

function herdPayload(input, partial = false) {
    const body = fields(input, new Set(['nombre', 'tipo']));
    const result = {};
    if (!partial || Object.hasOwn(body, 'nombre')) {
        result.nombre = text(body.nombre, 'Nombre de tropa');
    }
    if (!partial || Object.hasOwn(body, 'tipo')) {
        result.tipo = body.tipo === undefined ? 'general' : body.tipo;
        if (!HERD_TYPES.has(result.tipo)) throw new HttpError(400, 'Tipo de tropa invalido.');
    }
    return result;
}

function plotPayload(input, partial = false) {
    const body = fields(input, PLOT_FIELDS);
    const result = {};
    if (!partial || Object.hasOwn(body, 'nombre')) result.nombre = text(body.nombre, 'Nombre del predio');
    if (!partial || Object.hasOwn(body, 'max_tropas')) {
        if (Object.hasOwn(body, 'max_tropas') && ![1, 2].includes(body.max_tropas)) throw new HttpError(400, 'El predio debe admitir una o dos tropas.');
        result.max_tropas = body.max_tropas ?? 1;
    }
    if (!partial || Object.hasOwn(body, 'municipio')) result.municipio = text(body.municipio, 'Municipio / localidad', 240);
    for (const name of ['departamento', 'comunidad', 'observaciones']) {
        if (!partial || Object.hasOwn(body, name)) result[name] = optionalText(body[name], name, name === 'observaciones' ? 2000 : 240);
    }
    if (!partial || Object.hasOwn(body, 'superficie_ha')) result.superficie_ha = decimal(body.superficie_ha, 'superficie_ha', 0, 1000000000);
    if ((!partial || Object.hasOwn(body, 'superficie_ha')) && !(result.superficie_ha > 0)) throw new HttpError(400, 'La superficie debe ser mayor que cero.');
    if (!partial || Object.hasOwn(body, 'uso')) {
        result.uso = body.uso === undefined ? 'mixto' : body.uso;
        if (!PLOT_USES.has(result.uso)) throw new HttpError(400, 'Uso del predio invalido.');
    }
    if (Object.hasOwn(body, 'archivado') && body.archivado !== false) {
        throw new HttpError(400, 'Usa la operacion de archivar para retirar un predio.');
    }
    if (!partial) result.archivado = false;
    return result;
}

function movementPayload(input) {
    const body = fields(input, new Set([
        'request_id', 'tipo', 'tropa_id', 'predio_id', 'destino_id',
        'tropa_destino_id', 'cantidad', 'motivo',
    ]));
    const tipo = body.tipo;
    if (!TYPES.has(tipo)) throw new HttpError(400, 'Tipo de movimiento invalido.');
    if (typeof body.cantidad !== 'number') throw new HttpError(400, 'Cantidad debe ser un entero.');
    const cantidad = integer(body.cantidad, 'Cantidad', tipo === 'correccion' ? -MAX_QUANTITY : 1, MAX_QUANTITY);
    if (cantidad === 0) throw new HttpError(400, 'La correccion debe ser distinta de cero.');
    const tropaId = documentId(body.tropa_id);
    const tropaDestino = tipo === 'traslado' && body.tropa_destino_id != null
        ? documentId(body.tropa_destino_id) : null;
    const payload = {
        request_id: hexId(body.request_id), tipo,
        tropa_id: tropaId, predio_id: documentId(body.predio_id),
        destino_id: tipo === 'traslado' ? documentId(body.destino_id) : null,
        ...(tropaDestino && tropaDestino !== tropaId
            ? { tropa_destino_id: tropaDestino } : {}),
        cantidad, motivo: optionalText(body.motivo, 'Motivo', 1000),
    };
    if (tipo !== 'traslado' && body.destino_id != null) throw new HttpError(400, 'Destino solo corresponde a un traslado.');
    if (tipo !== 'traslado' && body.tropa_destino_id != null) throw new HttpError(400, 'La tropa de destino solo corresponde a un traslado.');
    if (payload.destino_id === payload.predio_id) throw new HttpError(400, 'El destino debe ser otro predio.');
    if (tipo === 'correccion' && !payload.motivo) throw new HttpError(400, 'La correccion requiere motivo.');
    return payload;
}

// Contrato compartido con los fixtures IoT: Existencias/{predio_id}_{tropa_id}.
// quantity verifica ambos campos para rechazar posibles colisiones de ids.
function balanceId(predioId, tropaId) {
    return `${documentId(predioId)}_${documentId(tropaId)}`;
}

function quantity(snapshot, predioId, tropaId) {
    if (!snapshot.exists) return 0;
    const data = snapshot.data();
    if (data.predio_id !== predioId || data.tropa_id !== tropaId
        || !Number.isSafeInteger(data.cantidad) || data.cantidad < 0 || data.cantidad > MAX_QUANTITY) {
        throw new HttpError(409, 'La existencia almacenada es inconsistente.');
    }
    return data.cantidad;
}

function required(snapshot, name) {
    if (!snapshot.exists) throw new HttpError(404, `${name} no encontrado.`);
    return snapshot.data();
}

function activePlot(snapshot) {
    const data = required(snapshot, 'Predio');
    if (data.archivado) throw new HttpError(409, 'El predio esta archivado.');
    return data;
}

function isActiveSession(data) {
    return Boolean(data) && data.saved !== true && ACTIVE_SESSION_STATUSES.has(data.status);
}

function publicMovement(snapshot) {
    const { payload_hash, ...data } = snapshot.data();
    const fecha = data.fecha?.toDate ? data.fecha.toDate() : data.fecha;
    return { ...data, id: snapshot.id, fecha: fecha instanceof Date ? fecha.toISOString() : fecha };
}

function createFarmService(db) {
    const farm = uid => db.collection('Usuarios').doc(documentId(uid)).collection('Fincas').doc('general');
    const collection = (uid, name) => farm(uid).collection(name);

    async function occupiedHerds(tx, uid, predioId) {
        const balances = await tx.get(collection(uid, 'Existencias').where('predio_id', '==', predioId));
        const occupants = new Set();
        for (const doc of balances.docs) {
            const row = doc.data();
            if (quantity(doc, predioId, documentId(row.tropa_id)) > 0) occupants.add(row.tropa_id);
        }
        return occupants;
    }

    async function assertIncomingCapacity(tx, uid, predioId, plot, tropaId) {
        const occupants = await occupiedHerds(tx, uid, predioId);
        const limit = plotCapacity(plot);
        if (occupants.size > limit || (!occupants.has(tropaId) && occupants.size >= limit)) {
            throw new HttpError(409, `El predio admite hasta ${limit} tropa(s). Retira existencias o actualiza la ocupacion autorizada antes de ingresar otra tropa.`);
        }
    }

    // Leer el documento del dispositivo tambien cuando no existe hace que el
    // inicio concurrente de una sesion IoT provoque un reintento de Firestore.
    // El agente de conteo debe persistir predio_id/tropa_id en IotSessions.
    async function ensureNoActiveCount(tx, uid, predioIds, tropaId = null) {
        const device = await tx.get(db.collection('IotDevices').doc(documentId(process.env.IOT_DEVICE_ID || 'jetson-01')));
        const lease = device.data();
        if (lease && lease.uid === uid && lease.lease_until > Math.floor(Date.now() / 1000)) {
            if (!lease.session_id) throw new HttpError(409, 'Hay una reserva de conteo activa sin contexto.');
            if (!/^[a-f0-9]{32}$/.test(lease.session_id)) throw new HttpError(409, 'Hay una reserva de conteo activa sin contexto valido.');
            const snapshot = await tx.get(db.collection('IotSessions').doc(lease.session_id));
            const session = snapshot.data();
            if (!session || session.uid !== uid || !session.predio_id) {
                throw new HttpError(409, 'Hay una sesion de conteo activa sin contexto valido.');
            }
            if (predioIds.includes(session.predio_id) && (tropaId === null || session.tropa_id == null || session.tropa_id === tropaId)) {
                throw new HttpError(409, 'Hay un conteo activo sobre la existencia afectada.');
            }
        }

        // El lease del equipo puede vencer por una desconexion BLE o porque la
        // app se cerro. La sesion sigue siendo la fuente de verdad: nunca se
        // permite cambiar existencias mientras siga PENDING/STARTED/RUNNING.
        const sessions = await tx.get(db.collection('IotSessions').where('uid', '==', uid));
        for (const snapshot of sessions.docs) {
            const session = snapshot.data();
            if (!isActiveSession(session)) continue;
            // Las sesiones anteriores a este modelo no tienen predio_id. No
            // pueden afectar existencias del modelo nuevo y no deben bloquear
            // la transicion del ganadero. Un lease vigente sin contexto se
            // sigue rechazando en la comprobacion anterior.
            if (!session.predio_id) continue;
            if (predioIds.includes(session.predio_id)
                && (tropaId === null || session.tropa_id == null || session.tropa_id === tropaId)) {
                throw new HttpError(409, 'Hay un conteo activo sobre la existencia afectada.');
            }
        }
    }

    async function getFarm(uid) {
        const snapshot = await farm(uid).get();
        return { id: 'general', nombre: snapshot.data()?.nombre || '' };
    }

    async function updateFarm(uid, input) {
        const body = fields(input, new Set(['nombre']));
        const result = { nombre: text(body.nombre, 'Nombre de finca') };
        await farm(uid).set(result, { merge: true });
        return { id: 'general', ...result };
    }

    async function list(uid, name) {
        const snapshot = await collection(uid, name).get();
        return snapshot.docs.map(doc => name === 'Predios' ? publicPlot(doc.data(), doc.id)
            : { ...doc.data(), id: doc.id }).sort((a, b) => a.id.localeCompare(b.id));
    }

    async function createPlot(uid, input) {
        return (await registerWithStock(uid, input, 'predio')).predio;
    }

    async function getPlot(uid, id) {
        const snapshot = await collection(uid, 'Predios').doc(documentId(id)).get();
        return publicPlot(required(snapshot, 'Predio'), snapshot.id);
    }

    async function updatePlot(uid, id, input) {
        const data = plotPayload(input, true);
        const ref = collection(uid, 'Predios').doc(documentId(id));
        return db.runTransaction(async tx => {
            const existing = activePlot(await tx.get(ref));
            if (Object.hasOwn(data, 'max_tropas')) {
                const occupants = await occupiedHerds(tx, uid, ref.id);
                if (occupants.size > data.max_tropas) throw new HttpError(409, 'No puedes reducir los cupos mientras haya mas tropas con existencias. Traslada o vende ese ganado primero.');
            }
            if (Object.hasOwn(data, 'max_tropas') && data.max_tropas !== plotCapacity(existing)) await ensureNoActiveCount(tx, uid, [ref.id]);
            const nextUse = data.uso ?? existing.uso ?? 'mixto';
            if (nextUse !== (existing.uso ?? 'mixto')) {
                const balances = await tx.get(collection(uid, 'Existencias').where('predio_id', '==', ref.id));
                for (const snapshot of balances.docs) {
                    const row = snapshot.data();
                    if (quantity(snapshot, ref.id, row.tropa_id) <= 0) continue;
                    const herd = await tx.get(collection(uid, 'Tropas').doc(row.tropa_id));
                    if (!herd.exists) continue;
                    if (!acceptsHerd(nextUse, herdType(herd.data()))) {
                        throw new HttpError(409,
                            'No puedes cambiar el uso del predio mientras tenga tropas incompatibles. Traslada ese ganado primero.');
                    }
                }
            }
            if (Object.keys(data).length) tx.update(ref, data);
            return publicPlot({ ...existing, ...data }, ref.id);
        });
    }

    async function archivePlot(uid, id) {
        id = documentId(id);
        const ref = collection(uid, 'Predios').doc(id);
        return db.runTransaction(async tx => {
            const data = required(await tx.get(ref), 'Predio');
            const balances = await tx.get(collection(uid, 'Existencias').where('predio_id', '==', id));
            for (const snapshot of balances.docs) {
                if (quantity(snapshot, id, snapshot.data().tropa_id) !== 0) throw new HttpError(409, 'El predio tiene existencias.');
            }
            await ensureNoActiveCount(tx, uid, [id]);
            tx.update(ref, { archivado: true });
            return publicPlot({ ...data, archivado: true }, id);
        });
    }

    async function createHerd(uid, input) {
        return (await registerWithStock(uid, input, 'tropa')).tropa;
    }

    // El alta, su primera existencia y el movimiento se confirman juntos.
    // El request_id identifica tambien los documentos nuevos: un reintento no
    // crea otro predio/tropa ni vuelve a sumar o trasladar animales.
    async function registerWithStock(uid, input, kind) {
        const allowed = kind === 'predio' ? PLOT_FIELDS : new Set(['nombre', 'tipo']);
        const body = fields(input, new Set([...allowed, 'request_id', 'ganado']));
        const requestId = hexId(body.request_id);
        const metadata = Object.fromEntries(Object.entries(body).filter(([key]) => allowed.has(key)));
        const data = kind === 'predio' ? plotPayload(metadata) : herdPayload(metadata);
        const stock = fields(body.ganado, new Set(['cantidad', 'predio_id', 'tropa_id', 'nueva_tropa', 'origen_predio_id', 'origen_tropa_id']));
        if (typeof stock.cantidad !== 'number') throw new HttpError(400, 'Cantidad debe ser un entero.');
        const amount = integer(stock.cantidad, 'Cantidad inicial', 1, MAX_QUANTITY);
        const plot = kind === 'predio' ? { id: requestId, data } : null;
        const plotId = plot ? plot.id : documentId(stock.predio_id);
        if (plot && stock.predio_id != null) throw new HttpError(400, 'El predio se asigna al crear el registro.');
        let herd = kind === 'tropa' ? { id: requestId, data } : null;
        if (kind === 'tropa' && (stock.nueva_tropa != null || stock.tropa_id != null)) {
            throw new HttpError(400, 'La tropa se asigna al crear el registro.');
        }
        if (kind === 'predio') {
            if ((stock.tropa_id != null) === (stock.nueva_tropa != null)) {
                throw new HttpError(400, 'Selecciona una tropa existente o registra una nueva.');
            }
            if (stock.nueva_tropa != null) herd = { id: requestId, data: herdPayload(stock.nueva_tropa) };
        }
        const herdId = herd ? herd.id : documentId(stock.tropa_id);
        const transfer = stock.origen_predio_id != null || stock.origen_tropa_id != null;
        const movement = movementPayload({
            request_id: requestId,
            tipo: transfer ? 'traslado' : herd ? 'inicial' : 'compra',
            predio_id: transfer ? documentId(stock.origen_predio_id) : plotId,
            tropa_id: transfer ? documentId(stock.origen_tropa_id) : herdId,
            ...(transfer ? { destino_id: plotId, tropa_destino_id: herdId } : {}),
            cantidad: amount,
            motivo: transfer ? 'Asignacion por traslado al registrar' : 'Ganado inicial declarado al registrar',
        });
        const hash = createHash('sha256').update(JSON.stringify({ kind, data, plotId, herd, herdId, movement })).digest('hex');
        const receipt = collection(uid, 'Registros').doc(requestId);
        return db.runTransaction(async tx => {
            const previous = await tx.get(receipt);
            if (previous.exists) {
                if (previous.data().payload_hash !== hash) throw new HttpError(409, 'Solicitud ya utilizada con otros datos.');
                return previous.data().resultado;
            }
            for (const [name, entity] of [['Predios', plot], ['Tropas', herd]]) {
                if (entity && (await tx.get(collection(uid, name).doc(entity.id))).exists) {
                    throw new HttpError(409, 'El identificador del registro ya existe.');
                }
            }
            const result = await applyMovement(tx, uid, movement, { plot, herd });
            const response = { movimiento_id: result.id };
            if (plot) {
                tx.create(collection(uid, 'Predios').doc(plot.id), { ...plot.data, existencias_actualizadas: new Date() });
                response.predio = publicPlot(plot.data, plot.id);
            }
            if (herd) {
                tx.create(collection(uid, 'Tropas').doc(herd.id), herd.data);
                response.tropa = { ...herd.data, id: herd.id };
            }
            tx.create(receipt, { payload_hash: hash, resultado: response });
            return response;
        });
    }

    async function updateHerd(uid, id, input) {
        const data = herdPayload(input, true);
        const ref = collection(uid, 'Tropas').doc(documentId(id));
        return db.runTransaction(async tx => {
            const existing = required(await tx.get(ref), 'Tropa');
            const nextType = data.tipo ?? herdType(existing);
            if (nextType !== herdType(existing)) {
                const balances = await tx.get(collection(uid, 'Existencias').where('tropa_id', '==', ref.id));
                for (const snapshot of balances.docs) {
                    const row = snapshot.data();
                    if (quantity(snapshot, row.predio_id, ref.id) <= 0) continue;
                    const plot = await tx.get(collection(uid, 'Predios').doc(row.predio_id));
                    if (!plot.exists) continue;
                    if (!acceptsHerd(plot.data().uso ?? 'mixto', nextType)) {
                        throw new HttpError(409,
                            'No puedes cambiar el tipo de tropa mientras tenga existencias en predios incompatibles. Traslada ese ganado primero.');
                    }
                }
            }
            if (Object.keys(data).length) tx.update(ref, data);
            return { ...existing, ...data, id: ref.id };
        });
    }

    async function listBalances(uid) {
        const snapshot = await collection(uid, 'Existencias').get();
        return snapshot.docs.map(doc => {
            const data = doc.data();
            return { predio_id: data.predio_id, tropa_id: data.tropa_id, cantidad: quantity(doc, data.predio_id, data.tropa_id) };
        }).sort((a, b) => a.predio_id.localeCompare(b.predio_id) || a.tropa_id.localeCompare(b.tropa_id));
    }

    async function listMovements(uid, options = {}) {
        const limit = integer(options.limit === undefined ? 50 : options.limit, 'Limite', 1, 100);
        const predioId = options.predio_id === undefined || options.predio_id === null || options.predio_id === ''
            ? null : documentId(options.predio_id);
        const tropaId = options.tropa_id === undefined || options.tropa_id === null || options.tropa_id === ''
            ? null : documentId(options.tropa_id);
        let position = null;
        if (options.cursor !== undefined) {
            try {
                if (typeof options.cursor !== 'string' || options.cursor.length > 512 || !/^[A-Za-z0-9_-]+$/.test(options.cursor)) throw new Error('cursor');
                const values = JSON.parse(Buffer.from(options.cursor, 'base64url').toString('utf8'));
                if (!Array.isArray(values) || values.length !== 2 || typeof values[0] !== 'string'
                    || new Date(values[0]).toISOString() !== values[0]) throw new Error('cursor');
                hexId(values[1]);
                position = values;
            } catch {
                throw new HttpError(400, 'Cursor de movimientos invalido.');
            }
        }
        const matches = data => (!predioId || data.predio_id === predioId || data.destino_id === predioId)
            && (!tropaId || data.tropa_id === tropaId || data.tropa_destino_id === tropaId);
        const batchSize = 50;
        const found = [];
        while (found.length < limit + 1) {
            let query = collection(uid, 'Movimientos')
                .orderBy('fecha', 'desc')
                .orderBy(FieldPath.documentId(), 'desc');
            if (position) query = query.startAfter(new Date(position[0]), position[1]);
            const snapshot = await query.limit(batchSize).get();
            for (const doc of snapshot.docs) {
                if (matches(doc.data())) found.push(doc);
                if (found.length >= limit + 1) break;
            }
            if (snapshot.docs.length < batchSize || found.length >= limit + 1) break;
            const last = snapshot.docs.at(-1);
            const fecha = last.data().fecha;
            const iso = fecha?.toDate ? fecha.toDate().toISOString()
                : fecha instanceof Date ? fecha.toISOString() : new Date(fecha).toISOString();
            position = [iso, last.id];
        }
        const movimientos = found.slice(0, limit).map(publicMovement);
        const last = movimientos.at(-1);
        const next_cursor = found.length > limit
            ? Buffer.from(JSON.stringify([last.fecha, last.id])).toString('base64url') : null;
        return { movimientos, next_cursor };
    }

    async function createMovement(uid, input) {
        const payload = movementPayload(input);
        return db.runTransaction(tx => applyMovement(tx, uid, payload));
    }

    async function applyMovement(tx, uid, payload, created = {}) {
        const hash = createHash('sha256').update(JSON.stringify(payload)).digest('hex');
        const movementRef = collection(uid, 'Movimientos').doc(payload.request_id);
        const prior = await tx.get(movementRef);
        if (prior.exists) {
            if (created.plot || created.herd) throw new HttpError(409, 'Solicitud ya utilizada en un movimiento.');
            if (prior.data().payload_hash !== hash) throw new HttpError(409, 'Solicitud ya utilizada con otros datos.');
            return publicMovement(prior);
        }

        const sourceHerd = created.herd?.id === payload.tropa_id ? created.herd.data : required(
            await tx.get(collection(uid, 'Tropas').doc(payload.tropa_id)), 'Tropa');
        const sourceType = herdType(sourceHerd);
        if (sourceType === 'engorda' && ['compra', 'nacimiento'].includes(payload.tipo)) {
            throw new HttpError(409,
                'Las tropas de engorda no admiten compras ni nacimientos. Registra el ingreso en una tropa general y traslada los animales seleccionados a engorda.');
        }
        const sourcePlot = created.plot?.id === payload.predio_id ? created.plot.data : activePlot(
            await tx.get(collection(uid, 'Predios').doc(payload.predio_id)));
        // Las salidas y correcciones negativas se permiten aunque una
        // existencia heredada no coincida con el uso actual: el ganadero
        // debe poder retirar o mover ese ganado. Las entradas sí exigen
        // compatibilidad.
        const sourceIncoming = ['inicial', 'compra', 'nacimiento'].includes(payload.tipo)
            || (payload.tipo === 'correccion' && payload.cantidad > 0);
        if (sourceIncoming) {
            assertAcceptsHerd(sourcePlot.uso ?? 'mixto', sourceType, sourcePlot.nombre);
            await assertIncomingCapacity(tx, uid, payload.predio_id, sourcePlot, payload.tropa_id);
        }

        const destTropaId = payload.tropa_destino_id ?? payload.tropa_id;
        let destType = sourceType;
        if (payload.destino_id) {
            const destinationPlot = created.plot?.id === payload.destino_id ? created.plot.data : activePlot(
                await tx.get(collection(uid, 'Predios').doc(payload.destino_id)));
            if (destTropaId !== payload.tropa_id) {
                const destinationHerd = created.herd?.id === destTropaId ? created.herd.data : required(
                    await tx.get(collection(uid, 'Tropas').doc(destTropaId)), 'Tropa de destino');
                destType = herdType(destinationHerd);
            }
            if (sourceType === 'engorda' && destType === 'general') {
                throw new HttpError(409,
                    'No se permite trasladar ganado de engorda a una tropa general. Usa una tropa de engorda como destino.');
            }
            assertAcceptsHerd(destinationPlot.uso ?? 'mixto', destType,
                destinationPlot.nombre, ' Revisa el tipo de tropa de destino.');
            await assertIncomingCapacity(tx, uid, payload.destino_id, destinationPlot, destTropaId);
        }

        const sourceRef = collection(uid, 'Existencias')
            .doc(balanceId(payload.predio_id, payload.tropa_id));
        const sourceSnapshot = await tx.get(sourceRef);
        const sourceCurrent = quantity(sourceSnapshot, payload.predio_id, payload.tropa_id);
        // Seleccionar animales generales para engorda conserva el resto
        // de la tropa en el origen, incluso cuando ese predio tiene un cupo.
        const selectionForFattening = sourceType === 'general' && destType === 'engorda';
        if (payload.tipo === 'traslado' && !selectionForFattening
            && plotCapacity(sourcePlot) === 1 && payload.cantidad !== sourceCurrent) {
            throw new HttpError(409, 'Este predio admite una tropa y exige traslado completo de su existencia local. Registra primero la venta o baja si corresponde.');
        }
        if (payload.tipo === 'inicial' && sourceSnapshot.exists) {
            throw new HttpError(409, 'La existencia ya fue inicializada.');
        }
        const outgoing = ['traslado', 'venta', 'baja'].includes(payload.tipo);
        const sourceNext = sourceCurrent + (outgoing ? -payload.cantidad : payload.cantidad);
        if (!Number.isSafeInteger(sourceNext) || sourceNext < 0 || sourceNext > MAX_QUANTITY) {
            throw new HttpError(409, 'El movimiento deja una existencia fuera de los limites permitidos.');
        }

        let destination = null;
        if (payload.destino_id) {
            const destinationRef = collection(uid, 'Existencias')
                .doc(balanceId(payload.destino_id, destTropaId));
            const destinationSnapshot = await tx.get(destinationRef);
            const destinationCurrent = quantity(
                destinationSnapshot, payload.destino_id, destTropaId,
            );
            const destinationNext = destinationCurrent + payload.cantidad;
            if (!Number.isSafeInteger(destinationNext) || destinationNext < 0 || destinationNext > MAX_QUANTITY) {
                throw new HttpError(409, 'El movimiento deja una existencia fuera de los limites permitidos.');
            }
            destination = {
                ref: destinationRef,
                data: {
                    predio_id: payload.destino_id,
                    tropa_id: destTropaId,
                    cantidad: destinationNext,
                },
            };
        }

        await ensureNoActiveCount(tx, uid, [payload.predio_id], payload.tropa_id);
        if (payload.destino_id) {
            await ensureNoActiveCount(tx, uid, [payload.destino_id], destTropaId);
        }

        // Todas las lecturas (incluidos lease y sesion) terminan antes de escribir.
        const data = {
            ...payload,
            tropa_origen_tipo: sourceType,
            tropa_destino_tipo: payload.destino_id ? destType : null,
            usuario_uid: uid,
            payload_hash: hash,
            fecha: new Date(),
        };
        tx.set(sourceRef, {
            predio_id: payload.predio_id,
            tropa_id: payload.tropa_id,
            cantidad: sourceNext,
        });
        if (destination) tx.set(destination.ref, destination.data);
        // Todos los movimientos escriben el mismo documento de predio:
        // dos ingresos a saldos distintos compiten por este control y
        // revalidan los cupos tras el reintento de Firestore.
        if (created.plot?.id !== payload.predio_id) tx.update(collection(uid, 'Predios').doc(payload.predio_id), { existencias_actualizadas: new Date() });
        if (payload.destino_id && created.plot?.id !== payload.destino_id) tx.update(collection(uid, 'Predios').doc(payload.destino_id), { existencias_actualizadas: new Date() });
        tx.create(movementRef, data);
        return publicMovement({ id: movementRef.id, data: () => data });
    }
    return {
        getFarm, updateFarm,
        listPlots: uid => list(uid, 'Predios'), getPlot, createPlot, updatePlot, archivePlot,
        listHerds: uid => list(uid, 'Tropas'), createHerd, updateHerd,
        listBalances, listMovements, createMovement,
    };
}

module.exports = { createFarmService, balanceId, MAX_QUANTITY };
