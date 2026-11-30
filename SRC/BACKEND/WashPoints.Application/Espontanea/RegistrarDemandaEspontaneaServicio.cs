using WashPoints.Application.Comprobantes;
using WashPoints.Application.Pagos;
using WashPoints.Domain.Catalogo;
using WashPoints.Domain.Comprobantes;
using WashPoints.Domain.MercadoPago;
using WashPoints.Domain.Ocupacion;
using WashPoints.Domain.Puertos;
using WashPoints.Domain.Turnos;

namespace WashPoints.Application.Espontanea;

/// <summary>
/// Registro de demanda espontánea (CU-07): el cliente llegó sin turno y el
/// lavadero lo carga desde el panel.
///
/// Desde el cobro de seña (slice-22) el alta tiene dos caminos y en los dos el
/// turno queda con comprobante, porque es el token de presencia en destino
/// (RB-3):
///
/// <list type="bullet">
/// <item><b>Efectivo</b>: la seña se cobró en el local. El turno nace
/// <see cref="EstadoTurno.Confirmado"/> y el comprobante se emite en la misma
/// transacción, así que el panel puede mostrarlo al instante.</item>
/// <item><b>Mercado Pago</b>: el turno nace <see cref="EstadoTurno.PendientePago"/>
/// con el TTL de la seña y una preferencia de pago. El webhook lo confirma y
/// emite el comprobante; mientras tanto ocupa el puesto porque el pendiente
/// sigue vigente (RB-2).</item>
/// </list>
///
/// La ocupación y la agenda se publican por outbox en la misma transacción del
/// alta, igual que antes del cobro (D12).
/// </summary>
public sealed class RegistrarDemandaEspontaneaServicio
{
    public const string TipoEventoOcupacion = "ocupacion_cambiada";

    private const string NombreClienteEspontaneo = "Cliente espontáneo";

    private readonly IOcupacionRepositorio _repositorio;
    private readonly IUnidadDeTrabajo _unidadDeTrabajo;
    private readonly IConsultaCatalogo _catalogo;
    private readonly IRegistroClientes _registroClientes;
    private readonly IOutbox _outbox;
    private readonly IPasarelaPagos _pasarela;
    private readonly IObtenedorTokensMp _tokensMp;
    private readonly IEmisorComprobante _emisorComprobante;
    private readonly OpcionesPago _opcionesPago;
    private readonly TimeProvider _reloj;

    public RegistrarDemandaEspontaneaServicio(
        IOcupacionRepositorio repositorio,
        IUnidadDeTrabajo unidadDeTrabajo,
        IConsultaCatalogo catalogo,
        IRegistroClientes registroClientes,
        IOutbox outbox,
        IPasarelaPagos pasarela,
        IObtenedorTokensMp tokensMp,
        IEmisorComprobante emisorComprobante,
        OpcionesPago opcionesPago,
        TimeProvider reloj)
    {
        _repositorio = repositorio ?? throw new ArgumentNullException(nameof(repositorio));
        _unidadDeTrabajo = unidadDeTrabajo ?? throw new ArgumentNullException(nameof(unidadDeTrabajo));
        _catalogo = catalogo ?? throw new ArgumentNullException(nameof(catalogo));
        _registroClientes = registroClientes ?? throw new ArgumentNullException(nameof(registroClientes));
        _outbox = outbox ?? throw new ArgumentNullException(nameof(outbox));
        _pasarela = pasarela ?? throw new ArgumentNullException(nameof(pasarela));
        _tokensMp = tokensMp ?? throw new ArgumentNullException(nameof(tokensMp));
        _emisorComprobante = emisorComprobante ?? throw new ArgumentNullException(nameof(emisorComprobante));
        _opcionesPago = opcionesPago ?? throw new ArgumentNullException(nameof(opcionesPago));
        _reloj = reloj ?? throw new ArgumentNullException(nameof(reloj));
    }

    /// <summary>
    /// Registra el turno espontáneo y devuelve la entidad con el <c>InitPoint</c>
    /// de la preferencia cuando el cobro es por Mercado Pago.
    /// </summary>
    /// <exception cref="ArgumentException">El tipo de lavado no existe o es de otro lavadero.</exception>
    /// <exception cref="SenaNoConfiguradaException">Se pidió Mercado Pago sin seña configurada.</exception>
    /// <exception cref="MercadoPagoNoVinculadoException">El lavadero no vinculó su cuenta.</exception>
    /// <exception cref="ComprobanteNoEmitidoException">Falta la clave de comprobantes.</exception>
    public async Task<Turno> RegistrarAsync(SolicitudEspontanea solicitud, CancellationToken ct)
    {
        var tipo = await _catalogo.ObtenerTipoLavadoAsync(
                solicitud.LavaderoId, solicitud.TipoLavadoId, ct)
            ?? throw new ArgumentException(
                $"No existe el tipo de lavado {solicitud.TipoLavadoId}.", nameof(solicitud));

        if (tipo.LavaderoId != solicitud.LavaderoId)
        {
            throw new ArgumentException(
                "El tipo de lavado no pertenece al lavadero indicado.", nameof(solicitud));
        }

        var finUtc = solicitud.InicioUtc.AddMinutes(tipo.DuracionMinutos);
        var cliente = Cliente.Crear(NombreClienteEspontaneo);
        var cobraConPasarela = solicitud.MedioSena == MedioSena.MercadoPago;

        if (cobraConPasarela && tipo.PrecioSena <= 0m)
        {
            // Mercado Pago no acepta preferencias de importe cero: sin seña el
            // cobro por pasarela no existe. Se falla explícito en vez de caer a
            // efectivo y esconder la configuración faltante (RB-1).
            throw new SenaNoConfiguradaException(
                $"El servicio «{tipo.Nombre}» no tiene seña configurada; " +
                "cobralo en efectivo o configurá la seña en el catálogo.");
        }

        // Igual que la reserva: sin cuenta vinculada no se crea el turno. El
        // token se pide antes para no dejar un pendiente sin preferencia.
        var accessToken = cobraConPasarela
            ? await _tokensMp.ObtenerTokenVigenteAsync(solicitud.LavaderoId, ct)
            : null;

        var turno = cobraConPasarela
            ? Turno.CrearEspontaneoConSenaPendiente(
                solicitud.LavaderoId,
                solicitud.PuestoId,
                cliente.Id,
                solicitud.TipoLavadoId,
                solicitud.InicioUtc,
                finUtc,
                tipo.PrecioSena,
                tipo.PrecioTotal,
                _reloj.GetUtcNow().UtcDateTime.AddMinutes(_opcionesPago.TtlReservaMinutos))
            : Turno.CrearEspontaneoConfirmado(
                solicitud.LavaderoId,
                solicitud.PuestoId,
                cliente.Id,
                solicitud.TipoLavadoId,
                solicitud.InicioUtc,
                finUtc,
                tipo.PrecioSena,
                tipo.PrecioTotal);

        await _unidadDeTrabajo.EjecutarEnTransaccionAsync(async ctTransaccion =>
        {
            await _registroClientes.AgregarAsync(cliente, ctTransaccion);
            await _repositorio.AgregarAsync(turno, ctTransaccion);

            // Efectivo: el comprobante se emite con el alta, en la misma
            // transacción, para que el panel lo muestre cuando el cliente todavía
            // está en el mostrador. Si falla, no queda un turno cobrado sin
            // token de presencia (RB-3).
            if (!cobraConPasarela)
            {
                _emisorComprobante.Emitir(turno.Id, turno.ConfirmadoEn!.Value);
            }

            _outbox.Encolar(new EventoOcupacion(
                turno.Id, turno.LavaderoId, turno.PuestoId, turno.Origen, turno.Estado,
                turno.InicioUtc, turno.FinUtc));
            _outbox.Encolar(new EventoAgenda(
                turno.Id, turno.LavaderoId, turno.PuestoId, turno.Origen, turno.Estado,
                turno.InicioUtc, turno.FinUtc));

            await _repositorio.GuardarAsync(ctTransaccion);

            if (accessToken is not null)
            {
                var preferencia = new PreferenciaPago(
                    TurnoId: turno.Id,
                    Monto: tipo.PrecioSena,
                    Descripcion: $"Seña {tipo.Nombre}",
                    ReferenciaExterna: turno.Id.ToString(),
                    UrlRetorno: ConstruirUrlRetorno(turno.Id));

                var creada = await _pasarela.CrearPreferenciaAsync(
                    preferencia, accessToken, ctTransaccion);

                turno.RegistrarPreferenciaDePago(creada.PreferenceId, creada.InitPoint);
                await _repositorio.GuardarAsync(ctTransaccion);
            }

            return true;
        }, ct);

        return turno;
    }

    /// <summary>
    /// Vuelta del checkout al comprobante del turno. Sin web configurada no se
    /// arma URL y la pasarela usa la suya (mismo criterio que la reserva).
    /// </summary>
    private string? ConstruirUrlRetorno(Guid turnoId) =>
        string.IsNullOrWhiteSpace(_opcionesPago.UrlWeb)
            ? null
            : $"{_opcionesPago.UrlWeb!.TrimEnd('/')}/turnos/{turnoId}/comprobante?origen=mp";
}
