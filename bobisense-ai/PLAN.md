# Plan de la landing de BoviSense

## Objetivo y público
Presentar el sistema a productores y responsables de fincas ganaderas. Explicar el valor de contrastar el conteo visual con las existencias declaradas y facilitar una solicitud de demostración.

## Dirección
Página en español, HTML/CSS/JavaScript sin compilación ni dependencias de ejecución. Identidad verde bosque y crema, tipografía editorial, fotografía protagonista y composición clara. Diseño adaptable, navegación por teclado y movimiento reducido. La app Android mantiene su identidad actual; esta carpeta contiene una superficie comercial independiente.

## Estructura prevista antes de desarrollar
1. Navegación y portada de campo con cuadricóptero.
2. Beneficios de observar, contrastar y documentar.
3. Equipo ilustrado y desglose: cuadricóptero, Jetson Orin Nano, cámara CSI IMX219, radiocontrol y puente ESP32/LoRa.
4. Flujo de operación desde el alcance de conteo hasta su resultado.
5. Vista interactiva con datos de ejemplo y escenarios de diferencia.
6. Gestión de finca, predios, tropas, movimientos e historial.
7. Preguntas frecuentes y solicitud de demostración.

## Contenido y límites
Fuentes: PRODUCT.md, README.md, DESIGN.md, docs/arquitectura/finca-predios.md, docs/arquitectura/flujos-datos.md, jetson/README.md, comunicacion-iot/hardware/README.md y código actual de los módulos correspondientes.

- Usar Jetson Orin Nano, denominación documentada del equipo.
- Un usuario administra una finca con varios predios. Inventario agregado, sin identificación biológica individual.
- El conteo no modifica automáticamente las existencias.
- La aplicación requiere Internet para las operaciones autorizadas del backend; BLE/LoRa transporta órdenes y resultados del equipo.
- El radiocontrol del vuelo se representa separado de las órdenes de conteo. No atribuir vuelo autónomo al software.
- No inventar clientes, testimonios, métricas de rendimiento, precios, certificaciones o disponibilidad comercial.
- Imágenes generadas identificadas como conceptuales; datos interactivos identificados como ejemplo.
- Contacto comercial confirmado: +591 71338567, con enlaces directos a WhatsApp y llamada.

## Entregables
index.html, styles.css, script.js, assets locales, README de ejecución/configuración, registro de imágenes y este plan.

## Verificación
Inspección visual en escritorio y móvil, enlaces y recursos locales, navegación móvil, selector de demostración, preguntas frecuentes, enlaces de contacto y ausencia de errores de JavaScript. Sin modificar otros módulos del repositorio.

## Resultado
Implementación completada. Verificación en Chrome sin desbordamientos en 320, 390, 768, 1024, 1440 y 1920 px. Tres escenarios, tres capturas de app, menú móvil y Escape, FAQ, contacto telefónico/WhatsApp y navegación sin JavaScript comprobados. Sin imágenes rotas, enlaces internos rotos ni errores del navegador. Evidencia en `qa/report.json` y capturas de `qa/`.

Contacto actualizado a teléfono/WhatsApp +591 71338567 por indicación del usuario. El formulario se reemplazó por contacto directo. La sección de pasos usa un fondo verde salvia claro con texto oscuro. La página no se publicó en Internet.
