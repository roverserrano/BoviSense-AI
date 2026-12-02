import 'model_utils.dart';

class ConteoModel {
  const ConteoModel({
    required this.id,
    required this.cantidadDetectada,
    required this.cantidadEsperada,
    required this.diferencia,
    required this.estadoConteo,
    required this.origen,
    required this.resumen,
    this.fechaHoraInicio,
    this.fechaHoraFin,
    this.contexto = const {},
    this.observaciones = '',
  });

  final String id;
  final int cantidadDetectada;
  final int cantidadEsperada;
  final int diferencia;
  final String estadoConteo;
  final String origen;
  final String resumen;
  final DateTime? fechaHoraInicio;
  final DateTime? fechaHoraFin;
  final Map<String, dynamic> contexto;
  final String observaciones;
  String get nombrePredio =>
      (contexto['nombre_predio'] ?? 'Histórico anterior · Predio no registrado')
          .toString();
  String? get predioId => contexto['predio_id']?.toString();
  String? get tropaId => contexto['tropa_id']?.toString();
  String? get tropaTipo => contexto['tropa_tipo']?.toString();
  String get tropaTipoLabel =>
      tropaTipo == 'engorda' ? 'Engorda' : 'Tropa general';
  DateTime? get fechaGuardado => jsonToDate(contexto['fecha_guardado']);
  bool get resultadoAutenticado => contexto['resultado_autenticado'] == true;
  String get estadoSesion =>
      (contexto['estado_sesion'] ?? estadoConteo).toString().trim();
  String get estadoSesionLabel => switch (estadoSesion.toUpperCase()) {
    'PENDING' => 'Pendiente',
    'STARTED' => 'Iniciada',
    'RUNNING' => 'En marcha',
    'STOPPED' => 'Finalizada',
    'RESULT' => 'Resultado',
    'ERROR' => 'Error',
    'BUSY' => 'Equipo ocupado',
    'IDLE' => 'Sin sesión',
    'FINALIZADO' => 'Finalizada',
    _ => estadoSesion.isEmpty ? 'No registrada' : estadoSesion,
  };
  int? get duracionSegundos {
    final value = contexto['duracion_segundos'];
    return value is int && value >= 0 ? value : null;
  }

  List<({String id, String nombre})> get tropasIncluidasNombres {
    final raw = contexto['tropas_incluidas_nombres'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map(
          (item) => (
            id: (item['id'] ?? '').toString(),
            nombre: (item['nombre'] ?? item['id'] ?? '').toString(),
          ),
        )
        .where((item) => item.id.isNotEmpty)
        .toList();
  }

  factory ConteoModel.fromJson(Map<String, dynamic> json) {
    return ConteoModel(
      contexto: Map<String, dynamic>.from(json),
      observaciones: (json['observaciones'] ?? '').toString(),
      id: (json['id'] ?? '').toString(),
      cantidadDetectada: jsonToInt(
        json['cantidad_detectada'] ?? json['cantidadDetectada'],
      ),
      cantidadEsperada: jsonToInt(
        json['cantidad_esperada'] ?? json['cantidadEsperada'],
      ),
      diferencia: jsonToInt(json['diferencia']),
      estadoConteo: (json['estado_conteo'] ?? json['estadoConteo'] ?? '')
          .toString(),
      origen: (json['origen'] ?? 'lora').toString(),
      resumen: (json['resumen'] ?? '').toString(),
      fechaHoraInicio: jsonToDate(
        json['fecha_hora_inicio'] ?? json['fechaHoraInicio'],
      ),
      fechaHoraFin: jsonToDate(json['fecha_hora_fin'] ?? json['fechaHoraFin']),
    );
  }
}
