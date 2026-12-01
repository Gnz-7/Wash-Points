import 'estado_turno_agenda.dart';

/// Qué pasó en una conciliación en caliente con Mercado Pago.
///
/// Refleja el enum del backend (`ResultadoConciliacion`): la pasarela ya
/// respondió y el servidor aplicó —o no— la misma regla atómica que el webhook
/// (pago + comprobante + eventos de agenda). El panel sólo muestra el resultado
/// (RB-1: la seña nunca se confirma desde el cliente).
enum ConciliacionPago {
  /// Mercado Pago todavía no informa el pago: hay que esperar, no es un fallo.
  sinPago('SinPago'),

  /// El pago se acreditó (o se rechazó) y el turno cambió de estado.
  aplicado('Aplicado'),

  /// Ya había un pago aprobado registrado: no se volvió a consultar la pasarela.
  yaRegistrado('YaRegistrado'),

  /// El turno no tiene preferencia de Mercado Pago: no hay nada que conciliar.
  sinPreferencia('SinPreferencia'),

  /// El servidor no devolvió un resultado conocido (o no concilió).
  desconocida('desconocida');

  const ConciliacionPago(this.codigo);

  /// Código tal como lo publica el backend.
  final String codigo;

  static ConciliacionPago desdeCodigo(String? codigo) {
    for (final candidato in values) {
      if (candidato.codigo == codigo) {
        return candidato;
      }
    }

    return ConciliacionPago.desconocida;
  }
}

/// Respuesta de `POST /api/turnos/{id}/verificar-pago`.
///
/// Trae el estado en que quedó el turno y qué hizo la conciliación. El
/// comprobante no viaja acá: cuando el pago se acredita se pide aparte
/// (`GET /api/turnos/{id}/comprobante`), igual que en el sondeo.
class ResultadoVerificacionPago {
  const ResultadoVerificacionPago({
    required this.estado,
    this.conciliacion = ConciliacionPago.desconocida,
  });

  final EstadoTurnoAgenda estado;
  final ConciliacionPago conciliacion;

  /// Mercado Pago todavía no informa el pago: es un aviso, no un error.
  bool get sinPago => conciliacion == ConciliacionPago.sinPago;
}
