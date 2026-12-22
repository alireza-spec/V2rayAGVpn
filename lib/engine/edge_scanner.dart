// Akamai + Fastly edge IP scanner.
//
// Why this is not just "random IPs from the published ranges":
// Akamai publishes only six very coarse CIDRs (the Origin IP
// ACL list) covering millions of addresses, most of which will
// never answer TLS for a given hostname, and Fastly's ranges
// are similarly wide. A random address from those ranges almost
// never serves the SNI you probe with, so a naive range scan
// reports "nothing works" on a healthy network.
//
// The working method, used here: resolve hostnames that the CDN
// really serves (the phone's own DNS answer is a real edge IP
// for this network), probe the /24 neighbourhood of those seed
// IPs with the seed hostname as SNI, and mix in range-random
// candidates as the minority. A hit must complete a TLS
// handshake with a certificate valid for the SNI and answer
// HTTP from an IP inside the CDN's ranges or a seed /24 — that
// is the proof the IP is a usable edge address here. Repeat
// probes keep only stable IPs, exactly like the Cloudflare
// scanner (scanner.dart), whose probe/ranking types are reused.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'scanner.dart';

/// Akamai's published IPv4 CIDRs (techdocs.akamai.com
/// property-manager akamai_ipv4_CIDRs.txt, read 2026-12-22).
/// Coarse by design; the seed neighbourhoods do the real work.
const kAkamaiRanges = <String>[
  '2.16.0.0/13',
  '23.0.0.0/12',
  '23.192.0.0/11',
  '23.32.0.0/11',
  '95.100.0.0/15',
  '184.24.0.0/13',
];

const kAkamaiRangesUrl =
    'https://techdocs.akamai.com/property-manager/pdfs/akamai_ipv4_CIDRs.txt';

/// Hostnames Akamai serves; their DNS answers on this network
/// are real Akamai edge IPs and the SNI their neighbours answer.
const kAkamaiSeedHosts = ['www.akamai.com', 'www.apple.com', 'www.adobe.com'];

/// Hostnames Fastly serves (pypi is the existing scanner SNI).
const kFastlySeedHosts = [
  'pypi.org',
  'files.pythonhosted.org',
  'www.fastly.com',
];

List<String> edgeSeedHosts(String cdn) =>
    cdn == 'Akamai' ? kAkamaiSeedHosts : kFastlySeedHosts;

List<String> edgeBuiltinRanges(String cdn) =>
    cdn == 'Akamai' ? kAkamaiRanges : kFastlyRanges;

/// Parses a plain CIDR list (one per line, blank lines allowed).
/// Returns null unless at least [minCount] valid IPv4 CIDRs are
/// present, so a captive-portal HTML page can never replace the
/// built-in ranges.
List<String>? parseCidrList(String body, {int minCount = 3}) {
  final ok = body
      .split(RegExp(r'\s+'))
      .where((x) => RegExp(r'^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$').hasMatch(x))
      .where((x) {
        final p = x.split('/');
        final prefix = int.parse(p[1]);
        return prefix <= 32 &&
            p[0].split('.').every((o) => int.parse(o) <= 255);
      })
      .toSet()
      .toList();
  return ok.length >= minCount ? ok : null;
}

/// Current Akamai CIDR list straight from Akamai (null when it
/// cannot be downloaded or does not parse).
Future<List<String>?> fetchAkamaiRanges() async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final r = await (await c.getUrl(Uri.parse(kAkamaiRangesUrl)))
        .close()
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) return null;
    final body = await r.transform(utf8.decoder).join();
    return parseCidrList(body);
  } catch (_) {
    return null;
  } finally {
    c.close(force: true);
  }
}

int _ipToInt(String ip) {
  final o = ip.split('.').map(int.parse).toList();
  return (o[0] << 24) | (o[1] << 16) | (o[2] << 8) | o[3];
}

String _intToIp(int v) =>
    '${(v >> 24) & 255}.${(v >> 16) & 255}.${(v >> 8) & 255}.${v & 255}';

// (mask, maskedBase) per CIDR, memoised: ipInAnyCidr runs for
// every non-seed candidate and re-parsed each range every time.
final _cidrMaskCache = <String, (int, int)?>{};

bool ipInCidr(String ip, String cidr) {
  try {
    if (!_cidrMaskCache.containsKey(cidr)) {
      (int, int)? v;
      final p = cidr.split('/');
      final prefix = int.parse(p[1]);
      if (prefix >= 0 && prefix <= 32) {
        final mask = prefix == 0
            ? 0
            : (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;
        v = (mask, _ipToInt(p[0]) & mask);
      }
      if (_cidrMaskCache.length >= 256) _cidrMaskCache.clear();
      _cidrMaskCache[cidr] = v;
    }
    final v = _cidrMaskCache[cidr];
    if (v == null) return false;
    return (_ipToInt(ip) & v.$1) == v.$2;
  } catch (_) {
    return false;
  }
}

bool ipInAnyCidr(String ip, List<String> cidrs) =>
    cidrs.any((c) => ipInCidr(ip, c));

/// One candidate: probe [ip] with TLS SNI [sni].
class EdgeCandidate {
  const EdgeCandidate(this.ip, this.sni, {this.seed = false});
  final String ip;
  final String sni;

  /// True when the IP came from a resolved seed's /24 (or is the
  /// seed itself), so range membership is not required as proof.
  final bool seed;
}

/// Builds the candidate set: seed /24 neighbourhoods first
/// (about 60% of [count] when seeds resolved), range-random
/// addresses for the rest. Pure given [seeds] and [rng], so the
/// mix is unit-testable without a network.
List<EdgeCandidate> edgeCandidates({
  required String cdn,
  required List<String> ranges,
  required Map<String, List<String>> seeds,
  required int count,
  required Random rng,
}) {
  final out = <EdgeCandidate>[];
  final seen = <String>{};
  void push(EdgeCandidate c) {
    if (seen.add(c.ip)) out.add(c);
  }

  final seedHosts = seeds.keys.where((h) => seeds[h]!.isNotEmpty).toList();
  // The seeds themselves are real edge IPs; always probe them.
  for (final h in seedHosts) {
    for (final ip in seeds[h]!) {
      push(EdgeCandidate(ip, h, seed: true));
    }
  }
  final seedTarget = seedHosts.isEmpty ? 0 : (count * 0.6).ceil();
  var guard = 0;
  while (out.length < seedTarget && guard++ < count * 20) {
    final h = seedHosts[rng.nextInt(seedHosts.length)];
    final base = seeds[h]![rng.nextInt(seeds[h]!.length)];
    final v = _ipToInt(base);
    // Same /24, host part 1..254 (never .0/.255).
    final ip = _intToIp((v & 0xFFFFFF00) | (1 + rng.nextInt(254)));
    push(EdgeCandidate(ip, h, seed: true));
  }
  final fallbackSni = edgeSeedHosts(cdn).first;
  guard = 0;
  while (out.length < count && guard++ < count * 20) {
    final cidr = ranges[rng.nextInt(ranges.length)];
    push(EdgeCandidate(randomIpIn(cidr, rng), fallbackSni));
  }
  return out;
}

/// One real edge probe: TCP + TLS with certificate validation
/// for [sni] (no bypass), then HTTP. Accepted only when the
/// status is not an error AND the IP is proven edge space:
/// inside [ranges], or a seed-neighbourhood candidate. A CDN
/// header, when present, must not contradict [cdn].
Future<CdnHit?> probeEdge(
  EdgeCandidate cand, {
  required String cdn,
  required List<String> ranges,
  Duration timeout = const Duration(seconds: 4),
}) async {
  if (!cand.seed && !ipInAnyCidr(cand.ip, ranges)) return null;
  final sw = Stopwatch()..start();
  Socket? raw;
  try {
    raw = await Socket.connect(cand.ip, 443, timeout: timeout);
    final s = await SecureSocket.secure(raw, host: cand.sni).timeout(timeout);
    raw = null;
    s.write(
      'GET / HTTP/1.1\r\nHost: ${cand.sni}\r\nUser-Agent: Mozilla/5.0\r\n'
      'Accept: */*\r\nConnection: close\r\n\r\n',
    );
    final buf = StringBuffer();
    var tail = '';
    try {
      await for (final chunk in const Utf8Decoder(
        allowMalformed: true,
      ).bind(s).timeout(timeout)) {
        buf.write(chunk);
        if (buf.length > 3000 || (tail + chunk).contains('\r\n\r\n')) break;
        tail = chunk.length > 3 ? chunk.substring(chunk.length - 3) : chunk;
      }
    } finally {
      s.destroy();
    }
    final head = buf.toString().toLowerCase();
    if (!head.startsWith('http/')) return null;
    final status = int.tryParse(head.split(' ').elementAtOrNull(1) ?? '') ?? 0;
    if (status < 100 || status >= 400) return null;
    // Header contradiction check: an answer that clearly belongs
    // to a different CDN is not this CDN's edge, whatever range
    // the IP sits in (ranges overlap between providers).
    final looksFastly = head.contains('x-served-by') || head.contains('fastly');
    final looksAkamai = head.contains('akamai');
    final looksCf =
        head.contains('cf-ray') || head.contains('server: cloudflare');
    if (looksCf) return null;
    if (cdn == 'Akamai' && looksFastly && !looksAkamai) return null;
    if (cdn == 'Fastly' && looksAkamai && !looksFastly) return null;
    return CdnHit(cand.ip, cdn, '', sw.elapsedMilliseconds);
  } catch (_) {
    return null;
  } finally {
    raw?.destroy();
  }
}

/// Two stages, mirroring scanSmart: (1) probe every candidate,
/// (2) five repeat probes on the 30 fastest, keeping those that
/// answer at least 3 of 5. No download-speed stage: neither CDN
/// offers a public speed endpoint this app may use, so ranking
/// is stability + latency only and the UI says so.
///
/// [resolve] and [probe] are injectable for tests; production
/// uses the phone's DNS and [probeEdge].
Future<void> scanEdge({
  required String cdn,
  required List<String> ranges,
  required int count,
  required void Function(int stage, int done, int total) onProgress,
  required void Function(List<CdnHit>) onResults,
  required bool Function() cancelled,
  Future<List<String>> Function(String host)? resolve,
  Future<CdnHit?> Function(EdgeCandidate cand)? probe,
  Random? rng,
}) async {
  final resolveFn =
      resolve ??
      (String host) async {
        try {
          final r = await InternetAddress.lookup(host)
              .timeout(const Duration(seconds: 6));
          return r
              .where((a) => a.type == InternetAddressType.IPv4)
              .map((a) => a.address)
              .toList();
        } catch (_) {
          return <String>[];
        }
      };
  final probeFn =
      probe ?? (EdgeCandidate c) => probeEdge(c, cdn: cdn, ranges: ranges);

  final seeds = <String, List<String>>{};
  for (final h in edgeSeedHosts(cdn)) {
    if (cancelled()) return onResults([]);
    seeds[h] = await resolveFn(h);
  }
  final q = edgeCandidates(
    cdn: cdn,
    ranges: ranges,
    seeds: seeds,
    count: count,
    rng: rng ?? Random(),
  );
  // Remember each hit's candidate so stage 2 re-probes with the
  // same SNI that proved it.
  final byIp = {for (final c in q) c.ip: c};
  final found = <CdnHit>[];
  var i = 0, done = 0;
  Future<void> w1() async {
    while (i < q.length && !cancelled()) {
      final h = await probeFn(q[i++]);
      if (++done % 8 == 0 || done == q.length) {
        onProgress(1, done, q.length);
      }
      if (h != null) found.add(h);
    }
  }

  final width = scanConcurrency();
  await Future.wait(
    List.generate(width < q.length ? width : q.length, (_) => w1()),
  );
  if (cancelled() || found.isEmpty) return onResults([]);
  found.sort((a, b) => a.ms.compareTo(b.ms));
  final top = found.take(30).toList();
  var j = 0, d2 = 0;
  Future<void> w2() async {
    while (j < top.length && !cancelled()) {
      final h = top[j++];
      final cand = byIp[h.ip] ?? EdgeCandidate(h.ip, edgeSeedHosts(cdn).first);
      final times = <int>[];
      for (var k = 0; k < 5 && !cancelled(); k++) {
        final r = await probeFn(cand);
        if (r != null) times.add(r.ms);
      }
      h.ok = times.length;
      h.tries = 5;
      if (times.isNotEmpty) {
        times.sort();
        h.ms = times[times.length ~/ 2];
      }
      onProgress(2, ++d2, top.length);
    }
  }

  await Future.wait(List.generate(6, (_) => w2()));
  var stable = top.where((h) => h.ok >= 3).toList();
  if (stable.isEmpty) stable = top.where((h) => h.ok >= 1).toList();
  stable.sort((a, b) => b.score.compareTo(a.score));
  onResults(stable);
}
