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

// ---- Local time for the screen -------------------------------------------------------------
// Records are stored and synced in UTC (one clock for every phone), but people read the time of
// the phone they hold: these show it in the phone's own time zone (e.g. IST in Chhattisgarh),
// 12-hour with AM/PM. Malformed values are still shown as unknown, never guessed (PS-019).

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

DateTime? _parseStrict(String? iso) =>
    (iso == null || !isStrictUtcTimestamp(iso)) ? null : DateTime.tryParse(iso)?.toLocal();

String _hm(DateTime l, {bool seconds = false}) {
  final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
  String p(int v) => v.toString().padLeft(2, '0');
  return '$h:${p(l.minute)}${seconds ? ':${p(l.second)}' : ''} ${l.hour < 12 ? 'AM' : 'PM'}';
}

/// "10:14 PM" in the phone's time zone.
String formatLocalTime(String? iso) {
  final l = _parseStrict(iso);
  return l == null ? '--:--' : _hm(l);
}

/// "02 Dec 2026, 10:14 PM" in the phone's time zone.
String formatLocalDateTime(String? iso) {
  final l = _parseStrict(iso);
  if (l == null) return 'unknown time';
  return '${l.day.toString().padLeft(2, '0')} ${_months[l.month - 1]} ${l.year}, ${_hm(l)}';
}

/// "10:14:05 PM" for an in-memory time (sync log).
String formatClock(DateTime t) => _hm(t.toLocal(), seconds: true);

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
