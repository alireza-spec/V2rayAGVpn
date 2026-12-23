import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/delay_test.dart';
import 'package:v2rayag/engine/import_formats.dart';
import 'package:v2rayag/engine/pool_engine.dart' show extractLinks;

void main() {
  group('delay settings', () {
    test('defaults are url/captive/8/cold', () {
      expect(
        kDefaultDelayTestUrl,
        'http://captive.apple.com/hotspot-detect.html',
      );
      expect(sanitizeDelayTestType(null), 'url');
      expect(sanitizeDelayTestType('tcp'), 'tcp');
      expect(sanitizeDelayTestType('bogus'), 'url');
      expect(sanitizeDelayTimeoutSec(null), 8);
      expect(sanitizeDelayTimeoutSec(1), 2);
      expect(sanitizeDelayTimeoutSec(99), 30);
    });

    test('median of three samples, failures ignored', () {
      expect(medianOfSamples([300, 100, 200]), 200);
      expect(medianOfSamples([100, -1, 300]), 200);
      expect(medianOfSamples([-1, -2]), isNull);
    });

    test('ping output parsing', () {
      expect(parsePingTimes('64 bytes: time=12.4 ms\n64 bytes: time<1 ms'), [
        12,
        1,
      ]);
    });

    test('endpoint from config json shapes', () {
      final vless = jsonEncode({
        'outbounds': [
          {
            'protocol': 'vless',
            'settings': {
              'vnext': [
                {'address': 'example.com', 'port': 443},
              ],
            },
          },
        ],
      });
      expect(endpointFromConfigJson(vless)?.host, 'example.com');
      expect(endpointFromConfigJson(vless)?.port, 443);
      final wg = jsonEncode({
        'outbounds': [
          {
            'protocol': 'wireguard',
            'settings': {
              'peers': [
                {'endpoint': '1.2.3.4:51820'},
              ],
            },
          },
        ],
      });
      expect(endpointFromConfigJson(wg)?.host, '1.2.3.4');
      expect(endpointFromConfigJson('{}'), isNull);
    });

    test('tcp delay against a local server, 3 samples', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sub = server.listen((s) => s.destroy());
      final ms = await tcpDelay(
        DelayEndpoint('127.0.0.1', server.port),
        const Duration(seconds: 2),
      );
      expect(ms, greaterThan(0));
      await sub.cancel();
      await server.close();
    });
  });

  group('import formats', () {
    test('SIP008 converts to ss links', () {
      final links = extractImportedLinks(
        jsonEncode({
          'servers': [
            {
              'server': 'example.com',
              'server_port': 8388,
              'method': 'aes-256-gcm',
              'password': 'secret',
              'remarks': 'My Server',
            },
          ],
        }),
      );
      expect(links, hasLength(1));
      expect(links.single, startsWith('ss://'));
      expect(links.single, contains('@example.com:8388'));
      expect(links.single, endsWith('#My%20Server'));
    });

    test('Clash YAML block and flow proxies convert', () {
      const yaml = '''
proxies:
  - name: "VLESS One"
    type: vless
    server: example.com
    port: 443
    uuid: 11111111-2222-3333-4444-555555555555
    tls: true
    servername: example.com
    network: ws
    ws-opts:
      path: /ws
      headers:
        Host: cdn.example.com
  - {name: SS One, type: ss, server: 1.2.3.4, port: 8388, cipher: aes-128-gcm, password: pw}
  - name: Trojan One
    type: trojan
    server: trojan.example.com
    port: 443
    password: pw2
    sni: trojan.example.com
proxy-groups:
  - name: AUTO
''';
      final links = extractLinks(yaml);
      expect(links, hasLength(3));
      expect(links[0], startsWith('vless://'));
      expect(links[0], contains('type=ws'));
      expect(links[0], contains('host=cdn.example.com'));
      expect(links[1], startsWith('ss://'));
      expect(links[2], startsWith('trojan://'));
    });

    test('WireGuard conf becomes a json entry', () {
      const conf = '''
[Interface]
PrivateKey = aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa=
Address = 10.0.0.2/32
MTU = 1280
[Peer]
PublicKey = bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb=
Endpoint = wg.example.com:51820
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
''';
      final links = extractImportedLinks(conf);
      expect(links, hasLength(1));
      expect(links.single, startsWith('json:'));
      final cfg = jsonDecode(
        utf8.decode(base64Url.decode(links.single.substring(5))),
      ) as Map;
      final outbound = (cfg['outbounds'] as List).first as Map;
      expect(outbound['protocol'], 'wireguard');
    });

    test('plain text imports nothing extra', () {
      expect(extractImportedLinks('hello world'), isEmpty);
    });
  });
}
