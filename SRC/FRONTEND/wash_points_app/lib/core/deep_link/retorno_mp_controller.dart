import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/router.dart';
import '../../features/panel/presentation/perfil_notifier.dart';
import '../sesion/sesion.dart';
import '../sesion/sesion_provider.dart';
import 'fuente_deep_link.dart';
import 'retorno_mercadopago.dart';

/// Reacción al retorno del OAuth de Mercado Pago (slice-24, D-24.5).
///
/// El callback ya vinculó (o rechazó) la cuenta en el servidor; acá sólo se
/// vuelve al panel y se refresca el perfil con la misma acción que usaba
/// `/admin?mp=ok` en la web (`PerfilLavaderoNotifier.refrescar`). Si el link
/// llega sin sesión de administrador se ignora: un cliente no tiene panel.
class RetornoMpController {
  RetornoMpController(this._ref) {
    _suscripcion = _ref
        .read(fuenteDeepLinkProvider)
        .enlaces
        .listen(
          _alRecibir,
          onError: (Object _) {
            // Un fallo de la plataforma no debe tumbar la app: el retorno por
            // navegador (`?mp=ok`) sigue disponible como camino legacy.
          },
        );
  }

  final Ref _ref;

  late final StreamSubscription<Uri> _suscripcion;

  /// Mensajero global para avisar el resultado aun cuando el panel cambie de
  /// pestaña. Se conecta a `MaterialApp.scaffoldMessengerKey`.
  final GlobalKey<ScaffoldMessengerState> mensajero =
      GlobalKey<ScaffoldMessengerState>();

  void _alRecibir(Uri uri) {
    final resultado = interpretarRetornoMp(uri);
    if (resultado == null) {
      return;
    }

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

/// Ciclo de vida del listener de deep links (slice-24, T-276).
final retornoMpControllerProvider = Provider<RetornoMpController>((ref) {
  final controlador = RetornoMpController(ref);
  ref.onDispose(controlador.dispose);
  return controlador;
});
