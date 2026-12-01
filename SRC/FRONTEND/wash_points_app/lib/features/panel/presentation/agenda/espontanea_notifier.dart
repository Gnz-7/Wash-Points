import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errores/api_exception.dart';
import '../../../reserva/domain/grilla_slots.dart';
import '../../../reserva/presentation/reserva_notifier.dart';
import '../../domain/cobro_sena.dart';
import '../../domain/conciliacion_pago.dart';
import '../../domain/estado_turno_agenda.dart';
import '../../domain/turno_espontaneo.dart';
import '../lavadero_actual.dart';
import 'agenda_notifier.dart';

/// Estado del diálogo de demanda espontánea (CU-07).
///
/// Desde el slice de la seña espontánea arrastra el resultado del alta: el
/// turno, su comprobante y el link de pago cuando el cobro va por Mercado Pago.
/// También guarda la grilla de horarios del puesto y el tipo elegidos: el
/// operario toca un horario real, no escribe texto libre.
@immutable
class EstadoEspontanea {
  const EstadoEspontanea({
    this.puestoId,
    this.tipoLavadoId,
    this.inicio,
    this.cobro = CobroSena.efectivo,
    this.guardando = false,
    this.verificando = false,
    this.cancelando = false,
    this.conciliando = false,
    this.cargandoHorarios = false,
    this.horarios = const <SlotDisponible>[],
    this.errorHorarios,
    this.errorAccion,
    this.detalleAccion,
    this.errorConciliacion,
    this.avisoConciliacion,
    this.turno,
    this.qr,
    this.codigo,
    this.comprobanteExpiraEn,
  });

  final String? puestoId;
  final String? tipoLavadoId;
  final DateTime? inicio;
  final CobroSena cobro;
  final bool guardando;

  /// Sondeo del pago en curso: evita dos consultas simultáneas.
  final bool verificando;

  /// La cancelación está en vuelo: evita dos pedidos y deshabilita el botón.
  final bool cancelando;

  /// Hay una conciliación en caliente con Mercado Pago en vuelo.
  final bool conciliando;

  /// Fallo real de la conciliación (pasarela caída, turno sin vincular, red).
  ///
  /// Separado de [avisoConciliacion]: un error deja el botón manual disponible
  /// y corta la conciliación automática.
  final String? errorConciliacion;

  /// Aviso neutro: Mercado Pago todavía no informa el pago.
  ///
  /// No es un error —el cliente puede estar pagando— y el sondeo sigue.
  final String? avisoConciliacion;

  /// La grilla de horarios se está pidiendo al servidor.
  final bool cargandoHorarios;

  /// Horarios realmente disponibles para el puesto, el tipo y la fecha.
  ///
  /// Sólo se guardan los `disponible`: un horario ocupado no se ofrece como
  /// chip y el servidor revalida igual al registrar (409 si se ocupó antes).
  final List<SlotDisponible> horarios;

  /// Fallo al traer la grilla (red caída, lavadero cerrado, etc.).
  final String? errorHorarios;

  final String? errorAccion;
  final String? detalleAccion;

  /// Resultado del alta: null mientras no se registró nada.
  final TurnoEspontaneo? turno;

  /// Comprobante emitido (efectivo: en el alta; MP: al acreditarse el pago).
  final String? qr;
  final String? codigo;
  final DateTime? comprobanteExpiraEn;

  bool get completo =>
      puestoId != null && tipoLavadoId != null && inicio != null;

  /// Hay selección suficiente para pedir la grilla de horarios.
  bool get puedeConsultarHorarios =>
      puestoId != null && tipoLavadoId != null;

  /// El turno se creó y todavía espera el pago: hay que mostrar el QR de MP.
  bool get esperandoPago => turno?.esperaPago ?? false;

  /// El turno se creó y ya tiene comprobante para mostrarle al cliente.
  bool get listo => turno != null && !esperandoPago;

  /// Hay que seguir consultando el estado del turno.
  ///
  /// No alcanza con «todavía espera el pago»: si el turno ya se confirmó pero el
  /// comprobante no vino en la respuesta, el sondeo tiene que seguir pidiéndolo
  /// en vez de cortarse y dejar el diálogo clavado en «no pudimos obtener el
  /// comprobante», que parecía terminal. En los estados terminales de verdad
  /// (cancelado, expirado, en curso, finalizado) no hay nada que esperar.
  bool get debeSondear {
    final actual = turno;
    if (actual == null) {
      return false;
    }

    if (actual.estado == EstadoTurnoAgenda.pendientePago) {
      return true;
    }

    return actual.estado == EstadoTurnoAgenda.confirmado && qr == null;
  }

  /// La conciliación en caliente corre sólo mientras el turno espera el pago.
  ///
  /// Se corta sola si la pasarela falló ([errorConciliacion]): un 503 no se
  /// reintenta en segundo plano, el operario decide con el botón manual.
  bool get debeConciliar => esperandoPago && errorConciliacion == null;

  /// Sólo un turno pendiente de pago se puede cancelar desde el diálogo.
  ///
  /// Una vez confirmado ya hay seña cobrada (efectivo entregado o pago de
  /// Mercado Pago acreditado) y el panel no reembolsa por su cuenta: cancelar
  /// ahí dejaría plata cobrada sin turno. Por eso el botón se deshabilita.
  bool get puedeCancelar => turno?.estado == EstadoTurnoAgenda.pendientePago;

  EstadoEspontanea copia({
    Object? puestoId = _sinCambio,
    Object? tipoLavadoId = _sinCambio,
    Object? inicio = _sinCambio,
    CobroSena? cobro,
    bool? guardando,
    bool? verificando,
    bool? cancelando,
    bool? conciliando,
    bool? cargandoHorarios,
    Object? horarios = _sinCambio,
    Object? errorHorarios = _sinCambio,
    Object? errorAccion = _sinCambio,
    Object? detalleAccion = _sinCambio,
    Object? errorConciliacion = _sinCambio,
    Object? avisoConciliacion = _sinCambio,
    Object? turno = _sinCambio,
    Object? qr = _sinCambio,
    Object? codigo = _sinCambio,
    Object? comprobanteExpiraEn = _sinCambio,
  }) => EstadoEspontanea(
    puestoId: _leer<String>(puestoId, this.puestoId),
    tipoLavadoId: _leer<String>(tipoLavadoId, this.tipoLavadoId),
    inicio: _leer<DateTime>(inicio, this.inicio),
    cobro: cobro ?? this.cobro,
    guardando: guardando ?? this.guardando,
    verificando: verificando ?? this.verificando,
    cancelando: cancelando ?? this.cancelando,
    conciliando: conciliando ?? this.conciliando,
    cargandoHorarios: cargandoHorarios ?? this.cargandoHorarios,
    horarios:
        _leer<List<SlotDisponible>>(horarios, this.horarios) ??
        const <SlotDisponible>[],
    errorHorarios: _leer<String>(errorHorarios, this.errorHorarios),
    errorAccion: _leer<String>(errorAccion, this.errorAccion),
    detalleAccion: _leer<String>(detalleAccion, this.detalleAccion),
    errorConciliacion: _leer<String>(errorConciliacion, this.errorConciliacion),
    avisoConciliacion: _leer<String>(avisoConciliacion, this.avisoConciliacion),
    turno: _leer<TurnoEspontaneo>(turno, this.turno),
    qr: _leer<String>(qr, this.qr),
    codigo: _leer<String>(codigo, this.codigo),
    comprobanteExpiraEn: _leer<DateTime>(
      comprobanteExpiraEn,
      this.comprobanteExpiraEn,
    ),
  );
}

/// Centinela para distinguir «no cambia» de «se limpia a null».
const Object _sinCambio = Object();

T? _leer<T extends Object>(Object? valor, T? actual) =>
    identical(valor, _sinCambio) ? actual : valor as T?;

class EspontaneaNotifier extends Notifier<EstadoEspontanea> {
  @override
  EstadoEspontanea build() => const EstadoEspontanea();

  void seleccionarPuesto(String puestoId) => state = state.copia(
    puestoId: puestoId,
    // Cambiar de puesto invalida la grilla y el horario ya elegido: el
    // diálogo vuelve a pedir los horarios de ese puesto.
    inicio: null,
    horarios: const <SlotDisponible>[],
    errorHorarios: null,
    errorAccion: null,
    detalleAccion: null,
  );

  void seleccionarTipo(String tipoLavadoId) => state = state.copia(
    tipoLavadoId: tipoLavadoId,
    // La duración y la compatibilidad cambian con el servicio: la grilla
    // anterior ya no sirve.
    inicio: null,
    horarios: const <SlotDisponible>[],
    errorHorarios: null,
    errorAccion: null,
    detalleAccion: null,
  );

  void seleccionarCobro(CobroSena cobro) =>
      state = state.copia(cobro: cobro, errorAccion: null, detalleAccion: null);

  void cambiarInicio(DateTime inicio) =>
      state = state.copia(inicio: inicio, errorAccion: null, detalleAccion: null);

  /// Vuelve al formulario limpio (incluye el comprobante ya mostrado).
  void reiniciar() => state = const EstadoEspontanea();

  /// Cancela el turno recién creado mientras todavía espera el pago.
  ///
  /// El operario puede haberse equivocado de puesto u horario, así que se
  /// deshace el alta y se libera el horario (RB-2: el backend encola
  /// `EventoOcupacion` + `EventoAgenda` en la misma transacción).
  ///
  /// Se llama al repositorio directo y no a `AgendaNotifier.cancelar` porque
  /// ése traga la `ApiException` y no distingue éxito de fallo; después se
  /// refresca la agenda para que la fila desaparezca del día.
  ///
  /// Devuelve `false` sin tocar la red cuando el turno ya no es cancelable
  /// (confirmado, cancelado o vencido) o ya hay una cancelación en vuelo.
  Future<bool> cancelar() async {
    final actual = state;
    final turno = actual.turno;

    if (turno == null || actual.cancelando || !actual.puedeCancelar) {
      return false;
    }

    state = actual.copia(
      cancelando: true,
      errorAccion: null,
      detalleAccion: null,
    );

    try {
      await ref
          .read(repositorioAgendaProvider)
          .cancelar(ref.read(lavaderoActualProvider), turno.id);

      state = state.copia(
        cancelando: false,
        turno: turno.copia(estado: EstadoTurnoAgenda.cancelado),
        qr: null,
        codigo: null,
        comprobanteExpiraEn: null,
      );

      await ref.read(agendaProvider.notifier).refrescar();
      return true;
    } on ApiException catch (error) {
      state = state.copia(
        cancelando: false,
        errorAccion: 'No pudimos cancelar el turno.',
        detalleAccion: error.mensaje,
      );
      return false;
    }
  }

  /// Pide al servidor los horarios disponibles para la fecha de la agenda, el
  /// puesto y el tipo de lavado elegidos (D-17.12: el cliente no calcula).
  ///
  /// Sólo publica los `disponible`. Si la grilla falla se conserva la selección
  /// previa y se muestra el mensaje; si el horario elegido dejó de estar libre,
  /// se limpia para que el operario elija otro.
  Future<void> cargarHorarios({
    required String lavaderoId,
    required DateTime fecha,
  }) async {
    final actual = state;
    final tipoLavadoId = actual.tipoLavadoId;

    if (tipoLavadoId == null) {
      state = actual.copia(
        cargandoHorarios: false,
        horarios: const <SlotDisponible>[],
        errorHorarios: null,
      );
      return;
    }

    state = actual.copia(cargandoHorarios: true, errorHorarios: null);

    try {
      final grilla = await ref
          .read(repositorioReservasProvider)
          .obtenerSlots(
            lavaderoId: lavaderoId,
            fecha: fecha,
            tipoLavadoId: tipoLavadoId,
            puestoId: actual.puestoId,
          );

      final disponibles = grilla.slots
          .where((slot) => slot.disponible)
          .toList(growable: false);

      // El horario ya elegido puede haber dejado de estar libre entre consulta
      // y consulta: se limpia para no registrar un turno que el servidor va a
      // rechazar con 409.
      final inicioVigente = actual.inicio != null &&
          disponibles.any((slot) => slot.inicioEn(fecha) == actual.inicio);

      state = state.copia(
        cargandoHorarios: false,
        horarios: disponibles,
        inicio: inicioVigente ? actual.inicio : null,
        errorHorarios: null,
      );
    } on ApiException catch (error) {
      state = state.copia(
        cargandoHorarios: false,
        horarios: const <SlotDisponible>[],
        errorHorarios: error.mensaje,
      );
    }
  }

  /// Registra el turno. Devuelve `true` sólo si el servidor lo creó.
  ///
  /// Con efectivo el turno ya viene `confirmado` y con comprobante; con
  /// Mercado Pago queda `pendiente_pago` y el diálogo sondea
  /// [verificarSena] hasta que el webhook lo confirme.
  Future<bool> registrar() async {
    final actual = state;

    if (!actual.completo) {
      state = actual.copia(
        errorAccion: 'Elegí el puesto, el tipo de lavado y un horario libre.',
      );
      return false;
    }

    state = actual.copia(
      guardando: true,
      errorAccion: null,
      detalleAccion: null,
    );

    try {
      final turno = await ref
          .read(repositorioAgendaProvider)
          .registrarEspontanea(
            ref.read(lavaderoActualProvider),
            puestoId: actual.puestoId!,
            tipoLavadoId: actual.tipoLavadoId!,
            inicio: actual.inicio!,
            cobro: actual.cobro,
          );

      final conComprobante = await _conComprobante(turno);

      state = state.copia(
        guardando: false,
        turno: conComprobante,
        qr: conComprobante.qr,
        codigo: conComprobante.codigo,
        comprobanteExpiraEn: conComprobante.comprobanteExpiraEn,
      );

      await ref.read(agendaProvider.notifier).refrescar();
      return true;
    } on ApiException catch (error) {
      state = state.copia(
        guardando: false,
        errorAccion: error.mensaje,
        detalleAccion: error.detalle,
      );
      return false;
    }
  }

  /// Una consulta del sondeo: trae el estado y, si ya se acreditó, el
  /// comprobante. Los fallos no borran lo que ya se está mostrando.
  Future<void> verificarSena() async {
    final turno = state.turno;
    if (turno == null || state.verificando) {
      return;
    }

    state = state.copia(verificando: true);

    try {
      final estado = await ref
          .read(repositorioAgendaProvider)
          .estadoTurno(turno.id);
      final actualizado = turno.copia(estado: estado);
      final conComprobante = await _conComprobante(actualizado, previo: state);

      state = state.copia(
        verificando: false,
        turno: conComprobante,
        qr: conComprobante.qr,
        codigo: conComprobante.codigo,
        comprobanteExpiraEn: conComprobante.comprobanteExpiraEn,
      );

      // Sólo al cruzar de «pendiente» a «confirmado»: el sondeo puede repetirse
      // mientras falte el comprobante y la agenda no necesita recargarse en
      // cada tick.
      if (turno.esperaPago && !conComprobante.esperaPago) {
        await ref.read(agendaProvider.notifier).refrescar();
      }
    } on ApiException {
      state = state.copia(verificando: false);
    }
  }

  /// Conciliación en caliente contra Mercado Pago (D-24.1).
  ///
  /// No espera al webhook: le pide al servidor que consulte la pasarela con el
  /// token del lavadero (`POST /api/turnos/{id}/verificar-pago`). Si el pago ya
  /// está acreditado, la misma transacción emitió el comprobante y encoló la
  /// agenda (RB-2), así que después alcanza con [verificarSena] para traer el
  /// QR por el camino de siempre.
  ///
  /// Devuelve `true` sólo cuando el turno dejó de esperar el pago. Un
  /// «Mercado Pago todavía no informa» es un aviso neutro, no un error.
  Future<bool> verificarPagoAhora() async {
    final actual = state;
    final turno = actual.turno;

    if (turno == null || actual.conciliando || !actual.esperandoPago) {
      return false;
    }

    state = actual.copia(
      conciliando: true,
      errorConciliacion: null,
      avisoConciliacion: null,
    );

    try {
      final resultado = await ref
          .read(repositorioAgendaProvider)
          .verificarPago(turno.id);

      state = state.copia(conciliando: false);

      if (resultado.estado == EstadoTurnoAgenda.pendientePago) {
        state = state.copia(
          avisoConciliacion:
              resultado.conciliacion == ConciliacionPago.sinPreferencia
              ? 'Este turno no tiene un cobro de Mercado Pago asociado.'
              : 'Mercado Pago todavía no informa el pago. '
                    'Esperá unos segundos o volvé a verificar.',
        );
        return false;
      }

      // El pago se acreditó (o el turno cambió de estado): el comprobante ya se
      // emitió en la misma transacción, se pide por el camino del sondeo.
      await verificarSena();
      return true;
    } on ApiException catch (error) {
      state = state.copia(
        conciliando: false,
        errorConciliacion: error.codigo == CodigoError.pasarelaNoDisponible
            ? 'Mercado Pago no respondió. Probá de nuevo en unos segundos.'
            : error.mensaje,
      );
      return false;
    }
  }

  /// Completa el comprobante cuando el turno ya no espera pago y el alta no
  /// lo trajo (Mercado Pago: lo emite el webhook).
  Future<TurnoEspontaneo> _conComprobante(
    TurnoEspontaneo turno, {
    EstadoEspontanea? previo,
  }) async {
    if (turno.esperaPago) {
      return turno;
    }

    final qr = turno.qr ?? previo?.qr;
    final codigo = turno.codigo ?? previo?.codigo;
    if (qr != null && qr.isNotEmpty) {
      return qr == turno.qr ? turno : _conTurno(turno, qr, codigo);
    }

    try {
      final comprobante = await ref
          .read(repositorioAgendaProvider)
          .comprobante(turno.id);
      if (comprobante == null) {
        return turno;
      }

      return _conTurno(turno, comprobante.qr, comprobante.codigo);
    } on ApiException {
      // El comprobante todavía no está: se reintenta en el próximo sondeo.
      return turno;
    }
  }

  TurnoEspontaneo _conTurno(
    TurnoEspontaneo turno,
    String qr,
    String? codigo,
  ) => TurnoEspontaneo(
    id: turno.id,
    estado: turno.estado,
    precioSena: turno.precioSena,
    initPoint: turno.initPoint,
    qr: qr,
    codigo: codigo,
    comprobanteExpiraEn: turno.comprobanteExpiraEn,
  );
}

final espontaneaProvider = NotifierProvider<EspontaneaNotifier, EstadoEspontanea>(
  EspontaneaNotifier.new,
);
