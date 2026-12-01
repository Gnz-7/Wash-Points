import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/features/panel/domain/resultado_validacion.dart';

void main() {
  test('desdeJson lee el detalle del turno validado', () {
    final resultado = ResultadoValidacion.desdeJson(<String, dynamic>{
      'resultado': 'canjeado',
      'turnoId': 'turno-10',
      'estado': 'en_curso',
      'usadoEn': '2026-10-10T10:05:00Z',
      'detalle': <String, dynamic>{
        'origen': 'espontanea',
        'cliente': 'Cliente en mostrador (Espontáneo)',
        'esMostrador': true,
        'servicio': 'Lavado básico',
        'puesto': 'Puesto 1',
        'desde': '2026-10-10T10:00:00Z',
        'hasta': '2026-10-10T10:30:00Z',
        'sena': <String, dynamic>{
          'monto': 1000,
          'medio': 'efectivo',
          'canal': 'mostrador',
        },
      },
    });

    expect(resultado.tipo, TipoResultadoValidacion.canjeado);
    expect(resultado.estado, 'en_curso');

    final detalle = resultado.detalle;
    expect(detalle, isNotNull);
    expect(detalle!.origen, 'espontanea');
    expect(detalle.esMostrador, isTrue);
    expect(detalle.servicio, 'Lavado básico');
    expect(detalle.puesto, 'Puesto 1');
    expect(detalle.sena.monto, 1000.0);
    expect(resultado.senaLegible, 'Efectivo (Mostrador)');
  });

  test('sin detalle el resultado sigue siendo válido', () {
    final resultado = ResultadoValidacion.desdeJson(<String, dynamic>{
      'resultado': 'canjeado',
      'turnoId': 'turno-10',
    });

    expect(resultado.tipo, TipoResultadoValidacion.canjeado);
    expect(resultado.detalle, isNull);
    expect(resultado.senaLegible, isNull);
  });

  test('la seña se lee según el medio y el canal', () {
    const efectivo = SenaValidada(
      monto: 0,
      medio: MedioSenaValidada.efectivo,
      canal: CanalSena.cliente,
    );
    const mercadopago = SenaValidada(
      monto: 0,
      medio: MedioSenaValidada.mercadopago,
      canal: CanalSena.mostrador,
    );
    const sinSena = SenaValidada(
      monto: 0,
      medio: MedioSenaValidada.sinSena,
      canal: CanalSena.cliente,
    );

    expect(efectivo.legible, 'Efectivo (App)');
    expect(mercadopago.legible, 'Mercado Pago (Mostrador)');
    expect(sinSena.legible, 'Sin seña');
  });
}
