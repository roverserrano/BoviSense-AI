import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/repositories/ganadero_repository.dart';
import 'package:frontend/data/services/api_client.dart';
import 'package:frontend/data/services/esp32_ble_bridge_service.dart';
import 'package:http/testing.dart';

void main() {
  test(
    'duplicate state queries share one cancelled operation and emit no ticket',
    () async {
      var requests = 0;
      final api = ApiClient.withProviders(
        tokenProvider: () async => 'token',
        uidProvider: () => 'u',
        baseUrl: 'https://example.test',
        client: MockClient((_) async {
          requests++;
          throw StateError('Cancelled operation');
        }),
      );
      final bridge = Esp32BleBridgeService(GanaderoRepository(apiClient: api));
      addTearDown(() {
        bridge.dispose();
        api.close();
      });
      final first = bridge.requestCountingStatus();
      final second = bridge.requestCountingStatus();
      expect(identical(first, second), isTrue);
      final checked = expectLater(first, throwsException);
      await bridge.disconnect();
      await checked;
      expect(requests, 0);
      expect(bridge.isSending, isFalse);
    },
  );

  test('a failed queued command publishes its released busy state', () async {
    final api = ApiClient.withProviders(
      tokenProvider: () async => 'token',
      uidProvider: () => 'u',
      baseUrl: 'https://example.test',
      client: MockClient((_) async => throw StateError('No network expected')),
    );
    final bridge = Esp32BleBridgeService(GanaderoRepository(apiClient: api));
    addTearDown(() {
      bridge.dispose();
      api.close();
    });
    final busyStates = <bool>[];
    bridge.addListener(() => busyStates.add(bridge.isSending));
    await expectLater(bridge.sendCommand('ESTADO'), throwsException);
    expect(bridge.isSending, isFalse);
    expect(busyStates.last, isFalse);
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a queued command cancelled by disconnect never reports success',
    () async {
      var requests = 0;
      final api = ApiClient.withProviders(
        tokenProvider: () async => 'test-token',
        uidProvider: () => 'test-user',
        baseUrl: 'https://example.test',
        client: MockClient((_) async {
          requests++;
          throw StateError('A cancelled command must not request a ticket');
        }),
      );
      final bridge = Esp32BleBridgeService(GanaderoRepository(apiClient: api));
      addTearDown(() {
        bridge.dispose();
        api.close();
      });

      // Invalidate synchronously before the queue's first microtask runs.
      // There is no BLE connection, platform device or network call in this test.
      final command = bridge.startCounting();
      final assertion = expectLater(
        command,
        throwsA(
          predicate(
            (Object error) =>
                error.toString().contains('Conexion interrumpida'),
          ),
        ),
      );
      await bridge.disconnect();
      await assertion;
      expect(requests, 0);
      expect(bridge.latestCountStatus, isNull);
      expect(bridge.isSending, isFalse);
    },
  );
}
