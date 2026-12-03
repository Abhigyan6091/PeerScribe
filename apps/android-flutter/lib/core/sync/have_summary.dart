/// "What I already have" summary exchanged at the start of every sync (anti-entropy).
///
/// Every phone numbers the records it creates 1, 2, 3 … (actor_sequence). The summary lists,
/// per author phone, the highest number held and any missing ranges below it. The other phone
/// then sends exactly the records this one lacks, so:
///  * every record reaches every phone it can (not just the first neighbour that acknowledged it),
///  * a record never bounces back to a phone that has it, and is never sent twice to it.
///
/// Size: a few bytes per author phone, independent of the number of records.
class HaveSummary {
  /// author -> (highest sequence held, missing ranges [from, to] below it)
  final Map<String, ({int max, List<List<int>> gaps})> actors;
  const HaveSummary(this.actors);

  static const int maxGapRanges = 64;

  /// Builds a summary from every author's held sequence numbers. Never claims more than is held:
  /// past [maxGapRanges] missing ranges, the highest number is lowered instead (the peer may
  /// then resend a few records this phone has, which are ignored as duplicates).
  factory HaveSummary.fromSequences(Map<String, Iterable<int>> seqs) {
    final out = <String, ({int max, List<List<int>> gaps})>{};
    seqs.forEach((actor, values) {
      final sorted = values.where((v) => v > 0).toSet().toList()..sort();
      if (sorted.isEmpty) return;
      final gaps = <List<int>>[];
      var expected = 1;
      var max = sorted.last;
      for (final s in sorted) {
        if (s > expected) {
          if (gaps.length == maxGapRanges) {
            max = expected - 1;
            break;
          }
          gaps.add([expected, s - 1]);
        }
        expected = s + 1;
      }
      if (max > 0) out[actor] = (max: max, gaps: gaps.where((g) => g[0] <= max).toList());
    });
    return HaveSummary(out);
  }

  bool has(String actor, int seq) {
    final a = actors[actor];
    if (a == null || seq > a.max || seq < 1) return false;
    for (final g in a.gaps) {
      if (seq >= g[0] && seq <= g[1]) return false;
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
        for (final e in actors.entries) e.key: {'m': e.value.max, if (e.value.gaps.isNotEmpty) 'g': e.value.gaps},
      };

  /// Tolerant parser: anything malformed is treated as "has nothing" for that author, which can
  /// only cause extra (duplicate) sends, never a missed record.
  static HaveSummary? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final out = <String, ({int max, List<List<int>> gaps})>{};
    raw.forEach((k, v) {
      if (k is! String || v is! Map) return;
      final m = v['m'];
      if (m is! int || m < 1) return;
      final gaps = <List<int>>[];
      final g = v['g'];
      if (g is List) {
        for (final r in g.take(maxGapRanges)) {
          if (r is List && r.length == 2 && r[0] is int && r[1] is int && r[0] <= r[1]) gaps.add([r[0] as int, r[1] as int]);
        }
      }
      out[k] = (max: m, gaps: gaps);
    });
    return HaveSummary(out);
  }
}
