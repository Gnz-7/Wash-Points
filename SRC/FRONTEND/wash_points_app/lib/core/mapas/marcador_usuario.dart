import 'package:flutter/material.dart';

/// Marcador de la posición del usuario con la estética de Google Maps
/// (slice-21, D-21.7): halo semitransparente + punto azul con borde blanco y la
/// etiqueta visible «Tu ubicación» encima.
///
/// Es un widget puro (sin plugins) para poder montarlo en cualquier proveedor
/// de mapas. No captura gestos: el `IgnorePointer` deja pasar los toques al
/// mapa que lo contiene.
class MarcadorUsuario extends StatelessWidget {
  const MarcadorUsuario({super.key, this.etiqueta = 'Tu ubicación'});

  /// Azul de referencia de Google Maps.
  static const Color azul = Color(0xFF1A73E8);

  /// Diámetro del halo semitransparente.
  static const double diametroHalo = 44;

  /// Diámetro del punto sólido.
  static const double diametroPunto = 18;

  /// Grosor del borde blanco del punto.
  static const double grosorBorde = 3;

  /// Opacidad del halo.
  static const double opacidadHalo = 0.15;

  /// Ancho de la caja del marcador, etiqueta incluida.
  static const double ancho = 132;

  /// Alto de la etiqueta.
  static const double altoEtiqueta = 26;

  /// Separación entre la etiqueta y el halo.
  static const double separacion = 8;

  /// Alto total del marcador: etiqueta + separación + halo.
  static const double alto = altoEtiqueta + separacion + diametroHalo;

  /// Distancia desde el borde superior del marcador hasta el centro del punto
  /// azul. El `Marker` la usa para anclar el punto en la coordenada aunque la
  /// etiqueta ocupe la parte de arriba.
  static const double centroDesdeArriba = alto - diametroHalo / 2;

  /// Texto visible de la etiqueta.
  final String etiqueta;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: etiqueta,
      child: IgnorePointer(
        child: SizedBox(
          key: const ValueKey('marcador_usuario'),
          width: ancho,
          height: alto,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _Etiqueta(texto: etiqueta),
              const SizedBox(height: separacion),
              const _Punto(),
            ],
          ),
        ),
      ),
    );
  }
}

/// Chip blanco con el texto de la etiqueta.
class _Etiqueta extends StatelessWidget {
  const _Etiqueta({required this.texto});

  final String texto;

  @override
  Widget build(BuildContext context) {
    // El texto ya se anuncia por el `Semantics` del marcador: no se duplica.
    return ExcludeSemantics(
      child: Container(
        key: const ValueKey('marcador_usuario_etiqueta'),
        height: MarcadorUsuario.altoEtiqueta,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(
            MarcadorUsuario.altoEtiqueta / 2,
          ),
          border: Border.all(color: MarcadorUsuario.azul, width: 1.5),
          boxShadow: const <BoxShadow>[
            BoxShadow(
              color: Colors.black26,
              blurRadius: 6,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: Text(
          texto,
          maxLines: 1,
          style: const TextStyle(
            color: MarcadorUsuario.azul,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            height: 1,
          ),
        ),
      ),
    );
  }
}

/// Halo semitransparente con el punto azul centrado.
class _Punto extends StatelessWidget {
  const _Punto();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('marcador_usuario_halo'),
      width: MarcadorUsuario.diametroHalo,
      height: MarcadorUsuario.diametroHalo,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: MarcadorUsuario.azul.withValues(
          alpha: MarcadorUsuario.opacidadHalo,
        ),
      ),
      child: Center(
        child: Container(
          key: const ValueKey('marcador_usuario_punto'),
          width: MarcadorUsuario.diametroPunto,
          height: MarcadorUsuario.diametroPunto,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: MarcadorUsuario.azul,
            border: Border.all(
              color: Colors.white,
              width: MarcadorUsuario.grosorBorde,
            ),
            boxShadow: const <BoxShadow>[
              BoxShadow(
                color: Colors.black26,
                blurRadius: 6,
                offset: Offset(0, 1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
