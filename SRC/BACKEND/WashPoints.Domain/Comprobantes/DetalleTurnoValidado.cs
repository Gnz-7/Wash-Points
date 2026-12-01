namespace WashPoints.Domain.Comprobantes;

/// <summary>Medio con el que se cobró la seña del turno validado (RB-1).</summary>
public enum MedioSenaValidada
{
    /// <summary>Seña cobrada en efectivo en el mostrador (demanda espontánea).</summary>
    Efectivo,

    /// <summary>Seña acreditada por Mercado Pago, desde la app o desde el mostrador.</summary>
    MercadoPago,

    /// <summary>El turno no exige seña.</summary>
    SinSena,
}

/// <summary>Canal por el que se originó el turno validado.</summary>
public enum CanalSena
{
    /// <summary>Reserva hecha por el cliente desde la app.</summary>
    Cliente,

    /// <summary>Alta manual del operador (demanda espontánea).</summary>
    Mostrador,
}

/// <summary>Cómo se cobró la seña, en términos que el operador entiende.</summary>
public sealed record SenaValidada(decimal Monto, MedioSenaValidada Medio, CanalSena Canal);

/// <summary>
/// Datos legibles del turno que se acaba de habilitar en el destino (RB-3).
///
/// El canje no devolvía más que el GUID del turno y un estado crudo, que no le
/// dicen nada al operador que está atendiendo el mostrador. Esta lectura es
/// decorativa: no participa de ninguna transición ni de la validación del
/// comprobante, y por eso sale <c>AsNoTracking</c> después del commit.
/// </summary>
public sealed record DetalleTurnoValidado(
    string Origen,
    string Cliente,
    bool EsMostrador,
    string Servicio,
    string Puesto,
    DateTime DesdeUtc,
    DateTime HastaUtc,
    SenaValidada Sena);
