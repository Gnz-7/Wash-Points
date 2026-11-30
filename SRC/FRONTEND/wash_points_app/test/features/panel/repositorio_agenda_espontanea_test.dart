import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/features/panel/data/repositorio_agenda_http.dart';
import 'package:wash_points_app/features/panel/domain/cobro_sena.dart';
import 'package:wash_points_app/features/panel/domain/estado_turno_agenda.dart';

import '../../soporte/cliente_api_falso.dart';

void main() {
  test('registra la demanda espontánea con puesto, tipo, inicio local y cobro',
      () async {
    final api = ClienteApiFalso(
      respuesta: <String, dynamic>{
        'id': 'turno-9',
        'estado': 'confirmado',
        'puestoId': 'p1',
        'desde': '2026-10-31T09:30:00',
        'hasta': '2026-10-31T10:10:00',
        'precioSena': 1000,
        'qr': 'QR-COMPROBANTE',
        'codigo': 'ABC123',
      },
    );
    final repositorio = RepositorioAgendaHttp(api);

    final turno = await repositorio.registrarEspontanea(
      'lavadero-5',
      puestoId: 'p1',
      tipoLavadoId: 'tipo1',
      inicio: DateTime(2026, 10, 31, 9, 30),
    );

    expect(
      api.llamadas.single.ruta,
      '/api/lavaderos/lavadero-5/turnos-espontaneos',
    );
    expect(api.llamadas.single.cuerpo, <String, dynamic>{
      'puestoId': 'p1',
      'tipoLavadoId': 'tipo1',
      'inicio': '2026-10-31T09:30:00',
      'medioSena': 'efectivo',
    });
    expect(turno.id, 'turno-9');
    expect(turno.estado, EstadoTurnoAgenda.confirmado);
    expect(turno.precioSena, 1000);
    expect(turno.qr, 'QR-COMPROBANTE');
    expect(turno.codigo, 'ABC123');
    expect(turno.esperaPago, isFalse);
  });

  test('el cobro con Mercado Pago viaja como medioSena y devuelve el initPoint',
      () async {
    final api = ClienteApiFalso(
      respuesta: <String, dynamic>{
        'id': 'turno-10',
        'estado': 'pendiente_pago',
        'precioSena': 1000,
        'mpPreferenceId': 'pref-1',
        'initPoint': 'https://mp.example/checkout',
      },
    );
    final repositorio = RepositorioAgendaHttp(api);

    final turno = await repositorio.registrarEspontanea(
      'lavadero-5',
      puestoId: 'p1',
      tipoLavadoId: 'tipo1',
      inicio: DateTime(2026, 10, 31, 9, 30),
      cobro: CobroSena.mercadopago,
    );

    expect(
      api.llamadas.single.cuerpo?['medioSena'],
      'mercadopago',
    );
    expect(turno.estado, EstadoTurnoAgenda.pendientePago);
    expect(turno.esperaPago, isTrue);
    expect(turno.initPoint, 'https://mp.example/checkout');
    expect(turno.tieneComprobante, isFalse);
  });

  test('un slot ocupado propaga el conflicto sin interpretarlo', () async {
    final api = ClienteApiFalso(
      error: const ApiException(
        CodigoError.slotYaOcupado,
        estado: 409,
        detalle: 'El puesto ya está ocupado a las 09:30.',
      ),
    );
    final repositorio = RepositorioAgendaHttp(api);

    await expectLater(
      repositorio.registrarEspontanea(
        'lavadero-5',
        puestoId: 'p1',
        tipoLavadoId: 'tipo1',
        inicio: DateTime(2026, 10, 31, 9, 30),
      ),
      throwsA(isA<ApiException>()),
    );
  });

  test('el sondeo del pago consulta el estado del turno', () async {
    final api = ClienteApiFalso(
      respuestaGet: <String, dynamic>{'estado': 'confirmado'},
    );
    final repositorio = RepositorioAgendaHttp(api);

    final estado = await repositorio.estadoTurno('turno-10');

    expect(api.llamadasGet.single.ruta, '/api/turnos/turno-10');
    expect(estado, EstadoTurnoAgenda.confirmado);
  });

  test('el comprobante todavía inexistente se traduce en null', () async {
    final api = ClienteApiFalso(
      errorGet: const ApiException(
        CodigoError.comprobanteNoEncontrado,
        estado: 404,
      ),
    );
    final repositorio = RepositorioAgendaHttp(api);

    final comprobante = await repositorio.comprobante('turno-10');

    expect(comprobante, isNull);
  });

  test('el comprobante emitido devuelve el QR y el código de respaldo',
      () async {
    final api = ClienteApiFalso(
      respuestaGet: <String, dynamic>{
        'qr': 'QR-COMPROBANTE',
        'codigo': 'ABC123',
        'expiraEn': '2026-11-01T09:30:00Z',
      },
    );
    final repositorio = RepositorioAgendaHttp(api);

    final comprobante = await repositorio.comprobante('turno-10');

    expect(comprobante, isNotNull);
    expect(comprobante!.qr, 'QR-COMPROBANTE');
    expect(comprobante.codigo, 'ABC123');
  });
}
