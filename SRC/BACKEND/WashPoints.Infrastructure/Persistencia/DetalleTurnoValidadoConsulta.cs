using Microsoft.EntityFrameworkCore;
using WashPoints.Domain.Comprobantes;
using WashPoints.Domain.Turnos;
using WashPoints.Infrastructure.Pagos;

namespace WashPoints.Infrastructure.Persistencia;

/// <summary>
/// Arma el detalle legible del turno que se acaba de validar en el mostrador.
///
/// Es una lectura decorativa: no participa de la transición ni de la ocupación,
/// sólo traduce ids a los nombres que el operario necesita ver (RB-3). Se lee
/// después del commit del canje y con <c>AsNoTracking</c>, así que no ensucia el
/// change tracker de la transacción que ya cerró.
/// </summary>
public sealed class DetalleTurnoValidadoConsulta : IDetalleTurnoValidadoConsulta
{
    /// <summary>Nombre que ve el operario cuando el turno nació en el mostrador.</summary>
    private const string ClienteEnMostrador = "Cliente en mostrador (Espontáneo)";

    /// <summary>Respaldo por si el cliente de una reserva no tiene nombre cargado.</summary>
    private const string ClienteSinNombre = "Cliente de la app";

    private const string ServicioSinNombre = "Servicio";
    private const string PuestoSinNombre = "Puesto";

    private readonly WashPointsDbContext _contexto;

    public DetalleTurnoValidadoConsulta(WashPointsDbContext contexto) =>
        _contexto = contexto;

    public async Task<DetalleTurnoValidado?> ObtenerAsync(
        Guid turnoId,
        CancellationToken ct)
    {
        var turno = await _contexto.Turnos
            .AsNoTracking()
            .Where(t => t.Id == turnoId)
            .Select(t => new
            {
                t.ClienteId,
                t.TipoLavadoId,
                t.PuestoId,
                t.InicioUtc,
                t.FinUtc,
                t.PrecioSena,
                t.Origen,
            })
            .FirstOrDefaultAsync(ct);

        if (turno is null)
        {
            return null;
        }

        var esEspontanea = turno.Origen == OrigenTurno.Espontanea;

        var cliente = await _contexto.Clientes
            .AsNoTracking()
            .Where(c => c.Id == turno.ClienteId)
            .Select(c => c.Nombre)
            .FirstOrDefaultAsync(ct);

        var servicio = await _contexto.TiposLavado
            .AsNoTracking()
            .Where(t => t.Id == turno.TipoLavadoId)
            .Select(t => t.Nombre)
            .FirstOrDefaultAsync(ct);

        var puesto = await _contexto.Puestos
            .AsNoTracking()
            .Where(p => p.Id == turno.PuestoId)
            .Select(p => p.Nombre)
            .FirstOrDefaultAsync(ct);

        // El pago no guarda el medio: sólo existe fila cuando el cobro pasó por
        // la pasarela (el efectivo se registra en el turno, sin fila de pago).
        var pagoAprobado = await _contexto.Pagos
            .AsNoTracking()
            .AnyAsync(
                p => p.TurnoId == turnoId && p.Resultado == ResultadoPago.Approved,
                ct);

        return new DetalleTurnoValidado(
            Origen: esEspontanea ? "espontanea" : "app",
            Cliente: esEspontanea
                ? ClienteEnMostrador
                : cliente ?? ClienteSinNombre,
            EsMostrador: esEspontanea,
            Servicio: servicio ?? ServicioSinNombre,
            Puesto: puesto ?? PuestoSinNombre,
            DesdeUtc: turno.InicioUtc,
            HastaUtc: turno.FinUtc,
            Sena: new SenaValidada(
                Monto: turno.PrecioSena,
                Medio: turno.PrecioSena <= 0m
                    ? MedioSenaValidada.SinSena
                    : pagoAprobado
                        ? MedioSenaValidada.MercadoPago
                        : esEspontanea
                            ? MedioSenaValidada.Efectivo
                            // Un turno de app confirmado sólo pudo pagarlo la
                            // pasarela: RB-1 no admite confirmar sin seña.
                            : MedioSenaValidada.MercadoPago,
                Canal: esEspontanea ? CanalSena.Mostrador : CanalSena.Cliente));
    }
}
