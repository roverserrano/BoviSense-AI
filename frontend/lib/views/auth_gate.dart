import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/repositories/ganadero_repository.dart';
import '../data/services/esp32_ble_bridge_service.dart';
import '../viewmodels/auth_view_model.dart';
import '../viewmodels/ganadero_view_model.dart';
import 'admin/admin_dashboard_page.dart';
import 'auth/login_page.dart';
import 'common/exit_confirm.dart';
import 'ganadero/ganadero_nav.dart';
import 'ganadero/finca_workspace_page.dart';
import 'common/app_splash_screen.dart';

class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  AuthViewModel? _auth;
  String? _uid;
  bool _openingPredio = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final auth = context.read<AuthViewModel>();
    if (identical(auth, _auth)) return;
    _auth?.removeListener(_onAuthChanged);
    _auth = auth;
    _uid = auth.currentUser?.uid;
    auth.addListener(_onAuthChanged);
  }

  void _onAuthChanged() {
    final nextUid = _auth?.currentUser?.uid;
    if (nextUid == _uid) return;
    _uid = nextUid;
    final navigator = Navigator.of(context);
    // The session subtree can be disposed before this callback runs. Keep the
    // navigator so routes carrying providers from the previous user are removed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (navigator.mounted) navigator.popUntil((route) => route.isFirst);
    });
  }

  Future<void> _openPredio(Map<String, dynamic> predio) async {
    if (_openingPredio || !mounted || !_auth!.isAuthenticated) return;
    final repository = context.read<GanaderoRepository>();
    final bridge = context.read<Esp32BleBridgeService>();
    if (isPredioCountLocked(bridge)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Termina y guarda el conteo antes de cambiar de predio.',
          ),
        ),
      );
      return;
    }

    _openingPredio = true;
    final uid = _auth!.currentUser!.uid;
    try {
      final active = await repository.sesionActiva();
      final activePredio = active?['predio_id']?.toString();
      final requested = predio['id']?.toString();
      if (activePredio != null && activePredio != requested) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Hay un conteo activo en ${active?['nombre_predio'] ?? 'otro predio'}. '
                'Termínalo o recupera su estado antes de cambiar de predio.',
              ),
            ),
          );
        }
        return;
      }
      if (!mounted) return;
      repository.selectPredio(predio);
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => MultiProvider(
            providers: [
              Provider<GanaderoRepository>.value(value: repository),
              ChangeNotifierProvider<Esp32BleBridgeService>.value(
                value: bridge,
              ),
              ChangeNotifierProvider<GanaderoViewModel>(
                create: (_) => GanaderoViewModel(repository),
              ),
            ],
            child: Consumer<AuthViewModel>(
              builder: (_, auth, child) => auth.currentUser?.uid == uid
                  ? child!
                  : const SizedBox.shrink(),
              child: const GanaderoShellPage(),
            ),
          ),
        ),
      );
    } finally {
      try {
        if (bridge.isConnected || bridge.isBusy) await bridge.disconnect();
      } finally {
        repository.clearPredio();
        _openingPredio = false;
      }
    }
  }

  @override
  void dispose() {
    _auth?.removeListener(_onAuthChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AuthViewModel>(
      builder: (_, authViewModel, __) {
        if (authViewModel.isInitializing) {
          return const AppSplashView();
        }

        if (!authViewModel.isAuthenticated) {
          return const LoginPage();
        }

        final rol = authViewModel.currentUser?.rol.toLowerCase() ?? '';

        if (rol == 'administrador') {
          return const AdminDashboardPage();
        }

        return ExitConfirmGuard(
          child: FincaWorkspacePage(
            key: ValueKey(authViewModel.currentUser?.uid),
            onOpenPredio: _openPredio,
          ),
        );
      },
    );
  }
}
