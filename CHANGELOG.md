# Changelog

Todos los cambios relevantes de BoviSense-AI. El formato sigue
[Keep a Changelog](https://keepachangelog.com/es-ES/1.1.0/) y el versionado
proyectado es [SemVer](https://semver.org/lang/es/).

Nota: el proyecto todavía no publica versiones etiquetadas (`git tag` está
vacío). Las entradas se agrupan por fecha y citan el commit final del bloque,
en la rama `dev`. Las fechas están en formato ISO.

## [No publicado] — cambios locales al 2026-11-05

### Finca, predios, tropas y conteos

- Conteo activo con acumulado provisional: ausencia de dato distinta de cero,
  última consulta válida y advertencia de actualizaciones inconsistentes.
  «Finalizar conteo» queda visible sobre la navegación, requiere confirmación
  y recupera una finalización sin respuesta antes de permitir cambiar de predio.
  La consulta manual aparece como recuperación; se conserva el sondeo automático,
  incluido BUSY, y se agrupan consultas duplicadas.
- Salida de predio espera el cierre de BLE, invalida comandos pendientes y libera
  suscripciones. Una desconexión inesperada conserva la sesión para recuperarla.
- Jetson prioriza el JSON validado del worker frente a logs heredados y ordena
  snapshots por fecha. Una regresión del acumulado deja un diagnóstico explícito;
  un resultado final regresivo se rechaza como error.

- Mi finca cambia las pestañas superiores por la barra inferior compartida:
  Predios, Tropas y Movimientos. El acceso al historial general se mueve al
  final del historial del predio, fuera de los controles fijos.

- Navegación del ganadero: búsqueda de predios por nombre/localidad, apertura
  desde la tarjeta y posiciones de desplazamiento independientes por sección.
  Encabezado con sección y predio activo; regreso a Mi finca protegido y acceso
  directo al conteo pendiente. Conteo presenta la acción principal antes del
  detalle de pasos; Historial prioriza los conteos y permite desplegar alertas.

- Conteo e historial filtran tropas con saldo positivo en el predio y tipo
  compatible con su uso. Inicio bloqueado sin asignaciones o ante errores,
  con validación transaccional de tipo y existencias en backend. Respuestas
  tardías no sustituyen el alcance seleccionado. Se retiran sector y
  observación inicial del formulario; se conservan notas del resultado.
  Historial mantiene todas las sesiones y limpia filtros que dejan de aplicar.
- Cupos explícitos de una o dos tropas por predio, validación atómica de todos
  los ingresos y protección contra ingresos simultáneos de grupos distintos.
  Predios de un cupo exigen traslado completo salvo la selección parcial de
  animales generales para engorda; el remanente se conserva en origen. Una
  venta previa conserva un movimiento separado. Predios de dos cupos permiten
  traslados parciales.

- Registro inicial guiado por pasos: finca, predio, datos complementarios,
  ganado inicial o traslado y fotografías opcionales. Agregar otro predio
  permite registrar ganado que ingresa o trasladar una tropa existente.
- Tropas clasificadas como general o engorda. Predios de engorda solo admiten
  engorda; rotación solo general; mixto admite ambas. Compras y nacimientos
  solo para tropas generales, también validado en backend. Un traslado puede
  cambiar de general a engorda, pero no de engorda a general.
- Registro de movimiento visible por tarjeta de predio, con origen fijo y
  destinos filtrados por tipo y ocupación; retirada de acciones globales.
  Selectores dependientes limpian destinos incompatibles. Cantidades,
  superficie y coordenadas se validan sin alterar el valor pegado. El registro
  guiado filtra orígenes con ganado y congela movimientos inciertos para
  reintentarlos sin duplicar ni movimiento ni tropa.
- Las fotografías de la propiedad también se pueden cargar desde la edición del
  predio, no solo desde la ficha y el registro inicial.
- Existencias por tropa/ubicación, traslados atómicos e idempotentes y ajustes
  manuales justificados. Las coordenadas del predio ya se capturan en la app.
- Resumen de predio con datos, ganado presente, tropas, último conteo y
  diferencias pendientes. Ficha de predio con edición, fotos y movimientos
  relacionados; nombre del predio visible y regreso a Mi finca en las
  cuatro secciones.
- La cantidad declarada se calcula en el backend y se muestra antes de iniciar.
  Una sesión activa se recupera con `GET /sesion-activa`; el bloqueo de
  inventario dura mientras la sesión siga PENDIENTE/INICIADA/EN MARCHA, aunque
  el lease BLE expire. Las sesiones heredadas sin `predio_id` no bloquean el
  modelo nuevo. Los errores de conexión muestran la causa y las instrucciones
  de `adb reverse` en lugar de un mensaje genérico.
- Historial filtrado y global anterior, ficha ampliada con estado de sesión,
  fechas, duración, operador, dispositivo, observaciones iniciales y finales,
  y comprobante PDF con la misma jerarquía.
- Fotos privadas de cámara/galería con cupos y recuperación de cargas fallidas.
  `storage.rules` niega el acceso directo y `firebase.json` declara las reglas.
  Requiere FIREBASE_STORAGE_BUCKET y permisos del bucket en el backend.
- Suites de inventario, contexto, fotos, navegación, formularios y registro
  guiado; captura visual mediante Flutter Test Engine. Sin despliegue ni uso de
  hardware.
- Se fija image 4.5.4 para evitar la incompatibilidad decodeLazy entre image
  4.11 y archive 4.0.9 bajo el SDK Flutter actual.

### Integracion ESP32, Jetson y app (2026-10-31, sin despliegue)

- Puente `bovisense-c1r1-2.0`: SPI solo desde `loop()`, TX asincrona con
  limite de 3 s, hasta tres envios del mismo C1 dentro de 22 s, colas y
  buffers acotados. Desconexion invalida comandos viejos; se conserva la
  segunda R1 para recuperar notificaciones incompletas. Brownout permanece
  habilitado. Pines, UUID y parametros RF conservados.
- App: fragmentos con vencimiento, correlacion por solicitud y sesion,
  escritura BLE limitada a 5 s y espera R1 de 25 s posterior a la escritura.
  Una cancelacion no se presenta como exito ni altera la nueva conexion.
- Backend: un H emitido antes de una nueva reserva no puede liberarla;
  respuestas de consultas anteriores no sobrescriben un estado mas reciente
  segun el orden de emision registrado en el ticket.
- Jetson: errores de camara/inferencia sin resultado exitoso, cierre acotado,
  JSON atomico, liberacion de recursos y persistencia obligatoria del final.
  Validacion explicita del motor TensorRT y parametros de entrada; resultados
  historicos recuperables sin arrastrarlos a otra sesion.
- Pruebas nuevas de transporte C++, contrato Node/Python/C++, sesiones del
  backend, fragmentacion BLE y recuperacion del worker. Suites incorporadas a
  CI. Sketch compilado localmente con ESP32 3.3.8 y LoRa 0.8.0; validacion
  fisica pendiente. Procedimiento en
  `comunicacion-iot/docs/validacion-integracion.md`.

### Añadido

- Documentación de código generada con la skill `code-documentation`:
  `CHANGELOG.md`, `CONTRIBUTING.md`, `backend/README.md`, `frontend/README.md`
  (reemplaza la plantilla de Flutter) y enlaces de documentación en el README
  raíz.
- `jetson/tracking.md`: especificación del seguimiento MOT para `run_bovino.py`
  (trabajo propuesto, pendiente de implementación).
- Skills del proyecto centralizadas en `.agents/skills/` y registro de las
  instaladas por CLI en `skills-lock.json`.

### Cambiado

- `AGENTS.md` se movió a `.agents/Instrucciones/` junto con las notas
  históricas (`pasos.txt`, `revicion.txt`, `.codex`) y un índice de la carpeta.
- README raíz reducido a presentación de producto; el detalle técnico vive en
  `docs/`.
- Correcciones de desfase en `docs/codebase/*` y `docs/arquitectura/*`:
  referencias de línea reverificadas contra `b94fcda`, estado del CI y conteos
  de pruebas al día.

### Corregido (mejoras del Informe de Auditoría, 2026-10-17)

- **Replay del protocolo IoT (BOV-HIGH-001):** verificar de nuevo una respuesta
  ya cacheada devuelve el resultado sin reaplicar transiciones; antes un `IDLE`
  antiguo podía liberar la reserva de la sesión activa, incluso de otro
  usuario. La liberación por `IDLE` queda limitada a la sesión o al lease
  propio.
- **Cierre forzado del conteo (BOV-HIGH-004):** si el worker no responde al
  cierre y hay que usar `SIGKILL`, la Jetson responde `ERROR` sin conteo
  (detalle `forced_termination`) en lugar de un `STOPPED` guardable; el backend
  no emite prueba terminal ni permite registrar ese conteo.
- **`H` tras finalizar una sesión (BOV-HIGH-002):** el receptor responde
  disponibilidad (`READY`/`RUNNING`) sin arrastrar el último `STOPPED` ni
  filtrar el conteo en curso; antes el backend rechazaba la trama ("Fecha de
  finalización inválida") y la app quedaba bloqueada.
- **Recuperación durable del resultado (BOV-HIGH-003, lado receptor):** el
  final se persiste en SQLite antes de responder y `R`/`T` lo recuperan tras un
  reinicio del receptor, con la fecha de cierre original.
- **Cierre limpio ante `SIGTERM` (BOV-HIGH-006):** el receptor detiene el
  worker y cierra el SPI antes de salir, en vez de dejar procesos huérfanos.
- **Paginación con fechas iguales (BOV-MED-001):** cursor compuesto
  (fecha, id) en la subcolección y en la colección heredada; los grupos más
  grandes que la página ya no pierden registros.
- **Cola de comandos BLE (BOV-MED-003):** la sesión y la conexión se capturan
  al encolar, la cola se invalida al desconectar/reconectar y el ticket se pide
  con `session_id` explícito cuando se conoce.

### Refactorización visual UI/UX (2026-10-18, local sin commit)

- Sistema de diseño único: `DESIGN.md` (identidad, reglas y contrastes
  verificados), tokens en `frontend/lib/core/theme/` (`AppColors`,
  `AppTypography`, `AppTheme` con Material 3 completo) y componentes en
  `frontend/lib/views/common/bovisense_ui.dart` (compartidos) y
  `frontend/lib/views/ganadero/widgets/ganadero_widgets.dart` (del ganadero).
- Se eliminaron los tres sistemas de color paralelos (`AdminPalette`,
  `GanaderoColors`, estilos a mano en pantallas) y los widgets duplicados
  (`AdminEmptyState`, `SectionLabel`, `AdminFab`, `section_label.dart`,
  `admin_tokens.dart`, `admin_fab.dart`, `admin_empty_state.dart`).
- Pantallas migradas por completo (login, recuperación, cambio de contraseña,
  splash, panel de administración, formulario de usuario, dashboard del
  ganadero, finca, historial, detalle y flujo de conteo) manteniendo textos,
  lógica, navegación y comportamiento BLE intactos.
- Accesibilidad: contraste WCAG verificado con pruebas automáticas
  (`frontend/test/design_system_test.dart`), bordes de controles ≥ 3:1,
  objetivos táctiles ≥ 44-48 px, estados con texto además de color y etiquetas
  `Semantics` en cargas y acciones.
- Revisión en teléfono real: la barra inferior del ganadero se acotó (su
  contenido se estiraba al alto completo del `Scaffold` y dejaba el cuerpo sin
  espacio; prueba de regresión incluida) y el logo de la app se recortó a un
  PNG transparente 1024×1024 sin el marco gris ni la marca de agua del lienzo
  original.
- Panel de administración rediseñado sobre la maqueta de referencia: cabecera
  con título y botón "Nuevo usuario" (en lugar del FAB), tarjetas compactas de
  resumen (cuentas, activos, inactivos), buscador de una línea, filtros con
  contador y punto de color, tarjetas de usuario con avatar cuadrado, chip de
  estado con punto, teléfono y rol, aviso de cuenta desactivada y pie
  "Mostrando X de Y cuentas registradas".
- La app quedó con **46/46** casos (`flutter analyze` sin hallazgos). Backend y
  Jetson no se tocaron en esta tarea.

## [2026-10-12] — `b94fcda`

"Aplica el plan consolidado: cierra comandos sin firma y refuerza pruebas, CI y
documentacion". Ejecuta las fases de `docs/planning/` que no requieren hardware.

### Seguridad

- El receptor de la Jetson dejó de aceptar el protocolo heredado sin firma
  (`BRIDGE|…`, `CMD:…`): solo se procesan tramas `C1|` con HMAC-SHA256 válido
  (hallazgo crítico C-01). Prueba de regresión incluida.
- Redacción de credenciales en claro en notas locales; queda pendiente la
  rotación por parte del usuario.

### Añadido

- Integración continua: `.github/workflows/ci.yml` con cuatro jobs (backend
  unitario, integración con emuladores de Firebase, Flutter y Jetson).
- `jetson/test_tracking_logic.py`: 9 casos de lógica de tracking (filtros,
  identidad, fábrica de trackers y compensación de movimiento global).
- Pruebas de integración del backend para colecciones heredadas, límites de
  cuerpo y JSON inválido (12 casos en total).
- Aviso explícito al arrancar el worker sobre el riesgo del ReID heurístico
  (puede fusionar animales y subcontar).

### Cambiado

- Límite de tasa configurable con `RATE_LIMIT_MAX` (120 solicitudes por minuto
  por defecto).

### Documentación

- `docs/planning/*` con el estado de ejecución del plan; `docs/codebase/`,
  `docs/arquitectura/despliegue.md` y `AGENTS.md` actualizados.

## [2026-09-21/22] — `afa09a1`, `d3fbb66`, `7d10336`, `8981985`, `84dc003`

### Añadido

- Backend reestructurado en servicios (`iotService`, `iotProtocol`,
  `userService`, `mailService`) y utilidades (`pagination`, `validation`,
  `passwordGenerator`), con pruebas unitarias y de integración.
- Protocolo IoT firmado C1/R1 (HMAC-SHA256) entre backend y Jetson, con
  tickets idempotentes, leases de dispositivo y antirreplay en SQLite.
- `frontend/run_usb.sh`: publica el backend local por `adb reverse` para el
  teléfono conectado por USB.
- Guardado de conteos respaldado por la prueba final firmada; alertas por
  faltante/excedente.
- Alertas visibles y marcables, paginación real del historial y del listado de
  usuarios, y resumen del sistema en el panel de administración.

### Corregido

- Sondeo del conteo que podía quedarse congelado; acción manual
  "Actualizar conteo" y cola de comandos que serializa el envío.
- Estado pegado tras guardar un conteo: confirmación antes de descartar un
  resultado y limpieza del estado al guardar.
- Mensajes de conexión Bluetooth: pedir activarlo, distinguir permiso
  denegado, "Bluetooth ocupado" (audífonos/parlantes) y equipo no encontrado.
- Sesión de conteo obsoleta tras reiniciar la Jetson: el equipo responde
  `IDLE` y el backend libera el lease en lugar de mostrar una falla.
- Búsqueda y filtros del administrador ciegos a la paginación; orden
  alfabético real; autoprotección de la cuenta propia.
- Splash sin retraso artificial, errores de login dentro de la tarjeta y
  confirmación al cerrar sesión o salir de la app.

### Cambiado

- Se retiró `backend/node_modules/` del repositorio.

### Documentación

- `AGENTS.md` como bitácora de traspaso (estado, incidentes y decisiones).

## [2026-05-02] — `b3f7f93` … `082a804`

### Añadido

- Exportación de Express para serverless en Vercel (`backend/api/index.js`).

### Cambiado

- Mejoras de experiencia de usuario: navegación, tarjetas más compactas,
  icono, mensajes de soporte y envío de credenciales por correo.

## [2026-04-18/24] — `9aa67bd` … `4a929b4`

### Añadido

- Comunicación teléfono ↔ ESP8266 (sketch `.ino`); migración a ESP32 y de WiFi
  a Bluetooth (BLE).
- Enlace app ↔ ESP32 → LoRa → Jetson y obtención del estado del dispositivo.
- Script de comunicación y conteo en Jetson Orin Nano.
- Botones de envío/recepción del conteo; el flujo simulado se reemplazó por
  conteo real por LoRa.
- Cambio de nombre de la aplicación, splash screen y refactor de la interfaz
  de login, cambio de contraseña y diseño de administración.

## [2026-03-24/31] — `04f0281` … `0f92aaa`

### Añadido

- Commit inicial: app Flutter + backend Node.js + Firebase Auth.
- README del proyecto.
