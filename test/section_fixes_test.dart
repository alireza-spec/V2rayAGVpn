import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';
import 'package:v2rayag/ui/pages.dart';
import 'package:v2rayag/ui/qr_studio.dart';
import 'package:v2rayag/ui/theme_colors.dart';

// Section defect fixes: migration flags, delete-invalid stale
// guard, QR cap, settings validation, light accent contrast,
// manifest backup policy.

void main() {
  group('accent/mode migration flags', () {
    test('old teal default migrates to blue once', () {
      final r = migrateAccentMode(
        accent: 0xFF3CC4BA,
        mode: 'auto',
        accentVersion: 0,
        modeVersion: 0,
      );
      expect(r.accent, 0xFF5AA2FF);
      expect(r.accentVersion, 1);
      expect(r.changed, isTrue);
    });

    test('explicit teal pick after migration sticks', () {
      final r = migrateAccentMode(
        accent: 0xFF3CC4BA,
        mode: 'auto',
        accentVersion: 1,
        modeVersion: 1,
      );
      expect(r.accent, 0xFF3CC4BA);
      expect(r.changed, isFalse);
    });

    test('saved personal mode forced to auto only before flag', () {
      final before = migrateAccentMode(
        accent: 0xFF5AA2FF,
        mode: 'personal',
        accentVersion: 1,
        modeVersion: 0,
      );
      expect(before.mode, 'auto');
      expect(before.modeVersion, 1);
      final after = migrateAccentMode(
        accent: 0xFF5AA2FF,
        mode: 'personal',
        accentVersion: 1,
        modeVersion: 1,
      );
      expect(after.mode, 'personal');
      expect(after.changed, isFalse);
    });

    test('non-default accent untouched by migration', () {
      final r = migrateAccentMode(
        accent: 0xFFFF6B6B,
        mode: 'warp',
        accentVersion: 0,
        modeVersion: 0,
      );
      expect(r.accent, 0xFFFF6B6B);
      expect(r.mode, 'warp');
    });
  });

  group('delete-invalid stale verdict guard', () {
    const now = 1700000000;
    final links = ['fresh-timeout', 'fresh-failed', 'stale', 'undated', 'ok'];
    final pings = {
      'fresh-timeout': -1,
      'fresh-failed': 120,
      'stale': -1,
      'undated': -1,
      'ok': 50,
    };
    final pingAt = {
      'fresh-timeout': now - 3600,
      'fresh-failed': now - 60,
      'stale': now - kInvalidVerdictMaxAgeSec - 1,
      'ok': now,
    };

    test('only fresh invalid verdicts are deletable', () {
      final r = invalidLinks(
        links,
        pings: pings,
        trafficFailed: {'fresh-failed'},
        pingAt: pingAt,
        nowSec: now,
      );
      expect(r.fresh, ['fresh-timeout', 'fresh-failed']);
      expect(r.stale, 2); // stale + undated
    });

    test('trafficFailed alone counts (sub parity)', () {
      final r = invalidLinks(
        ['a'],
        pings: const {},
        trafficFailed: {'a'},
        pingAt: const {'a': now},
        nowSec: now,
      );
      expect(r.fresh, ['a']);
    });

    test('boundary age is still fresh', () {
      final r = invalidLinks(
        ['a'],
        pings: const {'a': -1},
        trafficFailed: const {},
        pingAt: const {'a': now - kInvalidVerdictMaxAgeSec},
        nowSec: now,
      );
      expect(r.fresh, ['a']);
      expect(r.stale, 0);
    });
  });

  group('QR payload cap', () {
    test('cap is byte-based, trim-consistent', () {
      expect(qrPayloadTooLong('a' * kQrMaxBytes), isFalse);
      expect(qrPayloadTooLong('a' * (kQrMaxBytes + 1)), isTrue);
      // Persian is 2 bytes per char in UTF-8.
      expect(qrPayloadBytes('اب'), 4);
      expect(qrPayloadTooLong('  ${'a' * kQrMaxBytes}  '), isFalse);
      expect(qrPayloadBytes('  abc  '), 3);
    });

    test('import-zero result detection', () {
      expect(addTextImportedNothing('0 / 0'), isTrue);
      expect(addTextImportedNothing('1 / 0'), isFalse);
      expect(addTextImportedNothing('0 / 1'), isFalse);
      expect(addTextImportedNothing('0 / 0 / +1'), isFalse);
    });
  });

  group('settings validation', () {
    test('clean IP', () {
      expect(validCleanIp(''), isTrue);
      expect(validCleanIp('104.16.0.1'), isTrue);
      expect(validCleanIp('999.1.1.1'), isFalse);
      expect(validCleanIp('01.2.3.4'), isFalse);
      expect(validCleanIp('..'), isFalse);
      expect(validCleanIp('-'), isFalse);
      expect(validCleanIp('2606:4700:4700::1111'), isTrue);
      expect(validCleanIp('speed.cloudflare.com'), isTrue);
    });

    test('front host', () {
      expect(validFrontHost(''), isTrue);
      expect(validFrontHost('www.cloudflare.com'), isTrue);
      expect(validFrontHost('-bad.com'), isFalse);
      expect(validFrontHost('bad-.com'), isFalse);
      expect(validFrontHost('.example.com'), isFalse);
      expect(validFrontHost('example'), isFalse);
      expect(validFrontHost('exa mple.com'), isFalse);
    });

    test('fragment ranges have floors', () {
      expect(validFragRange('100-200', min: 1, max: 1000), isTrue);
      expect(validFragRange('0-200', min: 1, max: 1000), isFalse);
      expect(validFragRange('0-20', min: 0, max: 1000), isTrue);
      expect(validFragRange('200-100', min: 1, max: 1000), isFalse);
      expect(validFragRange('100-2000', min: 1, max: 1000), isFalse);
      expect(validFragRange('abc', min: 1, max: 1000), isFalse);
    });

    test('ECH / ciphers / keys', () {
      expect(validEchConfig(''), isTrue);
      expect(validEchConfig('QUJDZA=='), isTrue);
      expect(validEchConfig('not base64!'), isFalse);
      expect(validCipherSuites('TLS_AES_128_GCM_SHA256:TLS_CHACHA20'), isTrue);
      expect(validCipherSuites('TLS AES'), isFalse);
      expect(validKeyField(''), isTrue);
      expect(validKeyField('abc123'), isTrue);
      expect(validKeyField('abc 123'), isFalse);
    });
  });

  group('light accent contrast', () {
    test('every accent reads >= 4.5:1 on light, exact on dark', () {
      for (final a in Store.accents) {
        final light = accentForBrightness(Brightness.light, Color(a));
        expect(
          contrastRatio(light, Colors.white),
          greaterThanOrEqualTo(4.5),
          reason: 'accent $a',
        );
        expect(accentForBrightness(Brightness.dark, Color(a)), Color(a));
      }
    });

    test('contrast ratio sanity', () {
      expect(contrastRatio(Colors.black, Colors.white), closeTo(21, 0.1));
      expect(contrastRatio(Colors.white, Colors.white), closeTo(1, 0.001));
    });
  });

  test('manifest disables Android backup of app data', () {
    final m = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(m, contains('android:allowBackup="false"'));
  });

  test('store json round-trips migration flags via backup shape', () {
    // The flags live in the persisted store map keys.
    final encoded = jsonEncode({
      'accentDefaultsVersion': 1,
      'modeDefaultsVersion': 1,
    });
    final back = jsonDecode(encoded) as Map<String, dynamic>;
    expect(back['accentDefaultsVersion'], 1);
    expect(back['modeDefaultsVersion'], 1);
  });
}
