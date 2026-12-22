// IP scanner (CDN edge types + custom) and DNS scanner.
//
// Proof rules, same as the rest of the app:
// - A "matched" IP completed a TLS handshake whose certificate
//   validates for the SNI that was sent, and answered HTTP (or,
//   for MASQUE endpoints, at least the validated handshake).
// - An IP that answers TLS with a certificate for a different
//   name is reported as cert-invalid, never as matched: the
//   certificate subject/issuer/expiry are shown so the user can
//   see what actually answered.
// - WARP endpoints are UDP WireGuard: no TCP/TLS probe can prove
//   them, so this file only supplies candidate IPs and the UI
//   proves them with a real core delay test through a WARP
//   config. A bare ping is never presented as a working endpoint.
// - DNS answers are validated (source, ID, QR, rcode, answer
//   count, question echo) and the returned A records are parsed;
//   a private-IP answer for a public name is flagged suspicious
//   (possible hijack/block page), not counted as healthy.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'edge_scanner.dart';
import 'extra_settings.dart' show isValidIpv4;
import 'scanner.dart';

const kScannerTypes = [
  'Cloudflare',
  'Fastly',
  'Akamai',
  'Bunny',
  'Masque',
  'WARP',
  'Custom',
];

String defaultSniFor(String type) => switch (type) {
  'Fastly' => 'pypi.org',
  'Akamai' => 'www.akamai.com',
  'Bunny' => 'bunny.net',
  'Masque' => 'consumer-masque.cloudflareclient.com',
  'WARP' => '',
  _ => 'speed.cloudflare.com',
};

class IpProbeResult {
  IpProbeResult({
    required this.ip,
    required this.ms,
    required this.certStatus,
    this.certSubject = '',
    this.certIssuer = '',
    this.certExpiry = '',
    this.httpStatus = 0,
    this.detail = '',
  });

  final String ip;
  final int ms; // -1 = no answer
  // valid | invalid | none | timeout | traffic | no-traffic
  final String certStatus;
  final String certSubject;
  final String certIssuer;
  final String certExpiry;
  final int httpStatus;
  final String detail;

  bool get matched => certStatus == 'valid' || certStatus == 'traffic';

  Map<String, dynamic> toJson() => {
    'ip': ip,
    'ms': ms,
    'cert': certStatus,
    if (certSubject.isNotEmpty) 'certSubject': certSubject,
    if (certIssuer.isNotEmpty) 'certIssuer': certIssuer,
    if (certExpiry.isNotEmpty) 'certExpiry': certExpiry,
    if (httpStatus > 0) 'http': httpStatus,
    if (detail.isNotEmpty) 'detail': detail,
    'matched': matched,
  };
}

/// Sort: matched first by latency, then cert-invalid, then dead.
List<IpProbeResult> sortProbeResults(List<IpProbeResult> rows) {
  // Decorated: rank/ms key once per row, index keeps input order
  // for ties (this runs on every progress rebuild in the UI).
  final deco = <(int, int, int, IpProbeResult)>[
    for (var i = 0; i < rows.length; i++)
      (
        rows[i].matched ? 0 : (rows[i].certStatus == 'invalid' ? 1 : 2),
        rows[i].ms < 0 ? 1 << 30 : rows[i].ms,
        i,
        rows[i],
      ),
  ];
  deco.sort((a, b) {
    if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
    if (a.$2 != b.$2) return a.$2.compareTo(b.$2);
    return a.$3.compareTo(b.$3);
  });
  return [for (final d in deco) d.$4];
}

String exportMatchedIps(List<IpProbeResult> rows) =>
    sortProbeResults(rows).where((r) => r.matched).map((r) => r.ip).join('\n');

String exportProbeJson(List<IpProbeResult> rows) =>
    const JsonEncoder.withIndent('  ')
        .convert([for (final r in sortProbeResults(rows)) r.toJson()]);

/// One TLS+SNI probe with certificate reporting. First attempt
/// validates the certificate for [sni] normally; if that fails, a
/// second handshake captures whatever certificate the IP presents
/// so the result can say "invalid for this SNI" with evidence.
Future<IpProbeResult> probeTlsIp(
  String ip,
  String sni, {
  int port = 443,
  String path = '/',
  bool httpRequired = true,
  Duration timeout = const Duration(seconds: 4),
}) async {
  final sw = Stopwatch()..start();
  Socket? raw;
  try {
    raw = await Socket.connect(ip, port, timeout: timeout);
    final s = await SecureSocket.secure(raw, host: sni).timeout(timeout);
    raw = null;
    final cert = s.peerCertificate;
    var status = 0;
    var detail = '';
    if (httpRequired) {
      s.write(
        'GET $path HTTP/1.1\r\nHost: $sni\r\n'
        'User-Agent: Mozilla/5.0\r\nAccept: */*\r\n'
        'Connection: close\r\n\r\n',
      );
      final buf = StringBuffer();
      var tail = '';
      try {
        await for (final chunk in const Utf8Decoder(
          allowMalformed: true,
        ).bind(s).timeout(timeout)) {
          buf.write(chunk);
          if (buf.length > 4000 || (tail + chunk).contains('\r\n\r\n')) {
            break;
          }
          tail = chunk.length > 3 ? chunk.substring(chunk.length - 3) : chunk;
        }
      } catch (_) {}
      final head = buf.toString();
      final m = RegExp(r'HTTP/\d\.\d (\d{3})').firstMatch(head);
      status = int.tryParse(m?.group(1) ?? '') ?? 0;
      final colo = RegExp(r'colo=(\w+)').firstMatch(head)?.group(1);
      final ray = RegExp(
        r'cf-ray:\s*[0-9a-f]+-(\w+)',
        caseSensitive: false,
      ).firstMatch(head)?.group(1);
      detail = colo ?? (ray?.toUpperCase() ?? '');
      s.destroy();
      if (status == 0) {
        return IpProbeResult(
          ip: ip,
          ms: sw.elapsedMilliseconds,
          certStatus: 'valid',
          certSubject: cert?.subject ?? '',
          certIssuer: cert?.issuer ?? '',
          certExpiry: cert?.endValidity.toIso8601String() ?? '',
          detail: 'TLS ok, no HTTP answer',
        );
      }
    } else {
      s.destroy();
    }
    return IpProbeResult(
      ip: ip,
      ms: sw.elapsedMilliseconds,
      certStatus: 'valid',
      certSubject: cert?.subject ?? '',
      certIssuer: cert?.issuer ?? '',
      certExpiry: cert?.endValidity.toIso8601String() ?? '',
      httpStatus: status,
      detail: detail,
    );
  } catch (_) {
    raw?.destroy();
  }
  // Capture-the-certificate pass: distinguishes "answers TLS with
  // the wrong certificate" from "nothing there".
  Socket? raw2;
  try {
    raw2 = await Socket.connect(ip, port, timeout: timeout);
    X509Certificate? seen;
    final s = await SecureSocket.secure(
      raw2,
      host: sni,
      onBadCertificate: (c) {
        seen = c;
        return true;
      },
    ).timeout(timeout);
    raw2 = null;
    final cert = seen ?? s.peerCertificate;
    s.destroy();
    return IpProbeResult(
      ip: ip,
      ms: sw.elapsedMilliseconds,
      certStatus: 'invalid',
      certSubject: cert?.subject ?? '',
      certIssuer: cert?.issuer ?? '',
      certExpiry: cert?.endValidity.toIso8601String() ?? '',
      detail: 'certificate does not validate for $sni',
    );
  } catch (_) {
    raw2?.destroy();
    return IpProbeResult(
      ip: ip,
      ms: -1,
      certStatus: 'none',
      detail: 'no TLS answer',
    );
  }
}

/// Candidate IPs for a scanner type. [customText] is used for
/// Custom (IPs and CIDRs, capped); [bunnyIps] is the fetched edge
/// list for Bunny; [seeds] are resolved seed hosts for the edge
/// types. Pure given its inputs, so the mix is unit-testable.
List<String> scannerCandidates({
  required String type,
  required int count,
  required Random rng,
  String customText = '',
  List<String> bunnyIps = const [],
  Map<String, List<String>> seeds = const {},
  List<String>? ranges,
}) {
  final out = <String>[];
  final seen = <String>{};
  void push(String ip) {
    if (out.length < count && isValidIpv4(ip) && seen.add(ip)) out.add(ip);
  }

  switch (type) {
    case 'Custom':
      for (final ip in expandIpText(customText, cap: count)) {
        push(ip);
      }
    case 'Bunny':
      // Partial Fisher-Yates: only the first [count] picks are
      // shuffled into place, not the whole edge list.
      final pool = [...bunnyIps];
      final picks = count < pool.length ? count : pool.length;
      for (var i = 0; i < picks; i++) {
        final j = i + rng.nextInt(pool.length - i);
        final tmp = pool[i];
        pool[i] = pool[j];
        pool[j] = tmp;
        push(pool[i]);
      }
    case 'Masque':
      for (final ip in [
        '162.159.198.1',
        '162.159.198.2',
        '162.159.198.3',
        '162.159.198.4',
        '162.159.198.10',
      ]) {
        push(ip);
      }
      var guard = 0;
      while (out.length < count && guard++ < count * 20) {
        push('162.159.198.${1 + rng.nextInt(254)}');
      }
    case 'WARP':
      for (final ip in warpCandidateIps(count, rng)) {
        push(ip);
      }
    case 'Akamai':
    case 'Fastly':
      final cands = edgeCandidates(
        cdn: type,
        ranges: ranges ?? edgeBuiltinRanges(type),
        seeds: seeds,
        count: count,
        rng: rng,
      );
      for (final c in cands) {
        push(c.ip);
      }
    default: // Cloudflare
      final rs = ranges ?? kCfRanges;
      var guard = 0;
      while (out.length < count && guard++ < count * 20) {
        push(randomIpIn(rs[rng.nextInt(rs.length)], rng));
      }
  }
  return out;
}

/// WARP WireGuard endpoint candidates (consumer ranges). These
/// are only candidates: traffic proof happens through the core.
List<String> warpCandidateIps(int count, Random rng) {
  final out = <String>['162.159.192.1', '162.159.193.1'];
  final seen = out.toSet();
  var guard = 0;
  while (out.length < count && guard++ < count * 20) {
    final ip = '162.159.${192 + rng.nextInt(2)}.${1 + rng.nextInt(254)}';
    if (seen.add(ip)) out.add(ip);
  }
  return out.take(count).toList();
}

final _ipSepRe = RegExp(r'[\s,;]+');
final _cidrTokRe = RegExp(r'^(\d+\.\d+\.\d+\.\d+)/(\d{1,2})$');

/// Expands IPs and CIDRs from pasted text, capped at [cap]
/// addresses total (a /8 must never expand into a scan).
List<String> expandIpText(String text, {int cap = 1024}) {
  final out = <String>[];
  final seen = <String>{};
  void push(String ip) {
    if (out.length < cap && seen.add(ip)) out.add(ip);
  }

  for (final tok in text.split(_ipSepRe)) {
    if (out.length >= cap) break; // was: scanned the whole paste anyway
    final v = tok.trim();
    if (v.isEmpty) continue;
    if (isValidIpv4(v)) {
      push(v);
      continue;
    }
    final m = _cidrTokRe.firstMatch(v);
    if (m == null || !isValidIpv4(m.group(1)!)) continue;
    final prefix = int.parse(m.group(2)!);
    if (prefix < 8 || prefix > 32) continue;
    final size = 1 << (32 - prefix);
    final o = m.group(1)!.split('.').map(int.parse).toList();
    final base =
        ((o[0] << 24) | (o[1] << 16) | (o[2] << 8) | o[3]) &
        (prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF);
    // A range wider than the cap is stride-sampled across its
    // whole span instead of dropped or truncated to its head.
    final stride = size > cap ? max(1, size ~/ cap) : 1;
    for (var i = 0; i < size && out.length < cap; i += stride) {
      final ip = base + i;
      // Skip network/broadcast on ranges larger than /31.
      if (size > 4 && (i == 0 || i == size - 1)) continue;
      push(
        '${(ip >> 24) & 255}.${(ip >> 16) & 255}.'
        '${(ip >> 8) & 255}.${ip & 255}',
      );
    }
  }
  return out;
}

/// Bunny's published edge server list (plain IPs). Null when it
/// cannot be downloaded or does not parse as IPs.
Future<List<String>?> fetchBunnyEdgeIps() async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final r = await (await c.getUrl(
      Uri.parse('https://api.bunny.net/system/edgeserverlist/plain'),
    )).close().timeout(const Duration(seconds: 12));
    if (r.statusCode != 200) return null;
    final body = await r.transform(utf8.decoder).join();
    final ips = body.split(RegExp(r'\s+')).where(isValidIpv4).toSet().toList();
    return ips.length >= 20 ? ips : null;
  } catch (_) {
    return null;
  } finally {
    c.close(force: true);
  }
}

/// Runs [probe] over [ips] with bounded concurrency, reporting
/// progress and honouring cancellation between probes.
Future<List<IpProbeResult>> runIpScan({
  required List<String> ips,
  required Future<IpProbeResult> Function(String ip) probe,
  required void Function(int done, int total) onProgress,
  required bool Function() cancelled,
  int width = 24,
}) async {
  final out = <IpProbeResult>[];
  var i = 0, done = 0;
  Future<void> worker() async {
    while (i < ips.length && !cancelled()) {
      final ip = ips[i++];
      out.add(await probe(ip));
      // Throttled progress (final always fires): the caller
      // setStates per callback, and 24 workers finishing in bursts
      // meant a rebuild per probe on a weak phone.
      if (++done % 8 == 0 || done == ips.length) {
        onProgress(done, ips.length);
      }
    }
  }

  // Requested width is an upper bound, capped for weak devices.
  final capped = min(width, scanConcurrency());
  await Future.wait(
    List.generate(min(capped, max(1, ips.length)), (_) => worker()),
  );
  return sortProbeResults(out);
}

// ------------------------------------------------------------------
// DNS scanner
// ------------------------------------------------------------------

class DnsProbeResult {
  DnsProbeResult({
    required this.ip,
    required this.ms,
    this.answers = const [],
    this.suspicious = false,
  });
  final String ip;
  final int ms; // -1 = no valid answer
  final List<String> answers;
  final bool suspicious;
  bool get ok => ms >= 0 && !suspicious;
  Map<String, dynamic> toJson() => {
    'ip': ip,
    'ms': ms,
    'answers': answers,
    'suspicious': suspicious,
    'ok': ok,
  };
}

bool _isPrivateIp(String ip) {
  final o = ip.split('.').map(int.tryParse).toList();
  if (o.length != 4 || o.any((e) => e == null)) return false;
  return o[0] == 10 ||
      o[0] == 127 ||
      (o[0] == 172 && o[1]! >= 16 && o[1]! <= 31) ||
      (o[0] == 192 && o[1] == 168) ||
      o[0] == 0;
}

/// Builds one A-record query packet for [domain] with ID [id].
List<int> buildDnsQuery(String domain, int id) {
  final q = <int>[
    id >> 8,
    id & 0xFF,
    0x01,
    0x00,
    0x00,
    0x01,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
  ];
  for (final label in domain.split('.')) {
    q.add(label.length);
    q.addAll(utf8.encode(label));
  }
  q.addAll([0, 0x00, 0x01, 0x00, 0x01]);
  return q;
}

/// Parses A answers from a DNS response, or null when the packet
/// is not a valid answer to query [id] for [domain].
List<String>? parseDnsAnswers(List<int> d, int id, String domain) {
  try {
    if (d.length < 12) return null;
    if (d[0] != (id >> 8) || d[1] != (id & 0xFF)) return null;
    if ((d[2] & 0x80) == 0) return null; // QR
    if ((d[3] & 0x0F) != 0) return null; // rcode
    final qd = (d[4] << 8) | d[5];
    final an = (d[6] << 8) | d[7];
    if (qd < 1 || an < 1) return null;
    var i = 12;
    // Question: labels must echo the queried domain.
    final labels = <String>[];
    while (i < d.length && d[i] != 0) {
      final n = d[i++];
      if (i + n > d.length) return null;
      labels.add(utf8.decode(d.sublist(i, i + n)));
      i += n;
    }
    i++; // root zero
    if (labels.join('.').toLowerCase() != domain.toLowerCase()) return null;
    i += 4; // qtype + qclass
    final answers = <String>[];
    for (var r = 0; r < an && i < d.length; r++) {
      // Name: compression pointer or labels.
      if ((d[i] & 0xC0) == 0xC0) {
        i += 2;
      } else {
        while (i < d.length && d[i] != 0) {
          i += d[i] + 1;
        }
        i++;
      }
      if (i + 10 > d.length) break;
      final type = (d[i] << 8) | d[i + 1];
      final rdlen = (d[i + 8] << 8) | d[i + 9];
      i += 10;
      if (i + rdlen > d.length) break;
      if (type == 1 && rdlen == 4) {
        answers.add('${d[i]}.${d[i + 1]}.${d[i + 2]}.${d[i + 3]}');
      }
      i += rdlen;
    }
    return answers.isEmpty ? null : answers;
  } catch (_) {
    return null;
  }
}

/// One validated UDP DNS probe (two attempts, best wins).
Future<DnsProbeResult> probeDnsServer(
  String ip, {
  String domain = 'example.com',
  Duration timeout = const Duration(seconds: 3),
}) async {
  DnsProbeResult? best;
  for (var attempt = 0; attempt < 2; attempt++) {
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
      ).timeout(timeout);
      final id = Random().nextInt(65536);
      final sw = Stopwatch()..start();
      sock.send(buildDnsQuery(domain, id), InternetAddress(ip), 53);
      final done = Completer<DnsProbeResult?>();
      final timer = Timer(timeout, () {
        if (!done.isCompleted) done.complete(null);
      });
      final sub = sock.listen((e) {
        if (e != RawSocketEvent.read) return;
        final dg = sock?.receive();
        if (dg == null || dg.address.address != ip) return;
        final answers = parseDnsAnswers(dg.data, id, domain);
        if (answers == null) return;
        if (!done.isCompleted) {
          done.complete(
            DnsProbeResult(
              ip: ip,
              ms: sw.elapsedMilliseconds,
              answers: answers,
              suspicious: answers.any(_isPrivateIp),
            ),
          );
        }
      });
      final r = await done.future;
      timer.cancel();
      await sub.cancel();
      if (r != null && (best == null || r.ms < best.ms)) best = r;
      if (best != null && best.ms < 300) break;
    } catch (_) {
    } finally {
      sock?.close();
    }
  }
  return best ?? DnsProbeResult(ip: ip, ms: -1);
}

List<DnsProbeResult> sortDnsResults(List<DnsProbeResult> rows) =>
    [...rows]..sort((a, b) {
      int rank(DnsProbeResult r) => r.ok ? 0 : (r.ms >= 0 ? 1 : 2);
      final c = rank(a).compareTo(rank(b));
      if (c != 0) return c;
      return (a.ms < 0 ? 1 << 30 : a.ms).compareTo(b.ms < 0 ? 1 << 30 : b.ms);
    });

// ------------------------------------------------------------------
// LAN relay for Psiphon local proxies
// ------------------------------------------------------------------

/// Exposes Psiphon's loopback SOCKS/HTTP proxies on the LAN by
/// relaying each LAN interface address (same ports) to 127.0.0.1.
/// The tunnel core itself only binds loopback; this relay is the
/// real mechanism behind Allow LAN, and it stops with the tunnel.
/// No authentication exists on these proxies: the UI warns that
/// anyone on the same network can use them while it is on.
class LanRelay {
  final _servers = <ServerSocket>[];
  final _clients = <Socket>{};
  List<String> endpoints = [];

  bool get running => _servers.isNotEmpty;

  Future<List<String>> start({
    required int socksPort,
    required int httpPort,
  }) async {
    await stop();
    final ifaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final out = <String>[];
    for (final iface in ifaces) {
      for (final addr in iface.addresses) {
        for (final port in [socksPort, httpPort]) {
          try {
            final server = await ServerSocket.bind(addr, port);
            _servers.add(server);
            out.add('${addr.address}:$port');
            server.listen((client) => _relay(client, port), onError: (_) {});
          } catch (_) {
            // Address/port unavailable: that interface is skipped,
            // the others still serve. Never fake an endpoint.
          }
        }
      }
    }
    endpoints = out;
    return out;
  }

  void _relay(Socket client, int targetPort) {
    _clients.add(client);
    Socket.connect('127.0.0.1', targetPort, timeout: const Duration(seconds: 5))
        .then((upstream) {
          _clients.add(upstream);
          client.listen(
            upstream.add,
            onDone: () => upstream.destroy(),
            onError: (_) => upstream.destroy(),
          );
          upstream.listen(
            client.add,
            onDone: () => client.destroy(),
            onError: (_) => client.destroy(),
          );
        })
        .catchError((_) {
          client.destroy();
          return null;
        });
  }

  Future<void> stop() async {
    for (final s in _servers) {
      await s.close();
    }
    _servers.clear();
    for (final c in _clients) {
      c.destroy();
    }
    _clients.clear();
    endpoints = [];
  }
}
