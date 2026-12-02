import 'dart:async';

import 'request_id.dart';

/// Automatic, authenticated UTC bootstrap. The phone never supplies its clock
/// or stores a signing key. All deadlines use elapsed time, not DateTime.now.
class IotClockSync {
  IotClockSync({
    required this.api,
    required this.exchange,
    required this.isCurrent,
    Duration validity = const Duration(minutes: 5),
  }) : _validity = validity;

  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) api;
  final Future<String> Function(String frame, String request, String replyKind)
  exchange;
  final bool Function() isCurrent;
  final Duration _validity;
  Stopwatch? _age;
  Future<void>? _pending;
  int _generation = 0;

  void reset() {
    ++_generation;
    _age?.stop();
    _age = null;
    _pending = null;
  }

  Future<void> ensure({bool force = false}) {
    if (_pending != null) return _pending!;
    if (!force && _age != null && _age!.elapsed < _validity) {
      return Future.value();
    }
    _age?.stop();
    _age = null;
    final generation = _generation;
    final operation = _synchronize(generation);
    _pending = operation.whenComplete(() {
      if (generation == _generation) _pending = null;
    });
    return _pending!;
  }

  void _check(int generation) {
    if (generation != _generation || !isCurrent()) {
      throw Exception('Conexión interrumpida durante la sincronización.');
    }
  }

  Future<void> _synchronize(int generation) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      _check(generation);
      final request = newRequestId();
      final begin = await api({'action': 'begin', 'request_id': request});
      _check(generation);
      final challenge = await exchange(begin['frame'] as String, request, 'B1');
      _check(generation);
      final grant = await api({'action': 'grant', 'frame': challenge});
      _check(generation);
      final acknowledgement = await exchange(
        grant['frame'] as String,
        request,
        'K1',
      );
      _check(generation);
      final verified = await api({
        'action': 'verify',
        'frame': acknowledgement,
      });
      _check(generation);
      if (verified['synchronized'] == true) {
        _age = Stopwatch()..start();
        return;
      }
      if (verified['retry'] != true) break;
    }
    throw Exception('No se pudo sincronizar el equipo. Vuelve a conectar.');
  }
}
