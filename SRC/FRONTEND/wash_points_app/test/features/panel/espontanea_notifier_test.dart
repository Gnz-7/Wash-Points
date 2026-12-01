import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/features/panel/domain/cobro_sena.dart';
import 'package:wash_points_app/features/panel/domain/estado_turno_agenda.dart';
import 'package:wash_points_app/features/panel/domain/turno_agenda.dart';
import 'package:wash_points_app/features/panel/domain/turno_espontaneo.dart';
import 'package:wash_points_app/features/panel/presentation/agenda/agenda_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/agenda/espontanea_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/lavadero_actual.dart';
import 'package:wash_points_app/features/reserva/presentation/reserva_notifier.dart';

import '../../soporte/repositorio_agenda_falso.dart';
import '../../soporte/repositorio_reservas_falso.dart';

TurnoAgenda _turno() => TurnoAgenda(
      turnoId: 't1',
      puestoId: 'p1',
      puesto: 'Box 1',
      tipoLavado: 'Completo',
      origen: OrigenTurno.app,
      estado: EstadoTurnoAgenda.confirmado,
      desde: DateTime(2026, 10, 31, 9),
      hasta: DateTime(2026, 10, 31, 9, 40),
    );

const TurnoEspontaneo _pendiente = TurnoEspontaneo(
  id: 'turno-10',
  estado: EstadoTurnoAgenda.pendientePago,
  precioSena: 1000,
  initPoint: 'https://mp.example/checkout',
);

ProviderContainer _contenedor(
  RepositorioAgendaFalso repositorio, {
  RepositorioReservasFalso? reservas,
}) {
  final contenedor = ProviderContainer(
    overrides: <Override>[
      repositorioAgendaProvider.overrideWithValue(repositorio),
      repositorioReservasProvider.overrideWithValue(
        reservas ?? RepositorioReservasFalso(),
      ),
      lavaderoActualProvider.overrideWithValue('lavadero-5'),
    ],
  );
  addTearDown(contenedor.dispose);

  return contenedor;
}

void main() {
  test('arranca sin selección y cobrando en efectivo', () {
    final contenedor = _contenedor(RepositorioAgendaFalso());

    final estado = contenedor.read(espontaneaProvider);

    expect(estado.puestoId, isNull);
    expect(estado.tipoLavadoId, isNull);
    expect(estado.inicio, isNull);
    expect(estado.cobro, CobroSena.efectivo);
    expect(estado.completo, isFalse);
    expect(estado.turno, isNull);
  });

  test('elegir puesto, tipo, hora y cobro arma la selección', () {
    final contenedor = _contenedor(RepositorioAgendaFalso());
    final notifier = contenedor.read(espontaneaProvider.notifier);

    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);

    final estado = contenedor.read(espontaneaProvider);

    expect(estado.puestoId, 'p1');
    expect(estado.tipoLavadoId, 'tipo1');
    expect(estado.inicio, DateTime(2026, 10, 31, 9, 30));
    expect(estado.cobro, CobroSena.mercadopago);
    expect(estado.completo, isTrue);
  });

  test('cargar los horarios deja sólo los disponibles del puesto', () async {
    final reservas = RepositorioReservasFalso();
    final contenedor = _contenedor(RepositorioAgendaFalso(), reservas: reservas);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');

    await notifier.cargarHorarios(
      lavaderoId: 'lavadero-5',
      fecha: DateTime(2026, 10, 29),
    );

    final estado = contenedor.read(espontaneaProvider);
    expect(estado.cargandoHorarios, isFalse);
    expect(estado.errorHorarios, isNull);
    expect(
      estado.horarios.map((slot) => slot.inicio).toList(),
      <String>['10:00'],
      reason: 'los slots ocupados no se ofrecen',
    );
    expect(reservas.slotsPedidos.single.lavaderoId, 'lavadero-5');
    expect(reservas.slotsPedidos.single.tipoLavadoId, 'tipo1');
    expect(reservas.slotsPedidos.single.puestoId, 'p1');
  });

  test('cambiar el tipo limpia el horario y la grilla anterior', () async {
    final contenedor = _contenedor(RepositorioAgendaFalso());
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    await notifier.cargarHorarios(
      lavaderoId: 'lavadero-5',
      fecha: DateTime(2026, 10, 29),
    );
    notifier.cambiarInicio(DateTime(2026, 10, 29, 10));

    notifier.seleccionarTipo('tipo2');

    final estado = contenedor.read(espontaneaProvider);
    expect(estado.inicio, isNull);
    expect(estado.horarios, isEmpty);
    expect(estado.completo, isFalse);
  });

  test('un fallo de la grilla no borra la selección', () async {
    final reservas = RepositorioReservasFalso(
      errorSlots: const ApiException(CodigoError.sinConexion),
    );
    final contenedor = _contenedor(RepositorioAgendaFalso(), reservas: reservas);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');

    await notifier.cargarHorarios(
      lavaderoId: 'lavadero-5',
      fecha: DateTime(2026, 10, 29),
    );

    final estado = contenedor.read(espontaneaProvider);
    expect(estado.cargandoHorarios, isFalse);
    expect(estado.errorHorarios, isNotNull);
    expect(estado.horarios, isEmpty);
    expect(estado.puestoId, 'p1');
    expect(estado.tipoLavadoId, 'tipo1');
  });

  test('sin tipo elegido no se consulta la grilla', () async {
    final reservas = RepositorioReservasFalso();
    final contenedor = _contenedor(RepositorioAgendaFalso(), reservas: reservas);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');

    await notifier.cargarHorarios(
      lavaderoId: 'lavadero-5',
      fecha: DateTime(2026, 10, 29),
    );

    expect(reservas.slotsPedidos, isEmpty);
    expect(contenedor.read(espontaneaProvider).horarios, isEmpty);
  });

  test('sin selección completa no se llama al repositorio', () async {
    final repositorio = RepositorioAgendaFalso();
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');

    final registrado = await notifier.registrar();

    expect(registrado, isFalse);
    expect(repositorio.espontaneas, 0);
    expect(contenedor.read(espontaneaProvider).errorAccion, isNotNull);
  });

  test('un alta en efectivo refresca la agenda y deja el comprobante', () async {
    final repositorio = RepositorioAgendaFalso(
      turnos: <TurnoAgenda>[_turno()],
      comprobanteDevuelto: const ComprobanteEspontaneo(
        qr: 'QR-COMPROBANTE',
        codigo: 'ABC123',
      ),
    );
    final contenedor = _contenedor(repositorio);
    await contenedor.read(agendaProvider.future);
    final antes = repositorio.listadas;

    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));

    final registrado = await notifier.registrar();

    expect(registrado, isTrue);
    expect(repositorio.espontaneasPedidas.single.puestoId, 'p1');
    expect(repositorio.espontaneasPedidas.single.tipoLavadoId, 'tipo1');
    expect(
      repositorio.espontaneasPedidas.single.inicio,
      DateTime(2026, 10, 31, 9, 30),
    );
    expect(repositorio.espontaneasPedidas.single.cobro, CobroSena.efectivo);
    expect(
      repositorio.listadas,
      greaterThan(antes),
      reason: 'la agenda se refresca para mostrar el turno espontáneo',
    );

    final estado = contenedor.read(espontaneaProvider);
    expect(estado.listo, isTrue);
    expect(estado.esperandoPago, isFalse);
    expect(estado.qr, 'QR-COMPROBANTE');
    expect(estado.codigo, 'ABC123');
  });

  test('el cobro con Mercado Pago deja el turno pendiente y con initPoint',
      () async {
    final repositorio = RepositorioAgendaFalso(espontaneaDevuelta: _pendiente);
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);

    await notifier.registrar();

    final estado = contenedor.read(espontaneaProvider);
    expect(repositorio.espontaneasPedidas.single.cobro, CobroSena.mercadopago);
    expect(estado.esperandoPago, isTrue);
    expect(estado.listo, isFalse);
    expect(estado.turno?.initPoint, 'https://mp.example/checkout');
    expect(estado.qr, isNull);
  });

  test('cuando el pago se acredita, el sondeo trae el comprobante', () async {
    final repositorio = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoSondeo: EstadoTurnoAgenda.confirmado,
      comprobanteDevuelto: const ComprobanteEspontaneo(
        qr: 'QR-COMPROBANTE',
        codigo: 'ABC123',
      ),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    await notifier.verificarSena();

    final estado = contenedor.read(espontaneaProvider);
    expect(repositorio.sondeos, 1);
    expect(repositorio.estadosConsultados.single, 'turno-10');
    expect(estado.esperandoPago, isFalse);
    expect(estado.listo, isTrue);
    expect(estado.qr, 'QR-COMPROBANTE');
    expect(estado.codigo, 'ABC123');
  });

  test('un sondeo fallido conserva el turno pendiente sin romper el diálogo',
      () async {
    final repositorio = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      errorAlConsultarEstado: const ApiException(CodigoError.sinConexion),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    await notifier.verificarSena();

    final estado = contenedor.read(espontaneaProvider);
    expect(estado.esperandoPago, isTrue);
    expect(estado.turno?.id, 'turno-10');
    expect(estado.verificando, isFalse);
  });

  test('un slot ocupado conserva la selección y muestra el detalle',
      () async {
    final repositorio = RepositorioAgendaFalso(
      errorAlRegistrarEspontanea: const ApiException(
        CodigoError.slotYaOcupado,
        estado: 409,
        detalle: 'El puesto ya está ocupado a las 09:30.',
      ),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));

    final registrado = await notifier.registrar();

    final estado = contenedor.read(espontaneaProvider);
    expect(registrado, isFalse);
    expect(estado.errorAccion, isNotNull);
    expect(estado.detalleAccion, 'El puesto ya está ocupado a las 09:30.');
    expect(estado.puestoId, 'p1', reason: 'la selección previa no se pierde');
    expect(estado.tipoLavadoId, 'tipo1');
    expect(estado.turno, isNull);
  });

  test('reiniciar limpia la selección y el error', () async {
    final repositorio = RepositorioAgendaFalso(
      errorAlRegistrarEspontanea: const ApiException(CodigoError.slotYaOcupado),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    await notifier.registrar();

    notifier.reiniciar();

    final estado = contenedor.read(espontaneaProvider);
    expect(estado.puestoId, isNull);
    expect(estado.errorAccion, isNull);
    expect(estado.detalleAccion, isNull);
    expect(estado.turno, isNull);
  });

  test('cancelar un turno pendiente de pago lo deja cancelado y libre', () async {
    final repositorio = RepositorioAgendaFalso(espontaneaDevuelta: _pendiente);
    final contenedor = _contenedor(repositorio);
    await contenedor.read(agendaProvider.future);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    expect(contenedor.read(espontaneaProvider).puedeCancelar, isTrue);

    final cancelado = await notifier.cancelar();

    final estado = contenedor.read(espontaneaProvider);
    expect(cancelado, isTrue);
    expect(estado.cancelando, isFalse);
    expect(estado.turno?.estado, EstadoTurnoAgenda.cancelado);
    expect(estado.esperandoPago, isFalse);
    expect(estado.puedeCancelar, isFalse);
    expect(estado.debeSondear, isFalse, reason: 'no hay nada más que esperar');
    expect(repositorio.acciones, contains('cancelar:turno-10'));
  });

  test('un turno ya confirmado no se puede cancelar desde el diálogo', () async {
    final repositorio = RepositorioAgendaFalso(
      comprobanteDevuelto: const ComprobanteEspontaneo(
        qr: 'QR-COMPROBANTE',
        codigo: 'ABC123',
      ),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    await notifier.registrar();

    expect(
      contenedor.read(espontaneaProvider).turno?.estado,
      EstadoTurnoAgenda.confirmado,
    );
    expect(contenedor.read(espontaneaProvider).puedeCancelar, isFalse);

    final cancelado = await notifier.cancelar();

    expect(cancelado, isFalse);
    expect(repositorio.acciones, isEmpty, reason: 'no se toca la red');
    expect(
      contenedor.read(espontaneaProvider).turno?.estado,
      EstadoTurnoAgenda.confirmado,
    );
  });

  test('si la cancelación falla conserva el turno y muestra el error',
      () async {
    final repositorio = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      errorAlAccion: const ApiException(CodigoError.sinConexion),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    final cancelado = await notifier.cancelar();

    final estado = contenedor.read(espontaneaProvider);
    expect(cancelado, isFalse);
    expect(estado.cancelando, isFalse);
    expect(estado.errorAccion, 'No pudimos cancelar el turno.');
    expect(estado.detalleAccion, isNotNull);
    expect(estado.turno?.estado, EstadoTurnoAgenda.pendientePago);
    expect(estado.puedeCancelar, isTrue);
  });

  test('el sondeo sigue mientras falte el pago o el comprobante', () async {
    final repositorio = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoSondeo: EstadoTurnoAgenda.confirmado,
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    expect(
      contenedor.read(espontaneaProvider).debeSondear,
      isTrue,
      reason: 'todavía espera la acreditación del pago',
    );

    await notifier.verificarSena();

    final sinComprobante = contenedor.read(espontaneaProvider);
    expect(sinComprobante.esperandoPago, isFalse);
    expect(sinComprobante.qr, isNull);
    expect(
      sinComprobante.debeSondear,
      isTrue,
      reason: 'confirmado sin QR: se reintenta en el próximo tick',
    );

    repositorio.comprobanteDevuelto = const ComprobanteEspontaneo(
      qr: 'QR-COMPROBANTE',
      codigo: 'ABC123',
    );
    await notifier.verificarSena();

    final completo = contenedor.read(espontaneaProvider);
    expect(repositorio.sondeos, 2);
    expect(completo.qr, 'QR-COMPROBANTE');
    expect(completo.debeSondear, isFalse);
  });

  test('conciliar en caliente confirma el pago y trae el comprobante', () async {
    final repositorio = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      estadoVerificado: EstadoTurnoAgenda.confirmado,
      comprobanteDevuelto: const ComprobanteEspontaneo(
        qr: 'QR-COMPROBANTE',
        codigo: 'ABC123',
      ),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    final conciliado = await notifier.verificarPagoAhora();

    final estado = contenedor.read(espontaneaProvider);
    expect(conciliado, isTrue);
    expect(repositorio.conciliaciones, 1);
    expect(repositorio.pagosVerificados, <String>['turno-10']);
    expect(estado.conciliando, isFalse);
    expect(estado.errorConciliacion, isNull);
    expect(estado.avisoConciliacion, isNull);
    expect(estado.turno?.estado, EstadoTurnoAgenda.confirmado);
    expect(estado.qr, 'QR-COMPROBANTE');
    expect(estado.esperandoPago, isFalse);
    expect(estado.debeConciliar, isFalse);
  });

  test('si Mercado Pago todavía no informa, avisa sin cortar el sondeo', () async {
    final repositorio = RepositorioAgendaFalso(espontaneaDevuelta: _pendiente);
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    final conciliado = await notifier.verificarPagoAhora();

    final estado = contenedor.read(espontaneaProvider);
    expect(conciliado, isFalse);
    expect(repositorio.conciliaciones, 1);
    expect(estado.conciliando, isFalse);
    expect(estado.errorConciliacion, isNull);
    expect(estado.avisoConciliacion, contains('todavía no informa'));
    expect(estado.esperandoPago, isTrue);
    expect(estado.debeConciliar, isTrue);
  });

  test('un 503 de la pasarela corta la conciliación automática', () async {
    final repositorio = RepositorioAgendaFalso(
      espontaneaDevuelta: _pendiente,
      errorAlVerificarPago: ApiException(
        CodigoError.pasarelaNoDisponible,
        estado: 503,
      ),
    );
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);
    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    notifier.seleccionarCobro(CobroSena.mercadopago);
    await notifier.registrar();

    final conciliado = await notifier.verificarPagoAhora();

    final estado = contenedor.read(espontaneaProvider);
    expect(conciliado, isFalse);
    expect(estado.conciliando, isFalse);
    expect(
      estado.errorConciliacion,
      'Mercado Pago no respondió. Probá de nuevo en unos segundos.',
    );
    expect(estado.avisoConciliacion, isNull);
    expect(estado.esperandoPago, isTrue);
    expect(
      estado.debeConciliar,
      isFalse,
      reason: 'un fallo real no se reintenta solo; queda el botón manual',
    );
  });

  test('sin turno pendiente no se consulta la pasarela', () async {
    final repositorio = RepositorioAgendaFalso();
    final contenedor = _contenedor(repositorio);
    final notifier = contenedor.read(espontaneaProvider.notifier);

    expect(await notifier.verificarPagoAhora(), isFalse);
    expect(repositorio.conciliaciones, 0);

    notifier.seleccionarPuesto('p1');
    notifier.seleccionarTipo('tipo1');
    notifier.cambiarInicio(DateTime(2026, 10, 31, 9, 30));
    await notifier.registrar();

    expect(await notifier.verificarPagoAhora(), isFalse);
    expect(
      repositorio.conciliaciones,
      0,
      reason: 'el alta en efectivo ya nace confirmada: no hay nada que conciliar',
    );
  });
}
