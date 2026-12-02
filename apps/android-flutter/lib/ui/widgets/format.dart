import '../../core/protocol/event_model.dart' show isStrictUtcTimestamp;

/// Display helpers that never throw on malformed data (PS-019). Values that are not a full
/// date-time with zone are shown as unknown rather than guessed in local time.
String formatUtcTime(String? iso) {
  final d = (iso == null || !isStrictUtcTimestamp(iso)) ? null : DateTime.tryParse(iso);
  if (d == null) return '--:--';
  final u = d.toUtc();
  return '${u.hour.toString().padLeft(2, '0')}:${u.minute.toString().padLeft(2, '0')}';
}

String formatUtcDateTime(String? iso) {
  final d = (iso == null || !isStrictUtcTimestamp(iso)) ? null : DateTime.tryParse(iso);
  if (d == null) return 'unknown time';
  final u = d.toUtc();
  String p(int v) => v.toString().padLeft(2, '0');
  return '${u.year}-${p(u.month)}-${p(u.day)} ${p(u.hour)}:${p(u.minute)} UTC';
}

String formatAge(Duration d) {
  if (d.isNegative) return 'just now';
  if (d.inSeconds < 60) return '${d.inSeconds} s ago';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 48) return '${d.inHours} h ${d.inMinutes % 60} min ago';
  return '${d.inDays} days ago';
}

/// node_3f2a91c077de0b14… -> node_3f2a91c0
String shortNodeId(String? id) {
  if (id == null || id.isEmpty) return 'unknown';
  return id.length > 13 ? id.substring(0, 13) : id;
}
