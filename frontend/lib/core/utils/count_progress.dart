/// Acumulado confirmado de una sesión. Un dato ausente nunca equivale a cero.
class CountProgress {
  String? sessionId;
  int? value;
  DateTime? receivedAt;
  int? observedAt;
  bool terminal = false;
  String? warning;

  void reset() {
    sessionId = null;
    value = null;
    receivedAt = null;
    observedAt = null;
    terminal = false;
    warning = null;
  }

  bool accept({
    required String session,
    required int? count,
    required DateTime received,
    int? observed,
    bool isTerminal = false,
  }) {
    if (sessionId != null && sessionId != session) return false;
    if (terminal && !isTerminal) return false;
    if (observedAt != null && observed != null && observed < observedAt!) {
      return false;
    }
    sessionId = session;
    observedAt = observed ?? observedAt;
    if (count != null && count >= 0 && count <= 1000000) {
      if (value != null && count < value!) {
        warning =
            'El equipo informó un acumulado menor al anterior. Consulta el estado antes de guardar.';
      } else {
        value = count;
        receivedAt = received;
        warning = null;
      }
    }
    terminal = terminal || isTerminal;
    return true;
  }
}
