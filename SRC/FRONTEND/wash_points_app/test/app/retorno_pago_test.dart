import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:wash_points_app/app/router.dart';
import 'package:wash_points_app/core/deep_link/fuente_deep_link.dart';
import 'package:wash_points_app/core/deep_link/retorno_app_controller.dart';
import 'package:wash_points_app/core/sesion/sesion.dart';
import 'package:wash_points_app/core/sesion/sesion_provider.dart';
import 'package:wash_points_app/features/misturnos/presentation/mis_turnos_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/perfil_notifier.dart';

import '../soporte/almacen_sesion_falso.dart';
import '../soporte/fuente_deep_link_falsa.dart';
import '../soporte/repositorio_mis_turnos_falso.dart';
import '../soporte/repositorio_perfil_falso.dart';

/// slice-24, D-24.14: un único listener atiende los retornos de Mercado Pago.
/// El checkout aprobado con turno lleva al comprobante (que verifica contra el
/// backend); pendiente, fallido o sin turno llevan a «Mis turnos» con refresco.
/// Un link que no corresponde al rol se ignora.
void main() {
  const guid = '11111111-1111-1111-1111-111111111111';

  late ProviderContainer contenedor;
  late FuenteDeepLinkFalsa fuente;
  late GoRouter router;
  late RepositorioMisTurnosFalso misTurnos;

  Future<void> montar(
    WidgetTester tester, {
    bool conSesion = true,
    Rol rol = Rol.cliente,
  }) async {
    fuente = FuenteDeepLinkFalsa();
    misTurnos = RepositorioMisTurnosFalso();
    router = GoRouter(
      initialLocation: '/inicio',
      routes: <RouteBase>[
        GoRoute(
          path: '/inicio',
          builder: (_, __) => const Scaffold(body: Text('inicio')),
        ),
        GoRoute(
          path: '/mis-turnos',
          builder: (_, __) => const Scaffold(body: Text('mis turnos')),
        ),
        GoRoute(
          path: '/turnos/:id/comprobante',
          builder: (_, __) => const Scaffold(body: Text('comprobante')),
        ),
        GoRoute(
          path: '/admin/agenda',
          builder: (_, __) => const Scaffold(body: Text('agenda')),
        ),
      ],
    );
    addTearDown(router.dispose);

    contenedor = ProviderContainer(
      overrides: <Override>[
        // La sesión no puede tocar `flutter_secure_storage` en el host de test.
        almacenSesionProvider.overrideWithValue(AlmacenSesionFalso()),
        routerProvider.overrideWithValue(router),
        fuenteDeepLinkProvider.overrideWithValue(fuente),
        repositorioMisTurnosProvider.overrideWithValue(misTurnos),
        // El retorno del OAuth refresca el perfil: sin el doble el test
        // saldría a la red al emitir el link de vinculación.
        repositorioPerfilProvider.overrideWithValue(RepositorioPerfilFalso()),
      ],
    );
    addTearDown(contenedor.dispose);

    if (conSesion) {
      await contenedor.read(sesionProvider.notifier).iniciar(
        Sesion(
          usuarioId: 'usuario-1',
          token: 'token',
          expiraEn: DateTime.utc(2030),
          rol: rol,
          clienteId: rol == Rol.cliente ? 'cliente-1' : null,
          lavaderoId: rol == Rol.administrador ? 'lavadero-1' : null,
        ),
      );
    }

    final mensajero = contenedor.read(retornoAppControllerProvider).mensajero;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: contenedor,
        child: MaterialApp.router(
          scaffoldMessengerKey: mensajero,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('un pago aprobado con turno abre el comprobante', (
    tester,
  ) async {
    await montar(tester);

    fuente.emitir('washpoints://pagos/retorno?estado=approved&turnoId=$guid');
    await tester.pumpAndSettle();

    expect(find.text('comprobante'), findsOneWidget);
    final uri = router.routeInformationProvider.value.uri;
    expect(uri.path, '/turnos/$guid/comprobante');
    expect(uri.queryParameters['origen'], 'mp');
    expect(
      find.text('Pago aprobado. Estamos confirmando tu turno.'),
      findsOneWidget,
    );
  });

  testWidgets('un pago pendiente vuelve a Mis turnos y refresca', (
    tester,
  ) async {
    await montar(tester);
    // La pantalla de Mis turnos escucha el provider: el refresco la reconstruye.
    contenedor.listen(misTurnosProvider, (_, __) {}, fireImmediately: true);
    await tester.pumpAndSettle();
    final listadosIniciales = misTurnos.listados;

    fuente.emitir('washpoints://pagos/retorno?estado=pending&turnoId=$guid');
    await tester.pumpAndSettle();

    expect(find.text('mis turnos'), findsOneWidget);
    expect(misTurnos.listados, greaterThan(listadosIniciales));
    expect(
      find.text('El pago quedó pendiente. Revisá Mis turnos en unos segundos.'),
      findsOneWidget,
    );
  });

  testWidgets('un pago fallido vuelve a Mis turnos con el aviso', (
    tester,
  ) async {
    await montar(tester);

    fuente.emitir('washpoints://pagos/retorno?estado=failure&turnoId=$guid');
    await tester.pumpAndSettle();

    expect(find.text('mis turnos'), findsOneWidget);
    expect(
      find.text('El pago no se completó. Podés reintentar desde Mis turnos.'),
      findsOneWidget,
    );
  });

  testWidgets('aprobado sin turno válido vuelve a Mis turnos', (tester) async {
    await montar(tester);

    fuente.emitir('washpoints://pagos/retorno?estado=approved&turnoId=turno-1');
    await tester.pumpAndSettle();

    expect(find.text('mis turnos'), findsOneWidget);
    expect(find.text('comprobante'), findsNothing);
  });

  testWidgets('un administrador ignora el retorno del checkout', (
    tester,
  ) async {
    await montar(tester, rol: Rol.administrador);

    fuente.emitir('washpoints://pagos/retorno?estado=approved&turnoId=$guid');
    await tester.pumpAndSettle();

    expect(find.text('inicio'), findsOneWidget);
    expect(find.text('comprobante'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('sin sesión el retorno del checkout se ignora', (tester) async {
    await montar(tester, conSesion: false);

    fuente.emitir('washpoints://pagos/retorno?estado=pending&turnoId=$guid');
    await tester.pumpAndSettle();

    expect(find.text('inicio'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('un link de otro host no navega', (tester) async {
    await montar(tester);

    fuente.emitir('washpoints://otro/retorno?estado=approved');
    await tester.pumpAndSettle();

    expect(find.text('inicio'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('el retorno del OAuth sigue funcionando con la sesión de admin', (
    tester,
  ) async {
    await montar(tester, rol: Rol.administrador);

    fuente.emitir('washpoints://mercadopago/callback?mp=ok');
    await tester.pumpAndSettle();

    // El mismo listener atiende los dos flujos: el OAuth sigue navegando al
    // panel y avisando el resultado (regresión de slice-24).
    expect(find.text('agenda'), findsOneWidget);
    expect(find.text('Cuenta de Mercado Pago vinculada.'), findsOneWidget);
  });
}
