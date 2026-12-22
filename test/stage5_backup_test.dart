import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';

// Stage 5: backup export strips live secrets by default and
// keeps them only on explicit opt-in. All secret values below
// are fake seeds; the stripped document must contain none of
// them, the full document must contain every one.
void main() {
  const secrets = [
    'FAKE-WARP-PRIVATE-KEY',
    'FAKE-WARP-ACCOUNT-ID',
    'FAKE-MASQUE-PRIVATE-KEY',
    'FAKE-MASQUE-TOKEN',
    'FAKE-AI-KEY',
    'FAKE-GONKA-KEY',
    'FAKE-CF-KEY',
    'FAKE-CF-ACCOUNT',
    'FAKE-REMOTE-KEY',
    'FAKE-REMOTE-URL-TOKEN',
    'FAKE-CUSTOM-PROVIDER-KEY',
    'FAKE-SUB-URL-TOKEN',
    'FAKE-SRC-CACHE-URL-TOKEN',
    'FAKE-LAST-WARP-LINK-KEY',
    'FAKE-SHARED-PROXY-USER',
    'FAKE-SHARED-PROXY-PASS',
    'FAKE-SESSION-LINK',
    'FAKE-CHAT-CONN-LINK',
  ];

  Map<String, dynamic> seededStore() => {
    'lang': 'fa',
    'theme': 'graphite',
    'mode': 'smart',
    'myLinks': ['vless://user@host:443#mine'],
    'favorites': ['vless://user@host:443#mine'],
    'mySubs': ['https://sub.example/FAKE-SUB-URL-TOKEN'],
    'subNames': {'https://sub.example/FAKE-SUB-URL-TOKEN': 'mine'},
    'subLinks': {
      'https://sub.example/FAKE-SUB-URL-TOKEN': ['vless://a@b:443'],
    },
    'subRemoved': {'https://sub.example/FAKE-SUB-URL-TOKEN': <String>[]},
    'subFirst': {'https://sub.example/FAKE-SUB-URL-TOKEN': 1},
    'subUpdated': {'https://sub.example/FAKE-SUB-URL-TOKEN': 2},
    'subInfo': {
      'https://sub.example/FAKE-SUB-URL-TOKEN': {
        'u': 0,
        'd': 0,
        't': 0,
        'e': 0,
        'k': true,
      },
    },
    'bestBySub': {'https://sub.example/FAKE-SUB-URL-TOKEN': 'vless://a@b:443'},
    'srcCache': {
      'https://src.example/FAKE-SRC-CACHE-URL-TOKEN': {
        'label': 'x',
        'links': <String>[],
      },
    },
    'warpAccount': {
      'privateKey': 'FAKE-WARP-PRIVATE-KEY',
      'peerPublicKey': 'peer',
      'endpointHost': 'engage.example',
      'addressV4': '172.16.0.2',
      'addressV6': '',
      'reserved': [1, 2, 3],
      'accountId': 'FAKE-WARP-ACCOUNT-ID',
    },
    'masqueAccount': {
      'privateKey': 'FAKE-MASQUE-PRIVATE-KEY',
      'endpointPublicKey': 'peer',
      'addressV4': '172.16.0.2',
      'addressV6': '',
      'endpoint': 'engage.example',
      'accountId': 'acct',
      'token': 'FAKE-MASQUE-TOKEN',
    },
    'lastWarpLink': 'json:FAKE-LAST-WARP-LINK-KEY',
    'aiApiKey': 'FAKE-AI-KEY',
    'gonkaApiKey': 'FAKE-GONKA-KEY',
    'cfApiKey': 'FAKE-CF-KEY',
    'cfAccountId': 'FAKE-CF-ACCOUNT',
    'aiRemoteKey': 'FAKE-REMOTE-KEY',
    'aiRemoteUrl': 'https://cfg.example/FAKE-REMOTE-URL-TOKEN.json',
    'customProviders': [
      {
        'name': 'Mine',
        'base': 'https://api.example/v1',
        'key': 'FAKE-CUSTOM-PROVIDER-KEY',
        'models': ['m1'],
      },
    ],
    'sharedProxyUser': 'FAKE-SHARED-PROXY-USER',
    'sharedProxyPass': 'FAKE-SHARED-PROXY-PASS',
    'session': {
      'link': 'FAKE-SESSION-LINK',
      'subUrl': 'https://sub.example/FAKE-SUB-URL-TOKEN',
    },
  };

  List<dynamic> seededChats() => [
    {
      'id': 'c1',
      'title': 'chat',
      'msgs': [
        {'u': true, 't': 'hi'},
        {'u': false, 't': 'connected', 'cl': 'FAKE-CHAT-CONN-LINK'},
      ],
    },
  ];

  group('stage5 backup secret stripping', () {
    test('default export contains no secret values', () {
      final text = buildBackup(seededStore(), seededChats());
      for (final secret in secrets) {
        expect(
          text.contains(secret),
          isFalse,
          reason: 'stripped backup leaked $secret',
        );
      }
      final doc = parseBackup(text);
      expect(doc, isNotNull);
      expect(doc!['secretsIncluded'], isFalse);
      final store = doc['store'] as Map<String, dynamic>;
      // User data and settings survive the strip.
      expect(store['myLinks'], ['vless://user@host:443#mine']);
      expect(store['lang'], 'fa');
      expect(store['mySubs'], isEmpty);
      expect(store['warpAccount'], isNull);
      expect(store['masqueAccount'], isNull);
      expect(store['aiApiKey'], '');
      final custom = (store['customProviders'] as List).single as Map;
      expect(custom['name'], 'Mine');
      expect(custom.containsKey('key'), isFalse);
      // Chat titles/texts survive; only the connection link goes.
      final chat = (doc['chats'] as List).single as Map;
      expect(chat['title'], 'chat');
      final msgs = chat['msgs'] as List;
      expect((msgs[1] as Map).containsKey('cl'), isFalse);
      expect((msgs[1] as Map)['t'], 'connected');
    });

    test('explicit full export retains every secret', () {
      final text = buildBackup(
        seededStore(),
        seededChats(),
        includeSecrets: true,
      );
      for (final secret in secrets) {
        expect(
          text.contains(secret),
          isTrue,
          reason: 'full backup lost $secret',
        );
      }
      final doc = parseBackup(text);
      expect(doc, isNotNull);
      expect(doc!['secretsIncluded'], isTrue);
      expect((doc['store'] as Map)['mySubs'], [
        'https://sub.example/FAKE-SUB-URL-TOKEN',
      ]);
    });

    test('stripping never mutates the live store or chats', () {
      final store = seededStore();
      final chats = seededChats();
      buildBackup(store, chats);
      final encoded = jsonEncode({'store': store, 'chats': chats});
      for (final secret in secrets) {
        expect(
          encoded.contains(secret),
          isTrue,
          reason: 'input mutated: $secret gone',
        );
      }
    });

    test('absent fields stay absent (old minimal backups round-trip)', () {
      final store = {
        'myLinks': <String>[],
        'mySubs': <String>[],
        'mode': 'smart',
        'lang': 'en',
        'theme': 'graphite',
      };
      final doc = parseBackup(buildBackup(store, null));
      expect(doc, isNotNull);
      expect(doc!['store'], store);
      expect(doc['chats'], isNull);
    });
  });
}
