import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/flutter_vless_core.dart';
import 'package:v2rayag/engine/psiphon_engine.dart';
import 'package:v2rayag/engine/psiphon_wild.dart';

/// Store-shaped whole-device Psiphon config (SOCKS outbound to
/// Psiphon's loopback listener, catch-all tcp,udp).
String storePsiphonConfig() => jsonEncode({
  'log': {'loglevel': 'warning'},
  'dns': {
    'servers': ['8.8.8.8', '1.1.1.1'],
  },
  'outbounds': [
    {
      'protocol': 'socks',
      'settings': {
        'servers': [
          {'address': '127.0.0.1', 'port': 10818},
        ],
      },
      'tag': 'psiphon',
    },
    {'protocol': 'blackhole', 'tag': 'blackhole'},
    {'protocol': 'freedom', 'tag': 'direct'},
  ],
  'routing': {
    'rules': [
      {
        'type': 'field',
        'domain': ['geosite:category-ads-all'],
        'outboundTag': 'blackhole',
      },
      {
        'type': 'field',
        'ip': ['127.0.0.0/8'],
        'outboundTag': 'direct',
      },
      {
        'type': 'field',
        'network': 'udp',
        'port': '443',
        'outboundTag': 'blackhole',
      },
      {'type': 'field', 'outboundTag': 'psiphon', 'network': 'tcp,udp'},
    ],
  },
});

void main() {
  group('Psiphon SOCKS VPN config hardening', () {
    test('detects only the whole-device Psiphon shape', () {
      expect(isPsiphonSocksVpnConfig(storePsiphonConfig()), isTrue);
      // Normal V2Ray config: untouched.
      expect(
        isPsiphonSocksVpnConfig(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'vless',
                'settings': {
                  'vnext': [
                    {'address': 'example.com', 'port': 443},
                  ],
                },
                'tag': 'proxy',
              },
            ],
          }),
        ),
        isFalse,
      );
      // Combo mode: V2Ray outbound chained through Psiphon
      // (two endpoint outbounds) must not be rewritten.
      final combo = jsonDecode(storePsiphonConfig()) as Map;
      (combo['outbounds'] as List).insert(0, {
        'protocol': 'vless',
        'settings': {
          'vnext': [
            {'address': 'example.com', 'port': 443},
          ],
        },
        'tag': 'proxy',
      });
      expect(isPsiphonSocksVpnConfig(jsonEncode(combo)), isFalse);
      expect(hardenPsiphonSocksConfig(jsonEncode(combo)), isNull);
      expect(hardenPsiphonSocksConfig('not json'), isNull);
    });

    test('loopback first, DNS over TCP, UDP never reaches Psiphon', () {
      final hardened = hardenPsiphonSocksConfig(storePsiphonConfig())!;
      final j = jsonDecode(hardened) as Map<String, dynamic>;
      final rules = (j['routing']['rules'] as List).cast<Map>();
      // Loopback direct is the first rule.
      expect(rules.first['outboundTag'], 'direct');
      expect(rules.first['ip'], contains('127.0.0.0/8'));
      // DNS rule before the UDP blackhole.
      final dnsIdx = rules.indexWhere((r) => r['outboundTag'] == 'psiphon-dns');
      final udpIdx = rules.indexWhere(
        (r) => r['network'] == 'udp' && r['port'] == null,
      );
      expect(dnsIdx, greaterThan(0));
      expect(rules[dnsIdx]['port'], '53');
      expect(udpIdx, greaterThan(dnsIdx));
      expect(rules[udpIdx]['outboundTag'], 'blackhole');
      // Caller blocking rules survive.
      expect(
        rules.any((r) => '${r['domain']}'.contains('category-ads')),
        isTrue,
      );
      // Only TCP reaches the Psiphon SOCKS outbound, last.
      final psiRules = rules.where((r) => r['outboundTag'] == 'psiphon');
      expect(psiRules.length, 1);
      expect(psiRules.single['network'], 'tcp');
      expect(rules.last['outboundTag'], 'psiphon');
      // DNS outbound rewrites to TCP via the Psiphon outbound.
      final outbounds = (j['outbounds'] as List).cast<Map>();
      final dns = outbounds.singleWhere((o) => o['tag'] == 'psiphon-dns');
      expect(dns['protocol'], 'dns');
      expect(dns['settings']['rewriteNetwork'], 'tcp');
      expect(dns['streamSettings']['sockopt']['dialerProxy'], 'psiphon');
    });

    test('own package exclusion is guaranteed and deduplicated', () {
      expect(psiphonBlockedApps(null), ['com.v2rayag.v2rayag']);
      expect(psiphonBlockedApps(['ir.bank.app', 'com.v2rayag.v2rayag']), [
        'ir.bank.app',
        'com.v2rayag.v2rayag',
      ]);
    });
  });

  group('Psiphon recovery plan', () {
    test('direct family really excludes meek', () {
      expect(kPsiDirectProtocols.any((p) => p.contains('MEEK')), isFalse);
      expect(psiFamilyForProtocols(kPsiDirectProtocols)?.id, 'direct');
      expect(psiFamilyForProtocols(const []), isNull);
      expect(psiFamilyForProtocols(kPsiAllProtocols)?.id, 'all');
    });

    test('bounded, each attempt different family or region', () {
      final plan = psiRecoveryPlan(
        currentProtocols: kPsiDirectProtocols,
        currentRegion: 'US',
      );
      expect(plan.map((a) => a.key).toList(), [
        'direct|US',
        'inproxy|US',
        'direct|',
        'all|',
      ]);
      final meek = psiRecoveryPlan(
        currentProtocols: kPsiMeekProtocols,
        currentRegion: 'DE',
      );
      expect(meek.map((a) => a.key).toList(), [
        'meek|DE',
        'all|DE',
        'direct|',
        'all|',
      ]);
      // Default (all protocols, no region) still gets 4
      // distinct attempts, never more.
      final all = psiRecoveryPlan(
        currentProtocols: const [],
        currentRegion: '',
      );
      expect(all.length, 4);
      expect(all.map((a) => a.key).toSet().length, 4);
    });
  });

  group('recheck grace after network change', () {
    test('dead notice inside the re-dial grace keeps probing', () {
      // Phone log 2026-12-22: VPN up, tunnels 0, rechecks at
      // ~4s and ~8s failed while tunnel-core was re-dialing.
      expect(
        psiphonRecheckAction(
          consecutiveFails: 2,
          tunnelDeadNotice: true,
          recoveriesUsed: 0,
          maxRecoveries: 4,
          redialAgeSeconds: 8,
        ),
        PsiphonRecheckAction.keep,
      );
      expect(
        psiphonRecheckAction(
          consecutiveFails: 2,
          tunnelDeadNotice: true,
          recoveriesUsed: 0,
          maxRecoveries: 4,
          redialAgeSeconds: kPsiphonRedialGraceSeconds,
        ),
        PsiphonRecheckAction.restartTunnel,
      );
      expect(
        psiphonRecheckAction(
          consecutiveFails: 2,
          tunnelDeadNotice: true,
          recoveriesUsed: 4,
          maxRecoveries: 4,
          redialAgeSeconds: 60,
        ),
        PsiphonRecheckAction.fail,
      );
    });
  });

  group('recheck counter label', () {
    test('never prints 3/2 or 4/2 during the re-dial grace', () {
      // Phone log 2026-12-22 shape: fails 1..4, ages 3/8/13/16s.
      final labels = [
        for (final (fails, age) in [(1, 3), (2, 8), (3, 13), (4, 16)])
          psiphonRecheckLabel(
            consecutiveFails: fails,
            tunnelDeadNotice: true,
            redialAgeSeconds: age,
          ),
      ];
      expect(labels[0], contains('3s/${kPsiphonRedialGraceSeconds}s grace'));
      expect(labels[1], contains('8s/${kPsiphonRedialGraceSeconds}s grace'));
      expect(labels[2], contains('13s/${kPsiphonRedialGraceSeconds}s grace'));
      expect(labels[2], isNot(contains('3/2')));
      // Past grace the denominator is dynamic, never exceeded.
      expect(labels[3], startsWith('4/4'));
    });

    test('without a dead notice the threshold is 3', () {
      expect(
        psiphonRecheckLabel(
          consecutiveFails: 1,
          tunnelDeadNotice: false,
          redialAgeSeconds: 1 << 30,
        ),
        '1/3',
      );
      expect(
        psiphonRecheckLabel(
          consecutiveFails: 5,
          tunnelDeadNotice: false,
          redialAgeSeconds: 1 << 30,
        ),
        '5/5',
      );
    });
  });
}
