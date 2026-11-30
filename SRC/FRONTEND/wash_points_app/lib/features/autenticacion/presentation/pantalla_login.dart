import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/errores/api_exception.dart';
import '../../../core/sesion/aviso_sesion.dart';
import '../../panel/presentation/estilo_panel.dart';
import 'autenticacion_notifier.dart';

/// Login del cliente y del administrador (T-92, CA-S9.2/CA-S9.7).
///
/// No navega a mano: al publicarse la sesión, el router redirige al inicio del
/// rol (D-09.8). Los identificadores son estables para Maestro (D-09.13).
class PantallaLogin extends ConsumerStatefulWidget {
  const PantallaLogin({super.key});

  @override
  ConsumerState<PantallaLogin> createState() => _PantallaLoginState();
}

class _PantallaLoginState extends ConsumerState<PantallaLogin> {
  final _usuario = TextEditingController();
  final _contrasena = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _usuario.dispose();
    _contrasena.dispose();
    super.dispose();
  }

  Future<void> _ingresar() async {
    final usuario = _usuario.text.trim();
    final contrasena = _contrasena.text;

    if (usuario.isEmpty || contrasena.isEmpty) {
      setState(() => _error = 'Ingresá tu usuario y contraseña.');
      return;
    }

    setState(() => _error = null);

    final ingreso = await ref
        .read(autenticacionProvider.notifier)
        .iniciarSesion(usuario: usuario, contrasena: contrasena);

    if (ingreso || !mounted) {
      return;
    }

    final error = ref.read(autenticacionProvider).error;
    setState(() {
      _error = error is ApiException
          ? error.mensaje
          : 'No pudimos ingresar. Intentá de nuevo.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final cargando = ref.watch(autenticacionProvider).isLoading;
    final motivo = ref.watch(avisoSesionProvider);
    // El `Theme` se crea abajo: este `context` es el ancestro, así que el tema
    // oscuro se lee de la única fuente de la paleta (EstiloPanel) y no con
    // Theme.of(context), que devolvería el tema claro global.
    final tema = EstiloPanel.tema;

    return Theme(
      data: tema,
      child: Semantics(
        identifier: 'pantalla_login',
        child: FondoPanel(
          child: Scaffold(
            key: const ValueKey('pantalla_login'),
            backgroundColor: Colors.transparent,
            appBar: AppBar(title: const Text('Ingresar')),
            body: SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const SizedBox(height: 12),
                    Image.asset(
                      'assets/images/logo.png',
                      key: const ValueKey('logo_login'),
                      width: 144,
                      height: 144,
                      fit: BoxFit.contain,
                      semanticLabel: 'Wash Points',
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Reservá tu turno sin esperas.',
                      style: tema.textTheme.bodyMedium?.copyWith(
                        color: EstiloPanel.textoSuave,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 32),
                    TarjetaPanel(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Semantics(
                            identifier: 'campo_usuario',
                            child: TextField(
                              key: const ValueKey('campo_usuario'),
                              controller: _usuario,
                              autocorrect: false,
                              textInputAction: TextInputAction.next,
                              decoration: const InputDecoration(
                                labelText: 'Usuario',
                                prefixIcon: Icon(Icons.person_outline),
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          Semantics(
                            identifier: 'campo_contrasena',
                            child: TextField(
                              key: const ValueKey('campo_contrasena'),
                              controller: _contrasena,
                              obscureText: true,
                              decoration: const InputDecoration(
                                labelText: 'Contraseña',
                                prefixIcon: Icon(Icons.lock_outline),
                              ),
                              onSubmitted: (_) => _ingresar(),
                            ),
                          ),
                          // CA-S10.2: la sesión se cerró porque el token no
                          // traía lavadero; el motivo viaja en la URL para no
                          // inventar un proveedor de avisos globales.
                          if (motivo == avisoSinLavadero) ...[
                            const SizedBox(height: 16),
                            Text(
                              'Tu cuenta no tiene un lavadero asociado. '
                              'Volvé a iniciar sesión o contactá al soporte.',
                              key: const ValueKey('mensaje_sin_lavadero'),
                              style: TextStyle(
                                color: tema.colorScheme.error,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                          if (_error != null) ...[
                            const SizedBox(height: 16),
                            Text(
                              _error!,
                              key: const ValueKey('mensaje_error'),
                              style: TextStyle(
                                color: tema.colorScheme.error,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                          const SizedBox(height: 24),
                          Semantics(
                            identifier: 'boton_ingresar',
                            child: FilledButton(
                              key: const ValueKey('boton_ingresar'),
                              onPressed: cargando ? null : _ingresar,
                              child: cargando
                                  ? const SizedBox(
                                      height: 20,
                                      width: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Text('Ingresar'),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Semantics(
                      identifier: 'boton_registrarme',
                      child: TextButton(
                        key: const ValueKey('boton_registrarme'),
                        onPressed: cargando
                            ? null
                            : () => context.go('/registro'),
                        child: const Text('Crear una cuenta'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
