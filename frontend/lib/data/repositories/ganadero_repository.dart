import '../models/alerta_model.dart';
import '../models/configuracion_sistema_model.dart';
import '../models/conteo_model.dart';
import '../models/dispositivo_conteo_model.dart';
import '../models/ganadero_dashboard_model.dart';
import '../services/api_client.dart';
import 'dart:typed_data';

class GanaderoRepository {
  GanaderoRepository({required ApiClient apiClient}) : _apiClient = apiClient;

  final ApiClient _apiClient;
  Map<String, dynamic>? selectedPredio;
  String? selectedTropaId;
  String observacionesConteo = '';
  String observacionesFinales = '';
  String lugarConteo = '';
  String? historialTropaId;
  String? historialDesde;
  String? historialHasta;
  int contextGeneration = 0;
  void selectPredio(Map<String, dynamic> predio) {
    selectedPredio = Map.of(predio);
    selectedTropaId = null;
    observacionesConteo = '';
    observacionesFinales = '';
    lugarConteo = '';
    historialTropaId = historialDesde = historialHasta = null;
    conteosCursor = alertasCursor = null;
    contextGeneration++;
  }

  void clearPredio() {
    selectedPredio = null;
    selectedTropaId = null;
    observacionesConteo = '';
    observacionesFinales = '';
    lugarConteo = '';
    conteosCursor = alertasCursor = null;
    contextGeneration++;
  }

  void updateSelectedPredio(Map<String, dynamic> predio) {
    selectedPredio = Map.of(predio);
  }

  Future<Map<String, dynamic>> obtenerPredio(String id) async {
    final response = await farmGet('/predios/${Uri.encodeComponent(id)}');
    return Map<String, dynamic>.from(response['predio'] as Map);
  }

  /// La asignación vigente requiere saldo positivo y un tipo compatible con
  /// el uso actual del predio. Los saldos históricos en cero no son asignaciones.
  Future<List<Map<String, dynamic>>> tropasAsignadasAlPredio(
    String predioId,
  ) async {
    final values = await Future.wait([
      obtenerPredio(predioId),
      farmGet('/tropas'),
      farmGet('/existencias'),
    ]);
    final predio = values[0];
    if (predio['id'] != predioId || predio['archivado'] == true) {
      throw Exception('El predio ya no está disponible. Vuelve a Mi finca.');
    }
    final uso = predio['uso'] ?? 'mixto';
    if (!['rotacion', 'engorda', 'mixto'].contains(uso)) {
      throw Exception('Revisa el uso del predio antes de contar.');
    }
    List<Map<String, dynamic>> records(dynamic value) {
      if (value is! List || value.any((item) => item is! Map)) {
        throw const FormatException(
          'No se pudo leer el inventario del predio.',
        );
      }
      return value
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();
    }

    final present = <String>{};
    for (final stock in records(values[2]['existencias'])) {
      if (stock['predio_id'] != predioId) continue;
      final quantity = stock['cantidad'];
      if (quantity is! num ||
          !quantity.isFinite ||
          quantity != quantity.roundToDouble() ||
          quantity < 0 ||
          quantity > 1000000 ||
          stock['tropa_id'] is! String) {
        throw const FormatException('Revisa las existencias del predio.');
      }
      if (quantity > 0) present.add(stock['tropa_id'] as String);
    }
    return records(values[1]['tropas']).where((tropa) {
      final tipo = tropa['tipo'] == 'engorda' ? 'engorda' : 'general';
      return present.contains(tropa['id']) &&
          (uso == 'mixto' ||
              (uso == 'rotacion' && tipo == 'general') ||
              (uso == 'engorda' && tipo == 'engorda'));
    }).toList();
  }

  Future<Map<String, dynamic>> contextoConteo({
    required String predioId,
    String? tropaId,
  }) async {
    final params = <String, String>{
      'predio_id': predioId,
      if (tropaId != null) 'tropa_id': tropaId,
    };
    final response = await _apiClient.get(
      '/api/ganadero/conteo-contexto?${Uri(queryParameters: params).query}',
    );
    if (response is! Map<String, dynamic> ||
        response['contexto'] is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend para el contexto.');
    }
    return Map<String, dynamic>.from(response['contexto'] as Map);
  }

  Future<Map<String, dynamic>?> sesionActiva() async {
    final response = await farmGet('/sesion-activa');
    final session = response['sesion'];
    if (session == null) return null;
    if (session is! Map) {
      throw Exception('Respuesta inválida del backend para la sesión activa.');
    }
    return Map<String, dynamic>.from(session);
  }

  Future<Map<String, dynamic>> listarMovimientos({
    String? predioId,
    String? cursor,
    int limit = 30,
  }) async {
    final params = <String, String>{
      'limit': limit.toString(),
      if (predioId != null) 'predio_id': predioId,
      if (cursor != null) 'cursor': cursor,
    };
    return farmGet('/movimientos?${Uri(queryParameters: params).query}');
  }

  Future<Map<String, dynamic>> farmGet(String path) async =>
      Map<String, dynamic>.from(await _apiClient.get('/api/ganadero$path'));
  Future<Map<String, dynamic>> farmPost(
    String path,
    Map<String, dynamic> body,
  ) async => Map<String, dynamic>.from(
    await _apiClient.post('/api/ganadero$path', body),
  );
  Future<Map<String, dynamic>> farmPut(
    String path,
    Map<String, dynamic> body,
  ) async => Map<String, dynamic>.from(
    await _apiClient.put('/api/ganadero$path', body),
  );
  Future<Map<String, dynamic>> farmDelete(String path) async =>
      Map<String, dynamic>.from(await _apiClient.delete('/api/ganadero$path'));
  Future<void> uploadPredioPhoto(String id, Uint8List bytes, String mime) =>
      _apiClient.upload(
        '/api/ganadero/predios/${Uri.encodeComponent(id)}/fotos',
        bytes,
        mime,
      );
  String scopedPath(String path, {String? cursor}) {
    final params = <String, String>{
      if (selectedPredio != null) 'predio_id': selectedPredio!['id'].toString(),
      if (cursor != null) 'cursor': cursor,
      if (path == 'conteos' && historialTropaId != null)
        'tropa_id': historialTropaId!,
      if (path == 'conteos' && historialDesde != null) 'desde': historialDesde!,
      if (path == 'conteos' && historialHasta != null) 'hasta': historialHasta!,
    };
    return '/api/ganadero/$path${params.isEmpty ? '' : '?${Uri(queryParameters: params).query}'}';
  }

  GanaderoRepository newSession() => GanaderoRepository(apiClient: _apiClient);
  String get apiBaseOrigin => _apiClient.baseOrigin;
  Future<Map<String, dynamic>> synchronizeClock(
    Map<String, dynamic> input,
  ) async => Map<String, dynamic>.from(
    await _apiClient.post('/api/ganadero/iot/sincronizacion', input),
  );
  String? conteosCursor;
  String? alertasCursor;
  Future<Map<String, dynamic>> issueCommand(
    String command,
    String requestId, {
    String? sessionId,
  }) async => Map<String, dynamic>.from(
    await _apiClient.post('/api/ganadero/iot/comandos', {
      'command': command,
      'request_id': requestId,
      if (sessionId != null) 'session_id': sessionId,
      if (selectedPredio != null) 'predio_id': selectedPredio!['id'],
      if (selectedTropaId != null) 'tropa_id': selectedTropaId,
      if (lugarConteo.isNotEmpty) 'lugar_paso': lugarConteo,
      if (command == 'INICIARCONTEO' && observacionesConteo.isNotEmpty)
        'observaciones_iniciales': observacionesConteo,
    }),
  );
  Future<Map<String, dynamic>> verifyResponse(String frame) async =>
      Map<String, dynamic>.from(
        await _apiClient.post('/api/ganadero/iot/respuestas', {'frame': frame}),
      );

  Future<GanaderoDashboardModel> obtenerDashboard() async {
    final response = await _apiClient.get(scopedPath('dashboard'));

    if (response is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend para el dashboard.');
    }

    return GanaderoDashboardModel.fromJson(response);
  }

  Future<ConfiguracionSistemaModel?> obtenerConfiguracion() async {
    final response = await _apiClient.get('/api/ganadero/configuracion');

    if (response is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend para la configuración.');
    }

    final configuracion = response['configuracion'];
    if (configuracion == null) return null;

    return ConfiguracionSistemaModel.fromJson(
      Map<String, dynamic>.from(configuracion as Map),
    );
  }

  Future<ConfiguracionSistemaModel> guardarConfiguracion(
    ConfiguracionSistemaModel configuracion,
  ) async {
    final response = await _apiClient.put(
      '/api/ganadero/configuracion',
      configuracion.toJson(),
    );

    if (response is! Map<String, dynamic>) {
      throw Exception(
        'Respuesta inválida del backend al guardar configuración.',
      );
    }

    return ConfiguracionSistemaModel.fromJson(
      Map<String, dynamic>.from(response['configuracion'] as Map),
    );
  }

  Future<DispositivoConteoModel> obtenerDispositivo() async {
    final response = await _apiClient.get('/api/ganadero/dispositivo');

    if (response is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend para el dispositivo.');
    }

    return DispositivoConteoModel.fromJson(
      Map<String, dynamic>.from(response['dispositivo'] as Map),
    );
  }

  Future<ConteoModel> registrarConteoReal({
    required String proof,
    required String sessionId,
  }) async {
    final response = await _apiClient.post('/api/ganadero/conteos', {
      'proof': proof,
      'session_id': sessionId,
      'observaciones': observacionesFinales,
    });

    if (response is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend al registrar conteo.');
    }

    return ConteoModel.fromJson(
      Map<String, dynamic>.from(response['conteo'] as Map),
    );
  }

  Future<List<ConteoModel>> listarConteos({String? cursor}) async {
    final generation = contextGeneration;
    final response = await _apiClient.get(
      scopedPath('conteos', cursor: cursor),
    );

    if (response is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend para el historial.');
    }

    if (generation != contextGeneration) {
      throw Exception('El predio ha cambiado.');
    }
    conteosCursor = response['next_cursor'] as String?;
    final data = (response['conteos'] as List<dynamic>? ?? []);
    return data
        .map((e) => ConteoModel.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  Future<ConteoModel> obtenerConteoDetalle(String conteoId) async {
    final response = await _apiClient.get(
      '/api/ganadero/conteos/${Uri.encodeComponent(conteoId)}',
    );

    if (response is! Map<String, dynamic>) {
      throw Exception(
        'Respuesta inválida del backend para el detalle del conteo.',
      );
    }

    return ConteoModel.fromJson(
      Map<String, dynamic>.from(response['conteo'] as Map),
    );
  }

  Future<List<AlertaModel>> listarAlertas({String? cursor}) async {
    final generation = contextGeneration;
    final response = await _apiClient.get(
      scopedPath('alertas', cursor: cursor),
    );

    if (response is! Map<String, dynamic>) {
      throw Exception('Respuesta inválida del backend para alertas.');
    }

    if (generation != contextGeneration) {
      throw Exception('El predio ha cambiado.');
    }
    alertasCursor = response['next_cursor'] as String?;
    final data = (response['alertas'] as List<dynamic>? ?? []);
    return data
        .map((e) => AlertaModel.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  Future<void> marcarAlertaLeida(String alertaId) async {
    await _apiClient.put(
      '/api/ganadero/alertas/${Uri.encodeComponent(alertaId)}/leer',
      {},
    );
  }
}
