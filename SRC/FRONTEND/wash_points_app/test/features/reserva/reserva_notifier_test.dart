import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/features/reserva/domain/abridor_checkout.dart';
import 'package:wash_points_app/features/reserva/domain/reserva.dart';
import 'package:wash_points_app/features/reserva/presentation/reserva_notifier.dart';

import '../../soporte/abridor_checkout_falso.dart';
import '../../soporte/repositorio_reservas_falso.dart';

void main() {
  ProviderContainer contenedor(
    RepositorioReservasFalso repositorio,
    AbridorCheckout abridor,
  ) {
    final contenedor = ProviderContainer(
      overrides: <Override>[
        repositorioReservasProvider.overrideWithValue(repositorio),
        abridorCheckoutProvider.overrideWithValue(abridor),
      ],
    );
    addTearDown(contenedor.dispose);
    return contenedor;
  }

  Future<void> cargarSlots(ProviderContainer c) => c
      .read(slotsProvider.notifier)
      .cargar(
        ConsultaSlots(
          lavaderoId: 'lav-1',
          fecha: DateTime(2026, 10, 29),
          tipoLavadoId: 'tipo-1',
        ),
      );

  Future<void> confirmar(ProviderContainer c) => c
      .read(reservaProvider('lav-1').notifier)
      .confirmar(
        puestoId: 'puesto-1',
        tipoLavadoId: 'tipo-1',
        clienteId: 'cli-1',
        inicio: DateTime.utc(2026, 10, 29, 13),
      );

  test('crea la reserva y queda esperando el pago', () async {
    final repositorio = RepositorioReservasFalso();
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.esperandoPago);
    expect(estado.esperandoPago, isTrue);
    expect(
      repositorio.creaciones.single.inicio,
      DateTime.utc(2026, 10, 29, 13),
    );
  });

  test('si el alta devuelve un turno terminal no queda esperando el pago', () async {
    // El backend puede devolver un turno ya cerrado (por ejemplo, una reserva
    // que reutilizó). Sin `initPoint` no hay checkout posible: la fase tiene que
    // reflejar el estado del servidor, no asumir «falta pagar».
    final repositorio = RepositorioReservasFalso(
      creada: reservaDeEjemplo(
        estado: EstadoReserva.cancelada,
        initPoint: null,
      ),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.rechazada);
    expect(estado.esperandoPago, isFalse);
    expect(estado.reserva?.initPoint, isNull);
  });

  test('abrir el checkout no confirma el turno', () async {
    final repositorio = RepositorioReservasFalso();
    final abridor = AbridorCheckoutFalso();
    final c = contenedor(repositorio, abridor);

    await confirmar(c);
    final abierto = await c
        .read(reservaProvider('lav-1').notifier)
        .abrirCheckout();

    expect(abierto, isTrue);
    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.esperandoPago);
  });

  test('un checkout que no abre deja un mensaje', () async {
    final repositorio = RepositorioReservasFalso();
    final c = contenedor(repositorio, AbridorCheckoutFalso(abre: false));

    await confirmar(c);
    final abierto = await c
        .read(reservaProvider('lav-1').notifier)
        .abrirCheckout();

    expect(abierto, isFalse);
    expect(c.read(reservaProvider('lav-1')).mensaje, isNotNull);
  });

  test('verificar un turno confirmado lo muestra confirmado', () async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();

    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.confirmada);
  });

  test('un turno pendiente no confirma la reserva', () async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.pendientePago),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();

    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.esperandoPago);
  });

  test('la verificación conserva el enlace de pago del alta', () async {
    // `Turno.InitPoint` es [NotMapped] en el backend: la respuesta de
    // verificar-pago vuelve sin enlace. Sin conservarlo, «Pagar la seña» queda
    // sin URL apenas corre el primer sondeo.
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(initPoint: null),
    );
    final abridor = AbridorCheckoutFalso();
    final c = contenedor(repositorio, abridor);

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.esperandoPago);
    expect(estado.reserva!.initPoint, 'https://checkout.test/pref-1');

    final abierto = await c
        .read(reservaProvider('lav-1').notifier)
        .abrirCheckout();
    expect(abierto, isTrue);
    expect(abridor.urls, <String>['https://checkout.test/pref-1']);
  });

  test('un checkout que abre tarde no revierte el pago confirmado', () async {
    // Carrera real: el cliente toca «Pagar la seña», el sistema tarda en
    // abrir, y mientras tanto el sondeo confirma el pago. El resultado del
    // abridor no puede volver la fase a «esperando el pago».
    final abridor = _AbridorLento();
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(
        estado: EstadoReserva.confirmada,
        initPoint: null,
      ),
    );
    final c = contenedor(repositorio, abridor);

    await confirmar(c);

    // El abridor queda pendiente: el sistema todavía no respondió.
    final abriendo = c.read(reservaProvider('lav-1').notifier).abrirCheckout();

    // Mientras espera, el sondeo confirma el pago.
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();
    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.confirmada);

    // El checkout responde después y no retrocede el estado.
    abridor.terminar(true);
    expect(await abriendo, isTrue);

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.confirmada);
    expect(estado.reserva!.estado, EstadoReserva.confirmada);
  });

  test('un turno cancelado se muestra como rechazado', () async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.cancelada),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();

    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.rechazada);
  });

  test('un estado no_show se interpreta como terminal', () {
    expect(EstadoReserva.desdeValor('no_show'), EstadoReserva.noPresentado);
    expect(EstadoReserva.noPresentado.esTerminal, isTrue);
    expect(EstadoReserva.finalizada.esTerminal, isTrue);
    expect(EstadoReserva.cancelada.esTerminal, isTrue);
    expect(EstadoReserva.expirada.esTerminal, isTrue);
  });

  test('revalida y limpia el turno anterior cuando ya finalizó', () async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();
    repositorio.estadoTurno = reservaDeEjemplo(
      estado: EstadoReserva.finalizada,
    );

    await c.read(reservaProvider('lav-1').notifier).revalidarTurnoActivo();

    final estado = c.read(reservaProvider('lav-1'));
    expect(repositorio.consultas, ['turno-1']);
    expect(estado.fase, FaseReserva.seleccionando);
    expect(estado.reserva, isNull);
  });

  test(
    'un turno expirado vuelve al camino de rechazo (regresión slice-20)',
    () async {
      // Slice-20, T-223: el camino de expiración sigue terminando en rechazada
      // y no confirma ni abre comprobante.
      final repositorio = RepositorioReservasFalso(
        estadoTurno: reservaDeEjemplo(estado: EstadoReserva.expirada),
      );
      final c = contenedor(repositorio, AbridorCheckoutFalso());

      await confirmar(c);
      await c.read(reservaProvider('lav-1').notifier).verificarEstado();

      final estado = c.read(reservaProvider('lav-1'));
      expect(estado.fase, FaseReserva.rechazada);
      expect(estado.fase, isNot(FaseReserva.confirmada));
    },
  );

  test('un slot ocupado vuelve a la selección con su mensaje', () async {
    final repositorio = RepositorioReservasFalso(
      errorCrear: const ApiException(CodigoError.slotYaOcupado, estado: 409),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.seleccionando);
    expect(estado.mensaje, isNotNull);
    expect(estado.codigo, CodigoError.slotYaOcupado);
  });

  test('un 422 de regla temporal recarga la grilla de slots', () async {
    // CA-17.25: la reserva se rechaza antes de la pasarela y la pantalla
    // vuelve a pedir los slots, que ya no ofrecen el horario elegido.
    final repositorio = RepositorioReservasFalso(
      errorCrear: const ApiException(
        CodigoError.anticipacionInsuficiente,
        estado: 422,
      ),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await cargarSlots(c);
    expect(repositorio.slotsPedidos, hasLength(1));

    await confirmar(c);

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.seleccionando);
    expect(estado.codigo, CodigoError.anticipacionInsuficiente);
    expect(estado.mensaje, isNotNull);

    // La grilla se volvió a pedir con la misma consulta.
    expect(repositorio.slotsPedidos, hasLength(2));
    expect(repositorio.slotsPedidos.last.tipoLavadoId, 'tipo-1');
  });

  test('un error de red no recarga la grilla', () async {
    final repositorio = RepositorioReservasFalso(
      errorCrear: const ApiException(CodigoError.sinConexion),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await cargarSlots(c);
    await confirmar(c);

    expect(repositorio.slotsPedidos, hasLength(1));
  });

  test(
    'un 422 mercadopago_no_vinculado vuelve a la selección con su mensaje',
    () async {
      // Slice-20, CA-S20.13: sin cuenta de Mercado Pago vinculada el backend
      // rechaza antes de crear la preferencia; el flujo vuelve a la selección
      // (la grilla no cambia: no fue un problema del slot).
      final repositorio = RepositorioReservasFalso(
        errorCrear: const ApiException(
          CodigoError.mercadopagoNoVinculado,
          estado: 422,
        ),
      );
      final c = contenedor(repositorio, AbridorCheckoutFalso());

      await cargarSlots(c);
      await confirmar(c);

      final estado = c.read(reservaProvider('lav-1'));
      expect(estado.fase, FaseReserva.seleccionando);
      expect(estado.codigo, CodigoError.mercadopagoNoVinculado);
      expect(estado.mensaje, isNotNull);
      expect(repositorio.slotsPedidos, hasLength(1));
    },
  );

  test('reintentar vuelve al estado inicial', () async {
    final repositorio = RepositorioReservasFalso(
      errorCrear: const ApiException(CodigoError.slotYaOcupado, estado: 409),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    c.read(reservaProvider('lav-1').notifier).reintentar();

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.seleccionando);
    expect(estado.mensaje, isNull);
  });

  test(
    'verificar el pago pide la conciliación al backend, no la consulta',
    () async {
      // Slice-21 (D-21.19): la consulta de estado lee la base y nunca ve un pago
      // que el webhook no procesó; la verificación sí consulta a Mercado Pago.
      final repositorio = RepositorioReservasFalso(
        estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
      );
      final c = contenedor(repositorio, AbridorCheckoutFalso());

      await confirmar(c);
      await c.read(reservaProvider('lav-1').notifier).verificarEstado();

      expect(repositorio.verificaciones, <String>['turno-1']);
      expect(repositorio.consultas, isEmpty);
      expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.confirmada);
    },
  );

  test(
    'mientras verifica expone `verificando` y no lanza otra en paralelo',
    () async {
      final repositorio = RepositorioReservasFalso();
      final c = contenedor(repositorio, AbridorCheckoutFalso());

      await confirmar(c);

      final primera = c
          .read(reservaProvider('lav-1').notifier)
          .verificarEstado();
      expect(c.read(reservaProvider('lav-1')).verificando, isTrue);

      // Un segundo pedido (p. ej. el sondeo) no se encima al primero.
      await c.read(reservaProvider('lav-1').notifier).verificarEstado();
      expect(repositorio.verificaciones, hasLength(1));

      await primera;
      expect(c.read(reservaProvider('lav-1')).verificando, isFalse);
    },
  );

  test('el sondeo se detiene cuando el backend confirma el pago', () async {
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final c = ProviderContainer(
      overrides: <Override>[
        repositorioReservasProvider.overrideWithValue(repositorio),
        abridorCheckoutProvider.overrideWithValue(AbridorCheckoutFalso()),
        intervaloPollingPagoProvider.overrideWithValue(
          const Duration(milliseconds: 5),
        ),
      ],
    );
    addTearDown(c.dispose);

    await confirmar(c);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(repositorio.verificaciones, <String>['turno-1']);
    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.confirmada);

    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(repositorio.verificaciones, hasLength(1));
  });

  test('una verificación silenciosa no pinta el error de red', () async {
    // El sondeo corre cada 3 s: un corte de red no debe llenar la pantalla de
    // mensajes mientras el turno sigue esperando el pago.
    final repositorio = RepositorioReservasFalso(
      errorVerificar: const ApiException(CodigoError.sinConexion),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c
        .read(reservaProvider('lav-1').notifier)
        .verificarEstado(silencioso: true);

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.esperandoPago);
    expect(estado.mensaje, isNull);
    expect(estado.verificando, isFalse);
  });

  test('una verificación manual sí muestra el error', () async {
    final repositorio = RepositorioReservasFalso(
      errorVerificar: const ApiException(CodigoError.sinConexion),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).verificarEstado();

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.esperandoPago);
    expect(estado.mensaje, isNotNull);
    expect(estado.codigo, CodigoError.sinConexion);
  });

  test('abandonar limpia el estado y libera el turno impago', () async {
    // Slice-21 (D-21.20): volver atrás desde «Pagar la seña» no debe dejar el
    // puesto tomado ni forzar al cliente a volver al mismo checkout.
    final repositorio = RepositorioReservasFalso();
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.esperandoPago);

    await c.read(reservaProvider('lav-1').notifier).abandonar();

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.seleccionando);
    expect(estado.reserva, isNull);
    expect(repositorio.cancelaciones, <String>['turno-1']);
  });

  test('abandonar no cancela un turno que ya se pagó', () async {
    // RB-1: la verificación contra Mercado Pago manda. Si el cobro ya está
    // aprobado, el turno se conserva aunque el cliente haya vuelto atrás.
    final repositorio = RepositorioReservasFalso(
      estadoTurno: reservaDeEjemplo(estado: EstadoReserva.confirmada),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).abandonar();

    expect(repositorio.verificaciones, <String>['turno-1']);
    expect(repositorio.cancelaciones, isEmpty);
    expect(c.read(reservaProvider('lav-1')).fase, FaseReserva.seleccionando);
  });

  test('abandonar sin reserva no llama al backend', () async {
    final repositorio = RepositorioReservasFalso();
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await c.read(reservaProvider('lav-1').notifier).abandonar();

    expect(repositorio.verificaciones, isEmpty);
    expect(repositorio.cancelaciones, isEmpty);
  });

  test('abandonar no rompe si la liberación falla', () async {
    // Best-effort: el TTL del backend expira el turno impago igual, así que un
    // fallo de red al salir no puede dejar la pantalla bloqueada.
    final repositorio = RepositorioReservasFalso(
      errorVerificar: const ApiException(CodigoError.sinConexion),
    );
    final c = contenedor(repositorio, AbridorCheckoutFalso());

    await confirmar(c);
    await c.read(reservaProvider('lav-1').notifier).abandonar();

    final estado = c.read(reservaProvider('lav-1'));
    expect(estado.fase, FaseReserva.seleccionando);
    expect(estado.reserva, isNull);
    expect(repositorio.cancelaciones, isEmpty);
  });
}

/// Abridor que queda pendiente hasta que el test lo completa.
///
/// Simula la carrera entre abrir el checkout y una verificación que confirma el
/// pago mientras el sistema todavía no respondió.
class _AbridorLento implements AbridorCheckout {
  final Completer<bool> _completado = Completer<bool>();

  final List<String> urls = <String>[];

  @override
  Future<bool> abrir(String url) {
    urls.add(url);
    return _completado.future;
  }

  void terminar(bool abierto) => _completado.complete(abierto);
}
