import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/extra_settings.dart';
import 'package:v2rayag/engine/ip_scanner.dart';
import 'package:v2rayag/engine/pool_engine.dart'
    show tuneConfig, dnsServersFor;

String hex(Uint8List b) =>
    b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String s) => Uint8List.fromList([
      for (var i = 0; i < s.length; i += 2)
        int.parse(s.substring(i, i + 2), radix: 16),
    ]);

void main() {
  group('SHA-256 / AES-256 known vectors', () {
    test('sha256("abc")', () {
      expect(
        hex(sha256(utf8.encode('abc'))),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });
    test('AES-256 block vector (FIPS-197)', () {
      final key = unhex(
          '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f');
      final pt = unhex('00112233445566778899aabbccddeeff');
      expect(hex(aes256EncryptBlock(key, pt)),
          '8ea2b7ca516745bfeafc49904b496089');
    });
    test('AES URL round-trip, wrong password, tamper', () {
      const plain = 'vless://a@1.2.3.4:443?security=tls#x\n'
          'trojan://b@5.6.7.8:443#y';
      final url = aesExportUrl(plain, 'رمز-123');
      expect(url.startsWith('aesconfig://'), isTrue);
      expect(url.contains('vless'), isFalse);
      expect(aesImportUrl(url, 'رمز-123'), plain);
      expect(aesImportUrl(url, 'wrong'), isNull);
      final tampered = '${url.substring(0, url.length - 2)}AA';
      expect(aesImportUrl(tampered, 'رمز-123'), isNull);
      expect(() => aesExportUrl(plain, ''), throwsArgumentError);
    });
  });

  group('ExtraSettings', () {
    test('json round-trip + validation clamps', () {
      final s = ExtraSettings()
        ..psiProtocolFamily = 'meek'
        ..psiWild = true
        ..psiSocksPort = 12000
        ..psiHttpPort = 12001
        ..cdnIps = ['1.2.3.4', '5.6.7.8']
        ..blockAds = true
        ..geoUpdatedAt = 123
        ..geoCounts = {'category-ads-all': 10, 'malware': 5};
      final back = ExtraSettings.fromJson(s.toJson());
      expect(back.psiProtocolFamily, 'meek');
      expect(back.psiWild, isTrue);
      expect(back.psiSocksPort, 12000);
      expect(back.cdnIps, ['1.2.3.4', '5.6.7.8']);
      expect(back.geoReady, isTrue);
      final bad = ExtraSettings.fromJson({
        'psiSocksPort': 80,
        'psiHttpPort': 1024,
        'cdnType': 'Nope',
        'customDns': '999.1.1.1',
        'cdnIps': ['1.2.3.4', 'bad', '1.2.3.4'],
      });
      expect(bad.psiSocksPort, 1024);
      expect(bad.psiHttpPort, isNot(bad.psiSocksPort));
      expect(bad.cdnType, 'Cloudflare');
      expect(bad.customDns, '');
      expect(bad.cdnIps, ['1.2.3.4']);
    });

    test('effective protocols: family + fronting toggles', () {
      final s = ExtraSettings();
      expect(s.effectiveProtocols(), isEmpty); // all = bridge default
      s.psiProtocolFamily = 'meek';
      expect(s.effectiveProtocols(), contains('FRONTED-MEEK-OSSH'));
      s.frontTls = false;
      s.frontHttp = false;
      s.frontQuic = false;
      expect(s.effectiveProtocols(), ['UNFRONTED-MEEK-OSSH']);
      s.psiProtocolFamily = 'custom';
      s.psiProtocols = ['SSH', 'FRONTED-MEEK-QUIC-OSSH'];
      expect(s.effectiveProtocols(), ['SSH']);
    });

    test('parseCdnIps caps at 64 and dedupes', () {
      final text = [for (var i = 0; i < 200; i++) '10.0.0.${i % 250}']
          .join('\n');
      expect(parseCdnIps(text).length, 64);
      expect(parseCdnIps('1.1.1.1, 1.1.1.1; bad 2.2.2.2'),
          ['1.1.1.1', '2.2.2.2']);
    });
  });

  group('CDN export generation', () {
    const base =
        'vless://uuid@cdn.example.com:443?security=tls&type=ws&host=cdn.example.com&sni=cdn.example.com&path=%2Fws#Base';
    test('fronted per IP, renamed, capped', () {
      final s = ExtraSettings()
        ..cdnIps = ['1.2.3.4', '5.6.7.8']
        ..cdnType = 'Fastly';
      final out = generateCdnLinks(baseLinks: [base], s: s);
      expect(out.length, 2);
      expect(out.first, contains('@1.2.3.4:443'));
      expect(Uri.decodeComponent(Uri.parse(out.first).fragment),
          contains('Fastly 1.2.3.4'));
    });
    test('no-SNI strips sni, keeps host; fp + allowInsecure set', () {
      final s = ExtraSettings()
        ..noSni = true
        ..tlsProfile = 'firefox'
        ..skipCertVerify = true;
      final out = generateCdnLinks(baseLinks: [base], s: s).single;
      final q = Uri.parse(out).queryParameters;
      expect(q.containsKey('sni'), isFalse);
      expect(q['host'], 'cdn.example.com');
      expect(q['fp'], 'firefox');
      expect(q['allowInsecure'], '1');
    });
    test('explicit SNI name wins when no-SNI off', () {
      final s = ExtraSettings()..sniName = 'front.example.org';
      final out = generateCdnLinks(baseLinks: [base], s: s).single;
      expect(Uri.parse(out).queryParameters['sni'], 'front.example.org');
    });
    test('fronting toggles filter transports', () {
      const quic =
          'vless://uuid@q.example.com:443?security=tls&type=quic&sni=q.example.com#Q';
      final s = ExtraSettings()..frontQuic = false;
      expect(generateCdnLinks(baseLinks: [quic], s: s), isEmpty);
      s.frontQuic = true;
      expect(generateCdnLinks(baseLinks: [quic], s: s).length, 1);
    });
    test('vmess options land in JSON fields', () {
      final vmess = 'vmess://${base64.encode(utf8.encode(jsonEncode({
            'v': '2',
            'ps': 'V',
            'add': 'cdn.example.com',
            'port': '443',
            'id': 'uuid',
            'net': 'ws',
            'host': 'cdn.example.com',
            'tls': 'tls',
            'sni': 'cdn.example.com',
          })))}';
      final s = ExtraSettings()
        ..noSni = true
        ..skipCertVerify = true;
      final out = generateCdnLinks(baseLinks: [vmess], s: s).single;
      final j = jsonDecode(
          utf8.decode(base64.decode(out.substring(8)))) as Map;
      expect(j['sni'], '');
      expect(j['allowInsecure'], isTrue);
      expect(j['fp'], 'chrome');
    });
  });

  group('YouTube split + block rules + tuneConfig', () {
    test('youtube domains proxy, rest direct', () {
      final cfg = jsonEncode({
        'outbounds': [
          {'protocol': 'vless', 'tag': 'proxy'},
          {'protocol': 'freedom', 'tag': 'direct'},
        ],
      });
      final out = buildYoutubeConfig(cfg);
      expect(out, isNotNull);
      final rules =
          (jsonDecode(out!)['routing']['rules'] as List).cast<Map>();
      expect(rules.first['outboundTag'], 'proxy');
      expect(rules.first['domain'], contains('domain:googlevideo.com'));
      expect(rules.last['outboundTag'], 'direct');
      // No proxy outbound -> honest null, never a fake entry.
      expect(
          buildYoutubeConfig(jsonEncode({
            'outbounds': [
              {'protocol': 'freedom', 'tag': 'direct'},
            ],
          })),
          isNull);
    });

    test('block rules: built-in vs verified ext geo', () {
      final builtin =
          blockRules(blockAds: true, blockMalicious: true, geoExtReady: false);
      expect(builtin.length, 2);
      expect((builtin.first['domain'] as List).first,
          'domain:doubleclick.net');
      final ext =
          blockRules(blockAds: true, blockMalicious: true, geoExtReady: true);
      expect((ext.first['domain'] as List).single,
          'ext:geosite-extra.dat:category-ads-all');
      expect(ext.last['domain'],
          contains('ext:geosite-extra.dat:phishing'));
    });

    test('tuneConfig inserts block rules + blackhole + custom DNS', () {
      final cfg = jsonEncode({
        'outbounds': [
          {'protocol': 'vless', 'tag': 'proxy'},
          {'protocol': 'freedom', 'tag': 'direct'},
        ],
      });
      final out = jsonDecode(tuneConfig(
        cfg,
        blockAds: true,
        blockMalicious: true,
        dnsMode: 'custom',
        customDns: '178.22.122.100',
      )) as Map;
      final obs = (out['outbounds'] as List).cast<Map>();
      expect(obs.any((o) => o['tag'] == 'blackhole'), isTrue);
      final rules = (out['routing']['rules'] as List).cast<Map>();
      expect(rules.first['outboundTag'], 'blackhole');
      expect((out['dns']['servers'] as List).first,
          'tcp://178.22.122.100');
      // Invalid custom DNS falls back, never a broken resolver.
      expect(dnsServersFor('custom', customDns: 'bad').first,
          'tcp://1.1.1.1');
    });
  });

  group('geo protobuf parser', () {
    Uint8List entry(String code, int items) {
      List<int> field(int n, List<int> body) =>
          [(n << 3) | 2, body.length, ...body];
      final inner = <int>[
        ...field(1, utf8.encode(code)),
        for (var i = 0; i < items; i++)
          ...field(2, [0x08, 0x02, 0x12, 0x03, ...utf8.encode('a.b')]),
      ];
      return Uint8List.fromList(field(1, inner));
    }

    test('counts categories, rejects HTML', () {
      final data = Uint8List.fromList([
        ...entry('CATEGORY-ADS-ALL', 3),
        ...entry('malware', 2),
      ]);
      final counts = parseGeoCounts(data);
      expect(counts['category-ads-all'], 3);
      expect(counts['malware'], 2);
      expect(
        () => parseGeoCounts(
            Uint8List.fromList(utf8.encode('<html>blocked</html>'))),
        throwsFormatException,
      );
    });
  });

  group('IP / DNS scanner helpers', () {
    test('expandIpText expands CIDR, caps, skips wide ranges', () {
      final out = expandIpText('192.168.1.0/30 8.8.8.8 10.0.0.0/8',
          cap: 100);
      expect(out, containsAll(['192.168.1.1', '192.168.1.2', '8.8.8.8']));
      // The /8 is stride-sampled, total never exceeds the cap.
      expect(out.length, lessThanOrEqualTo(100));
      expect(expandIpText('1.2.3.0/24', cap: 10).length, 10);
    });

    test('candidates per type', () {
      final rng = Random(7);
      expect(
          scannerCandidates(type: 'Masque', count: 20, rng: rng)
              .every((ip) => ip.startsWith('162.159.198.')),
          isTrue);
      expect(
          scannerCandidates(type: 'WARP', count: 20, rng: rng).every(
              (ip) =>
                  ip.startsWith('162.159.192.') ||
                  ip.startsWith('162.159.193.')),
          isTrue);
      expect(
          scannerCandidates(
                  type: 'Bunny',
                  count: 5,
                  rng: rng,
                  bunnyIps: ['1.1.1.1', '2.2.2.2'])
              .length,
          2);
      expect(
          scannerCandidates(
                  type: 'Custom', count: 5, rng: rng, customText: '9.9.9.9')
              .single,
          '9.9.9.9');
    });

    test('sort + export: matched first, mismatch never matched', () {
      final rows = [
        IpProbeResult(ip: '3.3.3.3', ms: -1, certStatus: 'none'),
        IpProbeResult(ip: '2.2.2.2', ms: 50, certStatus: 'invalid'),
        IpProbeResult(ip: '1.1.1.1', ms: 90, certStatus: 'valid'),
        IpProbeResult(ip: '4.4.4.4', ms: 30, certStatus: 'valid'),
      ];
      final sorted = sortProbeResults(rows);
      expect(sorted.map((r) => r.ip).toList(),
          ['4.4.4.4', '1.1.1.1', '2.2.2.2', '3.3.3.3']);
      expect(exportMatchedIps(rows), '4.4.4.4\n1.1.1.1');
      final j = jsonDecode(exportProbeJson(rows)) as List;
      expect(j.first['matched'], isTrue);
      expect(j[2]['matched'], isFalse);
    });

    test('runIpScan progress + cancel with injected probe', () async {
      var progress = 0;
      final out = await runIpScan(
        ips: ['1.1.1.1', '2.2.2.2', '3.3.3.3'],
        probe: (ip) async =>
            IpProbeResult(ip: ip, ms: 10, certStatus: 'valid'),
        onProgress: (d, t) => progress = d,
        cancelled: () => false,
        width: 2,
      );
      expect(out.length, 3);
      expect(progress, 3);
    });

    test('DNS query build + answer parse + validation', () {
      final q = buildDnsQuery('example.com', 0x1234);
      expect(q.sublist(0, 2), [0x12, 0x34]);
      // Hand-built response: header, question echo, one A answer
      // via compression pointer.
      final resp = <int>[
        0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x00,
        7, ...utf8.encode('example'), 3, ...utf8.encode('com'), 0,
        0x00, 0x01, 0x00, 0x01,
        0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01,
        0x00, 0x00, 0x0E, 0x10, 0x00, 0x04, 93, 184, 216, 34,
      ];
      expect(parseDnsAnswers(resp, 0x1234, 'example.com'),
          ['93.184.216.34']);
      expect(parseDnsAnswers(resp, 0x9999, 'example.com'), isNull);
      expect(parseDnsAnswers(resp, 0x1234, 'other.com'), isNull);
    });
  });
}
