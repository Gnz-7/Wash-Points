using WashPoints.Domain.Turnos;
using Xunit;

namespace WashPoints.UnitTests.Turnos;

/// <summary>
/// La clave de idempotencia sólo representa un intento **vivo**
/// (SPECS/slice-01 §3).
///
/// Al pasar a un estado terminal, la máquina de estados la libera para que el
/// mismo puesto y horario se puedan volver a reservar. Si se conservara, el
/// índice único parcial tomaría la nueva reserva por un reintento del turno
/// cerrado y devolvería ese turno, que no tiene <c>initPoint</c>.
/// </summary>
public sealed class TurnoIdempotenciaTest
{
    private const string Clave = "clave-del-intento";

    /// <summary>Estados que cierran el turno y liberan la clave.</summary>
    public static TheoryData<EstadoTurno> EstadosTerminales =>
        new()
        {
            EstadoTurno.Cancelado,
            EstadoTurno.Expirado,
            EstadoTurno.NoPresentado,
            EstadoTurno.Finalizado,
        };

    [Fact]
    public void ElIntentoVivoConservaLaClave()
    {
        var turno = ConClave();

        Assert.Equal(Clave, turno.IdempotencyKey);
    }

    [Fact]
    public void ConfirmarNoLiberaLaClave()
    {
        var turno = ConClave();

        turno.TransicionarA(EstadoTurno.Confirmado);

        Assert.Equal(Clave, turno.IdempotencyKey);
    }

    [Fact]
    public void PasarAEnCursoNoLiberaLaClave()
    {
        var turno = LlevarA(EstadoTurno.Confirmado);

        turno.TransicionarA(EstadoTurno.EnCurso);

        Assert.Equal(Clave, turno.IdempotencyKey);
    }

    [Theory]
    [MemberData(nameof(EstadosTerminales))]
    public void PasarAUnEstadoTerminalLiberaLaClave(EstadoTurno destino)
    {
        var turno = LlevarA(destino);

        Assert.Equal(destino, turno.Estado);
        Assert.Null(turno.IdempotencyKey);
    }

    [Fact]
    public void CancelarPorClienteLiberaLaClave()
    {
        var turno = ConClave();

        turno.CancelarPorCliente();

        Assert.Equal(EstadoTurno.Cancelado, turno.Estado);
        Assert.Null(turno.IdempotencyKey);
    }

    [Fact]
    public void CancelarPorAdministradorLiberaLaClave()
    {
        var turno = ConClave();

        turno.CancelarPorAdministrador();

        Assert.Equal(EstadoTurno.Cancelado, turno.Estado);
        Assert.Null(turno.IdempotencyKey);
    }

    private static Turno ConClave() => Turno.CrearParaReserva(
        Guid.NewGuid(),
        Guid.NewGuid(),
        Guid.NewGuid(),
        Guid.NewGuid(),
        new DateTime(2026, 12, 9, 13, 0, 0, DateTimeKind.Utc),
        new DateTime(2026, 12, 9, 13, 30, 0, DateTimeKind.Utc),
        precioSena: 3000m,
        precioTotal: 15000m,
        expiraEnUtc: new DateTime(2026, 12, 9, 12, 5, 0, DateTimeKind.Utc),
        idempotencyKey: Clave);

    private static Turno LlevarA(EstadoTurno destino)
    {
        var turno = ConClave();

        foreach (var paso in CaminoHasta(destino))
        {
            turno.TransicionarA(paso);
        }

        return turno;
    }

    private static IEnumerable<EstadoTurno> CaminoHasta(EstadoTurno destino) => destino switch
    {
        EstadoTurno.Confirmado => [EstadoTurno.Confirmado],
        EstadoTurno.Cancelado => [EstadoTurno.Cancelado],
        EstadoTurno.Expirado => [EstadoTurno.Expirado],
        EstadoTurno.NoPresentado => [EstadoTurno.Confirmado, EstadoTurno.NoPresentado],
        EstadoTurno.Finalizado =>
            [EstadoTurno.Confirmado, EstadoTurno.EnCurso, EstadoTurno.Finalizado],
        _ => throw new ArgumentOutOfRangeException(
            nameof(destino), destino, "Estado sin camino definido."),
    };
}
