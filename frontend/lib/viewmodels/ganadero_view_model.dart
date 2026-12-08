import 'session_notifier.dart';

import '../data/models/alerta_model.dart';
import '../data/models/configuracion_sistema_model.dart';
import '../data/models/conteo_model.dart';
import '../data/models/dispositivo_conteo_model.dart';
import '../data/models/ganadero_dashboard_model.dart';
import '../data/repositories/ganadero_repository.dart';

class GanaderoViewModel extends SessionNotifier {
  GanaderoViewModel(this._repository);

  final GanaderoRepository _repository;

  GanaderoDashboardModel? _dashboard;
  List<ConteoModel> _historial = [];
  List<AlertaModel> _alertas = [];

  bool _isLoadingDashboard = false;
  bool _isLoadingHistorial = false;
  bool _isLoadingAlertas = false;
  bool _isSavingConfig = false;
  bool _isRegisteringCount = false;

  String? _errorMessage;

  GanaderoDashboardModel? get dashboard => _dashboard;
  List<ConteoModel> get historial => _historial;
  List<AlertaModel> get alertas => _alertas;
  ConfiguracionSistemaModel? get configuracion => _dashboard?.configuracion;
  DispositivoConteoModel? get dispositivo => _dashboard?.dispositivo;

  bool get isLoadingDashboard => _isLoadingDashboard;
  bool get isLoadingHistorial => _isLoadingHistorial;
  bool get isLoadingAlertas => _isLoadingAlertas;
  bool get isSavingConfig => _isSavingConfig;
  bool get isRegisteringCount => _isRegisteringCount;
  String? get errorMessage => _errorMessage;

  Future<void> loadDashboard({bool refresh = true}) async {
    if (disposed || _isLoadingDashboard || (!refresh && _dashboard != null)) {
      return;
    }
    try {
      _isLoadingDashboard = true;
      _errorMessage = null;
      notifyListeners();

      _dashboard = await _repository.obtenerDashboard();
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('Exception: ', '');
    } finally {
      _isLoadingDashboard = false;
      notifyListeners();
    }
  }

  bool get hasMoreHistorial => _repository.conteosCursor != null;
  bool get hasMoreAlertas => _repository.alertasCursor != null;
  Future<void> loadHistorial({bool more = false}) async {
    if (disposed || _isLoadingHistorial || (more && !hasMoreHistorial)) return;
    final scope = _repository.scopedPath('conteos');
    var reload = false;
    try {
      _isLoadingHistorial = true;
      _errorMessage = null;
      notifyListeners();

      final items = await _repository.listarConteos(
        cursor: more ? _repository.conteosCursor : null,
      );
      if (scope != _repository.scopedPath('conteos')) {
        reload = true;
        _repository.conteosCursor = null;
      } else if (!disposed) {
        _historial = more ? [..._historial, ...items] : items;
      }
    } catch (e) {
      if (scope != _repository.scopedPath('conteos')) {
        reload = true;
        _repository.conteosCursor = null;
      } else {
        _errorMessage = e.toString().replaceFirst('Exception: ', '');
      }
    } finally {
      _isLoadingHistorial = false;
      notifyListeners();
    }
    if (reload && !disposed) await loadHistorial();
  }

  Future<void> loadAlertas({bool more = false}) async {
    if (disposed || _isLoadingAlertas || (more && !hasMoreAlertas)) return;
    try {
      _isLoadingAlertas = true;
      _errorMessage = null;
      notifyListeners();

      final items = await _repository.listarAlertas(
        cursor: more ? _repository.alertasCursor : null,
      );
      _alertas = more ? [..._alertas, ...items] : items;
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('Exception: ', '');
    } finally {
      _isLoadingAlertas = false;
      notifyListeners();
    }
  }

  Future<bool> guardarConfiguracion({
    required String nombreFinca,
    required int cantidadEsperada,
  }) async {
    if (disposed || _isSavingConfig) return false;
    try {
      _isSavingConfig = true;
      _errorMessage = null;
      notifyListeners();

      await _repository.guardarConfiguracion(
        ConfiguracionSistemaModel(
          id: 'general',
          nombreFinca: nombreFinca,
          cantidadEsperada: cantidadEsperada,
        ),
      );

      await loadDashboard();
      return true;
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
      return false;
    } finally {
      _isSavingConfig = false;
      notifyListeners();
    }
  }

  Future<ConteoModel?> registrarConteoReal({
    required String proof,
    required String sessionId,
  }) async {
    if (disposed || _isRegisteringCount) return null;
    try {
      _isRegisteringCount = true;
      _errorMessage = null;
      notifyListeners();

      final conteo = await _repository.registrarConteoReal(
        proof: proof,
        sessionId: sessionId,
      );
      await Future.wait([loadDashboard(), loadHistorial(), loadAlertas()]);
      return conteo;
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
      return null;
    } finally {
      _isRegisteringCount = false;
      notifyListeners();
    }
  }

  Future<ConteoModel> obtenerConteoDetalle(String conteoId) {
    return _repository.obtenerConteoDetalle(conteoId);
  }

  Future<bool> marcarAlertaLeida(String alertaId) async {
    try {
      _errorMessage = null;
      notifyListeners();

      await _repository.marcarAlertaLeida(alertaId);
      await Future.wait([loadDashboard(), loadAlertas()]);
      return true;
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
      return false;
    }
  }

  void clearError() {
    _errorMessage = null;
    notifyListeners();
  }
}
