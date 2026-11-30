import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/features/panel/domain/estado_turno_agenda.dart';
import 'package:wash_points_app/features/panel/domain/turno_espontaneo.dart';
import 'package:wash_points_app/features/panel/presentation/agenda/agenda_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/agenda/dialogo_espontanea.dart';
import 'package:wash_points_app/features/panel/presentation/lavadero_actual.dart';
import 'package:wash_points_app/features/reserva/domain/catalogo_lavadero.dart';
import 'package:wash_points_app/features/reserva/domain/grilla_slots.dart';
import 'package:wash_points_app/features/reserva/presentation/reserva_notifier.dart';

import '../../soporte/repositorio_agenda_falso.dart';
import '../../soporte/repositorio_reservas_falso.dart';

const ComprobanteEspontaneo _comprobante = ComprobanteEspontaneo(
  qr: 'QR-COMPROBANTE',
  codigo: 'ABC123',
);

const TurnoEspontaneo _pendiente = TurnoEspontaneo(
  id: 'turno-10',
  estado: EstadoTurnoAgenda.pendientePago,
  precioSena: 1000,
  initPoint: 'https://mp.example/checkout',
);

CatalogoLavadero _catalogo({double sena = 1000}) => CatalogoLavadero(
      puestos: const <PuestoResumen>[
        PuestoResumen(id: 'p1', nombre: 'Box 1'),
      ],
      tipos: <TipoLavadoResumen>[
        TipoLavadoResumen(
          id: 'tipo1',
          nombre: 'Completo',
          duracionMinutos: 40,
          precioTotal: 5000,
          precioSena: sena,
        ),
      ],
    );

Widget _app(
  RepositorioAgendaFalso agenda, {
  CatalogoLavadero? catalogo,
  Duration? sondeo,
  GrillaSlots? grilla,
}) =>
    ProviderScope(
      overrides: <Override>[
        repositorioAgendaProvider.overrideWithValue(agenda),
        repositorioReservasProvider.overrideWithValue(
          RepositorioReservasFalso(
            catalogo: catalogo ?? _catalogo(),
            grilla: grilla,
          ),
        ),
        lavaderoActualProvider.overrideWithValue('lavadero-5'),
        if (sondeo != null) sondeoEspontaneaProvider.overrideWithValue(sondeo),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const DialogoEspontanea(),
              ),
              child: const Text('abrir'),
            ),
          ),
        ),
      ),
    );

Future<void> _abrir(
  WidgetTester tester,
  RepositorioAgendaFalso agenda, {
  CatalogoLavadero? catalogo,
  Duration? sondeo,
  GrillaSlots? grilla,
}) async {
  await tester.pumpWidget(
    _app(agenda, catalogo: catalogo, sondeo: sondeo, grilla: grilla),
  );
  await tester.tap(find.text('abrir'));
  await tester.pumpAndSettle();
}

Future<void> _elegir(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('opcion_puesto_p1')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo1')));
  await tester.pumpAndSettle();
  // La grilla del fake sólo tiene libre el slot de las 10:00.
  await tester.tap(find.byKey(const ValueKey('opcion_horario_10:00')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('muestra los puestos y los tipos del catálogo', (tester) async {
    await _abrir(tester, RepositorioAgendaFalso());

    expect(find.byKey(const ValueKey('opcion_puesto_p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('opcion_tipo_tipo1')), findsOneWidget);
    expect(find.text('Box 1'), findsOneWidget);
    expect(find.text('Completo'), findsOneWidget);
  });

  testWidgets('sin horarios libres avisa y no registra', (tester) async {
    final agenda = RepositorioAgendaFalso();
    await _abrir(
      tester,
      agenda,
      grilla: grillaDeEjemplo(slots: const <SlotDisponible>[]),
    );

    await tester.tap(find.byKey(const ValueKey('opcion_puesto_p1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo1')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sin_horarios')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pumpAndSettle();

    expect(agenda.espontaneas, 0);
    expect(find.byKey(const ValueKey('mensaje_error')), findsOneWidget);
  });

  testWidgets('confirmar sin selección muestra el error y no cierra',
      (tester) async {
    final agenda = RepositorioAgendaFalso();
    await _abrir(tester, agenda);

    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('mensaje_error')), findsOneWidget);
    expect(find.byType(DialogoEspontanea), findsOneWidget);
    expect(agenda.espontaneas, 0);
  });

  testWidgets('un slot ocupado muestra el detalle y conserva la selección',
      (tester) async {
    final agenda = RepositorioAgendaFalso(
      errorAlRegistrarEspontanea: const ApiException(
        CodigoError.slotYaOcupado,
        estado: 409,
        detalle: 'El puesto ya está ocupado a las 09:30.',
      ),
    );
    await _abrir(tester, agenda);
    await _elegir(tester);

    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('mensaje_error')), findsOneWidget);
    expect(find.text('El puesto ya está ocupado a las 09:30.'), findsOneWidget);
    expect(find.byType(DialogoEspontanea), findsOneWidget);
    expect(
      find.byKey(const ValueKey('opcion_horario_10:00')),
      findsOneWidget,
      reason: 'el horario elegido sigue marcado para reintentar',
    );
  });

  testWidgets('un alta en efectivo muestra el comprobante y no cierra solo',
      (tester) async {
    final agenda = RepositorioAgendaFalso(comprobanteDevuelto: _comprobante);
    await _abrir(tester, agenda);
    await _elegir(tester);

    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pumpAndSettle();

    expect(agenda.espontaneas, 1);
    expect(agenda.espontaneasPedidas.single.puestoId, 'p1');
    expect(find.byType(DialogoEspontanea), findsOneWidget);
    expect(find.byKey(const ValueKey('qr_comprobante')), findsOneWidget);
    expect(find.byKey(const ValueKey('codigo_comprobante')), findsOneWidget);
    expect(find.text('ABC123'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('boton_cerrar_espontanea')));
    await tester.pumpAndSettle();

    expect(find.byType(DialogoEspontanea), findsNothing);
  });

  testWidgets('sin seña configurada no ofrece el cobro con Mercado Pago',
      (tester) async {
    await _abrir(tester, RepositorioAgendaFalso(), catalogo: _catalogo(sena: 0));
    await _elegir(tester);

    expect(find.byKey(const ValueKey('opcion_cobro_efectivo')), findsNothing);
    expect(find.byKey(const ValueKey('opcion_cobro_mercadopago')), findsNothing);
  });

  testWidgets(
      'con Mercado Pago muestra el QR de pago y el comprobante al acreditarse',
      (tester) async {
    final agenda = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoSondeo: EstadoTurnoAgenda.confirmado,
      comprobanteDevuelto: _comprobante,
    );
    await _abrir(
      tester,
      agenda,
      sondeo: const Duration(milliseconds: 10),
    );
    await _elegir(tester);

    expect(find.byKey(const ValueKey('opcion_cobro_mercadopago')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    expect(find.byKey(const ValueKey('qr_pago_sena')), findsOneWidget);
    expect(find.byKey(const ValueKey('estado_sena_pendiente')), findsOneWidget);

    // Un tick del sondeo consulta el estado y el webhook ya lo confirmó.
    await tester.pump(const Duration(milliseconds: 15));
    await tester.pumpAndSettle();

    expect(agenda.sondeos, greaterThanOrEqualTo(1));
    expect(find.byKey(const ValueKey('qr_pago_sena')), findsNothing);
    expect(find.byKey(const ValueKey('qr_comprobante')), findsOneWidget);
    expect(find.text('ABC123'), findsOneWidget);
  });
}
