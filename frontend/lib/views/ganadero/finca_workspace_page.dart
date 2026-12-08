import 'package:flutter/material.dart';
import '../../core/utils/predio_occupancy.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/formatters.dart';
import '../../core/utils/request_id.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../data/services/api_client.dart';
import '../common/bovisense_ui.dart';
import '../common/session_actions.dart';
import 'farm_setup_flow.dart';
import 'widgets/ganadero_widgets.dart';

typedef _Record = Map<String, dynamic>;

String _id(_Record item) => item['id'].toString();
String _name(_Record item) => (item['nombre'] ?? '').toString();
String _itemPath(String collection, _Record item) =>
    '$collection/${Uri.encodeComponent(_id(item))}';

String _errorMessage(Object error) {
  if (error is ApiException) return error.message;
  final message = error.toString().replaceFirst('Exception: ', '').trim();
  if (message.isNotEmpty && message != 'Exception') return message;
  return 'No se pudo confirmar la operación. Revisa tu conexión y reintenta.';
}

List<_Record> _records(_Record response, String key) {
  final value = response[key];
  if (value is! List || value.any((item) => item is! Map)) {
    throw FormatException('Respuesta incompleta: $key');
  }
  return value.map((item) => _Record.from(item as Map)).toList();
}

class _FarmData {
  const _FarmData(
    this.finca,
    this.predios,
    this.tropas,
    this.stock,
    this.moves,
    this.lastCounts,
    this.countErrors,
  );

  final _Record finca;
  final List<_Record> predios;
  final List<_Record> tropas;
  final List<_Record> stock;
  final List<_Record> moves;
  final Map<String, _Record?> lastCounts;
  final Set<String> countErrors;

  List<_Record> get active =>
      predios.where((item) => item['archivado'] != true).toList();

  int quantity({String? predio, String? tropa}) => stock
      .where(
        (item) =>
            (predio == null || item['predio_id'].toString() == predio) &&
            (tropa == null || item['tropa_id'].toString() == tropa),
      )
      .fold(0, (sum, item) => sum + (item['cantidad'] as num).toInt());

  String label(List<_Record> items, dynamic id) {
    for (final item in items) {
      if (_id(item) == id.toString()) return _name(item);
    }
    return id == null ? 'Sin predio' : 'Registro $id';
  }
}

/// Workspace deliberately owns no hardware session. The parent opens a predio
/// in its scoped shell and prevents switching while a count is unresolved.
class FincaWorkspacePage extends StatefulWidget {
  const FincaWorkspacePage({super.key, required this.onOpenPredio});

  final Future<void> Function(Map<String, dynamic>) onOpenPredio;

  @override
  State<FincaWorkspacePage> createState() => _FincaWorkspacePageState();
}

class _FincaWorkspacePageState extends State<FincaWorkspacePage>
    with SingleTickerProviderStateMixin {
  GanaderoRepository get _repo => context.read<GanaderoRepository>();
  late final TabController _tabs;
  _FarmData? _data;
  String? _error;
  String _suggestedName = '';
  bool _loading = true;
  bool _noFinca = false;
  bool _archived = false;
  bool _opening = false;
  bool _fetching = false;
  String? _movementCursor;
  bool _loadingMoreMoves = false;
  String? _movementError;
  final _predioSearch = TextEditingController();

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _predioSearch.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_fetching || _opening) return;
    _fetching = true;
    final repo = _repo;
    if (mounted) setState(() => _loading = true);
    try {
      final response = await repo.farmGet('/finca');
      if (!response.containsKey('finca')) {
        throw const FormatException('Falta el estado de la finca');
      }
      final finca = response['finca'];
      if (finca == null ||
          (finca is Map && (finca['nombre'] ?? '').toString().trim().isEmpty)) {
        var suggestion = '';
        try {
          suggestion = (await repo.obtenerConfiguracion())?.nombreFinca ?? '';
        } catch (_) {
          // A legacy name is optional; a legacy quantity never becomes stock.
        }
        if (!mounted) return;
        setState(() {
          _noFinca = true;
          _data = null;
          _suggestedName = suggestion;
          _error = null;
        });
      } else {
        // Arranca junto con el inventario, sin hacer depender su validez del
        // historial. La captura del error evita futuros sin manejar si falla
        // alguna de las otras consultas.
        final latest = repo
            .farmGet('/conteos/ultimos-por-predio')
            .then<({_Record? data, Object? error})>(
              (data) => (data: data, error: null),
              onError: (Object error) => (data: null, error: error),
            );
        final results = await Future.wait([
          repo.farmGet('/predios'),
          repo.farmGet('/tropas'),
          repo.farmGet('/existencias'),
          repo.farmGet('/movimientos'),
        ]);
        final stock = _records(results[2], 'existencias');
        if (stock.any(
          (item) =>
              item['cantidad'] is! num ||
              !(item['cantidad'] as num).isFinite ||
              (item['cantidad'] as num) < 0 ||
              (item['cantidad'] as num) % 1 != 0,
        )) {
          throw const FormatException('Existencias inválidas');
        }
        final predios = _records(results[0], 'predios');
        final lastCounts = <String, _Record?>{};
        final countErrors = <String>{};
        final active = predios
            .where((item) => item['archivado'] != true)
            .toList();
        final recent = await latest;
        if (recent.error is ApiException &&
            (recent.error as ApiException).isNotFound) {
          // Compatibilidad temporal si el backend aun no fue actualizado.
          for (var offset = 0; offset < active.length; offset += 3) {
            await Future.wait(
              active.skip(offset).take(3).map((item) async {
                final id = _id(item);
                try {
                  final result = await repo.farmGet(
                    '/conteos?predio_id=${Uri.encodeQueryComponent(id)}&limit=1',
                  );
                  final counts = _records(result, 'conteos');
                  lastCounts[id] = counts.isEmpty ? null : counts.first;
                } catch (_) {
                  countErrors.add(id);
                }
              }),
            );
          }
        } else {
          try {
            if (recent.error != null) throw recent.error!;
            final counts = _records(recent.data!, 'conteos');
            for (final count in counts) {
              final id = count['predio_id'];
              if (id is! String || lastCounts.containsKey(id)) {
                throw const FormatException('Ultimos conteos invalidos');
              }
              lastCounts[id] = count;
            }
          } catch (_) {
            lastCounts.clear();
            countErrors.addAll(active.map(_id));
          }
        }
        final data = _FarmData(
          _Record.from(response['finca'] as Map),
          predios,
          _records(results[1], 'tropas'),
          stock,
          _records(results[3], 'movimientos'),
          lastCounts,
          countErrors,
        );
        if (!mounted) return;
        setState(() {
          _data = data;
          _movementCursor = results[3]['next_cursor'] as String?;
          _movementError = null;
          _noFinca = false;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = _errorMessage(error));
    } finally {
      _fetching = false;
      if (mounted) setState(() => _loading = false);
    }
  }

  bool get _ready => !_loading && _error == null && !_opening;

  Future<void> _moreMovements() async {
    if (_loadingMoreMoves || !_ready || _movementCursor == null) return;
    setState(() {
      _loadingMoreMoves = true;
      _movementError = null;
    });
    try {
      final response = await _repo.farmGet(
        '/movimientos?cursor=${Uri.encodeQueryComponent(_movementCursor!)}',
      );
      final records = _records(response, 'movimientos');
      if (!mounted) return;
      setState(() {
        _data!.moves.addAll(records);
        _movementCursor = response['next_cursor'] as String?;
      });
    } catch (cause) {
      if (mounted) setState(() => _movementError = _errorMessage(cause));
    } finally {
      if (mounted) setState(() => _loadingMoreMoves = false);
    }
  }

  Future<void> _edit(Widget page) async {
    final changed = await Navigator.of(
      context,
    ).push<bool>(MaterialPageRoute(builder: (_) => page));
    if (changed == true && mounted) await _load();
  }

  void _editFinca() => _edit(
    _NameEditor(
      repo: _repo,
      collection: '/finca',
      title: _noFinca ? 'Registra tu finca' : 'Editar finca',
      item: _data?.finca,
      suggestion: _suggestedName,
      finca: true,
    ),
  );

  Future<void> _openSetup() async {
    final data = _data;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FarmSetupFlow(
          repo: _repo,
          hasFarm: !_noFinca && data != null,
          initialFarmName: _suggestedName,
          predios: data?.predios ?? const [],
          tropas: data?.tropas ?? const [],
          existencias: data?.stock ?? const [],
        ),
      ),
    );
    if (changed == true && mounted) await _load();
  }

  Future<void> _editPredio([_Record? item]) async {
    if (item == null) return _openSetup();
    await _edit(PredioEditor(repo: _repo, item: item));
  }

  Future<void> _editTropa([_Record? item]) async {
    await _edit(
      TropaEditor(
        repo: _repo,
        item: item,
        predios: _data?.predios ?? const [],
        tropas: _data?.tropas ?? const [],
        existencias: _data?.stock ?? const [],
      ),
    );
  }

  void _movement(_Record predio) =>
      _edit(_MovementEditor(repo: _repo, data: _data!, predio: predio));

  Future<void> _openPredio(_Record item) async {
    if (!_ready) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _opening = true);
    try {
      await widget.onOpenPredio(Map.of(item));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_errorMessage(error))));
    } finally {
      if (mounted) {
        setState(() => _opening = false);
        await _load();
      }
    }
  }

  Future<void> _archive(_Record item) async {
    final changed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ConfirmAction(
        title: 'Archivar predio',
        description:
            'Se archivará ${_name(item)}. Sus registros se conservarán. '
            'Primero retira sus existencias si todavía tiene ganado.',
        label: 'Archivar',
        action: () async {
          await _repo.farmPost('${_itemPath('/predios', item)}/archivar', {});
        },
      ),
    );
    if (changed == true && mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return Scaffold(
      appBar: AppTopBar(
        titleText: data == null ? 'Mi finca' : _name(data.finca),
        actions: [
          IconButton(
            tooltip: 'Actualizar finca',
            onPressed: _loading || _opening ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
          if (data != null)
            IconButton(
              tooltip: 'Editar finca',
              onPressed: _ready ? _editFinca : null,
              icon: const Icon(Icons.edit_outlined),
            ),
          const SessionActionsMenu(),
        ],
      ),
      bottomNavigationBar: data == null
          ? null
          : AnimatedBuilder(
              animation: _tabs,
              builder: (context, _) => GanaderoBottomNavBar.finca(
                currentIndex: _tabs.index,
                onTap: (index) {
                  FocusManager.instance.primaryFocus?.unfocus();
                  _tabs.animateTo(index);
                },
              ),
            ),
      body: SafeArea(
        child: Column(
          children: [
            if (_loading || _opening)
              const LinearProgressIndicator(semanticsLabel: 'Cargando finca'),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    StatusBanner(
                      title: data == null
                          ? 'No se pudo cargar la finca'
                          : 'No se pudo actualizar la finca',
                      description: data == null
                          ? _error
                          : 'Los datos visibles son de la última carga. $_error',
                      tone: StatusBannerTone.error,
                    ),
                    const SizedBox(height: 8),
                    OutlineActionButton(
                      label: 'Reintentar carga',
                      onPressed: _loading ? null : _load,
                    ),
                  ],
                ),
              ),
            Expanded(
              child: data != null
                  ? TabBarView(
                      controller: _tabs,
                      children: [
                        _predios(data),
                        _tropas(data),
                        _movimientos(data),
                      ],
                    )
                  : _noFinca && _error == null && !_loading
                  ? _FarmScroll(
                      children: [
                        const Icon(
                          Icons.landscape_rounded,
                          size: 48,
                          color: AppColors.primary,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Tu finca comienza aquí',
                          style: Theme.of(context).textTheme.headlineSmall,
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Registra tu finca, el primer predio y el ganado '
                          'que realmente está allí. Podrás agregar más '
                          'predios y tropas después.',
                        ),
                        if (_suggestedName.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(
                            'Nombre recuperado de tu configuración anterior: $_suggestedName',
                            style: const TextStyle(color: AppColors.muted),
                          ),
                        ],
                        const SizedBox(height: 24),
                        PrimaryButton(
                          label: 'Registrar mi finca',
                          onPressed: _ready ? _openSetup : null,
                        ),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _predios(_FarmData data) {
    String normalize(String value) {
      var text = value.toLowerCase().trim();
      for (final entry in const {
        'á': 'a',
        'é': 'e',
        'í': 'i',
        'ó': 'o',
        'ú': 'u',
        'ü': 'u',
      }.entries) {
        text = text.replaceAll(entry.key, entry.value);
      }
      return text;
    }

    final query = normalize(_predioSearch.text);
    final visible = data.predios
        .where((item) => _archived || item['archivado'] != true)
        .where(
          (item) =>
              query.isEmpty ||
              normalize(
                '${_name(item)} ${item['municipio'] ?? ''}',
              ).contains(query),
        )
        .toList();
    return _FarmScroll(
      key: const PageStorageKey('farm-predios'),
      onRefresh: _load,
      children: [
        Text('Tus predios', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 8),
        Text(
          '${data.quantity()} cabezas declaradas en la finca',
          key: const Key('farm-total'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        const Text('Total calculado a partir de las existencias por tropa.'),
        const SizedBox(height: 16),
        if (data.predios.isEmpty)
          EmptyState(
            icon: Icons.landscape_outlined,
            title: 'Registra tu primer predio',
            description: 'Define su ubicación, superficie y uso para comenzar.',
            action: PrimaryButton(
              label: 'Registrar primer predio',
              onPressed: _ready ? () => _editPredio() : null,
            ),
          )
        else ...[
          FilledButton.icon(
            onPressed: _ready ? () => _editPredio() : null,
            icon: const Icon(Icons.add_rounded),
            label: const Text('Agregar predio'),
          ),
          if (data.predios.length > 1 || query.isNotEmpty) ...[
            const SizedBox(height: 16),
            TextField(
              key: const Key('predio-search'),
              controller: _predioSearch,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                labelText: 'Buscar predio o localidad',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Limpiar búsqueda',
                        onPressed: () => setState(_predioSearch.clear),
                        icon: const Icon(Icons.close_rounded),
                      ),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => FocusManager.instance.primaryFocus?.unfocus(),
            ),
          ],
          if (data.predios.any((item) => item['archivado'] == true))
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Mostrar archivados'),
              value: _archived,
              onChanged: (value) => setState(() => _archived = value),
            ),
          const SizedBox(height: 12),
          Text(
            '${visible.length} predio${visible.length == 1 ? '' : 's'}${query.isEmpty ? '' : ' encontrados'}',
          ),
          const SizedBox(height: 12),
          if (visible.isEmpty)
            EmptyState(
              title: query.isEmpty
                  ? 'No hay predios activos'
                  : 'Sin coincidencias',
              description: query.isEmpty
                  ? 'Crea un predio o muestra los archivados para consultar sus registros.'
                  : 'Prueba con otro nombre o localidad.',
              action: query.isEmpty
                  ? null
                  : TextButton(
                      onPressed: () => setState(_predioSearch.clear),
                      child: const Text('Ver todos los predios'),
                    ),
            ),
          for (final item in visible) ...[
            _predioCard(data, item),
            const SizedBox(height: 12),
          ],
        ],
      ],
    );
  }

  Widget _predioCard(_FarmData data, _Record item) {
    final archived = item['archivado'] == true;
    final stock = data.stock.where(
      (row) =>
          row['predio_id'].toString() == _id(item) &&
          (row['cantidad'] as num) > 0,
    );
    return BoviCard(
      key: ValueKey('predio-card-${_id(item)}'),
      onTap: !archived && _ready ? () => _openPredio(item) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _name(item),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              PopupMenuButton<String>(
                tooltip: 'Opciones de ${_name(item)}',
                enabled: _ready,
                onSelected: (action) {
                  switch (action) {
                    case 'edit':
                      _editPredio(item);
                    case 'archive':
                      _archive(item);
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'edit',
                    enabled: !archived,
                    child: const Text('Editar predio'),
                  ),
                  if (!archived)
                    PopupMenuItem(
                      value: 'archive',
                      enabled: data.quantity(predio: _id(item)) == 0,
                      child: const Text('Archivar predio'),
                    ),
                ],
              ),
            ],
          ),
          Text(
            [
                  item['municipio'],
                  if ((item['departamento'] ?? '').toString().isNotEmpty)
                    item['departamento'],
                ]
                .where((part) => part != null && part.toString().isNotEmpty)
                .join(' · '),
          ),
          const SizedBox(height: 8),
          Text(
            '${item['superficie_ha']} ha · ${_usoLabel(item['uso'].toString())}',
          ),
          const SizedBox(height: 8),
          Text(
            '${data.quantity(predio: _id(item))} cabezas declaradas',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          for (final row in stock)
            Text(
              '${data.label(data.tropas, row['tropa_id'])}: ${row['cantidad']}',
            ),
          if (!archived) ...[
            const SizedBox(height: 12),
            if (data.countErrors.contains(_id(item))) ...[
              Text(
                'No se pudo consultar último conteo',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              TextButton(
                onPressed: _ready ? _load : null,
                child: const Text('Reintentar último conteo'),
              ),
            ] else if (data.lastCounts[_id(item)] case final count?) ...[
              Text('Último conteo: ${count['cantidad_detectada']} cabezas'),
              Text(
                formatDateTime(
                  DateTime.tryParse(
                    (count['fecha_hora_inicio'] ??
                            count['fecha_hora_fin'] ??
                            '')
                        .toString(),
                  ),
                ),
              ),
              Text(
                count['tropa_id'] == null
                    ? 'Alcance: todo el predio'
                    : 'Alcance: ${data.label(data.tropas, count['tropa_id'])}',
              ),
            ] else
              const Text('Sin conteos registrados en este predio'),
          ],
          if (archived) ...[
            const SizedBox(height: 8),
            const Text('Archivado · registros conservados'),
          ] else ...[
            const SizedBox(height: 12),
            OutlineActionButton(
              label: 'Abrir ${_name(item)}',
              onPressed: _ready ? () => _openPredio(item) : null,
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: ValueKey('movement-${_id(item)}'),
              onPressed: _ready && data.tropas.isNotEmpty
                  ? () => _movement(item)
                  : null,
              icon: const Icon(Icons.swap_horiz_rounded),
              label: const Text('Registrar movimiento'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _tropas(_FarmData data) => _FarmScroll(
    key: const PageStorageKey('farm-tropas'),
    onRefresh: _load,
    children: [
      Text(
        'Tropas de la finca',
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 8),
      const Text('Una tropa puede tener ganado en varios predios.'),
      const SizedBox(height: 16),
      FilledButton.icon(
        onPressed: _ready ? () => _editTropa() : null,
        icon: const Icon(Icons.add_rounded),
        label: const Text('Nueva tropa'),
      ),
      const SizedBox(height: 16),
      if (data.tropas.isEmpty)
        const EmptyState(
          title: 'Todavía no hay tropas',
          description:
              'Crea una tropa y registra su existencia inicial en un predio.',
        ),
      for (final item in data.tropas) ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(_name(item)),
          subtitle: Text(
            '${_tropaTipoLabel((item['tipo'] ?? 'general').toString())} · '
            '${data.quantity(tropa: _id(item))} cabezas declaradas',
          ),
          trailing: IconButton(
            tooltip: 'Editar tropa',
            onPressed: _ready ? () => _editTropa(item) : null,
            icon: const Icon(Icons.edit_outlined),
          ),
        ),
        for (final row in data.stock.where(
          (row) =>
              row['tropa_id'].toString() == _id(item) &&
              (row['cantidad'] as num) > 0,
        ))
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '${data.label(data.predios, row['predio_id'])}: ${row['cantidad']}',
            ),
          ),
        const Divider(),
      ],
    ],
  );

  Widget _movimientos(_FarmData data) => _FarmScroll(
    key: const PageStorageKey('farm-movimientos'),
    onRefresh: _load,
    children: [
      Text(
        'Movimientos de ganado',
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 8),
      const Text(
        'Para registrar un movimiento, abre Predios y elige la acción del predio correspondiente.',
      ),
      if (data.active.isEmpty || data.tropas.isEmpty) ...[
        const SizedBox(height: 12),
        const StatusBanner(
          title: 'Prepara el primer movimiento',
          description: 'Necesitas al menos un predio activo y una tropa.',
        ),
      ],
      const SizedBox(height: 16),
      if (data.moves.isEmpty)
        const EmptyState(
          title: 'Sin movimientos registrados',
          description:
              'Declara las existencias iniciales de cada tropa para empezar.',
        ),
      for (final item in data.moves) ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          isThreeLine: true,
          title: Text(
            '${_typeLabel(item['tipo'].toString())} · ${item['cantidad']} cabezas',
          ),
          subtitle: Text(
            [
              '${data.label(data.tropas, item['tropa_id'])}'
                  '${item['tropa_destino_id'] == null ? '' : ' → ${data.label(data.tropas, item['tropa_destino_id'])}'}',
              '${data.label(data.predios, item['predio_id'])}'
                  '${item['destino_id'] == null ? '' : ' → ${data.label(data.predios, item['destino_id'])}'}',
              if ((item['motivo'] ?? '').toString().isNotEmpty)
                item['motivo'].toString(),
              if (item['fecha'] is String)
                formatDateTime(DateTime.tryParse(item['fecha'] as String)),
            ].join('\n'),
          ),
        ),
        const Divider(),
      ],
      if (_movementError != null)
        StatusBanner(
          title: 'No se pudieron cargar más movimientos',
          description: _movementError,
          tone: StatusBannerTone.error,
        ),
      if (_movementCursor != null)
        OutlinedButton(
          onPressed: _loadingMoreMoves || !_ready ? null : _moreMovements,
          child: Text(
            _loadingMoreMoves
                ? 'Cargando movimientos…'
                : _movementError != null
                ? 'Reintentar movimientos'
                : 'Cargar más movimientos',
          ),
        ),
    ],
  );
}

class _FarmScroll extends StatelessWidget {
  const _FarmScroll({
    super.key,
    required this.children,
    this.onRefresh,
    this.controller,
  });

  final List<Widget> children;
  final Future<void> Function()? onRefresh;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final list = ListView(
      controller: controller,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.symmetric(
        horizontal: ((MediaQuery.sizeOf(context).width - 760) / 2).clamp(
          16,
          double.infinity,
        ),
        vertical: 24,
      ),
      children: children,
    );
    return onRefresh == null
        ? list
        : RefreshIndicator(onRefresh: onRefresh!, child: list);
  }
}

String _usoLabel(String uso) => switch (uso) {
  'rotacion' => 'Rotación',
  'engorda' => 'Engorda',
  'mixto' => 'Mixto',
  _ => uso,
};

String _tropaTipo(_Record? tropa) =>
    tropa?['tipo'] == 'engorda' ? 'engorda' : 'general';

String _tropaTipoLabel(String tipo) =>
    tipo == 'engorda' ? 'Engorda' : 'Tropa general';

bool _plotAccepts(_Record plot, String tipo) {
  final uso = (plot['uso'] ?? 'mixto').toString();
  if (uso == 'mixto') return true;
  return (uso == 'engorda' && tipo == 'engorda') ||
      (uso == 'rotacion' && tipo == 'general');
}

bool _transferTypeAllowed(String origen, String destino) =>
    !(origen == 'engorda' && destino == 'general');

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

String? _required(String? value) =>
    value == null || value.trim().isEmpty ? 'Completa este campo' : null;

abstract class _SavingState<T extends StatefulWidget> extends State<T> {
  final form = GlobalKey<FormState>();
  final _scroll = ScrollController();
  bool saving = false;
  String? error;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> save(Future<void> Function() action) async {
    if (saving || !(form.currentState?.validate() ?? true)) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await action();
      if (mounted) Navigator.of(context).pop(true);
    } catch (cause) {
      if (mounted) {
        setState(() => error = _errorMessage(cause));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scroll.hasClients) return;
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget editor({
    required String title,
    required List<Widget> fields,
    required VoidCallback onSave,
    String label = 'Guardar cambios',
    bool locked = false,
  }) => PopScope(
    canPop: !saving && !locked,
    child: Scaffold(
      appBar: AppTopBar(titleText: title),
      body: SafeArea(
        child: _FarmScroll(
          controller: _scroll,
          children: [
            Form(
              key: form,
              child: AbsorbPointer(
                absorbing: saving || locked,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: fields,
                ),
              ),
            ),
            if (error != null) ...[
              const SizedBox(height: 16),
              StatusBanner(
                title: 'No se pudo guardar',
                description: error,
                tone: StatusBannerTone.error,
              ),
            ],
            const SizedBox(height: 24),
            PrimaryButton(
              label: saving
                  ? 'Guardando…'
                  : error != null
                  ? 'Reintentar guardado'
                  : label,
              isLoading: saving,
              onPressed: onSave,
            ),
          ],
        ),
      ),
    ),
  );
}

class _NameEditor extends StatelessWidget {
  const _NameEditor({
    required this.repo,
    required this.collection,
    required this.title,
    this.item,
    this.suggestion = '',
    this.finca = false,
  });
  final GanaderoRepository repo;
  final String collection;
  final String title;
  final _Record? item;
  final String suggestion;
  final bool finca;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppTopBar(titleText: title),
    body: SafeArea(
      child: _FarmScroll(
        children: [
          _NameForm(
            repo: repo,
            collection: collection,
            item: item,
            suggestion: suggestion,
            finca: finca,
            onSaved: () async {
              Navigator.of(context).pop(true);
            },
          ),
        ],
      ),
    ),
  );
}

class _NameForm extends StatefulWidget {
  const _NameForm({
    required this.repo,
    required this.collection,
    required this.onSaved,
    this.item,
    this.suggestion = '',
    this.finca = false,
  });
  final GanaderoRepository repo;
  final String collection;
  final _Record? item;
  final String suggestion;
  final bool finca;
  final Future<void> Function() onSaved;

  @override
  State<_NameForm> createState() => _NameFormState();
}

class _NameFormState extends State<_NameForm> {
  final _form = GlobalKey<FormState>();
  late final _nameController = TextEditingController(
    text: widget.item == null ? widget.suggestion : _name(widget.item!),
  );
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final body = <String, dynamic>{'nombre': _nameController.text.trim()};
      if (widget.finca) {
        await widget.repo.farmPut('/finca', body);
      } else {
        await widget.repo.farmPost(widget.collection, body);
      }
    } catch (cause) {
      if (mounted) {
        setState(() {
          _error = _errorMessage(cause);
          _saving = false;
        });
      }
      return;
    }
    if (mounted) await widget.onSaved();
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            key: const Key('farm-name'),
            controller: _nameController,
            enabled: !_saving,
            decoration: InputDecoration(
              labelText: widget.finca
                  ? 'Nombre de la finca'
                  : 'Nombre de la tropa',
            ),
            textCapitalization: TextCapitalization.sentences,
            maxLength: 120,
            validator: _required,
          ),
          if (widget.item == null && widget.suggestion.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Text(
              'Nombre recuperado de tu configuración anterior. Puedes cambiarlo.',
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            StatusBanner(
              title: 'No se pudo guardar',
              description: _error,
              tone: StatusBannerTone.error,
            ),
          ],
          const SizedBox(height: 16),
          PrimaryButton(
            label: _saving
                ? 'Guardando…'
                : _error != null
                ? 'Reintentar guardado'
                : widget.item != null
                ? 'Guardar cambios'
                : widget.finca
                ? 'Crear finca'
                : 'Crear tropa',
            isLoading: _saving,
            onPressed: _save,
          ),
        ],
      ),
    ),
  );
}

class PredioEditor extends StatefulWidget {
  const PredioEditor({super.key, required this.repo, required this.item});
  final GanaderoRepository repo;
  final Map<String, dynamic> item;
  @override
  State<PredioEditor> createState() => _PredioEditorState();
}

class _PredioEditorState extends _SavingState<PredioEditor> {
  static const _labels = {
    'nombre': 'Nombre del predio',
    'municipio': 'Municipio',
    'superficie_ha': 'Superficie (ha)',
    'departamento': 'Departamento (opcional)',
    'comunidad': 'Comunidad (opcional)',
    'observaciones': 'Observaciones (opcional)',
  };
  late final _controllers = {
    for (final key in _labels.keys)
      key: TextEditingController(text: (widget.item[key] ?? '').toString()),
  };
  late String _uso = (widget.item['uso'] ?? 'mixto').toString();
  late int _maxTropas = predioMaxTropas(widget.item);

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() => save(() async {
    final body = <String, dynamic>{
      for (final entry in _controllers.entries)
        if (entry.key != 'superficie_ha') entry.key: entry.value.text.trim(),
      'superficie_ha': double.parse(
        _controllers['superficie_ha']!.text.replaceAll(',', '.'),
      ),
      'uso': _uso,
      'max_tropas': _maxTropas,
    };
    await widget.repo.farmPut(_itemPath('/predios', widget.item), body);
  });

  @override
  Widget build(BuildContext context) => editor(
    title: 'Editar predio',
    label: 'Guardar cambios',
    onSave: _save,
    fields: [
      DropdownButtonFormField<int>(
        key: const Key('predio-max-tropas'),
        initialValue: _maxTropas,
        decoration: const InputDecoration(labelText: 'Ocupación autorizada'),
        items: const [
          DropdownMenuItem(value: 1, child: Text('Una tropa')),
          DropdownMenuItem(value: 2, child: Text('Hasta dos tropas')),
        ],
        onChanged: (value) => setState(() => _maxTropas = value ?? 1),
      ),
      for (final entry in _labels.entries) ...[
        TextFormField(
          key: Key('predio-${entry.key}'),
          controller: _controllers[entry.key],
          decoration: InputDecoration(labelText: entry.value),
          maxLines: entry.key == 'observaciones' ? 3 : 1,
          maxLength: entry.key == 'observaciones'
              ? 2000
              : entry.key == 'superficie_ha'
              ? null
              : entry.key == 'nombre'
              ? 120
              : 240,
          textCapitalization: TextCapitalization.sentences,
          keyboardType: entry.key == 'superficie_ha'
              ? const TextInputType.numberWithOptions(decimal: true)
              : TextInputType.text,
          validator: (value) {
            if (entry.key == 'superficie_ha') {
              final area = double.tryParse((value ?? '').replaceAll(',', '.'));
              if (area == null || !area.isFinite || area <= 0) {
                return 'Ingresa una superficie mayor que cero';
              }
              return area > 1000000000
                  ? 'La superficie máxima es de 1000000000 ha'
                  : null;
            }
            return ['nombre', 'municipio'].contains(entry.key)
                ? _required(value)
                : null;
          },
        ),
        const SizedBox(height: 12),
        if (entry.key == 'superficie_ha') ...[
          DropdownButtonFormField<String>(
            initialValue: _uso,
            decoration: const InputDecoration(labelText: 'Uso del predio'),
            items: [
              for (final uso in ['rotacion', 'engorda', 'mixto'])
                DropdownMenuItem(value: uso, child: Text(_usoLabel(uso))),
            ],
            onChanged: (value) => setState(() => _uso = value!),
          ),
          const SizedBox(height: 12),
        ],
      ],
    ],
  );
}

class TropaEditor extends StatefulWidget {
  const TropaEditor({
    super.key,
    required this.repo,
    this.item,
    this.predios = const [],
    this.tropas = const [],
    this.existencias = const [],
  });
  final GanaderoRepository repo;
  final Map<String, dynamic>? item;
  final List<Map<String, dynamic>> predios;
  final List<Map<String, dynamic>> tropas;
  final List<Map<String, dynamic>> existencias;
  @override
  State<TropaEditor> createState() => _TropaEditorState();
}

class _TropaEditorState extends _SavingState<TropaEditor> {
  late final _nameController = TextEditingController(
    text: (widget.item?['nombre'] ?? '').toString(),
  );
  final _quantity = TextEditingController();
  late String _tipo = _tropaTipo(widget.item);
  String _mode = 'inicial';
  String? _destination;
  String? _source;
  _Record? _pending;

  List<_Record> get _origins => widget.existencias.where((row) {
    if ((row['cantidad'] as num? ?? 0) <= 0) return false;
    final plots = widget.predios.where(
      (p) => _id(p) == row['predio_id'] && p['archivado'] != true,
    );
    final herds = widget.tropas.where((t) => _id(t) == row['tropa_id']);
    return plots.isNotEmpty &&
        herds.isNotEmpty &&
        _transferTypeAllowed(_tropaTipo(herds.first), _tipo);
  }).toList();
  String _sourceKey(_Record row) => '${row['predio_id']}|${row['tropa_id']}';
  _Record? get _origin {
    final rows = _origins.where((row) => _sourceKey(row) == _source);
    return rows.isEmpty ? null : rows.first;
  }

  List<_Record> get _destinations => widget.predios
      .where(
        (plot) =>
            plot['archivado'] != true &&
            _plotAccepts(plot, _tipo) &&
            (_mode != 'traslado' || _id(plot) != _origin?['predio_id']) &&
            predioPuedeRecibir(plot, widget.existencias, '__nueva_tropa__'),
      )
      .toList();
  int get _available => (_origin?['cantidad'] as num? ?? 0).toInt();
  bool get _fullTransfer {
    if (_mode != 'traslado' || _origin == null) return false;
    final plot = widget.predios.firstWhere(
      (p) => _id(p) == _origin!['predio_id'],
    );
    final herd = widget.tropas.firstWhere(
      (t) => _id(t) == _origin!['tropa_id'],
    );
    return predioMaxTropas(plot) == 1 &&
        !(_tropaTipo(herd) == 'general' && _tipo == 'engorda');
  }

  String _label(List<_Record> items, dynamic id) =>
      items.where((item) => _id(item) == id).map(_name).firstOrNull ??
      id.toString();

  void _normalize() {
    if (!_origins.any((row) => _sourceKey(row) == _source)) _source = null;
    if (!_destinations.any((plot) => _id(plot) == _destination)) {
      _destination = null;
    }
    _quantity.text = _fullTransfer ? '$_available' : '';
  }

  @override
  void dispose() {
    _nameController.dispose();
    _quantity.dispose();
    super.dispose();
  }

  Future<void> _save() => save(() async {
    if (widget.item != null) {
      await widget.repo.farmPut(_itemPath('/tropas', widget.item!), {
        'nombre': _nameController.text.trim(),
        'tipo': _tipo,
      });
      return;
    }
    _pending ??= {
      'request_id': newRequestId(),
      'nombre': _nameController.text.trim(),
      'tipo': _tipo,
      'ganado': {
        'predio_id': _destination,
        'cantidad': int.parse(_quantity.text.trim(), radix: 10),
        if (_mode == 'traslado') ...{
          'origen_predio_id': _origin!['predio_id'],
          'origen_tropa_id': _origin!['tropa_id'],
        },
      },
    };
    try {
      await widget.repo.farmPost('/tropas', Map.of(_pending!));
    } on ApiException catch (cause) {
      if ([400, 401, 403, 404, 409, 422].contains(cause.statusCode)) {
        _pending = null;
      }
      rethrow;
    }
  });

  @override
  Widget build(BuildContext context) => editor(
    title: widget.item == null ? 'Nueva tropa' : 'Editar tropa',
    label: widget.item == null
        ? 'Crear tropa y asignar ganado'
        : 'Guardar cambios',
    locked: _pending != null,
    onSave: _save,
    fields: [
      if (_pending != null)
        const StatusBanner(
          title: 'Registro pendiente de confirmación',
          description:
              'Reintenta con los mismos datos para evitar duplicar ganado.',
        ),
      TextFormField(
        key: const Key('herd-name'),
        controller: _nameController,
        decoration: const InputDecoration(labelText: 'Nombre de la tropa'),
        maxLength: 120,
        textCapitalization: TextCapitalization.sentences,
        validator: _required,
      ),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        key: const Key('herd-type'),
        initialValue: _tipo,
        decoration: const InputDecoration(labelText: 'Tipo de ganado'),
        items: const [
          DropdownMenuItem(value: 'general', child: Text('Tropa general')),
          DropdownMenuItem(value: 'engorda', child: Text('Engorda')),
        ],
        onChanged: (value) => setState(() {
          _tipo = value ?? 'general';
          _normalize();
        }),
      ),
      const SizedBox(height: 12),
      if (widget.item == null) ...[
        DropdownButtonFormField<String>(
          key: const Key('herd-entry-mode'),
          initialValue: _mode,
          decoration: const InputDecoration(labelText: 'Origen del ganado'),
          items: const [
            DropdownMenuItem(
              value: 'inicial',
              child: Text('Ganado no registrado'),
            ),
            DropdownMenuItem(
              value: 'traslado',
              child: Text('Ganado ya registrado'),
            ),
          ],
          onChanged: (value) => setState(() {
            _mode = value ?? 'inicial';
            _normalize();
          }),
        ),
        const SizedBox(height: 8),
        Text(
          _mode == 'traslado'
              ? 'Se descontará del origen. El total de la finca se conserva.'
              : 'Declara solo animales que no estén en otra tropa registrada. El total de la finca aumentará.',
        ),
        const SizedBox(height: 12),
        if (_mode == 'traslado') ...[
          DropdownButtonFormField<String>(
            key: ValueKey('herd-origin-$_tipo-$_source'),
            initialValue: _source,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Tropa y predio de origen',
            ),
            items: [
              for (final row in _origins)
                DropdownMenuItem(
                  value: _sourceKey(row),
                  child: Text(
                    '${_label(widget.tropas, row['tropa_id'])} · ${_label(widget.predios, row['predio_id'])}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() {
              _source = value;
              _normalize();
            }),
            validator: (value) => value == null
                ? 'Selecciona una tropa con ganado disponible'
                : null,
          ),
          const SizedBox(height: 12),
        ],
        DropdownButtonFormField<String>(
          key: ValueKey(
            'herd-destination-$_tipo-$_mode-$_source-$_destination',
          ),
          initialValue: _destination,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Predio de asignación'),
          items: [
            for (final plot in _destinations)
              DropdownMenuItem(
                value: _id(plot),
                child: Text(_name(plot), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (value) => setState(() => _destination = value),
          validator: (value) => value == null
              ? 'Selecciona un predio compatible con cupo disponible'
              : null,
        ),
        if (_destinations.isEmpty)
          const Text(
            'No hay un predio compatible con cupo libre. Revisa el uso y la ocupación autorizada del predio.',
          ),
        const SizedBox(height: 12),
        TextFormField(
          key: const Key('herd-quantity'),
          controller: _quantity,
          readOnly: _fullTransfer,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: 'Cantidad de bovinos',
            helperText: _mode == 'traslado'
                ? 'Disponible: $_available cabezas'
                : 'Cantidad inicial, mayor que cero',
          ),
          validator: (value) {
            final amount = int.tryParse((value ?? '').trim(), radix: 10);
            if (amount == null || amount <= 0) {
              return 'Ingresa una cantidad entera mayor que cero';
            }
            if (amount > 1000000) return 'El límite es de 1000000 cabezas';
            if (_mode == 'traslado' && amount > _available) {
              return 'Solo hay $_available cabezas disponibles';
            }
            if (_fullTransfer && amount != _available) {
              return 'Este origen exige trasladar toda su existencia local';
            }
            return null;
          },
        ),
      ] else
        const Text(
          'Las cantidades se modifican mediante movimientos, no al editar el nombre o tipo de la tropa.',
        ),
      const SizedBox(height: 12),
      const Text(
        'Rotación admite tropa general; engorda admite engorda; mixto admite ambas. Los cupos se cuentan por tropas con saldo positivo.',
        style: TextStyle(color: AppColors.muted),
      ),
    ],
  );
}

class _MovementEditor extends StatefulWidget {
  const _MovementEditor({
    required this.repo,
    required this.data,
    required this.predio,
  });
  final GanaderoRepository repo;
  final _FarmData data;
  final _Record predio;
  @override
  State<_MovementEditor> createState() => _MovementEditorState();
}

class _MovementEditorState extends _SavingState<_MovementEditor> {
  late String _type;
  late final String _predio;
  late String _tropa;
  String? _destino;
  String? _destTropa;
  final _quantity = TextEditingController();
  final _reason = TextEditingController();
  _Record? _pending;

  @override
  void initState() {
    super.initState();
    _predio = _id(widget.predio);
    _type = 'inicial';
    final compatible = _compatibleTropas(_predio);
    _tropa = compatible.isEmpty ? '' : _id(compatible.first);
    if (_tropa.isEmpty && widget.data.quantity(predio: _predio) > 0) {
      _type = 'venta';
      _tropa = _id(_sourceTropas(_predio).first);
    } else if (_hasBalance(_predio, _tropa)) {
      _type = _sourceType == 'engorda' ? 'venta' : 'compra';
    }
    _destTropa = _tropa.isEmpty ? null : _tropa;
    _normalizeSourceTropa();
  }

  @override
  void dispose() {
    _quantity.dispose();
    _reason.dispose();
    super.dispose();
  }

  _Record? _plot(String? id) {
    if (id == null) return null;
    for (final item in widget.data.predios) {
      if (_id(item) == id) return item;
    }
    return null;
  }

  _Record? _tropaById(String? id) {
    if (id == null) return null;
    for (final item in widget.data.tropas) {
      if (_id(item) == id) return item;
    }
    return null;
  }

  List<_Record> _compatibleTropas(String predioId) {
    final plot = _plot(predioId);
    if (plot == null) return const [];
    return widget.data.tropas
        .where(
          (item) =>
              _plotAccepts(plot, _tropaTipo(item)) &&
              predioPuedeRecibir(plot, widget.data.stock, _id(item)),
        )
        .toList();
  }

  bool get _outgoingMovement => ['venta', 'baja', 'traslado'].contains(_type);

  List<_Record> _sourceTropas(String predioId) {
    final compatible = _compatibleTropas(predioId);
    if (_outgoingMovement) {
      return widget.data.tropas
          .where(
            (item) =>
                widget.data.quantity(predio: predioId, tropa: _id(item)) > 0,
          )
          .toList();
    }
    if (_type == 'correccion') {
      final ids = compatible.map(_id).toSet();
      return widget.data.tropas.where((item) {
        final id = _id(item);
        return ids.contains(id) ||
            widget.data.quantity(predio: predioId, tropa: id) > 0;
      }).toList();
    }
    return compatible.where((item) {
      if (['compra', 'nacimiento'].contains(_type)) {
        return _tropaTipo(item) == 'general';
      }
      if (_type == 'inicial') return !_hasBalance(predioId, _id(item));
      return true;
    }).toList();
  }

  bool _hasBalance(String predioId, String tropaId) => widget.data.stock.any(
    (row) =>
        row['predio_id'].toString() == predioId &&
        row['tropa_id'].toString() == tropaId,
  );

  bool get _initialized => _tropa.isNotEmpty && _hasBalance(_predio, _tropa);
  bool get _outgoing => ['venta', 'baja', 'traslado'].contains(_type);
  int get _available =>
      _tropa.isEmpty ? 0 : widget.data.quantity(predio: _predio, tropa: _tropa);
  bool get _fullTransfer =>
      _type == 'traslado' &&
      predioMaxTropas(_plot(_predio)) == 1 &&
      !_toEngorda;
  bool get _toEngorda =>
      _sourceType == 'general' &&
      _destTropa != null &&
      _tropaTipo(_tropaById(_destTropa)) == 'engorda';
  void _resetQuantity() {
    _quantity.text = _fullTransfer && _available > 0 ? '$_available' : '';
  }

  String get _sourceType => _tropaTipo(_tropaById(_tropa));

  List<_Record> _destinationTropas() => widget.data.tropas.where((item) {
    final type = _tropaTipo(item);
    if (!_transferTypeAllowed(_sourceType, type)) return false;
    return _destinationsFor(_id(item)).isNotEmpty;
  }).toList();

  List<_Record> _destinationsFor(String? tropaId) {
    if (tropaId == null) return const [];
    final plotTipo = _tropaTipo(_tropaById(tropaId));
    return widget.data.active
        .where(
          (item) =>
              _id(item) != _predio &&
              _plotAccepts(item, plotTipo) &&
              predioPuedeRecibir(item, widget.data.stock, tropaId),
        )
        .toList();
  }

  void _normalizeSourceTropa() {
    final source = _sourceTropas(_predio);
    if (!source.any((item) => _id(item) == _tropa)) {
      _tropa = source.isEmpty ? '' : _id(source.first);
      _destTropa = _tropa.isEmpty ? null : _tropa;
    }
    _normalizeDestination();
  }

  void _normalizeDestination() {
    final destinationTropas = _destinationTropas();
    if (_destTropa == null ||
        !destinationTropas.any((item) => _id(item) == _destTropa)) {
      _destTropa = destinationTropas.isEmpty
          ? null
          : _id(destinationTropas.first);
      _destino = null;
    }
    if (!_destinationsFor(_destTropa).any((item) => _id(item) == _destino)) {
      _destino = null;
    }
  }

  void _setSourceTropa(String value) {
    if (_destTropa == _tropa) _destTropa = value;
    _tropa = value;
    _normalizeDestination();
    _resetQuantity();
  }

  void _setDestinationTropa(String value) {
    _destTropa = value;
    if (!_destinationsFor(value).any((item) => _id(item) == _destino)) {
      _destino = null;
    }
    _resetQuantity();
  }

  Future<void> _save() => save(() async {
    if (_tropa.isEmpty) {
      throw Exception(
        'No hay una tropa compatible con el uso de este predio. '
        'Revisa también la ocupación autorizada: puede no haber cupos libres.',
      );
    }
    if (_type == 'traslado' && _destTropa == null) {
      throw Exception('Selecciona la tropa de destino.');
    }
    _pending ??= {
      'request_id': newRequestId(),
      'tipo': _type,
      'predio_id': _predio,
      'tropa_id': _tropa,
      if (_type == 'traslado') 'destino_id': _destino,
      if (_type == 'traslado' && _destTropa != null && _destTropa != _tropa)
        'tropa_destino_id': _destTropa,
      'cantidad': int.parse(_quantity.text.trim(), radix: 10),
      'motivo': _reason.text.trim(),
    };
    try {
      await widget.repo.farmPost('/movimientos', Map.of(_pending!));
    } on ApiException catch (error) {
      // Estas respuestas rechazan la operación antes de confirmarla. Un
      // timeout o un 5xx conserva el identificador para confirmar sin duplicar.
      if ([400, 401, 403, 404, 409, 422].contains(error.statusCode)) {
        _pending = null;
      }
      rethrow;
    }
  });

  @override
  Widget build(BuildContext context) {
    final sourceTropas = _sourceTropas(_predio);
    final destinationTropas = _type == 'traslado'
        ? _destinationTropas()
        : const <_Record>[];
    final destinations = _type == 'traslado'
        ? _destinationsFor(_destTropa)
        : const <_Record>[];
    final parsed = int.tryParse(_quantity.text.trim(), radix: 10);
    final after = parsed == null || _tropa.isEmpty
        ? null
        : _available + (_outgoing ? -parsed : parsed);
    final destinationAfter =
        parsed == null || _destTropa == null || _destino == null
        ? null
        : widget.data.quantity(predio: _destino, tropa: _destTropa) + parsed;
    return editor(
      title: 'Registrar movimiento',
      label: 'Confirmar movimiento',
      onSave: _save,
      locked: _pending != null,
      fields: [
        if (_pending != null) ...[
          const StatusBanner(
            title: 'Movimiento pendiente de confirmación',
            description:
                'Reintenta con los mismos datos para evitar un registro duplicado.',
          ),
          const SizedBox(height: 16),
        ],
        DropdownButtonFormField<String>(
          key: const Key('movement-type'),
          initialValue: _type,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Tipo de movimiento'),
          items: [
            for (final type in [
              'inicial',
              'traslado',
              'compra',
              'venta',
              'nacimiento',
              'baja',
              'correccion',
            ])
              if (!['compra', 'nacimiento'].contains(type) ||
                  (_sourceType != 'engorda' &&
                      widget.predio['uso'] != 'engorda'))
                DropdownMenuItem(
                  value: type,
                  enabled:
                      type != 'inicial' ||
                      _compatibleTropas(
                        _predio,
                      ).any((item) => !_hasBalance(_predio, _id(item))),
                  child: Text(_typeLabel(type)),
                ),
          ],
          onChanged: (value) => setState(() {
            _type = value!;
            _normalizeSourceTropa();
            _resetQuantity();
          }),
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<String>(
          key: const Key('movement-tropa'),
          initialValue: _tropa.isEmpty ? null : _tropa,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: _type == 'traslado' ? 'Tropa de origen' : 'Tropa',
          ),
          items: [
            for (final item in sourceTropas)
              DropdownMenuItem(
                value: _id(item),
                child: Text(
                  '${_name(item)} · ${_tropaTipoLabel(_tropaTipo(item))}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (value) => setState(() {
            if (value != null) _setSourceTropa(value);
          }),
          validator: (value) => value == null || value.isEmpty
              ? 'Selecciona una tropa compatible'
              : null,
        ),
        if (sourceTropas.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _outgoingMovement
                  ? 'No hay existencias de tropas en este predio para este movimiento.'
                  : 'No hay tropas compatibles con este predio. Cambia el uso del '
                        'predio o revisa su ocupación autorizada y el tipo de tropa.',
              style: const TextStyle(color: AppColors.warning),
            ),
          ),
        const SizedBox(height: 16),
        TextFormField(
          key: const Key('movement-predio'),
          initialValue: _name(widget.predio),
          readOnly: true,
          decoration: InputDecoration(
            labelText: _type == 'traslado' ? 'Predio de origen' : 'Predio',
            suffixIcon: const Icon(Icons.lock_outline_rounded),
            helperText: 'Fijado desde el predio seleccionado.',
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Disponible en este predio y tropa: $_available cabezas',
          key: const Key('movement-available'),
        ),
        if (_type == 'traslado') ...[
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            key: const Key('movement-dest-tropa'),
            initialValue: _destTropa,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Tropa de destino'),
            items: [
              for (final item in destinationTropas)
                DropdownMenuItem(
                  value: _id(item),
                  child: Text(
                    '${_name(item)} · ${_tropaTipoLabel(_tropaTipo(item))}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() {
              if (value != null) _setDestinationTropa(value);
            }),
            validator: (value) =>
                value == null ? 'Selecciona la tropa de destino' : null,
          ),
          if (destinationTropas.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'No hay tropas con un destino compatible y cupos disponibles. '
                'Una tropa de engorda no puede pasar a una tropa general.',
                style: TextStyle(color: AppColors.warning),
              ),
            ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            key: ValueKey('movement-destino-$_predio-$_destTropa'),
            initialValue: _destino,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Predio de destino'),
            items: [
              for (final item in destinations)
                DropdownMenuItem(
                  value: _id(item),
                  child: Text(
                    _name(item),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() {
              _destino = value;
              _resetQuantity();
            }),
            validator: (value) => value == null || value == _predio
                ? 'Selecciona un destino compatible'
                : null,
          ),
          if (destinations.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'No hay predios compatibles con el tipo de la tropa de destino. '
                'Comprueba también los cupos disponibles. '
                'Un predio de engorda solo acepta engorda; uno de rotación solo '
                'acepta tropa general; el mixto acepta ambas.',
                style: TextStyle(color: AppColors.warning),
              ),
            ),
        ],
        const SizedBox(height: 16),
        TextFormField(
          key: const Key('movement-quantity'),
          controller: _quantity,
          readOnly: _fullTransfer,
          decoration: InputDecoration(
            labelText: _type == 'correccion'
                ? 'Ajuste de cabezas (+ / −)'
                : 'Cantidad de cabezas',
          ),
          keyboardType: TextInputType.numberWithOptions(
            signed: _type == 'correccion',
          ),
          onChanged: (_) => setState(() {}),
          validator: (value) {
            final amount = int.tryParse((value ?? '').trim(), radix: 10);
            if (amount == null ||
                (_type == 'correccion' ? amount == 0 : amount <= 0)) {
              return _type == 'correccion'
                  ? 'Ingresa un ajuste entero distinto de cero'
                  : 'Ingresa una cantidad entera mayor que cero';
            }
            if ((_outgoing && amount > _available) ||
                (_type == 'correccion' && _available + amount < 0)) {
              return 'La cantidad supera las $_available cabezas disponibles';
            }
            if (amount.abs() > 1000000) {
              return 'El límite por movimiento es de 1000000 cabezas';
            }
            if ((_available + (_outgoing ? -amount : amount)) > 1000000 ||
                (_type == 'traslado' &&
                    _destino != null &&
                    widget.data.quantity(predio: _destino, tropa: _destTropa) +
                            amount >
                        1000000)) {
              return 'El saldo resultante no puede superar 1000000 cabezas';
            }
            if (_fullTransfer && amount != _available) {
              return 'Debes trasladar las $_available cabezas de esta tropa en el predio.';
            }
            if (amount > 0 &&
                !_outgoing &&
                !_compatibleTropas(_predio).any((t) => _id(t) == _tropa)) {
              return 'El predio no admite este ingreso por tipo de tropa o por ocupación.';
            }
            if (_type == 'inicial' && _initialized) {
              return 'Esta existencia ya fue inicializada';
            }
            return null;
          },
        ),
        if (_type == 'traslado')
          TextButton.icon(
            onPressed: _available == 0
                ? null
                : () => setState(() => _quantity.text = '$_available'),
            icon: const Icon(Icons.select_all_rounded),
            label: Text('Trasladar todo ($_available)'),
          ),
        if (_fullTransfer)
          const Text(
            'Este predio admite una tropa: se traslada toda su existencia local. Si vendiste una parte, registra primero esa venta.',
          ),
        if (_type == 'traslado' && _toEngorda)
          const Text(
            'Selecciona cuántos animales pasan a engorda. El resto permanece en la tropa general del origen.',
          ),
        if (_sourceType == 'engorda') ...[
          const SizedBox(height: 8),
          const Text(
            'Engorda no admite compras ni nacimientos. Para agregar animales, trasládalos desde una tropa general.',
          ),
        ],
        if (_type == 'correccion') ...[
          const SizedBox(height: 8),
          const Text(
            'Usa un valor positivo para agregar y negativo para descontar. Explica el motivo.',
          ),
        ],
        const SizedBox(height: 16),
        TextFormField(
          key: const Key('movement-reason'),
          controller: _reason,
          maxLines: 3,
          maxLength: 1000,
          decoration: InputDecoration(
            labelText: ['baja', 'correccion'].contains(_type)
                ? 'Motivo'
                : 'Motivo (opcional)',
          ),
          validator: (value) =>
              ['baja', 'correccion'].contains(_type) ? _required(value) : null,
        ),
        if (after != null && after >= 0) ...[
          const SizedBox(height: 16),
          StatusBanner(
            title:
                'Saldo resultante en ${widget.data.label(widget.data.predios, _predio)}: $after cabezas',
            description:
                _type == 'traslado' &&
                    _destino != null &&
                    _destTropa != null &&
                    destinationAfter != null
                ? 'Destino ${widget.data.label(widget.data.predios, _destino)} '
                      '(${widget.data.label(widget.data.tropas, _destTropa)}): '
                      '$destinationAfter cabezas.'
                : 'El saldo se actualizará cuando el servidor confirme el movimiento.',
          ),
        ],
      ],
    );
  }
}

class _ConfirmAction extends StatefulWidget {
  const _ConfirmAction({
    required this.title,
    required this.description,
    required this.label,
    required this.action,
  });
  final String title;
  final String description;
  final String label;
  final Future<void> Function() action;
  @override
  State<_ConfirmAction> createState() => _ConfirmActionState();
}

class _ConfirmActionState extends _SavingState<_ConfirmAction> {
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.description),
            if (error != null) ...[
              const SizedBox(height: 12),
              StatusBanner(
                title: 'No se pudo completar',
                description: error,
                tone: StatusBannerTone.error,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: saving ? null : () => save(widget.action),
          child: Text(
            saving
                ? 'Guardando…'
                : error != null
                ? 'Reintentar'
                : widget.label,
          ),
        ),
      ],
    ),
  );
}
