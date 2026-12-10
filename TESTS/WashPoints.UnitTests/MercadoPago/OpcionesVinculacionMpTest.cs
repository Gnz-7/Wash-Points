using WashPoints.Infrastructure.MercadoPago;

namespace WashPoints.UnitTests.MercadoPago;

/// <summary>
/// Condición del worker de reembolsos (slice-15/slice-20): el reintegro se pide
/// con el token del lavadero, así que lo que hace falta son las credenciales de
/// la app OAuth (para refrescarlo) y la clave que lo descifra — no
/// <c>Pagos:AccessToken</c>, obsoleto desde D-20.6.
/// </summary>
public sealed class OpcionesVinculacionMpTest
{
    private const string ClaveTokensValida =
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

    private static OpcionesVinculacionMp Completas() => new()
    {
        ClientId = "client-id",
        ClientSecret = "client-secret",
        RedirectUri = "http://localhost:8081/api/mercadopago/oauth/callback",
        ClaveTokens = ClaveTokensValida,
    };

    [Fact]
    public void ConLasCredencialesDeCobroNoFaltaNada()
    {
        Assert.Empty(Completas().CredencialesDeCobroFaltantes());
    }

    [Fact]
    public void SinClaveDeTokensElWorkerNoPuedeDescifrarYLaReporta()
    {
        var opciones = new OpcionesVinculacionMp
        {
            ClientId = "client-id",
            ClientSecret = "client-secret",
            RedirectUri = "http://localhost:8081/api/mercadopago/oauth/callback",
            ClaveTokens = null,
        };

        Assert.Equal<string>(
            ["MercadoPago:ClaveTokens"],
            opciones.CredencialesDeCobroFaltantes());
    }

    [Fact]
    public void SinAppOAuthNoSePuedeRefrescarElTokenDelLavadero()
    {
        var opciones = new OpcionesVinculacionMp
        {
            RedirectUri = "http://localhost:8081/api/mercadopago/oauth/callback",
            ClaveTokens = ClaveTokensValida,
        };

        Assert.Equal<string>(
            ["MercadoPago:ClientId", "MercadoPago:ClientSecret"],
            opciones.CredencialesDeCobroFaltantes());
    }

    [Fact]
    public void ElRedirectUriNoEsRequisitoDelCobro()
    {
        // Sólo interviene en el alta de la vinculación: un reintegro no lo usa.
        var opciones = new OpcionesVinculacionMp
        {
            ClientId = "client-id",
            ClientSecret = "client-secret",
            ClaveTokens = ClaveTokensValida,
        };

        Assert.Empty(opciones.CredencialesDeCobroFaltantes());
        Assert.Equal<string>(
            ["MercadoPago:RedirectUri"],
            opciones.CredencialesFaltantes());
    }

    [Fact]
    public void ElDeepLinkDeRetornoNoEsRequisito()
    {
        // slice-24: UrlRetornoApp es opcional; vacío conserva el 302 al panel.
        var opciones = new OpcionesVinculacionMp
        {
            ClientId = "client-id",
            ClientSecret = "client-secret",
            RedirectUri = "http://localhost:8081/api/mercadopago/oauth/callback",
            ClaveTokens = ClaveTokensValida,
            UrlRetornoApp = null,
        };

        Assert.Empty(opciones.CredencialesFaltantes());
        Assert.Empty(opciones.CredencialesDeCobroFaltantes());
    }
}
