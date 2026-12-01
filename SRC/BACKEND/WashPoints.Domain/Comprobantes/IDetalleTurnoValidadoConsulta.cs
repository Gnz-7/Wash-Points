namespace WashPoints.Domain.Comprobantes;

/// <summary>
/// Lectura del detalle legible de un turno ya validado (RB-3).
///
/// Vive detrás de una interfaz para que el caso de uso del canje no dependa de
/// EF: la implementación real está en Infrastructure y los tests pueden
/// sustituirla sin levantar PostgreSQL.
/// </summary>
public interface IDetalleTurnoValidadoConsulta
{
    /// <summary>Datos del turno, o <c>null</c> si no existe.</summary>
    Task<DetalleTurnoValidado?> ObtenerAsync(Guid turnoId, CancellationToken ct);
}
