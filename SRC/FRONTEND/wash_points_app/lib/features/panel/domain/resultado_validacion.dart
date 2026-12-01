import 'package:flutter/foundation.dart';

/// Desenlace posible de un canje de comprobante (RB-3, CA-S10.13).
///
/// El backend responde 200 para el canje y 404/409/410 para los rechazos de
/// negocio; el repositorio traduce esos códigos a este enum para que la UI no
/// vea jamás un status HTTP (CA-S10.14).
enum TipoResultadoValidacion {
  canjeado('canjeado'),
  canjeadoOffline('canjeado_offline'),
  yaUtilizado('ya_utilizado'),
  pagoPendiente('pago_pendiente'),
  vencido('vencido'),
  noEncontrado('no_encontrado');

  const TipoResultadoValidacion(this.codigo);

  /// Código con el que viaja el resultado.
  final String codigo;

  static TipoResultadoValidacion desdeCodigo(String? codigo) {
    for (final candidato in values) {
      if (candidato.codigo == codigo) {
        return candidato;
      }
    }

    return TipoResultadoValidacion.noEncontrado;
  }
}

/// Medio con el que se cobró la seña del turno validado.
///
/// El servidor lo deriva de los hechos: una fila de pago aprobada es Mercado
/// Pago (`Pago` no guarda el medio, sólo lo crea el webhook), un turno
/// espontáneo sin pago se cobró en efectivo y un turno sin seña no tuvo cobro.
enum MedioSenaValidada {
  efectivo('efectivo'),
  mercadopago('mercadopago'),
  sinSena('sin_sena');

  const MedioSenaValidada(this.codigo);

  /// Código con el que viaja el medio.
  final String codigo;

  static MedioSenaValidada desdeCodigo(String? codigo) {
    for (final candidato in values) {
      if (candidato.codigo == codigo) {
        return candidato;
      }
    }

    return MedioSenaValidada.sinSena;
  }
}

/// Canal por el que se originó el turno validado.
enum CanalSena {
  cliente('cliente'),
  mostrador('mostrador');

  const CanalSena(this.codigo);

  /// Código con el que viaja el canal.
  final String codigo;

  static CanalSena desdeCodigo(String? codigo) {
    for (final candidato in values) {
      if (candidato.codigo == codigo) {
        return candidato;
      }
    }

    return CanalSena.cliente;
  }
}

/// Cómo se cobró la seña, tal como lo decidió el servidor.
@immutable
class SenaValidada {
  const SenaValidada({
    required this.monto,
    required this.medio,
    required this.canal,
  });

  factory SenaValidada.desdeJson(Map<String, dynamic> json) => SenaValidada(
    monto: (json['monto'] as num?)?.toDouble() ?? 0,
    medio: MedioSenaValidada.desdeCodigo(json['medio'] as String?),
    canal: CanalSena.desdeCodigo(json['canal'] as String?),
  );

  final double monto;
  final MedioSenaValidada medio;
  final CanalSena canal;

  /// Texto listo para el operador: `Efectivo (Mostrador)`, `Mercado Pago (App)`.
  String get legible => switch (medio) {
    MedioSenaValidada.efectivo => 'Efectivo (${_canalLegible()})',
    MedioSenaValidada.mercadopago => 'Mercado Pago (${_canalLegible()})',
    MedioSenaValidada.sinSena => 'Sin seña',
  };

  String _canalLegible() =>
      canal == CanalSena.mostrador ? 'Mostrador' : 'App';
}

/// Datos legibles del turno que habilitó el canje (RB-3).
///
/// Es decorativo: no participa de ninguna transición ni de la decisión de
/// habilitar el turno. Llega sólo en el canje en línea; el canje offline no
/// tiene con qué componerlo y el resultado viaja con `detalle == null`.
@immutable
class DetalleTurnoValidado {
  const DetalleTurnoValidado({
    required this.cliente,
    required this.servicio,
    required this.puesto,
    required this.sena,
    this.origen = 'app',
    this.esMostrador = false,
    this.desde,
    this.hasta,
  });

  factory DetalleTurnoValidado.desdeJson(Map<String, dynamic> json) {
    final sena = json['sena'];

    return DetalleTurnoValidado(
      origen: json['origen'] as String? ?? 'app',
      cliente: json['cliente'] as String? ?? '',
      esMostrador: json['esMostrador'] as bool? ?? false,
      servicio: json['servicio'] as String? ?? '',
      puesto: json['puesto'] as String? ?? '',
      desde: DateTime.tryParse(json['desde'] as String? ?? ''),
      hasta: DateTime.tryParse(json['hasta'] as String? ?? ''),
      sena: sena is Map<String, dynamic>
          ? SenaValidada.desdeJson(sena)
          : const SenaValidada(
              monto: 0,
              medio: MedioSenaValidada.sinSena,
              canal: CanalSena.cliente,
            ),
    );
  }

  /// `app` o `espontanea`.
  final String origen;

  /// Nombre del cliente o «Cliente en mostrador (Espontáneo)».
  final String cliente;

  /// El turno se registró en el mostrador, sin reserva previa.
  final bool esMostrador;

  final String servicio;
  final String puesto;

  /// Inicio y fin del turno, en UTC.
  final DateTime? desde;
  final DateTime? hasta;

  final SenaValidada sena;
}

/// Resultado de validar un comprobante en el destino (RB-3).
@immutable
class ResultadoValidacion {
  const ResultadoValidacion({
    required this.tipo,
    this.turnoId,
    this.estado,
    this.usadoEn,
    this.mensaje,
    this.detalle,
  });

  factory ResultadoValidacion.desdeJson(Map<String, dynamic> json) {
    final detalle = json['detalle'];

    return ResultadoValidacion(
      tipo: TipoResultadoValidacion.desdeCodigo(json['resultado'] as String?),
      turnoId: json['turnoId'] as String?,
      estado: json['estado'] as String?,
      usadoEn: DateTime.tryParse(json['usadoEn'] as String? ?? ''),
      detalle: detalle is Map<String, dynamic>
          ? DetalleTurnoValidado.desdeJson(detalle)
          : null,
    );
  }

  final TipoResultadoValidacion tipo;

  /// Turno habilitado por el canje (solo cuando [tipo] es canjeado).
  final String? turnoId;

  /// Estado del turno después del canje.
  final String? estado;

  /// Momento del canje, tal como lo registró el servidor.
  final DateTime? usadoEn;

  /// Explicación en español cuando el canje no habilitó el turno.
  final String? mensaje;

  /// Datos legibles del turno; ausentes cuando el canje fue sin conexión.
  final DetalleTurnoValidado? detalle;

  /// Cómo pagó la seña, listo para mostrar; `null` sin detalle.
  String? get senaLegible => detalle?.sena.legible;

  /// El cliente puede ser atendido, con o sin conexión.
  bool get habilitado =>
      tipo == TipoResultadoValidacion.canjeado ||
      tipo == TipoResultadoValidacion.canjeadoOffline;
}
