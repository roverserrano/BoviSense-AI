import 'package:flutter/material.dart';
import '../../core/utils/predio_occupancy.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/request_id.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../../data/services/api_client.dart';
import '../common/bovisense_ui.dart';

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
/// movimiento de ingreso/traslado. El predio y su ganado se confirman juntos
/// al finalizar; un reintento conserva el mismo identificador de solicitud.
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
  final _observaciones = TextEditingController();
  final _newHerdName = TextEditingController();
  final _quantity = TextEditingController();

  String _uso = 'rotacion';
  int _maxTropas = 1;
  String _herdType = 'general';
  String? _incomingTropaId;
  String? _transferTropaId;
  String? _originPredioId;
  String _herdChoice = 'initial';
  bool _separateForFattening = false;
  Map<String, dynamic>? _pendingRegistration;
  bool _saving = false;
  String? _error;
  late int _step;

  List<String> get _steps => widget.hasFarm
      ? const ['Predio', 'Detalles', 'Ganado']
      : const ['Finca', 'Predio', 'Detalles', 'Ganado'];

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
    return (_newPlotAccepts(_tipoDeTropa(tropa)) ||
            (_tipoDeTropa(tropa) == 'general' && _uso == 'engorda')) &&
        widget.existencias.any(
          (row) =>
              row['tropa_id'].toString() == id &&
              (row['cantidad'] as num? ?? 0) > 0 &&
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
    return origin.isNotEmpty &&
        predioMaxTropas(origin.first) == 1 &&
        !_transferToEngorda;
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
      return _prepareStock();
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

  bool get _transferToEngorda {
    final source = widget.tropas.where(
      (tropa) => _id(tropa) == _transferTropaId,
    );
    return source.isNotEmpty &&
        _tipoDeTropa(source.first) == 'general' &&
        (_uso == 'engorda' || (_uso == 'mixto' && _separateForFattening));
  }

  Future<void> _prepareStock() async {
    _herdType = _uso == 'engorda' ? 'engorda' : 'general';
    if (!widget.tropas.any(
      (tropa) =>
          _id(tropa) == _incomingTropaId &&
          _newPlotAccepts(_tipoDeTropa(tropa)) &&
          _tipoDeTropa(tropa) == 'general',
    )) {
      _incomingTropaId = null;
    }
    if (!_transferTropas.any((tropa) => _id(tropa) == _transferTropaId)) {
      _transferTropaId = null;
      _originPredioId = null;
    }
    setState(() => _step++);
  }

  Future<void> _saveHerd() async {
    if (_pendingRegistration == null &&
        !(_form.currentState?.validate() ?? false)) {
      return;
    }
    await _run(() async {
      if (_pendingRegistration == null) {
        final quantity = int.tryParse(_quantity.text.trim(), radix: 10);
        if (quantity == null || quantity <= 0 || quantity > 1000000) {
          throw Exception('Ingresa una cantidad entera entre 1 y 1000000.');
        }
        final stock = <String, dynamic>{'cantidad': quantity};
        if (_herdChoice == 'transfer') {
          if (_transferTropaId == null || _originPredioId == null) {
            throw Exception('Selecciona la tropa y el predio de origen.');
          }
          if (quantity > _availableAtOrigin ||
              (_fullOrigin && quantity != _availableAtOrigin)) {
            throw Exception(
              'Revisa la cantidad disponible y la regla de traslado del origen.',
            );
          }
          stock.addAll({
            'origen_predio_id': _originPredioId,
            'origen_tropa_id': _transferTropaId,
            if (_transferToEngorda)
              'nueva_tropa': {
                'nombre': _newHerdName.text.trim(),
                'tipo': 'engorda',
              }
            else
              'tropa_id': _transferTropaId,
          });
        } else if (_herdChoice == 'incoming' && _incomingTropaId != null) {
          stock['tropa_id'] = _incomingTropaId;
        } else {
          stock['nueva_tropa'] = {
            'nombre': _newHerdName.text.trim(),
            'tipo': _herdType,
          };
        }
        _pendingRegistration = {
          'request_id': newRequestId(),
          'nombre': _plotName.text.trim(),
          'municipio': _municipio.text.trim(),
          'superficie_ha': double.parse(_superficie.text.replaceAll(',', '.')),
          'uso': _uso,
          'max_tropas': _maxTropas,
          'departamento': _departamento.text.trim(),
          'comunidad': _comunidad.text.trim(),
          'observaciones': _observaciones.text.trim(),
          'ganado': stock,
        };
      }
      try {
        await widget.repo.farmPost('/predios', Map.of(_pendingRegistration!));
      } on ApiException catch (error) {
        if ([400, 401, 403, 404, 409, 422].contains(error.statusCode)) {
          _pendingRegistration = null;
        }
        rethrow;
      }
      if (mounted) _finish();
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_saving) return;
    FocusManager.instance.primaryFocus?.unfocus();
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
      canPop: !_saving && _pendingRegistration == null,
      child: Scaffold(
        appBar: AppTopBar(
          titleText: widget.hasFarm ? 'Agregar predio' : 'Registrar mi finca',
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
                            : 'Ganado del predio',
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        stepName == 'Finca'
                            ? 'Una finca puede tener varios predios. Empezaremos por su nombre.'
                            : stepName == 'Predio'
                            ? 'Registra el lugar donde trabajarás y su superficie mayor que cero.'
                            : stepName == 'Detalles'
                            ? 'Todo es opcional. Añade datos de la zona y observaciones del predio.'
                            : 'Declara cuántos animales están presentes o traslada ganado ya registrado.',
                        style: const TextStyle(color: AppColors.muted),
                      ),
                      const SizedBox(height: 24),
                      if (_pendingRegistration != null) ...[
                        const StatusBanner(
                          title: 'Registro pendiente de confirmación',
                          description:
                              'Reintenta con los mismos datos para evitar duplicados.',
                        ),
                        const SizedBox(height: 16),
                      ],
                      AbsorbPointer(
                        absorbing: _saving || _pendingRegistration != null,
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
                        onPressed: _saving || _pendingRegistration != null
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
    _ => const [],
  };

  List<Widget> _herdFields() => [
    if (_activePredios.isNotEmpty) ...[
      _choiceTile(
        value: 'incoming',
        title: 'Registrar ganado que ingresa a la finca',
        subtitle:
            'Solo ganado que todavía no está registrado. La cantidad aumentará el inventario.',
      ),
      _choiceTile(
        value: 'transfer',
        title: 'Trasladar ganado ya registrado',
        subtitle:
            'Descuenta del origen y asigna al nuevo predio sin duplicar animales.',
      ),
    ],
    const Text('Asigna al menos un bovino para finalizar el registro.'),
    const SizedBox(height: 12),
    ..._herdChoice == 'transfer' ? _transferFields() : _incomingFields(),
  ];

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
          onChanged: _saving
              ? null
              : (value) =>
                    setState(() => _herdType = value ?? allowedTypes.first),
        ),
        const SizedBox(height: 12),
        TextFormField(
          key: const Key('setup-herd-name'),
          controller: _newHerdName,
          enabled: !_saving,
          readOnly: _pendingRegistration != null,
          maxLength: 120,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Nombre de la tropa'),
          validator: (value) {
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
            'Declara únicamente las existencias iniciales de engorda. Para pasar animales ya registrados a engorda, selecciona Trasladar ganado ya registrado.',
          ),
        ),
      TextFormField(
        key: const Key('setup-herd-quantity'),
        controller: _quantity,
        enabled: !_saving,
        keyboardType: TextInputType.number,
        decoration: const InputDecoration(labelText: 'Cantidad presente'),
        validator: (value) {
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
      if (_uso == 'mixto' &&
          widget.tropas.any(
            (tropa) =>
                _id(tropa) == _transferTropaId &&
                _tipoDeTropa(tropa) == 'general',
          ))
        SwitchListTile.adaptive(
          title: const Text('Separar animales para engorda'),
          value: _separateForFattening,
          onChanged: _saving
              ? null
              : (value) => setState(() {
                  _separateForFattening = value;
                  _quantity.text = _fullOrigin ? '$_availableAtOrigin' : '';
                }),
        ),
      if (_transferToEngorda) ...[
        TextFormField(
          key: const Key('setup-destination-herd-name'),
          controller: _newHerdName,
          enabled: !_saving,
          maxLength: 120,
          decoration: const InputDecoration(
            labelText: 'Nombre de la nueva tropa de engorda',
          ),
          validator: (value) => (value ?? '').trim().isEmpty
              ? 'Escribe el nombre de la tropa'
              : null,
        ),
        const Text(
          'La cantidad seleccionada pasa a engorda. El resto permanece en el origen.',
        ),
        const SizedBox(height: 12),
      ],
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
