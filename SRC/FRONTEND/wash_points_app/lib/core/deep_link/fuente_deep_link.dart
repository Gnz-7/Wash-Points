import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Puerto de enlaces entrantes de la plataforma (slice-24, D-24.6).
///
/// Es la única abstracción que conoce `app_links`: el resto de la app sólo ve
/// `Uri`s y los tests inyectan un doble con un stream controlado. El stream
/// incluye el link inicial (cold start) y los que llegan con la app viva.
abstract interface class FuenteDeepLink {
  /// Enlaces recibidos, incluido el que abrió la app.
  Stream<Uri> get enlaces;
}

/// Adaptador real sobre el plugin `app_links`.
class FuenteDeepLinkAppLinks implements FuenteDeepLink {
  FuenteDeepLinkAppLinks({AppLinks? appLinks}) : _appLinks = appLinks;

  final AppLinks? _appLinks;
  AppLinks? _instancia;

  @override
  Stream<Uri> get enlaces {
    try {
      // `AppLinks` es singleton y hay que tomarlo temprano para no perder el
      // link de cold start (documentación de app_links 7.x).
      final appLinks = _instancia ??= _appLinks ?? AppLinks();
      return appLinks.uriLinkStream;
    } on Object {
      // Sin el plugin nativo (tests de host, plataformas sin soporte) no hay
      // enlaces: se degrada a un stream vacío en vez de romper el arranque.
      return const Stream<Uri>.empty();
    }
  }
}

/// Fuente de deep links de la app.
///
/// Los tests que montan la app la reemplazan por `FuenteDeepLinkFalsa`; sin
/// ese reemplazo el plugin nativo no existe y no habría enlaces.
final fuenteDeepLinkProvider = Provider<FuenteDeepLink>(
  (ref) => FuenteDeepLinkAppLinks(),
);
