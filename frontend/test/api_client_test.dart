import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/services/api_client.dart';
import 'package:frontend/data/services/esp32_ble_bridge_service.dart';
import 'package:frontend/core/utils/request_id.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'concurrent identical GETs share transport but not mutable responses',
    () async {
      final gate = Completer<http.Response>();
      var calls = 0;
      final client = ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: 'https://example.test',
        client: MockClient((_) {
          calls++;
          return gate.future;
        }),
      );
      addTearDown(client.close);
      final first = client.get('/inventory?p=1');
      final second = client.get('/inventory?p=1');
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      gate.complete(http.Response('{"items":[{"quantity":12}]}', 200));
      final values = await Future.wait([first, second]);
      values[0]['items'][0]['quantity'] = 0;
      expect(values[1]['items'][0]['quantity'], 12);
      await client.get('/inventory?p=1');
      expect(calls, 2, reason: 'No completed responses are cached');
    },
  );

  test(
    'GET failures can retry and writes start a fresh read generation',
    () async {
      final oldRead = Completer<http.Response>();
      var calls = 0;
      var fail = true;
      final client = ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: 'https://example.test',
        client: MockClient((request) async {
          if (request.method != 'GET') return http.Response('{"ok":true}', 200);
          calls++;
          if (fail) return http.Response('{"message":"Sin conexion"}', 503);
          if (calls == 2) return oldRead.future;
          return http.Response('{"quantity":15}', 200);
        }),
      );
      addTearDown(client.close);
      await expectLater(client.get('/inventory'), throwsA(isA<ApiException>()));
      fail = false;
      final first = client.get('/inventory');
      await Future<void>.delayed(Duration.zero);
      await client.post('/movimientos', {'cantidad': 3});
      final second = await client.get('/inventory');
      expect(second['quantity'], 15);
      oldRead.complete(http.Response('{"quantity":12}', 200));
      expect((await first)['quantity'], 12);
      expect(calls, 3);
    },
  );

  test(
    'GET coalescing never mixes query scopes or authenticated users',
    () async {
      String? uid = 'a';
      final gate = Completer<http.Response>();
      var calls = 0;
      final client = ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => uid,
        baseUrl: 'https://example.test',
        client: MockClient((_) {
          calls++;
          return gate.future;
        }),
      );
      addTearDown(client.close);
      final old = client.get('/inventory?p=1');
      final rejected = expectLater(old, throwsException);
      await Future<void>.delayed(Duration.zero);
      uid = 'b';
      final newUser = client.get('/inventory?p=1');
      final otherPlot = client.get('/inventory?p=2');
      await Future<void>.delayed(Duration.zero);
      expect(calls, 3);
      gate.complete(http.Response('{"ok":true}', 200));
      await rejected;
      expect(await newUser, {'ok': true});
      expect(await otherPlot, {'ok': true});
    },
  );

  test(
    'reads started during a write are not reused after it completes',
    () async {
      final writeGate = Completer<http.Response>();
      final readGate = Completer<http.Response>();
      var reads = 0;
      final client = ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: 'https://example.test',
        client: MockClient((request) async {
          if (request.method == 'POST') return writeGate.future;
          if (++reads == 1) return readGate.future;
          return http.Response('{"quantity":15}', 200);
        }),
      );
      addTearDown(client.close);
      final write = client.post('/movement', {'cantidad': 3});
      final during = client.get('/inventory');
      await Future<void>.delayed(Duration.zero);
      writeGate.complete(http.Response('{"ok":true}', 200));
      await write;
      expect((await client.get('/inventory'))['quantity'], 15);
      readGate.complete(http.Response('{"quantity":12}', 200));
      await during;
      expect(reads, 2);
    },
  );

  test('allows cleartext HTTP only for local development hosts', () {
    for (final baseUrl in [
      'http://10.0.2.2:3000',
      'http://10.1.2.3:3000',
      'http://127.0.0.1:3000',
      'http://localhost:3000',
      'http://172.16.0.5:3000',
      'http://172.31.255.1:3000',
      'http://192.168.1.10:3000',
    ]) {
      final client = ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: baseUrl,
      );
      client.close();
    }

    expect(
      () => ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: 'http://servidor-publico.com',
      ),
      throwsArgumentError,
    );
    expect(
      () => ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: 'http://8.8.8.8:3000',
      ),
      throwsArgumentError,
    );
    expect(
      () => ApiClient.withProviders(
        tokenProvider: () async => 'secret',
        uidProvider: () => 'a',
        baseUrl: 'http://172.32.0.1:3000',
      ),
      throwsArgumentError,
    );
  });
  test('sends authorization only over HTTPS', () async {
    final client = ApiClient.withProviders(
      tokenProvider: () async => 'secret',
      uidProvider: () => 'a',
      baseUrl: 'https://example.test',
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer secret');
        expect(request.followRedirects, false);
        return http.Response('{"ok":true}', 200);
      }),
    );
    expect(await client.get('/health'), {'ok': true});
    client.close();
  });
  test('late result after account change is rejected', () async {
    String? uid = 'a';
    final pending = Completer<http.Response>();
    final client = ApiClient.withProviders(
      tokenProvider: () async => 'secret',
      uidProvider: () => uid,
      baseUrl: 'https://example.test',
      client: MockClient((_) => pending.future),
    );
    final future = client.get('/private');
    await Future<void>.delayed(Duration.zero);
    uid = 'b';
    pending.complete(http.Response('{"private":true}', 200));
    await expectLater(future, throwsException);
    client.close();
  });
  test('connection help explains adb reverse for loopback backends', () {
    final loopback = ApiClient.connectionHelp('http://127.0.0.1:3000');
    expect(loopback, contains('adb reverse tcp:3000 tcp:3000'));
    expect(loopback, contains('--dart-define=API_BASE_URL'));

    final lan = ApiClient.connectionHelp('http://192.168.1.50:3000');
    expect(lan, isNot(contains('adb reverse')));
    expect(lan, contains('misma red'));
  });
  test('refused connection surfaces actionable guidance', () async {
    final client = ApiClient.withProviders(
      tokenProvider: () async => 'secret',
      uidProvider: () => 'a',
      baseUrl: 'http://127.0.0.1:3000',
      client: MockClient(
        (_) async => throw http.ClientException('Connection refused'),
      ),
    );
    await expectLater(
      client.get('/api/ganadero/dashboard'),
      throwsA(
        predicate(
          (Object? error) =>
              error.toString().contains('adb reverse tcp:3000 tcp:3000'),
        ),
      ),
    );
    client.close();
  });
  test('stale session rejections are recognised', () {
    // Caso real: la Jetson se reinicia y el backend ya no tiene esa sesion.
    expect(
      Esp32BleBridgeService.isStaleSessionError(
        const ApiException(
          'No hay una sesion de conteo.',
          statusCode: 409,
          path: '/api/ganadero/iot/comandos',
        ),
      ),
      true,
    );
    expect(
      Esp32BleBridgeService.isStaleSessionError(
        const ApiException(
          'Esta sesion ya no esta en el equipo.',
          statusCode: 409,
          path: '/api/ganadero/iot/comandos',
        ),
      ),
      true,
    );
    expect(
      Esp32BleBridgeService.isStaleSessionError(
        const ApiException(
          'Comando no permitido.',
          statusCode: 400,
          path: '/api/ganadero/iot/comandos',
        ),
      ),
      false,
    );
    expect(
      Esp32BleBridgeService.isStaleSessionError(Exception('timeout')),
      false,
    );
  });
  test('request IDs are random 128-bit identifiers', () {
    final ids = List.generate(100, (_) => newRequestId());
    expect(ids.toSet().length, 100);
    expect(ids.every((id) => RegExp(r'^[a-f0-9]{32}$').hasMatch(id)), true);
  });
}
