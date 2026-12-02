import 'package:flutter/material.dart';
import '../../core/utils/predio_occupancy.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/request_id.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../data/services/api_client.dart';
import '../common/bovisense_ui.dart';
import 'predio_photos.dart';

typedef _Record = Map<String, dynamic>;

String _id(_Record item) => item['id'].toString();
String _name(_Record item) => (item['nombre'] ?? '').toString();
String _message(Object error) {
  if (error is ApiException) return error.message;
  final message = error.toString().replaceFirst('Exception: ', '').trim();
  if (message.isNotEmpty && message != 'Exception') return message;
  return 'No se pudo completar la operación. Revisa tu conexión y reintenta.';
}

String _usoLabel(String uso) => switch (uso) {
  'rotacion' => 'Rotación',
  'engorda' => 'Engorda',
  'mixto' => 'Mixto',
  _ => uso,
};

/// Registro guiado de finca, predio, datos complementarios, ganado inicial o
/// movimiento de ingreso/traslado y fotografías. Cada paso se guarda contra el
/// backend antes de avanzar; un fallo no borra lo ya registrado.
class FarmSetupFlow extends StatefulWidget {
  const FarmSetupFlow({
    super.key,
    required this.repo,
    this.hasFarm = false,
    this.initialFarmName = '',
    this.predios = const [],
    this.tropas = const [],
    this.existencias = const [],
  });

  final GanaderoRepository repo;
  final bool hasFarm;
  final String initialFarmName;
  final List<Map<String, dynamic>> predios;
  final List<Map<String, dynamic>> tropas;
  final List<Map<String, dynamic>> existencias;

  @override
  State<FarmSetupFlow> createState() => _FarmSetupFlowState();
}

class _FarmSetupFlowState extends State<FarmSetupFlow> {
  final _form = GlobalKey<FormState>();
  final _farmName = TextEditingController();
  final _plotName = TextEditingController();
  final _municipio = TextEditingController();
  final _superficie = TextEditingController();
  final _departamento = TextEditingController();
  final _comunidad = TextEditingController();
  final _referencia = TextEditingController();
  final _latitud = TextEditingController();
  final _longitud = TextEditingController();
  final _observaciones = TextEditingController();
  final _newHerdName = TextEditingController();
  final _quantity = TextEditingController();

  String _uso = 'rotacion';
  int _maxTropas = 1;
  String _herdType = 'general';
  String? _incomingTropaId;
  String? _transferTropaId;
  String? _originPredioId;
  String _herdChoice = 'skip';
  String? _predioId;
  String? _newHerdId;
  Map<String, dynamic>? _pendingMovement;
  bool _saving = false;
  bool _herdCommitted = false;
  String? _error;
  late int _step;

  List<String> get _steps => widget.hasFarm
      ? const ['Predio', 'Detalles', 'Ganado', 'Fotos']
      : const ['Finca', 'Predio', 'Detalles', 'Ganado', 'Fotos'];

  List<Map<String, dynamic>> get _activePredios =>
      widget.predios.where((item) => item['archivado'] != true).toList();

  bool _acceptsUso(String uso, String tipo) {
    if (uso == 'mixto') return true;
    return (uso == 'engorda' && tipo == 'engorda') ||
        (uso == 'rotacion' && tipo == 'general');
  }

  bool _newPlotAccepts(String tipo) => _acceptsUso(_uso, tipo);

  String _tipoDeTropa(Map<String, dynamic> tropa) =>
      tropa['tipo'] == 'engorda' ? 'engorda' : 'general';

  List<Map<String, dynamic>> get _transferTropas => widget.tropas.where((
    tropa,
  ) {
    final id = _id(tropa);
    return _newPlotAccepts(_tipoDeTropa(tropa)) &&
        widget.existencias.any(
          (row) =>
              row['tropa_id'].toString() == id &&
              (row['cantidad'] as num? ?? 0) > 0 &&
              row['predio_id'].toString() != _predioId &&
              _activePredios.any((p) => _id(p) == row['predio_id'].toString()),
        );
  }).toList();

  int get _availableAtOrigin {
    if (_transferTropaId == null || _originPredioId == null) return 0;
    return widget.existencias
        .where(
          (row) =>
              row['tropa_id'].toString() == _transferTropaId &&
              row['predio_id'].toString() == _originPredioId,
        )
        .fold(0, (sum, row) => sum + (row['cantidad'] as num? ?? 0).toInt());
  }

  bool get _fullOrigin {
    final origin = widget.predios.where((p) => p['id'] == _originPredioId);
    return origin.isNotEmpty && predioMaxTropas(origin.first) == 1;
  }

  @override
  void initState() {
    super.initState();
    _farmName.text = widget.initialFarmName;
    _step = 0;
    _herdChoice = _activePredios.isEmpty ? 'initial' : 'incoming';
  }

  @override
  void dispose() {
    for (final controller in [
      _farmName,
      _plotName,
      _municipio,
      _superficie,
      _departamento,
      _comunidad,
      _referencia,
      _latitud,
      _longitud,
      _observaciones,
      _newHerdName,
      _quantity,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  String _stepName(int index) => _steps[index];

  Future<void> _next() async {
    if (_saving) return;
    final name = _stepName(_step);
    if (name == 'Finca') return _saveFarm();
    if (name == 'Predio') {
      if (!_form.currentState!.validate()) return;
      setState(() => _step++);
      return;
    }
    if (name == 'Detalles') {
      if (!_form.currentState!.validate()) return;
      return _savePlot();
    }
    if (name == 'Ganado') return _saveHerd();
    return _finish();
  }

  Future<void> _saveFarm() async {
    if (!_form.currentState!.validate()) return;
    await _run(() async {
      await widget.repo.farmPut('/finca', {'nombre': _farmName.text.trim()});
      if (mounted) setState(() => _step++);
    });
  }

  Future<void> _savePlot() async {
    final area = double.parse(_superficie.text.replaceAll(',', '.'));
    String pick(TextEditingController controller) =>
        controller.text.trim().isEmpty ? '' : controller.text.trim();
    final body = <String, dynamic>{
      'nombre': _plotName.text.trim(),
      'municipio': _municipio.text.trim(),
      'superficie_ha': area,
      'uso': _uso,
      'max_tropas': _maxTropas,
      'departamento': pick(_departamento),
      'comunidad': pick(_comunidad),
      'referencia': pick(_referencia),
      'observaciones': pick(_observaciones),
    };
    if (pick(_latitud).isNotEmpty) {
      body['latitud'] = double.parse(_latitud.text.replaceAll(',', '.'));
    }
    if (pick(_longitud).isNotEmpty) {
      body['longitud'] = double.parse(_longitud.text.replaceAll(',', '.'));
    }
    await _run(() async {
      final response = _predioId == null
          ? await widget.repo.farmPost('/predios', body)
          : await widget.repo.farmPut('/predios/$_predioId', body);
      final predio = Map<String, dynamic>.from(response['predio'] as Map);
      _predioId = _id(predio);
      if (_newHerdId == null) {
        _herdType = _uso == 'engorda' ? 'engorda' : 'general';
      }
      final compatible = widget.tropas.where(
        (tropa) => _newPlotAccepts(_tipoDeTropa(tropa)),
      );
      if (!compatible.any((tropa) => _id(tropa) == _incomingTropaId)) {
        _incomingTropaId = null;
      }
      if (!_transferTropas.any((tropa) => _id(tropa) == _transferTropaId)) {
        _transferTropaId = null;
        _originPredioId = null;
      }
      if (mounted) setState(() => _step++);
    });
  }

  Future<void> _saveHerd() async {
    if (_herdCommitted || _herdChoice == 'skip') {
      if (mounted) setState(() => _step++);
      return;
    }
    if (_pendingMovement != null) {
      return _run(() async {
        await _postMovement(Map.of(_pendingMovement!));
        _herdCommitted = true;
        if (mounted) setState(() => _step++);
      });
    }
    if (!(_form.currentState?.validate() ?? false)) return;
    if (_predioId == null) {
      setState(() => _error = 'Guarda el predio antes de registrar ganado.');
      return;
    }
    if (_herdChoice == 'transfer') {
      return _run(() async {
        await _transferHerd();
        if (mounted) setState(() => _step++);
      });
    }
    return _run(() async {
      await _incomingHerd();
      if (mounted) setState(() => _step++);
    });
  }

  Future<void> _incomingHerd() async {
    final quantity = int.tryParse(_quantity.text.trim(), radix: 10);
    if (quantity == null || quantity <= 0) {
      throw Exception('Ingresa una cantidad entera mayor que cero.');
    }
    var tropaId = _incomingTropaId;
    if (tropaId != null &&
        !widget.tropas.any(
          (tropa) =>
              _id(tropa) == tropaId &&
              _newPlotAccepts(_tipoDeTropa(tropa)) &&
              _tipoDeTropa(tropa) == 'general',
        )) {
      tropaId = null;
    }
    var type = 'compra';
    if (tropaId == null) {
      if (!_newPlotAccepts(_herdType)) {
        throw Exception(
          'El tipo de la tropa creada no es compatible con este predio. Revisa el uso del predio o registra el ganado después.',
        );
      }
      final name = _newHerdName.text.trim();
      if (name.isEmpty) {
        throw Exception('Escribe el nombre de la nueva tropa.');
      }
      if (_newHerdId == null) {
        final created = await widget.repo.farmPost('/tropas', {
          'nombre': name,
          'tipo': _herdType,
        });
        _newHerdId = _id(Map<String, dynamic>.from(created['tropa'] as Map));
      }
      tropaId = _newHerdId!;
      type = 'inicial';
    }
    await _postMovement({
      'request_id': newRequestId(),
      'tipo': type,
      'predio_id': _predioId,
      'tropa_id': tropaId,
      'cantidad': quantity,
      'motivo': _herdChoice == 'initial'
          ? 'Existencia inicial confirmada'
          : 'Ingreso de ganado a la finca',
    });
    _herdCommitted = true;
  }

  Future<void> _transferHerd() async {
    final quantity = int.tryParse(_quantity.text.trim(), radix: 10);
    if (_transferTropaId == null || _originPredioId == null) {
      throw Exception('Selecciona la tropa y el predio de origen.');
    }
    if (quantity == null || quantity <= 0) {
      throw Exception('Ingresa una cantidad entera mayor que cero.');
    }
    if (quantity > _availableAtOrigin) {
      throw Exception(
        'Solo hay $_availableAtOrigin cabezas disponibles en el origen.',
      );
    }
    if (_originPredioId == _predioId) {
      throw Exception(
        'El predio de origen debe ser distinto del nuevo predio.',
      );
    }
    await _postMovement({
      'request_id': newRequestId(),
      'tipo': 'traslado',
      'predio_id': _originPredioId,
      'destino_id': _predioId,
      'tropa_id': _transferTropaId,
      'cantidad': quantity,
      'motivo': 'Traslado a predio nuevo',
    });
    _herdCommitted = true;
  }

  Future<void> _postMovement(Map<String, dynamic> body) async {
    _pendingMovement ??= Map<String, dynamic>.from(body);
    try {
      await widget.repo.farmPost('/movimientos', Map.of(_pendingMovement!));
    } on ApiException catch (error) {
      if ([400, 401, 403, 404, 409, 422].contains(error.statusCode)) {
        _pendingMovement = null;
      }
      rethrow;
    }
    _pendingMovement = null;
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _finish() => Navigator.of(context).pop(true);

  @override
  Widget build(BuildContext context) {
    final stepName = _stepName(_step);
    final progress = (_step + 1) / _steps.length;
    return PopScope(
      canPop: !_saving,
      child: Scaffold(
        appBar: AppTopBar(
          titleText: widget.hasFarm
              ? 'Agregar predio'
              : _predioId == null
              ? 'Registrar mi finca'
              : 'Configurar mi finca',
        ),
        body: SafeArea(
          child: Column(
            children: [
              LinearProgressIndicator(
                value: progress,
                semanticsLabel: 'Paso ${_step + 1} de ${_steps.length}',
              ),
              Expanded(
                child: Form(
                  key: _form,
                  child: ListView(
                    padding: EdgeInsets.symmetric(
                      horizontal: ((MediaQuery.sizeOf(context).width - 760) / 2)
                          .clamp(16, double.infinity),
                      vertical: 24,
                    ),
                    children: [
                      Text(
                        'Paso ${_step + 1} de ${_steps.length}',
                        style: const TextStyle(
                          color: AppColors.primary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        stepName == 'Finca'
                            ? 'Tu finca'
                            : stepName == 'Predio'
                            ? 'Tu primer predio'
                            : stepName == 'Detalles'
                            ? 'Datos complementarios'
                            : stepName == 'Ganado'
                            ? 'Ganado del predio'
                            : 'Fotografías del predio',
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        stepName == 'Finca'
                            ? 'Una finca puede tener varios predios. Empezaremos por su nombre.'
                            : stepName == 'Predio'
                            ? 'Registra el lugar donde trabajarás. Puedes crear el predio vacío.'
                            : stepName == 'Detalles'
                            ? 'Todo es opcional. Ayuda a ubicar el predio cuando vuelvas al campo.'
                            : stepName == 'Ganado'
                            ? 'Declara cuántos animales están presentes o traslada ganado ya registrado.'
                            : 'Hasta tres fotos propias del terreno. Son opcionales y no son evidencia del detector.',
                        style: const TextStyle(color: AppColors.muted),
                      ),
                      const SizedBox(height: 24),
                      if (_pendingMovement != null) ...[
                        const StatusBanner(
                          title: 'Movimiento pendiente de confirmación',
                          description:
                              'Reintenta con los mismos datos para evitar duplicados.',
                        ),
                        const SizedBox(height: 16),
                      ],
                      AbsorbPointer(
                        absorbing: _saving || _pendingMovement != null,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: _fields(stepName),
                        ),
                      ),
                      if (_error != null) ...[
                        const SizedBox(height: 16),
                        StatusBanner(
                          title: 'No se pudo guardar',
                          description: _error!,
                          tone: StatusBannerTone.error,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Row(
                  children: [
                    if (_step > 0)
                      TextButton(
                        onPressed: _saving || _pendingMovement != null
                            ? null
                            : () => setState(() => _step--),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        child: const Text('Atrás'),
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton(
                        onPressed: _saving ? null : _next,
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(64, 52),
                        ),
                        child: Text(
                          _saving
                              ? 'Guardando…'
                              : _step == _steps.length - 1
                              ? 'Finalizar'
                              : stepName == 'Fotos'
                              ? 'Finalizar'
                              : 'Continuar',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _fields(String stepName) => switch (stepName) {
    'Finca' => [
      TextFormField(
        key: const Key('setup-farm-name'),
        controller: _farmName,
        enabled: !_saving,
        maxLength: 120,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Nombre de la finca'),
        validator: (value) => value == null || value.trim().isEmpty
            ? 'Completa este campo'
            : null,
      ),
    ],
    'Predio' => [
      TextFormField(
        key: const Key('setup-plot-name'),
        controller: _plotName,
        enabled: !_saving,
        maxLength: 160,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Nombre del predio'),
        validator: (value) => value == null || value.trim().isEmpty
            ? 'Completa este campo'
            : null,
      ),
      const SizedBox(height: 12),
      TextFormField(
        key: const Key('setup-plot-municipio'),
        controller: _municipio,
        enabled: !_saving,
        maxLength: 240,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Municipio / localidad'),
        validator: (value) => value == null || value.trim().isEmpty
            ? 'Completa este campo'
            : null,
      ),
      const SizedBox(height: 12),
      TextFormField(
        key: const Key('setup-plot-superficie'),
        controller: _superficie,
        enabled: !_saving,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: const InputDecoration(
          labelText: 'Superficie aproximada (ha)',
        ),
        validator: (value) {
          final area = double.tryParse((value ?? '').replaceAll(',', '.'));
          if (area == null || !area.isFinite || area <= 0) {
            return 'Ingresa una superficie mayor que cero';
          }
          return area > 1000000000
              ? 'La superficie máxima es de 1000000000 ha'
              : null;
        },
      ),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        key: const Key('setup-plot-uso'),
        initialValue: _uso,
        decoration: const InputDecoration(labelText: 'Uso del predio'),
        items: [
          for (final uso in ['rotacion', 'engorda', 'mixto'])
            DropdownMenuItem(value: uso, child: Text(_usoLabel(uso))),
        ],
        onChanged: _saving
            ? null
            : (value) => setState(() => _uso = value ?? 'mixto'),
      ),
      const SizedBox(height: 12),
      const Text(
        'Rotación admite tropa general; engorda admite engorda; mixto admite ambas. Los cupos limitan la cantidad de tropas distintas.',
        style: TextStyle(color: AppColors.muted),
      ),
      DropdownButtonFormField<int>(
        key: const Key('setup-max-tropas'),
        initialValue: _maxTropas,
        decoration: const InputDecoration(labelText: 'Ocupación autorizada'),
        items: const [
          DropdownMenuItem(value: 1, child: Text('Una tropa')),
          DropdownMenuItem(value: 2, child: Text('Hasta dos tropas')),
        ],
        onChanged: _saving
            ? null
            : (value) => setState(() => _maxTropas = value ?? 1),
      ),
    ],
    'Detalles' => [
      TextFormField(
        key: const Key('setup-departamento'),
        controller: _departamento,
        enabled: !_saving,
        maxLength: 240,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Departamento (opcional)'),
      ),
      const SizedBox(height: 12),
      TextFormField(
        key: const Key('setup-comunidad'),
        controller: _comunidad,
        enabled: !_saving,
        maxLength: 240,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(
          labelText: 'Comunidad o zona (opcional)',
        ),
      ),
      const SizedBox(height: 12),
      TextFormField(
        key: const Key('setup-referencia'),
        controller: _referencia,
        enabled: !_saving,
        maxLength: 240,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(
          labelText: 'Referencia de ubicación (opcional)',
        ),
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: TextFormField(
              key: const Key('setup-latitud'),
              controller: _latitud,
              enabled: !_saving,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              decoration: const InputDecoration(
                labelText: 'Latitud (opcional)',
              ),
              validator: (value) {
                if ((value ?? '').trim().isEmpty) return null;
                final parsed = double.tryParse(value!.replaceAll(',', '.'));
                return parsed == null ||
                        !parsed.isFinite ||
                        parsed < -90 ||
                        parsed > 90
                    ? 'Entre -90 y 90'
                    : null;
              },
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TextFormField(
              key: const Key('setup-longitud'),
              controller: _longitud,
              enabled: !_saving,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              decoration: const InputDecoration(
                labelText: 'Longitud (opcional)',
              ),
              validator: (value) {
                if ((value ?? '').trim().isEmpty) return null;
                final parsed = double.tryParse(value!.replaceAll(',', '.'));
                return parsed == null ||
                        !parsed.isFinite ||
                        parsed < -180 ||
                        parsed > 180
                    ? 'Entre -180 y 180'
                    : null;
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      TextFormField(
        key: const Key('setup-observaciones'),
        controller: _observaciones,
        enabled: !_saving,
        maxLength: 2000,
        maxLines: 3,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(
          labelText: 'Observaciones (opcional)',
        ),
      ),
    ],
    'Ganado' => _herdFields(),
    'Fotos' => [
      if (_predioId == null)
        const StatusBanner(
          title: 'El predio todavía no está guardado',
          description: 'Vuelve al paso anterior y guarda el predio.',
          tone: StatusBannerTone.error,
        )
      else
        PredioPhotos(predioId: _predioId!),
      const SizedBox(height: 8),
      TextButton(
        onPressed: _saving ? null : _finish,
        child: const Text('Omitir fotografías por ahora'),
      ),
    ],
    _ => const [],
  };

  List<Widget> _herdFields() {
    final hasOtherPredios = _activePredios.isNotEmpty;
    return [
      if (_herdCommitted)
        const StatusBanner(
          title: 'Ganado registrado',
          description:
              'El movimiento ya quedó confirmado. Puedes continuar a las fotografías.',
          tone: StatusBannerTone.success,
        )
      else ...[
        if (hasOtherPredios) ...[
          _choiceTile(
            value: 'incoming',
            title: 'Registrar ganado que ingresa a la finca',
            subtitle:
                'Declara existencias iniciales de una nueva tropa o registra una compra para una tropa general existente.',
          ),
          _choiceTile(
            value: 'transfer',
            title: 'Trasladar ganado ya registrado',
            subtitle:
                'Mueve una tropa existente desde otro predio sin duplicar animales.',
          ),
        ] else
          _choiceTile(
            value: 'initial',
            title: 'Registrar ganado inicial',
            subtitle:
                'Declara una tropa inicial ahora o créala vacía y registra ganado después.',
          ),
        if (_herdChoice != 'skip') ...[
          const SizedBox(height: 8),
          ..._herdChoice == 'transfer' ? _transferFields() : _incomingFields(),
        ],
        const SizedBox(height: 8),
        _choiceTile(
          value: 'skip',
          title: 'Registrar ganado después',
          subtitle:
              'El predio quedará vacío. Podrás declarar existencias desde Mi finca.',
        ),
      ],
    ];
  }

  Widget _choiceTile({
    required String value,
    required String title,
    required String subtitle,
  }) {
    final selected = _herdChoice == value;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        selected
            ? Icons.radio_button_checked_rounded
            : Icons.radio_button_unchecked_rounded,
        color: selected ? AppColors.primary : AppColors.muted,
      ),
      title: Text(title),
      subtitle: Text(subtitle),
      onTap: _saving ? null : () => setState(() => _herdChoice = value),
    );
  }

  List<Widget> _incomingFields() {
    final compatible = widget.tropas
        .where(
          (tropa) =>
              _newPlotAccepts(_tipoDeTropa(tropa)) &&
              _tipoDeTropa(tropa) == 'general',
        )
        .toList();
    final allowedTypes = _uso == 'mixto'
        ? ['general', 'engorda']
        : [_uso == 'engorda' ? 'engorda' : 'general'];
    return [
      if (_herdChoice == 'incoming' && compatible.isNotEmpty) ...[
        DropdownButtonFormField<String>(
          key: const Key('setup-existing-tropa'),
          initialValue: _incomingTropaId ?? '',
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Tropa'),
          items: [
            const DropdownMenuItem(value: '', child: Text('Nueva tropa')),
            for (final tropa in compatible)
              DropdownMenuItem(
                value: _id(tropa),
                child: Text(
                  '${_name(tropa)} · ${_tipoDeTropa(tropa) == 'engorda' ? 'Engorda' : 'Tropa general'}',
                ),
              ),
          ],
          onChanged: _saving
              ? null
              : (value) => setState(
                  () => _incomingTropaId = value == '' ? null : value,
                ),
        ),
        const SizedBox(height: 12),
      ],
      if (_herdChoice == 'initial' ||
          _incomingTropaId == null ||
          compatible.isEmpty) ...[
        DropdownButtonFormField<String>(
          key: const Key('setup-herd-type'),
          initialValue: _herdType,
          decoration: const InputDecoration(labelText: 'Tipo de ganado'),
          items: [
            for (final type in allowedTypes)
              DropdownMenuItem(
                value: type,
                child: Text(type == 'engorda' ? 'Engorda' : 'Tropa general'),
              ),
          ],
          onChanged: _saving || _newHerdId != null
              ? null
              : (value) =>
                    setState(() => _herdType = value ?? allowedTypes.first),
        ),
        const SizedBox(height: 12),
        TextFormField(
          key: const Key('setup-herd-name'),
          controller: _newHerdName,
          enabled: !_saving,
          readOnly: _newHerdId != null,
          maxLength: 120,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Nombre de la tropa'),
          validator: (value) {
            if (_herdChoice == 'skip') return null;
            if (_herdChoice == 'incoming' && _incomingTropaId != null) {
              return null;
            }
            return value == null || value.trim().isEmpty
                ? 'Escribe el nombre de la tropa'
                : null;
          },
        ),
        const SizedBox(height: 12),
      ],
      if (_herdType == 'engorda' && _incomingTropaId == null)
        const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: Text(
            'Declara únicamente las existencias iniciales de engorda. Para pasar animales ya registrados a engorda, deja este predio vacío y registra el traslado desde el predio de origen.',
          ),
        ),
      TextFormField(
        key: const Key('setup-herd-quantity'),
        controller: _quantity,
        enabled: !_saving,
        keyboardType: TextInputType.number,
        decoration: const InputDecoration(labelText: 'Cantidad presente'),
        validator: (value) {
          if (_herdChoice == 'skip') return null;
          final amount = int.tryParse((value ?? '').trim(), radix: 10);
          if (amount == null || amount <= 0) {
            return 'Ingresa una cantidad entera mayor que cero';
          }
          return amount > 1000000 ? 'El límite es de 1000000 cabezas' : null;
        },
      ),
    ];
  }

  List<Widget> _transferFields() {
    if (_transferTropas.isEmpty) {
      return const [
        StatusBanner(
          title: 'No hay ganado compatible para trasladar',
          description:
              'El predio nuevo solo acepta tropas acordes a su uso. '
              'Registra ganado que ingresa o revisa el uso del predio.',
          tone: StatusBannerTone.error,
        ),
      ];
    }
    final origins = _activePredios
        .where(
          (predio) =>
              _id(predio) != _predioId &&
              _transferTropaId != null &&
              widget.existencias.any(
                (row) =>
                    row['predio_id'].toString() == _id(predio) &&
                    row['tropa_id'].toString() == _transferTropaId &&
                    (row['cantidad'] as num? ?? 0) > 0,
              ),
        )
        .toList();
    return [
      DropdownButtonFormField<String>(
        key: const Key('setup-transfer-tropa'),
        initialValue: _transferTropaId,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Tropa'),
        items: [
          for (final tropa in _transferTropas)
            DropdownMenuItem(
              value: _id(tropa),
              child: Text(
                '${_name(tropa)} · ${_tipoDeTropa(tropa) == 'engorda' ? 'Engorda' : 'Tropa general'}',
              ),
            ),
        ],
        onChanged: _saving
            ? null
            : (value) => setState(() {
                _transferTropaId = value;
                _originPredioId = null;
                _quantity.clear();
              }),
      ),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        key: const Key('setup-transfer-origin'),
        initialValue: _originPredioId,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Predio de origen'),
        items: [
          for (final predio in origins)
            DropdownMenuItem(value: _id(predio), child: Text(_name(predio))),
        ],
        onChanged: _saving
            ? null
            : (value) => setState(() {
                _originPredioId = value;
                _quantity.text = _fullOrigin ? '$_availableAtOrigin' : '';
              }),
      ),
      if (origins.isEmpty)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            'No hay un predio de origen compatible con esta tropa.',
            style: TextStyle(color: AppColors.warning),
          ),
        ),
      const SizedBox(height: 12),
      TextFormField(
        key: const Key('setup-transfer-quantity'),
        controller: _quantity,
        readOnly: _fullOrigin,
        enabled: !_saving,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(
          labelText: 'Cantidad a trasladar',
          helperText: 'Disponible en el origen: $_availableAtOrigin cabezas',
        ),
        validator: (value) {
          if (_herdChoice != 'transfer') return null;
          final amount = int.tryParse((value ?? '').trim(), radix: 10);
          if (amount == null || amount <= 0) {
            return 'Ingresa una cantidad entera mayor que cero';
          }
          if (amount > _availableAtOrigin) {
            return 'Solo hay $_availableAtOrigin cabezas disponibles';
          }
          if (amount > 1000000) return 'El límite es de 1000000 cabezas';
          if (_fullOrigin && amount != _availableAtOrigin) {
            return 'El origen de un cupo exige trasladar toda la existencia local.';
          }
          return null;
        },
      ),
      if (_fullOrigin)
        const Text(
          'Se traslada toda la tropa de este origen. Registra primero cualquier venta o baja que corresponda.',
        ),
    ];
  }
}
