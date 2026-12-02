/// Cupos de grupos simultáneos; no son capacidad de carga en cabezas/ha.
int predioMaxTropas(Map<String, dynamic>? predio) =>
    predio?['max_tropas'] == 2 ? 2 : 1;

bool predioPuedeRecibir(
  Map<String, dynamic> predio,
  Iterable<Map<String, dynamic>> stocks,
  String tropaId,
) {
  final ocupantes = stocks
      .where(
        (s) =>
            s['predio_id'] == predio['id'] && (s['cantidad'] as num? ?? 0) > 0,
      )
      .map((s) => s['tropa_id'])
      .toSet();
  final max = predioMaxTropas(predio);
  return ocupantes.length <= max &&
      (ocupantes.contains(tropaId) || ocupantes.length < max);
}
