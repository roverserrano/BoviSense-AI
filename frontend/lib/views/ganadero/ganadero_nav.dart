import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/services/esp32_ble_bridge_service.dart';
import '../common/session_actions.dart';
import 'estado_dispositivo_page.dart';
import 'ganadero_dashboard_page.dart';
import 'historial_conteos_page.dart';
import 'predio_info_page.dart';

bool isPredioCountLocked(Esp32BleBridgeService bridge) {
  final status = bridge.latestCountStatus;
  return bridge.hasUnresolvedCount ||
      bridge.finalizationPending ||
      bridge.isBusy ||
      bridge.isSending ||
      status?.running == true ||
      status?.busy == true ||
      status?.finalResult == true;
}

void _showPendingCount(
  ScaffoldMessengerState messenger,
  VoidCallback onOpenCount,
) {
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: const Text(
        'Termina y guarda el conteo antes de volver a tu finca.',
      ),
      action: SnackBarAction(label: 'Ir al conteo', onPressed: onOpenCount),
    ),
  );
}

void returnToFinca(BuildContext context) {
  final scope = _GanaderoTabsScope.maybeOf(context);
  if (scope != null) {
    scope.exitToFinca();
    return;
  }
  if (isPredioCountLocked(context.read<Esp32BleBridgeService>())) {
    _showPendingCount(
      ScaffoldMessenger.of(context),
      () => goToGanaderoTab(context, 1),
    );
    return;
  }
  Navigator.of(context).maybePop();
}

/// Mantiene visibles el destino actual y el predio, incluso al desplazarse.
class PredioTopBar extends AppBar {
  PredioTopBar({
    super.key,
    required BuildContext context,
    required String section,
    required String predioName,
  }) : super(
         toolbarHeight: 32 + MediaQuery.textScalerOf(context).scale(36),
         leading: IconButton(
           tooltip: 'Volver a Mi finca',
           icon: const BackButtonIcon(),
           onPressed: () => returnToFinca(context),
         ),
         title: Column(
           crossAxisAlignment: CrossAxisAlignment.start,
           mainAxisSize: MainAxisSize.min,
           children: [
             Text(section, maxLines: 1, overflow: TextOverflow.ellipsis),
             const SizedBox(height: 2),
             Tooltip(
               message: predioName,
               child: Text(
                 predioName,
                 maxLines: 1,
                 overflow: TextOverflow.ellipsis,
                 style: const TextStyle(
                   fontSize: 14,
                   fontWeight: FontWeight.w400,
                 ),
               ),
             ),
           ],
         ),
         actions: const [SessionActionsMenu()],
       );
}

void goToGanaderoTab(BuildContext context, int index) {
  final scope = _GanaderoTabsScope.maybeOf(context);
  if (scope != null) {
    scope.goToTab(index);
    return;
  }

  final Widget target;
  switch (index) {
    case 0:
      target = const GanaderoDashboardPage();
      break;
    case 1:
      target = const EstadoDispositivoPage();
      break;
    case 2:
      target = const HistorialConteosPage();
      break;
    case 3:
      target = const PredioInfoPage();
      break;
    default:
      target = const GanaderoDashboardPage();
  }

  Navigator.of(
    context,
  ).pushReplacement(MaterialPageRoute(builder: (_) => target));
}

class GanaderoShellPage extends StatefulWidget {
  const GanaderoShellPage({super.key});

  @override
  State<GanaderoShellPage> createState() => _GanaderoShellPageState();
}

class _GanaderoShellPageState extends State<GanaderoShellPage> {
  static const int _homeTab = 0;
  int _currentIndex = _homeTab;
  final _visited = <int>{_homeTab};
  bool _leaving = false;
  bool _allowExit = false;

  Future<void> _exitToFinca() async {
    if (_leaving || !mounted) return;
    final bridge = context.read<Esp32BleBridgeService>();
    if (isPredioCountLocked(bridge)) {
      final messenger = _messengers[_currentIndex].currentState;
      if (messenger != null) _showPendingCount(messenger, () => _goToTab(1));
      return;
    }
    setState(() => _leaving = true);
    try {
      await bridge.disconnect();
      if (!mounted) return;
      setState(() => _allowExit = true);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) await Navigator.of(context).maybePop();
    } catch (_) {
      if (mounted) {
        _messengers[_currentIndex].currentState?.showSnackBar(
          const SnackBar(
            content: Text(
              'No se pudo cerrar la conexión. Reintenta volver a Mi finca.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _leaving = false);
    }
  }

  final _messengers = List.generate(
    4,
    (_) => GlobalKey<ScaffoldMessengerState>(),
  );

  void _goToTab(int index) {
    if (index < 0 || index > 3 || index == _currentIndex) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _messengers[_currentIndex].currentState?.hideCurrentSnackBar();
    setState(() {
      _visited.add(index);
      _currentIndex = index;
    });
  }

  @override
  Widget build(BuildContext context) {
    final (locked, connected) = context
        .select<Esp32BleBridgeService, (bool, bool)>(
          (bridge) => (isPredioCountLocked(bridge), bridge.isConnected),
        );
    return _GanaderoTabsScope(
      currentIndex: _currentIndex,
      goToTab: _goToTab,
      exitToFinca: _exitToFinca,
      child: PopScope<void>(
        canPop: _allowExit || (!locked && !connected && !_leaving),
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          _exitToFinca();
        },
        child: AbsorbPointer(
          absorbing: _leaving,
          child: IndexedStack(
            index: _currentIndex,
            children: [
              for (final (index, page) in const [
                GanaderoDashboardPage(),
                EstadoDispositivoPage(),
                HistorialConteosPage(),
                PredioInfoPage(),
              ].indexed)
                TickerMode(
                  enabled: index == _currentIndex,
                  child: ScaffoldMessenger(
                    key: _messengers[index],
                    child: _visited.contains(index)
                        ? page
                        : const SizedBox.shrink(),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GanaderoTabsScope extends InheritedWidget {
  const _GanaderoTabsScope({
    required this.currentIndex,
    required this.goToTab,
    required this.exitToFinca,
    required super.child,
  });

  final int currentIndex;
  final ValueChanged<int> goToTab;
  final Future<void> Function() exitToFinca;

  static _GanaderoTabsScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<_GanaderoTabsScope>();
  }

  @override
  bool updateShouldNotify(_GanaderoTabsScope oldWidget) {
    return currentIndex != oldWidget.currentIndex;
  }
}
