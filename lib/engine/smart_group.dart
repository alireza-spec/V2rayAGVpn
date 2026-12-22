// Smart config group: rank one group's configs by what was
// actually measured on this phone, so "connect fastest" tries
// the real fastest first and falls over to the next ones.
//
// Ranking is deliberately transparent, no invented score:
//   1. fresh real-delay ping (measured through the tunnel by
//      the core delay test), fastest first;
//   2. stale real-delay ping, fastest first;
//   3. never tested, original group order;
//   4. proven dead (ping -1 or traffic-failed) — never a
//      connect candidate while anything else exists.
// Recorded download speed only breaks near-ties inside the
// fresh tier (within 15% ping), because a 40 ms config that
// carried 2 Mbps is not faster in use than a 45 ms config that
// carried 30 Mbps.

class SmartRank {
  const SmartRank(this.link, this.tier, this.pingMs);
  final String link;

  /// 0 fresh ping, 1 stale ping, 2 untested, 3 dead.
  final int tier;
  final int pingMs;
}

/// How long a real-delay verdict stays "fresh" for ranking.
const kSmartFreshSeconds = 2 * 3600;

List<SmartRank> rankSmartGroup(
  List<String> links, {
  required Map<String, int> pings,
  required Map<String, int> pingAt,
  required Map<String, double> speeds,
  required Set<String> trafficFailed,
  required int nowSeconds,
}) {
  final idx = {for (var i = 0; i < links.length; i++) links[i]: i};
  SmartRank of(String l) {
    final p = pings[l];
    if (trafficFailed.contains(l) || p == -1) return SmartRank(l, 3, -1);
    if (p == null || p <= 0) return SmartRank(l, 2, -1);
    final at = pingAt[l] ?? 0;
    final fresh = at > 0 && nowSeconds - at < kSmartFreshSeconds;
    return SmartRank(l, fresh ? 0 : 1, p);
  }

  final ranked = links.map(of).toList();
  ranked.sort((a, b) {
    if (a.tier != b.tier) return a.tier.compareTo(b.tier);
    if (a.tier == 0 || a.tier == 1) {
      // Near-tie on ping: recorded speed decides.
      final hi = a.pingMs > b.pingMs ? a.pingMs : b.pingMs;
      final lo = a.pingMs < b.pingMs ? a.pingMs : b.pingMs;
      if (hi > 0 && (hi - lo) / hi <= 0.15) {
        final sa = speeds[a.link] ?? 0;
        final sb = speeds[b.link] ?? 0;
        if (sa != sb) return sb.compareTo(sa);
      }
      final c = a.pingMs.compareTo(b.pingMs);
      if (c != 0) return c;
    }
    return (idx[a.link] ?? 0).compareTo(idx[b.link] ?? 0);
  });
  return ranked;
}

/// Connect candidates in try order: everything except proven
/// dead, capped at [maxTries] so one tap is bounded. When every
/// config is proven dead the list is empty — the caller reports
/// that honestly instead of reconnecting to a dead config.
List<String> smartCandidates(List<SmartRank> ranked, {int maxTries = 5}) =>
    ranked.where((r) => r.tier < 3).take(maxTries).map((r) => r.link).toList();

/// Which configs still need a real-delay test before ranking:
/// untested or stale, best-known first (stale ping order, then
/// group order), capped so a huge group cannot turn one tap
/// into an hour of sequential delay tests. Fresh verdicts are
/// reused as-is; proven-dead configs are not retested here
/// (the group's own Test button is the way to re-decide them).
List<String> smartNeedsTest(
  List<String> links, {
  required Map<String, int> pings,
  required Map<String, int> pingAt,
  required Set<String> trafficFailed,
  required int nowSeconds,
  int cap = 80,
}) {
  final idx = {for (var i = 0; i < links.length; i++) links[i]: i};
  final need = <String>[];
  for (final l in links) {
    if (trafficFailed.contains(l)) continue;
    final p = pings[l];
    if (p == -1) continue;
    if (p != null && p > 0) {
      final at = pingAt[l] ?? 0;
      if (at > 0 && nowSeconds - at < kSmartFreshSeconds) continue;
    }
    need.add(l);
  }
  need.sort((a, b) {
    final pa = pings[a] ?? 0;
    final pb = pings[b] ?? 0;
    final ka = pa > 0 ? pa : 1 << 30;
    final kb = pb > 0 ? pb : 1 << 30;
    final c = ka.compareTo(kb);
    return c != 0 ? c : (idx[a] ?? 0).compareTo(idx[b] ?? 0);
  });
  return need.take(cap).toList();
}
