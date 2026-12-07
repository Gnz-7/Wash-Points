using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.SignalR;
using WashPoints.Domain.Ocupacion;
using WashPoints.Domain.Turnos;
using WashPoints.Infrastructure.Seguridad;
using WashPoints.Infrastructure.Tiempo;

namespace WashPoints.Api.Hubs;

/// <summary>
/// Hub de disponibilidad en tiempo real (RB-2, ARCHITECTURE §7.3).
///
/// Cada lavadero tiene su propio grupo <c>lavadero-{id}</c>: un cliente se une
/// al abrir la ficha del lavadero y solo recibe los cambios de ese local. El
/// evento servidor→cliente es <c>disponibilidadActualizada</c> y lo emite el
/// publicador de la outbox, no el Hub.
///
/// <see cref="SolicitarSnapshot"/> cubre CA-5.3 (versión backend): devuelve la
/// ocupación vigente en hora local, tomada de la misma consulta que alimenta el
/// endpoint REST (una sola fuente de verdad para reservas y espontáneas).
///
/// Slice-05 (CU-10): toda conexión exige sesión válida. La disponibilidad la ve
/// cualquier sesión; la agenda (canal administrativo) exige, además, ser el
/// administrador dueño del lavadero.
/// </summary>
[Authorize]
public sealed class DisponibilidadHub : Hub
{
    private readonly IDisponibilidadConsulta _consulta;

    public DisponibilidadHub(IDisponibilidadConsulta consulta) => _consulta = consulta;

    /// <summary>Nombre del grupo SignalR de un lavadero. Único para todos los emisores.</summary>
    public static string GrupoDe(Guid lavaderoId) => $"lavadero-{lavaderoId}";

    /// <summary>
    /// Grupo SignalR de la agenda del lavadero (D-04.5, slice-04 T-48): canal
    /// separado del de disponibilidad. El panel administrativo se suscribe acá
    /// y recibe <c>agendaActualizada</c>, no <c>disponibilidadActualizada</c>.
    /// </summary>
    public static string GrupoAgendaDe(Guid lavaderoId) => $"agenda-{lavaderoId}";

    /// <summary>
    /// Grupo SignalR del panel de métricas del lavadero (slice-18, D-18.1).
    /// Es administrativo, como el de agenda: nunca se publica al grupo de
    /// disponibilidad para no filtrar ingresos ni ocupación a los conductores.
    /// </summary>
    public static string GrupoMetricasDe(Guid lavaderoId) => $"metricas-{lavaderoId}";

    /// <summary>Suscribe la conexión a los cambios de ocupación del lavadero.</summary>
    public Task UnirseALavadero(Guid lavaderoId) =>
        Groups.AddToGroupAsync(Context.ConnectionId, GrupoDe(lavaderoId));

    /// <summary>Da de baja la conexión del grupo del lavadero.</summary>
    public Task SalirDeLavadero(Guid lavaderoId) =>
        Groups.RemoveFromGroupAsync(Context.ConnectionId, GrupoDe(lavaderoId));

    /// <summary>
    /// Suscribe la conexión a los cambios de agenda del lavadero. Es el canal
    /// administrativo: exige ser el administrador dueño de ese lavadero (D-05.7).
    /// Un intento ajeno se rechaza sin unir la conexión, con el mismo criterio
    /// que el 403 de los endpoints.
    /// </summary>
    public Task UnirseAAgenda(Guid lavaderoId)
    {
        ExigirPropietario(lavaderoId);
        return Groups.AddToGroupAsync(Context.ConnectionId, GrupoAgendaDe(lavaderoId));
    }

    /// <summary>Da de baja la conexión del grupo de agenda del lavadero.</summary>
    public Task SalirDeAgenda(Guid lavaderoId) =>
        Groups.RemoveFromGroupAsync(Context.ConnectionId, GrupoAgendaDe(lavaderoId));

    /// <summary>
    /// Suscribe la conexión al canal de métricas del lavadero (slice-18,
    /// D-18.1). Misma regla de autorización que la agenda: sólo el
    /// administrador dueño, porque el evento revela que hubo actividad
    /// comercial en el local.
    /// </summary>
    public Task UnirseAMetricas(Guid lavaderoId)
    {
        ExigirPropietario(lavaderoId);
        return Groups.AddToGroupAsync(Context.ConnectionId, GrupoMetricasDe(lavaderoId));
    }

    /// <summary>Da de baja la conexión del grupo de métricas del lavadero.</summary>
    public Task SalirDeMetricas(Guid lavaderoId) =>
        Groups.RemoveFromGroupAsync(Context.ConnectionId, GrupoMetricasDe(lavaderoId));

    /// <summary>
    /// Rechaza la conexión si no es el administrador dueño del lavadero
    /// (D-05.7, D-18.1). Compartido por los canales administrativos.
    /// </summary>
    private void ExigirPropietario(Guid lavaderoId)
    {
        var rol = Context.User?.FindFirst(ClaimsWashPoints.Rol)?.Value;
        var propio = Context.User?.FindFirst(ClaimsWashPoints.LavaderoId)?.Value;

        if (rol != ClaimsWashPoints.Administrador ||
            !Guid.TryParse(propio, out var lavaderoPropio) ||
            lavaderoPropio != lavaderoId)
        {
            throw new HubException("no_es_propietario");
        }
    }

    /// <summary>
    /// Ocupación vigente del lavadero en el rango pedido. El cliente piensa en
    /// hora local; el contrato del dominio, en UTC (§10.6).
    /// </summary>
    public async Task<IReadOnlyList<DisponibilidadItem>> SolicitarSnapshot(
        Guid lavaderoId,
        DateTime desdeLocal,
        DateTime hastaLocal)
    {
        var ocupados = await _consulta.ObtenerOcupadosAsync(
            lavaderoId,
            ConversorHorario.AUtc(desdeLocal),
            ConversorHorario.AUtc(hastaLocal),
            Context.ConnectionAborted);

        return ocupados.Select(i => new DisponibilidadItem(
            i.TurnoId,
            i.PuestoId,
            i.PuestoNombre,
            i.Origen == OrigenTurno.App ? "app" : "espontanea",
            ConversorHorario.ALocal(i.InicioUtc),
            ConversorHorario.ALocal(i.FinUtc))).ToArray();
    }
}

/// <summary>Intervalo ocupado en hora local, tal como lo recibe el cliente (CA-5.3).</summary>
public sealed record DisponibilidadItem(
    Guid TurnoId,
    Guid PuestoId,
    string PuestoNombre,
    string Origen,
    DateTime Desde,
    DateTime Hasta);
