import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/repositories/ganadero_repository.dart';
import 'package:frontend/data/services/api_client.dart';
import 'package:frontend/views/ganadero/farm_setup_flow.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

typedef Json = Map<String, dynamic>;

class RegistrationApi {
  final posts = <Json>[];
  int farmWrites = 0;
  bool loseFirstResponse = false;
  bool rejectFirstRequest = false;
  late final client = ApiClient.withProviders(
    tokenProvider: () async => 'test-token',
    uidProvider: () => 'test-user',
    baseUrl: 'https://example.test',
    client: MockClient((request) async {
      expect(request.headers['Authorization'], 'Bearer test-token');
      if (request.method == 'PUT' &&
          request.url.path == '/api/ganadero/finca') {
        farmWrites++;
        return response({'finca': jsonDecode(request.body)});
      }
      expect(request.method, 'POST');
      expect(request.url.path, '/api/ganadero/predios');
      final body = Map<String, dynamic>.from(jsonDecode(request.body) as Map);
      posts.add(body);
      // Mismo contrato que registerWithStock/hexId: el identificador y el
      // ganado son obligatorios. Un doble de repositorio permisivo ocultaba
      // que el formulario anterior enviaba solo metadatos en el paso 2.
      expect(body['request_id'], matches(RegExp(r'^[a-f0-9]{32}$')));
      final stock = body['ganado'] as Json;
      expect(stock['cantidad'], isA<int>());
      expect(stock['cantidad'], greaterThan(0));
      expect(stock['nueva_tropa'], {'nombre': 'Novillos', 'tipo': 'general'});
      expect(body['superficie_ha'], 12.5);
      if (posts.length == 1 && loseFirstResponse) {
        throw TimeoutException('Confirmation lost after accepting request');
      }
      if (posts.length == 1 && rejectFirstRequest) {
        return response({'message': 'Revisa los datos del registro.'}, 400);
      }
      return response({
        'predio': {'id': body['request_id']},
      }, 201);
    }),
  );
  late final repo = GanaderoRepository(apiClient: client);

  http.Response response(Json body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );
}

Future<void> press(WidgetTester tester, String label) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<void> openWizard(
  WidgetTester tester,
  RegistrationApi api, {
  bool hasFarm = true,
}) async {
  final navigator = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigator,
      home: const Scaffold(body: Text('Volviste a Mi finca')),
    ),
  );
  unawaited(
    navigator.currentState!.push<bool>(
      MaterialPageRoute(
        builder: (_) => FarmSetupFlow(
          repo: api.repo,
          hasFarm: hasFarm,
          initialFarmName: 'Finca de prueba',
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (!hasFarm) await press(tester, 'Continuar');
  await tester.enterText(find.byKey(const Key('setup-plot-name')), 'Naranjal');
  await tester.enterText(
    find.byKey(const Key('setup-plot-municipio')),
    'San Carlos',
  );
  await tester.enterText(
    find.byKey(const Key('setup-plot-superficie')),
    '12,5',
  );
  await press(tester, 'Continuar');
  expect(find.text('Datos complementarios'), findsOneWidget);
  expect(api.posts, isEmpty);
  await tester.enterText(find.byKey(const Key('setup-comunidad')), 'El Palmar');
  await press(tester, 'Continuar');
  expect(find.text('Ganado del predio'), findsOneWidget);
  expect(api.posts, isEmpty, reason: 'El paso 2 solo prepara el inventario');
  expect(find.text('No se pudo guardar'), findsNothing);
  await tester.enterText(find.byKey(const Key('setup-herd-name')), 'Novillos');
  await tester.enterText(find.byKey(const Key('setup-herd-quantity')), '8');
}

void main() {
  for (final hasFarm in [true, false]) {
    testWidgets(
      'registration sends its complete HTTP contract only at the last step (hasFarm=$hasFarm)',
      (tester) async {
        final api = RegistrationApi();
        addTearDown(api.client.close);
        await openWizard(tester, api, hasFarm: hasFarm);
        await press(tester, 'Finalizar');
        expect(api.posts, hasLength(1));
        expect(api.farmWrites, hasFarm ? 0 : 1);
        expect(api.posts.single['comunidad'], 'El Palmar');
        expect(api.posts.single['ganado']['cantidad'], 8);
        expect(find.byType(FarmSetupFlow), findsNothing);
        expect(find.text('Volviste a Mi finca'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('lost confirmation retries the same request ID and HTTP body', (
    tester,
  ) async {
    final api = RegistrationApi()..loseFirstResponse = true;
    addTearDown(api.client.close);
    await openWizard(tester, api);
    await press(tester, 'Finalizar');
    expect(find.text('Registro pendiente de confirmación'), findsOneWidget);
    await press(tester, 'Finalizar');
    expect(api.posts, hasLength(2));
    expect(api.posts.first, api.posts.last);
    expect(find.byType(FarmSetupFlow), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('explicit rejection permits a corrected request with a new ID', (
    tester,
  ) async {
    final api = RegistrationApi()..rejectFirstRequest = true;
    addTearDown(api.client.close);
    await openWizard(tester, api);
    await press(tester, 'Finalizar');
    expect(find.text('Revisa los datos del registro.'), findsOneWidget);
    expect(find.text('Registro pendiente de confirmación'), findsNothing);
    await tester.enterText(find.byKey(const Key('setup-herd-quantity')), '9');
    await press(tester, 'Finalizar');
    expect(api.posts, hasLength(2));
    expect(api.posts.last['request_id'], isNot(api.posts.first['request_id']));
    expect(api.posts.last['ganado']['cantidad'], 9);
    expect(find.byType(FarmSetupFlow), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
