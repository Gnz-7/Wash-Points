import 'estado_turno_agenda.dart';

/// Turno devuelto por `POST /api/lavaderos/{id}/turnos-espontaneos`.
///
/// Trae el estado real que decidió el servidor y, cuando corresponde, el
/// comprobante ya emitido (efectivo) o el link de pago (Mercado Pago). El
/// panel no inventa ninguno de los dos (RB-1, RB-3): solo los muestra.
class TurnoEspontaneo {
  const TurnoEspontaneo({
    required this.id,
    required this.estado,
    required this.precioSena,
    this.initPoint,
    this.qr,
    this.codigo,
    this.comprobanteExpiraEn,
  });

  factory TurnoEspontaneo.desdeJson(Map<String, dynamic> json) =>
      TurnoEspontaneo(
        id: _texto(json['id']),
        estado: EstadoTurnoAgenda.desdeCodigo(json['estado'] as String?),
        precioSena: _importe(json['precioSena']),
        initPoint: _textoOpcional(json['initPoint']),
        qr: _textoOpcional(json['qr']),
        codigo: _textoOpcional(json['codigo']),
        comprobanteExpiraEn: _fecha(json['comprobanteExpiraEn']),
      );

  final String id;
  final EstadoTurnoAgenda estado;

  /// Seña efectivamente cobrada (0 cuando el servicio no tiene seña).
  final double precioSena;

  /// URL del checkout de Mercado Pago; solo llega con cobro por pasarela.
  final String? initPoint;

  /// Payload del QR del comprobante y su código de respaldo.
  final String? qr;
  final String? codigo;
  final DateTime? comprobanteExpiraEn;

  /// El turno todavía espera el webhook: hay que mostrar el QR de pago.
  bool get esperaPago => estado == EstadoTurnoAgenda.pendientePago;

  /// El turno ya tiene comprobante (efectivo o pago acreditado).
  bool get tieneComprobante => qr != null && qr!.isNotEmpty;

  TurnoEspontaneo copia({EstadoTurnoAgenda? estado}) => TurnoEspontaneo(
    id: id,
    estado: estado ?? this.estado,
    precioSena: precioSena,
    initPoint: initPoint,
    qr: qr,
    codigo: codigo,
    comprobanteExpiraEn: comprobanteExpiraEn,
  );
}

/// Comprobante de un turno ya confirmado (`GET /api/turnos/{id}/comprobante`).
class ComprobanteEspontaneo {
  const ComprobanteEspontaneo({
    required this.qr,
    required this.codigo,
    this.expiraEn,
  });

  factory ComprobanteEspontaneo.desdeJson(Map<String, dynamic> json) =>
      ComprobanteEspontaneo(
        qr: _texto(json['qr']),
        codigo: _texto(json['codigo']),
        expiraEn: _fecha(json['expiraEn']),
      );

  final String qr;
  final String codigo;
  final DateTime? expiraEn;
}

String _texto(Object? valor) => valor is String ? valor : '';

String? _textoOpcional(Object? valor) =>
    valor is String && valor.trim().isNotEmpty ? valor : null;

double _importe(Object? valor) => valor is num ? valor.toDouble() : 0;

DateTime? _fecha(Object? valor) =>
    valor is String ? DateTime.tryParse(valor) : null;
