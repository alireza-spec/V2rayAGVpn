import 'dart:convert';

import 'warp.dart' show WarpOptions, validWarpRange;

/// Build a two-hop Xray config: traffic enters [entryJson]'s
/// outbound first, then [exitJson]'s outbound dials through it
/// via streamSettings.sockopt.dialerProxy. Returns null when
/// either config has no chainable outbound.
///
/// WARP chaining (WARP Settings: before/after config) rides
/// this: warp-before = entry WARP, exit config (the config
/// dials through WARP); warp-after = entry config, exit WARP
/// (WARP dials through the config, the shape Xray documents
/// for WireGuard/MASQUE chain proxying).
String? buildChainConfig(String entryJson, String exitJson) {
  try {
    final entry = jsonDecode(entryJson);
    final exit = jsonDecode(exitJson);
    if (entry is! Map || exit is! Map) return null;
    Map? mainOut(Map cfg) {
      final outs = cfg['outbounds'];
      if (outs is! List) return null;
      for (final o in outs) {
        if (o is Map &&
            !['freedom', 'blackhole', 'dns'].contains('${o['protocol']}')) {
          return o;
        }
      }
      return null;
    }

    final entryOut = mainOut(entry);
    final exitOut = mainOut(exit);
    if (entryOut == null || exitOut == null) return null;
    // Deep copies: the shallow copies used before shared nested
    // streamSettings/settings maps with the source configs, so
    // retagging or dialerProxy injection could leak back into a
    // candidate that is also tried unchained.
    Map<String, dynamic> deep(Map o) =>
        jsonDecode(jsonEncode(o)) as Map<String, dynamic>;
    final e = deep(entryOut)..['tag'] = 'chain-entry';
    final x = deep(exitOut)..['tag'] = 'proxy';
    final ss = Map<String, dynamic>.from((x['streamSettings'] as Map?) ?? {});
    final sockopt = Map<String, dynamic>.from((ss['sockopt'] as Map?) ?? {});
    sockopt['dialerProxy'] = 'chain-entry';
    ss['sockopt'] = sockopt;
    x['streamSettings'] = ss;
    final cfg = Map<String, dynamic>.from(exit);
    cfg['outbounds'] = [
      x,
      e,
      {'tag': 'direct', 'protocol': 'freedom'},
      {'tag': 'block', 'protocol': 'blackhole'},
    ];
    cfg.remove('routing');
    return jsonEncode(cfg);
  } catch (_) {
    return null;
  }
}

/// Applies the WARP Settings fragment tuning to a config's main
/// outbound: finalmask TLS-hello fragment (packets/length/
/// interval/batch=maxSplit), mux, and fake-host SNI override.
/// Only TLS outbounds can fragment/fake-host; mux applies to
/// any TCP-ish proxy outbound. WireGuard itself has no TLS
/// hello, so for WARP-only the same fields ride the MASQUE H2
/// candidate (see masqueConfigJson) — never faked on WG.
/// Returns the input unchanged when tuning is off or the
/// config cannot be read.
String applyWarpFragment(String cfgJson, WarpOptions o) {
  if (!o.fragEnabled) return cfgJson;
  try {
    final cfg = jsonDecode(cfgJson);
    if (cfg is! Map<String, dynamic>) return cfgJson;
    final outs = cfg['outbounds'];
    if (outs is! List) return cfgJson;
    for (final out in outs) {
      if (out is! Map<String, dynamic>) continue;
      final proto = '${out['protocol']}';
      if (const {'freedom', 'blackhole', 'dns'}.contains(proto)) continue;
      // Mux: never on WireGuard, and the MASQUE outbound does
      // not support Mux at all (Xray docs).
      if (o.fragMux && proto != 'wireguard' && proto != 'masque') {
        out['mux'] = {'enabled': true, 'concurrency': 8};
      }
      final ss = Map<String, dynamic>.from(
        (out['streamSettings'] as Map?) ?? {},
      );
      if (ss['security'] == 'tls' || ss['security'] == 'reality') {
        final fm = Map<String, dynamic>.from((ss['finalmask'] as Map?) ?? {});
        final tcp = (fm['tcp'] as List?) ?? [];
        if (!tcp.any((m) => m is Map && m['type'] == 'fragment')) {
          fm['tcp'] = [
            ...tcp,
            {
              'type': 'fragment',
              'settings': {
                'packets': o.fragPackets.isEmpty ? 'tlshello' : o.fragPackets,
                'lengths': [
                  validWarpRange(o.fragLength, max: 1400)
                      ? o.fragLength.trim()
                      : '10-20',
                ],
                'delays': [
                  validWarpRange(o.fragInterval, max: 1000)
                      ? o.fragInterval.trim()
                      : '10-20',
                ],
                'maxSplit': validWarpRange(o.fragBatch, max: 64)
                    ? o.fragBatch.trim()
                    : '3-6',
              },
            },
          ];
          ss['finalmask'] = fm;
        }
        final fakeHost = o.fragFakeHost.trim();
        if (fakeHost.isNotEmpty && ss['security'] == 'tls') {
          final tls = Map<String, dynamic>.from(
            (ss['tlsSettings'] as Map?) ?? {},
          );
          tls['serverName'] = fakeHost;
          ss['tlsSettings'] = tls;
        }
        out['streamSettings'] = ss;
      }
      break; // main outbound only
    }
    return jsonEncode(cfg);
  } catch (_) {
    return cfgJson;
  }
}
