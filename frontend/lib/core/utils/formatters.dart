String formatDateTime(DateTime? value) {
  if (value == null) return 'Sin fecha';
  final day = value.day.toString().padLeft(2, '0');
  final month = value.month.toString().padLeft(2, '0');
  final year = value.year.toString();
  final hour = value.hour.toString().padLeft(2, '0');
  final minute = value.minute.toString().padLeft(2, '0');
  return '$day/$month/$year $hour:$minute';
}

String formatDate(DateTime? value) {
  if (value == null) return 'Sin fecha';
  final day = value.day.toString().padLeft(2, '0');
  final month = value.month.toString().padLeft(2, '0');
  final year = value.year.toString();
  return '$day/$month/$year';
}

String formatSignedInt(int value) {
  if (value > 0) return '+$value';
  return value.toString();
}

String formatDuration(int? seconds) {
  if (seconds == null || seconds < 0) return 'No registrada';
  if (seconds < 60) return '$seconds s';
  final minutes = seconds ~/ 60;
  final remaining = seconds % 60;
  if (minutes < 60) {
    return remaining == 0 ? '$minutes min' : '$minutes min $remaining s';
  }
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  return rest == 0 ? '$hours h' : '$hours h $rest min';
}

String formatDurationBetween(DateTime? start, DateTime? end) {
  if (start == null || end == null) return 'No registrada';
  final seconds = end.difference(start).inSeconds;
  return formatDuration(seconds < 0 ? 0 : seconds);
}
