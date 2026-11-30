import 'cobro_sena.dart';
import 'estado_turno_agenda.dart';
import 'turno_agenda.dart';
import 'turno_espontaneo.dart';

/// Puerto de la agenda del lavadero (CU-06, CU-07).
///
/// El panel sólo pide y muestra: las transiciones y el cobro de la seña los
/// decide el servidor (RB-1, RB-2).
abstract interface class RepositorioAgenda {
  Future<List<TurnoAgenda>> listar(
    String lavaderoId, {
    required DateTime fecha,
    String? puestoId,
    EstadoTurnoAgenda? estado,
  });

  Future<EstadoTurnoAgenda> finalizar(String lavaderoId, String turnoId);

  Future<EstadoTurnoAgenda> cancelar(String lavaderoId, String turnoId);

  Future<EstadoTurnoAgenda> noPresentado(String lavaderoId, String turnoId);

  /// Registra la demanda espontánea y devuelve lo que decidió el servidor:
  /// estado, seña cobrada, comprobante (efectivo) o link de pago (MP).
  Future<TurnoEspontaneo> registrarEspontanea(
    String lavaderoId, {
    required String puestoId,
    required String tipoLavadoId,
    required DateTime inicio,
    CobroSena cobro = CobroSena.efectivo,
  });

  /// Estado actual del turno, para el sondeo del pago por Mercado Pago.
  Future<EstadoTurnoAgenda> estadoTurno(String turnoId);

  /// Comprobante emitido, cuando el pago se acreditó después del alta.
  Future<ComprobanteEspontaneo?> comprobante(String turnoId);
}
