import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';
import 'package:v2rayag/engine/extra_settings.dart';

void main() {
  group('live traffic notification text', () {
    test('speeds on the first line, session totals on the second', () {
      final t = trafficNotificationText(
        downSpeed: 1536 * 1024,
        upSpeed: 34 * 1024,
        downTotal: 250 * 1024 * 1024,
        upTotal: 12 * 1024 * 1024,
      );
      expect(t, contains('↓ 1.5 MB/s'));
      expect(t, contains('↑ 34.0 KB/s'));
      expect(t, contains('Session'));
      expect(t, contains('↓ 250.0 MB'));
      expect(t, contains('↑ 12.0 MB'));
    });

    test('fa label and zero/negative safety', () {
      final t = trafficNotificationText(
        downSpeed: -5,
        upSpeed: 0,
        downTotal: 0,
        upTotal: 512,
        fa: true,
      );
      expect(t, contains('مجموع این اتصال'));
      expect(t, contains('↓ 0 B/s'));
      expect(t, contains('↑ 512 B'));
    });

    test('fmtTrafficBytes units match the Home cards', () {
      expect(fmtTrafficBytes(0), '0 B');
      expect(fmtTrafficBytes(1023), '1023 B');
      expect(fmtTrafficBytes(1024), '1.0 KB');
      expect(fmtTrafficBytes(5 * 1024 * 1024 * 1024), '5.0 GB');
    });
  });

  group('notifTraffic toggle', () {
    test('defaults ON for fresh installs and old saves', () {
      expect(ExtraSettings().notifTraffic, isTrue);
      expect(ExtraSettings.fromJson(null).notifTraffic, isTrue);
      expect(ExtraSettings.fromJson({}).notifTraffic, isTrue);
    });

    test('persists off and round-trips', () {
      final s = ExtraSettings()..notifTraffic = false;
      final back = ExtraSettings.fromJson(jsonDecode(jsonEncode(s.toJson())));
      expect(back.notifTraffic, isFalse);
      expect(s.toJson()['notifTraffic'], isFalse);
    });
  });

  group('log filter (store side)', () {
    test('drops [sys] avc denied / somaxconn noise', () {
      expect(
        filterLogMessage('[sys] avc: denied { read } for pid=123'),
        isNull,
      );
      expect(filterLogMessage('[sys] somaxconn truncated'), isNull);
      expect(isNoiseLogLine('audit(123.4:5): avc: denied'), isTrue);
    });

    test('pool-empty line becomes neutral, never mentions the secret', () {
      final out = filterLogMessage(
        'Pool is EMPTY: the POOL_LIST secret was not included in this build',
      );
      expect(out, isNotNull);
      expect(out!.toLowerCase(), isNot(contains('empty')));
      expect(out.toLowerCase(), isNot(contains('secret')));
    });

    test('per-secret diagnostics lines are dropped individually', () {
      expect(
        filterLogMessage('Provider secret PROVIDER_FAST: not set'),
        isNull,
      );
    });

    test('real lines pass through untouched', () {
      expect(
        filterLogMessage('CONNECTED via DE-1: Germany, ping 90 ms'),
        'CONNECTED via DE-1: Germany, ping 90 ms',
      );
      expect(filterLogMessage('   '), isNull);
    });

    test('secret diagnostics summarize to one neutral line', () {
      final out = summarizeProviderSecretDiagnostics([
        'Provider secret PROVIDER_FAST: ok (id=fast, 3 sources); skipped 2 dead api.jetnox.co sources',
        'Provider secret PROVIDER_UPDATE: using built-in sources; skipped 1 dead api.jetnox.co sources',
        'Provider secret PROVIDER_AI: not set',
      ]);
      expect(
        out,
        'Providers: 1 configured, 1 built-in, 1 not set; skipped 3 dead sources',
      );
      expect(out, isNot(contains('secret')));
      expect(summarizeProviderSecretDiagnostics([]), 'Providers: none');
    });
  });

  group('log persistence bounds', () {
    test('boundedPersistedLogs keeps the newest 200', () {
      final logs = List.generate(350, (i) => 'line $i');
      final out = boundedPersistedLogs(logs);
      expect(out.length, kPersistedLogLimit);
      expect(out.first, 'line 0');
      expect(out.last, 'line 199');
    });

    test('decodePersistedLogs bounds, type-checks and filters noise', () {
      final raw = [
        '12:00:01  CONNECTED via DE-1',
        '12:00:02  [sys] avc: denied { read }',
        '12:00:03  Provider secret PROVIDER_FAST: not set',
        42,
        '',
        ...List.generate(300, (i) => '12:01:00  line $i'),
      ];
      final out = decodePersistedLogs(raw);
      expect(out.length, kPersistedLogLimit);
      expect(out.first, contains('CONNECTED'));
      expect(out.any((l) => l.contains('avc')), isFalse);
      expect(out.any((l) => l.contains('Provider secret')), isFalse);
      expect(decodePersistedLogs(null), isEmpty);
      expect(decodePersistedLogs('junk'), isEmpty);
    });
  });

  group('session snapshot encode/decode', () {
    test('layers traffic/sub/provider over the engine session', () {
      final snap = buildSessionSnapshot(
        base: {
          'link': 'vless://x',
          'name': 'DE-1',
          'ip': '1.2.3.4',
          'loc': 'Germany',
          'delay': 90,
          'at': 1700000000000,
          'b0': [1000, 2000],
          'subUrl': 'https://example.com/sub',
        },
        providerName: 'Fast',
        mode: 'auto',
        connType: 'vpn',
        connectedViaTab: 1,
        downSpeed: 2048,
        upSpeed: 1024,
        downTotal: 9999,
        upTotal: 5555,
        durationSec: 321,
        subInfo: {
          'url': 'https://example.com/sub',
          'u': 1,
          'd': 2,
          't': 100,
          'e': 0,
          'k': true,
        },
      );
      final back = decodeSessionSnapshot(jsonDecode(jsonEncode(snap)))!;
      expect(back['name'], 'DE-1');
      expect(back['ip'], '1.2.3.4');
      expect(back['loc'], 'Germany');
      expect(back['delay'], 90);
      expect(back['at'], 1700000000000);
      expect(back['provider'], 'Fast');
      expect((back['traffic'] as Map)['downTotal'], 9999);
      expect((back['traffic'] as Map)['durationSec'], 321);
      expect((back['subInfo'] as Map)['t'], 100);
    });

    test('old v1 snapshots still decode; junk does not', () {
      expect(
        decodeSessionSnapshot({'name': 'DE-1', 'at': 1700000000000}),
        isNotNull,
      );
      expect(decodeSessionSnapshot(null), isNull);
      expect(decodeSessionSnapshot('junk'), isNull);
      expect(decodeSessionSnapshot({'unrelated': 1}), isNull);
    });

    test('secret-free backup strips logs and both sessions', () {
      final stripped = stripBackupStoreSecrets({
        'logs': ['12:00:01  CONNECTED via DE-1'],
        'session': {'link': 'vless://x'},
        'psiSession': {'exitIp': '1.2.3.4'},
        'myLinks': ['vless://mine'],
      });
      expect(stripped['logs'], isEmpty);
      expect(stripped['session'], isNull);
      expect(stripped['psiSession'], isNull);
      expect(stripped['myLinks'], ['vless://mine']);
    });
  });
}
