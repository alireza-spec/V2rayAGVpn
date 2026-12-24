import 'delay_test.dart';
import 'import_formats.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show compute;

import 'extra_settings.dart' show blockRules, isValidIpv4;
import 'fronting.dart';
import 'log_filter.dart';
import 'speed_test.dart';
import 'native.dart';
import 'providers.dart';
import 'tcp_probe.dart';
import 'vpn_core.dart';

// SubInfo moved to providers.dart in v10.1.12 (ProviderBundle
// carries each config's origin sub); re-exported so existing
// imports of pool_engine.dart keep working.
export 'providers.dart' show SubInfo;
export 'log_filter.dart';

class Candidate {
  final String link, remark, config;
  final SubInfo sub;
  int? delayMs; // TCP/TLS handshake ms (stage 1, cheap signal only)
  int? realMs; // v10.1.12: real delay through the tunnel; null = untested, -1 = tested, failed
  String? ipConfig;
  String get cfg => ipConfig ?? config;
  Candidate(this.link, this.remark, this.config, this.sub);
}

/// v10.1.12: order candidates by REAL delay (through the tunnel),
/// the way a real-delay client picks a server. Handshake time alone is a
/// weak signal under DPI: a config can open TCP fast and still carry
/// no traffic, and a working config can fail the handshake probe.
/// Groups: real-tested OK (fastest first), handshake-reachable but
/// real-untested, unreached and untested, real-tested failed last.
List<Candidate> orderByRealDelay(List<Candidate> ranked) {
  // Decorated sort: group/key computed once per candidate (not per
  // comparison) and the input index breaks ties, so equal candidates
  // keep their ranked order (List.sort is not stable). On a 17k pool
  // the old comparator re-derived the group ~n·log(n) times.
  final deco = <(int, int, int, Candidate)>[
    for (var i = 0; i < ranked.length; i++)
      (
        (ranked[i].realMs ?? -1) > 0
            ? 0
            : ranked[i].realMs == null
            ? (ranked[i].delayMs != null ? 1 : 2)
            : 3,
        ranked[i].realMs ?? ranked[i].delayMs ?? 0,
        i,
        ranked[i],
      ),
  ];
  deco.sort((a, b) {
    if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
    if (a.$1 < 2 && a.$2 != b.$2) return a.$2.compareTo(b.$2);
    return a.$3.compareTo(b.$3);
  });
  return [for (final d in deco) d.$4];
}

/// Same link sampled twice (duplicate rows in a bundle/sub) must
/// be tried once per run: phone log tried IPV 4 twice in 1s.
List<Candidate> dedupeCandidatesByLink(List<Candidate> cands) {
  final seen = <String>{};
  return [
    for (final c in cands)
      if (seen.add(c.link)) c,
  ];
}

/// Identity of a candidate for dedupe: protocol + endpoint
/// (host:port) + credential (uuid/password) + the transport
/// fields that can change where traffic actually goes (network,
/// security, SNI/Host/path/service, REALITY keys, flow). The
/// remark and cosmetic params (fp, alpn, allowInsecure, ech)
/// are NOT part of it: phone log 2026-12-22, Automatic
/// real-delay tested the same TR Gaming server 10 times because
/// the bundle carried it 10 times under links that differed
/// only outside the endpoint+credential, and exact-link dedupe
/// saw 10 distinct configs. Distinct endpoint, credential or
/// transport keeps a candidate distinct. Falls back to the
/// link without its fragment when the config cannot be read.
String candidateIdentityKey(Candidate c) {
  try {
    final d = jsonDecode(c.config);
    if (d is Map<String, dynamic>) {
      final obs = d['outbounds'];
      if (obs is List) {
        for (final o in obs) {
          if (o is! Map<String, dynamic>) continue;
          final proto = '${o['protocol'] ?? ''}'.toLowerCase();
          if (proto == 'freedom' || proto == 'blackhole' || proto == 'dns') {
            continue;
          }
          final s = o['settings'];
          if (s is! Map<String, dynamic>) break;
          String host = '';
          var port = 0;
          var cred = '';
          final vn = s['vnext'];
          if (vn is List && vn.isNotEmpty && vn.first is Map) {
            final v0 = (vn.first as Map).cast<String, dynamic>();
            host = '${v0['address'] ?? ''}';
            port = (v0['port'] as num?)?.toInt() ?? 0;
            final users = v0['users'];
            if (users is List && users.isNotEmpty && users.first is Map) {
              final u0 = (users.first as Map).cast<String, dynamic>();
              cred = '${u0['id'] ?? u0['password'] ?? ''}';
              final flow = '${u0['flow'] ?? ''}';
              if (flow.isNotEmpty) cred = '$cred|$flow';
            }
          }
          if (host.isEmpty) host = '${s['address'] ?? ''}';
          if (port <= 0) port = (s['port'] as num?)?.toInt() ?? 0;
          if (cred.isEmpty) {
            cred = '${s['id'] ?? s['password'] ?? s['secretKey'] ?? ''}';
          }
          final servers = s['servers'];
          if (servers is List && servers.isNotEmpty && servers.first is Map) {
            final s0 = (servers.first as Map).cast<String, dynamic>();
            if (host.isEmpty) host = '${s0['address'] ?? ''}';
            if (port <= 0) port = (s0['port'] as num?)?.toInt() ?? 0;
            if (cred.isEmpty) {
              cred =
                  '${s0['password'] ?? s0['method'] ?? ''}'
                  '${s0['users'] is List && (s0['users'] as List).isNotEmpty ? '|${((s0['users'] as List).first as Map)['id'] ?? ''}' : ''}';
            }
          }
          final peers = s['peers'];
          if (host.isEmpty &&
              peers is List &&
              peers.isNotEmpty &&
              peers.first is Map) {
            final ep = '${(peers.first as Map)['endpoint'] ?? ''}';
            final cut = ep.lastIndexOf(':');
            if (cut > 0) {
              host = ep.substring(0, cut);
              port = int.tryParse(ep.substring(cut + 1)) ?? 0;
            }
          }
          if (host.isEmpty || port <= 0) break;
          final ss = o['streamSettings'];
          var transport = '';
          if (ss is Map) {
            final m = ss.cast<String, dynamic>();
            String nested(String key, List<String> fields) {
              final v = m[key];
              if (v is! Map) return '';
              return fields.map((f) => '${v[f] ?? ''}').join('/');
            }

            transport = [
              '${m['network'] ?? ''}',
              '${m['security'] ?? ''}',
              nested('tlsSettings', ['serverName']),
              nested('realitySettings', ['serverName', 'publicKey', 'shortId']),
              nested('wsSettings', ['path']),
              nested('httpupgradeSettings', ['path', 'host']),
              nested('xhttpSettings', ['path', 'host', 'mode']),
              nested('splithttpSettings', ['path', 'host']),
              nested('grpcSettings', ['serviceName']),
              nested('hysteriaSettings', ['version']),
            ].join('|');
            // MASQUE/WireGuard variants on one endpoint are NOT
            // duplicates: alpn picks H3 vs H2, finalmask picks
            // fragment/noise — deduping them would silently drop
            // the fragment candidate from its only window.
            if (proto == 'masque' || proto == 'wireguard') {
              transport =
                  '$transport|${nested('tlsSettings', ['alpn'])}'
                  '|${m['finalmask'] == null ? '' : 'finalmask'}';
            }
            // ws Host header can route to a different backend.
            final ws = m['wsSettings'];
            if (ws is Map && ws['headers'] is Map) {
              transport = '$transport|${(ws['headers'] as Map)['Host'] ?? ''}';
            }
          }
          return '$proto|${host.toLowerCase()}|$port|$cred|$transport';
        }
      }
    }
  } catch (_) {}
  final hash = c.link.indexOf('#');
  return hash < 0 ? c.link : c.link.substring(0, hash);
}

/// Dedupe by [candidateIdentityKey], first occurrence wins
/// (input order is already ranked/sampled). This is the dedupe
/// Automatic ranking and the attempt set use; exact-link
/// dedupe alone let 10 copies of one server burn the whole
/// real-delay test set.
List<Candidate> dedupeCandidates(List<Candidate> cands) {
  final seen = <String>{};
  return [
    for (final c in cands)
      if (seen.add(candidateIdentityKey(c))) c,
  ];
}

/// Known loopback inbounds the app itself adds to every config
/// it starts, so the exit-IP/geo lookup (and traffic proof)
/// always has a local SOCKS/HTTP proxy whose port AND auth the
/// app knows. The flutter_vless-generated config carries only
/// its tun2socks SOCKS inbound (10807), and in VPN mode the
/// plugin's native side rewrites every managed inbound's
/// accounts to random credentials the Dart side never sees —
/// that is why config connects showed blank IP/location while
/// Psiphon (known 10818/10819, no auth) filled in. Managed
/// tags (socks-in/http-in) + loopback listen are the shape the
/// plugin's session authorization accepts; a custom tag is
/// rejected INVALID_CONFIG. In proxy-only mode the known auth
/// survives and the lookup rides these inbounds directly; in
/// VPN mode the native rewrite still locks them, so the geo
/// lookup then falls back to a throwaway core built from the
/// same config with a known-auth SOCKS inbound (see
/// Native.geoLookup) — either way the measured exit is the
/// connected config's exit, never a guess.
const kLocalSocksPort = 10808;
const kLocalHttpPort = 10809;

/// Returns [cfgJson] with the known-auth loopback SOCKS
/// (127.0.0.1:[kLocalSocksPort], tag socks-in) and HTTP
/// (127.0.0.1:[kLocalHttpPort], tag http-in) inbounds ensured:
/// an existing socks/http inbound on one of those ports is
/// normalized to the known tag/listen/auth, a missing one is
/// added, and every other inbound (the plugin's tun2socks
/// SOCKS on 10807, user JSON inbounds) is left untouched.
/// Returns the input unchanged on any parse failure — never
/// break a start on a patch failure.
String ensureLocalInbounds(
  String cfgJson, {
  required String user,
  required String pass,
}) {
  try {
    final d = jsonDecode(cfgJson);
    if (d is! Map<String, dynamic>) return cfgJson;
    final raw = d['inbounds'];
    final inbounds = <Map<String, dynamic>>[
      if (raw is List)
        for (final i in raw)
          if (i is Map) i.cast<String, dynamic>(),
    ];
    Map<String, dynamic> known(String proto, int port, String tag) => {
      'tag': tag,
      'listen': '127.0.0.1',
      'port': port,
      'protocol': proto,
      'settings': {
        if (proto == 'socks') 'auth': 'password',
        'accounts': [
          {'user': user, 'pass': pass},
        ],
        if (proto == 'socks') 'udp': true,
      },
      'sniffing': {
        'enabled': true,
        'destOverride': ['http', 'tls', 'quic'],
        'routeOnly': true,
      },
    };
    for (final (proto, port, tag) in [
      ('socks', kLocalSocksPort, 'socks-in'),
      ('http', kLocalHttpPort, 'http-in'),
    ]) {
      final idx = inbounds.indexWhere(
        (i) =>
            '${i['protocol']}'.toLowerCase() == proto &&
            (i['port'] as num?)?.toInt() == port,
      );
      if (idx >= 0) {
        // Keep an existing managed tag (routing rules may
        // reference it); a custom tag would be rejected by the
        // plugin's VPN session authorization, so it is renamed.
        final existingTag = '${inbounds[idx]['tag'] ?? ''}';
        const managed = {'socks', 'socks-in', 'http', 'http-in'};
        inbounds[idx] = known(
          proto,
          port,
          managed.contains(existingTag) ? existingTag : tag,
        );
      } else if (!inbounds.any((i) => (i['port'] as num?)?.toInt() == port)) {
        // Port free: add ours. If another protocol already owns
        // the port, leave the config alone rather than clash.
        inbounds.add(known(proto, port, tag));
      }
    }
    d['inbounds'] = inbounds;
    return jsonEncode(d);
  } catch (_) {
    return cfgJson;
  }
}

/// Geo lookup retry schedule (background, never blocks
/// Connected): quick first retry while the tunnel settles,
/// then backing off. The old single 20s retry left the card
/// blank for the whole session when it also failed.
const kGeoRetryDelays = <Duration>[
  Duration(seconds: 5),
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(seconds: 60),
];

/// Bounded attempt set for one connect run: reachable / real-proven
/// first (input order is already ranked), then the rest, at most
/// [maxAttempts]. A real-delay timeout is unknown, never a reason
/// to stop at one candidate (CDN: 17 reachable, 1 timeout, gave up).
List<Candidate> selectAttemptCandidates(
  List<Candidate> ranked, {
  int maxAttempts = 8,
  Set<String> rejected = const {},
  Set<String> alreadyTried = const {},
}) {
  // Single pass, no intermediate copies of a possibly 17k list:
  // proven candidates fill the attempt set first; the rest are kept
  // only up to the cap (more can never be attempted), and once the
  // proven set alone reaches the cap the scan stops entirely.
  if (maxAttempts <= 0) return const [];
  final seen = <String>{};
  final proven = <Candidate>[];
  final rest = <Candidate>[];
  for (final c in ranked) {
    // Identity, not exact link: 10 copies of one server must
    // not fill the whole attempt set either.
    if (!seen.add(candidateIdentityKey(c)) ||
        rejected.contains(c.link) ||
        alreadyTried.contains(c.link)) {
      continue;
    }
    if ((c.realMs ?? -1) > 0 || c.delayMs != null) {
      proven.add(c);
      if (proven.length >= maxAttempts) break;
    } else if (rest.length < maxAttempts) {
      rest.add(c);
    }
  }
  return [...proven, ...rest.take(maxAttempts - proven.length)];
}

/// Real-delay verdict for one config, v2rayNG measureDelay style:
/// a measured ms, an honest failure, or an honest timeout after
/// the retry. There is no "unknown" verdict: a Dart-side timeout
/// (-2 from the core adapter) is retried once at the end of the
/// batch, and only then reported as [RealDelayVerdict.timeout].
enum RealDelayVerdict { ok, failed, timeout, cancelled }

RealDelayVerdict classifyRealDelay(int ms) => ms > 0
    ? RealDelayVerdict.ok
    : ms == -2
    ? RealDelayVerdict.timeout
    : RealDelayVerdict.failed;

class RealDelayResult {
  final int ms; // >0 measured, -1 failed, -2 timeout
  final RealDelayVerdict verdict;
  final bool retried;
  const RealDelayResult(this.ms, this.verdict, {this.retried = false});
  String get label => switch (verdict) {
    RealDelayVerdict.ok => '$ms ms',
    RealDelayVerdict.failed => 'failed',
    RealDelayVerdict.timeout => 'timeout',
    RealDelayVerdict.cancelled => 'cancelled',
  };
}

/// Config handed to the core's standalone delay test
/// (flutter_vless getServerDelay: a throwaway core process with
/// its own authenticated SOCKS inbound on a random port, then an
/// HTTP HEAD through it — the v2rayNG measureDelay shape).
/// The native side replaces inbounds itself, but it KEEPS the
/// config's routing and DNS, so a config whose rules send the
/// test host direct/blocked (Iran-direct, geo rules, ad block)
/// would measure the direct path or nothing at all, and tunnel
/// DNS (tcp://8.8.8.8 through the proxy) makes healthy configs
/// fail on DNS alone. Pin the measurement to the proxy outbound:
/// no inbounds (no port clash with a live session), one TCP rule
/// to the proxy tag, local DNS for the test host. Outbounds and
/// streamSettings are untouched, so fragment/finalmask, ECH,
/// dialerProxy chains and the server address measure as-is.
/// The app's own UID is excluded from its TUN (blockedApps), so
/// the throwaway core bypasses a live VPN and measures the
/// tested config itself, never the tunnel.
String delayTestConfig(String cfg) {
  try {
    final d = jsonDecode(cfg);
    if (d is! Map<String, dynamic>) return cfg;
    final obs = d['outbounds'];
    if (obs is! List || obs.isEmpty) return cfg;
    Map<String, dynamic>? proxy;
    for (final o in obs) {
      if (o is! Map<String, dynamic>) continue;
      final proto = '${o['protocol'] ?? ''}'.toLowerCase();
      if (proto == 'freedom' || proto == 'blackhole' || proto == 'dns') {
        continue;
      }
      proxy = o;
      break;
    }
    if (proxy == null) return cfg;
    var tag = '${proxy['tag'] ?? ''}';
    const reserved = {'direct', 'blackhole', 'api', 'dns'};
    if (tag.isEmpty || reserved.contains(tag)) {
      tag = 'proxy';
      var k = 2;
      bool taken(String t) =>
          obs.any((o) => o is Map && o['tag'] == t && !identical(o, proxy));
      while (taken(tag)) {
        tag = 'proxy-${k++}';
      }
      proxy['tag'] = tag;
    }
    d.remove('inbounds');
    d.remove('observatory');
    d.remove('burstObservatory');
    d['routing'] = {
      'domainStrategy': 'AsIs',
      'rules': [
        {'type': 'field', 'network': 'tcp', 'outboundTag': tag},
      ],
    };
    final oldDns = d['dns'];
    d['dns'] = {
      // Same resolver shape as a connected config: TCP DNS first
      // (localhost-only left server-hostname resolution to the
      // filtered system resolver and every delay timed out).
      'servers': ['tcp://1.1.1.1', 'tcp://8.8.8.8', 'localhost'],
      'queryStrategy': 'UseIPv4',
      if (oldDns is Map && oldDns['hosts'] != null) 'hosts': oldDns['hosts'],
    };
    return jsonEncode(d);
  } catch (_) {
    return cfg;
  }
}

/// One standalone real-delay measurement: sanitized [config],
/// test [url], hard [timeout]. Returns ms > 0, -1 failed, or
/// -2 when the Dart side timed out (the native job may still be
/// running on its single-thread executor).
typedef RealDelayMeasure = Future<int> Function(
  String config,
  String url,
  Duration timeout,
);

/// Sequential real-delay batch (the native delay executor is
/// single-threaded; parallel submissions only queue and then
/// false-timeout). One config's timeout NEVER aborts the batch:
/// every item gets a final verdict, timeouts are retried once
/// at the end with a shorter timeout (by then an abandoned
/// native job has drained, so a known-good config queued behind
/// a blackholed one still shows its ms), and a short drain wait
/// after each timeout keeps the next submission out of the
/// abandoned job's way. [onProgress] fires per first-pass item,
/// [onResult] once per item with its final verdict.
Future<List<RealDelayResult>> runRealDelayBatch<T>(
  List<T> items, {
  required String? Function(T item) configOf,
  required String Function(T item) labelOf,
  required RealDelayMeasure measure,
  String url = 'http://cp.cloudflare.com/',
  Duration perConfig = const Duration(seconds: 10),
  Duration retryTimeout = const Duration(seconds: 6),
  Duration drainWait = Duration.zero,
  bool retryTimeouts = true,
  int concurrency = 1,
  bool Function()? cancelled,
  void Function(int done, int total)? onProgress,
  void Function(T item, RealDelayResult result)? onResult,
  void Function(String line)? log,
  Future<void> Function(Duration d)? sleep,
}) async {
  final wait = sleep ?? Future.delayed;
  final results = List<RealDelayResult?>.filled(items.length, null);
  final timedOut = <int>[];
  var done = 0;
  Future<int> once(T item, Duration timeout) async {
    final cfg = configOf(item);
    if (cfg == null || cfg.isEmpty) return -1;
    try {
      return await measure(delayTestConfig(cfg), url, timeout);
    } catch (_) {
      return -1;
    }
  }

  var nextIdx = 0;
  Future<void> batchWorker() async {
    while (nextIdx < items.length) {
      if (cancelled?.call() ?? false) return;
      final i = nextIdx++;
      final item = items[i];
      final ms = await once(item, perConfig);
      done++;
      onProgress?.call(done, items.length);
      if (retryTimeouts && classifyRealDelay(ms) == RealDelayVerdict.timeout) {
        timedOut.add(i);
        log?.call(
          'Real delay ${labelOf(item)}: timeout, retrying after the rest',
        );
        if (drainWait > Duration.zero) await wait(drainWait);
      } else {
        final r = RealDelayResult(ms, classifyRealDelay(ms));
        results[i] = r;
        log?.call('Real delay ${labelOf(item)}: ${r.label}');
        onResult?.call(item, r);
      }
    }
  }

  await Future.wait(
    List.generate(
      concurrency.clamp(1, 4) < items.length
          ? concurrency.clamp(1, 4)
          : (items.isEmpty ? 1 : items.length),
      (_) => batchWorker(),
    ),
  );
  // Retry pass: one shorter attempt per timeout, same rules —
  // a retry timeout is the final honest verdict, never unknown,
  // and it does not stop the remaining retries.
  for (var j = 0; j < timedOut.length; j++) {
    final i = timedOut[j];
    final item = items[i];
    if (cancelled?.call() ?? false) break;
    if (drainWait > Duration.zero) await wait(drainWait);
    final ms = await once(item, retryTimeout);
    final r = RealDelayResult(ms, classifyRealDelay(ms), retried: true);
    results[i] = r;
    log?.call('Real delay ${labelOf(item)}: ${r.label} (retry)');
    onResult?.call(item, r);
  }
  for (final i in timedOut) {
    if (results[i] == null) {
      // Cancelled before the retry: the first-pass timeout is a
      // measured verdict, count/report it instead of dropping it
      // (phone log: '0 verified, 0 failed, 0 timeout' after 3
      // timeouts because pending retries vanished on cancel).
      final r = RealDelayResult(-2, RealDelayVerdict.timeout);
      results[i] = r;
      onResult?.call(items[i], r);
    }
  }
  for (var i = 0; i < items.length; i++) {
    if (results[i] == null) {
      final r = RealDelayResult(-2, RealDelayVerdict.cancelled);
      results[i] = r;
      onResult?.call(items[i], r);
    }
  }
  final ok = results.where((r) => r!.verdict == RealDelayVerdict.ok).length;
  final failed = results
      .where((r) => r!.verdict == RealDelayVerdict.failed)
      .length;
  final timeout = results
      .where((r) => r!.verdict == RealDelayVerdict.timeout)
      .length;
  final cancelledCount = results
      .where((r) => r!.verdict == RealDelayVerdict.cancelled)
      .length;
  log?.call(
    'Real test finished: $ok verified, $failed failed, $timeout timeout'
    '${cancelledCount > 0 ? ', $cancelledCount not tested (cancelled)' : ''}',
  );
  return [for (final r in results) r!];
}

/// CONNECTED line with no empty-field colon: location and ping
/// segments appear only when measured.
String connectedLogLine(
  String remark,
  String? location,
  int? pingMs, {
  bool pingMeasured = true,
}) {
  final parts = <String>[
    if (location != null && location.trim().isNotEmpty) location.trim(),
    if (pingMs != null && pingMs > 0) 'ping $pingMs ms',
    if (!pingMeasured) 'traffic NOT measured (strict check is off)',
  ];
  if (parts.isEmpty) return 'CONNECTED via $remark';
  final hasLoc = location != null && location.trim().isNotEmpty;
  return 'CONNECTED via $remark${hasLoc ? ': ' : ', '}${parts.join(', ')}';
}

/// v10.1.6: structural pre-check for a parsed config JSON. The
/// core rejects configs with missing outbound fields (its native
/// parser fails them), and free subscriptions are full of those:
/// without this check the engine burns a core start per rotten
/// config. This is deliberately forgiving — unknown protocols
/// pass, and only a clearly missing address/port/credential for
/// a known protocol fails — because the core start itself stays
/// the final gate; this just skips the obviously dead ones fast.
bool configLooksValid(String cfg) {
  try {
    final d = jsonDecode(cfg);
    if (d is! Map<String, dynamic>) return false;
    final obs = d['outbounds'];
    if (obs is! List || obs.isEmpty) return false;
    Map<String, dynamic>? proxy;
    for (final o in obs) {
      if (o is! Map<String, dynamic>) continue;
      final proto = '${o['protocol'] ?? ''}'.toLowerCase();
      if (proto == 'freedom' || proto == 'blackhole') continue;
      proxy = o;
      break;
    }
    if (proxy == null) return false;
    final proto = '${proxy['protocol'] ?? ''}'.toLowerCase();
    final settings = proxy['settings'];
    if (settings is! Map<String, dynamic>) return false;
    String? firstStr(List<Object?> xs) {
      for (final x in xs) {
        if (x is String && x.isNotEmpty) return x;
      }
      return null;
    }

    int portOf(Map<String, dynamic> m) {
      final p = m['port'];
      if (p is int) return p;
      if (p is num) return p.toInt();
      return 0;
    }

    Map<String, dynamic>? vnextEntry(Map<String, dynamic> s) {
      final vn = s['vnext'];
      if (vn is List && vn.isNotEmpty && vn.first is Map<String, dynamic>) {
        return vn.first as Map<String, dynamic>;
      }
      return null;
    }

    Map<String, dynamic>? vnextUser(Map<String, dynamic> s) {
      final v0 = vnextEntry(s);
      if (v0 == null) return null;
      final users = v0['users'];
      if (users is List &&
          users.isNotEmpty &&
          users.first is Map<String, dynamic>) {
        return users.first as Map<String, dynamic>;
      }
      return null;
    }

    final v0 = vnextEntry(settings);
    final vu = vnextUser(settings);
    final servers = settings['servers'];
    final s0 =
        servers is List &&
            servers.isNotEmpty &&
            servers.first is Map<String, dynamic>
        ? servers.first as Map<String, dynamic>
        : null;
    final s0u =
        s0 != null &&
            s0['users'] is List &&
            (s0['users'] as List).isNotEmpty &&
            (s0['users'] as List).first is Map<String, dynamic>
        ? (s0['users'] as List).first as Map<String, dynamic>
        : null;
    if (proto == 'wireguard') {
      // v10.1.12: WARP mode config shape: secretKey + peers[]
      // with host:port endpoints, no vnext/servers address.
      final peers = settings['peers'];
      if (firstStr([settings['secretKey']]) == null) return false;
      if (peers is! List ||
          peers.isEmpty ||
          peers.first is! Map<String, dynamic>)
        return false;
      final ep = '${(peers.first as Map<String, dynamic>)['endpoint'] ?? ''}';
      final cut = ep.lastIndexOf(':');
      if (cut <= 0 || int.tryParse(ep.substring(cut + 1)) == null) return false;
      return true;
    }
    final address = firstStr([
      v0?['address'],
      settings['address'],
      s0?['address'],
    ]);
    final port = v0 != null
        ? portOf(v0)
        : (portOf(settings) > 0
              ? portOf(settings)
              : (s0 != null ? portOf(s0) : 0));
    if (address == null || port <= 0) return false;
    switch (proto) {
      case 'vless':
      case 'vmess':
        if (firstStr([vu?['id'], settings['id'], s0u?['id']]) == null)
          return false;
      case 'trojan':
        if (firstStr([settings['password'], s0?['password']]) == null)
          return false;
      case 'shadowsocks':
        if (firstStr([settings['password'], s0?['password']]) == null)
          return false;
      default:
        break;
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// The server host of a share link, for display and testing.
/// vmess links carry base64 JSON; the
/// rest parse as URLs.
String? serverHostFromLink(String link) {
  try {
    if (link.startsWith('vmess://')) {
      final raw = link.substring(8).split('#').first;
      final j = jsonDecode(
        utf8.decode(base64.decode(base64.normalize(raw))),
      ) as Map<String, dynamic>;
      final add = '${j['add'] ?? ''}';
      return add.isEmpty ? null : add;
    }
    final h = Uri.parse(link).host;
    return h.isEmpty ? null : h;
  } catch (_) {
    return null;
  }
}

/// v10.1.7: loose base64 decode for pasted blobs: whitespace
/// stripped, URL-safe alphabet accepted, padding repaired. Used
/// by paste import (encoded config lists) and the Tools codec
/// page. Returns null when the text is not base64 at all.
String? decodeBase64Loose(String s) {
  try {
    final b = s.replaceAll(_wsRe, '').replaceAll('-', '+').replaceAll('_', '/');
    if (b.isEmpty || !RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(b)) return null;
    return utf8.decode(
      base64.decode(base64.normalize(b)),
      allowMalformed: true,
    );
  } catch (_) {
    return null;
  }
}

/// v10.1.7: normalize a pasted full Xray JSON config (common export
/// export style) so the plugin accepts it in VPN mode. The
/// plugin's VPN session authorization rejects socks/http
/// inbounds that do not listen on loopback or carry a custom
/// tag, so such inbounds are pinned to 127.0.0.1 and to a
/// managed tag (socks/http, uniquified when needed), and
/// routing rules that referenced the old tags are rewritten.
/// Everything else (outbounds, routing, dns) is untouched.
/// Returns the normalized JSON string, or null when the input
/// is not a config object with at least one outbound.
String? normalizeJsonConfig(String json) {
  try {
    final d = jsonDecode(json);
    if (d is! Map<String, dynamic>) return null;
    final obs = d['outbounds'];
    if (obs is! List || obs.isEmpty) return null;
    final inbounds = d['inbounds'];
    if (inbounds is List) {
      const managed = {'socks', 'socks-in', 'http', 'http-in'};
      final used = <String>{};
      for (final ib in inbounds) {
        if (ib is Map<String, dynamic>) used.add('${ib['tag'] ?? ''}');
      }
      final rename = <String, String>{};
      for (final ib in inbounds) {
        if (ib is! Map<String, dynamic>) continue;
        final proto = '${ib['protocol'] ?? ''}'.toLowerCase();
        if (proto != 'socks' && proto != 'http') continue;
        final listen = '${ib['listen'] ?? ''}';
        if (listen != '127.0.0.1' && listen != '::1' && listen != 'localhost') {
          ib['listen'] = '127.0.0.1';
        }
        final tag = '${ib['tag'] ?? ''}';
        if (!managed.contains(tag)) {
          var nt = proto;
          var k = 2;
          while (used.contains(nt)) {
            nt = '${proto}_$k';
            k++;
          }
          used.add(nt);
          if (tag.isNotEmpty) rename[tag] = nt;
          ib['tag'] = nt;
        }
      }
      if (rename.isNotEmpty) {
        final routing = d['routing'];
        if (routing is Map<String, dynamic>) {
          final rules = routing['rules'];
          if (rules is List) {
            for (final r in rules) {
              if (r is! Map<String, dynamic>) continue;
              final it = r['inboundTag'];
              if (it is List) {
                for (var i = 0; i < it.length; i++) {
                  if (it[i] is String && rename.containsKey(it[i]))
                    it[i] = rename[it[i]!]!;
                }
              } else if (it is String && rename.containsKey(it)) {
                r['inboundTag'] = rename[it]!;
              }
            }
          }
        }
      }
    }
    return jsonEncode(d);
  } catch (_) {
    return null;
  }
}

/// v10.1.7: a pasted full JSON config becomes a storable link:
/// 'json:' + base64url(normalized JSON). The pasted text may
/// itself be base64-encoded. Returns null when the text is not
/// a JSON config.
String? jsonLinkFromText(String text) {
  final t = text.trim();
  final candidates = <String>[t];
  if (!t.contains('://') && !t.startsWith('{')) {
    final decoded = decodeBase64Loose(t);
    if (decoded != null) candidates.add(decoded.trim());
  }
  for (final c in candidates) {
    if (!c.startsWith('{')) continue;
    final norm = normalizeJsonConfig(c);
    if (norm != null) return 'json:${base64Url.encode(utf8.encode(norm))}';
  }
  return null;
}

/// v10.1.7: the normalized JSON behind a 'json:' link, or null
/// when the link is malformed or not a config.
String? decodeJsonLink(String link) {
  if (!link.startsWith('json:')) return null;
  try {
    final raw = utf8.decode(
      base64.decode(base64.normalize(link.substring(5))),
      allowMalformed: true,
    );
    return normalizeJsonConfig(raw);
  } catch (_) {
    return null;
  }
}

/// v10.1.7: the first proxy outbound's server (host + port) of a
/// config JSON, for display, testing and geo. Returns null when
/// no usable server is found.
({String host, int port})? jsonServerHostPort(String cfg) {
  try {
    final d = jsonDecode(cfg);
    if (d is! Map<String, dynamic>) return null;
    final obs = d['outbounds'];
    if (obs is! List) return null;
    for (final o in obs) {
      if (o is! Map<String, dynamic>) continue;
      final proto = '${o['protocol'] ?? ''}'.toLowerCase();
      if (proto == 'freedom' || proto == 'blackhole') continue;
      final s = o['settings'];
      if (s is! Map<String, dynamic>) return null;
      String? host;
      var port = 0;
      final vn = s['vnext'];
      if (vn is List && vn.isNotEmpty && vn.first is Map<String, dynamic>) {
        final v0 = vn.first as Map<String, dynamic>;
        host = '${v0['address'] ?? ''}';
        final p = v0['port'];
        port = p is int ? p : (p is num ? p.toInt() : 0);
      }
      host ??= '${s['address'] ?? ''}';
      if (port <= 0) {
        final p = s['port'];
        port = p is int ? p : (p is num ? p.toInt() : 0);
      }
      if (host.isEmpty) {
        final servers = s['servers'];
        if (servers is List &&
            servers.isNotEmpty &&
            servers.first is Map<String, dynamic>) {
          final s0 = servers.first as Map<String, dynamic>;
          host = '${s0['address'] ?? ''}';
          final p = s0['port'];
          port = p is int ? p : (p is num ? p.toInt() : 0);
        }
      }
      if (host.isEmpty) {
        final peers = s['peers'];
        if (peers is List &&
            peers.isNotEmpty &&
            peers.first is Map<String, dynamic>) {
          final ep =
              '${(peers.first as Map<String, dynamic>)['endpoint'] ?? ''}';
          final cut = ep.lastIndexOf(':');
          if (cut > 0) {
            host = ep.substring(0, cut);
            port = int.tryParse(ep.substring(cut + 1)) ?? 0;
          }
        }
      }
      if (host.isEmpty || port <= 0) return null;
      return (host: host, port: port);
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// v10.1.9: every subscription URL in a pasted block, in
/// order, deduplicated. URLs may sit inside prose, be
/// comma-separated, quoted or bracketed; a whole-body base64
/// blob is decoded first (the same loose decoder the config
/// import uses). Only http(s) URLs count: share links
/// (vless://...) are configs, not subscriptions. Trailing
/// sentence punctuation (.,;:!?)]}) is stripped, so a URL
/// pasted as "https://host/sub, https://host/sub2" yields
/// both URLs instead of one broken token.
List<String> extractSubUrls(String text) {
  final out = <String>[];
  final seen = <String>{};
  void scan(String t) {
    for (final m in RegExp(r'''https?://[^\s<>"'`]+''').allMatches(t)) {
      // Comma/semicolon-joined URLs ("https://a,https://b")
      // match as one token: split only where a separator is
      // directly followed by a new URL, so commas inside a
      // single URL (query values) survive.
      for (var u in m.group(0)!.split(RegExp(r'[,;](?=https?://)'))) {
        while (u.isNotEmpty && '.,;:!?)]}\'"'.contains(u[u.length - 1])) {
          u = u.substring(0, u.length - 1);
        }
        if (u.isNotEmpty && seen.add(u)) out.add(u);
      }
    }
  }

  scan(text);
  final decoded = decodeBase64Loose(text);
  if (decoded != null && decoded != text) scan(decoded);
  return out;
}

/// v10.1.7: display name of a JSON config: its server, or a
/// generic label when the server cannot be read.
String jsonConfigName(String cfg) {
  // A declared remark is the candidate's identity (WARP
  // candidates carry 'MASQUE H3 162.159.198.1:443' /
  // 'WireGuard 162.159.192.1:2408' there); bare host:port made
  // plain/fragment/H3 attempts indistinguishable in the log.
  try {
    final d = jsonDecode(cfg);
    if (d is Map<String, dynamic>) {
      final r = '${d['remarks'] ?? ''}'.trim();
      if (r.isNotEmpty && r != 'null') return r;
    }
  } catch (_) {}
  final hp = jsonServerHostPort(cfg);
  if (hp == null) return 'JSON config';
  return '${hp.host}:${hp.port}';
}

/// v10.1.8: the DNS servers a config JSON declares, as plain
/// addresses. Servers may be strings ("1.1.1.1") or objects
/// ({"address": "1.1.1.1", ...}). Empty when the config
/// declares none (the system resolver is then used) or when
/// the JSON cannot be read. Informational only: presence of
/// servers does not by itself prove how queries are routed.
List<String> dnsServersOf(String configJson) {
  try {
    final d = jsonDecode(configJson);
    if (d is! Map<String, dynamic>) return [];
    final dns = d['dns'];
    if (dns is! Map<String, dynamic>) return [];
    final servers = dns['servers'];
    if (servers is! List) return [];
    final out = <String>[];
    for (final s in servers) {
      if (s is String && s.isNotEmpty) {
        out.add(s);
      } else if (s is Map<String, dynamic>) {
        final a = '${s['address'] ?? ''}';
        if (a.isNotEmpty) out.add(a);
      }
    }
    return out;
  } catch (_) {
    return [];
  }
}

/// v10.1.8: the leak-test verdict key. 'leak_off' when the
/// VPN is off (unprotected, not a leak), 'leak_ok' when
/// connected and the exit IP differs from the real IP,
/// 'leak_warn' when they are equal (traffic is not
/// tunneled), 'leak_unknown' when either IP is missing —
/// never call an unverified state a leak or a pass.
String leakVerdict({required bool connected, String? realIp, String? exitIp}) {
  if (!connected) return 'leak_off';
  final r = (realIp ?? '').trim();
  final e = (exitIp ?? '').trim();
  if (r.isEmpty || e.isEmpty) return 'leak_unknown';
  return r == e ? 'leak_warn' : 'leak_ok';
}

/// Shared geo-body parser for the tunnel exit lookup.
/// JSON sources carry city/country; plain-IP
/// sources answer the IP only. A failure status is never an
/// answer (it would otherwise poison the card with an empty
/// location).
Map<String, String>? parseGeoBody(String body) {
  try {
    final d = jsonDecode(body);
    if (d is Map<String, dynamic>) {
      if (d['success'] == false || d['status'] == 'fail') return null;
      final ip = '${d['ip'] ?? d['query'] ?? ''}';
      if (ip.isEmpty) return null;
      final loc = [
        d['city'],
        d['country'] ?? d['country_name'] ?? d['countryName'],
      ].where((e) => e != null && '$e'.isNotEmpty).join(', ');
      final cc =
          '${d['countryCode'] ?? d['country_code'] ?? d['country_code2'] ?? (('${d['country']}'.length == 2) ? d['country'] : '')}';
      return {'ip': ip, 'loc': loc, 'cc': cc};
    }
  } catch (_) {}
  final plain = body.trim();
  if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(plain))
    return {'ip': plain, 'loc': '', 'cc': ''};
  return null;
}

String _geoMode(Iterable<String> xs) {
  final counts = <String, int>{};
  var best = '';
  var bestN = 0;
  for (final x in xs) {
    final n = (counts[x] ?? 0) + 1;
    counts[x] = n;
    if (n > bestN) {
      best = x;
      bestN = n;
    }
  }
  return best;
}

/// Exit-location consensus over independent geo sources, all
/// fetched THROUGH the tunnel. A location is shown only when at
/// least two sources agree on the country and they form a strict
/// majority of the located answers: one source can be routed
/// direct by a config's own rules (Iran-direct, geo rules) and
/// then reports the phone's real city — Tehran for a Turkish
/// tunnel was exactly that shape of wrong answer, and a single
/// first-answer-wins lookup had no way to notice. Disagreement,
/// a tie, or a lone located answer is uncertain and returns
/// null, so the card shows unknown instead of a wrong city.
/// IP-only answers (no place) need two agreeing sources too.
Map<String, String>? geoConsensus(List<Map<String, String>?> answers) {
  final located = <Map<String, String>>[];
  final plainIps = <String, int>{};
  for (final a in answers) {
    if (a == null) continue;
    final ip = (a['ip'] ?? '').trim();
    if (ip.isEmpty) continue;
    final cc = (a['cc'] ?? '').trim().toLowerCase();
    final loc = (a['loc'] ?? '').trim();
    if (cc.length == 2 && loc.isNotEmpty) {
      located.add({'ip': ip, 'loc': loc, 'cc': cc});
    } else {
      plainIps[ip] = (plainIps[ip] ?? 0) + 1;
    }
  }
  if (located.isNotEmpty) {
    final byCc = <String, List<Map<String, String>>>{};
    for (final a in located) {
      byCc.putIfAbsent(a['cc']!, () => []).add(a);
    }
    final groups = byCc.values.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final top = groups.first;
    // Plurality wins; only a tie for first place is unknown.
    // The old strict-majority + >=2 rule discarded most real
    // answers (one located source + agreeing plain IPs, or
    // 2 TR vs 1 IR vs 1 DE) and the card stayed "-" for
    // 80-90% of connects. Every answer here was fetched
    // THROUGH the tunnel (pinned routing on the throwaway
    // core), so a lone located answer with no contradiction
    // is measured data, not a guess.
    if (groups.length > 1 && groups[1].length == top.length) {
      // Country tie: still return the exit IP when the IP
      // itself is agreed, location stays unknown and the
      // retry loop keeps hunting for a located consensus.
      final ips = <String, int>{};
      for (final a in located) {
        ips[a['ip']!] = (ips[a['ip']!] ?? 0) + 1;
      }
      plainIps.forEach((ip, n) => ips[ip] = (ips[ip] ?? 0) + n);
      final bestIp = _geoMode(ips.keys.expand((k) => List.filled(ips[k]!, k)));
      if ((ips[bestIp] ?? 0) >= 2) {
        return {'ip': bestIp, 'loc': '', 'cc': ''};
      }
      return null;
    }
    return {
      'ip': _geoMode(top.map((e) => e['ip']!)),
      'loc': _geoMode(top.map((e) => e['loc']!)),
      'cc': top.first['cc']!,
    };
  }
  String? best;
  var bestN = 0;
  var tie = false;
  plainIps.forEach((ip, n) {
    if (n > bestN) {
      best = ip;
      bestN = n;
      tie = false;
    } else if (n == bestN) {
      tie = true;
    }
  });
  if (best == null || tie) return null;
  return {'ip': best!, 'loc': '', 'cc': ''};
}

/// Body of a raw HTTP/1.1 response (the SOCKS geo path speaks
/// HTTP itself, there is no HttpClient over SOCKS). Only a 200
/// counts; chunked and content-length bodies are both decoded.
/// Null on anything malformed — never guess at a partial body.
String? httpBodyFromResponse(List<int> bytes) {
  final headEnd = _indexOfDoubleCrlf(bytes);
  if (headEnd < 0) return null;
  final head = utf8.decode(bytes.sublist(0, headEnd), allowMalformed: true);
  final lines = head.split('\r\n');
  if (lines.isEmpty || !lines.first.contains(' 200')) return null;
  final headers = <String, String>{};
  for (final line in lines.skip(1)) {
    final i = line.indexOf(':');
    if (i > 0) {
      headers[line.substring(0, i).trim().toLowerCase()] = line
          .substring(i + 1)
          .trim()
          .toLowerCase();
    }
  }
  var body = bytes.sublist(headEnd + 4);
  if ((headers['transfer-encoding'] ?? '').contains('chunked')) {
    final out = <int>[];
    var pos = 0;
    while (true) {
      final eol = _indexOfCrlf(body, pos);
      if (eol < 0) return null;
      final size = int.tryParse(
        utf8.decode(body.sublist(pos, eol)).trim().split(';').first,
        radix: 16,
      );
      if (size == null) return null;
      if (size == 0) break;
      final start = eol + 2;
      if (start + size > body.length) return null;
      out.addAll(body.sublist(start, start + size));
      pos = start + size + 2; // chunk + trailing CRLF
      if (pos > body.length) return null;
    }
    body = out;
  } else {
    final len = int.tryParse(headers['content-length'] ?? '');
    if (len != null && body.length > len) body = body.sublist(0, len);
  }
  return utf8.decode(body, allowMalformed: true);
}

int _indexOfCrlf(List<int> b, int from) {
  for (var i = from; i + 1 < b.length; i++) {
    if (b[i] == 13 && b[i + 1] == 10) return i;
  }
  return -1;
}

int _indexOfDoubleCrlf(List<int> b) {
  for (var i = 0; i + 3 < b.length; i++) {
    if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10) {
      return i;
    }
  }
  return -1;
}

// Compiled once: these run over multi-MB subscription bodies, and a
// fresh RegExp per call is pure main-isolate waste.
final _wsRe = RegExp(r'\s');
final _linkSchemeRe = RegExp(r'^(vless|vmess|trojan|ss|hysteria2|hy2)://');
final _configLinkRe = RegExp(
  '(vless|vmess|trojan|ss|hysteria2|hy2)://[^\\s<>\\],;]+',
);

String? _decodeWholeBase64(String t) {
  try {
    final b = t.replaceAll(_wsRe, '').replaceAll('-', '+').replaceAll('_', '/');
    return utf8.decode(
      base64.decode(base64.normalize(b)),
      allowMalformed: true,
    );
  } catch (_) {
    return null;
  }
}

/// Subscription body -> share links (base64 or plain).
List<String> extractLinks(String body) {
  // Content-detected formats (Clash YAML, SIP008, WireGuard
  // .conf) convert to links/json entries first.
  final imported = extractImportedLinks(body);
  if (imported.isNotEmpty) return imported;
  var t = body.trim();
  if (!t.contains('://')) {
    final decoded = _decodeWholeBase64(t);
    if (decoded == null) return [];
    t = decoded;
  }
  if (t.contains('\r') && !t.contains('\n')) {
    // CR-only body (rare): keep the exact old split semantics.
    return t
        .split('\r')
        .map((e) => e.trim())
        .where(_linkSchemeRe.hasMatch)
        .toList();
  }
  // Line scan without materialising every line as a trimmed copy:
  // only lines that can start a link are substringed/trimmed. Same
  // result as split(/[\r\n]+/).map(trim).where(scheme).
  final out = <String>[];
  var start = 0;
  while (start <= t.length) {
    var end = t.indexOf('\n', start);
    if (end < 0) end = t.length;
    // Cheap pre-check on the first non-space character before
    // allocating the trimmed line.
    var i = start;
    while (i < end && (t[i] == ' ' || t[i] == '\t' || t[i] == '\r')) {
      i++;
    }
    if (i < end) {
      final line = t.substring(i, end).trim();
      if (_linkSchemeRe.hasMatch(line)) out.add(line);
    }
    if (end == t.length) break;
    start = end + 1;
  }
  return out;
}

/// File/text import: finds config links anywhere in the body, not only
/// at the start of a line, so surrounding text, JSON, commas, quotes and
/// labels are ignored and only real configs are returned. A whole-body
/// base64 subscription is decoded first, like extractLinks does.
List<String> extractConfigLinks(String body) {
  final imported = extractImportedLinks(body);
  if (imported.isNotEmpty) return imported;
  var text = body.trim();
  if (!text.contains('://')) {
    final decoded = _decodeWholeBase64(text);
    if (decoded == null) return [];
    text = decoded;
  }
  final seen = <String>{};
  final out = <String>[];
  for (final m in _configLinkRe.allMatches(text)) {
    var link = m.group(0)!;
    while (link.endsWith('"') || link.endsWith("'")) {
      link = link.substring(0, link.length - 1);
    }
    // The regex already guarantees a real scheme + non-empty body;
    // a Uri.tryParse per match (17k of them) bought nothing — a
    // malformed authority is rejected later by core.parse anyway.
    if (seen.add(link)) out.add(link);
  }
  return out;
}

/// Spreads users out: random pick among the few servers near the best
/// delay measured for THIS user, not always the single best one.
Candidate chooseFrom(
  List<Candidate> ranked,
  Random rng, [
  int Function(Candidate)? key,
]) {
  final k = key ?? (c) => c.delayMs!;
  final best = k(ranked.first);
  final limit = max(best * 1.1, best + 100.0);
  final near = ranked.where((c) => k(c) <= limit).take(3).toList();
  return near[rng.nextInt(near.length)];
}

enum Phase {
  idle,
  searching,
  testing,
  connecting,
  connected,
  switching,
  failed,
}

class EngineState {
  final Phase phase;
  final int step; // 0 fetch, 1 test, 2 connect, 3 verify
  final String message;
  final String? configName, exitIp, location, realIp, proxyInfo, providerName;
  // The connected server's own host resolved to an IP (ingress),
  // shown on its own row, separate from the measured exit IP:
  // the two differ on relay/CDN configs and conflating them
  // showed the server's city as the exit location before.
  final String? serverIp;
  // v10.1.1: the exit country code (lowercase, e.g. 'us'), for the
  // Home button's flag wash. Separate from location (which embeds
  // a flag emoji + name) so the button never has to parse text.
  final String? countryCode;
  final bool tunOk;
  // True only when exitIp was measured THROUGH the tunnel
  // (local HTTP proxy or SOCKS, multi-source consensus). There
  // is no server-host geo fallback any more: an unmeasured exit
  // stays unknown and must never pass a leak test.
  final bool exitIpMeasured;
  // v1.0.7: true while the background geo lookup for the current
  // session is still running. The card shows a small spinner in
  // place of "-" for IP/Location while this is true, so the user
  // sees "detecting" instead of "empty"; it goes false on success
  // OR failure, so a dead lookup never spins forever.
  final bool geoLoading;
  final int? delayMs;
  final SubInfo? sub;
  final CoreStatus traffic;
  const EngineState({
    this.phase = Phase.idle,
    this.step = 0,
    this.message = '',
    this.configName,
    this.exitIp,
    this.serverIp,
    this.location,
    this.realIp,
    this.proxyInfo,
    this.providerName,
    this.countryCode,
    this.tunOk = false,
    this.exitIpMeasured = false,
    this.geoLoading = false,
    this.delayMs,
    this.sub,
    this.traffic = const CoreStatus(),
  });
}

/// v1.0.7: returns [cfgJson] with Xray DNS queryStrategy forced to
/// UseIPv6 (Settings → IPv6, default off). An existing dns section
/// keeps its servers; a missing one gets Cloudflare's, matching the
/// app's Psiphon-VPN config. Returns the input unchanged when it is
/// not a JSON object (never break a start on a patch failure).
/// Literal-IP configs are unaffected by construction: queryStrategy
/// only guides domain resolution, and they have no domain to resolve.
String withIpv6Dns(String cfgJson) => tuneConfig(cfgJson, ipv6: true);

/// v10.1.12: connection tuning verified on the user's phone:
/// - Remote DNS over TCP (tcp://8.8.8.8): UDP DNS cannot pass
///   through VLESS WebSocket servers, which left sites stuck
///   connecting. 'localhost' (system resolver) stays as fallback
///   so the proxy server's own hostname still resolves locally,
///   never through a foreign resolver filtered in Iran.
/// - QUIC reject (UDP 443 → blackhole): browsers fall back to TCP
///   instead of hanging on HTTP/3 through the tunnel.
/// An existing dns section keeps its servers (user JSON configs are
/// respected); the QUIC rule is added only when a blackhole
/// outbound exists and no such rule is present. Returns the input
/// unchanged on any patch failure — never break a start.
/// DNS servers for the Settings resolver choice. TCP/DoH forms
/// keep DNS inside the tunnel on transports that cannot carry
/// plain UDP DNS; localhost remains the fallback that resolves
/// the proxy server's own hostname locally.
List<String> dnsServersFor(String mode, {String customDns = ''}) =>
    switch (mode) {
      'cloudflare' => ['tcp://1.1.1.1', 'tcp://1.0.0.1', 'localhost'],
      'google' => ['tcp://8.8.8.8', 'tcp://8.8.4.4', 'localhost'],
      'doh' => ['https://1.1.1.1/dns-query', 'tcp://1.1.1.1', 'localhost'],
      'system' => ['localhost'],
      // DNS Scanner pick: validated IPv4 only, TCP form so it
      // rides the tunnel, localhost fallback for the server's
      // own hostname. Invalid input falls back to auto, never a
      // broken resolver string in the config.
      'custom' =>
        isValidIpv4(customDns)
            ? ['tcp://$customDns', 'localhost']
            : ['tcp://1.1.1.1', 'tcp://8.8.8.8', 'localhost'],
      _ => ['tcp://1.1.1.1', 'tcp://8.8.8.8', 'localhost'],
    };

String tuneConfig(
  String cfgJson, {
  bool ipv6 = false,
  bool iranDirect = false,
  String dnsMode = 'auto',
  bool blockQuic = true,
  String logLevel = 'warning',
  String echConfig = '',
  String cipherSuites = '',
  bool blockAds = false,
  bool blockMalicious = false,
  bool geoExtReady = false,
  String customDns = '',
  bool mux = false,
}) {
  try {
    final m = jsonDecode(cfgJson);
    if (m is! Map<String, dynamic>) return cfgJson;
    if (const {'error', 'warning', 'info', 'debug'}.contains(logLevel)) {
      final log =
          (m['log'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      log['loglevel'] = logLevel;
      m['log'] = log;
    }
    final dns =
        (m['dns'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
    dns.putIfAbsent(
      'servers',
      () => dnsServersFor(dnsMode, customDns: customDns),
    );
    // UseIP (both families, happy-eyeballs order) rather than
    // UseIPv6-only: on an IPv4-only network AAAA-only answers
    // stall, while UseIP keeps IPv6 where it really works.
    // This is the other clients' default shape.
    dns['queryStrategy'] = ipv6 ? 'UseIP' : 'UseIPv4';
    m['dns'] = dns;
    // Sniffing lets domain rules (Iran-direct) see hostnames on
    // TUN traffic that otherwise arrives as bare IPs.
    final inbounds = m['inbounds'];
    if (inbounds is List) {
      for (final i in inbounds) {
        if (i is Map) {
          i.putIfAbsent(
            'sniffing',
            () => {
              'enabled': true,
              'destOverride': ['http', 'tls', 'quic'],
              'routeOnly': true,
            },
          );
        }
      }
    }
    final obs = m['outbounds'];
    // Mux (other clients' default: on, concurrency 8): one
    // connection carries many streams, fewer handshakes for DPI
    // to fingerprint and faster page loads. Only where it is
    // safe: proxy protocols that support it, never over a
    // flow (xtls-rprx-vision is incompatible with mux), never
    // overriding a mux the config already carries, and never
    // on freedom/blackhole/dns/wireguard/socks outbounds.
    if (mux && obs is List) {
      for (final o in obs) {
        if (o is! Map) continue;
        if (!const {
          'vless',
          'vmess',
          'trojan',
          'shadowsocks',
        }.contains(o['protocol'])) {
          continue;
        }
        if (o['mux'] != null) continue;
        var hasFlow = false;
        final settings = o['settings'];
        if (settings is Map) {
          final vnext = settings['vnext'];
          if (vnext is List) {
            for (final v in vnext) {
              if (v is Map && v['users'] is List) {
                for (final u in v['users'] as List) {
                  if (u is Map && '${u['flow'] ?? ''}'.isNotEmpty) {
                    hasFlow = true;
                  }
                }
              }
            }
          }
          if ('${settings['flow'] ?? ''}'.isNotEmpty) hasFlow = true;
        }
        if (hasFlow) continue;
        o['mux'] = {
          'enabled': true,
          'concurrency': 8,
          'xudpConcurrency': 8,
          'xudpProxyUDP443': blockQuic ? 'reject' : 'allow',
        };
      }
    }
    // Stage 3: optional ECH config list + TLS cipher suites from
    // Settings, applied only where the config has TLS settings
    // and does not already carry its own ECH value.
    if ((echConfig.isNotEmpty || cipherSuites.isNotEmpty) && obs is List) {
      for (final o in obs) {
        if (o is! Map) continue;
        if (!const {
          'vless',
          'vmess',
          'trojan',
          'shadowsocks',
          'hysteria',
        }.contains(o['protocol']))
          continue;
        final ss = o['streamSettings'];
        if (ss is! Map || ss['security'] != 'tls') continue;
        final tls = ss['tlsSettings'];
        if (tls is! Map) continue;
        if (echConfig.isNotEmpty &&
            ((tls['echConfigList'] as String?)?.isEmpty ?? true))
          tls['echConfigList'] = echConfig;
        if (cipherSuites.isNotEmpty &&
            ((tls['cipherSuites'] as String?)?.isEmpty ?? true))
          tls['cipherSuites'] = cipherSuites;
      }
    }
    // Ads/malicious blocking needs a blackhole outbound; configs
    // without one get it added (same outbound the QUIC rule uses).
    if ((blockAds || blockMalicious) &&
        obs is List &&
        !obs.any((o) => o is Map && o['tag'] == 'blackhole')) {
      obs.add({'protocol': 'blackhole', 'tag': 'blackhole'});
    }
    final hasBlock =
        obs is List && obs.any((o) => o is Map && o['tag'] == 'blackhole');
    final hasDirect =
        obs is List && obs.any((o) => o is Map && o['tag'] == 'direct');
    if ((blockQuic && hasBlock) ||
        (iranDirect && hasDirect) ||
        ((blockAds || blockMalicious) && hasBlock)) {
      final routing =
          (m['routing'] as Map?)?.cast<String, dynamic>() ??
          <String, dynamic>{};
      final rules = (routing['rules'] as List?) ?? const [];
      final added = <Map<String, dynamic>>[];
      // Block rules first: an ad/malicious domain must never be
      // sent direct by the Iran rule or proxied by a catch-all.
      // ext: geo rules only when a verified extra geo file is on
      // disk (geoExtReady); otherwise the built-in domain list.
      if ((blockAds || blockMalicious) &&
          hasBlock &&
          !rules.any(
            (r) => r is Map && '${r['domain']}'.contains('category-ads-all'),
          )) {
        added.addAll(
          blockRules(
            blockAds: blockAds,
            blockMalicious: blockMalicious,
            geoExtReady: geoExtReady,
          ),
        );
      }
      if (blockQuic &&
          hasBlock &&
          !rules.any(
            (r) =>
                r is Map &&
                r['outboundTag'] == 'blackhole' &&
                '${r['port']}' == '443',
          )) {
        added.add({
          'type': 'field',
          'network': 'udp',
          'port': '443',
          'outboundTag': 'blackhole',
        });
      }
      // v10.1.12: Iran-direct preset:
      // .ir domains and LAN ranges bypass the tunnel. Plain
      // domain/CIDR rules only — no geosite/geoip database is
      // bundled, and a rule needing one would break the core.
      if (iranDirect &&
          hasDirect &&
          !rules.any(
            (r) => r is Map && '${r['domain']}'.contains('domain:ir'),
          )) {
        added.add({
          'type': 'field',
          'domain': ['domain:ir'],
          'outboundTag': 'direct',
        });
        added.add({
          'type': 'field',
          'ip': [
            '10.0.0.0/8',
            '172.16.0.0/12',
            '192.168.0.0/16',
            '127.0.0.0/8',
          ],
          'outboundTag': 'direct',
        });
      }
      if (added.isNotEmpty) routing['rules'] = [...added, ...rules];
      m['routing'] = routing;
    }
    return jsonEncode(m);
  } catch (_) {
    return cfgJson;
  }
}

class _Fetched {
  final SubInfo info;
  final List<String> links;
  _Fetched(this.info, this.links);
}

class _Proof {
  final bool ok, vpnUp;
  final Map<String, String>? geo;
  final int ping;
  _Proof(this.ok, this.vpnUp, this.geo, this.ping);
}

String _same(String s) => s;
bool _all(String s) => true;
void _noop(String s) {}

/// What to try first, from the give-up counters: no local proxy on
/// every config means the core started but nothing answered to test
/// through (the proxy-mode trap); mostly start failures mean bad
/// configs; otherwise the servers answer but carry no traffic.
String diagnosisHint(int tried, int startFail, int noTraffic, int noProxy) {
  if (noProxy > 0 && noProxy == tried) {
    return 'No local proxy answered on any config: the core started but there was nothing to test through. Try VPN mode instead of Proxy mode, then reconnect.';
  }
  if (startFail > noTraffic) {
    return 'The core rejected or failed to start most configs: refresh the providers and try again.';
  }
  return 'Servers answered the handshake but carried no traffic: try another provider, or one known-good config in Personal mode.';
}

class PoolEngine {
  PoolEngine(
    this.core, {
    required this.poolUrls,
    this.maxCandidates = 120,
    this.probeBudget = const Duration(seconds: 12),
  });

  final VpnCore core;
  List<String> poolUrls;
  List<String> directLinks = [];
  // v10.1.12: origin subscription per direct link (provider bundles
  // only), so a connected provider config knows which sub it came
  // from and the info box can show that sub's live usage. Empty on
  // the personal path, where candidates get their SubInfo from the
  // fetched subscription itself.
  Map<String, SubInfo> _linkOrigin = const {};
  List<String> blockedApps = [];
  bool keepOriginal = false,
      cdnFragment = false,
      proxyOnly = false,
      strictVerify = true;
  // v1.0.7: Settings → IPv6 switch (default off). When true, every
  // core-mode config started by this engine gets queryStrategy
  // UseIPv6 patched in (see withIpv6Dns). Psiphon never touches this.
  bool useIpv6 = false;
  bool iranDirect = false;
  String dnsMode = 'auto';
  bool blockQuic = true;
  bool blockAds = false, blockMalicious = false, geoExtReady = false;
  bool muxEnabled = false;
  String customDns = '';
  bool autoFailover = true;
  String coreLogLevel = 'warning';
  String echConfig = '', cipherSuites = '';
  // v1.0.7: the local proxy port this engine proved works (found by
  // _findProxy during verification). The Share relay forwards to it;
  // null when no local proxy was proven for this session.
  int? get localProxyPort => _proxyPort;
  String fragLen = '100-200', fragInt = '10-20';
  bool Function(String)? fallbackFilter;
  List<String> priority = ['tr gaming'];
  String Function(String) transform = _same;
  bool Function(String) linkFilter = _all;
  void Function(String) log = _noop;
  final LogDeduper _deduper = LogDeduper();
  void _emitLog(String m) {
    // Emit through [log], never back through _emitLog: recursing fed
    // every emitted line into the deduper a second time, which both
    // doubled the regex work per line and corrupted the repeat-run
    // state (summary/line alternated as the "current" key), so
    // repeats were not actually suppressed.
    for (final line in _deduper.add(m)) {
      log(line);
    }
  }

  void _flushLog() {
    for (final line in _deduper.flush()) {
      log(line);
    }
  }

  final int maxCandidates;
  final Duration probeBudget;

  final _rng = Random.secure();
  final _ctrl = StreamController<EngineState>.broadcast();
  Stream<EngineState> get states => _ctrl.stream;

  StreamSubscription<CoreStatus>? _st;
  Timer? _watch, _subTimer, _tick;
  bool _wanted = false,
      _checking = false,
      _pingOk = false,
      _tunOk = false,
      _restarting = false;

  /// True while a single-config real test is using the core.
  bool testingReal = false;
  bool _realTestCancelled = false;

  /// Cancel an in-flight single-config real test (store/UI hook).
  /// Cancellation is the user acting, never a config failure.
  void cancelRealTest() {
    if (testingReal) _realTestCancelled = true;
  }

  /// Show a connecting state immediately (e.g. while Smart/Auto is
  /// still refreshing providers, before any server is tried), so the
  /// power button does not sit on NOT CONNECTED for seconds.
  void announce(String msg) {
    if (_phase == Phase.idle || _phase == Phase.failed) {
      _phase = Phase.searching;
      _step = 0;
      _msg = msg;
      _emit();
    }
  }

  /// Report a final failure from outside the engine (Smart Connect's
  /// last step, after Psiphon itself gave up).
  void failWith(String msg) {
    _phase = Phase.failed;
    _msg = msg;
    _emit();
  }

  /// A fallback outside this engine connected (Auto/Smart ->
  /// Psiphon): the providers' failure is no longer the Home
  /// state, so clear it instead of leaving NOT CONNECTED +
  /// the failure text over a live tunnel. Only a failed phase
  /// is cleared; a live engine session is never touched.
  void clearFailure() {
    if (_phase != Phase.failed) return;
    _phase = Phase.idle;
    _msg = '';
    _emit();
  }

  int _skipped = 0, _usableSubs = 0;
  int _fails = 0, _step = 0, _off = 0;
  // Give-up diagnosis counters (cumulative across providers, reset
  // on every fresh connect): how many configs were tried, how many
  // the core failed to start, how many started but carried no
  // traffic, and how many had no local proxy at all to test through.
  int _cTried = 0, _cStartFail = 0, _cNoTraffic = 0, _cNoProxy = 0;
  int _cUnknown = 0; // real-delay timeouts: unknown, not failed
  int _gen = 0; // connect generation: stale async work dies
  bool _alive(int gen) => _wanted && gen == _gen;
  final Set<String> _triedThisRun = {};
  bool _lastProveNoProxy = false;
  final Set<String> _bad = {};
  // v10.1.6: links the core itself rejected with INVALID_CONFIG.
  // Unlike _bad (prove failures, which can be transient), a
  // core rejection is deterministic for a given config, so these
  // are NEVER retried in this app session: _gather skips them
  // and _select never re-samples them. Cleared only by an app
  // restart, which is also when provider data is re-read. This
  // is what stops the chat (and auto) grind over the same rotten
  // free-subscription links on every connect.
  final Set<String> _badInvalid = {};
  List<Candidate> _ranked = [];
  Candidate? _cur;
  DateTime? _connectedAt;
  int? _proxyPort;
  String? _subUrl;
  List<ProviderBundle>? _bundles;
  int _bundleIdx = 0;
  BundleFetcher? _bundleFetcher;
  String? _bundleName;
  List<int>? _b0, _bl;

  Phase _phase = Phase.idle;
  String _msg = '';
  String? _name, _ip, _loc, _realIp, _proxyInfo, _cc;
  String? _serverIp, _serverHost, _curCfg;
  // Known auth for the local inbounds this engine adds
  // (ensureLocalInbounds), rotated per connect run and kept
  // for the session so geo/proof/share can authenticate.
  String _localUser = '', _localPass = '';
  ({String user, String pass})? get localProxyAuth =>
      _localUser.isEmpty ? null : (user: _localUser, pass: _localPass);
  void _rotateLocalAuth() {
    String token() =>
        List.generate(16, (_) => '0123456789abcdef'[_rng.nextInt(16)]).join();
    _localUser = 'v2rayag-${token()}';
    _localPass = token() + token();
  }

  bool _ipMeasured = false;
  int? _delay;
  SubInfo? _sub;
  CoreStatus _traffic = const CoreStatus();
  CoreStatus? _live;

  String? _restoredLink;

  /// Real-delay test endpoint, set from Store (Settings → Real delay test URL).
  /// v10.1.7: plain http://cp.cloudflare.com/ (root, no TLS, no
  /// generate_204). Device-proven: the HTTPS generate_204 URLs
  /// marked healthy configs as failed (the TLS fetch through the
  /// config fails where a plain HTTP fetch succeeds), while the
  /// plain Cloudflare root gives an almost-real ping. The old
  /// generate_204 links are gone from every test path.
  String testUrl = kDefaultDelayTestUrl;
  String delayTestType = 'url';
  int delayTimeoutSec = 5;
  bool delayWarm = true;
  List<String> get _testUrls {
    final out = <String>[];
    for (final u in [testUrl, 'http://cp.cloudflare.com/']) {
      if (u.isNotEmpty && !out.contains(u)) out.add(u);
    }
    return out;
  }

  String? get currentLink => _cur?.link ?? _restoredLink;
  String? get currentProvider => _bundleName;
  bool _geoLoading = false;
  int _geoGen = 0;

  EngineState get state => EngineState(
    phase: _phase,
    step: _step,
    message: _msg,
    configName: _name,
    exitIp: _ip,
    serverIp: _serverIp,
    exitIpMeasured: _ipMeasured,
    location: _loc,
    realIp: _realIp,
    proxyInfo: _proxyInfo,
    providerName: _bundleName,
    countryCode: _cc,
    tunOk: _tunOk,
    geoLoading: _geoLoading,
    delayMs: _delay,
    sub: _sub,
    traffic: _live ?? _traffic,
  );
  void _emit() => _ctrl.add(state);

  Future<void> connect() async {
    if (_wanted) return; // serialized: one connect op at a time
    _rotateLocalAuth();
    final gen = ++_gen;
    _wanted = true;
    // A plain connect must not inherit Automatic's per-bundle cap:
    // phone log 2026-12-22, WARP/CDN after an auto run gave up with
    // "Diagnosis: tried 0" because _maxTriesPerBundle/_triesThisBundle
    // (and _fastAuto/_bundles) were left over and the candidate loop
    // never ran. Reset every bundle-scoped field here.
    _bundles = null;
    _bundleIdx = 0;
    _bundleFetcher = null;
    _bundleName = null;
    _maxTriesPerBundle = 0;
    _triesThisBundle = 0;
    _fastAuto = false;
    _preferredTried.clear();
    _probedBundles.clear();
    _triedThisRun.clear();
    _listen();
    try {
      _phase = Phase.searching;
      _step = 0;
      _msg = 'Fetching servers';
      _emit();
      if (!proxyOnly && !await core.requestPermission()) {
        await _fail('VPN permission was not granted', gen: gen);
        return;
      }
      if (!_alive(gen)) return;
      _bad.clear();
      _cTried = _cStartFail = _cNoTraffic = _cNoProxy = _cUnknown = 0;
      _ranked = [];
      _linkOrigin = const {};
      _cur = null;
      // v10.1.4: a new session must never display the previous
      // session's location: clear the card fields here (disconnect
      // already does, but a session can also start after a failure
      // without one). _finish fills them again on success.
      _name = _ip = _loc = _proxyInfo = _cc = _serverIp = _serverHost =
          _curCfg = null;
      _ipMeasured = false;
      _socksPort = null;
      await _hardStop();
      if (!_alive(gen)) return;
      await _select(first: true, gen: gen);
    } catch (e) {
      if (!_alive(gen)) return;
      _emitLog('Error: $e');
      await _fail('Could not connect: $e', gen: gen);
    }
  }

  /// Automatic mode with configurable provider priority: tries each enabled
  /// provider's configs in order and only moves to the next provider once the
  /// current one is fully exhausted. [refetch] is called by this engine (never
  /// by itself) whenever a restart needs fresh provider data.
  int _maxTriesPerBundle = 0;
  bool _fastAuto = false;
  int _triesThisBundle = 0;
  final Set<String> _preferredTried = {};
  final Set<String> _probedBundles = {};

  /// Session memory: configs proven no-traffic; never re-grind them
  /// in Automatic this app session (cleared only on restart).
  final Set<String> _deadSession = {};
  final Map<String, int> _providerDead = {};
  static const verifyBudget = Duration(seconds: 8);

  Future<void> connectOrdered(
    List<ProviderBundle> bundles, {
    required BundleFetcher refetch,
    int maxTriesPerBundle = 0,
    bool keepBad = false,
    bool fastAuto = false,
  }) async {
    if (_wanted) return; // serialized: one connect op at a time
    _rotateLocalAuth();
    final gen = ++_gen;
    _maxTriesPerBundle = maxTriesPerBundle;
    _fastAuto = fastAuto;
    _triesThisBundle = 0;
    _preferredTried.clear();
    _probedBundles.clear();
    _triedThisRun.clear();
    _wanted = true;
    _bundleFetcher = refetch;
    _bundles = bundles;
    _listen();
    try {
      _phase = Phase.searching;
      _step = 0;
      _msg = 'Fetching servers';
      _emit();
      if (!proxyOnly && !await core.requestPermission()) {
        await _fail('VPN permission was not granted', gen: gen);
        return;
      }
      if (!_alive(gen)) return;
      // v10.1.6: keepBad lets the AI chat run a fresh round over
      // the same bundles without re-grinding the configs the
      // previous round already failed on. _badInvalid is never
      // cleared here (see its declaration).
      if (!keepBad) _bad.clear();
      _cTried = _cStartFail = _cNoTraffic = _cNoProxy = _cUnknown = 0;
      _ranked = [];
      _cur = null;
      // v10.1.4: same stale-location clearing as connect().
      _name = _ip = _loc = _proxyInfo = _cc = _serverIp = _serverHost =
          _curCfg = null;
      _ipMeasured = false;
      _socksPort = null;
      await _hardStop();
      if (!_alive(gen)) return;
      if (bundles.isEmpty) {
        await _fail(
          'No enabled provider has usable configs. Enable a provider or refresh it.',
          gen: gen,
        );
        return;
      }
      _enterBundle(0);
      await _select(first: true, gen: gen);
    } catch (e) {
      if (!_alive(gen)) return;
      _emitLog('Error: $e');
      await _fail('Could not connect: $e', gen: gen);
    }
  }

  void _enterBundle(int i) {
    final b = _bundles![i];
    _bundleIdx = i;
    _bundleName = b.name;
    poolUrls = [];
    directLinks = [...b.links];
    _linkOrigin = b.origin;
    linkFilter = (_) => true;
    keepOriginal = false;
    transform = (l) => l;
    fallbackFilter = null;
    _ranked = [];
    _triesThisBundle = 0;
    _emitLog(
      'Provider ${i + 1}/${_bundles!.length}: ${b.name} (${b.links.length} configs)',
    );
  }

  void _listen() {
    _st ??= core.status.listen((s) {
      if (s.state != _traffic.state) _emitLog('Core state: ${s.state}');
      _traffic = s;
    });
  }

  /// What the app needs to show the same connection again after it is reopened.
  Map<String, dynamic> sessionJson() => {
    'link': _cur?.link ?? _restoredLink,
    'name': _name,
    'ip': _ip,
    'loc': _loc,
    'cc': _cc,
    'delay': _delay,
    'pingOk': _pingOk,
    'at': _connectedAt?.millisecondsSinceEpoch,
    'b0': _b0,
    'proxyInfo': _proxyInfo,
    'serverIp': _serverIp,
    'serverHost': _serverHost,
    'subUrl': _subUrl,
  };

  Future<bool> restore(Map<String, dynamic> j) async {
    final at = j['at'];
    if (at is! int) return false;
    _wanted = true;
    _listen();
    _name = j['name'] as String?;
    _ip = j['ip'] as String?;
    _loc = j['loc'] as String?;
    _cc = _normCc(j['cc']);
    _delay = (j['delay'] as num?)?.toInt();
    _pingOk = j['pingOk'] == true;
    _proxyInfo = j['proxyInfo'] as String?;
    _serverIp = j['serverIp'] as String?;
    _serverHost = j['serverHost'] as String?;
    _subUrl = j['subUrl'] as String?;
    if (_subUrl != null && _subUrl!.isNotEmpty)
      _sub = SubInfo(url: _subUrl!, known: false);
    _connectedAt = DateTime.fromMillisecondsSinceEpoch(at);
    _restoredLink = j['link'] as String?;
    final b = j['b0'];
    if (b is List && b.length == 2)
      _b0 = [(b[0] as num).toInt(), (b[1] as num).toInt()];
    _proxyPort = await _findProxy(null);
    _fails = 0;
    _off = 0;
    _phase = Phase.connected;
    _msg = 'Connected';
    _emitLog('Reopened: the connection to $_name is still active');
    _startWatch();
    _emit();
    // Re-verify the exit IP through the restored tunnel. If the lookup
    // succeeds, refresh ip/loc; if it fails, keep the saved values rather
    // than showing dashes for a connection that is still alive.
    try {
      final geo = await _lookupIp();
      if (_wanted &&
          _phase == Phase.connected &&
          geo != null &&
          (geo['ip'] ?? '').isNotEmpty) {
        _ip = geo['ip'];
        _ipMeasured = true;
        // Freeze: an IP-only answer never blanks a saved
        // location for the same session.
        if ((geo['loc'] ?? '').isNotEmpty) {
          _loc = '${flagOf(geo['cc'] ?? '')} ${geo['loc']}'.trim();
          _cc = _normCc(geo['cc']);
        }
        _emit();
      }
    } catch (_) {}
    // No consensus yet: keep the saved card for now, but retry in
    // the background so a stale saved location is replaced by a
    // measured one as soon as the tunnel lookup can prove it.
    if ((_loc ?? '').isEmpty || !_ipMeasured) {
      final link = _restoredLink;
      if (link != null && link.isNotEmpty) _refreshGeoInBackground(link);
    }
    if (_serverHost != null && _serverHost!.isNotEmpty) {
      unawaited(_refreshServerIp(_serverHost!));
    }
    _refreshSub();
    return true;
  }

  Future<void> disconnect() async {
    _gen++; // any in-flight connect/probe from before is now stale
    _wanted = false;
    _flushLog();
    _stopTimers();
    _bundles = null;
    _bundleIdx = 0;
    _bundleFetcher = null;
    _bundleName = null;
    _bad.clear();
    _ranked = [];
    _cur = null;
    _name = _ip = _loc = _proxyInfo = _cc = _serverIp = _serverHost = _curCfg =
        null;
    _ipMeasured = false;
    _restoredLink = null;
    _delay = null;
    _sub = null;
    _subUrl = null;
    _live = null;
    _b0 = _bl = null;
    _connectedAt = null;
    _tunOk = false;
    _traffic = const CoreStatus();
    _phase = Phase.idle;
    _msg = '';
    _emit();
    await _hardStop();
  }

  /// Stops the core and waits until Android really reports the old session as gone.
  /// Starting a new config too early is refused by the plugin ("active session was preserved").
  Future<void> _hardStop() async {
    try {
      await core.stop();
    } catch (_) {}
    _proxyPort = null;
    // v10.1.4: the old session is only really gone when its local
    // proxies are gone too. _findProxy/_socksProve probe 10809
    // (HTTP) and 10807/10808 (SOCKS): a lingering proxy from the
    // previous tunnel answers ping and geo for the NEW session,
    // pinning every connection to the old server's location even
    // though the new tunnel is up. VPN mode used to wait only for
    // the VPN flag; now it waits for the ports as well. Bounded
    // by the same loop — a foreign listener costs at most ~3 s.
    for (var i = 0; i < 12; i++) {
      var up = proxyOnly
          ? await _portOpen(10809)
          : (await Native.vpnActive() == true);
      if (!up && !proxyOnly) {
        for (final p in [10807, 10808, 10809]) {
          if (await _portOpen(p)) {
            up = true;
            break;
          }
        }
      }
      if (!up) break;
      await Future.delayed(const Duration(milliseconds: 250));
    }
    await Future.delayed(const Duration(milliseconds: 300));
  }

  /// A connection that was cut (quota or time ran out, server died): start over exactly like
  /// a fresh launch. Pool subscriptions are downloaded again, expired ones are skipped,
  /// nothing from the old list is reused, and it keeps trying until the user disconnects.
  Future<void> _restart(String why) async {
    if (_restarting || !_wanted) return;
    _restarting = true;
    final gen = _gen;
    try {
      _emitLog('Restarting from scratch: $why');
      _stopTimers();
      _phase = Phase.switching;
      _step = 0;
      _msg = 'Refreshing the pool';
      _emit();
      await _hardStop();
      if (!_alive(gen)) return; // superseded by disconnect/reconnect
      _ranked = [];
      _bad.clear();
      _triedThisRun.clear();
      _cur = null;
      _live = null;
      _sub = null;
      _subUrl = null;
      _name = _ip = _loc = _proxyInfo = _cc = _serverIp = _serverHost =
          _curCfg = null;
      _ipMeasured = false;
      _delay = null;
      _connectedAt = null;
      _b0 = _bl = null;
      _fails = 0;
      _off = 0;
      if (_bundleFetcher != null) {
        _bundles = await _bundleFetcher!();
        if (!_alive(gen)) return;
        if (_bundles!.isEmpty) {
          await _fail(
            'No enabled provider has usable configs. Enable a provider or refresh it.',
            gen: gen,
          );
          return;
        }
        _enterBundle(0);
      }
      if (_alive(gen)) await _select(gen: gen);
    } finally {
      _restarting = false;
    }
  }

  void _stopTimers() {
    _watch?.cancel();
    _subTimer?.cancel();
    _tick?.cancel();
  }

  Future<void> _fail(String m, {int? gen}) async {
    if (gen != null && gen != _gen)
      return; // stale op must not fail a new session
    _flushLog();
    _wanted = false;
    _stopTimers();
    _bad.clear();
    _ranked = [];
    _cur = null;
    await _hardStop();
    _live = null;
    _phase = Phase.failed;
    _msg = m;
    _emit();
  }

  // Remark matching ignores case, spaces, dashes and underscores, so
  // "TR GAMING", "TR-GAMING" and "TRGAMING" all count as the same
  // priority server (panels write the name slightly differently).
  static final _normRemarkRe = RegExp(r'[\s\-_]+');
  static String _normRemark(String r) =>
      r.toLowerCase().replaceAll(_normRemarkRe, '');

  // Memoised priority check: remarks repeat across a 17k pool and the
  // old code re-normalised every priority entry (fresh RegExp each)
  // for every candidate. Cache is keyed by the priority list content
  // and bounded; it only ever caches this pure function.
  String _priSig = '';
  List<String> _priNorm = const [];
  final Map<String, bool> _priCache = {};
  bool _isPriorityRemark(String remark) {
    final sig = priority.join('\u0000');
    if (sig != _priSig) {
      _priSig = sig;
      _priNorm = [for (final p in priority) _normRemark(p)];
      _priCache.clear();
    }
    final hit = _priCache[remark];
    if (hit != null) return hit;
    final n = _normRemark(remark);
    final v = _priNorm.any((p) => p.isNotEmpty && n.contains(p));
    if (_priCache.length >= 512) _priCache.clear();
    _priCache[remark] = v;
    return v;
  }

  /// Remark of a share link WITHOUT a full core parse: the URL
  /// fragment for vless/trojan/ss/hysteria2, the `ps` field for
  /// vmess. Returns null when it cannot be read cheaply (caller
  /// falls back to core.parse). This is what lets _gather partition
  /// 17k links by priority without parsing every config (the parse
  /// builds the full Xray JSON) just to read its name.
  static String? _cheapRemark(String link) {
    try {
      if (link.startsWith('vmess://')) {
        final raw = link.substring(8).split('#').first;
        final j = jsonDecode(utf8.decode(base64.decode(base64.normalize(raw))));
        if (j is Map) return '${j['ps'] ?? ''}';
        return null;
      }
      final h = link.indexOf('#');
      if (h < 0) return '';
      final frag = link.substring(h + 1);
      if (frag.isEmpty) return '';
      try {
        // '+' is a space in panel-written remarks; priority
        // matching must see the same text the full parse would.
        return Uri.decodeComponent(frag).replaceAll('+', ' ');
      } catch (_) {
        return frag;
      }
    } catch (_) {
      return null;
    }
  }

  bool _isPriority(Candidate c) => _isPriorityRemark(c.remark);

  /// Order (v10.1.12): best REAL delay first, spread a little
  /// between near-equals, then handshake-reachable, then every
  /// remaining config, so nothing is skipped. Priority remarks
  /// (TR GAMING) no longer jump the queue: they are guaranteed a
  /// place in the real-delay test set and win only on merit, so
  /// the most suitable config for this network is chosen, not a
  /// predetermined one.
  Candidate _next() {
    final real = _ranked.where((c) => (c.realMs ?? -1) > 0).toList();
    if (real.isNotEmpty) {
      final c = chooseFrom(real, _rng, (x) => x.realMs!);
      _ranked.remove(c);
      return c;
    }
    final reach = _ranked.where((c) => c.delayMs != null).toList();
    if (reach.isNotEmpty) {
      final c = chooseFrom(reach, _rng);
      _ranked.remove(c);
      return c;
    }
    return _ranked.removeAt(0);
  }

  Future<void> _select({bool first = false, int? gen}) async {
    final g = gen ?? _gen;
    _phase = first ? Phase.searching : Phase.switching;
    _step = 0;
    _msg = first ? 'Fetching servers' : 'Switching server';
    _emit();
    var sampled = 0, reachable = 0;
    if (_ranked.isEmpty) {
      final bundle = _bundles != null && _bundleIdx < _bundles!.length
          ? _bundles![_bundleIdx]
          : null;
      final pref =
          (_fastAuto &&
              bundle?.preferredLink != null &&
              !_preferredTried.contains(bundle!.id) &&
              !_deadSession.contains(bundle.preferredLink) &&
              !_badInvalid.contains(bundle.preferredLink) &&
              !_triedThisRun.contains(bundle.preferredLink))
          ? bundle.preferredLink
          : null;
      if (pref != null) {
        _preferredTried.add(bundle!.id);
        final parsed = core.parse(pref);
        if (parsed != null) {
          _emitLog(
            'Automatic: trying fresh prewarm winner first (${bundle.name}), no re-test',
          );
          _ranked = [
            Candidate(
              pref,
              parsed.remark,
              parsed.config,
              bundle.origin[pref] ?? const SubInfo(url: '', known: false),
            ),
          ];
        }
      }
      if (_ranked.isEmpty) {
        if (bundle != null) _probedBundles.add(bundle.id);
        final c = await _gather();
        if (!_alive(g)) return;
        _phase = Phase.testing;
        _step = 1;
        _msg = 'Testing servers on your network';
        _emit();
        // Identity dedupe before probing/ranking: duplicate
        // rows of one server (same endpoint+credential, other
        // remark) collapse to one candidate, so the real-delay
        // test set spends its slots on distinct servers.
        final deduped = dedupeCandidates(c);
        if (deduped.length < c.length) {
          _emitLog(
            'Deduped ${c.length - deduped.length} duplicate config(s) '
            '(same server endpoint and credential); '
            '${deduped.length} distinct configs to test',
          );
        }
        _ranked = await _probe(
          deduped
              .where(
                (x) =>
                    !_bad.contains(x.link) &&
                    !_badInvalid.contains(x.link) &&
                    !_triedThisRun.contains(x.link) &&
                    !(_fastAuto && _deadSession.contains(x.link)),
              )
              .toList(),
          gen: g,
        );
        if (!_alive(g)) return;
        _msg = 'Testing real delay';
        _emit();
        _ranked = await _realRank(_ranked, gen: g);
        if (!_alive(g)) return;
        // Fast Automatic: several configs PROVED no traffic (real
        // failures, not timeouts) -> handshake-only provider, move
        // on. One timeout/failure never skips a provider.
        final realFails = _ranked.where((x) => x.realMs == -1).length;
        if (_fastAuto &&
            bundle != null &&
            _ranked.isNotEmpty &&
            realFails >= 3 &&
            !_ranked.any((x) => (x.realMs ?? -1) > 0)) {
          _emitLog(
            'Automatic: ${bundle.name} real-delay 0 traffic on $realFails configs, skipping to next provider',
          );
          _ranked = [];
          if (_bundleIdx < _bundles!.length - 1) {
            _enterBundle(_bundleIdx + 1);
            return _select(first: first, gen: g);
          }
          return _fail(
            'No enabled provider has a working server right now. Enable another provider or try again.',
            gen: g,
          );
        }
      }
    }
    sampled = _ranked.length;
    reachable = _ranked
        .where((c) => (c.realMs ?? -1) > 0 || c.delayMs != null)
        .length;
    // Bounded multi-candidate attempt set: up to 8 (or the bundle
    // cap), reachable first. Never one-and-done after a timeout.
    final cap = _maxTriesPerBundle > 0
        ? (_maxTriesPerBundle - _triesThisBundle).clamp(0, 8)
        : 8;
    final rankedBeforeCap = _ranked;
    _ranked = selectAttemptCandidates(
      _ranked,
      maxAttempts: cap,
      rejected: _badInvalid,
      alreadyTried: _triedThisRun,
    );
    if (_ranked.isEmpty && rankedBeforeCap.length == 1) {
      // A sole personal config stays attemptable even if the core
      // rejected it earlier this session (the user may have fixed
      // the account); the rejection is re-proven or cleared by use.
      _ranked = rankedBeforeCap;
    }
    if (sampled > _ranked.length && _ranked.isNotEmpty) {
      _emitLog(
        'Attempt plan: trying up to ${_ranked.length} of $sampled sampled configs ($reachable reachable), best first',
      );
    }
    var tries = 0;
    while (_ranked.isNotEmpty && _alive(g)) {
      final c = _next();
      if (!_triedThisRun.add(c.link)) continue; // same config once per run
      tries++;
      _triesThisBundle++;
      _cTried++;
      _phase = Phase.connecting;
      _step = 2;
      _msg = 'Connecting ($tries/${tries + _ranked.length})';
      _emit();
      _emitLog(
        'Trying ${c.remark}${(c.realMs ?? -1) > 0 ? ' (real ${c.realMs} ms)' : (c.delayMs == null ? '' : ' (${c.delayMs} ms handshake)')}',
      );
      String wrap(String x) => cdnFragment
          ? applyFragment(x, length: fragLen, interval: fragInt)
          : x;
      final cfgs = <String>{
        c.cfg,
        if (c.ipConfig != null) c.config,
        wrap(c.cfg),
      }.toList();
      var invalid = false;
      var everStarted = false;
      // Wait for the previous session to really stop before
      // starting: "previous session still stopping" is a wait,
      // never a config failure.
      final prevUp = proxyOnly
          ? await _portOpen(10809)
          : (await Native.vpnActive() == true);
      if (!_alive(g)) return;
      if (prevUp) await _hardStop();
      if (!_alive(g)) return;
      for (final x in cfgs) {
        var started = false;
        for (var a = 0; a < 3 && !started; a++) {
          try {
            await core.start(
              c.remark,
              ensureLocalInbounds(
                tuneConfig(
                  x,
                  ipv6: useIpv6,
                  iranDirect: iranDirect,
                  dnsMode: dnsMode,
                  blockQuic: blockQuic,
                  logLevel: coreLogLevel,
                  echConfig: echConfig,
                  cipherSuites: cipherSuites,
                  blockAds: blockAds,
                  blockMalicious: blockMalicious,
                  geoExtReady: geoExtReady,
                  customDns: customDns,
                  mux: muxEnabled,
                ),
                user: _localUser,
                pass: _localPass,
              ),
              blockedApps: blockedApps,
              proxyOnly: proxyOnly,
            );
            started = true;
            everStarted = true;
          } catch (e) {
            if (!_alive(g)) return;
            final stopping = proxyOnly
                ? await _portOpen(10809)
                : (await Native.vpnActive() == true);
            if (stopping && a < 2) {
              _emitLog(
                '${c.remark}: previous session still stopping; waiting and retrying the same config',
              );
              await _hardStop();
              if (!_alive(g)) return;
              continue;
            }
            if ('$e'.contains('INVALID_CONFIG')) invalid = true;
            // Name the config actually attempted (c), never a
            // stale session name.
            _emitLog(
              'Start failed (${c.remark}): ${'$e'.contains('INVALID_CONFIG') ? 'the core rejected this config' : e}',
            );
            break;
          }
        }
        if (!started) {
          if (invalid) break; // core rejected: variants won't help
          continue;
        }
        if (!_alive(g)) return;
        _step = 3;
        _msg = 'Verifying real traffic';
        _emit();
        // Fresh budget per variant, scaled to measured delay:
        // a 4 s config cannot prove inside a shared 8 s/3 s cap.
        final budgetMs = ((c.realMs ?? 0) * 2.5).clamp(6000, 15000).toInt();
        final p = await _prove(
          c,
          x,
          deadline: DateTime.now().add(Duration(milliseconds: budgetMs)),
        );
        if (!_alive(g)) return;
        if (p.ok) {
          _b0 = await Native.bytes();
          _bl = _b0;
          if (!_alive(g)) return; // stop probing/starting once superseded
          _finish(c, p, x);
          return;
        }
        try {
          await core.stop();
        } catch (_) {}
        _proxyPort = null;
        _socksPort = null;
        if (x != cfgs.last) {
          _emitLog('${c.remark}: no traffic, trying the next variant');
        }
      }
      _bad.add(c.link);
      if (everStarted) {
        _deadSession.add(c.link);
        final bid = _bundles != null && _bundleIdx < _bundles!.length
            ? _bundles![_bundleIdx].id
            : '';
        if (bid.isNotEmpty) _providerDead[bid] = (_providerDead[bid] ?? 0) + 1;
      }
      // Core-rejected (every variant): remember for the rest of
      // the session so IPV 4 / Tun PRO are not re-ground on every
      // connect. _gather keeps a sole personal config attemptable
      // (filtering never empties a non-empty pool).
      if (invalid && !everStarted) {
        _triesThisBundle--; // rejected configs are free replacements
        _badInvalid.add(c.link);
        _emitLog(
          '${c.remark}: start rejected; skipping it for the rest of this session',
        );
      }
      if (everStarted) {
        _cNoTraffic++;
        if (_lastProveNoProxy) _cNoProxy++;
      } else {
        _cStartFail++;
      }
    }
    if (!_alive(g)) return;
    if (_fastAuto &&
        _bundles != null &&
        _bundleIdx < _bundles!.length &&
        !_probedBundles.contains(_bundles![_bundleIdx].id) &&
        (_maxTriesPerBundle == 0 || _triesThisBundle < _maxTriesPerBundle)) {
      _emitLog(
        'Automatic: prewarm winner failed, quick probe of ${_bundles![_bundleIdx].name}',
      );
      return _select(first: first, gen: g);
    }
    if (_maxTriesPerBundle > 0 &&
        _triesThisBundle >= _maxTriesPerBundle &&
        _bundles != null &&
        _bundleIdx < _bundles!.length - 1) {
      _emitLog(
        '${_bundles![_bundleIdx].name}: $tries best configs tried, none carried traffic, trying the next provider',
      );
      _enterBundle(_bundleIdx + 1);
      return _select(first: first, gen: g);
    }
    if (_bundles != null && _bundleIdx < _bundles!.length - 1) {
      _emitLog(
        '${_bundles![_bundleIdx].name}: no working server, trying the next provider',
      );
      _enterBundle(_bundleIdx + 1);
      return _select(first: first, gen: g);
    }
    if (first) {
      _emitLog(
        _cTried == 0
            ? 'Gave up: no config could be tried ($sampled sampled, $reachable reachable; all were already tried, core-rejected, or filtered out)'
            : 'Gave up: tried $_cTried config${_cTried == 1 ? '' : 's'} ($sampled sampled, $reachable reachable) and none carried traffic',
      );
      _emitLog(
        'Diagnosis: tried $_cTried, core failed to start $_cStartFail, no traffic $_cNoTraffic, no local proxy $_cNoProxy, unknown (timed out) $_cUnknown. ${diagnosisHint(_cTried, _cStartFail, _cNoTraffic, _cNoProxy)}',
      );
      final msg = _bundles != null
          ? 'No enabled provider has a working server right now. Enable another provider or try again.'
          : (_usableSubs == 0 && _skipped > 0
                ? 'All subscriptions are expired or out of data.'
                : 'No server carried real traffic. Open Logs for details.');
      return _fail(msg, gen: g);
    }
    // Mid-session recovery never gives up: wrap back to the first provider and keep trying.
    if (_bundles != null) _enterBundle(0);
    _bad.clear();
    _triedThisRun.clear();
    _msg = 'Looking for a working server';
    _emit();
    await Future.delayed(const Duration(seconds: 6));
    if (_alive(g)) await _select(gen: g);
  }

  void _finish(Candidate c, _Proof p, String startedCfg) {
    _cur = c;
    _curCfg = startedCfg;
    _name = c.remark;
    // Server host (ingress) for its own row, resolved separately
    // from the exit lookup: config first (IP-swapped variant
    // included), then the share link's host.
    _serverHost =
        jsonServerHostPort(startedCfg)?.host ?? serverHostFromLink(c.link);
    _serverIp = null;
    _sub = c.sub;
    _subUrl = c.sub.url;
    _ip = p.geo?['ip'];
    _ipMeasured = p.geo != null;
    _loc = '${flagOf(p.geo?['cc'] ?? '')} ${p.geo?['loc'] ?? ''}'.trim();
    _cc = _normCc(p.geo?['cc']);
    _pingOk = p.ping > 0;
    _delay = p.ping > 0 ? p.ping : c.delayMs;
    _fails = 0;
    _off = 0;
    _connectedAt = DateTime.now();
    _phase = Phase.connected;
    _msg = 'Connected';
    _emitLog(connectedLogLine(c.remark, _loc, _delay, pingMeasured: _pingOk));
    _startWatch();
    _emit();
    // v10.1.12: fetch the connected sub's usage right away instead
    // of waiting for the 20s timer, so the info box shows fresh
    // real numbers from the first paint (cache can be hours old).
    unawaited(_refreshSub());
    // v1.0.5: location was decoupled from the verdict above; fill it
    // in the background now that the session is connected.
    if (p.geo == null || (p.geo?['loc'] ?? '').isEmpty) {
      _refreshGeoInBackground(c.link);
    }
    if (_serverHost != null && _serverHost!.isNotEmpty) {
      unawaited(_refreshServerIp(_serverHost!));
    }
  }

  /// Resolves the connected server's host to an IP for the
  /// Server IP row. This is the ingress address, shown as
  /// itself and never used as the exit IP/location. A literal
  /// IP host is shown as-is; an unresolvable host stays unknown
  /// ("-"), never guessed. Retries once after 10s (DNS can lag
  /// a fresh connect); a stale session's answer is dropped.
  Future<void> _refreshServerIp(String host) async {
    bool stale() =>
        !_wanted || _phase != Phase.connected || _serverHost != host;
    for (var attempt = 0; ; attempt++) {
      if (attempt > 0) {
        await Future.delayed(Duration(seconds: attempt < 3 ? 10 : 60));
        if (stale()) return;
      }
      try {
        final literal = InternetAddress.tryParse(host);
        final addrs = literal != null
            ? [literal]
            : await InternetAddress.lookup(
                host,
                type: InternetAddressType.IPv4,
              ).timeout(const Duration(seconds: 5));
        if (stale() || addrs.isEmpty) continue;
        _serverIp = addrs.first.address;
        _emitLog('Server IP: $_serverIp ($host)');
        _emit();
        return;
      } catch (_) {}
    }
  }

  /// Truth test, in order:
  /// 1. VPN mode: Android itself must report an active VPN.
  /// 2. The core must answer a real request: through its local proxy, or through its own delay check.
  /// A changed IP address is only shown, never used as proof (some networks rotate IPs).
  Future<_Proof> _prove(Candidate c, String cfg, {DateTime? deadline}) async {
    final dl = deadline ?? DateTime.now().add(verifyBudget);
    Duration left() => dl.difference(DateTime.now());
    await Future.delayed(const Duration(milliseconds: 600));
    _lastProveNoProxy = false;
    bool? vpn = proxyOnly ? true : null;
    var socksTried = false;
    for (var i = 0; left() > Duration.zero && _wanted; i++) {
      if (!proxyOnly) {
        vpn = await Native.vpnActive();
        if (vpn == false) {
          await Future.delayed(const Duration(milliseconds: 400));
          continue;
        }
      }
      var ping = -1;
      if (!proxyOnly) {
        // VPN mode: plugin rewrites local inbound auth to unknown
        // credentials, so HTTP/SOCKS proof there is dead weight.
        // The core's own connected delay (same test URL as the
        // ranking measurement) is the live path — first, not last.
        if (left() > Duration.zero) {
          final d = await core
              .connectedDelay(url: testUrl)
              .timeout(left(), onTimeout: () => -1);
          if (d > 0) ping = d;
        }
      } else {
        _proxyPort ??= await _findProxy(cfg, timeout: left());
        if (_proxyPort != null && left() > Duration.zero)
          ping = await _pingFast(left());
      }
      // Plugin configs expose SOCKS, never HTTP: when the HTTP ping
      // finds nothing (the usual proxy-mode case), prove traffic
      // with a SOCKS CONNECT instead of failing a working server.
      // Once per candidate: the loop retries the cheap checks, not
      // the full SOCKS handshake.
      if (ping <= 0 && proxyOnly && !socksTried) {
        socksTried = true;
        final sm = left() > Duration.zero
            ? await _socksProve(cfg, timeout: left())
            : -1;
        if (sm > 0) ping = sm;
      }
      if (ping > 0) {
        if (_proxyPort != null) {
          final socks = await _portOpen(kLocalSocksPort);
          _proxyInfo =
              'HTTP 127.0.0.1:$_proxyPort${socks ? '  SOCKS5 127.0.0.1:$kLocalSocksPort' : ''}';
        } else if (_socksPort != null) {
          _proxyInfo = 'SOCKS5 127.0.0.1:$_socksPort';
        }
        // v1.0.5: the verdict is the traffic proof. The geo lookup
        // was never proof (see the doc comment above) and ip
        // services can hang for seconds behind a tunnel, so it no
        // longer blocks "Connected": _finish triggers it in the
        // background and it fills ip/location on the card when it
        // lands.
        return _Proof(true, true, null, ping);
      }
      if (!strictVerify && !proxyOnly) {
        return _Proof(true, true, null, -1);
      }
      if (left() > const Duration(milliseconds: 400))
        await Future.delayed(const Duration(milliseconds: 400));
    }
    if (proxyOnly) {
      _lastProveNoProxy = _proxyPort == null && _socksPort == null;
      _emitLog(
        _lastProveNoProxy
            ? '${c.remark}: no local proxy answered (neither HTTP nor SOCKS) — the core is up but there is nothing to test through'
            : '${c.remark}: the local proxy did not answer or the server carried no traffic',
      );
    } else if (vpn == false) {
      _emitLog(
        'Android never reported an active VPN. The VPN service did not start (permission, another VPN app, or app setup).',
      );
    } else {
      _emitLog('${c.remark}: the VPN is up but this server carried no traffic');
    }
    return _Proof(false, vpn != false, null, -1);
  }

  /// Location lookup, off the connect path: when it lands on a still-
  /// connected session, it fills ip/location and re-emits; it never
  /// delays or fails the connection itself. [link] pins the lookup
  /// to the session that requested it: if a failover already moved
  /// to another server, the stale answer is dropped instead of
  /// overwriting the new session's location.
  /// The exit is measured THROUGH the tunnel only (known-auth
  /// local HTTP/SOCKS inbound, else a throwaway core built from
  /// the connected config — see _lookupIp), with multi-source
  /// consensus. There is deliberately no server-host fallback:
  /// the connected server's own IP geolocates its ingress, not
  /// the exit, and a Turkish tunnel whose relay host sits in
  /// Tehran showed "Tehran, Iran" as the exit location. A plain
  /// requester-IP lookup is likewise never used: the app's own
  /// traffic bypasses its own tunnel, so that returns the REAL
  /// IP. When the tunnel lookup cannot reach consensus the card
  /// stays unknown ("-") and retries run with backoff. This
  /// still never blocks "Connected".
  Future<void> _refreshGeoInBackground(String link) async {
    // A restored session has no _cur; its link is _restoredLink.
    bool stale() =>
        !_wanted ||
        _phase != Phase.connected ||
        (_cur?.link ?? _restoredLink) != link;

    // v1.0.7: geoLoading drives the card's spinner. The generation
    // guard keeps a stale lookup (failover moved on) from clearing a
    // newer lookup's spinner.
    final gen = ++_geoGen;
    void clear() {
      if (_geoGen == gen) {
        _geoLoading = false;
        _emit();
      }
    }

    _geoLoading = true;
    _emit();
    // Attempt, then retry with backoff (kGeoRetryDelays). An
    // IP-only consensus (exit IP proven, place not) is shown
    // immediately and the retries keep hunting for a located
    // consensus; a located consensus ends the hunt. No
    // consensus at all after every retry: location stays
    // unknown, never a guessed city.
    for (var attempt = 0; ; attempt++) {
      final geo = await _lookupIp();
      if (stale()) {
        clear();
        return;
      }
      if (geo != null && (geo['ip'] ?? '').isNotEmpty) {
        _ip = geo['ip'];
        _ipMeasured = true;
        if ((geo['loc'] ?? '').isNotEmpty) {
          _loc = '${flagOf(geo['cc'] ?? '')} ${geo['loc']}'.trim();
          _cc = _normCc(geo['cc']);
          _geoLoading = false;
          _emitLog('Location: $_loc (exit IP ${geo['ip']})');
          _emit();
          return;
        }
        _emit(); // exit IP fills in while location retries run
      }
      // Retry until it lands, for as long as this same config
      // stays connected: exit IP + location must resolve on
      // every connect, not give up after ~2 minutes and leave
      // "-" for the whole session. Backoff caps at 60s; logs
      // throttle after the first cycle so Logs stays readable.
      final wait = attempt < kGeoRetryDelays.length
          ? kGeoRetryDelays[attempt]
          : const Duration(seconds: 60);
      if (attempt == kGeoRetryDelays.length) {
        _geoLoading = false;
        _emit();
      }
      if (attempt < kGeoRetryDelays.length || attempt % 5 == 0) {
        _emitLog(
          'Location lookup failed, retrying in ${wait.inSeconds}s '
          '(attempt ${attempt + 2}, until it resolves)',
        );
      }
      await Future.delayed(wait);
      if (stale()) {
        clear();
        return;
      }
    }
  }

  Future<bool> _portOpen(int port) async {
    try {
      final s = await Socket.connect(
        '127.0.0.1',
        port,
        timeout: const Duration(milliseconds: 400),
      );
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// findProxy value for a local HTTP proxy port, with the
  /// known auth when it is the inbound this engine added
  /// (kLocalHttpPort). Dart sends Proxy-Authorization from the
  /// userinfo; without it the known-auth inbound 407s.
  String _proxyDirective(int port) =>
      port == kLocalHttpPort && _localUser.isNotEmpty
      ? 'PROXY $_localUser:$_localPass@127.0.0.1:$port'
      : 'PROXY 127.0.0.1:$port';

  /// The core's local HTTP proxy, if it exposes one: it is the cleanest proof a config works.
  /// Every config this engine starts carries the known-auth
  /// HTTP inbound (ensureLocalInbounds); in VPN mode the plugin
  /// native side rewrites its auth to random credentials, the
  /// ping then fails closed and _prove falls back to SOCKS /
  /// connectedDelay, unchanged.
  Future<int?> _findProxy(String? cfg, {Duration? timeout}) async {
    final cands = <int>{
      kLocalHttpPort,
      if (cfg != null && inboundPort(cfg, 'http') != null)
        inboundPort(cfg, 'http')!,
    };
    for (final p in cands) {
      if (!await _portOpen(p)) continue;
      _proxyPort = p;
      if (await _ping1(timeout: timeout) > 0) return p;
      _proxyPort = null;
    }
    return null;
  }

  /// SOCKS port proven by [_socksProve], for the session card.
  int? _socksPort;

  /// SOCKS traffic proof through a local SOCKS inbound: the
  /// known-auth inbound this engine added first, then the
  /// config's own SOCKS port and the plugin's tun2socks port.
  /// A successful CONNECT to a real host means the server really
  /// carries TCP traffic. Returns the CONNECT round-trip in ms, or
  /// -1. In VPN mode the native side rewrites managed inbounds
  /// to random credentials, so the known-auth greeting fails
  /// there and the caller falls back to its existing checks.
  Future<int> _socksProve(String cfg, {Duration? timeout}) async {
    final cands = <int>{
      kLocalSocksPort,
      if (inboundPort(cfg, 'socks') != null) inboundPort(cfg, 'socks')!,
      10807,
    };
    for (final p in cands) {
      if (!await _portOpen(p)) continue;
      final ms = await _socksConnectMs(p, timeout: timeout);
      if (ms > 0) {
        _socksPort = p;
        return ms;
      }
    }
    return -1;
  }

  /// One SOCKS5 CONNECT to cp.cloudflare.com:443 through
  /// 127.0.0.1:[port]. A single subscription drives the whole
  /// exchange (greeting, then reply): the reply's bound address may
  /// arrive in the same segment as its head, so reading head and
  /// tail separately would drop bytes and hang. Returns the CONNECT
  /// round-trip in ms, or -1 on any failure.
  Future<int> _socksConnectMs(int port, {Duration? timeout}) async {
    Socket? s;
    try {
      s = await Socket.connect(
        '127.0.0.1',
        port,
        timeout: const Duration(seconds: 1),
      );
      final sock = s;
      final done = Completer<int>();
      final buf = <int>[];
      final sw = Stopwatch();
      var phase = 0; // 0 greeting, 1 auth reply, 2 connect reply
      var replyNeed = 0;
      late StreamSubscription sub;
      Timer? timer;
      void fail() {
        if (!done.isCompleted) done.complete(-1);
      }

      void sendConnect() {
        final host = utf8.encode('cp.cloudflare.com');
        sw.start();
        sock.add([0x05, 0x01, 0x00, 0x03, host.length, ...host, 0x01, 0xBB]);
      }

      timer = Timer(
        timeout != null && timeout < const Duration(seconds: 3)
            ? timeout
            : const Duration(seconds: 3),
        fail,
      );
      sub = sock.listen(
        (chunk) {
          buf.addAll(chunk);
          if (phase == 0 && buf.length >= 2) {
            if (buf[0] != 0x05 || (buf[1] != 0x00 && buf[1] != 0x02)) {
              fail();
              return;
            }
            final method = buf[1];
            buf.removeRange(0, 2);
            if (method == 0x02) {
              // Known-auth inbound (kLocalSocksPort): RFC 1929.
              if (port != kLocalSocksPort || _localUser.isEmpty) {
                fail();
                return;
              }
              phase = 1;
              final u = utf8.encode(_localUser);
              final pw = utf8.encode(_localPass);
              sock.add([0x01, u.length, ...u, pw.length, ...pw]);
            } else {
              phase = 2;
              sendConnect();
            }
          }
          if (phase == 1 && buf.length >= 2) {
            if (buf[0] != 0x01 || buf[1] != 0x00) {
              fail();
              return;
            }
            buf.removeRange(0, 2);
            phase = 2;
            sendConnect();
          }
          if (phase == 2) {
            if (replyNeed == 0 && buf.length >= 4) {
              final atyp = buf[3];
              replyNeed = atyp == 0x01
                  ? 10
                  : atyp == 0x04
                  ? 22
                  : (atyp == 0x03 && buf.length >= 5 ? 7 + buf[4] : -1);
              if (replyNeed == -1) {
                fail();
                return;
              }
            }
            if (replyNeed > 0 && buf.length >= replyNeed) {
              if (buf[0] != 0x05 || buf[1] != 0x00) {
                fail();
                return;
              }
              if (!done.isCompleted) done.complete(sw.elapsedMilliseconds);
            }
          }
        },
        onError: (_) => fail(),
        onDone: () => fail(),
      );
      // Offer no-auth and (for the known-auth inbound)
      // username/password; the server picks.
      sock.add(
        port == kLocalSocksPort && _localUser.isNotEmpty
            ? [0x05, 0x02, 0x00, 0x02]
            : [0x05, 0x01, 0x00],
      );
      final ms = await done.future;
      await sub.cancel();
      timer.cancel();
      return ms;
    } catch (_) {
      return -1;
    } finally {
      try {
        s?.destroy();
      } catch (_) {}
    }
  }

  HttpClient _client(Duration ct) {
    final c = HttpClient()..connectionTimeout = ct;
    final p = _proxyPort;
    if (p != null) c.findProxy = (_) => _proxyDirective(p);
    return c;
  }

  /// Single parallel request per endpoint, first success wins,
  /// hard-capped by [budget]: the connect verify path.
  Future<int> _pingFast(Duration budget) async {
    if (budget <= Duration.zero) return -1;
    final cap = budget > const Duration(seconds: 6)
        ? const Duration(seconds: 6)
        : budget;
    Future<int> attempt(String u) async {
      final c = _client(cap);
      final sw = Stopwatch()..start();
      try {
        final r = await (await c.getUrl(Uri.parse(u))).close().timeout(cap);
        await r.drain().timeout(cap);
        if (r.statusCode == 204 || r.statusCode == 200)
          return sw.elapsedMilliseconds;
      } catch (_) {
      } finally {
        c.close(force: true);
      }
      return -1;
    }

    final done = Completer<int>();
    var pending = _testUrls.length;
    for (final u in _testUrls) {
      attempt(u).then((r) {
        if (r > 0 && !done.isCompleted) done.complete(r);
        if (--pending == 0 && !done.isCompleted) done.complete(-1);
      });
    }
    return done.future.timeout(
      cap + const Duration(milliseconds: 200),
      onTimeout: () => -1,
    );
  }

  Future<int> _ping1({Duration? timeout}) async {
    // v1.0.5: all test endpoints are tried concurrently; the first
    // positive answer wins. Same URLs and timeouts as before.
    Future<int> attempt(String u) async {
      final cap = timeout != null && timeout < const Duration(seconds: 3)
          ? timeout
          : const Duration(seconds: 3);
      final c = _client(cap);
      final sw = Stopwatch()..start();
      try {
        final r = await (await c.getUrl(Uri.parse(u))).close().timeout(cap);
        await r.drain().timeout(cap);
        if (r.statusCode == 204 || r.statusCode == 200)
          return sw.elapsedMilliseconds;
      } catch (_) {
      } finally {
        c.close(force: true);
      }
      return -1;
    }

    // First success wins; never wait for a slow endpoint.
    final done = Completer<int>();
    var pending = _testUrls.length;
    for (final u in _testUrls) {
      attempt(u).then((r) {
        if (r > 0 && !done.isCompleted) done.complete(r);
        if (--pending == 0 && !done.isCompleted) done.complete(-1);
      });
    }
    return done.future;
  }

  /// Real ping through the core's proxy: HTTP round trips on one kept-alive connection.
  /// Tries the user's test URL first, then the built-in fallbacks, and reports the
  /// median of the probes on the first endpoint that answers.
  Future<int> measurePing() async {
    // v1.0.5: all test endpoints are probed concurrently; the first
    // endpoint (in the user's configured order) that answers wins,
    // with the same median math as before. Same URLs, same timeouts
    // — only the waiting is parallel, so one dead endpoint no longer
    // costs its full timeout before the next is tried.
    Future<int> attempt(String url) async {
      final c = _client(const Duration(seconds: 4));
      final t = <int>[];
      try {
        for (var i = 0; i < 4; i++) {
          final sw = Stopwatch()..start();
          final r = await (await c.getUrl(Uri.parse(url)))
              .close()
              .timeout(const Duration(seconds: 4));
          await r.drain();
          if (i > 0) t.add(sw.elapsedMilliseconds);
        }
      } catch (_) {
      } finally {
        c.close(force: true);
      }
      if (t.isEmpty) return -1;
      t.sort();
      return t[t.length ~/ 2];
    }

    final results = await Future.wait(_testUrls.map(attempt));
    for (final r in results) {
      if (r > 0) return r;
    }
    return -1;
  }

  /// Real download speed (through the core's proxy when there is one).
  Future<String> speedTest() async {
    final c = _client(const Duration(seconds: 6));
    final sw = Stopwatch()..start();
    var bytes = 0;
    try {
      final r = await (await c.getUrl(
        Uri.parse('https://speed.cloudflare.com/__down?bytes=8000000'),
      )).close().timeout(const Duration(seconds: 10));
      await for (final chunk in r.timeout(const Duration(seconds: 12))) {
        bytes += chunk.length;
        if (sw.elapsedMilliseconds > 12000) break;
      }
    } catch (_) {
    } finally {
      c.close(force: true);
    }
    final sec = sw.elapsedMilliseconds / 1000.0;
    if (bytes < 50000 || sec <= 0) return 'failed';
    return '${(bytes * 8 / sec / 1e6).toStringAsFixed(1)} Mbps';
  }

  /// Detailed speed test through this engine's client (local proxy when
  /// known, otherwise the system TUN route). See speed_test.dart: no
  /// metric is ever invented; upload may be null (N/A) if the endpoint
  /// does not accept the test.
  /// Real single-config test: start
  /// the core with this one config in local-proxy mode and fetch a
  /// real URL through it. Returns the median HTTP round trip in ms,
  /// -1 when the server carried no traffic (account expired, out of
  /// data, core-rejected, or unreachable), and -2 when the test could
  /// not run at all (core busy or already testing). A TCP/TLS probe
  /// alone is never used as a pass: only traffic through the tunnel
  /// counts.
  Future<int> testSingleReal(String link) async {
    if (testingReal || _wanted) return -2;
    final p = core.parse(link);
    if (p == null) return -1;
    testingReal = true;
    _realTestCancelled = false;
    _rotateLocalAuth();
    try {
      await _hardStop();
      final cfg = cdnFragment
          ? applyFragment(p.config, length: fragLen, interval: fragInt)
          : p.config;
      await core.start(
        p.remark,
        ensureLocalInbounds(
          tuneConfig(
            cfg,
            ipv6: useIpv6,
            iranDirect: iranDirect,
            dnsMode: dnsMode,
            blockQuic: blockQuic,
            logLevel: coreLogLevel,
            echConfig: echConfig,
            cipherSuites: cipherSuites,
            blockAds: blockAds,
            blockMalicious: blockMalicious,
            geoExtReady: geoExtReady,
            customDns: customDns,
            mux: muxEnabled,
          ),
          user: _localUser,
          pass: _localPass,
        ),
        proxyOnly: true,
      );
      if (_realTestCancelled) {
        _emitLog('Real test cancelled by user (unknown, not failed)');
        return -2;
      }
      _proxyPort = await _findProxy(cfg);
      if (_realTestCancelled) {
        _emitLog('Real test cancelled by user (unknown, not failed)');
        return -2;
      }
      if (_proxyPort == null) return -1;
      final ms = await measurePing();
      if (_realTestCancelled) {
        _emitLog('Real test cancelled by user (unknown, not failed)');
        return -2;
      }
      return ms;
    } catch (_) {
      return -1;
    } finally {
      try {
        await core.stop();
      } catch (_) {}
      _proxyPort = null;
      testingReal = false;
    }
  }

  bool get hasLocalProxy => _proxyPort != null;

  Future<SpeedResult> speedTestDetailed({
    void Function(String stage)? onStage,
    void Function(String stage, double? currentMbps, int done, int total)?
    onProgress,
    bool Function()? isCancelled,
  }) => runSpeedTest(
    _client,
    onStage: onStage,
    onProgress: onProgress,
    isCancelled: isCancelled,
  );

  Future<List<Candidate>> _gather() async {
    final urls = [...poolUrls]..shuffle(_rng);
    final out = <Candidate>[];
    const none = SubInfo(url: '', known: false);
    Iterable<String> variants(String l) => {transform(l), if (keepOriginal) l};
    // Priority servers (e.g. TR GAMING) must always be in the sample:
    // with a big provider the shuffled take(60) below could otherwise
    // leave them out entirely, and the priority pick in _next() can
    // only choose among sampled configs. So partition first: priority
    // links fill the sample first, the rest fill remaining slots.
    // v10.1.6: skip configs the core already rejected and configs
    // with incomplete fields, so the 60-sample is spent on
    // configs that can actually start. If filtering would empty
    // the pool (e.g. a single Personal config), the original
    // pool is kept so the attempt still runs and reports the
    // real error instead of a confusing empty-pool failure.
    //
    // Perf (weak 4 GB phone, 17k-config pools): the old code ran a
    // full core.parse (builds the whole Xray JSON) on EVERY direct
    // link just to read its remark for the priority partition, then
    // parsed the sampled 60 a second time, and parsed every link of
    // every subscription with no cap — one long main-isolate block
    // before connecting even started. Now: remarks are read cheaply
    // (_cheapRemark, full parse only when unreadable), the scan is
    // chunked with event-loop yields, duplicates are dropped before
    // parsing, and parsing stops once the sample is full (invalid
    // links don't consume sample slots; a bounded attempt cap keeps
    // an all-rotten pool from being parsed end to end).
    var invalidSkipped = 0, invalidFields = 0;
    var sinceYield = 0;

    final rawFiltered = <String>[];
    var filtered = <String>[];
    for (final l in directLinks) {
      if (linkFilter(l)) {
        rawFiltered.add(l);
        if (!_badInvalid.contains(l)) filtered.add(l);
      }
      if (++sinceYield >= 512) {
        sinceYield = 0;
        await Future<void>.delayed(Duration.zero);
      }
    }
    if (filtered.isEmpty && rawFiltered.isNotEmpty) {
      filtered = rawFiltered;
    } else {
      invalidSkipped += rawFiltered.length - filtered.length;
    }

    bool isPri(String l) {
      final cheap = _cheapRemark(l);
      if (cheap != null && cheap.isNotEmpty) return _isPriorityRemark(cheap);
      // Remark unreadable cheaply (or empty): only then pay for a
      // full parse, exactly as before.
      for (final tl in variants(l)) {
        final p = core.parse(tl);
        if (p != null && _isPriorityRemark(p.remark)) return true;
      }
      return false;
    }

    final priLinks = <String>[];
    final restLinks = <String>[];
    final seenDirect = <String>{};
    // Identity dedupe during sampling too: duplicate rows of
    // one server must not consume the 60 sample slots (the
    // post-gather dedupe in _select is the backstop).
    final seenIdentity = <String>{};
    var dupSkipped = 0;
    for (final l in filtered) {
      if (!seenDirect.add(l)) continue;
      // v10.1.7: pasted full-JSON configs are not share links, so
      // they bypass variants/parsing entirely: the decoded JSON
      // becomes a candidate directly. Capped at maxCandidates so a
      // giant pasted JSON list cannot stage unbounded candidates
      // (personal/WARP lists are far below the cap).
      if (l.startsWith('json:')) {
        if (out.length < maxCandidates) {
          final cfg = decodeJsonLink(l);
          if (cfg != null && configLooksValid(cfg)) {
            final cand = Candidate(l, jsonConfigName(cfg), cfg, none);
            if (seenIdentity.add(candidateIdentityKey(cand))) {
              out.add(cand);
            } else {
              dupSkipped++;
            }
          } else {
            invalidFields++;
          }
        }
        continue;
      }
      if (isPri(l)) {
        priLinks.add(l);
      } else {
        restLinks.add(l);
      }
      if (++sinceYield >= 512) {
        sinceYield = 0;
        await Future<void>.delayed(Duration.zero);
      }
    }
    // Parse links (priority first, both shuffled so a huge priority
    // set spreads instead of always staging its head) until 60 links
    // produced a usable candidate or the attempt cap is hit. Small
    // pools are parsed whole, exactly as before.
    priLinks.shuffle(_rng);
    restLinks.shuffle(_rng);
    final seenParsed = <String>{};
    bool addCandidates(String l, SubInfo sub) {
      if (!seenParsed.add(l)) return false;
      var good = false;
      for (final tl in variants(l)) {
        final p = core.parse(tl);
        if (p == null) continue;
        if (!configLooksValid(p.config)) {
          invalidFields++;
          continue;
        }
        final cand = Candidate(tl, p.remark, p.config, sub);
        if (!seenIdentity.add(candidateIdentityKey(cand))) {
          dupSkipped++;
          continue;
        }
        out.add(cand);
        good = true;
      }
      return good;
    }

    var goodLinks = 0, attempts = 0;
    final attemptCap = filtered.length <= 240 ? filtered.length : 240;
    for (final l in [...priLinks, ...restLinks]) {
      if (goodLinks >= 60 || attempts >= attemptCap) break;
      attempts++;
      if (addCandidates(l, _linkOrigin[l] ?? none)) goodLinks++;
      if (++sinceYield >= 32) {
        sinceYield = 0;
        await Future<void>.delayed(Duration.zero);
      }
    }
    final staged = out.length;
    _emitLog(
      'Sources: ${urls.length} subscriptions, ${directLinks.length} direct configs${directLinks.length > staged ? '; staged sample of $staged for testing (cap 60, not all ${directLinks.length})' : ''}',
    );
    var ok = 0, skipped = 0, failed = 0;
    if (urls.isNotEmpty) {
      // Bounded fetch concurrency: firing every subscription at once
      // (each body up to 8 MB) spikes memory/radio on a weak phone.
      // Results keep URL order; only the fetching is capped.
      final res = List<_Fetched?>.filled(urls.length, null);
      var nextUrl = 0;
      Future<void> fetchWorker() async {
        while (nextUrl < urls.length) {
          final i = nextUrl++;
          res[i] = await _fetchSub(urls[i])
              .timeout(const Duration(seconds: 9), onTimeout: () => null);
        }
      }

      await Future.wait(
        List.generate(urls.length < 6 ? urls.length : 6, (_) => fetchWorker()),
      );
      final usable = res.where((r) => r != null && r.info.usable).length;
      // Candidate budget across subscriptions: probing/real-ranking
      // only ever use ~60, so parsing 17k sub links was pure waste.
      // Each usable sub gets a fair share; invalid links don't
      // consume it, attempts per sub are bounded.
      final perSubGood = usable == 0
          ? 0
          : (maxCandidates / usable).ceil().clamp(10, maxCandidates);
      var subGoodTotal = 0;
      for (final r in res) {
        if (r == null) {
          failed++;
          continue;
        }
        if (!r.info.usable) {
          skipped++;
          _emitLog('Ignored (expired or out of data): ${_short(r.info.url)}');
          continue;
        }
        ok++;
        if (subGoodTotal >= maxCandidates) continue;
        final links = <String>[];
        for (final l in r.links) {
          if (linkFilter(l)) links.add(l);
          if (++sinceYield >= 512) {
            sinceYield = 0;
            await Future<void>.delayed(Duration.zero);
          }
        }
        links.shuffle(_rng);
        var subLinks = links.where((l) => !_badInvalid.contains(l)).toList();
        if (subLinks.isEmpty && links.isNotEmpty) {
          subLinks = links;
        } else {
          invalidSkipped += links.length - subLinks.length;
        }
        var subGood = 0, subAttempts = 0;
        final subAttemptCap = subLinks.length <= perSubGood * 4
            ? subLinks.length
            : perSubGood * 4;
        for (final l in subLinks) {
          if (subGood >= perSubGood ||
              subAttempts >= subAttemptCap ||
              subGoodTotal >= maxCandidates) {
            break;
          }
          subAttempts++;
          if (addCandidates(l, r.info)) {
            subGood++;
            subGoodTotal++;
          }
          if (++sinceYield >= 32) {
            sinceYield = 0;
            await Future<void>.delayed(Duration.zero);
          }
        }
      }
    }
    _skipped = skipped;
    _usableSubs = ok;
    _emitLog(
      'Pool refreshed. Subscriptions: $ok usable, $skipped expired or out of data, $failed unreachable. ${out.length} configs to test${directLinks.length > staged ? ' (sampled from ${directLinks.length} direct configs)' : ''}',
    );
    if (dupSkipped > 0)
      _emitLog(
        'Deduped $dupSkipped duplicate config(s) (same server endpoint and credential)',
      );
    if (invalidSkipped > 0)
      _emitLog('Skipped $invalidSkipped configs the core rejected before');
    if (invalidFields > 0)
      _emitLog(
        'Skipped $invalidFields configs with incomplete fields (the core would reject them)',
      );
    if (out.isEmpty && fallbackFilter != null) {
      final saved = linkFilter;
      linkFilter = fallbackFilter!;
      fallbackFilter = null;
      _emitLog(
        'No CDN configs found: trying TLS configs with fragment instead',
      );
      final r = await _gather();
      linkFilter = saved;
      return r;
    }
    return out;
  }

  Future<List<Candidate>> _probe(List<Candidate> cands, {int? gen}) async {
    final jsonCands = cands.where((c) => c.link.startsWith('json:')).toList();
    final rest = cands.where((c) => !c.link.startsWith('json:')).toList()
      ..shuffle(_rng);
    cands = [...jsonCands, ...rest];
    final done = <Candidate>[];
    final sw = Stopwatch()..start();
    var idx = 0, tested = 0;
    Future<void> worker() async {
      while (idx < cands.length &&
          done.length < 60 &&
          !(done.length >= 12 && done.any((x) => (x.delayMs ?? 99999) < 400)) &&
          sw.elapsed < const Duration(seconds: 6) &&
          _wanted &&
          (gen == null || gen == _gen) &&
          _phase != Phase.connected) {
        final c = cands[idx++];
        final r = await probeLink(c.link, timeout: const Duration(seconds: 3));
        tested++;
        if (r.ms > 0) {
          c.delayMs = r.ms;
          if (r.ip.isNotEmpty) {
            final p = core.parse(applyFronting(c.link, ip: r.ip));
            if (p != null) c.ipConfig = p.config;
          }
          done.add(c);
        }
      }
    }

    // 24 simultaneous TLS handshakes saturate a weak Helio (CPU +
    // sockets + DNS); cap by core count. Same candidates, same
    // budget — just fewer handshakes in flight at once.
    const width = 8;
    await Future.wait(
      List.generate(
        width < cands.length ? width : cands.length,
        (_) => worker(),
      ),
    );
    done.sort((a, b) => a.delayMs!.compareTo(b.delayMs!));
    _emitLog(
      'Server check: tested $tested, reachable ${done.length}${done.isEmpty ? '' : ', best ${done.first.delayMs} ms'}',
    );
    final orderedUnmeasured = <Candidate>[];
    final unmeasuredRest = <Candidate>[];
    for (final c in cands) {
      if (c.delayMs != null) continue;
      (c.link.startsWith('json:') ? orderedUnmeasured : unmeasuredRest).add(c);
    }
    orderedUnmeasured.addAll(unmeasuredRest);
    return [...done, ...orderedUnmeasured];
  }

  /// One proper real-delay measurement of [cfg] (sanitized by
  /// [delayTestConfig]) through a throwaway core instance.
  /// ms > 0, -1 failed, -2 Dart-side timeout.
  Future<int> measureRealDelay(
    String cfg, {
    Duration timeout = const Duration(seconds: 10),
  }) => core.delay(
    delayTestConfig(cfg),
    testUrl,
    timeout,
    samples: 1,
    forceUrl: true,
  );

  /// Batch real-delay test for UI lists (Favorites/Configs/Subs):
  /// sequential, 10 s per config, timeouts retried once at the
  /// end, every config gets a verdict. Safe while the VPN is
  /// connected: the throwaway core runs under the app's own UID,
  /// which is excluded from the TUN, so it measures the tested
  /// config directly and never disturbs the live session.
  Future<List<RealDelayResult>> testRealDelayBatch<T>(
    List<T> items, {
    required String? Function(T item) configOf,
    required String Function(T item) labelOf,
    bool Function()? cancelled,
    void Function(int done, int total)? onProgress,
    void Function(T item, RealDelayResult result)? onResult,
  }) => runRealDelayBatch<T>(
    items,
    configOf: configOf,
    labelOf: labelOf,
    measure: (cfg, url, timeout) => core.delay(cfg, url, timeout),
    url: testUrl,
    perConfig: Duration(seconds: delayTimeoutSec),
    retryTimeouts: false,
    concurrency: 4,
    cancelled: cancelled,
    onProgress: onProgress,
    onResult: onResult,
    log: _emitLog,
  );

  /// v10.1.12: real-delay ranking. The core itself fetches the test
  /// URL through each candidate's tunnel (getServerDelay, the same
  /// measurement shown as "real delay"), so ranking
  /// reflects account validity and actual tunnel speed on THIS
  /// network, not just TCP/TLS handshake time. Test set: priority
  /// remarks always (they compete on merit), then best handshake
  /// reachable, up to 12; if the handshake reached nothing (DPI),
  /// a shuffled few are real-tested anyway, because a working
  /// tunnel can fail the handshake probe. Sequential on purpose:
  /// parallel standalone core instances can collide on local ports
  /// and report false failures. Early exit once an excellent delay
  /// is found, and a hard time budget so connecting never stalls.
  Future<List<Candidate>> _realRank(List<Candidate> ranked, {int? gen}) async {
    if (ranked.isEmpty) return ranked;
    // Distinct servers only, and the priority loop is capped
    // like every other loop: it used to add EVERY priority
    // candidate uncapped, so 10 copies of TR Gaming filled the
    // whole test set (phone log 2026-12-22) and no distinct
    // server was ever real-tested.
    ranked = dedupeCandidates(ranked);
    final rankCap = _fastAuto ? 8 : 12;
    final testSet = <Candidate>[];
    final perHost = <String, int>{};
    var priorityAdded = 0;
    void tryAdd(Candidate c, {bool priority = false}) {
      if (testSet.length >= rankCap || testSet.contains(c)) return;
      if (priority && priorityAdded >= 2) return;
      final host =
          jsonServerHostPort(c.cfg)?.host ??
          serverHostFromLink(c.link) ??
          c.remark;
      if ((perHost[host] ?? 0) >= 2) return;
      perHost[host] = (perHost[host] ?? 0) + 1;
      if (priority) priorityAdded++;
      testSet.add(c);
    }

    for (final c in ranked) {
      if (_isPriority(c)) tryAdd(c, priority: true);
    }
    for (final c in ranked) {
      if (c.link.startsWith('json:')) tryAdd(c);
    }
    for (final c in ranked) {
      if (c.delayMs != null) tryAdd(c);
    }
    if (testSet.isEmpty) testSet.addAll(ranked.take(8));
    final sw = Stopwatch()..start();
    var tested = 0, unknown = 0, idx = 0;
    bool stop() =>
        !_wanted ||
        (gen != null && gen != _gen) ||
        _phase == Phase.connected ||
        sw.elapsed > Duration(seconds: _fastAuto ? 12 : 25) ||
        testSet.any((x) => (x.realMs ?? 99999) <= 800);
    Future<void> worker() async {
      while (idx < testSet.length && !stop()) {
        final c = testSet[idx++];
        // Plain config as-is (lean): fragment only in CDN mode.
        final cfg = cdnFragment
            ? applyFragment(c.cfg, length: fragLen, interval: fragInt)
            : c.cfg;
        c.realMs = await measureRealDelay(
          cfg,
          timeout: Duration(seconds: _fastAuto ? 4 : 6),
        );
        tested++;
        if (c.realMs == -2) {
          c.realMs = null;
          unknown++;
          _cUnknown++;
          _emitLog(
            'Real delay ${c.remark}: timed out (unknown, not failed); trying the next candidate',
          );
        } else {
          _emitLog(
            'Real delay ${c.remark}: ${c.realMs! > 0 ? '${c.realMs} ms' : 'failed'}',
          );
        }
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    final out = orderByRealDelay(ranked);
    final ok = out.where((c) => (c.realMs ?? -1) > 0).length;
    _emitLog(
      'Real-delay ranking: $ok of $tested tested configs carried traffic${unknown > 0 ? ', $unknown unknown (timed out)' : ''}${ok > 0 ? ', best ${out.first.realMs} ms (${out.first.remark})' : ''}',
    );
    return out;
  }

  void _startWatch() {
    _stopTimers();
    _watch = Timer.periodic(const Duration(seconds: 20), (_) => _check());
    // Usage refresh: 60 s is plenty for a quota box (the connect
    // path already refreshes immediately in _finish); 20 s meant a
    // full subscription download+parse 3x a minute (see _refreshSub).
    _subTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => _refreshSub(),
    );
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _tickStats());
  }

  bool _ticking = false;
  int _tickNo = 0;

  Future<void> _tickStats() async {
    final at = _connectedAt;
    if (at == null || _phase != Phase.connected || _ticking) return;
    _ticking = true;
    try {
      await _tickStatsOnce(at);
    } finally {
      _ticking = false;
    }
  }

  Future<void> _tickStatsOnce(DateTime at) async {
    // VPN-active channel call every 2nd tick (bytes every tick, the
    // speed/timer display needs it); the off-threshold halves with
    // it, so a stopped VPN is still detected in ~10 s.
    if (!proxyOnly && ++_tickNo % 2 == 0) {
      final up = await Native.vpnActive();
      if (up == false) {
        if (++_off >= 5) {
          _emitLog(
            'The VPN was stopped (notification button, Android or another VPN app)',
          );
          await disconnect();
          return;
        }
      } else {
        _off = 0;
      }
      _tunOk = up != false;
    } else if (proxyOnly) {
      _tunOk = true;
    }
    final s = await Native.bytes();
    var upS = _traffic.upSpeed,
        downS = _traffic.downSpeed,
        upT = _traffic.upTotal,
        downT = _traffic.downTotal;
    if (s != null) {
      _b0 ??= s;
      final last = _bl ?? s;
      downS = s[0] - last[0];
      upS = s[1] - last[1];
      downT = s[0] - _b0![0];
      upT = s[1] - _b0![1];
      _bl = s;
    }
    _live = CoreStatus(
      durationSec: DateTime.now().difference(at).inSeconds,
      upSpeed: upS,
      downSpeed: downS,
      upTotal: upT,
      downTotal: downT,
      state: 'CONNECTED',
    );
    _emit();
  }

  Future<void> _check() async {
    if (!_wanted || _checking || _phase != Phase.connected || !_pingOk) return;
    _checking = true;
    try {
      // One probe, not measurePing's 4 round trips x endpoints:
      // failover already requires 3 consecutive failures, so the
      // median bought nothing here but radio/CPU every 20 s.
      final p = _proxyPort != null
          ? await _pingFast(const Duration(seconds: 3))
          : await core.connectedDelay();
      if (p > 0) {
        _fails = 0;
        if (_delay != p) {
          _delay = p;
          _emit();
        }
      } else if (++_fails >= 3 && autoFailover) {
        await _restart('the server stopped carrying traffic');
      }
    } finally {
      _checking = false;
    }
  }

  Future<void> _refreshSub() async {
    final su = _subUrl;
    if (su == null || su.isEmpty || !_wanted || _phase != Phase.connected)
      return;
    // Headers only: this used to download the whole subscription
    // body and extractLinks it (17k configs, compute isolate and
    // all) just to read subscription-userinfo, every 20 s.
    // fetchSubInfoOnly reads the header and closes; unknown usage
    // (no header) returns null and leaves the card/failover as-is,
    // same verdict as before (known=false was always "usable").
    final info = await fetchSubInfoOnly(su);
    if (info == null || !_wanted || _phase != Phase.connected) return;
    final changed =
        _sub?.used != info.used ||
        _sub?.total != info.total ||
        _sub?.expire != info.expire;
    _sub = info;
    if (changed) _emit();
    if (!info.usable && autoFailover && !_checking) {
      _checking = true;
      try {
        await _restart('the subscription ran out of data or time');
      } finally {
        _checking = false;
      }
    }
  }

  String _short(String u) => u.length > 12
      ? '${Uri.tryParse(u)?.host ?? ''}/...${u.substring(u.length - 6)}'
      : u;

  Future<Map<String, dynamic>?> inspectSub(
    String url, {
    bool lenientTls = false,
    bool quiet = false,
  }) async {
    final r = await _fetchSub(url, lenientTls: lenientTls, quiet: quiet);
    return r == null ? null : {'info': r.info, 'links': r.links};
  }

  /// Same fetch, but through a local proxy on [port] (Psiphon's HTTP proxy
  /// or the core's local proxy). Used when a direct fetch from the user's
  /// own network fails, e.g. a host that is unreachable from an Iranian
  /// IP without a VPN, while a tunnel is already active.
  Future<Map<String, dynamic>?> inspectSubViaProxy(
    String url,
    int port, {
    bool quiet = false,
  }) async {
    final r = await _fetchSub(url, viaProxyPort: port, quiet: quiet);
    return r == null ? null : {'info': r.info, 'links': r.links};
  }

  /// Fetch through the core's local proxy when it is known. Returns null
  /// when no local proxy is known (in VPN/TUN mode a direct fetch already
  /// goes through the TUN, so there is nothing extra to try).
  Future<Map<String, dynamic>?> inspectSubViaTunnel(
    String url, {
    bool quiet = false,
  }) async {
    final port = _proxyPort;
    if (port == null) return null;
    final r = await _fetchSub(url, viaProxyPort: port, quiet: quiet);
    return r == null ? null : {'info': r.info, 'links': r.links};
  }

  /// Headers-only subscription usage fetch for the Home card
  /// refresh icon: GET, read subscription-userinfo, close
  /// without consuming the body. Never touches the connection.
  Future<SubInfo?> fetchSubInfoOnly(
    String url, {
    int? viaProxyPort,
    bool lenientTls = false,
  }) async {
    for (final lenient in lenientTls ? [false, true] : [false]) {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      if (viaProxyPort != null)
        c.findProxy = (_) => 'PROXY 127.0.0.1:$viaProxyPort';
      if (lenient) c.badCertificateCallback = (cert, host, port) => true;
      try {
        final req = await c.getUrl(Uri.parse(url));
        req.headers.set('User-Agent', 'v2rayNG/1.9.0');
        req.headers.set('Cache-Control', 'no-cache');
        req.headers.set('Pragma', 'no-cache');
        final res = await req.close().timeout(const Duration(seconds: 12));
        if (res.statusCode != 200) return null;
        final info = SubInfo.parse(
          url,
          res.headers.value('subscription-userinfo'),
        );
        return info.known ? info : null;
      } catch (_) {
        if (!lenient && lenientTls) continue;
        return null;
      } finally {
        c.close(force: true);
      }
    }
    return null;
  }

  Future<SubInfo?> fetchSubInfoOnlyViaTunnel(String url) async {
    final port = _proxyPort;
    if (port == null) return null;
    return fetchSubInfoOnly(url, viaProxyPort: port);
  }

  /// Manual card refresh result: update shown usage only.
  /// Deliberately no failover/disconnect here.
  void updateConnectedSubInfo(SubInfo info) {
    if (_subUrl == null || _subUrl!.isEmpty || info.url != _subUrl) return;
    _sub = info;
    _emit();
  }

  /// [lenientTls]: retry accepting any TLS certificate. Only
  /// for the user's own personal panel subs (small reseller
  /// panels with broken certs); provider sources stay strict
  /// so a MITM cannot inject configs into
  /// a provider refresh. The lenient accept is always logged.
  Future<_Fetched?> _fetchSub(
    String url, {
    int? viaProxyPort,
    bool lenientTls = false,
    bool quiet = false,
  }) async {
    for (final lenient in lenientTls ? [false, true] : [false]) {
      // v1.0.7: subscription hosts (notably small reseller panels)
      // are slow under load and 30-way concurrent refreshes made it
      // worse; 8s/12s instead of 5s/7s so a slow host is not counted
      // as dead. The connect path never waits on this (refresh is
      // background), so the looser budget costs nothing there.
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      if (viaProxyPort != null)
        c.findProxy = (_) => 'PROXY 127.0.0.1:$viaProxyPort';
      if (lenient) c.badCertificateCallback = (cert, host, port) => true;
      try {
        final req = await c.getUrl(Uri.parse(url));
        req.headers.set('User-Agent', 'v2rayNG/1.9.0');
        req.headers.set('Cache-Control', 'no-cache');
        req.headers.set('Pragma', 'no-cache');
        final res = await req.close().timeout(const Duration(seconds: 12));
        if (res.statusCode != 200) {
          if (!quiet)
            _emitLog('Subscription HTTP ${res.statusCode}: ${_short(url)}');
          return null;
        }
        // v10.1.12: body read is timed and size-capped; a
        // slow-loris source used to stall the refresh chain
        // forever, and an endless body could OOM the app.
        final buf = StringBuffer();
        await for (final chunk
            in res
                .transform(utf8.decoder)
                .timeout(const Duration(seconds: 20))) {
          buf.write(chunk);
          if (buf.length > 8 * 1024 * 1024) {
            if (!quiet)
              _emitLog('Subscription too large, ignored: ${_short(url)}');
            return null;
          }
        }
        final body = buf.toString();
        if (lenient)
          _emitLog(
            'Warning: accepted an invalid TLS certificate for ${_short(url)} (personal sub)',
          );
        // Large feeds (1000+ configs, seen on some providers) are parsed on a background
        // isolate so a subscription refresh never blocks the UI thread.
        final links = body.length > 20000
            ? await compute(extractLinks, body)
            : extractLinks(body);
        if (links.isEmpty && !quiet)
          _emitLog('Subscription has no configs: ${_short(url)}');
        return _Fetched(
          SubInfo.parse(url, res.headers.value('subscription-userinfo')),
          links,
        );
      } on HandshakeException {
        if (lenient && !quiet) _emitLog('TLS error: ${_short(url)}');
      } catch (e) {
        if (!quiet)
          _emitLog(
            'Subscription fetch failed (${e.runtimeType}): ${_short(url)}',
          );
        if (!lenient) continue;
        return null;
      } finally {
        c.close(force: true);
      }
    }
    return null;
  }

  /// Geo sources, JSON (city/country) first, plain-IP last.
  /// Four located sources, because one shared tunnel exit can
  /// be rate-limited on any single service and consensus needs
  /// at least two located answers.
  static const _geoUrls = [
    'http://ip-api.com/json',
    'https://ipwho.is/',
    'https://ipinfo.io/json',
    'https://ipapi.co/json/',
    'https://api.ipify.org?format=json',
    'https://api64.ipify.org?format=json',
    'https://checkip.amazonaws.com',
    'https://ifconfig.me/ip',
    'https://api.db-ip.com/v2/free/self',
    'https://freeipapi.com/api/json',
  ];

  /// The connected config for a throwaway-core geo lookup: the
  /// exact variant that started, else the candidate's config,
  /// else re-parsed from the restored link (json: links decode
  /// directly). Null when none can be read.
  String? _connectedCfg() {
    if (_curCfg != null && _curCfg!.isNotEmpty) return _curCfg;
    if (_cur != null) return _cur!.cfg;
    final link = _restoredLink;
    if (link == null || link.isEmpty) return null;
    if (link.startsWith('json:')) return decodeJsonLink(link);
    return core.parse(link)?.config;
  }

  /// True exit IP and place, measured THROUGH the tunnel only,
  /// in order:
  /// 1. the known-auth local HTTP inbound (proxy-only mode,
  ///    where the plugin preserves the auth this app set);
  /// 2. the known-auth local SOCKS inbound, same condition;
  /// 3. a throwaway Xray core built from the connected config
  ///    (Native.geoLookup: known free SOCKS port + generated
  ///    auth, routing pinned to the proxy outbound by
  ///    delayTestConfig). This is the VPN-mode path: there the
  ///    plugin native side rewrites every managed inbound to
  ///    random credentials, so no live inbound can ever answer
  ///    the Dart side — the old lookup failed closed forever
  ///    and IP/location stayed blank on config connects while
  ///    Psiphon's known ports worked. The throwaway core dials
  ///    the same server with the same credential under the
  ///    app's own UID (excluded from the TUN), so its exit IS
  ///    the connected config's exit.
  /// It NEVER falls back to a direct requester-IP lookup (the
  /// app's own traffic bypasses its own tunnel, so direct
  /// reports the REAL IP — Tehran) and never to the server
  /// host's geo (ingress, not exit; that is the separate
  /// Server IP row). All sources must reach consensus (see
  /// geoConsensus: >=2 agreeing, strict majority); disagreement
  /// or a lone answer returns at most an IP-only consensus,
  /// and the card shows location unknown, not a guessed city.
  Future<Map<String, String>?> _lookupIp() async {
    const urls = _geoUrls;
    Map<String, String>? ipOnly;
    // 1+2: live known-auth inbounds. _proxyPort is only set
    // when the HTTP inbound actually answered a ping; also try
    // the known HTTP port directly in case proof came via
    // SOCKS/connectedDelay but the HTTP inbound is alive.
    final httpCands = <int>{
      if (_proxyPort != null) _proxyPort!,
      kLocalHttpPort,
    };
    for (final httpPort in httpCands) {
      if (!await _portOpen(httpPort)) continue;
      final answers = await Future.wait(
        urls.map((u) => _geoViaHttpProxy(httpPort, u)),
      );
      if (!answers.any((a) => a != null)) continue;
      _proxyPort = httpPort;
      final geo = geoConsensus(answers);
      if (geo != null && (geo['loc'] ?? '').isNotEmpty) return geo;
      ipOnly ??= geo;
      break;
    }
    final socksCands = <int>{
      kLocalSocksPort,
      if (_socksPort != null) _socksPort!,
      if (_cur != null && inboundPort(_cur!.cfg, 'socks') != null)
        inboundPort(_cur!.cfg, 'socks')!,
      10807,
    };
    for (final p in socksCands) {
      if (!await _portOpen(p)) continue;
      final answers = await Future.wait(urls.map((u) => _geoViaSocks(p, u)));
      if (!answers.any((a) => a != null)) continue;
      _socksPort = p;
      final geo = geoConsensus(answers);
      if (geo != null && (geo['loc'] ?? '').isNotEmpty) return geo;
      ipOnly ??= geo;
      break;
    }
    if (ipOnly != null && (ipOnly['loc'] ?? '').isNotEmpty) return ipOnly;
    // 3: throwaway core from the connected config.
    final cfg = _connectedCfg();
    if (cfg != null && cfg.isNotEmpty) {
      final bodies = await Native.geoLookup(
        delayTestConfig(cfg),
        urls,
        const Duration(seconds: 25),
      );
      if (bodies != null && bodies.isNotEmpty) {
        final geo = geoConsensus([for (final b in bodies) parseGeoBody(b)]);
        if (geo != null && (geo['loc'] ?? '').isNotEmpty) return geo;
        ipOnly ??= geo;
      }
    }
    return ipOnly;
  }

  Future<Map<String, String>?> _geoViaHttpProxy(int port, String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    c.findProxy = (_) => _proxyDirective(port);
    try {
      final res = await (await c.getUrl(Uri.parse(url)))
          .close()
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return null;
      final body = await res.transform(utf8.decoder).join();
      return parseGeoBody(body);
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  /// One geo source fetched through the local SOCKS5 inbound:
  /// SOCKS CONNECT to the source, TLS on top for https, then a
  /// raw HTTP/1.1 GET. The request rides the tunnel end to end,
  /// so the answer describes the exit, never the phone.
  Future<Map<String, String>?> _geoViaSocks(int port, String url) async {
    Socket? raw;
    Socket? sock;
    _BufferedSocket? reader;
    try {
      final uri = Uri.parse(url);
      final host = uri.host;
      final targetPort = uri.hasPort
          ? uri.port
          : (uri.scheme == 'https' ? 443 : 80);
      raw = await Socket.connect(
        '127.0.0.1',
        port,
        timeout: const Duration(seconds: 4),
      );
      reader = _BufferedSocket(raw);
      // Offer no-auth plus username/password for the known-auth
      // inbound; an auth-locked inbound (VPN mode native
      // rewrite) picks 0x02 and then rejects our credentials,
      // failing closed to the throwaway-core path.
      final knownAuth = port == kLocalSocksPort && _localUser.isNotEmpty;
      raw.add(knownAuth ? [0x05, 0x02, 0x00, 0x02] : [0x05, 0x01, 0x00]);
      final greet = await reader
          .read(2)
          .timeout(const Duration(seconds: 4), onTimeout: () => null);
      if (greet == null || greet[0] != 0x05) return null;
      if (greet[1] == 0x02) {
        if (!knownAuth) return null;
        final u = utf8.encode(_localUser);
        final pw = utf8.encode(_localPass);
        raw.add([0x01, u.length, ...u, pw.length, ...pw]);
        final auth = await reader
            .read(2)
            .timeout(const Duration(seconds: 4), onTimeout: () => null);
        if (auth == null || auth[0] != 0x01 || auth[1] != 0x00) return null;
      } else if (greet[1] != 0x00) {
        return null;
      }
      final hostBytes = utf8.encode(host);
      raw.add([
        0x05,
        0x01,
        0x00,
        0x03,
        hostBytes.length,
        ...hostBytes,
        targetPort >> 8,
        targetPort & 0xff,
      ]);
      final head = await reader
          .read(4)
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
      if (head == null || head[0] != 0x05 || head[1] != 0x00) return null;
      final atyp = head[3];
      final boundLen = atyp == 0x01
          ? 6
          : atyp == 0x04
          ? 18
          : atyp == 0x03
          ? -1
          : -2;
      if (boundLen == -2) return null;
      if (boundLen == -1) {
        final lenByte = await reader
            .read(1)
            .timeout(const Duration(seconds: 5), onTimeout: () => null);
        if (lenByte == null) return null;
        if (await reader
                .read(lenByte[0] + 2)
                .timeout(const Duration(seconds: 5), onTimeout: () => null) ==
            null) {
          return null;
        }
      } else if (await reader
              .read(boundLen)
              .timeout(const Duration(seconds: 5), onTimeout: () => null) ==
          null) {
        return null;
      }
      // Client-first protocols: nothing may be buffered past the
      // SOCKS reply. Leftover bytes would corrupt the TLS
      // handshake, so https fails closed; plain HTTP keeps them
      // as the head of the response.
      final leftover = reader.leftover;
      await reader.cancel();
      reader = null;
      if (uri.scheme == 'https') {
        if (leftover.isNotEmpty) return null;
        sock = await SecureSocket.secure(
          raw,
          host: host,
        ).timeout(const Duration(seconds: 5));
      } else {
        sock = raw;
      }
      final path =
          '${uri.path.isEmpty ? '/' : uri.path}'
          '${uri.hasQuery ? '?${uri.query}' : ''}';
      sock.add(
        utf8.encode(
          'GET $path HTTP/1.1\r\n'
          'Host: $host\r\n'
          'User-Agent: V2rayAG\r\n'
          'Accept: application/json\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      final bytes = <int>[...leftover];
      await for (final chunk in sock.timeout(const Duration(seconds: 5))) {
        bytes.addAll(chunk);
        if (bytes.length > 65536) break;
      }
      final body = httpBodyFromResponse(bytes);
      return body == null ? null : parseGeoBody(body);
    } catch (_) {
      return null;
    } finally {
      try {
        await reader?.cancel();
      } catch (_) {}
      try {
        sock?.destroy();
      } catch (_) {}
      try {
        raw?.destroy();
      } catch (_) {}
    }
  }
}

/// Buffered reader for the SOCKS handshake: greeting and reply
/// may arrive split or coalesced, so exact-length reads are
/// served from one subscription's buffer.
class _BufferedSocket {
  final List<int> _buf = [];
  late final StreamSubscription<List<int>> _sub;
  Completer<void>? _waiter;
  bool _done = false;

  _BufferedSocket(Socket s) {
    _sub = s.listen(
      (chunk) {
        _buf.addAll(chunk);
        _wake();
      },
      onError: (_) {
        _done = true;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
    );
  }

  void _wake() {
    final w = _waiter;
    _waiter = null;
    w?.complete();
  }

  Future<List<int>?> read(int n) async {
    while (_buf.length < n) {
      if (_done) return null;
      _waiter = Completer<void>();
      await _waiter!.future;
    }
    final out = _buf.sublist(0, n);
    _buf.removeRange(0, n);
    return out;
  }

  List<int> get leftover => List.of(_buf);

  Future<void> cancel() => _sub.cancel();
}

/// Country flag emoji from a two-letter country code ('' if unknown).
/// Normalizes a geo country code for the flag sprite: lowercase,
/// exactly 2 letters, or null when there is none.
String? _normCc(Object? cc) {
  final c = '${cc ?? ''}'.trim().toLowerCase();
  return RegExp(r'^[a-z]{2}$').hasMatch(c) ? c : null;
}

String flagOf(String cc) {
  if (cc.toUpperCase() == 'IR') return '🦁☀️';
  final c = cc.toUpperCase();
  if (!RegExp(r'^[A-Z]{2}$').hasMatch(c)) return '';
  return String.fromCharCodes(c.codeUnits.map((x) => 0x1F1E6 + x - 65));
}

/// v10.1.12: country code claimed by a remark's flag emoji, or
/// null. Free subs mislabel servers; the card compares this
/// claim against the measured exit country and flags mismatch
/// (measurement wins).
String? claimedCcOf(String remark) {
  final runes = remark.runes.toList();
  for (var i = 0; i + 1 < runes.length; i++) {
    final a = runes[i], b = runes[i + 1];
    if (a >= 0x1F1E6 && a <= 0x1F1FF && b >= 0x1F1E6 && b <= 0x1F1FF) {
      return String.fromCharCodes([a - 0x1F1E6 + 97, b - 0x1F1E6 + 97]);
    }
  }
  return null;
}
