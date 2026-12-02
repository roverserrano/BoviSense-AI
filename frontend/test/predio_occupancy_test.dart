import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/utils/predio_occupancy.dart';

void main() {
  test('legacy defaults to one, distinct positive herd ids use slots', () {
    final plot = <String, dynamic>{'id': 'p'};
    final stocks = <Map<String, dynamic>>[
      {'predio_id': 'p', 'tropa_id': 'a', 'cantidad': 5},
      {'predio_id': 'p', 'tropa_id': 'b', 'cantidad': 0},
      {'predio_id': 'other', 'tropa_id': 'c', 'cantidad': 5},
    ];
    expect(predioMaxTropas(plot), 1);
    expect(predioPuedeRecibir(plot, stocks, 'a'), isTrue);
    expect(predioPuedeRecibir(plot, stocks, 'b'), isFalse);
    plot['max_tropas'] = 2;
    expect(predioPuedeRecibir(plot, stocks, 'b'), isTrue);
    stocks.add({'predio_id': 'p', 'tropa_id': 'b', 'cantidad': 4});
    expect(predioPuedeRecibir(plot, stocks, 'c'), isFalse);
    expect(predioPuedeRecibir(plot, stocks, 'b'), isTrue);
  });
  test(
    'legacy above capacity allows no new intake until occupancy is resolved',
    () {
      final stocks = <Map<String, dynamic>>[
        for (final id in ['a', 'b'])
          {'predio_id': 'p', 'tropa_id': id, 'cantidad': 5},
      ];
      expect(predioPuedeRecibir({'id': 'p'}, stocks, 'a'), isFalse);
      stocks.last['cantidad'] = 0;
      expect(predioPuedeRecibir({'id': 'p'}, stocks, 'a'), isTrue);
    },
  );
}
