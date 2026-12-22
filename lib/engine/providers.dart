import 'dart:convert';
import 'dart:math';

/// Providers from the repo secret, not from code.
///
/// Secret name in GitHub: PROVIDERS_JSON
/// Build passes it as base64 in dart-define PROVIDERS_B64 (see build.yml),
/// because the JSON itself contains quotes that would break a shell argument.
/// Format (one JSON array):
///   [{"id":"v2rayag","name":"V2rayAG Exclusive","enabled":true,"hours":6,
///     "sources":["https://example/sub.txt","https://example/other#Label"]}]
/// A source may carry a '#Label' fragment, exactly like the old code did.
/// If the secret is empty, invalid, or yields no providers, the built-in
/// fallback list below is used, so a build never ships with an empty list.
/// Changing providers afterwards needs NO code change: edit the secret in
/// GitHub Settings, then run the workflow (Actions > build-apk > Run workflow).
/// A new APK is built from the new secret; already-installed APKs do not
/// change until the user installs that new build, because a GitHub secret
/// is only read at build time, never at runtime by an installed app.
List<ProviderDef>? _secretProviders() {
  const b64 = String.fromEnvironment('PROVIDERS_B64');
  if (b64.isEmpty) return null;
  try {
    final raw = utf8.decode(base64Decode(b64));
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.isEmpty) return null;
    final out = <ProviderDef>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      final id = '${item['id'] ?? ''}';
      final name = '${item['name'] ?? ''}';
      final srcs = item['sources'];
      if (id.isEmpty || name.isEmpty || srcs is! List || srcs.isEmpty) continue;
      final sources = <ProviderSource>[];
      for (final s in srcs) {
        if (s is String && s.isNotEmpty) sources.add(_src(s));
      }
      if (sources.isEmpty) continue;
      final hours = item['hours'];
      final live = filterDeadSources(sources);
      if (live.isNotEmpty) out.add(ProviderDef(id, name, item['enabled'] == true, hours is int && hours > 0 ? hours : 6, live));
    }
    return out.isEmpty ? null : out;
  } catch (_) {
    return null;
  }
}

/// Embedded Unlimited configs, from the repo secret UNLIMITED_CONFIGS
/// (base64 in dart-define UNLIMITED_B64, one config link per line).
/// These need no update at all: they are baked into the build, pinged
/// and tried like any other provider config. The secret itself is never
/// written into code or into the workflow file, only read at build time.
List<String> unlimitedEmbeddedLinks() {
  const b64 = String.fromEnvironment('UNLIMITED_B64');
  if (b64.isEmpty) return [];
  try {
    final raw = utf8.decode(base64Decode(b64));
    final re = RegExp(r'^(vless|vmess|trojan|ss|hysteria2|hy2)://');
    final seen = <String>{};
    final out = <String>[];
    for (final part in raw.split(RegExp(r'\s+'))) {
      final s = part.trim();
      if (s.isNotEmpty && re.hasMatch(s) && seen.add(s)) out.add(s);
    }
    return out;
  } catch (_) {
    return [];
  }
}

/// One subscription URL inside a provider. [label] comes from a '#fragment'
/// on the URL itself (used by Hiddify-style sources as a per-link display name)
/// and is never sent in the HTTP request.
class ProviderSource {
  final String url;
  final String? label;
  const ProviderSource(this.url, [this.label]);
}

class ProviderDef {
  final String id, name;
  final bool defaultEnabled;
  final int refreshHours;
  final List<ProviderSource> sources;
  const ProviderDef(this.id, this.name, this.defaultEnabled, this.refreshHours, this.sources);
}

/// Hosts proven dead (2026-12-22 health check + phone logs): sources
/// on them are skipped before any fetch, so startup warmup no longer
/// paints the log red with one SocketException per dead source. The
/// secret may still contain them; filtering here covers every secret
/// shape. If filtering empties a provider, parsing returns null and
/// the built-in fallback for that provider stays in place.
const Set<String> kDeadSourceHosts = {'api.jetnox.co'};

/// Exact dead source URLs (pointer/empty files, 2026-12-22 audit):
/// the mahsa file only points at another URL and yields 0 configs.
const Set<String> kDeadSourceUrls = {
  'https://raw.githubusercontent.com/hiddify/hiddify-app/refs/heads/main/test.configs/mahsa',
};

bool isDeadSourceUrl(String url) =>
    kDeadSourceHosts.contains(Uri.tryParse(url)?.host.toLowerCase()) ||
    kDeadSourceUrls.contains(url.split('#').first);

List<ProviderSource> filterDeadSources(List<ProviderSource> sources) =>
    sources.where((s) => !isDeadSourceUrl(s.url)).toList();

int countDeadSourcesInText(String text) =>
    RegExp(r'https?://api\.jetnox\.co\b').allMatches(text).length;

ProviderSource _src(String raw) {
  final h = raw.indexOf('#');
  if (h < 0) return ProviderSource(raw);
  final url = raw.substring(0, h);
  var label = raw.substring(h + 1);
  try {
    label = Uri.decodeComponent(label);
  } catch (_) {}
  return ProviderSource(url, label.isEmpty ? null : label);
}

/// The five providers, their sources, and defaults, exactly as specified.
/// v1.0.5: canonical order — Fast first, Update second, V2rayAG
/// Exclusive third — so startup refresh (initAllProviders), the
/// provider list and connect order all agree with the user's priority
/// order. (The stored providerOrder migration already used this order;
/// the built-in list now matches it too.)
final List<ProviderDef> _fallbackProviders = [
  ProviderDef('fast', 'Fast', false, 24, [
    // v10.1.12: all 8 jetnox fallback sources removed on the
    // user's order after the 2026-12-22 health check found the
    // host unreachable. Replaced with the kahrobas sub the user
    // supplied and ordered checked (200, 237 configs, sampled
    // endpoints answering TLS on 2026-12-22).
    _src('https://bot.kahrobas.shop/sub.txt'),
  ]),
  ProviderDef('update', 'Update', false, 6, [
    _src('https://yamyamproxyy.github.io/Yamyamproxy/data/sub.txt'),
    _src('https://raw.githubusercontent.com/Created-By/Telegram-Eag1e_YT/main/%40Eag1e_YT'),
    _src('https://sub.namazvpn.workers.dev'),
    // Stage 6: kahrobas lives only in Fast (first in order);
    // listing it here too double-fetched and double-counted it.
    _src('https://gitverse.ru/api/repos/bikinitw22/apelsintel/raw/branch/main/alive_full.txt'),
  ]),
  const ProviderDef('v2rayag', 'V2rayAG Exclusive', true, 6, [
    ProviderSource('https://raw.githubusercontent.com/alireza-spec/V2rayAGsub/main/sub.txt'),
  ]),
  ProviderDef('antifilter', 'Anti-Filter', false, 6, [
    _src('https://raw.githubusercontent.com/0xRadikal/Free-v2ray-Configs/main/verified/configs.txt'),
    // v10.1.12: ZendanTeam SS44 (x3) and Epodonios (x2) sources
    // removed — all five returned 404 in the 2026-12-22 provider
    // health check (repos/files gone), so they only cost failed
    // fetches on every refresh.
    _src('https://raw.githubusercontent.com/Bllare/V2ray-Configs/main/ALL.txt'),
    _src('https://raw.githubusercontent.com/morpheusadam/v2ray-config/main/subs/bundles/iran.txt'),
    _src('https://raw.githubusercontent.com/morpheusadam/v2ray-config/main/subs/bundles/best.txt'),
    _src('https://raw.githubusercontent.com/Alirewa/V2ray-Configs/main/sub1.txt'),
    _src('https://raw.githubusercontent.com/barry-far/V2ray-Config/main/Sub1.txt'),
    _src('https://raw.githubusercontent.com/IranV2raysub/sub/refs/heads/main/sub'),
    _src('https://raw.githubusercontent.com/mehrdadmb2/V2ray_Sub/refs/heads/main/Mix.txt'),
  ]),
  ProviderDef('hiddify', 'Hiddify', false, 6, [
    _src('https://raw.githubusercontent.com/4n0nymou3/multi-proxy-config-fetcher/refs/heads/main/configs/proxy_configs.txt#Anonymous%20%F0%9D%95%8F'),
    _src('https://raw.githubusercontent.com/patterniha/Free-Configs/refs/heads/main/configs.txt#Patterniha'),
  ]),
];

/// One provider from a single JSON object, as used by the per-provider
/// secrets (see below). Returns null when the object is unusable, so a
/// bad single secret never wipes out the other providers.
ProviderDef? _providerFromObject(dynamic item) {
  try {
    if (item is! Map) return null;
    final id = '${item['id'] ?? ''}';
    final name = '${item['name'] ?? ''}';
    final srcs = item['sources'];
    if (id.isEmpty || name.isEmpty) return null;
    // Lenient: sources may be a list (normal) or a single string.
    final rawSrcs = srcs is String ? [srcs] : (srcs is List ? srcs : null);
    if (rawSrcs == null || rawSrcs.isEmpty) return null;
    final sources = <ProviderSource>[];
    for (final s in rawSrcs) {
      if (s is String && s.isNotEmpty) sources.add(_src(s));
    }
    if (sources.isEmpty) return null;
    final hours = item['hours'];
    final enabled = item['enabled'] == true || item['enabled'] == 'true';
    final live = filterDeadSources(sources);
    if (live.isEmpty) return null;
    return ProviderDef(id, name, enabled, hours is int && hours > 0 ? hours : 6, live);
  } catch (_) {
    return null;
  }
}

/// Parses one per-provider secret value (already base64-decoded).
/// Accepted shapes, in order:
///   1. A JSON object: {"id": "...", "name": "...", "enabled": true,
///      "hours": 6, "sources": ["https://...", ...]}
///   2. A JSON array holding exactly one such object.
///   3. A JSON array of URL strings: ["https://...", "https://..."]
///      (the shape a user naturally pastes for a provider with
///      several subs).
///   4. Plain text: subscription URLs separated by whitespace and/or
///      commas, optionally wrapped in brackets, quotes or angle
///      brackets (the shape a user naturally pastes when they "put
///      the sub link" in the secret). The provider id/name then come
///      from the secret itself: the define for that provider maps to
///      that provider id with its usual display name.
///   5. One extra base64 layer around any of the above (a value the
///      user encoded by hand on top of the workflow's encoding).
/// Anything else yields null and the provider is left as-is, so a bad
/// single secret never wipes out the other providers.
ProviderDef? _parseSingleProviderSecret(String raw, String fallbackId, String fallbackName) {
  return _parseSingleProviderSecretDepth(raw, fallbackId, fallbackName, 0);
}

ProviderDef? _parseSingleProviderSecretDepth(String raw, String fallbackId, String fallbackName, int depth) {
  var text = raw.trim();
  if (text.startsWith('\uFEFF')) text = text.substring(1).trim();
  if (text.isEmpty) return null;
  try {
    final decoded = jsonDecode(text);
    if (decoded is Map) return _providerFromObject(decoded);
    if (decoded is List) {
      if (decoded.length == 1 && decoded.first is Map) return _providerFromObject(decoded.first);
      // Array of URL strings: every element must be a string, and
      // every string must be a URL; anything else stays rejected.
      if (decoded.isNotEmpty && decoded.every((e) => e is String)) {
        final sources = <ProviderSource>[];
        for (final s in decoded.cast<String>()) {
          final u = _stripLinkWrapping(s);
          if (u.startsWith('http://') || u.startsWith('https://')) sources.add(_src(u));
        }
        if (sources.length == decoded.length) { final live = filterDeadSources(sources); return live.isEmpty ? null : ProviderDef(fallbackId, fallbackName, true, 6, live); }
      }
    }
  } catch (_) {
    // Not JSON: fall through to the plain-URL shape below.
  }
  final sources = <ProviderSource>[];
  for (final part in text.split(RegExp(r'[\s,]+'))) {
    final u = _stripLinkWrapping(part);
    if (u.startsWith('http://') || u.startsWith('https://')) sources.add(_src(u));
  }
  final live = filterDeadSources(sources);
  if (live.isNotEmpty) return ProviderDef(fallbackId, fallbackName, true, 6, live);
  // Last resort: the value itself may be base64 (double-encoded by
  // hand on top of the workflow's encoding). Try one decode and
  // re-parse; never recurse deeper.
  if (depth == 0) {
    try {
      final compact = text.replaceAll(RegExp(r'\s+'), '');
      final padded = compact + '=' * ((4 - compact.length % 4) % 4);
      final decodedText = utf8.decode(base64Decode(padded));
      if (decodedText.contains('http')) {
        return _parseSingleProviderSecretDepth(decodedText, fallbackId, fallbackName, 1);
      }
    } catch (_) {}
  }
  return null;
}

/// Strips wrapping punctuation users often paste around a link
/// (brackets, quotes, angle brackets, parens) without touching the
/// URL itself: subscription URLs never start or end with these.
String _stripLinkWrapping(String s) {
  const wraps = ['[', ']', '(', ')', '"', "'", '<', '>'];
  var out = s.trim();
  while (out.isNotEmpty && wraps.contains(out[0])) {
    out = out.substring(1);
  }
  while (out.isNotEmpty && wraps.contains(out[out.length - 1])) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

/// ONE summary line for all per-provider secrets, for the Logs
/// screen. Names and counts only: secret VALUES are never logged.
/// (Was one line per secret — seven lines of startup spam.)
List<String> providerSecretDiagnostics() {
  ({String name, String state, int sources}) describe(
    String secretName,
    String b64,
    String fallbackId,
    String fallbackName,
  ) {
    if (b64.isEmpty) return (name: secretName, state: 'not set', sources: 0);
    ProviderDef? p;
    try {
      p = _parseSingleProviderSecret(
        utf8.decode(base64Decode(b64)),
        fallbackId,
        fallbackName,
      );
    } catch (_) {
      p = null;
    }
    if (p == null) return (name: secretName, state: 'built-in', sources: 0);
    return (name: secretName, state: 'ok', sources: p.sources.length);
  }

  final rows = [
    describe('PROVIDER_FAST', const String.fromEnvironment('PROVIDER_FAST_B64'), 'fast', 'Fast'),
    describe('PROVIDER_UPDATE', const String.fromEnvironment('PROVIDER_UPDATE_B64'), 'update', 'Update'),
    describe('PROVIDER_V2RAYAG', const String.fromEnvironment('PROVIDER_V2RAYAG_B64'), 'v2rayag', 'V2rayAG Exclusive'),
    describe('PROVIDER_ANTIFILTER', const String.fromEnvironment('PROVIDER_ANTIFILTER_B64'), 'antifilter', 'Anti-Filter'),
    describe('PROVIDER_HIDDIFY', const String.fromEnvironment('PROVIDER_HIDDIFY_B64'), 'hiddify', 'Hiddify'),
    describe('PROVIDER_AI', const String.fromEnvironment('PROVIDER_AI_B64'), 'ai', 'AI'),
    describe('PROVIDER_UNLIMITED', const String.fromEnvironment('PROVIDER_UNLIMITED_B64'), 'unlimited', 'Unlimited'),
  ];
  final ok = rows.where((r) => r.state == 'ok').toList();
  final builtIn = rows.where((r) => r.state == 'built-in').length;
  final notSet = rows.where((r) => r.state == 'not set').length;
  final okPart = ok.isEmpty
      ? 'none from secrets'
      : ok.map((r) => '${r.name} ${r.sources} sources').join(', ');
  return [
    'Provider secrets: $okPart; $builtIn built-in, $notSet not set',
  ];
}

/// Per-provider secrets: one GitHub secret per provider, so one provider
/// can be added, removed or changed without touching the others and
/// without them getting mixed up. Each secret accepts a JSON object
/// (same shape as one entry of PROVIDERS_JSON), a JSON array holding
/// exactly one such object, or plain subscription URLs, one per line
/// (see _parseSingleProviderSecret). Secret names:
///   PROVIDER_FAST, PROVIDER_UPDATE, PROVIDER_V2RAYAG,
///   PROVIDER_ANTIFILTER, PROVIDER_HIDDIFY, PROVIDER_AI
/// (PROVIDER_UNLIMITED was removed 2026-10-29: the user replaced the
/// Unlimited provider with an AI provider, so no built-in Unlimited
/// entry remains; re-adding a PROVIDER_UNLIMITED secret would append
/// it back via the override logic below.)
/// Each is passed base64 as dart-define PROVIDER_<ID>_B64. A set
/// per-provider secret replaces that one provider in the list; the
/// combined PROVIDERS_JSON list (when set) is the base it replaces
/// into, and the built-in list is the base when neither is set.
/// Display, refresh and connection behaviour are unchanged: the app
/// still runs all providers together, in the same priority order.
List<ProviderDef> _applyPerProviderSecrets(List<ProviderDef> base) {
  // String.fromEnvironment needs a constant name, so each define is
  // read explicitly below.
  final overrides = <String, ProviderDef>{};
  ProviderDef? read(String b64, String fallbackId, String fallbackName) {
    if (b64.isEmpty) return null;
    try {
      return _parseSingleProviderSecret(utf8.decode(base64Decode(b64)), fallbackId, fallbackName);
    } catch (_) {
      return null;
    }
  }

  final fast = read(const String.fromEnvironment('PROVIDER_FAST_B64'), 'fast', 'Fast');
  if (fast != null) overrides[fast.id] = fast;
  final update = read(const String.fromEnvironment('PROVIDER_UPDATE_B64'), 'update', 'Update');
  if (update != null) overrides[update.id] = update;
  final v2rayag = read(const String.fromEnvironment('PROVIDER_V2RAYAG_B64'), 'v2rayag', 'V2rayAG Exclusive');
  if (v2rayag != null) overrides[v2rayag.id] = v2rayag;
  final antifilter = read(const String.fromEnvironment('PROVIDER_ANTIFILTER_B64'), 'antifilter', 'Anti-Filter');
  if (antifilter != null) overrides[antifilter.id] = antifilter;
  final hiddify = read(const String.fromEnvironment('PROVIDER_HIDDIFY_B64'), 'hiddify', 'Hiddify');
  if (hiddify != null) overrides[hiddify.id] = hiddify;
  final ai = read(const String.fromEnvironment('PROVIDER_AI_B64'), 'ai', 'AI');
  if (ai != null) overrides[ai.id] = ai;
  final unlimited = read(const String.fromEnvironment('PROVIDER_UNLIMITED_B64'), 'unlimited', 'Unlimited');
  if (unlimited != null) overrides[unlimited.id] = unlimited;
  if (overrides.isEmpty) return base;
  final out = base.map((p) => overrides[p.id] ?? p).toList();
  for (final entry in overrides.entries) {
    if (!out.any((p) => p.id == entry.key)) out.add(entry.value);
  }
  return out;
}

/// The effective provider list: per-provider secrets override single
/// entries, the combined secret wins when it is set and valid,
/// otherwise the built-in fallback below is used (never an empty list).
final List<ProviderDef> kProviders = _applyPerProviderSecrets(_secretProviders() ?? _fallbackProviders);

/// From the `subscription-userinfo` header. expire 0 / total 0 = unlimited.
/// v10.1.12: moved here from pool_engine.dart so ProviderBundle can
/// carry each config's origin subscription; pool_engine re-exports it.
class SubInfo {
  final String url;
  final int upload, download, total, expire;
  final bool known;
  const SubInfo({
    required this.url,
    this.upload = 0,
    this.download = 0,
    this.total = 0,
    this.expire = 0,
    this.known = true,
  });

  factory SubInfo.parse(String url, String? header) {
    if (header == null || header.trim().isEmpty) {
      return SubInfo(url: url, known: false);
    }
    final m = <String, int>{};
    for (final part in header.split(';')) {
      final kv = part.split('=');
      if (kv.length == 2) {
        final v = num.tryParse(kv[1].trim());
        if (v != null) m[kv[0].trim().toLowerCase()] = v.toInt();
      }
    }
    return SubInfo(
      url: url,
      upload: m['upload'] ?? 0,
      download: m['download'] ?? 0,
      total: m['total'] ?? 0,
      expire: m['expire'] ?? 0,
    );
  }

  int get used => upload + download;
  int? get remaining => total == 0 ? null : max(0, total - used);
  bool usableAt(int nowSec) {
    final margin = total == 0 ? 0 : min(1048576, total ~/ 100);
    return !(expire != 0 && expire <= nowSec) && !(total != 0 && used >= total - margin);
  }
  bool get usable => usableAt(DateTime.now().millisecondsSinceEpoch ~/ 1000);
  Duration? get timeLeft {
    if (expire == 0) return null;
    final s = expire - DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return Duration(seconds: s < 0 ? 0 : s);
  }
}

/// A provider's configs, ready for the engine to try, in priority order.
/// [origin] maps each link to the subscription it came from, so after
/// connecting the info box can show that sub's live usage (total /
/// remaining / expiry). Links with no origin (embedded, personal)
/// simply have no entry.
class ProviderBundle {
  final String id, name;
  final List<String> links;
  final Map<String, SubInfo> origin;
  /// Fresh prewarm winner: Automatic tries it first, no re-probe.
  final String? preferredLink;
  ProviderBundle(this.id, this.name, this.links, [this.origin = const {}, this.preferredLink]);
}

/// Strongest-first default (phone evidence 2026-12-22): Exclusive's
/// proven configs first, Fast last (handshake-only, no traffic).
const kDefaultProviderOrder = ['v2rayag', 'update', 'hiddify', 'ai', 'antifilter', 'fast', 'unlimited'];
const kOldDefaultProviderOrder = ['fast', 'update', 'v2rayag', 'antifilter', 'hiddify', 'ai', 'unlimited'];

/// Migrate only an untouched old default; a custom order is kept.
List<String> migrateProviderOrder(List<String> order, List<String> knownIds) {
  final known = knownIds.toSet();
  final cur = order.where(known.contains).toList();
  final old = kOldDefaultProviderOrder.where(known.contains).toList();
  final untouched = cur.length == old.length && List.generate(cur.length, (i) => cur[i] == old[i]).every((x) => x);
  if (!untouched) return cur;
  return [...kDefaultProviderOrder.where(known.contains), ...cur.where((id) => !kDefaultProviderOrder.contains(id))];
}

typedef BundleFetcher = Future<List<ProviderBundle>> Function();
