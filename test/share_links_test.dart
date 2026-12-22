import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart'
    show mergePreservedSecrets, stripBackupStoreSecrets;
import 'package:v2rayag/engine/pool_engine.dart' show decodeJsonLink;
import 'package:v2rayag/ui/share_links.dart';

// End-to-end proof for share links: every format round-trips
// through encode -> paste-in-prose -> planShareImport, and the
// chain plan builds a real two-hop config (dialerProxy), not a
// placeholder. The core's link parser is the one piece that
// cannot run in a unit test (native plugin), so configJsonOf is
// a fixture map from sample links to sample Xray JSON — the
// same shape core.parse returns in the app.

String cfgJson(String host, String protocol) => jsonEncode({
  'inbounds': [
    {
      'tag': 'socks',
      'port': 10808,
      'listen': '127.0.0.1',
      'protocol': 'socks',
      'settings': {'auth': 'noauth'},
    },
  ],
  'outbounds': [
    {
      'tag': 'proxy',
      'protocol': protocol,
      'settings': {
        'vnext': [
          {
            'address': host,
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
      'streamSettings': {'network': 'tcp', 'security': 'tls'},
    },
    {'tag': 'direct', 'protocol': 'freedom', 'settings': {}},
  ],
});

const entryLink =
    'vless://11111111-2222-3333-4444-555555555555@entry.example.com:443?security=tls#Entry';
const exitLink = 'trojan://secretpw@exit.example.com:443?security=tls#Exit';
const thirdLink =
    'vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@third.example.com:8443?security=tls#Third';

String? fixtureJsonOf(String link) => switch (link) {
  entryLink => cfgJson('entry.example.com', 'vless'),
  exitLink => cfgJson('exit.example.com', 'trojan'),
  thirdLink => cfgJson('third.example.com', 'vless'),
  _ => link.startsWith('json:') ? decodeJsonLink(link) : null,
};

void main() {
  group('chain link', () {
    test('round-trips entry, exit and name', () {
      final link = encodeChainLink(
        entryLink,
        exitLink,
        name: 'My Chain زنجیره',
      );
      expect(link, startsWith('chain://'));
      final d = decodeChainLink(link);
      expect(d, isNotNull);
      expect(d!.entry, entryLink);
      expect(d.exit, exitLink);
      expect(d.name, 'My Chain زنجیره');
    });

    test('import builds a real two-hop config', () {
      final link = encodeChainLink(entryLink, exitLink);
      final plan = planShareImport(
        'try this: $link please',
        configJsonOf: fixtureJsonOf,
      );
      expect(plan.rejected, 0);
      expect(plan.configLinks, hasLength(1));
      final built = decodeJsonLink(plan.configLinks.single);
      expect(built, isNotNull);
      final cfg = jsonDecode(built!) as Map<String, dynamic>;
      final outs = cfg['outbounds'] as List;
      // Exit first, dialing through the entry hop.
      expect(outs[0]['tag'], 'proxy');
      expect(outs[0]['protocol'], 'trojan');
      expect(
        outs[0]['streamSettings']['sockopt']['dialerProxy'],
        'chain-entry',
      );
      expect(outs[1]['tag'], 'chain-entry');
      expect(outs[1]['protocol'], 'vless');
      final entryAddr = outs[1]['settings']['vnext'][0]['address'];
      expect(entryAddr, 'entry.example.com');
    });

    test('rejects garbage and non-config hops', () {
      expect(decodeChainLink('chain://aaaa'), isNull);
      expect(
        decodeChainLink(encodeChainLink('https://example.com/sub', exitLink)),
        isNull,
      );
      final plan = planShareImport('chain://aaaa', configJsonOf: fixtureJsonOf);
      expect(plan.configLinks, isEmpty);
      expect(plan.rejected, 1);
    });

    test('chain of a JSON config imports too', () {
      final jsonLink =
          'json:${base64Url.encode(utf8.encode(cfgJson('json.example.com', 'vless')))}';
      final link = encodeChainLink(jsonLink, exitLink);
      final plan = planShareImport(link, configJsonOf: fixtureJsonOf);
      expect(plan.rejected, 0);
      expect(plan.configLinks, hasLength(1));
    });
  });

  group('json share link', () {
    test('round-trips and imports to a stored json config', () {
      final link = encodeJsonShareLink(
        cfgJson('json.example.com', 'vless'),
        name: 'J',
      );
      expect(link, startsWith('json://'));
      final d = decodeJsonShareLink(link);
      expect(d, isNotNull);
      expect(d!.name, 'J');
      final plan = planShareImport(link, configJsonOf: fixtureJsonOf);
      expect(plan.configLinks, hasLength(1));
      final stored = decodeJsonLink(plan.configLinks.single);
      expect(stored, contains('json.example.com'));
    });

    test('rejects non-config JSON', () {
      final link = encodeJsonShareLink('{"hello": 1}');
      expect(decodeJsonShareLink(link), isNull);
      final plan = planShareImport(link, configJsonOf: fixtureJsonOf);
      expect(plan.configLinks, isEmpty);
      expect(plan.rejected, 1);
    });
  });

  group('bundle link', () {
    test('multi-config round-trip, duplicates removed on import', () {
      final link = encodeBundleLink([
        entryLink,
        exitLink,
        entryLink,
        thirdLink,
      ], name: 'pack');
      final d = decodeBundleLink(link);
      expect(d!.links, hasLength(4));
      expect(d.name, 'pack');
      final plan = planShareImport(link, configJsonOf: fixtureJsonOf);
      expect(plan.configLinks, [entryLink, exitLink, thirdLink]);
      expect(plan.rejected, 0);
    });

    test('expands chain and json links inside a bundle', () {
      final link = encodeBundleLink([
        thirdLink,
        encodeChainLink(entryLink, exitLink),
        encodeJsonShareLink(cfgJson('json.example.com', 'vless')),
      ]);
      final plan = planShareImport(link, configJsonOf: fixtureJsonOf);
      expect(plan.rejected, 0);
      expect(plan.configLinks, hasLength(3));
      expect(plan.configLinks[0], thirdLink);
      expect(plan.configLinks[1], startsWith('json:'));
      expect(plan.configLinks[2], startsWith('json:'));
    });

    test('bundle inside a bundle is rejected, not recursed', () {
      final inner = encodeBundleLink([entryLink]);
      final outer = encodeBundleLink([inner, thirdLink]);
      final plan = planShareImport(outer, configJsonOf: fixtureJsonOf);
      expect(plan.configLinks, [thirdLink]);
      expect(plan.rejected, 1);
    });

    test('empty bundle is invalid', () {
      expect(decodeBundleLink(encodeBundleLink([])), isNull);
    });
  });

  group('psiphon link', () {
    const share = PsiphonShare(
      mode: 'combo',
      country: 'DE',
      comboUseApp: false,
      comboLinks: '$entryLink\n$exitLink',
      proxyCustom: true,
      proxyIp: '127.0.0.1',
      proxyPort: '1080',
    );

    test('round-trips every field', () {
      final link = encodePsiphonLink(share);
      expect(link, startsWith('psiphon://'));
      final d = decodePsiphonLink(link);
      expect(d, isNotNull);
      expect(d!.mode, 'combo');
      expect(d.country, 'DE');
      expect(d.comboUseApp, isFalse);
      expect(d.comboLinks, share.comboLinks);
      expect(d.proxyCustom, isTrue);
      expect(d.proxyIp, '127.0.0.1');
      expect(d.proxyPort, '1080');
    });

    test('import plan carries the settings', () {
      final plan = planShareImport(
        'setup: ${encodePsiphonLink(share)}',
        configJsonOf: fixtureJsonOf,
      );
      expect(plan.psiphon, isNotNull);
      expect(plan.psiphon!.mode, 'combo');
      expect(plan.configLinks, isEmpty);
    });

    test('rejects bad mode, country and port', () {
      PsiphonShare variant({
        String mode = 'vpn',
        String country = '',
        String port = '',
      }) => PsiphonShare(
        mode: mode,
        country: country,
        comboUseApp: true,
        comboLinks: '',
        proxyCustom: false,
        proxyIp: '',
        proxyPort: port,
      );
      expect(
        decodePsiphonLink(encodePsiphonLink(variant(mode: 'turbo'))),
        isNull,
      );
      expect(
        decodePsiphonLink(encodePsiphonLink(variant(country: 'DEU'))),
        isNull,
      );
      expect(
        decodePsiphonLink(encodePsiphonLink(variant(port: '99999'))),
        isNull,
      );
      expect(
        decodePsiphonLink(encodePsiphonLink(variant(country: 'de')))!.country,
        'DE',
      );
    });
  });

  group('telegram proxy', () {
    const secret = '0123456789abcdef0123456789abcdef';
    const proxy = TgProxy(
      name: 'mine',
      server: 'proxy.example.com',
      port: 443,
      secret: secret,
    );

    test('t.me and tg links parse back to the same proxy', () {
      final a = parseTgProxyLink(proxy.tmeLink);
      final b = parseTgProxyLink(proxy.tgLink);
      expect(a, isNotNull);
      expect(b, isNotNull);
      expect(a!.server, proxy.server);
      expect(a.port, proxy.port);
      expect(a.secret, secret);
      expect(b!.id, a.id);
    });

    test('extracts from prose and deduplicates', () {
      final text = 'use ${proxy.tmeLink}, or ${proxy.tgLink} instead.';
      final found = extractTgProxyLinks(text);
      expect(found, hasLength(1));
      expect(found.single.server, 'proxy.example.com');
    });

    test('ee-prefixed and base64url secrets are accepted', () {
      final ee = 'ee$secret${'aabbccdd' * 4}';
      expect(isValidTgSecret(ee), isTrue);
      expect(isValidTgSecret('AbCdEfGhIjKlMnOpQrStUv'), isTrue);
    });

    test('invalid entries are refused', () {
      expect(isValidTgSecret('short'), isFalse);
      expect(isValidTgSecret('not a secret!!'), isFalse);
      expect(isValidProxyHost('https://proxy.example.com'), isFalse);
      expect(isValidProxyHost('proxy.example.com:443'), isFalse);
      expect(isValidProxyHost('203.0.113.9'), isTrue);
      expect(
        parseTgProxyLink(
          'https://t.me/proxy?server=proxy.example.com&port=443&secret=short',
        ),
        isNull,
      );
      expect(parseTgProxyLink('https://t.me/V2rayAG'), isNull);
      expect(
        parseTgProxyLink(
          'https://example.com/proxy?server=a.example.com&port=443&secret=$secret',
        ),
        isNull,
      );
    });

    test('stored map round-trips; secret-free map is dropped', () {
      expect(TgProxy.fromJson(proxy.toJson())!.id, proxy.id);
      final stripped = Map<String, dynamic>.from(proxy.toJson())
        ..remove('secret');
      expect(TgProxy.fromJson(stripped), isNull);
    });

    test('TCP probe really connects, and really fails', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final ok = await tcpProbeMs('127.0.0.1', server.port);
      expect(ok, greaterThanOrEqualTo(0));
      final port = server.port;
      await server.close();
      final dead = await tcpProbeMs(
        '127.0.0.1',
        port,
        timeout: const Duration(seconds: 2),
      );
      expect(dead, -1);
    });
  });

  group('mixed paste', () {
    test('one block imports configs, psiphon and telegram together', () {
      const secret = '0123456789abcdef0123456789abcdef';
      final text = [
        encodeBundleLink([entryLink, thirdLink]),
        encodePsiphonLink(
          const PsiphonShare(
            mode: 'vpn',
            country: '',
            comboUseApp: true,
            comboLinks: '',
            proxyCustom: false,
            proxyIp: '',
            proxyPort: '',
          ),
        ),
        'https://t.me/proxy?server=proxy.example.com&port=443&secret=$secret',
        'chain://garbage',
      ].join('\n');
      final plan = planShareImport(text, configJsonOf: fixtureJsonOf);
      expect(plan.configLinks, [entryLink, thirdLink]);
      expect(plan.psiphon, isNotNull);
      expect(plan.tgProxies, hasLength(1));
      expect(plan.rejected, 1);
    });

    test('extractShareLinks ignores plain configs and subs', () {
      final text =
          '$entryLink https://example.com/sub ${encodeBundleLink([exitLink])}.';
      final found = extractShareLinks(text);
      expect(found, hasLength(1));
      expect(found.single, startsWith('bundle://'));
    });
  });

  group('move and reorder', () {
    test('move relocates, copy keeps, duplicates never enter twice', () {
      final source = [entryLink, exitLink, thirdLink];
      final dest = [exitLink];
      final r = moveLinksBetween(source, dest, [
        entryLink,
        exitLink,
      ], move: true);
      expect(r.added, 1);
      expect(r.removed, 2);
      expect(source, [thirdLink]);
      expect(dest, [exitLink, entryLink]);

      final r2 = moveLinksBetween(source, dest, [thirdLink], move: false);
      expect(r2.added, 1);
      expect(r2.removed, 0);
      expect(source, [thirdLink]);
      expect(dest, [exitLink, entryLink, thirdLink]);
    });

    test('moving within the same list is a no-op', () {
      final list = [entryLink, exitLink];
      final r = moveLinksBetween(list, list, [entryLink], move: true);
      expect(r.added, 0);
      expect(r.removed, 0);
      expect(list, [entryLink, exitLink]);
    });

    test('reorder moves down, up and to the end', () {
      final list = ['a', 'b', 'c', 'd'];
      reorderInPlace(list, 0, 2);
      expect(list, ['b', 'c', 'a', 'd']);
      reorderInPlace(list, 3, 0);
      expect(list, ['d', 'b', 'c', 'a']);
      reorderInPlace(list, 0, 3);
      expect(list, ['b', 'c', 'a', 'd']);
      reorderInPlace(list, 9, 0);
      expect(list, ['b', 'c', 'a', 'd']);
    });
  });

  group('backup interaction', () {
    test(
      'secret-free backup scrubs proxy secrets; restore keeps current proxies',
      () {
        final store = {
          'myLinks': <String>[],
          'tgProxies': [
            {
              'name': 'mine',
              'server': 'proxy.example.com',
              'port': 443,
              'secret': '0123456789abcdef0123456789abcdef',
            },
          ],
        };
        final stripped = stripBackupStoreSecrets(store);
        expect(jsonEncode(stripped), isNot(contains('0123456789abcdef')));
        final merged = mergePreservedSecrets(stripped, store);
        expect(jsonEncode(merged), contains('0123456789abcdef'));
      },
    );
  });

  group('isConfigLink', () {
    test('accepts share links and internal json, rejects the rest', () {
      expect(isConfigLink(entryLink), isTrue);
      expect(isConfigLink(exitLink), isTrue);
      expect(
        isConfigLink('ss://YWVzLTI1Ni1nY206cHc@host.example.com:8388#x'),
        isTrue,
      );
      final jsonLink =
          'json:${base64Url.encode(utf8.encode(cfgJson('a.example.com', 'vless')))}';
      expect(isConfigLink(jsonLink), isTrue);
      expect(isConfigLink('https://example.com/sub'), isFalse);
      expect(isConfigLink(encodeBundleLink([entryLink])), isFalse);
      expect(isConfigLink('json://aaaa'), isFalse);
    });
  });
}
