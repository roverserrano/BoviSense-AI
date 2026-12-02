import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/conteo_pdf.dart';
import '../../core/utils/formatters.dart';
import '../../data/models/conteo_model.dart';
import '../../viewmodels/auth_view_model.dart';
import '../../viewmodels/ganadero_view_model.dart';
import '../common/bovisense_ui.dart';
import '../common/session_actions.dart';
import 'widgets/ganadero_widgets.dart';

class ConteoDetallePage extends StatefulWidget {
  const ConteoDetallePage({super.key, required this.conteoId});

  final String conteoId;

  @override
  State<ConteoDetallePage> createState() => _ConteoDetallePageState();
}

class _ConteoDetallePageState extends State<ConteoDetallePage> {
  late Future<ConteoModel> _future;
  late final String? _uid;
  bool _exporting = false;

  Future<void> _exportPdf(ConteoModel conteo) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      await exportConteoPdf(conteo);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No se pudo exportar el PDF. Vuelve a intentarlo.'),
        ),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _uid = context.read<AuthViewModel>().currentUser?.uid;
    _load();
  }

  void _load() {
    setState(() {
      _future = context.read<GanaderoViewModel>().obtenerConteoDetalle(
        widget.conteoId,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (context.watch<AuthViewModel>().currentUser?.uid != _uid) {
      return const SizedBox.shrink();
    }
    return Scaffold(
      appBar: AppTopBar(
        titleText: 'Resultado de conteo',
        actions: const [SessionActionsMenu()],
      ),
      body: FutureBuilder<ConteoModel>(
        future: _future,
        builder: (_, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return Center(
              child: Semantics(
                label: 'Cargando conteo',
                child: const SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
              ),
            );
          }

          if (snapshot.hasError) {
            return ListView(
              padding: const EdgeInsets.all(20),
              children: [
                StatusBanner(
                  title: 'No se pudo cargar el conteo',
                  description: snapshot.error.toString().replaceFirst(
                    'Exception: ',
                    '',
                  ),
                  tone: StatusBannerTone.error,
                ),
                const SizedBox(height: 14),
                PrimaryButton(label: 'Reintentar', onPressed: _load),
                const SizedBox(height: 10),
                OutlineActionButton(
                  label: 'Volver',
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            );
          }

          final conteo = snapshot.data!;
          final initial = (conteo.contexto['observaciones_iniciales'] ?? '')
              .toString()
              .trim();
          final included = conteo.tropasIncluidasNombres
              .map((item) => item.nombre)
              .where((name) => name.trim().isNotEmpty)
              .join(', ');

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (conteo.resultadoAutenticado)
                    const StatusChip(
                      label: 'Resultado autenticado',
                      color: AppColors.success,
                    ),
                  if (conteo.fechaGuardado != null)
                    const StatusChip(
                      label: 'Guardado',
                      color: AppColors.primary,
                    ),
                  if (conteo.predioId == null)
                    const StatusChip(
                      label: 'Histórico anterior',
                      color: AppColors.muted,
                    ),
                ],
              ),
              const SizedBox(height: 12),
              ResultHero(
                value: conteo.cantidadDetectada,
                unit: 'animales detectados',
                expected: conteo.cantidadEsperada,
                diff: conteo.diferencia,
                status: conteo.diferencia == 0
                    ? 'Sin diferencia'
                    : conteo.diferencia < 0
                    ? 'Diferencia negativa'
                    : 'Diferencia positiva',
              ),
              const SizedBox(height: 14),
              BoviCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _DetailRow(label: 'Registro', value: conteo.id),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Estado de la sesión',
                      value: conteo.estadoSesionLabel,
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Cantidad detectada',
                      value: '${conteo.cantidadDetectada}',
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Cantidad declarada',
                      value: '${conteo.cantidadEsperada}',
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Diferencia',
                      value: formatSignedInt(conteo.diferencia),
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Guardado',
                      value: conteo.fechaGuardado == null
                          ? 'Registro histórico'
                          : formatDateTime(conteo.fechaGuardado),
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(label: 'Origen', value: conteo.origen),
                    if (conteo.resumen.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(
                        conteo.resumen,
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.4,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const SectionTitle(text: 'Tiempo y operador'),
              BoviCard(
                child: Column(
                  children: [
                    _DetailRow(
                      label: 'Inicio',
                      value: formatDateTime(conteo.fechaHoraInicio),
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Finalización',
                      value: formatDateTime(conteo.fechaHoraFin),
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Duración',
                      value: conteo.duracionSegundos != null
                          ? formatDuration(conteo.duracionSegundos)
                          : formatDurationBetween(
                              conteo.fechaHoraInicio,
                              conteo.fechaHoraFin,
                            ),
                    ),
                    const SizedBox(height: 6),
                    _DetailRow(
                      label: 'Operador',
                      value: _contextValue(conteo, 'operador_nombre'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const SectionTitle(text: 'Contexto guardado'),
              BoviCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final field in const {
                      'nombre_finca': 'Finca',
                      'nombre_predio': 'Predio',
                      'alcance': 'Alcance contado',
                      'tropa_tipo': 'Tipo de tropa',
                      'tropas': 'Tropas incluidas',
                      'municipio': 'Municipio',
                      'uso': 'Uso del predio',
                      'superficie_ha': 'Superficie (ha)',
                      'lugar_paso': 'Lugar de paso',
                      'device_id': 'Identificador del dispositivo',
                    }.entries)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: _DetailRow(
                          label: field.value,
                          value: switch (field.key) {
                            'alcance' => _alcance(conteo),
                            'tropa_tipo' =>
                              conteo.tropaTipo == null
                                  ? 'Todo el predio'
                                  : conteo.tropaTipoLabel,
                            'tropas' =>
                              included.isEmpty
                                  ? _contextValue(conteo, 'tropa_nombre')
                                  : included,
                            _ => _contextValue(conteo, field.key),
                          },
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const SectionTitle(text: 'Observaciones'),
              BoviCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (initial.isNotEmpty) ...[
                      const Text(
                        'Observación inicial',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(initial),
                      const SizedBox(height: 12),
                    ],
                    const Text(
                      'Observaciones registradas por el operador',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      conteo.observaciones.trim().isEmpty
                          ? 'Sin observaciones.'
                          : conteo.observaciones,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              OutlineActionButton(
                label: _exporting ? 'Exportando PDF...' : 'Exportar PDF',
                onPressed: _exporting ? null : () => _exportPdf(conteo),
              ),
              const SizedBox(height: 10),
              OutlineActionButton(
                label: 'Volver',
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          );
        },
      ),
    );
  }

  String _contextValue(ConteoModel conteo, String key) {
    final value = conteo.contexto[key]?.toString().trim();
    if (value?.isNotEmpty == true) return value!;
    if (key == 'tropa_nombre' && conteo.contexto['predio_id'] != null) {
      return conteo.contexto['tropa_id'] == null
          ? 'Todo el predio'
          : 'Tropa sin nombre registrado';
    }
    return 'No registrado';
  }

  String _alcance(ConteoModel conteo) {
    if (conteo.predioId == null) {
      return 'Histórico anterior · Predio no registrado';
    }
    if (conteo.tropaId != null) {
      return _contextValue(conteo, 'tropa_nombre');
    }
    final included = conteo.tropasIncluidasNombres;
    if (included.isEmpty) return 'Todo el predio';
    return 'Todo el predio (${included.map((item) => item.nombre).join(', ')})';
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 13, color: AppColors.muted),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 2,
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
        ),
      ],
    );
  }
}
