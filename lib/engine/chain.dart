import 'dart:convert';

/// Build a two-hop Xray config: traffic enters [entryJson]'s
/// outbound first, then [exitJson]'s outbound dials through it
/// via streamSettings.sockopt.dialerProxy. Returns null when
/// either config has no chainable outbound.
String? buildChainConfig(String entryJson, String exitJson) {
  try {
    final entry = jsonDecode(entryJson);
    final exit = jsonDecode(exitJson);
    if (entry is! Map || exit is! Map) return null;
    Map? mainOut(Map cfg) {
      final outs = cfg['outbounds'];
      if (outs is! List) return null;
      for (final o in outs) {
        if (o is Map && !['freedom', 'blackhole', 'dns'].contains('${o['protocol']}')) return o;
      }
      return null;
    }

    final entryOut = mainOut(entry);
    final exitOut = mainOut(exit);
    if (entryOut == null || exitOut == null) return null;
    final e = Map<String, dynamic>.from(entryOut)..['tag'] = 'chain-entry';
    final x = Map<String, dynamic>.from(exitOut)..['tag'] = 'proxy';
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
