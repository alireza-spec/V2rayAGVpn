// MODE-defect + best-defaults + status-bar-icon regression
// tests: Psiphon country pin honoured in Wild/recovery,
// meek excluded under a VPN layer, mux/UseIP/sniffing/DNS
// defaults in tuneConfig, untouched-default migration
// inputs, and the icon resource contract (PNG density set,
// no same-named vector, manifest meta-data, keep rule).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';
import 'package:v2rayag/engine/extra_settings.dart';
import 'package:v2rayag/engine/flutter_vless_core.dart';
import 'package:v2rayag/engine/pool_engine.dart';
import 'package:v2rayag/engine/psiphon_wild.dart';
import 'package:v2rayag/engine/vpn_core.dart';

class _FakeCore extends VpnCore {
  @override
  Stream<CoreStatus> get status => const Stream.empty();
  @override
  String get lastError => '';
  @override
  Future<void> init() async {}
  @override
  Future<bool> requestPermission() async => true;
  @override
  ParsedConfig? parse(String link) => null;
  @override
  Future<int> delay(
    String config,
    String url,
    Duration timeout, {
    int samples = 3,
    bool forceUrl = false,
  }) async => -1;
  @override
  Future<int> connectedDelay({
    String url = 'http://cp.cloudflare.com/',
  }) async => -1;
  @override
  Future<void> start(
    String remark,
    String config, {
    List<String>? blockedApps,
    bool proxyOnly = false,
  }) async {}
  @override
  Future<void> stop() async {}
}

void main() {
  group('Psiphon country pin + meek policy', () {
    test('Wild with a pin never leaves the pinned country', () {
      final plan = wildPlan(userRegion: 'DE');
      expect(plan, isNotEmpty);
      expect(plan.every((a) => a.region == 'DE'), isTrue);
    });

    test('Wild all-regions winner is not reused under a pin', () {
      final plan = wildPlan(
        userRegion: 'DE',
        lastWinFamily: 'direct',
        lastWinRegion: '',
      );
      expect(plan.every((a) => a.region == 'DE'), isTrue);
    });

    test('Wild under VPN layer sweeps no meek protocol', () {
      final plan = wildPlan(meekAllowed: false);
      expect(plan.any((a) => a.family.id == 'meek'), isFalse);
      for (final a in plan) {
        expect(
          a.family.protocols.any((p) => p.contains('MEEK')),
          isFalse,
          reason: a.key,
        );
      }
      // Proxy mode keeps the meek family in the sweep.
      expect(wildPlan().any((a) => a.family.id == 'meek'), isTrue);
    });

    test('recovery honours the pin and rotates only family', () {
      final plan = psiRecoveryPlan(
        currentProtocols: kPsiDirectProtocols,
        currentRegion: 'US',
        pinnedRegion: 'NL',
      );
      expect(plan.every((a) => a.region == 'NL'), isTrue);
      expect(plan.length, 4);
    });

    test('recovery under VPN layer never re-dials meek', () {
      final plan = psiRecoveryPlan(
        currentProtocols: kPsiMeekProtocols,
        currentRegion: 'DE',
        meekAllowed: false,
      );
      for (final a in plan) {
        expect(
          a.family.protocols.any((p) => p.contains('MEEK')),
          isFalse,
          reason: a.key,
        );
      }
    });
  });

  group('best safe defaults in tuneConfig', () {
    const cfg =
        '{"inbounds":[{"protocol":"socks","port":10808}],'
        '"outbounds":['
        '{"tag":"proxy","protocol":"vless","settings":{"vnext":'
        '[{"address":"h.example","port":443,"users":[{"id":"u"}]}]}},'
        '{"tag":"direct","protocol":"freedom"},'
        '{"tag":"blackhole","protocol":"blackhole"}]}';

    test('mux opt-in, sniffing + TCP DNS + UseIP', () {
      final m = jsonDecode(
        tuneConfig(cfg, ipv6: true, iranDirect: true, mux: true),
      ) as Map<String, dynamic>;
      final proxy = (m['outbounds'] as List).first as Map;
      expect(proxy['mux']['enabled'], isTrue);
      expect(proxy['mux']['concurrency'], 8);
      expect(proxy['mux']['xudpProxyUDP443'], 'reject');
      final inbound = (m['inbounds'] as List).first as Map;
      expect(inbound['sniffing']['enabled'], isTrue);
      expect(
        inbound['sniffing']['destOverride'],
        containsAll(['http', 'tls', 'quic']),
      );
      expect(m['dns']['queryStrategy'], 'UseIP');
      expect(m['dns']['servers'], [
        'tcp://1.1.1.1',
        'tcp://8.8.8.8',
        'localhost',
      ]);
      // Iran-direct routing rules present.
      final rules = m['routing']['rules'] as List;
      expect(rules.any((r) => '${r['domain']}'.contains('domain:ir')), isTrue);
    });

    test('mux skipped for flow, existing mux, and non-proxy', () {
      const flowCfg =
          '{"outbounds":[{"tag":"proxy","protocol":"vless",'
          '"settings":{"vnext":[{"address":"h","port":443,'
          '"users":[{"id":"u","flow":"xtls-rprx-vision"}]}]}},'
          '{"tag":"wg","protocol":"wireguard","settings":{}},'
          '{"tag":"own","protocol":"trojan","mux":{"enabled":false},'
          '"settings":{}}]}';
      final m = jsonDecode(tuneConfig(flowCfg)) as Map<String, dynamic>;
      final outs = m['outbounds'] as List;
      expect((outs[0] as Map).containsKey('mux'), isFalse);
      expect((outs[1] as Map).containsKey('mux'), isFalse);
      expect((outs[2] as Map)['mux']['enabled'], isFalse);
    });

    test('mux toggle off leaves outbounds untouched', () {
      final m = jsonDecode(tuneConfig(cfg, mux: false)) as Map<String, dynamic>;
      final proxy = (m['outbounds'] as List).first as Map;
      expect(proxy.containsKey('mux'), isFalse);
    });
  });

  group('defaults + migration inputs', () {
    test('fresh store lean defaults: no fragment/mux/IPv6, Iran-direct', () {
      final s = Store(_FakeCore(), const []);
      expect(s.fragment, isTrue);
      expect(s.fragAll, isFalse);
      expect(s.useIpv6, isFalse);
      expect(s.iranDirect, isTrue);
      expect(s.blockQuic, isTrue);
      expect(s.dnsMode, 'auto');
      expect(s.extra.muxEnabled, isFalse);
      expect(s.extra.blockMalicious, isFalse);
      expect(s.extra.blockAds, isFalse);
    });

    test('missing mux key takes new default; explicit off kept', () {
      expect(ExtraSettings.fromJson({}).muxEnabled, isFalse);
      expect(ExtraSettings.fromJson({'muxEnabled': false}).muxEnabled, isFalse);
      expect(ExtraSettings().toJson()['muxEnabled'], isFalse);
    });
  });

  group('status-bar icon contract', () {
    test('initializeVless icon args name the PNG drawable', () {
      expect(FlutterVlessCore.notificationIconResourceType, 'drawable');
      expect(FlutterVlessCore.notificationIconResourceName, 'ic_stat_v2rayag');
    });

    test('density PNGs exist, no same-named vector, keep+meta-data', () {
      for (final d in ['mdpi', 'hdpi', 'xhdpi', 'xxhdpi', 'xxxhdpi']) {
        final f = File(
          'android/app/src/main/res/drawable-$d/ic_stat_v2rayag.png',
        );
        expect(f.existsSync(), isTrue, reason: d);
        expect(f.lengthSync(), greaterThan(0), reason: d);
      }
      expect(
        File('android/app/src/main/res/drawable/ic_stat_v2rayag.xml')
            .existsSync(),
        isFalse,
      );
      final keep = File('android/app/src/main/res/raw/keep.xml')
          .readAsStringSync();
      expect(keep, contains('@drawable/ic_stat_v2rayag'));
      final manifest = File('android/app/src/main/AndroidManifest.xml')
          .readAsStringSync();
      expect(manifest, contains('com.v2rayag.notification_icon'));
      expect(
        manifest,
        contains('android:resource="@drawable/ic_stat_v2rayag"'),
      );
    });
  });
}
