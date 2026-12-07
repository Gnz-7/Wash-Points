import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:wash_points_app/app/estilo_cliente.dart';
import 'package:wash_points_app/core/errores/api_exception.dart';
import 'package:wash_points_app/core/tiempo_real/evento_tiempo_real.dart';
import 'package:wash_points_app/core/tiempo_real/tiempo_real_notifier.dart';

import '../domain/catalogo_lavadero.dart';
import '../domain/grilla_slots.dart';
import 'reserva_notifier.dart';

/// Pantalla de reserva y pago de la seña (T-95, CU-03; fecha y grilla de slots
/// en slice-17, T-187, D-17.12).
///
/// El cliente elige servicio, fecha, horario y puesto, y confirma con el inicio
/// exacto del slot elegido. No calcula anticipación, horizonte, horarios ni
/// compatibilidad: pinta lo que `GET /slots` oferta (D-09.12, D-17.12).
///
/// Identificadores estables para el E2E: `pantalla_reserva`,
/// `opcion_puesto_<id>`, `opcion_tipo_<id>`, `opcion_fecha_<yyyyMMdd>`,
/// `opcion_slot_<HHmm>`, `importe_sena`, `importe_total`, `importe_restante`,
/// `boton_confirmar_reserva`, `estado_esperando_pago`,
/// `boton_abrir_checkout`, `boton_verificar_pago`, `aviso_pago_automatico`,
/// `estado_verificando_pago`, `estado_confirmada`, `boton_ver_comprobante`,
/// `boton_mis_turnos`, `estado_rechazada`, `boton_reintentar`.
class PantallaReserva extends ConsumerStatefulWidget {
  const PantallaReserva({
    super.key,
    required this.lavaderoId,
    required this.clienteId,
  });

  final String lavaderoId;

  /// Cliente de negocio del portador; viaja en el alta del turno.
  final String clienteId;

  @override
  ConsumerState<PantallaReserva> createState() => _PantallaReservaState();
}

class _PantallaReservaState extends ConsumerState<PantallaReserva>
    with WidgetsBindingObserver {
  /// Días que ofrece el selector. Es una comodidad de UI: el servidor sigue
  /// siendo la autoridad del horizonte y rechaza con `fuera_de_horizonte`.
  static const _diasOfrecidos = 8;

  static const _nombresDia = <String>[
    'lun',
    'mar',
    'mié',
    'jue',
    'vie',
    'sáb',
    'dom',
  ];

  String? _puestoId;
  String? _tipoLavadoId;
  DateTime? _fecha;
  SlotDisponible? _slot;

  /// Slice-20 (T-223): el comprobante se abre automáticamente una sola vez
  /// cuando el flujo pasa a confirmada. Se reinicia con `reintentar` para que
  /// una nueva reserva lo vuelva a abrir.
  bool _comprobanteMostrado = false;

  late final VoidCallback _detenerPolling;
  late final Future<void> Function() _abandonar;
  StreamSubscription<EventoTiempoReal>? _eventosTiempoReal;

  /// Recarga de grilla agrupada mientras llega una ráfaga de eventos (RB-2).
  Timer? _recargaGrillaPendiente;

  EstadoReservaFlujo get _flujo =>
      ref.watch(reservaProvider(widget.lavaderoId));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _detenerPolling = ref
        .read(reservaProvider(widget.lavaderoId).notifier)
        .detenerPolling;
    // Se captura en initState: en `dispose` el `ref` del widget ya no es
    // confiable, y salir de la pantalla debe abandonar el intento impago.
    _abandonar = ref
        .read(reservaProvider(widget.lavaderoId).notifier)
        .abandonar;
    _eventosTiempoReal = ref
        .read(eventosTiempoRealProvider)
        .listen(_alRecibirEvento);
    unawaited(_conectarTiempoReal());
    unawaited(
      ref
          .read(reservaProvider(widget.lavaderoId).notifier)
          .revalidarTurnoActivo(),
    );
  }

  @override
  void dispose() {
    _recargaGrillaPendiente?.cancel();
    _detenerPolling();
    // Slice-21 (D-21.20): volver atrás desde «Pagar la seña» abandona el
    // intento. Limpia el estado local y libera el turno impago; si el pago ya
    // se aprobó, no cancela nada (lo verifica contra Mercado Pago).
    unawaited(_abandonar());
    unawaited(_eventosTiempoReal?.cancel());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Volver del checkout (otra pestaña en web, otra app en móvil) dispara
    // `resumed`: es el momento en que el pago suele estar aprobado.
    if (state != AppLifecycleState.resumed) {
      return;
    }

    final flujo = ref.read(reservaProvider(widget.lavaderoId));
    if (flujo.fase == FaseReserva.esperandoPago && flujo.reserva != null) {
      unawaited(_verificar(silencioso: true));
    } else if (flujo.fase == FaseReserva.confirmada) {
      unawaited(
        ref
            .read(reservaProvider(widget.lavaderoId).notifier)
            .revalidarTurnoActivo(),
      );
    }
  }

  Future<void> _conectarTiempoReal() async {
    try {
      final canal = ref.read(tiempoRealProvider.notifier);
      await canal.iniciar();
      await canal.unirseALavadero(widget.lavaderoId);
    } on Object {
      // El chequeo al volver al frente mantiene el flujo usable sin SignalR.
    }
  }

  void _alRecibirEvento(EventoTiempoReal evento) {
    unawaited(
      ref
          .read(reservaProvider(widget.lavaderoId).notifier)
          .revalidarSiCambioTurno(evento),
    );

    // RB-2: un turno de otro cliente (reserva online o demanda espontánea)
    // puede dejar sin cupo el horario elegido. El evento es sólo una señal de
    // invalidación (D-12.2): la grilla se vuelve a pedir al servidor.
    if (evento.lavaderoId != widget.lavaderoId ||
        (evento.tipo != 'disponibilidad_actualizada' &&
            evento.tipo != 'agenda_actualizada')) {
      return;
    }

    _programarRecargaGrilla();
  }

  /// Agrupa una ráfaga de eventos en un solo `GET /slots`.
  void _programarRecargaGrilla() {
    _recargaGrillaPendiente?.cancel();
    _recargaGrillaPendiente = Timer(
      ref.read(esperaRecargaSlotsProvider),
      () => unawaited(_recargarGrilla()),
    );
  }

  /// Vuelve a pedir la grilla y suelta la selección que quedó inválida.
  ///
  /// Si el slot elegido desapareció o dejó de ofertarse se limpia la selección
  /// completa; si sigue disponible pero el puesto elegido pasó a estar tomado,
  /// sólo se suelta el puesto. Con `_puestoId` nulo, «Confirmar reserva» queda
  /// deshabilitado y no se manda un turno que el servidor rechazaría con 409
  /// `slot_ya_ocupado`.
  Future<void> _recargarGrilla() async {
    await ref.read(slotsProvider.notifier).recargar();

    if (!mounted) {
      return;
    }

    final elegido = _slot;
    final grilla = ref.read(slotsProvider).valueOrNull;

    if (elegido == null || grilla == null) {
      return;
    }

    final vigente = _buscarSlot(grilla, elegido.inicio);

    if (vigente == null || !vigente.disponible) {
      setState(() {
        _slot = null;
        _puestoId = null;
      });
      return;
    }

    final ocupados = vigente.puestosOcupados.map(_claveId).toSet();
    final puestoElegido = _puestoId;
    final soltarPuesto =
        puestoElegido != null && ocupados.contains(_claveId(puestoElegido));

    setState(() {
      _slot = vigente;
      if (soltarPuesto) {
        _puestoId = null;
      }
    });
  }

  Future<void> _verificar({bool silencioso = false}) => ref
      .read(reservaProvider(widget.lavaderoId).notifier)
      .verificarEstado(silencioso: silencioso);

  @override
  Widget build(BuildContext context) {
    ref.listen(reservaProvider(widget.lavaderoId), (anterior, actual) {
      // Un rechazo del servidor recarga la grilla: el slot elegido puede haber
      // dejado de estar disponible, así que se suelta la selección.
      if (actual.mensaje != null && anterior?.mensaje != actual.mensaje) {
        setState(() => _slot = null);
      }

      if (anterior?.reserva != null &&
          actual.reserva == null &&
          actual.fase == FaseReserva.seleccionando) {
        setState(() {
          _slot = null;
          _puestoId = null;
          _tipoLavadoId = null;
          _fecha = null;
        });
        _comprobanteMostrado = false;
      }

      // Slice-20 (CA-S20.17): al pasar a confirmada se empuja el comprobante
      // una sola vez; RB-1 — sólo el backend confirma. El botón manual
      // `boton_ver_comprobante` sigue disponible en la vista confirmada.
      final reserva = actual.reserva;
      if (actual.fase == FaseReserva.confirmada &&
          anterior?.fase != FaseReserva.confirmada &&
          !_comprobanteMostrado &&
          reserva != null) {
        _comprobanteMostrado = true;
        context.push(
          '/turnos/${reserva.id}/comprobante',
          extra: widget.lavaderoId,
        );
      }
    });

    return Theme(
      data: EstiloCliente.tema,
      child: FondoCliente(
        child: Semantics(
          identifier: 'pantalla_reserva',
          child: Scaffold(
            key: const ValueKey('pantalla_reserva'),
            backgroundColor: Colors.transparent,
            appBar: AppBar(title: const Text('Reservar turno')),
            body: _cuerpo(_flujo),
          ),
        ),
      ),
    );
  }

  Widget _cuerpo(EstadoReservaFlujo flujo) {
    final mensaje = flujo.mensaje;

    return Column(
      children: <Widget>[
        if (mensaje != null)
          _Aviso(key: const ValueKey('mensaje_error'), texto: mensaje),
        Expanded(child: _porFase(flujo)),
      ],
    );
  }

  Widget _porFase(EstadoReservaFlujo flujo) => switch (flujo.fase) {
    FaseReserva.seleccionando || FaseReserva.creando => _seleccion(flujo),
    FaseReserva.esperandoPago => _esperandoPago(flujo),
    FaseReserva.confirmada => _confirmada(flujo),
    FaseReserva.rechazada => _rechazada(flujo),
  };

  Widget _seleccion(EstadoReservaFlujo flujo) {
    final catalogo = ref.watch(catalogoProvider(widget.lavaderoId));

    return catalogo.when(
      loading: () => const Center(
        key: ValueKey('estado_cargando'),
        child: CircularProgressIndicator(),
      ),
      error: (error, _) => _ErrorCatalogo(
        mensaje: error is ApiException
            ? error.mensaje
            : 'No pudimos cargar el catálogo.',
        onReintentar: () => ref.invalidate(catalogoProvider(widget.lavaderoId)),
      ),
      data: (datos) => datos.vacio
          ? const Center(
              key: ValueKey('estado_vacio'),
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('Este lavadero todavía no tiene servicios.'),
              ),
            )
          : _formulario(datos, flujo),
    );
  }

  Widget _formulario(CatalogoLavadero catalogo, EstadoReservaFlujo flujo) {
    final tipo = _tipoElegido(catalogo);
    final puestosCompatibles = tipo == null
        ? const <PuestoResumen>[]
        : catalogo.puestos.where((p) => p.atiende(tipo.id)).toList();

    // El slot se resuelve contra la grilla vigente: `_slot` es la foto con la
    // que se eligió y sus `puestosOcupados` pueden haber quedado viejos tras
    // una recarga disparada por el hub (RB-2).
    final slot = _slotResuelto(ref.watch(slotsProvider).valueOrNull);

    // Puestos que el servidor ya marcó tomados en el horario elegido (RB-2:
    // reserva online y demanda espontánea cuentan igual).
    final puestosOcupados = (slot?.puestosOcupados ?? const <String>[])
        .map(_claveId)
        .toSet();

    return ListView(
      padding: const EdgeInsets.all(20),
      children: <Widget>[
        const _Etiqueta('Elegí el servicio'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final servicio in catalogo.tipos)
              ChoiceChip(
                key: ValueKey('opcion_tipo_${servicio.id}'),
                label: Text(
                  '${servicio.nombre} · ${servicio.duracionMinutos} min',
                ),
                selected: _tipoLavadoId == servicio.id,
                onSelected: (_) => _elegirTipo(catalogo, servicio),
              ),
          ],
        ),
        const SizedBox(height: 16),
        if (tipo != null) ...<Widget>[
          const _Etiqueta('Elegí la fecha'),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: <Widget>[
                for (var i = 0; i < _diasOfrecidos; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      key: ValueKey('opcion_fecha_${_claveFecha(_dia(i))}'),
                      label: Text(_etiquetaFecha(_dia(i), i)),
                      selected: _mismoDia(_fecha, _dia(i)),
                      onSelected: (_) => _elegirFecha(_dia(i), tipo),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (_fecha != null) _grilla(tipo),
        ],
        const SizedBox(height: 16),
        if (_slot != null) ...<Widget>[
          const _Etiqueta('Elegí el puesto'),
          const SizedBox(height: 8),
          if (puestosCompatibles.isEmpty)
            const Text(
              'No hay puestos que atiendan ese servicio.',
              key: ValueKey('sin_puestos_compatibles'),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final puesto in puestosCompatibles)
                  _chipPuesto(
                    puesto,
                    puestosOcupados.contains(_claveId(puesto.id)),
                  ),
              ],
            ),
        ],
        const SizedBox(height: 20),
        TarjetaCliente(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (tipo != null) ...<Widget>[
                Row(
                  key: const ValueKey('importe_sena'),
                  children: <Widget>[
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: EstiloCliente.celeste.withValues(alpha: 0.14),
                      ),
                      child: const Icon(
                        Icons.lock_outline_rounded,
                        size: 19,
                        color: EstiloCliente.celeste,
                      ),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Seña',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: EstiloCliente.texto,
                        ),
                      ),
                    ),
                    Text(
                      _importe(tipo.precioSena),
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        color: EstiloCliente.celeste,
                        letterSpacing: -0.3,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '${tipo.duracionMinutos} min · pago seguro con Mercado Pago',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: EstiloCliente.textoSuave,
                  ),
                ),
                const SizedBox(height: 12),
                const Divider(height: 18, color: EstiloCliente.borde),
                _FilaImporte(
                  clave: 'importe_total',
                  etiqueta: 'Precio total',
                  valor: _importe(tipo.precioTotal),
                ),
                const SizedBox(height: 6),
                _FilaImporte(
                  clave: 'importe_restante',
                  etiqueta: 'Saldo a pagar en el lavadero',
                  valor: _importe(_saldoEnLavadero(tipo)),
                ),
                const SizedBox(height: 14),
              ],
              FilledButton(
                key: const ValueKey('boton_confirmar_reserva'),
                onPressed: _puedeConfirmar(flujo)
                    ? () => _confirmar(tipo!)
                    : null,
                child: Text(
                  flujo.fase == FaseReserva.creando
                      ? 'Creando…'
                      : 'Confirmar reserva',
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Chip de un puesto para el horario elegido.
  ///
  /// Si el servidor lo marcó ocupado en ese rango, se muestra «· Ocupado» y
  /// deshabilitado, igual que un horario sin cupo: el cliente no puede elegir
  /// un puesto que la reserva va a rechazar con 409 `slot_ya_ocupado`.
  Widget _chipPuesto(PuestoResumen puesto, bool ocupado) => ChoiceChip(
        key: ValueKey('opcion_puesto_${puesto.id}'),
        label: Text(ocupado ? '${puesto.nombre} · Ocupado' : puesto.nombre),
        selected: !ocupado && _puestoId == puesto.id,
        onSelected: ocupado
            ? null
            : (_) => setState(() => _puestoId = puesto.id),
      );

  /// Los ids viajan como string: se comparan normalizados para no depender de
  /// mayúsculas ni espacios.
  static String _claveId(String id) => id.trim().toLowerCase();

  /// El slot elegido, con los datos de la grilla vigente cuando sigue estando.
  ///
  /// Si la recarga todavía no llegó (o falló) se usa la foto conocida.
  SlotDisponible? _slotResuelto(GrillaSlots? grilla) {
    final elegido = _slot;
    if (elegido == null || grilla == null) {
      return elegido;
    }
    return _buscarSlot(grilla, elegido.inicio) ?? elegido;
  }

  /// Primer slot de [grilla] que empieza a la misma hora que [inicio].
  static SlotDisponible? _buscarSlot(GrillaSlots grilla, String inicio) {
    for (final slot in grilla.slots) {
      if (slot.inicio == inicio) {
        return slot;
      }
    }
    return null;
  }

  Widget _grilla(TipoLavadoResumen tipo) {
    final grilla = ref.watch(slotsProvider);

    return grilla.when(
      loading: () => const Padding(
        key: ValueKey('grilla_cargando'),
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (error, _) => Column(
        key: const ValueKey('grilla_error'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            error is ApiException
                ? error.mensaje
                : 'No pudimos cargar los horarios.',
          ),
          TextButton(
            key: const ValueKey('boton_reintentar_grilla'),
            onPressed: () => unawaited(
              ref
                  .read(slotsProvider.notifier)
                  .cargar(
                    ConsultaSlots(
                      lavaderoId: widget.lavaderoId,
                      fecha: _fecha!,
                      tipoLavadoId: tipo.id,
                    ),
                  ),
            ),
            child: const Text('Reintentar'),
          ),
        ],
      ),
      data: (datos) {
        if (!datos.abierto) {
          return const Text(
            'El lavadero no atiende ese día.',
            key: ValueKey('grilla_cerrada'),
          );
        }

        if (datos.slots.isEmpty) {
          return const Text(
            'No quedan horarios para ese día.',
            key: ValueKey('grilla_sin_horarios'),
          );
        }

        // Ningún puesto activo atiende el servicio: no es que esté ocupado.
        // Un aviso único explica mejor que N chips grisados «Ocupado».
        if (datos.sinPuesto) {
          return const _Aviso(
            key: ValueKey('sin_puesto_asignado'),
            color: EstiloCliente.ambar,
            texto:
                'Ningún puesto atiende este servicio por el momento. '
                'Probá con otro servicio o consultá más tarde.',
          );
        }

        return Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final slot in datos.slots)
              ChoiceChip(
                key: ValueKey('opcion_slot_${_claveHora(slot.inicio)}'),
                label: Text(
                  slot.motivoVisible == null
                      ? slot.inicio
                      : '${slot.inicio} · ${slot.motivoVisible}',
                ),
                selected: _slot?.inicio == slot.inicio,
                onSelected: slot.disponible
                    ? (_) => setState(() {
                        _slot = slot;

                        // El puesto elegido puede haber quedado tomado en este
                        // horario: se suelta para no confirmar uno ocupado.
                        if (_puestoId != null &&
                            slot.puestosOcupados
                                .map(_claveId)
                                .contains(_claveId(_puestoId!))) {
                          _puestoId = null;
                        }
                      })
                    : null,
              ),
          ],
        );
      },
    );
  }

  Widget _esperandoPago(EstadoReservaFlujo flujo) {
    final reserva = flujo.reserva;

    return ListView(
      key: const ValueKey('estado_esperando_pago'),
      padding: const EdgeInsets.all(20),
      children: <Widget>[
        TarjetaCliente(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: EstiloCliente.ambar.withValues(alpha: 0.14),
                    ),
                    child: const Icon(
                      Icons.hourglass_top_rounded,
                      size: 21,
                      color: EstiloCliente.ambar,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'Turno reservado. Falta pagar la seña.',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: EstiloCliente.texto,
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
              if (reserva != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  '${_fechaDe(reserva.desde)} · '
                  'Seña ${_importe(reserva.montoSena ?? reserva.precioSena)}',
                  style: const TextStyle(
                    fontSize: 13,
                    color: EstiloCliente.textoSuave,
                  ),
                ),
              ],
              const SizedBox(height: 18),
              FilledButton(
                key: const ValueKey('boton_abrir_checkout'),
                onPressed: () => ref
                    .read(reservaProvider(widget.lavaderoId).notifier)
                    .abrirCheckout(),
                child: const Text('Pagar la seña'),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                key: const ValueKey('boton_verificar_pago'),
                onPressed: flujo.verificando ? null : () => _verificar(),
                child: Text(
                  flujo.verificando ? 'Verificando…' : 'Ya pagué, verificar',
                ),
              ),
              const SizedBox(height: 14),
              // Slice-21 (D-21.19): el pago se detecta solo al volver del
              // checkout. El texto evita que el cliente reintente pagar una
              // seña ya abonada.
              Row(
                key: const ValueKey('aviso_pago_automatico'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (flujo.verificando)
                    const Padding(
                      padding: EdgeInsets.only(right: 8, top: 2),
                      child: SizedBox(
                        key: ValueKey('estado_verificando_pago'),
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  const Expanded(
                    child: Text(
                      'Si ya pagaste, esta pantalla se actualiza sola en unos '
                      'segundos. No hace falta pagar de nuevo.',
                      style: TextStyle(
                        fontSize: 12,
                        color: EstiloCliente.textoSuave,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _confirmada(EstadoReservaFlujo flujo) {
    final reserva = flujo.reserva;

    return ListView(
      key: const ValueKey('estado_confirmada'),
      padding: const EdgeInsets.all(20),
      children: <Widget>[
        TarjetaCliente(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: EstiloCliente.verde.withValues(alpha: 0.14),
                    ),
                    child: const Icon(
                      Icons.check_rounded,
                      size: 24,
                      color: EstiloCliente.verde,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      '¡Listo! Tu turno está confirmado.',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: EstiloCliente.texto,
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              const Text(
                'El pago de la seña se acreditó correctamente.',
                style: TextStyle(
                  fontSize: 12.5,
                  color: EstiloCliente.textoSuave,
                ),
              ),
              const SizedBox(height: 18),
              if (reserva != null)
                FilledButton(
                  key: const ValueKey('boton_ver_comprobante'),
                  onPressed: () => context.push(
                    '/turnos/${reserva.id}/comprobante',
                    extra: widget.lavaderoId,
                  ),
                  child: const Text('Ver comprobante'),
                ),
              const SizedBox(height: 8),
              OutlinedButton(
                key: const ValueKey('boton_mis_turnos'),
                onPressed: () => context.go('/mis-turnos'),
                child: const Text('Ir a mis turnos'),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: const ValueKey('boton_reservar_otro_turno'),
                  onPressed: _iniciarNuevaReserva,
                  child: const Text('Reservar otro turno'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _iniciarNuevaReserva() {
    setState(() {
      _slot = null;
      _puestoId = null;
      _tipoLavadoId = null;
      _fecha = null;
    });
    _comprobanteMostrado = false;
    ref.read(reservaProvider(widget.lavaderoId).notifier).reintentar();
  }

  Widget _rechazada(EstadoReservaFlujo flujo) => ListView(
    key: const ValueKey('estado_rechazada'),
    padding: const EdgeInsets.all(20),
    children: <Widget>[
      TarjetaCliente(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: EstiloCliente.rojo.withValues(alpha: 0.14),
                  ),
                  child: const Icon(
                    Icons.close_rounded,
                    size: 24,
                    color: EstiloCliente.rojo,
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    'El turno no quedó confirmado.',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: EstiloCliente.texto,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            FilledButton(
              key: const ValueKey('boton_reintentar'),
              onPressed: () {
                setState(() {
                  _slot = null;
                  _puestoId = null;
                });
                _comprobanteMostrado = false;
                ref
                    .read(reservaProvider(widget.lavaderoId).notifier)
                    .reintentar();
              },
              child: const Text('Reservar otro turno'),
            ),
          ],
        ),
      ),
    ],
  );

  void _elegirTipo(CatalogoLavadero catalogo, TipoLavadoResumen tipo) {
    setState(() {
      _tipoLavadoId = tipo.id;
      _slot = null;
      // El puesto elegido puede no atender el nuevo servicio.
      if (_puestoId != null && !catalogo.atiendePuesto(_puestoId!, tipo.id)) {
        _puestoId = null;
      }
    });

    final fecha = _fecha;
    if (fecha != null) {
      unawaited(
        ref
            .read(slotsProvider.notifier)
            .cargar(
              ConsultaSlots(
                lavaderoId: widget.lavaderoId,
                fecha: fecha,
                tipoLavadoId: tipo.id,
              ),
            ),
      );
    }
  }

  void _elegirFecha(DateTime fecha, TipoLavadoResumen tipo) {
    setState(() {
      _fecha = fecha;
      _slot = null;
    });

    unawaited(
      ref
          .read(slotsProvider.notifier)
          .cargar(
            ConsultaSlots(
              lavaderoId: widget.lavaderoId,
              fecha: fecha,
              tipoLavadoId: tipo.id,
            ),
          ),
    );
  }

  bool _puedeConfirmar(EstadoReservaFlujo flujo) =>
      flujo.fase != FaseReserva.creando &&
      _tipoLavadoId != null &&
      _fecha != null &&
      _slot != null &&
      _puestoId != null;

  Future<void> _confirmar(TipoLavadoResumen tipo) async {
    final slot = _slot;
    final fecha = _fecha;
    final puesto = _puestoId;

    if (slot == null || fecha == null || puesto == null) {
      return;
    }

    await ref
        .read(reservaProvider(widget.lavaderoId).notifier)
        .confirmar(
          puestoId: puesto,
          tipoLavadoId: tipo.id,
          clienteId: widget.clienteId,
          // Hora local del lavadero: el backend la interpreta como tal.
          inicio: slot.inicioEn(fecha),
        );
  }

  TipoLavadoResumen? _tipoElegido(CatalogoLavadero catalogo) {
    for (final tipo in catalogo.tipos) {
      if (tipo.id == _tipoLavadoId) {
        return tipo;
      }
    }
    return null;
  }

  DateTime _dia(int indice) {
    final ahora = DateTime.now();
    return DateTime(ahora.year, ahora.month, ahora.day + indice);
  }

  static bool _mismoDia(DateTime? a, DateTime b) =>
      a != null && a.year == b.year && a.month == b.month && a.day == b.day;

  static String _claveFecha(DateTime fecha) =>
      '${fecha.year}${fecha.month.toString().padLeft(2, '0')}'
      '${fecha.day.toString().padLeft(2, '0')}';

  static String _claveHora(String hora) => hora.replaceAll(':', '');

  static String _etiquetaFecha(DateTime fecha, int indice) {
    if (indice == 0) {
      return 'Hoy';
    }
    if (indice == 1) {
      return 'Mañana';
    }
    return '${_nombresDia[fecha.weekday - 1]} ${fecha.day}';
  }

  static String _importe(double valor) => '\$${valor.toStringAsFixed(0)}';

  /// Lo que el cliente todavía paga en el lavadero al retirar el auto.
  ///
  /// El dominio no exige `seña ≤ total` (sólo rechaza importes negativos), así
  /// que se acota a cero para no mostrar un saldo negativo si el catálogo trae
  /// datos incoherentes.
  static double _saldoEnLavadero(TipoLavadoResumen tipo) =>
      (tipo.precioTotal - tipo.precioSena)
          .clamp(0, double.infinity)
          .toDouble();

  static String _fechaDe(DateTime instante) {
    final local = instante.toLocal();
    final hora = local.hour.toString().padLeft(2, '0');
    final minuto = local.minute.toString().padLeft(2, '0');
    return '${local.day}/${local.month} $hora:$minuto';
  }
}

class _Etiqueta extends StatelessWidget {
  const _Etiqueta(this.texto);

  final String texto;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8, top: 2),
    child: Row(
      children: <Widget>[
        Container(
          width: 3,
          height: 15,
          decoration: BoxDecoration(
            color: EstiloCliente.celeste,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          texto,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: EstiloCliente.textoSuave,
            letterSpacing: 0.5,
          ),
        ),
      ],
    ),
  );
}

/// Fila de importe del resumen de la reserva: etiqueta a la izquierda y valor
/// alineado a la derecha. La seña tiene su propio tratamiento (número
/// protagonista), así que sólo se usa para total y saldo pendiente.
class _FilaImporte extends StatelessWidget {
  const _FilaImporte({
    required this.clave,
    required this.etiqueta,
    required this.valor,
  });

  /// Identificador estable para los widget tests (`importe_<concepto>`).
  final String clave;
  final String etiqueta;
  final String valor;

  @override
  Widget build(BuildContext context) => Row(
    key: ValueKey(clave),
    children: <Widget>[
      Expanded(
        child: Text(
          etiqueta,
          style: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: EstiloCliente.textoSuave,
          ),
        ),
      ),
      const SizedBox(width: 12),
      Text(
        valor,
        style: const TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w700,
          color: EstiloCliente.texto,
        ),
      ),
    ],
  );
}

class _Aviso extends StatelessWidget {
  const _Aviso({required this.texto, this.color, super.key});

  final String texto;

  /// Color del aviso. Por defecto el rojo de error; ámbar para avisos
  /// informativos que no son un fallo.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final tono = color ?? EstiloCliente.rojo;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tono.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tono.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.error_outline_rounded,
            size: 18,
            color: tono,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              texto,
              style: const TextStyle(
                fontSize: 12.5,
                color: EstiloCliente.texto,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorCatalogo extends StatelessWidget {
  const _ErrorCatalogo({required this.mensaje, required this.onReintentar});

  final String mensaje;
  final VoidCallback onReintentar;

  @override
  Widget build(BuildContext context) => Center(
    key: const ValueKey('estado_error'),
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(
            Icons.error_outline_rounded,
            size: 40,
            color: EstiloCliente.rojo,
          ),
          const SizedBox(height: 12),
          Text(
            mensaje,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 14,
              color: EstiloCliente.texto,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: const ValueKey('boton_reintentar'),
            onPressed: onReintentar,
            child: const Text('Reintentar'),
          ),
        ],
      ),
    ),
  );
}
