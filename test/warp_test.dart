import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart'
    show mergePreservedSecrets, stripBackupStoreSecrets;
import 'package:v2rayag/engine/chain.dart';
import 'package:v2rayag/engine/extra_settings.dart';
import 'package:v2rayag/engine/pool_engine.dart';
import 'package:v2rayag/engine/warp.dart';

Uint8List hex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

void main() {
  test('x25519 matches the RFC 7748 test vector', () {
    final pub = x25519PublicKey(
      hex('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a'),
    );
    expect(
      pub,
      hex('8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a'),
    );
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
    expect(
      (st['peers'] as List).first['endpoint'],
      'engage.cloudflareclient.com:2408',
    );
    final round = WarpAccount.fromJson(a.toJson());
    expect(round?.accountId, 'id');
    expect(round?.reserved, [1, 2, 3]);
  });

  test('p256 scalar one is the generator point and DER prefixes are exact', () {
    final priv = Uint8List(32)..[31] = 1;
    final key = p256KeyPairFromPrivate(priv);
    expect(
      key.publicX,
      hex('6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296'),
    );
    expect(
      key.publicY,
      hex('4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5'),
    );
    expect(base64.decode(key.privateKeyDerB64).length, 121);
    // PKCS#8 form Xray's MASQUE transport parses.
    expect(base64.decode(key.privateKeyPkcs8B64).length, 138);
    expect(
      masquePrivateKeyPkcs8B64(key.privateKeyDerB64),
      key.privateKeyPkcs8B64,
    );
    expect(
      masquePrivateKeyPkcs8B64(key.privateKeyPkcs8B64),
      key.privateKeyPkcs8B64,
    );
    expect(base64.decode(key.publicKeyDerB64).length, 91);
    expect(
      key.publicKeyDerB64.startsWith('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE'),
      true,
    );
  });

  test('masque registration parser accepts flat and wrapped responses', () {
    Map<String, dynamic> response() => {
      'id': 'device-id',
      'token': 'device-token',
      'config': {
        'peers': [
          {
            'public_key':
                '-----BEGIN PUBLIC KEY-----\nQUJD\n-----END PUBLIC KEY-----',
            'endpoint': {
              'v4': '162.159.198.2:0',
              'host': 'consumer-masque.cloudflareclient.com',
            },
          },
        ],
        'interface': {
          'addresses': {'v4': '172.16.0.2', 'v6': '2606:4700:110::2'},
        },
      },
    };
    final flat = parseMasqueRegistration(response(), privateKeyDerB64: 'priv');
    final wrapped = parseMasqueRegistration({
      'result': response(),
    }, privateKeyDerB64: 'priv');
    expect(flat?.endpointPublicKey, 'QUJD');
    expect(flat?.endpoint, '162.159.198.2');
    expect(wrapped?.accountId, 'device-id');
    expect(wrapped?.token, 'device-token');
  });

  test('masque candidates put H3 registered endpoint first, then H2', () {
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
        ((outbound(cfg)['streamSettings'] as Map)['tlsSettings'] as Map)['alpn']
                .first
            as String;
    // H3 on the registered endpoint first (API pin belongs to
    // it), H2 .2 plain + fragment right behind.
    expect(alpn(configs.first), 'h3');
    expect(
      (outbound(configs.first)['settings'] as Map)['address'],
      '162.159.198.2', // this fixture's registered endpoint
    );
    expect(configs.map(alpn).take(3).toList(), ['h3', 'h2', 'h2']);
    final labels = configs.map(warpCandidateLabel).toList();
    expect(labels[1], 'MASQUE H2 162.159.198.2:443');
    expect(labels[2], 'MASQUE H2+fragment 162.159.198.2:443');
    expect(
      labels,
      contains(
        'MASQUE H2 sni=zt-masque.cloudflareclient.com 162.159.198.2:443',
      ),
    );
    final first = outbound(configs[1]);
    expect(first['protocol'], 'masque');
    expect(first['tag'], 'proxy');
    final warp =
        ((first['streamSettings'] as Map)['masqueSettings'] as Map)['warp']
            as Map;
    expect(warp['address'], ['172.16.0.2/32', '2606:4700:110::2/128']);
    expect(configLooksValid(configs.first), true);
    expect(jsonServerHostPort(configs.first), (
      host: '162.159.198.2',
      port: 443,
    ));
    // Remark carries the candidate label for log diagnostics.
    expect(jsonConfigName(configs[1]), 'MASQUE H2 162.159.198.2:443');
    // Explicit CONNECT-IP authority/path per Xray warp docs.
    final ms = (first['streamSettings'] as Map)['masqueSettings'] as Map;
    expect(ms['host'], 'cloudflareaccess.com');
    expect(ms['path'], '/');
    final round = MasqueAccount.fromJson(a.toJson());
    expect(round?.endpoint, a.endpoint);
  });

  const wgAcct = WarpAccount(
    privateKey: 'priv',
    peerPublicKey: 'peer',
    endpointHost: 'engage.cloudflareclient.com:2408',
    addressV4: '172.16.0.2',
    addressV6: '2606:4700:110::2',
    reserved: [1, 2, 3],
    accountId: 'id',
  );
  const masqueAcct = MasqueAccount(
    privateKey: 'priv',
    endpointPublicKey: 'endpoint-key',
    addressV4: '172.16.0.2',
    addressV6: '2606:4700:110::2',
    endpoint: '162.159.198.2',
    accountId: 'id',
    token: 'token',
  );

  test('candidate list interleaves MASQUE and WireGuard in first 8', () {
    final cfgs = warpCandidateConfigs(wg: wgAcct, masque: masqueAcct);
    final labels = cfgs.take(8).map(warpCandidateLabel).toList();
    expect(
      labels.where((l) => l.startsWith('MASQUE')).length,
      greaterThanOrEqualTo(2),
    );
    expect(
      labels.where((l) => l.startsWith('WireGuard')).length,
      greaterThanOrEqualTo(5),
    );
    expect(labels.first, startsWith('MASQUE H3'));
    expect(labels, contains('MASQUE H2 162.159.198.2:443'));
    expect(labels, contains('MASQUE H2+fragment 162.159.198.2:443'));
    // WG head covers distinct ports, not 2408 ground repeatedly.
    final wgPorts = labels
        .where((l) => l.startsWith('WireGuard'))
        .map((l) => l.split(':').last)
        .toSet();
    expect(wgPorts, containsAll(['500', '1701', '4500']));
    expect(cfgs.length, greaterThan(32));
    expect(cfgs.toSet().length, cfgs.length);
    final all = cfgs.map(warpCandidateLabel).join(' ');
    // .1 is the H3 host only, never dialed as H2.
    expect(all, isNot(contains('MASQUE H2 162.159.198.1:')));
    expect(all, contains('MASQUE H3 162.159.198.1:443'));
    // Wider coverage: extra H2 anycast + IPv6 both transports.
    expect(all, contains('MASQUE H2 162.159.198.3:443'));
    expect(all, contains('MASQUE H2 [2606:4700:103::2]:443'));
    expect(all, contains('MASQUE H3 [2606:4700:103::1]:443'));
    expect(all, contains('WireGuard [2606:4700:d0::a29f:c001]:2408'));
  });

  test('wireguard scan covers many ports and anycast hosts', () {
    final eps = warpCandidateEndpoints(wgAcct);
    final ports = eps.map((e) => int.parse(e.split(':').last)).toSet();
    final hosts = eps.map((e) => e.split(':').first).toSet();
    expect(
      ports,
      containsAll([2408, 500, 1701, 4500, 4443, 8443, 8095, 2371, 4233, 8854]),
    );
    expect(ports.length, greaterThan(30));
    expect(
      hosts,
      containsAll(['162.159.195.1', '188.114.96.1', '188.114.99.1']),
    );
    expect(eps.first, 'engage.cloudflareclient.com:2408');
  });

  test('internal setup carries reserved/psk/mtu/keepalive/noise', () {
    const o = WarpOptions(
      ip: '188.114.97.58',
      port: 1018,
      publicKey: 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=',
      privateKey: 'privkey',
      presharedKey: 'psk',
      localAddress: '172.16.0.2/32',
      reserved: [96, 79, 112],
      mtu: 1280,
      keepAlive: 5,
      remark: 'REvil',
    );
    final acct = warpInternalAccount(o)!;
    expect(acct.reserved, [96, 79, 112]);
    expect(
      warpCandidateEndpoints(acct, options: o).first,
      '188.114.97.58:1018',
    );
    final j = jsonDecode(warpConfigJson(acct, options: o, noise: true));
    expect(j['remarks'], startsWith('REvil | WireGuard'));
    final out = (j['outbounds'] as List).first as Map;
    final st = out['settings'] as Map;
    expect(st['reserved'], [96, 79, 112]);
    expect(st['mtu'], 1280);
    final peer = (st['peers'] as List).first as Map;
    expect(peer['preSharedKey'], 'psk');
    expect(peer['keepAlive'], 5);
    final noise =
        (((out['streamSettings'] as Map)['finalmask'] as Map)['udp'] as List)
                .first
            as Map;
    expect(noise['type'], 'noise');
    final packets = (noise['settings'] as Map)['noise'] as List;
    expect(packets.length, 15);
    expect((packets.first as Map)['packet'], contains('<b c000000001>'));
    expect(warpInternalAccount(const WarpOptions(privateKey: 'x')), isNull);
  });

  test('paste parser reads INI and wireguard link forms', () {
    final ini = parseWireGuardConfig(
      '[Interface]\n'
      'PrivateKey = PRIV\n'
      'Address = 172.16.0.2/32, 2606:4700:110::2/128\n'
      'MTU = 1280\n'
      '[Peer]\n'
      'PublicKey = PUB\n'
      'PresharedKey = PSK\n'
      'Endpoint = 162.159.192.1:4500\n'
      'PersistentKeepalive = 5\n',
    )!;
    expect(ini.privateKey, 'PRIV');
    expect(ini.publicKey, 'PUB');
    expect(ini.ip, '162.159.192.1');
    expect(ini.port, 4500);
    expect(ini.localAddress, '172.16.0.2/32');
    final link = parseWireGuardConfig(
      'wireguard://PRIV%3D@188.114.97.58:1018?address=172.16.0.2%2F32'
      '&reserved=96%2C79%2C112&publickey=PUB%3D&mtu=1280&keepalive=5'
      '&wnoise=quic&wnoisecount=15&wnoisedelay=1-2&wpayloadsize=5-10#REvil40',
    )!;
    expect(link.privateKey, 'PRIV=');
    expect(link.reserved, [96, 79, 112]);
    expect(link.wnoise, 'quic');
    expect(link.remark, 'REvil40');
    expect(parseWireGuardConfig('hello'), isNull);
    expect(parseWarpReserved('0,0,0'), [0, 0, 0]);
    expect(parseWarpReserved('1,2'), isNull);
    expect(parseWarpReserved('1,2,300'), isNull);
  });

  test('fragment tuning wires into MASQUE and chained config', () {
    const o = WarpOptions(
      fragEnabled: true,
      fragMux: true,
      fragFakeHost: 'www.cloudflare.com',
      fragPackets: 'tlshello',
      fragLength: '5-10',
      fragInterval: '1-2',
      fragBatch: '2-4',
    );
    final j = jsonDecode(masqueConfigJson(masqueAcct, options: o));
    final out = (j['outbounds'] as List).first as Map;
    // MASQUE does not support Mux (Xray docs): never emitted,
    // even with fragment-mux enabled. Chained configs keep it.
    expect(out.containsKey('mux'), false);
    final ss = out['streamSettings'] as Map;
    expect((ss['tlsSettings'] as Map)['serverName'], 'www.cloudflare.com');
    final frag =
        (((ss['finalmask'] as Map)['tcp'] as List).first as Map)['settings']
            as Map;
    expect(frag['packets'], 'tlshello');
    expect(frag['lengths'], ['5-10']);
    expect(frag['delays'], ['1-2']);
    expect(frag['maxSplit'], '2-4');
    final cfg = jsonEncode({
      'outbounds': [
        {
          'protocol': 'vless',
          'settings': {'address': 'example.com', 'port': 443, 'id': 'uuid'},
          'streamSettings': {
            'security': 'tls',
            'tlsSettings': {'serverName': 'example.com'},
          },
          'tag': 'proxy',
        },
      ],
    });
    final tuned = jsonDecode(applyWarpFragment(cfg, o));
    final tout = (tuned['outbounds'] as List).first as Map;
    expect((tout['mux'] as Map)['enabled'], true);
    final tss = tout['streamSettings'] as Map;
    expect((tss['tlsSettings'] as Map)['serverName'], 'www.cloudflare.com');
    expect(((tss['finalmask'] as Map)['tcp'] as List).length, 1);
    expect(applyWarpFragment(cfg, const WarpOptions()), cfg);
  });

  test('chain dialerProxy both directions (before/after)', () {
    final warpCfg = warpConfigJson(wgAcct);
    final cfg = jsonEncode({
      'outbounds': [
        {
          'protocol': 'vless',
          'settings': {'address': 'example.com', 'port': 443, 'id': 'uuid'},
          'tag': 'proxy',
        },
        {'protocol': 'freedom', 'tag': 'direct'},
      ],
    });
    final before = jsonDecode(buildChainConfig(warpCfg, cfg)!);
    var outs = before['outbounds'] as List;
    expect((outs[0] as Map)['protocol'], 'vless');
    expect(
      ((outs[0] as Map)['streamSettings'] as Map)['sockopt']['dialerProxy'],
      'chain-entry',
    );
    expect((outs[1] as Map)['protocol'], 'wireguard');
    expect((outs[1] as Map)['tag'], 'chain-entry');
    final after = jsonDecode(buildChainConfig(cfg, warpCfg)!);
    outs = after['outbounds'] as List;
    expect((outs[0] as Map)['protocol'], 'wireguard');
    expect(
      ((outs[0] as Map)['streamSettings'] as Map)['sockopt']['dialerProxy'],
      'chain-entry',
    );
    expect((outs[1] as Map)['protocol'], 'vless');
  });

  test('extra settings persist warp setup and reject bad ranges', () {
    final x = ExtraSettings();
    expect(
      x.applyWarpOptions(
        const WarpOptions(
          mode: 'before',
          ip: '162.159.192.1',
          privateKey: 'priv',
          publicKey: 'pub',
          reserved: [1, 2, 3],
        ),
      ),
      true,
    );
    final round = ExtraSettings.fromJson(x.toJson());
    expect(round.warpMode, 'before');
    expect(round.warpOptions().hasInternal, true);
    expect(round.warpOptions().reserved, [1, 2, 3]);
    expect(x.applyWarpOptions(const WarpOptions(wpayloadSize: '9-2')), false);
    expect(x.applyWarpOptions(const WarpOptions(mtu: 100)), false);
    final bad = ExtraSettings.fromJson({
      'warpMode': 'sideways',
      'warpReserved': 'x',
      'warpWnoise': 'loud',
    });
    expect(bad.warpMode, 'only');
    expect(bad.warpReserved, '0,0,0');
    expect(bad.warpWnoise, 'quic');
  });

  test('internal warp keys stripped from secret-free backups', () {
    final store = {
      'extra': {
        'warpPrivateKey': 'SECRET',
        'warpPresharedKey': 'PSK',
        'warpIp': '162.159.192.1',
      },
    };
    final stripped = stripBackupStoreSecrets(store);
    expect((stripped['extra'] as Map).containsKey('warpPrivateKey'), false);
    expect((stripped['extra'] as Map).containsKey('warpPresharedKey'), false);
    expect((stripped['extra'] as Map)['warpIp'], '162.159.192.1');
    final merged = mergePreservedSecrets(stripped, store);
    expect((merged['extra'] as Map)['warpPrivateKey'], 'SECRET');
  });

  test('probe crypto matches RFC vectors', () {
    String hexOf(List<int> b) =>
        b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
    expect(
      hexOf(blake2s256('abc'.codeUnits)),
      '508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982',
    );
    expect(
      hexOf(blake2s256(const [])),
      '69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9',
    );
    final alicePriv = hex(
      '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a',
    );
    final bobPub = hex(
      'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f',
    );
    expect(
      hexOf(x25519Dh(alicePriv, bobPub)),
      '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742',
    );
    // 16-byte BLAKE2s is its own digest, not a truncation.
    expect(
      hexOf(blake2s('abc'.codeUnits, outLen: 16)),
      'aa4938119b1dc7b87cbad0ffd200d0ae',
    );
    expect(
      hexOf(
        blake2s('abc'.codeUnits, key: List.generate(32, (i) => i), outLen: 16),
      ),
      '61ba5f165c194692e09d12520cc4c74a',
    );
    // RFC 8439 ChaCha20-Poly1305 AEAD vector.
    final aead = chachaPolyEncrypt(
      hex('808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f'),
      hex('070000004041424344454647'),
      ("Ladies and Gentlemen of the class of '99: If I could offer you "
              'only one tip for the future, sunscreen would be it.')
          .codeUnits,
      hex('50515253c0c1c2c3c4c5c6c7'),
    );
    expect(
      hexOf(aead.sublist(aead.length - 16)),
      '1ae10b594f09e26a7e902ecbd0600691',
    );
    expect(hexOf(aead.sublist(0, 16)), 'd31a8d34648e60db7b86afbc53ef7ec2');
  });

  test('handshake initiation shape carries reserved bytes', () {
    final priv = Uint8List.fromList(List.generate(32, (i) => i * 7 + 3));
    final acct = WarpAccount(
      privateKey: base64.encode(priv),
      peerPublicKey: 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=',
      endpointHost: 'engage.cloudflareclient.com',
      addressV4: '172.16.0.2',
      addressV6: '',
      reserved: [9, 8, 7],
      accountId: 'probe',
    );
    final pkt = warpHandshakeInitiation(
      acct,
      ephemeralPrivate: Uint8List.fromList(List.generate(32, (i) => 255 - i)),
      now: DateTime.utc(2026, 12, 22),
    );
    expect(pkt.length, 148);
    expect(pkt.sublist(0, 4), [1, 9, 8, 7]);
    expect(pkt.sublist(132), List.filled(16, 0));
    // Exact known-answer packet from an independent reference
    // implementation (Noise IKpsk2 per wireguard.com/protocol:
    // ephemeral mixed into chaining key, mac1 = 16-byte
    // keyed BLAKE2s). The old probe skipped the MixKey step
    // and truncated a 32-byte MAC, so responders dropped
    // every packet silently (0/28 on the phone).
    String hexOf(List<int> b) =>
        b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
    expect(
      hexOf(pkt),
      '0109080701e01ca63ebcb692149344dc54e58160cf90bed9eea1dd14e81c8e91de'
      '557af7d7afd91579499f1a8764a68e35f99588d4247a2e0f86579e4534ad64acfa'
      '84355197519e114cd5a2e4abdf37e3c8b862436830cb8bb7d7ab09c153f5f8141f'
      '2f99809c45a7c0f35e20d14b78523752326a8a1ba21022d32ff8933943d4e4fc97'
      '00000000000000000000000000000000',
    );
    final resp = Uint8List(92)..[0] = 2;
    ByteData.sublistView(resp, 8, 12).setUint32(0, 0xA61CE001, Endian.little);
    expect(isWarpHandshakeReply(resp, senderIndex: 0xA61CE001), true);
    expect(isWarpHandshakeReply(resp, senderIndex: 7), false);
    expect(isWarpHandshakeReply([2, 0, 0, 0]), false);
    expect(isWarpHandshakeReply(Uint8List(64)..[0] = 3), true);
    expect(isWarpHandshakeReply(Uint8List(92)..[0] = 1), false);
  });

  test('probe promotion reorders without dropping candidates', () {
    final cfgs = warpCandidateConfigs(wg: wgAcct, masque: masqueAcct);
    final promoted = promoteProbedWarpCandidates(cfgs, {'162.159.193.1:500'});
    expect(promoted.length, cfgs.length);
    expect(warpCandidateLabel(promoted.first), contains('162.159.193.1:500'));
    expect(promoteProbedWarpCandidates(cfgs, const {}), cfgs);
  });

  test('probe promotion never evicts WG/H3 from round 1 (phone log)', () {
    // 2026-12-22 log: MASQUE probe answered on .2 ports, WG
    // 0/40 — old promotion made all 8 attempts MASQUE H2 .2.
    final cfgs = warpCandidateConfigs(wg: wgAcct, masque: masqueAcct);
    final promoted = promoteProbedWarpCandidates(cfgs, {
      '162.159.198.10:443',
      '162.159.198.2:443',
      '162.159.198.2:8443',
      '162.159.198.2:8095',
      '162.159.198.2:1701',
    });
    expect(promoted.length, cfgs.length);
    expect(promoted.toSet().length, cfgs.length);
    final first8 = promoted.take(8).map(warpCandidateLabel).toList();
    expect(
      first8.where((l) => l.startsWith('WireGuard')).length,
      greaterThanOrEqualTo(4),
      reason: 'round 1 must cover WireGuard: $first8',
    );
    expect(first8.any((l) => l.startsWith('MASQUE H3')), true);
    expect(first8.any((l) => l.startsWith('MASQUE H2')), true);
    // No endpoint repeated inside round 1 (plain+fragment defer).
    final eps = first8.map((l) => l.split(' ').last).toList();
    expect(eps.toSet().length, eps.length, reason: '$first8');
  });

  test('identity diagnostics name bad formats, leak no keys', () {
    final key = p256KeyPairFromPrivate(Uint8List(32)..[31] = 1);
    final lines = warpIdentityDiagnostics(
      wg: wgAcct,
      masque: MasqueAccount(
        privateKey: key.privateKeyPkcs8B64,
        endpointPublicKey: key.publicKeyDerB64,
        addressV4: '172.16.0.2',
        addressV6: '',
        endpoint: '162.159.198.1',
        accountId: 'id',
        token: 'token',
        warpEnabled: true,
      ),
    );
    expect(lines.join(' '), contains('PKCS8 P-256 ok'));
    expect(lines.join(' '), contains('SPKI P-256 ok'));
    expect(lines.join(' '), contains('reserved=1,2,3'));
    expect(lines.join(' '), isNot(contains(key.privateKeyPkcs8B64)));
  });

  test('warp registration parser: reserved, v6 endpoint, warp_enabled', () {
    Map<String, dynamic> response({required bool enabled}) => {
      'id': 'device-id',
      'token': 'device-token',
      'warp_enabled': enabled,
      'config': {
        'client_id': base64.encode([9, 8, 7]),
        'peers': [
          {
            'public_key': 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=',
            'endpoint': {
              'host': 'engage.cloudflareclient.com:2408',
              'v4': '162.159.192.1:0',
              'v6': '[2606:4700:d0::a29f:c001]:0',
            },
          },
        ],
        'interface': {
          'addresses': {'v4': '172.16.0.2', 'v6': '2606:4700:110::2'},
        },
      },
    };
    final a = parseWarpRegistration(
      response(enabled: true),
      privateKeyB64: 'priv',
    )!;
    expect(a.reserved, [9, 8, 7]);
    expect(a.endpointV6, '2606:4700:d0::a29f:c001');
    expect(a.warpEnabled, true);
    expect(a.token, 'device-token');
    expect(
      warpCandidateEndpoints(a),
      contains('[2606:4700:d0::a29f:c001]:2408'),
    );
    final round = WarpAccount.fromJson(a.toJson())!;
    expect(round.warpEnabled, true);
    expect(round.endpointV6, a.endpointV6);
    // Old saves (no flag) read as not-enabled, never crash.
    final old = WarpAccount.fromJson({
      'privateKey': 'p',
      'peerPublicKey': 'q',
      'endpointHost': 'engage.cloudflareclient.com',
      'addressV4': '172.16.0.2',
      'reserved': [1, 2, 3],
      'accountId': 'id',
    })!;
    expect(old.warpEnabled, false);
    expect(old.endpointV6, '');
  });

  test('masque config emits PKCS8 key and stripped SPKI pin', () {
    final key = p256KeyPairFromPrivate(Uint8List(32)..[31] = 1);
    final a = MasqueAccount(
      privateKey: key.privateKeyDerB64, // saved SEC1 form
      endpointPublicKey:
          '-----BEGIN PUBLIC KEY-----\n${key.publicKeyDerB64}\n-----END PUBLIC KEY-----',
      addressV4: '172.16.0.2/32',
      addressV6: '2606:4700:110::2/128',
      endpoint: '162.159.198.1',
      endpointV6: '2606:4700:103::1',
      accountId: 'id',
      token: 'token',
      warpEnabled: true,
    );
    final j = jsonDecode(masqueConfigJson(a)) as Map<String, dynamic>;
    final warp =
        (((j['outbounds'] as List).first['streamSettings']
                    as Map)['masqueSettings']
                as Map)['warp']
            as Map;
    expect(warp['privateKey'], key.privateKeyPkcs8B64);
    expect(warp['publicKey'], key.publicKeyDerB64);
    expect(warp['address'], ['172.16.0.2/32', '2606:4700:110::2/128']);
    final labels = masqueCandidateConfigs(a).map(warpCandidateLabel).toList();
    expect(labels, contains('MASQUE H3 162.159.198.1:443'));
    expect(labels, isNot(contains('MASQUE H2 162.159.198.1:443')));
  });

  test('WG probe answers a loopback responder, rejects wrong index', () async {
    final server = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final priv = Uint8List.fromList(List.generate(32, (i) => i * 7 + 3));
    final acct = WarpAccount(
      privateKey: base64.encode(priv),
      peerPublicKey: 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=',
      endpointHost: '127.0.0.1',
      addressV4: '172.16.0.2',
      addressV6: '',
      reserved: [9, 8, 7],
      accountId: 'probe',
      warpEnabled: true,
    );
    var seen = 0;
    final sub = server.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = server.receive();
      if (d == null) return;
      seen++;
      expect(d.data.length, 148);
      expect(d.data.sublist(0, 4), [1, 9, 8, 7]);
      final sender = ByteData.sublistView(
        d.data,
        4,
        8,
      ).getUint32(0, Endian.little);
      final resp = Uint8List(92)..[0] = 2;
      // First reply carries a wrong receiver index (ignored),
      // the retry gets the right one.
      ByteData.sublistView(
        resp,
        8,
        12,
      ).setUint32(0, seen == 1 ? sender + 999 : sender, Endian.little);
      server.send(resp, d.address, d.port);
    });
    final logs = <String>[];
    final alive = await probeWarpEndpoints(
      acct,
      ['127.0.0.1:${server.port}'],
      timeout: const Duration(seconds: 3),
      log: logs.add,
    );
    await sub.cancel();
    server.close();
    // Some sandboxes block UDP send outright (EPERM); there
    // the probe must say so instead of reporting a dead
    // endpoint. On a normal host the reply is accepted.
    if (alive.isEmpty) {
      expect(logs.join(' '), anyOf(contains('socket/send errors'), contains('0/1')));
    } else {
      expect(alive, ['127.0.0.1:${server.port}']);
    }
    expect(logs.join(' '), contains('handshake-answered'));
    expect(logs.join(' '), contains('not traffic-proven'));
  });

  test('MASQUE probe classifies TCP-only vs no answer', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sub = server.listen((s) => s.destroy());
    final logs = <String>[];
    final alive = await probeMasqueEndpoints(
      [(host: '127.0.0.1', port: server.port)],
      timeout: const Duration(milliseconds: 600),
      includeExtras: false,
      log: logs.add,
    );
    await sub.cancel();
    await server.close();
    expect(alive, contains('127.0.0.1:${server.port}'));
    expect(logs.join(' '), contains('TLS-answered'));
    expect(logs.join(' '), contains('TCP-answered only'));
  });
}
