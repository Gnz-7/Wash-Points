# Slice 23 - Tiempo real de ocupación, reembolsos con OAuth e idempotencia de reserva

| Campo | Valor |
|-------|-------|
| **Slice** | 23 |
| **CU** | CU-02 (consultar disponibilidad), CU-03 (reservar y pagar seña), CU-05 (gestionar puestos), CU-06 (administrar agenda) |
| **US** | US-A01 (demanda espontánea), US-A05 (agenda del día), US-C01 (reservar con seña), US-C05 (ver disponibilidad actualizada) |
| **Reglas** | RB-2 (sincronización en tiempo real) es el eje: la grilla, el hub y la agenda reflejan la misma ocupación. RB-1 (seña) se refuerza con el pre-chequeo de pago al cancelar y con la idempotencia de la reserva. Ninguna regla se relaja. |
| **Perfil** | `backend`, `frontend`, `payments`, `qa` |
| **Depende de** | slices 00–22. Reutiliza la outbox y el hub del slice-03/12, la grilla del slice-17, los reembolsos del slice-15/20, la máquina de estados del slice-04 y el mapa/GPS del slice-21 |
| **Estado** | **Implementado — verificación pendiente.** El código y la migración están en `SRC/`; falta registrar la salida real de `dotnet build/test` y `flutter analyze/test` en §10.1 (no se ejecutaron comandos al redactar esta spec) |

---

## 1. Problema

Aun con la sincronización del slice-12 y la grilla del slice-17, quedaban cuatro huecos operativos:

1. **La grilla decía «ocupado» sin decir qué puesto.** `GET /slots` publicaba `puestosLibres` y un `motivo`, pero no el detalle de **cuáles** puestos estaban tomados. El cliente veía un horario disponible y, al elegir un puesto, chocaba con `409`. El hub tampoco publicaba el nombre legible del puesto: el panel mostraba UUIDs.
2. **La grilla no se refrescaba sola.** Un turno de otro cliente (reserva o demanda espontánea) podía dejar sin cupo el horario elegido, pero la pantalla de reserva no reaccionaba a los eventos de ocupación/agenda.
3. **Los reembolsos no se ejecutaban con OAuth.** El worker de reembolsos se registraba según `Pagos:AccessToken` (token global obsoleto desde el slice-20), no según las credenciales que el reintegro realmente necesita. Resultado: con OAuth configurado, el worker no arrancaba. Además, cancelar un turno sin pago aprobado generaba reintegros fantasma, y un fallo de token en un lote podía abortar el tick completo.
4. **La reserva no se podía reintentar tras cancelar.** La clave de idempotencia quedaba en el turno cancelado, y el índice único parcial bloqueaba el mismo puesto y horario (`23505`), devolviendo un turno sin `initPoint`.
5. **El mapa no centraba ni avisaba.** En origen inseguro (`http://192.168.x.x:8081`) `geolocator` lanzaba `UnsupportedError`/`NoSuchMethodError`, que son `Error` y escapaban del `on Exception`; el punto azul no aparecía, no se centraba y no había aviso.

---

## 2. Alcance y no alcance

### Dentro del alcance

- **`PuestosOcupados` en `/slots`**: ids de los puestos activos y compatibles con un turno que solapa el slot (reserva o demanda espontánea).
- **`PuestoNombre` en el hub**: `IntervaloOcupado` y `DisponibilidadItem` publican el nombre legible; el publicador enriquece el payload de ocupación con caché por lote.
- **Recarga automática de la grilla** ante `disponibilidad_actualizada`/`agenda_actualizada`, con debounce de 500 ms (`esperaRecargaSlotsProvider`) y liberación de la selección que quedó inválida.
- **Chip «· Ocupado»** en el selector de puesto, deshabilitado.
- **Outbox a 1 s** en el compose (`Pagos__IntervaloWorkerSegundos: "1"`).
- **`WorkerReembolsos` con credenciales OAuth** (`OpcionesVinculacionMp.CredencialesDeCobroFaltantes()`), warning con nombres si faltan.
- **Pre-chequeo de pago aprobado** al cancelar: sólo se genera reintegro si el turno estaba `confirmado` y hay pago aprobado.
- **Hardening del tick**: un token inválido marca **esa** fila como `fallido` y el tick sigue; un `catch (Exception)` no aborta el lote.
- **Polling de 10 s en «Mis turnos»** mientras haya un reintegro `pendiente`.
- **Liberación de `IdempotencyKey`** al pasar a un estado terminal + migración de backfill `20261208120000_LiberarIdempotenciaEstadosTerminales`.
- **Mapa**: centrado a zoom 16, chip «Tu ubicación», guard de contexto seguro, captura `on Object` y reintento con causa.
- **Ajustes visuales de la rama** (tema oscuro glassmorphic, splash, logo, contraste): se mencionan en el alcance como presentación; no cambian contratos ni reglas.

### Fuera del alcance

- Navegación giro a giro y notificaciones push.
- Reembolso manual desde el panel.
- Autohospedaje de Mercado Pago o de OSRM.
- Cambios al esquema de datos: la migración de este slice es **de datos** (backfill), no de esquema.
- Nuevas reglas de negocio en `OVERVIEW.md` (no se modifica).

---

## 3. Decisiones

### D-23.1 - `PuestosOcupados` en `SlotCalculado`

`SlotCalculado` agrega `PuestosOcupados` (`IReadOnlyList<Guid>`): ids de los puestos activos y compatibles con un turno que solapa el slot. El origen (reserva o espontánea) no cambia el cálculo; la ocupación sale de la misma fuente (`IOcupacionRepositorio`), así que RB-2 queda intacta. `puestosLibres` sigue siendo el conteo; `puestosOcupados` es el detalle que permite deshabilitar un puesto puntual cuando el horario sigue disponible por otro.

### D-23.2 - `PuestoNombre` en el hub

`IntervaloOcupado` gana `PuestoNombre`; `DisponibilidadConsulta` lo materializa y `DisponibilidadItem` lo expone. El publicador enriquece el payload de ocupación con el nombre del puesto, con una caché por lote para no consultar por fila. Reenvía el payload como **string serializado** con las mismas `OpcionesPayload`, para no romper la serialización `snake_case` de los enums. El cliente lo parsea de forma tolerante: si falta, cae al UUID.

### D-23.3 - Outbox a 1 s en el compose

`Pagos__IntervaloWorkerSegundos: "1"` en `docker-compose.yml` hace que la outbox publique casi en el commit. **Trade-off explícito:** la misma opción es el reloj del worker de respaldo y expiración, así que también pasa a latir cada segundo (≈30× más ticks contra Postgres y la pasarela). Se acepta para el piloto porque el retraso de 30 s rompía la sensación de tiempo real del diálogo espontáneo; el comentario del compose lo advierte y este riesgo queda en §7.

### D-23.4 - Recarga de grilla con debounce y liberación de selección

`PantallaReserva` escucha `disponibilidad_actualizada` y `agenda_actualizada` del lavadero; agrupa una ráfaga en un solo `GET /slots` con `esperaRecargaSlotsProvider` (500 ms, `Duration.zero` en tests). Tras recargar: si el slot elegido desapareció o dejó de ofertarse, se limpia la selección completa; si sigue disponible pero el puesto elegido pasó a estar tomado, se suelta sólo el puesto. El evento es una **señal de invalidación** (D-12.2): la grilla se vuelve a pedir al servidor, nunca se reconstruye en el cliente.

### D-23.5 - Chip «· Ocupado» deshabilitado

El selector de puesto marca con «· Ocupado» el puesto cuyo id está en `puestosOcupados` del slot vigente. La comparación normaliza con `trim` + `lowercase` (`_claveId`), porque los ids pueden llegar con espacios o distinto casing. Un puesto ocupado no se puede elegir; el horario sigue reservable por otro puesto.

### D-23.6 - `WorkerReembolsos` condicionado a credenciales de cobro

El worker se registra sólo si `OpcionesVinculacionMp.CredencialesDeCobroFaltantes()` está vacío, o sea con `MercadoPago:ClientId` + `ClientSecret` + `ClaveTokens`. Son las que permiten refrescar y descifrar el token del lavadero que ejecuta el reintegro. `RedirectUri` queda afuera a propósito (sólo interviene en el alta de la vinculación). `Pagos:AccessToken` ya no cuenta: es obsoleto y no interviene en ningún cobro. Si faltan, el arranque sigue y se emite un warning con los nombres faltantes; los reintegros quedan `pendiente`.

### D-23.7 - Pre-chequeo de pago aprobado al cancelar

`CancelacionClienteServicio` sólo genera reintegro si el turno estaba `confirmado` **y** `ObtenerPagoAprobadoAsync(...)` devuelve un pago. Si no, la cancelación devuelve `NoAplica`/`SinPago` y no crea una fila de reembolso. Esto evita reintegros fantasma sobre turnos que nunca tuvieron un pago aprobado (por ejemplo, una seña en efectivo o un pendiente que expiró).

### D-23.8 - Hardening del tick de reembolsos

`ProcesarReembolsosServicio` aísla los fallos por fila: `TokenMpInvalidoException` marca **esa** fila como `fallido` con el motivo (`UltimoError`); un `catch (Exception)` genérico también marca esa fila sin abortar el tick. Un token indescifrable o una clave ausente no dejan filas reclamadas hasta vencer el lease ni detienen el resto del lote.

### D-23.9 - Polling de 10 s en «Mis turnos»

`MisTurnosNotifier` activa un polling de 10 s (`intervaloPollingReembolsoProvider`) **sólo** mientras haya algún turno con `EstadoReembolso.pendiente`; cuando no queda ninguno, lo detiene (`_sincronizarPolling`). `Duration.zero` lo desactiva en tests. Hay un solo refresco en vuelo (`_recargando`) para no solapar pedidos.

### D-23.10 - Liberar `IdempotencyKey` en estados terminales

`Turno.TransicionarA` pone `IdempotencyKey = null` al entrar en un estado terminal (`cancelado`, `expirado`, `no_presentado`, `finalizado`). Invariante: la clave sólo vive mientras el turno es un intento **vivo**; un turno cerrado no debe bloquear un nuevo intento sobre el mismo puesto y horario. El índice único parcial sigue detectando los reintentos de un intento vivo.

### D-23.11 - Migración de backfill de idempotencia

La migración `20261208120000_LiberarIdempotenciaEstadosTerminales` es **de datos**, sin cambio de esquema: `UPDATE turnos SET idempotency_key = NULL WHERE estado IN ('cancelado','expirado','no_presentado','finalizado')`. Es idempotente (sólo toca filas terminales que todavía tienen clave) y corrige las filas cerradas antes de D-23.10. Sin este backfill, el índice único parcial `turnos_idempotency_unicos` sigue bloqueando el mismo puesto y horario y el reintento de reserva choca con `23505`, devolviendo un turno cancelado sin `initPoint`.

### D-23.12 - Mapa: zoom 16, etiqueta, guard y reintento

`PantallaBusqueda` centra a `zoomUbicacionUsuario = 16` (constante pública en `mapa_controlador.dart`) en los tres caminos: primer toque, FAB con posición y cada emisión del stream. El FAB muestra un spinner mientras pide la ubicación (`_pidiendoUbicacion`, guard contra doble toque, `finally` lo apaga si `mounted`). Si falla, muestra un `SnackBar` con la causa y «Reintentar»; si el permiso está bloqueado en web no ofrece reintento, y si hay ajustes ofrece «Abrir ajustes». `ServicioUbicacion.obtenerUbicacion` tiene guard `esWeb && !origenSeguro` (motivo `mensajeSinHttps`) y captura `on Object`; `permisoConcedido` degrada a `false`. `PlataformaGeolocator` captura `on Object` en sus cinco métodos. El controlador de cámara vive en `mapaControladorProvider` (`autoDispose`), y `MarcadorUsuario` gana la etiqueta visible «Tu ubicación» con `Marker.computePixelAlignment` para clavar el centro del punto en la coordenada.

### D-23.13 - Ajustes visuales de la rama

El tema oscuro glassmorphic, el splash, el logo y los ajustes de contraste son presentación. Se documentan como parte de la rama, sin decisión de producto ni cambio de contrato.

---

## 4. Contratos

### 4.1 `GET /api/lavaderos/{id}/slots?fecha=YYYY-MM-DD&tipoLavadoId=…`

Cambio **aditivo**: cada slot agrega `puestosOcupados`.

```json
{
  "abierto": true,
  "franjas": [{ "apertura": "08:00", "cierre": "20:00" }],
  "slots": [
    {
      "inicio": "10:00",
      "fin": "10:30",
      "disponible": false,
      "puestosLibres": 0,
      "motivo": "ocupado",
      "puestosOcupados": ["guid-puesto-1", "guid-puesto-2"]
    }
  ]
}
```

`puestosOcupados` es la lista de puestos activos y compatibles con un turno que solapa el slot. `motivo` y `puestosLibres` conservan su semántica del slice-17.

### 4.2 Hub `disponibilidadActualizada`

`DisponibilidadItem` agrega `puestoNombre` (string). El payload conserva `turnoId`, `puestoId`, `origen`, `desde`, `hasta`.

```json
{
  "turnoId": "guid",
  "puestoId": "guid",
  "puestoNombre": "Puesto 1",
  "origen": "app | espontanea",
  "desde": "2026-12-08T10:00:00",
  "hasta": "2026-12-08T10:30:00"
}
```

El publicador enriquece el payload con el nombre (caché por lote) y lo reenvía como string serializado con las mismas `OpcionesPayload`, de modo que los enums siguen en `snake_case`. Un cliente viejo que no conozca `puestoNombre` lo ignora.

### 4.3 Migración `20261208120000_LiberarIdempotenciaEstadosTerminales`

Sin cambio de esquema. Backfill idempotente:

```sql
UPDATE turnos
SET idempotency_key = NULL
WHERE estado IN ('cancelado', 'expirado', 'no_presentado', 'finalizado');
```

Se aplica automáticamente al arrancar la API (`MigrateAsync`, slice-20).

### 4.4 Configuración

| Clave | Uso | Obligatoria |
|-------|-----|-------------|
| `Pagos:IntervaloWorkerSegundos` (`Pagos__IntervaloWorkerSegundos`) | Tick de la outbox **y** del worker de respaldo/expiración; el compose lo fija en `1` | No; default 30 |
| `MercadoPago:ClientId` + `ClientSecret` + `ClaveTokens` | Condición de registro de `WorkerReembolsos` | No; sin ellas el worker no se registra y los reintegros quedan `pendiente` |
| `Pagos:AccessToken` | **Obsoleto**; no interviene en cobros ni en la condición del worker | No |

### 4.5 Contrato del cliente (sin API)

- `esperaRecargaSlotsProvider` (`Duration`, 500 ms) — debounce de la recarga de grilla.
- `intervaloPollingReembolsoProvider` (`Duration`, 10 s) — polling de «Mis turnos»; `Duration.zero` lo desactiva.
- `zoomUbicacionUsuario` (`16`) — constante pública del mapa.

---

## 5. Casos de aceptación

| CA | Enunciado |
|----|-----------|
| CA-S23.1 | `GET /slots` publica `puestosOcupados` con los puestos tomados del slot; un slot disponible por otro puesto sigue reservable. |
| CA-S23.2 | El hub publica `puestoNombre` y el cliente lo muestra; si falta, cae al UUID sin romper el parseo. |
| CA-S23.3 | La grilla se recarga ante un evento de ocupación/agenda del lavadero, agrupando la ráfaga en un solo `GET /slots`. |
| CA-S23.4 | Si el slot elegido deja de estar disponible, se limpia la selección; si sólo se ocupó el puesto elegido, se suelta sólo ese puesto. |
| CA-S23.5 | El chip «· Ocupado» deshabilita el puesto tomado y no impide elegir otro. |
| CA-S23.6 | `WorkerReembolsos` se registra con `ClientId` + `ClientSecret` + `ClaveTokens`; sin ellas el arranque sigue y hay warning con los nombres. |
| CA-S23.7 | Cancelar un turno sin pago aprobado no genera reintegro. |
| CA-S23.8 | Un token inválido marca esa fila como `fallido` y el tick sigue con el resto del lote. |
| CA-S23.9 | «Mis turnos» sondea cada 10 s sólo mientras hay un reintegro `pendiente` y detiene el polling al terminar. |
| CA-S23.10 | Un turno que pasa a estado terminal libera `IdempotencyKey` y permite reintentar la reserva del mismo puesto y horario. |
| CA-S23.11 | La migración de backfill libera la clave de los turnos terminales existentes y es idempotente. |
| CA-S23.12 | El mapa centra a zoom 16, muestra «Tu ubicación», captura `Error` de la plataforma y ofrece reintento con la causa. |

---

## 6. Tareas

| Tarea | Descripción | Archivos principales |
|-------|-------------|----------------------|
| T-258 | `PuestosOcupados` en `SlotCalculado` y `/slots` | `Application/Horarios/{GrillaSlots,ServicioSlots}.cs`, `Api/Program.cs` |
| T-259 | `PuestoNombre` en `IntervaloOcupado`, `DisponibilidadConsulta`, `DisponibilidadHub` y publicador | `Domain/Puertos/Ocupacion/IntervaloOcupado.cs`, `Infrastructure/Persistencia/DisponibilidadConsulta.cs`, `Api/{PublicadorOutbox,DisponibilidadHub}.cs` |
| T-260 | Recarga de grilla con debounce y liberación de selección | `features/reserva/presentation/{pantalla_reserva,reserva_notifier}.dart`, `features/reserva/domain/grilla_slots.dart` |
| T-261 | Chip «· Ocupado» deshabilitado | `features/reserva/presentation/pantalla_reserva.dart` |
| T-262 | Outbox a 1 s en el compose | `docker-compose.yml` |
| T-263 | `WorkerReembolsos` con `CredencialesDeCobroFaltantes` + warning | `Api/Program.cs`, `Infrastructure/MercadoPago/OpcionesVinculacionMp.cs` |
| T-264 | Pre-chequeo de pago aprobado al cancelar | `Application/Cancelacion/CancelacionClienteServicio.cs` |
| T-265 | Hardening del tick de reembolsos | `Application/Reembolsos/ProcesarReembolsosServicio.cs` |
| T-266 | Polling de 10 s en «Mis turnos» | `features/misturnos/presentation/mis_turnos_notifier.dart` |
| T-267 | Liberación de `IdempotencyKey` en `TransicionarA` | `Domain/Turnos/Turno.cs` |
| T-268 | Migración de backfill | `Infrastructure/Persistencia/Migraciones/20261208120000_LiberarIdempotenciaEstadosTerminales.cs` |
| T-269 | Fix del mapa (zoom, etiqueta, guard, reintento, provider) | `lib/core/mapas/*`, `lib/core/ubicacion/*`, `features/busqueda/presentation/pantalla_busqueda.dart` |
| T-270 | Cierre documental de este slice | esta spec, `SPECS/README.md`, `AGENTS.md`, `DOCS/*` |

---

## 7. Riesgos

1. **Outbox a 1 s = 30× ticks.** `Pagos:IntervaloWorkerSegundos` también mueve el respaldo y la expiración. Con muchos turnos pendientes, sube la carga contra Postgres y la pasarela. Mitigación: es configuración de compose, no de código; se puede volver a 30 s sin tocar la lógica.
2. **`puestosOcupados` puede quedar obsoleto.** Es una foto del momento; entre el `GET /slots` y la reserva, otro cliente puede tomar el puesto. Mitigación: la reserva revalida en el servidor y el `409 slot_ya_ocupado` sigue siendo la garantía final (RB-2).
3. **Debounce de 500 ms.** Un evento que llega justo después de la recarga puede quedar cubierto por el siguiente; es aceptable porque la outbox es *at-least-once* y el polling/REST acota la ventana.
4. **Worker de reembolsos silencioso.** Sin las tres credenciales el worker no se registra; los reintegros quedan `pendiente` y sólo un warning lo indica. Mitigación: el warning nombra las claves faltantes y `.env.example` lo documenta.
5. **Pre-chequeo de pago.** Depende de `ObtenerPagoAprobadoAsync`; un pago registrado fuera de orden podría no verse en el momento de cancelar. Mitigación: la cancelación no crea reintegro si no hay pago, y un pago tardío no revive el turno (slice-15).
6. **Backfill de idempotencia.** La migración toca filas históricas; es idempotente y sólo limpia claves de estados terminales. Mitigación: `WHERE estado IN (...)` acotado.
7. **Mapa en origen inseguro.** El guard y `on Object` cubren los `Error` de `geolocator`, pero los permisos y las teselas reales sólo se validan en dispositivo.

---

## 8. Verificación

```powershell
dotnet build SRC\BACKEND\WashPoints.sln
dotnet test SRC\BACKEND\WashPoints.sln
cd SRC\FRONTEND\wash_points_app
flutter analyze
flutter test
```

Criterio de cierre: build sin errores, suite .NET en verde (incluida la integración que requiere Docker), `flutter analyze` limpio y `flutter test` en verde. **No se ejecutaron comandos al redactar esta spec**; §10.1 queda pendiente de las salidas reales.

---

## 9. Trazabilidad

| CA | Decisión | Tareas | Evidencia prevista |
|----|----------|--------|--------------------|
| CA-S23.1 | D-23.1 | T-258 | `SlotsTest` (contrato `/slots`), `repositorio_reservas_test` |
| CA-S23.2 | D-23.2 | T-259 | `PublicadorSignalRTest`, `disponibilidad_notifier_test`, `intervalo_ocupado_test` |
| CA-S23.3 | D-23.4 | T-260 | `pantalla_reserva_test` (debounce y recarga) |
| CA-S23.4 | D-23.4 | T-260 | `pantalla_reserva_test` (limpieza de selección) |
| CA-S23.5 | D-23.5 | T-261 | `pantalla_reserva_test` (chip «· Ocupado») |
| CA-S23.6 | D-23.6 | T-263 | `ProcesarReembolsosServicioTest` / arranque con warning |
| CA-S23.7 | D-23.7 | T-264 | `CancelacionClienteServicioTest` (`NoAplica`/`SinPago`) |
| CA-S23.8 | D-23.8 | T-265 | `ProcesarReembolsosServicioTest` (fila `fallido`, tick sigue) |
| CA-S23.9 | D-23.9 | T-266 | `mis_turnos_notifier_test` (polling y `Duration.zero`) |
| CA-S23.10 | D-23.10 | T-267 | `MaquinaEstadosTurnoTest`, `ReservaServicioTest` (reintento tras cancelar) |
| CA-S23.11 | D-23.11 | T-268 | `MigracionTest` / test del backfill |
| CA-S23.12 | D-23.12 | T-269 | `pantalla_busqueda_test`, `servicio_ubicacion_geolocator_test`, `mapa_flutter_test`, `marcador_usuario_test` |

RB-2 se protege en D-23.1/D-23.2/D-23.4: la grilla, el hub y la agenda leen y publican la misma ocupación, y el cliente sólo invalida y vuelve a pedir. RB-1 se protege en D-23.7/D-23.10/D-23.11: no hay reintegro sin pago y la reserva puede reintentarse sin duplicar ni bloquear. RB-3 no se toca.

---

## 10. Estado de implementación

Implementado sobre la rama `mejoras` (commits `e994af7`, `4eb9526`, `df97bf6`, con el fix del mapa en el mismo cierre del 08/12/2026). Incluye **una migración de datos** (`20261208120000_LiberarIdempotenciaEstadosTerminales`) y un cambio de configuración de compose (`Pagos__IntervaloWorkerSegundos: "1"`). Sin dependencias de runtime nuevas.

### 10.1 Verificación (§8)

| Comando | Salida real | Fecha |
|---------|-------------|-------|
| `dotnet build SRC\BACKEND\WashPoints.sln` | *pendiente* | — |
| `dotnet test SRC\BACKEND\WashPoints.sln` | *pendiente* (la integración requiere Docker) | — |
| `flutter analyze` | *pendiente* | — |
| `flutter test` | *pendiente* | — |

### 10.2 Evidencia por tarea

| Tarea | Evidencia |
|-------|-----------|
| T-258 | `SlotCalculado.PuestosOcupados`, `Program.cs:655` |
| T-259 | `IntervaloOcupado.PuestoNombre`, `DisponibilidadConsulta`, `DisponibilidadHub`, `PublicadorOutbox` |
| T-260 | `pantalla_reserva.dart` (`_recargarGrilla`, `esperaRecargaSlotsProvider`), `reserva_notifier.dart` |
| T-261 | `_chipPuesto` con «· Ocupado» |
| T-262 | `docker-compose.yml` (`Pagos__IntervaloWorkerSegundos: "1"`) |
| T-263 | `Program.cs` (registro condicional) + `OpcionesVinculacionMp.CredencialesDeCobroFaltantes` |
| T-264 | `CancelacionClienteServicio` (pre-chequeo) |
| T-265 | `ProcesarReembolsosServicio` (`TokenMpInvalidoException`, `catch (Exception)`) |
| T-266 | `mis_turnos_notifier.dart` (`intervaloPollingReembolsoProvider`, `_sincronizarPolling`) |
| T-267 | `Turno.TransicionarA` (`IdempotencyKey = null`) |
| T-268 | migración `20261208120000_LiberarIdempotenciaEstadosTerminales` |
| T-269 | `mapa_controlador.dart`, `marcador_usuario.dart`, `plataforma_geolocator.dart`, `servicio_ubicacion_geolocator.dart`, `pantalla_busqueda.dart` |
| T-270 | Esta spec y los índices actualizados |

### 10.3 Trazabilidad de casos de aceptación

| CA | Test previsto |
|----|---------------|
| CA-S23.1 | `SlotsTest`, `repositorio_reservas_test` |
| CA-S23.2 | `PublicadorSignalRTest`, `disponibilidad_notifier_test` |
| CA-S23.3 | `pantalla_reserva_test` |
| CA-S23.4 | `pantalla_reserva_test` |
| CA-S23.5 | `pantalla_reserva_test` |
| CA-S23.6 | `ProcesarReembolsosServicioTest` |
| CA-S23.7 | `CancelacionClienteServicioTest` |
| CA-S23.8 | `ProcesarReembolsosServicioTest` |
| CA-S23.9 | `mis_turnos_notifier_test` |
| CA-S23.10 | `MaquinaEstadosTurnoTest`, `ReservaServicioTest` |
| CA-S23.11 | `MigracionTest` |
| CA-S23.12 | `pantalla_busqueda_test`, `servicio_ubicacion_geolocator_test` |

### 10.4 Notas de ejecución

- **Sin comandos.** Al redactar esta spec no se ejecutó build, test, Docker, git ni Context7. Las salidas de §10.1 las completa el responsable.
- **Migración automática.** La API aplica `MigrateAsync` al arrancar (slice-20), así que la migración de backfill corre sola en el contenedor.
- **Compose horneado.** `Pagos__IntervaloWorkerSegundos` es configuración de compose: un `docker compose up -d api` sin `--build` no la actualiza si viene de `appsettings`; el compose la inyecta como variable, pero cualquier cambio de `appsettings*.json` exige rebuild (ver `AGENTS.md` §5.5).
- **Disco.** El build APK puede fallar en `MergeNativeLibsTask` con disco casi lleno; liberar `build\`, `.dart_tool\flutter_build` y `%LOCALAPPDATA%\Temp` antes de compilar.

---

## 11. Preguntas abiertas

1. **Outbox a 1 s.** ¿Se mantiene en el piloto o se sube a 2–5 s para bajar la carga del respaldo/expiración? La spec deja la decisión vigente (1 s) y el riesgo documentado; el cambio es sólo de configuración.
2. **Reembolso manual.** Hoy no hay reembolso manual desde el panel; ¿se quiere en un slice posterior?
3. **Tema oscuro.** El rediseño visual de la rama no tiene spec de producto propia; si se quiere formalizar (accesibilidad, contraste, tokens de color), conviene un slice de presentación aparte.
