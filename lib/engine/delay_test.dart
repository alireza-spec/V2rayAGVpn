import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Real-delay test settings (Settings → Real delay), the shape
/// proven by the reference client the user screenshot: test
/// type, test URL, per-request timeout, cold/warm. Defaults are
/// the best-known: URL test through the tunnel to the captive
/// endpoint, 8 s per request, cold (every sample pays the full
/// connection), three samples, median shown.
const kDefaultDelayTestUrl = 'http://captive.apple.com/hotspot-detect.html';
const kDelayTestTypes = {'url', 'tcp', 'icmp'};
const kDelaySamples = 3;

String sanitizeDelayTestType(Object? v) =>
    kDelayTestTypes.contains(v) ? '$v' : 'url';

int sanitizeDelayTimeoutSec(Object? v) {
  final n = v is num ? v.toInt() : int.tryParse('$v') ?? 8;
  return n.clamp(2, 30);
}

/// Median of the successful samples — honest against one lucky
/// or one stalled sample, unlike best/average. Null when no
/// sample succeeded.
int? medianOfSamples(List<int> samples) {
  final ok = samples.where((m) => m > 0).toList()..sort();
  if (ok.isEmpty) return null;
  final mid = ok.length ~/ 2;
  if (ok.length.isOdd) return ok[mid];
  return ((ok[mid - 1] + ok[mid]) / 2).round();
}

/// Parse `time=12.3 ms` values out of ping output.
List<int> parsePingTimes(String out) => [
  for (final m in RegExp(r'time[=<]([0-9.]+)\s*ms').allMatches(out))
    (double.tryParse(m.group(1)!) ?? 0).round().clamp(1, 1 << 30),
];

class DelayEndpoint {
  final String host;
  final int port;
  const DelayEndpoint(this.host, this.port);
}

/// Server endpoint of the first proxy outbound in a core config
/// JSON — what TCP/ICMP tests measure. Handles the outbound
/// shapes this app generates (vnext/servers/peers/address).
DelayEndpoint? endpointFromConfigJson(String config) {
  try {
    final j = jsonDecode(config);
    if (j is! Map) return null;
    const proxy = {
      'vless',
      'vmess',
      'trojan',
      'shadowsocks',
      'socks',
      'http',
      'hysteria',
      'wireguard',
      'tuic',
    };
    for (final o in (j['outbounds'] as List? ?? []).whereType<Map>()) {
      if (!proxy.contains('${o['protocol']}')) continue;
      final s = o['settings'];
      if (s is! Map) continue;
      for (final key in ['vnext', 'servers']) {
        final list = s[key];
        if (list is List && list.isNotEmpty && list.first is Map) {
          final e = list.first as Map;
          final host = '${e['address'] ?? ''}';
          final port = (e['port'] as num?)?.toInt() ?? 0;
          if (host.isNotEmpty && port > 0) return DelayEndpoint(host, port);
        }
      }
      final peers = s['peers'];
      if (peers is List && peers.isNotEmpty && peers.first is Map) {
        final ep = '${(peers.first as Map)['endpoint'] ?? ''}';
        final i = ep.lastIndexOf(':');
        if (i > 0) {
          final host = ep.substring(0, i).replaceAll(RegExp(r'[\[\]]'), '');
          final port = int.tryParse(ep.substring(i + 1)) ?? 0;
          if (host.isNotEmpty && port > 0) return DelayEndpoint(host, port);
        }
      }
      final host = '${s['address'] ?? ''}';
      final port = (s['port'] as num?)?.toInt() ?? 0;
      if (host.isNotEmpty && port > 0) return DelayEndpoint(host, port);
    }
  } catch (_) {}
  return null;
}

Future<String?> _resolve(String host, Duration timeout) async {
  if (InternetAddress.tryParse(host) != null) return host;
  try {
    final r = await InternetAddress.lookup(host).timeout(timeout);
    if (r.isEmpty) return null;
    final v4 = r.where((a) => a.type == InternetAddressType.IPv4).toList();
    return (v4.isNotEmpty ? v4.first : r.first).address;
  } catch (_) {
    return null;
  }
}

/// TCP test: connect to the server port, [samples] times.
/// Cold re-resolves and re-connects every sample; warm resolves
/// once and reuses the address (the connect itself is always
/// new — a reused TCP socket cannot measure connect time).
/// Median of successful samples; -2 when every sample timed
/// out, -1 when they failed outright.
Future<int> tcpDelay(
  DelayEndpoint ep,
  Duration timeout, {
  int samples = kDelaySamples,
  bool warm = false,
}) async {
  final results = <int>[];
  var timeouts = 0;
  String? addr = warm ? await _resolve(ep.host, timeout) : null;
  if (warm && addr == null) return -1;
  for (var i = 0; i < samples; i++) {
    final target = addr ?? await _resolve(ep.host, timeout);
    if (target == null) continue;
    final sw = Stopwatch()..start();
    try {
      final s = await Socket.connect(target, ep.port, timeout: timeout);
      results.add(sw.elapsedMilliseconds.clamp(1, 1 << 30));
      s.destroy();
    } on TimeoutException {
      timeouts++;
    } on SocketException catch (e) {
      if (e.osError?.errorCode == 110) timeouts++;
    } catch (_) {}
  }
  final median = medianOfSamples(results);
  if (median != null) return median;
  return timeouts == samples ? -2 : -1;
}

/// ICMP test: system ping, [samples] echo requests, median of
/// the replies. -2 when no reply arrived, -1 when ping itself
/// could not run (missing binary / unresolvable host).
Future<int> icmpDelay(
  DelayEndpoint ep,
  Duration timeout, {
  int samples = kDelaySamples,
}) async {
  final addr = await _resolve(ep.host, timeout);
  if (addr == null) return -1;
  final waitSec = (timeout.inMilliseconds / 1000).ceil().clamp(1, 30);
  try {
    final r = await Process.run('ping', [
      '-c',
      '$samples',
      '-W',
      '$waitSec',
      '-i',
      '0.3',
      addr,
    ]).timeout(timeout * samples + const Duration(seconds: 3));
    final times = parsePingTimes('${r.stdout}');
    final median = medianOfSamples(times);
    if (median != null) return median;
    return -2;
  } on TimeoutException {
    return -2;
  } catch (_) {
    return -1;
  }
}
