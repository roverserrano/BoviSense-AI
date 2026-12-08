const { db, FieldValue } = require('../config/firebaseAdmin');
const { FieldPath, Timestamp } = require('firebase-admin/firestore');
const { object, text, integer, documentId, hexId, HttpError, respondError } = require('../utils/validation');
const { createIotService } = require('../services/iotService');
const iot = createIotService(db);
const clockSync = require('../services/clockSyncService').createClockSyncService(db);

function serializeTimestamp(value) {
    if (!value) return null;
    if (typeof value.toDate === 'function') return value.toDate().toISOString();
    if (value instanceof Date) return value.toISOString();

    const parsed = new Date(value);
    return Number.isNaN(parsed.getTime()) ? null : parsed.toISOString();
}

function toInt(value) {
    if (typeof value === 'number') return Math.trunc(value);
    return Number.parseInt(value, 10) || 0;
}

function toDouble(value) {
    if (typeof value === 'number') return value;
    return Number.parseFloat(value) || 0;
}

function getRefs(uid) {
    const userRef = db.collection('Usuarios').doc(uid);

    return {
        userRef,
        configRef: userRef.collection('ConfiguracionSistema').doc('general'),
        deviceRef: userRef.collection('DispositivosConteo').doc('prototipo'),
        conteosRef: userRef.collection('Conteos'),
        alertasRef: userRef.collection('Alertas'),
    };
}

function mapConfiguracion(doc) {
    if (!doc.exists) return null;
    const data = doc.data() || {};

    return {
        id: doc.id,
        nombre_finca: (data.nombre_finca || '').toString(),
        cantidad_esperada: toInt(data.cantidad_esperada),
        fecha_actualizacion: serializeTimestamp(data.fecha_actualizacion),
    };
}

function mapDispositivo(doc) {
    if (!doc.exists) return null;
    const data = doc.data() || {};

    return {
        id: doc.id,
        nombre_dispositivo: (data.nombre_dispositivo || '').toString(),
        tipo_dispositivo: (data.tipo_dispositivo || '').toString(),
        estado_conexion: (data.estado_conexion || 'desconocido').toString(),
        ultima_sincronizacion: serializeTimestamp(data.ultima_sincronizacion),
        version_modelo: (data.version_modelo || '').toString(),
        estado_operativo: (data.estado_operativo || '').toString(),
        nivel_bateria: toDouble(data.nivel_bateria),
        coordenadas_gps: (data.coordenadas_gps || '').toString(),
        modo_operacion: (data.modo_operacion || 'lora').toString(),
    };
}

function isPlaceholderDispositivo(data) {
    const estadoConexion = (data.estado_conexion || '').toString();
    const estadoOperativo = (data.estado_operativo || '').toString();
    const nombre = (data.nombre_dispositivo || '').toString();

    return (
        nombre === 'BoviSense Bridge' &&
        estadoConexion === 'desconocido' &&
        estadoOperativo === 'pendiente'
    );
}

function mapConteo(doc) {
    const data = doc.data() || {};

    return {
        id: doc.id,
        ...mapContext(data),
        session_id: data.session_id ?? null,
        device_id: data.device_id ?? null,
        fecha_hora_inicio: serializeTimestamp(data.fecha_hora_inicio),
        fecha_hora_fin: serializeTimestamp(data.fecha_hora_fin),
        fecha_guardado: serializeTimestamp(data.fecha_guardado),
        cantidad_detectada: toInt(data.cantidad_detectada),
        cantidad_esperada: toInt(data.cantidad_esperada),
        diferencia: toInt(data.diferencia),
        estado_conteo: (data.estado_conteo || '').toString(),
        origen: (data.origen || 'lora').toString(),
        resumen: (data.resumen || '').toString(),
        observaciones: (data.observaciones || '').toString(),
    };
}

function mapContext(data) {
    return {
        predio_id: data.predio_id ?? null,
        tropa_id: data.tropa_id ?? null,
        tropa_nombre: data.tropa_nombre ?? null,
        tropa_tipo: data.tropa_tipo ?? null,
        observaciones_iniciales: data.observaciones_iniciales ?? '',
        nombre_finca: data.nombre_finca ?? '',
        nombre_predio: data.predio_id
            ? (data.nombre_predio ?? '')
            : 'Histórico anterior · Predio no registrado',
        municipio: data.municipio ?? null,
        superficie_ha: data.superficie_ha ?? null,
        uso: data.uso ?? null,
        ...(typeof data.ubicacion === 'string' ? { ubicacion: data.ubicacion } : {}),
        ...Object.fromEntries(['departamento', 'comunidad']
            .filter(key => data[key] !== undefined).map(key => [key, data[key]])),
        operador_nombre: data.operador_nombre ?? '',
        tropas_incluidas: data.tropas_incluidas ?? [],
        tropas_incluidas_nombres: data.tropas_incluidas_nombres ?? [],
        lugar_paso: data.lugar_paso ?? '',
        estado_sesion: data.estado_sesion ?? null,
        resultado_autenticado: data.resultado_autenticado === true,
        duracion_segundos: Number.isSafeInteger(data.duracion_segundos) ? data.duracion_segundos : null,
    };
}

function mapAlerta(doc) {
    const data = doc.data() || {};

    return {
        id: doc.id,
        ...mapContext(data),
        session_id: data.session_id ?? null,
        mensaje: (data.mensaje || '').toString(),
        fecha_hora: serializeTimestamp(data.fecha_hora),
        tipo: (data.tipo || 'informativa').toString(),
        nivel: (data.nivel || 'baja').toString(),
        leida: Boolean(data.leida),
    };
}

function logGanadero(req, message, data = {}) {
    console.log('[GANADERO]', {
        requestId: req.requestId,
        uid: req.user?.uid,
        step: message,
        ...data,
    });
}

function timestampMillis(value) {
    if (!value) return 0;
    if (typeof value.toMillis === 'function') return value.toMillis();
    if (typeof value.toDate === 'function') return value.toDate().getTime();
    if (value instanceof Date) return value.getTime();
    const parsed = new Date(value);
    return Number.isNaN(parsed.getTime()) ? 0 : parsed.getTime();
}

async function getConfigDoc(uid, refs) {
    const current = await refs.configRef.get();
    if (current.exists) return current;

    const legacy = await db.collection('ConfiguracionSistema')
        .where('uid', '==', uid)
        .limit(1)
        .get();
    return legacy.docs[0] || current;
}

function parseFilters(query = {}) {
    const filters = {};
    for (const key of ['predio_id', 'tropa_id']) {
        if (query[key] !== undefined) filters[key] = documentId(query[key]);
    }
    for (const [key, value] of [
        ['desde', query.desde ?? query.fecha_desde], ['hasta', query.hasta ?? query.fecha_hasta],
    ]) {
        if (value === undefined) continue;
        if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}(?:\.\d{1,3})?(?:Z|[+-]\d{2}:\d{2}))?$/.test(value)) {
            throw new HttpError(400, 'Fecha de filtro invalida.');
        }
        const day = value.slice(0, 10);
        const parsedDay = new Date(`${day}T00:00:00Z`);
        const millis = Date.parse(value.length === 10 ? `${day}T00:00:00Z` : value);
        if (!Number.isFinite(millis) || Number.isNaN(parsedDay.getTime()) || parsedDay.toISOString().slice(0, 10) !== day) {
            throw new HttpError(400, 'Fecha de filtro invalida.');
        }
        filters[key] = millis + (key === 'hasta' && value.length === 10 ? 86400000 - 1 : 0);
    }
    if (filters.desde !== undefined && filters.hasta !== undefined && filters.desde > filters.hasta) {
        throw new HttpError(400, 'El rango de fechas no es valido.');
    }
    return filters;
}

function matchesFilters(doc, sortField, filters) {
    const data = doc.data() || {};
    // Un registro sin predio solo tiene sentido en la vista global.
    if ((filters.predio_id || filters.tropa_id) && !data.predio_id) return false;
    if (filters.predio_id && data.predio_id !== filters.predio_id) return false;
    if (filters.tropa_id && data.tropa_id !== filters.tropa_id) return false;
    const millis = timestampMillis(data[sortField]);
    return (filters.desde === undefined || millis >= filters.desde)
        && (filters.hasta === undefined || millis <= filters.hasta);
}

function compareDocs(a, b, sortField) {
    const difference = timestampMillis(b.data()?.[sortField]) - timestampMillis(a.data()?.[sortField]);
    return difference || (a.id < b.id ? 1 : a.id > b.id ? -1 : 0);
}

async function dashboardRecords(uid, ref, name, sortField, filters) {
    const [current, legacy] = await Promise.all([
        ref.get(), db.collection(name).where('uid', '==', uid).get(),
    ]);
    const currentById = new Map(current.docs.map(doc => [doc.id, doc]));
    const all = [...legacy.docs, ...current.docs]
        .filter(doc => matchesFilters(currentById.get(doc.id) || doc, sortField, filters));
    const unique = new Map(all.map(doc => [doc.id, doc]));
    return {
        recent: [...unique.values()].sort((a, b) => compareDocs(a, b, sortField)).slice(0, 5),
        total: all.length,
        pending: all.filter(doc => (currentById.get(doc.id) || doc).data().leida === false).length,
    };
}

// Cursor compuesto `fechaEnMillis_id`. La fecha sola no basta cuando varios
// registros comparten el mismo instante (importaciones o conteos seguidos):
// el cursor temporal excluia todo el grupo y los registros restantes quedaban
// inaccesibles. Se sigue aceptando un cursor antiguo (solo fecha): en ese caso
// se omite el grupo completo, como antes.
function parseCursor(value) {
    if (!value) return null;
    const text = String(value);
    const separator = text.indexOf('_');
    if (separator > 0) {
        const millis = Number(text.slice(0, separator));
        const id = text.slice(separator + 1);
        if (Number.isFinite(millis) && id) return { millis, id };
    }
    const parsed = new Date(text);
    return Number.isNaN(parsed.getTime()) ? null : { millis: parsed.getTime(), id: '' };
}

function isBeforeCursor(doc, sortField, cursor) {
    if (!cursor) return true;
    const millis = timestampMillis(doc.data()?.[sortField]);
    if (millis !== cursor.millis) return millis < cursor.millis;
    return doc.id < cursor.id;
}

// Lista mezclando la subcoleccion del usuario con la coleccion heredada y
// devuelve un cursor real.
//
// Antes solo se pedia `limit + 1` de la subcoleccion y el cursor excluia toda
// la fecha: con mas registros que la pagina compartiendo fecha, los sobrantes
// no se recuperaban en ninguna pagina. Ahora el cursor es (fecha, id), el
// orden desempata por id descendente y la subcoleccion se consulta con
// `startAfter` compuesto, sin partir grupos: un grupo mas grande que la pagina
// se recorre en varias paginas. La coleccion heredada (sin indice para
// ordenar) se filtra en memoria con el mismo criterio dentro de una ventana
// acotada.
const LEGACY_SCAN_LIMIT = 200;
async function listOwnedMerged(uid, refs, name, sortField, cursorValue, limit = 30, filters = {}) {
    const ref = name === 'Conteos' ? refs.conteosRef : refs.alertasRef;
    const cursor = parseCursor(cursorValue);
    const fetchLimit = limit + 1;
    const legacy = await db.collection(name).where('uid', '==', uid).limit(LEGACY_SCAN_LIMIT).get();
    const docsById = new Map();
    // La version actual prevalece incluso si cambio de fecha o de contexto.
    const canonicalLegacy = await Promise.all(legacy.docs.map(async doc => {
        const current = await ref.doc(doc.id).get();
        return current.exists ? current : doc;
    }));
    for (const doc of canonicalLegacy) {
        if (!isBeforeCursor(doc, sortField, cursor) || !matchesFilters(doc, sortField, filters)) continue;
        docsById.set(doc.id, doc);
    }
    let position = cursor;
    let matchingCurrent = 0;
    // Avanzar entre otros predios hasta reunir suficientes coincidencias.
    while (matchingCurrent < fetchLimit) {
        let request = ref.orderBy(sortField, 'desc')
            .orderBy(FieldPath.documentId(), 'desc').limit(fetchLimit);
        if (position) request = request.startAfter(Timestamp.fromMillis(position.millis), position.id);
        const batch = await request.get();
        for (const doc of batch.docs) {
            if (!matchesFilters(doc, sortField, filters)) continue;
            docsById.set(doc.id, doc);
            matchingCurrent += 1;
        }
        if (batch.docs.length < fetchLimit) break;
        const last = batch.docs[batch.docs.length - 1];
        position = { millis: timestampMillis(last.data()?.[sortField]), id: last.id };
    }
    const docs = [...docsById.values()].sort((a, b) => compareDocs(a, b, sortField));

    const page = docs.slice(0, limit);
    const last = page[page.length - 1];
    const hasMore = docs.length > page.length;
    return {
        docs: page,
        next_cursor: hasMore && last
            ? `${timestampMillis(last.data()?.[sortField])}_${last.id}`
            : null,
    };
}

async function getOwnedDoc(uid, refs, name, id) {
    const ref = name === 'Conteos' ? refs.conteosRef : refs.alertasRef;
    const current = await ref.doc(id).get();
    if (current.exists) return current;

    const legacy = await db.collection(name).doc(id).get();
    if (legacy.exists && legacy.data()?.uid === uid) return legacy;
    return current;
}

async function getDispositivo(uid) {
    const { deviceRef } = getRefs(uid);
    const current = await deviceRef.get();

    if (!current.exists) return null;

    const data = current.data() || {};
    if (isPlaceholderDispositivo(data)) return null;

    return mapDispositivo(current);
}

async function loadPredioSummary(uid, predioId) {
    const farmRef = db.collection('Usuarios').doc(uid)
        .collection('Fincas').doc('general');
    const [predio, tropas, stocks] = await Promise.all([
        farmRef.collection('Predios').doc(predioId).get(),
        farmRef.collection('Tropas').get(),
        farmRef.collection('Existencias').where('predio_id', '==', predioId).get(),
    ]);
    const names = new Map(tropas.docs.map(doc => [doc.id, (doc.data().nombre || '').toString()]));
    const types = new Map(tropas.docs.map(doc => [doc.id,
        doc.data().tipo === 'engorda' ? 'engorda' : 'general']));
    const existencias = stocks.docs.map(doc => {
        const data = doc.data();
        return {
            tropa_id: data.tropa_id,
            tropa_nombre: names.get(data.tropa_id) || data.tropa_id,
            tropa_tipo: types.get(data.tropa_id) || 'general',
            cantidad: toInt(data.cantidad),
        };
    }).sort((a, b) => a.tropa_id.localeCompare(b.tropa_id));
    return {
        ...(predio.exists ? predio.data() : {}),
        id: predioId,
        ganado_presente: existencias.reduce((sum, item) => sum + item.cantidad, 0),
        existencias,
    };
}

async function loadFarmSummary(uid) {
    const farmRef = db.collection('Usuarios').doc(uid)
        .collection('Fincas').doc('general');
    const [farm, predios, tropas, stocks] = await Promise.all([
        farmRef.get(), farmRef.collection('Predios').get(),
        farmRef.collection('Tropas').get(), farmRef.collection('Existencias').get(),
    ]);
    return {
        id: 'general',
        nombre: farm.exists ? (farm.data().nombre || '').toString() : '',
        total_declarado: stocks.docs.reduce((sum, doc) => sum + toInt(doc.data().cantidad), 0),
        predios_activos: predios.docs.filter(doc => doc.data().archivado !== true).length,
        tropas: tropas.docs.length,
    };
}

function calcularDiferencia(cantidadEsperada, cantidadDetectada) {
    return cantidadDetectada - cantidadEsperada;
}

function buildResumen(cantidadDetectada, cantidadEsperada, diferencia) {
    if (diferencia === 0) {
        return `Conteo exitoso. Se detectaron ${cantidadDetectada} animales, coincidiendo con la cantidad esperada.`;
    }

    if (diferencia > 0) {
        return `Conteo finalizado. Se detectaron ${cantidadDetectada} animales, es decir ${diferencia} más de lo esperado.`;
    }

    return `Conteo finalizado. Se detectaron ${cantidadDetectada} animales, faltando ${Math.abs(diferencia)} respecto a lo esperado.`;
}

function buildAlertData(diferencia) {
    if (diferencia === 0) return null;

    const abs = Math.abs(diferencia);

    return {
        mensaje:
            diferencia > 0
                ? `Se detectó un excedente de ${abs} animales respecto a la cantidad esperada.`
                : `Se detectó un faltante de ${abs} animales respecto a la cantidad esperada.`,
        tipo: diferencia > 0 ? 'excedente' : 'faltante',
        nivel: abs >= 10 ? 'alta' : abs >= 4 ? 'media' : 'baja',
        leida: false,
        fecha_hora: FieldValue.serverTimestamp(),
    };
}

// Una sola lectura por origen para todas las tarjetas; evita recorrer el
// historial completo una vez por predio. La subcoleccion actual prevalece.
async function ultimosConteosPorPredio(req, res) {
    try {
        const { conteosRef } = getRefs(req.user.uid);
        const [current, legacy] = await Promise.all([
            conteosRef.get(), db.collection('Conteos').where('uid', '==', req.user.uid).get(),
        ]);
        const canonical = new Map([...legacy.docs, ...current.docs].map(doc => [doc.id, doc]));
        const latest = new Map();
        for (const doc of canonical.values()) {
            const predioId = doc.data()?.predio_id;
            if (typeof predioId !== 'string' || !predioId) continue;
            const previous = latest.get(predioId);
            if (!previous || compareDocs(doc, previous, 'fecha_hora_inicio') < 0) latest.set(predioId, doc);
        }
        return res.json({ conteos: [...latest.values()].map(mapConteo) });
    } catch (error) { return respondError(res, error); }
}

async function obtenerDashboard(req, res) {
    try {
        const refs = getRefs(req.user.uid);
        const filters = parseFilters(req.query);
        logGanadero(req, 'dashboard:start');
        const [config, device, counts, alerts, predioSummary, farmSummary] = await Promise.all([
            filters.predio_id
                ? iot.getContext(req.user.uid, filters.predio_id, filters.tropa_id)
                : getConfigDoc(req.user.uid, refs),
            getDispositivo(req.user.uid),
            dashboardRecords(req.user.uid, refs.conteosRef, 'Conteos', 'fecha_hora_inicio', filters),
            dashboardRecords(req.user.uid, refs.alertasRef, 'Alertas', 'fecha_hora', filters),
            filters.predio_id ? loadPredioSummary(req.user.uid, filters.predio_id) : null,
            filters.predio_id ? null : loadFarmSummary(req.user.uid),
        ]);
        const conteos = counts.recent.map(mapConteo);
        logGanadero(req, 'dashboard:loaded', {
            hasConfig: filters.predio_id ? true : config.exists,
            hasDevice: Boolean(device),
            conteos: counts.total,
            alertasPendientes: alerts.pending,
            recientes: conteos.length,
        });
        return res.json({
            configuracion: filters.predio_id
                ? { ...mapContext(config), cantidad_esperada: config.cantidad_esperada }
                : mapConfiguracion(config),
            dispositivo: device,
            resumen_predio: predioSummary
                ? { ...predioSummary, ultimo_conteo: conteos[0] || null }
                : null,
            resumen_finca: farmSummary,
            conteos_recientes: conteos, alertas_recientes: alerts.recent.map(mapAlerta),
            ultimo_conteo: conteos[0] || null, cantidad_conteos: counts.total,
            alertas_pendientes: alerts.pending, ultima_diferencia: conteos[0]?.diferencia || 0,
            diferencias_pendientes: alerts.pending,
        });
    } catch (error) { return respondError(res, error); }
}

async function obtenerConfiguracion(req, res) {
    try {
        const refs = getRefs(req.user.uid);
        const config = await getConfigDoc(req.user.uid, refs);
        logGanadero(req, 'configuracion:loaded', { hasConfig: config.exists });
        return res.json({ configuracion: mapConfiguracion(config) });
    } catch (error) { return respondError(res, error); }
}

async function guardarConfiguracion(req, res) {
    try {
        const refs = getRefs(req.user.uid);
        const body = object(req.body);
        const payload = {
            nombre_finca: text(body.nombre_finca, 'Nombre de finca'),
            cantidad_esperada: integer(body.cantidad_esperada, 'Cantidad esperada', 1),
        };
        await refs.configRef.set({ ...payload, fecha_actualizacion: FieldValue.serverTimestamp() }, { merge: true });
        return res.json({ configuracion: mapConfiguracion(await refs.configRef.get()), message: 'Configuracion guardada.' });
    } catch (error) { return respondError(res, error); }
}

async function obtenerDispositivo(req, res) {
    try { return res.json({ dispositivo: await getDispositivo(req.user.uid) }); }
    catch (error) { return respondError(res, error); }
}

async function registrarConteoReal(req, res) {
    try {
        const body = object(req.body);
        const sessionId = hexId(body.session_id);
        const observaciones = body.observaciones == null || body.observaciones === ''
            ? '' : text(body.observaciones, 'Observaciones', 1000);
        const verified = await iot.verify(req.user.uid, body.proof);
        if (verified.session !== sessionId || !verified.proof) throw new HttpError(400, 'Se requiere un resultado final autenticado.');
        const refs = getRefs(req.user.uid);
        const conteoRef = refs.conteosRef.doc(sessionId);
        const alertRef = refs.alertasRef.doc(sessionId);
        const created = await db.runTransaction(async tx => {
            const session = await tx.get(db.collection('IotSessions').doc(sessionId));
            const existing = await tx.get(conteoRef);
            if (!session.exists || session.data().uid !== req.user.uid) throw new HttpError(403, 'Sesion invalida.');
            if (existing.exists) return false;
            const data = session.data();
            if (!data.proof || data.count !== Number(verified.count)) throw new HttpError(409, 'El resultado de la sesion no coincide.');
            const cantidad = integer(data.count, 'Cantidad detectada');
            const esperada = integer(data.cantidad_esperada, 'Cantidad esperada', 1);
            const diferencia = calcularDiferencia(esperada, cantidad);
            const context = mapContext(data);
            const inicio = timestampMillis(data.started_at);
            const fin = timestampMillis(data.finished_at);
            const duracion = inicio > 0 && fin > 0
                ? Math.max(0, Math.round((fin - inicio) / 1000)) : null;
            tx.create(conteoRef, {
                ...context,
                estado_sesion: (data.status || 'RESULT').toString(),
                resultado_autenticado: true,
                duracion_segundos: duracion,
                observaciones, fecha_guardado: FieldValue.serverTimestamp(),
                fecha_hora_inicio: data.started_at, fecha_hora_fin: data.finished_at,
                cantidad_detectada: cantidad, cantidad_esperada: esperada, diferencia,
                estado_conteo: 'finalizado', origen: 'lora_autenticado', session_id: sessionId,
                device_id: data.device_id,
                resumen: buildResumen(cantidad, esperada, diferencia),
            });
            const alert = buildAlertData(diferencia);
            if (alert) tx.create(alertRef, { ...alert, ...context, session_id: sessionId });
            tx.set(refs.deviceRef, {
                nombre_dispositivo: 'BoviSense Bridge', tipo_dispositivo: 'ESP32 + LoRa + Jetson',
                ultima_sincronizacion: FieldValue.serverTimestamp(),
                estado_conexion: 'desconocido', estado_operativo: 'conteo_finalizado', modo_operacion: 'lora',
            }, { merge: true });
            tx.update(session.ref, { saved: true });
            return true;
        });
        return res.status(created ? 201 : 200).json({
            conteo: mapConteo(await conteoRef.get()), message: created ? 'Conteo guardado.' : 'El conteo ya estaba guardado.',
        });
    } catch (error) { return respondError(res, error); }
}

async function listarConteos(req, res) {
    try {
        const limit = integer(req.query.limit ?? 30, 'Limite', 1, 50);
        const result = await listOwnedMerged(
            req.user.uid, getRefs(req.user.uid), 'Conteos', 'fecha_hora_inicio', req.query.cursor, limit, parseFilters(req.query),
        );
        logGanadero(req, 'conteos:list', { total: result.docs.length, hasMore: Boolean(result.next_cursor) });
        return res.json({ conteos: result.docs.map(mapConteo), next_cursor: result.next_cursor });
    } catch (error) { return respondError(res, error); }
}

async function obtenerConteoDetalle(req, res) {
    try {
        const result = await getOwnedDoc(req.user.uid, getRefs(req.user.uid), 'Conteos', documentId(req.params.id));
        if (!result.exists) throw new HttpError(404, 'Conteo no encontrado.');
        return res.json({ conteo: mapConteo(result) });
    } catch (error) { return respondError(res, error); }
}

async function listarAlertas(req, res) {
    try {
        const limit = integer(req.query.limit ?? 30, 'Limite', 1, 50);
        const result = await listOwnedMerged(
            req.user.uid, getRefs(req.user.uid), 'Alertas', 'fecha_hora', req.query.cursor, limit, parseFilters(req.query),
        );
        logGanadero(req, 'alertas:list', { total: result.docs.length, hasMore: Boolean(result.next_cursor) });
        return res.json({ alertas: result.docs.map(mapAlerta), next_cursor: result.next_cursor });
    } catch (error) { return respondError(res, error); }
}

async function marcarAlertaLeida(req, res) {
    try {
        // Puede ser una alerta de la subcoleccion actual o de la coleccion
        // heredada; getOwnedDoc comprueba la propiedad en ambos casos.
        const found = await getOwnedDoc(
            req.user.uid, getRefs(req.user.uid), 'Alertas', documentId(req.params.id),
        );
        if (!found.exists) throw new HttpError(404, 'Alerta no encontrada.');
        await found.ref.update({ leida: true });
        return res.json({ alerta: mapAlerta(await found.ref.get()) });
    } catch (error) { return respondError(res, error); }
}

async function obtenerContextoConteo(req, res) {
    try {
        const predioId = documentId(req.query.predio_id);
        const tropaId = req.query.tropa_id ? documentId(req.query.tropa_id) : null;
        const context = await iot.getContext(req.user.uid, predioId, tropaId);
        return res.json({
            contexto: {
                predio_id: context.predio_id,
                tropa_id: context.tropa_id,
                tropa_nombre: context.tropa_nombre,
                tropa_tipo: context.tropa_tipo,
                nombre_finca: context.nombre_finca,
                nombre_predio: context.nombre_predio,
                cantidad_esperada: context.cantidad_esperada,
                tropas_incluidas: context.tropas_incluidas,
                tropas_incluidas_nombres: context.tropas_incluidas_nombres,
            },
        });
    } catch (error) { return respondError(res, error); }
}

async function obtenerSesionActiva(req, res) {
    try {
        return res.json({ sesion: await iot.activeSession(req.user.uid) });
    } catch (error) { return respondError(res, error); }
}

async function emitirComando(req, res) {
    try {
        const result = await iot.issue(req.user.uid, req.body);
        return res.json({ frame: result.frame, request_id: result.request_id, session_id: result.session_id,
            command: result.command, cantidad_esperada: result.cantidad_esperada });
    } catch (error) { return respondError(res, error); }
}

async function verificarRespuesta(req, res) {
    try { return res.json(await iot.verify(req.user.uid, object(req.body).frame)); }
    catch (error) { return respondError(res, error); }
}

async function sincronizarHora(req, res) {
    try { return res.json(await clockSync.synchronize(req.user.uid, req.body)); }
    catch (error) { return respondError(res, error); }
}

module.exports = {
    obtenerDashboard, obtenerConfiguracion, guardarConfiguracion, obtenerDispositivo,
    registrarConteoReal, listarConteos, ultimosConteosPorPredio, obtenerConteoDetalle, listarAlertas,
    marcarAlertaLeida, obtenerContextoConteo, obtenerSesionActiva,
    emitirComando, verificarRespuesta, sincronizarHora,
};
