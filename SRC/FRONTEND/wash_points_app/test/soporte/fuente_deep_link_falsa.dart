import 'dart:async';

import 'package:wash_points_app/core/deep_link/fuente_deep_link.dart';

/// Doble del puerto de deep links (slice-24): el test empuja los enlaces a
/// mano y así no depende del plugin nativo ni del sistema operativo.
class FuenteDeepLinkFalsa implements FuenteDeepLink {
  final StreamController<Uri> _controlador = StreamController<Uri>.broadcast();

  @override
  Stream<Uri> get enlaces => _controlador.stream;

  /// Simula un enlace entrante (por ejemplo el retorno del OAuth de MP).
  void emitir(String enlace) => _controlador.add(Uri.parse(enlace));

  /// Cierra el stream al terminar el test.
  Future<void> cerrar() => _controlador.close();
}
