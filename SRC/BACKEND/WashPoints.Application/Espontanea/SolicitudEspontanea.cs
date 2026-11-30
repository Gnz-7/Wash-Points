namespace WashPoints.Application.Espontanea;

/// <summary>
/// Alta de un turno por demanda espontánea (CU-07).
/// </summary>
/// <param name="LavaderoId">Lavadero que registra al cliente.</param>
/// <param name="PuestoId">Puesto que va a atenderlo.</param>
/// <param name="TipoLavadoId">Servicio pedido: define duración, precio y seña.</param>
/// <param name="InicioUtc">Inicio en UTC (el endpoint lo traduce desde hora local).</param>
/// <param name="MedioSena">
/// Cómo se cobra la seña. Por defecto efectivo, que es el comportamiento
/// histórico del endpoint; Mercado Pago exige seña configurada y cuenta
/// vinculada.
/// </param>
public sealed record SolicitudEspontanea(
    Guid LavaderoId,
    Guid PuestoId,
    Guid TipoLavadoId,
    DateTime InicioUtc,
    MedioSena MedioSena = MedioSena.Efectivo);
