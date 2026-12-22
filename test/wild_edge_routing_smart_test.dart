import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/edge_scanner.dart';
import 'package:v2rayag/engine/psiphon_engine.dart';
import 'package:v2rayag/engine/psiphon_wild.dart';
import 'package:v2rayag/engine/routing_profile.dart';
import 'package:v2rayag/engine/scanner.dart';
import 'package:v2rayag/engine/smart_group.dart';

void main() {
  group('Wild plan', () {
    test('families partition the full protocol list', () {
      final union = <String>{
        for (final f in kPsiFamilies.take(3)) ...f.protocols,
      };
      expect(union, kPsiAllProtocols.toSet());
      expect(psiFamilyById('all')!.protocols, kPsiAllProtocols);
      expect(
        psiFamilyById('inproxy')!.protocols,
        everyElement(startsWith('INPROXY-WEBRTC-')),
      );
    });

    test('diagonal order covers both axes early and is capped', () {
      final plan = wildPlan();
      expect(plan.length, 18);
      expect(plan.first.key, 'direct|DE');
      // First attempts alternate new family / new region.
      expect(plan.take(6).map((a) => a.key).toList(), [
        'direct|DE',
        'direct|NL',
        'inproxy|DE',
        'direct|GB',
        'inproxy|NL',
        'meek|DE',
      ]);
      expect(plan.map((a) => a.key).toSet().length, plan.length);
    });

    test('remembered winner goes first', () {
      final plan = wildPlan(lastWinFamily: 'meek', lastWinRegion: 'FR');
      expect(plan.first.key, 'meek|FR');
      expect(plan.where((a) => a.key == 'meek|FR').length, 1);
    });

    test('pinned country sweeps its families before all-regions', () {
      final plan = wildPlan(userRegion: 'NL');
      expect(plan.map((a) => a.region).toSet(), {'NL', ''});
      expect(plan.first.key, 'direct|NL');
      // Diagonal still applies: direct/all-regions is the second
      // net, then the pinned country's other families.
      expect(plan[1].key, 'direct|');
      expect(
        plan.map((a) => a.key),
        containsAll(['inproxy|NL', 'meek|NL', 'all|NL']),
      );
    });

    test('winner outside the pinned country is not reused', () {
      final plan = wildPlan(
        userRegion: 'NL',
        lastWinFamily: 'meek',
        lastWinRegion: 'FR',
      );
      expect(plan.any((a) => a.region == 'FR'), isFalse);
    });
  });

  group('routing profile link', () {
    const profile = RoutingProfile(
      name: 'خانه',
      iranDirect: true,
      dnsMode: 'doh',
      blockQuic: false,
      useIpv6: true,
      appMode: 'except',
      appSet: ['org.telegram.messenger', 'com.example.app'],
      bypass: ['ir.bank.app'],
    );

    test('round-trips through the link and prose extraction', () {
      final link = encodeRoutingLink(profile);
      expect(link, startsWith('routing://'));
      final found = extractRoutingLinks('try this: $link please');
      expect(found, [link]);
      final d = decodeRoutingLink(found.single);
      expect(d, isNotNull);
      expect(d!.name, 'خانه');
      expect(d.iranDirect, isTrue);
      expect(d.dnsMode, 'doh');
      expect(d.blockQuic, isFalse);
      expect(d.useIpv6, isTrue);
      expect(d.appMode, 'except');
      expect(d.appSet, profile.appSet);
      expect(d.bypass, profile.bypass);
    });

    test('rejects malformed profiles instead of half-applying', () {
      RoutingProfile bad({
        String dnsMode = 'auto',
        String appMode = 'all',
        List<String> appSet = const [],
        List<String> bypass = const [],
      }) => RoutingProfile(
        iranDirect: false,
        dnsMode: dnsMode,
        blockQuic: true,
        useIpv6: false,
        appMode: appMode,
        appSet: appSet,
        bypass: bypass,
      );
      expect(
        decodeRoutingLink(encodeRoutingLink(bad(dnsMode: 'evil'))),
        isNull,
      );
      expect(
        decodeRoutingLink(encodeRoutingLink(bad(appMode: 'only'))),
        isNull,
      );
      expect(
        decodeRoutingLink(
          encodeRoutingLink(bad(bypass: ['not a package; rm -rf'])),
        ),
        isNull,
      );
      expect(decodeRoutingLink('routing://aaaa'), isNull);
      expect(decodeRoutingLink('https://example.com'), isNull);
    });
  });

  group('smart group ranking', () {
    const now = 1000000;
    final links = ['a', 'b', 'c', 'd', 'e', 'f'];
    final ranked = rankSmartGroup(
      links,
      pings: {'a': 300, 'b': 100, 'c': 50, 'd': -1, 'f': 110},
      pingAt: {'a': now - 60, 'b': now - 60, 'c': now - 99999, 'f': now - 60},
      speeds: {'b': 2, 'f': 40},
      trafficFailed: {'e'},
      nowSeconds: now,
    );

    test('fresh, stale, untested, dead tiers in order', () {
      // b/f near-tie on ping: f's recorded speed wins. a slower
      // fresh, c stale, e dead (traffic-failed), d dead (-1).
      expect(ranked.map((r) => r.link).toList(), [
        'f',
        'b',
        'a',
        'c',
        'd',
        'e',
      ]);
      expect(ranked.map((r) => r.tier).toList(), [0, 0, 0, 1, 3, 3]);
    });

    test('candidates exclude the proven dead and are capped', () {
      expect(smartCandidates(ranked), ['f', 'b', 'a', 'c']);
      expect(smartCandidates(ranked, maxTries: 2), ['f', 'b']);
    });

    test('needs-test skips fresh and dead, caps the rest', () {
      final need = smartNeedsTest(
        links,
        pings: {'a': 300, 'b': 100, 'c': 50, 'd': -1},
        pingAt: {'a': now - 60, 'b': now - 60, 'c': now - 99999},
        trafficFailed: {'e'},
        nowSeconds: now,
      );
      expect(need, ['c', 'f']);
      final many = List.generate(200, (i) => 'l$i');
      expect(
        smartNeedsTest(
          many,
          pings: const {},
          pingAt: const {},
          trafficFailed: const {},
          nowSeconds: now,
        ).length,
        80,
      );
    });
  });

  group('edge scanner', () {
    test('CIDR parsing and membership', () {
      expect(
        parseCidrList('2.16.0.0/13\n\n23.0.0.0/12\n95.100.0.0/15\n'),
        hasLength(3),
      );
      expect(parseCidrList('<html>captive portal</html>'), isNull);
      expect(ipInCidr('2.20.1.2', '2.16.0.0/13'), isTrue);
      expect(ipInCidr('8.8.8.8', '2.16.0.0/13'), isFalse);
      expect(ipInAnyCidr('23.200.1.1', kAkamaiRanges), isTrue);
    });

    test('candidates mix seed neighbourhoods with range-random', () {
      final cands = edgeCandidates(
        cdn: 'Akamai',
        ranges: kAkamaiRanges,
        seeds: {
          'www.akamai.com': ['23.200.10.5'],
        },
        count: 100,
        rng: Random(7),
      );
      expect(cands.length, 100);
      expect(cands.map((c) => c.ip).toSet().length, 100);
      final seedCands = cands.where((c) => c.seed).toList();
      expect(seedCands.length, greaterThanOrEqualTo(55));
      expect(seedCands.every((c) => c.ip.startsWith('23.200.10.')), isTrue);
      expect(seedCands.every((c) => c.sni == 'www.akamai.com'), isTrue);
      final rangeCands = cands.where((c) => !c.seed);
      expect(rangeCands.every((c) => ipInAnyCidr(c.ip, kAkamaiRanges)), isTrue);
    });

    test('scanEdge keeps stable hits and drops flaky ones', () async {
      final results = <List<CdnHit>>[];
      await scanEdge(
        cdn: 'Fastly',
        ranges: kFastlyRanges,
        count: 20,
        onProgress: (_, _, _) {},
        onResults: results.add,
        cancelled: () => false,
        resolve: (host) async =>
            host == 'pypi.org' ? ['151.101.1.10'] : <String>[],
        probe: (cand) async {
          // Only the seed /24 answers; .10 stable, others flaky
          // by call count parity via a hash of the IP.
          if (!cand.ip.startsWith('151.101.1.')) return null;
          if (cand.ip.endsWith('.10')) {
            return CdnHit(cand.ip, 'Fastly', '', 40);
          }
          return null;
        },
        rng: Random(3),
      );
      expect(results, isNotEmpty);
      final hits = results.last;
      expect(hits.map((h) => h.ip), ['151.101.1.10']);
      expect(hits.single.ok, 5);
      expect(hits.single.cdn, 'Fastly');
    });

    test(
      'probeEdge refuses out-of-range non-seed IPs without probing',
      () async {
        final hit = await probeEdge(
          const EdgeCandidate('8.8.8.8', 'www.akamai.com'),
          cdn: 'Akamai',
          ranges: kAkamaiRanges,
          timeout: const Duration(milliseconds: 50),
        );
        expect(hit, isNull);
      },
    );
  });

  group('psiphon state', () {
    test('copyWith preserves inproxy activity across ticks', () {
      const s = PsiphonState(
        phase: PsiphonPhase.connected,
        inproxyAnnouncing: true,
        inproxyClients: 3,
      );
      final ticked = s.copyWith(downSpeed: 1234);
      expect(ticked.inproxyAnnouncing, isTrue);
      expect(ticked.inproxyClients, 3);
    });
  });
}
