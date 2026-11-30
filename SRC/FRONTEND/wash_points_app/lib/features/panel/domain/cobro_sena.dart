/// Medio de cobro de la seña de una demanda espontánea (RB-1).
///
/// El cliente nunca decide si la seña se cobró: el servidor crea el turno
/// `confirmado` (efectivo) o `pendiente_pago` (Mercado Pago) y el webhook lo
/// confirma. Acá solo se elige **cómo** se le cobra al cliente que está en el
/// local.
enum CobroSena {
  efectivo('efectivo', 'Efectivo'),
  mercadopago('mercadopago', 'Mercado Pago (QR)');

  const CobroSena(this.codigo, this.etiqueta);

  /// Valor que viaja en el cuerpo del `POST /turnos-espontaneos`.
  final String codigo;

  /// Texto para el panel.
  final String etiqueta;
}
