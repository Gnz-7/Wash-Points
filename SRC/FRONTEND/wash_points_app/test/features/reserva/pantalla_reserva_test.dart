import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/core/tiempo_real/evento_tiempo_real.dart';
import 'package:wash_points_app/core/tiempo_real/tiempo_real_notifier.dart';
import 'package:wash_points_app/features/reserva/domain/catalogo_lavadero.dart';
import 'package:wash_points_app/features/reserva/domain/grilla_slots.dart';
import 'package:wash_points_app/features/reserva/domain/reserva.dart';
import 'package:wash_points_app/features/reserva/presentation/pantalla_reserva.dart';
import 'package:wash_points_app/features/reserva/presentation/reserva_notifier.dart';

import '../../soporte/abridor_checkout_falso.dart';
import '../../soporte/canal_tiempo_real_falso.dart';
import '../../soporte/repositorio_reservas_falso.dart';

void main() {
  Widget app(
    RepositorioReservasFalso repositorio, {
    AbridorCheckoutFalso? abridor,
    Duration intervaloPolling = Duration.zero,
  }) => ProviderScope(
    overrides: <Override>[
      repositorioReservasProvider.overrideWithValue(repositorio),
      abridorCheckoutProvider.overrideWithValue(
        abridor ?? AbridorCheckoutFalso(),
      ),
      // Sin sondeo en los widget tests: un Timer periódico deja el test
      // pendiente al desmontar. Los tests que lo prueban lo bajan a mano.
      intervaloPollingPagoProvider.overrideWithValue(intervaloPolling),
    ],
    child: const MaterialApp(
      home: PantallaReserva(lavaderoId: 'lav-1', clienteId: 'cli-1'),
    ),
  );

  /// Igual que [app], pero con un GoRouter: los caminos que navegan al
  /// comprobante (slice-20, T-223) necesitan `context.push`. Devuelve el
  /// router para que los tests puedan navegar de vuelta.
  ({Widget pantalla, GoRouter router}) appConRouter(
    WidgetTester tester,
    RepositorioReservasFalso repositorio, {
    AbridorCheckoutFalso? abridor,
    Duration intervaloPolling = Duration.zero,
    CanalTiempoRealFalso? canal,
    Duration esperaRecargaSlots = const Duration(milliseconds: 500),
  }) {
    final router = GoRouter(
      initialLocation: '/reserva',
      routes: <RouteBase>[
        GoRoute(
          path: '/reserva',
          builder: (context, state) =>
              const PantallaReserva(lavaderoId: 'lav-1', clienteId: 'cli-1'),
        ),
        GoRoute(
          path: '/turnos/:id/comprobante',
          builder: (context, state) => Text(
            'comprobante ${state.pathParameters['id']}',
            key: const ValueKey('pantalla_comprobante_destino'),
          ),
        ),
        GoRoute(
          path: '/mis-turnos',
          builder: (context, state) => const Text(
            'mis turnos',
            key: ValueKey('pantalla_mis_turnos_destino'),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);

    return (
      pantalla: ProviderScope(
        overrides: <Override>[
          repositorioReservasProvider.overrideWithValue(repositorio),
          abridorCheckoutProvider.overrideWithValue(
            abridor ?? AbridorCheckoutFalso(),
          ),
          intervaloPollingPagoProvider.overrideWithValue(intervaloPolling),
          esperaReconexionProvider.overrideWithValue((_) => Duration.zero),
          esperaRecargaSlotsProvider.overrideWithValue(esperaRecargaSlots),
          if (canal != null) tokenTiempoRealProvider.overrideWithValue('token'),
          if (canal != null)
            canalTiempoRealProvider.overrideWithValue(() => canal),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
      router: router,
    );
  }

  /// Recorre el flujo del slice-17: servicio → fecha → slot → puesto.
  Future<void> elegirTodo(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_slot_1000')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_puesto_puesto-1')));
    await tester.pumpAndSettle();
  }

  /// Toca «Confirmar reserva» con el botón ya visible.
  ///
  /// La tarjeta creció con el resumen de precios y en el viewport por defecto
  /// (800×600) el botón queda debajo del borde. `ensureVisible` desplaza la
  /// lista pero el layout recién cambia en el frame siguiente: sin el
  /// `pumpAndSettle` el tap usa la geometría vieja (Offset(400, 637)) y no
  /// hace hit test.
  Future<void> tocarConfirmar(WidgetTester tester) async {
    final confirmar = find.byKey(const ValueKey('boton_confirmar_reserva'));
    await tester.ensureVisible(confirmar);
    await tester.pumpAndSettle();
    await tester.tap(confirmar);
  }

  testWidgets('muestra el catálogo y habilita confirmar al elegir todo', (
    tester,
  ) async {
    await tester.pumpWidget(app(RepositorioReservasFalso()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_reserva')), findsOneWidget);
    expect(find.byKey(const ValueKey('opcion_tipo_tipo-1')), findsOneWidget);

    final confirmar = find.byKey(const ValueKey('boton_confirmar_reserva'));
    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNull);

    await elegirTodo(tester);

    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNotNull);
  });

  testWidgets('la tarjeta muestra precio total, seña y saldo en el lavadero', (
    tester,
  ) async {
    await tester.pumpWidget(app(RepositorioReservasFalso()));
    await tester.pumpAndSettle();

    await elegirTodo(tester);

    // Fixture: total 15 000, seña 3 000, saldo 12 000 (catalogoDeEjemplo).
    final total = find.byKey(const ValueKey('importe_total'));
    await tester.ensureVisible(total);
    expect(
      find.descendant(of: total, matching: find.text('Precio total')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: total, matching: find.text('\$15000')),
      findsOneWidget,
    );

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('importe_sena')),
        matching: find.text('\$3000'),
      ),
      findsOneWidget,
    );

    final restante = find.byKey(const ValueKey('importe_restante'));
    await tester.ensureVisible(restante);
    expect(
      find.descendant(
        of: restante,
        matching: find.text('Saldo a pagar en el lavadero'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: restante, matching: find.text('\$12000')),
      findsOneWidget,
    );
  });

  testWidgets('el saldo en el lavadero nunca se muestra negativo', (
    tester,
  ) async {
    // El dominio sólo prohíbe importes negativos, no exige seña ≤ total: con
    // un catálogo incoherente el saldo se acota a cero en vez de restar.
    final repositorio = RepositorioReservasFalso(
      catalogo: const CatalogoLavadero(
        puestos: <PuestoResumen>[
          PuestoResumen(id: 'puesto-1', nombre: 'Puesto 1'),
        ],
        tipos: <TipoLavadoResumen>[
          TipoLavadoResumen(
            id: 'tipo-1',
            nombre: 'Lavado exterior',
            duracionMinutos: 30,
            precioTotal: 5000,
            precioSena: 6000,
          ),
        ],
      ),
    );

    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await elegirTodo(tester);

    final restante = find.byKey(const ValueKey('importe_restante'));
    await tester.ensureVisible(restante);
    expect(
      find.descendant(of: restante, matching: find.text('\$0')),
      findsOneWidget,
    );
  });

  testWidgets('sin puestos asignados muestra un aviso único en la grilla', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso(
      grilla: grillaDeEjemplo(
        slots: const <SlotDisponible>[
          SlotDisponible(
            inicio: '10:00',
            fin: '10:30',
            disponible: false,
            puestosLibres: 0,
            motivo: 'sin_puesto',
          ),
          SlotDisponible(
            inicio: '10:30',
            fin: '11:00',
            disponible: false,
            puestosLibres: 0,
            motivo: 'sin_puesto',
          ),
        ],
      ),
    );

    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sin_puesto_asignado')), findsOneWidget);
    expect(
      find.textContaining('Ningún puesto atiende este servicio'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('opcion_slot_1000')), findsNothing);
    expect(find.textContaining('Ocupado'), findsNothing);
  });

  testWidgets('al confirmar queda esperando el pago con su checkout', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso();
    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pumpAndSettle();

    expect(repositorio.creaciones, hasLength(1));
    final creacion = repositorio.creaciones.single;
    expect(creacion.puestoId, 'puesto-1');
    expect(creacion.tipoLavadoId, 'tipo-1');

    // CA-17.23: se envía el slot elegido, no `ahora + 1 h`.
    expect(creacion.inicio.hour, 10);
    expect(creacion.inicio.minute, 0);
    expect(creacion.inicio.day, DateTime.now().day);

    expect(find.byKey(const ValueKey('estado_esperando_pago')), findsOneWidget);
    expect(find.byKey(const ValueKey('boton_abrir_checkout')), findsOneWidget);
  });

  testWidgets('solo muestra confirmada cuando el backend lo confirma', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final destino = appConRouter(tester, repositorio);
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();

    await elegirTodo(tester);
    await tocarConfirmar(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('boton_verificar_pago')));
    await tester.pumpAndSettle();

    // Slice-20 (CA-S20.17): la confirmación del backend abre el comprobante.
    expect(
      find.byKey(const ValueKey('pantalla_comprobante_destino')),
      findsOneWidget,
    );
  });

  testWidgets(
    'un turno cancelado se muestra como rechazado y permite reintentar',
    (tester) async {
      final repositorio = RepositorioReservasFalso(
        estadoTurno: reservaDeEjemplo(estado: EstadoReserva.cancelada),
      );
      await tester.pumpWidget(app(repositorio));
      await tester.pumpAndSettle();

      await elegirTodo(tester);
      await tocarConfirmar(tester);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('boton_verificar_pago')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('estado_rechazada')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('boton_reintentar')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('opcion_tipo_tipo-1')), findsOneWidget);
    },
  );

  testWidgets('solo ofrece los puestos que atienden el servicio elegido', (
    tester,
  ) async {
    // CA-17.24: el puesto 2 sólo atiende `tipo-2`, así que no aparece al
    // elegir `tipo-1`; el servidor decide igual la compatibilidad real.
    final catalogo = CatalogoLavadero(
      puestos: const <PuestoResumen>[
        PuestoResumen(id: 'puesto-1', nombre: 'Puesto 1'),
        PuestoResumen(
          id: 'puesto-2',
          nombre: 'Puesto 2',
          tiposLavadoIds: <String>['tipo-2'],
        ),
      ],
      tipos: catalogoDeEjemplo().tipos,
    );

    await tester.pumpWidget(app(RepositorioReservasFalso(catalogo: catalogo)));
    await tester.pumpAndSettle();

    await elegirTodo(tester);

    expect(
      find.byKey(const ValueKey('opcion_puesto_puesto-1')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('opcion_puesto_puesto-2')), findsNothing);
  });

  testWidgets('deshabilita el puesto tomado y deja elegir el libre', (
    tester,
  ) async {
    // El horario sigue disponible porque queda un puesto, pero el chip del
    // puesto con turno solapado (online o espontáneo) no se puede elegir.
    final catalogo = CatalogoLavadero(
      puestos: const <PuestoResumen>[
        PuestoResumen(id: 'puesto-1', nombre: 'Puesto 1'),
        PuestoResumen(id: 'puesto-2', nombre: 'Puesto 2'),
      ],
      tipos: catalogoDeEjemplo().tipos,
    );
    final repositorio = RepositorioReservasFalso(
      catalogo: catalogo,
      grilla: grillaDeEjemplo(
        slots: const <SlotDisponible>[
          SlotDisponible(
            inicio: '10:00',
            fin: '10:30',
            disponible: true,
            puestosLibres: 1,
            puestosOcupados: <String>['puesto-1'],
          ),
        ],
      ),
    );

    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opcion_slot_1000')));
    await tester.pumpAndSettle();

    final ocupado = find.byKey(const ValueKey('opcion_puesto_puesto-1'));
    await tester.ensureVisible(ocupado);
    await tester.pumpAndSettle();

    expect(find.text('Puesto 1 · Ocupado'), findsOneWidget);
    expect(tester.widget<ChoiceChip>(ocupado).onSelected, isNull);

    final libre = find.byKey(const ValueKey('opcion_puesto_puesto-2'));
    expect(tester.widget<ChoiceChip>(libre).onSelected, isNotNull);

    final confirmar = find.byKey(const ValueKey('boton_confirmar_reserva'));
    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNull);

    await tester.ensureVisible(libre);
    await tester.pumpAndSettle();
    await tester.tap(libre);
    await tester.pumpAndSettle();

    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNotNull);
  });

  testWidgets('cambiar a un horario donde el puesto quedó tomado limpia la '
      'elección', (tester) async {
    final catalogo = CatalogoLavadero(
      puestos: const <PuestoResumen>[
        PuestoResumen(id: 'puesto-1', nombre: 'Puesto 1'),
        PuestoResumen(id: 'puesto-2', nombre: 'Puesto 2'),
      ],
      tipos: catalogoDeEjemplo().tipos,
    );
    final repositorio = RepositorioReservasFalso(
      catalogo: catalogo,
      grilla: grillaDeEjemplo(
        slots: const <SlotDisponible>[
          SlotDisponible(
            inicio: '10:00',
            fin: '10:30',
            disponible: true,
            puestosLibres: 2,
          ),
          SlotDisponible(
            inicio: '10:30',
            fin: '11:00',
            disponible: true,
            puestosLibres: 1,
            puestosOcupados: <String>['puesto-1'],
          ),
        ],
      ),
    );

    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_slot_1000')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opcion_puesto_puesto-1')));
    await tester.pumpAndSettle();

    final confirmar = find.byKey(const ValueKey('boton_confirmar_reserva'));
    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNotNull);

    await tester.ensureVisible(
      find.byKey(const ValueKey('opcion_slot_1030')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opcion_slot_1030')));
    await tester.pumpAndSettle();

    final ocupado = find.byKey(const ValueKey('opcion_puesto_puesto-1'));
    await tester.ensureVisible(ocupado);
    await tester.pumpAndSettle();

    expect(find.text('Puesto 1 · Ocupado'), findsOneWidget);
    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNull);
  });

  testWidgets('un evento de ocupación recarga la grilla y marca el puesto '
      'tomado', (tester) async {
    // El turno espontáneo se crea en otra pantalla: la grilla que tenía la
    // pantalla queda vieja. El evento del hub debe disparar un nuevo `/slots` y
    // soltar el puesto elegido para no llegar al 409.
    final canal = CanalTiempoRealFalso();
    final catalogo = CatalogoLavadero(
      puestos: const <PuestoResumen>[
        PuestoResumen(id: 'puesto-1', nombre: 'Puesto 1'),
        PuestoResumen(id: 'puesto-2', nombre: 'Puesto 2'),
      ],
      tipos: catalogoDeEjemplo().tipos,
    );
    final repositorio = RepositorioReservasFalso(
      catalogo: catalogo,
      grilla: grillaDeEjemplo(
        slots: const <SlotDisponible>[
          SlotDisponible(
            inicio: '10:00',
            fin: '10:30',
            disponible: true,
            puestosLibres: 2,
          ),
        ],
      ),
    );

    final destino = appConRouter(
      tester,
      repositorio,
      canal: canal,
      esperaRecargaSlots: Duration.zero,
    );
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opcion_slot_1000')));
    await tester.pumpAndSettle();

    final puesto1 = find.byKey(const ValueKey('opcion_puesto_puesto-1'));
    await tester.ensureVisible(puesto1);
    await tester.pumpAndSettle();
    await tester.tap(puesto1);
    await tester.pumpAndSettle();

    final confirmar = find.byKey(const ValueKey('boton_confirmar_reserva'));
    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNotNull);

    // La grilla vigente ya trae el puesto tomado. El id llega con mayúsculas y
    // espacios a propósito: la comparación es normalizada.
    repositorio.grilla = grillaDeEjemplo(
      slots: const <SlotDisponible>[
        SlotDisponible(
          inicio: '10:00',
          fin: '10:30',
          disponible: true,
          puestosLibres: 1,
          puestosOcupados: <String>[' PUESTO-1 '],
        ),
      ],
    );

    canal.emitir(
      EventoTiempoReal(
        tipo: 'disponibilidad_actualizada',
        lavaderoId: 'lav-1',
        turnoId: 'turno-otro',
        puestoId: 'puesto-1',
        origen: 'espontanea',
        estado: 'confirmado',
        desdeUtc: DateTime.utc(2026, 10, 29, 13),
        hastaUtc: DateTime.utc(2026, 10, 29, 13, 30),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();

    expect(repositorio.slotsPedidos, hasLength(2));
    expect(find.text('Puesto 1 · Ocupado'), findsOneWidget);
    expect(tester.widget<ChoiceChip>(puesto1).onSelected, isNull);
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey('opcion_puesto_puesto-2')),
          )
          .onSelected,
      isNotNull,
    );

    await tester.ensureVisible(confirmar);
    expect(tester.widget<FilledButton>(confirmar).onPressed, isNull);
  });

  testWidgets('un evento de otro lavadero no recarga la grilla', (
    tester,
  ) async {
    final canal = CanalTiempoRealFalso();
    final catalogo = CatalogoLavadero(
      puestos: const <PuestoResumen>[
        PuestoResumen(id: 'puesto-1', nombre: 'Puesto 1'),
        PuestoResumen(id: 'puesto-2', nombre: 'Puesto 2'),
      ],
      tipos: catalogoDeEjemplo().tipos,
    );
    final repositorio = RepositorioReservasFalso(
      catalogo: catalogo,
      grilla: grillaDeEjemplo(
        slots: const <SlotDisponible>[
          SlotDisponible(
            inicio: '10:00',
            fin: '10:30',
            disponible: true,
            puestosLibres: 2,
          ),
        ],
      ),
    );

    final destino = appConRouter(
      tester,
      repositorio,
      canal: canal,
      esperaRecargaSlots: Duration.zero,
    );
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opcion_slot_1000')));
    await tester.pumpAndSettle();

    final pedidos = repositorio.slotsPedidos.length;

    canal.emitir(
      EventoTiempoReal(
        tipo: 'disponibilidad_actualizada',
        lavaderoId: 'lav-otro',
        turnoId: 'turno-otro',
        puestoId: 'puesto-1',
        origen: 'espontanea',
        estado: 'confirmado',
        desdeUtc: DateTime.utc(2026, 10, 29, 13),
        hastaUtc: DateTime.utc(2026, 10, 29, 13, 30),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    expect(repositorio.slotsPedidos, hasLength(pedidos));
    expect(find.text('Puesto 1 · Ocupado'), findsNothing);
  });

  testWidgets('un día sin atención muestra que el lavadero está cerrado', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso(
      grilla: grillaDeEjemplo(abierto: false),
    );
    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('grilla_cerrada')), findsOneWidget);
  });

  testWidgets('al confirmarse la reserva abre el comprobante una sola vez', (
    tester,
  ) async {
    // Slice-20, T-223 (CA-S20.17): cuando verificarEstado pasa el flujo a
    // `confirmada`, la pantalla empuja el comprobante automáticamente, sin
    // tocar de nuevo el botón. El push no se repite en verificaciones extra
    // ni en re-render: una sola vez por confirmación.
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final destino = appConRouter(tester, repositorio);
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();

    await elegirTodo(tester);
    await tocarConfirmar(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('boton_verificar_pago')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('pantalla_comprobante_destino')),
      findsOneWidget,
    );

    // Volver: sin nueva transición a confirmada, el comprobante no se abre
    // solo otra vez; el botón manual `boton_ver_comprobante` sigue ahí.
    destino.router.go('/reserva');
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('pantalla_comprobante_destino')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('boton_ver_comprobante')), findsOneWidget);
  });

  testWidgets('un rechazo del servidor se muestra con su mensaje', (
    tester,
  ) async {
    // CA-17.25: el 422 del servidor se pinta y la grilla se recarga.
    final repositorio = RepositorioReservasFalso(
      errorCrear: const ApiException(
        CodigoError.anticipacionInsuficiente,
        estado: 422,
      ),
    );
    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await elegirTodo(tester);
    await tocarConfirmar(tester);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('mensaje_error')), findsOneWidget);
    expect(repositorio.slotsPedidos, hasLength(2));
  });

  testWidgets('una grilla que no se puede cargar se puede reintentar', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso(
      errorSlots: const ApiException(CodigoError.sinConexion),
    );
    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('grilla_error')), findsOneWidget);

    repositorio.errorSlots = null;
    await tester.tap(find.byKey(const ValueKey('boton_reintentar_grilla')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('opcion_slot_1000')), findsOneWidget);
  });

  testWidgets('un slot ocupado se muestra deshabilitado con su motivo', (
    tester,
  ) async {
    await tester.pumpWidget(app(RepositorioReservasFalso()));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    final ocupado = tester.widget<ChoiceChip>(
      find.byKey(const ValueKey('opcion_slot_1030')),
    );
    expect(ocupado.onSelected, isNull);
    expect(find.text('10:30 · Ocupado'), findsOneWidget);
  });

  testWidgets('los slots se piden con la fecha y el tipo elegidos', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso();
    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('opcion_tipo_tipo-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hoy'));
    await tester.pumpAndSettle();

    expect(repositorio.slotsPedidos, hasLength(1));
    final pedido = repositorio.slotsPedidos.single;
    expect(pedido.lavaderoId, 'lav-1');
    expect(pedido.tipoLavadoId, 'tipo-1');
    expect(pedido.fecha.day, DateTime.now().day);
  });

  testWidgets('sin grilla cargada el catálogo se muestra igual', (
    tester,
  ) async {
    await tester.pumpWidget(app(RepositorioReservasFalso()));
    await tester.pumpAndSettle();

    // Antes de elegir fecha no se pide ninguna grilla.
    expect(find.byKey(const ValueKey('grilla_cargando')), findsNothing);
    expect(find.byKey(const ValueKey('opcion_tipo_tipo-1')), findsOneWidget);
  });

  /// Confirma una reserva y deja la pantalla en «esperando el pago».
  Future<void> llegarAEsperandoPago(
    WidgetTester tester,
    RepositorioReservasFalso repositorio,
  ) async {
    await tester.pumpWidget(app(repositorio));
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'mientras espera el pago avisa que la pantalla se actualiza sola',
    (tester) async {
      // Slice-21 (D-21.19): el cliente no debe volver a pagar ni quedar
      // esperando un botón; se le dice que el pago se detecta automáticamente.
      await llegarAEsperandoPago(tester, RepositorioReservasFalso());

      expect(
        find.byKey(const ValueKey('aviso_pago_automatico')),
        findsOneWidget,
      );
      expect(find.textContaining('se actualiza sola'), findsOneWidget);
    },
  );

  testWidgets('al volver a la app verifica el pago sin tocar el botón', (
    tester,
  ) async {
    final repositorio = RepositorioReservasFalso();
    await llegarAEsperandoPago(tester, repositorio);
    expect(repositorio.verificaciones, isEmpty);

    // Volver de la pestaña de Mercado Pago dispara `resumed`.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(repositorio.verificaciones, <String>['turno-1']);
  });

  testWidgets('el sondeo confirma el pago y abre el comprobante', (
    tester,
  ) async {
    // Con un intervalo corto el sondeo corre dentro del test: la pantalla
    // pasa a confirmada sin que el cliente toque «Ya pagué, verificar».
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final destino = appConRouter(
      tester,
      repositorio,
      intervaloPolling: const Duration(milliseconds: 10),
    );
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    await tester.pumpAndSettle();

    expect(repositorio.verificaciones, isNotEmpty);
    expect(
      find.byKey(const ValueKey('pantalla_comprobante_destino')),
      findsOneWidget,
    );
  });

  testWidgets('el sondeo no borra el enlace y «Pagar la seña» sigue abriendo', (
    tester,
  ) async {
    // Regresión: la verificación devuelve la reserva sin `initPoint` (el
    // backend no lo persiste), así que el sondeo no puede pisar el enlace que
    // trajo el alta o el botón queda muerto a los pocos segundos.
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(initPoint: null),
    );
    final abridor = AbridorCheckoutFalso();

    await tester.pumpWidget(
      app(
        repositorio,
        abridor: abridor,
        intervaloPolling: const Duration(milliseconds: 10),
      ),
    );
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);

    // Sin pumpAndSettle: con el turno pendiente el sondeo nunca se detiene y
    // seguiría agendando frames.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    await tester.pump(const Duration(milliseconds: 30));

    expect(repositorio.verificaciones, isNotEmpty);

    final abrir = find.byKey(const ValueKey('boton_abrir_checkout'));
    await tester.ensureVisible(abrir);
    await tester.tap(abrir);
    await tester.pump();

    expect(abridor.urls, <String>['https://checkout.test/pref-1']);
  });

  testWidgets('un evento terminal libera la pantalla para otra reserva', (
    tester,
  ) async {
    final canal = CanalTiempoRealFalso();
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final destino = appConRouter(tester, repositorio, canal: canal);
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('boton_verificar_pago')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('pantalla_comprobante_destino')),
      findsOneWidget,
    );

    repositorio.estadoTurno = reservaDeEjemplo(
      estado: EstadoReserva.finalizada,
    );
    canal.emitir(
      EventoTiempoReal(
        tipo: 'disponibilidad_actualizada',
        lavaderoId: 'lav-1',
        turnoId: 'turno-1',
        puestoId: 'puesto-1',
        origen: 'app',
        estado: 'finalizado',
        desdeUtc: DateTime.utc(2026, 10, 29, 13),
        hastaUtc: DateTime.utc(2026, 10, 29, 13, 30),
      ),
    );
    await tester.pumpAndSettle();

    destino.router.pop();
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('boton_confirmar_reserva')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('estado_confirmada')), findsNothing);
  });

  testWidgets('la vista confirmada ofrece ir a mis turnos', (tester) async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final destino = appConRouter(tester, repositorio);
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('boton_verificar_pago')));
    await tester.pumpAndSettle();

    // El comprobante se abre solo; se vuelve para usar el botón nuevo.
    destino.router.go('/reserva');
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('boton_reservar_otro_turno')),
      findsOneWidget,
    );
    final misTurnos = find.byKey(const ValueKey('boton_mis_turnos'));
    await tester.ensureVisible(misTurnos);
    await tester.tap(misTurnos);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('pantalla_mis_turnos_destino')),
      findsOneWidget,
    );
  });

  testWidgets('salir de «Pagar la seña» libera el turno y reinicia la reserva', (
    tester,
  ) async {
    // Slice-21 (D-21.20): volver atrás (AppBar, sistema o navegador) desmonta
    // la pantalla; el intento impago se cancela y al volver se empieza de cero
    // en vez de caer otra vez en el mismo checkout.
    final repositorio = RepositorioReservasFalso();
    final destino = appConRouter(tester, repositorio);
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('estado_esperando_pago')),
      findsOneWidget,
    );

    // Salir de la pantalla dispara `dispose` → abandono del intento.
    destino.router.go('/mis-turnos');
    await tester.pumpAndSettle();

    expect(repositorio.cancelaciones, <String>['turno-1']);

    destino.router.go('/reserva');
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('estado_esperando_pago')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('boton_confirmar_reserva')),
      findsOneWidget,
    );
  });

  testWidgets('salir no cancela el turno si el pago ya se aprobó', (
    tester,
  ) async {
    // RB-1: la verificación contra Mercado Pago manda; un cobro aprobado no se
    // pierde porque el cliente haya vuelto atrás.
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final destino = appConRouter(tester, repositorio);
    await tester.pumpWidget(destino.pantalla);
    await tester.pumpAndSettle();
    await elegirTodo(tester);

    await tocarConfirmar(tester);
    await tester.pumpAndSettle();

    destino.router.go('/mis-turnos');
    await tester.pumpAndSettle();

    expect(repositorio.verificaciones, <String>['turno-1']);
    expect(repositorio.cancelaciones, isEmpty);
  });
}
