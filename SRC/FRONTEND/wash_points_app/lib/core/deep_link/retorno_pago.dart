/// Resultado del checkout de la seña publicado por la página puente del
/// backend (slice-24, D-24.12).
enum ResultadoPago {
  /// Mercado Pago aprobó el pago (`estado=approved`).
  aprobado,

  /// El pago sigue en proceso (`estado=pending`).
  pendiente,

  /// El pago fue rechazado, cancelado o no se pudo determinar
  /// (`estado=failure`).
  fallido,
}

/// Retorno del checkout móvil ya validado.
class RetornoPago {
  const RetornoPago({required this.estado, this.turnoId});

  final ResultadoPago estado;

  /// Turno al que corresponde el pago, si el link lo trae y es un GUID.
  final String? turnoId;
}

/// Interpreta el deep link de retorno del checkout (slice-24, D-24.13).
///
/// Sólo acepta `washpoints://pagos/retorno?estado=approved|pending|failure`
/// con un `turnoId` opcional en formato GUID. Cualquier otro esquema, host,
/// ruta o estado devuelve `null`: la app no navega por links arbitrarios.
/// El estado es sólo una pista de navegación; el turno lo confirma el
/// servidor (RB-1).
RetornoPago? interpretarRetornoPago(Uri uri) {
  if (uri.scheme != 'washpoints' || uri.host != 'pagos') {
    return null;
  }

  final ruta = uri.path.endsWith('/')
      ? uri.path.substring(0, uri.path.length - 1)
      : uri.path;
  if (ruta != '/retorno') {
    return null;
  }

  final estado = switch (uri.queryParameters['estado']) {
    'approved' => ResultadoPago.aprobado,
    'pending' => ResultadoPago.pendiente,
    'failure' => ResultadoPago.fallido,
    _ => null,
  };

  if (estado == null) {
    return null;
  }

  final turnoId = uri.queryParameters['turnoId'];

  return RetornoPago(
    estado: estado,
    turnoId: _esGuid(turnoId) ? turnoId : null,
  );
}

/// GUID en formato `8-4-4-4-12`: el id que publica el backend. Un valor
/// malformado se descarta sin invalidar el link (el estado sigue siendo útil).
bool _esGuid(String? valor) => valor != null && _patronGuid.hasMatch(valor);

final RegExp _patronGuid = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
