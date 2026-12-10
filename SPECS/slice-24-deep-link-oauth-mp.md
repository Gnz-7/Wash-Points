# Slice 24 - Deep links de retorno de Mercado Pago (OAuth y checkout)

## 1. Problema

Wash Points es una app móvil Android (`wash_points_app`) que comparte backend
web. Hoy tiene dos puntos donde Mercado Pago devuelve al usuario a una URL y el
retorno termina en una pestaña muerta de Chrome:

1. **Vinculación OAuth por lavadero** (slice-20, D-20.3). Mercado Pago llama a
   `GET /api/mercadopago/oauth/callback`, la API intercambia el `code`, cifra y
   persiste los tokens y redirige a `{origen}/admin?mp=ok|error`. Ese `origen`
   sale de `MercadoPago:RedirectUri` (`https://wash-points.onrender.com`), donde
   **sólo corre la API**: no hay build web de Flutter, así que `/admin` responde
   **404**.
2. **Checkout de la seña de una reserva**. El cliente paga en Checkout Pro y
   Mercado Pago lo devuelve a `Pagos:UrlWeb/turnos/{id}/comprobante?origen=mp`
   (slice-22). Servido desde Render, `/turnos/...` también responde **404**: el
   cliente pagó y termina en una pestaña sin comprobante ni confirmación.

El retorno de ambos flujos tiene que volver a la app, refrescar lo que
corresponda y no mostrar ningún 404, sin tocar el intercambio de tokens, el
cifrado, las credenciales ni la confianza en el pago.

## 2. Alcance y no alcance

### Dentro del alcance

**OAuth (administrador):**

- Configuración opcional `MercadoPago:UrlRetornoApp` (deep link de vuelta).
- Página HTML puente servida por el callback cuando esa configuración existe.
- `intent-filter` Android para `washpoints://mercadopago/callback`.
- Puerto `FuenteDeepLink` + listener que navega al panel, refresca el perfil y
  avisa el resultado.

**Checkout (cliente):**

- Configuración opcional `Pagos:UrlRetornoPuente` (URL HTTPS pública del puente)
  y `Pagos:UrlRetornoApp` (deep link `washpoints://pagos/retorno`).
- Endpoint anónimo `GET /api/pagos/retorno` que publica una página puente con el
  estado del pago y abre el deep link de la app.
- `intent-filter` Android para `washpoints://pagos/retorno`.
- Destino híbrido en la app: pago aprobado con turno → comprobante; pendiente,
  fallido o sin turno → «Mis turnos» con refresco y aviso.
- Controlador único `RetornoAppController` que atiende los dos hosts del esquema.

Sólo Android.

### Fuera del alcance

- iOS (`CFBundleURLTypes`) y App Links HTTPS con `assetlinks.json`.
- Cambiar `MercadoPago:RedirectUri`, el intercambio de tokens o el cifrado.
- Confirmar un turno por el retorno del navegador: el pago se resuelve siempre
  contra el webhook o `verificar-pago` (RB-1).
- Cambiar el retorno del checkout **web** (compose): `Pagos:UrlWeb` se conserva
  como fallback cuando el puente móvil no está configurado.
- Retorno móvil de la **demanda espontánea** con seña por Mercado Pago
  (pregunta abierta en §11).
- Servir el build web de Flutter desde Render.

## 3. Decisiones

### D-24.1 - `MercadoPago:UrlRetornoApp` opcional y config-gated

Nueva propiedad `UrlRetornoApp` en `OpcionesVinculacionMp`, cargada de
`MercadoPago:UrlRetornoApp`. Si está vacía, el callback **conserva** el `302` a
`/admin?mp=ok|error` (comportamiento de slice-20). No entra en
`CredencialesFaltantes()` ni en `CredencialesDeCobroFaltantes()`: no bloquea el
arranque ni los workers. `RedirectUri` no cambia y sigue siendo el callback
HTTPS registrado en Mercado Pago.

### D-24.2 - Página HTML puente, no `302` al esquema propio

Con `UrlRetornoApp` configurado, el callback responde `200 text/html` con:

- título y mensaje según `ok`/`error`;
- un enlace (`<a href="washpoints://…?mp=ok|error">Volver a Wash Points</a>`,
  gesto de usuario: es lo que Chrome acepta para lanzar un esquema externo);
- un intento automático con `setTimeout` que, si el navegador lo bloquea, deja
  la página usable con el botón.

Se descartó el `302` directo al esquema porque Chrome puede bloquearlo sin
gesto y, sin app instalada, no queda ninguna instrucción para el usuario.

### D-24.3 - Esquema `washpoints://mercadopago/callback`

`intent-filter` en `MainActivity` con `scheme=washpoints`, `host=mercadopago`,
`pathPrefix=/callback`, categorías `DEFAULT` y `BROWSABLE`. El host distingue
el esquema de otras apps. `launchMode=singleTop` ya estaba configurado y hace
que el link llegue por `onNewIntent` sin recrear la Activity. Se agrega
además `flutter_deeplinking_enabled=false`: desde Flutter 3.24 el motor
procesa los deep links por su cuenta y, sin ese `meta-data`, empujaría el link
como ruta del `Navigator` (pantalla inválida) y el evento no llegaría a
`app_links`.

### D-24.4 - Validación estricta del enlace

`interpretarRetornoMp(Uri)` sólo acepta ese esquema, ese host, la ruta
`/callback` (con o sin barra final) y `mp=ok|error`. Cualquier otra cosa
devuelve `null` y no navega. El servidor nunca pone tokens en la URL
(CA-S20.12); la página sólo transporta el estado.

### D-24.5 - Reacción: panel → refresco → aviso

Con sesión de administrador: `router.go('/admin/agenda')`, luego
`perfilProvider.notifier.refrescar()` en un microtask (el mismo método que
usaba `?mp=ok`) y un `SnackBar` con el resultado. Sin sesión o con sesión de
cliente el enlace se ignora en silencio: un cliente no tiene panel.

### D-24.6 - `app_links` aislado detrás de un puerto

Dependencia aprobada: `app_links: 7.0.0` (API verificada con Context7:
singleton `AppLinks` + `uriLinkStream`, que emite también el link de cold
start). La versión queda **fijada** porque desde 7.1.1 el paquete exige Dart
≥ 3.12 y este proyecto compila con Dart 3.11.5 (Flutter 3.41.9): `^7.2.0` no
resuelve. Al subir el SDK se puede relajar. Sólo
`core/deep_link/fuente_deep_link.dart` importa el paquete; el
resto usa `FuenteDeepLink`. Los tests inyectan `FuenteDeepLinkFalsa`; sin el
plugin nativo el adaptador degrada a un stream vacío.

### D-24.7 - Sólo Android

El destino es el APK Android que opera el lavadero. iOS queda como pregunta
abierta.

### D-24.8 - El camino legacy no se retira

`PanelAdmin.retornoMp` y la ruta `/admin?mp=ok` siguen existiendo: cubren links
ya emitidos y el despliegue web del compose. El cambio de comportamiento en
producción es sólo una variable de entorno.

### D-24.9 - Claves gemelas y activación conjunta

Se agregan dos propiedades a `OpcionesPago`:

- `UrlRetornoPuente`: URL **HTTPS pública** del puente, p. ej.
  `https://wash-points.onrender.com/api/pagos/retorno`. Mercado Pago la usa como
  `back_urls` (exige URL pública; no acepta el esquema propio).
- `UrlRetornoApp`: deep link `washpoints://pagos/retorno`. **Nunca** viaja a
  Mercado Pago; sólo lo usa la página del puente.

El flujo se activa **sólo si ambas están presentes y válidas** (puente HTTPS +
deep link `washpoints://`). Si falta una o el puente no es HTTPS, la reserva
conserva el retorno web de `Pagos:UrlWeb` y no se rompe ninguna reserva
(retrocompatible). Ninguna de las dos bloquea el arranque; una configuración
incompleta emite un warning en `Program.cs`.

### D-24.10 - La reserva arma la URL del puente

`ReservaServicio.ConstruirUrlRetorno` gana precedencia: si el puente móvil es
válido, la `PreferenciaPago.UrlRetorno` es `{UrlRetornoPuente}?turnoId={turnoId}`;
si no, cae a `{UrlWeb}/turnos/{id}/comprobante?origen=mp` (slice-22); sin
ninguna, `null` (el adaptador usa su URL por defecto). `PasarelaPagosMercadoPago`
**no cambia**: recibe la URL ya armada y la pasa intacta a los tres `back_urls`.
`washpoints://` nunca llega al adaptador.

### D-24.11 - Puente anónimo `GET /api/pagos/retorno`

Endpoint anónimo que devuelve `200 text/html; charset=utf-8` con
`Cache-Control: no-store`. Lee `status`, `external_reference` y `turnoId` de la
query; el turno sale de `turnoId` y, si falta, de `external_reference` (GUID).
Mapea el `status` de Mercado Pago al vocabulario del deep link:
`approved`→`approved`, `pending|in_process|authorized`→`pending`, resto
(incluido nulo)→`failure`. **No lee ni escribe la base ni llama a Mercado Pago**
y no publica `payment_id`, tokens ni datos del pago. La confirmación sigue
siendo del webhook y de `verificar-pago` (RB-1). Un `turnoId` malformado se
ignora sin romper la página.

### D-24.12 - Esquema `washpoints://pagos/retorno`

`intent-filter` propio en `MainActivity` (`scheme=washpoints`, `host=pagos`,
`pathPrefix=/retorno`, categorías `DEFAULT`/`BROWSABLE`). Va en un bloque
separado del de `mercadopago` porque un `intent-filter` con dos `<data>` combina
sus atributos y rompería ambos hosts. El deep link es
`washpoints://pagos/retorno?estado=approved|pending|failure&turnoId=<guid>`.

### D-24.13 - Validación estricta del enlace de pago

`interpretarRetornoPago(Uri)` sólo acepta esquema `washpoints`, host `pagos`,
ruta `/retorno` (con o sin barra final) y `estado` en
`approved|pending|failure`. Cualquier otra cosa devuelve `null`. El `turnoId` es
opcional y debe ser un GUID `8-4-4-4-12`; si está malformado se descarta **sin**
invalidar el link (el estado sigue siendo útil). El estado es sólo una pista de
navegación: el turno lo confirma el servidor (RB-1).

### D-24.14 - Un único controlador y destino híbrido

`RetornoMpController` se renombra a `RetornoAppController`: una sola
suscripción a `fuenteDeepLinkProvider` y un solo
`GlobalKey<ScaffoldMessengerState>`, que despacha por host:

- `mercadopago` → OAuth del administrador (panel + refresh + aviso, D-24.5).
- `pagos` → checkout del cliente:
  - `approved` **con** `turnoId` → `/turnos/{turnoId}/comprobante?origen=mp`
    (la pantalla ejecuta `verificarPagoAlIngresar` contra el backend y muestra
    el QR);
  - `pending`, `failure` o `approved` sin `turnoId` → `/mis-turnos` +
    `ref.invalidate(misTurnosProvider)` + aviso.

Un link que no corresponde al rol de la sesión se ignora en silencio (un
administrador no navega al checkout; un cliente no navega al panel).

### D-24.15 - Fallback web intacto

El retorno web de `Pagos:UrlWeb` y los caminos `/pagos` y
`/turnos/:id/comprobante?origen=mp` siguen disponibles. Sin las claves nuevas el
comportamiento es idéntico al de slice-22; la única diferencia en producción es
la configuración de entorno.

## 4. Contratos

### 4.1 `GET /api/mercadopago/oauth/callback`

| Configuración | Respuesta |
|---------------|-----------|
| `MercadoPago:UrlRetornoApp` vacía | `302` a `{origen de RedirectUri}/admin?mp=ok\|error` (igual que slice-20) |
| `MercadoPago:UrlRetornoApp` con valor | `200 text/html; charset=utf-8` con la página puente |
| Sin `code`/`state`, state inválido/vencido o intercambio fallido | Mismo formato, con `mp=error`; no vincula |

La URL del enlace es `{UrlRetornoApp.TrimEnd('/')}?mp=ok|error`.

### 4.2 Deep link

`washpoints://mercadopago/callback?mp=ok|error`.

### 4.3 Configuración

| Clave | Sección | Obligatoria | Efecto |
|-------|---------|-------------|--------|
| `MercadoPago:UrlRetornoApp` | `MercadoPago` | No | Activa la página puente |
| `MercadoPago:RedirectUri` | `MercadoPago` | Sí (para vincular) | **No cambia**: callback HTTPS |

Compose: `MercadoPago__UrlRetornoApp` (vacío por defecto). `.env.example`
documenta `MERCADOPAGO_URL_RETORNO_APP`.

### 4.4 Contrato del cliente

- `FuenteDeepLink.enlaces: Stream<Uri>`.
- `interpretarRetornoMp(Uri) → ResultadoVinculacionMp?` (`vinculado|fallido`).
- `interpretarRetornoPago(Uri) → RetornoPago?` con `estado`
  (`aprobado|pendiente|fallido`) y `turnoId` (GUID o `null`).
- `retornoAppControllerProvider`: se crea con `WashPointsApp`, cancela la
  suscripción al liberarse y expone el `GlobalKey<ScaffoldMessengerState>` que
  usa `MaterialApp.scaffoldMessengerKey`. Atiende los dos flujos de D-24.14.

### 4.5 `GET /api/pagos/retorno`

Endpoint anónimo (sin JWT). Respuesta `200 text/html; charset=utf-8` con
`Cache-Control: no-store`. No toca la base ni la pasarela.

| Query | Uso |
|-------|-----|
| `status` | Estado publicado por Mercado Pago; se mapea con D-24.11 |
| `external_reference` | GUID del turno (lo fija la preferencia en `idExterno`); fallback si falta `turnoId` |
| `turnoId` | GUID del turno que agrega `ReservaServicio`; tiene precedencia |

La página incluye el enlace
`{UrlRetornoApp.TrimEnd('/')}?estado=…[&turnoId=…]`. Sin `UrlRetornoApp` (o con
un valor que no empiece por `washpoints://`) la página informa el estado pero no
inventa enlace.

### 4.6 Deep link de pago

`washpoints://pagos/retorno?estado=approved|pending|failure&turnoId=<guid>`.

### 4.7 Configuración (checkout)

| Clave | Sección | Obligatoria | Efecto |
|-------|---------|-------------|--------|
| `Pagos:UrlRetornoPuente` | `Pagos` | No | URL HTTPS pública del puente; `back_urls` del checkout |
| `Pagos:UrlRetornoApp` | `Pagos` | No | Deep link `washpoints://pagos/retorno` que abre el puente |
| `Pagos:UrlWeb` | `Pagos` | No | Fallback web de slice-22 |

Compose: `Pagos__UrlRetornoPuente` y `Pagos__UrlRetornoApp` (vacíos por
defecto). `.env.example` documenta `PAGOS_URL_RETORNO_PUENTE` y
`PAGOS_URL_RETORNO_APP`.

## 5. Casos de aceptación

| ID | Caso |
|----|------|
| CA-S24.1 | Sin `UrlRetornoApp`, el callback sigue respondiendo `302` a `/admin?mp=ok` y el lavadero queda vinculado (regresión de slice-20). |
| CA-S24.2 | Con `UrlRetornoApp`, el callback responde `200 text/html` con `washpoints://mercadopago/callback?mp=ok` y el lavadero queda vinculado. |
| CA-S24.3 | Ante un state inválido/vencido, la página trae `mp=error` y no se vincula. |
| CA-S24.4 | La página y la URL no contienen `code`, `access_token` ni `refresh_token`. |
| CA-S24.5 | `AndroidManifest.xml` declara el `intent-filter` del esquema `washpoints`. |
| CA-S24.6 | El deep link `mp=ok` abre `/admin/agenda`, refresca el perfil y muestra «Cuenta de Mercado Pago vinculada.». |
| CA-S24.7 | Un link con otro host/ruta/estado, o recibido por un cliente, no navega ni refresca. |
| CA-S24.8 | `MercadoPago:RedirectUri` no cambia en ningún escenario. |
| CA-S24.9 | Con `UrlRetornoPuente` HTTPS + `UrlRetornoApp` válidos, la preferencia de reserva usa `{puente}?turnoId={id}` en los tres `back_urls`. |
| CA-S24.10 | Con una sola clave, o con un puente no HTTPS, o con un deep link ajeno, la preferencia conserva el retorno web de `Pagos:UrlWeb` y la reserva responde 201. |
| CA-S24.11 | `GET /api/pagos/retorno` responde `200 text/html` con `Cache-Control: no-store`, mapea `approved`/`pending`/`failure` y arma el deep link con `estado` y `turnoId`. |
| CA-S24.12 | El puente no lee ni escribe la base ni llama a Mercado Pago; aun con `status=approved` el turno sigue `pendiente_pago` y no se crea pago ni comprobante (RB-1). |
| CA-S24.13 | El puente no publica `payment_id`, `access_token`, `refresh_token` ni una URL ajena; un `turnoId` malformado no rompe la página. |
| CA-S24.14 | El deep link de pago aprobado con turno abre el comprobante; pendiente, fallido o sin turno abre «Mis turnos» con refresco; un link de otro rol se ignora. |

## 6. Tareas

| ID | Tarea | Ámbito |
|----|-------|--------|
| T-271 | `UrlRetornoApp` en `OpcionesVinculacionMp` + compose + `.env.example` | backend/devops |
| T-272 | Callback: estado `ok|error`, página puente y fallback `302` | backend |
| T-273 | Pruebas de integración del callback (HTML ok/error, regresión 302, sin tokens) | qa |
| T-274 | `intent-filter` en el manifest + `app_links` en `pubspec.yaml` | frontend |
| T-275 | `FuenteDeepLink` + `interpretarRetornoMp` + tests del validador | frontend/qa |
| T-276 | `RetornoAppController` (renombrado desde `RetornoMpController` en D-24.14), `scaffoldMessengerKey` y wiring en `WashPointsApp` | frontend |
| T-277 | Tests de widget: ok, error, link ajeno y cliente | qa |
| T-278 | Este documento, índice de `SPECS/` y bullets en `AGENTS.md` | architect |
| T-279 | `UrlRetornoPuente`/`UrlRetornoApp` en `OpcionesPago` + compose + `.env.example` | backend/devops |
| T-280 | `ReservaServicio.ConstruirUrlRetorno` con precedencia puente → web y validación | backend |
| T-281 | `GET /api/pagos/retorno` + `PaginaRetornoPago` + warning de config en `Program.cs` | backend |
| T-282 | `interpretarRetornoPago` + `RetornoAppController` + manifest `pagos` | frontend |
| T-283 | Tests de integración del puente (`RetornoPagoTest`, `EndpointReservaTest`) | qa |
| T-284 | Tests unitarios de precedencia (`ReservaServicioReglasTest`, `PasarelaPagosMercadoPagoTest`) | qa |
| T-285 | Tests del parser y del controlador de pago (`retorno_pago_test`, `app/retorno_pago_test`) | qa |
| T-286 | Actualización documental del slice (este documento, índice y `AGENTS.md`) | architect |

## 7. Riesgos

| Riesgo | Mitigación |
|--------|------------|
| Chrome bloquea el esquema sin gesto | Enlace explícito con gesto de usuario; el `setTimeout` es sólo un extra. |
| App no instalada | La página muestra el estado y explica que hay que abrir la app desde el teléfono. |
| Link de cold start antes de montar el router | `main()` restaura la sesión antes de `runApp`; el listener se crea con la app y `uriLinkStream` emite el link inicial. |
| `lavaderoActual` todavía vacío al refrescar | Se navega primero al panel y el refresco va en microtask. |
| Romper producción | Todo el cambio de comportamiento depende de una variable de entorno; `RedirectUri`, cifrado y tokens no se tocan; CA-S24.1 fija el `302` actual. |
| Esquema secuestrado por otra app | Android elige por `host`; si otra app declara el mismo esquema/host, el sistema muestra el selector. Riesgo aceptado del piloto. |
| Mercado Pago exige URL pública en `back_urls` | El puente exige HTTPS y la app sólo se abre desde él; `washpoints://` nunca viaja a MP (CA-S24.9). |
| Puente configurado a medias rompe el checkout | Activación conjunta (D-24.9): una clave faltante o un puente no HTTPS cae al retorno web; la reserva nunca falla por configuración (CA-S24.10). |
| La página del puente se cachea con estado viejo | `Cache-Control: no-store` y no toca la base: sólo informa el estado que envía MP. |
| Confiar en el retorno del navegador | El puente no confirma nada; el turno lo resuelve el webhook o `verificar-pago` (CA-S24.12, RB-1). |
| `auto_return` de MP tarda hasta 40 s | El puente sólo navega al volver; la confirmación y el comprobante se reconcilian con `verificar-pago` al abrir la pantalla. |

## 8. Verificación

Backend:

```bash
dotnet build SRC\BACKEND\WashPoints.sln
dotnet test TESTS\WashPoints.IntegrationTests\WashPoints.IntegrationTests.csproj --filter VinculacionMpTest
dotnet test TESTS\WashPoints.IntegrationTests\WashPoints.IntegrationTests.csproj --filter RetornoPagoTest
dotnet test TESTS\WashPoints.IntegrationTests\WashPoints.IntegrationTests.csproj --filter EndpointReservaTest
dotnet test SRC\BACKEND\WashPoints.sln
```

Frontend (desde `SRC\FRONTEND\wash_points_app`):

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
```

Dispositivo (app cerrada y abierta):

```bash
adb shell am force-stop com.washpoints.wash_points_app
adb shell am start -W -a android.intent.action.VIEW -d "washpoints://mercadopago/callback?mp=ok"
adb shell am start -W -a android.intent.action.VIEW -d "washpoints://mercadopago/callback?mp=error"
adb shell am start -W -a android.intent.action.VIEW -d "washpoints://pagos/retorno?estado=approved&turnoId=11111111-1111-1111-1111-111111111111"
adb shell am start -W -a android.intent.action.VIEW -d "washpoints://pagos/retorno?estado=pending&turnoId=11111111-1111-1111-1111-111111111111"
```

Producción:

1. Definir `MercadoPago__UrlRetornoApp=washpoints://mercadopago/callback` y
   `Pagos__UrlRetornoPuente=https://wash-points.onrender.com/api/pagos/retorno`
   + `Pagos__UrlRetornoApp=washpoints://pagos/retorno` en Render y redesplegar.
2. Verificar que `MercadoPago__RedirectUri` sigue igual.
3. Vincular desde el APK: Chrome → página puente → «Volver a Wash Points» →
   agenda con la cuenta vinculada, sin 404.
4. Reservar desde el APK y pagar: Mercado Pago → página del puente → «Volver a
   Wash Points» → comprobante con el QR (o «Mis turnos» si quedó pendiente),
   sin 404.
5. Confirmar en la base que `mp_access_token`/`mp_refresh_token` siguen
   cifrados y `mp_user_id` seteado.

## 9. Trazabilidad

| Regla / requisito | Cómo lo cubre |
|-------------------|---------------|
| RB-1 (seña obligatoria, confianza en el pago) | El puente no confirma nada: aun con `status=approved` el turno sigue `pendiente_pago` hasta el webhook o `verificar-pago` (CA-S24.12). El callback OAuth sigue verificando `state` y persistiendo tokens. |
| RB-2 (sincronización) | Sin cambios en disponibilidad ni outbox. |
| RB-3 (validación en destino) | Sin cambios en comprobantes. |
| CA-S20.12 (tokens nunca en la URL) | CA-S24.4. |
| CU-09 / panel del administrador | El retorno vuelve al panel y refresca el perfil. |

## 10. Estado de implementación

**Implementado — verificación pendiente.**

Código en `SRC/`; las salidas de §8 se registran al ejecutarlas (no se corrieron
en la sesión de implementación).

### 10.1 Verificación (§8)

Pendiente de ejecución.

### 10.2 Evidencia por tarea

| Tarea | Archivo |
|-------|---------|
| T-271 | `WashPoints.Infrastructure/MercadoPago/OpcionesVinculacionMp.cs`, `docker-compose.yml`, `.env.example` |
| T-272 | `WashPoints.Api/Program.cs` (callback + `PaginaRetornoOauth`) |
| T-273 | `TESTS/WashPoints.IntegrationTests/VinculacionMpTest.cs` |
| T-274 | `android/app/src/main/AndroidManifest.xml`, `pubspec.yaml` |
| T-275 | `lib/core/deep_link/fuente_deep_link.dart`, `lib/core/deep_link/retorno_mercadopago.dart` |
| T-276 | `lib/core/deep_link/retorno_app_controller.dart`, `lib/app/app.dart` |
| T-277 | `test/core/deep_link/retorno_mercadopago_test.dart`, `test/features/panel/panel_admin_test.dart`, `test/soporte/fuente_deep_link_falsa.dart` |
| T-278 | `SPECS/slice-24-deep-link-oauth-mp.md`, `SPECS/README.md`, `AGENTS.md` |
| T-279 | `WashPoints.Application/Pagos/OpcionesPago.cs`, `docker-compose.yml`, `.env.example` |
| T-280 | `WashPoints.Application/ReservarTurno/ReservaServicio.cs` (`ConstruirUrlRetorno`, `UrlRetornoPuenteValida`) |
| T-281 | `WashPoints.Api/Program.cs` (`/api/pagos/retorno`, `PaginaRetornoPago`, `PaginaPuente`, warning de config) |
| T-282 | `lib/core/deep_link/retorno_pago.dart`, `lib/core/deep_link/retorno_app_controller.dart`, `android/app/src/main/AndroidManifest.xml` |
| T-283 | `TESTS/WashPoints.IntegrationTests/RetornoPagoTest.cs`, `EndpointReservaTest.cs` |
| T-284 | `TESTS/WashPoints.UnitTests/Turnos/ReservaServicioReglasTest.cs`, `Pagos/PasarelaPagosMercadoPagoTest.cs` |
| T-285 | `test/core/deep_link/retorno_pago_test.dart`, `test/app/retorno_pago_test.dart` |
| T-286 | `SPECS/slice-24-deep-link-oauth-mp.md`, `SPECS/README.md`, `AGENTS.md` |

### 10.3 Trazabilidad de casos de aceptación

| CA | Test |
|----|------|
| CA-S24.1 | `VinculacionMpTest.ElCallbackCompletoVinculaElLavaderoYRedirigeAMpOk` |
| CA-S24.2 | `VinculacionMpTest.ConUrlRetornoAppElCallbackDevuelveLaPaginaPuente` |
| CA-S24.3 | `VinculacionMpTest.ConUrlRetornoAppUnStateInvalidoDevuelvePaginaDeError` |
| CA-S24.4 | Ambos tests verifican que el `code` y los tokens no aparecen |
| CA-S24.5 | Verificación manual del manifest (no hay test unitario de Android) |
| CA-S24.6 | `panel_admin_test.dart` «el deep link de Mercado Pago vuelve a la agenda…» |
| CA-S24.7 | `retorno_mercadopago_test.dart`, «un deep link ajeno…» y «un cliente ignora…» |
| CA-S24.8 | `VinculacionMpTest` sigue armando el `redirect_uri` con `RedirectUri` |
| CA-S24.9 | `EndpointReservaTest.ConRetornoMovilLaPreferenciaVuelveAlPuenteConElTurno`, `ReservaServicioReglasTest.ConRetornoMovilLaPreferenciaUsaElPuenteConElTurno`, `PasarelaPagosMercadoPagoTest.CrearPreferenciaNoReescribeLaUrlDelPuenteMovil` |
| CA-S24.10 | `EndpointReservaTest.ConPuenteNoHttpsLaPreferenciaConservaElRetornoWeb`, `ReservaServicioReglasTest.ConSoloUnaClaveMovilLaPreferenciaConservaElRetornoWeb`, `...ConDeepLinkAjeno...`, `...SinRetornoConfigurado...` |
| CA-S24.11 | `RetornoPagoTest.ElRetornoAprobadoDevuelveLaPaginaConElDeepLink`, `...LosEstadosDeMercadoPagoMapeanAlDeepLink`, `...LaQueryDelTurnoTienePrecedenciaSobreLaReferenciaExterna`, `...SinUrlRetornoAppLaPaginaInformaSinEnlace` |
| CA-S24.12 | `RetornoPagoTest.ElRetornoAprobadoNoConfirmaElTurno` |
| CA-S24.13 | `RetornoPagoTest.LaPaginaNoExponeDatosDelPago`, `...UnTurnoInvalidoNoRompeLaPagina`, `...UnUrlRetornoAppAjenoNoSePublica` |
| CA-S24.14 | `retorno_pago_test.dart`, `test/app/retorno_pago_test.dart` (aprobado→comprobante, pendiente/fallido→Mis turnos, rol ajeno) |

### 10.4 Notas de ejecución

- El test de `app_links` real no existe: el plugin nativo sólo se valida en
  dispositivo con `adb` (§8).
- Los tests que montan `WashPointsApp` deben overridear `fuenteDeepLinkProvider`
  con `FuenteDeepLinkFalsa`; sin eso el listener intenta abrir el canal nativo.
- `RetornoMpController` se renombró a `RetornoAppController` (D-24.14): un único
  listener atiende OAuth y checkout. El provider es `retornoAppControllerProvider`
  y `MaterialApp.router` sigue recibiendo su `mensajero` como
  `scaffoldMessengerKey`.
- El puente del checkout y el del OAuth comparten `PaginaPuente`, que sólo
  pinta el enlace cuando es `washpoints://`; sin enlace informa el estado.

## 11. Preguntas abiertas

1. **Demanda espontánea con seña por Mercado Pago:** `RegistrarDemandaEspontaneaServicio`
   sigue usando el retorno de `Pagos:UrlWeb`; con la app móvil el administrador
   que registra una demanda espontánea y elige `mercadopago` también terminaría
   en la web. Esta ampliación **no** lo cubre: ¿se reutiliza `UrlRetornoPuente`
   para la demanda espontánea o se deja sólo para la reserva del cliente?
2. **iOS:** ¿se necesita también `CFBundleURLTypes` para el mismo esquema y los
   dos hosts (`mercadopago`, `pagos`)?
3. **App no instalada:** ¿la página puente debería ofrecer un enlace de
   descarga del APK, o alcanza con el texto actual?
4. **Host del esquema:** `mercadopago`/`pagos` funcionan; si otra app del
   ecosistema los declara, ¿se prefiere un prefijo común
   `washpoints://retorno/...` para reducir colisiones?
