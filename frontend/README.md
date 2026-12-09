# App Flutter de BoviSense

Aplicación Android para la operación ganadera: inicio de sesión, configuración
de la finca, conteo asistido por BLE/LoRa, historial, alertas y administración
de usuarios.

## Flujo general

1. `main.dart` inicializa Firebase, construye las dependencias (Provider) y
   muestra el splash; `AuthGate` decide por rol: panel de administrador o shell
   del ganadero (Inicio · Finca · Conteo · Historial).
2. La sesión persistida se descarta en cada arranque (decisión para un teléfono
   compartido en el campo): siempre se pide correo y contraseña.
3. En el flujo de conteo, la app pide al backend una trama `C1` firmada, la
   envía por BLE al puente ESP32, espera la respuesta `R1` de la Jetson y solo
   la muestra **después** de que el backend verifica la firma.

El registro de un predio tiene tres pasos: datos del predio, datos
complementarios y ganado; el primer ingreso añade el nombre de la finca como
paso inicial. Los complementarios incluyen departamento, comunidad y
observaciones. No se registran coordenadas, referencia de ubicación ni fotos.
La exportación de comprobantes PDF continúa disponible.

El registro de predios y tropas exige una cantidad entera entre 1 y 1.000.000
y un predio compatible. La superficie debe ser mayor que cero. Se puede
declarar ganado que todavía no está registrado o trasladar ganado existente,
incluida la selección parcial de general a engorda. El alta y su movimiento
se guardan juntos al finalizar; los reintentos usan el mismo `request_id`.
Los saldos pueden quedar en cero tras una salida real, conservando su historial.

Este contrato requiere actualizar backend y aplicación conjuntamente; un cliente
anterior que intente crear solo el nombre de la tropa recibirá una validación.

## Ejecución local (teléfono por USB)

```bash
flutter pub get
bash run_usb.sh      # adb reverse tcp:3000 + flutter run
```

`run_usb.sh` selecciona el backend local (`127.0.0.1:3000` dentro del teléfono)
y publica su puerto con `adb reverse`. Sin ese paso la app no llega al backend local; como alternativa,
usa `--dart-define=API_BASE_URL=http://<ip-de-la-laptop>:3000` por WiFi.

La URL de la API se configura en `lib/core/config/app_config.dart`
(`API_BASE_URL`, por defecto `https://bovi-sense-ai.vercel.app`). La ejecución
normal y el APK usan ese servidor sin necesidad de USB. En release el tráfico en
claro está bloqueado; `debug` y `profile` lo permiten para el backend local.

## Estructura

| Ruta | Contenido |
| --- | --- |
| `lib/main.dart` | Arranque, providers por sesión y guard de ciclo de vida. |
| `lib/views/` | Pantallas: `auth/`, `admin/`, `ganadero/` y `common/`. |
| `lib/viewmodels/` | Estado por pantalla (Provider/ChangeNotifier). |
| `lib/data/repositories/` | Acceso al backend (API REST) y a Firebase Auth/Firestore. |
| `lib/data/services/` | `api_client.dart` (HTTP + token) y `esp32_ble_bridge_service.dart` (BLE). |
| `lib/data/models/` | Modelos y utilidades de parseo. |
| `lib/core/` | Configuración, tema y utilidades (`command_queue`, `request_id`). |
| `android/` | Proyecto Android; `MainActivity.kt` añade el canal nativo de Bluetooth. |
| `test/` | Pruebas de widgets y reglas puras (46 casos). |

El detalle del flujo BLE, timeouts y códigos de error está en
[`docs/arquitectura/integraciones-iot.md`](../docs/arquitectura/integraciones-iot.md).

## Pruebas y análisis

```bash
flutter analyze
flutter test
```

Las pestañas del predio se crean al visitarlas y conservan su estado al volver.
Las lecturas HTTP idénticas que coinciden en el tiempo comparten una petición;
no hay caché persistente de inventario ni de comandos. El listado consulta los
últimos conteos de todos los predios en una petición. Mantiene compatibilidad
con un backend anterior que todavía no tenga esa ruta.

Para valorar la fluidez en el teléfono, usar `flutter run --profile` o un APK
release, además de las pruebas locales. El tiempo de respuesta real de la API
y de la red debe medirse por separado; las pruebas con dobles HTTP solo
comprueban la reducción de solicitudes y las reglas de navegación.

## Notas para Android

- Permisos BLE declarados en `AndroidManifest.xml` (`BLUETOOTH_SCAN` con
  `neverForLocation`, `BLUETOOTH_CONNECT` y permisos heredados ≤ API 30).
- La app distingue Bluetooth apagado, permiso denegado, adaptador ocupado
  (audífonos/parlantes, vía canal nativo) y equipo no encontrado, con acciones
  para resolverlo.
- Pendiente antes de publicar: `applicationId` definitivo y firma de release en
  `android/app/build.gradle.kts`; cambiarlo exige actualizar
  `google-services.json` y el registro en Firebase.
