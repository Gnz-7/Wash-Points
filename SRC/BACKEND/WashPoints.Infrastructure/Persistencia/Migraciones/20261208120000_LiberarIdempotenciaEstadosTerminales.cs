using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace WashPoints.Infrastructure.Persistencia.Migraciones
{
    /// <summary>
    /// Migración de datos (sin cambio de esquema): libera la clave de
    /// idempotencia de los turnos que ya están en un estado terminal.
    ///
    /// El dominio (<see cref="WashPoints.Domain.Turnos.Turno.TransicionarA"/>)
    /// empezó a limpiar la clave al cerrar el turno, pero las filas que se
    /// cerraron antes conservan el valor. Sin este backfill, el índice único
    /// parcial <c>turnos_idempotency_unicos</c> sigue bloqueando el mismo puesto
    /// y horario: el reintento de reserva choca con <c>23505</c> y el servicio
    /// devuelve el turno cancelado, que no tiene <c>initPoint</c> (SPECS/slice-01
    /// §3).
    ///
    /// Es idempotente: sólo toca filas terminales que todavía tienen clave, así
    /// que se puede aplicar sobre una base ya corregida sin efectos.
    /// </summary>
    public partial class LiberarIdempotenciaEstadosTerminales : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.Sql("""
                UPDATE turnos
                   SET idempotency_key = NULL
                 WHERE idempotency_key IS NOT NULL
                   AND estado IN ('cancelado', 'expirado', 'no_presentado', 'finalizado');
                """);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            // No se puede reconstruir la clave: es el SHA-256 del intento
            // original y el turno terminal ya no lo representa. Además, limpiarla
            // no pierde información de negocio, así que la migración es segura de
            // dejar aplicada.
        }
    }
}
