import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../core/utils/formatters.dart';
import '../../data/models/conteo_model.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../data/services/esp32_ble_bridge_service.dart';
import '../../viewmodels/auth_view_model.dart';
import '../../viewmodels/ganadero_view_model.dart';
import '../common/bovisense_ui.dart';
import 'conteo_detalle_page.dart';
import 'ganadero_nav.dart';
import 'widgets/ganadero_widgets.dart';

class GanaderoDashboardPage extends StatefulWidget {
  const GanaderoDashboardPage({super.key});

  @override
  State<GanaderoDashboardPage> createState() => _GanaderoDashboardPageState();
}

class _GanaderoDashboardPageState extends State<GanaderoDashboardPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final vm = context.read<GanaderoViewModel>();
      await vm.loadDashboard();
      await vm.loadAlertas();
    });
  }

  bool _needsStock(GanaderoViewModel vm) {
    final summary = vm.dashboard?.resumenPredio;
    if (summary == null) return vm.configuracion == null;
    return ((summary['ganado_presente'] as num?)?.toInt() ?? 0) <= 0;
  }

  Future<void> _openStep() async {
    final vm = context.read<GanaderoViewModel>();
    goToGanaderoTab(context, _needsStock(vm) ? 3 : 1);
  }

  @override
  Widget build(BuildContext context) {
    final authVm = context.watch<AuthViewModel>();
    final vm = context.watch<GanaderoViewModel>();
    final bridge = context.watch<Esp32BleBridgeService>();
    final dashboard = vm.dashboard;
    final usuario = authVm.currentUser;
    final predio = context.read<GanaderoRepository>().selectedPredio;
    final (nextTitle, nextDescription, nextButton) = _nextStepContent(
      vm,
      bridge,
    );

    return Scaffold(
      appBar: PredioTopBar(
        context: context,
        section: 'Resumen',
        predioName: predio?['nombre']?.toString() ?? 'Predio',
      ),
      bottomNavigationBar: GanaderoBottomNavBar(
        currentIndex: 0,
        onTap: (index) {
          if (index == 0) return;
          goToGanaderoTab(context, index);
        },
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          await vm.loadDashboard();
          await vm.loadAlertas();
        },
        child: ListView(
          key: const PageStorageKey('Resumen-scroll'),
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 20,
                  backgroundColor: AppColors.primaryLight,
                  child: const Icon(
                    Icons.person_rounded,
                    color: AppColors.primary,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Hola, ${usuario?.nombreCorto ?? 'Ganadero'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        predio?['nombre']?.toString() ?? 'Resumen del predio',
                        style: AppTypography.caption,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (dashboard?.resumenPredio != null) ...[
              _PredioSummaryCard(
                predio: predio ?? const {},
                resumen: dashboard!.resumenPredio!,
                ultimoConteo: dashboard.ultimoConteo,
                alertasPendientes: dashboard.alertasPendientes,
              ),
              const SizedBox(height: 14),
            ],
            NextStepCard(
              title: nextTitle,
              description: nextDescription,
              buttonText: nextButton,
              onPressed: _openStep,
            ),
            const SizedBox(height: 16),
            const SectionTitle(text: 'Actividad'),
            if (vm.isLoadingDashboard && dashboard == null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Center(
                  child: Semantics(
                    label: 'Cargando resumen',
                    child: const SizedBox(
                      width: 26,
                      height: 26,
                      child: CircularProgressIndicator(strokeWidth: 2.4),
                    ),
                  ),
                ),
              )
            else
              GridView.count(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisCount: 2,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: 1.25,
                children: [
                  StatCard(
                    number: '${dashboard?.cantidadConteos ?? 0}',
                    label: 'Conteos totales',
                    status: 'Terminado',
                  ),
                  StatCard(
                    number: '${dashboard?.alertasPendientes ?? 0}',
                    label: 'Alertas pendientes',
                    status: dashboard != null && dashboard.alertasPendientes > 0
                        ? 'Pendiente'
                        : 'Listo',
                    statusColor:
                        dashboard != null && dashboard.alertasPendientes > 0
                        ? AppColors.warning
                        : AppColors.success,
                  ),
                ],
              ),
            if ((dashboard?.alertasPendientes ?? 0) > 0) ...[
              const SizedBox(height: 10),
              AlertCard(
                title:
                    'Tienes ${dashboard!.alertasPendientes} alerta(s) sin leer',
                description:
                    'Revisa los faltantes o excedentes detectados y márcalos como leídos.',
                status: SimpleStatusType.inProgress,
              ),
              const SizedBox(height: 8),
              OutlineActionButton(
                label: 'Ver alertas',
                onPressed: () => goToGanaderoTab(context, 2),
              ),
            ],
            const SizedBox(height: 16),
            const SectionTitle(text: 'Historial reciente'),
            if (dashboard == null || dashboard.conteosRecientes.isEmpty)
              const EmptyState(
                icon: Icons.history_rounded,
                title: 'Aún no hay conteos registrados',
                description:
                    'Cuando termines un conteo aparecerá aquí con su resultado.',
              )
            else
              ...dashboard.conteosRecientes
                  .take(3)
                  .map(
                    (conteo) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: HistoryItem(
                        conteo: conteo,
                        onTap: () {
                          final ganaderoVm = context.read<GanaderoViewModel>();
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) =>
                                  ChangeNotifierProvider<
                                    GanaderoViewModel
                                  >.value(
                                    value: ganaderoVm,
                                    child: ConteoDetallePage(
                                      conteoId: conteo.id,
                                    ),
                                  ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
            if (vm.errorMessage != null) ...[
              const SizedBox(height: 8),
              StatusBanner(
                title: vm.errorMessage!,
                tone: StatusBannerTone.error,
              ),
            ],
          ],
        ),
      ),
    );
  }

  (String, String, String) _nextStepContent(
    GanaderoViewModel vm,
    Esp32BleBridgeService bridge,
  ) {
    if (_needsStock(vm)) {
      return (
        'Registra el ganado del predio',
        'Declara una tropa o registra un movimiento antes de iniciar el conteo.',
        'Ver predio',
      );
    }

    // El estado real del puente lo conoce la app por BLE; el documento del
    // dispositivo en el backend queda desactualizado y nunca dice "conectado".
    if (!bridge.isConnected) {
      return (
        'Conecta el equipo',
        'Acerca el teléfono al equipo y prepara la revisión.',
        'Abrir conteo',
      );
    }

    return (
      'El equipo está listo',
      'Puedes iniciar el conteo en este momento.',
      'Iniciar flujo',
    );
  }
}

class _PredioSummaryCard extends StatelessWidget {
  const _PredioSummaryCard({
    required this.predio,
    required this.resumen,
    required this.ultimoConteo,
    required this.alertasPendientes,
  });

  final Map<String, dynamic> predio;
  final Map<String, dynamic> resumen;
  final ConteoModel? ultimoConteo;
  final int alertasPendientes;

  @override
  Widget build(BuildContext context) {
    final data = {...predio, ...resumen};
    final existencias = (resumen['existencias'] as List? ?? const [])
        .map((item) => Map<String, dynamic>.from(item as Map))
        .where((item) => ((item['cantidad'] as num?)?.toInt() ?? 0) > 0)
        .toList();
    final ganado = (resumen['ganado_presente'] as num?)?.toInt() ?? 0;
    final count = ultimoConteo;
    final countScope = count == null
        ? ''
        : (count.tropaId == null
              ? ' · Todo el predio'
              : ' · ${count.contexto['tropa_nombre'] ?? 'Tropa'}');
    final uso = switch ((data['uso'] ?? '').toString()) {
      'rotacion' => 'Rotación',
      'engorda' => 'Engorda',
      'mixto' => 'Mixto',
      final value => value,
    };
    return BoviCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Resumen del predio',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          Text(
            [
              if ((data['municipio'] ?? '').toString().isNotEmpty)
                data['municipio'],
              if ((data['departamento'] ?? '').toString().isNotEmpty)
                data['departamento'],
              if ((data['superficie_ha'] ?? '').toString().isNotEmpty)
                '${data['superficie_ha']} ha',
              uso,
            ].join(' · '),
            style: const TextStyle(color: AppColors.muted),
          ),
          const SizedBox(height: 12),
          Text(
            'Ganado presente: $ganado cabezas',
            key: const Key('predio-present-cattle'),
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          if (existencias.isEmpty)
            const Text(
              'Sin tropas con existencias declaradas en este predio.',
              style: TextStyle(color: AppColors.warning),
            )
          else
            for (final row in existencias)
              Text(
                '${row['tropa_nombre'] ?? row['tropa_id']} '
                '(${row['tropa_tipo'] == 'engorda' ? 'Engorda' : 'Tropa general'}): '
                '${row['cantidad']} cabezas',
                style: const TextStyle(color: AppColors.textSecondary),
              ),
          const SizedBox(height: 12),
          const Divider(),
          const SizedBox(height: 8),
          Text(
            count == null
                ? 'Último conteo: sin registros'
                : 'Último conteo: ${count.cantidadDetectada} detectadas · ${formatDateTime(count.fechaHoraInicio)}$countScope',
            style: const TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 4),
          Text(
            alertasPendientes == 0
                ? 'Diferencias pendientes: ninguna'
                : 'Diferencias pendientes: $alertasPendientes alerta(s) sin leer',
            style: TextStyle(
              fontSize: 13,
              color: alertasPendientes == 0
                  ? AppColors.success
                  : AppColors.warning,
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => goToGanaderoTab(context, 3),
              icon: const Icon(Icons.map_outlined),
              label: const Text('Ver ficha del predio'),
            ),
          ),
        ],
      ),
    );
  }
}
