import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/core/deep_link/retorno_pago.dart';

/// slice-24, D-24.13: el retorno del checkout sólo se acepta con el esquema,
/// el host, la ruta y el estado esperados. El `turnoId` es opcional y debe ser
/// un GUID; cualquier otro link se descarta sin navegar.
void main() {
  const guid = '11111111-1111-1111-1111-111111111111';

  test('approved se interpreta como pago aprobado y conserva el turno', () {
    final retorno = interpretarRetornoPago(
      Uri.parse('washpoints://pagos/retorno?estado=approved&turnoId=$guid'),
    );

    expect(retorno, isNotNull);
    expect(retorno!.estado, ResultadoPago.aprobado);
    expect(retorno.turnoId, guid);
  });

  test('pending se interpreta como pago pendiente', () {
    final retorno = interpretarRetornoPago(
      Uri.parse('washpoints://pagos/retorno?estado=pending&turnoId=$guid'),
    );

    expect(retorno!.estado, ResultadoPago.pendiente);
    expect(retorno.turnoId, guid);
  });

  test('failure se interpreta como pago fallido', () {
    final retorno = interpretarRetornoPago(
      Uri.parse('washpoints://pagos/retorno?estado=failure&turnoId=$guid'),
    );

    expect(retorno!.estado, ResultadoPago.fallido);
    expect(retorno.turnoId, guid);
  });

  test('acepta la barra final que permite el pathPrefix del manifest', () {
    final retorno = interpretarRetornoPago(
      Uri.parse('washpoints://pagos/retorno/?estado=approved'),
    );

    expect(retorno!.estado, ResultadoPago.aprobado);
  });

  test('sin turnoId el estado sigue siendo válido', () {
    final retorno = interpretarRetornoPago(
      Uri.parse('washpoints://pagos/retorno?estado=approved'),
    );

    expect(retorno, isNotNull);
    expect(retorno!.turnoId, isNull);
  });

  test('un turnoId malformado se descarta sin invalidar el link', () {
    final retorno = interpretarRetornoPago(
      Uri.parse('washpoints://pagos/retorno?estado=pending&turnoId=turno-1'),
    );

    expect(retorno, isNotNull);
    expect(retorno!.estado, ResultadoPago.pendiente);
    expect(retorno.turnoId, isNull);
  });

  test('un estado desconocido se descarta', () {
    expect(
      interpretarRetornoPago(
        Uri.parse('washpoints://pagos/retorno?estado=processing'),
      ),
      isNull,
    );
  });

  test('sin estado se descarta', () {
    expect(
      interpretarRetornoPago(Uri.parse('washpoints://pagos/retorno?turnoId=$guid')),
      isNull,
    );
  });

  test('un esquema ajeno se descarta', () {
    expect(
      interpretarRetornoPago(
        Uri.parse('https://pagos/retorno?estado=approved'),
      ),
      isNull,
    );
  });

  test('un host ajeno con el mismo esquema se descarta', () {
    expect(
      interpretarRetornoPago(
        Uri.parse('washpoints://mercadopago/retorno?estado=approved'),
      ),
      isNull,
    );
  });

  test('una ruta distinta se descarta', () {
    expect(
      interpretarRetornoPago(
        Uri.parse('washpoints://pagos/callback?estado=approved'),
      ),
      isNull,
    );
  });

  test('el retorno del OAuth no se confunde con el del checkout', () {
    expect(
      interpretarRetornoPago(
        Uri.parse('washpoints://mercadopago/callback?mp=ok'),
      ),
      isNull,
    );
  });
}
