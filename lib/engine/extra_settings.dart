// Extra settings + pure builders (Psiphon advanced page, CDN
// fronting export, ads/malicious routing, geo asset parsing,
// AES-encrypted export). No I/O except Random.secure for AES IVs:
// every function here is unit-testable without a network, and the
// store/UI layers own fetching, files and connecting.
//
// Honesty rules baked in:
// - A toggle only exists here when it changes a real config field,
//   a real protocol list, or a real generated link. Where the
//   tunnel core has no user-facing field (certificate skipping
//   inside its own meek dialer), the setting is scoped to the
//   generated CDN config + IP probe and labelled that way in UI.
// - Ads/malicious blocking uses the downloaded geo categories via
//   Xray `ext:` file rules when a verified geo file is present,
//   and a short built-in domain list before that. It never emits
//   a geosite: rule for a category that may not exist in the
//   bundled asset, because that would break every core start.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'fronting.dart';
import 'warp.dart' show WarpOptions, parseWarpReserved, validWarpRange;
import 'psiphon_wild.dart';

/// All advanced settings in one persisted map, so store load/save
/// needs exactly one hook each and old saves load with defaults.
class ExtraSettings {
  ExtraSettings();

  // Psiphon advanced.
  String psiProtocolFamily = 'all'; // all|direct|inproxy|meek|custom
  List<String> psiProtocols = []; // custom selection (protocol names)
  bool psiWild = false; // وحشی sweep on Psiphon connect
  int psiSocksPort = 10818;
  int psiHttpPort = 10819;
  bool psiAllowLan = false;

  // CDN fronting (Psiphon meek families + generated CDN configs).
  bool frontTls = true;
  bool frontHttp = true;
  bool frontQuic = true;
  bool skipCertVerify = false;
  bool useBuiltinConfigs = true; // provider configs vs personal list
  String cdnType = 'Cloudflare'; // Cloudflare|Fastly|Akamai|Bunny|Custom
  List<String> cdnIps = []; // max 64, validated IPv4
  bool noSni = false;
  String sniName = '';
  String tlsProfile = 'chrome'; // uTLS fingerprint name or '' (none)

  // WARP (Internal WARP Setup + fragment tuning, MahsaNG-style).
  // warpMode: only|before|after. Internal keys are secrets: the
  // backup scrubber strips warpPrivateKey/warpPresharedKey by name.
  String warpMode = 'only';
  String warpIp = '';
  int warpPort = 2408;
  String warpPublicKey = '';
  String warpPrivateKey = '';
  String warpPresharedKey = '';
  String warpLocalAddress = '172.16.0.2/32';
  String warpReserved = '0,0,0';
  int warpMtu = 1280;
  int warpKeepAlive = 5;
  String warpWnoise = 'quic'; // none|quic|random
  int warpWnoiseCount = 15;
  String warpWnoiseDelay = '1-2';
  String warpWpayloadSize = '5-10';
  String warpRemark = '';
  bool warpFragEnabled = false;
  bool warpFragMux = false;
  String warpFragFakeHost = '';
  String warpFragPackets = 'tlshello';
  String warpFragLength = '10-20';
  String warpFragInterval = '10-20';
  String warpFragBatch = '3-6';

  /// The persisted WARP fields as the engine's options object.
  WarpOptions warpOptions() => WarpOptions(
    mode: warpMode,
    ip: warpIp,
    port: warpPort,
    publicKey: warpPublicKey,
    privateKey: warpPrivateKey,
    presharedKey: warpPresharedKey,
    localAddress: warpLocalAddress,
    reserved: parseWarpReserved(warpReserved) ?? const [0, 0, 0],
    mtu: warpMtu,
    keepAlive: warpKeepAlive,
    wnoise: warpWnoise,
    wnoiseCount: warpWnoiseCount,
    wnoiseDelay: warpWnoiseDelay,
    wpayloadSize: warpWpayloadSize,
    remark: warpRemark,
    fragEnabled: warpFragEnabled,
    fragMux: warpFragMux,
    fragFakeHost: warpFragFakeHost,
    fragPackets: warpFragPackets,
    fragLength: warpFragLength,
    fragInterval: warpFragInterval,
    fragBatch: warpFragBatch,
  );

  /// Saves a WARP setup form (mode/fragment fields preserved
  /// unless the form carries them). Returns false and changes
  /// nothing when a field cannot produce a working outbound.
  bool applyWarpOptions(WarpOptions o) {
    if (o.port < 1 || o.port > 65535) return false;
    if (o.mtu < 576 || o.mtu > 1500) return false;
    if (o.keepAlive < 0 || o.keepAlive > 120) return false;
    if (!validWarpRange(o.wnoiseDelay, max: 1000)) return false;
    if (!validWarpRange(o.wpayloadSize, max: 1400)) return false;
    if (!validWarpRange(o.fragLength, max: 1400)) return false;
    if (!validWarpRange(o.fragInterval, max: 1000)) return false;
    if (!validWarpRange(o.fragBatch, max: 64)) return false;
    warpMode = o.mode;
    warpIp = o.ip.trim();
    warpPort = o.port;
    warpPublicKey = o.publicKey.trim();
    warpPrivateKey = o.privateKey.trim();
    warpPresharedKey = o.presharedKey.trim();
    warpLocalAddress = o.localAddress.trim().isEmpty
        ? '172.16.0.2/32'
        : o.localAddress.trim();
    warpReserved = o.reserved.join(',');
    warpMtu = o.mtu;
    warpKeepAlive = o.keepAlive;
    warpWnoise = o.wnoise;
    warpWnoiseCount = o.wnoiseCount.clamp(0, 64);
    warpWnoiseDelay = o.wnoiseDelay.trim();
    warpWpayloadSize = o.wpayloadSize.trim();
    warpRemark = o.remark.trim();
    warpFragEnabled = o.fragEnabled;
    warpFragMux = o.fragMux;
    warpFragFakeHost = o.fragFakeHost.trim();
    warpFragPackets = o.fragPackets.trim().isEmpty
        ? 'tlshello'
        : o.fragPackets.trim();
    warpFragLength = o.fragLength.trim();
    warpFragInterval = o.fragInterval.trim();
    warpFragBatch = o.fragBatch.trim();
    return true;
  }

  // Routing / DNS / geo.
  // Live traffic (speed + session total) in an ongoing
  // notification while connected. Default on.
  bool notifTraffic = true;

  bool blockAds = false;
  // Malicious/phishing blocking is a safe default (other
  // clients ship it on); ads blocking stays opt-in because
  // its false positives break ordinary sites.
  bool blockMalicious = false;
  // Mux on proxy outbounds (concurrency 8), the other
  // clients' default. tuneConfig skips flow configs and
  // configs that already carry their own mux.
  bool muxEnabled = false;
  String customDns = '';
  int geoUpdatedAt = 0; // epoch seconds, 0 = never downloaded
  Map<String, int> geoCounts = {}; // category -> entries, verified

  static const kCdnTypes = [
    'Cloudflare',
    'Fastly',
    'Akamai',
    'Bunny',
    'Custom',
  ];
  static const kTlsProfiles = [
    'chrome',
    'firefox',
    'safari',
    'ios',
    'android',
    'edge',
    'random',
    'randomized',
    'unsafe',
    '',
  ];
  static const kMaxCdnIps = 64;

  bool get geoReady =>
      geoUpdatedAt > 0 &&
      (geoCounts['category-ads-all'] ?? 0) > 0 &&
      (geoCounts['malware'] ?? 0) > 0;

  Map<String, dynamic> toJson() => {
    'psiProtocolFamily': psiProtocolFamily,
    'psiProtocols': psiProtocols,
    'psiWild': psiWild,
    'psiSocksPort': psiSocksPort,
    'psiHttpPort': psiHttpPort,
    'psiAllowLan': psiAllowLan,
    'frontTls': frontTls,
    'frontHttp': frontHttp,
    'frontQuic': frontQuic,
    'skipCertVerify': skipCertVerify,
    'useBuiltinConfigs': useBuiltinConfigs,
    'cdnType': cdnType,
    'cdnIps': cdnIps,
    'noSni': noSni,
    'sniName': sniName,
    'tlsProfile': tlsProfile,
    'warpMode': warpMode,
    'warpIp': warpIp,
    'warpPort': warpPort,
    'warpPublicKey': warpPublicKey,
    'warpPrivateKey': warpPrivateKey,
    'warpPresharedKey': warpPresharedKey,
    'warpLocalAddress': warpLocalAddress,
    'warpReserved': warpReserved,
    'warpMtu': warpMtu,
    'warpKeepAlive': warpKeepAlive,
    'warpWnoise': warpWnoise,
    'warpWnoiseCount': warpWnoiseCount,
    'warpWnoiseDelay': warpWnoiseDelay,
    'warpWpayloadSize': warpWpayloadSize,
    'warpRemark': warpRemark,
    'warpFragEnabled': warpFragEnabled,
    'warpFragMux': warpFragMux,
    'warpFragFakeHost': warpFragFakeHost,
    'warpFragPackets': warpFragPackets,
    'warpFragLength': warpFragLength,
    'warpFragInterval': warpFragInterval,
    'warpFragBatch': warpFragBatch,
    'notifTraffic': notifTraffic,
    'blockAds': blockAds,
    'blockMalicious': blockMalicious,
    'muxEnabled': muxEnabled,
    'customDns': customDns,
    'geoUpdatedAt': geoUpdatedAt,
    'geoCounts': geoCounts,
  };

  factory ExtraSettings.fromJson(Object? raw) {
    final s = ExtraSettings();
    if (raw is! Map) return s;
    final j = Map<String, dynamic>.from(raw);
    String str(String k, String d) => j[k] is String ? j[k] as String : d;
    bool boolean(String k, bool d) => j[k] is bool ? j[k] as bool : d;
    int integer(String k, int d) => j[k] is num ? (j[k] as num).toInt() : d;
    s.psiProtocolFamily = str('psiProtocolFamily', 'all');
    if (!const {
      'all',
      'direct',
      'inproxy',
      'meek',
      'custom',
    }.contains(s.psiProtocolFamily)) {
      s.psiProtocolFamily = 'all';
    }
    if (j['psiProtocols'] is List) {
      s.psiProtocols = (j['psiProtocols'] as List)
          .map((e) => '$e')
          .where(kPsiAllProtocols.contains)
          .toList();
    }
    s.psiWild = boolean('psiWild', false);
    s.psiSocksPort = integer('psiSocksPort', 10818).clamp(1024, 65535);
    s.psiHttpPort = integer('psiHttpPort', 10819).clamp(1024, 65535);
    if (s.psiHttpPort == s.psiSocksPort) {
      s.psiHttpPort = s.psiSocksPort == 65535 ? 65534 : s.psiSocksPort + 1;
    }
    s.psiAllowLan = boolean('psiAllowLan', false);
    s.frontTls = boolean('frontTls', true);
    s.frontHttp = boolean('frontHttp', true);
    s.frontQuic = boolean('frontQuic', true);
    s.skipCertVerify = boolean('skipCertVerify', false);
    s.useBuiltinConfigs = boolean('useBuiltinConfigs', true);
    s.cdnType = str('cdnType', 'Cloudflare');
    if (!kCdnTypes.contains(s.cdnType)) s.cdnType = 'Cloudflare';
    if (j['cdnIps'] is List) {
      s.cdnIps = parseCdnIps((j['cdnIps'] as List).map((e) => '$e').join('\n'));
    }
    s.noSni = boolean('noSni', false);
    s.sniName = str('sniName', '').trim();
    s.tlsProfile = str('tlsProfile', 'chrome');
    if (!kTlsProfiles.contains(s.tlsProfile)) s.tlsProfile = 'chrome';
    s.warpMode = str('warpMode', 'only');
    if (!const {'only', 'before', 'after'}.contains(s.warpMode)) {
      s.warpMode = 'only';
    }
    s.warpIp = str('warpIp', '').trim();
    s.warpPort = integer('warpPort', 2408).clamp(1, 65535);
    s.warpPublicKey = str('warpPublicKey', '').trim();
    s.warpPrivateKey = str('warpPrivateKey', '').trim();
    s.warpPresharedKey = str('warpPresharedKey', '').trim();
    s.warpLocalAddress = str('warpLocalAddress', '172.16.0.2/32').trim();
    if (s.warpLocalAddress.isEmpty) s.warpLocalAddress = '172.16.0.2/32';
    s.warpReserved = str('warpReserved', '0,0,0').trim();
    if (parseWarpReserved(s.warpReserved) == null) s.warpReserved = '0,0,0';
    s.warpMtu = integer('warpMtu', 1280).clamp(576, 1500);
    s.warpKeepAlive = integer('warpKeepAlive', 5).clamp(0, 120);
    s.warpWnoise = str('warpWnoise', 'quic');
    if (!const {'none', 'quic', 'random'}.contains(s.warpWnoise)) {
      s.warpWnoise = 'quic';
    }
    s.warpWnoiseCount = integer('warpWnoiseCount', 15).clamp(0, 64);
    s.warpWnoiseDelay = str('warpWnoiseDelay', '1-2').trim();
    if (!validWarpRange(s.warpWnoiseDelay, max: 1000)) {
      s.warpWnoiseDelay = '1-2';
    }
    s.warpWpayloadSize = str('warpWpayloadSize', '5-10').trim();
    if (!validWarpRange(s.warpWpayloadSize, max: 1400)) {
      s.warpWpayloadSize = '5-10';
    }
    s.warpRemark = str('warpRemark', '').trim();
    s.warpFragEnabled = boolean('warpFragEnabled', false);
    s.warpFragMux = boolean('warpFragMux', false);
    s.warpFragFakeHost = str('warpFragFakeHost', '').trim();
    s.warpFragPackets = str('warpFragPackets', 'tlshello').trim();
    if (s.warpFragPackets.isEmpty) s.warpFragPackets = 'tlshello';
    s.warpFragLength = str('warpFragLength', '10-20').trim();
    if (!validWarpRange(s.warpFragLength, max: 1400)) {
      s.warpFragLength = '10-20';
    }
    s.warpFragInterval = str('warpFragInterval', '10-20').trim();
    if (!validWarpRange(s.warpFragInterval, max: 1000)) {
      s.warpFragInterval = '10-20';
    }
    s.warpFragBatch = str('warpFragBatch', '3-6').trim();
    if (!validWarpRange(s.warpFragBatch, max: 64)) s.warpFragBatch = '3-6';
    s.notifTraffic = boolean('notifTraffic', true);
    s.blockAds = boolean('blockAds', false);
    s.blockMalicious = boolean('blockMalicious', false);
    // Missing key = install from before the toggle existed:
    // untouched, so it takes the new default (on). An explicit
    // saved false is the user's choice and is kept.
    s.muxEnabled = boolean('muxEnabled', false);
    s.customDns = str('customDns', '').trim();
    if (s.customDns.isNotEmpty && !isValidIpv4(s.customDns)) {
      s.customDns = '';
    }
    s.geoUpdatedAt = integer('geoUpdatedAt', 0);
    if (j['geoCounts'] is Map) {
      s.geoCounts = (j['geoCounts'] as Map).map(
        (k, v) => MapEntry('$k', v is num ? v.toInt() : 0),
      );
    }
    return s;
  }

  /// Effective tunnel-core protocol list for a normal (non-Wild)
  /// connect: family/custom selection minus the fronting families
  /// the user switched off. Empty means "bridge default" only when
  /// the user picked All with every fronting toggle on; any real
  /// restriction is passed explicitly so it cannot be ignored.
  List<String> effectiveProtocols() {
    var base = switch (psiProtocolFamily) {
      'direct' => [...kPsiDirectProtocols],
      'inproxy' => [...kPsiInproxyProtocols],
      'meek' => [...kPsiMeekProtocols],
      'custom' =>
        psiProtocols.isEmpty ? [...kPsiAllProtocols] : [...psiProtocols],
      _ => [...kPsiAllProtocols],
    };
    if (!frontTls) {
      base.removeWhere(
        const {
          'FRONTED-MEEK-OSSH',
          'UNFRONTED-MEEK-HTTPS-OSSH',
          'INPROXY-WEBRTC-FRONTED-MEEK-OSSH',
        }.contains,
      );
    }
    if (!frontHttp) base.remove('FRONTED-MEEK-HTTP-OSSH');
    if (!frontQuic) base.remove('FRONTED-MEEK-QUIC-OSSH');
    if (base.isEmpty) base = ['UNFRONTED-MEEK-OSSH'];
    final restricted =
        psiProtocolFamily != 'all' || !frontTls || !frontHttp || !frontQuic;
    return restricted ? base : const [];
  }
}

bool isValidIpv4(String v) {
  final parts = v.trim().split('.');
  if (parts.length != 4) return false;
  for (final p in parts) {
    if (p.isEmpty || p.length > 3) return false;
    final n = int.tryParse(p);
    if (n == null || n < 0 || n > 255) return false;
    if (p.length > 1 && p.startsWith('0')) return false;
  }
  return true;
}

/// Parses a pasted CDN IP list: whitespace/comma separated, valid
/// IPv4 only, deduplicated, capped at [ExtraSettings.kMaxCdnIps].
List<String> parseCdnIps(String text) {
  final out = <String>[];
  final seen = <String>{};
  for (final tok in text.split(RegExp(r'[\s,;]+'))) {
    final v = tok.trim();
    if (v.isEmpty || !isValidIpv4(v)) continue;
    if (seen.add(v)) out.add(v);
    if (out.length >= ExtraSettings.kMaxCdnIps) break;
  }
  return out;
}

// ------------------------------------------------------------------
// CDN fronting export generation
// ------------------------------------------------------------------

/// Transport family of a share link for the fronting toggles:
/// 'quic' (quic/hysteria), 'http' (httpupgrade), else 'tls'.
String frontingFamilyOf(String link) {
  try {
    if (link.startsWith('hysteria2://') || link.startsWith('hy2://')) {
      return 'quic';
    }
    if (link.startsWith('vmess://')) {
      final j = jsonDecode(
        utf8.decode(base64.decode(base64.normalize(link.substring(8)))),
      );
      final net = '${(j as Map)['net'] ?? ''}';
      if (net == 'quic') return 'quic';
      if (net == 'httpupgrade') return 'http';
      return 'tls';
    }
    final type = Uri.parse(link).queryParameters['type'] ?? 'tcp';
    if (type == 'quic') return 'quic';
    if (type == 'httpupgrade') return 'http';
    return 'tls';
  } catch (_) {
    return 'tls';
  }
}

String _rename(String link, String suffix) {
  try {
    if (link.startsWith('vmess://')) {
      final j = Map<String, dynamic>.from(
        jsonDecode(
          utf8.decode(base64.decode(base64.normalize(link.substring(8)))),
        ),
      );
      j['ps'] = '${j['ps'] ?? 'CDN'}$suffix';
      return 'vmess://${base64.encode(utf8.encode(jsonEncode(j)))}';
    }
    final u = Uri.parse(link);
    final name = u.fragment.isEmpty ? 'CDN' : Uri.decodeComponent(u.fragment);
    return u.replace(fragment: '$name$suffix').toString();
  } catch (_) {
    return link;
  }
}

/// Applies SNI / no-SNI / TLS profile / skip-verify to one link.
/// no-SNI removes the sni parameter (the core then dials the IP
/// with no SNI extension); an explicit SNI name wins over no-SNI
/// only when no-SNI is off, so the two can never fight silently.
String applyCdnOptions(String link, ExtraSettings s) {
  try {
    if (link.startsWith('vmess://')) {
      final j = Map<String, dynamic>.from(
        jsonDecode(
          utf8.decode(base64.decode(base64.normalize(link.substring(8)))),
        ),
      );
      if (s.noSni) {
        j['sni'] = '';
      } else if (s.sniName.isNotEmpty) {
        j['sni'] = s.sniName;
      }
      if (s.tlsProfile.isNotEmpty) j['fp'] = s.tlsProfile;
      if (s.skipCertVerify) j['allowInsecure'] = true;
      return 'vmess://${base64.encode(utf8.encode(jsonEncode(j)))}';
    }
    final u = Uri.parse(link);
    if (u.scheme != 'vless' && u.scheme != 'trojan') return link;
    final q = Map<String, String>.from(u.queryParameters);
    if (s.noSni) {
      q.remove('sni');
    } else if (s.sniName.isNotEmpty) {
      q['sni'] = s.sniName;
    }
    if (s.tlsProfile.isNotEmpty) q['fp'] = s.tlsProfile;
    if (s.skipCertVerify) q['allowInsecure'] = '1';
    return u.replace(queryParameters: q).toString();
  } catch (_) {
    return link;
  }
}

/// Generates fronted variants: each eligible base config x each
/// CDN IP (max 64 IPs, max 256 links total), renamed per IP.
/// With no IPs, the bases are exported with only the SNI/profile
/// options applied, so Export never silently does nothing.
List<String> generateCdnLinks({
  required List<String> baseLinks,
  required ExtraSettings s,
  int maxBases = 16,
  int maxTotal = 256,
}) {
  final eligible = baseLinks
      .where((l) {
        if (!isCdnLink(l) && !isTlsLink(l)) return false;
        return switch (frontingFamilyOf(l)) {
          'quic' => s.frontQuic,
          'http' => s.frontHttp,
          _ => s.frontTls,
        };
      })
      .take(maxBases)
      .toList();
  final out = <String>[];
  final seen = <String>{};
  void push(String l) {
    if (out.length < maxTotal && seen.add(l)) out.add(l);
  }

  if (s.cdnIps.isEmpty) {
    for (final b in eligible) {
      push(_rename(applyCdnOptions(b, s), ' · ${s.cdnType}'));
    }
    return out;
  }
  for (final b in eligible) {
    for (final ip in s.cdnIps) {
      final fronted = applyFronting(b, ip: ip);
      push(_rename(applyCdnOptions(fronted, s), ' · ${s.cdnType} $ip'));
      if (out.length >= maxTotal) return out;
    }
  }
  return out;
}

// ------------------------------------------------------------------
// YouTube split config
// ------------------------------------------------------------------

const kYoutubeDomains = [
  'domain:youtube.com',
  'domain:youtu.be',
  'domain:youtube-nocookie.com',
  'domain:googlevideo.com',
  'domain:ytimg.com',
  'domain:youtubei.googleapis.com',
  'domain:youtube.googleapis.com',
  'domain:yt3.ggpht.com',
  'domain:music.youtube.com',
  'domain:tv.youtube.com',
];

/// Turns one parsed Xray config into a YouTube-only split config:
/// YouTube domains go through the proxy outbound, everything else
/// goes direct. Returns null when the config has no proxy
/// outbound to route through (never a fake entry).
String? buildYoutubeConfig(String configJson) {
  try {
    final cfg = jsonDecode(configJson);
    if (cfg is! Map<String, dynamic>) return null;
    final obs = cfg['outbounds'];
    if (obs is! List) return null;
    String? proxyTag;
    var hasDirect = false, hasBlock = false;
    for (final o in obs) {
      if (o is! Map) continue;
      final proto = '${o['protocol'] ?? ''}';
      final tag = '${o['tag'] ?? ''}';
      if (proto == 'freedom') {
        hasDirect = true;
        o['tag'] = tag.isEmpty ? 'direct' : tag;
      } else if (proto == 'blackhole') {
        hasBlock = true;
        o['tag'] = tag.isEmpty ? 'blackhole' : tag;
      } else if (proxyTag == null) {
        proxyTag = tag.isEmpty ? 'proxy' : tag;
        o['tag'] = proxyTag;
      }
    }
    if (proxyTag == null) return null;
    if (!hasDirect) obs.add({'protocol': 'freedom', 'tag': 'direct'});
    if (!hasBlock) obs.add({'protocol': 'blackhole', 'tag': 'blackhole'});
    cfg['routing'] = {
      'domainStrategy': 'AsIs',
      'rules': [
        {'type': 'field', 'domain': kYoutubeDomains, 'outboundTag': proxyTag},
        {'type': 'field', 'network': 'tcp,udp', 'outboundTag': 'direct'},
      ],
    };
    return jsonEncode(cfg);
  } catch (_) {
    return null;
  }
}

// ------------------------------------------------------------------
// Ads / malicious routing
// ------------------------------------------------------------------

/// Short built-in lists, used only until a verified geo file is
/// downloaded. The UI shows the counts so the scope is visible.
const kBuiltinAdsDomains = [
  'doubleclick.net',
  'googlesyndication.com',
  'googleadservices.com',
  'google-analytics.com',
  'googletagmanager.com',
  'adservice.google.com',
  'ads.yahoo.com',
  'advertising.com',
  'adnxs.com',
  'criteo.com',
  'criteo.net',
  'taboola.com',
  'outbrain.com',
  'scorecardresearch.com',
  'quantserve.com',
  'moatads.com',
  'adsrvr.org',
  'amazon-adsystem.com',
  'facebook.net',
  'connect.facebook.net',
  'analytics.twitter.com',
  'ads-twitter.com',
  'snap.licdn.com',
  'bat.bing.com',
  'clarity.ms',
  'hotjar.com',
  'fullstory.com',
  'mixpanel.com',
  'segment.io',
  'amplitude.com',
  'branch.io',
  'appsflyer.com',
  'adjust.com',
];

const kBuiltinMaliciousDomains = [
  'coinhive.com',
  'coinimp.com',
  'cryptoloot.pro',
  'minero.cc',
  'pool.minergate.com',
  'xmr.pool.minergate.com',
  'minexmr.com',
  'supportxmr.com',
  'nanopool.org',
  'hashvault.pro',
];

/// Routing rules for the two block toggles. [geoExtReady] must be
/// true only when the downloaded extra geo file was parsed and
/// the categories verified present; otherwise built-in domains.
List<Map<String, dynamic>> blockRules({
  required bool blockAds,
  required bool blockMalicious,
  required bool geoExtReady,
}) {
  final rules = <Map<String, dynamic>>[];
  if (blockAds) {
    rules.add({
      'type': 'field',
      'domain': geoExtReady
          ? ['ext:geosite-extra.dat:category-ads-all']
          : [for (final d in kBuiltinAdsDomains) 'domain:$d'],
      'outboundTag': 'blackhole',
    });
  }
  if (blockMalicious) {
    rules.add({
      'type': 'field',
      'domain': geoExtReady
          ? [
              'ext:geosite-extra.dat:malware',
              'ext:geosite-extra.dat:phishing',
              'ext:geosite-extra.dat:cryptominers',
            ]
          : [for (final d in kBuiltinMaliciousDomains) 'domain:$d'],
      'outboundTag': 'blackhole',
    });
  }
  return rules;
}

// ------------------------------------------------------------------
// Geo asset parsing (protobuf wire format, counts only)
// ------------------------------------------------------------------

class _Wire {
  _Wire(this.b);
  final Uint8List b;
  int i = 0;
  int varint() {
    var v = 0, shift = 0;
    while (i < b.length) {
      final c = b[i++];
      v |= (c & 0x7F) << shift;
      if ((c & 0x80) == 0) return v;
      shift += 7;
      if (shift > 63) throw const FormatException('varint');
    }
    throw const FormatException('eof');
  }

  Uint8List bytes() {
    final n = varint();
    if (n < 0 || i + n > b.length) throw const FormatException('len');
    final out = Uint8List.sublistView(b, i, i + n);
    i += n;
    return out;
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        varint();
      case 1:
        i += 8;
      case 2:
        bytes();
      case 5:
        i += 4;
      default:
        throw FormatException('wire $wire');
    }
    if (i > b.length) throw const FormatException('skip eof');
  }
}

/// Category -> entry count for a geosite.dat / geoip.dat payload.
/// Both share the outer shape (repeated entry message with a
/// country_code string in field 1 and repeated items in field 2),
/// so one counter verifies either file. Throws on malformed data:
/// a captive-portal HTML page must never count as a geo update.
Map<String, int> parseGeoCounts(Uint8List data) {
  if (data.length < 16) throw const FormatException('too small');
  final counts = <String, int>{};
  final top = _Wire(data);
  while (top.i < data.length) {
    final key = top.varint();
    final field = key >> 3, wire = key & 7;
    if (field != 1 || wire != 2) {
      top.skip(wire);
      continue;
    }
    final entry = _Wire(top.bytes());
    var code = '';
    var n = 0;
    while (entry.i < entry.b.length) {
      final k = entry.varint();
      final f = k >> 3, w = k & 7;
      if (f == 1 && w == 2) {
        code = utf8.decode(entry.bytes()).trim().toLowerCase();
      } else if (f == 2 && w == 2) {
        entry.bytes();
        n++;
      } else {
        entry.skip(w);
      }
    }
    if (code.isNotEmpty) counts[code] = (counts[code] ?? 0) + n;
  }
  if (counts.isEmpty) throw const FormatException('no categories');
  return counts;
}

// ------------------------------------------------------------------
// SHA-256 + AES-256-CBC (encrypt-then-MAC) for encrypted export
// ------------------------------------------------------------------

Uint8List sha256(Uint8List data) {
  const k = [
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];
  var h = [
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
  ];
  int rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF;
  final bitLen = data.length * 8;
  final padded = BytesBuilder()
    ..add(data)
    ..addByte(0x80);
  while (padded.length % 64 != 56) {
    padded.addByte(0);
  }
  final lenBytes = ByteData(8)..setUint64(0, bitLen);
  padded.add(lenBytes.buffer.asUint8List());
  final msg = padded.toBytes();
  final w = List<int>.filled(64, 0);
  for (var off = 0; off < msg.length; off += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = ByteData.sublistView(
        msg,
        off + t * 4,
        off + t * 4 + 4,
      ).getUint32(0);
    }
    for (var t = 16; t < 64; t++) {
      final s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >> 3);
      final s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >> 10);
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & 0xFFFFFFFF;
    }
    var [a, b, c, d, e, f, g, hh] = h;
    for (var t = 0; t < 64; t++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ (~e & g);
      final t1 = (hh + s1 + ch + k[t] + w[t]) & 0xFFFFFFFF;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & 0xFFFFFFFF;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & 0xFFFFFFFF;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xFFFFFFFF;
    }
    h = [
      (h[0] + a) & 0xFFFFFFFF,
      (h[1] + b) & 0xFFFFFFFF,
      (h[2] + c) & 0xFFFFFFFF,
      (h[3] + d) & 0xFFFFFFFF,
      (h[4] + e) & 0xFFFFFFFF,
      (h[5] + f) & 0xFFFFFFFF,
      (h[6] + g) & 0xFFFFFFFF,
      (h[7] + hh) & 0xFFFFFFFF,
    ];
  }
  final out = ByteData(32);
  for (var i = 0; i < 8; i++) {
    out.setUint32(i * 4, h[i]);
  }
  return out.buffer.asUint8List();
}

Uint8List _hmacSha256(Uint8List key, Uint8List data) {
  final k = key.length > 64 ? sha256(key) : key;
  final ipad = Uint8List(64), opad = Uint8List(64);
  for (var i = 0; i < 64; i++) {
    final kb = i < k.length ? k[i] : 0;
    ipad[i] = kb ^ 0x36;
    opad[i] = kb ^ 0x5C;
  }
  return sha256(
    Uint8List.fromList([
      ...opad,
      ...sha256(Uint8List.fromList([...ipad, ...data])),
    ]),
  );
}

// AES tables generated from the GF(2^8) definition, so there is no
// hand-typed 256-entry table to mistype.
int _gfMul(int a, int b) {
  var r = 0;
  while (b != 0) {
    if ((b & 1) != 0) r ^= a;
    a = ((a << 1) ^ ((a & 0x80) != 0 ? 0x11B : 0)) & 0xFF;
    b >>= 1;
  }
  return r;
}

final _sbox = () {
  int inv(int x) {
    if (x == 0) return 0;
    var r = 1;
    for (var i = 0; i < 254; i++) {
      r = _gfMul(r, x);
    }
    return r;
  }

  return List<int>.generate(256, (x) {
    final i = inv(x);
    var s = i;
    for (final n in [1, 2, 3, 4]) {
      s ^= ((i << n) | (i >> (8 - n))) & 0xFF;
    }
    return (s ^ 0x63) & 0xFF;
  });
}();

final _invSbox = () {
  final t = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    t[_sbox[i]] = i;
  }
  return t;
}();

List<Uint8List> _aesRoundKeys(Uint8List key) {
  // AES-256: Nk=8, Nr=14, 60 words.
  final w = List<Uint8List>.generate(60, (_) => Uint8List(4));
  for (var i = 0; i < 8; i++) {
    w[i].setRange(0, 4, key, i * 4);
  }
  var rcon = 1;
  for (var i = 8; i < 60; i++) {
    var t = Uint8List.fromList(w[i - 1]);
    if (i % 8 == 0) {
      t = Uint8List.fromList([
        _sbox[t[1]] ^ rcon,
        _sbox[t[2]],
        _sbox[t[3]],
        _sbox[t[0]],
      ]);
      rcon = _gfMul(rcon, 2);
    } else if (i % 8 == 4) {
      t = Uint8List.fromList([for (final c in t) _sbox[c]]);
    }
    for (var j = 0; j < 4; j++) {
      w[i][j] = w[i - 8][j] ^ t[j];
    }
  }
  return [
    for (var r = 0; r <= 14; r++)
      Uint8List.fromList([for (var c = 0; c < 4; c++) ...w[r * 4 + c]]),
  ];
}

Uint8List aes256EncryptBlock(Uint8List key, Uint8List block) =>
    _aesEncryptWithRk(_aesRoundKeys(key), block);

// Round keys expanded ONCE per export/import: the per-block entry
// points re-ran the full 60-word key schedule for every 16 bytes.
Uint8List _aesEncryptWithRk(List<Uint8List> rk, Uint8List block) {
  final s = Uint8List.fromList(block);
  void addRk(int r) {
    for (var i = 0; i < 16; i++) {
      s[i] ^= rk[r][i];
    }
  }

  void sub() {
    for (var i = 0; i < 16; i++) {
      s[i] = _sbox[s[i]];
    }
  }

  void shiftRows() {
    final t = Uint8List.fromList(s);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        s[c * 4 + r] = t[((c + r) % 4) * 4 + r];
      }
    }
  }

  void mixCols() {
    for (var c = 0; c < 4; c++) {
      final a = [s[c * 4], s[c * 4 + 1], s[c * 4 + 2], s[c * 4 + 3]];
      s[c * 4] = _gfMul(a[0], 2) ^ _gfMul(a[1], 3) ^ a[2] ^ a[3];
      s[c * 4 + 1] = a[0] ^ _gfMul(a[1], 2) ^ _gfMul(a[2], 3) ^ a[3];
      s[c * 4 + 2] = a[0] ^ a[1] ^ _gfMul(a[2], 2) ^ _gfMul(a[3], 3);
      s[c * 4 + 3] = _gfMul(a[0], 3) ^ a[1] ^ a[2] ^ _gfMul(a[3], 2);
    }
  }

  addRk(0);
  for (var r = 1; r < 14; r++) {
    sub();
    shiftRows();
    mixCols();
    addRk(r);
  }
  sub();
  shiftRows();
  addRk(14);
  return s;
}

Uint8List _aesDecryptWithRk(List<Uint8List> rk, Uint8List block) {
  final s = Uint8List.fromList(block);
  void addRk(int r) {
    for (var i = 0; i < 16; i++) {
      s[i] ^= rk[r][i];
    }
  }

  void invSub() {
    for (var i = 0; i < 16; i++) {
      s[i] = _invSbox[s[i]];
    }
  }

  void invShiftRows() {
    final t = Uint8List.fromList(s);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        s[c * 4 + r] = t[((c - r) % 4) * 4 + r];
      }
    }
  }

  void invMixCols() {
    for (var c = 0; c < 4; c++) {
      final a = [s[c * 4], s[c * 4 + 1], s[c * 4 + 2], s[c * 4 + 3]];
      s[c * 4] =
          _gfMul(a[0], 14) ^
          _gfMul(a[1], 11) ^
          _gfMul(a[2], 13) ^
          _gfMul(a[3], 9);
      s[c * 4 + 1] =
          _gfMul(a[0], 9) ^
          _gfMul(a[1], 14) ^
          _gfMul(a[2], 11) ^
          _gfMul(a[3], 13);
      s[c * 4 + 2] =
          _gfMul(a[0], 13) ^
          _gfMul(a[1], 9) ^
          _gfMul(a[2], 14) ^
          _gfMul(a[3], 11);
      s[c * 4 + 3] =
          _gfMul(a[0], 11) ^
          _gfMul(a[1], 13) ^
          _gfMul(a[2], 9) ^
          _gfMul(a[3], 14);
    }
  }

  addRk(14);
  for (var r = 13; r >= 1; r--) {
    invShiftRows();
    invSub();
    addRk(r);
    invMixCols();
  }
  invShiftRows();
  invSub();
  addRk(0);
  return s;
}

/// AES-256-CBC + HMAC-SHA256 export URL:
/// `aesconfig://<base64url(iv|mac|ciphertext)>`
/// Keys derive from the user password (separate enc/mac keys);
/// without the password the payload is not readable, and a wrong
/// password or tampered payload fails the MAC, never half-decrypts.
String aesExportUrl(String plaintext, String password) {
  if (password.isEmpty) {
    throw ArgumentError('password required');
  }
  final encKey = sha256(utf8.encode('enc:$password'));
  final macKey = sha256(utf8.encode('mac:$password'));
  final rng = Random.secure();
  final iv = Uint8List.fromList(List.generate(16, (_) => rng.nextInt(256)));
  final raw = utf8.encode(plaintext);
  final pad = 16 - (raw.length % 16);
  final data = Uint8List.fromList([...raw, ...List.filled(pad, pad)]);
  final ct = BytesBuilder();
  final rk = _aesRoundKeys(encKey);
  var prev = iv;
  for (var off = 0; off < data.length; off += 16) {
    final block = Uint8List.fromList([
      for (var i = 0; i < 16; i++) data[off + i] ^ prev[i],
    ]);
    prev = _aesEncryptWithRk(rk, block);
    ct.add(prev);
  }
  final cipher = ct.toBytes();
  final mac = _hmacSha256(macKey, Uint8List.fromList([...iv, ...cipher]));
  final payload = base64Url
      .encode([...iv, ...mac, ...cipher])
      .replaceAll('=', '');
  return 'aesconfig://$payload';
}

/// Decrypts an [aesExportUrl] payload, or null on wrong password /
/// tampering / malformed input.
String? aesImportUrl(String url, String password) {
  try {
    final t = url.trim();
    if (!t.startsWith('aesconfig://')) return null;
    var payload = t.substring('aesconfig://'.length).split('#').first;
    payload = payload.padRight((payload.length + 3) ~/ 4 * 4, '=');
    final all = base64Url.decode(payload);
    if (all.length < 16 + 32 + 16 || (all.length - 48) % 16 != 0) {
      return null;
    }
    final iv = Uint8List.sublistView(all, 0, 16);
    final mac = Uint8List.sublistView(all, 16, 48);
    final cipher = Uint8List.sublistView(all, 48);
    final macKey = sha256(utf8.encode('mac:$password'));
    final want = _hmacSha256(macKey, Uint8List.fromList([...iv, ...cipher]));
    var diff = 0;
    for (var i = 0; i < 32; i++) {
      diff |= mac[i] ^ want[i];
    }
    if (diff != 0) return null;
    final encKey = sha256(utf8.encode('enc:$password'));
    final out = BytesBuilder();
    final rk = _aesRoundKeys(encKey);
    var prev = iv;
    for (var off = 0; off < cipher.length; off += 16) {
      final block = Uint8List.sublistView(cipher, off, off + 16);
      final dec = _aesDecryptWithRk(rk, block);
      out.add([for (var i = 0; i < 16; i++) dec[i] ^ prev[i]]);
      prev = block;
    }
    final data = out.toBytes();
    final pad = data.last;
    if (pad < 1 || pad > 16 || pad > data.length) return null;
    for (var i = data.length - pad; i < data.length; i++) {
      if (data[i] != pad) return null;
    }
    return utf8.decode(data.sublist(0, data.length - pad));
  } catch (_) {
    return null;
  }
}
