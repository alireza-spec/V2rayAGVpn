import 'dart:async';
import 'dart:convert';

import 'package:flutter_vless/flutter_vless.dart';

import 'delay_test.dart';
import 'native.dart';
import 'vpn_core.dart';

/// This app's own package. In Psiphon VPN mode it MUST be in
/// blockedApps (the plugin turns that into
/// VpnService.Builder.addDisallowedApplication): Psiphon's
/// tunnel-core sockets live in this process, so excluding the
/// package is what keeps its dials on the physical network
/// instead of looping into the TUN it feeds. Verified against
/// flutter_vless 1.1.6 / flutter_vless_android 1.1.7 source:
/// Dart `blockedApps` -> method-channel `blocked_apps` ->
/// XrayConfig.BLOCKED_APPS -> addDisallowedApplication per entry.
/// The field name was already correct; the guarantee now lives
/// here too, so no caller can silently drop the exclusion.
const kOwnPackage = 'com.v2rayag.v2rayag';

const _endpointProtocols = {
  'socks',
  'http',
  'vless',
  'vmess',
  'trojan',
  'shadowsocks',
  'hysteria',
  'wireguard',
};

bool _isLoopback(Object? a) =>
    a == '127.0.0.1' || a == '::1' || a == 'localhost';

/// True only for the whole-device Psiphon shape: the single
/// endpoint outbound is a SOCKS proxy on loopback (Psiphon's
/// local listener). Combo mode (a V2Ray outbound chained
/// through Psiphon) has two endpoint outbounds and is NOT
/// matched, so its DNS/routing semantics stay untouched.
bool isPsiphonSocksVpnConfig(String config) =>
    _psiphonSocksOutbound(config) != null;

Map<String, dynamic>? _psiphonSocksOutbound(String config) {
  try {
    final j = jsonDecode(config);
    if (j is! Map) return null;
    final outbounds = (j['outbounds'] as List? ?? [])
        .whereType<Map>()
        .map((o) => o.cast<String, dynamic>())
        .toList();
    final endpoints = outbounds
        .where((o) => _endpointProtocols.contains('${o['protocol']}'))
        .toList();
    if (endpoints.length != 1) return null;
    final o = endpoints.single;
    if (o['protocol'] != 'socks') return null;
    final servers = ((o['settings'] as Map?)?['servers'] as List? ?? [])
        .whereType<Map>()
        .toList();
    if (servers.isEmpty || !_isLoopback(servers.first['address'])) {
      return null;
    }
    return o;
  } catch (_) {
    return null;
  }
}

/// blockedApps for a Psiphon VPN start: caller's list plus this
/// app's own package, deduplicated, order preserved.
List<String> psiphonBlockedApps(List<String>? blockedApps) {
  final out = <String>[];
  for (final a in [...?blockedApps, kOwnPackage]) {
    if (a.isNotEmpty && !out.contains(a)) out.add(a);
  }
  return out;
}

/// Hardens the store-built Psiphon SOCKS config before it
/// reaches the plugin. Returns null when [config] is not the
/// Psiphon shape (caller then passes it through unchanged).
///
/// What was wrong with the raw shape (phone log 2026-12-22):
/// the catch-all rule sent `tcp,udp` into Psiphon's SOCKS
/// listener, which carries TCP only — device DNS (UDP 53 to
/// the VPN's 8.8.8.8/1.1.1.1) and every other UDP flow went
/// into a SOCKS UDP-associate that tunnel-core rejects, so
/// they stalled instead of failing fast or resolving. Now:
/// loopback goes direct first, DNS (tcp+udp 53) goes to a
/// dns outbound that rewrites to TCP via the Psiphon SOCKS
/// outbound, remaining UDP is blackholed (fast failure,
/// browsers fall back to TCP), and only TCP reaches Psiphon.
/// Caller rules in between (ads/malicious/QUIC blocking) are
/// preserved. The plugin's proxy DNS policy (set in start)
/// additionally puts a virtual system-DNS server in the TUN
/// and relays it over TCP through the same outbound, so
/// system resolution never depends on raw UDP either.
String? hardenPsiphonSocksConfig(String config) {
  final socks = _psiphonSocksOutbound(config);
  if (socks == null) return null;
  try {
    final j = (jsonDecode(config) as Map).cast<String, dynamic>();
    final outbounds = (j['outbounds'] as List)
        .whereType<Map>()
        .map((o) => o.cast<String, dynamic>())
        .toList();
    // Stable tags the rules below (and the plugin's DNS proxy
    // policy) point at.
    final psi = outbounds.firstWhere((o) => o['protocol'] == 'socks');
    psi['tag'] = 'psiphon';
    void ensureOutbound(Map<String, dynamic> o) {
      if (!outbounds.any((x) => x['tag'] == o['tag'])) outbounds.add(o);
    }

    ensureOutbound({'protocol': 'blackhole', 'tag': 'blackhole'});
    ensureOutbound({'protocol': 'freedom', 'tag': 'direct'});
    ensureOutbound({
      'protocol': 'dns',
      'tag': 'psiphon-dns',
      'settings': {
        'rewriteNetwork': 'tcp',
        'rewriteAddress': '1.1.1.1',
        'rewritePort': 53,
        'rules': [
          {'action': 'return', 'qType': '28', 'rCode': 0},
          {'action': 'direct'},
        ],
      },
      'streamSettings': {
        'sockopt': {'dialerProxy': 'psiphon'},
      },
    });
    j['outbounds'] = outbounds;

    final routing = ((j['routing'] as Map?) ?? {}).cast<String, dynamic>();
    final kept = <Map<String, dynamic>>[];
    for (final r in (routing['rules'] as List? ?? []).whereType<Map>()) {
      final rule = r.cast<String, dynamic>();
      final ips = (rule['ip'] as List? ?? []).map((e) => '$e').toList();
      final isLoopback = ips.any((e) => e.startsWith('127.'));
      final isCatchAll =
          rule['outboundTag'] == 'psiphon' &&
          rule['domain'] == null &&
          rule['ip'] == null &&
          rule['port'] == null;
      if (isLoopback || isCatchAll) continue; // rebuilt below
      kept.add(rule);
    }
    routing['rules'] = [
      {
        'type': 'field',
        'ip': ['127.0.0.0/8', '::1/128'],
        'outboundTag': 'direct',
      },
      {
        'type': 'field',
        'port': '53',
        'network': 'tcp,udp',
        'outboundTag': 'psiphon-dns',
      },
      ...kept,
      {'type': 'field', 'network': 'udp', 'outboundTag': 'blackhole'},
      {'type': 'field', 'network': 'tcp', 'outboundTag': 'psiphon'},
    ];
    j['routing'] = routing;
    return jsonEncode(j);
  } catch (_) {
    return null;
  }
}

/// Adapter for the flutter_vless plugin. Method names follow the
/// flutter_v2ray family of plugins. If your installed version differs,
/// this is the ONLY file to adjust.
/// Plugin remark decoding mangles raw (non-percent-encoded)
/// UTF-8 fragments: 'CF中转_x' arrived as 'CF���_x' in phone
/// logs. Re-derive the remark from the link fragment as UTF-8
/// whenever the plugin's version contains replacement chars.
String repairRemark(String link, String pluginRemark) {
  if (!pluginRemark.contains('\uFFFD')) return pluginRemark;
  final hash = link.lastIndexOf('#');
  if (hash < 0 || hash + 1 >= link.length) return pluginRemark;
  var frag = link.substring(hash + 1);
  try {
    frag = Uri.decodeComponent(frag);
  } catch (_) {
    try {
      frag = utf8.decode(frag.codeUnits);
    } catch (_) {}
  }
  return frag.trim().isEmpty ? pluginRemark : frag;
}

class FlutterVlessCore extends VpnCore {
  final _ctrl = StreamController<CoreStatus>.broadcast();
  late final FlutterVless _v = FlutterVless(
    onStatusChanged: (s) {
      _ctrl.add(
        CoreStatus(
          durationSec: _secs('${s.duration}'),
          upSpeed: s.uploadSpeed,
          downSpeed: s.downloadSpeed,
          upTotal: s.upload,
          downTotal: s.download,
          state: '${s.state}',
        ),
      );
    },
  );

  static int _secs(String d) {
    final p = d.split(':').map((e) => int.tryParse(e) ?? 0).toList();
    return p.length == 3
        ? p[0] * 3600 + p[1] * 60 + p[2]
        : (int.tryParse(d) ?? 0);
  }

  String _err = '';

  @override
  String get lastError => _err;

  @override
  Stream<CoreStatus> get status => _ctrl.stream;

  /// Status-bar icon the plugin resolves by name at startVless
  /// time (APPLICATION_ICON = getIdentifier(name, type, pkg);
  /// 0 falls back to the generic ic_dialog_info "i"). The
  /// resource is the density PNG set in res/drawable-*/ —
  /// deliberately no same-named vector — referenced from the
  /// manifest meta-data and kept by res/raw/keep.xml.
  static const notificationIconResourceType = 'drawable';
  static const notificationIconResourceName = 'ic_stat_v2rayag';

  @override
  Future<void> init() async {
    // initializeVless must land before startVless reads the
    // plugin's static icon name/type. Retry once and record
    // the failure in lastError instead of swallowing it: a
    // silently failed init is exactly how the generic "i"
    // reached the status bar with no log line to explain it.
    Object? failure;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await _v.initializeVless(
          notificationIconResourceType: notificationIconResourceType,
          notificationIconResourceName: notificationIconResourceName,
          providerBundleIdentifier: '',
          groupIdentifier: '',
        );
        return;
      } catch (e) {
        failure = e;
      }
    }
    _err =
        'initializeVless failed (notification icon may be generic): $failure';
    throw StateError(_err);
  }

  @override
  Future<bool> requestPermission() async => await _v.requestPermission();

  @override
  ParsedConfig? parse(String link) {
    try {
      final u = FlutterVless.parseFromURL(link);
      return ParsedConfig(
        repairRemark(link, u.remark),
        _injectLinkParams(link, u.getFullConfiguration()),
      );
    } catch (_) {
      return null;
    }
  }

  /// Panels emit ech=/cs=/fm= share-link params the plugin parser
  /// drops; inject them into the generated config so SNI hiding,
  /// cipher suites and server finalmask survive.
  String _injectLinkParams(String link, String cfg) {
    try {
      var q = <String, String>{};
      try {
        q = Uri.parse(link).queryParameters;
      } catch (_) {}
      // VMess links are base64 JSON with no query string: ech/cs/fm
      // live inside the JSON and were silently dropped before.
      if (link.startsWith('vmess://')) {
        try {
          var b = link.substring(8).split('#').first.trim();
          b = b.padRight((b.length + 3) ~/ 4 * 4, '=');
          final j = jsonDecode(utf8.decode(base64.decode(b)));
          if (j is Map) {
            for (final k in [
              'ech',
              'echConfigList',
              'cs',
              'cipherSuites',
              'fm',
              'finalmask',
            ]) {
              final v = j[k];
              if (v != null && '$v'.isNotEmpty)
                q[k] = v is String ? v : jsonEncode(v);
            }
          }
        } catch (_) {}
      }
      final ech = q['ech'] ?? q['echConfigList'];
      final cs = q['cs'] ?? q['cipherSuites'];
      final fm = q['fm'] ?? q['finalmask'];
      if (ech == null && cs == null && fm == null) return cfg;
      final j = jsonDecode(cfg) as Map<String, dynamic>;
      for (final o in (j['outbounds'] as List? ?? [])) {
        if (o is! Map) continue;
        final proto = '${o['protocol']}';
        if (proto == 'freedom' || proto == 'blackhole' || proto == 'dns')
          continue;
        final ss = (o['streamSettings'] as Map?)?.cast<String, dynamic>();
        if (ss == null) continue;
        if (ss['security'] == 'tls') {
          final tls =
              (ss['tlsSettings'] as Map?)?.cast<String, dynamic>() ??
              <String, dynamic>{};
          if (ech != null && ech.isNotEmpty && tls['echConfigList'] == null)
            tls['echConfigList'] = ech;
          if (cs != null && cs.isNotEmpty && tls['cipherSuites'] == null)
            tls['cipherSuites'] = cs;
          ss['tlsSettings'] = tls;
        }
        if (fm != null && fm.isNotEmpty && ss['finalmask'] == null) {
          try {
            final decoded = jsonDecode(fm);
            if (decoded is Map) ss['finalmask'] = decoded;
          } catch (_) {} // bad fm must not kill valid ech/cs
        }
        o['streamSettings'] = ss;
      }
      return jsonEncode(j);
    } catch (_) {
      return cfg;
    }
  }

  // Native delay cores are separate processes on free ports:
  // safe in parallel. Cap at 4 for the weak phone instead of
  // the old full serialization that made every test queue.
  int _delayActive = 0;
  final _delayWaiters = <Completer<void>>[];

  @override
  Future<int> delay(
    String config,
    String url,
    Duration timeout, {
    int samples = kDelaySamples,
    bool forceUrl = false,
  }) async {
    while (_delayActive >= 4) {
      final w = Completer<void>();
      _delayWaiters.add(w);
      await w.future;
    }
    _delayActive++;
    try {
      return await _delayOnce(config, url, timeout, samples, forceUrl);
    } finally {
      _delayActive--;
      if (_delayWaiters.isNotEmpty) _delayWaiters.removeAt(0).complete();
    }
  }

  Future<int> _delayOnce(
    String config,
    String url,
    Duration timeout,
    int samples,
    bool forceUrl,
  ) async {
    final type = forceUrl ? 'url' : delayTestType;
    if (type == 'tcp' || type == 'icmp') {
      final ep = endpointFromConfigJson(config);
      if (ep == null) {
        _err = 'no server endpoint in config';
        return -1;
      }
      final ms = type == 'tcp'
          ? await tcpDelay(ep, timeout, samples: samples, warm: delayWarm)
          : await icmpDelay(ep, timeout, samples: samples);
      if (ms == -2) _err = 'delay test timed out (unknown)';
      return ms;
    }
    // Own throwaway-core measurement first (see Native.realDelay):
    // bounded, cancellable by deadline, never queues behind an
    // abandoned job, and never disturbs a live session (own UID
    // is excluded from the TUN; disconnected it dials direct).
    final own = await Native.realDelay(
      config,
      url,
      timeout,
      samples: samples,
      warm: delayWarm,
    );
    if (own != null) {
      if (own == -2) _err = 'delay test timed out (unknown)';
      return own;
    }
    try {
      return await _v.getServerDelay(config: config, url: url).timeout(timeout);
    } on TimeoutException {
      // v10.1.13: a Dart-side timeout does not cancel the native
      // delay job (single-thread executor, up to 20 measure
      // retries). It proves nothing about the config, so callers
      // get -2 (unknown) and must not mark traffic failure.
      _err = 'delay test timed out (unknown)';
      return -2;
    } catch (e) {
      _err = '$e';
      return -1;
    }
  }

  @override
  Future<int> connectedDelay({String url = 'http://cp.cloudflare.com/'}) async {
    try {
      return await _v.getConnectedServerDelay(url: url);
    } catch (e) {
      _err = '$e';
      return -1;
    }
  }

  @override
  Future<void> start(
    String remark,
    String config, {
    List<String>? blockedApps,
    bool proxyOnly = false,
  }) async {
    // Whole-device Psiphon (SOCKS outbound to Psiphon's local
    // listener, VPN mode): harden routing/DNS, guarantee the
    // own-package exclusion, and use the plugin's proxy DNS
    // policy so the TUN's system DNS is relayed over TCP
    // through Psiphon instead of raw UDP into a TCP-only
    // SOCKS listener. Every other config (normal V2Ray, combo
    // chained through Psiphon, proxy-only) is unchanged.
    // Re-assert the notification icon on every start: the plugin
    // keeps it in a static set by initializeVless, which is lost
    // on process restart / init race and fell back to the generic
    // 'i' icon on the phone. initializeVless is idempotent.
    try {
      await init();
    } catch (_) {
      // Connectivity over icon: start anyway, but lastError
      // now names the init failure instead of hiding it.
    }
    final hardened = proxyOnly ? null : hardenPsiphonSocksConfig(config);
    if (hardened != null) {
      await _v.startVless(
        remark: remark,
        config: hardened,
        blockedApps: psiphonBlockedApps(blockedApps),
        proxyOnly: false,
        androidDnsPolicy: AndroidDnsPolicy.proxy,
        androidDnsProxyOutboundTag: 'psiphon',
        notificationDisconnectButtonName: 'Disconnect',
      );
      return;
    }
    await _v.startVless(
      remark: remark,
      config: config,
      blockedApps: (blockedApps == null || blockedApps.isEmpty)
          ? null
          : blockedApps,
      proxyOnly: proxyOnly,
      notificationDisconnectButtonName: 'Disconnect',
    );
  }

  @override
  Future<void> stop() async => _v.stopVless();
}
