namespace WashPoints.Application.Pagos;

/// <summary>
/// Configuración del ciclo de vida de la seña (sección <c>Pagos</c> de la
/// configuración). Valores por defecto aprobados en SPECS/slice-01 §3.
/// </summary>
public sealed class OpcionesPago
{
    /// <summary>Minutos que un <c>pendiente_pago</c> bloquea el intervalo antes de expirar (TTL).</summary>
    public int TtlReservaMinutos { get; set; } = 5;

    /// <summary>
    /// Minutos tras la creación tras los que el worker consulta a la pasarela
    /// si el webhook no llegó. Debe ser menor que <see cref="TtlReservaMinutos"/>.
    /// </summary>
    public int VentanaRespaldoMinutos { get; set; } = 3;

    /// <summary>Segundos entre ticks del worker de respaldo y expiración.</summary>
    public int IntervaloWorkerSegundos { get; set; } = 30;

    /// <summary>
    /// Origen público de la web (p. ej. <c>https://mate.trycloudflare.com</c>)
    /// al que Mercado Pago devuelve al cliente después de pagar. Sin este valor
    /// la preferencia usa la URL de retorno por defecto.
    /// </summary>
    public string? UrlWeb { get; set; }

    /// <summary>
    /// URL HTTPS pública del endpoint puente que Mercado Pago usa como
    /// <c>back_urls</c> cuando el cliente paga desde la app Android
    /// (slice-24, D-24.9), p. ej.
    /// <c>https://wash-points.onrender.com/api/pagos/retorno</c>.
    ///
    /// Mercado Pago exige una URL pública para <c>back_urls</c>: no acepta el
    /// esquema propio <c>washpoints://</c>. El puente devuelve una página que
    /// abre <see cref="UrlRetornoApp"/>. Ambos valores deben estar presentes y
    /// ser válidos para activar el flujo; si falta uno, la reserva conserva el
    /// retorno web de <see cref="UrlWeb"/> (retrocompatible).
    /// </summary>
    public string? UrlRetornoPuente { get; set; }

    /// <summary>
    /// Deep link al que vuelve la app al terminar de pagar una reserva, p. ej.
    /// <c>washpoints://pagos/retorno</c> (slice-24, D-24.9). Se usa únicamente
    /// detrás de <see cref="UrlRetornoPuente"/>; nunca viaja a Mercado Pago.
    /// Sólo transporta el estado del pago y el id del turno: la confirmación
    /// sigue dependiendo del webhook y de <c>verificar-pago</c> (RB-1).
    /// </summary>
    public string? UrlRetornoApp { get; set; }

    /// <summary>
    /// Segundos máximos que el worker espera una respuesta de la pasarela
    /// durante el respaldo. Acota la llamada de red para que un proveedor lento
    /// no retrase el ciclo de expiración local (T-21).
    /// </summary>
    public int TimeoutRespaldoSegundos { get; set; } = 10;
}
