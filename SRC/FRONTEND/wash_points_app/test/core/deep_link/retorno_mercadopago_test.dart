import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/deep_link/retorno_mercadopago.dart';

/// slice-24, D-24.4: sólo el retorno del OAuth abre el panel, y sólo con un
/// estado conocido. Cualquier otro link se descarta sin navegar.
void main() {
  test('un mp=ok se interpreta como vinculación exitosa', () {
    expect(
      interpretarRetornoMp(
        Uri.parse('washpoints://mercadopago/callback?mp=ok'),
      ),
      ResultadoVinculacionMp.vinculado,
    );
  });

  test('un mp=error se interpreta como vinculación fallida', () {
    expect(
      interpretarRetornoMp(
        Uri.parse('washpoints://mercadopago/callback?mp=error'),
      ),
      ResultadoVinculacionMp.fallido,
    );
  });

  test('acepta la barra final que permite el pathPrefix del manifest', () {
    expect(
      interpretarRetornoMp(
        Uri.parse('washpoints://mercadopago/callback/?mp=ok'),
      ),
      ResultadoVinculacionMp.vinculado,
    );
  });

  test('un esquema ajeno se descarta', () {
    expect(
      interpretarRetornoMp(Uri.parse('https://mercadopago/callback?mp=ok')),
      isNull,
    );
  });

  test('un host ajeno con el mismo esquema se descarta', () {
    expect(
      interpretarRetornoMp(Uri.parse('washpoints://otro/callback?mp=ok')),
      isNull,
    );
  });

  test('una ruta distinta se descarta', () {
    expect(
      interpretarRetornoMp(Uri.parse('washpoints://mercadopago/otra?mp=ok')),
      isNull,
    );
  });

  test('sin el parámetro mp se descarta', () {
    expect(
      interpretarRetornoMp(Uri.parse('washpoints://mercadopago/callback')),
      isNull,
    );
  });

  test('un mp desconocido se descarta', () {
    expect(
      interpretarRetornoMp(
        Uri.parse('washpoints://mercadopago/callback?mp=pendiente'),
      ),
      isNull,
    );
  });
}
