/// Resultado que publica el callback OAuth de Mercado Pago (slice-24).
enum ResultadoVinculacionMp {
  /// El servidor vinculó la cuenta del lavadero.
  vinculado,

  /// El servidor no pudo completar la vinculación.
  fallido,
}

/// Interpreta el deep link de retorno del OAuth (slice-24, D-24.4).
///
/// Sólo acepta `washpoints://mercadopago/callback?mp=ok|error`. Cualquier otro
/// esquema, host, ruta o valor de `mp` devuelve `null`: la app no navega por
/// links arbitrarios y el servidor nunca pone tokens en la URL (CA-S24.5).
ResultadoVinculacionMp? interpretarRetornoMp(Uri uri) {
  if (uri.scheme != 'washpoints' || uri.host != 'mercadopago') {
    return null;
  }

  final ruta = uri.path.endsWith('/')
      ? uri.path.substring(0, uri.path.length - 1)
      : uri.path;
  if (ruta != '/callback') {
    return null;
  }

  return switch (uri.queryParameters['mp']) {
    'ok' => ResultadoVinculacionMp.vinculado,
    'error' => ResultadoVinculacionMp.fallido,
    _ => null,
  };
}
