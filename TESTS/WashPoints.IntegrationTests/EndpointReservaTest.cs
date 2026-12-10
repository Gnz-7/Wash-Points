using System.Net;
using System.Net.Http.Json;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using WashPoints.Domain.Catalogo;
using WashPoints.Domain.MercadoPago;
using WashPoints.Domain.Puertos;
using WashPoints.Domain.Turnos;
using WashPoints.Infrastructure.Persistencia;
using WashPoints.IntegrationTests.Infra;
using WashPoints.UnitTests.Fakes;
using Xunit;

namespace WashPoints.IntegrationTests;

/// <summary>
/// T-15: el endpoint de reserva y la disponibilidad con el pendiente vigente.
///
/// CA-S1.1 — la reserva crea un <c>pendiente_pago</c> vigente que bloquea; la
/// disponibilidad lo muestra ocupado.
/// CA-1.2 / CA-S1.3 — mapeo de errores de la pasarela y de la reserva.
/// CA-S1.9 — un slot ya tomado responde 409.
///
/// Ver SPECS/slice-01-reserva-sena-mp.md §5 (T-15) y §6.
/// </summary>
[Trait("Categoría", "Integración")]
public sealed class EndpointReservaTest : IClassFixture<ContenedorPostgres>, IDisposable
{
    private readonly ContenedorPostgres _baseDeDatos;

    public EndpointReservaTest(ContenedorPostgres baseDeDatos) => _baseDeDatos = baseDeDatos;

    public void Dispose() => LimpiarTablas().GetAwaiter().GetResult();

    /// <summary>
    /// Día en que reservan los casos: mañana en hora local. Desde el slice-17 la
    /// reserva valida anticipación mínima y horizonte (D-17.5), así que una
    /// fecha fija del pasado ya no es aceptable.
    /// </summary>
    private static readonly DateOnly Dia = DateOnly.FromDateTime(DateTime.Now).AddDays(1);

    private async Task LimpiarTablas() =>
        await _baseDeDatos.EjecutarSqlAsync("""
            TRUNCATE TABLE pagos, turnos, clientes, puestos, tipos_lavado,
                           horarios_atencion, puestos_tipos_lavado, lavaderos CASCADE;
            """);

    private WashPointsDbContext CrearContexto() =>
        new(new DbContextOptionsBuilder<WashPointsDbContext>()
            .UseNpgsql(_baseDeDatos.CadenaConexion)
            .Options);

    private async Task<(Guid LavaderoId, Guid PuestoId, Guid TipoId, Guid ClienteId)> SembrarAsync()
    {
        await using var contexto = CrearContexto();

        var lavadero = Lavadero.Crear("Lavadero Central");
        var puesto = Puesto.Crear(lavadero.Id, "Puesto 1");
        var tipo = TipoLavado.Crear(lavadero.Id, "Exterior", 30, 15000m, 3000m);
        var cliente = Cliente.Crear("Cliente de Prueba");

        contexto.AddRange(lavadero, puesto, tipo, cliente);

        // Sin franjas el lavadero está cerrado y toda reserva responde 422
        // (D-17.2): los casos siembran la jornada del día que reservan.
        contexto.HorariosAtencion.Add(FranjaAtencion.Crear(
            lavadero.Id,
            DiaSemana(Dia),
            new TimeOnly(8, 0),
            new TimeOnly(20, 0),
            DateTime.UtcNow));

        await contexto.SaveChangesAsync();

        return (lavadero.Id, puesto.Id, tipo.Id, cliente.Id);
    }

    /// <summary>Día ISO-8601 del calendario de atención (domingo = 7).</summary>
    private static int DiaSemana(DateOnly fecha) =>
        fecha.DayOfWeek == DayOfWeek.Sunday ? 7 : (int)fecha.DayOfWeek;

    /// <summary>Instante local del día de los casos, en formato ISO sin zona.</summary>
    private static string Inicio(int hora, int minuto = 0) =>
        $"{Dia:yyyy-MM-dd}T{hora:00}:{minuto:00}:00";

    private CustomWebApplicationFactory CrearApi(PasarelaPagosFakeSimulada pasarela) =>
        CrearApi(pasarela, tokens: null);

    /// <summary>
    /// API de los casos con un <see cref="IObtenedorTokensMp"/> opcional: los
    /// tests del token del lavadero (slice-20, D-20.8) lo re-registran en
    /// ConfigureTestServices para ganar sobre el laxo por defecto de la
    /// factory.
    /// </summary>
    private CustomWebApplicationFactory CrearApi(
        PasarelaPagosFakeSimulada pasarela,
        IObtenedorTokensMp? tokens,
        string? puente = null,
        string? app = null,
        string? web = null)
    {
        return new(_baseDeDatos.CadenaConexion, builder =>
        {
            builder.UseSetting("ConnectionStrings:Postgres", _baseDeDatos.CadenaConexion);
            if (puente is not null)
            {
                builder.UseSetting("Pagos:UrlRetornoPuente", puente);
            }

            if (app is not null)
            {
                builder.UseSetting("Pagos:UrlRetornoApp", app);
            }

            if (web is not null)
            {
                builder.UseSetting("Pagos:UrlWeb", web);
            }

            builder.ConfigureServices(servicios =>
            {
                servicios.RemoveAll<IPasarelaPagos>();
                servicios.AddSingleton<IPasarelaPagos>(pasarela);
            });
            if (tokens is not null)
            {
                builder.ConfigureTestServices(servicios =>
                {
                    servicios.RemoveAll<IObtenedorTokensMp>();
                    servicios.AddSingleton<IObtenedorTokensMp>(tokens);
                });
            }
        });
    }

    private static object Cuerpo(Guid puestoId, Guid tipoId, Guid clienteId, string inicioLocal) => new
    {
        puestoId,
        tipoLavadoId = tipoId,
        clienteId,
        inicio = inicioLocal,
    };

    [Fact]
    public async Task ReservarDevuelve201ConElTurnoPendiente()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela);
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));

        Assert.Equal(HttpStatusCode.Created, respuesta.StatusCode);
        var creado = await respuesta.Content.ReadFromJsonAsync<RespuestaTurno>();
        Assert.NotNull(creado);
        Assert.Equal("pendiente_pago", creado!.estado);
        Assert.False(string.IsNullOrWhiteSpace(creado.mpPreferenceId));
    }

    [Fact]
    public async Task LaDisponibilidadMuestraElPendienteVigenteComoOcupado()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela);
        using var cliente = api.CreateClient();

        var alta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));
        Assert.Equal(HttpStatusCode.Created, alta.StatusCode);

        var ocupados = await cliente.GetFromJsonAsync<List<RespuestaDisponibilidad>>(
            $"/api/lavaderos/{lavaderoId}/disponibilidad?desde={Inicio(9)}&hasta={Inicio(12)}");

        Assert.NotNull(ocupados);
        var intervalo = Assert.Single(ocupados!);
        Assert.Equal(Inicio(10), intervalo.desde);
    }

    [Fact]
    public async Task UnSlotYaTomadoDevuelve409()
    {
        var (lavaderoId, puestoId, tipoId, _) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela);
        using var cliente = api.CreateClient();

        var primero = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, Guid.NewGuid(), Inicio(10)));
        Assert.Equal(HttpStatusCode.Created, primero.StatusCode);

        var segundo = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, Guid.NewGuid(), Inicio(10)));

        Assert.Equal(HttpStatusCode.Conflict, segundo.StatusCode);
    }

    /// <summary>
    /// Cancelar libera el slot y la clave de idempotencia: el mismo cliente puede
    /// volver a reservar el mismo puesto y horario y recibe un turno nuevo con su
    /// propio checkout (SPECS/slice-01 §3).
    /// </summary>
    [Fact]
    public async Task TrasCancelarSePuedeReservarDeNuevoElMismoSlot()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela);

        // El token de cliente lleva el mismo id del cuerpo: la cancelación
        // resuelve la propiedad del turno desde el token (D-06.3).
        using var cliente = api.CrearClienteDeCliente(clienteId);

        var alta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));
        Assert.Equal(HttpStatusCode.Created, alta.StatusCode);
        var primero = await alta.Content.ReadFromJsonAsync<RespuestaTurno>();
        Assert.NotNull(primero);

        var cancelacion = await cliente.PostAsync(
            $"/api/turnos/{primero!.id}/cancelar",
            content: null);
        Assert.Equal(HttpStatusCode.OK, cancelacion.StatusCode);

        var reintento = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));

        Assert.Equal(HttpStatusCode.Created, reintento.StatusCode);
        var segundo = await reintento.Content.ReadFromJsonAsync<RespuestaTurno>();
        Assert.NotNull(segundo);
        Assert.NotEqual(primero.id, segundo!.id);
        Assert.Equal("pendiente_pago", segundo.estado);
        Assert.False(string.IsNullOrWhiteSpace(segundo.initPoint));
    }

    [Fact]
    public async Task ConRetornoMovilLaPreferenciaVuelveAlPuenteConElTurno()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(
            pasarela,
            tokens: null,
            puente: "https://api.test/api/pagos/retorno",
            app: "washpoints://pagos/retorno");
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));

        Assert.Equal(HttpStatusCode.Created, respuesta.StatusCode);
        var creado = await respuesta.Content.ReadFromJsonAsync<RespuestaTurno>();
        var preferencia = Assert.Single(pasarela.PreferenciasCreadas);
        // El puente es la única URL que ve Mercado Pago: washpoints:// nunca
        // viaja en back_urls (slice-24, D-24.10).
        Assert.Equal(
            $"https://api.test/api/pagos/retorno?turnoId={creado!.id}",
            preferencia.UrlRetorno);
    }

    [Fact]
    public async Task ConPuenteNoHttpsLaPreferenciaConservaElRetornoWeb()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(
            pasarela,
            tokens: null,
            puente: "http://api.test/api/pagos/retorno",
            app: "washpoints://pagos/retorno",
            web: "https://web.test");
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));

        Assert.Equal(HttpStatusCode.Created, respuesta.StatusCode);
        var creado = await respuesta.Content.ReadFromJsonAsync<RespuestaTurno>();
        var preferencia = Assert.Single(pasarela.PreferenciasCreadas);
        // Un puente inválido (no HTTPS) no rompe la reserva: se cae al retorno
        // web de slice-22.
        Assert.Equal(
            $"https://web.test/turnos/{creado!.id}/comprobante?origen=mp",
            preferencia.UrlRetorno);
    }

    [Fact]
    public async Task UnRequestInvalidoDevuelve400()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela);
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, ""));

        Assert.Equal(HttpStatusCode.BadRequest, respuesta.StatusCode);
    }

    [Fact]
    public async Task SinVinculacionLaReservaResponde422MercadoPagoNoVinculado()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela, tokens: new TokensEstrictos());
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));

        Assert.Equal(HttpStatusCode.UnprocessableEntity, respuesta.StatusCode);
        var cuerpo = await respuesta.Content.ReadFromJsonAsync<Dictionary<string, string>>();
        Assert.Equal("mercadopago_no_vinculado", cuerpo!["error"]);

        await using var verificacion = CrearContexto();
        Assert.Empty(await verificacion.Turnos.ToListAsync());
    }

    [Fact]
    public async Task ConVinculacionLaReservaUsaElTokenDelLavaderoYDevuelveElMontoDeLaSena()
    {
        var (lavaderoId, puestoId, tipoId, clienteId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela, tokens: new TokensDeLavadero("token-descifrado-del-lavadero"));
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos",
            Cuerpo(puestoId, tipoId, clienteId, Inicio(10)));

        Assert.Equal(HttpStatusCode.Created, respuesta.StatusCode);
        var creado = await respuesta.Content.ReadFromJsonAsync<RespuestaTurno>();
        Assert.NotNull(creado);
        Assert.False(string.IsNullOrWhiteSpace(creado!.initPoint));
        Assert.Equal(3000m, creado.montoSena);
        Assert.Contains("token-descifrado-del-lavadero", pasarela.TokensUsados);
    }

    private sealed record RespuestaTurno(
        Guid id,
        string estado,
        string? mpPreferenceId,
        decimal precioSena,
        string? initPoint,
        decimal montoSena);

    private sealed record RespuestaDisponibilidad(
        Guid turnoId,
        Guid puestoId,
        string origen,
        string desde,
        string hasta);

    /// <summary>Sin cuenta vinculada: la reserva debe responder 422 (D-20.4).</summary>
    private sealed class TokensEstrictos : IObtenedorTokensMp
    {
        public Task<string> ObtenerTokenVigenteAsync(Guid lavaderoId, CancellationToken ct) =>
            throw new MercadoPagoNoVinculadoException(
                "El lavadero no vinculó su cuenta de Mercado Pago.");

        public Task<string> RefrescarTokenAsync(Guid lavaderoId, CancellationToken ct) =>
            throw new MercadoPagoNoVinculadoException(
                "El lavadero no vinculó su cuenta de Mercado Pago.");
    }

    /// <summary>Devuelve un token fijo: el test lo busca en la pasarela fake.</summary>
    private sealed class TokensDeLavadero(string token) : IObtenedorTokensMp
    {
        public Task<string> ObtenerTokenVigenteAsync(Guid lavaderoId, CancellationToken ct) =>
            Task.FromResult(token);

        public Task<string> RefrescarTokenAsync(Guid lavaderoId, CancellationToken ct) =>
            Task.FromResult(token);
    }
}
