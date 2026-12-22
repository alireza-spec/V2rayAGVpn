import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

/// Cloudflare WARP mode (v10.1.12), the lane that fits this app's Xray core: a real WARP account is registered
/// with Cloudflare (the same public registration the official
/// 1.1.1.1 app and wgcf use), and the resulting WireGuard
/// config runs through the existing engine like any other
/// config — traffic proof, failover, usage box and all.
/// MASQUE transport is a separate engine; WARP-over-WireGuard reaches the same WARP network
/// through the core already in the app. Honest limit: plain
/// WARP exits often geolocate to the user's own country.

/// X25519 public key for a 32-byte private key (RFC 7748).
/// Pure Dart so no new dependency rides into the build.
Uint8List x25519PublicKey(Uint8List privateKey) {
  final k = Uint8List.fromList(privateKey);
  k[0] &= 248;
  k[31] &= 127;
  k[31] |= 64;
  final p = (BigInt.one << 255) - BigInt.from(19);
  final a24 = BigInt.from(121665);
  BigInt decode(Uint8List b) {
    var v = BigInt.zero;
    for (var i = 31; i >= 0; i--) {
      v = (v << 8) | BigInt.from(b[i]);
    }
    return v;
  }

  var x1 = BigInt.from(9);
  var x2 = BigInt.one;
  var z2 = BigInt.zero;
  var x3 = x1;
  var z3 = BigInt.one;
  var swap = 0;
  final scalar = decode(k);
  for (var t = 254; t >= 0; t--) {
    final bit = ((scalar >> t) & BigInt.one).toInt();
    swap ^= bit;
    if (swap == 1) {
      final tx = x2;
      x2 = x3;
      x3 = tx;
      final tz = z2;
      z2 = z3;
      z3 = tz;
    }
    swap = bit;
    final a = (x2 + z2) % p;
    final aa = (a * a) % p;
    final b = (x2 - z2) % p;
    final bb = (b * b) % p;
    final e = (aa - bb) % p;
    final c = (x3 + z3) % p;
    final d = (x3 - z3) % p;
    final da = (d * a) % p;
    final cb = (c * b) % p;
    x3 = ((da + cb) * (da + cb)) % p;
    z3 = (x1 * ((da - cb) * (da - cb) % p)) % p;
    x2 = (aa * bb) % p;
    z2 = (e * ((aa + a24 * e) % p)) % p;
  }
  if (swap == 1) {
    final tx = x2;
    x2 = x3;
    x3 = tx;
    final tz = z2;
    z2 = z3;
    z3 = tz;
  }
  final result = (x2 * z2.modPow(p - BigInt.two, p)) % p;
  final out = Uint8List(32);
  var v = result;
  for (var i = 0; i < 32; i++) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v = v >> 8;
  }
  return out;
}

class WarpAccount {
  final String privateKey;
  final String peerPublicKey;
  final String endpointHost;
  final String addressV4;
  final String addressV6;
  final List<int> reserved;
  final String accountId;
  const WarpAccount({
    required this.privateKey,
    required this.peerPublicKey,
    required this.endpointHost,
    required this.addressV4,
    required this.addressV6,
    required this.reserved,
    required this.accountId,
  });

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'peerPublicKey': peerPublicKey,
    'endpointHost': endpointHost,
    'addressV4': addressV4,
    'addressV6': addressV6,
    'reserved': reserved,
    'accountId': accountId,
  };

  static WarpAccount? fromJson(Object? j) {
    if (j is! Map) return null;
    try {
      for (final k in [
        'privateKey',
        'peerPublicKey',
        'endpointHost',
        'addressV4',
      ]) {
        final v = j[k];
        if (v is! String || v.isEmpty || v == 'null') return null;
      }
      final res = (j['reserved'] as List)
          .map((e) => (e as num).toInt())
          .toList();
      if (res.length != 3 || res.any((e) => e < 0 || e > 255)) return null;
      return WarpAccount(
        privateKey: '${j['privateKey']}',
        peerPublicKey: '${j['peerPublicKey']}',
        endpointHost: '${j['endpointHost']}',
        addressV4: '${j['addressV4']}',
        addressV6: '${j['addressV6']}',
        reserved: res,
        accountId: '${j['accountId']}',
      );
    } catch (_) {
      return null;
    }
  }
}

/// stage5: endpoint host/port parsing that survives IPv6.
/// The old `endpointHost.split(':').first` turned a registered
/// IPv6 endpoint into garbage: '[2606:4700::1]:2408' became '[' and
/// a bare '2606:4700::1' became '2606', so every candidate built
/// from it was undialable. Rules:
///  - '[ipv6]:port' / '[ipv6]'  -> host inside the brackets
///  - 'host:port' / '1.2.3.4:port' (exactly one colon, numeric tail)
///  - bare IPv6 (2+ colons, no brackets) -> the WHOLE string is the
///    host and there is no port; the last group is part of the
///    address, never a port.
///  - no colon -> host only.
({String host, int? port}) parseWarpEndpoint(String endpoint) {
  final e = endpoint.trim();
  if (e.startsWith('[')) {
    final close = e.indexOf(']');
    if (close > 0) {
      final host = e.substring(1, close);
      final rest = e.substring(close + 1);
      if (rest.isEmpty) return (host: host, port: null);
      if (rest.startsWith(':')) {
        return (host: host, port: int.tryParse(rest.substring(1)));
      }
      return (host: host, port: null);
    }
  }
  final colons = ':'.allMatches(e).length;
  if (colons == 1) {
    final i = e.indexOf(':');
    final port = int.tryParse(e.substring(i + 1));
    if (port != null) return (host: e.substring(0, i), port: port);
    return (host: e, port: null);
  }
  return (host: e, port: null);
}

/// Host part of an endpoint in any of the forms above.
String warpEndpointHost(String endpoint) => parseWarpEndpoint(endpoint).host;

/// 'host:port' with IPv6 hosts bracketed, as WireGuard/Xray expect.
String formatWarpEndpoint(String host, int port) {
  var h = host.trim();
  if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
  return h.contains(':') ? '[$h]:$port' : '$h:$port';
}

/// Canonical endpoint: keeps an explicit port, otherwise applies
/// [defaultPort]. Bare/bracketed IPv6 gains brackets + the port.
String normalizeWarpEndpoint(String endpoint, {int defaultPort = 2408}) {
  final p = parseWarpEndpoint(endpoint);
  return formatWarpEndpoint(p.host, p.port ?? defaultPort);
}

String _uuid() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int i) => b[i].toRadixString(16).padLeft(2, '0');
  return '${h(0)}${h(1)}${h(2)}${h(3)}-${h(4)}${h(5)}-${h(6)}${h(7)}-${h(8)}${h(9)}-${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
}

/// Registers a fresh free WARP account. Returns null on any
/// failure (network filtered, API change) — the caller logs it
/// and the mode reports honestly instead of faking a tunnel.
Future<WarpAccount?> registerWarp({void Function(String)? log}) async {
  final r = Random.secure();
  final priv = Uint8List.fromList(
    List<int>.generate(32, (_) => r.nextInt(256)),
  );
  // Pure-Dart BigInt keygen is a long main-isolate block on a weak
  // phone; run it on a background isolate (sync API kept for tests).
  final pub = await Isolate.run(() => x25519PublicKey(priv));
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await c.postUrl(
      Uri.parse('https://api.cloudflareclient.com/v0a2158/reg'),
    );
    req.headers.set('User-Agent', 'okhttp/3.12.1');
    req.headers.set('CF-Client-Version', 'a-6.10-2158');
    req.headers.contentType = ContentType.json;
    req.write(
      jsonEncode({
        'key': base64.encode(pub),
        'install_id': '',
        'fcm_token': '',
        'tos': DateTime.now().toUtc().toIso8601String(),
        'model': 'PC',
        'serial_number': _uuid(),
        'locale': 'en_US',
      }),
    );
    final res = await req.close().timeout(const Duration(seconds: 15));
    final body = await res
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200 && res.statusCode != 201) {
      log?.call('WARP registration failed: HTTP ${res.statusCode}');
      return null;
    }
    final j = jsonDecode(body) as Map<String, dynamic>;
    final cfg = j['config'] as Map<String, dynamic>;
    final peer = (cfg['peers'] as List).first as Map<String, dynamic>;
    final endpoint = peer['endpoint'] as Map<String, dynamic>;
    final iface = cfg['interface'] as Map<String, dynamic>;
    final addrs = iface['addresses'] as Map<String, dynamic>;
    final clientId = base64.decode('${cfg['client_id']}');
    return WarpAccount(
      privateKey: base64.encode(priv),
      peerPublicKey: '${peer['public_key']}',
      endpointHost: '${endpoint['host']}',
      addressV4: '${addrs['v4']}',
      addressV6: '${addrs['v6']}',
      reserved: clientId.take(3).toList(),
      accountId: '${j['id']}',
    );
  } catch (e) {
    log?.call('WARP registration failed: ${e.runtimeType}');
    return null;
  } finally {
    c.close(force: true);
  }
}

/// Xray JSON config for the WARP WireGuard outbound, with the
/// direct/blackhole outbounds tuneConfig expects. [endpoint]
/// overrides host:port (clean-IP scans); default is the
/// registered host on the standard WARP port.
String warpConfigJson(WarpAccount a, {String? endpoint}) {
  final ep = normalizeWarpEndpoint(endpoint ?? a.endpointHost);
  return jsonEncode({
    'log': {'loglevel': 'warning'},
    'outbounds': [
      {
        'protocol': 'wireguard',
        'settings': {
          'secretKey': a.privateKey,
          'address': [
            '${a.addressV4}/32',
            if (a.addressV6.isNotEmpty) '${a.addressV6}/128',
          ],
          'peers': [
            {
              'publicKey': a.peerPublicKey,
              'endpoint': ep,
              'allowedIPs': ['0.0.0.0/0', '::/0'],
            },
          ],
          'reserved': a.reserved,
          'mtu': 1280,
        },
        'tag': 'proxy',
      },
      {'protocol': 'freedom', 'tag': 'direct'},
      {'protocol': 'blackhole', 'tag': 'blackhole'},
    ],
    'routing': {'domainStrategy': 'AsIs', 'rules': []},
  });
}

/// Candidate endpoint configs for one WARP account: registered
/// hostname first, then sampled consumer-range endpoints
/// (162.159.192.0/24 + 162.159.193.0/24, whitegame's scan
/// ranges) on the standard WARP ports. The engine tries each
/// with a real traffic proof, so validation is the tunnel
/// itself, never a bare UDP ping.
List<String> warpCandidateEndpoints(WarpAccount a) {
  final host = warpEndpointHost(a.endpointHost);
  return [
    formatWarpEndpoint(host, 2408),
    '162.159.192.1:2408',
    '162.159.193.1:2408',
    '162.159.192.1:500',
    '162.159.193.1:500',
    '162.159.192.1:4500',
    '162.159.193.1:4500',
    formatWarpEndpoint(host, 500),
    '162.159.192.1:1701',
    '162.159.193.1:1701',
    '162.159.192.1:4443',
    '162.159.193.1:4443',
    '162.159.192.1:8443',
    '162.159.193.1:8443',
  ];
}

/// Outcome of [warpProveWithReregister]: the proof's own result
/// ([value], null when every candidate failed), the account that
/// should stay saved afterwards ([account], null when it was
/// cleared and re-registration failed), and whether a fresh
/// registration actually replaced the old account.
class WarpProofOutcome<T> {
  final T? value;
  final WarpAccount? account;
  final bool reregistered;
  const WarpProofOutcome({this.value, this.account, this.reregistered = false});
  bool get ok => value != null;
}

/// stage5: bounded WARP re-register on total candidate failure.
///
/// A saved account can go stale (device revoked, keys rotated
/// server-side): every endpoint then fails the traffic proof even
/// though the network is fine, and the mode dead-ends until the
/// user manually clears the identity. So: prove the candidates
/// once; if EVERY candidate fails and an account exists, clear it
/// (via [onAccountChanged] with null, so the caller persists the
/// clear), re-register exactly once, and retry the fresh account's
/// candidates exactly once. No loop: a second total failure is
/// reported as-is, and a failed re-registration retries nothing.
/// [tryCandidates] runs the real traffic proof for [account]'s
/// endpoints and returns a non-null result only on proven traffic.
/// [reregister] defaults to [registerWarp]; injectable for tests.
/// [isCancelled] (user disconnect / superseded connect) is checked
/// before clearing and before the retry: a cancelled attempt must
/// never clear a good account or start a second proof.
Future<WarpProofOutcome<T>> warpProveWithReregister<T>({
  required WarpAccount? account,
  required Future<T?> Function(WarpAccount account, List<String> endpoints)
  tryCandidates,
  Future<WarpAccount?> Function()? reregister,
  void Function(WarpAccount? account)? onAccountChanged,
  bool Function()? isCancelled,
  void Function(String)? log,
}) async {
  if (account == null) {
    log?.call('WARP: no saved account to prove; register first');
    return const WarpProofOutcome();
  }
  Future<T?> attempt(WarpAccount a) async {
    try {
      return await tryCandidates(a, warpCandidateEndpoints(a));
    } catch (e) {
      log?.call(
        'WARP: candidate proof errored (${e.runtimeType}); treating as failed',
      );
      return null;
    }
  }

  final first = await attempt(account);
  if (first != null) {
    return WarpProofOutcome(value: first, account: account);
  }
  if (isCancelled?.call() ?? false) {
    log?.call(
      'WARP: attempt cancelled; keeping the saved account, no re-registration',
    );
    return WarpProofOutcome(account: account);
  }
  log?.call(
    'WARP: all candidates failed the traffic proof; clearing the saved account and re-registering once',
  );
  onAccountChanged?.call(null);
  WarpAccount? fresh;
  try {
    fresh = await (reregister ?? () => registerWarp(log: log))();
  } catch (e) {
    log?.call('WARP: re-registration errored (${e.runtimeType})');
    fresh = null;
  }
  if (fresh == null) {
    log?.call('WARP: re-registration failed; not retrying candidates');
    return const WarpProofOutcome();
  }
  onAccountChanged?.call(fresh);
  if (isCancelled?.call() ?? false) {
    log?.call(
      'WARP: attempt cancelled after re-registration; fresh account saved, not retrying',
    );
    return WarpProofOutcome(account: fresh, reregistered: true);
  }
  log?.call('WARP: fresh account registered; retrying candidates once');
  final second = await attempt(fresh);
  if (second == null) {
    log?.call(
      'WARP: candidates still fail after re-registration; giving up (no further retries)',
    );
  }
  return WarpProofOutcome(value: second, account: fresh, reregistered: true);
}

// ---------------------------------------------------------------- MASQUE

/// WARP over MASQUE (CONNECT-IP): HTTP/2 over TCP first, HTTP/3
/// over QUIC as another candidate. The core already in the app
/// speaks this transport; enrollment is a separate P-256 device
/// identity registered with the same client API as WireGuard.
/// No extra engine and no decorative switch: every candidate is
/// traffic-proven by the normal engine before it can connect.

final _p256p =
    (BigInt.one << 256) -
    (BigInt.one << 224) +
    (BigInt.one << 192) +
    (BigInt.one << 96) -
    BigInt.one;
final _p256a = _p256p - BigInt.from(3);
final _p256b = BigInt.parse(
  '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
  radix: 16,
);
final _p256gx = BigInt.parse(
  '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
  radix: 16,
);
final _p256gy = BigInt.parse(
  '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
  radix: 16,
);
final _p256n = BigInt.parse(
  'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
  radix: 16,
);

class P256KeyPair {
  final Uint8List privateKey;
  final Uint8List publicX;
  final Uint8List publicY;
  const P256KeyPair(this.privateKey, this.publicX, this.publicY);

  String get privateKeyDerB64 => base64.encode([
    ..._hexBytes('30770201010420'),
    ...privateKey,
    ..._hexBytes('a00a06082a8648ce3d030107a14403420004'),
    ...publicX,
    ...publicY,
  ]);

  String get publicKeyDerB64 => base64.encode([
    ..._hexBytes('3059301306072a8648ce3d020106082a8648ce3d03010703420004'),
    ...publicX,
    ...publicY,
  ]);
}

List<int> _hexBytes(String hex) => [
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
];

Uint8List _bigInt32(BigInt v) {
  final out = Uint8List(32);
  var x = v;
  for (var i = 31; i >= 0; i--) {
    out[i] = (x & BigInt.from(0xff)).toInt();
    x >>= 8;
  }
  return out;
}

(BigInt, BigInt)? _p256Add((BigInt, BigInt)? p, (BigInt, BigInt)? q) {
  if (p == null) return q;
  if (q == null) return p;
  final (x1, y1) = p;
  final (x2, y2) = q;
  if (x1 == x2 && (y1 + y2) % _p256p == BigInt.zero) return null;
  final BigInt slope;
  if (x1 == x2 && y1 == y2) {
    slope =
        ((BigInt.from(3) * x1 * x1 + _p256a) *
            (BigInt.two * y1).modInverse(_p256p)) %
        _p256p;
  } else {
    slope = ((y2 - y1) * (x2 - x1).modInverse(_p256p)) % _p256p;
  }
  final x3 = (slope * slope - x1 - x2) % _p256p;
  final y3 = (slope * (x1 - x3) - y1) % _p256p;
  return (x3, y3);
}

/// Deterministic P-256 public point for a 32-byte private scalar.
/// Exposed for the known-answer test (scalar 1 = generator point).
P256KeyPair p256KeyPairFromPrivate(Uint8List privateKey) {
  var d = BigInt.zero;
  for (final b in privateKey) {
    d = (d << 8) | BigInt.from(b);
  }
  if (d <= BigInt.zero || d >= _p256n) {
    throw ArgumentError('P-256 private scalar out of range');
  }
  (BigInt, BigInt)? result;
  (BigInt, BigInt)? addend = (_p256gx, _p256gy);
  var k = d;
  while (k > BigInt.zero) {
    if ((k & BigInt.one) == BigInt.one) result = _p256Add(result, addend);
    addend = _p256Add(addend, addend);
    k >>= 1;
  }
  final point = result!;
  // Curve equation check: a wrong point must never be enrolled.
  final left = (point.$2 * point.$2) % _p256p;
  final right =
      (point.$1 * point.$1 * point.$1 + _p256a * point.$1 + _p256b) % _p256p;
  if (left != right) throw StateError('P-256 point is not on curve');
  return P256KeyPair(
    Uint8List.fromList(privateKey),
    _bigInt32(point.$1),
    _bigInt32(point.$2),
  );
}

P256KeyPair _newP256KeyPair() {
  final r = Random.secure();
  while (true) {
    final priv = Uint8List.fromList(
      List<int>.generate(32, (_) => r.nextInt(256)),
    );
    try {
      return p256KeyPairFromPrivate(priv);
    } on ArgumentError {
      continue;
    }
  }
}

class MasqueAccount {
  final String privateKey;
  final String endpointPublicKey;
  final String addressV4;
  final String addressV6;
  final String endpoint;
  final String accountId;
  final String token;
  const MasqueAccount({
    required this.privateKey,
    required this.endpointPublicKey,
    required this.addressV4,
    required this.addressV6,
    required this.endpoint,
    required this.accountId,
    required this.token,
  });

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'endpointPublicKey': endpointPublicKey,
    'addressV4': addressV4,
    'addressV6': addressV6,
    'endpoint': endpoint,
    'accountId': accountId,
    'token': token,
  };

  static MasqueAccount? fromJson(Object? j) {
    if (j is! Map) return null;
    try {
      final a = MasqueAccount(
        privateKey: '${j['privateKey']}',
        endpointPublicKey: '${j['endpointPublicKey']}',
        addressV4: '${j['addressV4']}',
        addressV6: '${j['addressV6']}',
        endpoint: '${j['endpoint']}',
        accountId: '${j['accountId']}',
        token: '${j['token']}',
      );
      if ([
        a.privateKey,
        a.endpointPublicKey,
        a.addressV4,
        a.endpoint,
        a.accountId,
        a.token,
      ].any((v) => v.isEmpty || v == 'null'))
        return null;
      return a;
    } catch (_) {
      return null;
    }
  }
}

Map<String, dynamic>? _unwrapReg(Object? j) {
  if (j is! Map) return null;
  final m = Map<String, dynamic>.from(j);
  final result = m['result'];
  if (result is Map) return Map<String, dynamic>.from(result);
  return m;
}

String _stripPem(String value) => value
    .replaceAll('-----BEGIN PUBLIC KEY-----', '')
    .replaceAll('-----END PUBLIC KEY-----', '')
    .replaceAll(RegExp(r'\s+'), '');

/// Parses the final registration response. Kept pure so the flat
/// and result-wrapped response shapes are unit-testable without
/// touching the network or a real account.
MasqueAccount? parseMasqueRegistration(
  Object? json, {
  required String privateKeyDerB64,
  String token = '',
}) {
  final j = _unwrapReg(json);
  if (j == null) return null;
  try {
    final cfg = Map<String, dynamic>.from(j['config'] as Map);
    final peer = Map<String, dynamic>.from((cfg['peers'] as List).first as Map);
    final endpoint = Map<String, dynamic>.from(peer['endpoint'] as Map);
    final iface = Map<String, dynamic>.from(cfg['interface'] as Map);
    final addrs = Map<String, dynamic>.from(iface['addresses'] as Map);
    var ep = '${endpoint['v4'] ?? endpoint['host'] ?? ''}'.trim();
    // stage5: strip a placeholder :0 port via the IPv6-aware parser;
    // a bare IPv6 ending in :0 is an address, not host:port.
    final parsedEp = parseWarpEndpoint(ep);
    if (parsedEp.port == 0) ep = parsedEp.host;
    final account = MasqueAccount(
      privateKey: privateKeyDerB64,
      endpointPublicKey: _stripPem('${peer['public_key']}'),
      addressV4: '${addrs['v4']}',
      addressV6: '${addrs['v6'] ?? ''}',
      endpoint: ep,
      accountId: '${j['id'] ?? ''}',
      token: token.isNotEmpty ? token : '${j['token'] ?? ''}',
    );
    if (account.endpointPublicKey.isEmpty || account.addressV4.isEmpty)
      return null;
    return account;
  } catch (_) {
    return null;
  }
}

Future<Map<String, dynamic>?> _masqueApi(
  HttpClient client,
  String method,
  String path, {
  Map<String, dynamic>? body,
  String token = '',
  void Function(String)? log,
}) async {
  final req = await client.openUrl(
    method,
    Uri.parse('https://api.cloudflareclient.com$path'),
  );
  req.headers.set('User-Agent', 'WARP for Android');
  req.headers.set('CF-Client-Version', 'a-6.35-4471');
  req.headers.contentType = ContentType(
    'application',
    'json',
    charset: 'utf-8',
  );
  if (token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
  if (body != null) req.write(jsonEncode(body));
  final res = await req.close().timeout(const Duration(seconds: 15));
  final text = await res
      .transform(utf8.decoder)
      .join()
      .timeout(const Duration(seconds: 15));
  if (res.statusCode < 200 || res.statusCode >= 300) {
    log?.call('MASQUE registration step failed: HTTP ${res.statusCode}');
    return null;
  }
  return _unwrapReg(jsonDecode(text));
}

/// Registers a separate MASQUE device identity. The WireGuard
/// identity is left untouched, so both WARP transports can be
/// tried and the working one wins on real traffic.
Future<MasqueAccount?> registerMasque({void Function(String)? log}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final r = Random.secure();
    final wgPriv = Uint8List.fromList(
      List<int>.generate(32, (_) => r.nextInt(256)),
    );
    final created = await _masqueApi(
      client,
      'POST',
      '/v0a4471/reg',
      log: log,
      body: {
        'key': base64.encode(
          await Isolate.run(() => x25519PublicKey(wgPriv)),
        ),
        'key_type': 'curve25519',
        'tunnel_type': 'wireguard',
        'fcm_token': '',
        'install_id': '',
        'locale': 'en_US',
        'model': 'PC',
        'os_version': '',
        'serial_number': _uuid(),
        'tos': DateTime.now().toUtc().toIso8601String(),
      },
    );
    final id = '${created?['id'] ?? ''}';
    final token = '${created?['token'] ?? ''}';
    if (id.isEmpty || token.isEmpty) {
      log?.call('MASQUE registration failed: no device id/token returned');
      return null;
    }
    // P-256 scalar multiplication with a modular inverse per
    // point add is the heaviest pure-Dart work in the app; keep
    // it off the main isolate.
    final key = await Isolate.run(_newP256KeyPair);
    final enrolled = await _masqueApi(
      client,
      'PATCH',
      '/v0a4471/reg/$id',
      token: token,
      log: log,
      body: {
        'key': key.publicKeyDerB64,
        'key_type': 'secp256r1',
        'tunnel_type': 'masque',
      },
    );
    if (enrolled == null) return null;
    final enabled = await _masqueApi(
      client,
      'PATCH',
      '/v0a4471/reg/$id',
      token: token,
      log: log,
      body: {'warp_enabled': true},
    );
    if (enabled == null) return null;
    final fin = await _masqueApi(
      client,
      'GET',
      '/v0a4471/reg/$id',
      token: token,
      log: log,
    );
    final account = parseMasqueRegistration(
      fin ?? enabled,
      privateKeyDerB64: key.privateKeyDerB64,
      token: token,
    );
    if (account == null)
      log?.call('MASQUE registration failed: final config was incomplete');
    return account;
  } catch (e) {
    log?.call('MASQUE registration failed: ${e.runtimeType}');
    return null;
  } finally {
    client.close(force: true);
  }
}

/// One MASQUE candidate config. [h3] selects HTTP/3/QUIC;
/// otherwise HTTP/2 over TCP, which survives UDP throttling.
/// [fragment] adds a TLS-hello fragment mask to the H2 form.
String masqueConfigJson(
  MasqueAccount a, {
  String address = '162.159.198.2',
  int port = 443,
  bool h3 = false,
  bool fragment = false,
}) {
  return jsonEncode({
    'log': {'loglevel': 'warning'},
    'outbounds': [
      {
        'protocol': 'masque',
        'settings': {
          'address': address,
          'port': port,
          'remoteDNS': ['1.1.1.1', '2606:4700:4700::1111'],
        },
        'streamSettings': {
          'method': 'masque',
          'masqueSettings': {
            'warp': {
              'privateKey': a.privateKey,
              'publicKey': a.endpointPublicKey,
              'address': [
                '${a.addressV4}/32',
                if (a.addressV6.isNotEmpty) '${a.addressV6}/128',
              ],
            },
          },
          'security': 'tls',
          'tlsSettings': {
            'serverName': 'consumer-masque.cloudflareclient.com',
            'alpn': [h3 ? 'h3' : 'h2'],
          },
          if (fragment && !h3)
            'finalmask': {
              'tcp': [
                {
                  'type': 'fragment',
                  'settings': {
                    'packets': 'tlshello',
                    'lengths': ['10-20'],
                    'delays': ['10-20'],
                    'maxSplit': '3-6',
                  },
                },
              ],
            },
        },
        'tag': 'proxy',
      },
      {'protocol': 'freedom', 'tag': 'direct'},
      {'protocol': 'blackhole', 'tag': 'blackhole'},
    ],
    'routing': {'domainStrategy': 'AsIs', 'rules': []},
  });
}

/// Candidate order matters: plain H2/TCP first, alternate H2
/// ports, one fragmented H2, then H3/QUIC, then more H2 ports.
/// The engine real-delay-ranks and traffic-proves them; a dead
/// candidate can never pose as connected.
List<String> masqueCandidateConfigs(MasqueAccount a) {
  final out = <String>[];
  final seen = <String>{};
  void add(String cfg) {
    if (seen.add(cfg)) out.add(cfg);
  }

  add(masqueConfigJson(a));
  final ep = a.endpoint.trim();
  if (ep.isNotEmpty && ep != '162.159.198.2') {
    final host = warpEndpointHost(ep);
    if (host.isNotEmpty) add(masqueConfigJson(a, address: host));
  }
  add(masqueConfigJson(a, fragment: true));
  add(masqueConfigJson(a, port: 8443));
  add(masqueConfigJson(a, port: 8095));
  add(masqueConfigJson(a, address: '162.159.198.3'));
  add(masqueConfigJson(a, address: '162.159.198.4'));
  add(masqueConfigJson(a, address: '162.159.198.1', h3: true));
  add(masqueConfigJson(a, h3: true));
  add(masqueConfigJson(a, address: '162.159.198.10'));
  add(masqueConfigJson(a, port: 500));
  return out;
}
