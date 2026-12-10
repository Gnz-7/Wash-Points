import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/router.dart';
import '../../features/misturnos/presentation/mis_turnos_notifier.dart';
import '../../features/panel/presentation/perfil_notifier.dart';
import '../sesion/sesion.dart';
import '../sesion/sesion_provider.dart';
import 'fuente_deep_link.dart';
import 'retorno_mercadopago.dart';
import 'retorno_pago.dart';

/// Reacción a los deep links de retorno de Mercado Pago (slice-24, D-24.14).
///
/// Un único listener y un único `GlobalKey<ScaffoldMessengerState>` cubren los
/// dos flujos:
/// - OAuth de vinculación del lavadero (`washpoints://mercadopago/callback`):
///   vuelve al panel y refresca el perfil del administrador.
/// - Checkout de la seña (`washpoints://pagos/retorno`): vuelve a la app del
///   cliente, al comprobante si el pago se aprobó y a «Mis turnos» en los demás
///   casos.
///
/// Ningún link confirma nada: el estado del pago lo resuelve el servidor
/// (webhook o `verificar-pago`, RB-1). Un link que no corresponde al rol de la
/// sesión se ignora en silencio.
class RetornoAppController {
  RetornoAppController(this._ref) {
    _suscripcion = _ref
        .read(fuenteDeepLinkProvider)
        .enlaces
        .listen(
          _alRecibir,
          onError: (Object _) {
            // Un fallo de la plataforma no debe tumbar la app: los retornos por
            // navegador (`?mp=ok`, `/turnos/{id}/comprobante?origen=mp`) siguen
            // disponibles como camino legacy.
          },
        );
  }

  final Ref _ref;

  late final StreamSubscription<Uri> _suscripcion;

  /// Mensajero global para avisar el resultado aun cuando la pantalla cambie.
  /// Se conecta a `MaterialApp.scaffoldMessengerKey`.
  final GlobalKey<ScaffoldMessengerState> mensajero =
      GlobalKey<ScaffoldMessengerState>();

  void _alRecibir(Uri uri) {
    final vinculacion = interpretarRetornoMp(uri);
    if (vinculacion != null) {
      _alVolverDelOauth(vinculacion);

      return;
    }

    final pago = interpretarRetornoPago(uri);
    if (pago != null) {
      _alVolverDelPago(pago);
    }
  }

  void _alVolverDelOauth(ResultadoVinculacionMp resultado) {
    final sesion = _ref.read(sesionProvider);
    if (sesion == null || sesion.rol != Rol.administrador) {
      return;
    }

    // Primero el panel, para que la banda de perfil esté montada cuando llegue
    // la respuesta del servidor.
    _ref.read(routerProvider).go('/admin/agenda');
    unawaited(
      Future<void>.microtask(
        () => _ref.read(perfilProvider.notifier).refrescar(),
      ),
    );

    final mensaje = switch (resultado) {
      ResultadoVinculacionMp.vinculado => 'Cuenta de Mercado Pago vinculada.',
      ResultadoVinculacionMp.fallido =>
        'No se pudo vincular Mercado Pago. Intentá de nuevo.',
    };
    unawaited(Future<void>.microtask(() => _avisar(mensaje)));
  }

  void _alVolverDelPago(RetornoPago retorno) {
    final sesion = _ref.read(sesionProvider);
    if (sesion == null || sesion.rol != Rol.cliente) {
      return;
    }

    final turnoId = retorno.turnoId;

    // Aprobado con turno conocido: el comprobante valida el pago contra el
    // backend al entrar (`verificarPagoAlIngresar`) y muestra el QR. Es el
    // único camino que confirma algo, y lo hace el servidor (RB-1).
    if (retorno.estado == ResultadoPago.aprobado && turnoId != null) {
      _ref.read(routerProvider).go('/turnos/$turnoId/comprobante?origen=mp');
    } else {
      _ref.read(routerProvider).go('/mis-turnos');
      // La pantalla se construye con la foto anterior: invalidar dispara un
      // único listado limpio cuando queda montada.
      _ref.invalidate(misTurnosProvider);
    }

    final mensaje = switch (retorno.estado) {
      ResultadoPago.aprobado => 'Pago aprobado. Estamos confirmando tu turno.',
      ResultadoPago.pendiente =>
        'El pago quedó pendiente. Revisá Mis turnos en unos segundos.',
      ResultadoPago.fallido =>
        'El pago no se completó. Podés reintentar desde Mis turnos.',
    };
    unawaited(Future<void>.microtask(() => _avisar(mensaje)));
  }

  void _avisar(String mensaje, {bool reintentar = true}) {
    final estado = mensajero.currentState;
    if (estado == null) {
      // Cold start: el link puede llegar antes del primer frame. Se reintenta
      // una vez, después del frame, y si aun así no hay mensajero se descarta.
      if (reintentar) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _avisar(mensaje, reintentar: false),
        );
      }
      return;
    }

    estado.hideCurrentSnackBar();
    estado.showSnackBar(SnackBar(content: Text(mensaje)));
  }

  /// Cancela la suscripción; lo llama el contenedor al liberar el provider.
  void dispose() => unawaited(_suscripcion.cancel());
}

/// Ciclo de vida del listener de deep links (slice-24, T-276/T-283).
final retornoAppControllerProvider = Provider<RetornoAppController>((ref) {
  final controlador = RetornoAppController(ref);
  ref.onDispose(controlador.dispose);
  return controlador;
});
