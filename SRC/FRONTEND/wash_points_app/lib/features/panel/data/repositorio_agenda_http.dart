import '../../../core/errores/api_exception.dart';
import '../../../core/red/cliente_http.dart';
import '../domain/cobro_sena.dart';
import '../domain/conciliacion_pago.dart';
import '../domain/estado_turno_agenda.dart';
import '../domain/repositorio_agenda.dart';
import '../domain/turno_agenda.dart';
import '../domain/turno_espontaneo.dart';

/// Implementación HTTP de la agenda (CU-06, CU-07).
class RepositorioAgendaHttp implements RepositorioAgenda {
  RepositorioAgendaHttp(this._api);

  final ClienteApi _api;

  @override
  Future<List<TurnoAgenda>> listar(
    String lavaderoId, {
    required DateTime fecha,
    String? puestoId,
    EstadoTurnoAgenda? estado,
  }) async {
    final filas = await _api.obtenerLista(
      '/api/lavaderos/$lavaderoId/agenda',
      parametros: <String, dynamic>{
        'fecha': _fecha(fecha),
        'puestoId': ?puestoId,
        if (estado != null) 'estado': estado.codigo,
      },
    );

    return <TurnoAgenda>[
      for (final fila in filas)
        if (fila is Map<String, dynamic>) TurnoAgenda.desdeJson(fila),
    ];
  }

  @override
  Future<EstadoTurnoAgenda> finalizar(String lavaderoId, String turnoId) =>
      _accion(lavaderoId, turnoId, 'finalizar');

  @override
  Future<EstadoTurnoAgenda> cancelar(String lavaderoId, String turnoId) =>
      _accion(lavaderoId, turnoId, 'cancelar');

  @override
  Future<EstadoTurnoAgenda> noPresentado(String lavaderoId, String turnoId) =>
      _accion(lavaderoId, turnoId, 'no-presentado');

  @override
  Future<TurnoEspontaneo> registrarEspontanea(
    String lavaderoId, {
    required String puestoId,
    required String tipoLavadoId,
    required DateTime inicio,
    CobroSena cobro = CobroSena.efectivo,
  }) async {
    final cuerpo = await _api.enviar(
      '/api/lavaderos/$lavaderoId/turnos-espontaneos',
      cuerpo: <String, dynamic>{
        'puestoId': puestoId,
        'tipoLavadoId': tipoLavadoId,
        'inicio': _inicio(inicio),
        'medioSena': cobro.codigo,
      },
    );

    return TurnoEspontaneo.desdeJson(cuerpo);
  }

  @override
  Future<EstadoTurnoAgenda> estadoTurno(String turnoId) async {
    final cuerpo = await _api.obtener('/api/turnos/$turnoId');
    return EstadoTurnoAgenda.desdeCodigo(cuerpo['estado'] as String?);
  }

  @override
  Future<ResultadoVerificacionPago> verificarPago(String turnoId) async {
    // POST sin cuerpo: el servidor resuelve la preferencia del turno y consulta
    // Mercado Pago con el token del lavadero (nunca con datos del cliente).
    final cuerpo = await _api.enviar('/api/turnos/$turnoId/verificar-pago');

    return ResultadoVerificacionPago(
      estado: EstadoTurnoAgenda.desdeCodigo(cuerpo['estado'] as String?),
      conciliacion: ConciliacionPago.desdeCodigo(
        cuerpo['conciliacion'] as String?,
      ),
    );
  }

  @override
  Future<ComprobanteEspontaneo?> comprobante(String turnoId) async {
    try {
      final cuerpo = await _api.obtener('/api/turnos/$turnoId/comprobante');
      return ComprobanteEspontaneo.desdeJson(cuerpo);
    } on ApiException catch (error) {
      // El turno existe pero todavía no tiene comprobante: el webhook no llegó.
      if (error.estado == 404) {
        return null;
      }
      rethrow;
    }
  }

  Future<EstadoTurnoAgenda> _accion(
    String lavaderoId,
    String turnoId,
    String accion,
  ) async {
    final cuerpo = await _api.enviar(
      '/api/lavaderos/$lavaderoId/turnos/$turnoId/$accion',
    );

    return EstadoTurnoAgenda.desdeCodigo(cuerpo['estado'] as String?);
  }
}

String _fecha(DateTime fecha) =>
    '${fecha.year.toString().padLeft(4, '0')}-'
    '${_dos(fecha.month)}-${_dos(fecha.day)}';

String _inicio(DateTime inicio) =>
    '${_fecha(inicio)}T${_dos(inicio.hour)}:${_dos(inicio.minute)}:${_dos(inicio.second)}';

String _dos(int valor) => valor.toString().padLeft(2, '0');
