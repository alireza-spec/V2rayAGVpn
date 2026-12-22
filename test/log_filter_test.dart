import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/pool_engine.dart';
import 'package:v2rayag/engine/providers.dart';
import 'package:v2rayag/engine/psiphon_engine.dart';

void main() {
  _psiphonSpamTests();
  group('classifyLog: red only for real errors', () {
    test('real-delay timeout / unknown is neutral, never red', () {
      expect(
        classifyLog(
          'Real delay SkyBit: timed out (unknown, not failed); trying the next candidate',
        ),
        LogKind.neutral,
      );
      expect(
        classifyLog(
          'Real-delay ranking: 0 of 3 tested configs carried traffic, 2 unknown (timed out)',
        ),
        LogKind.neutral,
      );
    });
    test('cancelled is neutral', () {
      expect(
        classifyLog('Real test cancelled by user (unknown, not failed)'),
        LogKind.neutral,
      );
      expect(
        classifyLog('Wild: stopped by user after 0 attempts'),
        LogKind.neutral,
      );
    });
    test('empty optional pool / provider secrets are neutral', () {
      expect(
        classifyLog(
          'Pool is EMPTY: the POOL_LIST secret was not included in this build',
        ),
        LogKind.neutral,
      );
      expect(classifyLog(poolStatusLog(0)!), LogKind.neutral);
      expect(
        classifyLog(
          'Provider secrets: none from secrets; 0 built-in, 7 not set',
        ),
        LogKind.neutral,
      );
    });
    test('probing verdicts and counters are neutral', () {
      expect(classifyLog('Real delay TR Gaming: failed'), LogKind.neutral);
      expect(
        classifyLog('Psiphon recheck failed (1/2, tunnel-dead notice seen)'),
        LogKind.neutral,
      );
      expect(
        classifyLog(
          'IPV 4: start rejected; skipping it for the rest of this session',
        ),
        LogKind.neutral,
      );
      expect(classifyLog('Core state: CONNECTED'), LogKind.neutral);
      expect(classifyLog('Core state: DISCONNECTED'), LogKind.neutral);
    });
    test('real failures are error', () {
      expect(
        classifyLog('Gave up: tried 8 configs and none carried traffic'),
        LogKind.error,
      );
      expect(
        classifyLog('Start failed (IPV 4): the core rejected this config'),
        LogKind.error,
      );
      expect(
        classifyLog('Psiphon failed: tunnel died and did not recover'),
        LogKind.error,
      );
      expect(classifyLog('Error: SocketException'), LogKind.error);
      expect(classifyLog('WARP registration failed'), LogKind.error);
    });
    test('proven connections are success', () {
      expect(
        classifyLog('CONNECTED via Ireland, ping 1145 ms'),
        LogKind.success,
      );
      expect(
        classifyLog('Psiphon CONNECTED: ping 1053 ms (location follows)'),
        LogKind.success,
      );
      expect(
        classifyLog('Wild CONNECTED: direct via US in 13s'),
        LogKind.success,
      );
    });
  });

  group('isNoiseLog', () {
    test('sys dump spam is noise', () {
      expect(
        isNoiseLog(
          '[sys] 12-22 16:00:14.598 28453 28453 W libxray.so: type=1400 audit(0.0:93782): avc:  denied  { search } for  name="tests"',
        ),
        isTrue,
      );
      expect(
        isNoiseLog('[sys] avc: denied { read } for name="somaxconn"'),
        isTrue,
      );
      expect(
        isNoiseLog("[sys] W v2rayag.v2rayag: Unknown chunk type '200'."),
        isTrue,
      );
      expect(isNoiseLog('[sys] I FlutterVlessRuntime: SESSION_STOP'), isTrue);
    });
    test('psiphon diagnostic dumps are noise, readable lines are not', () {
      expect(
        isNoiseLog('[psiphon] AvailableEgressRegions: {"regions":["US"]}'),
        isTrue,
      );
      expect(
        isNoiseLog(
          '[psiphon] Warning: {"message":"ResolveIP: invalid IP: IP is bogon"}',
        ),
        isTrue,
      );
      expect(isNoiseLog('Psiphon regions available: AT, US'), isFalse);
      // Raw tunnel-death JSON is noise: one readable neutral
      // summary is logged by the engine/store instead.
      expect(
        isNoiseLog(
          '[psiphon] LocalProxyError: {"message":"no active tunnels"}',
        ),
        isTrue,
      );
    });
    test('sys runtime spam is noise, daemon errors are kept', () {
      const spam = [
        '[sys] 12-22 17:39:24.787  9473 13464 W v2rayag.v2rayag: ApkAssets: Deleting an ApkAssets object \'<empty> and /data/app/x/base.apk\' with 1 weak references',
        '[sys] 12-22 17:39:19.295  9473 13461 W v2rayag.v2rayag: Could not open the profile file: /data/misc/profiles/ref/com.v2rayag.v2rayag/primary.prof: No such file or directory',
        '[sys] 12-22 17:39:14.294  9473  9473 I v2rayag.v2rayag: Using generational CollectorTypeCMC GC.',
        '[sys] 12-22 17:39:17.713 13867 13867 I SoLibXrayDaemon: Using generational CollectorTypeCMC GC.',
        '[sys] 12-22 17:39:22.715 13867 13876 W SoLibXrayDaemon: Could not open the profile file: /data/misc/profiles/ref/com.v2rayag.v2rayag/primary.prof: No such file or directory',
      ];
      for (final l in spam) {
        expect(isNoiseLog(l), isTrue, reason: l);
        expect(classifyLog(l), LogKind.neutral, reason: l);
      }
      expect(
        isNoiseLog('[sys] E SoLibXrayDaemon: FATAL: core exited with code 1'),
        isFalse,
      );
      expect(
        isNoiseLog('[sys] E AndroidRuntime: FATAL EXCEPTION: main'),
        isFalse,
      );
      final kept = filterSystemLogLines([
        ...spam.map((l) => l.substring(6)),
        '12-22 17:40:00.000 13867 13867 E SoLibXrayDaemon: FATAL: core exited',
      ]);
      expect(kept, hasLength(1));
      expect(kept.single, contains('FATAL'));
    });
  });

  group('real-delay batch', () {
    String cfg(String tag) => jsonEncode({
      'inbounds': [
        {'tag': 'socks', 'port': 10808, 'protocol': 'socks'},
      ],
      'outbounds': [
        {'tag': tag, 'protocol': 'vless', 'settings': {}},
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
      'routing': {
        'rules': [
          {
            'type': 'field',
            'domain': ['domain:ir'],
            'outboundTag': 'direct',
          },
        ],
      },
      'dns': {
        'servers': ['tcp://8.8.8.8'],
      },
    });

    test('delayTestConfig pins routing/DNS to the proxy, drops inbounds', () {
      final d =
          jsonDecode(delayTestConfig(cfg('proxy'))) as Map<String, dynamic>;
      expect(d.containsKey('inbounds'), isFalse);
      final rules = (d['routing'] as Map)['rules'] as List;
      expect(rules, hasLength(1));
      expect(rules.single['outboundTag'], 'proxy');
      expect((d['dns'] as Map)['servers'], ['tcp://1.1.1.1', 'tcp://8.8.8.8', 'localhost']);
      // Untagged proxy outbound gets a tag the rule can point at.
      final d2 = jsonDecode(
        delayTestConfig(
          jsonEncode({
            'outbounds': [
              {'protocol': 'trojan', 'settings': {}},
            ],
          }),
        ),
      ) as Map<String, dynamic>;
      expect((d2['outbounds'] as List).single['tag'], 'proxy');
      expect(delayTestConfig('not json'), 'not json');
    });

    test('verdicts: ms ok, -1 failed, -2 timeout, never unknown', () {
      expect(classifyRealDelay(433), RealDelayVerdict.ok);
      expect(classifyRealDelay(-1), RealDelayVerdict.failed);
      expect(classifyRealDelay(-2), RealDelayVerdict.timeout);
      expect(classifyRealDelay(0), RealDelayVerdict.failed);
    });

    test('one timeout never aborts: all get verdicts, retry at end', () async {
      // Phone-log shape: first config blackholes (timeout), the
      // known-good one behind it must still show its ms.
      final calls = <String>[];
      final attempts = <String, int>{};
      Future<int> measure(String config, String url, Duration t) async {
        final tag =
            ((jsonDecode(config) as Map)['outbounds'] as List).first['tag']
                as String;
        calls.add(tag);
        attempts[tag] = (attempts[tag] ?? 0) + 1;
        return switch (tag) {
          'gb' => -2, // blackholed: timeout, also on retry
          'tr' => attempts[tag] == 1 ? -2 : 433, // queued, retry wins
          'dead' => -1,
          _ => 250,
        };
      }

      final progress = <int>[];
      final logs = <String>[];
      final out = await runRealDelayBatch<String>(
        ['gb', 'tr', 'dead', 'ok'],
        configOf: cfg,
        labelOf: (x) => x.toUpperCase(),
        measure: measure,
        drainWait: Duration.zero,
        sleep: (_) async {},
        onProgress: (done, total) => progress.add(done),
        log: logs.add,
      );
      expect(out.map((r) => r.verdict), [
        RealDelayVerdict.timeout,
        RealDelayVerdict.ok,
        RealDelayVerdict.failed,
        RealDelayVerdict.ok,
      ]);
      expect(out[1].ms, 433);
      expect(out[1].retried, isTrue);
      expect(progress, [1, 2, 3, 4]);
      // Sequential first pass in order, retries after the rest.
      expect(calls, ['gb', 'tr', 'dead', 'ok', 'gb', 'tr']);
      expect(logs.last, 'Real test finished: 2 verified, 1 failed, 1 timeout');
      expect(classifyLog(logs.last), LogKind.neutral);
    });

    test('cancelled batch: untested are cancelled, not failed', () async {
      var n = 0;
      final out = await runRealDelayBatch<String>(
        ['a', 'b', 'c'],
        configOf: cfg,
        labelOf: (x) => x,
        measure: (a, b, c) async => 100,
        drainWait: Duration.zero,
        sleep: (_) async {},
        cancelled: () => n++ > 0,
      );
      expect(out.first.verdict, RealDelayVerdict.ok);
      expect(out[1].verdict, RealDelayVerdict.cancelled);
      expect(out[2].verdict, RealDelayVerdict.cancelled);
    });

    test('cancel before retry: timeout verdict counted, not 0/0/0', () async {
      var cancel = false;
      final logs = <String>[];
      final seen = <RealDelayVerdict>[];
      final out = await runRealDelayBatch<String>(
        ['a', 'b', 'c'],
        configOf: cfg,
        labelOf: (x) => x,
        measure: (a, b, c) async {
          cancel = true; // user taps connect after first timeout
          return -2;
        },
        drainWait: Duration.zero,
        sleep: (_) async {},
        cancelled: () => cancel,
        onResult: (_, r) => seen.add(r.verdict),
        log: logs.add,
      );
      expect(out.first.verdict, RealDelayVerdict.timeout);
      expect(seen, contains(RealDelayVerdict.timeout));
      expect(logs.last, contains('1 timeout'));
      expect(logs.last, contains('2 not tested'));
    });
  });

  group('dedupe', () {
    test('key strips repeats count and diagnostic IDs', () {
      const a =
          '[psiphon] LocalProxyError: {"message":"no active tunnels","diagnosticID":"+JW4ta3H"}';
      const b =
          '[psiphon] LocalProxyError: {"message":"no active tunnels","diagnosticID":"xyz","repeats":3}';
      expect(logDedupeKey(a), logDedupeKey(b));
      expect(
        logDedupeKey('16:02:00 Trying A'),
        isNot(logDedupeKey('Trying B')),
      );
    });
    test('deduper emits first, then one summary', () {
      final d = LogDeduper();
      final t = DateTime(2026, 12, 22, 16);
      expect(d.add('Trying server X', now: t), hasLength(1));
      expect(d.add('Trying server X', now: t), isEmpty);
      expect(d.add('Trying server X', now: t), isEmpty);
      final out = d.add('Psiphon CONNECTED: ping 900 ms', now: t);
      expect(out, hasLength(2));
      expect(out.first, contains('repeated 2 more times'));
      expect(d.flush(), isEmpty);
    });
    test('filterSystemLogLines drops noise and logcat duplicates', () {
      final out = filterSystemLogLines([
        '12-22 16:00:09.422 28433 28433 W libxray.so: avc: denied { search }',
        '12-22 16:00:09.422 24808 28375 I FlutterVlessRuntime: SESSION_STOP',
        '12-22 16:00:10.000 24808 28375 E AndroidRuntime: FATAL EXCEPTION',
        '12-22 16:00:10.100 24808 28375 E AndroidRuntime: FATAL EXCEPTION',
      ]);
      expect(out, hasLength(1));
      expect(out.single, contains('FATAL'));
    });
  });

  group('candidate attempts', () {
    Candidate c(String link, {int? hs, int? real}) =>
        Candidate(link, link, 'cfg', const SubInfo(url: ''))
          ..delayMs = hs
          ..realMs = real;

    test('dedupe by link: same config once per run', () {
      final out = dedupeCandidatesByLink([c('a'), c('a'), c('b'), c('a')]);
      expect(out.map((x) => x.link), ['a', 'b']);
    });

    test('bounded multi-candidate: reachable first, cap 8, never 1', () {
      // CDN log shape: 60 sampled, 17 reachable, first real-delay
      // timed out (unknown). Attempt set must still hold several.
      final ranked = [
        c('t0'), // timed out: unknown, unreached handshake
        for (var i = 0; i < 17; i++) c('r$i', hs: 300 + i),
        for (var i = 0; i < 42; i++) c('u$i'),
      ];
      final out = selectAttemptCandidates(ranked);
      expect(out, hasLength(8));
      expect(out.every((x) => x.delayMs != null), isTrue);
    });

    test('WARP shape: 0 reachable still tries several', () {
      final ranked = [for (var i = 0; i < 23; i++) c('w$i')];
      expect(selectAttemptCandidates(ranked), hasLength(8));
    });

    test('rejected and already-tried are skipped', () {
      final ranked = [
        c('ipv4', hs: 122),
        c('tunpro', hs: 134),
        c('ok', hs: 200),
      ];
      final out = selectAttemptCandidates(
        ranked,
        rejected: {'ipv4', 'tunpro'},
        alreadyTried: {'ok'},
      );
      expect(out, isEmpty);
    });

    test('connected line has no empty-field colon', () {
      expect(
        connectedLogLine('Ireland', '', 1145),
        'CONNECTED via Ireland, ping 1145 ms',
      );
      expect(
        connectedLogLine('Ireland', 'Dublin, Ireland', 1145),
        'CONNECTED via Ireland: Dublin, Ireland, ping 1145 ms',
      );
      expect(connectedLogLine('Ireland', null, null), 'CONNECTED via Ireland');
    });
  });

  group('psiphon tunnel-dead', () {
    test('notices from the phone log are detected', () {
      expect(
        isPsiphonTunnelDeadNotice(
          'Warning: {"message":"tunnel failed: +JW4ta3H"}',
        ),
        isTrue,
      );
      expect(
        isPsiphonTunnelDeadNotice(
          'LocalProxyError: {"message":"psiphon.(*Controller).Dial#1941: no active tunnels"}',
        ),
        isTrue,
      );
      expect(isPsiphonTunnelDeadNotice('Tunnels: {"count":0}'), isTrue);
      expect(isPsiphonTunnelDeadNotice('Tunnels: {"count":1}'), isFalse);
      expect(
        isPsiphonTunnelDeadNotice('Warning: {"message":"IP is bogon"}'),
        isFalse,
      );
    });
    test('2 fails + dead notice acts; recoveries bounded; then fail', () {
      expect(
        psiphonRecheckAction(
          consecutiveFails: 1,
          tunnelDeadNotice: true,
          recoveriesUsed: 0,
        ),
        PsiphonRecheckAction.keep,
      );
      expect(
        psiphonRecheckAction(
          consecutiveFails: 2,
          tunnelDeadNotice: true,
          recoveriesUsed: 0,
        ),
        PsiphonRecheckAction.restartTunnel,
      );
      expect(
        psiphonRecheckAction(
          consecutiveFails: 2,
          tunnelDeadNotice: false,
          recoveriesUsed: 0,
        ),
        PsiphonRecheckAction.keep,
      );
      expect(
        psiphonRecheckAction(
          consecutiveFails: 3,
          tunnelDeadNotice: false,
          recoveriesUsed: 0,
        ),
        PsiphonRecheckAction.restartTunnel,
      );
      expect(
        psiphonRecheckAction(
          consecutiveFails: 2,
          tunnelDeadNotice: true,
          recoveriesUsed: 2,
        ),
        PsiphonRecheckAction.fail,
      );
    });
  });

  test('provider secret diagnostics is one summary line', () {
    final lines = providerSecretDiagnostics();
    expect(lines, hasLength(1));
    expect(lines.single, startsWith('Provider secrets:'));
  });

  test('isVitalLog keeps verdicts, drops probing/noise', () {
    expect(isVitalLog('CONNECTED via Ireland, ping 1145 ms'), isTrue);
    expect(isVitalLog('Gave up: tried 8 configs'), isTrue);
    expect(isVitalLog('Trying IPV 4 (122 ms handshake)'), isFalse);
    expect(isVitalLog('[sys] avc: denied { search }'), isFalse);
  });
}

void _psiphonSpamTests() {
  test('raw psiphon tunnel-death spam is noise, never red', () {
    const lines = [
      '[psiphon] LocalProxyError: {"message":"no active tunnels"}',
      '[psiphon] Warning: {"message":"tunnel failed: +JW4ta3H"}',
      '[psiphon] Warning: {"message":"close tunnel ssh error: meek connection has closed"}',
      '[psiphon] Warning: {"message":"meek round trip failed: context deadline exceeded"}',
    ];
    for (final l in lines) {
      expect(isNoiseLog(l), isTrue, reason: l);
      expect(classifyLog(l), LogKind.neutral, reason: l);
    }
  });
}
