const express = require('express');
const { respondError } = require('../utils/validation');

// El padre monta este router en /api/ganadero y autentica usuario y rol.
function createFarmRouter(service) {
    const router = express.Router();
    const handle = (key, action, status = 200) => async (req, res) => {
        try {
            const result = await action(req);
            return res.status(status).json(key === null ? result : { [key]: result });
        } catch (error) {
            return respondError(res, error);
        }
    };

    router.get('/finca', handle('finca', req => service.getFarm(req.user.uid)));
    router.put('/finca', handle('finca', req => service.updateFarm(req.user.uid, req.body)));
    router.get('/predios', handle('predios', req => service.listPlots(req.user.uid)));
    router.get('/predios/:id', handle('predio', req => service.getPlot(req.user.uid, req.params.id)));
    router.post('/predios', handle('predio', req => service.createPlot(req.user.uid, req.body), 201));
    router.put('/predios/:id', handle('predio', req => service.updatePlot(req.user.uid, req.params.id, req.body)));
    router.post('/predios/:id/archivar', handle('predio', req => service.archivePlot(req.user.uid, req.params.id)));
    router.get('/tropas', handle('tropas', req => service.listHerds(req.user.uid)));
    router.post('/tropas', handle('tropa', req => service.createHerd(req.user.uid, req.body), 201));
    router.put('/tropas/:id', handle('tropa', req => service.updateHerd(req.user.uid, req.params.id, req.body)));
    router.get('/existencias', handle('existencias', req => service.listBalances(req.user.uid)));
    router.get('/movimientos', handle(null, req => service.listMovements(req.user.uid, {
        limit: req.query.limit, cursor: req.query.cursor,
        predio_id: req.query.predio_id, tropa_id: req.query.tropa_id,
    })));
    router.post('/movimientos', handle('movimiento', req => service.createMovement(req.user.uid, req.body), 201));
    return router;
}

module.exports = { createFarmRouter };
