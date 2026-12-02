import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/theme/app_colors.dart';
import '../../data/repositories/ganadero_repository.dart';

class CountScopeSelector extends StatefulWidget {
  const CountScopeSelector({
    super.key,
    required this.locked,
    required this.hasResult,
    this.onExpectedChanged,
  });
  final bool locked;
  final bool hasResult;
  final ValueChanged<int?>? onExpectedChanged;
  @override
  State<CountScopeSelector> createState() => _CountScopeSelectorState();
}

class _CountScopeSelectorState extends State<CountScopeSelector> {
  List<Map<String, dynamic>> _tropas = [];
  bool _loading = true;
  bool _expectedLoading = false;
  int? _expected;
  String? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  bool _current(
    int request,
    GanaderoRepository repo,
    String? predio,
    int generation,
  ) =>
      mounted &&
      request == _request &&
      repo.selectedPredio?['id'] == predio &&
      repo.contextGeneration == generation;

  Future<void> _refresh() async {
    final request = ++_request;
    final repo = context.read<GanaderoRepository>();
    final predio = repo.selectedPredio?['id']?.toString();
    final generation = repo.contextGeneration;
    setState(() {
      _loading = true;
      _expected = null;
      _expectedLoading = false;
      _error = null;
    });
    widget.onExpectedChanged?.call(null);
    try {
      if (predio == null) {
        throw Exception('Selecciona un predio desde Mi finca.');
      }
      final tropas = await repo.tropasAsignadasAlPredio(predio);
      if (!_current(request, repo, predio, generation)) return;
      if (!widget.locked &&
          !widget.hasResult &&
          !tropas.any((tropa) => tropa['id'] == repo.selectedTropaId)) {
        repo.selectedTropaId = null;
      }
      setState(() {
        _tropas = tropas;
        _loading = false;
      });
      if (tropas.isEmpty) {
        widget.onExpectedChanged?.call(null);
        return;
      }
      await _loadExpected();
    } catch (error) {
      if (!_current(request, repo, predio, generation)) return;
      setState(() {
        _loading = false;
        _error = error.toString().replaceFirst('Exception: ', '');
      });
      widget.onExpectedChanged?.call(null);
    }
  }

  Future<void> _loadExpected() async {
    final request = ++_request;
    final repo = context.read<GanaderoRepository>();
    final predio = repo.selectedPredio?['id']?.toString();
    final tropa = repo.selectedTropaId;
    final generation = repo.contextGeneration;
    setState(() {
      _expectedLoading = true;
      _expected = null;
      _error = null;
    });
    widget.onExpectedChanged?.call(null);
    try {
      if (predio == null) {
        throw Exception('Selecciona un predio desde Mi finca.');
      }
      final response = await repo.contextoConteo(
        predioId: predio,
        tropaId: tropa,
      );
      if (!_current(request, repo, predio, generation)) return;
      final quantity = response['cantidad_esperada'];
      if (response['predio_id'] != predio ||
          response['tropa_id'] != tropa ||
          quantity is! num ||
          !quantity.isFinite ||
          quantity != quantity.roundToDouble() ||
          quantity < 0) {
        throw const FormatException(
          'No se pudo confirmar la cantidad del predio seleccionado.',
        );
      }
      setState(() => _expected = quantity.toInt());
      widget.onExpectedChanged?.call(_expected);
    } catch (error) {
      if (!_current(request, repo, predio, generation)) return;
      setState(() => _error = error.toString().replaceFirst('Exception: ', ''));
      widget.onExpectedChanged?.call(null);
    } finally {
      if (_current(request, repo, predio, generation)) {
        setState(() => _expectedLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final repo = context.read<GanaderoRepository>();
    final selected = repo.selectedTropaId;
    final selectedAvailable =
        selected == null || _tropas.any((tropa) => tropa['id'] == selected);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '${repo.selectedPredio?['nombre'] ?? 'Selecciona un predio'}',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 12),
        if (_loading)
          const LinearProgressIndicator(
            semanticsLabel: 'Comprobando tropas del predio',
          )
        else ...[
          if (!widget.hasResult && _tropas.isNotEmpty)
            if (widget.locked && !selectedAvailable)
              const Text('Se conserva la tropa de la sesión en curso.')
            else
              DropdownButtonFormField<String>(
                key: ValueKey(
                  'count-herd-${repo.selectedPredio?['id']}-$selected',
                ),
                initialValue: selectedAvailable ? selected ?? '' : '',
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Ganado que se contará',
                ),
                items: [
                  const DropdownMenuItem(
                    value: '',
                    child: Text('Todo el predio'),
                  ),
                  for (final tropa in _tropas)
                    DropdownMenuItem(
                      value: tropa['id'].toString(),
                      child: Text(
                        '${tropa['nombre']} · ${tropa['tipo'] == 'engorda' ? 'Engorda' : 'General'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: widget.locked
                    ? null
                    : (value) {
                        repo.selectedTropaId = value == '' ? null : value;
                        _loadExpected();
                      },
              ),
          if (_error == null && _tropas.isEmpty)
            const Text(
              'Este predio no tiene tropas compatibles con ganado asignado. Registra o traslada ganado antes de contar.',
              key: Key('count-no-herds'),
              style: TextStyle(color: AppColors.warning),
            ),
          if (_expectedLoading)
            const LinearProgressIndicator(
              semanticsLabel: 'Calculando cantidad declarada',
            ),
          if (_error != null) ...[
            Text(_error!, style: const TextStyle(color: AppColors.warning)),
            TextButton(
              onPressed: widget.locked ? null : _refresh,
              child: const Text('Reintentar inventario'),
            ),
          ],
          if (!widget.hasResult && _expected != null) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _expected! > 0
                    ? AppColors.primaryLight
                    : AppColors.warningBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _expected! > 0 ? AppColors.primary : AppColors.warning,
                ),
              ),
              child: Text(
                _expected! > 0
                    ? 'Cantidad declarada para este conteo: $_expected cabezas'
                    : 'No hay existencias declaradas para este alcance. Registra el ganado antes de contar.',
                key: const Key('count-expected-preview'),
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: _expected! > 0
                      ? AppColors.textPrimary
                      : AppColors.warning,
                ),
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'La cantidad declarada la calcula el servidor con el inventario vigente.',
              style: TextStyle(color: AppColors.muted),
            ),
          ],
        ],
        if (widget.hasResult) ...[
          const SizedBox(height: 16),
          TextFormField(
            key: const Key('count-final-notes'),
            initialValue: repo.observacionesFinales,
            maxLength: 1000,
            maxLines: 2,
            enabled: !widget.locked,
            decoration: const InputDecoration(
              labelText: 'Observaciones del conteo',
            ),
            onChanged: (value) => repo.observacionesFinales = value,
          ),
        ],
        const SizedBox(height: 16),
      ],
    );
  }
}
