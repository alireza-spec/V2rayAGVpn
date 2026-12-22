// Share links, Telegram proxies, and config moving/reordering.
//
// Everything here is implemented from scratch for this app; the
// link formats are this app's own (chain://, json://, bundle://,
// psiphon://) plus the standard Telegram MTProto proxy links
// (https://t.me/proxy?... and tg://proxy?...), which Telegram
// itself understands. A share link carries the real data —
// configs, chain entry/exit, Psiphon settings, proxy secrets —
// so anyone holding the link can use it. The UI says so wherever
// a link is shown, and nothing here invents sources: Telegram
// proxies are only ever the ones the user adds or pastes.
//
// Import is one pipeline (planShareImport) used by every entry
// point: pasting into Servers, importing a file, and the Share
// links page all run the same code, so a link that imports in
// one place imports in all of them.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app/store.dart';
import '../engine/chain.dart';
import '../engine/pool_engine.dart' show decodeJsonLink, normalizeJsonConfig;
import 'theme_colors.dart';

/// EN/FA literal for strings with no key in the store table.
String shareTr(Store s, String en, String fa) => s.fa ? fa : en;

// ---------------------------------------------------------------- codec

const _configSchemes = {'vless', 'vmess', 'trojan', 'ss', 'hysteria2', 'hy2'};

/// True for a storable config link: a share link the core parses,
/// or this app's internal full-JSON link (`json:` + base64url).
bool isConfigLink(String l) {
  final t = l.trim();
  if (t.startsWith('json:') && !t.startsWith('json://')) {
    return decodeJsonLink(t) != null;
  }
  final i = t.indexOf('://');
  return i > 0 && _configSchemes.contains(t.substring(0, i).toLowerCase());
}

String _b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

List<int>? _unb64u(String s) {
  try {
    return base64.decode(
      base64.normalize(s.replaceAll('-', '+').replaceAll('_', '/')),
    );
  } catch (_) {
    return null;
  }
}

String _withName(String link, String name) =>
    name.trim().isEmpty ? link : '$link#${Uri.encodeComponent(name.trim())}';

/// Splits 'scheme://payload#name' into payload + decoded name.
/// Null when the shape is wrong or the payload is oversized.
({String payload, String name})? _splitShare(String link, String scheme) {
  final t = link.trim();
  final prefix = '$scheme://';
  if (!t.toLowerCase().startsWith(prefix)) return null;
  var rest = t.substring(prefix.length);
  var name = '';
  final hash = rest.indexOf('#');
  if (hash >= 0) {
    name = Uri.decodeComponent(rest.substring(hash + 1));
    rest = rest.substring(0, hash);
  }
  // A real payload is base64url only; anything else (spaces,
  // slashes, query strings) is not one of our links.
  if (rest.isEmpty ||
      rest.length > 2000000 ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(rest)) {
    return null;
  }
  return (payload: rest, name: name);
}

Map<String, dynamic>? _payloadJson(String payload) {
  final bytes = _unb64u(payload);
  if (bytes == null) return null;
  try {
    final d = jsonDecode(utf8.decode(bytes));
    return d is Map<String, dynamic> ? d : null;
  } catch (_) {
    return null;
  }
}

/// Every app share link (chain/json/bundle/psiphon) in [text],
/// in order, deduplicated. Telegram proxy links are extracted
/// separately (extractTgProxyLinks) because they are also plain
/// https URLs that must never be mistaken for subscriptions.
List<String> extractShareLinks(String text) {
  final out = <String>[];
  final seen = <String>{};
  for (final m in RegExp(
    r'''(?:chain|json|bundle|psiphon)://[A-Za-z0-9_-]+(?:#[^\s<>"']*)?''',
  ).allMatches(text)) {
    var link = m.group(0)!;
    while (link.isNotEmpty && '.,;:!?)]}\'"'.contains(link[link.length - 1])) {
      link = link.substring(0, link.length - 1);
    }
    if (seen.add(link)) out.add(link);
  }
  return out;
}

// ---- chain ----

/// A two-hop chain as one link: entry and exit config links,
/// rebuilt into a real chain config on import.
String encodeChainLink(
  String entry,
  String exit, {
  String name = '',
}) => _withName(
  'chain://${_b64u(utf8.encode(jsonEncode({'v': 1, 'e': entry, 'x': exit})))}',
  name,
);

({String entry, String exit, String name})? decodeChainLink(String link) {
  final parts = _splitShare(link, 'chain');
  if (parts == null) return null;
  final d = _payloadJson(parts.payload);
  if (d == null || d['v'] != 1) return null;
  final entry = '${d['e'] ?? ''}';
  final exit = '${d['x'] ?? ''}';
  if (!isConfigLink(entry) || !isConfigLink(exit)) return null;
  return (entry: entry, exit: exit, name: parts.name);
}

// ---- full-JSON config ----

/// A full Xray JSON config as one link. The payload is the raw
/// config JSON; import normalizes it exactly like a pasted JSON
/// config, so a broken config is rejected, never stored broken.
String encodeJsonShareLink(String configJson, {String name = ''}) =>
    _withName('json://${_b64u(utf8.encode(configJson))}', name);

({String json, String name})? decodeJsonShareLink(String link) {
  final parts = _splitShare(link, 'json');
  if (parts == null) return null;
  final bytes = _unb64u(parts.payload);
  if (bytes == null) return null;
  final String raw;
  try {
    raw = utf8.decode(bytes);
  } catch (_) {
    return null;
  }
  final norm = normalizeJsonConfig(raw);
  if (norm == null) return null;
  return (json: norm, name: parts.name);
}

// ---- multi-config bundle ----

/// Many configs as one link. Entries may be plain config links
/// or chain/json share links (expanded on import); a bundle
/// inside a bundle is rejected, not recursed into.
String encodeBundleLink(List<String> links, {String name = ''}) => _withName(
  'bundle://${_b64u(utf8.encode(jsonEncode({'v': 1, 'links': links})))}',
  name,
);

({List<String> links, String name})? decodeBundleLink(String link) {
  final parts = _splitShare(link, 'bundle');
  if (parts == null) return null;
  final d = _payloadJson(parts.payload);
  if (d == null || d['v'] != 1 || d['links'] is! List) return null;
  final links = <String>[];
  for (final e in d['links'] as List) {
    if (e is! String || e.isEmpty) return null;
    links.add(e);
    if (links.length > 5000) return null;
  }
  if (links.isEmpty) return null;
  return (links: links, name: parts.name);
}

// ---- Psiphon settings ----

/// The Psiphon setup exactly as the setup page holds it. Combo
/// config links ride along when present, so the import is the
/// same setup, not a partial one — which is also why the link
/// must be kept private.
class PsiphonShare {
  const PsiphonShare({
    required this.mode,
    required this.country,
    required this.comboUseApp,
    required this.comboLinks,
    required this.proxyCustom,
    required this.proxyIp,
    required this.proxyPort,
  });

  final String mode; // vpn | proxy | combo
  final String country; // '' = all regions
  final bool comboUseApp;
  final String comboLinks;
  final bool proxyCustom;
  final String proxyIp;
  final String proxyPort;

  Map<String, dynamic> toJson() => {
    'v': 1,
    'mode': mode,
    'country': country,
    'comboUseApp': comboUseApp,
    'comboLinks': comboLinks,
    'proxyCustom': proxyCustom,
    'proxyIp': proxyIp,
    'proxyPort': proxyPort,
  };

  static PsiphonShare? fromJson(Map<String, dynamic> d) {
    if (d['v'] != 1) return null;
    final mode = '${d['mode'] ?? ''}';
    if (!const {'vpn', 'proxy', 'combo'}.contains(mode)) return null;
    final country = '${d['country'] ?? ''}'.toUpperCase();
    if (country.isNotEmpty && !RegExp(r'^[A-Z]{2}$').hasMatch(country)) {
      return null;
    }
    final proxyPort = '${d['proxyPort'] ?? ''}'.trim();
    if (proxyPort.isNotEmpty) {
      final p = int.tryParse(proxyPort);
      if (p == null || p < 1 || p > 65535) return null;
    }
    final comboLinks = '${d['comboLinks'] ?? ''}';
    if (comboLinks.length > 200000) return null;
    return PsiphonShare(
      mode: mode,
      country: country,
      comboUseApp: d['comboUseApp'] == true,
      comboLinks: comboLinks,
      proxyCustom: d['proxyCustom'] == true,
      proxyIp: '${d['proxyIp'] ?? ''}'.trim(),
      proxyPort: proxyPort,
    );
  }
}

String encodePsiphonLink(PsiphonShare share, {String name = ''}) => _withName(
  'psiphon://${_b64u(utf8.encode(jsonEncode(share.toJson())))}',
  name,
);

PsiphonShare? decodePsiphonLink(String link) {
  final parts = _splitShare(link, 'psiphon');
  if (parts == null) return null;
  final d = _payloadJson(parts.payload);
  return d == null ? null : PsiphonShare.fromJson(d);
}

// ---- Telegram MTProto proxy ----

/// One user-added Telegram proxy. No built-in list exists: an
/// entry is only ever what the user typed or pasted.
class TgProxy {
  const TgProxy({
    required this.name,
    required this.server,
    required this.port,
    required this.secret,
  });

  final String name;
  final String server;
  final int port;
  final String secret;

  String get id => '$server:$port:$secret';

  /// The link Telegram opens (t.me) and the tg:// form.
  String get tmeLink =>
      'https://t.me/proxy?server=${Uri.encodeComponent(server)}&port=$port&secret=${Uri.encodeComponent(secret)}';
  String get tgLink =>
      'tg://proxy?server=${Uri.encodeComponent(server)}&port=$port&secret=${Uri.encodeComponent(secret)}';

  Map<String, dynamic> toJson() => {
    'name': name,
    'server': server,
    'port': port,
    'secret': secret,
  };

  static TgProxy? fromJson(Map<String, dynamic> d) {
    final p = TgProxy(
      name: '${d['name'] ?? ''}',
      server: '${d['server'] ?? ''}'.trim(),
      port:
          (d['port'] as num?)?.toInt() ??
          int.tryParse('${d['port'] ?? ''}') ??
          0,
      secret: '${d['secret'] ?? ''}'.trim(),
    );
    return p.isValid ? p : null;
  }

  bool get isValid =>
      isValidProxyHost(server) &&
      port >= 1 &&
      port <= 65535 &&
      isValidTgSecret(secret);
}

/// Hostname or IP literal, no scheme/port/path.
bool isValidProxyHost(String host) {
  final h = host.trim();
  if (h.isEmpty || h.length > 253) return false;
  if (InternetAddress.tryParse(h) != null) return true;
  return RegExp(
    r'^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$',
  ).hasMatch(h);
}

/// MTProto secrets are hex (32 chars, or longer ee/dd forms) or
/// base64url. Anything shorter or with other characters cannot
/// be one, and is refused instead of stored as a dead entry.
bool isValidTgSecret(String secret) {
  final s = secret.trim();
  if (RegExp(r'^[0-9a-fA-F]{32,}$').hasMatch(s)) return s.length.isEven;
  return RegExp(r'^[A-Za-z0-9_-]{22,}$').hasMatch(s);
}

/// Parses a t.me/proxy or tg://proxy link, or null. The name is
/// left empty: Telegram links carry no name, so none is invented.
TgProxy? parseTgProxyLink(String text) {
  final t = text.trim();
  final u = Uri.tryParse(t);
  if (u == null) return null;
  final isTme =
      (u.scheme == 'https' || u.scheme == 'http') &&
      const {'t.me', 'telegram.me'}.contains(u.host.toLowerCase()) &&
      u.path == '/proxy';
  final isTg = u.scheme == 'tg' && u.host == 'proxy';
  if (!isTme && !isTg) return null;
  final q = u.queryParameters;
  final p = TgProxy(
    name: '',
    server: (q['server'] ?? '').trim(),
    port: int.tryParse(q['port'] ?? '') ?? 0,
    secret: (q['secret'] ?? '').trim(),
  );
  return p.isValid ? p : null;
}

/// Every Telegram proxy link in [text], deduplicated by
/// server:port:secret.
List<TgProxy> extractTgProxyLinks(String text) {
  final out = <TgProxy>[];
  final seen = <String>{};
  for (final m in RegExp(
    r'''(?:https?://(?:t\.me|telegram\.me)/proxy\?[^\s<>"']+|tg://proxy\?[^\s<>"']+)''',
  ).allMatches(text)) {
    var link = m.group(0)!;
    while (link.isNotEmpty && '.,;:!?)]}\'"'.contains(link[link.length - 1])) {
      link = link.substring(0, link.length - 1);
    }
    final p = parseTgProxyLink(link);
    if (p != null && seen.add(p.id)) out.add(p);
  }
  return out;
}

/// Real TCP reachability of a proxy endpoint, in ms, or -1.
/// This proves the server answers TCP; it does not prove the
/// MTProto secret works — only Telegram can prove that, and the
/// UI labels the test as TCP for exactly that reason.
Future<int> tcpProbeMs(
  String host,
  int port, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final sw = Stopwatch()..start();
  Socket? socket;
  try {
    socket = await Socket.connect(host, port, timeout: timeout);
    return sw.elapsedMilliseconds;
  } catch (_) {
    return -1;
  } finally {
    socket?.destroy();
  }
}

// ---------------------------------------------------------------- import plan

/// What importing [text] would do, before anything is stored.
/// [configLinks] are ready to add to the personal list (chains
/// and JSON configs already built into internal 'json:' links);
/// [rejected] counts share-looking links that failed to decode
/// or build, so a bad link is reported, never silently dropped.
class ShareImportPlan {
  const ShareImportPlan({
    required this.configLinks,
    required this.psiphon,
    required this.tgProxies,
    required this.rejected,
  });

  final List<String> configLinks;
  final PsiphonShare? psiphon;
  final List<TgProxy> tgProxies;
  final int rejected;

  bool get isEmpty =>
      configLinks.isEmpty && psiphon == null && tgProxies.isEmpty;
}

/// Builds the import plan for pasted/file text. [configJsonOf]
/// turns a config link into its Xray JSON (the core's parser in
/// the app; a fixture map in tests) — chain links need both
/// hops' JSON to build the real chain config.
ShareImportPlan planShareImport(
  String text, {
  required String? Function(String link) configJsonOf,
}) {
  final configs = <String>[];
  final seen = <String>{};
  var rejected = 0;
  PsiphonShare? psiphon;

  void addConfig(String link) {
    if (seen.add(link)) configs.add(link);
  }

  // One share link -> stored config links. Returns false when
  // the link looked like ours but could not be honoured.
  bool expand(String link, {required bool inBundle}) {
    if (link.startsWith('chain://')) {
      final d = decodeChainLink(link);
      if (d == null) return false;
      final entryJson = configJsonOf(d.entry);
      final exitJson = configJsonOf(d.exit);
      if (entryJson == null || exitJson == null) return false;
      final built = buildChainConfig(entryJson, exitJson);
      if (built == null) return false;
      addConfig('json:${base64Url.encode(utf8.encode(built))}');
      return true;
    }
    if (link.startsWith('json://')) {
      final d = decodeJsonShareLink(link);
      if (d == null) return false;
      addConfig('json:${base64Url.encode(utf8.encode(d.json))}');
      return true;
    }
    if (link.startsWith('bundle://')) {
      if (inBundle) return false;
      final d = decodeBundleLink(link);
      if (d == null) return false;
      for (final inner in d.links) {
        if (isConfigLink(inner)) {
          addConfig(inner);
        } else if (!expand(inner, inBundle: true)) {
          rejected++;
        }
      }
      // The bundle itself decoded; inner failures are already
      // counted above, so it is not rejected a second time.
      return true;
    }
    if (link.startsWith('psiphon://')) {
      if (inBundle) return false;
      final d = decodePsiphonLink(link);
      if (d == null) return false;
      psiphon = d; // last one wins, like re-pasting settings
      return true;
    }
    return false;
  }

  for (final link in extractShareLinks(text)) {
    if (!expand(link, inBundle: false)) rejected++;
  }
  return ShareImportPlan(
    configLinks: configs,
    psiphon: psiphon,
    tgProxies: extractTgProxyLinks(text),
    rejected: rejected,
  );
}

// ---------------------------------------------------------------- move / reorder

/// Moves or copies [links] from [source] into [dest] in place.
/// Destination order is preserved, new links append in the order
/// given, duplicates never enter twice. When [move] is true the
/// links leave [source] even if the destination already had
/// them (the user's intent was to relocate, not duplicate).
/// Returns (added to dest, removed from source).
({int added, int removed}) moveLinksBetween(
  List<String> source,
  List<String> dest,
  Iterable<String> links, {
  required bool move,
}) {
  final wanted = links.toSet();
  var added = 0;
  for (final l in links) {
    if (!dest.contains(l)) {
      dest.add(l);
      added++;
    }
  }
  var removed = 0;
  if (move && !identical(source, dest)) {
    final before = source.length;
    source.removeWhere(wanted.contains);
    removed = before - source.length;
  }
  return (added: added, removed: removed);
}

/// Drag reorder applied in place, with onReorderItem
/// semantics: [newIndex] is already the item's final index.
void reorderInPlace<T>(List<T> list, int oldIndex, int newIndex) {
  if (oldIndex < 0 || oldIndex >= list.length) return;
  final item = list.removeAt(oldIndex);
  list.insert(newIndex.clamp(0, list.length), item);
}

// ---------------------------------------------------------------- store glue

extension ShareLinksStore on Store {
  /// Xray JSON behind a config link: decoded for internal
  /// 'json:' links, core-parsed for share links.
  String? configJsonOf(String link) =>
      link.startsWith('json:') && !link.startsWith('json://')
      ? decodeJsonLink(link)
      : core.parse(link)?.config;

  PsiphonShare get psiphonShare => PsiphonShare(
    mode: psiMode,
    country: psiCountry,
    comboUseApp: psiComboUseApp,
    comboLinks: psiComboLinks,
    proxyCustom: psiProxyCustom,
    proxyIp: psiProxyIp,
    proxyPort: psiProxyPort,
  );

  void applyPsiphonShare(PsiphonShare share) {
    psiMode = share.mode;
    psiCountry = share.country;
    psiComboUseApp = share.comboUseApp;
    psiComboLinks = share.comboLinks;
    psiProxyCustom = share.proxyCustom;
    psiProxyIp = share.proxyIp;
    psiProxyPort = share.proxyPort;
  }

  /// Stored Telegram proxies, valid entries only. The store
  /// keeps plain maps so backup secret-stripping (which scrubs
  /// any 'secret' key) covers proxy secrets automatically.
  List<TgProxy> get tgProxyList =>
      tgProxies.map(TgProxy.fromJson).whereType<TgProxy>().toList();

  void setTgProxyList(List<TgProxy> list) {
    tgProxies = list.map((p) => p.toJson()).toList();
    save();
  }

  /// Adds proxies that are not already stored; returns how many.
  int addTgProxies(Iterable<TgProxy> proxies) {
    final list = tgProxyList;
    final seen = list.map((p) => p.id).toSet();
    var added = 0;
    for (final p in proxies) {
      if (p.isValid && seen.add(p.id)) {
        list.add(p);
        added++;
      }
    }
    if (added > 0) setTgProxyList(list);
    return added;
  }

  /// Runs the share-link import pipeline over [text] and stores
  /// the result: configs into the personal list, Psiphon
  /// settings applied (not connected — connecting stays the
  /// user's tap), Telegram proxies added. Counts are of what
  /// was newly stored, so re-pasting the same link reports 0.
  ({int configs, int tg, bool psiphon, int rejected}) importShareText(
    String text, {
    bool saveAfter = true,
  }) {
    final plan = planShareImport(text, configJsonOf: configJsonOf);
    var configs = 0;
    final seen = myLinks.toSet();
    for (final l in plan.configLinks) {
      if (seen.add(l)) {
        myLinks.add(l);
        configs++;
      }
    }
    final tg = plan.tgProxies.isEmpty ? 0 : addTgProxies(plan.tgProxies);
    if (plan.psiphon != null) applyPsiphonShare(plan.psiphon!);
    if (plan.rejected > 0) {
      log('Share import: ${plan.rejected} link(s) could not be imported');
    }
    if (saveAfter && (configs > 0 || tg > 0 || plan.psiphon != null)) save();
    return (
      configs: configs,
      tg: tg,
      psiphon: plan.psiphon != null,
      rejected: plan.rejected,
    );
  }

  /// Chain share link for two configs, or null when the pair
  /// cannot actually chain — an exported link must import into
  /// a working chain, so the build is proven before export.
  String? chainShareLink(String entry, String exit, {String name = ''}) {
    final a = configJsonOf(entry);
    final b = configJsonOf(exit);
    if (a == null || b == null || buildChainConfig(a, b) == null) return null;
    return encodeChainLink(entry, exit, name: name);
  }

  /// Saves the built chain config itself into the personal
  /// list. 1 = added, 0 = already there, -1 = cannot chain.
  int saveChainConfig(String entry, String exit) {
    final a = configJsonOf(entry);
    final b = configJsonOf(exit);
    if (a == null || b == null) return -1;
    final built = buildChainConfig(a, b);
    if (built == null) return -1;
    final link = 'json:${base64Url.encode(utf8.encode(built))}';
    if (myLinks.contains(link)) return 0;
    myLinks.add(link);
    save();
    return 1;
  }

  /// Full-JSON share link for any config, or null when the
  /// config cannot be read as JSON.
  String? jsonShareLink(String link, {String name = ''}) {
    final json = configJsonOf(link);
    if (json == null || normalizeJsonConfig(json) == null) return null;
    return encodeJsonShareLink(json, name: name);
  }

  /// Moves/copies configs to Personal, Favorites, or a named
  /// group (profile, created when new). [fromSub] is the source
  /// subscription URL when the configs live in a sub; removing
  /// from a sub hides them until its next refresh brings the
  /// server's list back — the same rule as deleting from a sub,
  /// and the move sheet says so. Subscriptions are never a
  /// destination: their contents are server-owned and a refresh
  /// would silently drop a moved-in config.
  ({int added, int removed}) moveConfigs(
    List<String> links, {
    String? fromSub,
    required String dest, // 'personal' | 'favorites' | 'profile'
    String profileName = '',
    required bool move,
  }) {
    final source = fromSub != null
        ? (subLinks[fromSub] ?? <String>[])
        : myLinks;
    final target = switch (dest) {
      'favorites' => favorites,
      'profile' => profiles.putIfAbsent(profileName.trim(), () => <String>[]),
      _ => myLinks,
    };
    final r = moveLinksBetween(source, target, links, move: move);
    if (fromSub != null && subLinks[fromSub] == null && r.removed > 0) {
      // Source list did not exist; nothing could be removed.
    }
    sel.removeAll(links);
    save();
    return r;
  }

  void reorderMyLinks(int oldIndex, int newIndex) {
    reorderInPlace(myLinks, oldIndex, newIndex);
    save();
  }

  void reorderFavorites(int oldIndex, int newIndex) {
    reorderInPlace(favorites, oldIndex, newIndex);
    save();
  }

  void reorderTgProxies(int oldIndex, int newIndex) {
    final list = tgProxyList;
    reorderInPlace(list, oldIndex, newIndex);
    setTgProxyList(list);
  }
}

// ---------------------------------------------------------------- glass UI

BoxDecoration _glass(BuildContext context, {double radius = 20}) {
  final cs = Theme.of(context).colorScheme;
  return BoxDecoration(
    color: cs.surface.withValues(alpha: .72),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(color: cs.onSurface.withValues(alpha: .10)),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: .14),
        blurRadius: 14,
        offset: const Offset(0, 4),
      ),
    ],
  );
}

void _toast(BuildContext c, String m) => ScaffoldMessenger.of(c).showSnackBar(
  SnackBar(content: Text(m), duration: const Duration(seconds: 2)),
);

void _copy(BuildContext c, Store s, String text) {
  Clipboard.setData(ClipboardData(text: text));
  _toast(c, s.t('copied'));
}

/// Shows a share link in a glass sheet: the link itself
/// (selectable), copy, and a QR code when the link is short
/// enough for one. The warning is part of the sheet, not fine
/// print elsewhere: the link carries real configs/secrets.
Future<void> showShareLinkSheet(
  BuildContext context,
  Store s, {
  required String title,
  required String link,
}) {
  final qrFits = link.length <= 1000;
  // Perf: one cached QR widget instance, reused across sheet
  // rebuilds (keyboard inset, theme) — qr_flutter regenerates
  // the QR matrix on every build, and an identical widget
  // instance skips the rebuild entirely.
  final qr = qrFits
      ? RepaintBoundary(
          child: Container(
            color: Colors.white,
            padding: const EdgeInsets.all(10),
            child: QrImageView(data: link, version: QrVersions.auto, size: 180),
          ),
        )
      : null;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(
        12,
        12,
        12,
        12 + MediaQuery.of(ctx).viewInsets.bottom,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            decoration: _glass(ctx, radius: 24),
            padding: const EdgeInsets.all(18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 17,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  shareTr(
                    s,
                    'Anyone with this link can use what is inside it. Keep it private.',
                    'هر کسی این لینک را داشته باشد می‌تواند از محتوایش استفاده کند. خصوصی نگهش دار.',
                  ),
                  style: TextStyle(color: mutedColor(context), fontSize: 12),
                ),
                const SizedBox(height: 12),
                Container(
                  constraints: const BoxConstraints(maxHeight: 120),
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.onSurface
                        .withValues(alpha: .05),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: Theme.of(ctx).colorScheme.onSurface
                          .withValues(alpha: .10),
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      link,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
                if (qr != null) ...[
                  const SizedBox(height: 14),
                  Center(child: qr),
                ] else ...[
                  const SizedBox(height: 10),
                  Text(
                    shareTr(
                      s,
                      'Too long for a QR code — copy the link instead.',
                      'برای کد QR زیادی بلند است — لینک را کپی کن.',
                    ),
                    style: TextStyle(color: mutedColor(context), fontSize: 12),
                  ),
                ],
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        icon: const Icon(Icons.copy, size: 18),
                        label: Text(s.t('copy')),
                        onPressed: () => _copy(ctx, s, link),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text(s.t('close')),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Move/copy sheet: choose Move or Copy, then a destination —
/// Personal, Favorites, an existing group, or a new group.
/// Returns after applying, with a toast of what actually moved.
Future<void> showMoveConfigSheet(
  BuildContext context,
  Store s, {
  required List<String> links,
  String? fromSub,
}) async {
  if (links.isEmpty) return;
  var move = true;
  final nameCtl = TextEditingController();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        void apply(String dest, {String profileName = ''}) {
          final r = s.moveConfigs(
            links,
            fromSub: fromSub,
            dest: dest,
            profileName: profileName,
            move: move,
          );
          Navigator.pop(ctx);
          _toast(
            context,
            shareTr(
              s,
              '${move ? 'Moved' : 'Copied'}: ${r.added} added${r.removed > 0 ? ', ${r.removed} removed from source' : ''}',
              '${move ? 'منتقل شد' : 'کپی شد'}: ${r.added} اضافه شد${r.removed > 0 ? '، ${r.removed} از مبدأ حذف شد' : ''}',
            ),
          );
        }

        Widget destTile(
          IconData icon,
          String title,
          String dest, {
          String profileName = '',
        }) => ListTile(
          leading: Icon(icon),
          title: Text(title),
          onTap: () => apply(dest, profileName: profileName),
        );

        return Padding(
          padding: EdgeInsets.fromLTRB(
            12,
            12,
            12,
            12 + MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: Container(
                decoration: _glass(ctx, radius: 24),
                padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      shareTr(
                        s,
                        'Move ${links.length} config(s)',
                        'انتقال ${links.length} کانفیگ',
                      ),
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 17,
                      ),
                    ),
                    if (fromSub != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        shareTr(
                          s,
                          'Moving out of a subscription hides the config there until the next refresh brings the server list back.',
                          'انتقال از اشتراک، کانفیگ را آنجا پنهان می‌کند تا به‌روزرسانی بعدی فهرست سرور را برگرداند.',
                        ),
                        style: TextStyle(
                          color: mutedColor(context),
                          fontSize: 12,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    SegmentedButton<bool>(
                      segments: [
                        ButtonSegment(
                          value: true,
                          icon: const Icon(
                            Icons.drive_file_move_outline,
                            size: 18,
                          ),
                          label: Text(shareTr(s, 'Move', 'انتقال')),
                        ),
                        ButtonSegment(
                          value: false,
                          icon: const Icon(Icons.copy, size: 18),
                          label: Text(s.t('copy')),
                        ),
                      ],
                      selected: {move},
                      onSelectionChanged: (v) => setSheet(() => move = v.first),
                    ),
                    const SizedBox(height: 8),
                    if (fromSub != null)
                      destTile(
                        Icons.dns_outlined,
                        shareTr(s, 'Personal configs', 'کانفیگ‌های شخصی'),
                        'personal',
                      ),
                    destTile(Icons.star_border, s.t('favorites'), 'favorites'),
                    for (final name in s.profiles.keys)
                      destTile(
                        Icons.folder_outlined,
                        '${shareTr(s, 'Group', 'گروه')}: $name',
                        'profile',
                        profileName: name,
                      ),
                    const Divider(),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: nameCtl,
                            decoration: InputDecoration(
                              labelText: shareTr(
                                s,
                                'New group name',
                                'نام گروه جدید',
                              ),
                              border: const OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        FilledButton(
                          onPressed: () {
                            final name = nameCtl.text.trim();
                            if (name.isEmpty) return;
                            apply('profile', profileName: name);
                          },
                          child: Text(s.t('addcustom')),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
  nameCtl.dispose();
}

/// Telegram MTProto proxies the user added by hand or pasted as
/// t.me/tg links. There is deliberately no built-in source list:
/// a proxy shown here is one the user supplied, its test is a
/// real TCP connect (labelled as such), and copying gives the
/// exact link Telegram opens.
class TelegramProxyPage extends StatefulWidget {
  const TelegramProxyPage(this.s, {super.key});
  final Store s;
  @override
  State<TelegramProxyPage> createState() => _TgProxyState();
}

class _TgProxyState extends State<TelegramProxyPage> {
  final Map<String, int> _ms = {}; // proxy id -> TCP ms, -1 = no answer
  final Set<String> _busy = {};

  Store get s => widget.s;

  Future<void> _test(TgProxy p) async {
    if (_busy.contains(p.id)) return;
    setState(() => _busy.add(p.id));
    final ms = await tcpProbeMs(p.server, p.port);
    if (!mounted) return;
    setState(() {
      _busy.remove(p.id);
      _ms[p.id] = ms;
    });
  }

  Future<void> _testAll(List<TgProxy> list) async {
    var i = 0;
    Future<void> worker() async {
      while (i < list.length) {
        await _test(list[i++]);
      }
    }

    await Future.wait(List.generate(6, (_) => worker()));
  }

  Future<void> _pasteImport() async {
    final text = (await Clipboard.getData('text/plain'))?.text ?? '';
    final found = extractTgProxyLinks(text);
    if (!mounted) return;
    if (found.isEmpty) {
      _toast(
        context,
        shareTr(
          s,
          'No Telegram proxy link in the clipboard',
          'لینک پروکسی تلگرام در کلیپ‌بورد نیست',
        ),
      );
      return;
    }
    final added = s.addTgProxies(found);
    _toast(context, '${s.t('added')}: $added');
  }

  Future<void> _addManual() async {
    final nameCtl = TextEditingController();
    final serverCtl = TextEditingController();
    final portCtl = TextEditingController(text: '443');
    final secretCtl = TextEditingController();
    String error = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(shareTr(s, 'Add Telegram proxy', 'افزودن پروکسی تلگرام')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtl,
                  decoration: InputDecoration(
                    labelText:
                        '${s.t('name')} (${shareTr(s, 'optional', 'اختیاری')})',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: serverCtl,
                  decoration: InputDecoration(
                    labelText: shareTr(s, 'Server', 'سرور'),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: portCtl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: shareTr(s, 'Port', 'پورت'),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: secretCtl,
                  decoration: InputDecoration(
                    labelText: shareTr(s, 'Secret', 'سکرت'),
                    border: const OutlineInputBorder(),
                  ),
                ),
                if (error.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    error,
                    style: TextStyle(color: dangerColor(context), fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(s.t('cancel')),
            ),
            FilledButton(
              onPressed: () {
                final p = TgProxy(
                  name: nameCtl.text.trim(),
                  server: serverCtl.text.trim(),
                  port: int.tryParse(portCtl.text.trim()) ?? 0,
                  secret: secretCtl.text.trim(),
                );
                if (!isValidProxyHost(p.server)) {
                  setDlg(
                    () => error = shareTr(
                      s,
                      'Server must be a hostname or IP, without scheme or port.',
                      'سرور باید هاست یا آی‌پی باشد، بدون scheme و پورت.',
                    ),
                  );
                } else if (p.port < 1 || p.port > 65535) {
                  setDlg(
                    () => error = shareTr(
                      s,
                      'Port must be 1-65535.',
                      'پورت باید بین ۱ تا ۶۵۵۳۵ باشد.',
                    ),
                  );
                } else if (!isValidTgSecret(p.secret)) {
                  setDlg(
                    () => error = shareTr(
                      s,
                      'That secret is not an MTProto secret (hex or base64url).',
                      'این سکرت، سکرت MTProto نیست (hex یا base64url).',
                    ),
                  );
                } else {
                  Navigator.pop(ctx, true);
                }
              },
              child: Text(s.t('addcustom')),
            ),
          ],
        ),
      ),
    );
    if (ok == true && mounted) {
      final added = s.addTgProxies([
        TgProxy(
          name: nameCtl.text.trim(),
          server: serverCtl.text.trim(),
          port: int.tryParse(portCtl.text.trim()) ?? 0,
          secret: secretCtl.text.trim(),
        ),
      ]);
      _toast(
        context,
        added > 0
            ? '${s.t('added')}: 1'
            : shareTr(s, 'Already in the list', 'از قبل در فهرست هست'),
      );
    }
    nameCtl.dispose();
    serverCtl.dispose();
    portCtl.dispose();
    secretCtl.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: s,
    builder: (ctx, _) {
      final list = s.tgProxyList;
      return Scaffold(
        appBar: AppBar(
          title: Text(shareTr(s, 'Telegram proxy', 'پروکسی تلگرام')),
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Container(
                decoration: _glass(ctx),
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      shareTr(
                        s,
                        'Your own MTProto proxies only — this app ships no proxy list. Add one by hand or paste a t.me/proxy link. The test is a real TCP connect; only Telegram itself can prove the secret works.',
                        'فقط پروکسی‌های MTProto خودت — این اپ هیچ فهرست پروکسی‌ای ندارد. دستی اضافه کن یا لینک t.me/proxy را بچسبان. تست، اتصال واقعی TCP است؛ درستی سکرت را فقط خود تلگرام ثابت می‌کند.',
                      ),
                      style: TextStyle(
                        color: mutedColor(context),
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          icon: const Icon(Icons.add, size: 18),
                          label: Text(s.t('addcustom')),
                          onPressed: _addManual,
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.content_paste, size: 18),
                          label: Text(s.t('paste')),
                          onPressed: _pasteImport,
                        ),
                        if (list.isNotEmpty)
                          OutlinedButton.icon(
                            icon: const Icon(Icons.speed, size: 18),
                            label: Text(
                              shareTr(s, 'TCP test all', 'تست TCP همه'),
                            ),
                            onPressed: _busy.isEmpty
                                ? () => _testAll(list)
                                : null,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: list.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          shareTr(
                            s,
                            'No Telegram proxies yet. Add your own above.',
                            'هنوز پروکسی تلگرامی نیست. پروکسی خودت را بالا اضافه کن.',
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: mutedColor(context)),
                        ),
                      ),
                    )
                  : ReorderableListView.builder(
                      buildDefaultDragHandles: false,
                      cacheExtent: 250,
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: list.length,
                      onReorderItem: s.reorderTgProxies,
                      itemBuilder: (_, i) {
                        final p = list[i];
                        final ms = _ms[p.id];
                        return Padding(
                          key: ValueKey(p.id),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                          child: Container(
                            decoration: _glass(ctx, radius: 16),
                            child: ListTile(
                              dense: true,
                              title: Text(
                                p.name.isEmpty ? p.server : p.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${p.server}:${p.port}'
                                '${ms == null
                                    ? ''
                                    : ms < 0
                                    ? '   •   ${shareTr(s, 'no TCP answer', 'پاسخ TCP نداد')}'
                                    : '   •   TCP $ms ms'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: ms != null && ms < 0
                                      ? dangerColor(context)
                                      : null,
                                ),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    icon: _busy.contains(p.id)
                                        ? const SizedBox(
                                            width: 18,
                                            height: 18,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const Icon(Icons.speed, size: 20),
                                    tooltip: shareTr(s, 'TCP test', 'تست TCP'),
                                    onPressed: () => _test(p),
                                  ),
                                  PopupMenuButton<String>(
                                    tooltip: s.t('more'),
                                    onSelected: (v) {
                                      if (v == 'tme') _copy(ctx, s, p.tmeLink);
                                      if (v == 'tg') _copy(ctx, s, p.tgLink);
                                      if (v == 'del') {
                                        final next = [...list]
                                          ..removeWhere((e) => e.id == p.id);
                                        s.setTgProxyList(next);
                                      }
                                    },
                                    itemBuilder: (_) => [
                                      PopupMenuItem(
                                        value: 'tme',
                                        child: Text(
                                          shareTr(
                                            s,
                                            'Copy t.me link',
                                            'کپی لینک t.me',
                                          ),
                                        ),
                                      ),
                                      PopupMenuItem(
                                        value: 'tg',
                                        child: Text(
                                          shareTr(
                                            s,
                                            'Copy tg:// link',
                                            'کپی لینک tg://',
                                          ),
                                        ),
                                      ),
                                      PopupMenuItem(
                                        value: 'del',
                                        child: Text(s.t('delete')),
                                      ),
                                    ],
                                  ),
                                  ReorderableDragStartListener(
                                    index: i,
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(
                                        horizontal: 4,
                                      ),
                                      child: Icon(
                                        Icons.drag_handle,
                                        size: 20,
                                        color: mutedColor(context),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    },
  );
}

/// One place for every share link: import any of them by
/// pasting, export personal/favorite configs as a bundle link,
/// export/import the Psiphon setup, and open Telegram proxies.
/// The same import also works from Servers → Paste and file
/// import; this page just reports the result in full.
class ShareLinksPage extends StatefulWidget {
  const ShareLinksPage(this.s, {super.key});
  final Store s;
  @override
  State<ShareLinksPage> createState() => _ShareLinksState();
}

class _ShareLinksState extends State<ShareLinksPage> {
  final _importCtl = TextEditingController();
  String _result = '';

  Store get s => widget.s;

  @override
  void dispose() {
    _importCtl.dispose();
    super.dispose();
  }

  void _import(String text) {
    final r = s.importShareText(text);
    setState(() {
      _result = shareTr(
        s,
        'Imported: ${r.configs} config(s), ${r.tg} Telegram proxy(ies)${r.psiphon ? ', Psiphon settings applied (connect from Home)' : ''}${r.rejected > 0 ? ', ${r.rejected} link(s) rejected' : ''}.',
        'وارد شد: ${r.configs} کانفیگ، ${r.tg} پروکسی تلگرام${r.psiphon ? '، تنظیمات سایفون اعمال شد (از خانه وصل شو)' : ''}${r.rejected > 0 ? '، ${r.rejected} لینک رد شد' : ''}.',
      );
    });
  }

  Widget _card(
    BuildContext ctx,
    IconData icon,
    String title,
    String desc,
    List<Widget> children,
  ) => Container(
    margin: const EdgeInsets.only(bottom: 14),
    decoration: _glass(ctx),
    padding: const EdgeInsets.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 16,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(desc, style: TextStyle(color: mutedColor(context), fontSize: 12)),
        const SizedBox(height: 12),
        ...children,
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: s,
    builder: (ctx, _) => Scaffold(
      appBar: AppBar(title: Text(shareTr(s, 'Share links', 'لینک‌های اشتراک'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _card(
            ctx,
            Icons.download_outlined,
            shareTr(s, 'Import a share link', 'وارد کردن لینک اشتراک'),
            shareTr(
              s,
              'Paste a chain, JSON, bundle, Psiphon or Telegram proxy link. Configs land in your personal list; Psiphon settings are applied without connecting.',
              'لینک زنجیره، JSON، بسته، سایفون یا پروکسی تلگرام را بچسبان. کانفیگ‌ها به فهرست شخصی می‌روند؛ تنظیمات سایفون بدون اتصال اعمال می‌شود.',
            ),
            [
              TextField(
                controller: _importCtl,
                minLines: 2,
                maxLines: 5,
                decoration: InputDecoration(
                  labelText: shareTr(s, 'Share link', 'لینک اشتراک'),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    icon: const Icon(Icons.download_outlined, size: 18),
                    label: Text(s.t('import')),
                    onPressed: () => _import(_importCtl.text),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.content_paste, size: 18),
                    label: Text(s.t('paste')),
                    onPressed: () async {
                      final text =
                          (await Clipboard.getData('text/plain'))?.text ?? '';
                      if (!mounted) return;
                      _importCtl.text = text;
                      _import(text);
                    },
                  ),
                ],
              ),
              if (_result.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(_result, style: const TextStyle(fontSize: 13)),
              ],
            ],
          ),
          _card(
            ctx,
            Icons.inventory_2_outlined,
            shareTr(
              s,
              'Export configs as one link',
              'خروجی کانفیگ‌ها در یک لینک',
            ),
            shareTr(
              s,
              'One bundle link carrying every config in the list. Whoever imports it gets those exact configs.',
              'یک لینک بسته که همه کانفیگ‌های فهرست را دارد. هر کسی واردش کند، همان کانفیگ‌ها را می‌گیرد.',
            ),
            [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.dns_outlined, size: 18),
                    label: Text(
                      '${shareTr(s, 'Personal', 'شخصی')} (${s.myLinks.length})',
                    ),
                    onPressed: s.myLinks.isEmpty
                        ? null
                        : () => showShareLinkSheet(
                            ctx,
                            s,
                            title: shareTr(
                              s,
                              'Personal configs',
                              'کانفیگ‌های شخصی',
                            ),
                            link: encodeBundleLink(s.myLinks, name: 'personal'),
                          ),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.star_border, size: 18),
                    label: Text('${s.t('favorites')} (${s.favorites.length})'),
                    onPressed: s.favorites.isEmpty
                        ? null
                        : () => showShareLinkSheet(
                            ctx,
                            s,
                            title: s.t('favorites'),
                            link: encodeBundleLink(
                              s.favorites,
                              name: 'favorites',
                            ),
                          ),
                  ),
                ],
              ),
            ],
          ),
          _card(
            ctx,
            Icons.shield_moon_outlined,
            shareTr(s, 'Psiphon setup link', 'لینک تنظیمات سایفون'),
            shareTr(
              s,
              'Exports mode, country, custom proxy and combo configs exactly as set. Importing applies them; connecting stays your tap.',
              'حالت، کشور، پروکسی سفارشی و کانفیگ‌های ترکیبی را دقیقاً همان‌طور که تنظیم شده خروجی می‌گیرد. وارد کردن اعمالشان می‌کند؛ اتصال با ضربه خودت است.',
            ),
            [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.upload_outlined, size: 18),
                    label: Text(
                      shareTr(s, 'Export Psiphon link', 'خروجی لینک سایفون'),
                    ),
                    onPressed: () => showShareLinkSheet(
                      ctx,
                      s,
                      title: shareTr(s, 'Psiphon setup', 'تنظیمات سایفون'),
                      link: encodePsiphonLink(s.psiphonShare),
                    ),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.content_paste, size: 18),
                    label: Text(
                      shareTr(
                        s,
                        'Import from clipboard',
                        'وارد کردن از کلیپ‌بورد',
                      ),
                    ),
                    onPressed: () async {
                      final text =
                          (await Clipboard.getData('text/plain'))?.text ?? '';
                      if (!mounted) return;
                      _import(text);
                    },
                  ),
                ],
              ),
            ],
          ),
          _card(
            ctx,
            Icons.send_outlined,
            shareTr(s, 'Telegram proxy', 'پروکسی تلگرام'),
            shareTr(
              s,
              'Your own MTProto proxies: add, TCP-test, copy t.me/tg links, drag to reorder. No built-in list.',
              'پروکسی‌های MTProto خودت: اضافه کن، تست TCP بگیر، لینک t.me/tg کپی کن، با کشیدن مرتب کن. فهرست داخلی ندارد.',
            ),
            [
              OutlinedButton.icon(
                icon: const Icon(Icons.send_outlined, size: 18),
                label: Text(
                  '${shareTr(s, 'Telegram proxy', 'پروکسی تلگرام')} (${s.tgProxyList.length})',
                ),
                onPressed: () => Navigator.push(
                  ctx,
                  MaterialPageRoute(builder: (_) => TelegramProxyPage(s)),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
