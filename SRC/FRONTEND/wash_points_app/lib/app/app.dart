import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/deep_link/retorno_app_controller.dart';
import 'pantalla_inicio.dart';
import 'router.dart';
import 'tema.dart';

/// Raíz de la app: tema y router, nada más.
class WashPointsApp extends ConsumerWidget {
  const WashPointsApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    // El listener de deep links vive con la app (slice-24): su mensajero
    // global permite avisar el resultado del OAuth o del checkout desde
    // cualquier pantalla.
    final mensajero = ref.watch(retornoAppControllerProvider).mensajero;

    return MaterialApp.router(
      title: 'Wash Points',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: mensajero,
      // Español en toda la app. Sin estos delegates Material cae en inglés y
      // los calendarios muestran "Select date", "Cancel" y "OK".
      locale: const Locale('es'),
      supportedLocales: const <Locale>[Locale('es'), Locale('es', 'AR')],
      localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: TemaWashPoints.claro,
      darkTheme: TemaWashPoints.oscuro,
      routerConfig: router,
      builder: (context, child) =>
          PuertaInicio(child: child ?? const SizedBox.shrink()),
    );
  }
}
