namespace WashPoints.Application.Espontanea;

/// <summary>
/// Medio de cobro de la seña de una demanda espontánea (CU-07).
///
/// El panel elige uno al registrar al cliente que llegó sin turno. En ambos
/// casos el turno queda con comprobante: el efectivo lo emite en el alta y
/// Mercado Pago lo emite el webhook al acreditarse el pago (RB-1, RB-3).
/// </summary>
public enum MedioSena
{
    /// <summary>La seña se cobró en el local; el turno nace confirmado.</summary>
    Efectivo,

    /// <summary>La seña se cobra con una preferencia de Mercado Pago.</summary>
    MercadoPago,
}
