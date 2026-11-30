import 'package:wash_points_app/core/red/cliente_http.dart';

import '../domain/catalogo_lavadero.dart';
import '../domain/grilla_slots.dart';
import '../domain/repositorio_reservas.dart';
import '../domain/reserva.dart';

/// Implementación HTTP del puerto de reservas (T-95, ampliada en T-186).
class RepositorioReservasHttp implements RepositorioReservas {
  const RepositorioReservasHttp(this._api);

  final ClienteApi _api;

  @override
  Future<CatalogoLavadero> obtenerCatalogo(String lavaderoId) async =>
      CatalogoLavadero.desdeJson(
        await _api.obtener('/api/lavaderos/$lavaderoId/catalogo'),
      );

  @override
  Future<GrillaSlots> obtenerSlots({
    required String lavaderoId,
    required DateTime fecha,
    required String tipoLavadoId,
    String? puestoId,
  }) async => GrillaSlots.desdeJson(
    await _api.obtener(
      '/api/lavaderos/$lavaderoId/slots',
      parametros: <String, dynamic>{
        'fecha': _diaLocal(fecha),
        'tipoLavadoId': tipoLavadoId,
        if (puestoId != null && puestoId.isNotEmpty) 'puestoId': puestoId,
      },
    ),
  );

  @override
  Future<Reserva> crearReserva({
    required String lavaderoId,
    required String puestoId,
    required String tipoLavadoId,
    required String clienteId,
    required DateTime inicio,
  }) async =>
      Reserva.desdeJson(
        await _api.enviar(
          '/api/lavaderos/$lavaderoId/turnos',
          cuerpo: <String, dynamic>{
            'puestoId': puestoId,
            'tipoLavadoId': tipoLavadoId,
            'clienteId': clienteId,
            'inicio': inicio.toIso8601String(),
          },
        ),
      );

  @override
  Future<Reserva> consultarTurno(String turnoId) async =>
      Reserva.desdeJson(await _api.obtener('/api/turnos/$turnoId'));

  @override
  Future<Reserva> verificarPago(String turnoId) async => Reserva.desdeJson(
    await _api.enviar(
      '/api/turnos/$turnoId/verificar-pago',
      cuerpo: const <String, dynamic>{},
    ),
  );

  @override
  Future<void> cancelarTurno(String turnoId) async {
    // La respuesta trae el turno y el reembolso (`no_aplica / sin_pago` en un
    // pendiente); el cliente solo necesita saber que la cancelación se aplicó.
    await _api.enviar(
      '/api/turnos/$turnoId/cancelar',
      cuerpo: const <String, dynamic>{},
    );
  }
}

/// `yyyy-MM-dd` en hora local del dispositivo, sin zona: el backend interpreta
/// la fecha del query como día local del lavadero.
String _diaLocal(DateTime fecha) =>
    '${fecha.year.toString().padLeft(4, '0')}-'
    '${fecha.month.toString().padLeft(2, '0')}-'
    '${fecha.day.toString().padLeft(2, '0')}';
