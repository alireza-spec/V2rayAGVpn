import 'dart:async';
import 'dart:convert';

import 'package:flutter_vless/flutter_vless.dart';

import 'vpn_core.dart';

/// Adapter for the flutter_vless plugin. Method names follow the
/// flutter_v2ray family of plugins. If your installed version differs,
/// this is the ONLY file to adjust.
class FlutterVlessCore implements VpnCore {
  final _ctrl = StreamController<CoreStatus>.broadcast();
  late final FlutterVless _v = FlutterVless(onStatusChanged: (s) {
    _ctrl.add(CoreStatus(
      durationSec: _secs('${s.duration}'),
      upSpeed: s.uploadSpeed,
      downSpeed: s.downloadSpeed,
      upTotal: s.upload,
      downTotal: s.download,
      state: '${s.state}',
    ));
  });

  static int _secs(String d) {
    final p = d.split(':').map((e) => int.tryParse(e) ?? 0).toList();
    return p.length == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : (int.tryParse(d) ?? 0);
  }

  String _err = '';

  @override
  String get lastError => _err;

  @override
  Stream<CoreStatus> get status => _ctrl.stream;

  @override
  Future<void> init() => _v.initializeVless(
        notificationIconResourceType: 'drawable',
        notificationIconResourceName: 'ic_stat_v2rayag',
        providerBundleIdentifier: '',
        groupIdentifier: '',
      );

  @override
  Future<bool> requestPermission() async => await _v.requestPermission();

  @override
  ParsedConfig? parse(String link) {
    try {
      final u = FlutterVless.parseFromURL(link);
      return ParsedConfig(u.remark, _injectLinkParams(link, u.getFullConfiguration()));
    } catch (_) {
      return null;
    }
  }

  /// Panels emit ech=/cs=/fm= share-link params the plugin parser
  /// drops; inject them into the generated config so SNI hiding,
  /// cipher suites and server finalmask survive.
  String _injectLinkParams(String link, String cfg) {
    try {
      final q = Uri.parse(link).queryParameters;
      final ech = q['ech'] ?? q['echConfigList'];
      final cs = q['cs'] ?? q['cipherSuites'];
      final fm = q['fm'] ?? q['finalmask'];
      if (ech == null && cs == null && fm == null) return cfg;
      final j = jsonDecode(cfg) as Map<String, dynamic>;
      for (final o in (j['outbounds'] as List? ?? [])) {
        if (o is! Map) continue;
        final ss = (o['streamSettings'] as Map?)?.cast<String, dynamic>();
        if (ss == null) continue;
        final tls = (ss['tlsSettings'] as Map?)?.cast<String, dynamic>();
        if (tls != null && ss['security'] == 'tls') {
          if (ech != null && ech.isNotEmpty) tls['echConfigList'] = ech;
          if (cs != null && cs.isNotEmpty) tls['cipherSuites'] = cs;
          ss['tlsSettings'] = tls;
        }
        if (fm != null && fm.isNotEmpty) {
          final decoded = jsonDecode(fm);
          if (decoded is Map) ss['finalmask'] = decoded;
        }
        o['streamSettings'] = ss;
      }
      return jsonEncode(j);
    } catch (_) {
      return cfg;
    }
  }

  // Native delay executor is single-threaded: serialize Dart-side
  // so prewarm/manual/connect ranking can never queue false timeouts.
  Future<void> _delayChain = Future.value();

  @override
  Future<int> delay(String config, String url, Duration timeout) {
    final run = _delayChain.then((_) => _delayOnce(config, url, timeout));
    _delayChain = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<int> _delayOnce(String config, String url, Duration timeout) async {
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
  Future<int> connectedDelay() async {
    try {
      return await _v.getConnectedServerDelay();
    } catch (e) {
      _err = '$e';
      return -1;
    }
  }

  @override
  Future<void> start(String remark, String config, {List<String>? blockedApps, bool proxyOnly = false}) async {
    await _v.startVless(
      remark: remark,
      config: config,
      blockedApps: (blockedApps == null || blockedApps.isEmpty) ? null : blockedApps,
      proxyOnly: proxyOnly,
      notificationDisconnectButtonName: 'Disconnect',
    );
  }

  @override
  Future<void> stop() async => _v.stopVless();
}
