# BoviSense-AI

<!-- impeccable:product-schema 1 -->

## Platform

android

## Users

Ganaderos que contabilizan animales y mantienen inventario declarado de una
finca con varios predios. El administrador gestiona cuentas y acceso.

## Product Purpose

Relacionar cada conteo visual de bovinos con un predio y una tropa o con todo
el ganado presente. Permitir movimientos entre propiedades sin duplicar
animales y conservar el contexto de cada resultado histórico.

## Operating Context

Teléfono en campo, luz exterior, uso con una mano. Flutter y Material 3 con
backend Express, Firebase Authentication y Firestore. El conteo utiliza BLE,
ESP32, LoRa y Jetson. Internet sigue siendo necesario para las operaciones
autorizadas del backend; esta versión no ofrece un modo offline completo.

## Capabilities and Constraints

Una finca por usuario y varios predios de rotación, engorda o uso mixto.
Cada tropa se clasifica como tropa general o engorda; los predios de engorda
solo admiten engorda, los de rotación solo general y los mixtos ambas. Un
traslado puede cambiar de general a engorda, pero no de engorda a general.
Compras y nacimientos pertenecen a tropas generales. La selección para engorda
puede ser parcial aun desde un predio de un cupo y conserva el remanente.
Inventario agregado por tropa y predio, sin identificación individual. Los
traslados conservan el total; los ajustes necesitan una acción explícita del
usuario. El conteo no cambia automáticamente el inventario. El predio conserva
municipio, departamento, comunidad y observaciones; no registra coordenadas,
referencia de ubicación ni fotografías. Los comprobantes PDF son informativos,
sin carácter oficial.

Las nuevas altas de predios y tropas requieren ganado inicial entero positivo
y una asignación compatible; predios también requieren superficie positiva.
Registrar ganado ya declarado se hace por traslado, conservando el total.
La primera asignación, el alta y su movimiento se guardan en una transacción.
Una venta, baja o traslado completo posterior puede dejar saldo cero; se
conservan el registro y su historial.

## Brand Commitments

Preservar DESIGN.md y los componentes Material 3 actuales. Verde y superficies
claras; texto legible, controles de 48 dp y mensajes de causa y recuperación.

## Product Principles

- Distinguir cantidad declarada de cantidad detectada.
- Conservar el contexto histórico aunque cambie el predio.
- Mostrar guardado y autenticación solo con confirmación del sistema.
- Conservar los datos anteriores durante la transición.
