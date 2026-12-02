import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/utils/iot_clock_sync.dart';
import 'package:frontend/core/utils/iot_ble_protocol.dart';

void main() {
  final device = 'a' * 16, nonce = 'b' * 32, mac = 'c' * 32;

  test(
    'automatic bootstrap precedes commands and does not use phone UTC',
    () async {
      final events = <String>[];
      String? request;
      final sync = IotClockSync(
        api: (body) async {
          events.add(body['action'] as String);
          switch (body['action']) {
            case 'begin':
              request = body['request_id'] as String;
              return {'frame': 'A1|$request|$device|$mac'};
            case 'grant':
              expect(body['frame'], 'B1|$request|$device|$nonce|$mac');
              return {'frame': 'F1|$request|$device|$nonce|1796074451000|$mac'};
            default:
              return {'synchronized': true};
          }
        },
        exchange: (frame, id, replyKind) async {
          events.add(replyKind);
          expect(id, request);
          return replyKind == 'B1'
              ? 'B1|$id|$device|$nonce|$mac'
              : 'K1|$id|$device|$nonce|OK|1796074451000|$mac';
        },
        isCurrent: () => true,
      );
      final first = sync.ensure();
      expect(identical(first, sync.ensure()), isTrue);
      await first;
      expect(events, ['begin', 'B1', 'grant', 'K1', 'verify']);
      await sync.ensure();
      expect(events.length, 5);
      await sync.ensure(force: true);
      expect(events.length, 10);
      sync.reset();
      await sync.ensure();
      expect(events.length, 15);
    },
  );

  test(
    'slow exchange retries once with a new request, then fails closed',
    () async {
      final requests = <String>[];
      final sync = IotClockSync(
        api: (body) async {
          if (body['action'] == 'begin') {
            requests.add(body['request_id'] as String);
            return {'frame': 'A1|${requests.last}|$device|$mac'};
          }
          if (body['action'] == 'grant') return {'frame': 'grant'};
          return {'synchronized': false, 'retry': true};
        },
        exchange: (_, id, kind) async => '$kind|$id',
        isCurrent: () => true,
      );
      await expectLater(sync.ensure(), throwsException);
      expect(requests.length, 2);
      expect(requests.toSet().length, 2);
    },
  );

  test('disconnect invalidates pending HTTP reply before BLE write', () async {
    final backend = Completer<Map<String, dynamic>>();
    var writes = 0;
    final sync = IotClockSync(
      api: (_) => backend.future,
      exchange: (_, _, _) async {
        writes++;
        return '';
      },
      isCurrent: () => true,
    );
    final checked = expectLater(sync.ensure(), throwsException);
    sync.reset();
    backend.complete({'frame': 'old'});
    await checked;
    expect(writes, 0);
  });

  test(
    'forced refresh cannot leave an old successful reference cached on failure',
    () async {
      var begins = 0;
      final sync = IotClockSync(
        api: (body) async {
          if (body['action'] == 'begin' && ++begins > 1) {
            throw Exception('offline');
          }
          return body['action'] == 'verify'
              ? {'synchronized': true}
              : {'frame': 'frame'};
        },
        exchange: (_, _, _) async => 'reply',
        isCurrent: () => true,
      );
      await sync.ensure();
      await expectLater(sync.ensure(force: true), throwsException);
      await expectLater(sync.ensure(), throwsException);
      expect(begins, 3);
    },
  );

  test(
    'missing backend endpoint does not silently send count commands',
    () async {
      var writes = 0;
      final sync = IotClockSync(
        api: (_) async => throw Exception('404'),
        exchange: (_, _, _) async {
          writes++;
          return '';
        },
        isCurrent: () => true,
      );
      await expectLater(sync.ensure(), throwsException);
      expect(writes, 0);
    },
  );

  test(
    'elapsed validity expires independently of the phone calendar',
    () async {
      var starts = 0;
      final sync = IotClockSync(
        api: (body) async {
          if (body['action'] == 'begin') starts++;
          return body['action'] == 'verify'
              ? {'synchronized': true}
              : {'frame': 'frame'};
        },
        exchange: (_, _, _) async => 'reply',
        isCurrent: () => true,
        validity: Duration.zero,
      );
      await sync.ensure();
      await sync.ensure();
      expect(starts, 2);
    },
  );

  test(
    'transport rejects delayed challenge while waiting for acknowledgement',
    () {
      final id = 'd' * 32;
      final challenge = 'B1|$id|$device|$nonce|$mac';
      final ack = 'K1|$id|$device|$nonce|OK|1796074451000|$mac';
      expect(
        IotBleProtocol.matchesReply(challenge, id, '-', expectedKind: 'B1'),
        isTrue,
      );
      expect(
        IotBleProtocol.matchesReply(challenge, id, '-', expectedKind: 'K1'),
        isFalse,
      );
      expect(
        IotBleProtocol.matchesReply(ack, id, '-', expectedKind: 'K1'),
        isTrue,
      );
      expect(
        IotBleProtocol.matchesReply(ack, 'e' * 32, '-', expectedKind: 'K1'),
        isFalse,
      );
      expect(IotBleProtocol.matchesReply(ack, id, '-'), isFalse);
      final decoder = IotBleFrameDecoder();
      final frames = <String>[];
      for (final byte in '~$ack\n'.codeUnits) {
        frames.addAll(decoder.add([byte]));
      }
      expect(frames, [ack]);
    },
  );
}
