import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/psiphon_engine.dart';
import 'package:v2rayag/engine/warp.dart';

WarpAccount account(String endpointHost, {String id = 'id'}) => WarpAccount(
  privateKey: 'priv-$id',
  peerPublicKey: 'peer',
  endpointHost: endpointHost,
  addressV4: '172.16.0.2',
  addressV6: '2606:4700:110::2',
  reserved: const [1, 2, 3],
  accountId: id,
);

void main() {
  group('WARP IPv6 endpoint parsing (stage5)', () {
    test('bracketed IPv6 with port', () {
      final p = parseWarpEndpoint('[2606:4700::1]:2408');
      expect(p.host, '2606:4700::1');
      expect(p.port, 2408);
    });

    test('bracketed IPv6 without port', () {
      final p = parseWarpEndpoint('[2606:4700::1]');
      expect(p.host, '2606:4700::1');
      expect(p.port, isNull);
    });

    test('bare IPv6 is all host, last group is not a port', () {
      final p = parseWarpEndpoint('2606:4700:4700::1111');
      expect(p.host, '2606:4700:4700::1111');
      expect(p.port, isNull);
      // Even a numeric-looking tail stays part of the address.
      expect(parseWarpEndpoint('2606:4700::2408').host, '2606:4700::2408');
      expect(parseWarpEndpoint('2606:4700::2408').port, isNull);
    });

    test('hostname and IPv4 with and without port', () {
      expect(parseWarpEndpoint('engage.cloudflareclient.com:2408'), (
        host: 'engage.cloudflareclient.com',
        port: 2408,
      ));
      expect(parseWarpEndpoint('engage.cloudflareclient.com'), (
        host: 'engage.cloudflareclient.com',
        port: null,
      ));
      expect(parseWarpEndpoint('162.159.192.1:500'), (
        host: '162.159.192.1',
        port: 500,
      ));
      expect(parseWarpEndpoint('162.159.192.1'), (
        host: '162.159.192.1',
        port: null,
      ));
    });

    test('format brackets IPv6 only', () {
      expect(formatWarpEndpoint('2606:4700::1', 2408), '[2606:4700::1]:2408');
      expect(formatWarpEndpoint('[2606:4700::1]', 2408), '[2606:4700::1]:2408');
      expect(formatWarpEndpoint('162.159.192.1', 2408), '162.159.192.1:2408');
      expect(
        formatWarpEndpoint('engage.cloudflareclient.com', 500),
        'engage.cloudflareclient.com:500',
      );
    });

    test('normalize keeps explicit port, defaults otherwise', () {
      expect(normalizeWarpEndpoint('[2606:4700::1]:500'), '[2606:4700::1]:500');
      expect(normalizeWarpEndpoint('2606:4700::1'), '[2606:4700::1]:2408');
      expect(normalizeWarpEndpoint('[2606:4700::1]'), '[2606:4700::1]:2408');
      expect(
        normalizeWarpEndpoint('engage.cloudflareclient.com:2408'),
        'engage.cloudflareclient.com:2408',
      );
      expect(
        normalizeWarpEndpoint('engage.cloudflareclient.com'),
        'engage.cloudflareclient.com:2408',
      );
    });

    test('candidates and config survive an IPv6 registered endpoint', () {
      for (final host in [
        '[2606:4700::1]:2408',
        '2606:4700::1',
        '[2606:4700::1]',
      ]) {
        final a = account(host);
        final eps = warpCandidateEndpoints(a);
        expect(eps.first, '[2606:4700::1]:2408', reason: host);
        expect(eps, contains('[2606:4700::1]:500'), reason: host);
        final j = jsonDecode(warpConfigJson(a)) as Map<String, dynamic>;
        final peer =
            ((j['outbounds'] as List).first['settings']['peers'] as List).first;
        expect(peer['endpoint'], '[2606:4700::1]:2408', reason: host);
      }
      // Explicit endpoint override in bare IPv6 form is normalized too.
      final j = jsonDecode(
        warpConfigJson(
          account('engage.cloudflareclient.com'),
          endpoint: '2606:4700::9',
        ),
      ) as Map<String, dynamic>;
      final peer =
          ((j['outbounds'] as List).first['settings']['peers'] as List).first;
      expect(peer['endpoint'], '[2606:4700::9]:2408');
    });

    test('masque candidate host extraction survives IPv6 endpoint', () {
      const a = MasqueAccount(
        privateKey: 'priv',
        endpointPublicKey: 'key',
        addressV4: '172.16.0.2',
        addressV6: '2606:4700:110::2',
        endpoint: '[2606:4700::2]:443',
        accountId: 'id',
        token: 'token',
      );
      final addresses = masqueCandidateConfigs(a)
          .map(
            (c) => (jsonDecode(c)['outbounds'] as List)
                .first['settings']['address'],
          )
          .toList();
      expect(addresses, contains('2606:4700::2'));
      expect(addresses, isNot(contains('[')));
    });
  });

  group('PsiphonState.copyWith (stage5)', () {
    final at = DateTime(2026, 12, 22, 10, 30);
    PsiphonState full() => PsiphonState(
      phase: PsiphonPhase.connected,
      message: 'Connected',
      socksPort: 10818,
      httpPort: 10819,
      exitIp: '203.0.113.7',
      location: 'Frankfurt, Germany',
      region: 'DE',
      pingMs: 123,
      connectedAt: at,
      downSpeed: 1000,
      upSpeed: 500,
      downTotal: 99999,
      upTotal: 44444,
      geoLoading: true,
    );

    test('port event preserves exit IP, ping, totals, timer', () {
      final s = full().copyWith(socksPort: 21000);
      expect(s.socksPort, 21000);
      expect(s.httpPort, 10819);
      expect(s.exitIp, '203.0.113.7');
      expect(s.location, 'Frankfurt, Germany');
      expect(s.region, 'DE');
      expect(s.pingMs, 123);
      expect(s.connectedAt, at);
      expect(s.downSpeed, 1000);
      expect(s.upSpeed, 500);
      expect(s.downTotal, 99999);
      expect(s.upTotal, 44444);
      expect(s.geoLoading, true);
      expect(s.phase, PsiphonPhase.connected);
      expect(s.message, 'Connected');
    });

    test('live-tick speeds preserve geoLoading and identity fields', () {
      final s = full().copyWith(
        downSpeed: 2000,
        upSpeed: 700,
        downTotal: 100999,
        upTotal: 45144,
      );
      expect(s.geoLoading, true);
      expect(s.exitIp, '203.0.113.7');
      expect(s.pingMs, 123);
      expect(s.connectedAt, at);
    });

    test('phase/message change preserves everything else', () {
      final s = full().copyWith(
        phase: PsiphonPhase.connecting,
        message: 'Reconnecting',
      );
      expect(s.phase, PsiphonPhase.connecting);
      expect(s.exitIp, '203.0.113.7');
      expect(s.downTotal, 99999);
      expect(s.socksPort, 10818);
    });

    test('explicit null clears a nullable field, omission preserves', () {
      final s = full().copyWith(exitIp: null, pingMs: null);
      expect(s.exitIp, isNull);
      expect(s.pingMs, isNull);
      expect(s.location, 'Frankfurt, Germany');
      expect(full().copyWith().exitIp, '203.0.113.7');
    });
  });

  group('WARP re-register on total candidate failure (stage5)', () {
    test('first proof success: no clear, no re-register', () async {
      var reregisters = 0;
      final changes = <WarpAccount?>[];
      final out = await warpProveWithReregister<String>(
        account: account('engage.cloudflareclient.com', id: 'old'),
        tryCandidates: (a, eps) async => 'winner:${eps.first}',
        reregister: () async {
          reregisters++;
          return account('engage.cloudflareclient.com', id: 'new');
        },
        onAccountChanged: changes.add,
      );
      expect(out.ok, true);
      expect(out.value, 'winner:engage.cloudflareclient.com:2408');
      expect(out.account?.accountId, 'old');
      expect(out.reregistered, false);
      expect(reregisters, 0);
      expect(changes, isEmpty);
    });

    test(
      'all fail: clear once, re-register once, retry once, succeed',
      () async {
        var tries = 0, reregisters = 0;
        final changes = <String?>[];
        final logs = <String>[];
        final out = await warpProveWithReregister<String>(
          account: account('engage.cloudflareclient.com', id: 'old'),
          tryCandidates: (a, eps) async {
            tries++;
            expect(eps, isNotEmpty);
            return a.accountId == 'new' ? 'winner' : null;
          },
          reregister: () async {
            reregisters++;
            return account('[2606:4700::1]:2408', id: 'new');
          },
          onAccountChanged: (a) => changes.add(a?.accountId),
          log: logs.add,
        );
        expect(out.ok, true);
        expect(out.account?.accountId, 'new');
        expect(out.reregistered, true);
        expect(tries, 2);
        expect(reregisters, 1);
        expect(changes, [null, 'new']); // cleared first, then fresh saved
        expect(logs.join('\n'), contains('re-registering once'));
      },
    );

    test('still failing after re-register: bounded, no loop', () async {
      var tries = 0, reregisters = 0;
      final out = await warpProveWithReregister<String>(
        account: account('engage.cloudflareclient.com', id: 'old'),
        tryCandidates: (a, eps) async {
          tries++;
          return null;
        },
        reregister: () async {
          reregisters++;
          return account('engage.cloudflareclient.com', id: 'new');
        },
      );
      expect(out.ok, false);
      expect(out.account?.accountId, 'new'); // fresh account stays saved
      expect(out.reregistered, true);
      expect(tries, 2);
      expect(reregisters, 1);
    });

    test('re-registration failure: cleared, no candidate retry', () async {
      var tries = 0;
      final changes = <String?>[];
      final logs = <String>[];
      final out = await warpProveWithReregister<String>(
        account: account('engage.cloudflareclient.com', id: 'old'),
        tryCandidates: (a, eps) async {
          tries++;
          return null;
        },
        reregister: () async => null,
        onAccountChanged: (a) => changes.add(a?.accountId),
        log: logs.add,
      );
      expect(out.ok, false);
      expect(out.account, isNull);
      expect(out.reregistered, false);
      expect(tries, 1);
      expect(changes, [null]);
      expect(logs.join('\n'), contains('re-registration failed'));
    });

    test('no account: nothing tried, nothing registered', () async {
      var tries = 0, reregisters = 0;
      final out = await warpProveWithReregister<String>(
        account: null,
        tryCandidates: (a, eps) async {
          tries++;
          return 'x';
        },
        reregister: () async {
          reregisters++;
          return account('engage.cloudflareclient.com');
        },
      );
      expect(out.ok, false);
      expect(tries, 0);
      expect(reregisters, 0);
    });

    test('cancelled attempt keeps account and never re-registers', () async {
      var reregisters = 0;
      final changes = <String?>[];
      final out = await warpProveWithReregister<String>(
        account: account('engage.cloudflareclient.com', id: 'old'),
        tryCandidates: (a, eps) async => null,
        reregister: () async {
          reregisters++;
          return account('engage.cloudflareclient.com', id: 'new');
        },
        onAccountChanged: (a) => changes.add(a?.accountId),
        isCancelled: () => true,
      );
      expect(out.ok, false);
      expect(out.account?.accountId, 'old');
      expect(reregisters, 0);
      expect(changes, isEmpty);
    });

    test(
      'proof throwing counts as failure and still re-registers once',
      () async {
        var tries = 0;
        final out = await warpProveWithReregister<String>(
          account: account('engage.cloudflareclient.com', id: 'old'),
          tryCandidates: (a, eps) async {
            tries++;
            if (a.accountId == 'old') throw StateError('boom');
            return 'winner';
          },
          reregister: () async =>
              account('engage.cloudflareclient.com', id: 'new'),
        );
        expect(out.ok, true);
        expect(tries, 2);
      },
    );
  });
}
