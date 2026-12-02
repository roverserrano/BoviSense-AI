import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/theme/app_theme.dart';
import 'package:frontend/data/repositories/ganadero_repository.dart';
import 'package:frontend/data/services/api_client.dart';
import 'package:frontend/data/services/esp32_ble_bridge_service.dart';
import 'package:frontend/viewmodels/ganadero_view_model.dart';
import 'package:frontend/views/common/bovisense_ui.dart';
import 'package:frontend/views/ganadero/count_scope_selector.dart';
import 'package:frontend/views/ganadero/estado_dispositivo_page.dart';
import 'package:frontend/views/ganadero/history_filters.dart';
import 'package:frontend/views/ganadero/widgets/ganadero_widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

typedef Record = Map<String, dynamic>;

ThemeData renderTheme() {
  final theme = AppTheme.lightTheme;
  final labels = WidgetStatePropertyAll(
    theme.textTheme.labelLarge!.copyWith(fontFamily: 'Roboto'),
  );
  return theme.copyWith(
    appBarTheme: theme.appBarTheme.copyWith(
      titleTextStyle: theme.appBarTheme.titleTextStyle!.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: theme.filledButtonTheme.style!.copyWith(textStyle: labels),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: theme.elevatedButtonTheme.style!.copyWith(textStyle: labels),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: theme.outlinedButtonTheme.style!.copyWith(textStyle: labels),
    ),
    textButtonTheme: TextButtonThemeData(
      style: theme.textButtonTheme.style!.copyWith(textStyle: labels),
    ),
  );
}

http.Response jsonResponse(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

class ReadyBridge extends ChangeNotifier implements Esp32BleBridgeService {
  final commands = <String>[];
  Future<void> Function(String)? onCommand;
  bool pendingFinalization = false;
  bool connected = true;
  bool sending = false;
  JetsonCountSnapshot? count;
  @override
  JetsonCountSnapshot? get latestCountStatus => count;
  @override
  JetsonStatusSnapshot get latestJetsonStatus => JetsonStatusSnapshot(
    fields: const {},
    receivedAt: DateTime.now(),
    rawMessage: 'test-ready',
  );
  @override
  int? get sessionExpectedCount => 27;
  @override
  bool get isBusy => false;
  @override
  bool get isSending => sending;
  @override
  bool get isConnected => connected;
  @override
  Esp32BleBridgeState get state => Esp32BleBridgeState.connected;
  @override
  String? get errorMessage => null;
  @override
  List<Esp32BleBridgeEvent> get events => [];
  @override
  Future<void> sendCommand(String command) async {
    commands.add(command);
    await onCommand?.call(command);
  }

  @override
  int? get lastValidCount => count?.countValue;
  @override
  DateTime? get lastCountAt => count?.receivedAt;
  @override
  String? get countWarning => null;
  @override
  bool get finalizationPending => pendingFinalization;
  @override
  bool get hasUnresolvedCount =>
      count?.running == true ||
      count?.busy == true ||
      count?.finalResult == true;
  int disconnectCalls = 0;
  @override
  Future<void> disconnect() async {
    disconnectCalls++;
  }

  @override
  Future<void> stopCounting() async {
    await sendCommand('DETENERCONTEO');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ScopeFixture {
  String uso = 'mixto';
  String? failPath;
  final tropas = <Record>[
    {'id': 'g', 'nombre': 'General presente', 'tipo': 'general'},
    {'id': 'e', 'nombre': 'Engorda presente', 'tipo': 'engorda'},
    {'id': 'zero', 'nombre': 'Tropa retirada', 'tipo': 'general'},
    {'id': 'other', 'nombre': 'Otro predio', 'tipo': 'general'},
  ];
  final stocks = <Record>[
    {'predio_id': 'p1', 'tropa_id': 'g', 'cantidad': 12},
    {'predio_id': 'p1', 'tropa_id': 'e', 'cantidad': 15},
    {'predio_id': 'p1', 'tropa_id': 'zero', 'cantidad': 0},
    {'predio_id': 'p2', 'tropa_id': 'other', 'cantidad': 7},
  ];
  final requests = <http.Request>[];
  final bridge = ReadyBridge();
  Future<http.Response> Function(http.Request)? onContext;
  Future<http.Response> Function(http.Request)? onHistory;
  late final ApiClient client;
  late final GanaderoRepository repo;
  late final GanaderoViewModel vm;

  ScopeFixture() {
    client = ApiClient.withProviders(
      tokenProvider: () async => 'test-token',
      uidProvider: () => 'test-user',
      baseUrl: 'https://example.test',
      client: MockClient((request) async {
        requests.add(request);
        final path = request.url.path;
        if (path.endsWith(failPath ?? '!')) {
          return jsonResponse({'error': 'Sin conexión de prueba'}, 503);
        }
        if (path.endsWith('/conteo-contexto')) {
          if (onContext != null) return onContext!(request);
          return contextResponse(request);
        }
        if (path.endsWith('/conteos')) {
          if (onHistory != null) return onHistory!(request);
          return jsonResponse({'conteos': []});
        }
        if (path.contains('/predios/')) {
          return jsonResponse({
            'predio': {
              'id': path.split('/').last,
              'nombre': 'Naranjal I',
              'uso': uso,
              'archivado': false,
            },
          });
        }
        if (path.endsWith('/tropas')) return jsonResponse({'tropas': tropas});
        if (path.endsWith('/existencias')) {
          return jsonResponse({'existencias': stocks});
        }
        if (path.endsWith('/dashboard')) {
          return jsonResponse({
            'configuracion': {
              'nombre_finca': 'Finca de prueba',
              'cantidad_esperada': 27,
            },
            'conteos_recientes': [],
            'alertas_recientes': [],
          });
        }
        if (path.endsWith('/comandos')) {
          return jsonResponse({'request_id': 'test'});
        }
        throw StateError('Unexpected request $path');
      }),
    );
    repo = GanaderoRepository(apiClient: client)
      ..selectPredio({'id': 'p1', 'nombre': 'Naranjal I', 'uso': uso});
    vm = GanaderoViewModel(repo);
  }

  http.Response contextResponse(http.Request request, {int? quantity}) {
    final params = request.url.queryParameters;
    final stock = stocks.where(
      (s) =>
          s['predio_id'] == params['predio_id'] &&
          (params['tropa_id'] == null || s['tropa_id'] == params['tropa_id']),
    );
    return jsonResponse({
      'contexto': {
        'predio_id': params['predio_id'],
        'tropa_id': params['tropa_id'],
        'cantidad_esperada':
            quantity ??
            stock.fold<int>(
              0,
              (sum, row) => sum + (row['cantidad'] as num).toInt(),
            ),
      },
    });
  }

  Widget app(Widget child, {double scale = 1}) => MultiProvider(
    providers: [
      Provider<GanaderoRepository>.value(value: repo),
      ChangeNotifierProvider<GanaderoViewModel>.value(value: vm),
      ChangeNotifierProvider<Esp32BleBridgeService>.value(value: bridge),
    ],
    child: MaterialApp(
      theme: renderTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: child,
    ),
  );

  Widget selector({
    ValueChanged<int?>? onExpected,
    bool result = false,
    bool locked = false,
  }) => Scaffold(
    body: Padding(
      padding: const EdgeInsets.all(16),
      child: CountScopeSelector(
        locked: locked,
        hasResult: result,
        onExpectedChanged: onExpected,
      ),
    ),
  );

  void dispose() {
    vm.dispose();
    bridge.dispose();
    client.close();
  }
}

List<String?> dropdownValues(WidgetTester tester) => tester
    .widget<DropdownButton<String>>(
      find.byWidgetPredicate((w) => w is DropdownButton<String>),
    )
    .items!
    .map((item) => item.value)
    .toList();

Future<void> choose(
  WidgetTester tester,
  String label, {
  bool settle = true,
}) async {
  final field = find.byType(DropdownButtonFormField<String>);
  await tester.ensureVisible(field);
  await tester.tap(field);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text(label).last);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  testWidgets(
    'running count phone render keeps finalization visible and comparison provisional',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.bridge.count = JetsonCountSnapshot(
        fields: {'status': 'RUNNING', 'session': 's', 'count': '1'},
        receivedAt: DateTime.now(),
        rawMessage: '',
      );
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.text('Finalizar conteo').hitTestable(), findsOneWidget);
      expect(find.textContaining('Última consulta válida:'), findsNothing);
      expect(find.text('Diferencia'), findsNothing);
      await expectLater(
        find.byType(Scaffold).last,
        matchesGoldenFile('goldens/count_running.png'),
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'unknown count is not zero and finalization remains available during a query',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.bridge.sending = true;
      f.bridge.count = JetsonCountSnapshot(
        fields: {'status': 'STARTED', 'session': 's', 'count': 'unknown'},
        receivedAt: DateTime.now(),
        rawMessage: '',
      );
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.text('Esperando primer dato válido'), findsOneWidget);
      expect(find.text('—'), findsOneWidget);
      expect(find.text('Diferencia'), findsNothing);
      expect(find.text('Actualizar conteo'), findsNothing);
      final finish = find.widgetWithText(PrimaryButton, 'Finalizar conteo');
      expect(finish.hitTestable(), findsOneWidget);
      expect(tester.widget<PrimaryButton>(finish).onPressed, isNotNull);
      await tester.tap(finish);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continuar contando'));
      await tester.pumpAndSettle();
      expect(f.bridge.commands, isEmpty);
      await tester.tap(finish);
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(FilledButton, 'Finalizar conteo').last,
      );
      await tester.pumpAndSettle();
      expect(f.bridge.commands, ['DETENERCONTEO']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'lost finalization response offers recovery without implying success',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.bridge.count = JetsonCountSnapshot(
        fields: {'status': 'RUNNING', 'session': 's', 'count': '1'},
        receivedAt: DateTime.now(),
        rawMessage: '',
      );
      f.bridge.onCommand = (command) async {
        if (command == 'DETENERCONTEO') {
          f.bridge.pendingFinalization = true;
          throw TimeoutException('lost response');
        }
      };
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Finalizar conteo'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(FilledButton, 'Finalizar conteo').last,
      );
      await tester.pumpAndSettle();
      expect(find.text('Finalización pendiente de confirmar'), findsOneWidget);
      expect(find.text('Consultar finalización'), findsOneWidget);
      expect(find.text('Guardar resultado'), findsNothing);
      await tester.tap(find.text('Consultar finalización'));
      await tester.pumpAndSettle();
      expect(f.bridge.commands, ['DETENERCONTEO', 'ESTADOCONTEO']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('stale confirmed zero is preserved and offers a status query', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LiveCountCard(
            value: 0,
            expected: 50,
            receivedAt: DateTime.now().subtract(const Duration(seconds: 40)),
            connected: true,
            onConsult: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('0'), findsOneWidget);
    expect(find.textContaining('Sin actualización reciente'), findsOneWidget);
    expect(find.text('Consultar estado'), findsOneWidget);
    expect(find.text('Diferencia'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'count keeps the primary action before the steps on a compact phone',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final f = ScopeFixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const EstadoDispositivoPage(), scale: 1.3));
      await tester.pumpAndSettle();
      final primary = find.widgetWithText(PrimaryButton, 'Iniciar');
      expect(tester.widget<PrimaryButton>(primary).onPressed, isNotNull);
      expect(
        tester.getTopLeft(primary).dy,
        lessThan(tester.getTopLeft(find.byType(StepFlowItem).first).dy),
      );
      expect(find.text('Paso 3 · Iniciar conteo'), findsOneWidget);
      expect(find.text('Conecta el equipo'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  setUpAll(() async {
    final artifacts = File(Platform.resolvedExecutable).parent.parent.parent;
    final loader = FontLoader('Roboto');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(
        File(
          '${artifacts.path}/material_fonts/Roboto-$weight.ttf',
        ).readAsBytes().then(ByteData.sublistView),
      );
    }
    await loader.load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });

  for (final entry in {
    'rotacion': ['g'],
    'engorda': ['e'],
    'mixto': ['g', 'e'],
  }.entries) {
    testWidgets(
      'count and history only offer assigned compatible herds for ${entry.key}',
      (tester) async {
        final f = ScopeFixture()..uso = entry.key;
        addTearDown(f.dispose);
        await tester.pumpWidget(f.app(f.selector()));
        await tester.pumpAndSettle();
        expect(dropdownValues(tester), ['', ...entry.value]);
        expect(find.text('Sector o lugar de paso (opcional)'), findsNothing);
        expect(find.text('Observación inicial (opcional)'), findsNothing);
        await tester.pumpWidget(f.app(const Scaffold(body: HistoryFilters())));
        await tester.pumpAndSettle();
        expect(dropdownValues(tester), ['', ...entry.value]);
        await choose(
          tester,
          entry.key == 'engorda' ? 'Engorda presente' : 'General presente',
        );
        final query = f.requests
            .lastWhere((r) => r.url.path.endsWith('/conteos'))
            .url
            .queryParameters;
        expect(query['predio_id'], 'p1');
        expect(query['tropa_id'], entry.key == 'engorda' ? 'e' : 'g');
      },
    );
  }

  testWidgets(
    'legacy herd type is general and an invalid selection resets without an assertion',
    (tester) async {
      final f = ScopeFixture()..uso = 'rotacion';
      addTearDown(f.dispose);
      f.tropas.first.remove('tipo');
      f.repo.selectedTropaId = 'other';
      await tester.pumpWidget(f.app(f.selector()));
      await tester.pumpAndSettle();
      expect(f.repo.selectedTropaId, isNull);
      expect(dropdownValues(tester), ['', 'g']);
      expect(tester.takeException(), isNull);
    },
  );

  for (final emptyCase in ['no balances', 'zero balances', 'incompatible']) {
    testWidgets('ready equipment cannot start with $emptyCase', (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      if (emptyCase == 'no balances') f.stocks.clear();
      if (emptyCase == 'zero balances') {
        for (final stock in f.stocks) {
          stock['cantidad'] = 0;
        }
      }
      if (emptyCase == 'incompatible') {
        f.uso = 'rotacion';
        f.stocks.removeWhere((s) => s['tropa_id'] != 'e');
      }
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('count-no-herds')), findsOneWidget);
      final action = tester.widget<PrimaryButton>(find.byType(PrimaryButton));
      expect(action.onPressed, isNull);
      final start = tester.widget<StepFlowItem>(
        find.widgetWithText(StepFlowItem, '3. Iniciar conteo'),
      );
      expect(start.onTap, isNull);
      expect(f.bridge.commands, isEmpty);
      expect(
        f.requests.where((r) => r.url.path.endsWith('/conteo-contexto')),
        isEmpty,
      );
    });
  }

  testWidgets(
    'valid assigned stock can start without either removed input or payload field',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsNothing);
      final start = find.widgetWithText(StepFlowItem, '3. Iniciar conteo');
      await tester.ensureVisible(start);
      await tester.pumpAndSettle();
      expect(tester.widget<StepFlowItem>(start).onTap, isNotNull);
      await tester.tap(find.text('3. Iniciar conteo'));
      await tester.pumpAndSettle();
      expect(f.bridge.commands, ['INICIARCONTEO']);
      await f.repo.issueCommand('INICIARCONTEO', 'a' * 32);
      final body = jsonDecode(f.requests.last.body) as Map;
      expect(body['predio_id'], 'p1');
      expect(body.containsKey('lugar_paso'), isFalse);
      expect(body.containsKey('observaciones_iniciales'), isFalse);
    },
  );

  testWidgets(
    'a zero server preview blocks start even when the assignment read was positive',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.onContext = (request) async => f.contextResponse(request, quantity: 0);
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(
        tester.widget<PrimaryButton>(find.byType(PrimaryButton)).onPressed,
        isNull,
      );
      expect(f.bridge.commands, isEmpty);
    },
  );

  testWidgets(
    'missing predio is a recoverable blocked state without build-time notifications',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.repo.clearPredio();
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.text('Selecciona un predio desde Mi finca.'), findsOneWidget);
      expect(
        tester.widget<PrimaryButton>(find.byType(PrimaryButton)).onPressed,
        isNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'active count controls and error recovery stay available without permitting another start',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.stocks.clear();
      f.bridge.count = JetsonCountSnapshot(
        fields: {'status': 'RUNNING', 'count': '2'},
        receivedAt: DateTime.now(),
        rawMessage: 'test-running',
      );
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PrimaryButton>(
              find.widgetWithText(PrimaryButton, 'Finalizar conteo'),
            )
            .onPressed,
        isNotNull,
      );
      await tester.pumpWidget(const SizedBox());
      f.bridge.count = JetsonCountSnapshot(
        fields: {'status': 'ERROR', 'detail': 'camera'},
        receivedAt: DateTime.now(),
        rawMessage: 'test-error',
      );
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PrimaryButton>(
              find.widgetWithText(PrimaryButton, 'Consultar equipo'),
            )
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<OutlineActionButton>(
              find.widgetWithText(OutlineActionButton, 'Iniciar nuevo conteo'),
            )
            .onPressed,
        isNull,
      );
    },
  );

  testWidgets(
    'history retries assignment failures and tolerates long names and enlarged text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final f = ScopeFixture()..failPath = '/tropas';
      addTearDown(f.dispose);
      await tester.pumpWidget(
        f.app(const Scaffold(body: HistoryFilters()), scale: 1.3),
      );
      await tester.pumpAndSettle();
      expect(find.byType(DropdownButtonFormField<String>), findsNothing);
      f.failPath = null;
      f.tropas.first['nombre'] =
          'Tropa general de novillos con un nombre muy largo para su identificación en el predio';
      await tester.tap(
        find.text('No se pudieron cargar las tropas del filtro. Reintentar'),
      );
      await tester.pumpAndSettle();
      expect(dropdownValues(tester), ['', 'g', 'e']);
      await choose(tester, f.tropas.first['nombre'] as String);
      expect(f.repo.historialTropaId, 'g');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('inventory failure stays blocked and retry reloads assignments', (
    tester,
  ) async {
    final f = ScopeFixture()..failPath = '/existencias';
    addTearDown(f.dispose);
    final previews = <int?>[];
    await tester.pumpWidget(f.app(f.selector(onExpected: previews.add)));
    await tester.pumpAndSettle();
    expect(previews.last, isNull);
    expect(find.byKey(const Key('count-no-herds')), findsNothing);
    f.failPath = null;
    await tester.tap(find.text('Reintentar inventario'));
    await tester.pumpAndSettle();
    expect(previews.last, 27);
  });

  testWidgets('a late count preview never overwrites the newly selected herd', (
    tester,
  ) async {
    final f = ScopeFixture();
    addTearDown(f.dispose);
    final previews = <int?>[];
    await tester.pumpWidget(f.app(f.selector(onExpected: previews.add)));
    await tester.pumpAndSettle();
    final replies = <String, Completer<http.Response>>{};
    f.onContext = (request) =>
        (replies[request.url.queryParameters['tropa_id']!] =
                Completer<http.Response>())
            .future;
    await choose(tester, 'General presente · General', settle: false);
    expect(previews.last, isNull);
    await choose(tester, 'Engorda presente · Engorda', settle: false);
    final requestE = f.requests.lastWhere(
      (r) => r.url.queryParameters['tropa_id'] == 'e',
    );
    replies['e']!.complete(f.contextResponse(requestE, quantity: 15));
    await tester.pumpAndSettle();
    final requestG = f.requests.lastWhere(
      (r) => r.url.queryParameters['tropa_id'] == 'g',
    );
    replies['g']!.complete(f.contextResponse(requestG, quantity: 999));
    await tester.pumpAndSettle();
    expect(f.repo.selectedTropaId, 'e');
    expect(previews.last, 15);
    expect(
      find.text('Cantidad declarada para este conteo: 15 cabezas'),
      findsOneWidget,
    );
  });

  testWidgets(
    'history clears a removed herd and discards its already pending response',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.repo.historialTropaId = 'other';
      final oldReply = Completer<http.Response>();
      f.onHistory = (request) async =>
          request.url.queryParameters['tropa_id'] == 'other'
          ? oldReply.future
          : jsonResponse({
              'conteos': [
                {'id': 'current', 'cantidad_detectada': 27},
              ],
            });
      final pending = f.vm.loadHistorial();
      await tester.pumpWidget(f.app(const Scaffold(body: HistoryFilters())));
      await tester.pumpAndSettle();
      expect(f.repo.historialTropaId, isNull);
      oldReply.complete(
        jsonResponse({
          'conteos': [
            {'id': 'obsolete', 'cantidad_detectada': 100},
          ],
        }),
      );
      await pending;
      await tester.pumpAndSettle();
      expect(f.vm.historial.single.id, 'current');
      expect(
        f.requests
            .lastWhere((r) => r.url.path.endsWith('/conteos'))
            .url
            .queryParameters,
        {'predio_id': 'p1'},
      );
    },
  );

  testWidgets(
    'an empty predio keeps all history accessible and a global history keeps every herd',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.stocks.clear();
      await tester.pumpWidget(f.app(const Scaffold(body: HistoryFilters())));
      await tester.pumpAndSettle();
      expect(dropdownValues(tester), ['']);
      expect(find.text('Todas las sesiones'), findsOneWidget);
      f.repo.clearPredio();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(f.app(const Scaffold(body: HistoryFilters())));
      await tester.pumpAndSettle();
      expect(dropdownValues(tester), ['', 'g', 'e', 'zero', 'other']);
    },
  );

  testWidgets(
    'a final result keeps notes and saving available even without current assignments',
    (tester) async {
      final f = ScopeFixture();
      addTearDown(f.dispose);
      f.stocks.clear();
      f.bridge.count = JetsonCountSnapshot(
        fields: {'status': 'RESULT', 'count': '25', 'proof': 'signed'},
        receivedAt: DateTime.now(),
        rawMessage: 'test-final',
      );
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('count-final-notes')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('count-final-notes')),
        'Dos animales no pasaron.',
      );
      expect(f.repo.observacionesFinales, 'Dos animales no pasaron.');
      expect(
        tester.widget<PrimaryButton>(find.byType(PrimaryButton)).onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<OutlineActionButton>(
              find.widgetWithText(OutlineActionButton, 'Nuevo conteo'),
            )
            .onPressed,
        isNull,
      );
    },
  );

  testWidgets(
    'count screen render removes both initial fields while retaining the flow',
    (tester) async {
      tester.view.physicalSize = const Size(412, 1040);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final f = ScopeFixture();
      addTearDown(f.dispose);
      await tester.pumpWidget(f.app(const EstadoDispositivoPage()));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsNothing);
      await expectLater(
        find.byType(Scaffold).last,
        matchesGoldenFile('goldens/count_assigned_scope.png'),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
