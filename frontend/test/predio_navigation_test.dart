import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/conteo_model.dart';
import 'package:frontend/data/models/usuario_model.dart';
import 'package:frontend/data/repositories/auth_repository.dart';
import 'package:frontend/data/repositories/ganadero_repository.dart';
import 'package:frontend/data/services/api_client.dart';
import 'package:frontend/data/services/esp32_ble_bridge_service.dart';
import 'package:frontend/viewmodels/auth_view_model.dart';
import 'package:frontend/viewmodels/ganadero_view_model.dart';
import 'package:frontend/views/auth_gate.dart';
import 'package:frontend/views/ganadero/finca_workspace_page.dart';
import 'package:frontend/views/ganadero/conteo_detalle_page.dart';
import 'package:frontend/views/ganadero/count_scope_selector.dart';
import 'package:frontend/views/ganadero/estado_dispositivo_page.dart';
import 'package:frontend/views/ganadero/ganadero_dashboard_page.dart';
import 'package:frontend/views/ganadero/ganadero_nav.dart';
import 'package:frontend/views/ganadero/global_history_page.dart';
import 'package:frontend/views/ganadero/widgets/ganadero_widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

class UnusedAuthRepository implements AuthRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestAuth extends AuthViewModel {
  TestAuth() : super(UnusedAuthRepository());
  UsuarioModel? user = const UsuarioModel(
    uid: 'u1',
    nombre: 'Ana',
    apellidos: 'Pérez',
    cedulaIdentidad: 1,
    correo: 'a@b.c',
    telefono: 1,
    rol: 'usuario',
    estado: 'activo',
  );
  @override
  UsuarioModel? get currentUser => user;
  @override
  bool get isAuthenticated => user != null;
  @override
  bool get isInitializing => false;
  void switchUser(String? uid) {
    user = uid == null ? null : user!.copyWith(uid: uid);
    notifyListeners();
  }
}

class TestBridge extends ChangeNotifier implements Esp32BleBridgeService {
  JetsonCountSnapshot? snapshot;
  bool busy = false;
  bool connected = false;
  Completer<void>? disconnectGate;
  bool sending = false;
  @override
  int? sessionExpectedCount;
  @override
  JetsonCountSnapshot? get latestCountStatus => snapshot;
  @override
  JetsonStatusSnapshot? get latestJetsonStatus => null;
  @override
  bool get isBusy => busy;
  @override
  bool get isSending => sending;
  @override
  bool get isConnected => connected;
  @override
  Esp32BleBridgeState get state => Esp32BleBridgeState.idle;
  @override
  String? get errorMessage => null;
  @override
  List<Esp32BleBridgeEvent> get events => [];
  @override
  int? get lastValidCount => snapshot?.countValue;
  @override
  DateTime? get lastCountAt => snapshot?.receivedAt;
  @override
  String? get countWarning => null;
  @override
  bool get finalizationPending => false;
  @override
  bool get hasUnresolvedCount =>
      snapshot?.running == true ||
      snapshot?.busy == true ||
      snapshot?.finalResult == true;
  int disconnectCalls = 0;
  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    await disconnectGate?.future;
    connected = false;
    notifyListeners();
  }

  @override
  Future<void> stopCounting() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  void update(String? status, {int expected = 12}) {
    snapshot = status == null
        ? null
        : JetsonCountSnapshot(
            fields: {
              'status': status,
              'count': '10',
              'session': 'session-1',
              if (status == 'RESULT') 'proof': 'signed',
            },
            receivedAt: DateTime.now(),
            rawMessage: 'test',
          );
    sessionExpectedCount = expected;
    notifyListeners();
  }
}

final record = ConteoModel.fromJson({
  'id': '1234567890abcdef',
  'cantidad_detectada': 10,
  'cantidad_esperada': 12,
  'diferencia': -2,
  'nombre_finca': 'Finca histórica',
  'nombre_predio': 'Predio histórico',
  'predio_id': 'p1',
  'tropa_nombre': 'Novillos',
  'municipio': 'San José',
  'uso': 'Pastoreo',
  'superficie_ha': 23,
  'operador_nombre': 'Ana Pérez',
  'device_id': 'equipo-7',
  'lugar_paso': 'Puerta norte',
  'observaciones': 'Llovió durante el paso.',
  'fecha_guardado': '2026-11-05T14:39:00Z',
  'estado_sesion': 'STOPPED',
  'resultado_autenticado': true,
  'duracion_segundos': 480,
  'tropas_incluidas': ['t1'],
  'tropas_incluidas_nombres': [
    {'id': 't1', 'nombre': 'Novillos'},
  ],
});

class Fixture {
  final requests = <Uri>[];
  final auth = TestAuth();
  final bridge = TestBridge();
  Map<String, dynamic>? activeSession;
  Map<String, dynamic>? resumenPredio;
  late final ApiClient client;
  late final GanaderoRepository repo;
  late final GanaderoViewModel vm;
  Fixture() {
    client = ApiClient.withProviders(
      tokenProvider: () async => 'token',
      uidProvider: () => 'u1',
      baseUrl: 'https://example.test',
      client: MockClient((r) async {
        requests.add(r.url);
        final path = r.url.path;
        final dynamic data = path.endsWith('/finca')
            ? {
                'finca': {'id': 'general', 'nombre': 'Finca'},
              }
            : path.endsWith('/sesion-activa')
            ? {'sesion': activeSession}
            : path.endsWith('/conteo-contexto')
            ? {
                'contexto': {
                  'predio_id': 'p1',
                  'tropa_id': null,
                  'cantidad_esperada': 12,
                },
              }
            : path.endsWith('/predios/p1')
            ? {
                'predio': {'id': 'p1', 'nombre': 'Predio actual'},
              }
            : path.endsWith('/predios')
            ? {
                'predios': [
                  {'id': 'p1', 'nombre': 'Primero'},
                  {'id': 'p2', 'nombre': 'Segundo'},
                ],
              }
            : path.endsWith('/movimientos')
            ? {'movimientos': []}
            : path.endsWith('/dashboard')
            ? {
                'configuracion': {
                  'nombre_finca': 'Actual',
                  'cantidad_esperada': 300,
                },
                'conteos_recientes': [],
                'alertas_recientes': [],
                if (resumenPredio != null) 'resumen_predio': resumenPredio,
              }
            : path.endsWith('/tropas')
            ? {
                'tropas': [
                  {'id': 't1', 'nombre': 'Novillos', 'tipo': 'general'},
                ],
              }
            : path.endsWith('/existencias')
            ? {
                'existencias': [
                  {'predio_id': 'p1', 'tropa_id': 't1', 'cantidad': 12},
                ],
              }
            : path.endsWith('/alertas')
            ? {'alertas': []}
            : path.endsWith('/conteos') ||
                  path.endsWith('/conteos/ultimos-por-predio')
            ? {'conteos': []}
            : {'conteo': record.contexto};
        return http.Response(
          jsonEncode(data),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    repo = GanaderoRepository(apiClient: client)
      ..selectPredio({'id': 'p1', 'nombre': 'Predio actual'});
    vm = GanaderoViewModel(repo);
  }
  Widget app(Widget child) => MultiProvider(
    providers: [
      ChangeNotifierProvider<AuthViewModel>.value(value: auth),
      Provider<GanaderoRepository>.value(value: repo),
      ChangeNotifierProvider<Esp32BleBridgeService>.value(value: bridge),
      ChangeNotifierProvider<GanaderoViewModel>.value(value: vm),
    ],
    child: MaterialApp(home: child),
  );
  void dispose() {
    vm.dispose();
    bridge.dispose();
    auth.dispose();
    client.close();
  }
}

void main() {
  testWidgets(
    'shell loads only visited tabs and retains them without reloading',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const GanaderoShellPage()));
      await tester.pumpAndSettle();
      debugPrint(
        'Opening requests: ${f.requests.map((uri) => uri.path).toList()}',
      );
      expect(
        f.requests.where((uri) => uri.path.endsWith('/dashboard')),
        hasLength(1),
      );
      expect(f.requests.where((uri) => uri.path.endsWith('/conteos')), isEmpty);
      expect(f.requests.where((uri) => uri.path.endsWith('/alertas')), isEmpty);
      expect(
        f.requests.where((uri) => uri.path.endsWith('/movimientos')),
        isEmpty,
      );
      expect(
        find.byType(CountScopeSelector, skipOffstage: false),
        findsNothing,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(GanaderoBottomNavBar),
          matching: find.text('Historial'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        f.requests.where((uri) => uri.path.endsWith('/conteos')),
        hasLength(1),
      );
      expect(
        f.requests.where((uri) => uri.path.endsWith('/alertas')),
        hasLength(1),
      );
      expect(
        f.requests.where((uri) => uri.path.endsWith('/dashboard')),
        hasLength(1),
      );
      final calls = f.requests.length;
      for (final label in ['Resumen', 'Historial']) {
        await tester.tap(
          find.descendant(
            of: find.byType(GanaderoBottomNavBar),
            matching: find.text(label),
          ),
        );
        await tester.pumpAndSettle();
      }
      expect(f.requests, hasLength(calls));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'return waits for BLE release before clearing predio and opening another',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      f.repo.clearPredio();
      await tester.pumpWidget(f.app(const AuthGate()));
      await tester.pumpAndSettle();
      final open = tester
          .widget<FincaWorkspacePage>(find.byType(FincaWorkspacePage))
          .onOpenPredio;
      final first = open({'id': 'p1', 'nombre': 'Primero'});
      await tester.pumpAndSettle();
      f.bridge.connected = true;
      f.bridge.disconnectGate = Completer<void>();
      f.bridge.notifyListeners();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Volver a Mi finca'));
      await tester.pumpAndSettle();
      expect(find.byType(GanaderoShellPage), findsOneWidget);
      expect(f.repo.selectedPredio!['id'], 'p1');
      expect(f.bridge.disconnectCalls, 1);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(f.bridge.disconnectCalls, 1);
      f.bridge.disconnectGate!.complete();
      await tester.pumpAndSettle();
      await first;
      expect(find.byType(GanaderoShellPage), findsNothing);
      expect(f.repo.selectedPredio, isNull);
      expect(f.bridge.isConnected, isFalse);
      f.bridge.disconnectGate = null;
      final second = open({'id': 'p2', 'nombre': 'Segundo'});
      await tester.pumpAndSettle();
      expect(f.repo.selectedPredio!['id'], 'p2');
      expect(f.bridge.isConnected, isFalse);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await second;
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'global history opens from the end of history without changing predio scope',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const GanaderoShellPage()));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(GanaderoBottomNavBar),
          matching: find.text('Historial'),
        ),
      );
      await tester.pumpAndSettle();
      final link = find.text('Historial anterior / todos');
      final scroll = find
          .descendant(
            of: find.byKey(const PageStorageKey('Historial-scroll')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(link, 240, scrollable: scroll);
      final linkOffset = tester.getTopLeft(link).dy;
      expect(
        linkOffset,
        greaterThan(tester.getTopLeft(find.byType(ExpansionTile)).dy),
      );
      f.requests.clear();
      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(find.byType(GlobalHistoryPage), findsOneWidget);
      final query = f.requests.singleWhere(
        (uri) => uri.path.endsWith('/conteos'),
      );
      expect(query.queryParameters.containsKey('predio_id'), isFalse);
      expect(query.queryParameters.containsKey('tropa_id'), isFalse);
      expect(f.repo.selectedPredio!['id'], 'p1');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(GlobalHistoryPage), findsNothing);
      expect(
        tester
            .widget<GanaderoBottomNavBar>(find.byType(GanaderoBottomNavBar))
            .currentIndex,
        2,
      );
      expect(f.repo.selectedPredio!['id'], 'p1');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'empty history opens count and keeps alerts available on demand',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const GanaderoShellPage()));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(GanaderoBottomNavBar),
          matching: find.text('Historial'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sin alertas'), findsNothing);
      final alerts = find.text('Alertas del predio');
      final historyScroll = find
          .descendant(
            of: find.byKey(const PageStorageKey('Historial-scroll')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(alerts, 180, scrollable: historyScroll);
      await tester.tap(alerts);
      await tester.pumpAndSettle();
      expect(find.text('Sin alertas'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Ir a Conteo'),
        -180,
        scrollable: historyScroll,
      );
      await tester.tap(find.text('Ir a Conteo'));
      await tester.pumpAndSettle();
      expect(find.byType(EstadoDispositivoPage), findsOneWidget);
      expect(f.repo.selectedPredio!['id'], 'p1');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'each tab names its section and preserves count state on return',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const GanaderoShellPage()));
      await tester.pumpAndSettle();
      for (final label in ['Conteo', 'Historial', 'Predio', 'Resumen']) {
        await tester.tap(
          find.descendant(
            of: find.byType(GanaderoBottomNavBar),
            matching: find.text(label),
          ),
        );
        await tester.pumpAndSettle();
        final header = find.byType(PredioTopBar);
        expect(
          find.descendant(
            of: header,
            matching: find.text(label == 'Predio' ? 'Ficha del predio' : label),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: header, matching: find.text('Predio actual')),
          findsOneWidget,
        );
        expect(f.repo.selectedPredio!['id'], 'p1');
      }
      await tester.tap(
        find.descendant(
          of: find.byType(GanaderoBottomNavBar),
          matching: find.text('Conteo'),
        ),
      );
      await tester.pumpAndSettle();
      final countState = tester.state(find.byType(EstadoDispositivoPage));
      await tester.tap(
        find.descendant(
          of: find.byType(GanaderoBottomNavBar),
          matching: find.text('Historial'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(GanaderoBottomNavBar),
          matching: find.text('Conteo'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        identical(tester.state(find.byType(EstadoDispositivoPage)), countState),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'blocked toolbar return offers a direct route to the pending count',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const GanaderoShellPage()));
      await tester.pumpAndSettle();
      f.bridge.update('RESULT');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Volver a Mi finca'));
      await tester.pumpAndSettle();
      expect(find.byType(GanaderoDashboardPage), findsOneWidget);
      await tester.tap(find.text('Ir al conteo'));
      await tester.pumpAndSettle();
      expect(find.byType(EstadoDispositivoPage), findsOneWidget);
      expect(f.bridge.latestCountStatus!.finalResult, isTrue);
      expect(f.repo.selectedPredio!['id'], 'p1');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('long predio names and enlarged text fit the navigation header', (
    tester,
  ) async {
    final f = Fixture();
    addTearDown(f.dispose);
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      f.app(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
          child: Builder(
            builder: (context) => Scaffold(
              appBar: PredioTopBar(
                context: context,
                section: 'Historial',
                predioName: 'Naranjal de la Quebrada Grande del Norte',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Volver a Mi finca'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'AuthGate opens a new VM for each predio and clears scope on return',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      f.repo.clearPredio();
      await tester.pumpWidget(f.app(const AuthGate()));
      await tester.pumpAndSettle();
      final open = tester
          .widget<FincaWorkspacePage>(find.byType(FincaWorkspacePage))
          .onOpenPredio;
      final first = open({'id': 'p1', 'nombre': 'Primero'});
      await tester.pumpAndSettle();
      final firstVm = Provider.of<GanaderoViewModel>(
        tester.element(find.byType(GanaderoShellPage)),
        listen: false,
      );
      expect(identical(firstVm, f.vm), isFalse);
      expect(f.repo.selectedPredio!['id'], 'p1');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await first;
      expect(f.repo.selectedPredio, isNull);
      final second = open({'id': 'p2', 'nombre': 'Segundo'});
      await tester.pumpAndSettle();
      final secondVm = Provider.of<GanaderoViewModel>(
        tester.element(find.byType(GanaderoShellPage)),
        listen: false,
      );
      expect(identical(firstVm, secondVm), isFalse);
      expect(f.repo.selectedPredio!['id'], 'p2');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await second;
    },
  );
  testWidgets(
    'AuthGate refuses predio selection while bridge has an unsaved result',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      f.repo.clearPredio();
      f.bridge.update('RESULT');
      await tester.pumpWidget(f.app(const AuthGate()));
      await tester.pumpAndSettle();
      await tester
          .widget<FincaWorkspacePage>(find.byType(FincaWorkspacePage))
          .onOpenPredio({'id': 'p2', 'nombre': 'Segundo'});
      await tester.pumpAndSettle();
      expect(find.byType(GanaderoShellPage), findsNothing);
      expect(f.repo.selectedPredio, isNull);
    },
  );
  testWidgets(
    'AuthGate blocks another predio when the backend reports an active count',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      f.repo.clearPredio();
      f.activeSession = {
        'predio_id': 'p2',
        'nombre_predio': 'Segundo',
        'session_id': 'session-1',
      };
      await tester.pumpWidget(f.app(const AuthGate()));
      await tester.pumpAndSettle();
      await tester
          .widget<FincaWorkspacePage>(find.byType(FincaWorkspacePage))
          .onOpenPredio({'id': 'p1', 'nombre': 'Primero'});
      await tester.pumpAndSettle();
      expect(find.byType(GanaderoShellPage), findsNothing);
      expect(f.repo.selectedPredio, isNull);
      expect(
        find.textContaining('Hay un conteo activo en Segundo'),
        findsOneWidget,
      );
    },
  );
  for (final nextUid in [null, 'u2']) {
    testWidgets(
      'Auth UID $nextUid removes shell and details even with an unsaved count',
      (tester) async {
        final f = Fixture();
        addTearDown(f.dispose);
        f.repo.clearPredio();
        await tester.pumpWidget(f.app(const AuthGate()));
        await tester.pumpAndSettle();
        final pending = tester
            .widget<FincaWorkspacePage>(find.byType(FincaWorkspacePage))
            .onOpenPredio({'id': 'p1', 'nombre': 'Primero'});
        await tester.pumpAndSettle();
        final shellContext = tester.element(find.byType(GanaderoShellPage));
        final vm = Provider.of<GanaderoViewModel>(shellContext, listen: false);
        Navigator.of(shellContext).push(
          MaterialPageRoute<void>(
            builder: (_) => ChangeNotifierProvider<GanaderoViewModel>.value(
              value: vm,
              child: ConteoDetallePage(conteoId: record.id),
            ),
          ),
        );
        await tester.pumpAndSettle();
        f.bridge.update('RESULT');
        f.auth.switchUser(nextUid);
        await tester.pumpAndSettle();
        await pending;
        expect(find.byType(GanaderoShellPage), findsNothing);
        expect(find.byType(ConteoDetallePage), findsNothing);
        expect(f.repo.selectedPredio, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  }
  test('predio locks every active/unsaved state and unlocks after save', () {
    final b = TestBridge();
    expect(isPredioCountLocked(b), isFalse);
    for (final status in ['STARTED', 'RUNNING', 'BUSY', 'RESULT']) {
      b.update(status);
      expect(isPredioCountLocked(b), isTrue, reason: status);
    }
    b.update(null);
    b.busy = true;
    expect(isPredioCountLocked(b), isTrue);
    b.busy = false;
    b.sending = true;
    expect(isPredioCountLocked(b), isTrue);
    b.sending = false;
    expect(isPredioCountLocked(b), isFalse);
    b.dispose();
  });
  testWidgets('normal shell back returns directly to workspace from any tab', (
    tester,
  ) async {
    final f = Fixture();
    addTearDown(f.dispose);
    await tester.pumpWidget(
      f.app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const GanaderoShellPage(),
                ),
              ),
              child: const Text('Workspace'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Predio').last);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Workspace'), findsOneWidget);
    expect(find.text('¿Salir de BoviSense?'), findsNothing);
  });
  testWidgets('shell blocks back during active count and unsaved result', (
    tester,
  ) async {
    final f = Fixture();
    addTearDown(f.dispose);
    await tester.pumpWidget(
      f.app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const GanaderoShellPage(),
                ),
              ),
              child: const Text('Workspace'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Workspace'));
    await tester.pumpAndSettle();
    for (final status in ['RUNNING', 'BUSY', 'RESULT']) {
      f.bridge.update(status);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(GanaderoShellPage), findsOneWidget);
    }
    f.bridge.update(null);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Workspace'), findsOneWidget);
  });
  testWidgets('count screen shows backend expected before starting', (
    tester,
  ) async {
    final f = Fixture();
    addTearDown(f.dispose);
    await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
    await tester.pumpAndSettle();
    expect(
      find.text('Cantidad declarada para este conteo: 12 cabezas'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('count-expected-preview')), findsOneWidget);
  });
  testWidgets(
    'predio summary shows present cattle, herds and pending differences',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      f.resumenPredio = {
        'nombre': 'Predio actual',
        'municipio': 'San José',
        'superficie_ha': 23,
        'uso': 'rotacion',
        'ganado_presente': 12,
        'existencias': [
          {'tropa_id': 't1', 'tropa_nombre': 'Novillos', 'cantidad': 12},
        ],
        'ultimo_conteo': null,
      };
      await tester.pumpWidget(f.app(const GanaderoDashboardPage()));
      await tester.pumpAndSettle();
      expect(find.text('Ganado presente: 12 cabezas'), findsOneWidget);
      expect(find.text('Novillos (Tropa general): 12 cabezas'), findsOneWidget);
      expect(find.text('Diferencias pendientes: ninguna'), findsOneWidget);
    },
  );

  for (final status in ['RUNNING', 'RESULT']) {
    testWidgets(
      '$status uses the ticket expected count instead of predio total',
      (tester) async {
        final f = Fixture();
        addTearDown(f.dispose);
        f.bridge.update(status, expected: 12);
        await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
        await tester.pumpAndSettle();
        final expected = status == 'RUNNING'
            ? tester.widget<LiveCountCard>(find.byType(LiveCountCard)).expected
            : tester.widget<ResultHero>(find.byType(ResultHero)).expected;
        expect(f.vm.configuracion!.cantidadEsperada, 300);
        expect(expected, 12);
        if (status != 'RUNNING') {
          expect(tester.widget<ResultHero>(find.byType(ResultHero)).diff, -2);
        }
        final selector = tester.widget<CountScopeSelector>(
          find.byType(CountScopeSelector),
        );
        expect(selector.hasResult, status == 'RESULT');
        expect(selector.locked, status == 'RUNNING');
      },
    );
  }
  testWidgets(
    'missing ticket expected never falls back to whole predio during a session',
    (tester) async {
      final f = Fixture();
      addTearDown(f.dispose);
      f.bridge.update('RUNNING');
      f.bridge.sessionExpectedCount = null;
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(
        tester.widget<LiveCountCard>(find.byType(LiveCountCard)).expected,
        0,
      );
    },
  );
  testWidgets('history card includes saved identity, scope and inventory', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: HistoryItem(conteo: record)),
      ),
    );
    for (final text in [
      'Predio histórico',
      'Novillos',
      'Guardado · #12345678',
      'Detectado 10 · Declarado 12',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
  });
  testWidgets('detail renders saved context and catches PDF plugin failures', (
    tester,
  ) async {
    final f = Fixture();
    addTearDown(f.dispose);
    tester.view.physicalSize = const Size(600, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('net.nfet.printing'), (
          call,
        ) async {
          throw PlatformException(code: 'unavailable');
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('net.nfet.printing'),
            null,
          ),
    );
    await tester.pumpWidget(f.app(ConteoDetallePage(conteoId: record.id)));
    await tester.pumpAndSettle();
    for (final text in [
      'Finca histórica',
      'Predio histórico',
      'San José',
      'Pastoreo',
      '23',
      'Ana Pérez',
      'equipo-7',
      'Puerta norte',
      'Llovió durante el paso.',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
    await tester.ensureVisible(find.text('Exportar PDF'));
    await tester.tap(find.text('Exportar PDF'));
    await tester.pumpAndSettle();
    expect(
      find.text('No se pudo exportar el PDF. Vuelve a intentarlo.'),
      findsOneWidget,
    );
    expect(find.text('Exportar PDF'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
