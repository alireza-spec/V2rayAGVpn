import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/pool_engine.dart'; // change to your package name

void main() {
  test('parses subscription-userinfo', () {
    final i = SubInfo.parse('u', 'upload=10; download=20; total=100; expire=2000000000');
    expect(i.used, 30);
    expect(i.remaining, 70);
    expect(i.known, true);
  });
  test('skips expired and exhausted', () {
    const now = 1700000000;
    expect(SubInfo.parse('u', 'upload=0; download=0; total=100; expire=1600000000').usableAt(now), false);
    expect(SubInfo.parse('u', 'upload=60; download=40; total=100; expire=0').usableAt(now), false);
    expect(SubInfo.parse('u', 'upload=1; download=1; total=100; expire=0').usableAt(now), true);
    expect(SubInfo.parse('u', null).usableAt(now), true);
  });
  test('reads base64 and plain subscriptions', () {
    const l = 'vless://id@h.com:443?type=ws#a\ntrojan://pw@h2.com:443#b';
    expect(extractLinks(l).length, 2);
    expect(extractLinks(base64.encode(utf8.encode(l))).length, 2);
  });
  test('chooseFrom stays near the best delay', () {
    const sub = SubInfo(url: 'u');
    final c = [100, 110, 120, 400].map((d) => Candidate('l$d', 'r', 'c', sub)..delayMs = d).toList();
    for (var i = 0; i < 50; i++) {
      expect(chooseFrom(c, Random(i)).delayMs! <= 125, true);
    }
  });
  test('withIpv6Dns adds queryStrategy, keeps servers, never breaks input', () {
    final patched = jsonDecode(withIpv6Dns('{"outbounds":[]}')) as Map<String, dynamic>;
    expect(patched['dns']['queryStrategy'], 'UseIPv6');
    // v10.1.12: default DNS is TCP remote + localhost fallback.
    expect(patched['dns']['servers'], ['tcp://1.1.1.1', 'tcp://8.8.8.8', 'localhost']);
    final kept = jsonDecode(withIpv6Dns('{"dns":{"servers":["8.8.8.8"]}}')) as Map<String, dynamic>;
    expect(kept['dns']['queryStrategy'], 'UseIPv6');
    expect(kept['dns']['servers'], ['8.8.8.8']);
    expect(withIpv6Dns('not json'), 'not json');
    expect(withIpv6Dns('[1,2]'), '[1,2]');
  });
  // v10.1.12: real-delay ranking groups — real OK first (fastest
  // first), then handshake-reachable untested, then unreached
  // untested, real-failed last. A fast handshake must not outrank
  // a proven real delay, and a failed real test sinks below
  // configs that were never real-tested.
  test('orderByRealDelay ranks by real delay, not handshake', () {
    const sub = SubInfo(url: 'u');
    Candidate c(String r, {int? hs, int? real}) =>
        Candidate('l$r', r, 'c', sub)
          ..delayMs = hs
          ..realMs = real;
    final out = orderByRealDelay([
      c('hsFastRealFail', hs: 50, real: -1),
      c('unreached'),
      c('hsOnly', hs: 80),
      c('realSlow', hs: 900, real: 700),
      c('realFast', hs: 800, real: 250),
    ]);
    expect(out.map((x) => x.remark).toList(),
        ['realFast', 'realSlow', 'hsOnly', 'unreached', 'hsFastRealFail']);
  });
  // v10.1.12: QUIC reject rule added once, only with a blackhole
  // outbound; existing rules and DNS servers are respected.
  test('tuneConfig adds QUIC reject and TCP DNS, idempotent', () {
    const cfg = '{"outbounds":[{"tag":"proxy","protocol":"vless"},'
        '{"tag":"blackhole","protocol":"blackhole"}],'
        '"routing":{"domainStrategy":"AsIs","rules":[]}}';
    final once = tuneConfig(cfg);
    final m = jsonDecode(once) as Map<String, dynamic>;
    expect(m['dns']['servers'], ['tcp://1.1.1.1', 'tcp://8.8.8.8', 'localhost']);
    final rules = m['routing']['rules'] as List;
    expect(rules.length, 1);
    expect(rules.first['network'], 'udp');
    expect(rules.first['port'], '443');
    expect(rules.first['outboundTag'], 'blackhole');
    final twice = jsonDecode(tuneConfig(once)) as Map<String, dynamic>;
    expect((twice['routing']['rules'] as List).length, 1);
    // No blackhole outbound: no rule invented.
    final noBlock = jsonDecode(tuneConfig('{"outbounds":[{"tag":"proxy"}]}')) as Map<String, dynamic>;
    expect(noBlock['routing'], isNull);
    expect(tuneConfig('not json'), 'not json');
  });

  test('tuneConfig honors DNS mode, QUIC switch and core log level', () {
    const cfg = '{"outbounds":[{"tag":"proxy","protocol":"vless"},'
        '{"tag":"blackhole","protocol":"blackhole"}],'
        '"routing":{"domainStrategy":"AsIs","rules":[]}}';
    final doh = jsonDecode(tuneConfig(cfg, dnsMode: 'doh', blockQuic: false, logLevel: 'debug')) as Map<String, dynamic>;
    expect(doh['dns']['servers'], ['https://1.1.1.1/dns-query', 'tcp://1.1.1.1', 'localhost']);
    expect((doh['routing']['rules'] as List), isEmpty);
    expect(doh['log']['loglevel'], 'debug');
    expect(dnsServersFor('cloudflare').first, 'tcp://1.1.1.1');
    expect(dnsServersFor('system'), ['localhost']);
  });
}
