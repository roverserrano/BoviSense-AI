import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/formatters.dart';
import '../../core/utils/predio_occupancy.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../data/services/api_client.dart';
import '../../data/services/esp32_ble_bridge_service.dart';
import '../common/bovisense_ui.dart';
import 'finca_workspace_page.dart';
import 'ganadero_nav.dart';
import 'predio_photos.dart';
import 'widgets/ganadero_widgets.dart';

class PredioInfoPage extends StatefulWidget {
  const PredioInfoPage({super.key});

  @override
  State<PredioInfoPage> createState() => _PredioInfoPageState();
}

class _PredioInfoPageState extends State<PredioInfoPage> {
  Map<String, dynamic>? _predio;
  List<Map<String, dynamic>> _movimientos = [];
  List<Map<String, dynamic>> _predios = [];
  List<Map<String, dynamic>> _tropas = [];
  bool _loading = true;
  bool _loadingMore = false;
  bool _editing = false;
  int _photoEpoch = 0;
  String? _error;
  String? _cursor;

  GanaderoRepository get _repo => context.read<GanaderoRepository>();
  String? get _predioId => _repo.selectedPredio?['id']?.toString();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool more = false}) async {
    final id = _predioId;
    if (id == null) {
      setState(() {
        _loading = false;
        _error = 'No hay un predio seleccionado.';
      });
      return;
    }
    if (more && (_loadingMore || _cursor == null)) return;
    setState(() {
      if (more) {
        _loadingMore = true;
      } else {
        _loading = true;
      }
      _error = null;
    });
    try {
      final predio = more ? _predio! : await _repo.obtenerPredio(id);
      final response = await _repo.listarMovimientos(
        predioId: id,
        cursor: more ? _cursor : null,
        limit: 20,
      );
      final items = (response['movimientos'] as List? ?? [])
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();
      final lists = more
          ? null
          : await Future.wait([
              _repo.farmGet('/predios'),
              _repo.farmGet('/tropas'),
            ]);
      if (!mounted) return;
      _repo.updateSelectedPredio(predio);
      setState(() {
        _predio = predio;
        _movimientos = more ? [..._movimientos, ...items] : items;
        _cursor = response['next_cursor'] as String?;
        if (lists != null) {
          _predios = (lists[0]['predios'] as List)
              .map((item) => Map<String, dynamic>.from(item as Map))
              .toList();
          _tropas = (lists[1]['tropas'] as List)
              .map((item) => Map<String, dynamic>.from(item as Map))
              .toList();
        }
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error = _message(error));
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadingMore = false;
        });
      }
    }
  }

  String _message(Object error) {
    if (error is ApiException) return error.message;
    final message = error.toString().replaceFirst('Exception: ', '').trim();
    if (message.isNotEmpty && message != 'Exception') return message;
    return 'No se pudo cargar el predio. Revisa tu conexión y reintenta.';
  }

  Future<void> _edit() async {
    final predio = _predio;
    if (predio == null || _editing) return;
    setState(() => _editing = true);
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => PredioEditor(repo: _repo, item: predio),
      ),
    );
    if (!mounted) return;
    setState(() {
      _editing = false;
      if (changed == true) _photoEpoch++;
    });
    if (changed == true) await _load();
  }

  String _typeLabel(String tipo) => switch (tipo) {
    'inicial' => 'Existencia inicial',
    'traslado' => 'Traslado',
    'compra' => 'Compra',
    'venta' => 'Venta',
    'nacimiento' => 'Nacimiento',
    'baja' => 'Baja',
    'correccion' => 'Corrección',
    _ => tipo,
  };

  String _usoLabel(String uso) => switch (uso) {
    'rotacion' => 'Rotación',
    'engorda' => 'Engorda',
    'mixto' => 'Mixto',
    _ => uso,
  };

  String _label(List<Map<String, dynamic>> items, dynamic id) {
    for (final item in items) {
      if (item['id'].toString() == id.toString()) {
        return (item['nombre'] ?? '').toString();
      }
    }
    return id == null ? 'Sin predio' : 'Registro $id';
  }

  @override
  Widget build(BuildContext context) {
    final bridge = context.watch<Esp32BleBridgeService>();
    final locked = isPredioCountLocked(bridge);
    final predio = _predio ?? _repo.selectedPredio ?? {};
    return Scaffold(
      appBar: PredioTopBar(
        context: context,
        section: 'Ficha del predio',
        predioName: (predio['nombre'] ?? 'Predio').toString(),
      ),
      bottomNavigationBar: GanaderoBottomNavBar(
        currentIndex: 3,
        onTap: (index) => goToGanaderoTab(context, index),
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _load,
          child: ListView(
            key: const PageStorageKey('Ficha del predio-scroll'),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(20),
            children: [
              Text(
                'Ficha del predio',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 16),
              if (_loading)
                const LinearProgressIndicator(
                  semanticsLabel: 'Cargando predio',
                ),
              if (_error != null) ...[
                StatusBanner(
                  title: 'No se pudo cargar el predio',
                  description: _error,
                  tone: StatusBannerTone.error,
                  action: TextButton(
                    onPressed: _loading ? null : _load,
                    child: const Text('Reintentar'),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (predio.isNotEmpty) ...[
                BoviCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final entry in <String, dynamic>{
                        'Municipio / localidad': predio['municipio'],
                        'Departamento': predio['departamento'],
                        'Comunidad / zona': predio['comunidad'],
                        'Referencia': predio['referencia'],
                        'Superficie (ha)': predio['superficie_ha'],
                        'Uso': _usoLabel((predio['uso'] ?? '').toString()),
                        'Ocupación autorizada':
                            '${predioMaxTropas(predio)} tropa(s)',
                        'Latitud': predio['latitud'],
                        'Longitud': predio['longitud'],
                        'Observaciones': predio['observaciones'],
                      }.entries)
                        if (entry.value != null &&
                            entry.value.toString().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Text(
                                    entry.key,
                                    style: const TextStyle(
                                      color: AppColors.muted,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  flex: 2,
                                  child: Text(
                                    entry.value.toString(),
                                    textAlign: TextAlign.end,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      const SizedBox(height: 8),
                      FilledButton.icon(
                        onPressed: _editing || locked ? null : _edit,
                        icon: const Icon(Icons.edit_outlined),
                        label: Text(_editing ? 'Guardando…' : 'Editar predio'),
                      ),
                      if (locked)
                        const Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: Text(
                            'Finaliza y guarda el conteo antes de editar el predio.',
                            style: TextStyle(color: AppColors.warning),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                if (_predioId != null)
                  PredioPhotos(
                    key: ValueKey('predio-photos-$_photoEpoch'),
                    predioId: _predioId!,
                  ),
              ],
              const SizedBox(height: 20),
              const SectionTitle(text: 'Movimientos relacionados'),
              if (_movimientos.isEmpty && !_loading)
                const Text('Sin movimientos registrados para este predio.')
              else
                for (final item in _movimientos) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    isThreeLine: true,
                    leading: const Icon(Icons.swap_horiz_rounded),
                    title: Text(
                      '${_typeLabel((item['tipo'] ?? '').toString())} · '
                      '${item['tropa_id'] == null ? 'Sin tropa' : _label(_tropas, item['tropa_id'])}'
                      '${item['tropa_destino_id'] == null ? '' : ' → ${_label(_tropas, item['tropa_destino_id'])}'}'
                      ' · ${item['cantidad']} cabezas',
                    ),
                    subtitle: Text(
                      [
                        if ((item['tipo'] ?? '') == 'traslado')
                          '${_label(_predios, item['predio_id'])} → ${_label(_predios, item['destino_id'])}'
                        else
                          _label(_predios, item['predio_id']),
                        if ((item['motivo'] ?? '').toString().isNotEmpty)
                          item['motivo'].toString(),
                        if (item['fecha'] != null)
                          formatDateTime(
                            DateTime.tryParse(item['fecha'].toString()),
                          ),
                      ].join('\n'),
                    ),
                  ),
                  const Divider(),
                ],
              if (_cursor != null)
                OutlinedButton(
                  onPressed: _loadingMore ? null : () => _load(more: true),
                  child: Text(
                    _loadingMore
                        ? 'Cargando movimientos…'
                        : 'Cargar más movimientos',
                  ),
                ),
              const SizedBox(height: 20),
              OutlinedButton.icon(
                onPressed: () => returnToFinca(context),
                icon: const Icon(Icons.landscape_outlined),
                label: const Text('Cambiar predio'),
              ),
              if (locked)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    'Guarda o recupera la sesión de conteo antes de cambiar de predio.',
                    style: TextStyle(color: AppColors.warning),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
