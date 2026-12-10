using System.Security.Claims;
using System.Globalization;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.EntityFrameworkCore;
using Microsoft.IdentityModel.Tokens;
using WashPoints.Api;
using WashPoints.Api.Hubs;
using WashPoints.Api.Seguridad;
using WashPoints.Application.Agenda;
using WashPoints.Application.Cancelacion;
using WashPoints.Application.Catalogo;
using WashPoints.Application.Comprobantes;
using WashPoints.Application.Espontanea;
using WashPoints.Application.Geo;
using WashPoints.Application.Horarios;
using WashPoints.Application.Metricas;
using WashPoints.Application.MisTurnos;
using WashPoints.Application.Pagos;
using WashPoints.Application.Reembolsos;
using WashPoints.Application.ReservarTurno;
// El alta de cuentas (slice-08) trae una `UbicacionInvalidaException` propia que
// choca de nombre con la de Geo; se califica el namespace en vez de importarlo.
using Registro = WashPoints.Application.Registro;
using WashPoints.Application.Seguridad;
using WashPoints.Domain.Catalogo;
using WashPoints.Domain.Comprobantes;
using WashPoints.Domain.Geo;
using WashPoints.Domain.MercadoPago;
using WashPoints.Domain.Metricas;
using WashPoints.Domain.MisTurnos;
using WashPoints.Domain.Ocupacion;
using WashPoints.Domain.Puertos;
using WashPoints.Domain.Reembolsos;
using WashPoints.Domain.Seguridad;
using WashPoints.Domain.Tiempo;
using WashPoints.Domain.Turnos;
using WashPoints.Infrastructure.Comprobantes;
using WashPoints.Infrastructure.Geo;
using WashPoints.Infrastructure.MercadoPago;
using WashPoints.Infrastructure.Pagos;
using WashPoints.Infrastructure.Persistencia;
using WashPoints.Infrastructure.Seguridad;
using WashPoints.Infrastructure.Tiempo;

var builder = WebApplication.CreateBuilder(args);

// Persistencia y servicios del dominio. El DbContext es scoped, igual que los
// servicios que dependen de él: un "request HTTP" == un contexto == una
// transacción.
var connectionString = builder.Configuration.GetConnectionString("Postgres")
    ?? throw new InvalidOperationException(
        "Falta la connection string 'Postgres' en la configuración.");

builder.Services.AddDbContext<WashPointsDbContext>(options =>
    options.UseNpgsql(connectionString));

builder.Services.AddScoped<IDisponibilidadConsulta, DisponibilidadConsulta>();
// Política de reembolso (SPECS/slice-14 D-14.6): 120 minutos de anticipación y
// 100 % de la seña por defecto. El constructor valida y falla al arrancar si la
// configuración trae un rango imposible, nunca con un cliente cancelando.
var opcionesReembolso = builder.Configuration
    .GetSection(OpcionesReembolso.Seccion)
    .Get<OpcionesReembolso>() ?? new OpcionesReembolso();
builder.Services.AddSingleton(new PoliticaReembolso(opcionesReembolso));
builder.Services.AddSingleton(opcionesReembolso);
builder.Services.AddScoped<IReembolsoRepositorio, ReembolsoRepositorio>();
builder.Services.AddScoped<ProcesarReembolsosServicio>();
builder.Services.AddScoped<CancelacionClienteServicio>();
builder.Services.AddScoped<IConsultaMisTurnos, ConsultaMisTurnos>();
builder.Services.AddScoped<MisTurnosServicio>();

builder.Services.AddScoped<IOcupacionRepositorio, OcupacionRepositorio>();
builder.Services.AddScoped<IUnidadDeTrabajo, UnidadDeTrabajo>();
builder.Services.AddScoped<IConsultaCatalogo, ConsultaCatalogo>();

// Gestión de puestos y agenda (CU-05/CU-06, slice-04).
builder.Services.AddScoped<IPuestoRepositorio, PuestoRepositorio>();
builder.Services.AddScoped<ITipoLavadoRepositorio, TipoLavadoRepositorio>();

// Horarios de atención y compatibilidad puesto ↔ tipo (slice-17, R-1 y R-4).
builder.Services.AddScoped<IHorarioRepositorio, HorarioRepositorio>();
builder.Services.AddScoped<IConsultaAgenda, ConsultaAgenda>();
// Detalle legible del turno que devuelve el canje del comprobante (RB-3).
builder.Services.AddScoped<IDetalleTurnoValidadoConsulta, DetalleTurnoValidadoConsulta>();
builder.Services.AddScoped<GestionPuestosServicio>();
builder.Services.AddScoped<GestionHorariosServicio>();
builder.Services.AddScoped<ServicioSlots>();
builder.Services.AddScoped<GestionTiposLavadoServicio>();
builder.Services.AddScoped<AgendaServicio>();
builder.Services.AddScoped<CierreAgendaServicio>();
builder.Services.AddScoped<IMetricasConsulta, ConsultaMetricas>();
builder.Services.AddScoped<MetricasServicio>();

// Búsqueda por proximidad (CU-01, US-C07, slice-07) y geocodificación real (slice-16).
builder.Services.AddScoped<IBusquedaLavaderos, ConsultaBusquedaLavaderos>();
var opcionesMapas = builder.Configuration
    .GetSection(OpcionesMapas.Seccion)
    .Get<OpcionesMapas>() ?? new OpcionesMapas();
builder.Services.AddSingleton(opcionesMapas);
if (opcionesMapas.EstaConfigurado)
{
    builder.Services.AddHttpClient("mapas", cliente =>
        cliente.Timeout = TimeSpan.FromSeconds(4));
    builder.Services.AddScoped<IGeocodificador>(servicios =>
        new GeocodificadorMapTiler(
            opcionesMapas,
            servicios.GetRequiredService<IHttpClientFactory>().CreateClient("mapas"),
            servicios.GetRequiredService<TimeProvider>()));
}
else
{
    builder.Services.AddScoped<IGeocodificador, GeocodificadorStub>();
}

builder.Services.AddScoped<BusquedaLavaderosServicio>();

builder.Services.AddScoped<ReservaServicio>();
builder.Services.AddScoped<WebhookPagoServicio>();
builder.Services.AddScoped<RespaldoYExpiracionServicio>();

// Demanda espontánea (CU-07, slice-03): escribe el cliente anónimo y la outbox
// por el mismo Change Tracker que el turno, en un único commit (D8/D12).
builder.Services.AddScoped<IRegistroClientes, RegistroClientes>();
builder.Services.AddScoped<IOutbox, OutboxRepositorio>();
builder.Services.AddScoped<RegistrarDemandaEspontaneaServicio>();

// Pasarela de pagos (slice-15, adaptada en slice-20 D-20.4): la preferencia
// se crea y el pago se verifica con el token de Mercado Pago del LAVADERO
// (resuelto por turno), así que el adaptador no necesita credenciales
// globales: se registra siempre (D-20.6, ninguna credencial bloquea el
// arranque). `Pagos:AccessToken` queda obsoleto; `Pagos:WebhookSecret`
// mantiene la firma del webhook y `Pagos:UrlNotificacion`/`UrlRetorno`
// siguen siendo documentales/configurables.
var opcionesMercadoPago = builder.Configuration
    .GetSection(OpcionesMercadoPago.Seccion)
    .Get<OpcionesMercadoPago>() ?? new OpcionesMercadoPago();
builder.Services.AddSingleton(opcionesMercadoPago);
builder.Services.AddSingleton<MercadoPago.Http.IHttpClient>(
    _ => new MercadoPago.Http.DefaultHttpClient());
builder.Services.AddScoped<IPasarelaPagos, PasarelaPagosMercadoPago>();

// Vinculación OAuth de Mercado Pago por lavadero (slice-20, D-20.3): los
// tokens viven cifrados en la fila del lavadero; ninguna credencial bloquea el
// arranque (D-20.6) — el bloqueo es de acción (503 al vincular). La sección
// "MercadoPago" (credenciales de app + clave de tokens) es independiente de
// "Pagos" (seña del slice-15).
var opcionesVinculacionMp = builder.Configuration
    .GetSection(OpcionesVinculacionMp.Seccion)
    .Get<OpcionesVinculacionMp>() ?? new OpcionesVinculacionMp();
builder.Services.AddSingleton(opcionesVinculacionMp);
builder.Services.AddSingleton<ICifradorTokensMp>(
    _ => new CifradorTokensMp(opcionesVinculacionMp.ClaveTokens));
builder.Services.AddHttpClient("mercadopago-oauth", http =>
{
    http.BaseAddress = new Uri("https://api.mercadopago.com");
});
builder.Services.AddScoped<VinculacionMpServicio>(servicios => new VinculacionMpServicio(
    servicios.GetRequiredService<WashPointsDbContext>(),
    opcionesVinculacionMp,
    servicios.GetRequiredService<ICifradorTokensMp>(),
    servicios.GetRequiredService<IHttpClientFactory>().CreateClient("mercadopago-oauth"),
    servicios.GetRequiredService<TimeProvider>()));
// D-20.8: el mismo servicio es la puerta de los tokens que la reserva, el
// webhook y el worker de reembolsos usan con la cuenta del lavadero.
builder.Services.AddScoped<IObtenedorTokensMp>(servicios =>
    servicios.GetRequiredService<VinculacionMpServicio>());

// Configuración del ciclo de vida de la seña (sección "Pagos").
var opcionesPago = builder.Configuration.GetSection("Pagos").Get<OpcionesPago>()
    ?? new OpcionesPago();
builder.Services.AddSingleton(opcionesPago);

// Retorno móvil del checkout (slice-24, D-24.9): exige el puente HTTPS y el
// deep link. Un valor inválido no bloquea el arranque (la reserva cae al
// retorno web), pero conviene verlo en los logs antes de confiar en el flujo.
var puenteConfigurado = !string.IsNullOrWhiteSpace(opcionesPago.UrlRetornoPuente);
var appConfigurada = !string.IsNullOrWhiteSpace(opcionesPago.UrlRetornoApp);
var puenteValido =
    Uri.TryCreate(opcionesPago.UrlRetornoPuente?.Trim(), UriKind.Absolute, out var puenteRetorno) &&
    string.Equals(puenteRetorno.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
var appValida = opcionesPago.UrlRetornoApp?.TrimStart()
    .StartsWith("washpoints://", StringComparison.OrdinalIgnoreCase) == true;

if (puenteConfigurado != appConfigurada || (puenteConfigurado && !(puenteValido && appValida)))
{
    using var loggerFactory = LoggerFactory.Create(logging => logging.AddConsole());
    loggerFactory.CreateLogger("WashPoints.Pagos").LogWarning(
        "El retorno móvil del checkout está incompleto: {Puente} debe ser una URL HTTPS pública y {App} " +
        "un deep link washpoints://. El checkout seguirá usando el retorno web.",
        "Pagos:UrlRetornoPuente",
        "Pagos:UrlRetornoApp");
}

// Ventana de llegada del cierre de agenda (sección "Agenda", slice-04 T-47).
var opcionesAgenda = builder.Configuration.GetSection(OpcionesAgenda.Seccion).Get<OpcionesAgenda>()
    ?? new OpcionesAgenda();
builder.Services.AddSingleton(opcionesAgenda);

// Conversión UTC ↔ hora local del lavadero para las reglas de reserva
// (slice-17, D-17.5). Application la consume por puerto; hay una sola zona.
builder.Services.AddSingleton<IConversorHorario, ConversorHorarioPort>();

// Horarios de atención por defecto del alta (sección "Horarios", slice-17
// D-17.2): lun–sáb 08:00–20:00 si la sección no existe.
var seccionHorarios = builder.Configuration.GetSection(OpcionesHorarios.Seccion);
var opcionesHorarios = seccionHorarios.Get<OpcionesHorarios>() ?? new OpcionesHorarios();
if (!seccionHorarios.Exists())
{
    using var loggerFactory = LoggerFactory.Create(logging => logging.AddConsole());
    loggerFactory.CreateLogger("WashPoints.Horarios").LogWarning(
        "No existe la sección de configuración {Seccion}; se siembran los horarios por defecto.",
        OpcionesHorarios.Seccion);
}

builder.Services.AddSingleton(opcionesHorarios);

// Comprobantes (RB-3, slice-02): generador de tokens, cifrado del token en
// reposo y emisión enganchada a la confirmación de la seña. La clave AES-256 va
// por variable de entorno (Comprobantes:ClaveCifrado, nunca en el repo,
// AGENTS §3.4); si falta, la emisión falla de forma explícita (CU-04).
var opcionesComprobante = builder.Configuration.GetSection("Comprobantes").Get<OpcionesComprobante>()
    ?? new OpcionesComprobante();
builder.Services.AddSingleton(opcionesComprobante);
builder.Services.AddSingleton<IGeneradorComprobante, GeneradorComprobante>();
builder.Services.AddSingleton<ICifradorComprobante>(
    _ => new CifradorComprobanteAesGcm(opcionesComprobante.ClaveCifrado));
builder.Services.AddScoped<IEmisorComprobante>(servicios => new EmisorComprobantes(
    servicios.GetRequiredService<IGeneradorComprobante>(),
    servicios.GetRequiredService<ICifradorComprobante>(),
    servicios.GetRequiredService<WashPointsDbContext>(),
    opcionesComprobante.TtlVigenciaHoras));
builder.Services.AddScoped<IComprobanteRepositorio, ComprobanteRepositorio>();
builder.Services.AddScoped<EntregaComprobanteServicio>();
builder.Services.AddScoped<CanjeComprobanteServicio>();
builder.Services.AddScoped<VigentesComprobanteServicio>();
builder.Services.AddScoped<ReconciliacionComprobantesServicio>();

// Autenticación (CU-10, slice-05 T-53): login que emite la sesión JWT. La clave
// de firma va por variable de entorno (Jwt:ClaveSecreta, nunca en el repo,
// AGENTS §3.4); si falta, se usa una clave aleatoria de arranque (default
// seguro: ninguna sesión previa se valida hasta configurarla).
var opcionesJwt = builder.Configuration.GetSection("Jwt").Get<OpcionesJwt>() ?? new OpcionesJwt();
if (string.IsNullOrWhiteSpace(opcionesJwt.ClaveSecreta))
{
    opcionesJwt.ClaveSecreta = Guid.NewGuid().ToString("N");
}

builder.Services.AddSingleton(opcionesJwt);
builder.Services.AddSingleton<IEmisorToken>(servicios => new EmisorTokenJwt(
    opcionesJwt.ClaveSecreta,
    opcionesJwt.Emisor,
    opcionesJwt.Audiencia,
    opcionesJwt.MinutosVida,
    servicios.GetRequiredService<TimeProvider>()));
builder.Services.AddSingleton<IHasheadorContrasena, HasheadorContrasenaPbkdf2>();
builder.Services.AddScoped<IUsuarioRepositorio, UsuarioRepositorio>();
builder.Services.AddScoped<AutenticacionServicio>();

// Alta de cuentas (slice-08, T-84): los repositorios de catálogo solo escriben;
// el servicio compone la transacción y emite la sesión.
builder.Services.AddScoped<IClienteRepositorio, ClienteRepositorio>();
builder.Services.AddScoped<ILavaderoRepositorio, LavaderoRepositorio>();
// Catálogo por defecto del onboarding (SPECS/slice-13 §5.5, D-13.7/D-13.8).
// Si la sección no está configurada se usan los precios por defecto del código
// y se emite un warning: el alta de un lavadero nunca falla por configuración
// ausente.
var seccionCatalogo = builder.Configuration.GetSection(OpcionesCatalogo.Seccion);
var opcionesCatalogo = seccionCatalogo.Get<OpcionesCatalogo>() ?? new OpcionesCatalogo();
if (!seccionCatalogo.Exists())
{
    using var loggerFactory = LoggerFactory.Create(logging => logging.AddConsole());
    loggerFactory.CreateLogger("WashPoints.Catalogo").LogWarning(
        "No existe la sección de configuración {Seccion}; se usan los precios por defecto del catálogo.",
        OpcionesCatalogo.Seccion);
}

builder.Services.AddSingleton(opcionesCatalogo);
builder.Services.AddScoped<Registro.RegistroServicio>();

// Identidad server-side (slice-05, CU-10): el bearer se valida en el pipeline y
// la autorización se resuelve por claims. La Api es la única autoridad; el
// cliente nunca decide permisos (ARCHITECTURE §7.1). El token se emite y se
// valida con la MISMA clave configurada (o el fallback de arranque).
builder.Services
    .AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
    .AddJwtBearer(opciones =>
    {
        opciones.MapInboundClaims = false;
        opciones.TokenValidationParameters = new TokenValidationParameters
        {
            ValidateIssuer = true,
            ValidIssuer = opcionesJwt.Emisor,
            ValidateAudience = true,
            ValidAudience = opcionesJwt.Audiencia,
            ValidateIssuerSigningKey = true,
            IssuerSigningKey = new SymmetricSecurityKey(Encoding.UTF8.GetBytes(opcionesJwt.ClaveSecreta)),
            ValidateLifetime = true,
        };

        // SignalR (slice-12, T-117b): el handshake WebSocket no puede llevar el
        // header Authorization, así que el cliente manda el token en
        // `access_token`. Se acepta SOLO en la ruta del hub: el resto de la API
        // sigue exigiendo el header y un token no queda expuesto en una URL
        // cualquiera (AGENTS §3.4).
        opciones.Events = new JwtBearerEvents
        {
            OnMessageReceived = contexto =>
            {
                if (contexto.HttpContext.Request.Path.StartsWithSegments("/hubs/disponibilidad"))
                {
                    var tokenDeQuery = contexto.Request.Query["access_token"];

                    if (!string.IsNullOrEmpty(tokenDeQuery))
                    {
                        contexto.Token = tokenDeQuery;
                    }
                }

                return Task.CompletedTask;
            },
        };
    });

// Políticas de autorización (§5.2). `Administrador` cubre los endpoints de
// administración sin lavadero en ruta; `PropietarioDelLavadero` exige, además,
// que el `lavaderoId` de la sesión coincida con el `{id}` de la ruta (D-05.7).
builder.Services.AddAuthorization(opciones =>
{
    opciones.AddPolicy(Politicas.Administrador, politica =>
        politica.RequireClaim(ClaimsWashPoints.Rol, ClaimsWashPoints.Administrador));

    opciones.AddPolicy(Politicas.PropietarioDelLavadero, politica =>
    {
        politica.RequireClaim(ClaimsWashPoints.Rol, ClaimsWashPoints.Administrador);
        politica.AddRequirements(new RequisitoPropietarioLavadero());
    });

    // Búsqueda por proximidad (CU-01, US-C07, D-08.7): solo el cliente conductor.
    // Un administrador autenticado cae en 403 rol_insuficiente.
    opciones.AddPolicy(Politicas.Cliente, politica =>
        politica.RequireClaim(ClaimsWashPoints.Rol, ClaimsWashPoints.Cliente));
});
builder.Services.AddSingleton<IAuthorizationHandler, ManejadorPropietarioLavadero>();
builder.Services.AddSingleton<IAuthorizationMiddlewareResultHandler, ManejadorResultadoAutorizacion>();

builder.Services.AddSingleton(TimeProvider.System);

// Worker de conciliación (T-21): respaldo a los 3 min y expiración del TTL.
builder.Services.AddHostedService<WashPoints.Api.WorkerReservas>();

// Worker de cierre de agenda (T-47): confirmado vencido -> no_presentado.
builder.Services.AddHostedService<WashPoints.Api.WorkerAgenda>();

// Worker de ejecución de reembolsos (slice-15 T-157): pendiente -> procesado/fallido.
// Se registra con las credenciales que el reintegro necesita de verdad (sección
// MercadoPago: la app OAuth para refrescar tokens y la clave que los descifra).
// `Pagos:AccessToken` ya no cuenta: desde el slice-20 es obsoleto y no
// interviene en ningún cobro (D-20.6). Sin credenciales de cobro no puede haber
// pagos aprobados que reembolsar, así que el arranque no se bloquea: sólo se
// avisa qué falta (AGENTS §3.4: nombres, nunca valores).
var faltantesDeCobro = opcionesVinculacionMp.CredencialesDeCobroFaltantes();
if (faltantesDeCobro.Count == 0)
{
    builder.Services.AddHostedService<WashPoints.Api.WorkerReembolsos>();
}
else
{
    using var loggerFactory = LoggerFactory.Create(logging => logging.AddConsole());
    loggerFactory.CreateLogger("WashPoints.Reembolsos").LogWarning(
        "No se registra el worker de reembolsos: faltan credenciales de cobro de "
        + "Mercado Pago ({Faltantes}). Los reintegros de la seña quedarán "
        + "pendientes hasta configurarlas.",
        string.Join(", ", faltantesDeCobro));
}

// Sincronización en tiempo real (RB-2, slice-03 T-38): SignalR más el
// publicador de la outbox. El publicador es scoped (usa el DbContext) y su
// worker lo bombea en cada tick, en su propio scope.
builder.Services.AddSignalR();
builder.Services.AddScoped<PublicadorOutbox>();
builder.Services.AddHostedService<WashPoints.Api.PublicadorOutboxWorker>();

// Validador de firma del webhook IPN. El secreto va por variable de entorno
// (Pagos:WebhookSecret, nunca en el repo, AGENTS §3.4). Sin secreto el
// validador rechaza toda firma (401): no existe secreto de respaldo (T-159);
// el arranque nunca se bloquea por su ausencia (slice-20 D-20.6, despliegue
// autónomo). Tolerancia configurable (default 5 min).
var webhookToleranciaSegundos = builder.Configuration.GetValue<int?>("Pagos:WebhookToleranciaSegundos") ?? 300;
builder.Services.AddSingleton(new WebhookSignatureValidator(
    opcionesMercadoPago.WebhookSecret,
    TimeSpan.FromSeconds(webhookToleranciaSegundos),
    TimeProvider.System));

builder.Services.AddEndpointsApiExplorer();
builder.Services.AddSwaggerGen();

// CORS (slice-20 D-20.2): la política «Desarrollo» está registrada siempre y
// se aplica sólo fuera de Production. En producción la web comparte origen
// con la API detrás del proxy de Nginx (D-20.9) y no necesita CORS. El token
// de SignalR viaja en la query del negotiate (no en cookies), así que
// AllowAnyOrigin no choca con credenciales.
builder.Services.AddCors(opciones => opciones.AddPolicy(
    "Desarrollo",
    politica => politica.AllowAnyOrigin().AllowAnyHeader().AllowAnyMethod()));

var app = builder.Build();

if (app.Environment.IsDevelopment())
{
    app.UseSwagger();
    app.UseSwaggerUI();
}

// Sólo fuera de Production (D-20.2); ver decisión para el detalle.
if (!app.Environment.IsProduction())
{
    app.UseCors("Desarrollo");
}

// Pipeline de identidad: autenticar (valida el bearer) y autorizar (policies).
app.UseAuthentication();
app.UseAuthorization();

// Hub de disponibilidad en tiempo real (RB-2): el cliente se une al grupo de su
// lavadero y recibe `disponibilidadActualizada` cuando cambia la ocupación.
app.MapHub<DisponibilidadHub>("/hubs/disponibilidad");

// Consulta de disponibilidad (T-07, US-C05 CA-5.1). Devuelve los intervalos
// ocupados en la hora LOCAL del lavadero: el contrato interno vive en UTC
// (§10.6), y este endpoint es el que expone a los clientes, que piensan en su
// huso. Solo aparecen turnos que ocupan puesto (confirmado/en_curso) y el
// pendiente_pago vigente (slice-01, RB-2): la consulta los filtra.
//
// Parámetros `desde`/`hasta` en ISO 8601 de la zona Argentina (sin zona), por
// ejemplo 2026-10-10T10:00:00. Se interpretan como hora local y se convierten
// a UTC antes de cruzar el contrato del dominio.
app.MapGet("/api/lavaderos/{id:guid}/disponibilidad", async (
    Guid id,
    DateTime? desde,
    DateTime? hasta,
    IDisponibilidadConsulta consulta,
    CancellationToken ct) =>
{
    if (desde is null || hasta is null)
    {
        return Results.BadRequest(new { error = "Se requieren los parámetros 'desde' y 'hasta' (ISO 8601)." });
    }

    try
    {
        var ocupados = await consulta.ObtenerOcupadosAsync(
            id,
            ConversorHorario.AUtc(desde.Value),
            ConversorHorario.AUtc(hasta.Value),
            ct);

        // El cliente ve hora local: se convierte el intervalo (UTC en el
        // dominio) a la zona del lavadero antes de serializar.
        return Results.Ok(ocupados.Select(i => new
        {
            turnoId = i.TurnoId,
            puestoId = i.PuestoId,
            puestoNombre = i.PuestoNombre,
            origen = i.Origen switch
            {
                OrigenTurno.App => "app",
                _ => "espontanea",
            },
            desde = ConversorHorario.ALocal(i.InicioUtc),
            hasta = ConversorHorario.ALocal(i.FinUtc),
        }));
    }
    catch (ArgumentException ex)
    {
        return Results.BadRequest(new { error = ex.Message });
    }
})
.WithName("ConsultarDisponibilidad")
.RequireAuthorization()
.WithOpenApi();

// Catálogo visible para el cliente (slice-09, T-95): puestos y tipos de lavado
// activos del lavadero, con la seña que el servidor va a cobrar. Sin esto el
// cliente no puede armar una reserva; el precio nunca lo decide él (RB-1).
app.MapGet("/api/lavaderos/{id:guid}/catalogo", async (
    Guid id,
    IConsultaCatalogo consulta,
    CancellationToken ct) =>
{
    var catalogo = await consulta.ObtenerCatalogoAsync(id, ct);
    if (catalogo is null)
    {
        return Results.NotFound(new { error = "lavadero_no_encontrado" });
    }

    return Results.Ok(new
    {
        puestos = catalogo.Puestos.Select(p => new
        {
            id = p.Id,
            nombre = p.Nombre,
            // Lista vacía = el puesto atiende todos los servicios (D-17.7).
            tiposLavadoIds = catalogo.TiposDe(p.Id),
        }),
        tiposLavado = catalogo.Tipos.Select(t => new
        {
            id = t.Id,
            nombre = t.Nombre,
            duracionMinutos = t.DuracionMinutos,
            precioTotal = t.PrecioTotal,
            precioSena = t.PrecioSena,
        }),
    });
})
.WithName("ObtenerCatalogoLavadero")
.RequireAuthorization()
.WithOpenApi();

// Horarios de atención del lavadero (slice-17, T-178, R-1). El panel manda la
// semana completa y el servidor la reemplaza dentro de una transacción: nunca
// queda un estado intermedio mientras el administrador edita (D-17.11).
app.MapGet("/api/lavaderos/{id:guid}/horarios", async (
    Guid id,
    GestionHorariosServicio horarios,
    CancellationToken ct) =>
{
    var franjas = await horarios.ObtenerAsync(id, ct);

    return Results.Ok(new
    {
        lavaderoId = id,
        zonaHoraria = "America/Argentina/Buenos_Aires",
        franjas = franjas.Select(f => new
        {
            id = f.Id,
            diaSemana = f.DiaSemana,
            apertura = f.Apertura.ToString("HH:mm", CultureInfo.InvariantCulture),
            cierre = f.Cierre.ToString("HH:mm", CultureInfo.InvariantCulture),
        }),
    });
})
.WithName("ObtenerHorariosLavadero")
.RequireAuthorization()
.WithOpenApi();

app.MapPut("/api/lavaderos/{id:guid}/horarios", async (
    Guid id,
    HorariosSolicitud? cuerpo,
    GestionHorariosServicio horarios,
    CancellationToken ct) =>
{
    if (cuerpo?.Franjas is null)
    {
        return Results.BadRequest(new
        {
            error = "franja_invalida",
            detalle = "Faltan las franjas del lavadero.",
        });
    }

    try
    {
        var franjas = await horarios.ReemplazarAsync(
            id,
            cuerpo.Franjas
                .Select(f => new FranjaSolicitada(
                    f.DiaSemana,
                    f.Apertura ?? string.Empty,
                    f.Cierre ?? string.Empty))
                .ToArray(),
            ct);

        return Results.Ok(new
        {
            lavaderoId = id,
            zonaHoraria = "America/Argentina/Buenos_Aires",
            franjas = franjas.Select(f => new
            {
                id = f.Id,
                diaSemana = f.DiaSemana,
                apertura = f.Apertura.ToString("HH:mm", CultureInfo.InvariantCulture),
                cierre = f.Cierre.ToString("HH:mm", CultureInfo.InvariantCulture),
            }),
        });
    }
    catch (LavaderoNoEncontradoException)
    {
        return Results.NotFound(new { error = "lavadero_no_encontrado" });
    }
    catch (FranjaInvalidaException ex)
    {
        return Results.BadRequest(new { error = "franja_invalida", detalle = ex.Message });
    }
})
.WithName("ReemplazarHorariosLavadero")
.RequireAuthorization()
.WithOpenApi();

// Grilla de slots de una fecha y un tipo de lavado (slice-17, T-183, D-17.9).
// Es aditivo: la disponibilidad en tiempo real y el hub de SignalR no cambian.
// El cliente sólo pinta lo que el servidor oferta; no calcula reglas (D-17.12).
app.MapGet("/api/lavaderos/{id:guid}/slots", async (
    Guid id,
    string? fecha,
    string? tipoLavadoId,
    string? puestoId,
    ServicioSlots slots,
    CancellationToken ct) =>
{
    if (!DateOnly.TryParseExact(
            fecha,
            "yyyy-MM-dd",
            CultureInfo.InvariantCulture,
            DateTimeStyles.None,
            out var fechaLocal))
    {
        return Results.BadRequest(new
        {
            error = "fecha_invalida",
            detalle = "La fecha debe tener el formato YYYY-MM-DD.",
        });
    }

    if (!Guid.TryParse(tipoLavadoId, out var tipoId) || tipoId == Guid.Empty)
    {
        return Results.BadRequest(new
        {
            error = "tipo_lavado_invalido",
            detalle = "El tipo de lavado debe ser un uuid.",
        });
    }

    // Filtro opcional por puesto: la demanda espontánea ya eligió el puesto y
    // necesita saber qué horarios puede cubrir ESE puesto, no cualquiera.
    Guid? puestoFiltro = null;
    if (!string.IsNullOrWhiteSpace(puestoId))
    {
        if (!Guid.TryParse(puestoId, out var puestoParseado) ||
            puestoParseado == Guid.Empty)
        {
            return Results.BadRequest(new
            {
                error = "puesto_invalido",
                detalle = "El puesto debe ser un uuid.",
            });
        }

        puestoFiltro = puestoParseado;
    }

    try
    {
        var grilla = await slots.ObtenerAsync(id, fechaLocal, tipoId, ct, puestoFiltro);

        return Results.Ok(new
        {
            fecha = grilla.Fecha.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
            zonaHoraria = "America/Argentina/Buenos_Aires",
            tipoLavadoId = grilla.TipoLavadoId,
            duracionMinutos = grilla.DuracionMinutos,
            abierto = grilla.Abierto,
            franjas = grilla.Franjas.Select(franja => new
            {
                apertura = franja.Apertura.ToString("HH:mm", CultureInfo.InvariantCulture),
                cierre = franja.Cierre.ToString("HH:mm", CultureInfo.InvariantCulture),
            }),
            slots = grilla.Slots.Select(slot => new
            {
                inicio = slot.Inicio.ToString("HH:mm", CultureInfo.InvariantCulture),
                fin = slot.Fin.ToString("HH:mm", CultureInfo.InvariantCulture),
                disponible = slot.Disponible,
                puestosLibres = slot.PuestosLibres,
                puestosOcupados = slot.PuestosOcupados,
                motivo = slot.Motivo,
            }),
        });
    }
    catch (LavaderoNoEncontradoException)
    {
        return Results.NotFound(new { error = "lavadero_no_encontrado" });
    }
    catch (TipoLavadoNoEncontradoException)
    {
        return Results.NotFound(new { error = "tipo_lavado_no_encontrado" });
    }
    catch (FueraDeHorizonteException ex)
    {
        return Results.Json(
            new { error = "fuera_de_horizonte", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
})
.WithName("ObtenerSlotsLavadero")
.RequireAuthorization()
.WithOpenApi();

// Reserva con seña (T-15, US-C01). Crea el turno pendiente_pago que bloquea el
// intervalo, pide la preferencia a la pasarela y devuelve 201. Los errores del
// flujo de negocio se mapean a códigos explícitos:
//   TurnoConflictoException -> 409 slot_ya_ocupado
//   PasarelaNoDisponibleException -> 503 (la reserva no se persistió)
//   request inválido -> 400
app.MapPost("/api/lavaderos/{id:guid}/turnos", async (
    Guid id,
    SolicitudReservaHttp cuerpo,
    ReservaServicio servicio,
    CancellationToken ct) =>
{
    if (cuerpo.PuestoId == Guid.Empty ||
        cuerpo.ClienteId == Guid.Empty ||
        cuerpo.TipoLavadoId == Guid.Empty ||
        string.IsNullOrWhiteSpace(cuerpo.Inicio))
    {
        return Results.BadRequest(new { error = "Faltan datos: puestoId, tipoLavadoId, clienteId e inicio son obligatorios." });
    }

    if (!DateTime.TryParse(
            cuerpo.Inicio,
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.None,
            out var inicioLocal))
    {
        return Results.BadRequest(new { error = "El campo 'inicio' debe ser una fecha ISO 8601." });
    }

    var solicitud = new SolicitudReserva(
        LavaderoId: id,
        PuestoId: cuerpo.PuestoId,
        ClienteId: cuerpo.ClienteId,
        TipoLavadoId: cuerpo.TipoLavadoId,
        InicioUtc: ConversorHorario.AUtc(inicioLocal));

    try
    {
        var turno = await servicio.ReservarTurnoAsync(solicitud, ct);
        return Results.Created($"/api/turnos/{turno.Id}", new
        {
            id = turno.Id,
            estado = EstadoAJson(turno.Estado),
            puestoId = turno.PuestoId,
            mpPreferenceId = turno.MpPreferenceId,
            initPoint = turno.InitPoint,
            precioSena = turno.PrecioSena,
            montoSena = turno.PrecioSena, // slice-20 (D-20.4): monto exacto de la seña.
            desde = ConversorHorario.ALocal(turno.InicioUtc),
            hasta = ConversorHorario.ALocal(turno.FinUtc),
        });
    }
    catch (TurnoConflictoException ex)
    {
        return Results.Conflict(new { error = "slot_ya_ocupado", detalle = ex.Message });
    }
    catch (TipoLavadoNoEncontradoException)
    {
        return Results.NotFound(new { error = "tipo_lavado_no_encontrado" });
    }
    catch (PuestoNoEncontradoException)
    {
        return Results.NotFound(new { error = "puesto_no_encontrado" });
    }
    catch (AnticipacionInsuficienteException ex)
    {
        return Results.Json(
            new { error = "anticipacion_insuficiente", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (FueraDeHorizonteException ex)
    {
        return Results.Json(
            new { error = "fuera_de_horizonte", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (FueraDeHorarioAtencionException ex)
    {
        return Results.Json(
            new { error = "fuera_de_horario_atencion", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (PuestoIncompatibleException ex)
    {
        return Results.Json(
            new { error = "puesto_incompatible", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (MercadoPagoNoVinculadoException ex)
    {
        // Slice-20 (D-20.4): el lavadero no vinculó su cuenta de MP; el
        // flujo no se bloquea con 500, vuelve a la selección con su motivo.
        return Results.Json(
            new { error = "mercadopago_no_vinculado", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (PasarelaNoDisponibleException)
    {
        return Results.Json(
            new { error = "pasarela_no_disponible" },
            statusCode: StatusCodes.Status503ServiceUnavailable);
    }
    catch (ArgumentException ex)
    {
        return Results.BadRequest(new { error = ex.Message });
    }
})
.WithName("ReservarTurno")
.RequireAuthorization()
.WithOpenApi();

// Estado de un turno propio (slice-09, T-95): el cliente sigue la seña sin
// confiar en el retorno del checkout (RB-1, D-09.12). La propiedad sale del
// token (D-06.3) y el 404 es homogéneo para no filtrar turnos ajenos.
app.MapGet("/api/turnos/{id:guid}", async (
    Guid id,
    ClaimsPrincipal usuario,
    IOcupacionRepositorio repositorio,
    CancellationToken ct) =>
{
    var identidad = IdentidadDelToken.De(usuario);
    if (identidad is null)
    {
        return Results.NotFound(new { error = "turno_no_encontrado" });
    }

    var turno = await repositorio.ObtenerAsync(id, ct);
    if (turno is null || !EsTurnoDelPortador(turno, identidad))
    {
        return Results.NotFound(new { error = "turno_no_encontrado" });
    }

    return Results.Ok(TurnoAJson(turno));
})
.WithName("ConsultarTurno")
.RequireAuthorization()
.WithOpenApi();

// Verificación en caliente de la seña (slice-21, D-21.19): al volver del
// checkout el cliente pide conciliar contra Mercado Pago. Nunca confirma por el
// retorno del navegador (RB-1): consulta la pasarela con el token del lavadero y
// aplica la misma regla que el webhook y el worker (`ConciliarTurnoAsync`). Es
// idempotente: con el turno ya resuelto no toca la pasarela.
app.MapPost("/api/turnos/{id:guid}/verificar-pago", async (
    Guid id,
    ClaimsPrincipal usuario,
    IOcupacionRepositorio repositorio,
    RespaldoYExpiracionServicio conciliador,
    WashPointsDbContext contexto,
    CancellationToken ct) =>
{
    var identidad = IdentidadDelToken.De(usuario);
    if (identidad is null)
    {
        return Results.NotFound(new { error = "turno_no_encontrado" });
    }

    var turno = await repositorio.ObtenerAsync(id, ct);
    if (turno is null || !EsTurnoDelPortador(turno, identidad))
    {
        return Results.NotFound(new { error = "turno_no_encontrado" });
    }

    string? conciliacion = null;
    if (turno.Estado is EstadoTurno.PendientePago or EstadoTurno.Expirado)
    {
        try
        {
            conciliacion = (await conciliador.ConciliarTurnoAsync(turno, ct)).ToString();
        }
        catch (MercadoPagoNoVinculadoException ex)
        {
            return Results.Json(
                new { error = "mercadopago_no_vinculado", detalle = ex.Message },
                statusCode: StatusCodes.Status422UnprocessableEntity);
        }
        catch (PasarelaNoDisponibleException)
        {
            return Results.Json(
                new { error = "pasarela_no_disponible" },
                statusCode: StatusCodes.Status503ServiceUnavailable);
        }
    }

    // Relee sin tracking: si el slot lo tomó otra vía, el servicio descartó la
    // transición y la copia en memoria no refleja lo persistido.
    var actual = await contexto.Turnos
        .AsNoTracking()
        .SingleAsync(t => t.Id == id, ct);

    return Results.Ok(TurnoAJson(actual) with { Conciliacion = conciliacion });
})
.WithName("VerificarPagoTurno")
.RequireAuthorization()
.WithOpenApi();

// Retorno del checkout cuando el cliente paga desde la app Android
// (slice-24, D-24.11). Mercado Pago no acepta `washpoints://` en `back_urls`,
// así que vuelve a este puente HTTPS con `status` y `external_reference`; la
// página sólo informa el estado y abre el deep link de la app. No lee ni
// escribe la base ni llama a la pasarela: la confirmación sigue siendo del
// webhook y de `verificar-pago` (RB-1). Por la URL sólo viaja el estado y el
// id del turno; nunca tokens ni datos del pago.
app.MapGet("/api/pagos/retorno", (
    string? status,
    string? external_reference,
    string? turnoId,
    OpcionesPago pagos,
    HttpResponse respuesta) =>
{
    // Es una página de retorno de pago: no debe quedar en cachés intermedias.
    respuesta.Headers["Cache-Control"] = "no-store";

    var turno = GuidDelRetornoPago(turnoId) ?? GuidDelRetornoPago(external_reference);

    return Results.Content(
        PaginaRetornoPago(EstadoRetornoPago(status), turno, pagos.UrlRetornoApp),
        "text/html; charset=utf-8");
})
.WithName("RetornoPago")
.WithOpenApi();

// Demanda espontánea (CU-07, slice-03 T-36): el local registra a un cliente que
// llega sin turno. Desde el cobro de seña (slice-22) el alta pide `medioSena`:
// efectivo deja el turno `confirmado` con el comprobante ya emitido y Mercado
// Pago lo deja `pendiente_pago` con el `initPoint` de la preferencia (el webhook
// lo confirma y emite el comprobante). La ocupación y el evento de outbox se
// persisten juntos (RB-2), de modo que la disponibilidad se sincroniza al
// instante. Errores: solapamiento -> 409 slot_ya_ocupado; datos inválidos -> 400;
// sin cuenta vinculada o sin seña -> 422; pasarela caída -> 503.
app.MapPost("/api/lavaderos/{id:guid}/turnos-espontaneos", async (
    Guid id,
    SolicitudEspontaneaHttp cuerpo,
    ClaimsPrincipal usuario,
    RegistrarDemandaEspontaneaServicio servicio,
    EntregaComprobanteServicio entrega,
    CancellationToken ct) =>
{
    if (cuerpo.PuestoId == Guid.Empty ||
        cuerpo.TipoLavadoId == Guid.Empty ||
        string.IsNullOrWhiteSpace(cuerpo.Inicio))
    {
        return Results.BadRequest(new { error = "Faltan datos: puestoId, tipoLavadoId e inicio son obligatorios." });
    }

    if (!DateTime.TryParse(
            cuerpo.Inicio,
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.None,
            out var inicioLocal))
    {
        return Results.BadRequest(new { error = "El campo 'inicio' debe ser una fecha ISO 8601." });
    }

    // Sin `medioSena` el alta se comporta como siempre: cobro en efectivo.
    var medioSena = cuerpo.MedioSena?.Trim().ToLowerInvariant() switch
    {
        null or "" or "efectivo" => MedioSena.Efectivo,
        "mercadopago" => MedioSena.MercadoPago,
        _ => (MedioSena?)null,
    };

    if (medioSena is null)
    {
        return Results.BadRequest(new
        {
            error = "medio_sena_invalido",
            detalle = "El medio de cobro debe ser 'efectivo' o 'mercadopago'.",
        });
    }

    var solicitud = new SolicitudEspontanea(
        LavaderoId: id,
        PuestoId: cuerpo.PuestoId,
        TipoLavadoId: cuerpo.TipoLavadoId,
        InicioUtc: ConversorHorario.AUtc(inicioLocal),
        MedioSena: medioSena.Value);

    try
    {
        var turno = await servicio.RegistrarAsync(solicitud, ct);

        // Efectivo: el comprobante se emitió en la misma transacción, así que se
        // devuelve junto con el alta para que el panel lo muestre en el acto.
        // Mercado Pago: todavía no hay comprobante (lo emite el webhook) y el
        // panel arranca el polling con el `initPoint`.
        var comprobante = await entrega.ObtenerAsync(
            turno.Id, IdentidadDelToken.De(usuario), ct);

        return Results.Created($"/api/turnos/{turno.Id}", new
        {
            id = turno.Id,
            estado = EstadoAJson(turno.Estado),
            puestoId = turno.PuestoId,
            desde = ConversorHorario.ALocal(turno.InicioUtc),
            hasta = ConversorHorario.ALocal(turno.FinUtc),
            precioSena = turno.PrecioSena,
            mpPreferenceId = turno.MpPreferenceId,
            initPoint = turno.InitPoint,
            qr = comprobante?.PayloadQr,
            codigo = comprobante?.CodigoRespaldo,
            comprobanteExpiraEn = comprobante?.ExpiraEn,
        });
    }
    catch (TurnoConflictoException ex)
    {
        return Results.Conflict(new { error = "slot_ya_ocupado", detalle = ex.Message });
    }
    catch (SenaNoConfiguradaException ex)
    {
        return Results.Json(
            new { error = "sena_no_configurada", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (MercadoPagoNoVinculadoException ex)
    {
        return Results.Json(
            new { error = "mercadopago_no_vinculado", detalle = ex.Message },
            statusCode: StatusCodes.Status422UnprocessableEntity);
    }
    catch (PasarelaNoDisponibleException)
    {
        return Results.Json(
            new { error = "pasarela_no_disponible" },
            statusCode: StatusCodes.Status503ServiceUnavailable);
    }
    catch (ComprobanteNoEmitidoException ex)
    {
        // Cobrar en efectivo sin poder emitir el comprobante deja al cliente sin
        // token de presencia (RB-3): se rechaza el alta completa.
        return Results.Json(
            new { error = "comprobante_no_emitido", detalle = ex.Message },
            statusCode: StatusCodes.Status503ServiceUnavailable);
    }
    catch (ArgumentException ex)
    {
        return Results.BadRequest(new { error = ex.Message });
    }
})
.WithName("RegistrarDemandaEspontanea")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Comprobante del turno (RB-3, US-C08 CA-8.4): el cliente recupera el QR y el
// código de respaldo desde el servidor, sin depender de push. 404 si el turno
// no existe o todavía no fue confirmado (no tiene comprobante).
app.MapGet("/api/turnos/{id:guid}/comprobante", async (
    Guid id,
    ClaimsPrincipal usuario,
    EntregaComprobanteServicio servicio,
    CancellationToken ct) =>
{
    // D-06.3: el turnoId no es control de acceso; la propiedad sale del token.
    var comprobante = await servicio.ObtenerAsync(id, IdentidadDelToken.De(usuario), ct);
    if (comprobante is null)
    {
        return Results.NotFound(new { error = "comprobante_no_encontrado" });
    }

    return Results.Ok(new
    {
        qr = comprobante.PayloadQr,
        codigo = comprobante.CodigoRespaldo,
        expiraEn = comprobante.ExpiraEn,
    });
})
.WithName("ObtenerComprobante")
.RequireAuthorization()
.WithOpenApi();

// Canje del comprobante en destino (RB-3, US-A02/US-A04): el panel del
// administrador valida el QR o el código de respaldo. Un canje válido marca
// usado_at y lleva el turno confirmado → en_curso en una sola transacción.
// El rechazo por otro lavadero es indistinguible de "no existe" (CA-S2.10).
app.MapPost("/api/lavaderos/{id:guid}/comprobantes/validar", async (
    Guid id,
    SolicitudValidarComprobanteHttp cuerpo,
    CanjeComprobanteServicio servicio,
    CancellationToken ct) =>
{
    if (string.IsNullOrWhiteSpace(cuerpo.Comprobante))
    {
        return Results.BadRequest(new { error = "falta_comprobante" });
    }

    try
    {
        var resultado = await servicio.CanjearAsync(id, cuerpo.Comprobante, ct);
        return Results.Ok(new
        {
            resultado = "canjeado",
            turnoId = resultado.TurnoId,
            estado = EstadoAJson(resultado.Estado),
            usadoEn = resultado.UsadoEn,
            detalle = resultado.Detalle is null ? null : new
            {
                origen = resultado.Detalle.Origen,
                cliente = resultado.Detalle.Cliente,
                esMostrador = resultado.Detalle.EsMostrador,
                servicio = resultado.Detalle.Servicio,
                puesto = resultado.Detalle.Puesto,
                desde = resultado.Detalle.DesdeUtc,
                hasta = resultado.Detalle.HastaUtc,
                sena = new
                {
                    monto = resultado.Detalle.Sena.Monto,
                    medio = resultado.Detalle.Sena.Medio switch
                    {
                        MedioSenaValidada.Efectivo => "efectivo",
                        MedioSenaValidada.MercadoPago => "mercadopago",
                        _ => "sin_sena",
                    },
                    canal = resultado.Detalle.Sena.Canal == CanalSena.Mostrador
                        ? "mostrador"
                        : "cliente",
                },
            },
        });
    }
    catch (ComprobanteInvalidoException)
    {
        return Results.NotFound(new { error = "comprobante_no_encontrado" });
    }
    catch (ComprobanteYaUtilizadoException)
    {
        return Results.Conflict(new { error = "comprobante_ya_utilizado" });
    }
    catch (ComprobantePagoPendienteException)
    {
        return Results.Conflict(new { error = "pago_pendiente" });
    }
    catch (ComprobanteVencidoException)
    {
        return Results.Json(
            new { error = "comprobante_vencido" },
            statusCode: StatusCodes.Status410Gone);
    }
})
.WithName("ValidarComprobante")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Caché de vigentes para el modo offline (RB-3, US-A03 CA-3.1): el admin
// sincroniza los hash de los comprobantes vigentes de sus turnos del día.
// Nunca se devuelve el token ni el ciphertext, solo los hash.
app.MapGet("/api/lavaderos/{id:guid}/comprobantes/vigentes", async (
    Guid id,
    string? fecha,
    VigentesComprobanteServicio servicio,
    CancellationToken ct) =>
{
    DateOnly dia;
    if (string.IsNullOrWhiteSpace(fecha))
    {
        dia = DateOnly.FromDateTime(ConversorHorario.ALocal(DateTime.UtcNow));
    }
    else if (!DateOnly.TryParseExact(
                 fecha,
                 "yyyy-MM-dd",
                 System.Globalization.CultureInfo.InvariantCulture,
                 System.Globalization.DateTimeStyles.None,
                 out dia))
    {
        return Results.BadRequest(new { error = "fecha_invalida" });
    }

    var inicioLocal = dia.ToDateTime(TimeOnly.MinValue);
    var desdeUtc = ConversorHorario.AUtc(inicioLocal);
    var hastaUtc = ConversorHorario.AUtc(inicioLocal.AddDays(1));

    var hashes = await servicio.ListarAsync(id, desdeUtc, hastaUtc, ct);
    return Results.Ok(new { fecha = dia.ToString("yyyy-MM-dd"), hashes });
})
.WithName("ComprobantesVigentes")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Reconciliación de canjes offline (RB-3, US-A03 CA-3.4/CA-3.5): el servidor es
// la autoridad. Cada canje del lote se valida de forma independiente; los que no
// resuelven válidos NO alteran el turno y se devuelven como rechazados.
app.MapPost("/api/lavaderos/{id:guid}/comprobantes/reconciliar", async (
    Guid id,
    SolicitudReconciliacionHttp cuerpo,
    ReconciliacionComprobantesServicio servicio,
    CancellationToken ct) =>
{
    var entradas = new List<CanjeOffline>();
    foreach (var canje in cuerpo.Canjes ?? [])
    {
        var hash = canje.Hash;
        var validadoEn = canje.ValidadoEn;
        if (string.IsNullOrWhiteSpace(hash) || validadoEn is null)
        {
            continue;
        }

        entradas.Add(new CanjeOffline(hash, validadoEn.Value.UtcDateTime));
    }

    var resultado = await servicio.ReconciliarAsync(id, entradas, ct);

    return Results.Ok(new
    {
        aplicados = resultado.Aplicados.Select(a => new { turnoId = a.TurnoId, hash = a.Hash }),
        rechazados = resultado.Rechazados.Select(r => new { hash = r.Hash, motivo = r.Motivo }),
    });
})
.WithName("ReconciliarComprobantes")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Gestión de puestos de lavado (CU-05, SPECS/slice-04 T-44). El admin crea,
// lista, desactiva y reactiva puestos. Desactivar un puesto con turnos vigentes
// se rechaza con 409 puesto_con_turnos_activos (D5): la regla la decide el
// servicio, no el endpoint. Un puesto de otro lavadero es indistinguible de
// inexistente (404, D-04.7).
app.MapGet("/api/lavaderos/{id:guid}/puestos", async (
    Guid id,
    GestionPuestosServicio servicio,
    CancellationToken ct) =>
{
    var puestos = await servicio.ListarAsync(id, ct);
    return Results.Ok(puestos.Select(PuestoAJson));
})
.WithName("ListarPuestos")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/puestos", async (
    Guid id,
    SolicitudPuestoHttp cuerpo,
    GestionPuestosServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var puesto = await servicio.CrearAsync(id, cuerpo.Nombre ?? string.Empty, ct);
        return Results.Created($"/api/lavaderos/{id}/puestos/{puesto.Id}", PuestoAJson(puesto));
    }
    catch (PuestoDuplicadoException)
    {
        return Results.Conflict(new { error = "puesto_ya_existe" });
    }
    catch (ArgumentException ex)
    {
        return Results.BadRequest(new { error = ex.Message });
    }
})
.WithName("CrearPuesto")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/puestos/{puestoId:guid}/desactivar", async (
    Guid id,
    Guid puestoId,
    GestionPuestosServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var puesto = await servicio.DesactivarAsync(id, puestoId, ct);
        return Results.Ok(PuestoAJson(puesto));
    }
    catch (PuestoNoEncontradoException)
    {
        return Results.NotFound(new { error = "puesto_no_encontrado" });
    }
    catch (PuestoConTurnosActivosException ex)
    {
        return Results.Conflict(new { error = "puesto_con_turnos_activos", detalle = ex.Message });
    }
})
.WithName("DesactivarPuesto")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/puestos/{puestoId:guid}/activar", async (
    Guid id,
    Guid puestoId,
    GestionPuestosServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var puesto = await servicio.ActivarAsync(id, puestoId, ct);
        return Results.Ok(PuestoAJson(puesto));
    }
    catch (PuestoNoEncontradoException)
    {
        return Results.NotFound(new { error = "puesto_no_encontrado" });
    }
})
.WithName("ActivarPuesto")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Servicios que atiende un puesto (slice-17, T-181, R-4). Reemplaza el
// conjunto completo; una lista vacía deja el puesto atendiendo todos los
// servicios (D-17.7). Un tipo ajeno o inactivo es indistinguible de
// inexistente (404 tipo_lavado_no_encontrado, D-17.10).
app.MapPut("/api/lavaderos/{id:guid}/puestos/{puestoId:guid}/tipos-lavado", async (
    Guid id,
    Guid puestoId,
    SolicitudTiposLavadoPuestoHttp? cuerpo,
    GestionPuestosServicio servicio,
    CancellationToken ct) =>
{
    if (cuerpo?.TiposLavadoIds is null)
    {
        return Results.BadRequest(new
        {
            error = "solicitud_invalida",
            detalle = "Faltan los tiposLavadoIds del puesto.",
        });
    }

    try
    {
        var tipos = await servicio.AsignarTiposAsync(
            id, puestoId, cuerpo.TiposLavadoIds, ct);

        return Results.Ok(new { puestoId, tiposLavadoIds = tipos });
    }
    catch (PuestoNoEncontradoException)
    {
        return Results.NotFound(new { error = "puesto_no_encontrado" });
    }
    catch (TipoLavadoNoEncontradoException)
    {
        return Results.NotFound(new { error = "tipo_lavado_no_encontrado" });
    }
})
.WithName("AsignarTiposLavadoPuesto")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Catálogo de tipos de lavado (CU-05, SPECS/slice-13 T-132). El admin crea,
// lista, edita, desactiva y reactiva. Desactivar un tipo con turnos vigentes da
// 409 tipo_con_turnos_activos (D-13.4); un nombre repetido da 409 tipo_ya_existe
// (D-13.10); un tipo de otro lavadero es indistinguible de inexistente (404,
// D-13.9). Todas las decisiones viven en GestionTiposLavadoServicio.
app.MapGet("/api/lavaderos/{id:guid}/tipos-lavado", async (
    Guid id,
    GestionTiposLavadoServicio servicio,
    CancellationToken ct) =>
{
    var tipos = await servicio.ListarAsync(id, ct);
    return Results.Ok(tipos.Select(TipoLavadoAJson));
})
.WithName("ListarTiposLavado")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/tipos-lavado", async (
    Guid id,
    SolicitudTipoLavadoHttp cuerpo,
    GestionTiposLavadoServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var tipo = await servicio.CrearAsync(
            id,
            cuerpo.Nombre ?? string.Empty,
            cuerpo.DuracionMinutos ?? 0,
            cuerpo.PrecioTotal ?? 0m,
            cuerpo.PrecioSena ?? 0m,
            ct);

        return Results.Created(
            $"/api/lavaderos/{id}/tipos-lavado/{tipo.Id}", TipoLavadoAJson(tipo));
    }
    catch (TipoLavadoDuplicadoException)
    {
        return Results.Conflict(new { error = "tipo_ya_existe" });
    }
    catch (ArgumentException ex)
    {
        return Results.BadRequest(new { error = ex.Message });
    }
})
.WithName("CrearTipoLavado")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPut("/api/lavaderos/{id:guid}/tipos-lavado/{tipoId:guid}", async (
    Guid id,
    Guid tipoId,
    SolicitudTipoLavadoHttp cuerpo,
    GestionTiposLavadoServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var tipo = await servicio.EditarAsync(
            id,
            tipoId,
            cuerpo.Nombre ?? string.Empty,
            cuerpo.DuracionMinutos ?? 0,
            cuerpo.PrecioTotal ?? 0m,
            cuerpo.PrecioSena ?? 0m,
            ct);

        return Results.Ok(TipoLavadoAJson(tipo));
    }
    catch (TipoLavadoNoEncontradoException)
    {
        return Results.NotFound(new { error = "tipo_no_encontrado" });
    }
    catch (TipoLavadoDuplicadoException)
    {
        return Results.Conflict(new { error = "tipo_ya_existe" });
    }
    catch (ArgumentException ex)
    {
        return Results.BadRequest(new { error = ex.Message });
    }
})
.WithName("EditarTipoLavado")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/tipos-lavado/{tipoId:guid}/desactivar", async (
    Guid id,
    Guid tipoId,
    GestionTiposLavadoServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var tipo = await servicio.DesactivarAsync(id, tipoId, ct);
        return Results.Ok(TipoLavadoAJson(tipo));
    }
    catch (TipoLavadoNoEncontradoException)
    {
        return Results.NotFound(new { error = "tipo_no_encontrado" });
    }
    catch (TipoLavadoConTurnosActivosException ex)
    {
        return Results.Conflict(
            new { error = "tipo_con_turnos_activos", detalle = ex.Message });
    }
})
.WithName("DesactivarTipoLavado")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/tipos-lavado/{tipoId:guid}/activar", async (
    Guid id,
    Guid tipoId,
    GestionTiposLavadoServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var tipo = await servicio.ActivarAsync(id, tipoId, ct);
        return Results.Ok(TipoLavadoAJson(tipo));
    }
    catch (TipoLavadoNoEncontradoException)
    {
        return Results.NotFound(new { error = "tipo_no_encontrado" });
    }
})
.WithName("ActivarTipoLavado")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Agenda del lavadero (CU-06, SPECS/slice-04 T-46). Lista los turnos del día en
// la hora LOCAL del lavadero (mismo contrato que disponibilidad, §10.6): `fecha`
// es un día local; `puestoId` y `estado` son filtros opcionales. Sin `fecha` se
// usa el día de hoy. Ver §5.1.
app.MapGet("/api/lavaderos/{id:guid}/agenda", async (
    Guid id,
    string? fecha,
    Guid? puestoId,
    string? estado,
    AgendaServicio servicio,
    CancellationToken ct) =>
{
    DateOnly dia;
    if (string.IsNullOrWhiteSpace(fecha))
    {
        dia = DateOnly.FromDateTime(ConversorHorario.ALocal(DateTime.UtcNow));
    }
    else if (!DateOnly.TryParseExact(
                 fecha,
                 "yyyy-MM-dd",
                 System.Globalization.CultureInfo.InvariantCulture,
                 System.Globalization.DateTimeStyles.None,
                 out dia))
    {
        return Results.BadRequest(new { error = "fecha_invalida" });
    }

    EstadoTurno? estadoFiltro = null;
    if (!string.IsNullOrWhiteSpace(estado))
    {
        if (!TryParseEstado(estado, out var parseado))
        {
            return Results.BadRequest(new { error = "estado_invalido" });
        }

        estadoFiltro = parseado;
    }

    var inicioLocal = dia.ToDateTime(TimeOnly.MinValue);
    var desdeUtc = ConversorHorario.AUtc(inicioLocal);
    var hastaUtc = ConversorHorario.AUtc(inicioLocal.AddDays(1));

    var agenda = await servicio.ObtenerAsync(id, desdeUtc, hastaUtc, puestoId, estadoFiltro, ct);

    return Results.Ok(agenda.Select(TurnoAgendaAJson));
})
.WithName("ConsultarAgenda")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Métricas y BI (CU-09, US-A08): lecturas agregadas de solo lectura para el
// panel del administrador. El día se resuelve en hora local del lavadero
// (ARCHITECTURE §10.6) y las tres magnitudes de dinero viajan separadas: la
// seña es un adelanto y el facturado, el servicio entregado (CA-8.2).
app.MapGet("/api/lavaderos/{id:guid}/metricas/resumen", async (
    Guid id,
    string? fecha,
    MetricasServicio servicio,
    CancellationToken ct) =>
{
    if (!TryParseDiaLocal(fecha, out var dia))
    {
        return Results.BadRequest(new { error = "fecha_invalida" });
    }

    var (desdeUtc, hastaUtc) = RangoDelDiaLocal(dia);

    try
    {
        var resumen = await servicio.ObtenerResumenAsync(id, dia, desdeUtc, hastaUtc, ct);
        return Results.Ok(ResumenMetricasAJson(resumen));
    }
    catch (VentanaInvalidaException)
    {
        return Results.BadRequest(new { error = "ventana_invalida" });
    }
    catch (System.Data.Common.DbException)
    {
        return Results.Json(
            new { error = "metricas_no_disponibles" },
            statusCode: StatusCodes.Status500InternalServerError);
    }
})
.WithName("ConsultarResumenMetricas")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapGet("/api/lavaderos/{id:guid}/metricas/ocupacion", async (
    Guid id,
    string? fecha,
    Guid? puestoId,
    string? desde,
    string? hasta,
    MetricasServicio servicio,
    CancellationToken ct) =>
{
    if (!TryParseDiaLocal(fecha, out var dia))
    {
        return Results.BadRequest(new { error = "fecha_invalida" });
    }

    DateTime desdeUtc;
    DateTime hastaUtc;

    if (string.IsNullOrWhiteSpace(desde) && string.IsNullOrWhiteSpace(hasta))
    {
        (desdeUtc, hastaUtc) = RangoDelDiaLocal(dia);
    }
    else if (DateTimeOffset.TryParse(
                 desde,
                 System.Globalization.CultureInfo.InvariantCulture,
                 System.Globalization.DateTimeStyles.AssumeUniversal,
                 out var inicio)
             && DateTimeOffset.TryParse(
                 hasta,
                 System.Globalization.CultureInfo.InvariantCulture,
                 System.Globalization.DateTimeStyles.AssumeUniversal,
                 out var fin))
    {
        desdeUtc = inicio.UtcDateTime;
        hastaUtc = fin.UtcDateTime;
    }
    else
    {
        return Results.BadRequest(new { error = "ventana_invalida" });
    }

    try
    {
        var ocupacion = await servicio.ObtenerOcupacionAsync(id, desdeUtc, hastaUtc, puestoId, ct);

        if (puestoId is not null && ocupacion.Puestos.Count == 0)
        {
            return Results.NotFound(new { error = "puesto_no_encontrado" });
        }

        return Results.Ok(OcupacionMetricasAJson(ocupacion));
    }
    catch (VentanaInvalidaException)
    {
        return Results.BadRequest(new { error = "ventana_invalida" });
    }
    catch (System.Data.Common.DbException)
    {
        return Results.Json(
            new { error = "metricas_no_disponibles" },
            statusCode: StatusCodes.Status500InternalServerError);
    }
})
.WithName("ConsultarOcupacionMetricas")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Vinculación OAuth de Mercado Pago (slice-20, D-20.3): el administrador
// propietario pide la URL de autorización; MP llama al callback anónimo con el
// code, la API intercambia tokens y redirige al panel con ?mp=ok|error. Los
// tokens nunca aparecen en la respuesta ni en la URL de retorno (CA-S20.12).
app.MapGet("/api/lavaderos/{id:guid}/mercadopago/conectar", async Task<IResult> (
    Guid id,
    VinculacionMpServicio vinculacion,
    CancellationToken ct) =>
{
    try
    {
        var url = await vinculacion.ConstruirUrlAutorizacionAsync(id, ct);
        return Results.Ok(new { url });
    }
    catch (LavaderoDeVinculacionInexistenteException)
    {
        return Results.Json(
            new { error = "lavadero_inexistente" },
            statusCode: StatusCodes.Status404NotFound);
    }
    catch (MercadoPagoNoConfiguradoException)
    {
        return Results.Json(
            new { error = "mercadopago_no_configurado" },
            statusCode: StatusCodes.Status503ServiceUnavailable);
    }
})
.WithName("ConectarMercadoPago")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Callback del OAuth: MP redirige acá sin sesión. Valida el state firmado,
// intercambia el code por tokens (que se cifran y persisten) y devuelve al
// usuario. Con `MercadoPago:UrlRetornoApp` configurado responde una página
// puente que abre el deep link de la app (slice-24, D-24.2); sin él conserva
// el 302 al panel (slice-20). Cualquier fallo es un retorno de error, sin
// detalles y sin tokens en la URL (CA-S20.12).
app.MapGet("/api/mercadopago/oauth/callback", async Task<IResult> (
    string? code,
    string? state,
    VinculacionMpServicio vinculacion,
    CancellationToken ct) =>
{
    string estado;
    try
    {
        if (string.IsNullOrWhiteSpace(code) || string.IsNullOrWhiteSpace(state))
        {
            throw new EstadoOauthInvalidoException();
        }

        await vinculacion.VincularConCodeAsync(state, code, ct);
        estado = "ok";
    }
    catch (Exception ex) when (ex is EstadoOauthInvalidoException
        or IntercambioOauthFallidoException
        or MercadoPagoNoConfiguradoException
        or LavaderoDeVinculacionInexistenteException)
    {
        estado = "error";
    }

    if (!string.IsNullOrWhiteSpace(opcionesVinculacionMp.UrlRetornoApp))
    {
        // El intercambio de tokens ocurrió igual: la página sólo informa el
        // resultado y devuelve el control a la app (D-24.1).
        var enlaceApp =
            $"{opcionesVinculacionMp.UrlRetornoApp.TrimEnd('/')}?mp={estado}";
        return Results.Content(
            PaginaRetornoOauth(estado, enlaceApp),
            "text/html; charset=utf-8");
    }

    return Results.Redirect(
        $"{OrigenDelPanel(opcionesVinculacionMp, opcionesMercadoPago)}/admin?mp={estado}");
})
.WithName("CallbackOauthMercadoPago")
.WithOpenApi();

// Cobro mensual mock de la suscripción (slice-20, D-20.7): activa 30 días
// desde ahora; si sigue vigente responde 409 y no extiende. Es el único cobro
// de suscripción del sistema y no hay dinero real de por medio.
app.MapPost("/api/lavaderos/{id:guid}/suscripcion/pagar", async Task<IResult> (
    Guid id,
    WashPointsDbContext contexto,
    TimeProvider reloj,
    CancellationToken ct) =>
{
    var lavadero = await contexto.Lavaderos.FirstOrDefaultAsync(l => l.Id == id, ct);
    if (lavadero is null)
    {
        return Results.Json(
            new { error = "lavadero_inexistente" },
            statusCode: StatusCodes.Status404NotFound);
    }

    var ahora = reloj.GetUtcNow();
    if (lavadero.SuscripcionVigente(ahora))
    {
        return Results.Json(
            new { error = "suscripcion_activa" },
            statusCode: StatusCodes.Status409Conflict);
    }

    lavadero.ActivarSuscripcion(ahora.AddDays(30));
    await contexto.SaveChangesAsync(ct);

    return Results.Ok(new
    {
        suscripcionActiva = lavadero.SuscripcionActiva,
        suscripcionVenceEl = lavadero.SuscripcionVenceEl,
    });
})
.WithName("PagarSuscripcionMensual")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Perfil del lavadero para el panel (slice-20, T-224, spec §4.4): estado de
// suscripción y de vinculación de Mercado Pago en una sola lectura. Los
// tokens de OAuth NUNCA aparecen acá — la respuesta tiene exactamente tres
// campos, y `mercadopagoVinculado` es el nombre del spec.
app.MapGet("/api/lavaderos/{id:guid}/perfil", async Task<IResult> (
    Guid id,
    WashPointsDbContext contexto,
    TimeProvider reloj,
    CancellationToken ct) =>
{
    var lavadero = await contexto.Lavaderos.FirstOrDefaultAsync(l => l.Id == id, ct);
    if (lavadero is null)
    {
        return Results.Json(
            new { error = "lavadero_inexistente" },
            statusCode: StatusCodes.Status404NotFound);
    }

    return Results.Ok(new
    {
        suscripcionActiva = lavadero.SuscripcionVigente(reloj.GetUtcNow()),
        suscripcionVenceEl = lavadero.SuscripcionVenceEl,
        mercadopagoVinculado = lavadero.MpVinculado,
    });
})
.WithName("PerfilLavadero")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Búsqueda por proximidad (CU-01, US-C07). Tres modos excluyentes: coordenadas
// directas —la distancia se calcula en la base local con Haversine, D-08.2—,
// una dirección que se resuelve con el puerto IGeocodificador (D-08.4) o un
// texto que primero busca por nombre/dirección y, si no hay coincidencias, cae
// a la geocodificación (D-21.17). Con el stub el modo dirección responde 503:
// "proveedor no configurado" nunca se confunde con "no hay lavaderos en el
// radio" (CA-7.4).
app.MapGet("/api/lavaderos/cercanos", async (
    string? lat,
    string? lon,
    string? radioMetros,
    string? direccion,
    string? texto,
    BusquedaLavaderosServicio servicio,
    CancellationToken ct) =>
{
    var tieneUbicacion = !string.IsNullOrWhiteSpace(lat) || !string.IsNullOrWhiteSpace(lon);
    var tieneDireccion = !string.IsNullOrWhiteSpace(direccion);
    var tieneTexto = !string.IsNullOrWhiteSpace(texto);

    // Un texto vacío o en blanco es un parámetro inválido, no "sin texto".
    if (texto is not null && !tieneTexto)
    {
        return Results.BadRequest(new { error = "parametros_invalidos" });
    }

    if (tieneTexto)
    {
        // El texto se ordena por distancia, así que exige el punto de referencia.
        if (tieneDireccion ||
            string.IsNullOrWhiteSpace(lat) ||
            string.IsNullOrWhiteSpace(lon))
        {
            return Results.BadRequest(new { error = "parametros_invalidos" });
        }
    }
    else if (tieneUbicacion == tieneDireccion)
    {
        return Results.BadRequest(new { error = "parametros_invalidos" });
    }

    var radio = BusquedaLavaderosServicio.RadioPorDefectoMetros;
    if (!string.IsNullOrWhiteSpace(radioMetros) &&
        !int.TryParse(
            radioMetros,
            System.Globalization.NumberStyles.Integer,
            System.Globalization.CultureInfo.InvariantCulture,
            out radio))
    {
        return Results.BadRequest(new { error = "radio_invalido" });
    }

    try
    {
        ResultadoBusqueda resultado;

        if (tieneTexto)
        {
            if (!double.TryParse(
                    lat,
                    System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture,
                    out var latitudTexto) ||
                !double.TryParse(
                    lon,
                    System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture,
                    out var longitudTexto))
            {
                return Results.BadRequest(new { error = "ubicacion_invalida" });
            }

            resultado = await servicio.BuscarPorTextoAsync(
                texto!, latitudTexto, longitudTexto, radio, ct);
        }
        else if (tieneDireccion)
        {
            resultado = await servicio.BuscarPorDireccionAsync(direccion!, radio, ct);
        }
        else
        {
            if (!double.TryParse(
                    lat,
                    System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture,
                    out var latitud) ||
                !double.TryParse(
                    lon,
                    System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture,
                    out var longitud))
            {
                return Results.BadRequest(new { error = "ubicacion_invalida" });
            }

            resultado = await servicio.BuscarPorUbicacionAsync(latitud, longitud, radio, ct);
        }

        return Results.Ok(BusquedaLavaderosAJson(resultado));
    }
    catch (UbicacionInvalidaException)
    {
        return Results.BadRequest(new { error = "ubicacion_invalida" });
    }
    catch (RadioInvalidoException)
    {
        return Results.BadRequest(new { error = "radio_invalido" });
    }
    catch (DireccionNoEncontradaException)
    {
        return Results.NotFound(new { error = "direccion_no_encontrada" });
    }
    catch (ProveedorMapasNoConfiguradoException)
    {
        return Results.Json(
            new { error = "proveedor_mapas_no_configurado" },
            statusCode: StatusCodes.Status503ServiceUnavailable);
    }
    catch (ProveedorMapasNoDisponibleException)
    {
        return Results.Json(
            new { error = "proveedor_mapas_no_disponible" },
            statusCode: StatusCodes.Status503ServiceUnavailable);
    }
    catch (System.Data.Common.DbException)
    {
        return Results.Json(
            new { error = "busqueda_no_disponible" },
            statusCode: StatusCodes.Status500InternalServerError);
    }
})
.WithName("BuscarLavaderosCercanos")
.RequireAuthorization(Politicas.Cliente)
.WithOpenApi();

// Ciclo de vida del turno desde la agenda (CU-06, US-A06): finalizar (en_curso),
// cancelar (confirmado, D-04.3) y no_presentado manual (confirmado). Toda
// transición pasa por Turno.TransicionarA; una no permitida da 409
// turno_transicion_invalida. Un turno de otro lavadero es 404 (D-04.7).
app.MapPost("/api/lavaderos/{id:guid}/turnos/{turnoId:guid}/finalizar", async (
    Guid id,
    Guid turnoId,
    AgendaServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var turno = await servicio.FinalizarAsync(id, turnoId, ct);
        return turno is null
            ? Results.NotFound(new { error = "turno_no_encontrado" })
            : Results.Ok(new { turnoId = turno.Id, estado = EstadoAJson(turno.Estado) });
    }
    catch (TurnoTransicionInvalida ex)
    {
        return Results.Conflict(new { error = "turno_transicion_invalida", detalle = ex.Message });
    }
})
.WithName("FinalizarTurno")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// «Mis turnos» (SPECS/slice-14 D-14.1, T-144). La identidad sale del token: un
// cliente nunca puede pedir el historial de otro. Los instantes van en UTC y el
// cliente los formatea en su zona.
app.MapGet("/api/turnos/mios", async (
    ClaimsPrincipal usuario,
    MisTurnosServicio servicio,
    CancellationToken ct) =>
{
    var identidad = IdentidadDelToken.De(usuario);
    if (identidad?.ClienteId is not { } clienteId)
    {
        return Results.NotFound(new { error = "turno_no_encontrado" });
    }

    var turnos = await servicio.ListarAsync(clienteId, DateTime.UtcNow, ct);

    return Results.Ok(turnos.Select(turno => new
    {
        turnoId = turno.Turno.TurnoId,
        lavaderoId = turno.Turno.LavaderoId,
        lavaderoNombre = turno.Turno.LavaderoNombre,
        direccion = turno.Turno.Direccion,
        tipoLavado = turno.Turno.TipoLavado,
        duracionMinutos = turno.Turno.DuracionMinutos,
        inicio = turno.Turno.InicioUtc,
        fin = turno.Turno.FinUtc,
        estado = EstadoAJson(turno.Turno.Estado),
        precioTotal = turno.Turno.PrecioTotal,
        precioSena = turno.Turno.PrecioSena,
        comprobanteDisponible = turno.ComprobanteDisponible,
        cancelable = turno.Cancelable,
        reembolsoEstimado = turno.ReembolsoEstimado,
        reembolsoMotivo = turno.ReembolsoMotivo is { } motivo
            ? ReembolsosAJson.Motivo(motivo)
            : null,
        reembolso = turno.Turno.ReembolsoEstado is { } estadoReembolso
            ? new
            {
                estado = ReembolsosAJson.Estado(estadoReembolso),
                monto = turno.Turno.ReembolsoMonto ?? 0m,
                motivo = turno.Turno.ReembolsoMotivo is { } motivoRegistrado
                    ? ReembolsosAJson.Motivo(motivoRegistrado)
                    : null,
            }
            : null,
    }));
})
.WithName("ListarMisTurnos")
.RequireAuthorization(Politicas.Cliente)
.WithOpenApi();

// Cancelación por el cliente (SPECS/slice-14 D-14.3, T-144). Endpoint separado
// del administrativo a propósito: `RequireAuthorization` combina con OR y la
// política Administrador no valida pertenencia.
app.MapPost("/api/turnos/{turnoId:guid}/cancelar", async (
    Guid turnoId,
    ClaimsPrincipal usuario,
    CancelacionClienteServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var resultado = await servicio.CancelarAsync(
            turnoId,
            IdentidadDelToken.De(usuario),
            DateTime.UtcNow,
            ct);

        return resultado is null
            ? Results.NotFound(new { error = "turno_no_encontrado" })
            : Results.Ok(new
            {
                turnoId = resultado.Turno.Id,
                estado = EstadoAJson(resultado.Turno.Estado),
                reembolso = new
                {
                    estado = ReembolsosAJson.Estado(resultado.Reembolso.Estado),
                    monto = resultado.Reembolso.Monto,
                    motivo = ReembolsosAJson.Motivo(resultado.Reembolso.Motivo),
                },
            });
    }
    catch (TurnoTransicionInvalida ex)
    {
        return Results.Conflict(new { error = "turno_transicion_invalida", detalle = ex.Message });
    }
})
.WithName("CancelarTurnoCliente")
.RequireAuthorization(Politicas.Cliente)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/turnos/{turnoId:guid}/cancelar", async (
    Guid id,
    Guid turnoId,
    AgendaServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var turno = await servicio.CancelarAsync(id, turnoId, ct);
        return turno is null
            ? Results.NotFound(new { error = "turno_no_encontrado" })
            : Results.Ok(new { turnoId = turno.Id, estado = EstadoAJson(turno.Estado) });
    }
    catch (TurnoTransicionInvalida ex)
    {
        return Results.Conflict(new { error = "turno_transicion_invalida", detalle = ex.Message });
    }
})
.WithName("CancelarTurno")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

app.MapPost("/api/lavaderos/{id:guid}/turnos/{turnoId:guid}/no-presentado", async (
    Guid id,
    Guid turnoId,
    AgendaServicio servicio,
    CancellationToken ct) =>
{
    try
    {
        var turno = await servicio.MarcarNoPresentadoAsync(id, turnoId, ct);
        return turno is null
            ? Results.NotFound(new { error = "turno_no_encontrado" })
            : Results.Ok(new { turnoId = turno.Id, estado = EstadoAJson(turno.Estado) });
    }
    catch (TurnoTransicionInvalida ex)
    {
        return Results.Conflict(new { error = "turno_transicion_invalida", detalle = ex.Message });
    }
})
.WithName("MarcarNoPresentado")
.RequireAuthorization(Politicas.Administrador, Politicas.PropietarioDelLavadero)
.WithOpenApi();

// Login (CU-10, SPECS/slice-05 T-53). Endpoint anónimo: verifica credenciales y
// emite la sesión. El rechazo es siempre 401 con el mismo cuerpo genérico
// (CA-9.4): no distingue usuario inexistente, inactivo ni contraseña errónea.
app.MapPost("/api/auth/login", async (
    SolicitudLoginHttp cuerpo,
    AutenticacionServicio servicio,
    CancellationToken ct) =>
{
    if (string.IsNullOrWhiteSpace(cuerpo.NombreUsuario) ||
        string.IsNullOrWhiteSpace(cuerpo.Contrasena))
    {
        return Results.BadRequest(new { error = "datos_invalidos" });
    }

    try
    {
        var sesion = await servicio.IniciarSesionAsync(
            new SolicitudLogin(cuerpo.NombreUsuario, cuerpo.Contrasena), ct);

        return Results.Ok(new
        {
            token = sesion.Sesion.Token,
            expiraEn = sesion.Sesion.ExpiraEnUtc,
            rol = RolAJson(sesion.Rol),
            lavaderoId = sesion.LavaderoId,
        });
    }
    catch (UsuarioNoEncontradoException)
    {
        return Results.Json(
            new { error = "credenciales_invalidas" },
            statusCode: StatusCodes.Status401Unauthorized);
    }
})
.WithName("IniciarSesion")
.WithOpenApi();

// Alta de cuentas (CU-11, SPECS/slice-08 T-84). Endpoints anónimos: quien se
// registra todavía no tiene sesión. Cada alta corre dentro de una única
// transacción y responde 201 con el token ya emitido (D-09.2/D-09.3). La
// proyección es por endpoint (§5.5): la clave que no aplica no viaja, ni
// siquiera como null.
app.MapPost("/api/registro/cliente", async (
    RegistroClienteHttp cuerpo,
    Registro.RegistroServicio servicio,
    CancellationToken ct) =>
{
    if (cuerpo is null)
    {
        return Results.BadRequest(new { error = "datos_invalidos" });
    }

    try
    {
        var registro = await servicio.RegistrarClienteAsync(
            new Registro.ClienteNuevo(
                cuerpo.Nombre ?? string.Empty,
                cuerpo.Usuario ?? string.Empty,
                cuerpo.Contrasena ?? string.Empty),
            ct);

        return Results.Created($"/api/registro/cliente/{registro.UsuarioId}", new
        {
            usuarioId = registro.UsuarioId,
            clienteId = registro.ClienteId!.Value,
            rol = RolAJson(registro.Rol),
            token = registro.Sesion.Token,
            expiraEn = registro.Sesion.ExpiraEnUtc,
        });
    }
    catch (Registro.NombreInvalidoException)
    {
        return Results.BadRequest(new { error = "nombre_invalido" });
    }
    catch (Registro.UsuarioInvalidoException)
    {
        return Results.BadRequest(new { error = "usuario_invalido" });
    }
    catch (Registro.ContrasenaInvalidaException)
    {
        return Results.BadRequest(new { error = "contrasena_invalida" });
    }
    catch (UsuarioYaExisteException)
    {
        return Results.Conflict(new { error = "usuario_ya_existe" });
    }
    catch (DbUpdateException)
    {
        return Results.Json(
            new { error = "registro_no_disponible" },
            statusCode: StatusCodes.Status500InternalServerError);
    }
})
.WithName("RegistrarCliente")
.WithOpenApi();

app.MapPost("/api/registro/administrador", async (
    RegistroAdministradorHttp cuerpo,
    Registro.RegistroServicio servicio,
    CancellationToken ct) =>
{
    if (cuerpo is null)
    {
        return Results.BadRequest(new { error = "datos_invalidos" });
    }

    try
    {
        var registro = await servicio.RegistrarAdministradorAsync(
            new Registro.AdministradorNuevo(
                cuerpo.Nombre ?? string.Empty,
                cuerpo.Usuario ?? string.Empty,
                cuerpo.Contrasena ?? string.Empty,
                cuerpo.NombreLavadero ?? string.Empty,
                cuerpo.Direccion,
                cuerpo.Latitud,
                cuerpo.Longitud),
            ct);

        return Results.Created($"/api/registro/administrador/{registro.UsuarioId}", new
        {
            usuarioId = registro.UsuarioId,
            lavaderoId = registro.LavaderoId!.Value,
            rol = RolAJson(registro.Rol),
            token = registro.Sesion.Token,
            expiraEn = registro.Sesion.ExpiraEnUtc,
        });
    }
    catch (Registro.NombreInvalidoException)
    {
        return Results.BadRequest(new { error = "nombre_invalido" });
    }
    catch (Registro.UsuarioInvalidoException)
    {
        return Results.BadRequest(new { error = "usuario_invalido" });
    }
    catch (Registro.ContrasenaInvalidaException)
    {
        return Results.BadRequest(new { error = "contrasena_invalida" });
    }
    catch (Registro.LavaderoInvalidoException)
    {
        return Results.BadRequest(new { error = "lavadero_invalido" });
    }
    catch (Registro.UbicacionInvalidaException)
    {
        return Results.BadRequest(new { error = "ubicacion_invalida" });
    }
    catch (UsuarioYaExisteException)
    {
        return Results.Conflict(new { error = "usuario_ya_existe" });
    }
    catch (DbUpdateException)
    {
        return Results.Json(
            new { error = "registro_no_disponible" },
            statusCode: StatusCodes.Status500InternalServerError);
    }
})
.WithName("RegistrarAdministrador")
.WithOpenApi();

// Webhook IPN de Mercado Pago (T-17..T-19). Es la ÚNICA puerta de confirmación
// de un turno (RB-1, AGENTS §2.4): el retorno del navegador del cliente no
// confirma nada. Secuencia: extraer el pago notificado, validar la firma HMAC
// (401 si no es válida o está fuera de tolerancia) y delegar en el servicio, que
// registra el pago y transiciona el turno de forma idempotente.
app.MapPost("/api/webhooks/mercadopago", async (
    HttpRequest request,
    WebhookSignatureValidator validador,
    WebhookPagoServicio servicio,
    CancellationToken ct) =>
{
    // El body es opcional: el IPN legacy manda `topic`/`id` por query string y
    // puede venir vacío. El Webhooks moderno manda JSON. Se aceptan ambos.
    string cuerpo;
    using (var lector = new StreamReader(request.Body))
    {
        cuerpo = await lector.ReadToEndAsync(ct);
    }

    JsonDocument? documento = null;
    if (!string.IsNullOrWhiteSpace(cuerpo))
    {
        try
        {
            documento = JsonDocument.Parse(cuerpo);
        }
        catch (JsonException)
        {
            return Results.BadRequest(new { error = "cuerpo_invalido" });
        }
    }

    using (documento)
    {
        JsonElement? raiz = documento?.RootElement;
        var query = request.Query;
        var tipo = TextoDe(raiz, "type")
            ?? query["type"].FirstOrDefault()
            ?? query["topic"].FirstOrDefault();
        var accion = TextoDe(raiz, "action");
        var dataId = ExtraerDataId(raiz)
            ?? query["data.id"].FirstOrDefault()
            ?? query["id"].FirstOrDefault();
        // Slice-20 (D-20.5): `user_id` del payload es la cuenta que cobró (el
        // lavadero) y permite resolver el token cuando el pago todavía no
        // tiene fila en `pagos`. MP lo manda como número o texto.
        var userId = TextoDe(raiz, "user_id")
            ?? query["user_id"].FirstOrDefault();

        if (string.IsNullOrWhiteSpace(dataId))
        {
            return Results.BadRequest(new { error = "sin_data_id" });
        }

        var xSignature = request.Headers["x-signature"].FirstOrDefault();
        var xRequestId = request.Headers["x-request-id"].FirstOrDefault();

        if (!validador.EsValida(xSignature, xRequestId, dataId))
        {
            return Results.Json(new { error = "firma_invalida" }, statusCode: StatusCodes.Status401Unauthorized);
        }

        try
        {
            var resultado = await servicio.ProcesarAsync(tipo, accion, dataId, userId, ct);
            app.Logger.LogInformation(
                "Webhook MP {Tipo}/{Accion} dataId={DataId} userId={UserId}: {Resultado}.",
                tipo, accion, dataId, userId, resultado);

            return resultado switch
            {
                // 404/409 para que Mercado Pago reintente: un 200 sobre un
                // pago que todavía no se pudo asociar pierde el aviso.
                ResultadoWebhook.TurnoNoEncontrado => Results.Json(
                    new { error = "turno_no_encontrado", resultado = resultado.ToString() },
                    statusCode: StatusCodes.Status404NotFound),
                ResultadoWebhook.PagoSinConfirmar => Results.Json(
                    new { error = "pago_sin_confirmar", resultado = resultado.ToString() },
                    statusCode: StatusCodes.Status409Conflict),
                _ => Results.Ok(new { resultado = resultado.ToString() }),
            };
        }
        catch (ComprobanteNoEmitidoException ex)
        {
            // CU-04: la confirmación no pudo emitir el comprobante. No se
            // persiste ni el pago ni la confirmación (RB-3). Mercado Pago
            // reintentará; el error es de configuración del servidor.
            return Results.Json(
                new { error = "comprobante_no_emitido", detalle = ex.Message },
                statusCode: StatusCodes.Status500InternalServerError);
        }
        catch (MercadoPagoNoVinculadoException ex)
        {
            // Slice-20 (D-20.5): el lavadero del pago quedó desvinculado, así
            // que el pago no se puede verificar. Nada se confirma (RB-1);
            // MP reintenta y el lavadero repara re-vinculando.
            return Results.Json(
                new { error = "verificacion_no_disponible", detalle = ex.Message },
                statusCode: StatusCodes.Status503ServiceUnavailable);
        }
    }
})
.WithName("WebhookMercadoPago")
.WithOpenApi();

// Slice-20 (D-20.1): migraciones al arranque, sin condición — el despliegue
// (docker compose up -d --build) queda autónomo y también en Production.
// Idempotente: en los tests la fixture ya migró y esta pasada no hace nada.
// Revierte «migraciones manuales» (DOCS/DIAGRAMAS.md D7, ARCHITECTURE.md §7.5,
// actualizados en T-226).
await using (var scope = app.Services.CreateAsyncScope())
{
    var db = scope.ServiceProvider.GetRequiredService<WashPointsDbContext>();
    var pendientes = await db.Database.GetPendingMigrationsAsync();
    await db.Database.MigrateAsync();
    using var loggerFactory = LoggerFactory.Create(logging => logging.AddConsole());
    loggerFactory.CreateLogger("WashPoints.Migraciones").LogInformation(
        "Migraciones aplicadas al arrancar ({cantidad} pendientes).", pendientes.Count());
}

app.Run();

/// <summary>Extrae <c>data.id</c> del IPN, que MP envía como texto o número.</summary>
static string? ExtraerDataId(JsonElement? raiz)
{
    if (raiz is not { } r ||
        !r.TryGetProperty("data", out var data) ||
        data.ValueKind != JsonValueKind.Object ||
        !data.TryGetProperty("id", out var id))
    {
        return null;
    }

    return id.ValueKind switch
    {
        JsonValueKind.String => id.GetString(),
        JsonValueKind.Number => id.GetRawText(),
        _ => null,
    };
}

/// <summary>Lee una propiedad escalar del body (texto o número) o null.</summary>
static string? TextoDe(JsonElement? raiz, string propiedad)
{
    if (raiz is not { } r || !r.TryGetProperty(propiedad, out var valor))
    {
        return null;
    }

    return valor.ValueKind switch
    {
        JsonValueKind.String => valor.GetString(),
        JsonValueKind.Number => valor.GetRawText(),
        _ => null,
    };
}

/// <summary>
/// Origen del panel para las redirecciones del callback OAuth (slice-20,
/// D-20.3): sale del origen del <c>MercadoPago:RedirectUri</c> configurado. Si
/// no hay RedirectUri, se usa el origen de la URL de retorno por defecto
/// (sólo alcanza las redirecciones de error).
/// </summary>
static string OrigenDelPanel(
    OpcionesVinculacionMp vinculacion,
    OpcionesMercadoPago opciones)
{
    if (Uri.TryCreate(vinculacion.RedirectUri, UriKind.Absolute, out var callback))
    {
        return callback.GetLeftPart(UriPartial.Authority);
    }

    return new Uri(opciones.UrlRetorno).GetLeftPart(UriPartial.Authority);
}

/// <summary>
/// Página puente del retorno OAuth (slice-24, D-24.2). El navegador del
/// teléfono no lanza un esquema propio sin un gesto del usuario, así que se
/// muestra el resultado y un botón que abre el deep link de la app. Por la
/// página sólo viaja el estado (<c>ok</c>/<c>error</c>): ni el <c>code</c> ni
/// los tokens (CA-S20.12, CA-S24.5).
/// </summary>
static string PaginaRetornoOauth(string estado, string enlaceApp)
{
    var exitoso = estado == "ok";

    return PaginaPuente(
        exitoso ? "Cuenta vinculada" : "No se pudo vincular",
        exitoso
            ? "La cuenta de Mercado Pago quedó vinculada a tu lavadero."
            : "No pudimos completar la vinculación. Volvé a la app e intentá de nuevo.",
        enlaceApp);
}

/// <summary>
/// Página del retorno del checkout móvil (slice-24, D-24.11). Traduce el
/// estado publicado por Mercado Pago a un mensaje y abre el deep link
/// <c>washpoints://pagos/retorno?estado=…&amp;turnoId=…</c>. El estado es sólo
/// una pista de navegación: el turno lo confirma el webhook o
/// <c>verificar-pago</c> (RB-1).
/// </summary>
static string PaginaRetornoPago(string estado, Guid? turno, string? urlRetornoApp)
{
    var (titulo, mensaje) = estado switch
    {
        "approved" => (
            "Pago aprobado",
            "Estamos confirmando tu turno. Abrí Wash Points para ver el comprobante."),
        "pending" => (
            "Pago pendiente",
            "Mercado Pago todavía está procesando el pago. Abrí Wash Points para ver el estado."),
        _ => (
            "Pago no completado",
            "No pudimos confirmar el pago. Abrí Wash Points para reintentar desde Mis turnos."),
    };

    string? enlace = null;

    // Sin deep link configurado la página sigue siendo útil (app no instalada
    // o sólo puente configurado): informa el estado y no inventa un enlace.
    if (!string.IsNullOrWhiteSpace(urlRetornoApp) &&
        urlRetornoApp.TrimStart().StartsWith("washpoints://", StringComparison.OrdinalIgnoreCase))
    {
        var consulta = new StringBuilder("?estado=").Append(Uri.EscapeDataString(estado));
        if (turno is { } id)
        {
            consulta.Append("&turnoId=").Append(id);
        }

        enlace = $"{urlRetornoApp.Trim().TrimEnd('/')}{consulta}";
    }

    return PaginaPuente(titulo, mensaje, enlace);
}

/// <summary>
/// HTML común de las páginas puente (slice-24). El enlace es opcional: sin él
/// la página sólo informa el resultado. Todo lo interpolado se escapa y por la
/// URL nunca viajan tokens ni credenciales.
/// </summary>
static string PaginaPuente(string titulo, string mensaje, string? enlaceApp)
{
    // El chequeo va inline para que el análisis de nulabilidad del compilador
    // sepa que `HtmlEncode` recibe un valor no nulo.
    var enlace = string.IsNullOrWhiteSpace(enlaceApp)
        ? string.Empty
        : System.Net.WebUtility.HtmlEncode(enlaceApp);
    var conEnlace = enlace.Length > 0;

    var accion = conEnlace
        ? $"""
            <a id="volver" href="{enlace}">Volver a Wash Points</a>
            <small>Si la app no se abre, abrila desde el teléfono.</small>
            """
        : """
            <small>Abrí Wash Points desde el teléfono para ver el estado.</small>
            """;

    var script = conEnlace
        ? """
            <script>
              // Intento automático; si el navegador lo bloquea, queda el botón.
              window.setTimeout(function () {
                var volver = document.getElementById('volver');
                if (volver) {
                  window.location.href = volver.getAttribute('href');
                }
              }, 600);
            </script>
            """
        : string.Empty;

    return $$"""
        <!DOCTYPE html>
        <html lang="es">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <title>{{titulo}} · Wash Points</title>
          <style>
            :root { color-scheme: light dark; }
            body {
              margin: 0;
              min-height: 100vh;
              display: flex;
              align-items: center;
              justify-content: center;
              background: #0b0b0b;
              color: #f5f5f5;
              font-family: system-ui, -apple-system, "Segoe UI", sans-serif;
            }
            main { max-width: 26rem; padding: 2rem 1.5rem; text-align: center; }
            h1 { margin: 0 0 0.75rem; font-size: 1.4rem; }
            p { margin: 0 0 1.5rem; line-height: 1.5; color: #cfcfcf; }
            a {
              display: inline-block;
              padding: 0.85rem 1.4rem;
              border-radius: 0.6rem;
              background: #1db954;
              color: #04110a;
              font-weight: 600;
              text-decoration: none;
            }
            small { display: block; margin-top: 1.25rem; color: #8a8a8a; }
          </style>
        </head>
        <body>
          <main>
            <h1>{{titulo}}</h1>
            <p>{{mensaje}}</p>
            {{accion}}
          </main>
          {{script}}
        </body>
        </html>
        """;
}

/// <summary>
/// Estado del pago que Mercado Pago publica en <c>back_urls</c>, traducido al
/// vocabulario del deep link (slice-24, D-24.11). Cualquier valor desconocido
/// se informa como fallo: la app nunca confirma por este parámetro (RB-1).
/// </summary>
static string EstadoRetornoPago(string? estado) => estado?.Trim().ToLowerInvariant() switch
{
    "approved" => "approved",
    "pending" or "in_process" or "authorized" => "pending",
    _ => "failure",
};

/// <summary>GUID del turno en el retorno de pago; un valor inválido se ignora.</summary>
static Guid? GuidDelRetornoPago(string? valor) =>
    Guid.TryParse(valor, out var id) ? id : null;

/// <summary>
/// Propiedad de un turno (slice-09, T-95): el cliente solo ve los suyos y el
/// administrador solo los de su lavadero (misma regla que D-06.3).
/// </summary>
static bool EsTurnoDelPortador(Turno turno, IdentidadUsuario identidad) =>
    identidad.Rol == RolUsuario.Cliente
        ? identidad.ClienteId is not null && turno.ClienteId == identidad.ClienteId
        : identidad.LavaderoId is not null && turno.LavaderoId == identidad.LavaderoId;

static string EstadoAJson(EstadoTurno estado) => estado switch
{
    EstadoTurno.PendientePago => "pendiente_pago",
    EstadoTurno.Confirmado => "confirmado",
    EstadoTurno.EnCurso => "en_curso",
    EstadoTurno.Finalizado => "finalizado",
    EstadoTurno.Cancelado => "cancelado",
    EstadoTurno.NoPresentado => "no_presentado",
    EstadoTurno.Expirado => "expirado",
    _ => estado.ToString().ToLowerInvariant(),
};

/// <summary>
/// Vista HTTP de un turno propio: la comparten <c>ConsultarTurno</c> y
/// <c>verificar-pago</c> para que el cliente parsee una sola forma.
/// </summary>
static TurnoRespuesta TurnoAJson(Turno turno) => new(
    Id: turno.Id,
    Estado: EstadoAJson(turno.Estado),
    PuestoId: turno.PuestoId,
    LavaderoId: turno.LavaderoId,
    Desde: ConversorHorario.ALocal(turno.InicioUtc),
    Hasta: ConversorHorario.ALocal(turno.FinUtc),
    PrecioSena: turno.PrecioSena,
    MontoSena: turno.PrecioSena, // slice-20 (D-20.4): monto exacto de la seña.
    MpPreferenceId: turno.MpPreferenceId,
    InitPoint: turno.InitPoint,
    Conciliacion: null);

/// <summary>Proyección JSON de un puesto (CU-05, §5.1).</summary>
static object PuestoAJson(Puesto puesto) => new
{
    id = puesto.Id,
    nombre = puesto.Nombre,
    activo = puesto.Activo,
};

/// <summary>Proyección JSON de un tipo de lavado (slice-13, §5.3).</summary>
static object TipoLavadoAJson(TipoLavado tipo) => new
{
    id = tipo.Id,
    nombre = tipo.Nombre,
    duracionMinutos = tipo.DuracionMinutos,
    precioTotal = tipo.PrecioTotal,
    precioSena = tipo.PrecioSena,
    activo = tipo.Activo,
};

/// <summary>Proyección JSON de un turno de agenda (CU-06, §5.1): hora local.</summary>
static object TurnoAgendaAJson(TurnoAgenda turno) => new
{
    turnoId = turno.TurnoId,
    puestoId = turno.PuestoId,
    puesto = turno.Puesto,
    tipoLavado = turno.TipoLavado,
    origen = turno.Origen switch
    {
        OrigenTurno.App => "app",
        _ => "espontanea",
    },
    estado = EstadoAJson(turno.Estado),
    desde = ConversorHorario.ALocal(turno.InicioUtc),
    hasta = ConversorHorario.ALocal(turno.FinUtc),
};

/// <summary>
/// Resuelve el día local del lavadero (o el de hoy si no se pidió fecha).
/// Devuelve <c>false</c> cuando el formato no es <c>yyyy-MM-dd</c>.
/// </summary>
static bool TryParseDiaLocal(string? fecha, out DateOnly dia)
{
    if (string.IsNullOrWhiteSpace(fecha))
    {
        dia = DateOnly.FromDateTime(ConversorHorario.ALocal(DateTime.UtcNow));
        return true;
    }

    return DateOnly.TryParseExact(
        fecha,
        "yyyy-MM-dd",
        System.Globalization.CultureInfo.InvariantCulture,
        System.Globalization.DateTimeStyles.None,
        out dia);
}

/// <summary>Límites UTC del día local: [00:00 local, 00:00 local del día siguiente).</summary>
static (DateTime DesdeUtc, DateTime HastaUtc) RangoDelDiaLocal(DateOnly dia)
{
    var inicioLocal = dia.ToDateTime(TimeOnly.MinValue);
    return (ConversorHorario.AUtc(inicioLocal), ConversorHorario.AUtc(inicioLocal.AddDays(1)));
}

/// <summary>Proyección del resumen: tres magnitudes de dinero que no se suman (CA-8.2).</summary>
static object ResumenMetricasAJson(ResumenDiario resumen) => new
{
    fecha = resumen.Fecha.ToString("yyyy-MM-dd", System.Globalization.CultureInfo.InvariantCulture),
    capacidad = new
    {
        puestosTotal = resumen.Capacidad.PuestosTotal,
        puestosActivos = resumen.Capacidad.PuestosActivos,
        puestosOcupados = resumen.Capacidad.PuestosOcupados,
        calculadaEn = resumen.Capacidad.CalculadoEnUtc,
    },
    ingresos = new
    {
        senasCobradas = resumen.Ingresos.SenasCobradas,
        facturadoTotal = resumen.Ingresos.FacturadoTotal,
        facturadoMostrador = resumen.Ingresos.FacturadoMostrador,
        moneda = resumen.Ingresos.Moneda,
    },
    turnos = new
    {
        atendidos = resumen.Turnos.Atendidos,
        espontaneos = resumen.Turnos.Espontaneos,
        noPresentados = resumen.Turnos.NoPresentados,
        cancelaciones = resumen.Turnos.Cancelaciones,
    },
};

/// <summary>
/// Proyección de la búsqueda: la distancia viaja con el centro y el radio que
/// la produjeron, y la ocupación es una foto del momento (D-08.5, D-08.9).
/// </summary>
static object BusquedaLavaderosAJson(ResultadoBusqueda resultado) => new
{
    centro = new { latitud = resultado.Latitud, longitud = resultado.Longitud },
    radioMetros = resultado.RadioMetros,
    modo = resultado.Modo,
    resultados = resultado.Resultados.Select(lavadero => new
    {
        lavaderoId = lavadero.LavaderoId,
        nombre = lavadero.Nombre,
        direccion = lavadero.Direccion,
        distanciaMetros = Math.Round(lavadero.DistanciaMetros, 1, MidpointRounding.AwayFromZero),
        latitud = lavadero.Latitud,
        longitud = lavadero.Longitud,
        ocupacion = new
        {
            puestosTotales = lavadero.PuestosTotales,
            puestosActivos = lavadero.PuestosActivos,
            ocupadosAhora = lavadero.OcupadosAhora,
        },
    }),
};

/// <summary>Proyección de la ocupación: la tasa siempre viaja con su ventana.</summary>
static object OcupacionMetricasAJson(OcupacionDelDia ocupacion) => new
{
    desde = ocupacion.DesdeUtc,
    hasta = ocupacion.HastaUtc,
    puestos = ocupacion.Puestos.Select(puesto => new
    {
        puestoId = puesto.PuestoId,
        nombre = puesto.Nombre,
        minutosOcupados = puesto.MinutosOcupados,
        minutosVentana = puesto.MinutosVentana,
        tasa = puesto.Tasa,
    }),
};

/// <summary>Rol del usuario en su forma snake_case para la respuesta de login (§5.1).</summary>
static string RolAJson(RolUsuario rol) =>
    rol == RolUsuario.Administrador ? "administrador" : "cliente";

/// <summary>Parsea el filtro de estado de la agenda en su forma snake_case (§5.1).</summary>
static bool TryParseEstado(string valor, out EstadoTurno estado)
{
    switch (valor)
    {
        case "pendiente_pago":
            estado = EstadoTurno.PendientePago;
            return true;
        case "confirmado":
            estado = EstadoTurno.Confirmado;
            return true;
        case "en_curso":
            estado = EstadoTurno.EnCurso;
            return true;
        case "finalizado":
            estado = EstadoTurno.Finalizado;
            return true;
        case "cancelado":
            estado = EstadoTurno.Cancelado;
            return true;
        case "no_presentado":
            estado = EstadoTurno.NoPresentado;
            return true;
        case "expirado":
            estado = EstadoTurno.Expirado;
            return true;
        default:
            estado = default;
            return false;
    }
}

/// <summary>Cuerpo de la solicitud de reserva. `inicio` en hora local del lavadero.</summary>
public sealed record SolicitudReservaHttp(
    Guid PuestoId,
    Guid TipoLavadoId,
    Guid ClienteId,
    string? Inicio);

/// <summary>Cuerpo de la creación de puesto (CU-05).</summary>
public sealed record SolicitudPuestoHttp(string? Nombre);

/// <summary>Cuerpo del alta y la edición de tipo de lavado (CU-05, slice-13).</summary>
public sealed record SolicitudTipoLavadoHttp(
    string? Nombre,
    int? DuracionMinutos,
    decimal? PrecioTotal,
    decimal? PrecioSena);

/// <summary>Cuerpo del login (CU-10); credenciales en claro solo en tránsito.</summary>
public sealed record SolicitudLoginHttp(string? NombreUsuario, string? Contrasena);

/// <summary>Cuerpo del alta de cliente (slice-08, D-09.2).</summary>
public sealed record RegistroClienteHttp(string? Nombre, string? Usuario, string? Contrasena);

/// <summary>
/// Cuerpo del alta de administrador (slice-08, D-09.3). La ubicación del
/// lavadero es obligatoria para que el local aparezca en la búsqueda por
/// proximidad; `direccion` es opcional.
/// </summary>
public sealed record RegistroAdministradorHttp(
    string? Nombre,
    string? Usuario,
    string? Contrasena,
    string? NombreLavadero,
    double? Latitud,
    double? Longitud,
    string? Direccion);

/// <summary>Cuerpo de la demanda espontánea. `inicio` en hora local del lavadero.</summary>
public sealed record SolicitudEspontaneaHttp(
    Guid PuestoId,
    Guid TipoLavadoId,
    string? Inicio,
    string? MedioSena = null);

/// <summary>Cuerpo del canje: payload QR (<c>washpoints://comprobante/…</c>) o código de respaldo.</summary>
public sealed record SolicitudValidarComprobanteHttp(string? Comprobante);

/// <summary>Cuerpo de la reconciliación: lote de canjes registrados offline.</summary>
public sealed record SolicitudReconciliacionHttp(List<CanjeOfflineHttp>? Canjes);

/// <summary>Canje offline: hash del comprobante y el instante en que el dispositivo lo validó.</summary>
public sealed record CanjeOfflineHttp(string? Hash, DateTimeOffset? ValidadoEn);

/// <summary>Franja enviada por el panel; horas en formato HH:mm.</summary>
public sealed record FranjaSolicitudHttp(int DiaSemana, string? Apertura, string? Cierre);

/// <summary>Cuerpo del reemplazo de horarios: la semana completa del lavadero.</summary>
public sealed record HorariosSolicitud(List<FranjaSolicitudHttp>? Franjas);

/// <summary>Tipos de lavado que atiende un puesto; lista vacía = todos.</summary>
public sealed record SolicitudTiposLavadoPuestoHttp(List<Guid>? TiposLavadoIds);

/// <summary>Punto de entrada para los tests de integración (WebApplicationFactory).</summary>
public partial class Program;

/// <summary>
/// Vista HTTP de un turno propio: la comparten <c>ConsultarTurno</c> y
/// <c>verificar-pago</c> para que el cliente parsee una sola forma.
/// </summary>
public sealed record TurnoRespuesta(
    Guid Id,
    string Estado,
    Guid PuestoId,
    Guid LavaderoId,
    DateTime Desde,
    DateTime Hasta,
    decimal PrecioSena,
    decimal MontoSena,
    string? MpPreferenceId,
    string? InitPoint,
    string? Conciliacion);
