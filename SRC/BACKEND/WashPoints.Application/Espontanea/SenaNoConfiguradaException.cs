namespace WashPoints.Application.Espontanea;

/// <summary>
/// Se pidió cobrar la seña por una pasarela y el tipo de lavado no tiene seña
/// configurada. La capa HTTP lo traduce a 422 <c>sena_no_configurada</c>: es un
/// dato que falta en el catálogo, no una falla del servidor (RB-1).
/// </summary>
public sealed class SenaNoConfiguradaException : Exception
{
    public SenaNoConfiguradaException(string message) : base(message)
    {
    }
}
