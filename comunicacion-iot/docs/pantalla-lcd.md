# LCD del puente terrestre

El sketch `bridge_hotspot_lora_discovery` vuelve a mostrar el avance de la
operacion en un LCD I2C **16x2**, confirmado por el usuario. Los textos usan
ASCII sin tildes para evitar caracteres incorrectos en el HD44780.

## Mensajes

| Evento | Primera fila | Segunda fila |
| --- | --- | --- |
| Arranque de radio | Iniciando equipo | Conecta tu app |
| Puente disponible | BoviSense listo | Conecta tu app |
| Conexion y ajuste automatico | 1. Conectando | Espera... |
| Jetson responde H | 1. Conectado | Prepara en app |
| Solicitud P | 2. Preparando | Espera... |
| Respuesta READY | 2. Equipo listo | Pulsa Iniciar |
| Solicitud S | 3. Iniciando | Espera... |
| STARTED sin cantidad | 3. Contando | Parcial: -- |
| RUNNING con cantidad | 3. Contando | Parcial: 118 |
| Solicitud T | 4. Finalizando | Espera... |
| STOPPED/RESULT con cantidad | 4. Guarda en app | Total: 118 |
| Final sin cantidad | 4. Guarda en app | Revisa la app |
| Telefono desconectado | Telefono fuera | Reconecta la app |
| Respuesta con conteo desconocido o mas de 30 s sin actualizar | Sin actualizar | Ultimo: 118 |
| Timeout del puente | Sin respuesta | Revisa la app |
| Equipo ocupado / cola llena | Equipo ocupado | Revisa la app |
| Radio no disponible | Equipo no listo | Reintentando... |
| Respuesta ERROR | Conteo con error | Revisa la app |

`0` es un resultado valido; `--` significa desconocido. Una consulta Q no
reinicia la pantalla ni el parcial. Al perder conexion no se afirma que
el conteo haya terminado. Los mensajes no inician, detienen ni repiten ordenes.

El LCD muestra informacion de respuestas correlacionadas del enlace, no
verifica firmas. La app/backend conservan la autenticacion y el guardado:
el LCD nunca afirma que el resultado esta verificado o guardado en Firebase.

## Configuracion

- Pines configurados en el sketch: `LCD_SDA_PIN=21`, `LCD_SCL_PIN=22`, valores
  I2C habituales del ESP32. El modelo 16x2 esta confirmado; comprobar que estos
  pines coinciden con el cableado existente antes de cargar.
- Deteccion automatica limitada a `0x27` y `0x3F`; sin escanear otros dispositivos.
- Compatible con HD44780 y adaptador PCF8574 de mapeo habitual de
  LiquidCrystal_I2C: P0=RS, P1=RW, P2=E, P3=luz, P4..P7=datos.
- Usa `Wire`, incluido en ESP32; no requiere instalar LiquidCrystal_I2C.
- No se cambian los pines SPI/radio, UUID BLE, C1/R1 ni A1/B1/F1/K1.

El controlador escribe un byte de puerto por transaccion para admitir
variantes que ignoran bytes posteriores, segun la interfaz descrita en la
[hoja de datos PCF8574 de Texas Instruments](https://www.ti.com/lit/ds/symlink/pcf8574.pdf).

## Tiempo y recursos

Solo `loop()` actualiza el modelo y usa I2C, despues de atender radio, colas y
notificaciones. Durante TX se pospone la pantalla. Se emite como maximo una
transaccion corta por iteracion, con timeout I2C de 3 ms; la inicializacion
y los pulsos se secuencian por `millis()`, sin `delay()` adicional.

No se borra la pantalla en cada consulta: se actualizan solo caracteres
distintos y se rellenan con espacios los restos de numeros anteriores.
Un LCD ausente no impide arrancar BLE/LoRa. Si pierde respuesta, se suspende
su escritura y se vuelve a comprobar a los 30 segundos. No se crean tareas,
colas, timers de callback ni memoria dinamica de presentacion.

## Archivos que deben permanecer juntos al cargar

Abrir y subir `bridge_hotspot_lora_discovery.ino` en Arduino IDE, manteniendo
en su carpeta:

- `bridge_protocol.h`: contrato existente.
- `bridge_display.h`: mensajes y estados de pantalla.
- `bridge_lcd.h`: actualizacion I2C acotada.

## Verificacion

`python3 -B -m unittest discover -s comunicacion-iot/tests -p 'test_*.py'`
compila y ejecuta tanto el contrato de transporte como `test_bridge_display.cpp`.
Este ultimo reconstruye pulsos, comandos HD44780 y memoria de las dos filas
con un bus simulado: incluye ambas direcciones I2C, cero/desconocido, maximo
de animales, reconexion, LCD ausente, retiro/reaparicion, no parpadeo por
redibujado y rollover de `millis()`.

La compilacion del sketch completo se comprueba con ESP32 Dev Module y las
bibliotecas locales existentes. Pendiente de validacion fisica: contraste,
direccion/pines del LCD real y el recorrido completo durante un conteo.
