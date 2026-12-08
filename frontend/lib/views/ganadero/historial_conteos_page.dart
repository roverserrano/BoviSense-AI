import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../data/models/conteo_model.dart';
import '../../data/models/alerta_model.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../viewmodels/ganadero_view_model.dart';
import '../common/bovisense_ui.dart';
import 'conteo_detalle_page.dart';
import 'ganadero_nav.dart';
import 'history_filters.dart';
import 'global_history_page.dart';
import 'widgets/ganadero_widgets.dart';

class HistorialConteosPage extends StatefulWidget {
  const HistorialConteosPage({super.key});

  @override
  State<HistorialConteosPage> createState() => _HistorialConteosPageState();
}

class _HistorialConteosPageState extends State<HistorialConteosPage> {
  int _filterRefresh = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final vm = context.read<GanaderoViewModel>();
      await Future.wait([
        vm.loadHistorial(),
        vm.loadAlertas(),
        vm.loadDashboard(refresh: false),
      ]);
    });
  }

  Future<void> _markAlertRead(GanaderoViewModel vm, String alertaId) async {
    final ok = await vm.marcarAlertaLeida(alertaId);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Alerta marcada como leída.'
              : (vm.errorMessage ?? 'No se pudo actualizar la alerta.'),
        ),
      ),
    );
  }

  void _openDetail(ConteoModel conteo) {
    final ganaderoVm = context.read<GanaderoViewModel>();
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider<GanaderoViewModel>.value(
          value: ganaderoVm,
          child: ConteoDetallePage(conteoId: conteo.id),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<GanaderoViewModel>();
    final predio = context.read<GanaderoRepository>().selectedPredio;
    final sorted = [...vm.historial]
      ..sort(
        (a, b) => (b.fechaHoraInicio ?? DateTime(1900)).compareTo(
          a.fechaHoraInicio ?? DateTime(1900),
        ),
      );
    // Primero lo que el ganadero tiene que atender.
    final alertas = [...vm.alertas]
      ..sort((a, b) {
        if (a.leida != b.leida) return a.leida ? 1 : -1;
        return b.fechaHora.compareTo(a.fechaHora);
      });
    final alertasPendientes =
        vm.dashboard?.alertasPendientes ??
        alertas.where((alerta) => !alerta.leida).length;

    return Scaffold(
      appBar: PredioTopBar(
        context: context,
        section: 'Historial',
        predioName: (predio?['nombre'] ?? 'Predio').toString(),
      ),
      bottomNavigationBar: GanaderoBottomNavBar(
        currentIndex: 2,
        onTap: (index) {
          if (index == 2) return;
          goToGanaderoTab(context, index);
        },
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          setState(() => _filterRefresh++);
          await Future.wait([
            vm.loadHistorial(),
            vm.loadAlertas(),
            vm.loadDashboard(),
          ]);
        },
        child: ListView(
          key: const PageStorageKey('Historial-scroll'),
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'Historial del predio',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 12),
            const SectionTitle(text: 'Conteos'),
            HistoryFilters(
              key: ValueKey('history-scope-${predio?['id']}-$_filterRefresh'),
            ),
            const SizedBox(height: 12),
            if (vm.isLoadingHistorial && sorted.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 30),
                child: Center(
                  child: Semantics(
                    label: 'Cargando historial',
                    child: const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2.4),
                    ),
                  ),
                ),
              )
            else if (sorted.isEmpty && vm.errorMessage == null)
              EmptyState(
                icon: Icons.history_rounded,
                title: 'Sin conteos en esta selección',
                description:
                    'Cambia los filtros o realiza un conteo en este predio.',
                action: OutlinedButton.icon(
                  onPressed: () => goToGanaderoTab(context, 1),
                  icon: const Icon(Icons.play_circle_outline_rounded),
                  label: const Text('Ir a Conteo'),
                ),
              )
            else
              ...sorted.map(
                (conteo) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: HistoryItem(
                    conteo: conteo,
                    onTap: () => _openDetail(conteo),
                  ),
                ),
              ),
            if (vm.hasMoreHistorial)
              TextButton.icon(
                onPressed: vm.isLoadingHistorial
                    ? null
                    : () => vm.loadHistorial(more: true),
                icon: const Icon(Icons.expand_more_rounded),
                label: Text(
                  vm.isLoadingHistorial ? 'Cargando...' : 'Cargar más conteos',
                ),
              ),
            const SizedBox(height: 8),
            BoviCard(
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Total de conteos: ${vm.dashboard?.cantidadConteos ?? sorted.length}',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    'Alertas: $alertasPendientes',
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: AppColors.muted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            ExpansionTile(
              key: const PageStorageKey('history-alerts'),
              tilePadding: EdgeInsets.zero,
              title: const Text('Alertas del predio'),
              subtitle: Text('$alertasPendientes pendientes'),
              children: [
                if (vm.isLoadingAlertas && alertas.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Center(
                      child: Semantics(
                        label: 'Cargando alertas',
                        child: const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2.4),
                        ),
                      ),
                    ),
                  )
                else if (alertas.isEmpty)
                  const EmptyState(
                    icon: Icons.notifications_none_rounded,
                    title: 'Sin alertas',
                    description: 'No hay alertas registradas para este predio.',
                  )
                else
                  ...alertas.map(
                    (AlertaModel alerta) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: AlertItem(
                        alerta: alerta,
                        onMarkRead: () => _markAlertRead(vm, alerta.id),
                      ),
                    ),
                  ),
                if (vm.hasMoreAlertas)
                  TextButton.icon(
                    onPressed: vm.isLoadingAlertas
                        ? null
                        : () => vm.loadAlertas(more: true),
                    icon: const Icon(Icons.expand_more_rounded),
                    label: Text(
                      vm.isLoadingAlertas
                          ? 'Cargando...'
                          : 'Cargar más alertas',
                    ),
                  ),
                const SizedBox(height: 16),
              ],
            ),
            if (vm.errorMessage != null) ...[
              const SizedBox(height: 10),
              StatusBanner(
                title: vm.errorMessage!,
                tone: StatusBannerTone.error,
              ),
            ],
            const SizedBox(height: 24),
            const Divider(),
            TextButton.icon(
              onPressed: () => openGlobalHistory(context),
              icon: const Icon(Icons.history_rounded),
              label: const Text('Historial anterior / todos'),
            ),
          ],
        ),
      ),
    );
  }
}
