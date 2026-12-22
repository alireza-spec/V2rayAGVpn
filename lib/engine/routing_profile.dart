// Shareable routing profile link: routing://<base64url JSON>#name
//
// Carries exactly the routing settings the app already applies
// on every core connect (Iran-direct, DNS mode, QUIC block, IPv6,
// per-app mode/set, bypass packages) so one phone's working
// routing setup can be handed to another phone as one link.
// It carries no config, no subscription and no key: routing
// settings only. Import validates every field and refuses
// anything outside the values the app itself can produce, so a
// hand-edited or corrupted link is rejected, never half-applied.

import 'dart:convert';

const kRoutingDnsModes = {
  'auto',
  'cloudflare',
  'google',
  'doh',
  'system',
  'custom', // DNS Scanner pick; address rides in customDns
};
const kRoutingAppModes = {'all', 'only', 'except'};

class RoutingProfile {
  const RoutingProfile({
    this.name = '',
    required this.iranDirect,
    required this.dnsMode,
    required this.blockQuic,
    required this.useIpv6,
    required this.appMode,
    required this.appSet,
    required this.bypass,
    this.customDns = '',
  });

  final String name;
  final bool iranDirect;
  final String dnsMode;
  final bool blockQuic;
  final bool useIpv6;
  final String appMode; // all | only | except
  final List<String> appSet; // package names for only/except
  final List<String> bypass; // package names that always skip the VPN
  final String customDns; // validated IPv4 when dnsMode == 'custom'

  Map<String, dynamic> toJson() => {
    'v': 1,
    'name': name,
    'iranDirect': iranDirect,
    'dnsMode': dnsMode,
    'blockQuic': blockQuic,
    'useIpv6': useIpv6,
    'appMode': appMode,
    'appSet': appSet,
    'bypass': bypass,
    if (customDns.isNotEmpty) 'customDns': customDns,
  };

  static bool _isPackage(String s) =>
      RegExp(r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$').hasMatch(s);

  static List<String>? _packages(Object? v) {
    if (v == null) return const [];
    if (v is! List || v.length > 500) return null;
    final out = <String>[];
    final seen = <String>{};
    for (final e in v) {
      if (e is! String) return null;
      final p = e.trim();
      if (!_isPackage(p)) return null;
      if (seen.add(p)) out.add(p);
    }
    return out;
  }

  static RoutingProfile? fromJson(Map<String, dynamic> d) {
    if (d['v'] != 1) return null;
    final dnsMode = '${d['dnsMode'] ?? ''}';
    if (!kRoutingDnsModes.contains(dnsMode)) return null;
    final appMode = '${d['appMode'] ?? ''}';
    if (!kRoutingAppModes.contains(appMode)) return null;
    for (final k in ['iranDirect', 'blockQuic', 'useIpv6']) {
      if (d[k] is! bool) return null;
    }
    final appSet = _packages(d['appSet']);
    final bypass = _packages(d['bypass']);
    if (appSet == null || bypass == null) return null;
    // A per-app mode with no apps would silently route nothing
    // (only) or everything (except) — refuse it as malformed.
    if (appMode != 'all' && appSet.isEmpty) return null;
    final name = '${d['name'] ?? ''}'.trim();
    if (name.length > 80) return null;
    // Custom DNS must be a plain IPv4; anything else in a
    // hand-edited link is refused, never half-applied.
    var customDns = '${d['customDns'] ?? ''}'.trim();
    if (customDns.isNotEmpty &&
        !RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(customDns)) {
      return null;
    }
    if (dnsMode == 'custom' && customDns.isEmpty) return null;
    return RoutingProfile(
      name: name,
      iranDirect: d['iranDirect'] as bool,
      dnsMode: dnsMode,
      blockQuic: d['blockQuic'] as bool,
      useIpv6: d['useIpv6'] as bool,
      appMode: appMode,
      appSet: appSet,
      bypass: bypass,
      customDns: customDns,
    );
  }
}

String encodeRoutingLink(RoutingProfile p) {
  final payload = base64Url
      .encode(utf8.encode(jsonEncode(p.toJson())))
      .replaceAll('=', '');
  final name = p.name.trim();
  return name.isEmpty
      ? 'routing://$payload'
      : 'routing://$payload#${Uri.encodeComponent(name)}';
}

RoutingProfile? decodeRoutingLink(String link) {
  final t = link.trim();
  if (!t.toLowerCase().startsWith('routing://')) return null;
  var rest = t.substring('routing://'.length);
  var name = '';
  final hash = rest.indexOf('#');
  if (hash >= 0) {
    try {
      name = Uri.decodeComponent(rest.substring(hash + 1));
    } catch (_) {
      return null;
    }
    rest = rest.substring(0, hash);
  }
  if (rest.isEmpty ||
      rest.length > 200000 ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(rest)) {
    return null;
  }
  try {
    final bytes = base64.decode(
      base64.normalize(rest.replaceAll('-', '+').replaceAll('_', '/')),
    );
    final d = jsonDecode(utf8.decode(bytes));
    if (d is! Map<String, dynamic>) return null;
    final p = RoutingProfile.fromJson(d);
    if (p == null) return null;
    // The fragment name wins over the payload name when present:
    // it is what the sender labelled the link with.
    if (name.isEmpty || name == p.name) return p;
    if (name.length > 80) return null;
    return RoutingProfile(
      name: name,
      iranDirect: p.iranDirect,
      dnsMode: p.dnsMode,
      blockQuic: p.blockQuic,
      useIpv6: p.useIpv6,
      appMode: p.appMode,
      appSet: p.appSet,
      bypass: p.bypass,
      customDns: p.customDns,
    );
  } catch (_) {
    return null;
  }
}

/// Every routing:// link in [text], in order, deduplicated.
/// Trailing sentence punctuation is stripped, like the other
/// share-link extractors in this app.
List<String> extractRoutingLinks(String text) {
  final out = <String>[];
  final seen = <String>{};
  for (final m in RegExp(
    r'''routing://[A-Za-z0-9_-]+(?:#[^\s<>"']*)?''',
  ).allMatches(text)) {
    var link = m.group(0)!;
    while (link.isNotEmpty && '.,;:!?)]}'.contains(link[link.length - 1])) {
      link = link.substring(0, link.length - 1);
    }
    if (seen.add(link)) out.add(link);
  }
  return out;
}
