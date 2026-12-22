import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/pool_engine.dart';

void main() {
  group('configLooksValid', () {
    test('accepts a vless config in vnext form', () {
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'vless',
              'settings': {
                'vnext': [
                  {
                    'address': '1.2.3.4',
                    'port': 443,
                    'users': [
                      {'id': '11111111-2222-3333-4444-555555555555', 'encryption': 'none'}
                    ]
                  }
                ]
              }
            }
          ]
        })),
        isTrue,
      );
    });

    test('accepts a vless config in flat form', () {
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'vless',
              'settings': {'address': '1.2.3.4', 'port': 443, 'id': 'some-uuid'}
            }
          ]
        })),
        isTrue,
      );
    });

    test('accepts vmess, trojan and shadowsocks with complete fields', () {
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'vmess',
              'settings': {
                'vnext': [
                  {
                    'address': '1.2.3.4',
                    'port': 443,
                    'users': [
                      {'id': 'some-uuid'}
                    ]
                  }
                ]
              }
            }
          ]
        })),
        isTrue,
      );
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'trojan',
              'settings': {'address': '1.2.3.4', 'port': 443, 'password': 'pw'}
            }
          ]
        })),
        isTrue,
      );
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'shadowsocks',
              'settings': {'address': '1.2.3.4', 'port': 8388, 'method': 'aes-256-gcm', 'password': 'pw'}
            }
          ]
        })),
        isTrue,
      );
    });

    test('rejects an empty id, a missing address, empty outbounds and bad JSON', () {
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'vless',
              'settings': {
                'vnext': [
                  {
                    'address': '1.2.3.4',
                    'port': 443,
                    'users': [
                      {'id': ''}
                    ]
                  }
                ]
              }
            }
          ]
        })),
        isFalse,
      );
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'vless',
              'settings': {}
            }
          ]
        })),
        isFalse,
      );
      expect(configLooksValid(jsonEncode({'outbounds': []})), isFalse);
      expect(configLooksValid('not json at all'), isFalse);
    });

    test('is forgiving for unknown protocols with an address and port', () {
      expect(
        configLooksValid(jsonEncode({
          'outbounds': [
            {
              'protocol': 'hysteria2',
              'settings': {'address': '1.2.3.4', 'port': 443}
            }
          ]
        })),
        isTrue,
      );
    });
  });

  group('serverHostFromLink', () {
    test('reads the host of vless, trojan and shadowsocks links', () {
      expect(serverHostFromLink('vless://11111111-2222-3333-4444-555555555555@us.example.com:443?security=tls#US-01'), 'us.example.com');
      expect(serverHostFromLink('trojan://pw@uk.example.com:443#UK-01'), 'uk.example.com');
      expect(serverHostFromLink('ss://YWVzLTI1Ni1nY206cHc=@ss.example.com:8388#SS'), 'ss.example.com');
    });

    test('reads the add field of a vmess link', () {
      final vmess = 'vmess://${base64Encode(utf8.encode(jsonEncode({'v': '2', 'ps': 'TEST', 'add': '5.6.7.8', 'port': '443', 'id': 'some-uuid'})))}';
      expect(serverHostFromLink(vmess), '5.6.7.8');
    });

    test('returns null for garbage', () {
      expect(serverHostFromLink('not a link'), isNull);
    });
  });

  group('parseGeoBody', () {
    test('parses an ip-api answer', () {
      final g = parseGeoBody('{"status":"success","query":"205.252.135.147","country":"Germany","countryCode":"DE","city":"Frankfurt am Main"}');
      expect(g, isNotNull);
      expect(g!['ip'], '205.252.135.147');
      expect(g['loc'], 'Frankfurt am Main, Germany');
      expect(g['cc'], 'DE');
    });

    test('parses an ipwho.is answer', () {
      final g = parseGeoBody('{"ip":"8.8.8.8","country":"United States","country_code":"US","city":"Mountain View"}');
      expect(g, isNotNull);
      expect(g!['ip'], '8.8.8.8');
      expect(g['loc'], 'Mountain View, United States');
      expect(g['cc'], 'US');
    });

    test('rejects a failure status and accepts a plain IPv4 body', () {
      expect(parseGeoBody('{"status":"fail","message":"reserved range"}'), isNull);
      final g = parseGeoBody('46.143.126.1');
      expect(g, isNotNull);
      expect(g!['ip'], '46.143.126.1');
      expect(g['loc'], '');
      expect(g['cc'], '');
    });

    test('parses an ipapi.co answer', () {
      final g = parseGeoBody('{"ip":"203.0.113.7","city":"Istanbul","country_name":"Turkey","country_code":"TR"}');
      expect(g, isNotNull);
      expect(g!['loc'], 'Istanbul, Turkey');
      expect(g['cc'], 'TR');
    });
  });

  group('geoConsensus', () {
    Map<String, String> at(String ip, String loc, String cc) =>
        {'ip': ip, 'loc': loc, 'cc': cc};

    test('two agreeing sources win over one direct-routed answer', () {
      // The Tehran bug shape: one source routed direct reports
      // the phone's real city, the tunnel sources agree on TR.
      final g = geoConsensus([
        at('198.51.100.1', 'Tehran, Iran', 'IR'),
        at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
        at('203.0.113.7', 'Istanbul, TR', 'TR'),
        null,
      ]);
      expect(g, isNotNull);
      expect(g!['cc'], 'tr');
      expect(g['ip'], '203.0.113.7');
      expect(g['loc'], contains('Istanbul'));
    });

    test('a lone located answer is uncertain, never shown', () {
      expect(
        geoConsensus([at('198.51.100.1', 'Tehran, Iran', 'IR'), null, null]),
        isNull,
      );
    });

    test('a tie between countries is unknown, not a guess', () {
      expect(
        geoConsensus([
          at('198.51.100.1', 'Tehran, Iran', 'IR'),
          at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
        ]),
        isNull,
      );
      expect(
        geoConsensus([
          at('198.51.100.1', 'Tehran, Iran', 'IR'),
          at('198.51.100.1', 'Tehran, IR', 'IR'),
          at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
          at('203.0.113.7', 'Istanbul, TR', 'TR'),
        ]),
        isNull,
      );
    });

    test('no strict majority is unknown even with two agreeing', () {
      expect(
        geoConsensus([
          at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
          at('203.0.113.7', 'Istanbul, TR', 'TR'),
          at('198.51.100.1', 'Tehran, Iran', 'IR'),
          at('192.0.2.9', 'Frankfurt, Germany', 'DE'),
        ]),
        isNull,
      );
    });

    test('agreeing Iranian exit is shown when truly measured', () {
      final g = geoConsensus([
        at('198.51.100.1', 'Tehran, Iran', 'IR'),
        at('198.51.100.1', 'Tehran, IR', 'IR'),
        at('198.51.100.1', '', ''),
      ]);
      expect(g, isNotNull);
      expect(g!['cc'], 'ir');
    });

    test('IP-only answers need two agreeing sources', () {
      final g = geoConsensus([
        at('203.0.113.7', '', ''),
        at('203.0.113.7', '', ''),
        null,
      ]);
      expect(g, isNotNull);
      expect(g!['ip'], '203.0.113.7');
      expect(g['loc'], '');
      expect(geoConsensus([at('203.0.113.7', '', '')]), isNull);
      expect(
        geoConsensus([at('203.0.113.7', '', ''), at('192.0.2.9', '', '')]),
        isNull,
      );
    });

    test('empty and failed answers give unknown', () {
      expect(geoConsensus([]), isNull);
      expect(geoConsensus([null, null]), isNull);
      expect(geoConsensus([at('', 'Tehran, Iran', 'IR')]), isNull);
    });
  });

  group('httpBodyFromResponse', () {
    test('decodes a content-length body', () {
      final body = httpBodyFromResponse(
        utf8.encode(
          'HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{"a":1}extra',
        ),
      );
      expect(body, '{"a":1}');
    });

    test('decodes a chunked body', () {
      final body = httpBodyFromResponse(
        utf8.encode(
          'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'
          '5\r\n{"a":\r\n2\r\n1}\r\n0\r\n\r\n',
        ),
      );
      expect(body, '{"a":1}');
    });

    test('rejects non-200 and malformed responses', () {
      expect(
        httpBodyFromResponse(utf8.encode('HTTP/1.1 403 Forbidden\r\n\r\nno')),
        isNull,
      );
      expect(httpBodyFromResponse(utf8.encode('garbage')), isNull);
      expect(
        httpBodyFromResponse(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nx',
          ),
        ),
        isNull,
      );
    });
  });
}
