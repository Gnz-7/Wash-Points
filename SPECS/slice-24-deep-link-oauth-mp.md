# Slice 24 - Deep link de retorno del OAuth de Mercado Pago

## 1. Problema

La vinculación OAuth por lavadero (slice-20, D-20.3) funciona en producción:
Mercado Pago llama a `GET /api/mercadopago/oauth/callback`, la API intercambia
el `code`, cifra y persiste los tokens y redirige a
`{origen}/admin?mp=ok|error`. Ese `origen` sale de `MercadoPago:RedirectUri`
(`https://wash-points.onrender.com`), donde **sólo corre la API**: no hay build
web de Flutter, así que `/admin` responde **404**. El administrador termina en
una pestaña muerta de Chrome y tiene que cerrarla y reabrir la app a mano.

Wash Points es una app móvil Android (`wash_points_app`). El retorno del OAuth
tiene que volver a la app, refrescar el perfil del lavadero y no mostrar ningún
404, sin tocar el intercambio de tokens, el cifrado ni las credenciales.

## 2. Alcance y no alcance

### Dentro del alcance

- Configuración opcional `MercadoPago:UrlRetornoApp` (deep link de vuelta).
- Página HTML puente servida por el callback cuando esa configuración existe.
- `intent-filter` Android para `washpoints://mercadopago/callback`.
- Puerto `FuenteDeepLink` + listener que navega al panel, refresca el perfil y
  avisa el resultado.
- Sólo Android.

### Fuera del alcance

- iOS (`CFBundleURLTypes`) y App Links HTTPS con `assetlinks.json`.
- Cambiar `MercadoPago:RedirectUri`, el intercambio de tokens o el cifrado.
- Cambiar `Pagos:UrlWeb` ni el retorno del checkout de la seña.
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

Dependencia aprobada: `app_links: ^7.2.0` (API verificada con Context7:
singleton `AppLinks` + `uriLinkStream`, que emite también el link de cold
start). Sólo `core/deep_link/fuente_deep_link.dart` importa el paquete; el
resto usa `FuenteDeepLink`. Los tests inyectan `FuenteDeepLinkFalsa`; sin el
plugin nativo el adaptador degrada a un stream vacío.

### D-24.7 - Sólo Android

El destino es el APK Android que opera el lavadero. iOS queda como pregunta
abierta.

### D-24.8 - El camino legacy no se retira

`PanelAdmin.retornoMp` y la ruta `/admin?mp=ok` siguen existiendo: cubren links
ya emitidos y el despliegue web del compose. El cambio de comportamiento en
producción es sólo una variable de entorno.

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
- `retornoMpControllerProvider`: se crea con `WashPointsApp`, cancela la
  suscripción al liberarse y expone el `GlobalKey<ScaffoldMessengerState>` que
  usa `MaterialApp.scaffoldMessengerKey`.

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

## 6. Tareas

| ID | Tarea | Ámbito |
|----|-------|--------|
| T-271 | `UrlRetornoApp` en `OpcionesVinculacionMp` + compose + `.env.example` | backend/devops |
| T-272 | Callback: estado `ok|error`, página puente y fallback `302` | backend |
| T-273 | Pruebas de integración del callback (HTML ok/error, regresión 302, sin tokens) | qa |
| T-274 | `intent-filter` en el manifest + `app_links` en `pubspec.yaml` | frontend |
| T-275 | `FuenteDeepLink` + `interpretarRetornoMp` + tests del validador | frontend/qa |
| T-276 | `RetornoMpController`, `scaffoldMessengerKey` y wiring en `WashPointsApp` | frontend |
| T-277 | Tests de widget: ok, error, link ajeno y cliente | qa |
| T-278 | Este documento, índice de `SPECS/` y bullets en `AGENTS.md` | architect |

## 7. Riesgos

| Riesgo | Mitigación |
|--------|------------|
| Chrome bloquea el esquema sin gesto | Enlace explícito con gesto de usuario; el `setTimeout` es sólo un extra. |
| App no instalada | La página muestra el estado y explica que hay que abrir la app desde el teléfono. |
| Link de cold start antes de montar el router | `main()` restaura la sesión antes de `runApp`; el listener se crea con la app y `uriLinkStream` emite el link inicial. |
| `lavaderoActual` todavía vacío al refrescar | Se navega primero al panel y el refresco va en microtask. |
| Romper producción | Todo el cambio de comportamiento depende de una variable de entorno; `RedirectUri`, cifrado y tokens no se tocan; CA-S24.1 fija el `302` actual. |
| Esquema secuestrado por otra app | Android elige por `host`; si otra app declara el mismo esquema/host, el sistema muestra el selector. Riesgo aceptado del piloto. |

## 8. Verificación

Backend:

```bash
dotnet build SRC\BACKEND\WashPoints.sln
dotnet test TESTS\WashPoints.IntegrationTests\WashPoints.IntegrationTests.csproj --filter VinculacionMpTest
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
```

Producción:

1. Definir `MercadoPago__UrlRetornoApp=washpoints://mercadopago/callback` en
   Render y redesplegar.
2. Verificar que `MercadoPago__RedirectUri` sigue igual.
3. Vincular desde el APK: Chrome → página puente → «Volver a Wash Points» →
   agenda con la cuenta vinculada, sin 404.
4. Confirmar en la base que `mp_access_token`/`mp_refresh_token` siguen
   cifrados y `mp_user_id` seteado.

## 9. Trazabilidad

| Regla / requisito | Cómo lo cubre |
|-------------------|---------------|
| RB-1 (seña obligatoria, confianza en el pago) | No relaja ninguna validación: el callback sigue verificando `state` y persistiendo tokens; sólo cambia la forma del retorno. |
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
| T-276 | `lib/core/deep_link/retorno_mp_controller.dart`, `lib/app/app.dart` |
| T-277 | `test/core/deep_link/retorno_mercadopago_test.dart`, `test/features/panel/panel_admin_test.dart`, `test/soporte/fuente_deep_link_falsa.dart` |
| T-278 | `SPECS/slice-24-deep-link-oauth-mp.md`, `SPECS/README.md`, `AGENTS.md` |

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

### 10.4 Notas de ejecución

- El test de `app_links` real no existe: el plugin nativo sólo se valida en
  dispositivo con `adb` (§8).
- Los tests que montan `WashPointsApp` deben overridear `fuenteDeepLinkProvider`
  con `FuenteDeepLinkFalsa`; sin eso el listener intenta abrir el canal nativo.

## 11. Preguntas abiertas

1. **iOS:** ¿se necesita también `CFBundleURLTypes` para el mismo esquema?
2. **App no instalada:** ¿la página puente debería ofrecer un enlace de
   descarga del APK, o alcanza con el texto actual?
3. **Host del esquema:** `mercadopago` funciona; si otra app del ecosistema lo
   declara, ¿se prefiere `washpoints://oauth/mercadopago` para reducir
   colisiones?
