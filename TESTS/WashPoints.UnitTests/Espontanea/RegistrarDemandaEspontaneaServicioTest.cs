using WashPoints.Application.Espontanea;
using WashPoints.Application.Pagos;
using WashPoints.Domain.Catalogo;
using WashPoints.Domain.Comprobantes;
using WashPoints.Domain.MercadoPago;
using WashPoints.Domain.Ocupacion;
using WashPoints.Domain.Turnos;
using WashPoints.UnitTests.Fakes;

namespace WashPoints.UnitTests.Espontanea;

/// <summary>
/// Cobro de la seña en la demanda espontánea (CU-07, slice-22).
///
/// RB-1 — la seña se registra siempre: en efectivo en el alta y por Mercado
/// Pago con una preferencia real. Nunca se crea un turno espontáneo con seña
/// configurada y sin cobro.
/// RB-3 — los dos caminos terminan con comprobante: efectivo lo emite en la
/// misma transacción; Mercado Pago lo emite el webhook al confirmar.
/// </summary>
public sealed class RegistrarDemandaEspontaneaServicioTest
{
    private static readonly Guid LavaderoId = Guid.Parse("11111111-1111-1111-1111-111111111111");
    private static readonly Guid PuestoId = Guid.Parse("22222222-2222-2222-2222-222222222222");
    private static readonly Guid TipoId = Guid.Parse("33333333-3333-3333-3333-333333333333");
    private static readonly DateTime Ahora = new(2026, 10, 10, 12, 0, 0, DateTimeKind.Utc);
    private static readonly DateTime Inicio = new(2026, 10, 10, 14, 0, 0, DateTimeKind.Utc);

    [Fact]
    public async Task EfectivoCreaTurnoConfirmadoConSenaYComprobante()
    {
        var arnes = new Arnes();

        var turno = await arnes.Servicio.RegistrarAsync(arnes.Solicitud(MedioSena.Efectivo), CancellationToken.None);

        Assert.Equal(EstadoTurno.Confirmado, turno.Estado);
        Assert.Equal(3000m, turno.PrecioSena);
        Assert.Equal(15000m, turno.PrecioTotal);
        Assert.NotNull(turno.ConfirmadoEn);
        Assert.Null(turno.MpPreferenceId);
        Assert.Null(turno.InitPoint);
        Assert.Null(turno.ExpiraEn);

        var emitido = Assert.Single(arnes.Comprobante.Emitidos);
        Assert.Equal(turno.Id, emitido.TurnoId);
        Assert.Equal(turno.ConfirmadoEn!.Value, emitido.ConfirmadoEnUtc);

        Assert.Single(arnes.Ocupacion.Agregados);
        Assert.Single(arnes.RegistroClientes.Agregados);
        Assert.Empty(arnes.Pasarela.PreferenciasCreadas);
        Assert.Equal(0, arnes.Tokens.Llamadas);

        // RB-2: la ocupación y la agenda salen en la misma transacción del alta.
        Assert.Equal(2, arnes.Outbox.Eventos.Count);
        Assert.Contains(arnes.Outbox.Eventos, e => e is EventoOcupacion { Estado: EstadoTurno.Confirmado });
        Assert.Contains(arnes.Outbox.Eventos, e => e is EventoAgenda);
        Assert.True(arnes.UnidadDeTrabajo.Ejecutada);
    }

    [Fact]
    public async Task MercadoPagoCreaTurnoPendienteConPreferenciaYSinComprobante()
    {
        var arnes = new Arnes();

        var turno = await arnes.Servicio.RegistrarAsync(
            arnes.Solicitud(MedioSena.MercadoPago), CancellationToken.None);

        Assert.Equal(EstadoTurno.PendientePago, turno.Estado);
        Assert.Equal(3000m, turno.PrecioSena);
        Assert.Equal("pref-1", turno.MpPreferenceId);
        Assert.Equal("https://checkout.test/pref-1", turno.InitPoint);
        Assert.Equal((DateTime?)Ahora.AddMinutes(5), turno.ExpiraEn);
        Assert.Null(turno.ConfirmadoEn);

        var preferencia = Assert.Single(arnes.Pasarela.PreferenciasCreadas);
        Assert.Equal(turno.Id, preferencia.TurnoId);
        Assert.Equal(3000m, preferencia.Monto);
        Assert.Equal(turno.Id.ToString(), preferencia.ReferenciaExterna);
        Assert.Equal("token-lavadero", Assert.Single(arnes.Pasarela.TokensUsados));

        // El comprobante todavía no existe: lo emite el webhook al confirmar.
        Assert.Empty(arnes.Comprobante.Emitidos);
        Assert.Equal(1, arnes.Tokens.Llamadas);
    }

    [Fact]
    public async Task MercadoPagoSinCuentaVinculadaFallaSinCrearNada()
    {
        var arnes = new Arnes(tokenNoVinculado: true);

        await Assert.ThrowsAsync<MercadoPagoNoVinculadoException>(() =>
            arnes.Servicio.RegistrarAsync(arnes.Solicitud(MedioSena.MercadoPago), CancellationToken.None));

        arnes.AssertSinEfectos();
    }

    [Fact]
    public async Task EfectivoSinPoderEmitirComprobanteAbortaElAlta()
    {
        var arnes = new Arnes(fallaEmision: true);

        await Assert.ThrowsAsync<ComprobanteNoEmitidoException>(() =>
            arnes.Servicio.RegistrarAsync(arnes.Solicitud(MedioSena.Efectivo), CancellationToken.None));

        // RB-3: no se cobra una seña en efectivo sin token de presencia. La
        // transacción real revierte; acá se verifica que no se guarda nada.
        Assert.Empty(arnes.Comprobante.Emitidos);
        Assert.Empty(arnes.Pasarela.PreferenciasCreadas);
        Assert.Equal(0, arnes.Ocupacion.Guardados);
    }

    [Fact]
    public async Task UnTipoDeOtroLavaderoSeRechazaAntesDeCrear()
    {
        var arnes = new Arnes(tipoDeOtroLavadero: true);

        await Assert.ThrowsAsync<ArgumentException>(() =>
            arnes.Servicio.RegistrarAsync(arnes.Solicitud(MedioSena.Efectivo), CancellationToken.None));

        arnes.AssertSinEfectos();
    }

    [Fact]
    public async Task UnTipoInexistenteSeRechazaAntesDeCrear()
    {
        var arnes = new Arnes(tipoInexistente: true);

        await Assert.ThrowsAsync<ArgumentException>(() =>
            arnes.Servicio.RegistrarAsync(arnes.Solicitud(MedioSena.Efectivo), CancellationToken.None));

        arnes.AssertSinEfectos();
    }

    /// <summary>Arma el servicio con dobles y expone lo que los tests miran.</summary>
    private sealed class Arnes
    {
        private readonly TipoLavado? _tipo;

        public Arnes(
            decimal precioSena = 3000m,
            bool tipoInexistente = false,
            bool tipoDeOtroLavadero = false,
            bool tokenNoVinculado = false,
            bool fallaEmision = false)
        {
            _tipo = tipoInexistente
                ? null
                : TipoLavado.Crear(
                    tipoDeOtroLavadero ? Guid.NewGuid() : LavaderoId,
                    "Exterior",
                    30,
                    15000m,
                    precioSena);

            Catalogo = new ConsultaCatalogoFake(_tipo);
            Ocupacion = new OcupacionRepositorioFake();
            UnidadDeTrabajo = new UnidadDeTrabajoFake();
            RegistroClientes = new RegistroClientesFake();
            Outbox = new OutboxFake();
            Pasarela = new PasarelaPagosFakeSimulada();
            Tokens = new TokensFake(tokenNoVinculado);
            Comprobante = new EmisorComprobanteFake(fallaEmision);

            Servicio = new RegistrarDemandaEspontaneaServicio(
                Ocupacion,
                UnidadDeTrabajo,
                Catalogo,
                RegistroClientes,
                Outbox,
                Pasarela,
                Tokens,
                Comprobante,
                new OpcionesPago { TtlReservaMinutos = 5 },
                new RelojFijo(Ahora));
        }

        public RegistrarDemandaEspontaneaServicio Servicio { get; }

        public ConsultaCatalogoFake Catalogo { get; }

        public OcupacionRepositorioFake Ocupacion { get; }

        public UnidadDeTrabajoFake UnidadDeTrabajo { get; }

        public RegistroClientesFake RegistroClientes { get; }

        public OutboxFake Outbox { get; }

        public PasarelaPagosFakeSimulada Pasarela { get; }

        public TokensFake Tokens { get; }

        public EmisorComprobanteFake Comprobante { get; }

        public SolicitudEspontanea Solicitud(MedioSena medio) =>
            new(LavaderoId, PuestoId, TipoId, Inicio, medio);

        public void AssertSinEfectos()
        {
            Assert.Empty(Ocupacion.Agregados);
            Assert.Empty(RegistroClientes.Agregados);
            Assert.Empty(Outbox.Eventos);
            Assert.Empty(Pasarela.PreferenciasCreadas);
            Assert.Empty(Comprobante.Emitidos);
        }
    }

    private sealed class ConsultaCatalogoFake : IConsultaCatalogo
    {
        private readonly TipoLavado? _tipo;

        public ConsultaCatalogoFake(TipoLavado? tipo) => _tipo = tipo;

        public Task<TipoLavado?> ObtenerTipoLavadoAsync(
            Guid lavaderoId, Guid tipoLavadoId, CancellationToken ct) =>
            Task.FromResult(_tipo);

        public Task<Puesto?> ObtenerPuestoAsync(
            Guid lavaderoId, Guid puestoId, CancellationToken ct) =>
            throw new NotSupportedException();

        public Task<bool> PuestoAtiendeTipoAsync(
            Guid lavaderoId, Guid puestoId, Guid tipoLavadoId, CancellationToken ct) =>
            throw new NotSupportedException();

        public Task<CatalogoLavadero?> ObtenerCatalogoAsync(
            Guid lavaderoId, CancellationToken ct) =>
            throw new NotSupportedException();
    }

    private sealed class OcupacionRepositorioFake : IOcupacionRepositorio
    {
        public List<Turno> Agregados { get; } = new();

        public int Guardados { get; private set; }

        public Task AgregarAsync(Turno turno, CancellationToken ct)
        {
            Agregados.Add(turno);
            return Task.CompletedTask;
        }

        public Task GuardarAsync(CancellationToken ct)
        {
            Guardados++;
            return Task.CompletedTask;
        }

        public Task<Turno?> ObtenerAsync(Guid turnoId, CancellationToken ct) =>
            throw new NotSupportedException();

        public Task<Turno?> ObtenerPorIdempotencyKeyAsync(
            string idempotencyKey, CancellationToken ct) => throw new NotSupportedException();

        public Task<IReadOnlyList<Turno>> ListarDelDiaAsync(
            Guid lavaderoId, DateTime desdeUtc, DateTime hastaUtc, CancellationToken ct) =>
            throw new NotSupportedException();

        public Task<IReadOnlyList<Turno>> ListarPorClienteAsync(
            Guid clienteId, CancellationToken ct) => throw new NotSupportedException();

        public Task<bool> TieneTurnosVigentesAsync(
            Guid lavaderoId, Guid puestoId, DateTime ahoraUtc, CancellationToken ct) =>
            throw new NotSupportedException();

        public Task<bool> TieneTurnosVigentesDelTipoAsync(
            Guid lavaderoId, Guid tipoLavadoId, DateTime ahoraUtc, CancellationToken ct) =>
            throw new NotSupportedException();

        public Task<IReadOnlyList<Turno>> ListarConfirmadosVencidosAsync(
            DateTime limiteUtc, CancellationToken ct) => throw new NotSupportedException();
    }

    private sealed class UnidadDeTrabajoFake : IUnidadDeTrabajo
    {
        public bool Ejecutada { get; private set; }

        public Task<T> EjecutarEnTransaccionAsync<T>(
            Func<CancellationToken, Task<T>> trabajo, CancellationToken ct)
        {
            Ejecutada = true;
            return trabajo(ct);
        }
    }

    private sealed class RegistroClientesFake : IRegistroClientes
    {
        public List<Cliente> Agregados { get; } = new();

        public Task AgregarAsync(Cliente cliente, CancellationToken ct)
        {
            Agregados.Add(cliente);
            return Task.CompletedTask;
        }
    }

    private sealed class OutboxFake : IOutbox
    {
        public List<object> Eventos { get; } = new();

        public void Encolar(EventoOcupacion evento) => Eventos.Add(evento);

        public void Encolar(EventoAgenda evento) => Eventos.Add(evento);

        public void Encolar(EventoMetricas evento) => Eventos.Add(evento);
    }

    private sealed class TokensFake : IObtenedorTokensMp
    {
        private readonly bool _noVinculado;

        public TokensFake(bool noVinculado) => _noVinculado = noVinculado;

        public int Llamadas { get; private set; }

        public Task<string> ObtenerTokenVigenteAsync(Guid lavaderoId, CancellationToken ct)
        {
            Llamadas++;

            return _noVinculado
                ? throw new MercadoPagoNoVinculadoException("El lavadero no vinculó Mercado Pago.")
                : Task.FromResult("token-lavadero");
        }

        public Task<string> RefrescarTokenAsync(Guid lavaderoId, CancellationToken ct) =>
            throw new NotSupportedException();
    }

    private sealed class EmisorComprobanteFake : IEmisorComprobante
    {
        private readonly bool _falla;

        public EmisorComprobanteFake(bool falla) => _falla = falla;

        public List<(Guid TurnoId, DateTime ConfirmadoEnUtc)> Emitidos { get; } = new();

        public void Emitir(Guid turnoId, DateTime confirmadoEnUtc)
        {
            if (_falla)
            {
                throw new ComprobanteNoEmitidoException("Falta la clave de cifrado.");
            }

            Emitidos.Add((turnoId, confirmadoEnUtc));
        }
    }

    private sealed class RelojFijo : TimeProvider
    {
        private readonly DateTime _ahora;

        public RelojFijo(DateTime ahora) => _ahora = ahora;

        public override DateTimeOffset GetUtcNow() => new(_ahora, TimeSpan.Zero);
    }
}
