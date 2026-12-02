import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/utils/formatters.dart';
import '../../data/models/conteo_model.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../data/services/api_client.dart';
import '../../viewmodels/ganadero_view_model.dart';
import '../common/bovisense_ui.dart';
import 'conteo_detalle_page.dart';

/// Consultar todos los predios nunca altera el alcance del conteo activo.
void openGlobalHistory(BuildContext context) {
  final repo = context.read<GanaderoRepository>().newSession();
  Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => GlobalHistoryPage(repo: repo)),
  );
}

class GlobalHistoryPage extends StatefulWidget {
  const GlobalHistoryPage({super.key, required this.repo});
  final GanaderoRepository repo;
  @override
  State<GlobalHistoryPage> createState() => _GlobalHistoryPageState();
}

class _GlobalHistoryPageState extends State<GlobalHistoryPage> {
  late final _vm = GanaderoViewModel(widget.repo);
  List<ConteoModel>? _items;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _vm.dispose();
    super.dispose();
  }

  Future<void> _load({bool more = false}) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await widget.repo.listarConteos(
        cursor: more ? widget.repo.conteosCursor : null,
      );
      if (mounted) {
        setState(
          () => _items = [
            ...(more ? _items ?? <ConteoModel>[] : <ConteoModel>[]),
            ...items,
          ],
        );
      }
    } catch (cause) {
      if (mounted) {
        setState(
          () => _error = cause is ApiException
              ? cause.message
              : 'No se pudo cargar el historial. Revisa tu conexión y reintenta.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppTopBar(titleText: 'Historial anterior / todos'),
    body: SafeArea(
      child: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(20),
          children: [
            const Text(
              'Todos los conteos, incluidos los anteriores al registro de predios.',
            ),
            const SizedBox(height: 16),
            if (_loading)
              const LinearProgressIndicator(
                semanticsLabel: 'Cargando historial',
              ),
            if (_error != null) ...[
              StatusBanner(
                title: 'No se pudo cargar el historial',
                description: _error,
                tone: StatusBannerTone.error,
              ),
              OutlineActionButton(
                label: 'Reintentar historial',
                onPressed: _loading ? null : _load,
              ),
            ],
            if (_items != null &&
                _items!.isEmpty &&
                _error == null &&
                !_loading)
              const EmptyState(
                title: 'Sin conteos registrados',
                description: 'Tus conteos guardados aparecerán aquí.',
              ),
            for (final item in _items ?? <ConteoModel>[]) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${item.cantidadDetectada} detectadas · ${item.nombrePredio}',
                ),
                subtitle: Text(
                  '${formatDateTime(item.fechaHoraInicio)} · ${item.estadoConteo}',
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        ChangeNotifierProvider<GanaderoViewModel>.value(
                          value: _vm,
                          child: ConteoDetallePage(conteoId: item.id),
                        ),
                  ),
                ),
              ),
              const Divider(),
            ],
            if (widget.repo.conteosCursor != null)
              TextButton(
                onPressed: _loading ? null : () => _load(more: true),
                child: const Text('Cargar más conteos'),
              ),
          ],
        ),
      ),
    ),
  );
}
