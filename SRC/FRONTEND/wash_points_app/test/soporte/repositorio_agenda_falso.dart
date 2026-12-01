import 'package:wash_points_app/features/panel/domain/cobro_sena.dart';
import 'package:wash_points_app/features/panel/domain/conciliacion_pago.dart';
import 'package:wash_points_app/features/panel/domain/estado_turno_agenda.dart';
import 'package:wash_points_app/features/panel/domain/repositorio_agenda.dart';
import 'package:wash_points_app/features/panel/domain/turno_agenda.dart';
import 'package:wash_points_app/features/panel/domain/turno_espontaneo.dart';

/// Repositorio de agenda en memoria para los tests del panel.
///
/// Devuelve los turnos cargados, permite forzar el fallo de cada operación por
/// separado y registra las consultas: los tests de filtros y de polling
/// necesitan saber **qué** se pidió y **cuántas veces** (CA-S10.7, CA-S10.8).
///
/// Desde la seña espontánea (slice-20, D-20.4) el alta devuelve el turno con su
/// comprobante y el sondeo consulta el estado del pago: el doble expone ambos
/// para que los tests del diálogo puedan recorrer el cobro con Mercado Pago sin
/// abrir un socket.
class RepositorioAgendaFalso implements RepositorioAgenda {
  RepositorioAgendaFalso({
    List<TurnoAgenda>? turnos,
    this.errorAlListar,
    this.errorAlAccion,
    this.errorAlRegistrarEspontanea,
    this.estadoDevuelto,
    this.espontaneaDevuelta,
    this.estadoSondeo,
    this.comprobanteDevuelto,
    this.errorAlConsultarEstado,
    this.estadoVerificado,
    this.conciliacionDevuelta,
    this.errorAlVerificarPago,
  }) : turnos = turnos ?? <TurnoAgenda>[];

  final List<TurnoAgenda> turnos;
  final Object? errorAlListar;
  final Object? errorAlAccion;
  final Object? errorAlRegistrarEspontanea;

  /// Estado que devuelve el servidor en las acciones; si es nulo, se usa el
  /// que corresponde a cada transición.
  final EstadoTurnoAgenda? estadoDevuelto;

  /// Turno que devuelve el alta espontánea. Si es nulo se arma uno confirmado
  /// con comprobante, que es el camino de efectivo.
  final TurnoEspontaneo? espontaneaDevuelta;

  /// Estado que devuelve el sondeo (`GET /api/turnos/{id}`). Si es nulo, el
  /// turno aparece confirmado.
  EstadoTurnoAgenda? estadoSondeo;

  /// Comprobante emitido que devuelve el repositorio; nulo representa el 404
  /// que ocurre mientras el pago no se acreditó.
  ComprobanteEspontaneo? comprobanteDevuelto;

  /// Falla del sondeo (red caída, por ejemplo).
  Object? errorAlConsultarEstado;

  /// Estado que devuelve la conciliación en caliente. Si es nulo se usa
  /// [estadoSondeo] y, si tampoco hay, el turno sigue pendiente.
  EstadoTurnoAgenda? estadoVerificado;

  /// Resultado de conciliación explícito; si es nulo se deriva del estado.
  ConciliacionPago? conciliacionDevuelta;

  /// Falla de la conciliación (pasarela caída, turno sin vincular).
  Object? errorAlVerificarPago;

  int listadas = 0;
  int espontaneas = 0;
  int sondeos = 0;
  int comprobantesPedidos = 0;
  int conciliaciones = 0;

  final List<({DateTime fecha, String? puestoId, EstadoTurnoAgenda? estado})>
      consultas =
      <({DateTime fecha, String? puestoId, EstadoTurnoAgenda? estado})>[];

  final List<String> acciones = <String>[];

  final List<
      ({
        String puestoId,
        String tipoLavadoId,
        DateTime inicio,
        CobroSena cobro,
      })> espontaneasPedidas =
      <({
        String puestoId,
        String tipoLavadoId,
        DateTime inicio,
        CobroSena cobro,
      })>[];

  final List<String> estadosConsultados = <String>[];

  final List<String> pagosVerificados = <String>[];

  @override
  Future<List<TurnoAgenda>> listar(
    String lavaderoId, {
    required DateTime fecha,
    String? puestoId,
    EstadoTurnoAgenda? estado,
  }) async {
    listadas++;
    consultas.add((fecha: fecha, puestoId: puestoId, estado: estado));

    if (errorAlListar != null) {
      throw errorAlListar!;
    }

    return List<TurnoAgenda>.of(turnos);
  }

  @override
  Future<EstadoTurnoAgenda> finalizar(String lavaderoId, String turnoId) =>
      _accion('finalizar', turnoId, EstadoTurnoAgenda.finalizado);

  @override
  Future<EstadoTurnoAgenda> cancelar(String lavaderoId, String turnoId) =>
      _accion('cancelar', turnoId, EstadoTurnoAgenda.cancelado);

  @override
  Future<EstadoTurnoAgenda> noPresentado(String lavaderoId, String turnoId) =>
      _accion('no-presentado', turnoId, EstadoTurnoAgenda.noPresentado);

  @override
  Future<TurnoEspontaneo> registrarEspontanea(
    String lavaderoId, {
    required String puestoId,
    required String tipoLavadoId,
    required DateTime inicio,
    CobroSena cobro = CobroSena.efectivo,
  }) async {
    espontaneas++;
    espontaneasPedidas.add((
      puestoId: puestoId,
      tipoLavadoId: tipoLavadoId,
      inicio: inicio,
      cobro: cobro,
    ));

    if (errorAlRegistrarEspontanea != null) {
      throw errorAlRegistrarEspontanea!;
    }

    return espontaneaDevuelta ??
        TurnoEspontaneo(
          id: 'turno-espontaneo',
          estado: EstadoTurnoAgenda.confirmado,
          precioSena: 1000,
          qr: comprobanteDevuelto?.qr,
          codigo: comprobanteDevuelto?.codigo,
          comprobanteExpiraEn: comprobanteDevuelto?.expiraEn,
        );
  }

  @override
  Future<EstadoTurnoAgenda> estadoTurno(String turnoId) async {
    sondeos++;
    estadosConsultados.add(turnoId);

    if (errorAlConsultarEstado != null) {
      throw errorAlConsultarEstado!;
    }

    return estadoSondeo ?? EstadoTurnoAgenda.confirmado;
  }

  @override
  Future<ComprobanteEspontaneo?> comprobante(String turnoId) async {
    comprobantesPedidos++;

    return comprobanteDevuelto;
  }

  @override
  Future<ResultadoVerificacionPago> verificarPago(String turnoId) async {
    conciliaciones++;
    pagosVerificados.add(turnoId);

    if (errorAlVerificarPago != null) {
      throw errorAlVerificarPago!;
    }

    final estado =
        estadoVerificado ?? estadoSondeo ?? EstadoTurnoAgenda.pendientePago;

    return ResultadoVerificacionPago(
      estado: estado,
      conciliacion:
          conciliacionDevuelta ??
          (estado == EstadoTurnoAgenda.pendientePago
              ? ConciliacionPago.sinPago
              : ConciliacionPago.aplicado),
    );
  }

  Future<EstadoTurnoAgenda> _accion(
    String nombre,
    String turnoId,
    EstadoTurnoAgenda porDefecto,
  ) async {
    acciones.add('$nombre:$turnoId');

    if (errorAlAccion != null) {
      throw errorAlAccion!;
    }

    final estado = estadoDevuelto ?? porDefecto;
    final indice = turnos.indexWhere((turno) => turno.turnoId == turnoId);

    if (indice >= 0) {
      turnos[indice] = turnos[indice].copia(estado: estado);
    }

    return estado;
  }
}
