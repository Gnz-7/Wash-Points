import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/app/app.dart';
import 'package:wash_points_app/app/pantalla_inicio.dart';
import 'package:wash_points_app/core/deep_link/fuente_deep_link.dart';

import '../soporte/fuente_deep_link_falsa.dart';

void main() {
  testWidgets('sin sesión la app arranca en el login', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          duracionPantallaInicioProvider.overrideWithValue(Duration.zero),
          // El deep link de slice-24 no puede tocar el plugin nativo acá.
          fuenteDeepLinkProvider.overrideWithValue(FuenteDeepLinkFalsa()),
        ],
        child: const WashPointsApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_login')), findsOneWidget);
  });
}
