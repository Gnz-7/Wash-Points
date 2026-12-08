import 'package:wash_points_app/core/mapas/mapa_controlador.dart';

/// Un pedido de centrado registrado por el doble.
typedef Centrado = ({double latitud, double longitud, double? zoom});

/// Doble de [MapaControlador] que registra los centrados pedidos (slice-21).
///
/// Permite afirmar el zoom con el que la pantalla acerca la cámara sin montar
/// `flutter_map` ni depender de una cámara real.
class MapaControladorFalso implements MapaControlador {
  final List<Centrado> centrados = <Centrado>[];
  bool liberado = false;

  @override
  void centrar(double latitud, double longitud, {double? zoom}) =>
      centrados.add((latitud: latitud, longitud: longitud, zoom: zoom));

  @override
  void dispose() => liberado = true;
}
