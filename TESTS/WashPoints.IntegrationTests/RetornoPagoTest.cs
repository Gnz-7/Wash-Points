using System.Net;
using Microsoft.EntityFrameworkCore;
using WashPoints.Domain.Catalogo;
using WashPoints.Domain.Turnos;
using WashPoints.Infrastructure.Persistencia;
using WashPoints.IntegrationTests.Infra;
using Xunit;

namespace WashPoints.IntegrationTests;

/// <summary>
/// T-279/T-280: puente HTTPS del retorno del checkout móvil (slice-24,
/// D-24.11, CA-S24.9 a CA-S24.14).
///
/// Mercado Pago no acepta <c>washpoints://</c> en <c>back_urls</c>: vuelve al
/// puente con <c>status</c> y <c>external_reference</c>, y la página sólo
/// informa el estado y abre el deep link de la app. El endpoint no confirma
/// nada: el turno lo resuelve el webhook o <c>verificar-pago</c> (RB-1).
/// </summary>
[Trait("Categoría", "Integración")]
public sealed class RetornoPagoTest : IClassFixture<ContenedorPostgres>, IDisposable
{
    private const string DeepLink = "washpoints://pagos/retorno";

    private readonly ContenedorPostgres _baseDeDatos;

    public RetornoPagoTest(ContenedorPostgres baseDeDatos) => _baseDeDatos = baseDeDatos;

    public void Dispose() => LimpiarTablas().GetAwaiter().GetResult();

    private async Task LimpiarTablas() =>
        await _baseDeDatos.EjecutarSqlAsync("""
            TRUNCATE TABLE outbox, comprobantes, pagos, reembolsos, turnos, clientes,
                           puestos, tipos_lavado, horarios_atencion, puestos_tipos_lavado,
                           usuarios, lavaderos CASCADE;
            """);

    private WashPointsDbContext CrearContexto() =>
        new(new DbContextOptionsBuilder<WashPointsDbContext>()
            .UseNpgsql(_baseDeDatos.CadenaConexion)
            .Options);

    private CustomWebApplicationFactory CrearApi(string? urlRetornoApp = DeepLink) =>
        new(_baseDeDatos.CadenaConexion, builder =>
        {
            if (urlRetornoApp is not null)
            {
                builder.UseSetting("Pagos:UrlRetornoApp", urlRetornoApp);
            }
        });

    /// <summary>Siembra un turno pendiente_pago y devuelve su id.</summary>
    private async Task<Guid> SembrarPendienteAsync()
    {
        await using var contexto = CrearContexto();

        var lavadero = Lavadero.Crear("Lavadero Retorno");
        var puesto = Puesto.Crear(lavadero.Id, "Puesto 1");
        var tipo = TipoLavado.Crear(lavadero.Id, "Exterior", 30, 15000m, 3000m);
        var cliente = Cliente.Crear("Cliente Retorno");

        var inicio = DateTime.UtcNow.AddHours(2);
        var turno = Turno.CrearParaReserva(
            lavadero.Id, puesto.Id, cliente.Id, tipo.Id,
            inicio, inicio.AddMinutes(30), tipo.PrecioSena, tipo.PrecioTotal,
            DateTime.UtcNow.AddMinutes(5), $"clave-{Guid.NewGuid():N}");
        turno.RegistrarPreferenciaDePago("pref-retorno");

        contexto.AddRange(lavadero, puesto, tipo, cliente, turno);
        await contexto.SaveChangesAsync();

        return turno.Id;
    }

    private static async Task<string> CuerpoAsync(HttpResponseMessage respuesta) =>
        await respuesta.Content.ReadAsStringAsync();

    [Fact]
    public async Task ElRetornoAprobadoDevuelveLaPaginaConElDeepLink()
    {
        var turnoId = Guid.NewGuid();
        using var api = CrearApi();
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync(
            $"/api/pagos/retorno?status=approved&external_reference={turnoId}");

        Assert.Equal(HttpStatusCode.OK, respuesta.StatusCode);
        Assert.Equal("text/html", respuesta.Content.Headers.ContentType?.MediaType);
        Assert.True(respuesta.Headers.CacheControl?.NoStore);
        var html = await CuerpoAsync(respuesta);
        Assert.Contains("Pago aprobado", html);
        Assert.Contains(DeepLink, html);
        Assert.Contains("estado=approved", html);
        Assert.Contains(turnoId.ToString(), html);
    }

    [Fact]
    public async Task LaQueryDelTurnoTienePrecedenciaSobreLaReferenciaExterna()
    {
        var turnoId = Guid.NewGuid();
        using var api = CrearApi();
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync(
            $"/api/pagos/retorno?status=approved&turnoId={turnoId}&external_reference={Guid.NewGuid()}");

        var html = await CuerpoAsync(respuesta);
        Assert.Contains($"turnoId={turnoId}", html);
    }

    [Theory]
    [InlineData("pending", "estado=pending", "Pago pendiente")]
    [InlineData("in_process", "estado=pending", "Pago pendiente")]
    [InlineData("rejected", "estado=failure", "Pago no completado")]
    [InlineData("cancelled", "estado=failure", "Pago no completado")]
    [InlineData(null, "estado=failure", "Pago no completado")]
    public async Task LosEstadosDeMercadoPagoMapeanAlDeepLink(
        string? status,
        string estadoEsperado,
        string tituloEsperado)
    {
        using var api = CrearApi();
        using var cliente = api.CreateClient();

        var consulta = status is null ? string.Empty : $"?status={status}";
        var respuesta = await cliente.GetAsync($"/api/pagos/retorno{consulta}");

        var html = await CuerpoAsync(respuesta);
        Assert.Contains(estadoEsperado, html);
        Assert.Contains(tituloEsperado, html);
    }

    [Fact]
    public async Task SinUrlRetornoAppLaPaginaInformaSinEnlace()
    {
        using var api = CrearApi(urlRetornoApp: null);
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync(
            $"/api/pagos/retorno?status=approved&turnoId={Guid.NewGuid()}");

        Assert.Equal(HttpStatusCode.OK, respuesta.StatusCode);
        var html = await CuerpoAsync(respuesta);
        Assert.Contains("Pago aprobado", html);
        Assert.DoesNotContain("washpoints://", html);
    }

    [Fact]
    public async Task UnTurnoInvalidoNoRompeLaPagina()
    {
        using var api = CrearApi();
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync(
            "/api/pagos/retorno?status=approved&turnoId=no-es-un-guid");

        Assert.Equal(HttpStatusCode.OK, respuesta.StatusCode);
        var html = await CuerpoAsync(respuesta);
        Assert.Contains("estado=approved", html);
        Assert.DoesNotContain("turnoId=", html);
    }

    [Fact]
    public async Task UnUrlRetornoAppAjenoNoSePublica()
    {
        using var api = CrearApi("https://otra.app/retorno");
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync("/api/pagos/retorno?status=approved");

        var html = await CuerpoAsync(respuesta);
        Assert.DoesNotContain("otra.app", html);
        Assert.DoesNotContain("washpoints://", html);
    }

    [Fact]
    public async Task LaPaginaNoExponeDatosDelPago()
    {
        using var api = CrearApi();
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync(
            "/api/pagos/retorno?status=approved&payment_id=PAGO-SECRETO-123&external_reference=" +
            Guid.NewGuid());

        var html = await CuerpoAsync(respuesta);
        Assert.DoesNotContain("PAGO-SECRETO-123", html);
        Assert.DoesNotContain("access_token", html);
        Assert.DoesNotContain("refresh_token", html);
    }

    /// <summary>
    /// RB-1: el retorno del navegador no confirma nada. Aun con
    /// <c>status=approved</c>, el turno sigue <c>pendiente_pago</c> hasta que
    /// el webhook o <c>verificar-pago</c> lo resuelvan contra la pasarela.
    /// </summary>
    [Fact]
    public async Task ElRetornoAprobadoNoConfirmaElTurno()
    {
        var turnoId = await SembrarPendienteAsync();
        using var api = CrearApi();
        using var cliente = api.CreateClient();

        var respuesta = await cliente.GetAsync(
            $"/api/pagos/retorno?status=approved&external_reference={turnoId}");

        Assert.Equal(HttpStatusCode.OK, respuesta.StatusCode);

        await using var contexto = CrearContexto();
        var turno = await contexto.Turnos.SingleAsync(t => t.Id == turnoId);
        Assert.Equal(EstadoTurno.PendientePago, turno.Estado);
        Assert.Empty(await contexto.Pagos.ToListAsync());
        Assert.Empty(await contexto.Comprobantes.ToListAsync());
    }
}
