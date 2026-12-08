# Slice 22 - Demanda espontánea con seña, verificación activa de pago y comprobante dictable

| Campo | Valor |
|-------|-------|
| **Slice** | 22 |
| **CU** | CU-03 (reservar turno y pagar seña), CU-04 (recibir comprobante digital), CU-07 (registrar demanda espontánea), CU-08 (validar arribo por comprobante) |
| **US** | US-A01 (demanda espontánea), US-C01 (reservar con seña), US-C02 (confirmar al aprobarse el pago), US-C08 (QR y código de respaldo) |
| **Reglas** | RB-1 (seña obligatoria) y RB-3 (validación en destino) son el centro del slice: toda demanda espontánea exige seña y todo turno nace con comprobante. RB-2 (sincronización) se respeta porque el alta sigue publicando ocupación y agenda por la misma outbox. **La seña en efectivo es una lectura explícita del alcance de RB-1 y queda como pregunta abierta (§11).** |
| **Perfil** | `backend`, `payments`, `frontend`, `qa` |
| **Depende de** | slices 00–21. Reutiliza la máquina de estados (`Turno.TransicionarA`), la outbox del slice-03, `IPasarelaPagos`/`IObtenedorTokensMp` del slice-20, el comprobante del slice-02 y el diálogo de demanda espontánea del slice-03/10 |
| **Estado** | **Implementado — verificación pendiente.** El código está en `SRC/` y los tests existen; falta registrar la salida real de `dotnet build/test` y `flutter analyze/test` en §10.1 (no se ejecutaron comandos al redactar esta spec) |

---

## 1. Problema

La demanda espontánea (CU-07) nació sin seña: el panel registraba al cliente que llegaba sin turno y el turno quedaba confirmado sin cobro. Eso dejaba tres huecos frente a RB-1 y RB-3:

1. **La seña no era obligatoria en el mostrador.** `OVERVIEW.md` §4.3 exige seña para toda reserva; una demanda espontánea podía ocupar un puesto sin seña. Además, cuando el cliente pagaba por Mercado Pago no había forma de reflejarlo en el alta.
2. **El cobro por pasarela no tenía verificación activa.** El panel dependía del webhook y del sondeo pasivo. Si el cliente pagaba y volvía al comprobante, la confirmación podía tardar; no existía un endpoint para conciliar en caliente contra Mercado Pago sin confiar en el retorno del navegador.
3. **El comprobante no era dictable.** El código de respaldo Base32 era largo y difícil de leer por teléfono, así que en la práctica sólo servía el QR. El operador no tenía un detalle legible del cliente ni del medio de seña al validar.
4. **El alta espontánea no se reflejaba en vivo.** El diálogo del panel no escuchaba `agenda_actualizada`; un pago confirmado por webhook no actualizaba la pantalla hasta que el operador recargaba.
5. **No había suite E2E mantenible.** El flujo completo (login del administrador + validación del comprobante) no estaba automatizado de punta a punta.
6. **La app no estaba localizada.** Fechas, teclados y textos de widgets Material salían en inglés.

---

## 2. Alcance y no alcance

### Dentro del alcance

- **`MedioSena` en el alta espontánea** (`Efectivo` | `MercadoPago`), con `Efectivo` como valor por defecto para no romper llamadas históricas.
- **Efectivo:** el turno nace `confirmado` y el comprobante se emite en la misma transacción; el panel lo muestra en el acto.
- **Mercado Pago:** el turno nace `pendiente_pago` con TTL y preferencia de Checkout Pro; el webhook lo confirma y emite el comprobante. Mientras está vigente ocupa el puesto (RB-2).
- **`SenaNoConfiguradaException` → `422 sena_no_configurada`**: si se pide Mercado Pago y el tipo de lavado no tiene seña, se falla explícito; nunca se cae a efectivo en silencio.
- **`POST /api/turnos/{id}/verificar-pago`**: conciliación activa e idempotente contra la pasarela, con el token del lavadero y la misma regla que el webhook y el worker.
- **`UrlRetorno`** de Checkout Pro hacia `<Pagos:UrlWeb>/turnos/{id}/comprobante?origen=mp` y verificación en caliente al volver.
- **Actualización en vivo del diálogo** de demanda espontánea por `agenda_actualizada`, con `debeSondear` que cubre «confirmado sin QR», cancelación del alta pendiente y conservación del `initPoint` durante el sondeo.
- **Código de respaldo dictable** de 8 caracteres Base32 Crockford (`XXXX-XXXX`) que decodifica al **mismo** token que el QR.
- **Detalle legible en la validación**: cliente, seña (monto, medio y canal) y datos del turno al canjear el comprobante.
- **Suite E2E Playwright** (`E2E/`) para el panel y el cliente, en reemplazo de Maestro.
- **Localización en español** de toda la app (`flutter_localizations`, locale `es`).
- Ajustes de presentación incluidos en la rama (horarios clickeables, QR sobre fondo blanco, contraste de días). Se mencionan como parte del alcance, sin decisión propia.

### Fuera del alcance

- Navegación giro a giro, notificaciones push y reembolso manual desde el panel.
- Autohospedaje de Mercado Pago o de su SDK.
- Cambios al modelo de datos: **este slice no crea migraciones**. La única migración de la rama pertenece al slice-23.
- Nuevas reglas de negocio en `OVERVIEW.md`: la spec no las introduce; documenta la lectura vigente y la eleva como pregunta abierta.

---

## 3. Decisiones

### D-22.1 - `MedioSena` explícito en el alta espontánea

`SolicitudEspontanea` gana `MedioSena` con valor por defecto `Efectivo`; el endpoint lo parsea de `medioSena` con la regla `null`/`""`/`efectivo` → `Efectivo`, `mercadopago` → `MercadoPago`, cualquier otro → `400 medio_sena_invalido`. El valor por defecto preserva el contrato anterior (llamadas sin `medioSena` siguen funcionando) y hace explícito el cobro.

### D-22.2 - Efectivo: turno confirmado y comprobante en la misma transacción

`Turno.CrearEspontaneoConfirmado` crea el turno y llama a `TransicionarA(Confirmado)`, que fija `ConfirmadoEn`. El servicio emite el comprobante **dentro** de `EjecutarEnTransaccionAsync`. Si la emisión falla (`ComprobanteNoEmitidoException`), se rechaza el alta completa con `503 comprobante_no_emitido`: un turno cobrado sin token de presencia violaría RB-3.

### D-22.3 - Mercado Pago: turno pendiente con TTL y preferencia

`Turno.CrearEspontaneoConSenaPendiente` crea el turno en `pendiente_pago` con `ExpiraEn = now + Pagos:TtlReservaMinutos`. El token del lavadero se pide **antes** de crear el turno, para no dejar un pendiente sin preferencia. La preferencia usa `UrlRetorno` (D-22.6) y el webhook confirma y emite el comprobante. Mientras el pendiente está vigente, ocupa el puesto (RB-2).

### D-22.4 - Seña no configurada falla explícito, sin fallback

Si `MedioSena == MercadoPago` y `tipo.PrecioSena <= 0`, el servicio lanza `SenaNoConfiguradaException` → `422 sena_no_configurada`. Mercado Pago no acepta preferencias de importe cero; caer a efectivo escondería la configuración faltante y debilitaría RB-1.

### D-22.5 - Verificación activa: `POST /api/turnos/{id}/verificar-pago`

El cliente (o el panel) pide conciliar contra la pasarela. El endpoint **nunca** confirma por el retorno del navegador: consulta a Mercado Pago con el token del lavadero y aplica `RespaldoYExpiracionServicio.ConciliarTurnoAsync`, la misma regla que el webhook y el worker. Es idempotente: con el turno ya resuelto no toca la pasarela. Sólo actúa si el turno está `pendiente_pago` o `expirado`; si no, devuelve el estado actual sin llamar a MP. La respuesta re-lee el turno sin tracking porque la transición pudo descartarse por concurrencia.

### D-22.6 - `UrlRetorno` y conciliación al volver del checkout

`Pagos:UrlWeb` (opcional) arma la vuelta a `<UrlWeb>/turnos/{id}/comprobante?origen=mp`. Sin web configurada, `PreferenciaPago.UrlRetorno` queda `null` y la pasarela usa su URL por defecto (mismo criterio que la reserva). Al volver, la pantalla del comprobante dispara la verificación activa (D-22.5); si el pago ya se aplicó, la conciliación responde `YaRegistrado` sin duplicar el pago.

### D-22.7 - Diálogo espontáneo en vivo, sin depender del sondeo

`DialogoEspontanea` escucha `agenda_actualizada` del canal y refresca el turno cuando el evento corresponde al lavadero. `debeSondear` no se limita a «todavía espera el pago»: también sondea un turno `confirmado` sin `qr`, porque el comprobante puede llegar en una respuesta posterior. El sondeo conserva el `initPoint` (D-22.7a) para que el botón de pago no desaparezca mientras se espera. Un turno pendiente se puede cancelar desde el diálogo; uno confirmado ya tiene seña cobrada y no se cancela desde ahí.

### D-22.8 - Token de comprobante de 40 bits y código dictable

`GeneradorComprobante.BytesEntropia = 5` (40 bits) y el código se representa como 8 caracteres Base32 Crockford en formato `XXXX-XXXX`, de modo que **decodifica al mismo token** que el QR (CA-S2.3). El QR sigue siendo la credencial principal; el código es el respaldo para dictar por teléfono.

**Trade-off explícito:** bajar de 256 a 40 bits reduce la resistencia a enumeración en ~2^216. Se acepta porque (1) el canje exige sesión de administrador y ownership del lavadero; (2) el comprobante es de un solo uso y expira; (3) el QR, que no se dicta, conserva la entropía operativa; (4) el código no se publica fuera del comprobante del cliente. La mitigación no es la entropía, sino el control de acceso y el ciclo de vida del token.

### D-22.9 - Detalle legible en la validación

El canje devuelve `DetalleTurnoValidado`: nombre del cliente y `SenaValidada { Monto, Medio (Efectivo | MercadoPago | SinSena), Canal (Cliente | Mostrador) }`. El panel muestra el detalle al operador; el backend sigue siendo la fuente de verdad de la seña (RB-1) y del canje (RB-3).

### D-22.10 - E2E con Playwright

`E2E/` reemplaza a Maestro. Playwright corre contra el compose arriba (`http://localhost:8081`), con dos proyectos: `desktop-admin` (login + validación de comprobante) y `mobile-cliente` (flujo del cliente en viewport mobile). Las credenciales viven en `E2E/.env` (gitignored). El E2E complementa, no reemplaza, la suite unitaria y de integración.

### D-22.11 - Localización en español

`flutter_localizations` con `supportedLocales: [Locale('es')]` y `localizationsDelegates` de Material/Cupertino/Widgets. Los textos propios ya estaban en español; la localización cubre fechas, teclados y etiquetas de widgets Material.

### D-22.12 - Presentación: horarios clickeables, QR blanco y contraste

Los días de la semana de la pantalla de horarios son clickeables, el QR se dibuja sobre fondo blanco (legibilidad del escaneo) y se corrigió el contraste de los nombres de días. Son ajustes de presentación incluidos en la rama; no cambian contratos ni reglas.

---

## 4. Contratos

### 4.1 `POST /api/lavaderos/{id}/turnos-espontaneos`

Autorización: `Politicas.Administrador` o `PropietarioDelLavadero`.

Cuerpo (`SolicitudEspontaneaHttp`): `puestoId`, `tipoLavadoId`, `inicio` (hora local) y `medioSena` opcional (`""`/`efectivo`/`mercadopago`).

Respuesta `201`:

```json
{
  "id": "guid",
  "estado": "confirmado | pendiente_pago",
  "puestoId": "guid",
  "desde": "2026-12-08T10:00:00",
  "hasta": "2026-12-08T10:30:00",
  "precioSena": 1500.00,
  "mpPreferenceId": "string | null",
  "initPoint": "https://... | null",
  "qr": "string | null",
  "codigo": "XXXX-XXXX | null",
  "comprobanteExpiraEn": "2026-12-08T10:05:00 | null"
}
```

- Efectivo: `estado = confirmado`, `qr`/`codigo`/`comprobanteExpiraEn` presentes.
- Mercado Pago: `estado = pendiente_pago`, `initPoint` presente, comprobante todavía `null` (lo emite el webhook).

Errores: `400 medio_sena_invalido` / `400` de datos inválidos; `409 slot_ya_ocupado`; `422 sena_no_configurada`; `422 mercadopago_no_vinculado`; `503 pasarela_no_disponible`; `503 comprobante_no_emitido`.

### 4.2 `POST /api/turnos/{id}/verificar-pago`

Autorización: JWT del portador del turno (`EsTurnoDelPortador`). Cuerpo vacío.

- `200` con el turno (`TurnoAJson`) más `conciliacion` ∈ `SinPago | Aplicado | YaRegistrado | SinPreferencia | null`.
- `404 turno_no_encontrado` si el turno no existe o no es del portador.
- `422 mercadopago_no_vinculado` si el lavadero no tiene vínculo vigente.
- `503 pasarela_no_disponible` si Mercado Pago no responde.

`conciliacion = null` significa que el turno ya estaba resuelto y no se consultó la pasarela.

### 4.3 Comprobante y detalle de validación

`GET /api/turnos/{id}/comprobante` mantiene el contrato del slice-02 (payload QR + código de respaldo). El canje (`POST` de validación) agrega `DetalleTurnoValidado`:

```json
{
  "turnoId": "guid",
  "clienteNombre": "string",
  "desde": "2026-12-08T10:00:00",
  "hasta": "2026-12-08T10:30:00",
  "sena": { "monto": 1500.00, "medio": "efectivo | mercadopago | sin_sena", "canal": "cliente | mostrador" }
}
```

### 4.4 Tiempo real del diálogo

`agenda_actualizada` (`{ turnoId, lavaderoId, puestoId, origen, estado, inicioUtc, finUtc }`) sigue siendo el evento del slice-03/12. Este slice **no** cambia su forma: sólo lo consume el diálogo de demanda espontánea. El enriquecimiento del payload de ocupación (`puestoNombre`) es del slice-23.

### 4.5 Configuración

| Clave | Uso | Obligatoria |
|-------|-----|-------------|
| `Pagos:UrlWeb` (`PAGOS_URL_WEB`) | Vuelta del checkout al comprobante (`/turnos/{id}/comprobante?origen=mp`) | No; sin ella MP usa su URL por defecto |
| `Comprobantes:ClaveCifrado` | Emisión del comprobante | Sí para emitir; sin ella el alta efectivo falla `503` |
| `MercadoPago:ClientId/ClientSecret/ClaveTokens` | Token del lavadero para la preferencia y la verificación | Sí para cobrar por Mercado Pago |
| `Pagos:TtlReservaMinutos` | Vencimiento del `pendiente_pago` del alta espontánea | Default 5 |

No hay migraciones en este slice.

---

## 5. Casos de aceptación

| CA | Enunciado |
|----|-----------|
| CA-S22.1 | Una demanda espontánea en efectivo nace `confirmado` y trae QR y código en la respuesta del alta. |
| CA-S22.2 | Una demanda espontánea por Mercado Pago nace `pendiente_pago` con `initPoint` y sin comprobante; el webhook la confirma y emite el comprobante. |
| CA-S22.3 | Pedir Mercado Pago sin seña configurada responde `422 sena_no_configurada` y no crea turno. |
| CA-S22.4 | `medioSena` ausente o `""` se interpreta como efectivo; un valor desconocido responde `400 medio_sena_invalido`. |
| CA-S22.5 | `POST /verificar-pago` concilia un pendiente aprobado y lo confirma, sin duplicar el pago si ya estaba registrado. |
| CA-S22.6 | `POST /verificar-pago` sobre un turno ya resuelto devuelve el estado actual sin llamar a la pasarela. |
| CA-S22.7 | Sin vínculo de Mercado Pago, la verificación responde `422`; si la pasarela no responde, `503`. |
| CA-S22.8 | El diálogo de espontánea se actualiza con `agenda_actualizada` y sigue sondeando un confirmado sin QR, conservando el `initPoint`. |
| CA-S22.9 | El código de respaldo `XXXX-XXXX` y el QR decodifican al mismo token canónico. |
| CA-S22.10 | La validación del comprobante devuelve cliente y seña legibles (monto, medio y canal). |
| CA-S22.11 | La suite Playwright corre los flujos `desktop-admin` y `mobile-cliente` contra el compose. |
| CA-S22.12 | La app arranca con locale `es` y las fechas/widgets Material se muestran en español. |

---

## 6. Tareas

| Tarea | Descripción | Archivos principales |
|-------|-------------|----------------------|
| T-246 | `MedioSena` y `SenaNoConfiguradaException`; parseo y validación del endpoint | `Application/Espontanea/{MedioSena,SenaNoConfiguradaException,SolicitudEspontanea}.cs`, `Api/Program.cs` |
| T-247 | Fábricas de dominio `CrearEspontaneoConfirmado` / `CrearEspontaneoConSenaPendiente` | `Domain/Turnos/Turno.cs` |
| T-248 | Servicio de alta con dos caminos, comprobante en efectivo y preferencia en MP | `Application/Espontanea/RegistrarDemandaEspontaneaServicio.cs` |
| T-249 | `POST /api/turnos/{id}/verificar-pago` y `ResultadoConciliacion` | `Api/Program.cs`, `Api/RespaldoYExpiracionServicio.cs` |
| T-250 | `Pagos:UrlWeb` y `UrlRetorno` de la preferencia | `Application/Pagos/OpcionesPago.cs`, `Domain/Puertos/PreferenciaPago.cs`, `.env.example` |
| T-251 | Diálogo en vivo: `agenda_actualizada`, `debeSondear`, cancelación del pendiente, `initPoint` conservado | `features/panel/presentation/agenda/{dialogo_espontanea,espontanea_notifier}.dart` |
| T-252 | Token de 40 bits y código Base32 `XXXX-XXXX` | `Infrastructure/Comprobantes/GeneradorComprobante.cs` |
| T-253 | `DetalleTurnoValidado` en el canje | `Domain/Comprobantes/DetalleTurnoValidado.cs` |
| T-254 | Suite E2E Playwright | `E2E/{package.json,playwright.config.ts,tsconfig.json,.env.example,tests/}` |
| T-255 | Localización `es` | `lib/app/*`, `pubspec.yaml` |
| T-256 | Ajustes de presentación (horarios, QR, contraste) | `features/panel/presentation/*`, `features/comprobante/*` |
| T-257 | Cierre documental de este slice | esta spec, `SPECS/README.md`, `AGENTS.md`, `DOCS/*` |

---

## 7. Riesgos

1. **RB-1 vs. seña en efectivo.** `MedioSena.Efectivo` deja el turno confirmado con seña cobrada en el local, sin pasarela, mientras `OVERVIEW.md` §4.3 dice «vía pasarela de pagos». Se documenta como decisión (D-22.2) y como pregunta abierta (§11). Mitigación: la seña efectiva queda registrada con monto y canal, y el comprobante se emite igual.
2. **Token de 40 bits.** Reduce la resistencia a enumeración. Mitigación: canje autenticado con ownership, un solo uso y expiración; el QR conserva la credencial principal (D-22.8).
3. **Dependencia de Mercado Pago para el alta espontánea.** Si la pasarela o el vínculo fallan, el alta por MP se rechaza (`422`/`503`); el efectivo sigue disponible como camino operativo.
4. **Sondeo del diálogo.** Un `debeSondear` mal acotado puede dejar timers pendientes en tests o sondear de más en producción. Se acota a `pendiente_pago` y a `confirmado` sin QR, y los tests usan intervalo cero.
5. **Conciliación concurrente.** Webhook, worker y verificación activa pueden competir por el mismo pago. La idempotencia la garantiza `mp_payment_id` único y `YaRegistrado`.
6. **E2E con credenciales reales.** Playwright necesita el compose arriba y credenciales en `E2E/.env`; no es parte de la suite unitaria y no debe bloquear un build sin entorno.

---

## 8. Verificación

Comandos previstos (a ejecutar por el responsable, desde la raíz del repo y desde el frontend):

```powershell
dotnet build SRC\BACKEND\WashPoints.sln
dotnet test SRC\BACKEND\WashPoints.sln
cd SRC\FRONTEND\wash_points_app
flutter analyze
flutter test
cd ..\..\..\E2E
npx playwright test --project=desktop-admin
npx playwright test --project=mobile-cliente
```

Criterio de cierre: build sin errores, suite .NET en verde, `flutter analyze` limpio, `flutter test` en verde y los dos proyectos E2E ejecutables con el compose arriba. **No se ejecutaron comandos al redactar esta spec**; §10.1 queda pendiente de las salidas reales.

---

## 9. Trazabilidad

| CA | Decisión | Tareas | Evidencia prevista |
|----|----------|--------|--------------------|
| CA-S22.1 | D-22.1, D-22.2 | T-246, T-247, T-248 | `DemandaEspontaneaTest` (alta efectivo con QR) + `RegistrarDemandaEspontaneaServicioTest` |
| CA-S22.2 | D-22.1, D-22.3 | T-246, T-247, T-248 | `DemandaEspontaneaTest` (alta MP pendiente con `initPoint`) |
| CA-S22.3 | D-22.4 | T-246, T-248 | `RegistrarDemandaEspontaneaServicioTest` (seña no configurada) |
| CA-S22.4 | D-22.1 | T-246 | `DemandaEspontaneaTest` (medio por defecto y valor inválido) |
| CA-S22.5 | D-22.5 | T-249 | `VerificarPagoTest` / `RespaldoYExpiracionServicioTest` |
| CA-S22.6 | D-22.5 | T-249 | `VerificarPagoTest` (turno ya resuelto, `conciliacion: null`) |
| CA-S22.7 | D-22.5 | T-249 | `VerificarPagoTest` (422 sin vínculo, 503 pasarela) |
| CA-S22.8 | D-22.7 | T-251 | `dialogo_espontanea_test`, `espontanea_notifier_test` |
| CA-S22.9 | D-22.8 | T-252 | `GeneradorComprobanteTest` + `codificador_comprobante_test` |
| CA-S22.10 | D-22.9 | T-253 | `CanjeComprobanteTest` / `lector_comprobante_test` |
| CA-S22.11 | D-22.10 | T-254 | `E2E/playwright.config.ts` y los dos proyectos |
| CA-S22.12 | D-22.11 | T-255 | `flutter test` (localización) y arranque con locale `es` |

RB-1 se protege en D-22.2/D-22.3/D-22.4/D-22.5: toda alta exige seña y sólo se confirma con pago aprobado (pasarela) o cobro registrado (efectivo). RB-3 se protege en D-22.2/D-22.8/D-22.9: todo turno nace con comprobante, el código dictable es el mismo token y el canje devuelve detalle legible. RB-2 no se altera: el alta sigue publicando ocupación y agenda por la outbox existente.

---

## 10. Estado de implementación

Implementado sobre la rama `mejoras` (commits `a35dbb4`, `5b76719`, `d6f0fc0`, `c677eb0`, `d784807`, `c75ebf0`, `cbfe676`, entre otros). Sin migraciones. Sin dependencias de runtime nuevas salvo `flutter_localizations` (SDK) y Playwright (sólo `E2E/`, no producto).

### 10.1 Verificación (§8)

| Comando | Salida real | Fecha |
|---------|-------------|-------|
| `dotnet build SRC\BACKEND\WashPoints.sln` | *pendiente* | — |
| `dotnet test SRC\BACKEND\WashPoints.sln` | *pendiente* | — |
| `flutter analyze` | *pendiente* | — |
| `flutter test` | *pendiente* | — |
| `npx playwright test --project=desktop-admin` | *pendiente* (requiere compose + `E2E/.env`) | — |
| `npx playwright test --project=mobile-cliente` | *pendiente* (requiere compose + `E2E/.env`) | — |

### 10.2 Evidencia por tarea

| Tarea | Evidencia |
|-------|-----------|
| T-246 | `Application/Espontanea/*`; contrato HTTP en `Program.cs` |
| T-247 | `Turno.CrearEspontaneoConfirmado` / `CrearEspontaneoConSenaPendiente` |
| T-248 | `RegistrarDemandaEspontaneaServicio` + `RegistrarDemandaEspontaneaServicioTest` |
| T-249 | `Program.cs` (verificar-pago) + `RespaldoYExpiracionServicio.ConciliarTurnoAsync` |
| T-250 | `OpcionesPago.UrlWeb`, `PreferenciaPago.UrlRetorno`, `.env.example` |
| T-251 | `dialogo_espontanea.dart`, `espontanea_notifier.dart` y sus tests |
| T-252 | `GeneradorComprobante` (`BytesEntropia = 5`) |
| T-253 | `DetalleTurnoValidado` |
| T-254 | `E2E/` (Playwright) |
| T-255 | `flutter_localizations` + locale `es` |
| T-256 | Pantallas de horarios, comprobante y contraste |
| T-257 | Esta spec y los índices actualizados |

### 10.3 Trazabilidad de casos de aceptación

| CA | Test previsto |
|----|---------------|
| CA-S22.1 | `DemandaEspontaneaTest` (efectivo) |
| CA-S22.2 | `DemandaEspontaneaTest` (MP pendiente) |
| CA-S22.3 | `RegistrarDemandaEspontaneaServicioTest` (seña no configurada) |
| CA-S22.4 | `DemandaEspontaneaTest` (medio por defecto / inválido) |
| CA-S22.5 | `VerificarPagoTest` |
| CA-S22.6 | `VerificarPagoTest` (idempotencia) |
| CA-S22.7 | `VerificarPagoTest` (422 / 503) |
| CA-S22.8 | `dialogo_espontanea_test`, `espontanea_notifier_test` |
| CA-S22.9 | `GeneradorComprobanteTest`, `codificador_comprobante_test` |
| CA-S22.10 | `CanjeComprobanteTest`, `lector_comprobante_test` |
| CA-S22.11 | `E2E/` |
| CA-S22.12 | `flutter test` (localización) |

### 10.4 Notas de ejecución

- **Sin comandos.** Al redactar esta spec no se ejecutó build, test, Docker, git ni Context7. Las salidas de §10.1 las completa el responsable.
- **Compose horneado.** `Pagos:UrlWeb` y `Pagos__IntervaloWorkerSegundos` viven en `appsettings*.json`/compose; un `docker compose up -d api` sin `--build` corre configuración vieja (ver `AGENTS.md` §5.5).
- **E2E.** Playwright reemplaza a Maestro; requiere el compose arriba en `http://localhost:8081` y `E2E/.env` con credenciales reales.

---

## 11. Preguntas abiertas

1. **Seña en efectivo frente a RB-1.** `OVERVIEW.md` §4.3 exige seña «vía pasarela de pagos». La demanda espontánea en efectivo cobra la seña en el local y confirma el turno sin pasarela. ¿Se acepta como lectura del alcance (una demanda espontánea no es una reserva) o el responsable del producto quiere restringir el alta a Mercado Pago? Hasta que se responda, la decisión vigente es D-22.2 y queda registrada acá, no en `OVERVIEW.md` (que no se modificó).
2. **Entropía del código dictable.** ¿40 bits alcanzan para el piloto, o se quiere un código de 10–12 caracteres (50–60 bits) a costa de la dictabilidad?
3. **Alcance de la verificación activa.** ¿El cliente debe poder forzar la conciliación desde «Mis turnos» o alcanza con el comprobante y el sondeo? Hoy el endpoint existe; la exposición en UI se limita al comprobante.
