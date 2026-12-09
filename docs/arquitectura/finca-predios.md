# Finca, predios e inventario declarado

## Ocupación autorizada y traslados

`max_tropas` admite únicamente 1 o 2; los predios nuevos usan 1 por defecto.
Los anteriores sin el campo se interpretan como de un cupo, sin modificar sus
existencias. El uso del predio define tipos compatibles; este campo define
cuántos identificadores distintos de tropa con saldo positivo caben a la vez.
Saldos cero no consumen cupo. Ingresar a la misma tropa no consume otro cupo.

Cada compra, registro inicial, nacimiento, corrección positiva y traslado de
entrada revalida la ocupación en una transacción. Los movimientos escriben
también un control común en el documento del predio para serializar ingresos
de tropas distintas y cambios simultáneos de cupos. No se puede reducir a uno
cuando permanecen dos tropas con ganado.

Un origen de un cupo exige trasladar toda la existencia local de la tropa
seleccionada, excepto al seleccionar animales de una tropa general para una
tropa de engorda: esa selección admite cantidad parcial y conserva el
remanente general en origen. Un origen autorizado para dos permite traslado
parcial. Las ventas y bajas siempre descuentan solo la cantidad registrada: por
ejemplo, vender 30 de 80 deja 50 que luego pueden trasladarse completamente.
Nunca se elimina un remanente por cambiar de predio. Los predios antiguos
sobreocupados pueden retirar ganado mediante ventas, bajas, ajustes negativos
o traslado completo de una tropa; se rechazan nuevas entradas hasta resolver
la ocupación. Los historiales y saldos anteriores se conservan.

Verificación de inventario y controles de formularios: 47 pruebas del servicio,
23 de integración con Auth/Firestore emulados (incluida concurrencia real de
dos entradas al mismo predio) y pruebas de widget de los selectores, cantidades,
registro guiado, reintentos y envío doble. Las pruebas de traslado ordinario
parcial usan predios de dos cupos; se verifica la excepción parcial general →
engorda desde un cupo, además del traslado completo y venta previa.

La cuenta del ganadero administra una finca (`general`) con varios predios.
El primer ingreso solicita nombre de finca y primer predio. La configuración
anterior no se convierte automáticamente en inventario: el propietario debe
confirmar y distribuir sus existencias.

## Datos y responsabilidad

Las colecciones `Predios`, `Tropas`, `Existencias` y `Movimientos` pertenecen a
`Usuarios/{uid}/Fincas/general`. Las operaciones pasan por el backend con
Firebase Auth y perfil activo; las reglas de Firestore mantienen denegadas las
escrituras directas del cliente. Una tropa puede tener existencias en varios
predios; el documento de existencia usa `{predioId}_{tropaId}`.

Cada tropa se clasifica como `general` o `engorda`. La compatibilidad se valida
en el backend: engorda solo en predios de engorda o mixtos; general solo en
predios de rotación o mixtos. Los predios mixtos aceptan ambas clases. Un
traslado puede indicar una `tropa_destino_id` distinta: general → engorda está
permitido, mientras engorda → general se rechaza. Compras y nacimientos solo
se registran en tropas generales, con predio compatible. Engorda admite
existencias iniciales declaradas y recibe animales registrados por traslado;
el backend rechaza compras y nacimientos incluso si se evita la interfaz.
Las salidas y correcciones negativas se permiten para poder
retirar existencias heredadas incompatibles.

## Controles de formularios

“Registrar movimiento” se presenta en cada tarjeta de predio activo. El origen
es obligatorio al abrir el formulario y permanece fijo; no hay una acción
global que elija un origen arbitrario. El destino excluye el origen y los
predios archivados, y filtra uso, tipo de tropa y cupos positivos disponibles.
Cambiar de tropa elimina un destino que deja de ser válido. La selección de
tropa de destino no depende del predio elegido antes, para permitir cambiar
de general a engorda y luego elegir su predio compatible.

Las cantidades se interpretan en base decimal y se validan como enteros,
sin convertir un decimal pegado en otra cantidad (por ejemplo, `1.5` en `15`).
Se verifica cantidad disponible, límite por movimiento y saldos resultantes.
Superficie admite coma decimal positiva. El registro guiado muestra únicamente orígenes activos con
saldo positivo de la tropa seleccionada. Su ingreso por compra solo ofrece
tropas generales; crear una tropa inicial de engorda conserva el tipo
`inicial`, sin convertirla en compra.

Un envío en curso bloquea interacciones repetidas. Cuando hay timeout o un
error de servidor incierto, los datos y `request_id` permanecen congelados
para confirmar el mismo movimiento. Un rechazo explícito de validación o
conflicto libera la edición; el servidor vuelve a validar existencias reales.
El asistente confirma el alta y su movimiento de forma atómica al finalizar;
un reintento conserva el mismo contenido e identificador de solicitud.

Los movimientos usan un `request_id` de 32 hexadecimales, validación del mismo
contenido al reintentar y transacciones. Un traslado conserva el total de la
finca. Compras, ventas, nacimientos, bajas y correcciones tienen motivo y no
pueden generar saldos negativos. Un conteo no altera estas cantidades.

El inicio IoT recibe `predio_id` y `tropa_id` opcional. La cantidad esperada se
calcula en servidor; la sesión conserva una copia del contexto. No se cambia
C1/R1 ni se envían los datos personales o geográficos por LoRa. El resultado
autenticado acredita el intercambio con el dispositivo, no exactitud absoluta
de la visión ni identidad individual de cada animal.

## API

### Alcance y formularios de conteo

El selector de inicio y el filtro por tropa del historial consultan el predio
actual, las tropas y las existencias. Solo ofrecen identificadores con saldo
positivo en ese predio y compatibles con su uso: rotación → general,
engorda → engorda, mixto → ambos. Los documentos con saldo cero y las tropas
de otros predios no son asignaciones vigentes. El uso omitido se interpreta
como mixto y una tropa sin tipo como general, manteniendo la transición.

Sin asignaciones compatibles, con cantidad esperada cero o ante un error de
consulta, el inicio permanece bloqueado. Las respuestas tardías de otro
alcance no pueden habilitar el botón ni reemplazar la cantidad elegida.
El backend vuelve a validar tipo y existencias dentro de la transacción de
inicio, antes de crear sesión, ticket o reserva del equipo. Un conteo de todo
el predio rechaza saldos positivos incompatibles o sin una tropa registrada;
el operador debe corregir el inventario. La recuperación de una sesión
existente conserva su contexto histórico y sus controles de detención.

Se retiraron del formulario previo los campos “Sector o lugar de paso” y
“Observación inicial”. Las observaciones del resultado final siguen
disponibles. Los campos históricos y la compatibilidad de la API se conservan.

En el historial, “Todas las sesiones” conserva acceso a los conteos anteriores
aunque ya no haya ganado presente. El filtro global sigue ofreciendo las
tropas de la finca. Un filtro seleccionado que ya no corresponde al predio
se limpia, invalida su paginación y recarga el historial. Las respuestas de
un filtro anterior se descartan. Actualizar el historial recarga también las
asignaciones del selector.

### Rutas

Todas las rutas están bajo `/api/ganadero`:

- `GET/PUT /finca`; nombre de finca.
- `GET/POST /predios`, `GET/PUT /predios/:id`, `POST /predios/:id/archivar`.
- `GET/POST /tropas`, `PUT /tropas/:id`, `GET /existencias`; la tropa incluye
  `nombre` y `tipo` (`general` o `engorda`).
- `GET/POST /movimientos`; movimientos paginados y filtrables por `predio_id`
  (origen o destino) y `tropa_id`.
- `GET /conteo-contexto?predio_id&tropa_id`; calcula la cantidad declarada antes
  de iniciar y permite confirmarla en la app.
- `GET /sesion-activa`; recupera el contexto de una sesión activa tras una
  desconexión o reinicio de la app.
- Dashboard, conteos y alertas admiten `predio_id`; conteos admiten `tropa_id`,
  `desde` y `hasta`. `GET /dashboard` sin predio devuelve también `resumen_finca`;
  con predio devuelve `resumen_predio` (ganado presente, tropas y último conteo).
  Los registros anteriores sin predio se identifican como
  “Histórico anterior · Predio no registrado”.
- `GET /conteos/ultimos-por-predio`; último conteo de cada predio del usuario,
  con la misma prioridad de documentos actuales sobre heredados y el mismo
  desempate por fecha e identificador que el historial.

## Datos complementarios y comprobantes

El registro y la edición del predio conservan departamento, comunidad y
observaciones como datos opcionales. Coordenadas, referencia de ubicación y
fotografías se retiraron del formulario y del contrato del backend. Las rutas
de fotografías ya no existen. No se necesita un bucket para registrar predios
ni realizar conteos.

Los documentos y archivos antiguos se conservan sin migraciones ni borrados;
los campos retirados no se publican en las respuestas de predios ni en el
contexto de nuevos conteos. `storage.rules` mantiene denegado el acceso directo
para proteger archivos que pudieran existir. Esta modificación no despliega
reglas ni cambia recursos externos.

La app conserva la exportación local con `pdf`/`printing`. Un comprobante usa
el registro histórico guardado; no es un certificado oficial.

## Validación antes de despliegue

Ejecutar unitarias de backend, integración con emuladores Auth/Firestore,
`flutter analyze` y `flutter test`. Comprobar transferencias parciales,
reintentos, autorización cruzada, bloqueo durante conteo, independencia entre
predios y persistencia del contexto histórico. Verificar que el registro de un
predio o tropa sin ganado se rechaza sin crear documentos parciales y que los campos retirados se
rechazan sin borrar los datos heredados. Compartir PDF y BLE/Jetson se
comprueban en Android con autorización del operador.

No hay inventario individual, mapas, cálculo nutricional ni modo offline
completo en esta versión. Nunca presentar estado guardado o autenticado sin
confirmación del backend.

## Navegación del ganadero

- Mi finca usa la misma barra inferior que el predio, con tres destinos:
  Predios, Tropas y Movimientos. La selección acompaña el toque o el
  desplazamiento horizontal; no se repiten pestañas en el encabezado.
- Mi finca permite buscar predios por nombre o localidad, sin distinguir
  mayúsculas ni tildes. El filtro no cambia el total de ganado declarado.
  Las tarjetas activas abren su predio; su botón de movimiento sigue siendo
  independiente. Los archivados requieren activar su filtro y no se abren.
- Resumen, Conteo, Historial y Ficha muestran sección y predio en el encabezado.
  La flecha vuelve a Mi finca. Con sesión activa o resultado pendiente, tanto
  la flecha como el retroceso Android conservan el contexto y ofrecen
  «Ir al conteo». Cambiar de pestaña conserva el estado y oculta el teclado.
- Cada sección conserva su propia posición de desplazamiento. Las animaciones
  de pestañas ocultas se suspenden; el servicio de comunicaciones sigue activo.
- Conteo muestra la acción siguiente antes de los cinco pasos. El indicador
  distingue conexión, consulta de estado e inicio; se conservan los controles
  de detención, recuperación y guardado.
- Historial muestra primero filtros y conteos. Las alertas se despliegan en
  «Alertas del predio». Una selección vacía permite ir a Conteo sin cambiar
  de predio. Se conserva la paginación y el acceso al detalle.
  «Historial anterior / todos» aparece al final del contenido desplazable,
  después de las alertas, y abre un repositorio independiente sin alterar el
  predio seleccionado. Ya no ocupa un pie fijo en Mi finca.

## Ciclo de conteo y cierre de la conexión

La pantalla activa muestra un acumulado provisional, la cantidad declarada y
la antigüedad de la última consulta válida. Un dato ausente se representa con
«—» y no con cero. Las diferencias se presentan al finalizar. El botón
«Finalizar conteo» permanece sobre la navegación, pide confirmación y envía T;
solo una respuesta final autenticada habilita el guardado. Un timeout mantiene
«Finalización pendiente de confirmar» y permite consultar Q o reintentar T.
No se marca el resultado como guardado hasta la confirmación del backend. Un 409 de
sesión se propaga como fallo y suspende el sondeo repetitivo: la consulta de
recuperación contrasta el contexto con `/sesion-activa` y consulta H antes de
volver a Q. Solo un IDLE autenticado del equipo puede liberar una sesión
incierta. En backend, H/IDLE también cierra el registro propio observado al
emitir el ticket; no sobrescribe un resultado final ni una sesión posterior.


Las consultas Q concurrentes comparten una operación. El sondeo automático
continúa para sesiones pendientes o BUSY con esperas crecientes; se cancela al
cerrar o guardar. La fecha de R1 se utiliza después de que el backend verifica
la trama para descartar respuestas anteriores. Una disminución del acumulado
conserva el último dato válido, muestra advertencia e impide guardar un final
inconsistente. El contexto se mantiene mientras exista una operación incierta.

Volver a Mi finca, tanto por flecha como por retroceso Android, espera a que
termine la desconexión BLE antes de limpiar el predio. Durante el cierre no se
aceptan nuevas acciones. Una sesión activa o un resultado pendiente impiden
cambiar de predio; perder BLE no detiene la Jetson ni elimina esa sesión.
Cambiar de pestaña dentro del mismo predio mantiene la conexión.

El receptor Jetson prioriza final JSON validado, luego status JSON de la misma
sesión y finalmente logs heredados cuando no hay JSON utilizable. Se conserva
la precedencia entre consultas; los snapshots con fecha anterior o duplicada
no sustituyen el acumulado. Los logs solo admiten enteros decimales entre 0 y
1.000.000. Una regresión genera `worker_count_regression`; un final regresivo
produce ERROR, sin convertirlo en un resultado guardable.

## Verificación en equipos — 2026-11-11

Se verificó acceso SSH a la Jetson y disponibilidad de `/dev/video0` y SPI.
Se respaldó el receptor en
`/home/cow/Documents/Script/.bovisense-backups/20261111-count-lifecycle/`
y se actualizó `lora_jetson_rx.py`; la sintaxis y el arranque del servicio
`bovisense-lora.service` se verificaron. No se cambió el modelo, la clave ni
la configuración de radio. El APK debug actualizado se instaló conservando
los datos de la aplicación en el teléfono Android conectado.

La prueba física de conteo desde la aplicación quedó pendiente: la cuenta de
prueba existe y está habilitada en Firebase, pero el acceso con las credenciales
proporcionadas fue rechazado. No se restableció su contraseña ni se generaron
conteos simulados en Firestore. Las pruebas locales cubren 146 casos Flutter,
94 casos Python y 22 casos del servicio IoT, además de las otras suites Node.
`count_running.png` es una captura de Flutter Test Engine, no una prueba física
de inferencia ni una medición de precisión del detector.

## Verificación local anterior a la simplificación del registro

- Backend: `npm test` pasa sus siete archivos de pruebas, incluidas las 39 del
  servicio de inventario ejecutadas también directamente y 22 del servicio IoT.
  Las 19 pruebas de
  integración pasan con Auth/Firestore emulados, incluido el traslado
  80 -> 50/30, un conteo detectado de 28 que no
  cambia la existencia declarada de 30, la recuperación de una sesión activa
  aunque el lease BLE expire y el bloqueo de otro contexto.
- Flutter: análisis sin observaciones; 146 pruebas con
  `flutter test --no-pub --dart-define=API_BASE_URL=https://bovi-sense-ai.vercel.app`.
  La URL explícita satisfacía una prueba de configuración previa. El valor por
  defecto actual es `https://bovi-sense-ai.vercel.app`. Las pruebas usan
  dobles HTTP y no hacen peticiones a la API alojada.
- Registro guiado verificado en pruebas de widget: finca, predio, datos
  complementarios y ganado inicial o traslado. El paso de fotografías se
  retiró posteriormente.
- La cantidad declarada se muestra antes de iniciar; si es cero, el botón de
  inicio queda bloqueado y se indica que faltan existencias.
- Reglas de tipo de tropa y uso del predio cubiertas por pruebas: compras
  generales, rechazo de compras/nacimientos en engorda, traslado parcial
  general → engorda desde un cupo, rechazo engorda → general,
  cambio de uso o de tipo con existencias incompatibles y retiro de saldos
  heredados.
- APK debug compilado. Mi finca y selección general → engorda revisadas con
  Flutter Test Engine, incluida navegación con teclado simulado a 320 dp y
  texto al 130 %. No representa una prueba en teléfono. Los goldens son
  `frontend/test/goldens/finca_workspace.png` y
  `frontend/test/goldens/movement_general_engorda.png`. El formulario de inicio
  sin campos opcionales se captura en `frontend/test/goldens/count_assigned_scope.png`.
- PDF generado y texto español comprobado mediante extracción local.
- Las pruebas anteriores de fotos usaban dobles de Storage y decodificación
  con sharp; no se utilizó un bucket real ni equipos físicos. Se retiraron
  junto con la funcionalidad.

## Simplificación del registro — 2026-12-07

Agregar un predio tiene tres pasos: predio, datos complementarios y ganado.
Crear la primera finca añade el paso inicial de nombre de finca (cuatro pasos).
Finalizar guarda el predio con su ganado y vuelve al listado. La opción de
omitir el ganado fue retirada en la revisión de validaciones del 2026-12-08.
No se solicitan coordenadas, referencia ni fotografías. Se conservan
municipio/localidad, superficie, uso, cupos, departamento, comunidad,
observaciones y todas las reglas de inventario y conteo.

La regresión cubre los campos retirados, la conservación de documentos
heredados, el cierre del registro y los reintentos de movimientos sin duplicar
ganado. La integración con emuladores comprueba también que las antiguas rutas
de fotos devuelvan 404.

## Navegación y carga — 2026-12-07

El espacio de trabajo monta solo la pestaña visitada, reteniéndola al cambiar
de destino. Los bloqueos de sesión y la desconexión BLE al regresar a la finca
siguen siendo responsabilidad del contenedor, aunque Conteo no esté visible.
Las notificaciones de telemetría que no cambian esos bloqueos no reconstruyen
todo el contenedor.

Resumen no consulta la lista de alertas, porque ya recibe su número en el
dashboard. Historial carga sus listas en paralelo y reutiliza el resumen ya
disponible. La ficha carga datos y movimientos en paralelo. Las actualizaciones
después de guardar un conteo o leer una alerta también se hacen en paralelo.
Actualizar manualmente sigue consultando al servidor.

`ApiClient` agrupa exclusivamente GET simultáneos con el mismo usuario, URL y
generación de escritura. Elimina la petición al completarse o fallar y entrega
copias independientes a los consumidores. POST/PUT/DELETE cambian la generación
al comenzar y terminar, para no reutilizar una lectura anterior a la operación.
Las firmas, los comandos, los tokens y las comprobaciones de inventario
conservan su validación en el backend.

El listado reemplaza la consulta individual de conteos de cada predio por una
petición conjunta, paralela a las consultas de inventario. Si esa petición
falla, conserva el inventario e informa el error sin mostrar un resultado cero
inventado. Un 404 activa temporalmente la consulta individual anterior, para
permitir actualizar app y backend por separado.

Medición reproducible con dobles HTTP, sin latencia de Internet:

| Recorrido | Antes | Después |
| --- | --- | --- |
| Montar el espacio de trabajo de un predio | 15 solicitudes | 1 solicitud |
| Cargar finca con ocho predios | 13 solicitudes | 6 solicitudes |
| Volver entre pestañas visitadas sin cambios | Sin garantía explícita | Sin solicitudes adicionales en la prueba |

La primera fila no incluye la comprobación previa de sesión activa al abrir
un predio: se mantiene. La segunda requiere el backend actualizado. Las pruebas
comprueban también que un usuario no reciba los datos de otro y que una lectura
posterior a una escritura no comparta la petición anterior. No se han medido
FPS ni tiempos reales en teléfono ni en Vercel. El endpoint conjunto todavía
recorre los conteos propios y heredados del usuario una vez por carga; historiales
muy grandes requerirían evaluar un resumen persistido con pruebas adicionales.

## Altas con inventario obligatorio — 2026-12-08

Una nueva tropa exige nombre, tipo, cantidad entera entre 1 y 1.000.000 y un
predio compatible con cupo. Un predio nuevo exige superficie mayor que cero y
su primera asignación positiva. No se persiste el predio al avanzar entre los
pasos de datos: se confirma al finalizar, junto con la tropa si es nueva, su
existencia y un movimiento. La finca puede permanecer creada si se abandona
el asistente; no quedan tropas ni predios vacíos por un registro incompleto.

El operador distingue ganado no registrado (aumenta el total de la finca) de
ganado ya declarado (traslado que conserva el total). Crear un predio de
engorda permite seleccionar parte de una tropa general existente y nombrar la
nueva tropa de engorda. En mixto esa separación es opcional. Los destinos no
ofrecen el origen, predios archivados, tipos incompatibles ni cupos ocupados.

`POST /predios` recibe los datos del predio, `request_id` y `ganado`:

```json
{
  "nombre": "Norte", "municipio": "San Carlos", "superficie_ha": 10.5,
  "uso": "rotacion", "max_tropas": 1,
  "request_id": "0123456789abcdef0123456789abcdef",
  "ganado": { "cantidad": 80, "nueva_tropa": { "nombre": "Novillos", "tipo": "general" } }
}
```

`ganado` indica exactamente una `nueva_tropa` o una `tropa_id` existente.
Para ganado registrado añade `origen_predio_id` y `origen_tropa_id`; se aplica
la misma validación transaccional de los movimientos. Sin origen, una tropa
nueva declara existencia `inicial`; una tropa general existente recibe una
`compra`. Compras y nacimientos directos en engorda siguen prohibidos.

`POST /tropas` recibe nombre, tipo, `request_id` y `ganado` con `predio_id` y
`cantidad`. Puede añadir ambos identificadores de origen para separar animales
de una tropa existente. PUT conserva la edición de identidad; no permite editar
directamente el saldo. El formulario alternativo de edición de predios no
ofrece creación sin ganado.

Los comprobantes de idempotencia se almacenan en
`Usuarios/{uid}/Fincas/general/Registros/{request_id}` en la misma transacción.
Un fallo no escribe parcialmente; un reintento devuelve el alta original sin
reponer ganado vendido después ni repetir un descuento. Las referencias siguen
limitadas al usuario autenticado y se validan cupos y sesiones activas dentro
de la transacción. No se cambian las reglas de acceso directo de Firestore.

Los registros heredados con saldo cero se conservan. Ventas, bajas, correcciones
negativas y traslados completos pueden dejar un saldo cero legítimo y liberar
un cupo. Esa situación no se confunde con aceptar una nueva alta vacía. Un
conteo automático puede detectar cero y conserva ese resultado real.

Desplegar backend y APK juntos: las altas antiguas que enviaban solo metadatos
se rechazan. No se necesitan migraciones ni borrar documentos existentes.

Comprobación manual antes de la demostración, con backend de pruebas:

1. Rechazar superficie 0 y cantidad inicial 0 sin crear el predio ni la tropa.
2. Registrar Norte, rotación y un cupo, con 80 bovinos generales.
3. Registrar Sur, engorda, seleccionando 30 de esos animales como nueva tropa.
   Deben quedar 50 en Norte, 30 en Sur y 80 en la finca.
4. Reintentar una confirmación perdida: no cambia ninguno de esos saldos.
5. Comprobar que engorda no ofrece compras ni nacimientos y que no acepta
   tropa general ni un segundo identificador con un solo cupo.
6. Vender los 30 de Sur: queda vacío con historial, sin eliminar el registro.
   Conteo debe rechazar el inicio allí hasta que vuelva a recibir ganado.

La regresión local de esta revisión comprende 170 pruebas Flutter, 47 del
servicio de inventario y 23 de integración con emuladores, además del resto
de las suites del backend. No sustituye la prueba de APK, BLE e inferencia en
el teléfono y los equipos de la demostración.

El SDK actual necesita fijar `image 4.5.4`: `image 4.11.0` intenta invocar
`archive.decodeLazy`, inexistente en la versión compatible resuelta. Esta
decisión está registrada en pubspec.yaml y pubspec.lock.

## Registro y coherencia entre ramas — 2026-12-09

Se reprodujo por inspección el mensaje «Identificador de solicitud invalido»:
el formulario anterior de `dev` enviaba solo metadatos al terminar Detalles,
mientras el contrato de altas de `main` exige `request_id` y `ganado` al
finalizar. Las correcciones de registro de `7ec3128` se incorporaron al árbol
de trabajo de `dev`, sin cambiar de rama ni realizar operaciones de merge.

La prueba `frontend/test/farm_registration_contract_test.dart` utiliza el
repositorio y el cliente HTTP reales con transporte simulado. Comprueba que
Detalles no envíe POST, que el último paso incluya el contrato completo,
que una confirmación perdida conserve el identificador y que un rechazo
explícito permita corregir la solicitud. Cubre el primer ingreso y el alta de
otro predio. No accede al backend desplegado ni a Firebase productivo.

Para probar en el teléfono hay que instalar el APK compilado desde la rama
actualizada. El backend debe usar el mismo contrato de alta conjunta; no se
debe quitar la validación del identificador ni generar uno nuevo en cada
reintento para hacer desaparecer el error.
