const express = require('express');
const { randomUUID } = require('node:crypto');
const { getStorage } = require('firebase-admin/storage');
const { documentId, HttpError, respondError } = require('../utils/validation');

const MAX_BYTES = 5 * 1024 * 1024;
const MAX_PIXELS = 24 * 1024 * 1024;
const SIGNED_URL_MS = 15 * 60 * 1000;
const RESERVATION_MS = 5 * 60 * 1000;

// Dependencies can be supplied by local tests, without Firebase credentials.
// Loading sharp lazily keeps the rest of the API available if it is missing.
function createFarmPhotoRouter(db, {
    bucketFor = name => getStorage().bucket(name),
    decode = (...args) => require('sharp')(...args),
    now = Date.now,
} = {}) {
    const router = express.Router();

    // Mount after the existing role/profile middleware. Check the authenticated
    // identity again BEFORE the binary body parser can allocate its buffer.
    router.use((req, res, next) => {
        if (!req.user?.uid) return respondError(res, new HttpError(401, 'Inicia sesión nuevamente.'));
        res.set('Cache-Control', 'no-store');
        next();
    });

    function scope(req) {
        const uid = documentId(req.user.uid);
        const predioId = documentId(req.params.id);
        const predio = db.collection('Usuarios').doc(uid)
            .collection('Fincas').doc('general')
            .collection('Predios').doc(predioId);
        const bucketName = process.env.FIREBASE_STORAGE_BUCKET?.trim();
        if (!bucketName) throw new HttpError(503,
            'Las fotos no están disponibles porque falta configurar el almacenamiento. El predio sigue guardado. Reintenta más tarde.');
        return {
            predio, fotos: predio.collection('Fotos'), bucket: bucketFor(bucketName),
            objectPath: id => `Usuarios/${uid}/Fincas/general/Predios/${predioId}/Fotos/${id}.jpg`,
        };
    }

    async function requirePredio(tx, predio) {
        if (!(await tx.get(predio)).exists) throw new HttpError(404, 'Predio no encontrado.');
    }

    async function signedUrl(file) {
        const [url] = await file.getSignedUrl({
            version: 'v4', action: 'read', expires: Date.now() + SIGNED_URL_MS,
        });
        return url;
    }

    async function finishCleanup(s, ref) {
        await s.bucket.file(s.objectPath(documentId(ref.id))).delete({ ignoreNotFound: true });
        await db.runTransaction(async tx => {
            const current = await tx.get(ref);
            if (current.exists && ['limpieza', 'eliminando'].includes(current.data().estado)) tx.delete(ref);
        });
    }

    function expired(data) {
        if (Number.isFinite(data.vence_en_ms)) return now() >= data.vence_en_ms;
        // Reservations from the earlier implementation only have creada_en.
        const created = data.creada_en;
        const millis = typeof created?.toMillis === 'function' ? created.toMillis()
            : created instanceof Date ? created.getTime() : NaN;
        return !Number.isFinite(millis) || now() >= millis + RESERVATION_MS;
    }

    async function reapExpired(s, ref) {
        const claimed = await db.runTransaction(async tx => {
            const current = await tx.get(ref);
            if (!current.exists || current.data().estado !== 'subiendo' || !expired(current.data())) return false;
            // The same document lock fences publication: either it publishes
            // while the lease is valid, or cleanup claims it, never both.
            tx.update(ref, { estado: 'limpieza' });
            return true;
        });
        if (claimed) await finishCleanup(s, ref);
    }

    router.get('/predios/:id/fotos', async (req, res) => {
        try {
            const s = scope(req);
            const photos = await db.runTransaction(async tx => {
                await requirePredio(tx, s.predio);
                return tx.get(s.fotos.limit(4));
            });
            // Retry compensations left by temporary Storage/Firestore faults.
            // These IDs are immutable and can never be reused by an upload.
            for (const doc of photos.docs) {
                if (['limpieza', 'eliminando'].includes(doc.data().estado)) {
                    await finishCleanup(s, s.fotos.doc(documentId(doc.id)));
                } else if (doc.data().estado === 'subiendo' && expired(doc.data())) {
                    await reapExpired(s, s.fotos.doc(documentId(doc.id)));
                }
            }
            const fotos = await Promise.all(photos.docs
                .filter(doc => doc.data().estado === 'lista')
                .map(async doc => {
                    const id = documentId(doc.id);
                    return { id, url: await signedUrl(s.bucket.file(s.objectPath(id))) };
                }));
            return res.json({ fotos });
        } catch (error) { return respondError(res, error); }
    });

    const rawImage = express.raw({
        type: ['image/jpeg', 'image/png'], limit: MAX_BYTES, inflate: false,
    });
    router.post('/predios/:id/fotos', async (req, res, next) => {
        try {
            // Reject missing configuration, foreign/missing predios, bad IDs,
            // and unsupported media before accepting an upload body.
            req.farmPhotoScope = scope(req);
            const mime = (req.headers['content-type'] || '').split(';')[0].trim().toLowerCase();
            if (!['image/jpeg', 'image/png'].includes(mime)) {
                throw new HttpError(415, 'Selecciona una foto JPEG o PNG.');
            }
            req.farmPhotoMime = mime;
            await db.runTransaction(tx => requirePredio(tx, req.farmPhotoScope.predio));
            next();
        } catch (error) { return respondError(res, error); }
    }, rawImage, async (req, res) => {
        let reservation;
        let file;
        let completedPhoto;
        let expiresAt;
        const s = req.farmPhotoScope;
        try {
            if (!Buffer.isBuffer(req.body) || !req.body.length) throw new HttpError(400, 'La foto está vacía.');
            if (req.body.length > MAX_BYTES) throw new HttpError(413, 'La foto supera 5 MB.');
            let jpeg;
            try {
                const image = decode(req.body, { limitInputPixels: MAX_PIXELS, failOn: 'warning', animated: false });
                const info = await image.metadata();
                const expected = req.farmPhotoMime === 'image/png' ? 'png' : 'jpeg';
                if (info.format !== expected || !info.width || !info.height ||
                    info.width * info.height > MAX_PIXELS || (info.pages || 1) !== 1) {
                    throw new HttpError(400, 'La foto debe ser un JPEG o PNG válido, sin animación y de hasta 24 megapíxeles.');
                }
                // sharp drops EXIF/GPS and other metadata by default. Rotate
                // before discarding orientation, flatten transparency to white.
                jpeg = await image.rotate().resize({ width: 1600, height: 1600, fit: 'inside', withoutEnlargement: true })
                    .flatten({ background: '#ffffff' }).jpeg({ quality: 85 }).toBuffer();
            } catch (error) {
                if (error instanceof HttpError) throw error;
                if (error.code === 'MODULE_NOT_FOUND' || error.message?.includes('Could not load the "sharp" module')) {
                    throw new HttpError(503, 'El servicio de fotos no está disponible. El predio sigue guardado. Reintenta más tarde.');
                }
                throw new HttpError(400, 'No se pudo leer la foto. Selecciona otro JPEG o PNG de hasta 24 megapíxeles.');
            }
            if (!jpeg.length || jpeg.length > MAX_BYTES) throw new HttpError(413, 'La foto procesada supera 5 MB.');

            const id = randomUUID();
            const ref = s.fotos.doc(id);
            await db.runTransaction(async tx => {
                await requirePredio(tx, s.predio);
                // Pending uploads/deletions also occupy a slot. Transactional
                // query reads serialize competing reservations at the cap.
                const existing = await tx.get(s.fotos.limit(4));
                if (existing.docs.length >= 3) throw new HttpError(409, 'Este predio ya tiene tres fotos o una carga pendiente.');
                expiresAt = now() + RESERVATION_MS;
                tx.create(ref, { estado: 'subiendo', creada_en: new Date(now()), vence_en_ms: expiresAt });
            });
            reservation = ref;
            if (now() >= expiresAt) throw new HttpError(409, 'La carga de la foto caducó. Reintenta.');
            file = s.bucket.file(s.objectPath(id));
            await file.save(jpeg, {
                resumable: false, validation: 'crc32c',
                timeout: Math.max(1, Math.min(60000, expiresAt - now())),
                preconditionOpts: { ifGenerationMatch: 0 },
                metadata: { contentType: 'image/jpeg', cacheControl: 'private, no-store' },
            });
            // A late Storage completion is never published. Compensation also
            // deletes an object that completed after a stale reaper ran.
            if (now() >= expiresAt) throw new HttpError(409, 'La carga de la foto caducó. Reintenta.');
            // Sign BEFORE publishing the reservation, so signing failures can
            // still roll back without publishing a broken photo in the list.
            const url = await signedUrl(file);
            completedPhoto = { id, url };
            await db.runTransaction(async tx => {
                await requirePredio(tx, s.predio);
                const current = await tx.get(ref);
                if (!current.exists || current.data().estado !== 'subiendo' || expired(current.data())) {
                    throw new HttpError(409, 'La carga ya no está disponible o caducó. Reintenta.');
                }
                tx.update(ref, { estado: 'lista' });
            });
            reservation = null;
            return res.status(201).json({ foto: { id, url } });
        } catch (error) {
            if (reservation) {
                try {
                    // Claim compensation transactionally before touching
                    // Storage. An ambiguous successful publish is preserved.
                    const compensate = await db.runTransaction(async tx => {
                        const current = await tx.get(reservation);
                        if (current.exists && current.data().estado === 'lista') return false;
                        if (current.exists && current.data().estado === 'subiendo') {
                            tx.update(reservation, { estado: 'limpieza' });
                        }
                        return true;
                    });
                    if (!compensate && completedPhoto) return res.status(201).json({ foto: completedPhoto });
                    // A failed save may have reached Storage. Never release a
                    // slot before deleting that possible object successfully.
                    if (file) await file.delete({ ignoreNotFound: true });
                    await db.runTransaction(async tx => {
                        const current = await tx.get(reservation);
                        if (current.exists && current.data().estado === 'limpieza') tx.delete(reservation);
                    });
                } catch {
                    // Fail closed: preserve the reservation if compensation
                    // fails; it must keep counting toward the three-photo cap.
                    console.error(JSON.stringify({ event: 'farm_photo_cleanup_pending', photoId: reservation.id }));
                }
            }
            return respondError(res, error);
        }
    });

    router.delete('/predios/:id/fotos/:fotoId', async (req, res) => {
        try {
            const id = documentId(req.params.fotoId);
            const s = scope(req);
            const ref = s.fotos.doc(id);
            const exists = await db.runTransaction(async tx => {
                await requirePredio(tx, s.predio);
                const doc = await tx.get(ref);
                if (!doc.exists) return false;
                if (doc.data().estado === 'subiendo' && !expired(doc.data())) {
                    throw new HttpError(409, 'La foto todavía se está cargando. Reintenta más tarde.');
                }
                tx.update(ref, { estado: 'eliminando' });
                return true;
            });
            if (exists) {
                // The path is derived from the authenticated scope, never a
                // client URL or a stored object path. Retry is idempotent.
                await finishCleanup(s, ref);
            }
            return res.json({ eliminada: true });
        } catch (error) { return respondError(res, error); }
    });

    router.use((error, req, res, next) => {
        if (res.headersSent) return next(error);
        if (error.type === 'entity.too.large') return respondError(res, new HttpError(413, 'La foto supera 5 MB.'));
        if (error.status === 415) return respondError(res, new HttpError(415, 'Envía la foto sin compresión HTTP, como JPEG o PNG.'));
        if (error.type === 'request.aborted' || error.type === 'request.size.invalid') {
            return respondError(res, new HttpError(400, 'La foto llegó incompleta. Reintenta la carga.'));
        }
        return respondError(res, error);
    });
    return router;
}

module.exports = { createFarmPhotoRouter };
