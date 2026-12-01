import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../../core/tiempo_real/evento_tiempo_real.dart';
import '../../../../core/tiempo_real/tiempo_real_notifier.dart';
import '../../../reserva/domain/catalogo_lavadero.dart';
import '../../../reserva/presentation/reserva_notifier.dart';
import '../../domain/cobro_sena.dart';
import '../../domain/estado_turno_agenda.dart';
import '../lavadero_actual.dart';
import 'agenda_notifier.dart';
import 'espontanea_notifier.dart';

/// Intervalo del sondeo que espera la acreditación de la seña por Mercado Pago
/// (slice-22). Es un provider para que los tests lo bajen a cero y no dejen
/// temporizadores pendientes.
final sondeoEspontaneaProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 3),
);

/// Cada cuánto el diálogo concilia en caliente con Mercado Pago mientras el
/// turno sigue pendiente (D-24.1).
///
/// Es más lento que el sondeo a propósito: cada intento no lee la base, le pide
/// a la pasarela que busque el pago con el token del lavadero.
final intervaloConciliacionProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 6),
);

/// Tope de conciliaciones automáticas por alta: con el intervalo por defecto son
/// ~30 s. Después queda el botón manual, que no gasta presupuesto.
final maxConciliacionesProvider = Provider<int>((ref) => 5);

/// Tope de sondeos: el turno pendiente expira a los 5 minutos
/// (`Pagos:TtlReservaMinutos`), así que no tiene sentido seguir consultando.
const int _maxSondeos = 100;

/// Alta de demanda espontánea con cobro de seña (CU-07, slice-22).
///
/// Dos caminos, ambos dejan comprobante:
/// - **Efectivo:** el servidor crea el turno `confirmado`, emite el comprobante
///   y lo devuelve en el alta; el diálogo lo muestra para que se lo fotografíe.
/// - **Mercado Pago:** el turno nace `pendiente_pago` con una preferencia; el
///   diálogo pinta el QR del checkout y espera la confirmación del webhook
///   (que emite el comprobante). La consulta de respaldo corre cada 3 s, pero
///   el evento `agendaActualizada` del canal la adelanta apenas se commitea el
///   pago, para que el comprobante aparezca junto con la agenda del fondo.
///   Como Sandbox tarda en notificar, además se concilia contra Mercado Pago
///   (cada 6 s, hasta 5 intentos) y hay un botón «Verificar pago ahora».
///
/// El diálogo **no se cierra solo**: el operario decide cuándo terminar con
/// «Listo» (CA-S22.4).
class DialogoEspontanea extends ConsumerStatefulWidget {
  const DialogoEspontanea({super.key});

  @override
  ConsumerState<DialogoEspontanea> createState() => _DialogoEspontaneaState();
}

class _DialogoEspontaneaState extends ConsumerState<DialogoEspontanea> {
  Timer? _sondeo;
  int _sondeos = 0;
  Timer? _conciliacion;
  int _conciliaciones = 0;
  StreamSubscription<EventoTiempoReal>? _eventos;

  @override
  void initState() {
    super.initState();

    // El canal lo abre la agenda que contiene el diálogo (ya está unida al
    // grupo `agenda-{lavadero}`): acá sólo se escucha para reaccionar antes que
    // el próximo tick del sondeo.
    _eventos = ref.read(eventosTiempoRealProvider).listen(_alRecibirEvento);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(espontaneaProvider.notifier).reiniciar();
      }
    });
  }

  @override
  void dispose() {
    unawaited(_eventos?.cancel());
    _sondeo?.cancel();
    _conciliacion?.cancel();
    super.dispose();
  }

  /// Un evento de agenda del turno en curso adelanta la consulta.
  ///
  /// El backend encola `agendaActualizada` en la misma transacción que confirma
  /// el pago (RB-2), así que esto llega antes que el siguiente tick de 3 s: el
  /// diálogo pasa al comprobante a la vez que la agenda del fondo. El timer
  /// sigue vivo como red de seguridad por si el canal se cae.
  void _alRecibirEvento(EventoTiempoReal evento) {
    if (evento.tipo != 'agenda_actualizada') {
      return;
    }

    final estado = ref.read(espontaneaProvider);
    final turno = estado.turno;
    if (turno == null || !estado.debeSondear) {
      return;
    }

    // Un evento sin `turnoId` no se puede atribuir: se aprovecha igual porque
    // la consulta está guardada y sólo corre mientras falta algo que esperar.
    if (evento.turnoId.isNotEmpty && evento.turnoId != turno.id) {
      return;
    }

    unawaited(ref.read(espontaneaProvider.notifier).verificarSena());
  }

  /// Pide los horarios libres del puesto, el tipo y la fecha de la agenda.
  ///
  /// El servidor es la única fuente de la grilla (/slots con `puestoId`): el
  /// diálogo no calcula disponibilidad ni horarios (RB-2, D-17.12).
  Future<void> _cargarHorarios() async {
    final estado = ref.read(espontaneaProvider);
    if (!estado.puedeConsultarHorarios) {
      return;
    }

    await ref.read(espontaneaProvider.notifier).cargarHorarios(
      lavaderoId: ref.read(lavaderoActualProvider),
      fecha: ref.read(filtrosAgendaProvider).fecha,
    );
  }

  void _detenerSondeo() {
    _sondeo?.cancel();
    _sondeo = null;
    _sondeos = 0;
  }

  /// Arranca o corta el sondeo según [EstadoEspontanea.debeSondear].
  ///
  /// Sigue vivo mientras falte la acreditación **o** el comprobante: cortarlo
  /// al confirmarse el pago dejaba el diálogo sin reintento si el QR todavía no
  /// había llegado.
  void _sincronizarSondeo(bool debeSondear) {
    if (!debeSondear) {
      _detenerSondeo();
      return;
    }

    if (_sondeo != null) {
      return;
    }

    final intervalo = ref.read(sondeoEspontaneaProvider);
    _sondeo = Timer.periodic(intervalo, (_) {
      if (!mounted) {
        _detenerSondeo();
        return;
      }

      _sondeos++;
      if (_sondeos > _maxSondeos) {
        _detenerSondeo();
        return;
      }

      unawaited(ref.read(espontaneaProvider.notifier).verificarSena());
    });
  }

  void _detenerConciliacion() {
    _conciliacion?.cancel();
    _conciliacion = null;
    _conciliaciones = 0;
  }

  /// Arranca o corta la conciliación activa contra Mercado Pago.
  ///
  /// Corre en paralelo al sondeo, que sólo lee la base: esto es para cuando
  /// Sandbox demora en enviar el webhook. Se corta al acreditarse el pago, al
  /// agotar [maxConciliacionesProvider] o ante un fallo de la pasarela; en ese
  /// último caso el operario sigue teniendo el botón manual.
  void _sincronizarConciliacion(bool debeConciliar) {
    if (!debeConciliar) {
      _detenerConciliacion();
      return;
    }

    if (_conciliacion != null) {
      return;
    }

    final intervalo = ref.read(intervaloConciliacionProvider);
    final maximo = ref.read(maxConciliacionesProvider);

    _conciliacion = Timer.periodic(intervalo, (_) {
      if (!mounted) {
        _detenerConciliacion();
        return;
      }

      if (!ref.read(espontaneaProvider).debeConciliar) {
        _detenerConciliacion();
        return;
      }

      _conciliaciones++;
      if (_conciliaciones > maximo) {
        _detenerConciliacion();
        return;
      }

      unawaited(ref.read(espontaneaProvider.notifier).verificarPagoAhora());
    });
  }

  @override
  Widget build(BuildContext context) {
    final lavaderoId = ref.watch(lavaderoActualProvider);
    final catalogo = ref.watch(catalogoProvider(lavaderoId));
    final estado = ref.watch(espontaneaProvider);

    ref.listen(
      espontaneaProvider.select((valor) => valor.debeSondear),
      (_, debeSondear) => _sincronizarSondeo(debeSondear),
    );

    ref.listen(
      espontaneaProvider.select((valor) => valor.debeConciliar),
      (_, debeConciliar) => _sincronizarConciliacion(debeConciliar),
    );

    final registrado = estado.turno != null;

    return AlertDialog(
      title: Text(
        registrado ? 'Turno registrado' : 'Registrar demanda espontánea',
      ),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: registrado
              ? _resultado(estado)
              : catalogo.when(
                  data: (datos) => _formulario(
                    datos.puestos,
                    datos.tipos,
                    estado,
                  ),
                  loading: () => const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: CircularProgressIndicator(
                        key: ValueKey('estado_cargando'),
                      ),
                    ),
                  ),
                  error: (_, _) => const Text(
                    'No pudimos cargar los puestos y los tipos de lavado.',
                    key: ValueKey('mensaje_error'),
                  ),
                ),
        ),
      ),
      actions: <Widget>[
        if (!registrado)
          TextButton(
            onPressed: estado.guardando ? null : () => Navigator.of(context).pop(),
            child: const Text('Cancelar'),
          ),
        if (registrado)
          TextButton(
            key: const ValueKey('boton_cancelar_espontanea'),
            onPressed: estado.puedeCancelar && !estado.cancelando
                ? _cancelar
                : null,
            child: const Text('Cancelar'),
          ),
        if (registrado)
          FilledButton(
            key: const ValueKey('boton_cerrar_espontanea'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Listo'),
          )
        else
          FilledButton(
            key: const ValueKey('boton_confirmar_espontanea'),
            onPressed: estado.guardando ? null : _confirmar,
            child: Text(estado.guardando ? 'Registrando…' : 'Registrar'),
          ),
      ],
    );
  }

  /// Grilla de horarios libres. Se comporta como los demás chips del diálogo:
  /// el operario toca una hora real, nunca la escribe.
  Widget _horarios(EstadoEspontanea estado) {
    final fecha = ref.read(filtrosAgendaProvider).fecha;
    final estilo = Theme.of(context).textTheme.bodySmall;

    if (!estado.puedeConsultarHorarios) {
      return Text(
        'Elegí el puesto y el tipo de lavado para ver los horarios libres.',
        key: const ValueKey('horarios_pendientes'),
        style: estilo,
      );
    }

    if (estado.cargandoHorarios) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(
              key: ValueKey('cargando_horarios'),
              strokeWidth: 2.5,
            ),
          ),
        ),
      );
    }

    if (estado.errorHorarios != null) {
      return Text(
        estado.errorHorarios!,
        key: const ValueKey('error_horarios'),
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      );
    }

    if (estado.horarios.isEmpty) {
      return Text(
        'No hay horarios libres para ese puesto y servicio en esta fecha.',
        key: const ValueKey('sin_horarios'),
        style: estilo,
      );
    }

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        for (final slot in estado.horarios)
          ChoiceChip(
            key: ValueKey('opcion_horario_${slot.inicio}'),
            label: Text(slot.inicio),
            selected: estado.inicio == slot.inicioEn(fecha),
            onSelected: (_) => ref
                .read(espontaneaProvider.notifier)
                .cambiarInicio(slot.inicioEn(fecha)),
          ),
      ],
    );
  }

  Widget _formulario(
    List<PuestoResumen> puestos,
    List<TipoLavadoResumen> tipos,
    EstadoEspontanea estado,
  ) {
    final colorError = Theme.of(context).colorScheme.error;
    final tipo = _tipoElegido(tipos, estado.tipoLavadoId);
    final cobraSena = (tipo?.precioSena ?? 0) > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('Puesto', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final puesto in puestos)
              ChoiceChip(
                key: ValueKey('opcion_puesto_${puesto.id}'),
                label: Text(puesto.nombre),
                selected: estado.puestoId == puesto.id,
                onSelected: (_) {
                  ref
                      .read(espontaneaProvider.notifier)
                      .seleccionarPuesto(puesto.id);
                  unawaited(_cargarHorarios());
                },
              ),
          ],
        ),
        const SizedBox(height: 16),
        Text('Tipo de lavado', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final cada in tipos)
              ChoiceChip(
                key: ValueKey('opcion_tipo_${cada.id}'),
                label: Text(cada.nombre),
                selected: estado.tipoLavadoId == cada.id,
                onSelected: (_) {
                  ref
                      .read(espontaneaProvider.notifier)
                      .seleccionarTipo(cada.id);
                  unawaited(_cargarHorarios());
                },
              ),
          ],
        ),
        const SizedBox(height: 16),
        Text('Horario', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 8),
        _horarios(estado),
        if (cobraSena) ...<Widget>[
          const SizedBox(height: 16),
          Text('Cobro de la seña', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final cobro in CobroSena.values)
                ChoiceChip(
                  key: ValueKey('opcion_cobro_${cobro.codigo}'),
                  label: Text(cobro.etiqueta),
                  selected: estado.cobro == cobro,
                  onSelected: (_) =>
                      ref.read(espontaneaProvider.notifier).seleccionarCobro(
                        cobro,
                      ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            estado.cobro == CobroSena.mercadopago
                ? 'Se cobra la seña por Mercado Pago: el turno queda pendiente '
                      'hasta que se acredite el pago.'
                : 'Se registra la seña recibida en efectivo.',
            key: const ValueKey('detalle_cobro'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        if (estado.errorAccion != null) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            estado.errorAccion!,
            key: const ValueKey('mensaje_error'),
            style: TextStyle(color: colorError),
          ),
          if (estado.detalleAccion != null)
            Text(
              estado.detalleAccion!,
              key: const ValueKey('detalle_error'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ],
    );
  }

  /// Resultado del alta: QR de pago (si espera Mercado Pago) o el comprobante
  /// ya emitido, más el código alfanumérico de respaldo.
  Widget _resultado(EstadoEspontanea estado) {
    final turno = estado.turno!;
    final estilo = Theme.of(context).textTheme.bodySmall;
    final esperando = estado.esperandoPago;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (turno.estado == EstadoTurnoAgenda.cancelado) ...<Widget>[
          Text(
            'Turno cancelado. El horario quedó libre.',
            key: const ValueKey('turno_cancelado'),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ] else if (esperando) ...<Widget>[
          Text(
            'Escaneá este QR para pagar la seña',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          Center(
            child: _qrBlanco(
              clave: const ValueKey('qr_pago_sena'),
              datos: turno.initPoint ?? turno.id,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Seña: ${_importe(turno.precioSena)}',
            style: estilo,
          ),
          const SizedBox(height: 4),
          Text(
            'Esperando la acreditación del pago…',
            key: const ValueKey('estado_sena_pendiente'),
            style: estilo,
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const ValueKey('boton_verificar_pago_espontanea'),
              onPressed: estado.conciliando ? null : _verificarPago,
              icon: estado.conciliando
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_rounded, size: 18),
              label: Text(
                estado.conciliando
                    ? 'Consultando…'
                    : 'Verificar pago ahora',
              ),
            ),
          ),
          if (estado.avisoConciliacion != null)
            Text(
              estado.avisoConciliacion!,
              key: const ValueKey('aviso_conciliacion'),
              style: estilo,
            ),
          if (estado.errorConciliacion != null)
            Text(
              estado.errorConciliacion!,
              key: const ValueKey('error_conciliacion'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ] else if (estado.qr != null) ...<Widget>[
          Text(
            'Comprobante del turno',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          Center(
            child: _qrBlanco(
              clave: const ValueKey('qr_comprobante'),
              datos: estado.qr!,
            ),
          ),
          const SizedBox(height: 8),
          Text('Código de respaldo', style: estilo),
          SelectableText(
            estado.codigo ?? '',
            key: const ValueKey('codigo_comprobante'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'Mostralo al cliente: es el comprobante que se valida al arribo.',
            style: estilo,
          ),
        ] else ...<Widget>[
          Text(
            'El turno quedó registrado, pero no pudimos obtener el '
            'comprobante. Revisá la agenda en unos segundos.',
            key: const ValueKey('comprobante_no_disponible'),
            style: estilo,
          ),
        ],
        if (turno.estado == EstadoTurnoAgenda.expirado) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            'La seña no se acreditó y el turno venció. Registralo otra vez.',
            key: const ValueKey('sena_no_acreditada'),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
      ],
    );
  }

  Future<void> _confirmar() async {
    final notifier = ref.read(espontaneaProvider.notifier);

    // Sin horario elegido, `registrar()` publica el mensaje de validación y no
    // llama al servidor.
    await notifier.registrar();
    if (mounted) {
      final estado = ref.read(espontaneaProvider);
      _sincronizarSondeo(estado.debeSondear);
      _sincronizarConciliacion(estado.debeConciliar);
    }
  }

  /// Fuerza una conciliación con Mercado Pago sin esperar al webhook.
  ///
  /// Sirve cuando el cliente dice que ya pagó y la notificación todavía no
  /// llegó. Si el servidor confirma, el comprobante aparece por el sondeo; si
  /// la pasarela todavía no informa, se muestra el aviso neutro.
  Future<void> _verificarPago() async {
    final confirmado = await ref
        .read(espontaneaProvider.notifier)
        .verificarPagoAhora();
    if (!mounted || !confirmado) {
      return;
    }

    _detenerConciliacion();
  }

  /// Deshace el alta mientras el turno todavía espera el pago.
  ///
  /// Vuelve al formulario dentro del mismo diálogo —sin cerrarlo— para que el
  /// operario pueda corregir el puesto o el horario sin reabrirlo. La agenda se
  /// refresca sola: el backend encola ocupación y agenda en la cancelación
  /// (RB-2).
  Future<void> _cancelar() async {
    _detenerSondeo();
    _detenerConciliacion();

    final notifier = ref.read(espontaneaProvider.notifier);
    final cancelado = await notifier.cancelar();
    if (!mounted || !cancelado) {
      return;
    }

    notifier.reiniciar();
    unawaited(_cargarHorarios());
  }

  static String _importe(double valor) => '\$ ${valor.toStringAsFixed(0)}';

  /// QR sobre fondo blanco: el lector necesita contraste aunque el tema del
  /// panel sea oscuro. El padding y el borde redondeado separan los módulos del
  /// borde de la tarjeta.
  Widget _qrBlanco({required Key clave, required String datos}) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
    ),
    child: QrImageView(
      key: clave,
      data: datos,
      size: 200,
      backgroundColor: Colors.white,
      eyeStyle: const QrEyeStyle(color: Colors.black),
      dataModuleStyle: const QrDataModuleStyle(color: Colors.black),
    ),
  );
}

TipoLavadoResumen? _tipoElegido(
  List<TipoLavadoResumen> tipos,
  String? tipoLavadoId,
) {
  for (final tipo in tipos) {
    if (tipo.id == tipoLavadoId) {
      return tipo;
    }
  }

  return null;
}
