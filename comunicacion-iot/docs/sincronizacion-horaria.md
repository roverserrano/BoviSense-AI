# Sincronizacion UTC automatica

La app sincroniza Jetson con el backend al conectar y antes de iniciar cada
conteo. Revalida cada cinco minutos mientras envia otros comandos. No agrega
botones ni pasos al ganadero. El telefono y ESP32 transportan los mensajes:
no proporcionan la hora ni conocen la clave.

## Contrato firmado

| Mensaje | Campos anteriores a la firma | Sentido |
| --- | --- | --- |
| A1 | `A1\|request_id\|device_tag` | Backend -> Jetson |
| B1 | `B1\|request_id\|device_tag\|nonce` | Jetson -> backend |
| F1 | `F1\|request_id\|device_tag\|nonce\|server_utc_ms` | Backend -> Jetson |
| K1 | `K1\|request_id\|device_tag\|nonce\|status\|jetson_utc_ms` | Jetson -> backend |

Cada mensaje termina en `|mac`: HMAC-SHA256 truncado a 16 bytes, expresado
como 32 hexadecimales, sobre todos los campos anteriores incluido el prefijo.
No se puede reutilizar una firma horaria como firma C1/R1.

- Request y nonce: 128 bits aleatorios, 32 hexadecimales minusculos.
- Device tag: primeros 16 hexadecimales de SHA-256 de `IOT_DEVICE_ID` ASCII;
  es un identificador y no sustituye la firma ni la autorizacion.
- UTC en milisegundos: 13 digitos. K1 usa `0` si no sincronizo.
- K1 status: `OK`, `RETRY` (demora excesiva) o `BUSY` (no es seguro cambiar la
  referencia con una sesion activa). Solo OK verificado permite continuar.
- Se mantienen 180 bytes por comando, 200 por respuesta, el framing BLE y los
  parametros de radio. ESP32 correlaciona tambien la fase: B1 no completa F1.
- Los seis comandos y las tramas C1/R1 de conteo conservan su contrato.

`POST /api/ganadero/iot/sincronizacion` usa Firebase Auth y los roles y estado
de perfil exigidos actualmente en las rutas ganaderas:

1. `{action: "begin", request_id}` devuelve A1.
2. `{action: "grant", frame: B1}` verifica el desafio y devuelve F1.
3. `{action: "verify", frame: K1}` devuelve `{synchronized: true, device_id}`
   o `{synchronized: false, retry: boolean}`.

`IotClockSync/{request_id}` vincula el intercambio al usuario y equipo, conserva
su idempotencia y vence a los 60 s. No crea una sesion ni modifica inventario.
El servidor consulta el lease y la sesion: otro usuario no puede sincronizar
un equipo ocupado, incluso si vencio la reserva de esa sesion activa.
Las reglas Firestore existentes deniegan acceso directo del cliente.

`expires_at` permite configurar TTL de Firestore para limpiar estos documentos
despues de un dia. Debe habilitarse en el despliegue para que se eliminen
automaticamente; la validacion de vencimiento no depende de esa limpieza.

## Precision y repeticion

Jetson verifica la firma antes de usar una fecha, genera el nonce mediante
`secrets.token_hex`, mantiene un desafio pendiente y mide su vigencia con reloj
monotonic. Vence a los 30 s; reiniciar elimina el desafio, de modo que una F1
capturada anteriormente no sincroniza otro arranque.

El servidor firma la UTC despues de recibir B1. Si desde generar el desafio
hasta recibir F1 pasan `d` segundos, la hora real al recibir esta entre
`server_utc` y `server_utc + d`, suponiendo correcto el reloj del backend.
Jetson usa el punto medio y registra incertidumbre inicial `d/2`; no supone
simetria de las demoras. Si `d > 6 s`, devuelve RETRY. La app realiza un segundo
intento con otro request y desafio. El backend valida tambien la fecha de K1.
La suficiencia de esos limites debe comprobarse en la radio real.

A1 repetida conserva el nonce y el plazo originales. F1 repetida recupera la
misma K1 durante 30 s sin ajustar otra vez el reloj. El servidor devuelve la
misma F1 ante reintentos y rechaza otro desafio para esa solicitud.

## Relojes, sesiones y recuperacion

`jetson/trusted_clock.py` mantiene UTC autenticada mas tiempo monotonic
transcurrido. No ejecuta sudo/date/timedatectl/hwclock ni cambia Linux. Las
fechas de journalctl pueden seguir incorrectas hasta corregirse por NTP/RTC.
En Linux usa CLOCK_BOOTTIME para incluir el tiempo pasado en suspension.

El receptor usa esa referencia para C1, R1 y cierre/persistencia del resultado.
El worker recibe el mismo anclaje en su entorno de proceso y lo usa en sus
eventos. Duraciones, seguimiento y FPS utilizan tiempo monotonic.

Con un worker activo no se cambia el anclaje: solo se comprueba compatibilidad
de la nueva muestra. Una discrepancia grande devuelve BUSY sin parar ni
reiniciar el detector. Un final persistido conserva su fecha original aunque
se sincronice o se consulte despues. Un corte antes de persistir el resultado
sigue teniendo las limitaciones de recuperacion ya documentadas.

La referencia se considera valida por hasta 30 minutos, con un presupuesto de
deriva de 100 ppm. Es una cota de software que requiere validacion fisica, no
una medicion del oscilador. Se conserva el limite normal de conteo de 600 s.
No se restaura un offset antiguo despues de reiniciar el receptor.

Para clientes C1 antiguos sin anclaje se conserva la validacion original contra
el reloj de Linux. Esto mantiene su compatibilidad, pero no corrige su desfase:
la solucion automatica requiere app, ESP32 y receptor actualizados.

Flutter cancela el intercambio pendiente al desconectar, invalida sus respuestas
tardias y lo repite automaticamente en la siguiente conexion. Un error de
comando invalida la referencia cacheada para comprobarla antes de reintentar.
No repite automaticamente una orden de inicio de resultado incierto.

## Despliegue coordinado

1. Publicar el backend con la ruta nueva y conservar las rutas existentes.
2. Copiar a Jetson `lora_jetson_rx.py`, `secure_protocol.py`, `trusted_clock.py`
   y `run_bovino.py`. Si el worker esta en otro directorio, copiar tambien
   `trusted_clock.py` junto a el.
3. Confirmar el mismo `IOT_DEVICE_ID` en servidor y Jetson (`jetson-01` por
   defecto). Mantener la clave compartida existente sin publicarla.
4. Cargar el sketch ESP32 junto a su `bridge_protocol.h` actualizado.
5. Instalar el APK nuevo y reiniciar el receptor sin un conteo activo.
6. Probar conexion, preparacion, inicio, finalizacion y guardado.

No son necesarias dependencias nuevas. La app necesita Internet hacia el
backend; Jetson y ESP32 no. No se agrega operacion completa sin conexion.
El backend debe tener su reloj sincronizado por el hosting o NTP supervisado.
Configurar TTL es una tarea de despliegue; no requiere indices compuestos.

La app usa por defecto `https://bovi-sense-ai.vercel.app`, tambien en debug.
Para otro servidor, compilar con `--dart-define=API_BASE_URL=https://<backend-actualizado>`.
La depuracion local mediante `frontend/run_usb.sh` selecciona `127.0.0.1:3000`
y configura `adb reverse`. Comprobar que el telefono alcanza el servidor
de produccion sin USB. No basta con instalar
el APK si el backend o el firmware siguen en una version anterior.

Conservar versiones anteriores para revertir el conjunto compatible sin borrar
SQLite, historial ni inventario. Volver a la version anterior restaura su
comportamiento original, incluida la necesidad de un reloj correcto.

## Verificacion

- Python: `jetson/test_trusted_clock.py` y regresion existente.
- Backend: `backend/test/clock_sync.test.js` y suite existente.
- Flutter: `frontend/test/iot_clock_sync_test.dart` y suite existente.
- Contrato Node/C++/Python: `comunicacion-iot/tests/test_contract.py` ejecuta
  el bootstrap y un C1/R1 posterior real, con Firestore simulado.
- HTTP: `backend/test/integration/api.test.js`, solo en emuladores.

Pendiente en hardware: encender despues de varios dias apagado; comprobar hora
del telefono incorrecta, perdida de respuestas, BLE/LoRa interrumpidos y
reconexion; medir demora y deriva; recuperar un resultado con su fecha original.
No alterar manualmente el reloj de un equipo con un conteo activo para ensayar.
