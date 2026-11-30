using System.Net;
using System.Net.Http.Json;
using System.Text;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.EntityFrameworkCore;
using Microsoft.AspNetCore.Mvc.Testing;
using WashPoints.Domain.Catalogo;
using WashPoints.Domain.MercadoPago;
using WashPoints.Domain.Puertos;
using WashPoints.Domain.Turnos;
using WashPoints.Infrastructure.Persistencia;
using WashPoints.Infrastructure.Tiempo;
using WashPoints.IntegrationTests.Infra;
using WashPoints.UnitTests.Fakes;
using Xunit;

namespace WashPoints.IntegrationTests;

/// <summary>
/// T-36 y slice-22: demanda espontánea (CU-07) con cobro de seña.
///
/// CA-S3.2 — el solapamiento con un turno vigente da 409 sin crear.
/// CA-S3.6 — la disponibilidad integra `app` y `espontanea` por igual.
/// CA-S3.7 — la entrada inválida da 400 y no persiste nada.
/// CA-S22.1 — efectivo: el turno nace `confirmado` con seña y comprobante.
/// CA-S22.2 — Mercado Pago: el turno nace `pendiente_pago` con preferencia.
/// CA-S22.3 — Mercado Pago sin seña configurada da 422.
///
/// Ver SPECS/slice-03-sincronizacion-rb2.md §5 (T-36) y RB-1/RB-3.
/// </summary>
[Trait("Categoría", "Integración")]
public sealed class DemandaEspontaneaTest : IClassFixture<ContenedorPostgres>, IDisposable
{
    private static readonly string ClaveCifrado =
        Convert.ToBase64String(Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef"));

    private readonly ContenedorPostgres _baseDeDatos;

    public DemandaEspontaneaTest(ContenedorPostgres baseDeDatos) => _baseDeDatos = baseDeDatos;

    public void Dispose() => LimpiarTablas().GetAwaiter().GetResult();

    private async Task LimpiarTablas() =>
        await _baseDeDatos.EjecutarSqlAsync("""
            TRUNCATE TABLE outbox, comprobantes, pagos, turnos, clientes, puestos, tipos_lavado, lavaderos CASCADE;
            """);

    private WashPointsDbContext CrearContexto() =>
        new(new DbContextOptionsBuilder<WashPointsDbContext>()
            .UseNpgsql(_baseDeDatos.CadenaConexion)
            .Options);

    private async Task<(Guid LavaderoId, Guid PuestoId, Guid TipoId)> SembrarAsync(
        decimal precioSena = 3000m)
    {
        await using var contexto = CrearContexto();

        var lavadero = Lavadero.Crear("Lavadero Central");
        var puesto = Puesto.Crear(lavadero.Id, "Puesto 1");
        var tipo = TipoLavado.Crear(lavadero.Id, "Exterior", 30, 15000m, precioSena);

        contexto.AddRange(lavadero, puesto, tipo);
        await contexto.SaveChangesAsync();

        return (lavadero.Id, puesto.Id, tipo.Id);
    }

    /// <summary>Siembra un turno confirmado (de app) que ya ocupa el intervalo.</summary>
    private async Task SembrarTurnoConfirmadoAsync(Guid lavaderoId, Guid puestoId, Guid tipoId, string inicioLocal)
    {
        await using var contexto = CrearContexto();

        var inicioUtc = ConversorHorario.AUtc(DateTime.Parse(inicioLocal));
        var turno = Turno.Crear(
            lavaderoId, puestoId, Guid.NewGuid(), tipoId,
            inicioUtc, inicioUtc.AddMinutes(30), precioSena: 3000m, precioTotal: 15000m);
        turno.TransicionarA(EstadoTurno.Confirmado);

        contexto.Turnos.Add(turno);
        await contexto.SaveChangesAsync();
    }

    private CustomWebApplicationFactory CrearApi(PasarelaPagosFakeSimulada pasarela) =>
        new(_baseDeDatos.CadenaConexion, builder =>
        {
            builder.UseSetting("ConnectionStrings:Postgres", _baseDeDatos.CadenaConexion);
            // El camino de efectivo emite el comprobante en la misma transacción
            // (RB-3): sin clave de cifrado el alta debe fallar, así que el test
            // siempre la configura.
            builder.UseSetting("Comprobantes:ClaveCifrado", ClaveCifrado);

            builder.ConfigureServices(servicios =>
            {
                servicios.RemoveAll<IPasarelaPagos>();
                servicios.AddSingleton<IPasarelaPagos>(pasarela);
            });
        });

    private static object Cuerpo(
        Guid puestoId,
        Guid tipoId,
        string inicioLocal,
        string? medioSena = null) => new
    {
        puestoId,
        tipoLavadoId = tipoId,
        inicio = inicioLocal,
        medioSena,
    };

    private async Task<int> ContarFilasAsync(string tabla)
    {
        var total = await _baseDeDatos.ConsultarEscalarAsync<long>($"SELECT COUNT(*) FROM {tabla}");
        return (int)total;
    }

    [Fact]
    public async Task DemandaEspontaneaEnEfectivoCreaTurnoConfirmadoConComprobante()
    {
        var (lavaderoId, puestoId, tipoId) = await SembrarAsync();
        await SembrarTurnoConfirmadoAsync(lavaderoId, puestoId, tipoId, "2026-10-10T08:00:00");
        using var api = CrearApi(new PasarelaPagosFakeSimulada());
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(puestoId, tipoId, "2026-10-10T10:00:00"));

        Assert.Equal(HttpStatusCode.Created, respuesta.StatusCode);
        var creado = await respuesta.Content.ReadFromJsonAsync<RespuestaEspontanea>();
        Assert.NotNull(creado);
        Assert.Equal("confirmado", creado!.estado);
        Assert.Equal(3000m, creado.precioSena);
        Assert.False(string.IsNullOrWhiteSpace(creado.qr));
        Assert.False(string.IsNullOrWhiteSpace(creado.codigo));
        Assert.NotNull(creado.comprobanteExpiraEn);
        Assert.Null(creado.initPoint);

        var origen = await _baseDeDatos.ConsultarEscalarAsync<string>(
            $"SELECT origen FROM turnos WHERE id = '{creado.id}'");
        Assert.Equal("espontanea", origen);

        // RB-1/RB-3: la seña quedó registrada y el comprobante emitido junto al
        // alta; el pago con pasarela no participa del camino en efectivo.
        Assert.Equal(1, await ContarFilasAsync("comprobantes"));
        Assert.Equal(0, await ContarFilasAsync("pagos"));

        var ocupados = await cliente.GetFromJsonAsync<List<RespuestaDisponibilidad>>(
            $"/api/lavaderos/{lavaderoId}/disponibilidad?desde=2026-10-10T07:00:00&hasta=2026-10-10T11:00:00");

        Assert.NotNull(ocupados);
        var origenes = ocupados!.Select(o => o.origen).ToHashSet();
        Assert.Contains("app", origenes);
        Assert.Contains("espontanea", origenes);
        Assert.Contains(ocupados, o => o.desde == "2026-10-10T10:00:00");
    }

    [Fact]
    public async Task DemandaEspontaneaConMercadoPagoQuedaPendienteYPidePreferencia()
    {
        var (lavaderoId, puestoId, tipoId) = await SembrarAsync();
        var pasarela = new PasarelaPagosFakeSimulada();
        using var api = CrearApi(pasarela);
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(puestoId, tipoId, "2026-10-10T10:00:00", medioSena: "mercadopago"));

        Assert.Equal(HttpStatusCode.Created, respuesta.StatusCode);
        var creado = await respuesta.Content.ReadFromJsonAsync<RespuestaEspontanea>();
        Assert.NotNull(creado);
        Assert.Equal("pendiente_pago", creado!.estado);
        Assert.Equal(3000m, creado.precioSena);
        Assert.StartsWith("https://checkout.test/", creado.initPoint);
        Assert.False(string.IsNullOrWhiteSpace(creado.mpPreferenceId));
        Assert.Null(creado.qr);

        // La preferencia se pidió con la seña del catálogo y el turno la guardó.
        var preferencia = Assert.Single(pasarela.PreferenciasCreadas);
        Assert.Equal(creado.id, preferencia.TurnoId);
        Assert.Equal(3000m, preferencia.Monto);

        var preferenciaPersistida = await _baseDeDatos.ConsultarEscalarAsync<string>(
            $"SELECT mp_preference_id FROM turnos WHERE id = '{creado.id}'");
        Assert.Equal(creado.mpPreferenceId, preferenciaPersistida);

        // El comprobante lo emite el webhook al acreditarse el pago, no el alta.
        Assert.Equal(0, await ContarFilasAsync("comprobantes"));
    }

    [Fact]
    public async Task DemandaEspontaneaConMedioSenaInvalidoDevuelve400()
    {
        var (lavaderoId, puestoId, tipoId) = await SembrarAsync();
        using var api = CrearApi(new PasarelaPagosFakeSimulada());
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(puestoId, tipoId, "2026-10-10T10:00:00", medioSena: "tarjeta"));

        Assert.Equal(HttpStatusCode.BadRequest, respuesta.StatusCode);
        var error = await respuesta.Content.ReadFromJsonAsync<RespuestaError>();
        Assert.Equal("medio_sena_invalido", error!.error);
        Assert.Equal(0, await ContarFilasAsync("turnos"));
    }

    [Fact]
    public async Task DemandaEspontaneaConMercadoPagoSinSenaDevuelve422()
    {
        var (lavaderoId, puestoId, tipoId) = await SembrarAsync();
        // El dominio exige seña > 0 al crear o editar un tipo: una seña en cero
        // sólo puede venir de datos heredados, así que se simula por SQL.
        await _baseDeDatos.EjecutarSqlAsync(
            $"UPDATE tipos_lavado SET precio_sena = 0 WHERE id = '{tipoId}'");
        using var api = CrearApi(new PasarelaPagosFakeSimulada());
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(puestoId, tipoId, "2026-10-10T10:00:00", medioSena: "mercadopago"));

        Assert.Equal(HttpStatusCode.UnprocessableEntity, respuesta.StatusCode);
        var error = await respuesta.Content.ReadFromJsonAsync<RespuestaError>();
        Assert.Equal("sena_no_configurada", error!.error);
        Assert.Equal(0, await ContarFilasAsync("turnos"));
        Assert.Equal(0, await ContarFilasAsync("comprobantes"));
    }

    [Fact]
    public async Task DemandaEspontaneaSobrePuestoOcupadoDevuelve409YNoCrea()
    {
        var (lavaderoId, puestoId, tipoId) = await SembrarAsync();
        await SembrarTurnoConfirmadoAsync(lavaderoId, puestoId, tipoId, "2026-10-10T10:00:00");
        var antes = await ContarFilasAsync("turnos");
        using var api = CrearApi(new PasarelaPagosFakeSimulada());
        using var cliente = api.CreateClient();

        var respuesta = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(puestoId, tipoId, "2026-10-10T10:00:00"));

        Assert.Equal(HttpStatusCode.Conflict, respuesta.StatusCode);
        var error = await respuesta.Content.ReadFromJsonAsync<RespuestaError>();
        Assert.Equal("slot_ya_ocupado", error!.error);
        Assert.Equal(antes, await ContarFilasAsync("turnos"));
    }

    [Fact]
    public async Task DemandaEspontaneaConDatosInvalidosDevuelve400()
    {
        var (lavaderoId, puestoId, tipoId) = await SembrarAsync();
        using var api = CrearApi(new PasarelaPagosFakeSimulada());
        using var cliente = api.CreateClient();

        var sinPuesto = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(Guid.Empty, tipoId, "2026-10-10T10:00:00"));
        Assert.Equal(HttpStatusCode.BadRequest, sinPuesto.StatusCode);

        var inicioInvalido = await cliente.PostAsJsonAsync(
            $"/api/lavaderos/{lavaderoId}/turnos-espontaneos",
            Cuerpo(puestoId, tipoId, "no-es-una-fecha"));
        Assert.Equal(HttpStatusCode.BadRequest, inicioInvalido.StatusCode);

        Assert.Equal(0, await ContarFilasAsync("turnos"));
    }

    private sealed record RespuestaEspontanea(
        Guid id,
        string estado,
        Guid puestoId,
        string desde,
        string hasta,
        decimal precioSena,
        string? mpPreferenceId,
        string? initPoint,
        string? qr,
        string? codigo,
        DateTime? comprobanteExpiraEn);

    private sealed record RespuestaDisponibilidad(Guid turnoId, Guid puestoId, string origen, string desde, string hasta);

    private sealed record RespuestaError(string error);
}
