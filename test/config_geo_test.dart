import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/pool_engine.dart';

void main() {
  group('configLooksValid', () {
    test('accepts a vless config in vnext form', () {
      expect(
        configLooksValid(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'vless',
                'settings': {
                  'vnext': [
                    {
                      'address': '1.2.3.4',
                      'port': 443,
                      'users': [
                        {
                          'id': '11111111-2222-3333-4444-555555555555',
                          'encryption': 'none',
                        },
                      ],
                    },
                  ],
                },
              },
            ],
          }),
        ),
        isTrue,
      );
    });

    test('accepts a vless config in flat form', () {
      expect(
        configLooksValid(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'vless',
                'settings': {
                  'address': '1.2.3.4',
                  'port': 443,
                  'id': 'some-uuid',
                },
              },
            ],
          }),
        ),
        isTrue,
      );
    });

    test('accepts vmess, trojan and shadowsocks with complete fields', () {
      expect(
        configLooksValid(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'vmess',
                'settings': {
                  'vnext': [
                    {
                      'address': '1.2.3.4',
                      'port': 443,
                      'users': [
                        {'id': 'some-uuid'},
                      ],
                    },
                  ],
                },
              },
            ],
          }),
        ),
        isTrue,
      );
      expect(
        configLooksValid(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'trojan',
                'settings': {
                  'address': '1.2.3.4',
                  'port': 443,
                  'password': 'pw',
                },
              },
            ],
          }),
        ),
        isTrue,
      );
      expect(
        configLooksValid(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'shadowsocks',
                'settings': {
                  'address': '1.2.3.4',
                  'port': 8388,
                  'method': 'aes-256-gcm',
                  'password': 'pw',
                },
              },
            ],
          }),
        ),
        isTrue,
      );
    });

    test(
      'rejects an empty id, a missing address, empty outbounds and bad JSON',
      () {
        expect(
          configLooksValid(
            jsonEncode({
              'outbounds': [
                {
                  'protocol': 'vless',
                  'settings': {
                    'vnext': [
                      {
                        'address': '1.2.3.4',
                        'port': 443,
                        'users': [
                          {'id': ''},
                        ],
                      },
                    ],
                  },
                },
              ],
            }),
          ),
          isFalse,
        );
        expect(
          configLooksValid(
            jsonEncode({
              'outbounds': [
                {'protocol': 'vless', 'settings': {}},
              ],
            }),
          ),
          isFalse,
        );
        expect(configLooksValid(jsonEncode({'outbounds': []})), isFalse);
        expect(configLooksValid('not json at all'), isFalse);
      },
    );

    test('is forgiving for unknown protocols with an address and port', () {
      expect(
        configLooksValid(
          jsonEncode({
            'outbounds': [
              {
                'protocol': 'hysteria2',
                'settings': {'address': '1.2.3.4', 'port': 443},
              },
            ],
          }),
        ),
        isTrue,
      );
    });
  });

  group('serverHostFromLink', () {
    test('reads the host of vless, trojan and shadowsocks links', () {
      expect(
        serverHostFromLink(
          'vless://11111111-2222-3333-4444-555555555555@us.example.com:443?security=tls#US-01',
        ),
        'us.example.com',
      );
      expect(
        serverHostFromLink('trojan://pw@uk.example.com:443#UK-01'),
        'uk.example.com',
      );
      expect(
        serverHostFromLink('ss://YWVzLTI1Ni1nY206cHc=@ss.example.com:8388#SS'),
        'ss.example.com',
      );
    });

    test('reads the add field of a vmess link', () {
      final vmess =
          'vmess://${base64Encode(utf8.encode(jsonEncode({'v': '2', 'ps': 'TEST', 'add': '5.6.7.8', 'port': '443', 'id': 'some-uuid'})))}';
      expect(serverHostFromLink(vmess), '5.6.7.8');
    });

    test('returns null for garbage', () {
      expect(serverHostFromLink('not a link'), isNull);
    });
  });

  group('parseGeoBody', () {
    test('parses an ip-api answer', () {
      final g = parseGeoBody(
        '{"status":"success","query":"205.252.135.147","country":"Germany","countryCode":"DE","city":"Frankfurt am Main"}',
      );
      expect(g, isNotNull);
      expect(g!['ip'], '205.252.135.147');
      expect(g['loc'], 'Frankfurt am Main, Germany');
      expect(g['cc'], 'DE');
    });

    test('parses an ipwho.is answer', () {
      final g = parseGeoBody(
        '{"ip":"8.8.8.8","country":"United States","country_code":"US","city":"Mountain View"}',
      );
      expect(g, isNotNull);
      expect(g!['ip'], '8.8.8.8');
      expect(g['loc'], 'Mountain View, United States');
      expect(g['cc'], 'US');
    });

    test('rejects a failure status and accepts a plain IPv4 body', () {
      expect(
        parseGeoBody('{"status":"fail","message":"reserved range"}'),
        isNull,
      );
      final g = parseGeoBody('46.143.126.1');
      expect(g, isNotNull);
      expect(g!['ip'], '46.143.126.1');
      expect(g['loc'], '');
      expect(g['cc'], '');
    });

    test('parses an ipapi.co answer', () {
      final g = parseGeoBody(
        '{"ip":"203.0.113.7","city":"Istanbul","country_name":"Turkey","country_code":"TR"}',
      );
      expect(g, isNotNull);
      expect(g!['loc'], 'Istanbul, Turkey');
      expect(g['cc'], 'TR');
    });
  });

  group('geoConsensus', () {
    Map<String, String> at(String ip, String loc, String cc) => {
      'ip': ip,
      'loc': loc,
      'cc': cc,
    };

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

    test('a lone located answer through the tunnel is shown', () {
      final g = geoConsensus([
        at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
        null,
        null,
      ]);
      expect(g, isNotNull);
      expect(g!['cc'], 'tr');
      expect(g['ip'], '203.0.113.7');
    });

    test('a tie between countries is unknown, not a guess', () {
      // Tie: IP-only when the IP is agreed, else unknown.
      expect(
        geoConsensus([
          at('198.51.100.1', 'Tehran, Iran', 'IR'),
          at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
        ]),
        isNull,
      );
      final tied = geoConsensus([
        at('198.51.100.1', 'Tehran, Iran', 'IR'),
        at('198.51.100.1', 'Tehran, IR', 'IR'),
        at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
        at('203.0.113.7', 'Istanbul, TR', 'TR'),
      ]);
      // Country tie: no guessed city (loc empty), retry continues.
      expect(tied?['loc'] ?? '', '');
    });

    test('plurality wins without strict majority', () {
      final g = geoConsensus([
        at('203.0.113.7', 'Istanbul, Turkey', 'TR'),
        at('203.0.113.7', 'Istanbul, TR', 'TR'),
        at('198.51.100.1', 'Tehran, Iran', 'IR'),
        at('192.0.2.9', 'Frankfurt, Germany', 'DE'),
      ]);
      expect(g, isNotNull);
      expect(g!['cc'], 'tr');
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

    test('IP-only answers: agreeing or lone IP shown, conflict unknown', () {
      final g = geoConsensus([
        at('203.0.113.7', '', ''),
        at('203.0.113.7', '', ''),
        null,
      ]);
      expect(g, isNotNull);
      expect(g!['ip'], '203.0.113.7');
      expect(g['loc'], '');
      expect(geoConsensus([at('203.0.113.7', '', '')])!['ip'], '203.0.113.7');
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
        utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{"a":1}extra'),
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

  group('ensureLocalInbounds', () {
    String pluginCfg() => jsonEncode({
      'inbounds': [
        {
          'tag': 'in_proxy',
          'listen': '127.0.0.1',
          'port': 10807,
          'protocol': 'socks',
          'settings': {'auth': 'noauth', 'udp': true},
        },
      ],
      'outbounds': [
        {'protocol': 'vless', 'tag': 'proxy'},
      ],
    });

    test('adds known-auth loopback SOCKS+HTTP, keeps tun2socks inbound', () {
      final j = jsonDecode(
        ensureLocalInbounds(pluginCfg(), user: 'u1', pass: 'p1'),
      ) as Map<String, dynamic>;
      final inbounds = (j['inbounds'] as List).cast<Map>();
      expect(inbounds.length, 3);
      final socks = inbounds.singleWhere((i) => i['port'] == kLocalSocksPort);
      expect(socks['tag'], 'socks-in');
      expect(socks['listen'], '127.0.0.1');
      expect(socks['protocol'], 'socks');
      expect(socks['settings']['auth'], 'password');
      expect(socks['settings']['accounts'], [
        {'user': 'u1', 'pass': 'p1'},
      ]);
      final http = inbounds.singleWhere((i) => i['port'] == kLocalHttpPort);
      expect(http['tag'], 'http-in');
      expect(http['listen'], '127.0.0.1');
      expect(http['protocol'], 'http');
      expect(http['settings']['accounts'], [
        {'user': 'u1', 'pass': 'p1'},
      ]);
      // The plugin's own tun2socks inbound is untouched.
      expect(inbounds.any((i) => i['port'] == 10807), isTrue);
    });

    test('normalizes an existing inbound on the known port, idempotent', () {
      final once = ensureLocalInbounds(pluginCfg(), user: 'u1', pass: 'p1');
      final twice = ensureLocalInbounds(once, user: 'u2', pass: 'p2');
      final j = jsonDecode(twice) as Map<String, dynamic>;
      final inbounds = (j['inbounds'] as List).cast<Map>();
      expect(inbounds.length, 3);
      final socks = inbounds.singleWhere((i) => i['port'] == kLocalSocksPort);
      expect(socks['settings']['accounts'], [
        {'user': 'u2', 'pass': 'p2'},
      ]);
    });

    test('never breaks a start on bad JSON', () {
      expect(ensureLocalInbounds('not json', user: 'u', pass: 'p'), 'not json');
      expect(ensureLocalInbounds('[1]', user: 'u', pass: 'p'), '[1]');
    });
  });

  group('dedupeCandidates', () {
    Candidate cand(
      String link,
      String remark, {
      String host = 'tr.example.com',
      int port = 443,
      String uuid = '11111111-2222-3333-4444-555555555555',
      String network = 'tcp',
      String security = 'reality',
      String sni = 'www.example.com',
    }) => Candidate(
      link,
      remark,
      jsonEncode({
        'outbounds': [
          {
            'protocol': 'vless',
            'tag': 'proxy',
            'settings': {
              'vnext': [
                {
                  'address': host,
                  'port': port,
                  'users': [
                    {'id': uuid, 'encryption': 'none'},
                  ],
                },
              ],
            },
            'streamSettings': {
              'network': network,
              'security': security,
              'realitySettings': {'serverName': sni, 'publicKey': 'pk'},
            },
          },
        ],
      }),
      const SubInfo(url: ''),
    );

    test('10 copies of one server collapse to one (TR Gaming log shape)', () {
      final copies = [
        for (var i = 0; i < 10; i++)
          cand(
            'vless://uuid@tr.example.com:443?fp=chrome$i#TR Gaming $i',
            'TR Gaming',
          ),
      ];
      final out = dedupeCandidates(copies);
      expect(out.length, 1);
    });

    test('distinct endpoint, credential or transport stays distinct', () {
      final out = dedupeCandidates([
        cand('a', 'A'),
        cand('b', 'B', host: 'de.example.com'),
        cand('c', 'C', port: 8443),
        cand('d', 'D', uuid: '99999999-8888-7777-6666-555555555555'),
        cand('e', 'E', network: 'ws', security: 'tls'),
        cand('f', 'F', sni: 'other.example.com'),
      ]);
      expect(out.length, 6);
    });

    test('attempt set is not filled by duplicates of one server', () {
      final ranked = [
        for (var i = 0; i < 10; i++)
          cand('vless://x$i', 'TR Gaming')..delayMs = 100 + i,
        cand('other', 'Other', host: 'de.example.com')..delayMs = 500,
      ];
      final out = selectAttemptCandidates(ranked, maxAttempts: 8);
      expect(out.length, 2);
      expect(out.map((c) => c.remark), contains('Other'));
    });
  });

  group('geo retry schedule', () {
    test('backoff grows and is bounded', () {
      expect(kGeoRetryDelays.length, greaterThanOrEqualTo(3));
      for (var i = 1; i < kGeoRetryDelays.length; i++) {
        expect(kGeoRetryDelays[i], greaterThan(kGeoRetryDelays[i - 1]));
      }
    });
  });
}
