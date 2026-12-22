// Psiphon "Wild" sweep planning: a systematic protocol-family x
// egress-region grid, ordered so both axes are covered early and
// the first combination that carries real traffic wins.
//
// This file is pure planning logic (no I/O): the store drives the
// existing PsiphonEngine through the plan, one attempt at a time,
// and the engine's own traffic proof decides success. Nothing here
// invents a protocol: every name below is a tunnel-core protocol
// the native bridge already lists (see PsiphonBridge.kt), grouped
// by transport family so a sweep can force one family at a time
// instead of letting tunnel-core pick from the whole list.

/// One transport family: the protocols forced for one attempt.
class PsiFamily {
  const PsiFamily(this.id, this.protocols);
  final String id; // direct | inproxy | meek | all
  final List<String> protocols;
}

const kPsiDirectProtocols = [
  'SSH',
  'OSSH',
  'TLS-OSSH',
  'QUIC-OSSH',
  'SHADOWSOCKS-OSSH',
];

const kPsiMeekProtocols = [
  'UNFRONTED-MEEK-HTTPS-OSSH',
  'UNFRONTED-MEEK-OSSH',
  'FRONTED-MEEK-OSSH',
  'FRONTED-MEEK-HTTP-OSSH',
  'FRONTED-MEEK-QUIC-OSSH',
];

const kPsiInproxyProtocols = [
  'INPROXY-WEBRTC-SSH',
  'INPROXY-WEBRTC-OSSH',
  'INPROXY-WEBRTC-QUIC-OSSH',
  'INPROXY-WEBRTC-FRONTED-MEEK-OSSH',
];

/// Every protocol the bridge knows, in the bridge's own priority
/// order. The normal (non-Wild) connect uses exactly this list.
const kPsiAllProtocols = [
  ...kPsiDirectProtocols,
  ...kPsiMeekProtocols,
  ...kPsiInproxyProtocols,
];

/// Families in sweep rank order: direct first (fastest when it
/// works), then inproxy (volunteer WebRTC relays, built for
/// heavily filtered networks), then meek/fronted (slow but hard
/// to block), then everything at once as the last resort.
const kPsiFamilies = [
  PsiFamily('direct', kPsiDirectProtocols),
  PsiFamily('inproxy', kPsiInproxyProtocols),
  PsiFamily('meek', kPsiMeekProtocols),
  PsiFamily('all', kPsiAllProtocols),
];

PsiFamily? psiFamilyById(String id) {
  for (final f in kPsiFamilies) {
    if (f.id == id) return f;
  }
  return null;
}

/// Near-Iran egress first: far exits add 100+ ms and meek to a
/// far region has taken ~48s on the user's phone. '' = all
/// regions, always last (it is the widest net, not a region).
const kPsiWildRegions = ['DE', 'NL', 'GB', 'FR', 'AT', 'CH', 'SE', 'PL', ''];

/// One sweep attempt: force [family] protocols, egress [region]
/// ('' = all regions).
class WildAttempt {
  const WildAttempt(this.family, this.region);
  final PsiFamily family;
  final String region;

  String get key => '${family.id}|$region';

  @override
  bool operator ==(Object other) => other is WildAttempt && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'WildAttempt($key)';
}

/// Builds the ordered sweep plan.
///
/// Ordering is diagonal over the family x region grid: attempts
/// sort by (familyRank + regionRank), then familyRank, so the
/// sweep covers a new family and a new region alternately instead
/// of exhausting one axis first. A remembered winning combination
/// ([lastWinFamily]/[lastWinRegion]) goes first, then the user's
/// pinned country ([userRegion]) is honoured strictly: every
/// attempt stays in that country, never all-regions. [maxAttempts] caps the plan so one Wild run
/// is bounded and cancellable, never an endless loop.
List<WildAttempt> wildPlan({
  String userRegion = '',
  String lastWinFamily = '',
  String lastWinRegion = '',
  int maxAttempts = 18,
  bool meekAllowed = true,
}) {
  final user = userRegion.trim().toUpperCase();
  // A pinned country is the user's word: the sweep stays inside
  // it. All-regions attempts used to interleave from the second
  // try, so Wild could "win" in a country the user had excluded.
  final regions = user.isNotEmpty ? [user] : kPsiWildRegions;
  // In VPN/combo mode the TUN coming up kills meek transports
  // (phone logs 2026-12-22), so a meek win would die the moment
  // the layer is applied: sweep only families that survive it.
  // The 'all' family keeps its id but loses its meek protocols.
  final families = <PsiFamily>[
    for (final f in kPsiFamilies)
      if (meekAllowed || f.id != 'meek')
        meekAllowed
            ? f
            : PsiFamily(
                f.id,
                f.protocols.where((x) => !x.contains('MEEK')).toList(),
              ),
  ];
  final grid = <({WildAttempt a, int score, int fam})>[];
  for (var fi = 0; fi < families.length; fi++) {
    for (var ri = 0; ri < regions.length; ri++) {
      grid.add((
        a: WildAttempt(families[fi], regions[ri]),
        score: fi + ri,
        fam: fi,
      ));
    }
  }
  grid.sort((x, y) {
    final c = x.score.compareTo(y.score);
    return c != 0 ? c : x.fam.compareTo(y.fam);
  });
  final out = <WildAttempt>[];
  final seen = <String>{};
  void push(WildAttempt a) {
    if (seen.add(a.key)) out.add(a);
  }

  // Remembered winner first: on the same network it is the most
  // likely combination to work again.
  final win = psiFamilyById(lastWinFamily);
  if (win != null && (meekAllowed || win.id != 'meek')) {
    final wr = lastWinRegion.trim().toUpperCase();
    // A winner outside the user's pinned country (including an
    // all-regions winner) is only reused when no country is
    // pinned; the pin is the user's word.
    if (user.isEmpty || wr == user) {
      push(
        WildAttempt(
          !meekAllowed
              ? families.firstWhere((f) => f.id == 'all')
              : win,
          wr,
        ),
      );
    }
  }
  for (final g in grid) {
    push(g.a);
  }
  if (maxAttempts > 0 && out.length > maxAttempts) {
    return out.sublist(0, maxAttempts);
  }
  return out;
}

/// The family a forced protocol list belongs to, or null when
/// the list is empty (bridge default = every protocol) or does
/// not match one family. A list containing any meek protocol
/// but not exactly the meek family is the full/default set.
PsiFamily? psiFamilyForProtocols(List<String> protocols) {
  if (protocols.isEmpty) return null;
  for (final f in kPsiFamilies) {
    if (f.protocols.length == protocols.length &&
        f.protocols.toSet().containsAll(protocols)) {
      return f;
    }
  }
  return null;
}

/// Bounded recovery plan after an established tunnel dies
/// (typically the VPN layer coming up: Android reports a
/// network change and tunnel-core tears its tunnels down and
/// re-dials; phone log 2026-12-22). At most 4 fresh dials,
/// each different from the last, never an endless loop:
/// 1. same family + region (affinity server, fastest re-dial),
/// 2. next family, same region (a transport the network just
///    killed is not retried unchanged),
/// 3. direct, all regions (drop a possibly dead egress),
/// 4. all protocols, all regions (widest net),
/// then inproxy/meek all-regions only if dedupe left room.
/// The caller logs every attempt and fails honestly when the
/// plan is exhausted; success is still real-traffic proof.
List<WildAttempt> psiRecoveryPlan({
  required List<String> currentProtocols,
  required String currentRegion,
  int maxAttempts = 4,
  String pinnedRegion = '',
  bool meekAllowed = true,
}) {
  final region = currentRegion.trim().toUpperCase();
  final pin = pinnedRegion.trim().toUpperCase();
  PsiFamily fam(String id) {
    final f = psiFamilyById(id)!;
    if (meekAllowed || id != 'all') return f;
    return PsiFamily(
      'all',
      f.protocols.where((x) => !x.contains('MEEK')).toList(),
    );
  }

  var current =
      psiFamilyForProtocols(currentProtocols) ?? psiFamilyById('all')!;
  // A meek tunnel that just died under the VPN layer is not
  // re-dialed as meek: start from the widest surviving family.
  if (!meekAllowed && current.id == 'meek') current = fam('all');
  if (!meekAllowed && current.id == 'all') current = fam('all');
  const nextId = {
    'direct': 'inproxy',
    'inproxy': 'meek',
    'meek': 'all',
    'all': 'direct',
  };
  var next = nextId[current.id]!;
  if (!meekAllowed && next == 'meek') next = 'all';
  // Pinned country: every recovery attempt stays in it; only
  // the family rotates. Unpinned: widen to all regions as before.
  final wide = pin.isNotEmpty ? pin : '';
  final candidates = <WildAttempt>[
    WildAttempt(current, pin.isNotEmpty ? pin : region),
    WildAttempt(fam(next), pin.isNotEmpty ? pin : region),
    WildAttempt(fam('direct'), wide),
    WildAttempt(fam('all'), wide),
    WildAttempt(fam('inproxy'), wide),
    if (meekAllowed) WildAttempt(fam('meek'), wide),
  ];
  final out = <WildAttempt>[];
  final seen = <String>{};
  for (final a in candidates) {
    if (seen.add(a.key)) out.add(a);
    if (out.length >= maxAttempts) break;
  }
  return out;
}

/// Outcome of one finished attempt, for the progress list.
class WildResult {
  const WildResult({
    required this.familyId,
    required this.region,
    required this.ok,
    required this.ms,
    this.note = '',
  });
  final String familyId;
  final String region;
  final bool ok;
  final int ms;
  final String note;
}
