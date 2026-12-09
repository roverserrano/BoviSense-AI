import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/theme/app_theme.dart';
import 'package:frontend/data/models/configuracion_sistema_model.dart';
import 'package:frontend/data/models/conteo_model.dart';
import 'package:frontend/data/repositories/ganadero_repository.dart';
import 'package:frontend/data/services/api_client.dart';
import 'package:frontend/views/ganadero/farm_setup_flow.dart';
import 'package:frontend/views/ganadero/finca_workspace_page.dart';
import 'package:frontend/views/ganadero/widgets/ganadero_widgets.dart';
import 'package:provider/provider.dart';

typedef Record = Map<String, dynamic>;

ThemeData phoneTheme() {
  final theme = AppTheme.lightTheme;
  final labels = WidgetStatePropertyAll(
    theme.textTheme.labelLarge!.copyWith(fontFamily: 'Roboto'),
  );
  // Resolve implicit Android system fonts explicitly inside the test engine.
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

/// Stateful fake: a timeout may occur AFTER the server has accepted a movement.
/// Replaying that request must return the accepted result without changing stock.
class FakeFarmRepository implements GanaderoRepository {
  Record? finca = {'id': 'general', 'nombre': 'Finca El Palmar'};
  final predios = <Record>[
    {
      'id': 'p1',
      'nombre': 'Potrero Norte',
      'max_tropas': 2,
      'municipio': 'San Ignacio',
      'superficie_ha': 42,
      'uso': 'rotacion',
      'archivado': false,
      'fotos': <String>[],
    },
    {
      'id': 'p2',
      'nombre': 'La Quebrada',
      'max_tropas': 2,
      'municipio': 'San Ignacio',
      'superficie_ha': 18.5,
      'uso': 'mixto',
      'archivado': false,
      'fotos': <String>[],
    },
  ];
  final tropas = <Record>[
    {'id': 't1', 'nombre': 'Novillos', 'tipo': 'general'},
  ];
  final existencias = <Record>[
    {'predio_id': 'p1', 'tropa_id': 't1', 'cantidad': 12},
    {'predio_id': 'p2', 'tropa_id': 't1', 'cantidad': 3},
  ];
  final movimientos = <Record>[];
  final calls = <({String method, String path, Record body})>[];
  final accepted = <String, Record>{};
  final registrations = <String, Record>{};
  final lastCounts = <String, Record>{
    'p1': {
      'id': 'c1',
      'cantidad_detectada': 12,
      'fecha_hora_inicio': '2026-11-05T12:30:00Z',
      'tropa_id': null,
    },
    'p2': {
      'id': 'c2',
      'cantidad_detectada': 3,
      'fecha_hora_inicio': '2026-11-04T13:00:00Z',
      'tropa_id': 't1',
    },
  };
  String? failGet;
  String? malformedGet;
  bool timeoutAfterAccept = false;
  ApiException? rejectMovement;
  Completer<void>? movementGate;
  int countQueries = 0;
  int farmQueries = 0;
  int lastCountQueries = 0;
  final getPaths = <String>[];
  bool legacyBackend = false;
  int legacyQuantity = 999;
  FakeFarmRepository? globalSession;

  @override
  Record? selectedPredio;
  @override
  String? conteosCursor;

  @override
  Future<Record> farmGet(String path) async {
    getPaths.add(path);
    if (path == '/finca') farmQueries++;
    if (path == failGet) throw Exception('Sin conexión');
    if (path == malformedGet) return {};
    if (path == '/conteos/ultimos-por-predio') {
      lastCountQueries++;
      if (legacyBackend) {
        throw ApiException('Ruta no encontrada.', statusCode: 404, path: path);
      }
      return {
        'conteos': [
          for (final entry in lastCounts.entries)
            {...entry.value, 'predio_id': entry.key},
        ],
      };
    }
    if (path.startsWith('/conteos?')) {
      final id = Uri.parse(path).queryParameters['predio_id'];
      return {
        'conteos': [if (lastCounts[id] != null) Map.of(lastCounts[id]!)],
      };
    }
    if (path.startsWith('/predios/')) {
      final id = path.split('/').last;
      return {'predio': Map.of(predios.firstWhere((item) => item['id'] == id))};
    }
    return switch (path) {
      '/finca' => {'finca': finca == null ? null : Map.of(finca!)},
      '/predios' => {'predios': predios.map(Map<String, dynamic>.of).toList()},
      '/tropas' => {'tropas': tropas.map(Map<String, dynamic>.of).toList()},
      '/existencias' => {
        'existencias': existencias.map(Map<String, dynamic>.of).toList(),
      },
      '/movimientos' => {
        'movimientos': movimientos.map(Map<String, dynamic>.of).toList(),
        'next_cursor': null,
      },
      _ => throw StateError('Unexpected GET $path'),
    };
  }

  @override
  Future<ConfiguracionSistemaModel?> obtenerConfiguracion() async =>
      ConfiguracionSistemaModel(
        id: 'general',
        nombreFinca: 'Nombre anterior',
        cantidadEsperada: legacyQuantity,
      );

  @override
  Future<Record> farmPut(String path, Record body) async {
    calls.add((method: 'PUT', path: path, body: Map.of(body)));
    if (path == '/finca') {
      finca = {'id': 'general', ...body};
      return {'finca': finca};
    }
    if (path.startsWith('/predios/')) {
      final item = predios.firstWhere(
        (item) => item['id'] == path.split('/').last,
      );
      item.addAll(body);
      return {'predio': item};
    }
    if (path.startsWith('/tropas/')) {
      final item = tropas.firstWhere(
        (item) => item['id'] == path.split('/').last,
      );
      item.addAll(body);
      return {'tropa': item};
    }
    throw StateError('Unexpected PUT $path');
  }

  @override
  Future<Record> farmPost(String path, Record body) async {
    calls.add((method: 'POST', path: path, body: Map.of(body)));
    if (path == '/predios' || path == '/tropas') {
      final requestId = body['request_id'] as String;
      if (registrations.containsKey(requestId)) {
        return registrations[requestId]!;
      }
      if (movementGate != null) await movementGate!.future;
      if (rejectMovement != null) throw rejectMovement!;
      final stock = Map<String, dynamic>.from(body['ganado'] as Map);
      final amount = stock['cantidad'] as int;
      if (amount <= 0) {
        throw ApiException(
          'Cantidad debe ser positiva',
          statusCode: 400,
          path: path,
        );
      }
      final plotId = path == '/predios'
          ? 'p${predios.length + 1}'
          : stock['predio_id'] as String;
      final newHerd = path == '/tropas'
          ? {'nombre': body['nombre'], 'tipo': body['tipo'] ?? 'general'}
          : stock['nueva_tropa'] as Map?;
      final herdId = newHerd == null
          ? stock['tropa_id'] as String
          : 't${tropas.length + 1}';
      if (stock['origen_predio_id'] != null) {
        final source = existencias.firstWhere(
          (row) =>
              row['predio_id'] == stock['origen_predio_id'] &&
              row['tropa_id'] == stock['origen_tropa_id'],
        );
        source['cantidad'] = (source['cantidad'] as int) - amount;
      }
      final result = <String, dynamic>{};
      if (path == '/predios') {
        final plot = {
          'id': plotId,
          ...Map.of(body)
            ..remove('request_id')
            ..remove('ganado'),
          'archivado': false,
        };
        predios.add(plot);
        result['predio'] = plot;
      }
      if (newHerd != null) {
        final herd = {'id': herdId, ...Map<String, dynamic>.from(newHerd)};
        tropas.add(herd);
        result['tropa'] = herd;
      }
      existencias.add({
        'predio_id': plotId,
        'tropa_id': herdId,
        'cantidad': amount,
      });
      movimientos.insert(0, {
        'request_id': requestId,
        'tipo': stock['origen_predio_id'] != null
            ? 'traslado'
            : newHerd != null
            ? 'inicial'
            : 'compra',
        'cantidad': amount,
        'predio_id': stock['origen_predio_id'] ?? plotId,
        'tropa_id': stock['origen_tropa_id'] ?? herdId,
        if (stock['origen_predio_id'] != null) 'destino_id': plotId,
      });
      registrations[requestId] = result;
      if (timeoutAfterAccept) {
        timeoutAfterAccept = false;
        throw TimeoutException('Respuesta perdida');
      }
      return result;
    }
    if (path.endsWith('/archivar')) {
      final id = path.split('/')[2];
      predios.firstWhere((item) => item['id'] == id)['archivado'] = true;
      return {'predio': predios.firstWhere((item) => item['id'] == id)};
    }
    if (path != '/movimientos') throw StateError('Unexpected POST $path');
    if (rejectMovement != null) throw rejectMovement!;
    if (movementGate != null) await movementGate!.future;
    final id = body['request_id'] as String;
    if (accepted.containsKey(id)) return {'movimiento': accepted[id]};
    Record stockRow(String predioId, String tropaId) {
      for (final row in existencias) {
        if (row['predio_id'] == predioId && row['tropa_id'] == tropaId) {
          return row;
        }
      }
      final row = <String, dynamic>{
        'predio_id': predioId,
        'tropa_id': tropaId,
        'cantidad': 0,
      };
      existencias.add(row);
      return row;
    }

    final source = stockRow(
      body['predio_id'] as String,
      body['tropa_id'] as String,
    );
    final amount = body['cantidad'] as int;
    if (body['tipo'] == 'traslado') {
      source['cantidad'] = (source['cantidad'] as int) - amount;
      final destination = stockRow(
        body['destino_id'] as String,
        (body['tropa_destino_id'] ?? body['tropa_id']) as String,
      );
      destination['cantidad'] = (destination['cantidad'] as int) + amount;
    } else if (['venta', 'baja'].contains(body['tipo'])) {
      source['cantidad'] = (source['cantidad'] as int) - amount;
    } else if (body['tipo'] == 'correccion') {
      source['cantidad'] = (source['cantidad'] as int) + amount;
    } else {
      source['cantidad'] = (source['cantidad'] as int) + amount;
    }
    accepted[id] = Map.of(body);
    movimientos.insert(0, Map.of(body));
    if (timeoutAfterAccept) {
      timeoutAfterAccept = false;
      throw TimeoutException('Respuesta perdida');
    }
    return {'movimiento': body};
  }

  @override
  Future<Record> farmDelete(String path) async {
    calls.add((method: 'DELETE', path: path, body: {}));
    tropas.removeWhere((item) => item['id'] == path.split('/').last);
    return {'ok': true};
  }

  @override
  GanaderoRepository newSession() => globalSession = FakeFarmRepository();

  @override
  Future<List<ConteoModel>> listarConteos({String? cursor}) async {
    countQueries++;
    expect(selectedPredio, isNull);
    return [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> pumpFarm(
  WidgetTester tester,
  FakeFarmRepository repo, {
  Future<void> Function(Record)? onOpenPredio,
  double scale = 1,
}) async {
  await tester.pumpWidget(
    Provider<GanaderoRepository>.value(
      value: repo,
      child: MaterialApp(
        theme: phoneTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: RepaintBoundary(
          key: const Key('farm-golden'),
          child: FincaWorkspacePage(onOpenPredio: onOpenPredio ?? (_) async {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      240,
      scrollable: find
          .byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.down,
          )
          .first,
    );
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> selectDropdown(
  WidgetTester tester,
  Finder finder,
  String text,
) async {
  await tapVisible(tester, finder);
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

Future<void> openTransfer(WidgetTester tester) async {
  await tapVisible(tester, find.byKey(const Key('movement-p1')));
  await selectDropdown(
    tester,
    find.byKey(const Key('movement-type')),
    'Traslado',
  );
  await selectDropdown(
    tester,
    find.byKey(const ValueKey('movement-destino-p1-t1')),
    'La Quebrada',
  );
}

List<String?> dropdownValues(WidgetTester tester, Finder field) => tester
    .widget<DropdownButton<String>>(
      find.descendant(
        of: field,
        matching: find.byWidgetPredicate(
          (widget) => widget is DropdownButton<String>,
        ),
      ),
    )
    .items!
    .map((item) => item.value)
    .toList();

Future<void> pumpSetup(
  WidgetTester tester,
  FakeFarmRepository repo, {
  bool hasFarm = false,
  List<Record> predios = const [],
  List<Record> tropas = const [],
  List<Record> existencias = const [],
}) async {
  final navigator = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    Provider<GanaderoRepository>.value(
      value: repo,
      child: MaterialApp(
        navigatorKey: navigator,
        theme: phoneTheme(),
        home: const Scaffold(body: Text('Registro cerrado')),
      ),
    ),
  );
  unawaited(
    navigator.currentState!.push<bool>(
      MaterialPageRoute(
        builder: (_) => FarmSetupFlow(
          repo: repo,
          hasFarm: hasFarm,
          initialFarmName: 'Nombre anterior',
          predios: predios,
          tropas: tropas,
          existencias: existencias,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'predio search filters name and locality without changing stock',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.first['municipio'] = 'San José';
      await pumpFarm(tester, repo);
      final search = find.byKey(const Key('predio-search'));
      await tester.enterText(search, ' SAN JOSE ');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('predio-card-p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('predio-card-p2')), findsNothing);
      expect(find.text('15 cabezas declaradas en la finca'), findsOneWidget);
      await tester.enterText(search, 'quebrada');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('predio-card-p1')), findsNothing);
      expect(find.byKey(const ValueKey('predio-card-p2')), findsOneWidget);
      await tester.enterText(search, 'no existe');
      await tester.pumpAndSettle();
      expect(find.text('Sin coincidencias'), findsOneWidget);
      await tapVisible(tester, find.text('Ver todos los predios'));
      expect(find.byKey(const ValueKey('predio-card-p1')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('predio-card-p2')),
        200,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      expect(find.byKey(const ValueKey('predio-card-p2')), findsOneWidget);
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'card title opens its predio once and movement stays independent',
    (tester) async {
      final repo = FakeFarmRepository();
      final returned = Completer<void>();
      final opened = <String>[];
      await pumpFarm(
        tester,
        repo,
        onOpenPredio: (item) async {
          opened.add(item['id'] as String);
          await returned.future;
        },
      );
      await tapVisible(tester, find.byKey(const ValueKey('movement-p1')));
      expect(opened, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Potrero Norte').first);
      await tester.tap(find.text('Potrero Norte').first);
      await tester.pump();
      await tester.tap(find.text('Potrero Norte').first);
      await tester.pump();
      expect(opened, ['p1']);
      returned.complete();
      await tester.pumpAndSettle();
      expect(repo.farmQueries, 2);
    },
  );

  testWidgets(
    'search survives switching finca tabs and archives remain explicit',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios[1]['archivado'] = true;
      await pumpFarm(tester, repo);
      await tester.enterText(
        find.byKey(const Key('predio-search')),
        'quebrada',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('predio-card-p2')), findsNothing);
      await tapVisible(tester, find.text('Mostrar archivados'));
      expect(find.text('Archivado · registros conservados'), findsOneWidget);
      await tester.tap(find.text('Tropas').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Predios').first);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('predio-search')))
            .controller!
            .text,
        'quebrada',
      );
      expect(find.text('Archivado · registros conservados'), findsOneWidget);
      expect(find.text('Abrir La Quebrada'), findsNothing);
    },
  );

  setUpAll(() async {
    // Flutter's bundled fonts make the render readable without new app assets.
    final artifacts = File(Platform.resolvedExecutable).parent.parent.parent;
    final fonts = Directory('${artifacts.path}/material_fonts');
    final roboto = FontLoader('Roboto');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      final bytes = File(
        '${fonts.path}/Roboto-$weight.ttf',
      ).readAsBytes().then(ByteData.sublistView);
      roboto.addFont(bytes);
    }
    await roboto.load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });
  testWidgets(
    'first login prefills only the legacy name and creates finca before predios',
    (tester) async {
      final repo = FakeFarmRepository()..finca = null;
      repo.predios.clear();
      repo.tropas.clear();
      repo.existencias.clear();
      await pumpFarm(tester, repo);
      expect(find.textContaining('999'), findsNothing);
      expect(find.text('Registrar mi finca'), findsOneWidget);
      await tapVisible(tester, find.text('Registrar mi finca'));
      final name = tester.widget<TextFormField>(
        find.byKey(const Key('setup-farm-name')),
      );
      expect(name.controller!.text, 'Nombre anterior');
      await tapVisible(tester, find.text('Continuar'));
      expect(repo.calls.single.method, 'PUT');
      expect(repo.calls.single.path, '/finca');
      expect(repo.calls.single.body, {'nombre': 'Nombre anterior'});
      expect(repo.calls.single.body.keys, isNot(contains('cantidad_esperada')));
      expect(find.text('Tu primer predio'), findsOneWidget);
    },
  );

  testWidgets('an empty legacy finca name also opens first-login form', (
    tester,
  ) async {
    final repo = FakeFarmRepository()..finca = {'id': 'general', 'nombre': ''};
    await pumpFarm(tester, repo);
    expect(find.text('Registrar mi finca'), findsOneWidget);
    expect(find.text('Tus predios'), findsNothing);
  });

  testWidgets(
    'setup rejects negative area and fractional cattle without retired fields',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpSetup(tester, repo, hasFarm: true);
      await tester.enterText(find.byKey(const Key('setup-plot-name')), 'Nuevo');
      await tester.enterText(
        find.byKey(const Key('setup-plot-municipio')),
        'Trinidad',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-superficie')),
        '-12.5',
      );
      await tapVisible(tester, find.text('Continuar'));
      expect(
        find.text('Ingresa una superficie mayor que cero'),
        findsOneWidget,
      );
      expect(repo.calls, isEmpty);
      await tester.enterText(
        find.byKey(const Key('setup-plot-superficie')),
        '12,5',
      );
      await tapVisible(tester, find.text('Continuar'));
      expect(find.byKey(const Key('setup-latitud')), findsNothing);
      expect(find.byKey(const Key('setup-longitud')), findsNothing);
      expect(find.byKey(const Key('setup-referencia')), findsNothing);
      await tapVisible(tester, find.text('Continuar'));
      await tester.enterText(
        find.byKey(const Key('setup-herd-name')),
        'Terneras',
      );
      await tester.enterText(
        find.byKey(const Key('setup-herd-quantity')),
        '1.5',
      );
      await tapVisible(tester, find.text('Finalizar'));
      expect(
        find.text('Ingresa una cantidad entera mayor que cero'),
        findsOneWidget,
      );
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'setup rejects empty or zero stock and does not create a partial plot',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpSetup(tester, repo, hasFarm: true);
      await tester.enterText(find.byKey(const Key('setup-plot-name')), 'Nuevo');
      await tester.enterText(
        find.byKey(const Key('setup-plot-municipio')),
        'Trinidad',
      );
      for (final area in ['0', '-1', 'NaN']) {
        await tester.enterText(
          find.byKey(const Key('setup-plot-superficie')),
          area,
        );
        await tapVisible(tester, find.text('Continuar'));
        expect(
          find.text('Ingresa una superficie mayor que cero'),
          findsOneWidget,
        );
        expect(repo.calls, isEmpty);
      }
      await tester.enterText(
        find.byKey(const Key('setup-plot-superficie')),
        '5',
      );
      await tapVisible(tester, find.text('Continuar'));
      await tapVisible(tester, find.text('Continuar'));
      expect(find.text('Registrar ganado después'), findsNothing);
      await tester.enterText(
        find.byKey(const Key('setup-herd-name')),
        'Novillos nuevos',
      );
      for (final amount in ['', '0', '-1', '0.5']) {
        await tester.enterText(
          find.byKey(const Key('setup-herd-quantity')),
          amount,
        );
        await tapVisible(tester, find.text('Finalizar'));
        expect(
          find.text('Ingresa una cantidad entera mayor que cero'),
          findsOneWidget,
        );
        expect(repo.calls, isEmpty);
        expect(repo.predios, hasLength(2));
      }
      await tester.enterText(find.byKey(const Key('setup-herd-quantity')), '6');
      await tapVisible(tester, find.text('Finalizar'));
      expect(find.byType(FarmSetupFlow), findsNothing);
      expect(repo.calls.single.path, '/predios');
      expect(repo.existencias.last['cantidad'], 6);
    },
  );

  testWidgets(
    'setup initial engorda stays initial and a lost response retries without another herd',
    (tester) async {
      final repo = FakeFarmRepository()..timeoutAfterAccept = true;
      repo.tropas.add({'id': 't2', 'nombre': 'Terminación', 'tipo': 'engorda'});
      await pumpSetup(
        tester,
        repo,
        hasFarm: true,
        predios: repo.predios,
        tropas: repo.tropas,
        existencias: repo.existencias,
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-name')),
        'Nuevo engorde',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-municipio')),
        'Trinidad',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-superficie')),
        '10',
      );
      await selectDropdown(
        tester,
        find.byKey(const Key('setup-plot-uso')),
        'Engorda',
      );
      await tapVisible(tester, find.text('Continuar'));
      await tapVisible(tester, find.text('Continuar'));
      expect(find.byKey(const Key('setup-existing-tropa')), findsNothing);
      await tester.enterText(
        find.byKey(const Key('setup-herd-name')),
        'Engorda inicial',
      );
      await tester.enterText(find.byKey(const Key('setup-herd-quantity')), '8');
      await tapVisible(tester, find.text('Finalizar'));
      expect(find.text('Registro pendiente de confirmación'), findsOneWidget);
      await tapVisible(tester, find.text('Finalizar'));
      expect(find.byType(FarmSetupFlow), findsNothing);
      expect(repo.tropas, hasLength(3));
      final requests = repo.calls
          .where((call) => call.path == '/predios')
          .toList();
      expect(requests, hasLength(2));
      expect(requests.first.body, requests.last.body);
      expect(requests.first.body['ganado']['nueva_tropa']['tipo'], 'engorda');
      expect(repo.registrations, hasLength(1));
    },
  );

  testWidgets('setup flow creates farm, plot and initial herd in short steps', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    await pumpSetup(tester, repo);
    expect(find.text('Paso 1 de 4'), findsOneWidget);
    await tapVisible(tester, find.text('Continuar'));
    expect(repo.calls.last.path, '/finca');
    expect(find.text('Tu primer predio'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('setup-plot-name')),
      'Potrero Este',
    );
    await tester.enterText(
      find.byKey(const Key('setup-plot-municipio')),
      'San Ignacio',
    );
    await tester.enterText(
      find.byKey(const Key('setup-plot-superficie')),
      '12.5',
    );
    await tapVisible(tester, find.text('Continuar'));
    expect(find.text('Datos complementarios'), findsOneWidget);
    expect(find.text('Paso 3 de 4'), findsOneWidget);
    expect(find.byKey(const Key('setup-latitud')), findsNothing);
    expect(find.byKey(const Key('setup-longitud')), findsNothing);
    expect(find.byKey(const Key('setup-referencia')), findsNothing);
    await tester.enterText(find.byKey(const Key('setup-departamento')), 'Beni');
    await tester.enterText(find.byKey(const Key('setup-comunidad')), 'Palmar');
    await tapVisible(tester, find.text('Continuar'));
    expect(find.text('Ganado del predio'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('setup-herd-name')),
      'Terneras',
    );
    await tester.enterText(find.byKey(const Key('setup-herd-quantity')), '14');
    await tapVisible(tester, find.text('Finalizar'));
    expect(find.byType(FarmSetupFlow), findsNothing);
    final plotCall = repo.calls.firstWhere((call) => call.path == '/predios');
    expect(plotCall.body['nombre'], 'Potrero Este');
    expect(plotCall.body['superficie_ha'], 12.5);
    expect(plotCall.body['departamento'], 'Beni');
    expect(plotCall.body['comunidad'], 'Palmar');
    for (final field in ['latitud', 'longitud', 'referencia', 'fotos']) {
      expect(plotCall.body.containsKey(field), isFalse);
    }
    expect(plotCall.body['ganado']['nueva_tropa']['nombre'], 'Terneras');
    expect(plotCall.body['ganado']['cantidad'], 14);
    expect(repo.calls.map((call) => call.path).toList(), [
      '/finca',
      '/predios',
    ]);
    expect(
      repo.existencias.firstWhere((row) => row['tropa_id'] == 't2')['cantidad'],
      14,
    );
  });

  testWidgets(
    'adding a plot offers incoming cattle or a transfer from an existing plot',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.existencias[1]['cantidad'] = 0;
      await pumpSetup(
        tester,
        repo,
        hasFarm: true,
        predios: repo.predios,
        tropas: repo.tropas,
        existencias: repo.existencias,
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-name')),
        'Potrero Este',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-municipio')),
        'San Ignacio',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-superficie')),
        '12.5',
      );
      await tapVisible(tester, find.text('Continuar'));
      await tapVisible(tester, find.text('Continuar'));
      expect(find.text('Trasladar ganado ya registrado'), findsOneWidget);
      await tapVisible(tester, find.text('Trasladar ganado ya registrado'));
      await selectDropdown(
        tester,
        find.byKey(const Key('setup-transfer-tropa')),
        'Novillos · Tropa general',
      );
      expect(
        dropdownValues(tester, find.byKey(const Key('setup-transfer-origin'))),
        ['p1'],
      );
      await selectDropdown(
        tester,
        find.byKey(const Key('setup-transfer-origin')),
        'Potrero Norte',
      );
      await tester.enterText(
        find.byKey(const Key('setup-transfer-quantity')),
        '5',
      );
      await tapVisible(tester, find.text('Finalizar'));
      expect(find.byType(FarmSetupFlow), findsNothing);
      final stock = repo.calls.single.body['ganado'];
      expect(stock['origen_predio_id'], 'p1');
      expect(stock['origen_tropa_id'], 't1');
      expect(stock['cantidad'], 5);
      expect(repo.existencias.first['cantidad'], 7);
      expect(
        repo.existencias.firstWhere(
          (row) => row['predio_id'] == 'p3',
        )['cantidad'],
        5,
      );
    },
  );

  testWidgets(
    'failed stock reads never render a false zero or empty state and can retry',
    (tester) async {
      final repo = FakeFarmRepository()..failGet = '/existencias';
      await pumpFarm(tester, repo);
      expect(find.text('No se pudo cargar la finca'), findsOneWidget);
      expect(find.byKey(const Key('farm-total')), findsNothing);
      expect(find.text('Registra tu primer predio'), findsNothing);
      repo.failGet = null;
      await tapVisible(tester, find.text('Reintentar carga'));
      expect(find.text('15 cabezas declaradas en la finca'), findsOneWidget);
    },
  );

  testWidgets(
    'malformed success responses are errors rather than empty lists',
    (tester) async {
      final repo = FakeFarmRepository()..malformedGet = '/predios';
      await pumpFarm(tester, repo);
      expect(find.text('No se pudo cargar la finca'), findsOneWidget);
      expect(find.text('Registrar primer predio'), findsNothing);
    },
  );

  testWidgets('refresh failure retains the previous stock and disables edits', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    await pumpFarm(tester, repo);
    repo.failGet = '/existencias';
    await tester.tap(find.byTooltip('Actualizar finca'));
    await tester.pumpAndSettle();
    expect(find.text('15 cabezas declaradas en la finca'), findsOneWidget);
    expect(find.text('No se pudo actualizar la finca'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Abrir Potrero Norte'),
      200,
      scrollable: find
          .byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.down,
          )
          .first,
    );
    await tester.pumpAndSettle();
    final button = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Abrir Potrero Norte'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets(
    'opening a predio awaits the parent and reloads the inventory on return',
    (tester) async {
      final repo = FakeFarmRepository();
      final returned = Completer<void>();
      Record? opened;
      await pumpFarm(
        tester,
        repo,
        onOpenPredio: (item) async {
          opened = item;
          await returned.future;
        },
      );
      await tester.ensureVisible(find.text('Abrir Potrero Norte'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Abrir Potrero Norte'));
      await tester.pump();
      expect(opened?['id'], 'p1');
      expect(repo.farmQueries, 1);
      repo.existencias.first['cantidad'] = 20;
      returned.complete();
      await tester.pumpAndSettle();
      expect(repo.farmQueries, 2);
      await tester.drag(find.byType(ListView).first, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.text('23 cabezas declaradas en la finca'), findsOneWidget);
    },
  );

  testWidgets(
    'partial transfer uses current stock and preserves the finca total',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      final request = repo.calls.single;
      expect(request.path, '/movimientos');
      expect(request.body, containsPair('tipo', 'traslado'));
      expect(request.body, containsPair('predio_id', 'p1'));
      expect(request.body, containsPair('destino_id', 'p2'));
      expect(request.body, containsPair('cantidad', 5));
      expect(request.body['request_id'], matches(RegExp(r'^[a-f0-9]{32}$')));
      expect(repo.existencias.first['cantidad'], 7);
      expect(repo.existencias.last['cantidad'], 8);
      await tester.tap(find.text('Predios'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView).first, const Offset(0, 900));
      await tester.pumpAndSettle();
      expect(find.text('15 cabezas declaradas en la finca'), findsOneWidget);
    },
  );

  testWidgets('full transfer fills the entire available balance', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    repo.predios.first['max_tropas'] = 1;
    await pumpFarm(tester, repo);
    await openTransfer(tester);
    final field = tester.widget<TextFormField>(
      find.byKey(const Key('movement-quantity')),
    );
    final input = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('movement-quantity')),
        matching: find.byType(TextField),
      ),
    );
    expect(input.readOnly, isTrue);
    expect(field.controller!.text, '12');
    await tapVisible(tester, find.text('Trasladar todo (12)'));
    await tapVisible(tester, find.text('Confirmar movimiento'));
    expect(repo.calls.single.body['cantidad'], 12);
    expect(repo.existencias.first['cantidad'], 0);
    expect(repo.existencias.last['cantidad'], 15);
  });

  testWidgets(
    'movement belongs to its predio card and origin cannot be changed',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpFarm(tester, repo);
      await tester.tap(find.text('Movimientos'));
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(FilledButton, 'Registrar movimiento'),
        findsNothing,
      );
      expect(
        find.widgetWithText(OutlinedButton, 'Registrar movimiento'),
        findsNothing,
      );
      await tester.tap(find.text('Predios'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.byKey(const Key('movement-p2')));
      final origin = tester.widget<TextFormField>(
        find.byKey(const Key('movement-predio')),
      );
      expect(origin.initialValue, 'La Quebrada');
      expect(
        tester
            .widget<TextField>(
              find.descendant(
                of: find.byKey(const Key('movement-predio')),
                matching: find.byType(TextField),
              ),
            )
            .readOnly,
        isTrue,
      );
      expect(
        find.byKey(const Key('movement-predio')).evaluate().single.widget,
        isNot(isA<DropdownButtonFormField<String>>()),
      );
      await tester.enterText(find.byKey(const Key('movement-quantity')), '2');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(repo.calls.single.body['predio_id'], 'p2');
    },
  );

  testWidgets(
    'partial general to engorda stays editable from a one-slot origin',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.first['max_tropas'] = 1;
      repo.tropas.add({'id': 't2', 'nombre': 'Terminación', 'tipo': 'engorda'});
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      await selectDropdown(
        tester,
        find.byKey(const Key('movement-dest-tropa')),
        'Terminación · Engorda',
      );
      final destination = find.byKey(const ValueKey('movement-destino-p1-t2'));
      expect(dropdownValues(tester, destination), isNot(contains('p1')));
      await tapVisible(tester, destination);
      await tester.tap(find.text('La Quebrada').last);
      await tester.pumpAndSettle();
      final input = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(const Key('movement-quantity')),
          matching: find.byType(TextField),
        ),
      );
      expect(input.readOnly, isFalse);
      await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(repo.calls.single.body['tropa_destino_id'], 't2');
      expect(repo.calls.single.body['cantidad'], 5);
      expect(repo.existencias.first['cantidad'], 7);
      expect(
        repo.existencias.firstWhere(
          (row) => row['predio_id'] == 'p2' && row['tropa_id'] == 't2',
        )['cantidad'],
        5,
      );
      expect(
        repo.existencias.fold<int>(
          0,
          (sum, row) => sum + (row['cantidad'] as int),
        ),
        15,
      );
    },
  );

  testWidgets(
    'switching destination herd clears an incompatible plot and reapplies full transfer',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.first['max_tropas'] = 1;
      repo.tropas.add({'id': 't2', 'nombre': 'Terminación', 'tipo': 'engorda'});
      repo.predios.add({
        ...repo.predios.last,
        'id': 'p3',
        'nombre': 'Solo engorda',
        'uso': 'engorda',
      });
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      await selectDropdown(
        tester,
        find.byKey(const Key('movement-dest-tropa')),
        'Terminación · Engorda',
      );
      await selectDropdown(
        tester,
        find.byKey(const ValueKey('movement-destino-p1-t2')),
        'Solo engorda',
      );
      await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
      await selectDropdown(
        tester,
        find.byKey(const Key('movement-dest-tropa')),
        'Novillos · Tropa general',
      );
      expect(
        tester
            .widget<DropdownButtonFormField<String>>(
              find.byKey(const ValueKey('movement-destino-p1-t1')),
            )
            .initialValue,
        isNull,
      );
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('movement-quantity')))
            .controller!
            .text,
        '12',
      );
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(find.text('Selecciona un destino compatible'), findsOneWidget);
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'destinations exclude origin and occupied slots but accept the same herd',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios[1]['max_tropas'] = 1;
      repo.predios.add({...repo.predios.last, 'id': 'p3', 'nombre': 'Ocupado'});
      repo.tropas.add({
        'id': 't2',
        'nombre': 'Otra general',
        'tipo': 'general',
      });
      repo.existencias.add({
        'predio_id': 'p3',
        'tropa_id': 't2',
        'cantidad': 2,
      });
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      final destination = find.byKey(const ValueKey('movement-destino-p1-t1'));
      expect(dropdownValues(tester, destination), ['p2']);
      await selectDropdown(
        tester,
        find.byKey(const Key('movement-dest-tropa')),
        'Otra general · Tropa general',
      );
      final changed = tester.widget<DropdownButtonFormField<String>>(
        find.byKey(const ValueKey('movement-destino-p1-t2')),
      );
      expect(changed.initialValue, isNull);
      expect(
        dropdownValues(
          tester,
          find.byKey(const ValueKey('movement-destino-p1-t2')),
        ),
        ['p3'],
      );
    },
  );

  testWidgets(
    'engorda never offers purchase or birth or a general destination herd',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios[1]['uso'] = 'engorda';
      repo.tropas.add({'id': 't2', 'nombre': 'Terminación', 'tipo': 'engorda'});
      repo.existencias[1].addAll({'tropa_id': 't2', 'cantidad': 3});
      await pumpFarm(tester, repo);
      await tapVisible(tester, find.byKey(const Key('movement-p2')));
      await tapVisible(tester, find.byKey(const Key('movement-type')));
      expect(find.text('Compra'), findsNothing);
      expect(find.text('Nacimiento'), findsNothing);
      await tester.tap(find.text('Traslado').last);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'No hay tropas con un destino compatible y cupos disponibles. Una tropa de engorda no puede pasar a una tropa general.',
        ),
        findsOneWidget,
      );
      await tapVisible(tester, find.byKey(const Key('movement-dest-tropa')));
      expect(find.text('Novillos · Tropa general'), findsNothing);
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'a rejected movement unlocks fields while uncertain responses stay idempotent',
    (tester) async {
      final repo = FakeFarmRepository()
        ..rejectMovement = ApiException(
          'Saldo actualizado por otra operación.',
          statusCode: 409,
          path: '/movimientos',
        );
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(find.text('Movimiento pendiente de confirmación'), findsNothing);
      repo.rejectMovement = null;
      await tester.enterText(find.byKey(const Key('movement-quantity')), '4');
      await tapVisible(tester, find.text('Reintentar guardado'));
      expect(repo.calls, hasLength(2));
      expect(
        repo.calls.first.body['request_id'],
        isNot(repo.calls.last.body['request_id']),
      );
      expect(repo.calls.last.body['cantidad'], 4);
      expect(repo.existencias.first['cantidad'], 8);
    },
  );

  testWidgets('double confirm does not start another movement while saving', (
    tester,
  ) async {
    final repo = FakeFarmRepository()..movementGate = Completer<void>();
    await pumpFarm(tester, repo);
    await openTransfer(tester);
    await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    final button = find.text('Confirmar movimiento');
    if (button.evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        button,
        240,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
    }
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    final position = tester.getCenter(button);
    await tester.tapAt(position);
    await tester.tapAt(position);
    await tester.pump();
    expect(repo.calls, hasLength(1));
    repo.movementGate!.complete();
    await tester.pumpAndSettle();
    expect(repo.accepted, hasLength(1));
    expect(repo.existencias.first['cantidad'], 7);
  });

  testWidgets('new plot stores an explicit authorized occupancy', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    await tester.pumpWidget(
      MaterialApp(
        theme: phoneTheme(),
        home: PredioEditor(repo: repo, item: repo.predios.first),
      ),
    );
    await tester.pumpAndSettle();
    for (final label in ['Latitud', 'Longitud', 'Referencia', 'Fotografías']) {
      expect(find.textContaining(label), findsNothing);
    }
    await selectDropdown(
      tester,
      find.byKey(const Key('predio-max-tropas')),
      'Una tropa',
    );
    await tapVisible(tester, find.text('Guardar cambios'));
    expect(repo.calls.single.body['max_tropas'], 1);
    for (final field in ['latitud', 'longitud', 'referencia', 'fotos']) {
      expect(repo.calls.single.body.containsKey(field), isFalse);
    }
  });

  testWidgets('outgoing quantities cannot exceed stock', (tester) async {
    final repo = FakeFarmRepository();
    await pumpFarm(tester, repo);
    await openTransfer(tester);
    await tester.enterText(find.byKey(const Key('movement-quantity')), '13');
    await tapVisible(tester, find.text('Confirmar movimiento'));
    expect(
      find.text('La cantidad supera las 12 cabezas disponibles'),
      findsOneWidget,
    );
    expect(repo.calls, isEmpty);
  });

  testWidgets(
    'incoming types filter engorda and reject zero and excessive resulting balance',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.first['uso'] = 'mixto';
      repo.existencias.first['cantidad'] = 999999;
      repo.tropas.add({'id': 't2', 'nombre': 'Terminación', 'tipo': 'engorda'});
      await pumpFarm(tester, repo);
      await tapVisible(tester, find.byKey(const Key('movement-p1')));
      for (final movement in ['Compra', 'Nacimiento']) {
        await selectDropdown(
          tester,
          find.byKey(const Key('movement-type')),
          movement,
        );
        expect(
          dropdownValues(tester, find.byKey(const Key('movement-tropa'))),
          ['t1'],
        );
      }
      for (final invalid in ['0', '-5', '1.5', '0xA']) {
        await tester.enterText(
          find.byKey(const Key('movement-quantity')),
          invalid,
        );
        await tapVisible(tester, find.text('Confirmar movimiento'));
        expect(
          find.text('Ingresa una cantidad entera mayor que cero'),
          findsOneWidget,
        );
        expect(
          tester
              .widget<TextFormField>(find.byKey(const Key('movement-quantity')))
              .controller!
              .text,
          invalid,
        );
      }
      await tester.enterText(find.byKey(const Key('movement-quantity')), '2');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(
        find.text('El saldo resultante no puede superar 1000000 cabezas'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('movement-quantity')),
        '10000000',
      );
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(
        find.text('El límite por movimiento es de 1000000 cabezas'),
        findsOneWidget,
      );
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'retry after a lost response reuses the exact movement and changes stock once',
    (tester) async {
      final repo = FakeFarmRepository()..timeoutAfterAccept = true;
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(find.text('No se pudo guardar'), findsOneWidget);
      expect(find.text('Movimiento pendiente de confirmación'), findsOneWidget);
      await tapVisible(tester, find.text('Reintentar guardado'));
      expect(repo.calls, hasLength(2));
      expect(repo.calls.first.body, repo.calls.last.body);
      expect(repo.accepted, hasLength(1));
      expect(repo.existencias.first['cantidad'], 7);
      expect(repo.existencias.last['cantidad'], 8);
    },
  );

  testWidgets(
    'correction requires a reason and cannot make a negative balance',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpFarm(tester, repo);
      await tapVisible(tester, find.byKey(const Key('movement-p1')));
      await selectDropdown(
        tester,
        find.byKey(const Key('movement-type')),
        'Corrección',
      );
      await tester.enterText(find.byKey(const Key('movement-quantity')), '-13');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(
        find.text('La cantidad supera las 12 cabezas disponibles'),
        findsOneWidget,
      );
      expect(find.text('Completa este campo'), findsOneWidget);
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'finca bottom navigation switches sections and follows horizontal swipes',
    (tester) async {
      await pumpFarm(tester, FakeFarmRepository());
      expect(find.byType(TabBar), findsNothing);
      expect(find.text('Historial anterior / todos'), findsNothing);
      final nav = find.byType(GanaderoBottomNavBar);
      expect(tester.getTopLeft(nav).dy, greaterThan(400));
      await tester.tap(find.text('Tropas'));
      await tester.pumpAndSettle();
      expect(tester.widget<GanaderoBottomNavBar>(nav).currentIndex, 1);
      expect(find.text('Nueva tropa'), findsOneWidget);
      await tester.tap(find.text('Movimientos'));
      await tester.pumpAndSettle();
      expect(tester.widget<GanaderoBottomNavBar>(nav).currentIndex, 2);
      expect(find.text('Historial anterior / todos'), findsNothing);
      await tester.drag(find.byType(TabBarView), const Offset(650, 0));
      await tester.pumpAndSettle();
      expect(tester.widget<GanaderoBottomNavBar>(nav).currentIndex, 1);
      await tester.tap(find.text('Predios'));
      await tester.pumpAndSettle();
      expect(tester.widget<GanaderoBottomNavBar>(nav).currentIndex, 0);
      expect(find.byKey(const Key('predio-search')), findsOneWidget);
    },
  );

  testWidgets(
    'new herd requires positive integer cattle and an assigned plot',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpFarm(tester, repo);
      await tester.tap(find.text('Tropas'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('Nueva tropa'));
      await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
      expect(repo.calls, isEmpty);
      await tester.enterText(find.byKey(const Key('herd-name')), 'Nuevos');
      await selectDropdown(
        tester,
        find.byWidgetPredicate(
          (w) =>
              w is DropdownButtonFormField<String> &&
              w.decoration.labelText == 'Predio de asignación',
        ),
        'Potrero Norte',
      );
      for (final quantity in ['', '0', '-1', '1.5', '1000001']) {
        await tester.enterText(
          find.byKey(const Key('herd-quantity')),
          quantity,
        );
        await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
        expect(repo.calls, isEmpty);
      }
      await tester.enterText(find.byKey(const Key('herd-quantity')), '1');
      await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
      expect(repo.calls.single.body['ganado'], {
        'predio_id': 'p1',
        'cantidad': 1,
      });
      expect(repo.tropas, hasLength(2));
    },
  );

  testWidgets(
    'new herd retries a lost confirmation without duplicating cattle',
    (tester) async {
      final repo = FakeFarmRepository()..timeoutAfterAccept = true;
      await pumpFarm(tester, repo);
      await tester.tap(find.text('Tropas'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('Nueva tropa'));
      await tester.enterText(find.byKey(const Key('herd-name')), 'Nuevos');
      await selectDropdown(
        tester,
        find.byWidgetPredicate(
          (w) =>
              w is DropdownButtonFormField<String> &&
              w.decoration.labelText == 'Predio de asignación',
        ),
        'Potrero Norte',
      );
      await tester.enterText(find.byKey(const Key('herd-quantity')), '4');
      await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
      expect(find.text('Registro pendiente de confirmación'), findsOneWidget);
      await tapVisible(tester, find.text('Reintentar guardado'));
      expect(repo.calls, hasLength(2));
      expect(repo.calls.first.body, repo.calls.last.body);
      expect(repo.registrations, hasLength(1));
      expect(
        repo.existencias
            .where((row) => row['tropa_id'] == 't2')
            .single['cantidad'],
        4,
      );
    },
  );

  testWidgets('new engorda herd can select part of an existing general herd', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    repo.predios.first['max_tropas'] = 1;
    await pumpFarm(tester, repo);
    await tester.tap(find.text('Tropas'));
    await tester.pumpAndSettle();
    await tapVisible(tester, find.text('Nueva tropa'));
    await tester.enterText(find.byKey(const Key('herd-name')), 'Seleccionados');
    await selectDropdown(tester, find.byKey(const Key('herd-type')), 'Engorda');
    await selectDropdown(
      tester,
      find.byKey(const Key('herd-entry-mode')),
      'Ganado ya registrado',
    );
    await selectDropdown(
      tester,
      find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.decoration.labelText == 'Tropa y predio de origen',
      ),
      'Novillos · Potrero Norte',
    );
    final target = find.byWidgetPredicate(
      (w) =>
          w is DropdownButtonFormField<String> &&
          w.decoration.labelText == 'Predio de asignación',
    );
    expect(dropdownValues(tester, target), ['p2']);
    await selectDropdown(tester, target, 'La Quebrada');
    expect(
      tester
          .widget<TextField>(
            find.descendant(
              of: find.byKey(const Key('herd-quantity')),
              matching: find.byType(TextField),
            ),
          )
          .readOnly,
      isFalse,
    );
    await tester.enterText(find.byKey(const Key('herd-quantity')), '5');
    await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
    expect(repo.existencias.first['cantidad'], 7);
    expect(
      repo.existencias.fold<int>(0, (sum, row) => sum + row['cantidad'] as int),
      15,
    );
    expect(repo.calls.single.body['ganado'], {
      'predio_id': 'p2',
      'cantidad': 5,
      'origen_predio_id': 'p1',
      'origen_tropa_id': 't1',
    });
  });

  testWidgets(
    'new herd never offers full plots or rotation as an engorda destination',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.tropas.add({'id': 't2', 'nombre': 'Terminacion', 'tipo': 'engorda'});
      repo.existencias.add({
        'predio_id': 'p2',
        'tropa_id': 't2',
        'cantidad': 3,
      });
      await pumpFarm(tester, repo);
      await tester.tap(find.text('Tropas'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('Nueva tropa'));
      await tester.enterText(find.byKey(const Key('herd-name')), 'Sin cupo');
      await selectDropdown(
        tester,
        find.byKey(const Key('herd-type')),
        'Engorda',
      );
      final target = find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.decoration.labelText == 'Predio de asignación',
      );
      expect(dropdownValues(tester, target), isEmpty);
      await tester.enterText(find.byKey(const Key('herd-quantity')), '5');
      await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets('troop editor allows classifying a herd as engorda', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    await pumpFarm(tester, repo);
    await tester.tap(find.text('Tropas'));
    await tester.pumpAndSettle();
    await tapVisible(tester, find.text('Nueva tropa'));
    await tester.enterText(find.byKey(const Key('herd-name')), 'Engordando');
    await selectDropdown(tester, find.byKey(const Key('herd-type')), 'Engorda');
    await selectDropdown(
      tester,
      find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.decoration.labelText == 'Predio de asignación',
      ),
      'La Quebrada',
    );
    await tester.enterText(find.byKey(const Key('herd-quantity')), '4');
    await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
    expect(repo.calls.last.path, '/tropas');
    expect(repo.calls.last.body['nombre'], 'Engordando');
    expect(repo.calls.last.body['tipo'], 'engorda');
    expect(repo.calls.last.body['ganado'], {'predio_id': 'p2', 'cantidad': 4});
  });

  testWidgets(
    'movement form only offers compatible herds for an engorda plot',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.add({
        'id': 'p3',
        'nombre': 'Potrero Engorda',
        'municipio': 'San Ignacio',
        'superficie_ha': 10,
        'uso': 'engorda',
        'archivado': false,
        'fotos': <String>[],
      });
      repo.tropas.add({'id': 't2', 'nombre': 'Engorda', 'tipo': 'engorda'});
      await pumpFarm(tester, repo);
      await tapVisible(tester, find.byKey(const Key('movement-p3')));
      await tapVisible(tester, find.byKey(const Key('movement-tropa')));
      expect(find.text('Engorda · Engorda'), findsWidgets);
      expect(find.text('Novillos · Tropa general'), findsNothing);
    },
  );

  testWidgets('compact screens at 130 percent font scale do not overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpFarm(tester, FakeFarmRepository(), scale: 1.3);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Tropas'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('movement tolerates long names, large text and the open keyboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = FakeFarmRepository();
    repo.predios[1]['nombre'] =
        'Predio de rotación con nombre muy largo para identificar el sector de la finca';
    repo.tropas.first['nombre'] =
        'Novillos generales con nombre muy largo para su identificación en el potrero';
    await pumpFarm(tester, repo, scale: 1.3);
    await tapVisible(tester, find.byKey(const Key('movement-p1')));
    await selectDropdown(
      tester,
      find.byKey(const Key('movement-type')),
      'Traslado',
    );
    await selectDropdown(
      tester,
      find.byKey(const ValueKey('movement-destino-p1-t1')),
      repo.predios[1]['nombre'] as String,
    );
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    addTearDown(tester.view.resetViewInsets);
    await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tapVisible(tester, find.text('Confirmar movimiento'));
    expect(repo.calls.single.body['cantidad'], 5);
  });

  testWidgets(
    'farm rename and troop creation follow the supported backend contract',
    (tester) async {
      final repo = FakeFarmRepository();
      await pumpFarm(tester, repo);
      await tester.tap(find.byTooltip('Editar finca'));
      await tester.pumpAndSettle();
      expect(find.text('Observaciones (opcional)'), findsNothing);
      await tester.enterText(
        find.byKey(const Key('farm-name')),
        'El Palmar Norte',
      );
      await tapVisible(tester, find.text('Guardar cambios'));
      expect(repo.calls.last.method, 'PUT');
      expect(repo.calls.last.path, '/finca');
      expect(repo.calls.last.body, {'nombre': 'El Palmar Norte'});
      await tester.tap(find.text('Tropas'));
      await tester.pumpAndSettle();
      expect(find.text('Editar tropa'), findsNothing);
      expect(find.text('Eliminar tropa'), findsNothing);
      await tapVisible(tester, find.text('Nueva tropa'));
      await tester.enterText(find.byKey(const Key('herd-name')), 'Terneras');
      await selectDropdown(
        tester,
        find.byWidgetPredicate(
          (w) =>
              w is DropdownButtonFormField<String> &&
              w.decoration.labelText == 'Predio de asignación',
        ),
        'La Quebrada',
      );
      await tester.enterText(find.byKey(const Key('herd-quantity')), '4');
      await tapVisible(tester, find.text('Crear tropa y asignar ganado'));
      expect(repo.calls.last.method, 'POST');
      expect(repo.calls.last.path, '/tropas');
      expect(repo.calls.last.body['nombre'], 'Terneras');
      expect(repo.calls.last.body['tipo'], 'general');
      expect(repo.calls.last.body['ganado'], {
        'predio_id': 'p2',
        'cantidad': 4,
      });
      expect(repo.tropas.last['nombre'], 'Terneras');
    },
  );

  testWidgets('latest count lookup uses one request for several plots', (
    tester,
  ) async {
    final repo = FakeFarmRepository();
    for (var index = 3; index <= 8; index++) {
      repo.predios.add({
        ...repo.predios.first,
        'id': 'p$index',
        'nombre': 'Predio $index',
      });
    }
    await pumpFarm(tester, repo);
    expect(repo.lastCountQueries, 1);
    expect(repo.getPaths, hasLength(6));
    expect(
      repo.getPaths.where((path) => path.startsWith('/conteos?')),
      isEmpty,
    );
    expect(find.text('Último conteo: 12 cabezas'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed batch history keeps stock usable and can retry', (
    tester,
  ) async {
    final repo = FakeFarmRepository()..failGet = '/conteos/ultimos-por-predio';
    await pumpFarm(tester, repo);
    expect(find.text('15 cabezas declaradas en la finca'), findsOneWidget);
    expect(find.text('No se pudo consultar último conteo'), findsWidgets);
    expect(find.text('Último conteo: 0 cabezas'), findsNothing);
    repo.failGet = null;
    await tapVisible(tester, find.text('Reintentar último conteo').first);
    expect(find.text('Último conteo: 12 cabezas'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'last count includes date and scope, and a failed plot query remains retryable',
    (tester) async {
      final repo = FakeFarmRepository()
        ..legacyBackend = true
        ..failGet = '/conteos?predio_id=p1&limit=1';
      await pumpFarm(tester, repo);
      expect(find.text('15 cabezas declaradas en la finca'), findsOneWidget);
      expect(find.text('No se pudo consultar último conteo'), findsOneWidget);
      expect(find.text('Último conteo: 0 cabezas'), findsNothing);
      repo.failGet = null;
      await tapVisible(tester, find.text('Reintentar último conteo'));
      expect(find.text('Último conteo: 12 cabezas'), findsOneWidget);
      expect(find.textContaining('05/11/2026'), findsOneWidget);
      expect(find.text('Alcance: todo el predio'), findsOneWidget);
    },
  );

  testWidgets(
    'new engorda plot can be registered by partial selection from general cattle',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.first['max_tropas'] = 1;
      await pumpSetup(
        tester,
        repo,
        hasFarm: true,
        predios: repo.predios,
        tropas: repo.tropas,
        existencias: repo.existencias,
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-name')),
        'Engorda nuevo',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-municipio')),
        'Trinidad',
      );
      await tester.enterText(
        find.byKey(const Key('setup-plot-superficie')),
        '10',
      );
      await selectDropdown(
        tester,
        find.byKey(const Key('setup-plot-uso')),
        'Engorda',
      );
      await tapVisible(tester, find.text('Continuar'));
      await tapVisible(tester, find.text('Continuar'));
      await tapVisible(tester, find.text('Trasladar ganado ya registrado'));
      await selectDropdown(
        tester,
        find.byKey(const Key('setup-transfer-tropa')),
        'Novillos · Tropa general',
      );
      await selectDropdown(
        tester,
        find.byKey(const Key('setup-transfer-origin')),
        'Potrero Norte',
      );
      await tester.enterText(
        find.byKey(const Key('setup-destination-herd-name')),
        'Seleccionados',
      );
      await tester.enterText(
        find.byKey(const Key('setup-transfer-quantity')),
        '5',
      );
      await tapVisible(tester, find.text('Finalizar'));
      expect(find.byType(FarmSetupFlow), findsNothing);
      expect(repo.calls.single.body['ganado'], {
        'cantidad': 5,
        'origen_predio_id': 'p1',
        'origen_tropa_id': 't1',
        'nueva_tropa': {'nombre': 'Seleccionados', 'tipo': 'engorda'},
      });
      expect(repo.existencias.first['cantidad'], 7);
      expect(repo.existencias.last['cantidad'], 5);
    },
  );

  testWidgets(
    'editing a plot rejects zero hectares without changing inventory',
    (tester) async {
      final repo = FakeFarmRepository();
      await tester.pumpWidget(
        MaterialApp(
          theme: phoneTheme(),
          home: PredioEditor(repo: repo, item: repo.predios.first),
        ),
      );
      await tester.pumpAndSettle();
      final area = find.byKey(const Key('predio-superficie_ha'));
      await tester.enterText(area, '0');
      await tapVisible(tester, find.text('Guardar cambios'));
      expect(repo.calls, isEmpty);
      expect(repo.predios.first['superficie_ha'], 42);
    },
  );

  testWidgets(
    'sold-out engorda plot opens movements without an invalid herd selection',
    (tester) async {
      final repo = FakeFarmRepository();
      repo.predios.first['uso'] = 'engorda';
      repo.predios[1]['archivado'] = true;
      repo.tropas.first['tipo'] = 'engorda';
      repo.existencias.first['cantidad'] = 0;
      await pumpFarm(tester, repo);
      await tapVisible(tester, find.byKey(const Key('movement-p1')));
      expect(tester.takeException(), isNull);
      expect(
        dropdownValues(tester, find.byKey(const Key('movement-tropa'))),
        isEmpty,
      );
      await tester.enterText(find.byKey(const Key('movement-quantity')), '1');
      await tapVisible(tester, find.text('Confirmar movimiento'));
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets('new herd phone render shows plot and required cattle', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 920);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpFarm(tester, FakeFarmRepository());
    await tester.tap(find.text('Tropas'));
    await tester.pumpAndSettle();
    await tapVisible(tester, find.text('Nueva tropa'));
    await tester.enterText(
      find.byKey(const Key('herd-name')),
      'Novillos nuevos',
    );
    await selectDropdown(
      tester,
      find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.decoration.labelText == 'Predio de asignación',
      ),
      'Potrero Norte',
    );
    await tester.enterText(find.byKey(const Key('herd-quantity')), '12');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(Scaffold).last,
      matchesGoldenFile('goldens/new_herd_assigned.png'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('setup details phone render only shows retained fields', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpSetup(tester, FakeFarmRepository(), hasFarm: true);
    await tester.enterText(
      find.byKey(const Key('setup-plot-name')),
      'Naranjal',
    );
    await tester.enterText(
      find.byKey(const Key('setup-plot-municipio')),
      'San Carlos',
    );
    await tester.enterText(
      find.byKey(const Key('setup-plot-superficie')),
      '40',
    );
    await tapVisible(tester, find.text('Continuar'));
    expect(find.byKey(const Key('setup-departamento')), findsOneWidget);
    expect(find.byKey(const Key('setup-comunidad')), findsOneWidget);
    expect(find.byKey(const Key('setup-observaciones')), findsOneWidget);
    await expectLater(
      find.byType(Scaffold).last,
      matchesGoldenFile('goldens/predio_setup_details.png'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('workspace phone render with two predios', (tester) async {
    tester.view.physicalSize = const Size(412, 1040);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpFarm(tester, FakeFarmRepository());
    await expectLater(
      find.byKey(const Key('farm-golden')),
      matchesGoldenFile('goldens/finca_workspace.png'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'movement phone render keeps origin and engorda selection clear',
    (tester) async {
      tester.view.physicalSize = const Size(412, 1040);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repo = FakeFarmRepository();
      repo.predios.first['max_tropas'] = 1;
      repo.tropas.add({'id': 't2', 'nombre': 'Terminación', 'tipo': 'engorda'});
      await pumpFarm(tester, repo);
      await openTransfer(tester);
      await selectDropdown(
        tester,
        find.byKey(const Key('movement-dest-tropa')),
        'Terminación · Engorda',
      );
      await selectDropdown(
        tester,
        find.byKey(const ValueKey('movement-destino-p1-t2')),
        'La Quebrada',
      );
      await tester.enterText(find.byKey(const Key('movement-quantity')), '5');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView).last, const Offset(0, 1200));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(Scaffold).last,
        matchesGoldenFile('goldens/movement_general_engorda.png'),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
