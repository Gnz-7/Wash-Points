import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wash_points_app/app/app.dart';
import 'package:wash_points_app/app/pantalla_inicio.dart';
import 'package:wash_points_app/app/router.dart';
import 'package:wash_points_app/core/deep_link/fuente_deep_link.dart';
import 'package:wash_points_app/core/sesion/sesion.dart';
import 'package:wash_points_app/core/sesion/sesion_provider.dart';
import 'package:wash_points_app/features/panel/presentation/agenda/agenda_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/catalogo/catalogo_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/metricas/metricas_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/horarios/horarios_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/perfil_notifier.dart';
import 'package:wash_points_app/features/panel/presentation/puestos/puestos_notifier.dart';

import '../../soporte/almacen_sesion_falso.dart';
import '../../soporte/fuente_deep_link_falsa.dart';
import '../../soporte/repositorio_agenda_falso.dart';
import 'package:wash_points_app/features/panel/presentation/validar/validar_notifier.dart';
import '../../soporte/almacen_offline_memoria.dart';
import '../../soporte/repositorio_catalogo_falso.dart';
import '../../soporte/repositorio_metricas_falso.dart';
import '../../soporte/repositorio_perfil_falso.dart';
import '../../soporte/repositorio_validacion_falso.dart';
import '../../soporte/repositorio_horarios_falso.dart';
import '../../soporte/repositorio_puestos_falso.dart';
import 'package:wash_points_app/core/tiempo_real/tiempo_real_notifier.dart';
import '../../soporte/canal_tiempo_real_falso.dart';

/// T-98 (slice-10, CA-S10.2/CA-S10.3): el panel de administración es un shell
/// con cuatro ramas y el rol decide quién entra.
///
/// Estos tests fijan el contrato antes de que exista la pantalla: el destino
/// del administrador, las cuatro pestañas, la preservación de estado del
/// `StatefulShellRoute.indexedStack`, la expulsión del cliente y el rechazo de
/// una sesión de administrador sin lavadero.
void main() {
  Sesion sesionAdministrador({String? lavaderoId = 'lavadero-5'}) => Sesion(
    usuarioId: 'usuario-2',
    token: 'token',
    expiraEn: DateTime.utc(2030),
    rol: Rol.administrador,
    lavaderoId: lavaderoId,
  );

  Sesion sesionCliente() => Sesion(
    usuarioId: 'usuario-1',
    token: 'token',
    expiraEn: DateTime.utc(2030),
    rol: Rol.cliente,
    clienteId: 'cliente-1',
  );

  Future<(ProviderContainer, AlmacenSesionFalso)> arrancar(
    WidgetTester tester,
    Sesion? sesion, {
    FuenteDeepLinkFalsa? fuente,
    RepositorioPerfilFalso? perfil,
  }) async {
    final almacen = AlmacenSesionFalso();
    final contenedor = ProviderContainer(
      overrides: [
        duracionPantallaInicioProvider.overrideWithValue(Duration.zero),
        almacenSesionProvider.overrideWithValue(almacen),
        // El listener de deep links (slice-24) no puede depender del plugin
        // nativo en tests: el doble permite emitir los enlaces a mano.
        fuenteDeepLinkProvider.overrideWithValue(
          fuente ?? FuenteDeepLinkFalsa(),
        ),
        repositorioPerfilProvider.overrideWithValue(
          perfil ?? RepositorioPerfilFalso(),
        ),
        // El panel construye los notifiers al abrir cada pestaña: sin estos
        // reemplazos el test saldría a la red.
        repositorioAgendaProvider.overrideWithValue(RepositorioAgendaFalso()),
        repositorioMetricasProvider.overrideWithValue(
          RepositorioMetricasFalso(),
        ),
        repositorioValidacionProvider.overrideWithValue(
          RepositorioValidacionFalso(),
        ),
        almacenOfflineProvider.overrideWith(
          (ref) async => AlmacenOfflineMemoria(),
        ),
        repositorioPuestosProvider.overrideWithValue(RepositorioPuestosFalso()),
        repositorioHorariosProvider.overrideWithValue(
          RepositorioHorariosFalso(),
        ),
        repositorioCatalogoProvider.overrideWithValue(
          RepositorioCatalogoFalso(),
        ),
        // El canal de tiempo real también sale a la red: sin este doble el
        // notifier reintenta con timers reales y el test queda con un Timer
        // pendiente (T-122).
        canalTiempoRealProvider.overrideWithValue(CanalTiempoRealFalso.new),
        esperaReconexionProvider.overrideWithValue((_) => Duration.zero),
      ],
    );
    addTearDown(contenedor.dispose);

    if (sesion != null) {
      await contenedor.read(sesionProvider.notifier).iniciar(sesion);
    }

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: contenedor,
        child: const WashPointsApp(),
      ),
    );
    await tester.pumpAndSettle();

    return (contenedor, almacen);
  }

  testWidgets('el administrador aterriza en la agenda', (tester) async {
    await arrancar(tester, sesionAdministrador());

    expect(find.byKey(const ValueKey('pantalla_agenda')), findsOneWidget);
  });

  testWidgets('el panel muestra las cinco pestañas', (tester) async {
    await arrancar(tester, sesionAdministrador());

    expect(find.byKey(const ValueKey('boton_refrescar_panel')), findsOneWidget);
    expect(find.byKey(const ValueKey('pestana_agenda')), findsOneWidget);
    expect(find.byKey(const ValueKey('pestana_puestos')), findsOneWidget);
    expect(find.byKey(const ValueKey('pestana_catalogo')), findsOneWidget);
    expect(find.byKey(const ValueKey('pestana_validar')), findsOneWidget);
    expect(find.byKey(const ValueKey('pestana_metricas')), findsOneWidget);
  });

  testWidgets('el botón del AppBar refresca cada sección activa', (
    tester,
  ) async {
    await arrancar(tester, sesionAdministrador());

    for (final pestana in <ValueKey<String>>[
      const ValueKey<String>('pestana_agenda'),
      const ValueKey<String>('pestana_puestos'),
      const ValueKey<String>('pestana_catalogo'),
      const ValueKey<String>('pestana_validar'),
      const ValueKey<String>('pestana_metricas'),
    ]) {
      await tester.tap(find.byKey(pestana));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('boton_refrescar_panel')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('boton_refrescar_panel')),
        findsOneWidget,
      );
    }
  });

  testWidgets('las pestañas navegan entre sí', (tester) async {
    await arrancar(tester, sesionAdministrador());

    await tester.tap(find.byKey(const ValueKey('pestana_puestos')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pantalla_puestos')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('pestana_catalogo')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pantalla_catalogo')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('pestana_validar')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pantalla_validar')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('pestana_metricas')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pantalla_metricas')), findsOneWidget);
  });

  testWidgets('las pestañas conservan su estado al alternar', (tester) async {
    await arrancar(tester, sesionAdministrador());

    await tester.tap(find.byKey(const ValueKey('pestana_puestos')));
    await tester.pumpAndSettle();

    // La rama de agenda sigue montada aunque no esté a la vista: el
    // indexedStack conserva su estado en lugar de reconstruirla.
    expect(
      find.byKey(const ValueKey('pantalla_agenda'), skipOffstage: false),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('pestana_agenda')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pantalla_agenda')), findsOneWidget);
  });

  testWidgets('el cliente no entra al panel: vuelve a la búsqueda', (
    tester,
  ) async {
    final (contenedor, _) = await arrancar(tester, sesionCliente());

    contenedor.read(routerProvider).go('/admin/agenda');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_busqueda')), findsOneWidget);
    expect(find.byKey(const ValueKey('pantalla_agenda')), findsNothing);
  });

  testWidgets(
    'el administrador sin lavaderoId cierra sesión y vuelve al login',
    (tester) async {
      final (contenedor, almacen) = await arrancar(
        tester,
        sesionAdministrador(lavaderoId: null),
      );

      expect(find.byKey(const ValueKey('pantalla_login')), findsOneWidget);
      expect(find.byKey(const ValueKey('pantalla_agenda')), findsNothing);
      expect(contenedor.read(sesionProvider), isNull);
      expect(almacen.guardada, isNull);
      expect(
        find.textContaining('no tiene un lavadero asociado'),
        findsOneWidget,
      );
    },
  );

  testWidgets('horarios de atención abre la pantalla semanal', (tester) async {
    await arrancar(tester, sesionAdministrador());

    await tester.tap(find.byKey(const ValueKey('boton_horarios')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_horarios')), findsOneWidget);
    expect(find.byKey(const ValueKey('dia_1')), findsOneWidget);
  });

  testWidgets('cerrar sesión desde el panel vuelve al login', (tester) async {
    final (contenedor, almacen) = await arrancar(tester, sesionAdministrador());

    await tester.tap(find.byKey(const ValueKey('boton_cerrar_sesion')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_login')), findsOneWidget);
    expect(contenedor.read(sesionProvider), isNull);
    expect(almacen.guardada, isNull);
  });

  testWidgets(
    'el deep link de Mercado Pago vuelve a la agenda y refresca el perfil',
    (tester) async {
      final fuente = FuenteDeepLinkFalsa();
      addTearDown(fuente.cerrar);
      final perfil = RepositorioPerfilFalso();
      await arrancar(
        tester,
        sesionAdministrador(),
        fuente: fuente,
        perfil: perfil,
      );

      await tester.tap(find.byKey(const ValueKey('pestana_puestos')));
      await tester.pumpAndSettle();
      final obtenidosAntes = perfil.obtenidos;

      fuente.emitir('washpoints://mercadopago/callback?mp=ok');
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('pantalla_agenda')), findsOneWidget);
      expect(perfil.obtenidos, greaterThan(obtenidosAntes));
      expect(find.text('Cuenta de Mercado Pago vinculada.'), findsOneWidget);
    },
  );

  testWidgets('el deep link con mp=error avisa sin perder la agenda', (
    tester,
  ) async {
    final fuente = FuenteDeepLinkFalsa();
    addTearDown(fuente.cerrar);
    final perfil = RepositorioPerfilFalso();
    await arrancar(
      tester,
      sesionAdministrador(),
      fuente: fuente,
      perfil: perfil,
    );

    final obtenidosAntes = perfil.obtenidos;
    fuente.emitir('washpoints://mercadopago/callback?mp=error');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_agenda')), findsOneWidget);
    expect(perfil.obtenidos, greaterThan(obtenidosAntes));
    expect(
      find.text('No se pudo vincular Mercado Pago. Intentá de nuevo.'),
      findsOneWidget,
    );
  });

  testWidgets('un deep link ajeno no navega ni refresca el perfil', (
    tester,
  ) async {
    final fuente = FuenteDeepLinkFalsa();
    addTearDown(fuente.cerrar);
    final perfil = RepositorioPerfilFalso();
    await arrancar(
      tester,
      sesionAdministrador(),
      fuente: fuente,
      perfil: perfil,
    );

    await tester.tap(find.byKey(const ValueKey('pestana_puestos')));
    await tester.pumpAndSettle();
    final obtenidosAntes = perfil.obtenidos;

    fuente.emitir('washpoints://mercadopago/otra?mp=ok');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_puestos')), findsOneWidget);
    expect(perfil.obtenidos, obtenidosAntes);
  });

  testWidgets('un cliente ignora el deep link de Mercado Pago', (tester) async {
    final fuente = FuenteDeepLinkFalsa();
    addTearDown(fuente.cerrar);
    final perfil = RepositorioPerfilFalso();
    await arrancar(tester, sesionCliente(), fuente: fuente, perfil: perfil);

    final obtenidosAntes = perfil.obtenidos;
    fuente.emitir('washpoints://mercadopago/callback?mp=ok');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('pantalla_busqueda')), findsOneWidget);
    expect(perfil.obtenidos, obtenidosAntes);
    expect(find.text('Cuenta de Mercado Pago vinculada.'), findsNothing);
  });
}
