import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/utils/count_progress.dart';
import 'package:frontend/data/services/esp32_ble_bridge_service.dart';

void main() {
  final now = DateTime.utc(2026, 11, 11);
  test('unknown is absent; a confirmed zero is a real value', () {
    final progress = CountProgress();
    progress.accept(session: 'a', count: null, received: now);
    expect(progress.value, isNull);
    progress.accept(session: 'a', count: 0, received: now);
    expect(progress.value, 0);
  });
  test(
    'missing and invalid updates preserve the last valid cumulative value and age',
    () {
      final progress = CountProgress();
      progress.accept(session: 'a', count: 7, received: now);
      for (final invalid in [null, -1, 1000001]) {
        progress.accept(
          session: 'a',
          count: invalid,
          received: now.add(const Duration(seconds: 10)),
        );
        expect(progress.value, 7);
        expect(progress.receivedAt, now);
      }
    },
  );
  test(
    'regressions are explicit and do not silently replace the cumulative count',
    () {
      final progress = CountProgress();
      progress.accept(session: 'a', count: 1, received: now, observed: 20);
      progress.accept(session: 'a', count: 0, received: now, observed: 21);
      expect(progress.value, 1);
      expect(progress.warning, isNotNull);
      progress.accept(session: 'a', count: 2, received: now, observed: 22);
      expect(progress.value, 2);
      expect(progress.warning, isNull);
    },
  );
  test('old replies and another session cannot overwrite current data', () {
    final progress = CountProgress();
    progress.accept(session: 'a', count: 7, received: now, observed: 20);
    expect(
      progress.accept(session: 'a', count: 2, received: now, observed: 19),
      isFalse,
    );
    expect(
      progress.accept(session: 'b', count: 0, received: now, observed: 22),
      isFalse,
    );
    expect(progress.value, 7);
    progress.reset();
    progress.accept(session: 'b', count: 0, received: now, observed: 22);
    expect(progress.value, 0);
  });
  test(
    'final result cannot be replaced by a running reply; regressing final is flagged',
    () {
      final progress = CountProgress();
      progress.accept(session: 'a', count: 7, received: now, observed: 20);
      progress.accept(
        session: 'a',
        count: 0,
        received: now,
        observed: 21,
        isTerminal: true,
      );
      expect(progress.warning, isNotNull);
      expect(
        progress.accept(session: 'a', count: 8, received: now, observed: 22),
        isFalse,
      );
      expect(progress.value, 7);
    },
  );
  test(
    'snapshot count rejects negative, non decimal, overflow and unknown values',
    () {
      for (final input in ['unknown', '', '-1', '1.0', '0x10', '1000001']) {
        expect(
          JetsonCountSnapshot(
            fields: {'count': input},
            receivedAt: now,
            rawMessage: '',
          ).countValue,
          isNull,
        );
      }
      expect(
        JetsonCountSnapshot(
          fields: {'count': '0'},
          receivedAt: now,
          rawMessage: '',
        ).countValue,
        0,
      );
    },
  );
}
