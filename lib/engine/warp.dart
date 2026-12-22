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
  final String addressV4;
  final String addressV6;
  final List<int> reserved;
  final String accountId;
  final String presharedKey;
  const WarpAccount({
    required this.privateKey,
    required this.peerPublicKey,
    required this.endpointHost,
    required this.addressV4,
    required this.addressV6,
    required this.reserved,
    required this.accountId,
    this.presharedKey = '',
  });

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'peerPublicKey': peerPublicKey,
    'endpointHost': endpointHost,
    'addressV4': addressV4,
    'addressV6': addressV6,
    'reserved': reserved,
    'accountId': accountId,
    'presharedKey': presharedKey,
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
        addressV6: _cleanAddr('${j['addressV6']}'),
        reserved: res,
        accountId: '${j['accountId']}',
        presharedKey: '${j['presharedKey'] ?? ''}',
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
    final j = _unwrapReg(jsonDecode(body));
    if (j == null) return null;
    final cfg = Map<String, dynamic>.from(j['config'] as Map);
    final peer = Map<String, dynamic>.from((cfg['peers'] as List).first as Map);
    final endpoint = Map<String, dynamic>.from(peer['endpoint'] as Map);
    final iface = Map<String, dynamic>.from(cfg['interface'] as Map);
    final addrs = Map<String, dynamic>.from(iface['addresses'] as Map);
    // Reserved bytes are the first 3 bytes of the base64
    // client_id. A missing/short client_id must not crash the
    // registration or silently produce a short reserved list
    // the core rejects: fall back to [0,0,0] and say so.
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
    final account = WarpAccount(
      privateKey: base64.encode(priv),
      peerPublicKey: '${peer['public_key']}',
      endpointHost: host.isEmpty ? 'engage.cloudflareclient.com' : host,
      addressV4: _cleanAddr('${addrs['v4']}'),
      addressV6: _cleanAddr('${addrs['v6']}'),
      reserved: reserved,
      accountId: '${j['id']}',
    );
    if (account.peerPublicKey.isEmpty || account.addressV4.isEmpty) {
      log?.call('WARP registration failed: final config was incomplete');
      return null;
    }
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
  return jsonEncode({
    'log': {'loglevel': 'warning'},
    if (options.remark.trim().isNotEmpty) 'remarks': options.remark.trim(),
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
  for (var i = 0; i < kWarpWgPorts.length; i++) {
    add('${kWarpWgHosts[i % kWarpWgHosts.length]}:${kWarpWgPorts[i]}');
    // Second host on the most survivable ports, interleaved.
    if (i < 10) {
      add('${kWarpWgHosts[(i + 3) % kWarpWgHosts.length]}:${kWarpWgPorts[i]}');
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
  WarpOptions options = const WarpOptions(),
}) {
  final frag = fragment || (options.fragEnabled && !h3);
  final fakeHost = options.fragEnabled ? options.fragFakeHost.trim() : '';
  return jsonEncode({
    'log': {'loglevel': 'warning'},
    if (options.remark.trim().isNotEmpty) 'remarks': options.remark.trim(),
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
                '${_cleanAddr(a.addressV4)}/32',
                if (_cleanAddr(a.addressV6).isNotEmpty)
                  '${_cleanAddr(a.addressV6)}/128',
              ],
            },
          },
          'security': 'tls',
          'tlsSettings': {
            'serverName': fakeHost.isNotEmpty
                ? fakeHost
                : 'consumer-masque.cloudflareclient.com',
            'alpn': [h3 ? 'h3' : 'h2'],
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
        if (options.fragEnabled && options.fragMux)
          'mux': {'enabled': true, 'concurrency': 8},
        'tag': 'proxy',
      },
      {'protocol': 'freedom', 'tag': 'direct'},
      {'protocol': 'blackhole', 'tag': 'blackhole'},
    ],
    'routing': {'domainStrategy': 'AsIs', 'rules': []},
  });
}

/// MASQUE H2 ports that complete the handshake on the consumer
/// edge (Xray docs). Hosts: ONLY 162.159.198.2 (+ the registered
/// endpoint when it differs, + .10 late). The old list tried
/// .1/.3/.4, which serve a different certificate and always
/// fail the public-key pin — phone log 2026-12-22 burned half
/// its attempts on hosts that could never connect.
List<String> masqueCandidateConfigs(
  MasqueAccount a, {
  WarpOptions options = const WarpOptions(),
}) {
  final out = <String>[];
  final seen = <String>{};
  void add(String cfg) {
    if (seen.add(cfg)) out.add(cfg);
  }

  add(masqueConfigJson(a, options: options));
  final ep = a.endpoint.trim();
  if (ep.isNotEmpty && ep != '162.159.198.2') {
    final host = warpEndpointHost(ep);
    if (host.isNotEmpty) {
      add(masqueConfigJson(a, address: host, options: options));
    }
  }
  add(masqueConfigJson(a, port: 8443, options: options));
  add(masqueConfigJson(a, fragment: true, options: options));
  add(masqueConfigJson(a, port: 8095, options: options));
  add(masqueConfigJson(a, port: 4443, options: options));
  add(masqueConfigJson(a, port: 500, options: options));
  add(masqueConfigJson(a, port: 1701, options: options));
  add(masqueConfigJson(a, port: 4500, options: options));
  add(masqueConfigJson(a, h3: true, options: options));
  add(masqueConfigJson(a, address: '162.159.198.10', options: options));
  add(
    masqueConfigJson(
      a,
      address: '162.159.198.10',
      port: 8443,
      options: options,
    ),
  );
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
  add(m(0)); // MASQUE H2 198.2:443
  add(w(0)); // WG registered/internal endpoint
  add(w(1)); // WG 2408 anycast
  add(m(1)); // MASQUE alt host or 8443
  add(w(2));
  add(w(3));
  add(m(2));
  add(w(4));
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
        return 'MASQUE ${alpn.toUpperCase()}${frag ? '+fragment' : ''} '
            '${s['address']}:${s['port']}';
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

/// BLAKE2s-256 (RFC 7693), unkeyed or keyed (key <= 32 bytes).
Uint8List blake2s256(List<int> data, {List<int> key = const []}) {
  final h = [..._blake2sIv];
  h[0] ^= 0x01010000 ^ (key.length << 8) ^ 32;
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
  final out = Uint8List(32);
  for (var i = 0; i < 8; i++) {
    ByteData.sublistView(
      out,
      i * 4,
      i * 4 + 4,
    ).setUint32(0, h[i], Endian.little);
  }
  return out;
}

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
  ).setUint32(0, (t.millisecond % 1000) * 1000000, Endian.big);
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
  final mac1 = blake2s256(packet.toBytes(), key: mac1Key).sublist(0, 16);
  packet
    ..add(mac1)
    ..add(Uint8List(16)); // mac2: no cookie yet
  return packet.toBytes();
}

/// True when [data] is a WireGuard handshake response or cookie
/// reply (the endpoint answered our initiation).
bool isWarpHandshakeReply(List<int> data) =>
    data.length >= 4 && (data[0] == 2 || data[0] == 3);

/// Probes WireGuard [endpoints] in parallel with real handshake
/// initiations. Returns the endpoints that answered, in input
/// order. Bounded: at most [maxEndpoints], one [timeout] total.
Future<List<String>> probeWarpEndpoints(
  WarpAccount account,
  List<String> endpoints, {
  Duration timeout = const Duration(milliseconds: 2500),
  int maxEndpoints = 28,
  void Function(String)? log,
}) async {
  final targets = endpoints.take(maxEndpoints).toList();
  if (targets.isEmpty) return const [];
  Uint8List packet;
  try {
    packet = await Isolate.run(() => warpHandshakeInitiation(account));
  } catch (e) {
    log?.call('WARP probe: could not build handshake (${e.runtimeType})');
    return const [];
  }
  final answered = <String>{};
  final sockets = <RawDatagramSocket>[];
  try {
    await Future.wait([
      for (final ep in targets)
        () async {
          final parsed = parseWarpEndpoint(ep);
          final port = parsed.port ?? 2408;
          try {
            final addrs = await InternetAddress.lookup(parsed.host)
                .timeout(timeout);
            if (addrs.isEmpty) return;
            final addr = addrs.firstWhere(
              (a) => a.type == InternetAddressType.IPv4,
              orElse: () => addrs.first,
            );
            final socket = await RawDatagramSocket.bind(
              addr.type == InternetAddressType.IPv6
                  ? InternetAddress.anyIPv6
                  : InternetAddress.anyIPv4,
              0,
            );
            sockets.add(socket);
            final done = socket
                .where((e) => e == RawSocketEvent.read)
                .map((_) => socket.receive())
                .where((d) => d != null && isWarpHandshakeReply(d.data))
                .first
                .timeout(timeout, onTimeout: () => null);
            socket.send(packet, addr, port);
            // One resend halfway: UDP loss must not bury a live
            // endpoint, but the probe stays bounded.
            Timer(timeout ~/ 2, () {
              try {
                socket.send(packet, addr, port);
              } catch (_) {}
            });
            if (await done != null) answered.add(ep);
          } catch (_) {
            // Unresolvable / unbindable endpoint: not answered,
            // stays in the candidate line regardless.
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
  log?.call(
    'WARP probe: ${out.length}/${targets.length} WireGuard endpoints answered the handshake'
    '${out.isEmpty ? '' : ' (${out.take(4).join(', ')})'}',
  );
  return out;
}

/// Probes MASQUE endpoints with a TLS handshake (SNI + h2 ALPN,
/// certificate not verified: the core pins the public key, the
/// probe only proves reachability). Returns 'host:port' strings
/// that answered, in input order.
Future<List<String>> probeMasqueEndpoints(
  List<({String host, int port})> endpoints, {
  Duration timeout = const Duration(milliseconds: 2500),
  void Function(String)? log,
}) async {
  final answered = <String>{};
  await Future.wait([
    for (final ep in endpoints)
      () async {
        Socket? raw;
        try {
          raw = await Socket.connect(ep.host, ep.port, timeout: timeout);
          final secure = await SecureSocket.secure(
            raw,
            host: 'consumer-masque.cloudflareclient.com',
            supportedProtocols: ['h2'],
            onBadCertificate: (_) => true,
          ).timeout(timeout);
          answered.add('${ep.host}:${ep.port}');
          secure.destroy();
          raw = null;
        } catch (_) {
          // Filtered/refused: stays in line, just not promoted.
        } finally {
          raw?.destroy();
        }
      }(),
  ]);
  final out = [
    for (final ep in endpoints)
      if (answered.contains('${ep.host}:${ep.port}')) '${ep.host}:${ep.port}',
  ];
  log?.call(
    'WARP probe: ${out.length}/${endpoints.length} MASQUE endpoints answered TLS'
    '${out.isEmpty ? '' : ' (${out.take(4).join(', ')})'}',
  );
  return out;
}

/// Moves candidates whose endpoint answered a probe to the
/// front (stable order). [aliveLabels] holds endpoint strings
/// as they appear in [warpCandidateLabel] ('162.159.192.1:2408'
/// or '162.159.198.2:443'). Nothing is removed.
List<String> promoteProbedWarpCandidates(
  List<String> candidates,
  Set<String> aliveEndpoints,
) {
  if (aliveEndpoints.isEmpty) return candidates;
  final alive = <String>[], rest = <String>[];
  for (final c in candidates) {
    final label = warpCandidateLabel(c);
    final ep = label.split(' ').last;
    (aliveEndpoints.contains(ep) ? alive : rest).add(c);
  }
  return [...alive, ...rest];
}
