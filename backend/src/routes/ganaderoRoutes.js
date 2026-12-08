const express = require('express');

const { requireRoles } = require('../middlewares/profileAuthMiddleware');
const ganaderoController = require('../controllers/ganaderoController');

const router = express.Router();

router.use(requireRoles(['usuario', 'ganadero']));
const { db } = require('../config/firebaseAdmin');
router.use(require('./farmRoutes').createFarmRouter(require('../services/farmService').createFarmService(db)));
router.get('/conteo-contexto', ganaderoController.obtenerContextoConteo);
router.get('/sesion-activa', ganaderoController.obtenerSesionActiva);
router.post('/iot/comandos', ganaderoController.emitirComando);
router.post('/iot/respuestas', ganaderoController.verificarRespuesta);
router.post('/iot/sincronizacion', ganaderoController.sincronizarHora);

router.get('/dashboard', ganaderoController.obtenerDashboard);
router.get('/configuracion', ganaderoController.obtenerConfiguracion);
router.put('/configuracion', ganaderoController.guardarConfiguracion);
router.get('/dispositivo', ganaderoController.obtenerDispositivo);
router.post('/conteos', ganaderoController.registrarConteoReal);
router.get('/conteos', ganaderoController.listarConteos);
router.get('/conteos/ultimos-por-predio', ganaderoController.ultimosConteosPorPredio);
router.get('/conteos/:id', ganaderoController.obtenerConteoDetalle);
router.get('/alertas', ganaderoController.listarAlertas);
router.put('/alertas/:id/leer', ganaderoController.marcarAlertaLeida);

module.exports = router;
