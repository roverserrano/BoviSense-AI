import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../viewmodels/ganadero_view_model.dart';

class HistoryFilters extends StatefulWidget {
  const HistoryFilters({super.key});
  @override
  State<HistoryFilters> createState() => _HistoryFiltersState();
}

class _HistoryFiltersState extends State<HistoryFilters> {
  List<Map<String, dynamic>> _tropas = [];
  bool _loading = true;
  String? _error;
  int _request = 0;
  @override
  void initState() {
    super.initState();
    _loadTropas();
  }

  Future<void> _loadTropas() async {
    final request = ++_request;
    final repo = context.read<GanaderoRepository>();
    final predio = repo.selectedPredio?['id']?.toString();
    final generation = repo.contextGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      List<Map<String, dynamic>> items;
      if (predio == null) {
        final response = await repo.farmGet('/tropas');
        final raw = response['tropas'];
        if (raw is! List || raw.any((item) => item is! Map)) {
          throw const FormatException('Respuesta de tropas incompleta.');
        }
        items = raw
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList();
      } else {
        items = await repo.tropasAsignadasAlPredio(predio);
      }
      if (!mounted ||
          request != _request ||
          repo.contextGeneration != generation ||
          repo.selectedPredio?['id'] != predio) {
        return;
      }
      final reset =
          repo.historialTropaId != null &&
          !items.any((item) => item['id'] == repo.historialTropaId);
      if (reset) {
        repo.historialTropaId = null;
        repo.conteosCursor = null;
      }
      setState(() {
        _tropas = items;
        _loading = false;
      });
      if (reset) await context.read<GanaderoViewModel>().loadHistorial();
    } catch (_) {
      if (!mounted ||
          request != _request ||
          repo.contextGeneration != generation ||
          repo.selectedPredio?['id'] != predio) {
        return;
      }
      setState(() {
        _loading = false;
        _error = 'No se pudieron cargar las tropas del filtro.';
      });
    }
  }

  Future<void> _dates() async {
    if (context.read<GanaderoViewModel>().isLoadingHistorial) return;
    final range = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 1)),
    );
    if (range == null || !mounted) return;
    final repo = context.read<GanaderoRepository>();
    repo.historialDesde = range.start.toIso8601String().split('T').first;
    repo.historialHasta = range.end.toIso8601String().split('T').first;
    setState(() {});
    await context.read<GanaderoViewModel>().loadHistorial();
  }

  @override
  Widget build(BuildContext context) {
    final repo = context.read<GanaderoRepository>();
    final busy = context.watch<GanaderoViewModel>().isLoadingHistorial;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loading)
          const LinearProgressIndicator(
            semanticsLabel: 'Cargando filtros del historial',
          )
        else if (_error != null)
          TextButton(onPressed: _loadTropas, child: Text('$_error Reintentar'))
        else ...[
          DropdownButtonFormField<String>(
            key: ValueKey(
              'history-herd-${repo.selectedPredio?['id']}-${repo.historialTropaId}',
            ),
            initialValue: repo.historialTropaId ?? '',
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Filtrar por tropa'),
            items: [
              const DropdownMenuItem(
                value: '',
                child: Text('Todas las sesiones'),
              ),
              ..._tropas.map(
                (t) => DropdownMenuItem(
                  value: t['id'].toString(),
                  child: Text(
                    t['nombre'].toString(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
            onChanged: busy
                ? null
                : (value) {
                    if (value == null) return;
                    repo.historialTropaId = value == '' ? null : value;
                    repo.conteosCursor = null;
                    setState(() {});
                    context.read<GanaderoViewModel>().loadHistorial();
                  },
          ),
          if (_tropas.isEmpty && repo.selectedPredio != null)
            const Text(
              'Sin tropas asignadas actualmente. Todas las sesiones conserva el historial del predio.',
            ),
        ],
        Wrap(
          spacing: 12,
          children: [
            TextButton.icon(
              onPressed: busy ? null : _dates,
              icon: const Icon(Icons.date_range),
              label: Text(
                repo.historialDesde == null
                    ? 'Filtrar por fechas'
                    : '${repo.historialDesde} a ${repo.historialHasta}',
              ),
            ),
            if (repo.historialDesde != null)
              TextButton(
                onPressed: busy
                    ? null
                    : () {
                        repo.historialDesde = repo.historialHasta = null;
                        setState(() {});
                        context.read<GanaderoViewModel>().loadHistorial();
                      },
                child: const Text('Quitar fechas'),
              ),
          ],
        ),
      ],
    );
  }
}
