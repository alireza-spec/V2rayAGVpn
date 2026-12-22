import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/chain.dart';

void main() {
  test('chain config dials exit through entry', () {
    final entry = jsonEncode({'outbounds': [{'protocol': 'vless', 'tag': 'proxy', 'settings': {}}]});
    final exit = jsonEncode({'outbounds': [{'protocol': 'trojan', 'settings': {}}, {'protocol': 'freedom', 'tag': 'direct'}]});
    final out = buildChainConfig(entry, exit);
    expect(out, isNotNull);
    final cfg = jsonDecode(out!) as Map;
    final outs = cfg['outbounds'] as List;
    expect(outs[0]['tag'], 'proxy');
    expect(outs[0]['streamSettings']['sockopt']['dialerProxy'], 'chain-entry');
    expect(outs[1]['tag'], 'chain-entry');
    expect(outs[1]['protocol'], 'vless');
  });
  test('chain rejects freedom-only configs', () {
    final a = jsonEncode({'outbounds': [{'protocol': 'freedom'}]});
    expect(buildChainConfig(a, a), isNull);
    expect(buildChainConfig('junk', a), isNull);
  });
}
