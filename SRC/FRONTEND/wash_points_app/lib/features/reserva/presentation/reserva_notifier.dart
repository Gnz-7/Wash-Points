import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/core/red/cliente_http.dart';
import 'package:wash_points_app/core/tiempo_real/evento_tiempo_real.dart';

import '../data/abridor_checkout_url_launcher.dart';
import '../data/repositorio_reservas_http.dart';
import '../domain/abridor_checkout.dart';
import '../domain/catalogo_lavadero.dart';
import '../domain/grilla_slots.dart';
import '../domain/repositorio_reservas.dart';
import '../domain/reserva.dart';

/// Repositorio de reservas sobre el cliente HTTP autenticado.
final repositorioReservasProvider = Provider<RepositorioReservas>(
  (ref) => RepositorioReservasHttp(ref.watch(clienteHttpProvider)),
);

/// Abridor del checkout: el único punto que conoce `url_launcher`.
final abridorCheckoutProvider = Provider<AbridorCheckout>(
  (ref) => const AbridorCheckoutUrlLauncher(),
);

/// Catálogo (puestos y tipos de lavado) de un lavadero.
final catalogoProvider =
    AsyncNotifierProvider.family<CatalogoNotifier, CatalogoLavadero, String>(
      CatalogoNotifier.new,
    );

class CatalogoNotifier extends FamilyAsyncNotifier<CatalogoLavadero, String> {
  @override
  Future<CatalogoLavadero> build(String lavaderoId) =>
      ref.watch(repositorioReservasProvider).obtenerCatalogo(lavaderoId);
}

/// Consulta de grilla vigente (slice-17, T-186).
///
/// La fija la pantalla al elegir fecha y la reusa [SlotsNotifier.recargar]
/// cuando el servidor rechaza una reserva por una regla temporal.
class ConsultaSlots {
  const ConsultaSlots({
    required this.lavaderoId,
    required this.fecha,
    required this.tipoLavadoId,
  });

  final String lavaderoId;
  final DateTime fecha;
  final String tipoLavadoId;
}

/// Grilla de horarios del día y servicio elegidos.
///
/// El cliente no calcula anticipación, horizonte, horarios ni compatibilidad:
/// pinta lo que el servidor oferta (D-17.12).
final slotsProvider = NotifierProvider<SlotsNotifier, AsyncValue<GrillaSlots>>(
  SlotsNotifier.new,
);

/// Espera antes de volver a pedir la grilla ante un evento del hub (RB-2).
///
/// Un turno publicado dispara dos eventos seguidos (ocupación y agenda), así
/// que la pantalla los agrupa en un solo `GET /slots`. Inyectable para los
/// tests, igual que `esperaReconexionProvider`.
final esperaRecargaSlotsProvider = Provider<Duration>(
  (ref) => const Duration(milliseconds: 500),
);

class SlotsNotifier extends Notifier<AsyncValue<GrillaSlots>> {
  ConsultaSlots? _ultima;

  @override
  AsyncValue<GrillaSlots> build() => const AsyncValue<GrillaSlots>.loading();

  /// Última consulta pedida; `null` antes de la primera.
  ConsultaSlots? get ultima => _ultima;

  /// Pide la grilla de [consulta] y publica carga, datos o error.
  Future<void> cargar(ConsultaSlots consulta) async {
    _ultima = consulta;
    state = const AsyncValue<GrillaSlots>.loading();

    state = await AsyncValue.guard(
      () => ref
          .read(repositorioReservasProvider)
          .obtenerSlots(
            lavaderoId: consulta.lavaderoId,
            fecha: consulta.fecha,
            tipoLavadoId: consulta.tipoLavadoId,
          ),
    );
  }

  /// Vuelve a pedir la última grilla (CA-17.25). Sin consulta previa no hace
  /// nada: recargar no debe inventar una fecha.
  Future<void> recargar() async {
    final ultima = _ultima;
    if (ultima == null) {
      return;
    }

    await cargar(ultima);
  }

  /// Descarta la consulta: la próxima pantalla pide la suya.
  void limpiar() {
    _ultima = null;
    state = const AsyncValue<GrillaSlots>.loading();
  }
}

/// Pasos del flujo de reserva (T-95).
enum FaseReserva {
  seleccionando,
  creando,
  esperandoPago,
  confirmada,
  rechazada,
}

/// Estado visible del flujo.
class EstadoReservaFlujo {
  const EstadoReservaFlujo({
    this.fase = FaseReserva.seleccionando,
    this.reserva,
    this.mensaje,
    this.codigo,
    this.verificando = false,
  });

  final FaseReserva fase;
  final Reserva? reserva;

  /// Mensaje en español para la pantalla; nunca un texto crudo del backend.
  final String? mensaje;

  /// Código estable del último rechazo, para distinguir un conflicto de una
  /// regla temporal. La pantalla muestra [mensaje] en ambos casos.
  final CodigoError? codigo;

  /// Hay una verificación de pago en vuelo (slice-21, D-21.19): la pantalla
  /// muestra que está consultando y no dispara otra en paralelo.
  final bool verificando;

  bool get esperandoPago => fase == FaseReserva.esperandoPago;
}

/// Cada cuánto el flujo de reserva vuelve a preguntar por el pago
/// (slice-21, D-21.19). `Duration.zero` desactiva el sondeo: los widget tests
/// lo usan para no dejar temporizadores pendientes.
final intervaloPollingPagoProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 3),
);

final reservaProvider =
    NotifierProvider.family<ReservaNotifier, EstadoReservaFlujo, String>(
      ReservaNotifier.new,
    );

/// Máquina de estados de la reserva.
///
/// RB-1: el retorno del checkout **no** confirma nada. Solo
/// [verificarEstado] —que consulta al backend— puede pasar a
/// [FaseReserva.confirmada].
class ReservaNotifier extends FamilyNotifier<EstadoReservaFlujo, String> {
  Timer? _polling;
  bool _revalidandoTurno = false;

  /// Hay un checkout abriéndose: un segundo toque no abre otra pestaña.
  bool _abriendoCheckout = false;

  /// Rechazos que dejan la grilla vieja: se vuelve a pedir (D-17.9, §5.4).
  static const _codigosQueRecarganGrilla = <CodigoError>{
    CodigoError.anticipacionInsuficiente,
    CodigoError.fueraDeHorizonte,
    CodigoError.fueraDeHorarioAtencion,
    CodigoError.puestoIncompatible,
    CodigoError.slotYaOcupado,
  };

  /// El provider se descartó (contenedor cerrado): un `state=` tardío lanzaría.
  bool _descartado = false;

  /// Cambia al abandonar o reintentar. Una verificación en vuelo cuyo número ya
  /// no coincide no escribe su resultado sobre el flujo nuevo.
  int _generacion = 0;

  @override
  EstadoReservaFlujo build(String lavaderoId) {
    ref.onDispose(() {
      _descartado = true;
      detenerPolling();
    });
    return const EstadoReservaFlujo();
  }

  Future<void> confirmar({
    required String puestoId,
    required String tipoLavadoId,
    required String clienteId,
    required DateTime inicio,
  }) async {
    state = const EstadoReservaFlujo(fase: FaseReserva.creando);

    try {
      final reserva = await ref
          .read(repositorioReservasProvider)
          .crearReserva(
            lavaderoId: arg,
            puestoId: puestoId,
            tipoLavadoId: tipoLavadoId,
            clienteId: clienteId,
            inicio: inicio,
          );

      // La fase se deriva del estado que devolvió el servidor: si el turno
      // llega terminal (por ejemplo, una reserva que el backend reutilizó), no
      // se muestra «falta pagar» con un botón que no puede abrir el checkout.
      state = EstadoReservaFlujo(
        fase: _faseDe(reserva.estado),
        reserva: reserva,
      );
      _sincronizarPolling();
    } on ApiException catch (error) {
      state = EstadoReservaFlujo(mensaje: error.mensaje, codigo: error.codigo);

      if (_codigosQueRecarganGrilla.contains(error.codigo)) {
        await ref.read(slotsProvider.notifier).recargar();
      }
    } catch (_) {
      state = const EstadoReservaFlujo(
        mensaje: 'No pudimos crear la reserva. Intentá de nuevo.',
      );
    }
  }

  /// Abre el checkout de Mercado Pago. No cambia la fase: pagar no confirma.
  Future<bool> abrirCheckout() async {
    // Doble toque: ya hay una pestaña abriéndose, no se lanza otra.
    if (_abriendoCheckout) {
      return false;
    }

    final reserva = state.reserva;
    final url = reserva?.initPoint;

    if (reserva == null || url == null || url.isEmpty) {
      state = EstadoReservaFlujo(
        fase: state.fase,
        reserva: reserva,
        mensaje:
            'No tenemos el enlace de pago de esta reserva. '
            'Verificá el estado del turno.',
      );
      return false;
    }

    _abriendoCheckout = true;
    try {
      final abierto = await ref.read(abridorCheckoutProvider).abrir(url);

      // Mientras se abría, el sondeo pudo adoptar una reserva más nueva (o
      // incluso confirmar el pago). En ese caso el estado vigente manda: solo
      // se publica el resultado del intento, sin retroceder fase ni reserva.
      if (state.reserva?.id != reserva.id) {
        return abierto;
      }

      state = EstadoReservaFlujo(
        fase: state.fase,
        reserva: state.reserva,
        mensaje: abierto
            ? null
            : 'No pudimos abrir el checkout. Verificá el estado del turno.',
      );

      return abierto;
    } finally {
      _abriendoCheckout = false;
    }
  }

  /// Única vía a [FaseReserva.confirmada]: lo dice el backend, que a su vez
  /// consulta a Mercado Pago (slice-21, D-21.19). El navegador no confirma.
  ///
  /// [silencioso] lo usan el sondeo y el retorno del foco: un fallo de red no
  /// debe tapar la pantalla con un error cada tres segundos.
  Future<void> verificarEstado({bool silencioso = false}) async {
    final reserva = state.reserva;
    if (reserva == null || state.verificando) {
      return;
    }

    final generacion = _generacion;

    state = EstadoReservaFlujo(
      fase: state.fase,
      reserva: reserva,
      verificando: true,
    );

    try {
      final actual = await ref
          .read(repositorioReservasProvider)
          .verificarPago(reserva.id);

      if (generacion != _generacion) {
        return;
      }

      state = EstadoReservaFlujo(
        fase: _faseDe(actual.estado),
        reserva: _conEnlaceVigente(actual, reserva),
      );
      _sincronizarPolling();
    } on ApiException catch (error) {
      if (generacion != _generacion) {
        return;
      }

      state = EstadoReservaFlujo(
        fase: state.fase,
        reserva: reserva,
        mensaje: silencioso ? null : error.mensaje,
        codigo: silencioso ? null : error.codigo,
      );
      _sincronizarPolling();
    } catch (_) {
      if (generacion != _generacion) {
        return;
      }

      // Un fallo inesperado no puede dejar la pantalla bloqueada en
      // «verificando»: se vuelve a la espera y el sondeo reintenta.
      state = EstadoReservaFlujo(
        fase: state.fase,
        reserva: reserva,
        mensaje: silencioso
            ? null
            : 'No pudimos verificar el pago. Intentá de nuevo.',
      );
      _sincronizarPolling();
    }
  }

  /// Confirma que un turno actualmente mostrado como activo siga vigente.
  ///
  /// El evento del hub solo invalida el estado local; el backend sigue siendo
  /// la fuente de verdad antes de liberar el flujo para otra reserva.
  Future<void> revalidarTurnoActivo() async {
    final reserva = state.reserva;
    if (reserva == null ||
        state.fase != FaseReserva.confirmada ||
        _revalidandoTurno) {
      return;
    }

    _revalidandoTurno = true;
    try {
      final actual = await ref
          .read(repositorioReservasProvider)
          .consultarTurno(reserva.id);

      if (state.reserva?.id != reserva.id) {
        return;
      }

      if (actual.estado.esTerminal) {
        reintentar();
        return;
      }

      state = EstadoReservaFlujo(
        fase: state.fase,
        reserva: _conEnlaceVigente(actual, reserva),
      );
    } on Object {
      // Si no se puede revalidar por red, se conserva el estado conocido.
    } finally {
      _revalidandoTurno = false;
    }
  }

  /// Revalida el turno si SignalR publicó un cambio para el lavadero y turno
  /// actualmente mostrados.
  Future<void> revalidarSiCambioTurno(EventoTiempoReal evento) {
    final reserva = state.reserva;
    if (reserva == null ||
        state.fase != FaseReserva.confirmada ||
        evento.lavaderoId != arg ||
        evento.turnoId != reserva.id ||
        !EstadoReserva.desdeValor(evento.estado).esTerminal) {
      return Future<void>.value();
    }

    return revalidarTurnoActivo();
  }

  /// Vuelve a la selección para intentar otra reserva.
  void reintentar() {
    _generacion++;
    detenerPolling();
    state = const EstadoReservaFlujo();
  }

  /// Abandona el intento de pago al salir de la pantalla (slice-21, D-21.20).
  ///
  /// Limpia el estado local —al volver a «Reservar turno» se empieza de cero—
  /// y libera el turno impago para que el puesto deje de estar tomado sin
  /// esperar al TTL.
  ///
  /// Antes de cancelar se verifica el pago contra Mercado Pago: si el cobro ya
  /// se aprobó (aunque el webhook todavía no haya llegado) el turno **no** se
  /// cancela, porque la seña ya está cobrada (RB-1).
  Future<void> abandonar() async {
    final reserva = state.reserva;
    _generacion++;
    detenerPolling();
    _limpiarEstado();

    if (reserva == null || reserva.estado != EstadoReserva.pendientePago) {
      return;
    }

    final repositorio = ref.read(repositorioReservasProvider);

    try {
      final actual = await repositorio.verificarPago(reserva.id);
      if (actual.estado != EstadoReserva.pendientePago) {
        // Ya estaba confirmado (o resuelto por otra vía): no se toca.
        return;
      }

      await repositorio.cancelarTurno(reserva.id);
    } catch (_) {
      // Best-effort: el TTL del backend expira el turno impago igual.
    }
  }

  /// Limpia el estado en un microtask, no en el frame en curso.
  ///
  /// `abandonar` se llama desde `dispose` de la pantalla: asignar `state` ahí
  /// notifica a un elemento que se está desmontando y Flutter lanza
  /// «markNeedsBuild called on a defunct element». El microtask corre después
  /// del desmontaje y deja el flujo listo para la próxima reserva.
  void _limpiarEstado() {
    if (_descartado) {
      return;
    }

    Future<void>.microtask(() {
      if (!_descartado) {
        state = const EstadoReservaFlujo();
      }
    });
  }

  /// Detiene el sondeo al salir de la pantalla o destruir el flujo.
  void detenerPolling() {
    _polling?.cancel();
    _polling = null;
  }

  void _sincronizarPolling() {
    if (!state.esperandoPago) {
      detenerPolling();
      return;
    }

    if (_polling != null) {
      return;
    }

    final intervalo = ref.read(intervaloPollingPagoProvider);
    if (intervalo <= Duration.zero) {
      return;
    }

    _polling = Timer.periodic(
      intervalo,
      (_) => unawaited(verificarEstado(silencioso: true)),
    );
  }

  /// Conserva el enlace de pago del alta al adoptar la reserva del servidor.
  ///
  /// `Turno.InitPoint` es `[NotMapped]`: la consulta de estado y
  /// `verificar-pago` devuelven la reserva **sin** `initPoint`. Sin esto, el
  /// primer tick del sondeo borraba el link y «Pagar la seña» dejaba de abrir
  /// el checkout (el botón quedaba sin URL aunque siguiera habilitado).
  static Reserva _conEnlaceVigente(Reserva actual, Reserva anterior) {
    if (actual.initPoint != null ||
        anterior.initPoint == null ||
        actual.id != anterior.id) {
      return actual;
    }

    return Reserva(
      id: actual.id,
      estado: actual.estado,
      puestoId: actual.puestoId,
      desde: actual.desde,
      hasta: actual.hasta,
      precioSena: actual.precioSena,
      montoSena: actual.montoSena,
      mpPreferenceId: actual.mpPreferenceId ?? anterior.mpPreferenceId,
      initPoint: anterior.initPoint,
    );
  }

  static FaseReserva _faseDe(EstadoReserva estado) => switch (estado) {
    EstadoReserva.confirmada ||
    EstadoReserva.enCurso ||
    EstadoReserva.finalizada => FaseReserva.confirmada,
    EstadoReserva.cancelada ||
    EstadoReserva.expirada ||
    EstadoReserva.noPresentado => FaseReserva.rechazada,
    _ => FaseReserva.esperandoPago,
  };
}
