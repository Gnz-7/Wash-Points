import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/core/tiempo_real/evento_tiempo_real.dart';
import 'package:wash_points_app/core/tiempo_real/tiempo_real_notifier.dart';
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
  Duration? conciliacion,
  int? maxConciliaciones,
  GrillaSlots? grilla,
  Stream<EventoTiempoReal>? eventos,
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
        if (conciliacion != null)
          intervaloConciliacionProvider.overrideWithValue(conciliacion),
        if (maxConciliaciones != null)
          maxConciliacionesProvider.overrideWithValue(maxConciliaciones),
        if (eventos != null)
          eventosTiempoRealProvider.overrideWithValue(eventos),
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
  Duration? conciliacion,
  int? maxConciliaciones,
  GrillaSlots? grilla,
  Stream<EventoTiempoReal>? eventos,
}) async {
  await tester.pumpWidget(
    _app(
      agenda,
      catalogo: catalogo,
      sondeo: sondeo,
      conciliacion: conciliacion,
      maxConciliaciones: maxConciliaciones,
      grilla: grilla,
      eventos: eventos,
    ),
  );
  await tester.tap(find.text('abrir'));
  await tester.pumpAndSettle();
}

/// Evento del hub, ya mapeado como lo entrega `ConectorSignalR`.
EventoTiempoReal _eventoAgenda(
  String turnoId, {
  String tipo = 'agenda_actualizada',
}) =>
    EventoTiempoReal(
      tipo: tipo,
      lavaderoId: 'lavadero-5',
      turnoId: turnoId,
      puestoId: 'p1',
      origen: 'espontanea',
      estado: 'confirmado',
      desdeUtc: DateTime.utc(2026, 10, 31, 10),
      hastaUtc: DateTime.utc(2026, 10, 31, 10, 40),
    );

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

  testWidgets('con el pago pendiente el botón Cancelar deshace el alta',
      (tester) async {
    final agenda = RepositorioAgendaFalso(espontaneaDevuelta: _pendiente);
    await _abrir(tester, agenda);
    await _elegir(tester);

    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pumpAndSettle();

    final cancelar = tester.widget<TextButton>(
      find.byKey(const ValueKey('boton_cancelar_espontanea')),
    );
    expect(cancelar.onPressed, isNotNull, reason: 'pendiente de pago');

    await tester.tap(find.byKey(const ValueKey('boton_cancelar_espontanea')));
    await tester.pumpAndSettle();

    expect(agenda.acciones, contains('cancelar:turno-10'));
    expect(find.byType(DialogoEspontanea), findsOneWidget);
    expect(
      find.byKey(const ValueKey('boton_confirmar_espontanea')),
      findsOneWidget,
      reason: 'vuelve al formulario sin cerrar el modal',
    );
    expect(find.byKey(const ValueKey('qr_pago_sena')), findsNothing);
  });

  testWidgets('con el turno ya cobrado el botón Cancelar queda deshabilitado',
      (tester) async {
    final agenda = RepositorioAgendaFalso(comprobanteDevuelto: _comprobante);
    await _abrir(tester, agenda);
    await _elegir(tester);

    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pumpAndSettle();

    final cancelar = tester.widget<TextButton>(
      find.byKey(const ValueKey('boton_cancelar_espontanea')),
    );
    expect(cancelar.onPressed, isNull, reason: 'ya hay seña cobrada');
    expect(find.byKey(const ValueKey('qr_comprobante')), findsOneWidget);
  });

  testWidgets('un evento de agenda adelanta el comprobante sin esperar el tick',
      (tester) async {
    final eventos = StreamController<EventoTiempoReal>.broadcast();
    addTearDown(eventos.close);

    final agenda = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoSondeo: EstadoTurnoAgenda.confirmado,
      comprobanteDevuelto: _comprobante,
    );
    await _abrir(
      tester,
      agenda,
      // Cinco minutos: si el comprobante aparece es por el evento, no por el
      // timer de respaldo.
      sondeo: const Duration(minutes: 5),
      eventos: eventos.stream,
    );
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    expect(find.byKey(const ValueKey('qr_pago_sena')), findsOneWidget);
    expect(agenda.sondeos, 0, reason: 'el período del sondeo todavía no venció');

    eventos.add(_eventoAgenda('turno-10'));
    await tester.pumpAndSettle();

    expect(agenda.sondeos, 1);
    expect(agenda.estadosConsultados.single, 'turno-10');
    expect(find.byKey(const ValueKey('qr_pago_sena')), findsNothing);
    expect(find.byKey(const ValueKey('qr_comprobante')), findsOneWidget);
  });

  testWidgets('ignora los eventos de otro turno y los de disponibilidad',
      (tester) async {
    final eventos = StreamController<EventoTiempoReal>.broadcast();
    addTearDown(eventos.close);

    final agenda = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoSondeo: EstadoTurnoAgenda.confirmado,
      comprobanteDevuelto: _comprobante,
    );
    await _abrir(
      tester,
      agenda,
      sondeo: const Duration(minutes: 5),
      eventos: eventos.stream,
    );
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    eventos.add(_eventoAgenda('otro-turno'));
    eventos.add(_eventoAgenda('turno-10', tipo: 'disponibilidad_actualizada'));
    await tester.pumpAndSettle();

    expect(agenda.sondeos, 0, reason: 'sólo adelanta la agenda del turno propio');
    expect(find.byKey(const ValueKey('qr_pago_sena')), findsOneWidget);

    // Cierra el diálogo para que el timer periódico no quede vivo.
    await tester.tap(find.byKey(const ValueKey('boton_cerrar_espontanea')));
    await tester.pumpAndSettle();
  });

  testWidgets('si confirmó sin comprobante, el sondeo sigue reintentando',
      (tester) async {
    final agenda = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoSondeo: EstadoTurnoAgenda.confirmado,
      // Sin comprobante: es el 404 que devuelve el endpoint si todavía no se
      // emitió. Antes el diálogo cortaba el sondeo acá y no reintentaba.
    );
    await _abrir(tester, agenda, sondeo: const Duration(milliseconds: 10));
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    // Un tick: el turno ya está confirmado pero el comprobante no llegó.
    await tester.pump(const Duration(milliseconds: 15));
    await tester.pump();

    final primerosSondeos = agenda.sondeos;
    expect(primerosSondeos, greaterThanOrEqualTo(1));
    expect(
      find.byKey(const ValueKey('comprobante_no_disponible')),
      findsOneWidget,
    );

    // El comprobante aparece recién en el servidor: el próximo tick lo trae.
    agenda.comprobanteDevuelto = _comprobante;
    await tester.pump(const Duration(milliseconds: 15));
    await tester.pump();

    expect(
      agenda.sondeos,
      greaterThan(primerosSondeos),
      reason: 'el sondeo no se corta mientras falte el QR',
    );
    expect(find.byKey(const ValueKey('qr_comprobante')), findsOneWidget);
  });

  testWidgets('Verificar pago ahora destraba el comprobante sin esperar el tick',
      (tester) async {
    final agenda = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoVerificado: EstadoTurnoAgenda.confirmado,
      comprobanteDevuelto: _comprobante,
    );
    await _abrir(
      tester,
      agenda,
      sondeo: const Duration(minutes: 5),
      conciliacion: const Duration(minutes: 5),
    );
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    final verificar = tester.widget<TextButton>(
      find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
    );
    expect(verificar.onPressed, isNotNull, reason: 'el pago sigue pendiente');

    await tester.ensureVisible(
      find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
    );
    await tester.pumpAndSettle();

    expect(agenda.conciliaciones, 1);
    expect(agenda.pagosVerificados, <String>['turno-10']);
    expect(
      agenda.sondeos,
      1,
      reason: 'el comprobante se pide recién después de conciliar',
    );
    expect(find.byKey(const ValueKey('qr_pago_sena')), findsNothing);
    expect(find.byKey(const ValueKey('qr_comprobante')), findsOneWidget);
  });

  testWidgets('si Mercado Pago no informa el pago, avisa y deja reintentar',
      (tester) async {
    final agenda = RepositorioAgendaFalso(espontaneaDevuelta: _pendiente);
    await _abrir(
      tester,
      agenda,
      sondeo: const Duration(minutes: 5),
      conciliacion: const Duration(minutes: 5),
    );
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    await tester.ensureVisible(
      find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
    );
    await tester.pumpAndSettle();

    expect(agenda.conciliaciones, 1);
    expect(find.byKey(const ValueKey('aviso_conciliacion')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('error_conciliacion')),
      findsNothing,
      reason: 'todavía no informó el pago no es un error',
    );
    expect(find.byKey(const ValueKey('qr_pago_sena')), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
          )
          .onPressed,
      isNotNull,
      reason: 'el operario puede volver a intentar',
    );

    // Cierra el diálogo para que los timers periódicos no queden vivos.
    await tester.tap(find.byKey(const ValueKey('boton_cerrar_espontanea')));
    await tester.pumpAndSettle();
  });

  testWidgets('la conciliación automática se corta en el tope de intentos',
      (tester) async {
    final agenda = RepositorioAgendaFalso(espontaneaDevuelta: _pendiente);
    await _abrir(
      tester,
      agenda,
      sondeo: const Duration(minutes: 5),
      conciliacion: const Duration(milliseconds: 10),
      maxConciliaciones: 2,
    );
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    await tester.pump(const Duration(milliseconds: 35));
    await tester.pump();

    expect(agenda.conciliaciones, 2);

    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();

    expect(
      agenda.conciliaciones,
      2,
      reason: 'el tope corta la conciliación automática',
    );
    expect(find.byKey(const ValueKey('aviso_conciliacion')), findsOneWidget);

    // Cierra el diálogo para que los timers periódicos no queden vivos.
    await tester.tap(find.byKey(const ValueKey('boton_cerrar_espontanea')));
    await tester.pumpAndSettle();
  });

  testWidgets('un 503 corta la conciliación automática y deja el botón',
      (tester) async {
    final agenda = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      errorAlVerificarPago: ApiException(
        CodigoError.pasarelaNoDisponible,
        estado: 503,
      ),
    );
    await _abrir(
      tester,
      agenda,
      sondeo: const Duration(minutes: 5),
      conciliacion: const Duration(milliseconds: 10),
    );
    await _elegir(tester);
    await tester.tap(find.byKey(const ValueKey('opcion_cobro_mercadopago')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_confirmar_espontanea')));
    await tester.pump();

    await tester.pump(const Duration(milliseconds: 15));
    await tester.pump();

    expect(agenda.conciliaciones, 1);
    expect(find.byKey(const ValueKey('error_conciliacion')), findsOneWidget);
    expect(find.byKey(const ValueKey('aviso_conciliacion')), findsNothing);

    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();

    expect(
      agenda.conciliaciones,
      1,
      reason: 'un fallo real no se reintenta solo',
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('boton_verificar_pago_espontanea')),
          )
          .onPressed,
      isNotNull,
      reason: 'el botón manual queda disponible',
    );

    // Cierra el diálogo para que el sondeo de respaldo no quede vivo.
    await tester.tap(find.byKey(const ValueKey('boton_cerrar_espontanea')));
    await tester.pumpAndSettle();
  });
}
