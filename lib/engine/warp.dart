import 'dart:async';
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
Uint8List x25519PublicKey(Uint8List privateKey) =>
    _x25519(privateKey, Uint8List(32)..[0] = 9);

/// X25519 Diffie-Hellman: [privateKey] x [uCoordinate] (RFC 7748).
/// Used by the WireGuard handshake probe below.
Uint8List x25519Dh(Uint8List privateKey, Uint8List uCoordinate) =>
    _x25519(privateKey, uCoordinate);

Uint8List _x25519(Uint8List privateKey, Uint8List uCoordinate) {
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

  var x1 = decode(uCoordinate) & ((BigInt.one << 255) - BigInt.one);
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

/// Strips a CIDR suffix / placeholder so an address can be
/// re-suffixed exactly once ('172.16.0.2/32' -> '172.16.0.2',
/// 'null' -> ''). A doubled '/32/32' or 'null/128' in the
/// outbound makes the core reject the whole WARP config.
String _cleanAddr(String v) {
  final t = v.trim();
  if (t.isEmpty || t == 'null') return '';
  return t.split('/').first.trim();
}

class WarpAccount {
  final String privateKey;
  final String peerPublicKey;
  final String endpointHost;

  /// Registered IPv6 endpoint host (no port), '' when the
  /// registration did not return one / old saved identity.
  final String endpointV6;
  final String addressV4;
  final String addressV6;
  final List<int> reserved;
  final String accountId;
  final String presharedKey;

  /// Registration bearer token, kept so the device can be
  /// re-enabled / inspected later. '' for internal setups and
  /// identities saved before this field existed.
  final String token;

  /// True only when registration confirmed `warp_enabled`.
  /// Registration alone leaves WARP disabled on Cloudflare's
  /// side (wgcf PATCHes it on); a saved identity with this
  /// false and no token can never carry traffic and must be
  /// re-registered. Internal (pasted) setups are not judged
  /// by this flag — their accountId is 'internal'.
  final bool warpEnabled;
  const WarpAccount({
    required this.privateKey,
    required this.peerPublicKey,
    required this.endpointHost,
    this.endpointV6 = '',
    required this.addressV4,
    required this.addressV6,
    required this.reserved,
    required this.accountId,
    this.presharedKey = '',
    this.token = '',
    this.warpEnabled = false,
  });

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'peerPublicKey': peerPublicKey,
    'endpointHost': endpointHost,
    'endpointV6': endpointV6,
    'addressV4': addressV4,
    'addressV6': addressV6,
    'reserved': reserved,
    'accountId': accountId,
    'presharedKey': presharedKey,
    'token': token,
    'warpEnabled': warpEnabled,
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
        endpointV6: _cleanAddr(warpEndpointHost('${j['endpointV6'] ?? ''}')),
        addressV4: '${j['addressV4']}',
        addressV6: _cleanAddr('${j['addressV6']}'),
        reserved: res,
        accountId: '${j['accountId']}',
        presharedKey: '${j['presharedKey'] ?? ''}',
        token: '${j['token'] ?? ''}',
        warpEnabled: j['warpEnabled'] == true,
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

/// User-facing WARP setup (MahsaNG-style Internal WARP Setup +
/// fragment tuning), persisted in ExtraSettings. Every field is
/// wired into a generated outbound: internal keys/reserved/MTU/
/// keep-alive/noise into the WireGuard outbound, fragment fields
/// into the MASQUE H2 finalmask (+ mux / fake-host SNI) and into
/// a chained config's TLS outbound. Nothing here is decorative.
class WarpOptions {
  /// 'only' (WARP mode alone) | 'before' (config dials through
  /// WARP) | 'after' (WARP dials through the config).
  final String mode;
  final String ip; // clean IP / endpoint host, '' = scan defaults
  final int port;
  final String publicKey;
  final String privateKey;
  final String presharedKey;
  final String localAddress; // e.g. 172.16.0.2/32
  final List<int> reserved;
  final int mtu;
  final int keepAlive;
  final String wnoise; // none|quic|random
  final int wnoiseCount;
  final String wnoiseDelay; // ms range, e.g. 1-2
  final String wpayloadSize; // byte range, e.g. 5-10
  final String remark;
  final bool fragEnabled;
  final bool fragMux;
  final String fragFakeHost; // SNI override for MASQUE/config TLS
  final String fragPackets; // tlshello | 1-3 ...
  final String fragLength; // e.g. 10-20
  final String fragInterval; // ms range
  final String fragBatch; // maxSplit range
  const WarpOptions({
    this.mode = 'only',
    this.ip = '',
    this.port = 2408,
    this.publicKey = '',
    this.privateKey = '',
    this.presharedKey = '',
    this.localAddress = '172.16.0.2/32',
    this.reserved = const [0, 0, 0],
    this.mtu = 1280,
    this.keepAlive = 5,
    this.wnoise = 'quic',
    this.wnoiseCount = 15,
    this.wnoiseDelay = '1-2',
    this.wpayloadSize = '5-10',
    this.remark = '',
    this.fragEnabled = false,
    this.fragMux = false,
    this.fragFakeHost = '',
    this.fragPackets = 'tlshello',
    this.fragLength = '10-20',
    this.fragInterval = '10-20',
    this.fragBatch = '3-6',
  });

  /// A saved internal identity exists only with both keys; a
  /// half-filled form must never replace the registered account.
  bool get hasInternal => privateKey.isNotEmpty && publicKey.isNotEmpty;
  bool get noiseOn => wnoise != 'none' && wnoise.isNotEmpty && wnoiseCount > 0;

  WarpOptions copyWith({
    String? mode,
    String? ip,
    int? port,
    String? publicKey,
    String? privateKey,
    String? presharedKey,
    String? localAddress,
    List<int>? reserved,
    int? mtu,
    int? keepAlive,
    String? wnoise,
    int? wnoiseCount,
    String? wnoiseDelay,
    String? wpayloadSize,
    String? remark,
    bool? fragEnabled,
    bool? fragMux,
    String? fragFakeHost,
    String? fragPackets,
    String? fragLength,
    String? fragInterval,
    String? fragBatch,
  }) => WarpOptions(
    mode: mode ?? this.mode,
    ip: ip ?? this.ip,
    port: port ?? this.port,
    publicKey: publicKey ?? this.publicKey,
    privateKey: privateKey ?? this.privateKey,
    presharedKey: presharedKey ?? this.presharedKey,
    localAddress: localAddress ?? this.localAddress,
    reserved: reserved ?? this.reserved,
    mtu: mtu ?? this.mtu,
    keepAlive: keepAlive ?? this.keepAlive,
    wnoise: wnoise ?? this.wnoise,
    wnoiseCount: wnoiseCount ?? this.wnoiseCount,
    wnoiseDelay: wnoiseDelay ?? this.wnoiseDelay,
    wpayloadSize: wpayloadSize ?? this.wpayloadSize,
    remark: remark ?? this.remark,
    fragEnabled: fragEnabled ?? this.fragEnabled,
    fragMux: fragMux ?? this.fragMux,
    fragFakeHost: fragFakeHost ?? this.fragFakeHost,
    fragPackets: fragPackets ?? this.fragPackets,
    fragLength: fragLength ?? this.fragLength,
    fragInterval: fragInterval ?? this.fragInterval,
    fragBatch: fragBatch ?? this.fragBatch,
  );
}

/// '1,2,3' / '1 2 3' -> [1,2,3]; null when not exactly 3 bytes.
List<int>? parseWarpReserved(String text) {
  final parts = text
      .trim()
      .split(RegExp(r'[\s,;]+'))
      .where((e) => e.isNotEmpty);
  final out = <int>[];
  for (final p in parts) {
    final n = int.tryParse(p);
    if (n == null || n < 0 || n > 255) return null;
    out.add(n);
  }
  return out.length == 3 ? out : null;
}

/// A valid Xray Int32Range string: '5' or '5-10' (min <= max).
bool validWarpRange(String text, {int max = 100000}) {
  final m = RegExp(r'^(\d+)(?:-(\d+))?$').firstMatch(text.trim());
  if (m == null) return false;
  final a = int.parse(m.group(1)!);
  final b = m.group(2) == null ? a : int.parse(m.group(2)!);
  return a <= b && b <= max;
}

/// The internal identity as a [WarpAccount], or null when the
/// form has no complete key pair. The clean IP/port become the
/// first endpoint; the scan ranges still follow as fallbacks.
WarpAccount? warpInternalAccount(WarpOptions o) {
  if (!o.hasInternal) return null;
  final local = _cleanAddr(o.localAddress);
  return WarpAccount(
    privateKey: o.privateKey.trim(),
    peerPublicKey: o.publicKey.trim(),
    endpointHost: o.ip.trim().isEmpty
        ? 'engage.cloudflareclient.com'
        : o.ip.trim(),
    addressV4: local.isEmpty ? '172.16.0.2' : local,
    addressV6: '',
    reserved: o.reserved.length == 3 ? o.reserved : const [0, 0, 0],
    accountId: 'internal',
    presharedKey: o.presharedKey.trim(),
  );
}

/// Parses a pasted WireGuard config: the INI form
/// ([Interface]/[Peer], wgcf/MahsaNG export) or a wireguard://
/// share link (v2rayNG/MahsaNG, incl. wnoise parameters).
/// Returns null when no private+public key pair is present —
/// a paste that cannot connect is never half-saved.
WarpOptions? parseWireGuardConfig(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  try {
    if (t.startsWith('wireguard://')) {
      final u = Uri.parse(t);
      final q = u.queryParameters;
      final priv = Uri.decodeComponent(u.userInfo);
      final pub = q['publickey'] ?? q['publicKey'] ?? '';
      if (priv.isEmpty || pub.isEmpty) return null;
      return WarpOptions(
        ip: u.host,
        port: u.hasPort ? u.port : 2408,
        privateKey: priv,
        publicKey: pub,
        presharedKey: q['presharedkey'] ?? q['preSharedKey'] ?? '',
        localAddress: (q['address'] ?? '172.16.0.2/32').split(',').first,
        reserved: parseWarpReserved(q['reserved'] ?? '') ?? const [0, 0, 0],
        mtu: int.tryParse(q['mtu'] ?? '') ?? 1280,
        keepAlive: int.tryParse(q['keepalive'] ?? q['keepAlive'] ?? '') ?? 5,
        wnoise: q['wnoise'] ?? 'quic',
        wnoiseCount: int.tryParse(q['wnoisecount'] ?? '') ?? 15,
        wnoiseDelay: q['wnoisedelay'] ?? '1-2',
        wpayloadSize: q['wpayloadsize'] ?? '5-10',
        remark: u.fragment.isEmpty ? '' : Uri.decodeComponent(u.fragment),
      );
    }
    String? section;
    final kv = <String, String>{};
    for (final raw in t.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('[') && line.endsWith(']')) {
        section = line.substring(1, line.length - 1).toLowerCase();
        continue;
      }
      final eq = line.indexOf('=');
      if (eq <= 0 || section == null) continue;
      kv['$section.${line.substring(0, eq).trim().toLowerCase()}'] = line
          .substring(eq + 1)
          .trim();
    }
    final priv = kv['interface.privatekey'] ?? '';
    final pub = kv['peer.publickey'] ?? '';
    if (priv.isEmpty || pub.isEmpty) return null;
    final ep = parseWarpEndpoint(kv['peer.endpoint'] ?? '');
    final addrs = (kv['interface.address'] ?? '172.16.0.2/32').split(',');
    return WarpOptions(
      ip: ep.host,
      port: ep.port ?? 2408,
      privateKey: priv,
      publicKey: pub,
      presharedKey: kv['peer.presharedkey'] ?? '',
      localAddress: addrs.first.trim(),
      reserved:
          parseWarpReserved(
            kv['interface.reserved'] ?? kv['peer.reserved'] ?? '',
          ) ??
          const [0, 0, 0],
      mtu: int.tryParse(kv['interface.mtu'] ?? '') ?? 1280,
      keepAlive: int.tryParse(kv['peer.persistentkeepalive'] ?? '') ?? 5,
      remark: kv['interface.remark'] ?? '',
    );
  } catch (_) {
    return null;
  }
}

String _uuid() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int i) => b[i].toRadixString(16).padLeft(2, '0');
  return '${h(0)}${h(1)}${h(2)}${h(3)}-${h(4)}${h(5)}-${h(6)}${h(7)}-${h(8)}${h(9)}-${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
}

/// Parses a WireGuard registration response (flat or
/// result-wrapped). Pure, so the wgcf response shape is
/// unit-testable. [privateKeyB64] is the locally generated
/// key the public half was registered with.
WarpAccount? parseWarpRegistration(
  Object? json, {
  required String privateKeyB64,
  String token = '',
  void Function(String)? log,
}) {
  final j = _unwrapReg(json);
  if (j == null) return null;
  try {
    final cfg = Map<String, dynamic>.from(j['config'] as Map);
    final peer = Map<String, dynamic>.from((cfg['peers'] as List).first as Map);
    final endpoint = Map<String, dynamic>.from(peer['endpoint'] as Map);
    final iface = Map<String, dynamic>.from(cfg['interface'] as Map);
    final addrs = Map<String, dynamic>.from(iface['addresses'] as Map);
    // Reserved bytes are the first 3 bytes of the base64
    // client_id (wgcf format). A missing/short client_id must
    // not crash the registration or silently produce a short
    // reserved list the core rejects: fall back to [0,0,0]
    // and say so — Cloudflare routes by these bytes, so a
    // defaulted reserved is a likely no-traffic cause.
    var reserved = const [0, 0, 0];
    try {
      final clientId = base64.decode(base64.normalize('${cfg['client_id']}'));
      if (clientId.length >= 3) {
        reserved = clientId.take(3).toList();
      } else {
        log?.call(
          'WARP: registration returned no usable client_id; reserved defaults to 0,0,0',
        );
      }
    } catch (_) {
      log?.call('WARP: client_id was not base64; reserved defaults to 0,0,0');
    }
    final host = '${endpoint['host'] ?? endpoint['v4'] ?? ''}'.trim();
    // endpoint.v6 arrives as '[2606:4700:d0::a29f:c001]:0';
    // keep the bare host, candidates add the port.
    final v6Host = _cleanAddr(warpEndpointHost('${endpoint['v6'] ?? ''}'));
    final peerKey = '${peer['public_key'] ?? ''}'.trim();
    var peerKeyOk = false;
    try {
      peerKeyOk = base64.decode(base64.normalize(peerKey)).length == 32;
    } catch (_) {}
    final account = WarpAccount(
      privateKey: privateKeyB64,
      peerPublicKey: peerKey,
      endpointHost: host.isEmpty ? 'engage.cloudflareclient.com' : host,
      endpointV6: v6Host.contains(':') ? v6Host : '',
      addressV4: _cleanAddr('${addrs['v4']}'),
      addressV6: _cleanAddr('${addrs['v6']}'),
      reserved: reserved,
      accountId: '${j['id'] ?? ''}',
      token: token.isNotEmpty ? token : '${j['token'] ?? ''}',
      warpEnabled: j['warp_enabled'] == true,
    );
    if (!peerKeyOk || account.addressV4.isEmpty) {
      log?.call('WARP registration failed: final config was incomplete');
      return null;
    }
    return account;
  } catch (_) {
    return null;
  }
}

Future<Map<String, dynamic>?> _warpApi(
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
  req.headers.set('User-Agent', 'okhttp/3.12.1');
  req.headers.set('CF-Client-Version', 'a-6.10-2158');
  req.headers.contentType = ContentType.json;
  if (token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
  if (body != null) req.write(jsonEncode(body));
  final res = await req.close().timeout(const Duration(seconds: 15));
  final text = await res
      .transform(utf8.decoder)
      .join()
      .timeout(const Duration(seconds: 15));
  if (res.statusCode < 200 || res.statusCode >= 300) {
    log?.call('WARP registration step failed: HTTP ${res.statusCode}');
    return null;
  }
  return _unwrapReg(jsonDecode(text));
}

/// Registers a fresh free WARP account, wgcf-style: POST /reg,
/// then PATCH {"warp_enabled": true}, then GET the final
/// config. The PATCH is not optional — registration alone
/// leaves warp_enabled=false on Cloudflare's side and such a
/// device carries no traffic (phone log 2026-12-22: every
/// candidate, and the re-registered identity too, was dead;
/// the old code never enabled WARP). Returns null on any
/// failure, including an identity Cloudflare would not
/// enable, instead of burning connect rounds on it.
Future<WarpAccount?> registerWarp({void Function(String)? log}) async {
  final r = Random.secure();
  final priv = Uint8List.fromList(
    List<int>.generate(32, (_) => r.nextInt(256)),
  );
  // Clamp like wgcf/WireGuard key generation, so the stored
  // private key is the canonical form every core derives the
  // registered public key from.
  priv[0] &= 248;
  priv[31] &= 127;
  priv[31] |= 64;
  // Pure-Dart BigInt keygen is a long main-isolate block on a weak
  // phone; run it on a background isolate (sync API kept for tests).
  final pub = await Isolate.run(() => x25519PublicKey(priv));
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final created = await _warpApi(
      c,
      'POST',
      '/v0a2158/reg',
      log: log,
      body: {
        'key': base64.encode(pub),
        'install_id': '',
        'fcm_token': '',
        'tos': DateTime.now().toUtc().toIso8601String(),
        'model': 'PC',
        'serial_number': _uuid(),
        'locale': 'en_US',
      },
    );
    final id = '${created?['id'] ?? ''}';
    final token = '${created?['token'] ?? ''}';
    if (id.isEmpty || token.isEmpty) {
      log?.call('WARP registration failed: no device id/token returned');
      return null;
    }
    final enabled = await _warpApi(
      c,
      'PATCH',
      '/v0a2158/reg/$id',
      token: token,
      log: log,
      body: {'warp_enabled': true},
    );
    if (enabled == null) return null;
    final fin = await _warpApi(
      c,
      'GET',
      '/v0a2158/reg/$id',
      token: token,
      log: log,
    );
    final account = parseWarpRegistration(
      fin ?? enabled,
      privateKeyB64: base64.encode(priv),
      token: token,
      log: log,
    );
    if (account == null) return null;
    if (!account.warpEnabled) {
      // The PATCH response is authoritative when the GET shape
      // omits the flag; only a confirmed-false identity fails.
      if (enabled['warp_enabled'] != true) {
        log?.call(
          'WARP registration failed: Cloudflare did not enable WARP for this device',
        );
        return null;
      }
      log?.call('WARP: warp_enabled confirmed by PATCH response');
      return WarpAccount(
        privateKey: account.privateKey,
        peerPublicKey: account.peerPublicKey,
        endpointHost: account.endpointHost,
        endpointV6: account.endpointV6,
        addressV4: account.addressV4,
        addressV6: account.addressV6,
        reserved: account.reserved,
        accountId: account.accountId,
        token: account.token,
        warpEnabled: true,
      );
    }
    log?.call(
      'WARP: identity registered and warp_enabled '
      '(endpoint ${account.endpointHost}'
      '${account.endpointV6.isEmpty ? '' : ', IPv6 ${account.endpointV6}'}, '
      'reserved ${account.reserved.join(',')})',
    );
    return account;
  } catch (e) {
    log?.call('WARP registration failed: ${e.runtimeType}');
    return null;
  } finally {
    c.close(force: true);
  }
}

/// finalmask UDP noise for the WireGuard outbound (MahsaNG
/// Wnoise): [WarpOptions.wnoiseCount] decoy packets of
/// [WarpOptions.wpayloadSize] bytes, [WarpOptions.wnoiseDelay]
/// ms apart, sent before the handshake initiation. 'quic'
/// packets start with a QUIC long-header + version bytes;
/// 'random' is plain random bytes (Xray's own WARP noise).
Map<String, dynamic> warpNoiseMask(WarpOptions o) {
  final count = o.wnoiseCount.clamp(1, 64);
  final size = validWarpRange(o.wpayloadSize, max: 1400)
      ? o.wpayloadSize.trim()
      : '5-10';
  final delay = validWarpRange(o.wnoiseDelay, max: 1000)
      ? o.wnoiseDelay.trim()
      : '1-2';
  return {
    'udp': [
      {
        'type': 'noise',
        'settings': {
          'reset': 0,
          'noise': [
            for (var i = 0; i < count; i++)
              if (o.wnoise == 'quic')
                {
                  'type': 'exp',
                  'packet': '<b c000000001><r $size>',
                  'delay': delay,
                }
              else
                {'rand': size, 'delay': delay},
          ],
        },
      },
    ],
  };
}

/// Xray JSON config for the WARP WireGuard outbound, with the
/// direct/blackhole outbounds tuneConfig expects. [endpoint]
/// overrides host:port (clean-IP scans); default is the
/// registered host on the standard WARP port. [noise] adds the
/// Wnoise finalmask; plain candidates always exist alongside,
/// so a core that rejects the mask can never strand WARP.
String warpConfigJson(
  WarpAccount a, {
  String? endpoint,
  WarpOptions options = const WarpOptions(),
  bool noise = false,
}) {
  final ep = normalizeWarpEndpoint(endpoint ?? a.endpointHost);
  final v4 = _cleanAddr(a.addressV4);
  final v6 = _cleanAddr(a.addressV6);
  // The remark IS the candidate label, so every engine log line
  // (real delay / trying / no traffic) names the exact transport,
  // endpoint and variant instead of a bare host:port shared by
  // plain/fragment/H3 attempts (2026-12-22 log: indistinguishable).
  final label =
      'WireGuard${noise && options.noiseOn ? '+noise' : ''} $ep';
  return jsonEncode({
    'log': {'loglevel': 'warning'},
    'remarks': options.remark.trim().isEmpty
        ? label
        : '${options.remark.trim()} | $label',
    'outbounds': [
      {
        'protocol': 'wireguard',
        'settings': {
          'secretKey': a.privateKey,
          'address': [
            '${v4.isEmpty ? '172.16.0.2' : v4}/32',
            if (v6.isNotEmpty) '$v6/128',
          ],
          'peers': [
            {
              'publicKey': a.peerPublicKey,
              if (a.presharedKey.isNotEmpty) 'preSharedKey': a.presharedKey,
              'endpoint': ep,
              'allowedIPs': ['0.0.0.0/0', '::/0'],
              'keepAlive': options.keepAlive.clamp(0, 120),
            },
          ],
          'reserved': a.reserved.length == 3 ? a.reserved : const [0, 0, 0],
          'mtu': options.mtu.clamp(576, 1500),
        },
        if (noise && options.noiseOn)
          'streamSettings': {'finalmask': warpNoiseMask(options)},
        'tag': 'proxy',
      },
      {'protocol': 'freedom', 'tag': 'direct'},
      {'protocol': 'blackhole', 'tag': 'blackhole'},
    ],
    'routing': {'domainStrategy': 'AsIs', 'rules': []},
  });
}

/// WARP WireGuard UDP ports (Xray docs + scanner lists). Iranian
/// networks block/throttle some; the scan covers many, ordered
/// by how often each survives filtering.
const kWarpWgPorts = [
  2408, 500, 1701, 4500, 4443, 8443, 8095, 2371, 4233, 8854, //
  7152, 7281, 8319, 864, 878, 880, 890, 894, 903, 908, 928, 934,
  942, 955, 968, 987, 1002, 1010, 1014, 1018, 1026, 1036, 1042,
  1074, 1180, 1387, 1874, 1919, 3581, 5956, 7103, 7559, 8315,
];

/// WARP anycast ranges for WireGuard (Xray docs).
const kWarpWgHosts = [
  '162.159.192.1',
  '162.159.193.1',
  '162.159.195.1',
  '188.114.96.1',
  '188.114.97.1',
  '188.114.98.1',
  '188.114.99.1',
  '162.159.192.2',
  '162.159.193.2',
  '162.159.192.3',
];

/// IPv6 forms of the same anycast ingress: engage's AAAA is
/// 2606:4700:d0::a29f:c001 (162.159.192.1 in hex), and the
/// registration endpoint.v6 follows the same pattern
/// (…:d0::a29f:c006 for 162.159.192.6). IPv6 transport
/// survives networks that filter the IPv4 ranges, and vice
/// versa; candidates carry both.
const kWarpWgHostsV6 = [
  '2606:4700:d0::a29f:c001', // 162.159.192.1
  '2606:4700:d0::a29f:c101', // 162.159.193.1
  '2606:4700:d0::a29f:c301', // 162.159.195.1
  '2606:4700:d0::bc72:6001', // 188.114.96.1
  '2606:4700:d0::bc72:6101', // 188.114.97.1
  '2606:4700:d0::bc72:6201', // 188.114.98.1
  '2606:4700:d0::bc72:6301', // 188.114.99.1
];

/// Candidate endpoints for one WARP account, port-major: the
/// registered/internal endpoint first, then every port on a
/// rotating host, so the first attempts already cover many
/// ports AND many anycast hosts instead of grinding one host.
/// The engine traffic-proves each; a UDP handshake probe (see
/// [probeWarpEndpoints]) only reorders, never excludes.
List<String> warpCandidateEndpoints(
  WarpAccount a, {
  WarpOptions options = const WarpOptions(),
}) {
  final host = warpEndpointHost(a.endpointHost);
  final out = <String>[];
  final seen = <String>{};
  void add(String ep) {
    if (seen.add(ep)) out.add(ep);
  }

  // Internal clean IP + its port first, exactly as saved.
  if (options.hasInternal && options.ip.trim().isNotEmpty) {
    add(formatWarpEndpoint(options.ip.trim(), options.port));
  }
  add(formatWarpEndpoint(host, 2408));
  // Diverse head: distinct anycast hosts on distinct survivable
  // ports, so the first connect round already covers
  // 2408/500/1701/4500/4443/8443/8095 instead of grinding 2408
  // (and IPv6, which errors out on IPv4-only networks) first.
  // 2026-12-22 log: WG was never reached at all in round 1.
  const head = [
    ('162.159.192.1', 2408),
    ('162.159.193.1', 500),
    ('162.159.195.1', 1701),
    ('188.114.96.1', 4500),
    ('188.114.97.1', 4443),
    ('188.114.98.1', 8443),
    ('188.114.99.1', 8095),
    ('162.159.192.1', 500),
    ('162.159.193.1', 2408),
  ];
  for (final (h, port) in head) {
    add('$h:$port');
  }
  // Registered IPv6 endpoint after the IPv4 head: on an
  // IPv6-capable phone it is a genuinely different path; on an
  // IPv4-only network the probe skips it instead of erroring.
  if (a.endpointV6.isNotEmpty) {
    add(formatWarpEndpoint(a.endpointV6, 2408));
  }
  for (var i = 0; i < kWarpWgPorts.length; i++) {
    add('${kWarpWgHosts[i % kWarpWgHosts.length]}:${kWarpWgPorts[i]}');
    // Second host on the most survivable ports, interleaved.
    if (i < 10) {
      add('${kWarpWgHosts[(i + 3) % kWarpWgHosts.length]}:${kWarpWgPorts[i]}');
    }
    // IPv6 anycast on the survivable ports, interleaved so
    // the probe window and early rounds already cover it.
    if (i < kWarpWgHostsV6.length) {
      add(formatWarpEndpoint(kWarpWgHostsV6[i], kWarpWgPorts[i]));
    }
    if (i == 3) {
      // 4500/4443/8443 over IPv6 too (i indexes 2408..4500
      // above only reaches the first four ports per host).
      for (final v6 in kWarpWgHostsV6.take(3)) {
        add(formatWarpEndpoint(v6, 4500));
        add(formatWarpEndpoint(v6, 8443));
      }
    }
  }
  add(formatWarpEndpoint(host, 500));
  add(formatWarpEndpoint(host, 4500));
  return out;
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

  /// SEC1 ECPrivateKey DER (what usque/mihomo store).
  String get privateKeyDerB64 => base64.encode([
    ..._hexBytes('30770201010420'),
    ...privateKey,
    ..._hexBytes('a00a06082a8648ce3d030107a14403420004'),
    ...publicX,
    ...publicY,
  ]);

  /// PKCS#8 DER — the form Xray's MASQUE transport parses
  /// (x509.ParsePKCS8PrivateKey). Emitting SEC1 relied on the
  /// config layer converting it; a core that passes the key
  /// through raw then fails every MASQUE dial with the VPN
  /// up and no traffic. New identities store this form.
  String get privateKeyPkcs8B64 => base64.encode([
    ..._hexBytes(
      '308187020100301306072a8648ce3d020106082a8648ce3d030107046d306b0201010420',
    ),
    ...privateKey,
    ..._hexBytes('a14403420004'),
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

  /// Registered IPv6 endpoint host, '' when absent / old save.
  final String endpointV6;
  final String accountId;
  final String token;

  /// Confirmed `warp_enabled` at registration (see
  /// [WarpAccount.warpEnabled]); false on old saves.
  final bool warpEnabled;
  const MasqueAccount({
    required this.privateKey,
    required this.endpointPublicKey,
    required this.addressV4,
    required this.addressV6,
    required this.endpoint,
    this.endpointV6 = '',
    required this.accountId,
    required this.token,
    this.warpEnabled = false,
  });

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'endpointPublicKey': endpointPublicKey,
    'addressV4': addressV4,
    'addressV6': addressV6,
    'endpoint': endpoint,
    'endpointV6': endpointV6,
    'accountId': accountId,
    'token': token,
    'warpEnabled': warpEnabled,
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
        endpointV6: _cleanAddr(warpEndpointHost('${j['endpointV6'] ?? ''}')),
        accountId: '${j['accountId']}',
        token: '${j['token']}',
        warpEnabled: j['warpEnabled'] == true,
      );
      if ([
        a.privateKey,
        a.endpointPublicKey,
        a.addressV4,
        a.endpoint,
        a.accountId,
        a.token,
      ].any((v) => v.isEmpty || v == 'null')) {
        return null;
      }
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

/// Normalizes a stored MASQUE private key to base64 PKCS#8
/// DER for the Xray outbound. Saved identities hold SEC1
/// (121-byte) keys; those are rewrapped around the same
/// scalar+point so an already-enrolled device works without
/// re-registering. Anything unrecognized passes through
/// PEM-stripped — the core then judges it, not us.
String masquePrivateKeyPkcs8B64(String stored) {
  final b64 = stored
      .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
      .replaceAll(RegExp(r'-----END [^-]+-----'), '')
      .replaceAll(RegExp(r'\s+'), '');
  try {
    final der = base64.decode(base64.normalize(b64));
    // Already PKCS#8 P-256 (138 bytes, 30 81 87 02 01 00 …).
    if (der.length == 138 &&
        der[0] == 0x30 &&
        der[1] == 0x81 &&
        der[2] == 0x87) {
      return base64.encode(der);
    }
    // SEC1 as generated here / by openssl ec: 30 77 02 01 01
    // 04 20 <scalar:32> a0 0a … a1 44 03 42 00 04 <point:64>.
    if (der.length == 121 &&
        der[0] == 0x30 &&
        der[1] == 0x77 &&
        der[5] == 0x04 &&
        der[6] == 0x20 &&
        der[56] == 0x04) {
      return base64.encode([
        ..._hexBytes(
          '308187020100301306072a8648ce3d020106082a8648ce3d030107046d306b0201010420',
        ),
        ...der.sublist(7, 39),
        ..._hexBytes('a14403420004'),
        ...der.sublist(57, 121),
      ]);
    }
  } catch (_) {}
  return b64;
}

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
    final v6Host = _cleanAddr(warpEndpointHost('${endpoint['v6'] ?? ''}'));
    final account = MasqueAccount(
      privateKey: privateKeyDerB64,
      // Endpoint public key: PEM SPKI from the API, stored as
      // bare base64 DER — the exact bytes Xray pins against
      // the leaf certificate's RawSubjectPublicKeyInfo.
      endpointPublicKey: _stripPem('${peer['public_key']}'),
      addressV4: _cleanAddr('${addrs['v4']}'),
      addressV6: _cleanAddr('${addrs['v6'] ?? ''}'),
      endpoint: ep,
      endpointV6: v6Host.contains(':') ? v6Host : '',
      accountId: '${j['id'] ?? ''}',
      token: token.isNotEmpty ? token : '${j['token'] ?? ''}',
      warpEnabled: j['warp_enabled'] == true,
    );
    if (account.endpointPublicKey.isEmpty || account.addressV4.isEmpty) {
      return null;
    }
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
        'key': base64.encode(await Isolate.run(() => x25519PublicKey(wgPriv))),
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
      privateKeyDerB64: key.privateKeyPkcs8B64,
      token: token,
    );
    if (account == null) {
      log?.call('MASQUE registration failed: final config was incomplete');
      return null;
    }
    if (!account.warpEnabled && enabled['warp_enabled'] != true) {
      log?.call(
        'MASQUE registration failed: Cloudflare did not enable WARP for this device',
      );
      return null;
    }
    log?.call(
      'MASQUE: identity enrolled and warp_enabled '
      '(endpoint ${account.endpoint}'
      '${account.endpointV6.isEmpty ? '' : ', IPv6 ${account.endpointV6}'})',
    );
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
/// [fragment] adds a TLS-hello fragment mask to the H2 form,
/// tuned by [options] when fragment tuning is enabled; the
/// fake-host field overrides the SNI (the endpoint certificate
/// is pinned by public key, so the name is free to choose),
/// and mux rides the outbound when enabled.
String masqueConfigJson(
  MasqueAccount a, {
  String address = '162.159.198.2',
  int port = 443,
  bool h3 = false,
  bool fragment = false,
  String serverName = '',
  WarpOptions options = const WarpOptions(),
}) {
  final frag = fragment || (options.fragEnabled && !h3);
  final fakeHost = options.fragEnabled ? options.fragFakeHost.trim() : '';
  final sni = fakeHost.isNotEmpty
      ? fakeHost
      : serverName.isNotEmpty
      ? serverName
      : 'consumer-masque.cloudflareclient.com';
  final label =
      'MASQUE ${h3 ? 'H3' : 'H2'}${frag && !h3 ? '+fragment' : ''}'
      '${sni == 'consumer-masque.cloudflareclient.com' ? '' : ' sni=$sni'} '
      '${formatWarpEndpoint(address, port)}';
  return jsonEncode({
    'log': {'loglevel': 'warning'},
    'remarks': options.remark.trim().isEmpty
        ? label
        : '${options.remark.trim()} | $label',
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
            // Explicit per Xray docs: with warp set, host/path
            // default to cloudflareaccess.com + '/'. Stating
            // them keeps a fake-host SNI from ever becoming the
            // CONNECT-IP :authority (host > serverName priority).
            'host': 'cloudflareaccess.com',
            'path': '/',
            'warp': {
              // PKCS#8 for Xray's transport; saved SEC1 keys
              // are rewrapped here (see masquePrivateKeyPkcs8B64).
              'privateKey': masquePrivateKeyPkcs8B64(a.privateKey),
              'publicKey': _stripPem(a.endpointPublicKey),
              'address': [
                '${_cleanAddr(a.addressV4)}/32',
                if (_cleanAddr(a.addressV6).isNotEmpty)
                  '${_cleanAddr(a.addressV6)}/128',
              ],
            },
          },
          'security': 'tls',
          'tlsSettings': {
            'serverName': sni,
            'alpn': [h3 ? 'h3' : 'h2'],
            // H2 TLS fingerprint defaults to chrome in Xray;
            // state it so a core default change cannot drift.
            if (!h3) 'fingerprint': 'chrome',
          },
          if (frag && !h3)
            'finalmask': {
              'tcp': [
                {
                  'type': 'fragment',
                  'settings': {
                    'packets': options.fragEnabled
                        ? options.fragPackets
                        : 'tlshello',
                    'lengths': [
                      options.fragEnabled &&
                              validWarpRange(options.fragLength, max: 1400)
                          ? options.fragLength.trim()
                          : '10-20',
                    ],
                    'delays': [
                      options.fragEnabled &&
                              validWarpRange(options.fragInterval, max: 1000)
                          ? options.fragInterval.trim()
                          : '10-20',
                    ],
                    'maxSplit':
                        options.fragEnabled &&
                            validWarpRange(options.fragBatch, max: 64)
                        ? options.fragBatch.trim()
                        : '3-6',
                  },
                },
              ],
            },
          if (h3 && options.noiseOn) 'finalmask': warpNoiseMask(options),
        },
        // No 'mux': the MASQUE outbound does not support Mux
        // (Xray docs), whatever the fragment settings say.
        'tag': 'proxy',
      },
      {'protocol': 'freedom', 'tag': 'direct'},
      {'protocol': 'blackhole', 'tag': 'blackhole'},
    ],
    'routing': {'domainStrategy': 'AsIs', 'rules': []},
  });
}

/// MASQUE consumer edge (usque/Hiddify defaults): HTTP/2
/// over TCP on 162.159.198.2 (the whole 198.0/24 answers H2
/// except .1, which is a plain CDN edge on TCP), HTTP/3 over
/// QUIC on 162.159.198.1/.2; IPv6 2606:4700:103::1 (H3) and
/// ::2 (H2). Ports 443/500/1701/4443/4500/8095/8443. The
/// registered endpoint from the API is the H3 host (.1) —
/// the old list dialed it as H2 second, where it can never
/// complete MASQUE; it now enters as H3. Extra H2 hosts
/// (.3/.4/.10, 199.2) ride late: same pinned endpoint key,
/// different anycast addresses when .2 is filtered.
const kMasqueH2Hosts = [
  '162.159.198.2',
  '162.159.198.10',
  '162.159.198.3',
  '162.159.198.4',
  '162.159.199.2',
];
const kMasquePorts = [443, 8443, 8095, 4443, 500, 1701, 4500];
const kMasqueH2HostV6 = '2606:4700:103::2';
const kMasqueH3HostV6 = '2606:4700:103::1';

List<String> masqueCandidateConfigs(
  MasqueAccount a, {
  WarpOptions options = const WarpOptions(),
}) {
  final out = <String>[];
  final seen = <String>{};
  void add(String cfg) {
    if (seen.add(cfg)) out.add(cfg);
  }

  // Order (2026-12-22 phone log: every H2 .2 port carried no
  // traffic and H3 was never reached in round 1):
  //  1. H3 on the REGISTERED endpoint (.1): the endpoint the
  //     API issued and the publicKey pin belongs to. Xray docs
  //     warn .1 returns a different certificate than the .2 H2
  //     edge, so .1 must be tried as H3 with the API pin, and
  //     .2 H2 must not be assumed pin-identical — both go early
  //     and the traffic proof decides.
  //  2. H2 .2:443 plain, then +fragment (SNI hello split).
  //  3. H2 .2:8443, H2 with zt-masque SNI (usque's recommended
  //     name; consumer-masque is the most filterable string),
  //     H3 .1 alt port.
  final epHost = warpEndpointHost(a.endpoint.trim());
  final h3Host = epHost.isNotEmpty ? epHost : '162.159.198.1';
  add(masqueConfigJson(a, address: h3Host, h3: true, options: options));
  add(masqueConfigJson(a, options: options)); // H2 .2:443
  add(masqueConfigJson(a, fragment: true, options: options));
  add(masqueConfigJson(a, port: 8443, options: options));
  add(
    masqueConfigJson(
      a,
      serverName: 'zt-masque.cloudflareclient.com',
      options: options,
    ),
  );
  add(
    masqueConfigJson(
      a,
      address: h3Host,
      port: 8443,
      h3: true,
      options: options,
    ),
  );
  add(masqueConfigJson(a, port: 8095, options: options));
  add(masqueConfigJson(a, port: 4443, options: options));
  if (epHost.isNotEmpty &&
      epHost != '162.159.198.1' &&
      epHost != '162.159.198.2') {
    add(masqueConfigJson(a, address: epHost, options: options));
  }
  add(
    masqueConfigJson(a, address: '162.159.198.1', h3: true, options: options),
  );
  add(masqueConfigJson(a, port: 500, options: options));
  add(masqueConfigJson(a, port: 1701, options: options));
  add(masqueConfigJson(a, port: 4500, options: options));
  // H3 on .2 very late: .2 is the H2 edge and its certificate
  // differs from .1's, so the API pin may never match there.
  add(masqueConfigJson(a, h3: true, options: options)); // H3 .2:443
  // IPv6: registered host first, then the known 103:: pair.
  if (a.endpointV6.isNotEmpty) {
    add(masqueConfigJson(a, address: a.endpointV6, h3: true, options: options));
  }
  add(masqueConfigJson(a, address: kMasqueH2HostV6, options: options)); // H2 v6
  add(
    masqueConfigJson(a, address: kMasqueH3HostV6, h3: true, options: options),
  );
  add(
    masqueConfigJson(a, address: kMasqueH2HostV6, port: 8443, options: options),
  );
  // Extra H2 anycast hosts, then alt ports on the best ones.
  for (final host in kMasqueH2Hosts.skip(1)) {
    add(masqueConfigJson(a, address: host, options: options));
  }
  for (final host in kMasqueH2Hosts.skip(1).take(2)) {
    add(masqueConfigJson(a, address: host, port: 8443, options: options));
    add(masqueConfigJson(a, address: host, port: 8095, options: options));
  }
  // H3 alt ports (UDP 443 is often blocked; the others ride).
  for (final port in const [8443, 8095, 4443, 500, 1701, 4500]) {
    add(
      masqueConfigJson(
        a,
        address: '162.159.198.1',
        port: port,
        h3: true,
        options: options,
      ),
    );
  }
  return out;
}

/// The full WARP candidate list, interleaved across transports.
/// Root cause of the 2026-12-22 phone failure: the list was all
/// MASQUE first and the engine tries at most 8 candidates per
/// run, so WireGuard was never attempted at all — and several
/// MASQUE hosts were pin-doomed. Here the first 8 already cover
/// MASQUE H2 (plain/fragment/alt-port), WireGuard on several
/// ports/hosts; later rounds (store rotates the window) cover
/// the long port scan, H3 and Wnoise variants.
List<String> warpCandidateConfigs({
  WarpAccount? wg,
  MasqueAccount? masque,
  WarpOptions options = const WarpOptions(),
}) {
  final masqueCfgs = masque == null
      ? const <String>[]
      : masqueCandidateConfigs(masque, options: options);
  final wgEps = wg == null
      ? const <String>[]
      : warpCandidateEndpoints(wg, options: options);
  String wgCfg(int i, {bool noise = false}) =>
      warpConfigJson(wg!, endpoint: wgEps[i], options: options, noise: noise);
  final out = <String>[];
  final seen = <String>{};
  void add(String? cfg) {
    if (cfg != null && seen.add(cfg)) out.add(cfg);
  }

  String? m(int i) => i < masqueCfgs.length ? masqueCfgs[i] : null;
  String? w(int i, {bool noise = false}) =>
      wg != null && i < wgEps.length ? wgCfg(i, noise: noise) : null;

  // Internal identity: its exact endpoint first (with Wnoise as
  // saved), then the interleaved scan.
  if (wg != null && options.hasInternal && options.noiseOn) {
    add(w(0, noise: true));
  }
  // First round (8) ALWAYS covers both transports, whatever
  // the probes said: MASQUE H3 .1, H2 .2 plain+fragment, and
  // WireGuard on 5 host/port pairs (2408/2408/500/1701/4500).
  add(m(0)); // MASQUE H3 registered/.1:443
  add(w(0)); // WG registered/internal endpoint
  add(w(1)); // WG 162.159.192.1:2408
  add(m(1)); // MASQUE H2 198.2:443
  add(w(2)); // WG 162.159.193.1:500
  add(m(2)); // MASQUE H2+fragment 198.2:443
  add(w(3)); // WG 162.159.195.1:1701
  add(w(4)); // WG 188.114.96.1:4500
  // Remaining MASQUE and WG interleaved 1:2 (WG has far more
  // port/host combinations worth covering).
  var mi = 3, wi = 5;
  while (mi < masqueCfgs.length || wi < wgEps.length) {
    add(m(mi++));
    add(w(wi++));
    add(w(wi++));
  }
  // Wnoise variants of the best WG endpoints, late: if plain
  // handshakes are fingerprinted, these get their turn; if the
  // core rejects the mask, only these late candidates die.
  if (wg != null && options.noiseOn) {
    for (var i = 0; i < wgEps.length && i < 6; i++) {
      add(w(i, noise: true));
    }
  }
  return out;
}

/// Human label for one candidate config, for the connect log:
/// 'MASQUE H2 162.159.198.2:443', 'MASQUE H2+fragment ...',
/// 'WireGuard 162.159.192.1:2408', 'WireGuard+noise ...'.
/// The engine remark is bare host:port, which made plain /
/// fragment / H3 attempts indistinguishable in the phone log.
String warpCandidateLabel(String cfgJson) {
  try {
    final d = jsonDecode(cfgJson) as Map<String, dynamic>;
    for (final o in (d['outbounds'] as List)) {
      if (o is! Map) continue;
      final proto = '${o['protocol']}';
      if (proto == 'wireguard') {
        final s = o['settings'] as Map;
        final peer = (s['peers'] as List).first as Map;
        final ss = o['streamSettings'];
        final noise = ss is Map && ss['finalmask'] != null;
        return 'WireGuard${noise ? '+noise' : ''} ${peer['endpoint']}';
      }
      if (proto == 'masque') {
        final s = o['settings'] as Map;
        final ss = o['streamSettings'] as Map;
        final alpn =
            ((ss['tlsSettings'] as Map)['alpn'] as List).first as String;
        final frag = ss['finalmask'] != null && alpn == 'h2';
        final sni = '${(ss['tlsSettings'] as Map)['serverName'] ?? ''}';
        return 'MASQUE ${alpn.toUpperCase()}${frag ? '+fragment' : ''}'
            '${sni.isEmpty || sni == 'consumer-masque.cloudflareclient.com' ? '' : ' sni=$sni'} '
            '${formatWarpEndpoint('${s['address']}', (s['port'] as num).toInt())}';
      }
    }
  } catch (_) {}
  return 'WARP candidate';
}

// ----------------------------------------------------------
// Endpoint probes (reorder-only, never exclude)
//
// Phone log 2026-12-22: "Server check: tested 24, reachable 0"
// — the generic probe cannot see UDP/WireGuard or MASQUE at
// all, so candidates were tried blind, 8 at a time, each
// burning a full VPN-up traffic proof. These probes run BEFORE
// the VPN comes up: a real WireGuard handshake initiation
// (Noise IK, reserved bytes included) per UDP endpoint and a
// TLS handshake per MASQUE endpoint. Responders move to the
// front of the candidate list; non-responders stay in line,
// because a probe can be filtered where the tunnel is not.
// ----------------------------------------------------------

const _blake2sIv = [
  0x6A09E667,
  0xBB67AE85,
  0x3C6EF372,
  0xA54FF53A,
  0x510E527F,
  0x9B05688C,
  0x1F83D9AB,
  0x5BE0CD19,
];
const _blake2sSigma = [
  [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
  [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
  [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
  [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
  [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
  [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
  [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
  [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
  [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
  [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
];

int _rotr32(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF;

/// BLAKE2s (RFC 7693), unkeyed or keyed (key <= 32 bytes),
/// [outLen] 16 or 32. The digest length is part of the
/// parameter block: a 16-byte digest is NOT a truncation of
/// the 32-byte one. WireGuard's MAC is Keyed-BLAKE2s(…, 16);
/// truncating a 256-bit digest made every probe packet fail
/// mac1 verification and the responder silently drop it
/// (phone log 2026-12-22: 0/28 answered).
Uint8List blake2s(List<int> data, {List<int> key = const [], int outLen = 32}) {
  final h = [..._blake2sIv];
  h[0] ^= 0x01010000 ^ (key.length << 8) ^ outLen;
  final blocks = <Uint8List>[];
  var input = Uint8List.fromList(data);
  if (key.isNotEmpty) {
    final kb = Uint8List(64)..setRange(0, key.length, key);
    input = Uint8List.fromList([...kb, ...input]);
  }
  if (input.isEmpty) input = Uint8List(0);
  var offset = 0;
  var counter = 0;
  while (true) {
    final remaining = input.length - offset;
    final take = remaining > 64 ? 64 : remaining;
    final isLast = remaining <= 64;
    final block = Uint8List(64);
    if (take > 0) block.setRange(0, take, input, offset);
    counter += take;
    blocks.add(block);
    // Compress inline (counter/last flag differ per block).
    final m = List<int>.generate(
      16,
      (i) => ByteData.sublistView(
        block,
        i * 4,
        i * 4 + 4,
      ).getUint32(0, Endian.little),
    );
    final v = [...h, ..._blake2sIv];
    v[12] ^= counter & 0xFFFFFFFF;
    v[13] ^= (counter >> 32) & 0xFFFFFFFF;
    if (isLast) v[14] ^= 0xFFFFFFFF;
    int g(int a, int b, int c, int d, int x, int y) {
      v[a] = (v[a] + v[b] + x) & 0xFFFFFFFF;
      v[d] = _rotr32(v[d] ^ v[a], 16);
      v[c] = (v[c] + v[d]) & 0xFFFFFFFF;
      v[b] = _rotr32(v[b] ^ v[c], 12);
      v[a] = (v[a] + v[b] + y) & 0xFFFFFFFF;
      v[d] = _rotr32(v[d] ^ v[a], 8);
      v[c] = (v[c] + v[d]) & 0xFFFFFFFF;
      v[b] = _rotr32(v[b] ^ v[c], 7);
      return 0;
    }

    for (var round = 0; round < 10; round++) {
      final s = _blake2sSigma[round];
      g(0, 4, 8, 12, m[s[0]], m[s[1]]);
      g(1, 5, 9, 13, m[s[2]], m[s[3]]);
      g(2, 6, 10, 14, m[s[4]], m[s[5]]);
      g(3, 7, 11, 15, m[s[6]], m[s[7]]);
      g(0, 5, 10, 15, m[s[8]], m[s[9]]);
      g(1, 6, 11, 12, m[s[10]], m[s[11]]);
      g(2, 7, 8, 13, m[s[12]], m[s[13]]);
      g(3, 4, 9, 14, m[s[14]], m[s[15]]);
    }
    for (var i = 0; i < 8; i++) {
      h[i] ^= v[i] ^ v[i + 8];
    }
    if (isLast) break;
    offset += 64;
  }
  final out = Uint8List(outLen);
  for (var i = 0; i * 4 < outLen; i++) {
    final word = ByteData(4)..setUint32(0, h[i], Endian.little);
    final n = outLen - i * 4 > 4 ? 4 : outLen - i * 4;
    out.setRange(i * 4, i * 4 + n, word.buffer.asUint8List());
  }
  return out;
}

/// BLAKE2s-256 (WireGuard HASH).
Uint8List blake2s256(List<int> data, {List<int> key = const []}) =>
    blake2s(data, key: key);

Uint8List _hmacBlake2s(List<int> key, List<int> data) {
  final k = key.length > 32 ? blake2s256(key) : Uint8List.fromList(key);
  final ipad = Uint8List(64), opad = Uint8List(64);
  for (var i = 0; i < 64; i++) {
    final b = i < k.length ? k[i] : 0;
    ipad[i] = b ^ 0x36;
    opad[i] = b ^ 0x5C;
  }
  return blake2s256([
    ...opad,
    ...blake2s256([...ipad, ...data]),
  ]);
}

/// WireGuard KDF (HKDF-HMAC-BLAKE2s): returns [out1, out2].
(List<int>, List<int>) _wgKdf2(List<int> ck, List<int> input) {
  final temp = _hmacBlake2s(ck, input);
  final out1 = _hmacBlake2s(temp, [0x01]);
  final out2 = _hmacBlake2s(temp, [...out1, 0x02]);
  return (out1, out2);
}

/// WireGuard KDF1: ck' = HMAC(HMAC(ck, input), 0x01).
List<int> _wgKdf1(List<int> ck, List<int> input) =>
    _hmacBlake2s(_hmacBlake2s(ck, input), [0x01]);

int _rotl32(int x, int n) => ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF;

Uint8List _chacha20Block(List<int> key, int counter, List<int> nonce) {
  final consts = [0x61707865, 0x3320646E, 0x79622D32, 0x6B206574];
  int word(List<int> b, int i) =>
      b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24);
  final state = [
    ...consts,
    for (var i = 0; i < 8; i++) word(key, i * 4),
    counter,
    for (var i = 0; i < 3; i++) word(nonce, i * 4),
  ];
  final work = [...state];
  void qr(int a, int b, int c, int d) {
    work[a] = (work[a] + work[b]) & 0xFFFFFFFF;
    work[d] = _rotl32(work[d] ^ work[a], 16);
    work[c] = (work[c] + work[d]) & 0xFFFFFFFF;
    work[b] = _rotl32(work[b] ^ work[c], 12);
    work[a] = (work[a] + work[b]) & 0xFFFFFFFF;
    work[d] = _rotl32(work[d] ^ work[a], 8);
    work[c] = (work[c] + work[d]) & 0xFFFFFFFF;
    work[b] = _rotl32(work[b] ^ work[c], 7);
  }

  for (var i = 0; i < 10; i++) {
    qr(0, 4, 8, 12);
    qr(1, 5, 9, 13);
    qr(2, 6, 10, 14);
    qr(3, 7, 11, 15);
    qr(0, 5, 10, 15);
    qr(1, 6, 11, 12);
    qr(2, 7, 8, 13);
    qr(3, 4, 9, 14);
  }
  final out = Uint8List(64);
  for (var i = 0; i < 16; i++) {
    ByteData.sublistView(
      out,
      i * 4,
      i * 4 + 4,
    ).setUint32(0, (work[i] + state[i]) & 0xFFFFFFFF, Endian.little);
  }
  return out;
}

Uint8List _chacha20Xor(
  List<int> key,
  int counter,
  List<int> nonce,
  List<int> data,
) {
  final out = Uint8List(data.length);
  var ctr = counter;
  for (var off = 0; off < data.length; off += 64) {
    final block = _chacha20Block(key, ctr++, nonce);
    final n = data.length - off > 64 ? 64 : data.length - off;
    for (var i = 0; i < n; i++) {
      out[off + i] = data[off + i] ^ block[i];
    }
  }
  return out;
}

/// Poly1305 one-time MAC (RFC 8439).
Uint8List _poly1305Mac(List<int> msg, List<int> key) {
  BigInt le(List<int> b, [int extra = 0]) {
    var v = BigInt.zero;
    for (var i = b.length - 1; i >= 0; i--) {
      v = (v << 8) | BigInt.from(b[i]);
    }
    if (extra != 0) v += BigInt.one << (8 * b.length);
    return v;
  }

  final rBytes = Uint8List.fromList(key.sublist(0, 16));
  rBytes[3] &= 15;
  rBytes[7] &= 15;
  rBytes[11] &= 15;
  rBytes[15] &= 15;
  rBytes[4] &= 252;
  rBytes[8] &= 252;
  rBytes[12] &= 252;
  final r = le(rBytes);
  final s = le(key.sublist(16, 32));
  final p = (BigInt.one << 130) - BigInt.from(5);
  var acc = BigInt.zero;
  for (var off = 0; off < msg.length; off += 16) {
    final end = off + 16 > msg.length ? msg.length : off + 16;
    final block = msg.sublist(off, end);
    acc = ((acc + le(block, 1)) * r) % p;
  }
  final tag = (acc + s) % (BigInt.one << 128);
  final out = Uint8List(16);
  var v = tag;
  for (var i = 0; i < 16; i++) {
    out[i] = (v & BigInt.from(0xFF)).toInt();
    v >>= 8;
  }
  return out;
}

/// ChaCha20-Poly1305 AEAD encrypt (RFC 8439), 12-byte nonce.
Uint8List chachaPolyEncrypt(
  List<int> key,
  List<int> nonce,
  List<int> plaintext,
  List<int> aad,
) {
  final polyKey = _chacha20Block(key, 0, nonce).sublist(0, 32);
  final cipher = _chacha20Xor(key, 1, nonce, plaintext);
  List<int> pad16(int n) => List.filled((16 - n % 16) % 16, 0);
  List<int> len64(int n) =>
      (ByteData(8)..setUint64(0, n, Endian.little)).buffer.asUint8List();
  final macData = [
    ...aad,
    ...pad16(aad.length),
    ...cipher,
    ...pad16(cipher.length),
    ...len64(aad.length),
    ...len64(cipher.length),
  ];
  return Uint8List.fromList([...cipher, ..._poly1305Mac(macData, polyKey)]);
}

/// Builds a WireGuard handshake initiation (148 bytes) for
/// [account] exactly as the core would: Noise IK, the account's
/// reserved bytes in the header, mac1 over the packet. A
/// handshake response (type 2) or cookie reply (type 3) from
/// the endpoint proves it is alive AND accepts this identity.
Uint8List warpHandshakeInitiation(
  WarpAccount account, {
  Uint8List? ephemeralPrivate,
  int senderIndex = 0xA61CE001,
  DateTime? now,
}) {
  final staticPriv = base64.decode(base64.normalize(account.privateKey));
  final staticPub = x25519PublicKey(Uint8List.fromList(staticPriv));
  final peerPub = base64.decode(base64.normalize(account.peerPublicKey));
  final r = Random.secure();
  final ephPriv =
      ephemeralPrivate ??
      Uint8List.fromList(List<int>.generate(32, (_) => r.nextInt(256)));
  final ephPub = x25519PublicKey(ephPriv);

  var ck = blake2s256(utf8.encode('Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s'));
  var hash = blake2s256([
    ...ck,
    ...utf8.encode('WireGuard v1 zx2c4 Jason@zx2c4.com'),
  ]);
  hash = blake2s256([...hash, ...peerPub]);
  hash = blake2s256([...hash, ...ephPub]);
  // Noise "e" token also mixes the ephemeral public key into
  // the chaining key (WireGuard protocol, first message:
  // temp = HMAC(ck, ephemeral); ck = HMAC(temp, 0x1)). The
  // old probe skipped this, so encrypted_static never
  // decrypted on the responder — silent drop, 0/28.
  ck = Uint8List.fromList(_wgKdf1(ck, ephPub));
  final (ck1, k1) = _wgKdf2(ck, x25519Dh(ephPriv, Uint8List.fromList(peerPub)));
  ck = Uint8List.fromList(ck1);
  final nonce = Uint8List(12);
  final encStatic = chachaPolyEncrypt(k1, nonce, staticPub, hash);
  hash = blake2s256([...hash, ...encStatic]);
  final (ck2, k2) = _wgKdf2(
    ck,
    x25519Dh(Uint8List.fromList(staticPriv), Uint8List.fromList(peerPub)),
  );
  ck = Uint8List.fromList(ck2);
  // TAI64N timestamp: 8-byte big-endian seconds (+2^62 offset)
  // and 4-byte nanoseconds.
  final t = now ?? DateTime.now();
  final secs = t.millisecondsSinceEpoch ~/ 1000 + 4611686018427387914;
  final ts = Uint8List(12);
  ByteData.sublistView(ts, 0, 8).setUint64(0, secs, Endian.big);
  ByteData.sublistView(
    ts,
    8,
    12,
  ).setUint32(0, (t.millisecond * 1000 + t.microsecond) * 1000, Endian.big);
  final encTs = chachaPolyEncrypt(k2, nonce, ts, hash);

  final reserved = account.reserved.length == 3
      ? account.reserved
      : const [0, 0, 0];
  final packet = BytesBuilder()
    ..add([1, reserved[0], reserved[1], reserved[2]])
    ..add(
      (ByteData(
        4,
      )..setUint32(0, senderIndex, Endian.little)).buffer.asUint8List(),
    )
    ..add(ephPub)
    ..add(encStatic)
    ..add(encTs);
  final mac1Key = blake2s256([...utf8.encode('mac1----'), ...peerPub]);
  // MAC(key, input) = Keyed-BLAKE2s(key, input, 16) — a
  // 16-byte digest, not the first half of a 32-byte one.
  final mac1 = blake2s(packet.toBytes(), key: mac1Key, outLen: 16);
  packet
    ..add(mac1)
    ..add(Uint8List(16)); // mac2: no cookie yet
  return packet.toBytes();
}

/// True when [data] is a WireGuard handshake response
/// (type 2, 92 bytes) or cookie reply (type 3, 64 bytes)
/// addressed to [senderIndex] when given. Length + receiver
/// index are checked so stray UDP noise cannot promote a
/// dead endpoint.
bool isWarpHandshakeReply(List<int> data, {int? senderIndex}) {
  if (data.length < 12) return false;
  final type = data[0];
  if (type == 2 && data.length != 92) return false;
  if (type == 3 && data.length != 64) return false;
  if (type != 2 && type != 3) return false;
  if (senderIndex != null) {
    final receiver = ByteData.sublistView(
      Uint8List.fromList(data),
      8,
      12,
    ).getUint32(0, Endian.little);
    if (receiver != senderIndex) return false;
  }
  return true;
}

/// Probes WireGuard [endpoints] in parallel with real
/// handshake initiations. Returns the endpoints that
/// answered, in input order. Bounded: at most
/// [maxEndpoints], one [timeout] total.
///
/// Each endpoint gets its OWN initiation (fresh ephemeral,
/// sender index, strictly increasing TAI64N timestamp): the
/// responder discards timestamps <= the greatest seen for
/// this static key, so spraying one identical packet at
/// many anycast addresses that land on the same server made
/// all but the first look dead. Handshake-answered proves
/// the endpoint accepts this identity; it is NOT
/// traffic-proven — the engine still proves real traffic.
Future<List<String>> probeWarpEndpoints(
  WarpAccount account,
  List<String> endpoints, {
  Duration timeout = const Duration(milliseconds: 2500),
  int maxEndpoints = 40,
  void Function(String)? log,
}) async {
  final targets = endpoints.take(maxEndpoints).toList();
  if (targets.isEmpty) return const [];
  if (!account.warpEnabled && account.accountId != 'internal') {
    log?.call(
      'WARP probe: saved identity has no confirmed warp_enabled '
      '(registered before the enable fix, or enable failed); '
      'handshake may answer but traffic will not — re-register if all candidates fail',
    );
  }
  final baseIndex = 0xA61CE000 + Random.secure().nextInt(0x1000);
  // Timestamps end at "now" and increase per endpoint, so no
  // probe packet is future-dated against the core's own
  // handshake that follows.
  final baseTime = DateTime.now().subtract(
    Duration(milliseconds: targets.length),
  );
  List<Uint8List> packets;
  try {
    packets = await Isolate.run(
      () => [
        for (var i = 0; i < targets.length; i++)
          warpHandshakeInitiation(
            account,
            senderIndex: baseIndex + i,
            now: baseTime.add(Duration(milliseconds: i)),
          ),
      ],
    );
  } catch (e) {
    log?.call('WARP probe: could not build handshake (${e.runtimeType})');
    return const [];
  }
  // Local IPv6 route check: without a global IPv6 address,
  // IPv6 endpoints can only produce socket errors (2026-12-22
  // log: 42 errors for 40 endpoints — ICMP/send errors were
  // counted per event, not per endpoint, and IPv6 targets on
  // an IPv4-only network errored instead of being skipped).
  var hasV6 = false;
  try {
    final ifaces = await NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv6,
    );
    hasV6 = ifaces.any(
      (i) => i.addresses.any((a) => !a.isLinkLocal && !a.isLoopback),
    );
  } catch (_) {
    hasV6 = false;
  }
  final answered = <String>{};
  // Per-endpoint outcome, counted ONCE per endpoint:
  // answered | no-reply | socket-error | dns-error |
  // skipped-no-ipv6. Error total can never exceed targets.
  final outcome = <String, String>{};
  final errorKind = <String, String>{};
  final sockets = <RawDatagramSocket>[];
  try {
    await Future.wait([
      for (var i = 0; i < targets.length; i++)
        () async {
          final ep = targets[i];
          final packet = packets[i];
          final senderIndex = baseIndex + i;
          final parsed = parseWarpEndpoint(ep);
          final port = parsed.port ?? 2408;
          final wantV6 = parsed.host.contains(':');
          if (wantV6 && !hasV6) {
            outcome[ep] = 'skipped-no-ipv6';
            return;
          }
          var closed = false;
          Timer? resend;
          try {
            // IP literals skip DNS; hostnames prefer IPv4
            // (engage resolves both families; an IPv6 pick on
            // an IPv4-only network was pure socket errors).
            final literal = InternetAddress.tryParse(parsed.host);
            final InternetAddress addr;
            if (literal != null) {
              addr = literal;
            } else {
              final addrs = await InternetAddress.lookup(
                parsed.host,
                type: hasV6
                    ? InternetAddressType.any
                    : InternetAddressType.IPv4,
              ).timeout(timeout);
              if (addrs.isEmpty) {
                outcome[ep] = 'dns-error';
                return;
              }
              addr = addrs.firstWhere(
                (a) =>
                    a.type ==
                    (wantV6
                        ? InternetAddressType.IPv6
                        : InternetAddressType.IPv4),
                orElse: () => addrs.first,
              );
              if (addr.type == InternetAddressType.IPv6 && !hasV6) {
                outcome[ep] = 'skipped-no-ipv6';
                return;
              }
            }
            final socket = await RawDatagramSocket.bind(
              addr.type == InternetAddressType.IPv6
                  ? InternetAddress.anyIPv6
                  : InternetAddress.anyIPv4,
              0,
            );
            sockets.add(socket);
            final done = socket
                .handleError((Object e) {
                  // ICMP port-unreachable etc.: record once,
                  // never per event.
                  if (!answered.contains(ep)) {
                    outcome[ep] = 'socket-error';
                    errorKind[ep] = '${e.runtimeType}';
                  }
                })
                .where((e) => e == RawSocketEvent.read)
                .map((_) => socket.receive())
                .where(
                  (d) =>
                      d != null &&
                      d.port == port &&
                      d.address.address == addr.address &&
                      isWarpHandshakeReply(d.data, senderIndex: senderIndex),
                )
                .first
                .timeout(timeout, onTimeout: () => null);
            if (socket.send(packet, addr, port) == 0) {
              outcome[ep] = 'socket-error';
              errorKind[ep] = 'send-0';
            }
            // One resend halfway with a FRESH packet (new
            // timestamp): resending the identical initiation
            // is a replay the responder discards if the first
            // copy arrived. Cancelled on reply/close so it
            // never sends on a closed socket.
            resend = Timer(timeout ~/ 2, () async {
              if (closed || answered.contains(ep)) return;
              try {
                final retry = await Isolate.run(
                  () => warpHandshakeInitiation(
                    account,
                    senderIndex: senderIndex,
                    now: DateTime.now(),
                  ),
                );
                if (!closed && socket.send(retry, addr, port) == 0) {
                  outcome[ep] = 'socket-error';
                  errorKind[ep] = 'send-0';
                }
              } catch (e) {
                if (!closed && !answered.contains(ep)) {
                  outcome[ep] = 'socket-error';
                  errorKind[ep] = '${e.runtimeType}';
                }
              }
            });
            if (await done != null) {
              answered.add(ep);
              outcome[ep] = 'answered';
            } else {
              outcome.putIfAbsent(ep, () => 'no-reply');
            }
          } catch (e) {
            // Unresolvable / unbindable / send-blocked endpoint:
            // not answered, stays in the candidate line.
            if (!answered.contains(ep)) {
              outcome[ep] = e is SocketException
                  ? 'socket-error'
                  : 'dns-error';
              errorKind[ep] = '${e.runtimeType}';
            }
          } finally {
            closed = true;
            resend?.cancel();
          }
        }(),
    ]);
  } finally {
    for (final s in sockets) {
      s.close();
    }
  }
  final out = [
    for (final ep in targets)
      if (answered.contains(ep)) ep,
  ];
  int count(String kind) => outcome.values.where((v) => v == kind).length;
  final errors = count('socket-error') + count('dns-error');
  final skipped = count('skipped-no-ipv6');
  final probed = targets.length - skipped;
  log?.call(
    'WARP probe: ${out.length}/$probed WireGuard endpoints '
    'handshake-answered (identity accepted; not traffic-proven), '
    '${count('no-reply')} no-reply'
    '${errors > 0 ? ', $errors socket/dns errors' : ''}'
    '${skipped > 0 ? ', $skipped IPv6 skipped (no IPv6 route)' : ''}'
    '${out.isEmpty ? '' : ' (${out.take(4).join(', ')})'}',
  );
  if (errors > 0) {
    final sample = [
      for (final ep in targets)
        if (outcome[ep] == 'socket-error' || outcome[ep] == 'dns-error')
          '$ep ${outcome[ep]}(${errorKind[ep] ?? '?'})',
    ].take(4).join(', ');
    log?.call('WARP probe WG errors: $sample');
  }
  return out;
}

/// Extra MASQUE endpoints probed alongside the caller's list
/// (the store passes four .2 ports): the H2 anycast hosts,
/// IPv6 pair and alt ports, so promotion can lift a working
/// host the caller did not name. Returned strings match
/// [warpCandidateLabel] endpoint tokens (IPv6 bracketed).
const kMasqueProbeEndpoints = <({String host, int port})>[
  (host: '162.159.198.2', port: 500),
  (host: '162.159.198.2', port: 1701),
  (host: '162.159.198.2', port: 4500),
  (host: '162.159.198.10', port: 443),
  (host: '162.159.198.3', port: 443),
  (host: '162.159.198.4', port: 443),
  (host: '162.159.199.2', port: 443),
  (host: kMasqueH2HostV6, port: 443),
  (host: kMasqueH2HostV6, port: 8443),
];

/// Probes MASQUE endpoints: TCP connect, then a TLS
/// handshake (SNI + h2 ALPN, certificate not verified — the
/// core pins the public key). The edge requires a client
/// certificate, so a bare probe often ends in a TLS alert
/// (certificate_required) even on a healthy endpoint: that
/// is classified TCP-answered/TLS-alert, still promoted,
/// and logged distinctly from TLS-answered. Neither is
/// traffic-proven. Returns 'host:port' (IPv6 bracketed)
/// strings that answered at least TCP, TLS-answered first
/// within input order.
Future<List<String>> probeMasqueEndpoints(
  List<({String host, int port})> endpoints, {
  Duration timeout = const Duration(milliseconds: 2500),
  bool includeExtras = true,
  void Function(String)? log,
}) async {
  final targets = <({String host, int port})>[];
  final seen = <String>{};
  for (final ep in [
    ...endpoints,
    if (includeExtras) ...kMasqueProbeEndpoints,
  ]) {
    if (seen.add(formatWarpEndpoint(ep.host, ep.port))) targets.add(ep);
  }
  final tlsAnswered = <String>{};
  final tcpOnly = <String>{};
  // Per-endpoint outcome for the log: tls | tcp-only |
  // no-answer | skipped-no-ipv6 (+ error kind). "1/13 TLS,
  // 7 TCP-only" alone never said WHICH endpoints or why.
  final outcome = <String, String>{};
  var hasV6 = false;
  try {
    final ifaces = await NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv6,
    );
    hasV6 = ifaces.any(
      (i) => i.addresses.any((a) => !a.isLinkLocal && !a.isLoopback),
    );
  } catch (_) {}
  await Future.wait([
    for (final ep in targets)
      () async {
        final label = formatWarpEndpoint(ep.host, ep.port);
        if (ep.host.contains(':') && !hasV6) {
          outcome[label] = 'skipped-no-ipv6';
          return;
        }
        Socket? raw;
        try {
          raw = await Socket.connect(ep.host, ep.port, timeout: timeout);
          try {
            final secure = await SecureSocket.secure(
              raw,
              host: 'consumer-masque.cloudflareclient.com',
              supportedProtocols: ['h2'],
              onBadCertificate: (_) => true,
            ).timeout(timeout);
            tlsAnswered.add(label);
            outcome[label] = 'tls';
            secure.destroy();
          } catch (e) {
            // TCP answered; TLS alerted/timed out (client-cert
            // requirement or SNI filtering). Still a live edge.
            tcpOnly.add(label);
            outcome[label] = 'tcp-only(${e.runtimeType})';
          }
          raw = null;
        } catch (e) {
          // No TCP answer: filtered/refused. Stays in line.
          outcome[label] = 'no-answer(${e.runtimeType})';
        } finally {
          raw?.destroy();
        }
      }(),
  ]);
  final out = [
    for (final ep in targets)
      if (tlsAnswered.contains(formatWarpEndpoint(ep.host, ep.port)))
        formatWarpEndpoint(ep.host, ep.port),
    for (final ep in targets)
      if (tcpOnly.contains(formatWarpEndpoint(ep.host, ep.port)))
        formatWarpEndpoint(ep.host, ep.port),
  ];
  final skipped = outcome.values
      .where((v) => v == 'skipped-no-ipv6')
      .length;
  log?.call(
    'WARP probe: ${tlsAnswered.length}/${targets.length - skipped} '
    'MASQUE endpoints TLS-answered, ${tcpOnly.length} '
    'TCP-answered only (TLS alert — client cert required, or '
    'SNI filtered; neither is traffic-proven)'
    '${skipped > 0 ? ', $skipped IPv6 skipped (no IPv6 route)' : ''}'
    '${out.isEmpty ? '' : ' (${out.take(4).join(', ')})'}',
  );
  log?.call(
    'WARP probe MASQUE detail: '
    '${[for (final ep in targets) '${formatWarpEndpoint(ep.host, ep.port)}=${outcome[formatWarpEndpoint(ep.host, ep.port)] ?? '?'}'].join(' ')}',
  );
  return out;
}

/// Reorders candidates after the endpoint probes WITHOUT
/// letting one transport evict the other from round 1.
///
/// 2026-12-22 phone log root cause: the old stable partition
/// moved EVERY probe-answered MASQUE variant (443/8443/
/// fragment/8095/1701 on 162.159.198.2) to the front; with
/// WireGuard answering 0/40, the first 8 attempts were all
/// MASQUE H2 on one host and WG/H3 were never tried.
///
/// Here probe-alive candidates rise to the front OF THEIR
/// TRANSPORT CLASS (MASQUE H3 / MASQUE H2 / WireGuard), then
/// classes are interleaved WG-heavy, and no endpoint repeats
/// inside the first 8 (plain+fragment of one endpoint defer).
/// The earliest probe-alive candidate still goes first overall.
/// Nothing is removed; with no probe answers the order is the
/// caller's interleaved scan order, unchanged.
List<String> promoteProbedWarpCandidates(
  List<String> candidates,
  Set<String> aliveEndpoints,
) {
  if (aliveEndpoints.isEmpty || candidates.isEmpty) return candidates;
  String endpointOf(String c) => warpCandidateLabel(c).split(' ').last;
  String classOf(String c) {
    final label = warpCandidateLabel(c);
    if (label.startsWith('MASQUE H3')) return 'h3';
    if (label.startsWith('MASQUE')) return 'h2';
    return 'wg';
  }

  final queues = <String, List<String>>{'h3': [], 'h2': [], 'wg': []};
  // Alive first within each class, stable otherwise.
  for (final pass in [true, false]) {
    for (final c in candidates) {
      if (aliveEndpoints.contains(endpointOf(c)) == pass) {
        queues[classOf(c)]!.add(c);
      }
    }
  }
  final out = <String>[];
  final deferred = <String>[];
  final usedEndpoints = <String>{};
  void take(String cls, {bool firstEight = true}) {
    final q = queues[cls]!;
    while (q.isNotEmpty) {
      final c = q.removeAt(0);
      final ep = endpointOf(c);
      if (firstEight && out.length < 8 && usedEndpoints.contains(ep)) {
        deferred.add(c);
        continue;
      }
      usedEndpoints.add(ep);
      out.add(c);
      return;
    }
  }

  // Earliest probe-alive candidate first overall.
  final firstAlive = candidates.firstWhere(
    (c) => aliveEndpoints.contains(endpointOf(c)),
    orElse: () => '',
  );
  if (firstAlive.isNotEmpty) {
    queues[classOf(firstAlive)]!.remove(firstAlive);
    usedEndpoints.add(endpointOf(firstAlive));
    out.add(firstAlive);
  }
  // WG-heavy interleave: round 1 keeps >=4 WG slots (when WG
  // candidates exist) plus H3 and H2, whatever answered.
  const pattern = ['wg', 'h2', 'wg', 'h3', 'wg', 'h2', 'wg', 'wg'];
  var pi = 0;
  while (out.length < 8 &&
      queues.values.any((q) => q.isNotEmpty)) {
    final before = out.length;
    take(pattern[pi++ % pattern.length]);
    if (out.length == before &&
        queues.values.every((q) => q.isEmpty)) {
      break;
    }
    // Pattern class exhausted: fill from any class, WG first.
    if (out.length == before) {
      for (final cls in const ['wg', 'h3', 'h2']) {
        take(cls);
        if (out.length > before) break;
      }
      if (out.length == before) break;
    }
  }
  // Rest: deferred same-endpoint variants, then remaining
  // queues interleaved the same way. Nothing dropped.
  out.addAll(deferred);
  pi = 0;
  while (queues.values.any((q) => q.isNotEmpty)) {
    final before = out.length;
    take(pattern[pi++ % pattern.length], firstEight: false);
    if (out.length == before) {
      for (final cls in const ['wg', 'h3', 'h2']) {
        take(cls, firstEight: false);
        if (out.length > before) break;
      }
      if (out.length == before) break;
    }
  }
  return out;
}

/// Secret-free identity diagnostics for the connect log: key
/// FORMATS and lengths, reserved bytes, addresses present,
/// warp_enabled — everything that decides whether a candidate
/// can carry traffic, none of the key material. A malformed
/// pin/private key or a [0,0,0] reserved is named here instead
/// of surfacing as 8 identical "no traffic" lines.
List<String> warpIdentityDiagnostics({
  WarpAccount? wg,
  MasqueAccount? masque,
}) {
  int b64Len(String v) {
    try {
      return base64
          .decode(
            base64.normalize(
              v
                  .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
                  .replaceAll(RegExp(r'-----END [^-]+-----'), '')
                  .replaceAll(RegExp(r'\s+'), ''),
            ),
          )
          .length;
    } catch (_) {
      return -1;
    }
  }

  final out = <String>[];
  if (wg != null) {
    final priv = b64Len(wg.privateKey);
    final peer = b64Len(wg.peerPublicKey);
    out.add(
      'WARP diag WG: warp_enabled=${wg.warpEnabled} '
      'privateKey=${priv == 32 ? '32B ok' : '${priv}B BAD'} '
      'peerPublicKey=${peer == 32 ? '32B ok' : '${peer}B BAD'} '
      'reserved=${wg.reserved.join(',')}'
      '${wg.reserved.every((e) => e == 0) ? ' (zero: client_id missing?)' : ''} '
      'addr=${wg.addressV4.isEmpty ? 'MISSING' : wg.addressV4}'
      '${wg.addressV6.isEmpty ? '' : '+v6'} mtu=1280 '
      'endpoint=${wg.endpointHost}',
    );
  }
  if (masque != null) {
    final priv = b64Len(masquePrivateKeyPkcs8B64(masque.privateKey));
    final pin = b64Len(masque.endpointPublicKey);
    out.add(
      'WARP diag MASQUE: warp_enabled=${masque.warpEnabled} '
      'privateKey=${priv == 138 ? 'PKCS8 P-256 ok' : '${priv}B BAD'} '
      'endpointPin=${pin == 91 ? 'SPKI P-256 ok' : '${pin}B BAD'} '
      'addr=${masque.addressV4.isEmpty ? 'MISSING' : masque.addressV4}'
      '${masque.addressV6.isEmpty ? '' : '+v6'} '
      'registeredEndpoint=${masque.endpoint} '
      '(H3 host; H2 edge 162.159.198.2 cert may differ — '
      'traffic proof decides)',
    );
  }
  return out;
}
