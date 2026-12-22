import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/pool_engine.dart';
import 'package:v2rayag/engine/warp.dart';

Uint8List hex(String s) => Uint8List.fromList([
      for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ]);

void main() {
  test('x25519 matches the RFC 7748 test vector', () {
    final pub = x25519PublicKey(hex('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a'));
    expect(pub, hex('8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a'));
  });

  test('warp config json carries wireguard outbound and reserved bytes', () {
    const a = WarpAccount(
      privateKey: 'priv',
      peerPublicKey: 'peer',
      endpointHost: 'engage.cloudflareclient.com:2408',
      addressV4: '172.16.0.2',
      addressV6: '2606:4700:110::2',
      reserved: [1, 2, 3],
      accountId: 'id',
    );
    final j = jsonDecode(warpConfigJson(a)) as Map<String, dynamic>;
    final out = (j['outbounds'] as List).first as Map<String, dynamic>;
    expect(out['protocol'], 'wireguard');
    final st = out['settings'] as Map<String, dynamic>;
    expect(st['reserved'], [1, 2, 3]);
    expect((st['peers'] as List).first['endpoint'], 'engage.cloudflareclient.com:2408');
    final round = WarpAccount.fromJson(a.toJson());
    expect(round?.accountId, 'id');
    expect(round?.reserved, [1, 2, 3]);
  });

  test('p256 scalar one is the generator point and DER prefixes are exact', () {
    final priv = Uint8List(32)..[31] = 1;
    final key = p256KeyPairFromPrivate(priv);
    expect(key.publicX, hex('6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296'));
    expect(key.publicY, hex('4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5'));
    expect(base64.decode(key.privateKeyDerB64).length, 121);
    expect(base64.decode(key.publicKeyDerB64).length, 91);
    expect(key.publicKeyDerB64.startsWith('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE'), true);
  });

  test('masque registration parser accepts flat and wrapped responses', () {
    Map<String, dynamic> response() => {
          'id': 'device-id',
          'token': 'device-token',
          'config': {
            'peers': [
              {
                'public_key': '-----BEGIN PUBLIC KEY-----\nQUJD\n-----END PUBLIC KEY-----',
                'endpoint': {'v4': '162.159.198.2:0', 'host': 'consumer-masque.cloudflareclient.com'},
              }
            ],
            'interface': {
              'addresses': {'v4': '172.16.0.2', 'v6': '2606:4700:110::2'},
            },
          },
        };
    final flat = parseMasqueRegistration(response(), privateKeyDerB64: 'priv');
    final wrapped = parseMasqueRegistration({'result': response()}, privateKeyDerB64: 'priv');
    expect(flat?.endpointPublicKey, 'QUJD');
    expect(flat?.endpoint, '162.159.198.2');
    expect(wrapped?.accountId, 'device-id');
    expect(wrapped?.token, 'device-token');
  });

  test('masque candidates put HTTP/2 TCP before HTTP/3 QUIC', () {
    const a = MasqueAccount(
      privateKey: 'priv',
      endpointPublicKey: 'endpoint-key',
      addressV4: '172.16.0.2',
      addressV6: '2606:4700:110::2',
      endpoint: '162.159.198.2',
      accountId: 'id',
      token: 'token',
    );
    final configs = masqueCandidateConfigs(a);
    Map<String, dynamic> outbound(String cfg) =>
        (jsonDecode(cfg)['outbounds'] as List).first as Map<String, dynamic>;
    String alpn(String cfg) =>
        ((outbound(cfg)['streamSettings'] as Map)['tlsSettings'] as Map)['alpn'].first as String;
    expect(alpn(configs.first), 'h2');
    expect(configs.map(alpn).toList().indexOf('h3'), greaterThan(2));
    final first = outbound(configs.first);
    expect(first['protocol'], 'masque');
    expect(first['tag'], 'proxy');
    final warp = ((first['streamSettings'] as Map)['masqueSettings'] as Map)['warp'] as Map;
    expect(warp['address'], ['172.16.0.2/32', '2606:4700:110::2/128']);
    expect(configLooksValid(configs.first), true);
    expect(jsonServerHostPort(configs.first), (host: '162.159.198.2', port: 443));
    final round = MasqueAccount.fromJson(a.toJson());
    expect(round?.endpoint, a.endpoint);
  });
}
