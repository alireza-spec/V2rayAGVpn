import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';
import 'package:v2rayag/engine/pool_engine.dart';

void main() {
  test('diagnostics redaction removes links urls uuids tokens', () {
    final out = Store.redact(
      'vless://uuid@host:443?x=1 https://example.com/sub?token=abc '
      '123e4567-e89b-12d3-a456-426614174000 abcdefghijklmnopqrstuvwxyz0123456789',
    );
    expect(out, isNot(contains('host:443')));
    expect(out, isNot(contains('example.com')));
    expect(out, isNot(contains('123e4567')));
    expect(out, isNot(contains('abcdefghijklmnopqrstuvwxyz')));
    expect(out, contains('[redacted]'));
  });

  test('tuneConfig applies ECH and cipher suites to TLS outbound', () {
    final cfg = jsonEncode({
      'outbounds': [
        {
          'tag': 'proxy',
          'protocol': 'vless',
          'streamSettings': {
            'security': 'tls',
            'tlsSettings': {'serverName': 'example.com'},
          },
        },
        {'tag': 'direct', 'protocol': 'freedom'},
        {'tag': 'blackhole', 'protocol': 'blackhole'},
      ],
    });
    final out = jsonDecode(tuneConfig(cfg, echConfig: 'QUJD', cipherSuites: 'TLS_AES_128_GCM_SHA256')) as Map;
    final tls = ((out['outbounds'] as List).first as Map)['streamSettings']['tlsSettings'] as Map;
    expect(tls['echConfigList'], 'QUJD');
    expect(tls['cipherSuites'], 'TLS_AES_128_GCM_SHA256');
  });

  test('tuneConfig keeps existing ECH value', () {
    final cfg = jsonEncode({
      'outbounds': [
        {
          'tag': 'proxy',
          'streamSettings': {
            'tlsSettings': {'echConfigList': 'KEEP'},
          },
        },
      ],
    });
    final out = jsonDecode(tuneConfig(cfg, echConfig: 'NEW')) as Map;
    final tls = ((out['outbounds'] as List).first as Map)['streamSettings']['tlsSettings'] as Map;
    expect(tls['echConfigList'], 'KEEP');
  });
}
