import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app/store.dart';
import '../engine/native.dart';
import '../engine/pool_engine.dart';
import '../engine/psiphon_engine.dart';
import '../engine/scanner.dart';
import 'ai_chat.dart';
import 'extra_pages.dart';
import 'flag_sprite.dart';
import 'logo.dart';
import 'net_tools.dart';
import 'qr_studio.dart';
import 'share_links.dart';
import 'share_vpn.dart';
import 'smart_tools_page.dart';
import 'speed_page.dart';
import 'theme_colors.dart';

const kTelegram = 'https://t.me/V2rayAG';

final _logoBytes = base64Decode(kLogoB64);

/// Perf: the logo asset is 512x512 but is only ever shown at
/// 32-60 logical px. cacheWidth caps the decode (one shared
/// 160 px bitmap for all three spots instead of a 1 MB decode
/// per size).
Widget _logo(double size) => Image.memory(
  _logoBytes,
  width: size,
  height: size,
  cacheWidth: 160,
  gaplessPlayback: true,
);

/// Real flag rendering (sprite) in a rounded chip — replaces
/// old-style emoji flags in pickers and lists.
class FlagChip extends StatelessWidget {
  const FlagChip(this.code, {super.key, this.width = 30});
  final String code;
  final double width;
  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: Container(
      width: width,
      height: width * 0.68,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: Theme.of(context).colorScheme.onSurface.withOpacity(.18),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(.18),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: FlagSprite(code: code.toLowerCase()),
      ),
    ),
  );
}

/// Glass surface: translucent, soft border, gentle shadow.
BoxDecoration glassDecoration(
  BuildContext context, {
  double radius = 20,
  Color? tint,
}) {
  final cs = Theme.of(context).colorScheme;
  final light = isLightTheme(context);
  return BoxDecoration(
    // Light: near-opaque white card on the pale base, with a
    // border that actually shows; dark keeps the glass tint.
    color: (tint ?? cs.surface).withOpacity(light ? .94 : .72),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(color: cardBorderColor(context)),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withOpacity(light ? .12 : .14),
        blurRadius: 14,
        offset: const Offset(0, 4),
      ),
    ],
  );
}

String fmtBytes(num b) {
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  var v = b.toDouble();
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${u[i]}';
}

String fmtDur(int s) {
  String t(int n) => n.toString().padLeft(2, '0');
  return '${t(s ~/ 3600)}:${t(s % 3600 ~/ 60)}:${t(s % 60)}';
}

void toast(BuildContext c, String m) => ScaffoldMessenger.of(c).showSnackBar(
  SnackBar(content: Text(m), duration: const Duration(seconds: 2)),
);

Future<String> clip() async =>
    (await Clipboard.getData('text/plain'))?.text ?? '';

void copyText(BuildContext c, Store s, String t) {
  Clipboard.setData(ClipboardData(text: t));
  toast(c, s.t('copied'));
}

final _linkInfoCache = <String, Map<String, String>>{};

/// Parsed link facts, computed once per link and cached:
/// p protocol, n name, h host:port, plus the derived values
/// rows/search used to recompute on every build/keystroke —
/// 'title' (name with flag emoji stripped), 'cc' (claimed
/// country from the name, '' when none), 's' (lowercase
/// name+host search haystack) and 'sp' (lowercase protocol).
Map<String, String> linkInfo(String l) {
  final hit = _linkInfoCache[l];
  if (hit != null) return hit;
  final r = _linkInfoUncached(l);
  final name = r['n'] ?? '';
  final host = r['h'] ?? '';
  r['title'] = (name.isEmpty ? host : name).replaceAll(_flagEmojiRe, '').trim();
  r['cc'] = claimedCcOf(name) ?? '';
  r['s'] = '${name.toLowerCase()}\n${host.toLowerCase()}';
  r['sp'] = (r['p'] ?? '').toLowerCase();
  if (_linkInfoCache.length > 6000) {
    // Evict the oldest chunk, not everything: a clear-all made
    // the next list build re-parse thousands of links at once.
    for (final k in _linkInfoCache.keys.take(1500).toList()) {
      _linkInfoCache.remove(k);
    }
  }
  _linkInfoCache[l] = r;
  return r;
}

final _flagEmojiRe = RegExp(r'[\u{1F1E6}-\u{1F1FF}]{2}', unicode: true);
final _ccRe = RegExp(r'^[A-Z]{2}$');

Map<String, String> _linkInfoUncached(String l) {
  try {
    // v10.1.7: pasted full-JSON configs show their server, not
    // the (long) encoded link, in the Servers list.
    if (l.startsWith('json:')) {
      final cfg = decodeJsonLink(l);
      if (cfg == null) return {'p': 'json', 'n': 'JSON config', 'h': ''};
      final name = jsonConfigName(cfg);
      return {'p': 'json', 'n': name, 'h': name};
    }
    if (l.startsWith('vmess://')) {
      final j = jsonDecode(
        utf8.decode(base64.decode(base64.normalize(l.substring(8)))),
      ) as Map<String, dynamic>;
      return {
        'p': 'vmess',
        'n': '${j['ps'] ?? ''}',
        'h': '${j['add']}:${j['port']}',
      };
    }
    final u = Uri.parse(l);
    return {
      'p': u.scheme,
      'n': Uri.decodeComponent(u.fragment),
      'h': '${u.host}:${u.port}',
    };
  } catch (_) {
    return {'p': '?', 'n': l, 'h': ''};
  }
}

Widget infoRow(String k, String v) => Builder(
  builder: (context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(k, style: TextStyle(color: mutedColor(context))),
        const SizedBox(width: 16),
        Flexible(
          child: Text(
            v,
            textAlign: TextAlign.end,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    ),
  ),
);

/// v1.0.7: info row whose value is a widget — used for the geo
/// rows, where a small spinner replaces "-" while the background
/// location lookup is still running (detecting, not empty).
Widget infoRowW(String k, Widget v) => Builder(
  builder: (context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(k, style: TextStyle(color: mutedColor(context))),
        const SizedBox(width: 16),
        Flexible(
          child: Align(alignment: AlignmentDirectional.centerEnd, child: v),
        ),
      ],
    ),
  ),
);

/// v1.0.7: the value side of a geo row: spinner while detecting,
/// "-" only after the lookup finished (or was never needed), the
/// real value once it lands.
Widget geoValue({required bool loading, required String? value}) {
  if (value != null && value.isNotEmpty)
    return Text(
      value,
      textAlign: TextAlign.end,
      style: const TextStyle(fontWeight: FontWeight.w700),
    );
  if (loading) {
    return const Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ],
    );
  }
  return const Text(
    '-',
    textAlign: TextAlign.end,
    style: TextStyle(fontWeight: FontWeight.w700),
  );
}

Future<String?> ask(
  BuildContext c,
  Store s,
  String title, {
  String initial = '',
}) {
  final ctl = TextEditingController(text: initial);
  return showDialog<String>(
    context: c,
    builder: (_) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctl,
        autofocus: true,
        minLines: 1,
        maxLines: 4,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c),
          child: Text(s.t('cancel')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, ctl.text.trim()),
          child: Text(s.t('ok')),
        ),
      ],
    ),
  );
}

/// EN/FA literal for strings with no _tr key in store.dart
/// (s.t falls back to the key itself, so a missing key would
/// show raw English key text in both languages).
String _tr2(Store s, String en, String fa) => s.fa ? fa : en;

/// "Wild Mode ON" under the Home connecting icon while a Wild
/// sweep runs, so landing on Home after Start Wild explains
/// itself. EN/FA only, never mixed.
Widget _wildOnLabel(BuildContext context, Store s) => Padding(
  padding: const EdgeInsets.only(top: 6),
  child: Text(
    _tr2(s, 'Wild Mode ON', 'حالت وحشی روشن است'),
    textAlign: TextAlign.center,
    style: TextStyle(
      color: amberColor(context),
      fontWeight: FontWeight.w800,
      letterSpacing: 1.5,
      fontSize: 14,
    ),
  ),
);

/// Start Wild from a settings page: go Home first (connecting
/// state, "Wild Mode ON" under the icon), then run the sweep.
void startWildToHome(BuildContext ctx, Store s) {
  s.mode = 'psiphon';
  s.single = null;
  s.activeSub = null;
  s.save();
  s.go(0);
  Navigator.popUntil(ctx, (r) => r.isFirst);
  unawaited(s.connectWild());
}

/// Expanded About dialog: glass card, logo, version/build,
/// developer, what the app does, feature list, and tappable
/// Telegram/GitHub rows. Scrollable; colours come from the
/// theme (mutedColor/cardBorderColor), so it reads in the
/// light theme too. Personal info is HashtagAlireza only.
Future<void> showAboutDialogGlass(BuildContext ctx, Store s) {
  final version = kBuildNum == '0' || kBuildNum.isEmpty
      ? kAppVersion
      : '$kAppVersion+$kBuildNum';
  Widget linkRow(IconData icon, String label, String url) => InkWell(
    borderRadius: BorderRadius.circular(12),
    onTap: () async {
      if (!await Native.openUrl(url) && ctx.mounted) copyText(ctx, s, url);
    },
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      child: Row(
        children: [
          Icon(icon, size: 20, color: Theme.of(ctx).colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          Icon(Icons.open_in_new, size: 16, color: mutedColor(ctx)),
        ],
      ),
    ),
  );
  return showDialog<void>(
    context: ctx,
    builder: (dctx) => AlertDialog(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: cardBorderColor(dctx)),
      ),
      contentPadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: _logo(60),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'V2rayAG',
                        style: TextStyle(
                          fontWeight: FontWeight.w900,
                          fontSize: 22,
                        ),
                      ),
                      Text(
                        version,
                        style: TextStyle(color: mutedColor(dctx), fontSize: 13),
                      ),
                      Text(
                        s.t('dev'),
                        style: TextStyle(color: mutedColor(dctx), fontSize: 13),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Text(s.t('aboutdesc'), style: const TextStyle(height: 1.45)),
            const SizedBox(height: 12),
            for (final f in s.t('aboutfeatures').split('\n'))
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.check_circle_outline,
                      size: 17,
                      color: connectedGreenColor(dctx),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(f, style: const TextStyle(height: 1.35)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 6),
            Container(
              decoration: glassDecoration(dctx, radius: 16),
              child: Column(
                children: [
                  linkRow(Icons.send_outlined, 'Telegram @V2rayAG', kTelegram),
                  Divider(height: 1, color: cardBorderColor(dctx)),
                  linkRow(
                    Icons.code,
                    s.t('github'),
                    'https://github.com/alireza-spec/V2rayAGVpn',
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dctx),
          child: Text(s.t('ok')),
        ),
      ],
    ),
  );
}

/// Never notifies: swapped in as a tab page's listenable while
/// that tab is hidden, so store notifies (log lines, busy pulse,
/// Psiphon 1 s ticks) cannot rebuild a hidden tab at all.
final _neverNotify = ChangeNotifier();

/// Perf: search-field debounce (~200 ms). Typing used to
/// re-filter a possibly thousand-row list and rebuild the
/// whole page on every keystroke; now the filter runs once
/// when typing pauses. The field itself is uncontrolled, so
/// characters still appear instantly.
class _Debouncer {
  Timer? _timer;
  void run(VoidCallback f) {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 200), f);
  }

  void cancel() => _timer?.cancel();
  void dispose() => _timer?.cancel();
}

/// Perf: coalesces high-frequency rebuilds (probe results).
/// First poke paints at once, later ones batch into one
/// rebuild per 150 ms.
class _RebuildThrottle {
  Timer? _timer;
  bool _pending = false;

  void poke(VoidCallback rebuild) {
    if (_timer?.isActive ?? false) {
      _pending = true;
      return;
    }
    rebuild();
    _arm(rebuild);
  }

  void _arm(VoidCallback rebuild) {
    _timer = Timer(const Duration(milliseconds: 150), () {
      if (_pending) {
        _pending = false;
        rebuild();
        _arm(rebuild);
      } else {
        _timer = null;
      }
    });
  }

  void dispose() => _timer?.cancel();
}

/// Stage 5 rebuild gate for one IndexedStack tab (or the drawer).
/// The child is built lazily on first activation, rebuilt on
/// store notifies only while [active], and rebuilt once on each
/// active<->inactive transition so the child learns it is hidden
/// (Servers/Subs swap their listenable to [_neverNotify], Home
/// freezes its stream builders, the power ticker stops). While
/// hidden and unchanged the identical cached widget is returned,
/// so the subtree (search text, scroll, expansion state) is
/// preserved untouched. TickerMode also mutes every animation
/// ticker in a hidden tab.
class _Gated extends StatefulWidget {
  const _Gated({
    required this.s,
    required this.active,
    required this.builder,
    this.eager = false,
    this.rebuildOnHide = true,
  });
  final Store s;
  final bool active;
  // Build once even while inactive (drawer: a swipe-open drag
  // must reveal real content, not the lazy placeholder).
  final bool eager;
  // False for tabs with no store listener/stream of their own
  // (Tools/Settings): hiding them needs no rebuild at all, and
  // Settings' build is the heaviest in the app.
  final bool rebuildOnHide;
  final WidgetBuilder builder;
  @override
  State<_Gated> createState() => _GatedState();
}

class _GatedState extends State<_Gated> {
  Widget? _cached;
  bool? _builtActive;
  bool _dirty = true;

  void _onStore() {
    _dirty = true;
    if (widget.active && mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.s.addListener(_onStore);
  }

  @override
  void dispose() {
    widget.s.removeListener(_onStore);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_cached == null && !widget.active && !widget.eager)
      return const SizedBox.shrink();
    if (_cached == null ||
        (widget.active && (_builtActive != true || _dirty)) ||
        (!widget.active && widget.rebuildOnHide && _builtActive != false)) {
      _cached = widget.builder(context);
      _builtActive = widget.active;
      _dirty = false;
    }
    return TickerMode(enabled: widget.active, child: _cached!);
  }
}

// ---------------------------------------------------------------- shell

class Shell extends StatefulWidget {
  const Shell(this.s, {super.key});
  final Store s;
  static bool _onboardingShown = false;
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  Store get s => widget.s;
  bool _drawerOpen = false;
  Widget? _drawerCached;

  // Stage 5: the chrome (app bar, bottom nav) rebuilds only when
  // something it actually shows changes. Log lines, the busy
  // pulse and Psiphon ticks notify the store constantly and used
  // to rebuild the whole shell plus all five tabs every time.
  late int _tab = s.tab, _via = s.connectedViaTab;
  late Phase _eng = s.engine.state.phase;
  late PsiphonPhase _psi = s.psiphon.state.phase;
  late String _lang = s.lang;

  void _onStore() {
    if (s.tab != _tab ||
        s.connectedViaTab != _via ||
        s.engine.state.phase != _eng ||
        s.psiphon.state.phase != _psi ||
        s.lang != _lang) {
      _tab = s.tab;
      _via = s.connectedViaTab;
      _eng = s.engine.state.phase;
      _psi = s.psiphon.state.phase;
      _lang = s.lang;
      if (mounted) setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    s.addListener(_onStore);
  }

  @override
  void dispose() {
    s.removeListener(_onStore);
    super.dispose();
  }

  void _maybeOnboard(BuildContext ctx) {
    if (s.onboarded ||
        Shell._onboardingShown ||
        s.myLinks.isNotEmpty ||
        s.mySubs.isNotEmpty)
      return;
    Shell._onboardingShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!ctx.mounted) return;
      showDialog<void>(
        context: ctx,
        barrierDismissible: false,
        builder: (dctx) => AlertDialog(
          icon: const Icon(Icons.rocket_launch_outlined, size: 36),
          title: Text(s.t('welcome')),
          content: Text(s.t('welcome_d')),
          actions: [
            FilledButton(
              onPressed: () {
                s.onboarded = true;
                s.save();
                Navigator.pop(dctx);
              },
              child: Text(s.t('gotit')),
            ),
          ],
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final ctx = context;
    _maybeOnboard(ctx);
    const names = ['home', 'servers', 'tools', 'settings'];
    const icons = [
      Icons.power_settings_new,
      Icons.dns_outlined,
      Icons.build_outlined,
      Icons.tune,
    ];
    return Scaffold(
      onDrawerChanged: (o) {
        if (o != _drawerOpen) setState(() => _drawerOpen = o);
      },
      appBar: AppBar(
        title: Row(
          children: [
            ClipRRect(borderRadius: BorderRadius.circular(9), child: _logo(32)),
            const SizedBox(width: 10),
            const Text(
              'V2rayAG',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: s.t('speedtest'),
            icon: Icon(
              Icons.speed,
              color:
                  (s.engine.state.phase == Phase.connected ||
                      s.psiphon.state.phase == PsiphonPhase.connected)
                  ? null
                  : mutedColor(context),
            ),
            onPressed:
                (s.engine.state.phase == Phase.connected ||
                    s.psiphon.state.phase == PsiphonPhase.connected)
                ? () => Navigator.push(
                    ctx,
                    MaterialPageRoute(
                      builder: (_) => SpeedTestPage(s, autoStart: true),
                    ),
                  )
                : null,
          ),
          IconButton(
            tooltip: s.t('favorites'),
            icon: const Icon(Icons.star_border),
            // Always open: with zero favourites the page's
            // Import action is the only way in, so an empty
            // list must not dead-end on a toast.
            onPressed: () => Navigator.push(
              ctx,
              MaterialPageRoute(builder: (_) => FavoritesPage(s)),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.article_outlined),
            tooltip: s.t('logs'),
            onPressed: () => Navigator.push(
              ctx,
              MaterialPageRoute(builder: (_) => LogsPage(s)),
            ),
          ),
          IconButton(
            icon: Icon(
              Icons.auto_awesome,
              color: Theme.of(ctx).colorScheme.primary,
            ),
            tooltip: s.t('aichat'),
            onPressed: () => Navigator.push(
              ctx,
              MaterialPageRoute(builder: (_) => AiChatPage(s)),
            ),
          ),
        ],
      ),
      drawer: Drawer(
        child: SafeArea(
          child: _Gated(
            s: s,
            active: _drawerOpen,
            eager: true,
            builder: (_) {
              // v1.0.6: the drawer status covers every path, not
              // just the core engine — Psiphon, Psiphon+V2ray
              // combo, and core modes (Smart/Auto/CDN/Personal).
              // The store notifies on Psiphon state changes, so
              // this rebuilds when the tunnel connects, while the
              // inner stream still feeds live engine values.
              final psi = s.psiphon.state;
              final psiOn =
                  psi.phase == PsiphonPhase.connected && !s.psiComboBusy;
              final combo = s.psiComboActive;
              return StreamBuilder<EngineState>(
                stream: s.engine.states,
                initialData: s.engine.state,
                builder: (_, snap) {
                  // Closed drawer: engine ticks return the
                  // cached drawer instead of rebuilding it.
                  if (!_drawerOpen && _drawerCached != null)
                    return _drawerCached!;
                  final e = snap.data!;
                  final engOn = e.phase == Phase.connected;
                  final on = combo || psiOn || engOn;
                  final busy =
                      !on &&
                      (e.phase == Phase.searching ||
                          e.phase == Phase.testing ||
                          e.phase == Phase.connecting ||
                          e.phase == Phase.switching ||
                          psi.phase == PsiphonPhase.connecting ||
                          s.psiComboBusy);
                  final accent = Theme.of(ctx).colorScheme.primary;
                  final color = on
                      ? connectedGreenColor(context)
                      : (busy ? infoColor(context) : mutedColor(context));
                  Widget item(
                    IconData ic,
                    String label,
                    VoidCallback f, {
                    int? tab,
                    Widget? trailing,
                  }) => ListTile(
                    dense: true,
                    selected: tab != null && s.tab == tab,
                    selectedTileColor: accent.withOpacity(.14),
                    leading: Icon(ic),
                    title: Text(label),
                    trailing: trailing,
                    onTap: () {
                      Navigator.pop(ctx);
                      f();
                    },
                  );
                  Widget head(String t) => Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 2),
                    child: Text(
                      t,
                      style: TextStyle(
                        fontSize: 11,
                        letterSpacing: 1.4,
                        fontWeight: FontWeight.w800,
                        color: mutedColor(context),
                      ),
                    ),
                  );
                  return _drawerCached = Column(
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              accent.withOpacity(.3),
                              Colors.transparent,
                            ],
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(14),
                                  child: _logo(52),
                                ),
                                const SizedBox(width: 12),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'V2rayAG',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w800,
                                        fontSize: 21,
                                      ),
                                    ),
                                    Text(
                                      _tr2(
                                        s,
                                        'SECURE · FAST · RELIABLE · PROXY',
                                        'امن · سریع · مطمئن · پروکسی',
                                      ),
                                      style: TextStyle(
                                        fontSize: 9,
                                        letterSpacing: s.fa ? 0 : 1,
                                      ),
                                    ),
                                    Text(
                                      _tr2(
                                        s,
                                        'Powered by HashtagAlireza',
                                        'ساخته HashtagAlireza',
                                      ),
                                      style: TextStyle(
                                        fontSize: 9,
                                        color: mutedColor(context),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(ctx).colorScheme.onSurface
                                    .withOpacity(.08),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: color.withOpacity(.6),
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    on
                                        ? Icons.verified_user_rounded
                                        : (busy
                                              ? Icons.sync
                                              : Icons.shield_outlined),
                                    color: color,
                                    size: 22,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          on
                                              ? (combo
                                                    ? s.t('drawer_combo')
                                                    : (psiOn
                                                          ? s.t('drawer_psi')
                                                          : s.t('connected')))
                                              : (busy
                                                    ? (psi.phase ==
                                                                  PsiphonPhase
                                                                      .connecting ||
                                                              s.psiComboBusy
                                                          ? psi.message
                                                          : e.message)
                                                    : s.t('notconn')),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: color,
                                            fontWeight: FontWeight.w800,
                                            fontSize: 12,
                                            letterSpacing: 1,
                                          ),
                                        ),
                                        if (on)
                                          Text(
                                            combo || engOn
                                                ? '${e.configName ?? ''}   ${fmtDur(e.traffic.durationSec)}'
                                                : '${psi.exitIp ?? ''}   ${psi.connectedAt == null ? '00:00:00' : fmtDur(DateTime.now().difference(psi.connectedAt!).inSeconds)}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 11,
                                            ),
                                          ),
                                        if (on &&
                                            ((combo || engOn)
                                                ? (e.location ?? '').isNotEmpty
                                                : (psi.location ?? '')
                                                      .isNotEmpty))
                                          Text(
                                            combo || engOn
                                                ? e.location!
                                                : psi.location!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: mutedColor(context),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                        child: SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            icon: Icon(
                              on || busy
                                  ? Icons.power_off
                                  : Icons.power_settings_new,
                            ),
                            label: Text(
                              on || busy ? s.t('disconnect') : s.t('connect'),
                            ),
                            onPressed: () {
                              Navigator.pop(ctx);
                              if (on || busy) {
                                s.disconnectAll();
                              } else {
                                s.go(0);
                                s.connect();
                              }
                            },
                          ),
                        ),
                      ),
                      Expanded(
                        child: ListView(
                          padding: EdgeInsets.zero,
                          children: [
                            head(s.t('navigate')),
                            item(
                              Icons.power_settings_new,
                              s.t('home'),
                              () => s.go(0),
                              tab: 0,
                            ),
                            item(
                              Icons.dns_outlined,
                              s.t('servers'),
                              () => s.goServers(0),
                              tab: 1,
                            ),
                            item(
                              Icons.build_outlined,
                              s.t('tools'),
                              () => s.go(2),
                              tab: 2,
                            ),
                            item(
                              Icons.tune,
                              s.t('settings'),
                              () => s.go(3),
                              tab: 3,
                            ),
                            head(s.t('shortcuts')),
                            item(
                              Icons.radar,
                              s.t('scanner'),
                              () => Navigator.push(
                                ctx,
                                MaterialPageRoute(
                                  builder: (_) => IpScannerPage(s),
                                ),
                              ),
                            ),
                            item(
                              Icons.shield_moon_outlined,
                              s.t('psisettings'),
                              () => Navigator.push(
                                ctx,
                                MaterialPageRoute(
                                  builder: (_) => PsiphonSettingsPage(s),
                                ),
                              ),
                            ),
                            item(
                              Icons.cloud_done_outlined,
                              s.t('warpsettings'),
                              () => Navigator.push(
                                ctx,
                                MaterialPageRoute(
                                  builder: (_) => WarpSettingsPage(s),
                                ),
                              ),
                            ),
                            item(
                              Icons.apps,
                              s.t('apps'),
                              () => Navigator.push(
                                ctx,
                                MaterialPageRoute(builder: (_) => AppsPage(s)),
                              ),
                            ),
                            item(
                              Icons.article_outlined,
                              s.t('logs'),
                              () => Navigator.push(
                                ctx,
                                MaterialPageRoute(builder: (_) => LogsPage(s)),
                              ),
                            ),
                            head(s.t('quick')),
                            // Quick settings: language on its own
                            // row, VPN/Proxy on the row below —
                            // never wrapped together.
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      ChoiceChip(
                                        label: const Text('English'),
                                        selected: !s.fa,
                                        onSelected: (_) {
                                          s.lang = 'en';
                                          s.save();
                                        },
                                      ),
                                      const SizedBox(width: 8),
                                      ChoiceChip(
                                        label: const Text('فارسی'),
                                        selected: s.fa,
                                        onSelected: (_) {
                                          s.lang = 'fa';
                                          s.save();
                                        },
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Row(
                                    children: [
                                      ChoiceChip(
                                        label: Text(s.t('vpnmode')),
                                        selected: s.connType == 'vpn',
                                        onSelected: (_) {
                                          s.connType = 'vpn';
                                          s.save();
                                        },
                                      ),
                                      const SizedBox(width: 8),
                                      ChoiceChip(
                                        label: Text(s.t('proxymode')),
                                        selected: s.connType == 'proxy',
                                        onSelected: (_) {
                                          s.connType = 'proxy';
                                          s.save();
                                        },
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                              child: Row(
                                children: [
                                  for (final t in Store.themes)
                                    Semantics(
                                      button: true,
                                      selected: s.theme == t,
                                      label:
                                          '${s.t('theme')}: ${s.t('theme_$t')}',
                                      child: GestureDetector(
                                        onTap: () {
                                          s.theme = t;
                                          s.save();
                                        },
                                        child: Container(
                                          margin:
                                              const EdgeInsetsDirectional.only(
                                                end: 10,
                                              ),
                                          width: 30,
                                          height: 30,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: Color(
                                              {
                                                'forest': 0xFF101C1A,
                                                'black': 0xFF000000,
                                                'graphite': 0xFF3A3D41,
                                                'midnight': 0xFF16264A,
                                                'light': 0xFFF3F6F6,
                                              }[t]!,
                                            ),
                                            border: Border.all(
                                              color: s.theme == t
                                                  ? accent
                                                  : faintTrackColor(ctx),
                                              width: s.theme == t ? 3 : 1,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            head(s.t('aboutsec')),
                            item(
                              Icons.send_outlined,
                              'Telegram @V2rayAG',
                              () async {
                                if (!await Native.openUrl(kTelegram) &&
                                    ctx.mounted)
                                  copyText(ctx, s, kTelegram);
                              },
                            ),
                            item(
                              Icons.system_update_alt,
                              s.t('update'),
                              () async {
                                final m = await s.checkUpdate();
                                if (ctx.mounted) toast(ctx, m);
                              },
                              trailing: s.updateAvailable
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 8,
                                          height: 8,
                                          decoration: const BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: Colors.red,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Text(
                                          s.latestTag,
                                          style: const TextStyle(
                                            color: Colors.red,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ],
                                    )
                                  : null,
                            ),
                            item(Icons.share_outlined, s.t('share'), () async {
                              final ok = await Native.shareText(
                                'V2rayAG  $kTelegram',
                              );
                              if (!ok && ctx.mounted) {
                                copyText(ctx, s, 'V2rayAG  $kTelegram');
                              }
                            }),
                            item(
                              Icons.info_outline,
                              s.t('about'),
                              () => showAboutDialogGlass(ctx, s),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(10),
                        child: Text(
                          'V2rayAG  $kAppVersion',
                          style: TextStyle(
                            fontSize: 11,
                            color: mutedColor(context),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
      body: Container(
        // Unified glass shell: the gradient runs vertically
        // from the exact app-bar color (scaffold base) to
        // the exact nav-bar color (colorScheme.surface,
        // the glass tint the nav uses), so top, body and
        // bottom bar are one palette with no seam and no
        // accent-blue body under a dark top. Static paint,
        // no blur: free on a 4 GB phone.
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0, .55, 1],
            colors: [
              Theme.of(ctx).scaffoldBackgroundColor,
              Color.lerp(
                Theme.of(ctx).scaffoldBackgroundColor,
                Theme.of(ctx).colorScheme.surface,
                .55,
              )!,
              Theme.of(ctx).colorScheme.surface,
            ],
          ),
        ),
        // IndexedStack preserves each tab's state (search,
        // scroll, expansion) across switches; _Gated keeps
        // hidden tabs from rebuilding on store notifies.
        child: IndexedStack(
          index: s.tab,
          children: [
            _Gated(
              s: s,
              active: s.tab == 0,
              builder: (_) => HomePage(s, active: s.tab == 0),
            ),
            _Gated(s: s, active: s.tab == 1, builder: (_) => ServersHubPage(s)),
            _Gated(
              s: s,
              active: s.tab == 2,
              rebuildOnHide: false,
              builder: (_) => ToolsPage(s),
            ),
            _Gated(
              s: s,
              active: s.tab == 3,
              rebuildOnHide: false,
              builder: (_) => SettingsPage(s),
            ),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: s.tab,
        onDestinationSelected: s.go,
        destinations: [
          for (var k = 0; k < 4; k++)
            NavigationDestination(
              icon: Stack(
                clipBehavior: Clip.none,
                children: [
                  Icon(icons[k]),
                  if (s.connectedViaTab == k &&
                      (s.engine.state.phase == Phase.connected ||
                          s.psiphon.state.phase == PsiphonPhase.connected))
                    PositionedDirectional(
                      end: -7,
                      top: -5,
                      child: Icon(
                        Icons.check_circle,
                        size: 13,
                        color: infoColor(context),
                      ),
                    ),
                ],
              ),
              label: s.t(names[k]),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- home

/// Stage 3 glass surface: translucent fill, hairline border.
/// Used on Home mode bar, speed cards, scanner rows.
/// Perf: this used to BackdropFilter-blur (sigma 14) behind
/// every card. The backdrop is the shell's smooth gradient
/// (or a list of sibling cards), so the blur was visually
/// near-identical to the plain translucent fill — but it
/// forced a full backdrop readback+blur per card per frame,
/// worst in the scanner result lists. Fill/gradient/border/
/// shadow are unchanged.
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.radius = 20,
    this.padding,
  });
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        padding: padding,
        decoration: BoxDecoration(
          color: cs.surface.withOpacity(isLightTheme(context) ? .94 : .55),
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: cardBorderColor(context)),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              cs.onSurface.withOpacity(isLightTheme(context) ? .03 : .08),
              cs.onSurface.withOpacity(isLightTheme(context) ? .0 : .02),
            ],
          ),
          boxShadow: isLightTheme(context)
              ? [
                  BoxShadow(
                    color: Colors.black.withOpacity(.10),
                    blurRadius: 12,
                    offset: const Offset(0, 3),
                  ),
                ]
              : null,
        ),
        child: child,
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage(this.s, {super.key, this.active = true});
  final Store s;
  // False while another tab is showing: engine/Psiphon stream
  // ticks then return the cached page instead of rebuilding it.
  final bool active;
  @override
  State<HomePage> createState() => _HomeState();
}

class _HomeState extends State<HomePage> {
  Store get s => widget.s;
  Widget? _cached;
  String? _cachedMode;

  Widget _cache(Widget w) {
    _cached = w;
    _cachedMode = s.mode;
    return w;
  }

  bool get _frozen =>
      !widget.active && _cached != null && _cachedMode == s.mode;

  Widget _modes(BuildContext ctx, bool locked) {
    // v10.1.13: four calm buttons — Automatic, Psiphon, WARP,
    // More. Smart and CDN Fronting live in the More sheet.
    // Personal has no button: connecting from Servers or
    // Subscriptions needs no mode selection at all, and that tab
    // carries a small blue check while connected.
    final icons = {
      'auto': Icons.bolt,
      'psiphon': Icons.shield_moon_outlined,
      'warp': Icons.cloud_done_outlined,
      'smart': Icons.auto_awesome,
      'cdn': Icons.cloud_outlined,
      'personal': Icons.person_outline,
    };
    final accent = Theme.of(ctx).colorScheme.primary;
    void pick(String m) {
      // User explicitly picking a mode is the only thing
      // that replaces the remembered last connection.
      s.mode = m;
      s.single = null;
      s.activeSub = null;
      s.connectedViaTab = -1;
      s.save();
    }

    Widget btn(
      String m,
      String label,
      IconData icon,
      bool selected,
      VoidCallback? onTap,
    ) => Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        enabled: !locked,
        label: label,
        onTap: locked ? null : onTap,
        child: ExcludeSemantics(
          child: GestureDetector(
            onTap: locked ? null : onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 250),
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: selected ? accent.withOpacity(.2) : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: selected ? accent : Colors.transparent,
                ),
              ),
              child: Column(
                children: [
                  Icon(
                    icon,
                    size: 20,
                    color: selected ? accent : mutedColor(context),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: selected ? accent : mutedColor(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final moreSelected =
        s.mode == 'smart' || s.mode == 'cdn' || s.mode == 'personal';
    return GlassCard(
      radius: 18,
      padding: const EdgeInsets.all(4),
      child: Row(
        children: [
          btn(
            'auto',
            s.t('auto'),
            icons['auto']!,
            s.mode == 'auto',
            () => pick('auto'),
          ),
          btn(
            'psiphon',
            s.t('psiphon'),
            icons['psiphon']!,
            s.mode == 'psiphon',
            () => pick('psiphon'),
          ),
          btn(
            'warp',
            s.t('warp'),
            icons['warp']!,
            s.mode == 'warp',
            () => pick('warp'),
          ),
          btn(
            'more',
            moreSelected ? s.t(s.mode) : s.t('more'),
            Icons.expand_more,
            moreSelected,
            () {
              showModalBottomSheet<void>(
                context: ctx,
                showDragHandle: true,
                builder: (sheetCtx) => SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final m in [
                          'smart',
                          'cdn',
                          if (s.mode == 'personal') 'personal',
                        ])
                          ListTile(
                            leading: Icon(
                              icons[m],
                              color: s.mode == m ? accent : mutedColor(context),
                            ),
                            title: Text(
                              s.t(m),
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: s.mode == m ? accent : null,
                              ),
                            ),
                            subtitle: Text(s.t('${m}_d')),
                            trailing: s.mode == m
                                ? Icon(Icons.check_circle, color: accent)
                                : null,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                            tileColor: s.mode == m
                                ? accent.withOpacity(.12)
                                : null,
                            onTap: () {
                              pick(m);
                              Navigator.pop(sheetCtx);
                            },
                          ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _steps(int step, Color color) {
    const names = ['step1', 'step2', 'step3', 'step4'];
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < 4; i++) ...[
            Column(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 300),
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i <= step ? color : faintTrackColor(context),
                    boxShadow: i == step
                        ? [
                            BoxShadow(
                              color: color.withOpacity(.6),
                              blurRadius: 10,
                            ),
                          ]
                        : null,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  s.t(names[i]),
                  style: TextStyle(
                    fontSize: 11,
                    color: i <= step ? color : mutedColor(context),
                  ),
                ),
              ],
            ),
            if (i < 3)
              Container(
                width: 28,
                height: 2,
                margin: const EdgeInsets.only(bottom: 16, left: 6, right: 6),
                color: i < step ? color : faintTrackColor(context),
              ),
          ],
        ],
      ),
    );
  }

  Widget _speed(
    BuildContext ctx,
    IconData ic,
    Color c,
    String label,
    String speed,
    String total,
  ) => Expanded(
    child: GlassCard(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(ic, color: c, size: 18),
                const SizedBox(width: 6),
                Text(label, style: TextStyle(color: mutedColor(context))),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              speed,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            Text(
              total,
              style: TextStyle(color: mutedColor(context), fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) =>
      s.mode == 'psiphon' ? _buildPsiphon(context) : _buildEngine(context);

  Widget _buildEngine(BuildContext context) => StreamBuilder<EngineState>(
    stream: s.engine.states,
    initialData: s.engine.state,
    builder: (ctx, snap) {
      if (_frozen) return _cached!;
      final e = snap.data!;
      final on = e.phase == Phase.connected;
      final busy =
          e.phase == Phase.searching ||
          e.phase == Phase.testing ||
          e.phase == Phase.connecting ||
          e.phase == Phase.switching;
      final st = on ? 2 : (busy ? 1 : 0);
      final color = on
          ? connectedGreenColor(context)
          : (busy ? infoColor(context) : Theme.of(ctx).colorScheme.primary);
      final sub = e.sub;
      final grey = TextStyle(color: mutedColor(context), fontSize: 13);
      final label = on
          ? s.t('connected')
          : (busy ? e.message.toUpperCase() : s.t('notconn'));
      return _cache(
        ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            _modes(ctx, on || busy),
            const SizedBox(height: 10),
            Text(s.t('${s.mode}_d'), textAlign: TextAlign.center, style: grey),
            if (s.mode == 'cdn')
              Text(
                s.cdnUsingProviderFallback
                    ? '${s.t('cdnfromproviders')}: ${s.cdnCandidateCount}'
                    : (s.cdnLinks.isNotEmpty
                          ? '${s.t('cdnconfigs')}: ${s.cdnLinks.length}'
                          : '${s.t('pool')}: ${s.pool.length}'),
                textAlign: TextAlign.center,
                style: grey.copyWith(fontSize: 12),
              ),
            if (s.mode == 'cdn')
              Center(
                child: TextButton.icon(
                  icon: const Icon(Icons.settings_outlined, size: 16),
                  label: Text(
                    s.t('cdnsetup'),
                    style: const TextStyle(fontSize: 12),
                  ),
                  onPressed: on || busy
                      ? null
                      : () => Navigator.push(
                          ctx,
                          MaterialPageRoute(builder: (_) => CdnPage(s)),
                        ),
                ),
              ),
            // v10.1.2: the providers box belongs to Automatic
            // only. Smart tries providers, then CDN, then
            // Psiphon on its own — its card must not carry the
            // providers panel, its ticks or its refresh buttons.
            if (s.mode == 'auto') ProvidersPanel(s: s, locked: on || busy),
            Center(
              child: PowerButton(
                color: color,
                state: st,
                active: widget.active,
                label: on || busy ? s.t('disconnect') : s.t('connect'),
                countryCode: e.countryCode,
                centerLetter: s.mode == 'warp' ? 'W' : null,
                onTap: () {
                  if (on || busy) {
                    s.disconnectAll();
                  } else if (s.mode == 'personal' &&
                      s.mySubs.isEmpty &&
                      s.personalLinks.isEmpty &&
                      s.single == null) {
                    toast(ctx, s.t('addfirst'));
                  } else {
                    s.connect();
                  }
                },
              ),
            ),
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: color,
                fontWeight: FontWeight.w800,
                letterSpacing: 2,
                fontSize: 15,
              ),
            ),
            if (s.wildRunning) _wildOnLabel(ctx, s),
            if (busy) _steps(e.step, color),
            if (e.phase == Phase.failed)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  e.message,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: dangerColor(context)),
                ),
              ),
            if (s.mode == 'personal' &&
                s.activeSub != null &&
                e.phase == Phase.failed)
              TryNextSubButton(s: s, current: s.activeSub!),
            if (busy)
              Center(
                child: TextButton(
                  onPressed: s.disconnectAll,
                  child: Text(s.t('cancel')),
                ),
              ),
            if (on) ...[
              const SizedBox(height: 6),
              Text(
                fmtDur(e.traffic.durationSec),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 38,
                  fontWeight: FontWeight.w300,
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  _speed(
                    ctx,
                    Icons.arrow_downward_rounded,
                    connectedGreenColor(ctx),
                    s.t('down'),
                    '${fmtBytes(e.traffic.downSpeed)}/s',
                    fmtBytes(e.traffic.downTotal),
                  ),
                  _speed(
                    ctx,
                    Icons.arrow_upward_rounded,
                    const Color(0xFF5AA2FF),
                    s.t('up'),
                    '${fmtBytes(e.traffic.upSpeed)}/s',
                    fmtBytes(e.traffic.upTotal),
                  ),
                ],
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    children: [
                      infoRow(s.t('server'), e.configName ?? '-'),
                      // Exit IP (measured through the tunnel)
                      // and Server IP (the server host resolved,
                      // ingress) are separate rows: one row used
                      // to flip its label between the two and
                      // showed blank whenever the exit lookup
                      // had not landed.
                      infoRowW(
                        s.t('ip'),
                        geoValue(loading: e.geoLoading, value: e.exitIp),
                      ),
                      infoRow(s.t('serverip'), e.serverIp ?? '-'),
                      infoRowW(
                        s.t('loc'),
                        geoValue(
                          loading: e.geoLoading,
                          value: (e.location ?? '').isEmpty ? null : e.location,
                        ),
                      ),
                      if (e.countryCode != null &&
                          _claimedCc(e.configName) != null &&
                          _claimedCc(e.configName) != e.countryCode)
                        infoRow(
                          '',
                          '${flagOf(_claimedCc(e.configName)!)} ${s.t('locmismatch')}',
                        ),
                      infoRow(
                        s.t('ping'),
                        e.delayMs == null ? '-' : '${e.delayMs} ms',
                      ),
                      if (s.connType == 'vpn')
                        infoRow(
                          s.t('tun'),
                          e.tunOk ? s.t('active') : s.t('missing'),
                        ),
                      if (e.proxyInfo != null)
                        infoRow(s.t('proxyinfo'), e.proxyInfo!),
                    ],
                  ),
                ),
              ),
              // v10.1.9: three equal buttons under the card; the
              // favourite star used to sit on the card corner,
              // overlapping the server row, so it is a button now.
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.speed, size: 18),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(s.t('speedtest')),
                      ),
                      onPressed: () => Navigator.push(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) => SpeedTestPage(s, autoStart: true),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.copy, size: 18),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(s.t('copyaddr')),
                      ),
                      onPressed: e.exitIp == null || e.exitIp!.isEmpty
                          ? null
                          : () => copyText(ctx, s, e.exitIp!),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: Icon(
                        s.curLink != null && s.isFavorite(s.curLink!)
                            ? Icons.star
                            : Icons.star_border,
                        size: 18,
                      ),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          s.curLink != null && s.isFavorite(s.curLink!)
                              ? s.t('faved')
                              : s.t('addfav'),
                        ),
                      ),
                      onPressed: s.curLink == null
                          ? null
                          : () => s.toggleFavorite(s.curLink!),
                    ),
                  ),
                ],
              ),
              if (s.speedResult.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    s.speedResult,
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
              // v10.1.12: usage box for the connected config's own
              // subscription (total / remaining / expiry, refreshed
              // live by the engine). Shown when the panel reports
              // real usage, for V2rayAG Exclusive even if a panel
              // stops reporting, and for personal subs as before;
              // hidden for aggregator providers that never report.
              if (sub != null &&
                  sub.url.isNotEmpty &&
                  (sub.known ||
                      e.providerName == null ||
                      e.providerName == 'V2rayAG Exclusive'))
                SubCard(s, sub),
              Center(
                child: FilledButton.tonal(
                  onPressed: s.disconnectAll,
                  child: Text(s.t('disconnect')),
                ),
              ),
            ],
          ],
        ),
      );
    },
  );

  Widget _buildPsiphon(BuildContext context) => StreamBuilder<PsiphonState>(
    stream: s.psiphon.states,
    initialData: s.psiphon.state,
    builder: (ctx, snap) {
      if (_frozen) return _cached!;
      final e = snap.data!;
      final on = e.phase == PsiphonPhase.connected && !s.psiComboBusy;
      final busy = e.phase == PsiphonPhase.connecting || s.psiComboBusy;
      final st = on ? 2 : (busy ? 1 : 0);
      final color = on
          ? connectedGreenColor(context)
          : (busy ? infoColor(context) : Theme.of(ctx).colorScheme.primary);
      final grey = TextStyle(color: mutedColor(context), fontSize: 13);
      final label = on
          ? s.t('connected')
          : (busy
                ? (s.psiComboBusy ? s.t('connecting') : e.message.toUpperCase())
                : s.t('notconn'));
      final flag = flagOf(e.region);
      final locShown = (e.location ?? '').isEmpty
          ? '-'
          : (flag.isEmpty ? e.location! : '$flag ${e.location!}');
      return _cache(
        ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            _modes(ctx, on || busy),
            // v45: the Psiphon page stays uncluttered: every explanation
            // lives behind this info button, on this page only.
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: IconButton(
                icon: const Icon(Icons.info_outline),
                tooltip: s.t('psiphon'),
                onPressed: () => showPsiphonInfo(ctx, s),
              ),
            ),
            if (s.psiphonVpnActive)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  s.t('psivpn_on'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: successColor(context),
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              ),
            if (s.psiComboActive)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  s.t('psi_combo_on'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: successColor(context),
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              ),
            if (s.psiphonVpnError.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 4, left: 16, right: 16),
                child: Text(
                  s.psiphonVpnError,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: dangerColor(context), fontSize: 12),
                ),
              ),
            Center(
              child: PowerButton(
                color: color,
                state: st,
                active: widget.active,
                label: on || busy ? s.t('disconnect') : s.t('connect'),
                countryCode: e.region,
                centerLetter: 'P',
                onTap: () {
                  if (on || busy) {
                    // Must go through disconnectAll: in whole-device mode
                    // the plugin core (VPN layer) has to stop too, not
                    // just the Psiphon tunnel.
                    s.disconnectAll();
                  } else {
                    s.connect();
                  }
                },
              ),
            ),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 300),
              child: Text(
                label,
                key: ValueKey(label),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: color,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 2,
                  fontSize: 15,
                ),
              ),
            ),
            if (s.wildRunning) _wildOnLabel(ctx, s),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${s.t('psi_attempts_total')}: #${s.psiphonAttempts}',
                textAlign: TextAlign.center,
                style: TextStyle(color: mutedColor(context), fontSize: 13),
              ),
            ),
            if (e.phase == PsiphonPhase.needsConfig ||
                e.phase == PsiphonPhase.failed)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  e.message,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: dangerColor(context)),
                ),
              ),
            if (busy) ...[
              Center(
                child: TextButton(
                  onPressed: s.disconnectAll,
                  child: Text(s.t('cancel')),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Text(
                  s.t('psiphon_hint'),
                  textAlign: TextAlign.center,
                  style: grey,
                ),
              ),
              Center(
                child: TextButton(
                  onPressed: () => Navigator.push(
                    ctx,
                    MaterialPageRoute(builder: (_) => LogsPage(s)),
                  ),
                  child: Text(s.t('logs')),
                ),
              ),
              Center(
                child: TextButton(
                  onPressed: () => Navigator.push(
                    ctx,
                    MaterialPageRoute(builder: (_) => PsiphonSettingsPage(s)),
                  ),
                  child: Text(s.t('psisettings')),
                ),
              ),
            ],
            if (e.phase == PsiphonPhase.failed)
              Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => s.connect(),
                      child: Text(s.t('retry')),
                    ),
                    TextButton(
                      onPressed: () => Navigator.push(
                        ctx,
                        MaterialPageRoute(builder: (_) => LogsPage(s)),
                      ),
                      child: Text(s.t('logs')),
                    ),
                  ],
                ),
              ),
            if (on) ...[
              const SizedBox(height: 6),
              Text(
                e.connectedAt == null
                    ? '00:00:00'
                    : fmtDur(
                        DateTime.now().difference(e.connectedAt!).inSeconds,
                      ),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 38,
                  fontWeight: FontWeight.w300,
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: 10),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    children: [
                      infoRow(s.t('conntype'), s.t('psiphon')),
                      infoRowW(
                        s.t('ip'),
                        geoValue(loading: e.geoLoading, value: e.exitIp),
                      ),
                      infoRowW(
                        s.t('loc'),
                        geoValue(
                          loading: e.geoLoading,
                          value: (e.location ?? '').isEmpty ? null : locShown,
                        ),
                      ),
                      infoRow(
                        s.t('ping'),
                        e.pingMs == null ? '-' : '${e.pingMs} ms',
                      ),
                      infoRow(s.t('down'), '${fmtBytes(e.downSpeed)}/s'),
                      infoRow(s.t('up'), '${fmtBytes(e.upSpeed)}/s'),
                      infoRow(
                        s.t('total'),
                        '${fmtBytes(e.downTotal + e.upTotal)}',
                      ),
                      infoRow(
                        s.t('proxyinfo'),
                        'HTTP 127.0.0.1:${e.httpPort ?? '-'}  SOCKS5 127.0.0.1:${e.socksPort ?? '-'}',
                      ),
                    ],
                  ),
                ),
              ),
              // v45: the ping note and the proxy warning moved into the
              // info dialog; the page keeps only status and controls.
              // v36: Psiphon is a local proxy, so Telegram and other apps need
              // its proxy address entered in their own proxy settings. Show
              // the live addresses with copy buttons instead of leaving the
              // user to guess them from the info card.
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t('psi_proxy_use'),
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 8),
                      infoRow('SOCKS5', '127.0.0.1:${e.socksPort ?? '-'}'),
                      infoRow('HTTP', '127.0.0.1:${e.httpPort ?? '-'}'),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.copy, size: 16),
                        label: Text(s.t('psi_proxy_copy')),
                        onPressed: () => copyText(
                          ctx,
                          s,
                          'SOCKS5 127.0.0.1:${e.socksPort ?? ''}',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.speed),
                    label: Text(s.t('speedtest')),
                    onPressed: () => Navigator.push(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => SpeedTestPage(s, autoStart: true),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.copy, size: 18),
                    label: Text(s.t('copyaddr')),
                    onPressed: e.exitIp == null || e.exitIp!.isEmpty
                        ? null
                        : () => copyText(ctx, s, e.exitIp!),
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    },
  );
}

String? _claimedCcCacheName;
String? _claimedCcCacheValue;

/// claimedCcOf memoized on the config name: Home rebuilds on
/// every engine tick with the same name.
String? _claimedCc(String? name) {
  if (name == _claimedCcCacheName) return _claimedCcCacheValue;
  _claimedCcCacheName = name;
  return _claimedCcCacheValue = claimedCcOf(name ?? '');
}

/// Flag emoji for a 2-letter ISO country code, '' when unknown.
String flagOf(String? cc) {
  if (cc == null || cc.length != 2) return '';
  // Iran is always Lion and Sun (شیر و خورشید), never the
  // current-flag emoji.
  if (cc.toUpperCase() == 'IR') return '🦁☀️';
  final up = cc.toUpperCase();
  if (!_ccRe.hasMatch(up)) return '';
  return String.fromCharCodes(up.runes.map((c) => 0x1F1E6 + c - 65));
}

/// v45: Psiphon egress countries offered in settings, in English
/// alphabetical order. The codes are what Psiphon's EgressRegion takes.

/// v45: every Psiphon explanation lives here, behind the info button
/// on the Psiphon page only, so the page itself stays uncluttered.
void showPsiphonInfo(BuildContext ctx, Store s) {
  showDialog(
    context: ctx,
    builder: (_) => AlertDialog(
      title: Text(s.t('psiphon')),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(s.t('psiphon_d')),
            const SizedBox(height: 12),
            Text(s.t('psivpn_h')),
            const SizedBox(height: 12),
            Text(s.t('psi_proxy_warn')),
            const SizedBox(height: 12),
            Text(s.t('psi_proxy_how')),
            const SizedBox(height: 12),
            Text(s.t('ping_h')),
            const SizedBox(height: 12),
            Text(s.t('psiphon_hint')),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(s.t('close')),
        ),
      ],
    ),
  );
}

class ProvidersPanel extends StatefulWidget {
  const ProvidersPanel({super.key, required this.s, required this.locked});
  final Store s;
  final bool locked;
  @override
  State<ProvidersPanel> createState() => _ProvidersPanelState();
}

class _ProvidersPanelState extends State<ProvidersPanel> {
  Store get s => widget.s;
  bool get locked => widget.locked;
  // Perf: AnimatedCrossFade builds both children, so the
  // collapsed panel used to construct every provider row on
  // every Home rebuild (engine/Psiphon ticks). Rows are only
  // built once the panel has been opened; after that the
  // crossfade behaves exactly as before.
  bool _everOpened = false;

  String _ago(DateTime? d, String never) {
    if (d == null) return never;
    final m = DateTime.now().difference(d).inMinutes;
    if (m < 1) return 'now';
    if (m < 60) return '${m}m';
    if (m < 1440) return '${m ~/ 60}h';
    return '${m ~/ 1440}d';
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final open = s.providersExpanded;
    if (open) _everOpened = true;
    final onCount = s.providerOrder
        .where((id) => s.providerEnabled[id] == true)
        .length;
    return Container(
      margin: const EdgeInsets.only(top: 14),
      padding: EdgeInsets.symmetric(horizontal: 14, vertical: open ? 14 : 4),
      decoration: BoxDecoration(
        border: Border.all(
          color: Theme.of(context).colorScheme.onSurface.withOpacity(.12),
        ),
        borderRadius: BorderRadius.circular(18),
        color: Theme.of(context).cardColor,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              s.providersExpanded = !s.providersExpanded;
              s.save();
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.t('providers'),
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                        Text(
                          '$onCount/${s.providerOrder.length} ${s.t('enabledcount')}',
                          style: TextStyle(
                            color: mutedColor(context),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  AnimatedRotation(
                    turns: open ? .5 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: const Icon(Icons.keyboard_arrow_down),
                  ),
                ],
              ),
            ),
          ),
          AnimatedCrossFade(
            duration: const Duration(milliseconds: 200),
            crossFadeState: open
                ? CrossFadeState.showSecond
                : CrossFadeState.showFirst,
            firstChild: const SizedBox(width: double.infinity),
            secondChild: !_everOpened
                ? const SizedBox(width: double.infinity)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 2),
                      Text(
                        s.t('providers_h'),
                        style: TextStyle(
                          color: mutedColor(context),
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        children: [
                          TextButton.icon(
                            onPressed: locked
                                ? null
                                : () => s.refreshEnabledProviders(force: true),
                            icon: const Icon(Icons.refresh, size: 16),
                            label: Text(
                              s.t('updateselected'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: locked
                                ? null
                                : () => s.refreshAllProviders(force: true),
                            icon: const Icon(
                              Icons.cloud_sync_outlined,
                              size: 16,
                            ),
                            label: Text(
                              s.t('updateall'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: locked
                                ? null
                                : () => s.selectAllProviders(
                                    !(s.providerOrder.isNotEmpty &&
                                        s.providerOrder.every(
                                          (id) => s.providerEnabled[id] == true,
                                        )),
                                  ),
                            icon: const Icon(Icons.select_all, size: 16),
                            label: Text(
                              (s.providerOrder.isNotEmpty &&
                                      s.providerOrder.every(
                                        (id) => s.providerEnabled[id] == true,
                                      ))
                                  ? s.t('deselectall')
                                  : s.t('selectall'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                      for (var i = 0; i < s.providerOrder.length; i++)
                        _row(context, accent, i),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, Color accent, int i) {
    final id = s.providerOrder[i];
    final p = s.providerById(id);
    final on = s.providerEnabled[id] == true;
    final count = s.providerConfigCount(id);
    final busy = s.providerStatus[id] == 'loading';
    final updated = (p.id == 'unlimited' && s.unlimitedEmbedded.isNotEmpty)
        ? 'Embedded'
        : (p.id == 'fast'
              ? (s.providerLastRefresh['fast'] == null
                    ? s.t('noneyet')
                    : _ago(
                        DateTime.fromMillisecondsSinceEpoch(
                          s.providerLastRefresh['fast']! * 1000,
                        ),
                        s.t('noneyet'),
                      ))
              : _ago(s.providerLastUpdated(id), s.t('noneyet')));
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: on ? accent.withOpacity(.08) : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: on
              ? accent.withOpacity(.4)
              : Theme.of(context).colorScheme.onSurface.withOpacity(.12),
        ),
      ),
      child: Row(
        children: [
          Checkbox(
            value: on,
            onChanged: locked ? null : (_) => s.toggleProvider(id),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${i + 1}. ${p.name}',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                Text(
                  '$count ${s.t('configs')}   ·   ${s.t('lastupdate')} $updated${p.id == 'fast' ? '   ·   ${s.t('fastlimit')}' : ''}',
                  style: TextStyle(color: mutedColor(context), fontSize: 11),
                ),
              ],
            ),
          ),
          if (busy)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              tooltip: s.t('refresh'),
              icon: const Icon(Icons.refresh, size: 18),
              onPressed: locked
                  ? null
                  : () => s.refreshProvider(p, force: true),
            ),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            tooltip: _tr2(s, 'Move up', 'بالا ببر'),
            icon: const Icon(Icons.keyboard_arrow_up, size: 20),
            onPressed: locked || i == 0 ? null : () => s.moveProvider(i, i - 1),
          ),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            tooltip: _tr2(s, 'Move down', 'پایین ببر'),
            icon: const Icon(Icons.keyboard_arrow_down, size: 20),
            onPressed: locked || i == s.providerOrder.length - 1
                ? null
                : () => s.moveProvider(i, i + 1),
          ),
        ],
      ),
    );
  }
}

class SpeedTestRow extends StatefulWidget {
  const SpeedTestRow({super.key, required this.run, required this.label});
  final Future<String> Function() run;
  final String label;
  @override
  State<SpeedTestRow> createState() => _SpeedTestRowState();
}

class _SpeedTestRowState extends State<SpeedTestRow> {
  bool busy = false;
  String result = '';

  @override
  Widget build(BuildContext context) => Row(
    children: [
      OutlinedButton.icon(
        icon: const Icon(Icons.speed),
        label: Text(busy ? '...' : widget.label),
        onPressed: busy
            ? null
            : () async {
                setState(() => busy = true);
                try {
                  final r = await widget.run();
                  if (mounted) setState(() => result = r);
                } finally {
                  if (mounted) setState(() => busy = false);
                }
              },
      ),
      const SizedBox(width: 12),
      Text(result, style: const TextStyle(fontWeight: FontWeight.w800)),
    ],
  );
}

class PsiphonSetupPage extends StatefulWidget {
  const PsiphonSetupPage(this.s, {super.key});
  final Store s;
  @override
  State<PsiphonSetupPage> createState() => _PsiSetupState();
}

class _PsiSetupState extends State<PsiphonSetupPage> {
  // v46: no Sponsor/Channel fields any more; the tunnel always uses
  // the built-in public bootstrap (or the PSIPHON_JSON build secret).
  late String mode = widget.s.psiMode;
  late String country = widget.s.psiCountry;
  late final comboLinks = TextEditingController(text: widget.s.psiComboLinks);
  late bool comboUseApp = widget.s.psiComboUseApp;
  late bool proxyCustom = widget.s.psiProxyCustom;
  late final proxyIp = TextEditingController(text: widget.s.psiProxyIp);
  late final proxyPort = TextEditingController(text: widget.s.psiProxyPort);
  late bool inproxy = widget.s.psiInproxy;
  late int inproxyClients = widget.s.psiInproxyMaxClients;
  late int inproxyMbps = widget.s.psiInproxyMbps;

  void _applyForm(Store s) {
    s.psiMode = mode;
    s.psiCountry = country;
    s.psiComboLinks = comboLinks.text;
    s.psiComboUseApp = comboUseApp;
    s.psiProxyCustom = proxyCustom;
    s.psiProxyIp = proxyIp.text.trim();
    s.psiProxyPort = proxyPort.text.trim();
    s.setInproxy(
      enabled: inproxy,
      maxClients: inproxyClients,
      mbps: inproxyMbps,
    );
    s.save();
  }

  String _familyLabel(Store s, String id) => switch (id) {
    'direct' => _tr2(s, 'Direct', 'مستقیم'),
    'inproxy' => _tr2(s, 'Volunteer relay', 'رله داوطلبانه'),
    'meek' => _tr2(s, 'Fronted', 'فرانت‌شده'),
    _ => _tr2(s, 'All protocols', 'همه پروتکل‌ها'),
  };

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    InputDecoration d(String l) =>
        InputDecoration(labelText: l, border: const OutlineInputBorder());
    return Scaffold(
      appBar: AppBar(title: Text(s.t('psisetup'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(s.t('psisetup_h')),
            ),
          ),
          const SizedBox(height: 14),
          // Section 1: mode. The combo box and the custom-proxy fields
          // only appear when their own option is selected, never before.
          Card(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(
                      s.t('psi_mode'),
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                  RadioListTile<String>(
                    title: Text(s.t('psi_mode_vpn')),
                    subtitle: Text(s.t('psivpn_h')),
                    value: 'vpn',
                    groupValue: mode,
                    onChanged: (v) {
                      if (v != null) setState(() => mode = v);
                    },
                  ),
                  RadioListTile<String>(
                    title: Text(s.t('psi_mode_proxy')),
                    subtitle: Text(s.t('psi_mode_proxy_h')),
                    value: 'proxy',
                    groupValue: mode,
                    onChanged: (v) {
                      if (v != null) setState(() => mode = v);
                    },
                  ),
                  RadioListTile<String>(
                    title: Text(s.t('psi_mode_combo')),
                    subtitle: Text(s.t('psi_combo_h')),
                    value: 'combo',
                    groupValue: mode,
                    onChanged: (v) {
                      if (v != null) setState(() => mode = v);
                    },
                  ),
                  if (mode == 'proxy') ...[
                    const Divider(),
                    RadioListTile<bool>(
                      title: Text(s.t('psi_proxy_local')),
                      value: false,
                      groupValue: proxyCustom,
                      onChanged: (v) {
                        if (v != null) setState(() => proxyCustom = v);
                      },
                    ),
                    RadioListTile<bool>(
                      title: Text(s.t('psi_proxy_custom')),
                      subtitle: Text(s.t('psi_proxy_custom_h')),
                      value: true,
                      groupValue: proxyCustom,
                      onChanged: (v) {
                        if (v != null) setState(() => proxyCustom = v);
                      },
                    ),
                    if (proxyCustom) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                        child: TextField(
                          controller: proxyIp,
                          decoration: d(s.t('psi_proxy_ip')),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: TextField(
                          controller: proxyPort,
                          decoration: d(s.t('psi_proxy_port')),
                          keyboardType: TextInputType.number,
                        ),
                      ),
                    ],
                  ],
                  if (mode == 'combo') ...[
                    const Divider(),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                      child: TextField(
                        controller: comboLinks,
                        decoration: d(s.t('psi_combo_links')),
                        minLines: 4,
                        maxLines: 10,
                        enabled: !comboUseApp,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                      child: Text(
                        s.t('psi_combo_links_h'),
                        style: TextStyle(
                          color: mutedColor(context),
                          fontSize: 12,
                        ),
                      ),
                    ),
                    CheckboxListTile(
                      title: Text(s.t('psi_combo_useapp')),
                      subtitle: Text(s.t('psi_combo_useapp_h')),
                      value: comboUseApp,
                      onChanged: (v) {
                        if (v != null) setState(() => comboUseApp = v);
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          // Section 2: egress country (v45). '' = all regions (default);
          // a code makes Psiphon only try servers in that country.
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.t('psi_country'),
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  DropdownButton<String>(
                    value:
                        (country.isEmpty || psiCountries.containsKey(country))
                        ? country
                        : '',
                    isExpanded: true,
                    items: [
                      DropdownMenuItem(
                        value: '',
                        child: Row(
                          children: [
                            const Icon(Icons.public, size: 20),
                            const SizedBox(width: 10),
                            Text(s.t('all_regions')),
                          ],
                        ),
                      ),
                      for (final code
                          in (livePsiRegions.isEmpty
                              ? psiCountries.keys.toList()
                              : livePsiRegions
                                    .where(psiCountries.containsKey)
                                    .toList()))
                        DropdownMenuItem(
                          value: code,
                          child: Row(
                            children: [
                              FlagChip(code),
                              const SizedBox(width: 10),
                              Text(psiCountries[code]!),
                            ],
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => country = v);
                    },
                  ),
                  const SizedBox(height: 8),
                  Text(
                    s.t('psi_country_h'),
                    style: TextStyle(color: mutedColor(context), fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          // Wild mode: systematic protocol-family x region sweep.
          Container(
            decoration: glassDecoration(context),
            padding: const EdgeInsets.all(16),
            child: ListenableBuilder(
              listenable: s,
              builder: (ctx, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.pets_outlined),
                      const SizedBox(width: 10),
                      Text(
                        _tr2(s, 'Wild mode', 'حالت وحشی'),
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 16,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _tr2(
                      s,
                      'Sweeps protocol families (direct, volunteer relay, fronted, all) across egress regions, one combination at a time, up to 60 seconds each. The first combination that carries real traffic wins and is remembered for next time. Your country pick above is honoured first.',
                      'خانواده‌های پروتکل (مستقیم، رله داوطلبانه، فرانت‌شده، همه) را روی منطقه‌های خروجی یکی‌یکی امتحان می‌کند، هر ترکیب تا ۶۰ ثانیه. اولین ترکیبی که واقعاً ترافیک بدهد برنده است و برای دفعه بعد یادش می‌ماند. کشوری که بالا انتخاب کردی اول رعایت می‌شود.',
                    ),
                    style: TextStyle(color: mutedColor(context), fontSize: 12),
                  ),
                  if (s.psiWildFamily.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      '${_tr2(s, 'Last winner', 'برنده قبلی')}: ${_familyLabel(s, s.psiWildFamily)} · ${s.psiWildRegion.isEmpty ? _tr2(s, 'all regions', 'همه منطقه‌ها') : s.psiWildRegion}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                  if (s.wildRunning || s.wildStatus.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        if (s.wildRunning)
                          const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        if (s.wildRunning) const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            s.wildStatus,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  for (final r in s.wildResults)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Row(
                        children: [
                          Icon(
                            r.ok ? Icons.check_circle : Icons.cancel_outlined,
                            size: 16,
                            color: r.ok
                                ? connectedGreenColor(context)
                                : dangerColor(context),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${_familyLabel(s, r.familyId)} · ${r.region.isEmpty ? _tr2(s, 'all regions', 'همه منطقه‌ها') : r.region}${r.note.isEmpty ? '' : ' · ${r.note}'}',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          Text(
                            '${(r.ms / 1000).toStringAsFixed(0)}s',
                            style: TextStyle(
                              color: mutedColor(context),
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        icon: const Icon(Icons.pets, size: 18),
                        label: Text(_tr2(s, 'Start Wild', 'شروع وحشی')),
                        onPressed: s.wildRunning
                            ? null
                            : () {
                                _applyForm(s);
                                startWildToHome(ctx, s);
                              },
                      ),
                      if (s.wildRunning)
                        OutlinedButton.icon(
                          icon: const Icon(
                            Icons.stop_circle_outlined,
                            size: 18,
                          ),
                          label: Text(s.t('stop')),
                          onPressed: s.stopWild,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          // Volunteer inproxy relay (Conduit-style), off by default.
          Container(
            decoration: glassDecoration(context),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.volunteer_activism_outlined),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _tr2(
                          s,
                          'Volunteer relay (help others connect)',
                          'رله داوطلبانه (کمک به وصل شدن بقیه)',
                        ),
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 16,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  _tr2(
                    s,
                    'While Psiphon runs, this phone also relays traffic for censored users elsewhere, using your bandwidth and IP, within the caps below. Identity is ephemeral (new each start). Whether the network accepts this phone as a relay depends on the broker; the activity line below is the real proof, never the toggle alone. Takes effect on the next connect.',
                    'وقتی سایفون روشن است، این گوشی با پهنای باند و آی‌پی تو و در سقف‌های پایین، ترافیک کاربرهای سانسورشده جاهای دیگر را هم رد می‌کند. هویت موقتی است (هر شروع تازه). اینکه شبکه این گوشی را به‌عنوان رله قبول کند دست بروکر است؛ خط فعالیت پایین مدرک واقعی است، نه خود کلید. از اتصال بعدی اعمال می‌شود.',
                  ),
                  style: TextStyle(color: mutedColor(context), fontSize: 12),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_tr2(s, 'Relay for others', 'رله برای بقیه')),
                  value: inproxy,
                  onChanged: (v) => setState(() => inproxy = v),
                ),
                if (inproxy) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(_tr2(s, 'Max clients', 'حداکثر کاربر')),
                      ),
                      DropdownButton<int>(
                        value: inproxyClients,
                        items: [
                          for (final n in [5, 10, 20, 50])
                            DropdownMenuItem(value: n, child: Text('$n')),
                        ],
                        onChanged: (v) {
                          if (v != null) setState(() => inproxyClients = v);
                        },
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Text(_tr2(s, 'Bandwidth cap', 'سقف پهنای باند')),
                      ),
                      DropdownButton<int>(
                        value: inproxyMbps,
                        items: [
                          for (final n in [1, 2, 5, 10, 20])
                            DropdownMenuItem(value: n, child: Text('$n Mbps')),
                        ],
                        onChanged: (v) {
                          if (v != null) setState(() => inproxyMbps = v);
                        },
                      ),
                    ],
                  ),
                ],
                ListenableBuilder(
                  listenable: s,
                  builder: (ctx, _) {
                    final st = s.psiphon.state;
                    return Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        st.inproxyAnnouncing
                            ? '${_tr2(s, 'Relay activity: announcing', 'فعالیت رله: در حال اعلام')} · ${st.inproxyClients} ${_tr2(s, 'client(s)', 'کاربر')}'
                            : _tr2(
                                s,
                                'Relay activity: not announcing',
                                'فعالیت رله: اعلام نمی‌کند',
                              ),
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          // Share link: exports what is on screen now; importing
          // fills the form, and Save below still decides.
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _tr2(s, 'Psiphon setup link', 'لینک تنظیمات سایفون'),
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        icon: const Icon(Icons.upload_outlined, size: 18),
                        label: Text(_tr2(s, 'Export link', 'خروجی لینک')),
                        onPressed: () => showShareLinkSheet(
                          context,
                          s,
                          title: _tr2(s, 'Psiphon setup', 'تنظیمات سایفون'),
                          link: encodePsiphonLink(
                            PsiphonShare(
                              mode: mode,
                              country: country,
                              comboUseApp: comboUseApp,
                              comboLinks: comboLinks.text,
                              proxyCustom: proxyCustom,
                              proxyIp: proxyIp.text.trim(),
                              proxyPort: proxyPort.text.trim(),
                            ),
                          ),
                        ),
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.content_paste, size: 18),
                        label: Text(
                          _tr2(
                            s,
                            'Import from clipboard',
                            'وارد کردن از کلیپ‌بورد',
                          ),
                        ),
                        onPressed: () async {
                          final text = await clip();
                          PsiphonShare? share;
                          for (final link in extractShareLinks(text)) {
                            share = decodePsiphonLink(link);
                            if (share != null) break;
                          }
                          if (!context.mounted) return;
                          if (share == null) {
                            toast(
                              context,
                              _tr2(
                                s,
                                'No Psiphon link in the clipboard',
                                'لینک سایفون در کلیپ‌بورد نیست',
                              ),
                            );
                            return;
                          }
                          setState(() {
                            mode = share!.mode;
                            country = share.country;
                            comboUseApp = share.comboUseApp;
                            comboLinks.text = share.comboLinks;
                            proxyCustom = share.proxyCustom;
                            proxyIp.text = share.proxyIp;
                            proxyPort.text = share.proxyPort;
                          });
                          toast(
                            context,
                            _tr2(
                              s,
                              'Filled from link — tap Save to apply',
                              'از لینک پر شد — برای اعمال ذخیره را بزن',
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton(
            onPressed: () {
              _applyForm(s);
              s.mode = 'psiphon';
              s.single = null;
              s.activeSub = null;
              s.save();
              Navigator.pop(context);
              s.connect();
            },
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Text(s.t('save')),
            ),
          ),
        ),
      ),
    );
  }
}

class TryNextSubButton extends StatefulWidget {
  const TryNextSubButton({super.key, required this.s, required this.current});
  final Store s;
  final String current;
  @override
  State<TryNextSubButton> createState() => _TryNextState();
}

class _TryNextState extends State<TryNextSubButton> {
  bool _busy = false, _none = false;

  @override
  void didUpdateWidget(TryNextSubButton old) {
    super.didUpdateWidget(old);
    if (old.current != widget.current) {
      _busy = false;
      _none = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    if (_none) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text(
          s.t('nomoresubs'),
          textAlign: TextAlign.center,
          style: TextStyle(color: warningColor(context), fontSize: 13),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Center(
        child: FilledButton.tonalIcon(
          icon: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.skip_next),
          label: Text(s.t('trynext')),
          onPressed: _busy
              ? null
              : () {
                  final next = s.nextPersonalSub(widget.current);
                  if (next == null) {
                    setState(() => _none = true);
                    return;
                  }
                  setState(() => _busy = true);
                  s.connectSub(next);
                  // connectSub is fire-and-forget; clear the
                  // spinner after a bounded wait so a failed
                  // attempt never leaves the button dead.
                  Future<void>.delayed(const Duration(seconds: 20), () {
                    if (mounted && _busy) setState(() => _busy = false);
                  });
                },
        ),
      ),
    );
  }
}

/// Subscription usage card (connected via a sub config).
/// The top-corner refresh icon does a headers-only usage
/// refresh (Store.refreshSubInfoOnly): it never disconnects,
/// and updates the card + persisted snapshot in place.
class SubCard extends StatelessWidget {
  const SubCard(this.s, this.i, {super.key});
  final Store s;
  final SubInfo i;

  Widget _refreshIcon(BuildContext context) => IconButton(
    icon: s.subInfoRefreshing
        ? const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.refresh, size: 18),
    tooltip: s.t('refreshsubinfo'),
    visualDensity: VisualDensity.compact,
    onPressed: s.subInfoRefreshing
        ? null
        : () async {
            final ok = await s.refreshSubInfoOnly(i.url);
            if (context.mounted && !ok) {
              toast(
                context,
                _tr2(
                  s,
                  'Refresh failed: kept last known usage',
                  'به‌روزرسانی نشد: مصرف قبلی ماند',
                ),
              );
            }
          },
  );

  @override
  Widget build(BuildContext context) {
    if (!i.known)
      return Card(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
          child: Row(
            children: [
              Expanded(child: Text(s.t('nousage'))),
              if (i.url.isNotEmpty) _refreshIcon(context),
            ],
          ),
        ),
      );
    final left = i.timeLeft;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
        child: Column(
          children: [
            if (i.url.isNotEmpty)
              Row(children: [const Spacer(), _refreshIcon(context)]),
            infoRow(
              s.t('total'),
              i.total == 0 ? s.t('unl') : fmtBytes(i.total),
            ),
            infoRow(
              s.t('remain'),
              i.remaining == null ? s.t('unl') : fmtBytes(i.remaining!),
            ),
            if (i.total != 0)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: LinearProgressIndicator(
                  value: (i.used / i.total).clamp(0.0, 1.0),
                  minHeight: 6,
                ),
              ),
            infoRow(
              s.t('expires'),
              i.expire == 0
                  ? s.t('never')
                  : DateTime.fromMillisecondsSinceEpoch(i.expire * 1000)
                        .toLocal()
                        .toString()
                        .split(' ')
                        .first,
            ),
            infoRow(
              s.t('left'),
              left == null
                  ? s.t('unl')
                  : '${left.inDays} d ${left.inHours % 24} h',
            ),
          ],
        ),
      ),
    );
  }
}

/// state: 0 disconnected, 1 connecting, 2 connected
class PowerButton extends StatefulWidget {
  const PowerButton({
    super.key,
    required this.color,
    required this.state,
    required this.onTap,
    this.countryCode,
    this.centerLetter,
    this.active = true,
    this.label = '',
  });
  final Color color;
  final int state;
  final VoidCallback onTap;
  // False while the Home tab is hidden: the solar/rings ticker
  // and the flag wash stop instead of animating off-screen.
  final bool active;
  // Accessible name + long-press tooltip (Connect/Disconnect).
  final String label;
  // v10.1.1: exit country code (e.g. 'us') once the location is
  // known; null while connecting or while geo is still loading —
  // the button stays original until then.
  final String? countryCode;
  // Connected center glyph for transports with their own mark:
  // 'P' for Psiphon, 'W' for WARP — a plain white letter with a
  // soft shadow, no background, readable on any flag. Null
  // keeps the shield.
  final String? centerLetter;
  @override
  State<PowerButton> createState() => _PBState();
}

class _PBState extends State<PowerButton>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2400),
  )..repeat();
  // v10.1.1: the flag wash — one quick left-to-right sweep when
  // the location is first known, then the flag stays. States 0
  // (disconnect) and 1 (connecting) never touch this.
  late final AnimationController _wash = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );
  String? _washedCc;

  // v10.1.3: continuous solar time — c.value wraps 0..1 every
  // 2.4 s, so count the wraps (via a listener, not in build)
  // to keep planet angles continuous across wraps.
  double _cycles = 0;
  double _prevV = 0;
  void _trackCycles() {
    if (c.value < _prevV) _cycles += 1;
    _prevV = c.value;
  }

  String? get _cc {
    final c = widget.countryCode;
    if (c == null || c.isEmpty) return null;
    return c.toLowerCase();
  }

  bool _backgrounded = false;

  void _syncTicker() {
    if (widget.active && !_backgrounded) {
      if (!c.isAnimating) c.repeat();
      if (_wash.value > 0 && _wash.value < 1 && !_wash.isAnimating)
        _wash.forward();
    } else {
      c.stop();
      _wash.stop();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _backgrounded = state != AppLifecycleState.resumed;
    _syncTicker();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    c.addListener(_trackCycles);
    _maybeStartWash();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant PowerButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    _maybeStartWash();
    _syncTicker();
  }

  void _maybeStartWash() {
    final cc = _cc;
    if (widget.state == 2 && cc != null) {
      if (_washedCc != cc) {
        _washedCc = cc;
        _wash.forward(from: 0);
      }
    } else {
      _washedCc = null;
      _wash.reset();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    c.dispose();
    _wash.dispose();
    super.dispose();
  }

  Widget _centerMark() {
    final letter = widget.centerLetter;
    if (letter == null) {
      return const Icon(
        Icons.verified_user_rounded,
        size: 84,
        color: Colors.white,
      );
    }
    // Same visual size as the 84 px shield it replaces, no
    // background disc; the shadow keeps white readable on
    // light flags (Japan, Poland, Canada…).
    return Text(
      letter,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 76,
        height: 1,
        fontWeight: FontWeight.w800,
        shadows: [
          Shadow(
            color: Color(0x99000000),
            blurRadius: 10,
            offset: Offset(0, 2),
          ),
          Shadow(color: Color(0x66000000), blurRadius: 22),
        ],
      ),
    );
  }

  Widget _icon(BuildContext context) {
    switch (widget.state) {
      case 2:
        return KeyedSubtree(key: const ValueKey(2), child: _centerMark());
      case 1:
        // v10.1.3 (model 53): while connecting the button IS the
        // sun — no icon on it, just the warm sun disc.
        return const SizedBox.shrink(key: ValueKey(1));
      default:
        return Icon(
          Icons.power_settings_new_rounded,
          key: const ValueKey(0),
          size: 80,
          // White70 vanishes on the light theme's pale disc.
          color: isLightTheme(context)
              ? Theme.of(context).colorScheme.onSurface.withOpacity(.72)
              : Colors.white70,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = widget.state;
    final col = widget.color;
    // RepaintBoundary: the per-frame solar/rings repaint stays in
    // its own layer and never repaints the Home list around it.
    final core = RepaintBoundary(
      child: ExcludeSemantics(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: SizedBox(
            width: 320,
            height: 320,
            child: AnimatedBuilder(
              animation: c,
              // Cached child: the disc/flag/mark subtree is built
              // once per state change, not once per frame; the
              // RepaintBoundary keeps its layer while the rings
              // repaint behind it every frame.
              builder: (_, child) => CustomPaint(
                painter: _Rings(
                  _cycles + c.value,
                  col,
                  st,
                  light: isLightTheme(context),
                ),
                isComplex: true,
                child: child,
              ),
              child: RepaintBoundary(
                child: Center(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 350),
                    // v10.1.4: while connecting the sun is smaller and
                    // dimmer — it must sit INSIDE the planet orbits
                    // (Mercury orbits at 98, so a 60-radius sun leaves
                    // real clearance) instead of glaring over them, so
                    // the planets stay visible. Other states keep the
                    // 176 disc exactly as before.
                    width: st == 1 ? 72 : 176,
                    height: st == 1 ? 72 : 176,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: st == 2
                          ? const LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [Color(0xFF3BE88C), Color(0xFF0E9F5F)],
                            )
                          : (st == 1
                                // Connecting sun, brighter: white-hot core,
                                // saturated amber body, hot rim. The halo
                                // and corona are painted in _paintSolar
                                // behind it, so the disc stays small
                                // enough to clear Mercury's orbit.
                                ? const RadialGradient(
                                    center: Alignment(-0.25, -0.3),
                                    colors: [
                                      Color(0xFFFFFFFF),
                                      Color(0xFFFFF3C4),
                                      Color(0xFFFBBF24),
                                      Color(0xFFF97316),
                                      Color(0xFFC2410C),
                                    ],
                                    stops: [0, .32, .62, .86, 1],
                                  )
                                : RadialGradient(
                                    colors: [
                                      col.withOpacity(.24),
                                      col.withOpacity(.06),
                                    ],
                                  )),
                      border: Border.all(
                        color: st == 2
                            ? col.withOpacity(0)
                            : (st == 1
                                  ? const Color(0xFFFFE9B0).withOpacity(.85)
                                  : col.withOpacity(.8)),
                        width: 3,
                      ),
                      boxShadow: st == 1
                          ? [
                              BoxShadow(
                                color: const Color(0xFFFBBF24).withOpacity(.75),
                                blurRadius: 34,
                                spreadRadius: 4,
                              ),
                              BoxShadow(
                                color: const Color(0xFFF97316).withOpacity(.45),
                                blurRadius: 64,
                                spreadRadius: 10,
                              ),
                            ]
                          : [
                              BoxShadow(
                                color: col.withOpacity(st == 0 ? .25 : .5),
                                blurRadius: st == 0 ? 24 : 48,
                                spreadRadius: st == 2 ? 6 : 0,
                              ),
                            ],
                    ),
                    child: st == 2 && _cc != null
                        ? Stack(
                            alignment: Alignment.center,
                            children: [
                              // Flag wash: sweeps in once when the
                              // location is known, then stays. The
                              // green gradient shows underneath
                              // during the sweep, like the demo.
                              AnimatedBuilder(
                                animation: _wash,
                                builder: (_, __) => ClipOval(
                                  child: SizedBox(
                                    width: 176,
                                    height: 176,
                                    child: Stack(
                                      children: [
                                        ClipRect(
                                          clipper: RevealClipper(_wash.value),
                                          child: FlagSprite(code: _cc!),
                                        ),
                                        if (_wash.value > 0 && _wash.value < 1)
                                          Positioned.fill(
                                            child: CustomPaint(
                                              painter: _ShinePainter(
                                                _wash.value,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              // The center mark (shield, or the
                              // Psiphon/WARP letter) stays on top
                              // of the flag.
                              _centerMark(),
                            ],
                          )
                        : AnimatedSwitcher(
                            duration: const Duration(milliseconds: 350),
                            transitionBuilder: (w, a) => ScaleTransition(
                              scale: a,
                              child: FadeTransition(opacity: a, child: w),
                            ),
                            child: _icon(context),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (widget.label.isEmpty) return core;
    return Semantics(
      button: true,
      label: widget.label,
      onTap: widget.onTap,
      child: Tooltip(message: widget.label, child: core),
    );
  }
}

/// Soft light band passing over the flag during the wash.
class _ShinePainter extends CustomPainter {
  _ShinePainter(this.v);
  final double v;
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width * 0.35;
    final x = -w + v * (size.width + w);
    final paint = Paint()
      ..shader = LinearGradient(
        colors: [
          Colors.white.withOpacity(0),
          Colors.white.withOpacity(.35),
          Colors.white.withOpacity(0),
        ],
        stops: const [0, .5, 1],
      ).createShader(Rect.fromLTWH(x, 0, w, size.height));
    canvas.save();
    canvas.clipPath(
      Path()..addOval(Rect.fromLTWH(0, 0, size.width, size.height)),
    );
    canvas.drawRect(Rect.fromLTWH(x, 0, w, size.height), paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ShinePainter o) => o.v != v;
}

/// v10.1.3 (model 53): the real solar system for the connecting
/// state. r = orbit radius (v10.1.4: the button sun is radius 60,
/// so the orbits clear it with room to spare), sp = compressed orbital speed,
/// phase = each planet's own starting angle and incl = its own
/// orbit tilt — so the planets are scattered naturally around
/// the system instead of starting in one row or moving in
/// parallel lines. Sizes are scaled to the 320 px stage.
class _SolarPlanet {
  const _SolarPlanet(
    this.r,
    this.sp,
    this.phase,
    this.incl,
    this.sz,
    this.col,
    this.dcol, {
    this.bands = false,
    this.ring = false,
    this.moon = false,
  });
  final double r, sp, phase, incl, sz;
  final Color col, dcol;
  final bool bands, ring, moon;
}

const _solarPlanets = [
  _SolarPlanet(
    58,
    0.0105,
    0.4,
    0.10,
    3.0,
    Color(0xFFA89F91),
    Color(0xFF57534E),
  ),
  _SolarPlanet(
    70,
    0.0066,
    2.4,
    -0.08,
    4.2,
    Color(0xFFE8D5A3),
    Color(0xFF92400E),
  ),
  _SolarPlanet(
    82,
    0.0052,
    4.4,
    0.02,
    4.8,
    Color(0xFF3B82F6),
    Color(0xFF172554),
    moon: true,
  ),
  _SolarPlanet(
    94,
    0.0038,
    1.2,
    0.14,
    3.8,
    Color(0xFFF97316),
    Color(0xFF7C2D12),
  ),
  _SolarPlanet(
    112,
    0.0015,
    3.3,
    -0.05,
    8.5,
    Color(0xFFE8A87C),
    Color(0xFF78350F),
    bands: true,
  ),
  _SolarPlanet(
    126,
    0.00095,
    5.3,
    0.09,
    7.0,
    Color(0xFFE7C987),
    Color(0xFF78350F),
    ring: true,
  ),
  _SolarPlanet(
    140,
    0.00056,
    2.0,
    -0.12,
    5.8,
    Color(0xFFA5F3FC),
    Color(0xFF155E75),
  ),
  _SolarPlanet(
    152,
    0.00040,
    4.9,
    0.06,
    5.2,
    Color(0xFF60A5FA),
    Color(0xFF1E3A8A),
  ),
];

class _Rings extends CustomPainter {
  _Rings(this.v, this.color, this.state, {this.light = false});
  final double v;
  final Color color;
  final int state;
  // Light theme: white stars/tracks would vanish on the pale
  // background, so they paint slate/amber-dark instead.
  final bool light;

  // Project an orbit point: rotate about X by (0.30 + incl),
  // then about Y by 0.15 — the same tilt model as the demo.
  // v10.1.7: the slow camera orbit from v10.1.6 is reverted at
  // the user's request — the connecting display is back to the
  // v10.1.5 look (fixed angle, no side rotation).
  Offset _project(Offset ctr, double r, double incl, double a) {
    final x0 = math.cos(a) * r;
    final z0 = math.sin(a) * r;
    final ax = 0.72 + incl;
    final cx = math.cos(ax), sx = math.sin(ax);
    final y1 = -z0 * sx;
    final z1 = z0 * cx;
    final cy = math.cos(0.15), sy = math.sin(0.15);
    final x1 = x0 * cy + z1 * sy;
    final z2 = -x0 * sy + z1 * cy;
    final s = 1 + z2 * 0.001;
    return Offset(ctr.dx + x1 * s, ctr.dy + y1 * s);
  }

  Offset _solarPoint(Offset ctr, _SolarPlanet p, double a) =>
      _project(ctr, p.r, p.incl, a);

  void _drawSolarPlanet(Canvas canvas, Offset ctr, Offset q, _SolarPlanet p) {
    final r = p.sz;
    final d = ctr - q;
    final len = d.distance == 0 ? 1 : d.distance;
    final ux = d.dx / len, uy = d.dy / len;
    // Spherical shading: bright on the sun-facing side, dark limb.
    final shader =
        RadialGradient(
          colors: [Colors.white.withOpacity(.85), p.col, p.dcol],
          stops: const [0, .3, 1],
        ).createShader(
          Rect.fromCircle(
            center: Offset(q.dx + ux * r * 0.45, q.dy + uy * r * 0.45),
            radius: r,
          ),
        );
    canvas.drawCircle(q, r, Paint()..shader = shader);
    if (p.bands) {
      canvas.save();
      canvas.clipPath(Path()..addOval(Rect.fromCircle(center: q, radius: r)));
      canvas.drawRect(
        Rect.fromLTWH(q.dx - r, q.dy - r * .55, r * 2, r * .35),
        Paint()..color = const Color(0xFF78350F).withOpacity(.4),
      );
      canvas.drawRect(
        Rect.fromLTWH(q.dx - r, q.dy - r * .1, r * 2, r * .3),
        Paint()..color = const Color(0xFFFFEDD5).withOpacity(.45),
      );
      canvas.drawRect(
        Rect.fromLTWH(q.dx - r, q.dy + r * .3, r * 2, r * .35),
        Paint()..color = const Color(0xFF78350F).withOpacity(.4),
      );
      canvas.restore();
    }
    if (p.moon) {
      // Earth only: green/brown continents.
      canvas.save();
      canvas.clipPath(Path()..addOval(Rect.fromCircle(center: q, radius: r)));
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(q.dx - r * .3, q.dy - r * .2),
          width: r * .7,
          height: r * .5,
        ),
        Paint()..color = const Color(0xFF22C55E).withOpacity(.75),
      );
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(q.dx + r * .35, q.dy + r * .3),
          width: r * .6,
          height: r * .44,
        ),
        Paint()..color = const Color(0xFFA16207).withOpacity(.55),
      );
      canvas.restore();
    }
    if (p.ring) {
      canvas.save();
      canvas.translate(q.dx, q.dy);
      canvas.rotate(-0.35);
      canvas.drawOval(
        Rect.fromCenter(center: Offset.zero, width: r * 3.8, height: r * 1.1),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = const Color(0xFFFDE68A).withOpacity(.85),
      );
      canvas.drawOval(
        Rect.fromCenter(center: Offset.zero, width: r * 2.9, height: r * 0.84),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = const Color(0xFFFDE68A).withOpacity(.45),
      );
      canvas.restore();
    }
  }

  /// The connecting-state solar system. [cycles] is continuous
  /// time in 2.4 s units (see _PBState._trackCycles); the reticle
  /// cycle is derived purely from time, so it needs no state:
  /// 1.6 s per planet (travel, then a green lock) and a gold
  /// full-system pulse after the 8th planet, looping until
  /// connected. Nothing here paints a background — the painter
  /// sits behind the button, so the scene floats on the app.
  void _paintSolar(Canvas canvas, Offset ctr, double cycles) {
    // 1.45x time while connecting: planets, reticle and corona
    // all move with real urgency. Only this painter's clock is
    // scaled — the shared controller keeps its 2.4 s period, so
    // the disconnected ring and connected ripples are unchanged.
    final sec = cycles * 2.4 * 1.45;
    // Layered sun halo + rotating corona rays, painted behind
    // the sun disc. Radial gradients, no blur filters: cheap
    // enough to repaint every frame on a 4 GB phone.
    final pulse = .5 + .5 * math.sin(sec * 2.6);
    for (final (r, a) in [
      (118.0, .16 + .07 * pulse),
      (82.0, .30 + .10 * pulse),
      (54.0, .48 + .14 * pulse),
    ]) {
      canvas.drawCircle(
        ctr,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [
              const Color(0xFFFBBF24).withOpacity(a),
              const Color(0xFFF97316).withOpacity(a * .45),
              Colors.transparent,
            ],
            stops: const [0, .55, 1],
          ).createShader(Rect.fromCircle(center: ctr, radius: r)),
      );
    }
    final rayPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 16; i++) {
      final a = sec * .55 + i * math.pi / 8;
      final long = i.isEven;
      final r0 = 40.0 + 3 * math.sin(sec * 3.1 + i * 1.7);
      final r1 = r0 + (long ? 26 : 15) + 6 * pulse;
      rayPaint
        ..strokeWidth = long ? 2.6 : 1.6
        ..color = const Color(0xFFFCD34D).withOpacity(long ? .55 : .34);
      canvas.drawLine(
        Offset(ctr.dx + math.cos(a) * r0, ctr.dy + math.sin(a) * r0),
        Offset(ctr.dx + math.cos(a) * r1, ctr.dy + math.sin(a) * r1),
        rayPaint,
      );
    }
    // v10.1.7: back to the fixed-angle v10.1.5 display (the
    // v10.1.6 camera orbit was reverted by user request).
    // Twinkling starfield (deterministic positions, no flicker).
    for (var i = 0; i < 84; i++) {
      final sx = (i * 137.508) % 320;
      final sy = (i * 197.3) % 320;
      final tw = 0.38 + 0.45 * (0.5 + 0.5 * math.sin(sec * 1.9 + i));
      canvas.drawCircle(
        Offset(sx, sy),
        0.6 + (i % 3) * 0.55,
        Paint()
          ..color = (light ? const Color(0xFF64748B) : Colors.white)
              .withOpacity(tw),
      );
    }
    // Faint orbit paths (each tilted differently).
    final orbitPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..color = (light ? const Color(0xFFB45309) : const Color(0xFFFDE68A))
          .withOpacity(.34);
    for (final p in _solarPlanets) {
      final path = Path();
      for (var k = 0; k <= 72; k++) {
        final q = _solarPoint(ctr, p, k / 72 * math.pi * 2);
        if (k == 0) {
          path.moveTo(q.dx, q.dy);
        } else {
          path.lineTo(q.dx, q.dy);
        }
      }
      canvas.drawPath(path, orbitPaint);
    }
    // Asteroid belt between Mars and Jupiter.
    for (var i = 0; i < 60; i++) {
      final q = _project(ctr, 101 + (i % 5), 0.04, i * 2.39996 + sec * 0.15);
      canvas.drawCircle(
        q,
        0.8 + (i % 3) * 0.4,
        Paint()..color = const Color(0xFFCBD5E1).withOpacity(.55),
      );
    }
    // Planets, each with a fading motion trail along its own
    // orbit and a soft glow, so the speed reads at a glance.
    final pos = <Offset>[];
    for (final p in _solarPlanets) {
      final ang = p.phase + sec * p.sp * 60;
      final q = _solarPoint(ctr, p, ang);
      pos.add(q);
      for (var k = 5; k >= 1; k--) {
        final tq = _solarPoint(ctr, p, ang - k * .045);
        canvas.drawCircle(
          tq,
          p.sz * (1 - k * .13),
          Paint()..color = p.col.withOpacity(.20 - k * .032),
        );
      }
      canvas.drawCircle(q, p.sz * 2.1, Paint()..color = p.col.withOpacity(.22));
      _drawSolarPlanet(canvas, ctr, q, p);
      if (p.moon) {
        final ma = sec * 0.9;
        canvas.drawCircle(
          Offset(q.dx + math.cos(ma) * 10, q.dy + math.sin(ma) * 10 * 0.6),
          1.8,
          Paint()..color = const Color(0xFFE2E8F0),
        );
      }
    }
    // Targeting reticle: cycles all 8 planets, then pulses.
    const per = 1.6;
    const total = 8 * per + 1.2;
    final ct = sec % total;
    // Progress ring just inside the stage edge: fills with the
    // reticle cycle (one segment per planet lock, complete at
    // the gold pulse), so connecting visibly advances instead
    // of merely spinning. Segment ticks mark the 8 locks.
    final progRect = Rect.fromCircle(center: ctr, radius: 156);
    canvas.drawArc(
      progRect,
      -math.pi / 2,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = (light ? const Color(0xFF64748B) : Colors.white).withOpacity(
          .14,
        ),
    );
    canvas.drawArc(
      progRect,
      -math.pi / 2,
      math.pi * 2 * (ct / total),
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.4
        ..strokeCap = StrokeCap.round
        ..shader = const SweepGradient(
          colors: [Color(0xFFF59E0B), Color(0xFFFCD34D), Color(0xFF4ADE80)],
        ).createShader(progRect),
    );
    for (var i = 0; i < 8; i++) {
      final a = -math.pi / 2 + i * math.pi / 4;
      final done = ct >= (i + 1) * per;
      canvas.drawCircle(
        Offset(ctr.dx + math.cos(a) * 156, ctr.dy + math.sin(a) * 156),
        done ? 3.2 : 2.2,
        Paint()
          ..color = done
              ? (light ? const Color(0xFF15803D) : const Color(0xFF4ADE80))
              : (light ? const Color(0xFF64748B) : Colors.white).withOpacity(
                  .35,
                ),
      );
    }
    if (ct < 8 * per) {
      final idx = ct ~/ per;
      final local = ct % per;
      final locked = local >= 0.9;
      final trav = locked ? 1.0 : local / 0.9;
      final ease = trav * trav * (3 - 2 * trav);
      final prev = pos[(idx + 7) % 8];
      final cur = pos[idx];
      final rx = prev.dx + (cur.dx - prev.dx) * ease;
      final ry = prev.dy + (cur.dy - prev.dy) * ease;
      final col = locked ? const Color(0xFF4ADE80) : const Color(0xFFFBBF24);
      canvas.drawCircle(
        Offset(rx, ry),
        13,
        Paint()..color = col.withOpacity(.20),
      );
      canvas.drawCircle(
        Offset(rx, ry),
        11,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..color = col,
      );
      const b = 6.0, l = 5.0;
      final corners = Path()
        ..moveTo(rx - b - l, ry - b)
        ..lineTo(rx - b, ry - b)
        ..lineTo(rx - b, ry - b - l)
        ..moveTo(rx + b + l, ry - b)
        ..lineTo(rx + b, ry - b)
        ..lineTo(rx + b, ry - b - l)
        ..moveTo(rx - b - l, ry + b)
        ..lineTo(rx - b, ry + b)
        ..lineTo(rx - b, ry + b + l)
        ..moveTo(rx + b + l, ry + b)
        ..lineTo(rx + b, ry + b)
        ..lineTo(rx + b, ry + b + l);
      canvas.drawPath(
        corners,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = col,
      );
      if (locked) {
        final lp = (local - 0.9) / 0.7;
        canvas.drawCircle(
          cur,
          12 + lp * 12,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = const Color(0xFF4ADE80).withOpacity((1 - lp) * .8),
        );
      }
    } else {
      final p = (ct - 8 * per) / 1.2;
      canvas.drawCircle(
        ctr,
        88 + p * 72,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = const Color(0xFFFDE68A).withOpacity(1 - p),
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final ctr = size.center(Offset.zero);
    final line = Paint()..style = PaintingStyle.stroke;
    if (state == 0) {
      canvas.drawCircle(
        ctr,
        104 + 4 * math.sin(v * 6.2832),
        line
          ..strokeWidth = 1.5
          ..color = color.withOpacity(.35),
      );
    } else if (state == 1) {
      // v10.1.3 (model 53): the realistic solar system replaces
      // the old sweep arc + orbiting dots. The button itself is
      // the sun (see _PBState); the painter draws only what
      // orbits around it — transparent, no background fill.
      _paintSolar(canvas, ctr, v);
    } else {
      for (var i = 0; i < 3; i++) {
        final t = (v + i / 3) % 1;
        canvas.drawCircle(
          ctr,
          92 + t * 46,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = color.withOpacity((1 - t) * .45),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _Rings o) => true;
}

// ---------------------------------------------------------------- servers

Widget selectable(Store s, BuildContext ctx, bool selected, Widget child) {
  final accent = Theme.of(ctx).colorScheme.primary;
  final connected = s.phase == Phase.connected;
  final busy =
      s.phase == Phase.searching ||
      s.phase == Phase.testing ||
      s.phase == Phase.connecting ||
      s.phase == Phase.switching;
  final c = !selected
      ? cardBorderColor(ctx)
      : (connected
            ? connectedGreenColor(ctx)
            : (busy
                  ? (s.pulse ? infoColor(ctx) : const Color(0x664DA3FF))
                  : accent));
  return AnimatedContainer(
    duration: const Duration(milliseconds: 450),
    margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    decoration: BoxDecoration(
      color: Theme.of(ctx).cardColor,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: c, width: selected ? 2 : 1),
      boxShadow: selected && (connected || busy)
          ? [BoxShadow(color: c.withOpacity(.4), blurRadius: 14)]
          : (isLightTheme(ctx)
                ? [
                    BoxShadow(
                      color: Colors.black.withOpacity(.10),
                      blurRadius: 10,
                      offset: const Offset(0, 3),
                    ),
                  ]
                : null),
    ),
    child: child,
  );
}

Widget pingText(int? p) => Builder(
  builder: (context) => Text(
    p == null ? '' : (p < 0 ? 'timeout' : (p == 9000 ? 'UDP' : '$p ms')),
    style: TextStyle(
      fontWeight: FontWeight.w700,
      color: p == null
          ? null
          : (p < 0
                ? dangerColor(context)
                : (p < 300
                      ? connectedGreenColor(context)
                      : (p < 800
                            ? amberColor(context)
                            : warningColor(context)))),
    ),
  ),
);

// A ping only proves the endpoint answers TCP/TLS; it never proves the
// account still works. A config that failed a real connect (core
// rejected it, or it carried no traffic) shows that failure instead of
// a green ping, so an expired config can never look healthy again.
/// Per-row ping feedback for bulk/single real-delay tests.
///
/// The store only exposes the aggregate (testing, pingDone/
/// pingTotal) and each row's verdict (pings/pingAt/
/// trafficFailed) — not which rows a run covers or which are
/// still waiting. So the UI snapshots the verdicts when a run
/// starts: a covered row whose verdict has not changed yet is
/// in progress (spinner), and one still unchanged when the run
/// ends is honestly "unknown" (the run stopped early, e.g. a
/// delay timeout, or was cancelled) instead of silently keeping
/// its stale number. Shared by Favorites, Configs and Subs rows
/// through [pingStatus].
class PingFeedback {
  static final revision = ValueNotifier<int>(0);
  static Set<String> _covered = {};
  static Map<String, int?> _pingBefore = {};
  static Map<String, int?> _atBefore = {};
  static Set<String> _failedBefore = {};

  static void begin(Store s, Iterable<String> links) => beginFrom(
    links,
    pings: s.pings,
    pingAt: s.pingAt,
    trafficFailed: s.trafficFailed,
  );

  /// Snapshot entry point (also the unit-test seam: no Store
  /// needed to prove pending -> verdict/unknown transitions).
  static void beginFrom(
    Iterable<String> links, {
    required Map<String, int> pings,
    required Map<String, int> pingAt,
    required Set<String> trafficFailed,
  }) {
    _covered = links.toSet();
    _pingBefore = {for (final l in _covered) l: pings[l]};
    _atBefore = {for (final l in _covered) l: pingAt[l]};
    _failedBefore = trafficFailed.intersection(_covered);
    revision.value++;
  }

  static bool _resolvedIn(
    String l, {
    required Map<String, int> pings,
    required Map<String, int> pingAt,
    required Set<String> trafficFailed,
  }) =>
      pings[l] != _pingBefore[l] ||
      pingAt[l] != _atBefore[l] ||
      trafficFailed.contains(l) != _failedBefore.contains(l);

  static bool _resolved(Store s, String l) => _resolvedIn(
    l,
    pings: s.pings,
    pingAt: s.pingAt,
    trafficFailed: s.trafficFailed,
  );

  /// 'pending' | 'unknown' | 'verdict' | 'not-covered' for one
  /// row against a verdict snapshot.
  static String stateFor(
    String l, {
    required bool testing,
    required Map<String, int> pings,
    required Map<String, int> pingAt,
    required Set<String> trafficFailed,
  }) {
    if (!_covered.contains(l)) return 'not-covered';
    if (_resolvedIn(
      l,
      pings: pings,
      pingAt: pingAt,
      trafficFailed: trafficFailed,
    ))
      return 'verdict';
    return testing ? 'pending' : 'unknown';
  }

  /// Covered by the current run, no verdict yet.
  static bool isPending(Store s, String l) =>
      s.testing && _covered.contains(l) && !_resolved(s, l);

  /// Covered by the last run but never got a verdict.
  static bool isUnknown(Store s, String l) =>
      !s.testing && _covered.contains(l) && !_resolved(s, l);

  /// (verified, failed, timeout, unknown) over [links] for the
  /// last run. Timeout is its own verdict (pinged, no answer
  /// after the retry); unknown only remains for rows a
  /// cancelled run never reached.
  static ({int ok, int failed, int timeout, int unknown}) summary(
    Store s,
    Iterable<String> links,
  ) {
    var ok = 0, failed = 0, timeout = 0, unknown = 0;
    for (final l in links) {
      if (!_covered.contains(l)) continue;
      if (!_resolved(s, l)) {
        unknown++;
      } else if ((s.pings[l] ?? -1) > 0 && !s.trafficFailed.contains(l)) {
        ok++;
      } else if (s.trafficFailed.contains(l)) {
        failed++;
      } else {
        timeout++;
      }
    }
    return (ok: ok, failed: failed, timeout: timeout, unknown: unknown);
  }
}

/// True when a real-delay test cannot start (core busy), with
/// the reason shown instead of a silent no-op.
bool _pingBlocked(BuildContext ctx, Store s) {
  if (s.testing) {
    toast(
      ctx,
      _tr2(s, 'A ping test is already running', 'یک تست پینگ در حال اجراست'),
    );
    return true;
  }
  final ph = s.engine.state.phase;
  // Connected is fine: the app UID bypasses its own TUN and
  // the delay core measures the tested config directly. Only
  // a connect in flight blocks a ping test.
  if (ph == Phase.searching ||
      ph == Phase.testing ||
      ph == Phase.connecting ||
      ph == Phase.switching) {
    toast(
      ctx,
      _tr2(
        s,
        'Wait for the connection attempt to finish, then ping',
        'صبر کن تلاش اتصال تمام شود، بعد پینگ بگیر',
      ),
    );
    return true;
  }
  return false;
}

/// Row ping cell: spinner while its test is in flight, grey
/// "unknown" when a run never reached it, else the verdict.
Widget pingStatus(Store s, String l) => ValueListenableBuilder<int>(
  valueListenable: PingFeedback.revision,
  builder: (context, _, _) {
    if (PingFeedback.isPending(s, l)) {
      return const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    if (PingFeedback.isUnknown(s, l)) {
      return Text(
        _tr2(s, 'unknown', 'نامشخص'),
        style: TextStyle(
          fontWeight: FontWeight.w700,
          color: mutedColor(context),
          fontSize: 12,
        ),
      );
    }
    return pingOrFailed(s, l);
  },
);

Widget pingOrFailed(Store s, String l) => Builder(
  // A ping the user measured stays visible until the user
  // pings again; a later connect verdict must not erase it.
  builder: (context) => (s.pings[l] ?? -1) > 0
      ? pingText(s.pings[l])
      : s.trafficFailed.contains(l)
      ? Text(
          s.t('trafficfailed'),
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: dangerColor(context),
            fontSize: 12,
          ),
        )
      : pingText(s.pings[l]),
);

/// Settings field validation (pure, unit-tested). A clean IP
/// is a real IPv4/IPv6 address or a hostname — not "999.1.1.1",
/// ".." or "-". Empty is allowed (clears the field).
bool validCleanIp(String v) {
  final t = v.trim();
  if (t.isEmpty) return true;
  if (RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(t)) {
    return t.split('.').every((p) {
      final n = int.tryParse(p);
      return n != null && n >= 0 && n <= 255 && p == '$n';
    });
  }
  if (t.contains(':')) {
    // IPv6 literal: hex groups and colons only.
    return RegExp(r'^[0-9A-Fa-f:]+$').hasMatch(t) && t.contains('::') ||
        RegExp(r'^([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}$').hasMatch(t);
  }
  return validFrontHost(t);
}

/// A front/SNI hostname: labels of letters/digits/hyphens,
/// no leading/trailing hyphen or dot, real TLD. Empty clears.
bool validFrontHost(String v) {
  final t = v.trim();
  if (t.isEmpty) return true;
  if (t.length > 253 || t.startsWith('.') || t.endsWith('.')) return false;
  return RegExp(
    r'^(?!-)[A-Za-z0-9-]{1,63}(?<!-)(\.(?!-)[A-Za-z0-9-]{1,63}(?<!-))*\.[A-Za-z]{2,}$',
  ).hasMatch(t);
}

/// Fragment "a-b" range with a floor: length must start at
/// >=1 (a 0-length fragment is nonsense), interval may be 0.
bool validFragRange(String text, {required int min, required int max}) {
  final m = RegExp(r'^(\d+)-(\d+)$').firstMatch(text.trim());
  if (m == null) return false;
  final a = int.parse(m.group(1)!);
  final b = int.parse(m.group(2)!);
  return a >= min && b > a && b <= max;
}

/// ECH config list: empty, or base64/base64url tokens only
/// (comma/space separated). Anything else would be handed to
/// the core verbatim and fail the connect.
bool validEchConfig(String v) {
  final t = v.trim();
  if (t.isEmpty) return true;
  return t
      .split(RegExp(r'[\s,]+'))
      .where((e) => e.isNotEmpty)
      .every((e) => RegExp(r'^[A-Za-z0-9+/=_-]+$').hasMatch(e));
}

/// Cipher suites: empty, or colon-separated TLS suite names.
bool validCipherSuites(String v) {
  final t = v.trim();
  if (t.isEmpty) return true;
  return t
      .split(':')
      .every((e) => RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(e.trim()));
}

/// A typed API key / account id: empty clears, otherwise no
/// whitespace inside (a pasted key with spaces is a mistake,
/// not a key).
bool validKeyField(String v) {
  final t = v.trim();
  return t.isEmpty || !RegExp(r'\s').hasMatch(t);
}

/// Delete-invalid with the same guard everywhere: never
/// while a test is running (verdicts are moving), never on a
/// stale/undated verdict (retest first), and a confirm that
/// names the exact count before anything is removed.
Future<void> deleteInvalidFlow(
  BuildContext ctx,
  Store s,
  List<String> links,
  int Function() delete,
) async {
  if (s.testing) {
    toast(
      ctx,
      _tr2(s, 'Wait for the ping test to finish', 'صبر کن تست پینگ تمام شود'),
    );
    return;
  }
  if (!s.tested(links)) {
    toast(ctx, s.t('testfirst'));
    return;
  }
  final inv = s.invalidIn(links);
  if (inv.fresh.isEmpty) {
    toast(
      ctx,
      inv.stale > 0
          ? _tr2(
              s,
              '${inv.stale} invalid verdicts are too old — ping again first',
              '${inv.stale} نتیجه نامعتبر قدیمی است — اول دوباره پینگ بگیر',
            )
          : _tr2(s, 'No invalid configs', 'کانفیگ نامعتبری نیست'),
    );
    return;
  }
  final ok = await confirm(
    ctx,
    s,
    _tr2(
      s,
      'Delete ${inv.fresh.length} invalid configs?',
      '${inv.fresh.length} کانفیگ نامعتبر حذف شود؟',
    ),
  );
  if (!ok || !ctx.mounted) return;
  final n = delete();
  toast(ctx, _tr2(s, 'Deleted $n invalid configs', '$n کانفیگ نامعتبر حذف شد'));
}

Future<bool> confirm(BuildContext c, Store s, String title) async =>
    (await showDialog<bool>(
      context: c,
      builder: (_) => AlertDialog(
        title: Text(title),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text(s.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(s.t('ok')),
          ),
        ],
      ),
    )) ??
    false;

Widget cfgTile(
  BuildContext ctx,
  Store s,
  String l, {
  String? sub,
  int? dragIndex,
}) {
  final inf = linkInfo(l);
  // Cached in linkInfo: no regex compile / flag scan per row.
  final cc = (inf['cc'] ?? '').isEmpty ? null : inf['cc'];
  final title = inf['title'] ?? '';
  final used = s.single == l && s.mode == 'personal';
  return selectable(
    s,
    ctx,
    used,
    // Transparency Material so the row-tap ripple paints over
    // the card decoration, clipped to its corners.
    Material(
      type: MaterialType.transparency,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        key: ValueKey('${sub ?? ''}|$l'),
        dense: true,
        // Stage 5: tapping the row connects, same as the play icon.
        // Checkbox, star, ping, play and the menu keep their own
        // taps (inner buttons win the gesture arena).
        onTap: () => s.connectLink(l, viaTab: 1, subUrl: sub),
        leading: cc != null
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (sub == null)
                    Checkbox(
                      value: s.sel.contains(l),
                      onChanged: (v) {
                        v == true ? s.sel.add(l) : s.sel.remove(l);
                        s.refresh();
                      },
                    ),
                  FlagChip(cc, width: 26),
                ],
              )
            : sub == null
            ? Checkbox(
                value: s.sel.contains(l),
                onChanged: (v) {
                  v == true ? s.sel.add(l) : s.sel.remove(l);
                  s.refresh();
                },
              )
            : null,
        title: Text(
          title.isEmpty ? inf['h']! : title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          '${inf['p']}   ${inf['h']}${used ? '   •   ${s.t('inuse')}' : ''}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            pingStatus(s, l),
            IconButton(
              icon: Icon(
                s.isFavorite(l) ? Icons.star : Icons.star_border,
                size: 20,
              ),
              tooltip: s.isFavorite(l)
                  ? _tr2(s, 'Remove from favourites', 'حذف از علاقه‌مندی‌ها')
                  : s.t('addfav'),
              onPressed: () => s.toggleFavorite(l),
            ),
            IconButton(
              icon: const Icon(Icons.speed, size: 20),
              tooltip: _tr2(s, 'Ping test', 'تست پینگ'),
              onPressed: () {
                if (_pingBlocked(ctx, s)) return;
                PingFeedback.begin(s, [l]);
                unawaited(s.testPings([l]));
              },
            ),
            IconButton(
              icon: const Icon(Icons.play_circle_outline),
              tooltip: s.t('connect'),
              onPressed: () => s.connectLink(l, viaTab: 1, subUrl: sub),
            ),
            PopupMenuButton<String>(
              tooltip: s.t('more'),
              onSelected: (v) async {
                if (v == 'copy') copyText(ctx, s, l);
                if (v == 'move')
                  await showMoveConfigSheet(ctx, s, links: [l], fromSub: sub);
                if (v == 'jsonlink') {
                  final link = s.jsonShareLink(l, name: title);
                  if (link == null) {
                    if (ctx.mounted)
                      toast(
                        ctx,
                        _tr2(
                          s,
                          'This config cannot be exported as JSON',
                          'این کانفیگ به‌صورت JSON خروجی نمی‌گیرد',
                        ),
                      );
                  } else if (ctx.mounted) {
                    await showShareLinkSheet(
                      ctx,
                      s,
                      title: _tr2(s, 'JSON config link', 'لینک کانفیگ JSON'),
                      link: link,
                    );
                  }
                }
                if (v == 'speed') {
                  await s.connectLink(l, viaTab: 1, subUrl: sub);
                  if (ctx.mounted && s.engine.state.phase == Phase.connected) {
                    Navigator.push(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => SpeedTestPage(s, autoStart: true),
                      ),
                    );
                  }
                }
                if (v == 'qr') {
                  if (qrPayloadTooLong(l)) {
                    toast(
                      ctx,
                      _tr2(
                        s,
                        'This config is too long for one QR code — copy it instead',
                        'این کانفیگ برای یک QR زیادی بلند است — کپی‌اش کن',
                      ),
                    );
                    return;
                  }
                  // Built once: dialog rebuilds reuse the identical
                  // widget instead of regenerating the QR matrix.
                  final qr = RepaintBoundary(
                    child: Container(
                      color: Colors.white,
                      padding: const EdgeInsets.all(12),
                      child: QrImageView(
                        data: l,
                        version: QrVersions.auto,
                        errorStateBuilder: (context, error) => Center(
                          child: Text(
                            _tr2(
                              s,
                              'This config does not fit in a QR code',
                              'این کانفیگ توی QR جا نمی‌شود',
                            ),
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.black),
                          ),
                        ),
                      ),
                    ),
                  );
                  showDialog(
                    context: ctx,
                    builder: (_) => AlertDialog(
                      title: Text(s.t('qr_share')),
                      content: SizedBox(width: 260, height: 260, child: qr),
                    ),
                  );
                }
                if (v == 'del') {
                  if (s.deleteConfirm && !await confirm(ctx, s, s.t('delete')))
                    return;
                  if (sub == null) {
                    s.myLinks.remove(l);
                    s.sel.remove(l);
                    s.forgetLink(l);
                    s.save();
                  } else {
                    s.removeFromSub(sub, [l]);
                  }
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: 'copy', child: Text(s.t('copy'))),
                PopupMenuItem(
                  value: 'move',
                  child: Text(_tr2(s, 'Move to…', 'انتقال به…')),
                ),
                PopupMenuItem(
                  value: 'jsonlink',
                  child: Text(_tr2(s, 'JSON share link', 'لینک اشتراک JSON')),
                ),
                PopupMenuItem(value: 'qr', child: Text(s.t('qr_share'))),
                PopupMenuItem(value: 'speed', child: Text(s.t('speed_link'))),
                PopupMenuItem(value: 'del', child: Text(s.t('delete'))),
              ],
            ),
            if (dragIndex != null)
              ReorderableDragStartListener(
                index: dragIndex,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 2),
                  child: Icon(
                    Icons.drag_handle,
                    size: 20,
                    color: mutedColor(ctx),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

/// Plans a Favorites import from pasted text: a bundle link
/// (the Favorites export format), chain/json share links, or
/// plain config links, one per line. Deduplicates against
/// [existing] and within the paste itself; [rejected] counts
/// share-looking links that failed to decode, so a bad link is
/// reported, never silently dropped.
({List<String> newLinks, int duplicates, int rejected}) planFavoritesImport(
  String text, {
  required List<String> existing,
  required String? Function(String link) configJsonOf,
}) {
  final plan = planShareImport(text, configJsonOf: configJsonOf);
  final candidates = <String>[...plan.configLinks];
  for (final tok in text.split(RegExp(r'\s+'))) {
    final t = tok.trim();
    if (t.isNotEmpty && isConfigLink(t)) candidates.add(t);
  }
  final seen = existing.toSet();
  final newLinks = <String>[];
  var duplicates = 0;
  for (final l in candidates) {
    if (seen.add(l)) {
      newLinks.add(l);
    } else {
      duplicates++;
    }
  }
  return (newLinks: newLinks, duplicates: duplicates, rejected: plan.rejected);
}

class FavoritesPage extends StatefulWidget {
  const FavoritesPage(this.s, {super.key});
  final Store s;
  @override
  State<FavoritesPage> createState() => _FavoritesState();
}

class _FavoritesState extends State<FavoritesPage> {
  String query = '';
  final _deb = _Debouncer();
  Store get s => widget.s;

  @override
  void dispose() {
    _deb.dispose();
    super.dispose();
  }

  Future<void> _importFavoritesDialog(BuildContext ctx) async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: Text(
          _tr2(s, 'Import to Favourites', 'وارد کردن به علاقه‌مندی‌ها'),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _tr2(
                s,
                'Paste a bundle link (or config links). New configs are added to Favourites; ones already there are skipped.',
                'لینک بسته (یا لینک کانفیگ‌ها) را بچسبان. کانفیگ‌های جدید به علاقه‌مندی‌ها اضافه می‌شوند و تکراری‌ها رد می‌شوند.',
              ),
              style: TextStyle(fontSize: 13, color: mutedColor(context)),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctl,
              minLines: 3,
              maxLines: 6,
              decoration: InputDecoration(
                hintText: 'bundle://…',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.content_paste, size: 18),
                  tooltip: s.t('paste'),
                  onPressed: () async => ctl.text = await clip(),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx),
            child: Text(s.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dctx, ctl.text),
            child: Text(_tr2(s, 'Import', 'وارد کن')),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty || !ctx.mounted) return;
    final r = planFavoritesImport(
      text,
      existing: s.favorites,
      configJsonOf: s.configJsonOf,
    );
    if (r.newLinks.isNotEmpty) {
      s.favorites.addAll(r.newLinks);
      s.save();
    }
    toast(
      ctx,
      _tr2(
        s,
        'Added ${r.newLinks.length} to Favourites'
            '${r.duplicates > 0 ? ', ${r.duplicates} already there' : ''}'
            '${r.rejected > 0 ? ', ${r.rejected} could not be read' : ''}',
        '${r.newLinks.length} تا به علاقه‌مندی‌ها اضافه شد'
            '${r.duplicates > 0 ? '، ${r.duplicates} تا از قبل بود' : ''}'
            '${r.rejected > 0 ? '، ${r.rejected} تا خوانده نشد' : ''}',
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: s,
    builder: (ctx, _) {
      final q = query.trim().toLowerCase();
      final list = q.isEmpty
          ? [...s.favorites]
          : s.favorites.where((l) {
              final inf = linkInfo(l);
              return (inf['s'] ?? '').contains(q) ||
                  (inf['sp'] ?? '').contains(q);
            }).toList();
      Widget favTile(int i) {
        final l = list[i];
        final inf = linkInfo(l);
        return ListTile(
          key: ValueKey('fav|$l'),
          dense: true,
          onTap: () {
            s.connectFavorite(l);
            s.go(0);
            Navigator.popUntil(ctx, (r) => r.isFirst);
          },
          title: Text(
            inf['n']!.isEmpty ? inf['h']! : inf['n']!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${inf['p']}   ${inf['h']}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              pingStatus(s, l),
              // Decluttered row: everything lives in the
              // three-dot menu; only trash + drag stay out.
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert, size: 20),
                tooltip: s.t('more'),
                onSelected: (v) async {
                  if (v == 'remove') s.removeFavorite(l);
                  if (v == 'delay') {
                    if (_pingBlocked(ctx, s)) return;
                    PingFeedback.begin(s, [l]);
                    unawaited(s.testPings([l]));
                  }
                  if (v == 'speed') {
                    await s.connectLink(l);
                    if (ctx.mounted &&
                        s.engine.state.phase == Phase.connected) {
                      Navigator.push(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) => SpeedTestPage(s, autoStart: true),
                        ),
                      );
                    } else if (ctx.mounted) {
                      toast(
                        ctx,
                        _tr2(
                          s,
                          'Connect failed: speed test needs a connection',
                          'اتصال نشد: تست سرعت به اتصال نیاز دارد',
                        ),
                      );
                    }
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'remove',
                    child: Text(
                      _tr2(s, 'Remove from Favourites', 'حذف از علاقه‌مندی‌ها'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'delay',
                    child: Text(_tr2(s, 'Real Delay', 'تأخیر واقعی')),
                  ),
                  PopupMenuItem(value: 'speed', child: Text(s.t('speed_link'))),
                ],
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 20),
                tooltip: s.t('delete'),
                onPressed: () => s.removeFavorite(l),
              ),
              if (q.isEmpty)
                ReorderableDragStartListener(
                  index: i,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 2),
                    child: Icon(
                      Icons.drag_handle,
                      size: 20,
                      color: mutedColor(context),
                    ),
                  ),
                ),
            ],
          ),
        );
      }

      return Scaffold(
        appBar: AppBar(
          title: Text(s.t('favorites')),
          actions: [
            IconButton(
              icon: const Icon(Icons.file_download_outlined),
              tooltip: _tr2(s, 'Import link', 'وارد کردن لینک'),
              onPressed: () => _importFavoritesDialog(ctx),
            ),
            IconButton(
              icon: const Icon(Icons.inventory_2_outlined),
              tooltip: _tr2(s, 'Export link', 'خروجی لینک'),
              onPressed: list.isEmpty
                  ? null
                  : () => showShareLinkSheet(
                      ctx,
                      s,
                      title: s.t('favorites'),
                      link: encodeBundleLink(list, name: 'favorites'),
                    ),
            ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: TextField(
                decoration: InputDecoration(
                  hintText: '${s.t('searchfav')} (${list.length})',
                  prefixIcon: const Icon(Icons.search, size: 18),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                onChanged: (v) => _deb.run(() {
                  if (mounted) setState(() => query = v);
                }),
              ),
            ),
            if (list.isEmpty)
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          s.t('nofav'),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: mutedColor(context)),
                        ),
                        if (s.favorites.isEmpty) ...[
                          const SizedBox(height: 16),
                          FilledButton.tonalIcon(
                            icon: const Icon(
                              Icons.file_download_outlined,
                              size: 18,
                            ),
                            label: Text(
                              _tr2(
                                s,
                                'Import to Favourites',
                                'وارد کردن به علاقه‌مندی‌ها',
                              ),
                            ),
                            onPressed: () => _importFavoritesDialog(ctx),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            if (list.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        icon: s.testing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.speed, size: 18),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            s.testing
                                ? '${s.t('pingall')} ${s.pingDone}/${s.pingTotal}'
                                : s.t('pingall'),
                          ),
                        ),
                        onPressed: () async {
                          if (s.testing) {
                            s.cancelPingTest();
                            return;
                          }
                          if (_pingBlocked(ctx, s)) return;
                          // Every favorite row gets the spinner,
                          // then its own verdict or "unknown".
                          final rows = [...s.favorites];
                          PingFeedback.begin(s, rows);
                          await s.testFavorites();
                          if (!ctx.mounted) return;
                          final r = PingFeedback.summary(s, rows);
                          toast(
                            ctx,
                            _tr2(
                              s,
                              'Ping done: ${r.ok} ok, ${r.failed} failed, ${r.timeout} timeout${r.unknown > 0 ? ', ${r.unknown} not tested' : ''}',
                              'پینگ تمام شد: ${r.ok} سالم، ${r.failed} ناموفق، ${r.timeout} تایم‌اوت${r.unknown > 0 ? '، ${r.unknown} تست‌نشده' : ''}',
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.sort, size: 18),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(s.t('sortall')),
                        ),
                        onPressed: () {
                          s.sortFavorites();
                          toast(ctx, s.t('sortedall'));
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(s.t('deleteall')),
                        ),
                        onPressed: () async {
                          if (await confirm(ctx, s, s.t('favdelall')))
                            s.clearFavorites();
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: OutlinedButton.icon(
                        icon: const Icon(
                          Icons.cleaning_services_outlined,
                          size: 18,
                        ),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(s.t('deleteinvalid')),
                        ),
                        onPressed: () => deleteInvalidFlow(
                          ctx,
                          s,
                          s.favorites,
                          s.deleteInvalidFavorites,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                // Drag reorder only unfiltered, same rule
                // as the Servers list.
                child: q.isEmpty
                    ? ReorderableListView.builder(
                        buildDefaultDragHandles: false,
                        cacheExtent: 250,
                        itemCount: list.length,
                        onReorderItem: s.reorderFavorites,
                        itemBuilder: (_, i) => favTile(i),
                      )
                    : ListView.builder(
                        cacheExtent: 250,
                        addAutomaticKeepAlives: false,
                        itemCount: list.length,
                        itemBuilder: (_, i) => favTile(i),
                      ),
              ),
            ],
          ],
        ),
      );
    },
  );
}

/// Merged Servers tab: glass Configs | Subscriptions segments.
/// IndexedStack preserves each section's search/scroll/state.
class ServersHubPage extends StatefulWidget {
  const ServersHubPage(this.s, {super.key});
  final Store s;
  @override
  State<ServersHubPage> createState() => _ServersHubState();
}

class _ServersHubState extends State<ServersHubPage> {
  Store get s => widget.s;
  @override
  Widget build(BuildContext context) {
    final seg = s.serversSegment;
    final accent = Theme.of(context).colorScheme.primary;
    Widget segment(int i, String label, IconData icon) => Expanded(
      child: GestureDetector(
        onTap: () => setState(() => s.serversSegment = i),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: seg == i ? accent.withOpacity(.22) : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: seg == i ? accent.withOpacity(.7) : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 17,
                color: seg == i ? accent : mutedColor(context),
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: seg == i ? accent : mutedColor(context),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: GlassCard(
            radius: 16,
            padding: const EdgeInsets.all(4),
            child: Row(
              children: [
                segment(0, s.t('configs'), Icons.dns_outlined),
                segment(1, s.t('subs'), Icons.link),
              ],
            ),
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: seg,
            // Hidden segment: tickers muted (its page also
            // unsubscribes from the store, see below).
            children: [
              TickerMode(enabled: seg == 0, child: ServersPage(s)),
              TickerMode(enabled: seg == 1, child: SubsPage(s)),
            ],
          ),
        ),
      ],
    );
  }
}

class ServersPage extends StatefulWidget {
  const ServersPage(this.s, {super.key});
  final Store s;
  @override
  State<ServersPage> createState() => _ServersState();
}

class _ServersState extends State<ServersPage> {
  String query = '';
  final _deb = _Debouncer();
  Store get s => widget.s;

  @override
  void dispose() {
    _deb.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    // Hidden tab OR hidden segment: unsubscribed from the
    // store entirely; the _Gated/segment transition rebuild
    // re-subscribes on return. (Before, Subs rebuilt on every
    // store notify while Configs was showing, and vice versa.)
    listenable: s.tab == 1 && s.serversSegment == 0 ? s : _neverNotify,
    builder: (ctx, _) {
      final all = [...s.myLinks];
      final q = query.trim().toLowerCase();
      final list = q.isEmpty
          ? all
          : all.where((l) => (linkInfo(l)['s'] ?? '').contains(q)).toList();
      final chosen = list.where(s.sel.contains).toList();
      // v10.1.9: two rows of four equal buttons instead of a
      // wrapping pile, so the toolbar stays compact.
      Widget btn(IconData ic, String label, VoidCallback f) => Expanded(
        child: OutlinedButton.icon(
          onPressed: f,
          icon: Icon(ic, size: 16),
          label: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label, style: const TextStyle(fontSize: 12)),
          ),
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          ),
        ),
      );
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                Row(
                  children: [
                    btn(Icons.content_paste, s.t('paste'), () async {
                      final r = await s.addText(await clip());
                      if (ctx.mounted) toast(ctx, '${s.t('added')}: $r');
                    }),
                    btn(
                      Icons.file_upload_outlined,
                      s.t('importfile'),
                      () async {
                        try {
                          final file = await FilePicker.pickFile();
                          if (file == null) return;
                          String content;
                          try {
                            final bytes = await file.readAsBytes();
                            content = utf8.decode(bytes);
                          } catch (_) {
                            final path = file.path;
                            if (path == null) return;
                            content = await File(path).readAsString();
                          }
                          final r = await s.importFileText(content);
                          if (ctx.mounted) toast(ctx, '${s.t('imported')}: $r');
                        } catch (_) {
                          if (ctx.mounted) toast(ctx, s.t('filereadfail'));
                        }
                      },
                    ),
                    btn(Icons.qr_code_scanner, 'QR', () async {
                      final text = await pickQrText();
                      if (text == null) {
                        if (ctx.mounted)
                          toast(
                            ctx,
                            _tr2(s, 'No QR code found', 'QR پیدا نشد'),
                          );
                        return;
                      }
                      final r = await s.addText(text);
                      if (ctx.mounted) toast(ctx, '${s.t('added')}: $r');
                    }),
                    btn(
                      s.testing ? Icons.stop : Icons.speed,
                      s.testing ? '${s.pingDone}/${s.pingTotal}' : s.t('test'),
                      () {
                        if (s.testing) {
                          s.cancelPingTest();
                          return;
                        }
                        if (_pingBlocked(ctx, s)) return;
                        PingFeedback.begin(s, s.myLinks);
                        unawaited(s.testMy());
                      },
                    ),
                    btn(
                      Icons.copy,
                      s.t('copy'),
                      () => copyText(
                        ctx,
                        s,
                        (chosen.isEmpty ? list : chosen).join('\n'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    btn(
                      Icons.link,
                      s.t('subtext'),
                      () => copyText(
                        ctx,
                        s,
                        s.subText(chosen.isEmpty ? list : chosen),
                      ),
                    ),
                    btn(Icons.delete_outline, s.t('delete'), () async {
                      if (s.sel.isEmpty) {
                        toast(ctx, s.t('empty'));
                        return;
                      }
                      if (s.deleteConfirm &&
                          !await confirm(ctx, s, s.t('delete')))
                        return;
                      for (final l in s.sel.toList()) {
                        s.forgetLink(l);
                      }
                      s.myLinks.removeWhere(s.sel.contains);
                      s.sel.clear();
                      s.save();
                    }),
                    btn(
                      Icons.cleaning_services_outlined,
                      s.t('deleteinvalid'),
                      () => deleteInvalidFlow(
                        ctx,
                        s,
                        s.myLinks,
                        s.deleteInvalidMy,
                      ),
                    ),
                    btn(
                      Icons.delete_sweep_outlined,
                      s.t('deleteall'),
                      () async {
                        if (all.isNotEmpty &&
                            await confirm(ctx, s, s.t('deleteall'))) {
                          for (final l in all) {
                            s.forgetLink(l);
                          }
                          s.myLinks.clear();
                          s.sel.clear();
                          s.save();
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    decoration: InputDecoration(
                      hintText: s.t('searchservers'),
                      prefixIcon: const Icon(Icons.search, size: 18),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (v) => _deb.run(() {
                      if (mounted) setState(() => query = v);
                    }),
                  ),
                ),
                const SizedBox(width: 8),
                PopupMenuButton<String>(
                  onSelected: (v) =>
                      v == 'speed' ? s.sortBySpeed(s.myLinks) : s.sortMy(),
                  itemBuilder: (_) => [
                    PopupMenuItem(value: 'ping', child: Text(s.t('sort'))),
                    PopupMenuItem(
                      value: 'speed',
                      child: Text(s.t('sortspeed')),
                    ),
                  ],
                  child: IgnorePointer(
                    child: OutlinedButton.icon(
                      onPressed: () {},
                      icon: const Icon(Icons.sort, size: 16),
                      label: Text(
                        s.t('sort'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  TextButton.icon(
                    onPressed: list.isEmpty
                        ? null
                        : () {
                            s.sel.addAll(list);
                            s.save();
                          },
                    icon: const Icon(Icons.select_all, size: 16),
                    label: Text(s.t('selectall')),
                  ),
                  TextButton.icon(
                    onPressed: s.sel.isEmpty
                        ? null
                        : () {
                            s.sel.clear();
                            s.save();
                          },
                    icon: const Icon(Icons.deselect, size: 16),
                    label: Text(s.t('selectnone')),
                  ),
                  TextButton.icon(
                    onPressed: list.isEmpty
                        ? null
                        : () => showShareLinkSheet(
                            ctx,
                            s,
                            title: _tr2(
                              s,
                              'Configs bundle link',
                              'لینک بسته کانفیگ‌ها',
                            ),
                            link: encodeBundleLink(
                              chosen.isEmpty ? list : chosen,
                              name: 'configs',
                            ),
                          ),
                    icon: const Icon(Icons.inventory_2_outlined, size: 16),
                    label: Text(_tr2(s, 'Export link', 'خروجی لینک')),
                  ),
                  TextButton.icon(
                    onPressed: chosen.isEmpty
                        ? null
                        : () => showMoveConfigSheet(ctx, s, links: chosen),
                    icon: const Icon(Icons.drive_file_move_outline, size: 16),
                    label: Text(_tr2(s, 'Move', 'انتقال')),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    '${chosen.length} ${s.t('selectedcount')} / ${list.length}',
                    style: TextStyle(color: mutedColor(context), fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
          if (s.testing)
            LinearProgressIndicator(
              value: s.pingTotal == 0 ? null : s.pingDone / s.pingTotal,
            ),
          Expanded(
            child: list.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        s.t('empty'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: mutedColor(context)),
                      ),
                    ),
                  )
                // Drag reorder only on the unfiltered list, where
                // row indices are the stored order itself; a
                // search result must never rewrite that order.
                : q.isEmpty
                ? ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    cacheExtent: 250,
                    itemCount: list.length,
                    onReorderItem: s.reorderMyLinks,
                    itemBuilder: (_, i) => KeyedSubtree(
                      key: ValueKey('cfg|${list[i]}'),
                      child: cfgTile(ctx, s, list[i], dragIndex: i),
                    ),
                  )
                : ListView.builder(
                    cacheExtent: 250,
                    addAutomaticKeepAlives: false,
                    itemCount: list.length,
                    itemBuilder: (_, i) => cfgTile(ctx, s, list[i]),
                  ),
          ),
        ],
      );
    },
  );
}

// ---------------------------------------------------------------- subscriptions

Color barColor(BuildContext context, double left) => left > .5
    ? connectedGreenColor(context)
    : (left > .2 ? amberColor(context) : dangerColor(context));

class SubsPage extends StatefulWidget {
  const SubsPage(this.s, {super.key});
  final Store s;
  @override
  State<SubsPage> createState() => _SubsState();
}

class _SubsState extends State<SubsPage> {
  String query = '';
  final _deb = _Debouncer();
  // Subs whose config rows have been built at least once.
  // ExpansionTile children are constructed eagerly by the
  // caller, so a never-opened sub used to build up to 40
  // cfgTiles on every rebuild for nothing.
  final _everExpanded = <String>{};
  // Sub URL -> display host, parsed once (Uri.tryParse ran
  // per sub per rebuild before).
  final _hostCache = <String, String>{};
  Store get s => widget.s;

  @override
  void dispose() {
    _deb.dispose();
    super.dispose();
  }

  String _hostOf(String u) =>
      s.subNames[u] ?? (_hostCache[u] ??= Uri.tryParse(u)?.host ?? u);

  Widget _bars(SubInfo? i, String u) {
    if (i == null)
      return const Padding(
        padding: EdgeInsets.only(top: 6),
        child: LinearProgressIndicator(),
      );
    if (!i.known) return Text(s.t('nousage'));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final leftVol = i.total == 0
        ? 1.0
        : ((i.total - i.used) / i.total).clamp(0.0, 1.0);
    var leftTime = 1.0;
    if (i.expire != 0) {
      final first = s.subFirst[u] ?? now;
      final span = (i.expire - first) <= 0 ? 30 * 86400 : (i.expire - first);
      leftTime = ((i.expire - now) / span).clamp(0.0, 1.0);
    }
    final tl = i.timeLeft;
    Widget bar(String label, String value, double v) => Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                label,
                style: TextStyle(fontSize: 12, color: mutedColor(context)),
              ),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: v,
              minHeight: 7,
              color: barColor(context, v),
              backgroundColor: faintTrackColor(context),
            ),
          ),
        ],
      ),
    );
    return Column(
      children: [
        bar(
          s.t('volume'),
          i.total == 0
              ? s.t('unl')
              : '${fmtBytes(i.remaining ?? 0)} / ${fmtBytes(i.total)}',
          leftVol,
        ),
        bar(
          s.t('left'),
          tl == null ? s.t('unl') : '${tl.inDays} d ${tl.inHours % 24} h',
          leftTime,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: s.tab == 1 && s.serversSegment == 1 ? s : _neverNotify,
    builder: (ctx, _) {
      // One scan for the whole page. Before, _subMatches
      // scanned every config of every sub, then _sub filtered
      // the same configs again — and query.trim().toLowerCase()
      // ran per sub. Semantics unchanged: a sub shows when its
      // name/host matches or any config matches; a name match
      // shows all its configs.
      final q = query.trim().toLowerCase();
      final shownSubs = <String>[];
      final shownLinks = <String, List<String>>{};
      for (final u in s.mySubs) {
        final all = s.subLinks[u] ?? const <String>[];
        if (q.isEmpty) {
          shownSubs.add(u);
          shownLinks[u] = all;
          continue;
        }
        final nameMatch = (s.subNames[u] ?? '').toLowerCase().contains(q);
        final links = nameMatch
            ? all
            : all.where((l) => (linkInfo(l)['s'] ?? '').contains(q)).toList();
        if (nameMatch ||
            links.isNotEmpty ||
            _hostOf(u).toLowerCase().contains(q)) {
          shownSubs.add(u);
          shownLinks[u] = links;
        }
      }
      return ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 8,
              children: [
                FilledButton.icon(
                  icon: const Icon(Icons.add_link),
                  label: Text(s.t('addsub')),
                  onPressed: () => _addSubsDialog(ctx),
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('QR'),
                  onPressed: () async {
                    final text = await pickQrText();
                    if (text == null) {
                      if (ctx.mounted)
                        toast(ctx, _tr2(s, 'No QR code found', 'QR پیدا نشد'));
                      return;
                    }
                    final r = await s.addText(text);
                    if (ctx.mounted) toast(ctx, '${s.t('added')}: $r');
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.refresh),
                  label: Text(s.t('refresh')),
                  onPressed: s.refreshSubs,
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.playlist_add),
                  label: Text(s.t('createprofile')),
                  onPressed: () => _createProfileDialog(ctx),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: TextField(
              decoration: InputDecoration(
                hintText: s.t('searchsubs'),
                prefixIcon: const Icon(Icons.search, size: 18),
                isDense: true,
                border: const OutlineInputBorder(),
              ),
              onChanged: (v) => _deb.run(() {
                if (mounted) setState(() => query = v);
              }),
            ),
          ),
          // v10.1.9: bulk actions over every subscription, shown
          // only once at least one sub exists.
          if (s.mySubs.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: Icon(
                        s.testing ? Icons.stop : Icons.speed,
                        size: 16,
                      ),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          s.testing
                              ? '${s.t('stop')} ${s.pingDone}/${s.pingTotal}'
                              : s.t('pingall'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () async {
                        // While running, this button is Stop:
                        // cancel stops the current sub AND the
                        // loop never moves on to the next one.
                        if (s.testing) {
                          s.cancelPingTest();
                          return;
                        }
                        if (_pingBlocked(ctx, s)) return;
                        for (final u in List<String>.from(s.mySubs)) {
                          if ((s.subLinks[u] ?? []).isEmpty)
                            await s.refreshOneSub(u);
                          if (!ctx.mounted) return;
                          PingFeedback.begin(s, s.subLinks[u] ?? []);
                          await s.testSub(u);
                          if (s.pingCancelled) break;
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.sort, size: 16),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          s.t('sortall'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () {
                        for (final u in s.mySubs) {
                          s.sortSub(u);
                        }
                        toast(ctx, s.t('sortedall'));
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          s.t('deleteall'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () async {
                        if (await confirm(ctx, s, s.t('deleteall'))) {
                          for (final u in List<String>.from(s.mySubs)) {
                            s.removeSub(u);
                          }
                        }
                      },
                    ),
                  ),
                ],
              ),
            ),
          if (s.mySubs.isEmpty)
            Padding(
              padding: const EdgeInsets.all(32),
              child: Text(
                s.t('empty'),
                textAlign: TextAlign.center,
                style: TextStyle(color: mutedColor(context)),
              ),
            ),
          for (final u in shownSubs) _sub(ctx, u, shownLinks[u]!),
          // v10.1.9: the "create profile from selected servers"
          // flow is removed (it never worked well). Existing
          // profiles stay usable and deletable; the section
          // hides entirely when none exist.
          if (s.profiles.isNotEmpty) ...[
            const Divider(height: 32),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                s.t('profiles'),
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 16,
                ),
              ),
            ),
            for (final n in s.profiles.keys)
              ListTile(
                leading: Icon(
                  s.activeProfile == n
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                ),
                title: Text(n),
                subtitle: Text('${s.profiles[n]!.length}'),
                onTap: () {
                  s.activeProfile = s.activeProfile == n ? '' : n;
                  s.save();
                },
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: s.t('copy'),
                      onPressed: () =>
                          copyText(ctx, s, s.subText(s.profiles[n]!)),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: s.t('delete'),
                      onPressed: () {
                        s.profiles.remove(n);
                        if (s.activeProfile == n) s.activeProfile = '';
                        s.save();
                      },
                    ),
                  ],
                ),
              ),
          ],
        ],
      );
    },
  );

  /// v10.1.9: Add subscription now takes a whole pasted block:
  /// every sub URL in it is added (prose, commas, quotes and
  /// base64 blobs all handled by extractSubUrls) and then all
  /// subs refresh, so usage bars fill in.
  Future<void> _addSubsDialog(BuildContext ctx) async {
    final c = await clip();
    final ctl = TextEditingController(text: c.contains('http') ? c : '');
    final text = await showDialog<String>(
      context: ctx,
      builder: (_) => AlertDialog(
        title: Text(s.t('addsub')),
        content: TextField(
          controller: ctl,
          autofocus: true,
          minLines: 3,
          maxLines: 8,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
            child: Text(s.t('ok')),
          ),
        ],
      ),
    );
    if (text == null || text.isEmpty) return;
    final r = await s.addText(text);
    await s.refreshSubs();
    if (ctx.mounted) toast(ctx, '${s.t('added')}: $r');
  }

  /// v10.1.9: "Create profile" at the top adds a subscription
  /// with a custom name: a name field plus a link field. The
  /// name lands on the first URL (even when several are
  /// pasted); unnamed subs keep showing their URL host.
  Future<void> _createProfileDialog(BuildContext ctx) async {
    final nameCtl = TextEditingController();
    final urlCtl = TextEditingController();
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (_) => AlertDialog(
        title: Text(s.t('createprofile')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: s.t('subname'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: urlCtl,
              decoration: InputDecoration(
                labelText: s.t('suburl'),
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('ok')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final urls = extractSubUrls(urlCtl.text);
    if (urls.isEmpty) {
      if (ctx.mounted) toast(ctx, '${s.t('added')}: 0');
      return;
    }
    final name = nameCtl.text.trim();
    if (name.isNotEmpty) s.subNames[urls[0]] = name;
    var added = 0;
    final seen = s.mySubs.toSet();
    for (final u in urls) {
      if (seen.add(u)) {
        s.mySubs.add(u);
        added++;
      }
    }
    s.save();
    await s.refreshSubs();
    if (ctx.mounted) toast(ctx, '${s.t('added')}: $added');
  }

  Widget _sub(BuildContext ctx, String u, List<String> links) {
    final i = s.subInfo[u];
    final host = _hostOf(u);
    final used = s.activeSub == u && s.mode == 'personal';
    // v10.1.9: two compact rows instead of a wrapping pile.
    Widget act(IconData ic, String t, VoidCallback? f) => Expanded(
      child: OutlinedButton.icon(
        onPressed: f,
        icon: Icon(ic, size: 16),
        label: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(t, style: const TextStyle(fontSize: 12)),
        ),
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
        ),
      ),
    );
    Widget gap() => const SizedBox(width: 6);
    return selectable(
      s,
      ctx,
      used,
      Theme(
        data: Theme.of(ctx).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          // Keyed by sub: expanded state follows the sub when
          // search/reorder changes positions.
          key: ValueKey('sub|$u'),
          onExpansionChanged: (open) {
            if (open && !_everExpanded.contains(u)) {
              setState(() => _everExpanded.add(u));
            }
          },
          tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          leading: Icon(
            i != null && !i.usable
                ? Icons.error_outline
                : Icons.cloud_done_outlined,
            color: i != null && !i.usable ? dangerColor(context) : null,
          ),
          title: Text(
            '$host • ${links.length}${used ? '   •   ${s.t('inuse')}' : ''}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: _bars(i, u),
          childrenPadding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
          children: [
            Column(
              children: [
                Row(
                  children: [
                    // v10.1.9: Connect tries this sub's configs in
                    // their current list order (best-ping-first
                    // after Ping all + Sort all), one at a time.
                    act(
                      Icons.play_arrow,
                      s.t('connect'),
                      () => s.connectSubOrdered(u),
                    ),
                    gap(),
                    act(
                      s.testing ? Icons.stop : Icons.speed,
                      s.testing
                          ? '${s.t('stop')} ${s.pingDone}/${s.pingTotal}'
                          : s.t('testsub'),
                      s.testing
                          ? s.cancelPingTest
                          : () {
                              if (_pingBlocked(ctx, s)) return;
                              PingFeedback.begin(s, links);
                              unawaited(s.testSub(u));
                            },
                    ),
                    gap(),
                    act(
                      Icons.copy,
                      s.t('copyall'),
                      () => copyText(ctx, s, links.join('\n')),
                    ),
                    gap(),
                    act(
                      Icons.cleaning_services_outlined,
                      s.t('deleteinvalid'),
                      () => deleteInvalidFlow(
                        ctx,
                        s,
                        s.subLinks[u] ?? const [],
                        () => s.deleteInvalidSub(u),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    act(Icons.download, s.t('import'), () async {
                      final n = await s.importSub(u);
                      if (ctx.mounted) toast(ctx, '${s.t('added')}: $n');
                    }),
                    gap(),
                    act(
                      Icons.refresh,
                      s.t('refresh'),
                      () => s.refreshOneSub(u),
                    ),
                    gap(),
                    act(
                      Icons.inventory_2_outlined,
                      _tr2(s, 'Export link', 'خروجی لینک'),
                      links.isEmpty
                          ? null
                          : () => showShareLinkSheet(
                              ctx,
                              s,
                              title: host,
                              link: encodeBundleLink(links, name: host),
                            ),
                    ),
                    gap(),
                    act(Icons.delete_outline, s.t('delsub'), () async {
                      if (await confirm(ctx, s, s.t('delsub'))) s.removeSub(u);
                    }),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (links.isEmpty)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  s.t('nocfg'),
                  style: TextStyle(color: mutedColor(context)),
                ),
              ),
            // A large subscription (1000+ configs) must never be built all at once: past a
            // small count this switches to a bounded, truly lazy list instead of ExpansionTile's
            // plain children (which lays out every item as soon as it is expanded).
            // Never-opened subs build no rows at all.
            if (!_everExpanded.contains(u))
              const SizedBox.shrink()
            else if (links.isNotEmpty && links.length <= 40)
              for (final l in links) cfgTile(ctx, s, l, sub: u)
            else if (links.isNotEmpty)
              SizedBox(
                height: 420,
                child: ListView.builder(
                  cacheExtent: 200,
                  addAutomaticKeepAlives: false,
                  itemCount: links.length,
                  itemBuilder: (_, i) => cfgTile(ctx, s, links[i], sub: u),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- CDN setup

class CdnPage extends StatefulWidget {
  const CdnPage(this.s, {super.key});
  final Store s;
  @override
  State<CdnPage> createState() => _CdnState();
}

class _CdnState extends State<CdnPage> {
  late final cfg = TextEditingController(text: widget.s.cdnLinks.join('\n'));
  late final ip = TextEditingController(text: widget.s.cleanIp);
  late final host = TextEditingController(text: widget.s.frontHost);
  late final len = TextEditingController(text: widget.s.fragLen);
  late final itv = TextEditingController(text: widget.s.fragInt);
  late bool frag = widget.s.fragment;

  void _save() {
    final s = widget.s;
    s.cdnLinks = extractLinks(cfg.text);
    s.cleanIp = ip.text.trim();
    s.frontHost = host.text.trim();
    s.fragment = frag;
    s.fragLen = len.text.trim().isEmpty ? '100-200' : len.text.trim();
    s.fragInt = itv.text.trim().isEmpty ? '10-20' : itv.text.trim();
    s.save();
    Navigator.pop(context);
    s.startCdn();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    InputDecoration d(String l, [String? h]) => InputDecoration(
      labelText: l,
      helperText: h,
      helperMaxLines: 3,
      border: const OutlineInputBorder(),
    );
    return Scaffold(
      appBar: AppBar(title: Text(s.t('cdnsetup'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: cfg,
            minLines: 2,
            maxLines: 5,
            decoration: d(s.t('cdncfg'), s.t('cdncfg_h')),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: ip,
            decoration: d(s.t('cleanip'), s.t('clean_h')),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: host,
            decoration: d(s.t('fronthost'), s.t('clean_h')),
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(s.t('fragment')),
            subtitle: Text(s.t('fragment_h')),
            value: frag,
            onChanged: (v) => setState(() => frag = v),
          ),
          if (frag)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: len,
                    decoration: d(s.t('fraglen')),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: itv,
                    decoration: d(s.t('fragint')),
                  ),
                ),
              ],
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton(
            onPressed: _save,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Text(s.t('save')),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- tools

class ToolsPage extends StatefulWidget {
  const ToolsPage(this.s, {super.key});
  final Store s;
  @override
  State<ToolsPage> createState() => _ToolsState();
}

class _ToolsState extends State<ToolsPage> {
  late final ipCtl = TextEditingController(text: widget.s.cleanIp);
  late final hostCtl = TextEditingController(text: widget.s.frontHost);
  String myIp = '';
  bool myIpBusy = false;
  int _seenDataGen = -1;
  bool hostsExpanded = false;
  bool _hostsEverOpened = false;
  final _throttle = _RebuildThrottle();
  // allHosts dedupes+lowercases ~76 presets on every access;
  // cache it, keyed by the user-host count (imports append).
  List<String>? _hostsCache;
  int _hostsCacheKey = -1;
  // v1.0.7: IPs imported from a .txt file (session list, like the
  // scanner hits: the chosen clean IP persists, the list itself
  // does not need to).
  final importedIps = <String>[];
  final importedIpMs = <String, int>{};
  bool testingImported = false;

  /// Reads a picked .txt file as text, or null when cancelled or
  /// unreadable. Same pattern as the subscription file import.
  Future<String?> _pickTxt() async {
    try {
      final file = await FilePicker.pickFile();
      if (file == null) return null;
      try {
        final bytes = await file.readAsBytes();
        return utf8.decode(bytes);
      } catch (_) {
        final path = file.path;
        if (path == null) return null;
        return await File(path).readAsString();
      }
    } catch (_) {
      return null;
    }
  }

  Future<void> _importHosts() async {
    final text = await _pickTxt();
    if (text == null || !mounted) return;
    final n = widget.s.addUserHosts(text);
    if (mounted) toast(context, '${widget.s.t('added')}: $n');
  }

  Future<void> _importIps() async {
    final text = await _pickTxt();
    if (text == null || !mounted) return;
    final ipRe = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');
    final seen = <String>{};
    final out = <String>[];
    for (final token in text.split(RegExp(r'[\s,;]+'))) {
      final v = token.trim();
      if (v.isEmpty || !ipRe.hasMatch(v)) continue;
      final parts = v.split('.').map(int.tryParse).toList();
      if (parts.any((e) => e == null || e > 255)) continue;
      if (seen.add(v)) out.add(v);
      if (out.length >= 500) break;
    }
    setState(() {
      importedIps
        ..clear()
        ..addAll(out);
      importedIpMs.clear();
    });
    if (mounted) toast(context, '${widget.s.t('added')}: ${out.length}');
  }

  /// Real TLS probes of the imported IPs against the chosen SNI
  /// (the same probeIp the scanner uses): only IPs that answer
  /// Cloudflare's trace page are usable as clean IPs.
  Future<void> _testImportedIps() async {
    if (testingImported || importedIps.isEmpty) return;
    setState(() {
      testingImported = true;
      importedIpMs.clear();
    });
    final sni = hostCtl.text.trim().isEmpty
        ? 'speed.cloudflare.com'
        : hostCtl.text.trim();
    final queue = [...importedIps];
    var i = 0;
    Future<void> worker() async {
      while (i < queue.length) {
        final ip = queue[i++];
        final h = await probeIp(ip, sni);
        importedIpMs[ip] = h == null ? -1 : h.ms;
        // 8 workers reporting: batch page rebuilds.
        _throttle.poke(() {
          if (mounted) setState(() {});
        });
      }
    }

    try {
      await Future.wait(List.generate(8, (_) => worker()));
    } finally {
      if (mounted) setState(() => testingImported = false);
    }
  }

  Future<void> _myIp() async {
    if (myIpBusy) return;
    setState(() => myIpBusy = true);
    var out = '';
    try {
      for (final url in [
        'https://ipwho.is/',
        'https://api.ipify.org?format=json',
      ]) {
        final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
        try {
          // Timeout covers connect AND body read: a server
          // that accepts then stalls must not hang the check.
          final j = await () async {
            final r = await (await c.getUrl(Uri.parse(url))).close();
            final body = await r.transform(utf8.decoder).join();
            return (r.statusCode, jsonDecode(body));
          }().timeout(const Duration(seconds: 8));
          final data = j.$2;
          if (j.$1 == 200 &&
              data is Map &&
              data['success'] != false &&
              '${data['ip'] ?? ''}'.isNotEmpty) {
            out =
                '${data['ip']}${data['city'] == null ? '' : '  ${data['city']} ${data['country'] ?? ''}'}';
            break;
          }
        } catch (_) {
          // try the next endpoint
        } finally {
          c.close(force: true);
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          myIpBusy = false;
          // Via label: this fetch is direct (the app bypasses
          // its own tunnel), so it is the real IP even while
          // connected — never pose it as the exit IP.
          myIp = out.isEmpty
              ? widget.s.t('checkfailed')
              : '${_tr2(widget.s, 'Real IP (direct, not via VPN)', 'IP واقعی (مستقیم، نه از VPN)')}: $out';
        });
      }
    }
  }

  @override
  void dispose() {
    _throttle.dispose();
    ipCtl.dispose();
    hostCtl.dispose();
    super.dispose();
  }

  Widget _importedTile(BuildContext context, Store s, String ip) => ListTile(
    dense: true,
    contentPadding: EdgeInsets.zero,
    title: Text(ip, style: const TextStyle(fontWeight: FontWeight.w700)),
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          importedIpMs[ip] == null
              ? ''
              : (importedIpMs[ip]! < 0
                    ? s.t('noreply')
                    : '${importedIpMs[ip]} ms'),
          style: TextStyle(
            color: importedIpMs[ip] != null && importedIpMs[ip]! < 0
                ? dangerColor(context)
                : null,
          ),
        ),
        IconButton(
          tooltip: s.t('useip'),
          icon: Icon(
            s.cleanIp == ip ? Icons.check_circle : Icons.check_circle_outline,
          ),
          onPressed: () {
            ipCtl.text = ip;
            s.cleanIp = ip;
            s.save();
          },
        ),
      ],
    ),
    onTap: () => copyText(context, s, ip),
  );

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    if (_seenDataGen != s.dataGeneration) {
      _seenDataGen = s.dataGeneration;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          ipCtl.text = s.cleanIp;
          hostCtl.text = s.frontHost;
          myIp = '';
          importedIps.clear();
          importedIpMs.clear();
        });
      });
    }
    if (_hostsCacheKey != s.userHosts.length) {
      _hostsCacheKey = s.userHosts.length;
      _hostsCache = s.allHosts;
    }
    final hosts = _hostsCache!;
    final healthyHosts = hosts.where((h) => (s.hostMs[h] ?? -1) > 0).toList()
      ..sort((a, b) => s.hostMs[a]!.compareTo(s.hostMs[b]!));
    final healthyImported =
        importedIps.where((ip) => (importedIpMs[ip] ?? -1) > 0).toList()
          ..sort((a, b) => importedIpMs[a]!.compareTo(importedIpMs[b]!));
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // 1) Connect / chain / share
        _group(
          context,
          s,
          Icons.power_settings_new,
          s.t('tools_g_connect'),
          s.t('tools_g_connect_d'),
          [
            _toolTile(
              context,
              Icons.qr_code_2_outlined,
              _tr2(s, 'QR Code studio', 'استودیو QR'),
              _tr2(
                s,
                'Make a QR from any text/config, or read one from an image.',
                'از هر متن یا کانفیگ QR بساز، یا از عکس بخون.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => QrStudioPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.travel_explore_outlined,
              _tr2(s, 'IP location lookup', 'موقعیت آی‌پی'),
              _tr2(
                s,
                'Enter an IP: country, city, ISP and timezone.',
                'آی‌پی بده: کشور، شهر، ISP و منطقه زمانی.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => IpLookupPage(s)),
              ),
            ),
            const Divider(height: 28),
            _subHead(s.t('cat_fronting'), s.t('cat_fronting_d')),
            TextField(
              controller: ipCtl,
              decoration: InputDecoration(
                labelText: s.t('cleanip'),
                border: const OutlineInputBorder(),
              ),
              onChanged: (v) {
                s.cleanIp = v.trim();
                s.save();
              },
            ),
            const SizedBox(height: 10),
            TextField(
              controller: hostCtl,
              decoration: InputDecoration(
                labelText: s.t('fronthost'),
                border: const OutlineInputBorder(),
              ),
              onChanged: (v) {
                s.frontHost = v.trim();
                s.save();
              },
            ),
            const Divider(height: 28),
            _toolTile(
              context,
              Icons.link_outlined,
              s.t('chain'),
              s.t('tools_chain_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => ChainPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.share_outlined,
              s.t('sharevpn'),
              s.t('tools_share_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => ShareVpnPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.inventory_2_outlined,
              _tr2(s, 'Share links', 'لینک‌های اشتراک'),
              _tr2(
                s,
                'Export/import chain, JSON, bundle and Psiphon links.',
                'خروجی/ورودی لینک زنجیره، JSON، بسته و سایفون.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => ShareLinksPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.auto_awesome_outlined,
              _tr2(s, 'Smart group & routing', 'گروه هوشمند و مسیریابی'),
              _tr2(
                s,
                'Connect the fastest config of a group; export/import a routing profile link.',
                'سریع‌ترین کانفیگ یک گروه را وصل کن؛ لینک پروفایل مسیریابی خروجی/ورودی بگیر.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => SmartToolsPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.send_outlined,
              _tr2(s, 'Telegram proxy', 'پروکسی تلگرام'),
              _tr2(
                s,
                'Your own MTProto proxies: add, TCP-test, copy t.me/tg links.',
                'پروکسی‌های MTProto خودت: اضافه کن، تست TCP بگیر، لینک t.me/tg کپی کن.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => TelegramProxyPage(s)),
              ),
            ),
          ],
        ),
        // 2) Scan / find
        _group(
          context,
          s,
          Icons.radar,
          s.t('tools_g_scan'),
          s.t('tools_g_scan_d'),
          [
            _subHead(s.t('cat_scan'), s.t('cat_scan_d')),
            Wrap(
              spacing: 8,
              children: [
                for (final c in ['Cloudflare', 'Fastly', 'Akamai'])
                  ChoiceChip(
                    label: Text(c),
                    selected: s.scanCdn == c,
                    onSelected: s.scanning
                        ? null
                        : (_) {
                            s.scanCdn = c;
                            s.refresh();
                          },
                  ),
              ],
            ),
            Row(
              children: [
                DropdownButton<int>(
                  value: s.scanCount,
                  items: [
                    for (final n in [100, 300, 600, 1000])
                      DropdownMenuItem(value: n, child: Text('$n IP')),
                  ],
                  onChanged: s.scanning
                      ? null
                      : (v) {
                          s.scanCount = v!;
                          s.refresh();
                        },
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: TextButton.icon(
                    onPressed: s.scanning ? null : s.updateRanges,
                    icon: const Icon(Icons.cloud_download_outlined, size: 18),
                    label: Text(
                      s.t('updateranges'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                FilledButton(
                  onPressed: s.scanning ? s.stopScan : s.runScan,
                  child: Text(s.scanning ? s.t('stop') : s.t('start')),
                ),
              ],
            ),
            Text(
              s.rangesInfo(s.scanCdn),
              style: TextStyle(color: mutedColor(context), fontSize: 11),
            ),
            if (s.scanCdn != 'Cloudflare')
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _tr2(
                    s,
                    'Edge scan: resolves real edge hostnames on your network, probes their neighbourhood plus the published ranges, and keeps only IPs whose TLS certificate validates and that answer repeatedly. Use a found IP only with a config whose host is on the same CDN.',
                    'اسکن لبه: هاست‌های واقعی لبه را روی شبکه تو resolve می‌کند، همسایگی‌شان و رنج‌های منتشرشده را تست می‌کند و فقط آی‌پی‌هایی را نگه می‌دارد که گواهی TLSشان معتبر است و مکرر جواب می‌دهند. آی‌پی پیدا‌شده را فقط با کانفیگی استفاده کن که هاستش روی همان CDN است.',
                  ),
                  style: TextStyle(color: mutedColor(context), fontSize: 11),
                ),
              ),
            if (s.scanning) ...[
              const SizedBox(height: 6),
              Text(
                s.t('stage${s.scanStageNo}'),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              LinearProgressIndicator(
                value: s.scanTotal == 0 ? null : s.scanDone / s.scanTotal,
              ),
            ],
            if (s.scanHits.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    icon: const Icon(Icons.check_circle_outline, size: 18),
                    label: Text(s.t('usebest')),
                    onPressed: () {
                      ipCtl.text = s.scanHits.first.ip;
                      s.cleanIp = s.scanHits.first.ip;
                      s.save();
                    },
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.copy, size: 18),
                    label: Text(s.t('copytop')),
                    onPressed: () => copyText(
                      context,
                      s,
                      s.scanHits.take(20).map((h) => h.ip).join('\n'),
                    ),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.verified_outlined, size: 18),
                    label: Text(s.validatingScan ? '...' : s.t('validate')),
                    onPressed: s.validatingScan ? null : s.validateScanHits,
                  ),
                ],
              ),
              // Long result list: collapsed until a scan actually
              // produces hits, then it opens once (key flip) and the
              // user can fold it away again.
              ExpansionTile(
                key: ValueKey('scan-hits-${s.scanHits.isNotEmpty}'),
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                shape: const Border(),
                collapsedShape: const Border(),
                initiallyExpanded: true,
                title: Text(
                  '${s.t('scanresults')} (${s.scanHits.length})',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
                children: [
                  for (final h in s.scanHits.take(30))
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        h.ip,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        '${h.cdn}${h.colo.isEmpty ? '' : ' ${h.colo}'}    ${h.ok}/${h.tries}${h.mbps == null ? '' : '    ${h.mbps!.toStringAsFixed(1)} Mbps'}${h.realMs == null ? '' : (h.realMs! > 0 ? '    ${s.t('realms')} ${h.realMs} ms' : '    ${s.t('realnotraffic')}')}',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('${h.ms} ms'),
                          IconButton(
                            tooltip: s.t('useip'),
                            icon: Icon(
                              s.cleanIp == h.ip
                                  ? Icons.check_circle
                                  : Icons.check_circle_outline,
                            ),
                            onPressed: () {
                              ipCtl.text = h.ip;
                              s.cleanIp = h.ip;
                              s.save();
                            },
                          ),
                        ],
                      ),
                      onTap: () => copyText(context, s, h.ip),
                    ),
                ],
              ),
            ],
            const Divider(height: 28),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.file_upload_outlined, size: 18),
                  label: Text(s.t('importips')),
                  onPressed: _importIps,
                ),
                if (importedIps.isNotEmpty)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.speed, size: 18),
                    label: Text(testingImported ? '...' : s.t('testimported')),
                    onPressed: testingImported ? null : _testImportedIps,
                  ),
                if (healthyImported.isNotEmpty)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.copy, size: 18),
                    label: Text(s.t('copyhealthy')),
                    onPressed: () =>
                        copyText(context, s, healthyImported.join('\n')),
                  ),
              ],
            ),
            if (importedIps.isNotEmpty)
              ExpansionTile(
                key: ValueKey('imported-ips-${importedIps.isNotEmpty}'),
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                shape: const Border(),
                collapsedShape: const Border(),
                initiallyExpanded: true,
                title: Text(
                  '${s.t('importedips')} (${importedIps.length})',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
                children: [
                  // Up to 500 imported IPs: past a small count
                  // this is a bounded lazy list, not 500 tiles
                  // laid out inside the page scroll.
                  if (importedIps.length <= 40)
                    for (final ip in importedIps) _importedTile(context, s, ip)
                  else
                    SizedBox(
                      height: 420,
                      child: ListView.builder(
                        cacheExtent: 200,
                        addAutomaticKeepAlives: false,
                        itemCount: importedIps.length,
                        itemBuilder: (_, i) =>
                            _importedTile(context, s, importedIps[i]),
                      ),
                    ),
                ],
              ),
            const Divider(height: 28),
            // Host / SNI finder: the grid is the longest block on the
            // tab, so it stays folded until asked for.
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              shape: const Border(),
              collapsedShape: const Border(),
              leading: const Icon(Icons.dns_outlined),
              title: Text(
                '${s.t('cat_hosts')} (${hosts.length})',
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 15,
                ),
              ),
              subtitle: Text(
                s.t('cat_hosts_d'),
                style: TextStyle(color: mutedColor(context), fontSize: 12),
              ),
              initiallyExpanded: hostsExpanded,
              onExpansionChanged: (v) {
                hostsExpanded = v;
                if (v && !_hostsEverOpened) {
                  setState(() => _hostsEverOpened = true);
                }
              },
              // The grid (76+ cells) is only constructed after
              // the section is first opened; before, every
              // Tools rebuild built all of it while folded.
              children: !_hostsEverOpened
                  ? const []
                  : [
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.t('hostgrid_d'),
                              style: TextStyle(
                                color: mutedColor(context),
                                fontSize: 12,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                FilledButton.icon(
                                  icon: const Icon(Icons.travel_explore),
                                  label: Text(
                                    s.hostTesting ? '...' : s.t('hosttest'),
                                  ),
                                  onPressed: s.hostTesting
                                      ? null
                                      : () async {
                                          await s.testHosts();
                                          hostCtl.text = s.frontHost;
                                        },
                                ),
                                OutlinedButton.icon(
                                  icon: const Icon(
                                    Icons.file_upload_outlined,
                                    size: 18,
                                  ),
                                  label: Text(s.t('importfile')),
                                  onPressed: _importHosts,
                                ),
                                if (healthyHosts.isNotEmpty)
                                  OutlinedButton.icon(
                                    icon: const Icon(Icons.copy, size: 18),
                                    label: Text(s.t('copyhealthy')),
                                    onPressed: () => copyText(
                                      context,
                                      s,
                                      healthyHosts.join('\n'),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            GridView.count(
                              crossAxisCount: 5,
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              mainAxisSpacing: 6,
                              crossAxisSpacing: 6,
                              childAspectRatio: 0.9,
                              children: [
                                for (final h in hosts)
                                  InkWell(
                                    onTap: () {
                                      hostCtl.text = h;
                                      s.frontHost = h;
                                      s.save();
                                    },
                                    borderRadius: BorderRadius.circular(8),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 2,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: s.frontHost == h
                                              ? Theme.of(context)
                                                    .colorScheme
                                                    .primary
                                              : Theme.of(context)
                                                    .colorScheme
                                                    .onSurface
                                                    .withValues(alpha: .15),
                                        ),
                                        color: s.frontHost == h
                                            ? Theme.of(context)
                                                  .colorScheme
                                                  .primary
                                                  .withValues(alpha: .12)
                                            : null,
                                      ),
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            s.hostMs[h] == null
                                                ? Icons.circle_outlined
                                                : (s.hostMs[h]! < 0
                                                      ? Icons.cancel
                                                      : Icons.check_circle),
                                            size: 14,
                                            color: s.hostMs[h] == null
                                                ? mutedColor(context)
                                                : (s.hostMs[h]! < 0
                                                      ? dangerColor(context)
                                                      : connectedGreenColor(
                                                          context,
                                                        )),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            h,
                                            textAlign: TextAlign.center,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(fontSize: 9),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
            ),
          ],
        ),
        // 3) Test / check
        _group(
          context,
          s,
          Icons.fact_check_outlined,
          s.t('tools_g_test'),
          s.t('tools_g_test_d'),
          [
            _subHead(s.t('cat_checks'), s.t('cat_checks_d')),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.bug_report_outlined),
                  label: Text(s.t('selftest')),
                  onPressed: () async {
                    final r = await s.selfTest();
                    if (context.mounted) toast(context, r);
                  },
                ),
                OutlinedButton.icon(
                  icon: myIpBusy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.public),
                  label: Text(s.t('myip')),
                  onPressed: myIpBusy ? null : _myIp,
                ),
              ],
            ),
            if (myIp.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  myIp,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            const Divider(height: 28),
            _toolTile(
              context,
              Icons.dns_outlined,
              s.t('dnstest'),
              s.t('dnstest_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => DnsTestPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.language_outlined,
              s.t('domaincheck'),
              s.t('domaincheck_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => DomainCheckPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.radar_outlined,
              s.t('portcheck'),
              s.t('portcheck_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => PortCheckPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.shield_outlined,
              s.t('cat_leak'),
              s.t('cat_leak_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => LeakTestPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.dns_outlined,
              _tr2(s, 'DNS Scanner', 'اسکنر DNS'),
              _tr2(
                s,
                'Scan DNS servers by IP/CIDR, validated answers, use the best.',
                'اسکن سرورهای DNS با آی‌پی/رنج، پاسخ بررسی‌شده، استفاده از بهترین.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => DnsScannerPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.travel_explore_outlined,
              _tr2(s, 'IP Scanner', 'اسکنر آی‌پی'),
              _tr2(
                s,
                'Akamai/Fastly/Bunny/Cloudflare/Masque/WARP/Custom clean-IP scan with certificate check.',
                'اسکن آی‌پی تمیز Akamai/Fastly/Bunny/Cloudflare/Masque/WARP/سفارشی با بررسی گواهی.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => IpScannerPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.auto_fix_high_outlined,
              _tr2(s, 'Extra tools', 'ابزارهای اضافه'),
              _tr2(
                s,
                'Ads/malicious blocking, geo files, anti-censorship update, free configs, WARP/MASQUE/YouTube entries.',
                'مسدودسازی تبلیغ/مخرب، فایل‌های ژئو، به‌روزرسانی ضد فیلتر، کانفیگ رایگان، ورودی WARP/MASQUE/یوتیوب.',
              ),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => ExtraToolsPage(s)),
              ),
            ),
          ],
        ),
        // 4) Convert
        _group(
          context,
          s,
          Icons.swap_horiz_outlined,
          s.t('tools_g_convert'),
          s.t('tools_g_convert_d'),
          [
            _toolTile(
              context,
              Icons.swap_horiz_outlined,
              s.t('vlessmod'),
              s.t('vlessmod_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => VlessModifierPage(s)),
              ),
            ),
            _toolTile(
              context,
              Icons.code_outlined,
              s.t('cat_codec'),
              s.t('cat_codec_d'),
              () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => CodecPage(s)),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// One Tools group: a glass card with a header and its tools.
  Widget _group(
    BuildContext context,
    Store s,
    IconData icon,
    String title,
    String desc,
    List<Widget> children,
  ) => Container(
    margin: const EdgeInsets.only(bottom: 16),
    decoration: glassDecoration(context),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primary
                      .withValues(alpha: .14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  icon,
                  size: 20,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 16,
                      ),
                    ),
                    Text(
                      desc,
                      style: TextStyle(
                        color: mutedColor(context),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          ...children,
        ],
      ),
    ),
  );

  Widget _subHead(String title, String desc) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
        ),
        const SizedBox(height: 2),
        Text(desc, style: TextStyle(color: mutedColor(context), fontSize: 12)),
      ],
    ),
  );

  /// A tool that opens its own page: icon, name, what it does.
  Widget _toolTile(
    BuildContext context,
    IconData icon,
    String title,
    String desc,
    VoidCallback onTap,
  ) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(14),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: .07),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  desc,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: mutedColor(context), fontSize: 12),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Icon(
            Icons.chevron_right,
            color: Theme.of(context).colorScheme.onSurface
                .withValues(alpha: .45),
          ),
        ],
      ),
    ),
  );
}

// ---------------------------------------------------------------- apps

class AppsPage extends StatefulWidget {
  const AppsPage(this.s, {super.key});
  final Store s;
  @override
  State<AppsPage> createState() => _AppsState();
}

class _AppsState extends State<AppsPage> {
  String q = '', filter = 'user';
  final _deb = _Debouncer();
  // pkg -> lowercase "name\npkg" search haystack, built once
  // per app instead of two toLowerCase() per app per rebuild
  // (q.toLowerCase() also ran inside the filter loop).
  final _hay = <String, String>{};

  @override
  void dispose() {
    _deb.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    widget.s.loadApps();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return ListenableBuilder(
      listenable: s,
      builder: (ctx, _) {
        final accent = Theme.of(ctx).colorScheme.primary;
        final all = s.apps;
        final k = q.trim().toLowerCase();
        final shown = all.where((a) {
          if (filter == 'user' && a.system) return false;
          if (filter == 'system' && !a.system) return false;
          if (filter == 'sel' && !s.appSet.contains(a.pkg)) return false;
          if (k.isEmpty) return true;
          final hay = _hay[a.pkg] ??=
              '${a.name.toLowerCase()}\n${a.pkg.toLowerCase()}';
          return hay.contains(k);
        }).toList();
        Widget mode(String m, String label, IconData ic) => Expanded(
          child: GestureDetector(
            onTap: () {
              s.appMode = m;
              s.save();
            },
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 250),
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: s.appMode == m
                    ? accent.withOpacity(.2)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: s.appMode == m ? accent : Colors.transparent,
                ),
              ),
              child: Column(
                children: [
                  Icon(
                    ic,
                    size: 20,
                    color: s.appMode == m ? accent : mutedColor(context),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: s.appMode == m ? accent : mutedColor(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        return Scaffold(
          appBar: AppBar(
            title: Text(s.t('apps')),
            actions: [
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: s.t('refresh'),
                onPressed: () => s.loadApps(force: true),
              ),
            ],
          ),
          body: Column(
            children: [
              Container(
                margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: Theme.of(ctx).cardColor,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: Theme.of(ctx).colorScheme.onSurface.withOpacity(.12),
                  ),
                ),
                child: Row(
                  children: [
                    mode('all', s.t('apps_all'), Icons.public),
                    mode('only', s.t('apps_only'), Icons.filter_alt_outlined),
                    mode('except', s.t('apps_except'), Icons.block),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: TextField(
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: s.t('search'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    isDense: true,
                  ),
                  onChanged: (v) => _deb.run(() {
                    if (mounted) setState(() => q = v);
                  }),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Row(
                  children: [
                    for (final f in [
                      ['user', s.t('userapps')],
                      ['system', s.t('sysapps')],
                      ['sel', '${s.t('chosen')} (${s.appSet.length})'],
                    ])
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 8),
                        child: ChoiceChip(
                          label: Text(f[1]),
                          selected: filter == f[0],
                          onSelected: (_) => setState(() => filter = f[0]),
                        ),
                      ),
                    const Spacer(),
                    TextButton(
                      onPressed: () {
                        s.appSet.addAll(shown.map((a) => a.pkg));
                        s.save();
                      },
                      child: Text(s.t('selectall')),
                    ),
                    TextButton(
                      onPressed: () {
                        s.appSet.clear();
                        s.save();
                      },
                      child: Text(s.t('clearsel')),
                    ),
                  ],
                ),
              ),
              if (s.appsLoading) const LinearProgressIndicator(),
              Expanded(
                child: shown.isEmpty && !s.appsLoading
                    ? Center(
                        child: Text(
                          s.t('empty'),
                          style: TextStyle(color: mutedColor(context)),
                        ),
                      )
                    : ListView.builder(
                        cacheExtent: 250,
                        addAutomaticKeepAlives: false,
                        itemCount: shown.length,
                        itemBuilder: (_, i) {
                          final a = shown[i];
                          final on = s.appSet.contains(a.pkg);
                          return Container(
                            margin: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Theme.of(ctx).cardColor,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: on
                                    ? accent
                                    : Theme.of(ctx).colorScheme.onSurface
                                          .withOpacity(.12),
                                width: on ? 2 : 1,
                              ),
                            ),
                            child: ListTile(
                              dense: true,
                              leading: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: Image.memory(
                                  a.icon,
                                  width: 40,
                                  height: 40,
                                  // Icons arrive up to 192px;
                                  // decode near display size.
                                  cacheWidth: 120,
                                  gaplessPlayback: true,
                                ),
                              ),
                              title: Text(
                                a.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              subtitle: Text(
                                a.pkg,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11),
                              ),
                              trailing: Switch(
                                value: on,
                                onChanged: (v) {
                                  v
                                      ? s.appSet.add(a.pkg)
                                      : s.appSet.remove(a.pkg);
                                  s.save();
                                },
                              ),
                              onTap: () {
                                on
                                    ? s.appSet.remove(a.pkg)
                                    : s.appSet.add(a.pkg);
                                s.save();
                              },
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
}

// ---------------------------------------------------------------- settings & logs

class SettingsPage extends StatefulWidget {
  const SettingsPage(this.s, {super.key});
  final Store s;

  @override
  State<SettingsPage> createState() => _SettingsState();
}

class _SettingsState extends State<SettingsPage> {
  Store get s => widget.s;

  final _search = TextEditingController();
  late final _testUrl = TextEditingController(text: s.testUrl);
  late final _delayTimeout = TextEditingController(
    text: '${s.delayTimeoutSec}',
  );
  late final _bypass = TextEditingController(text: s.bypass);
  late final _cleanIp = TextEditingController(text: s.cleanIp);
  late final _frontHost = TextEditingController(text: s.frontHost);
  late final _fragLen = TextEditingController(text: s.fragLen);
  late final _fragInt = TextEditingController(text: s.fragInt);
  late final _aiRemote = TextEditingController(text: s.aiRemoteUrl);
  late final _cfAccount = TextEditingController(text: s.cfAccountId);
  late final _cfKey = TextEditingController(text: s.cfApiKey);
  late final _ech = TextEditingController(text: s.echConfig);
  late final _ciphers = TextEditingController(text: s.cipherSuites);

  String _query = '';
  String _queryLower = '';
  final _deb = _Debouncer();
  // Section id -> lowercase title+desc+keywords for the
  // current language; rebuilt only when the language flips.
  final _sectionHay = <String, String>{};
  String _sectionHayLang = '';
  bool _dirtyConnection = false;
  bool _showCfKey = false;
  bool _warpBusy = false;
  bool _updateBusy = false;
  int _seenDataGen = -1;

  /// After reset/restore the store values changed under the
  /// persistent Settings page: refresh every controller so a
  /// later Apply cannot write pre-reset values back.
  void _refreshControllers() {
    _testUrl.text = s.testUrl;
    _delayTimeout.text = '${s.delayTimeoutSec}';
    _bypass.text = s.bypass;
    _cleanIp.text = s.cleanIp;
    _frontHost.text = s.frontHost;
    _fragLen.text = s.fragLen;
    _fragInt.text = s.fragInt;
    _aiRemote.text = s.aiRemoteUrl;
    _cfAccount.text = s.cfAccountId;
    _cfKey.text = s.cfApiKey;
    _ech.text = s.echConfig;
    _ciphers.text = s.cipherSuites;
    _dirtyConnection = false;
  }

  @override
  void dispose() {
    _deb.dispose();
    for (final c in [
      _search,
      _testUrl,
      _delayTimeout,
      _bypass,
      _cleanIp,
      _frontHost,
      _fragLen,
      _fragInt,
      _aiRemote,
      _cfAccount,
      _cfKey,
      _ech,
      _ciphers,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  bool get _connected =>
      s.engine.state.phase == Phase.connected ||
      s.psiphon.state.phase == PsiphonPhase.connected ||
      s.psiComboActive;
  bool get _busy =>
      s.engine.state.phase == Phase.searching ||
      s.engine.state.phase == Phase.testing ||
      s.engine.state.phase == Phase.connecting ||
      s.engine.state.phase == Phase.switching ||
      s.psiphon.state.phase == PsiphonPhase.connecting ||
      s.psiComboBusy;

  void _changed({bool connection = false}) {
    s.save();
    if (connection && _connected && mounted) {
      setState(() => _dirtyConnection = true);
    }
  }

  bool _matches(String id, String words) {
    if (_queryLower.isEmpty) return true;
    if (_sectionHayLang != s.lang) {
      _sectionHayLang = s.lang;
      _sectionHay.clear();
    }
    final hay = _sectionHay[id] ??= words.toLowerCase();
    return hay.contains(_queryLower);
  }

  Widget _section({
    required String id,
    required IconData icon,
    required Color color,
    required String title,
    required String desc,
    required String keywords,
    required List<Widget> children,
    bool expanded = false,
  }) {
    if (!_matches(id, '$title $desc $keywords')) return const SizedBox.shrink();
    final iconColor = readableAccent(context, color);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      // Side included: overriding the theme shape without it
      // dropped the card border entirely (invisible in light).
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: cardBorderColor(context)),
      ),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        key: ValueKey('settings-$id-${_query.isEmpty ? 'browse' : 'search'}'),
        initiallyExpanded: expanded || _query.trim().isNotEmpty,
        tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        leading: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: iconColor.withOpacity(.16),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Icon(icon, color: iconColor),
        ),
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16),
        ),
        subtitle: Text(
          desc,
          style: TextStyle(
            color: mutedColor(context),
            fontSize: 12,
            height: 1.35,
          ),
        ),
        children: children,
      ),
    );
  }

  Widget _switch({
    required IconData icon,
    required String title,
    required String desc,
    required bool value,
    required ValueChanged<bool> onChanged,
    bool connection = false,
  }) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    secondary: Icon(icon),
    title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
    subtitle: Text(
      desc,
      style: TextStyle(color: mutedColor(context), fontSize: 12, height: 1.35),
    ),
    value: value,
    onChanged: _busy && connection
        ? null
        : (v) {
            onChanged(v);
            _changed(connection: connection);
          },
  );

  Widget _nav({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Widget? trailing,
  }) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon),
    title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
    subtitle: Text(
      subtitle,
      style: TextStyle(color: mutedColor(context), fontSize: 12, height: 1.35),
    ),
    trailing: trailing ?? const Icon(Icons.chevron_right),
    onTap: onTap,
  );

  Widget _field({
    required TextEditingController controller,
    required String label,
    String? helper,
    required VoidCallback onApply,
    bool obscure = false,
    TextInputType? keyboardType,
    int maxLines = 1,
    Widget? suffix,
  }) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            controller: controller,
            obscureText: obscure,
            keyboardType: keyboardType,
            minLines: 1,
            maxLines: maxLines,
            textDirection: TextDirection.ltr,
            decoration: InputDecoration(
              labelText: label,
              helperText: helper,
              helperMaxLines: 3,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              suffixIcon: suffix,
            ),
            onSubmitted: (_) => onApply(),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton.tonal(onPressed: onApply, child: Text(s.t('set_apply'))),
      ],
    ),
  );

  Widget _chips(
    List<({String value, String label, IconData? icon})> options,
    String selected,
    ValueChanged<String> onSelected, {
    bool connection = false,
  }) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      for (final o in options)
        ChoiceChip(
          avatar: o.icon == null ? null : Icon(o.icon, size: 17),
          label: Text(o.label),
          selected: selected == o.value,
          onSelected: _busy && connection
              ? null
              : (_) {
                  onSelected(o.value);
                  _changed(connection: connection);
                },
        ),
    ],
  );

  /// Full-width segmented control (glass pill, accent fill on
  /// the selected segment) — the Real delay type / cold-warm rows.
  Widget _segmented(
    List<({String value, String label})> options,
    String selected,
    ValueChanged<String> onSelected,
  ) => Container(
    padding: const EdgeInsets.all(4),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest
          .withOpacity(.55),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: cardBorderColor(context)),
    ),
    child: Row(
      children: [
        for (final o in options)
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () {
                onSelected(o.value);
                s.syncDelaySettings();
                _changed();
                setState(() {});
              },
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 11),
                decoration: BoxDecoration(
                  color: selected == o.value
                      ? Theme.of(context).colorScheme.primary.withOpacity(.22)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  o.label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    color: selected == o.value
                        ? readableAccent(
                            context,
                            Theme.of(context).colorScheme.primary,
                          )
                        : mutedColor(context),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Widget _label(String text, [String? desc]) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(text, style: const TextStyle(fontWeight: FontWeight.w800)),
        if (desc != null)
          Text(
            desc,
            style: TextStyle(
              color: mutedColor(context),
              fontSize: 12,
              height: 1.35,
            ),
          ),
      ],
    ),
  );

  void _toast(String text) {
    if (mounted) toast(context, text);
  }

  String get _fragPreset {
    final pair = '${s.fragLen}/${s.fragInt}';
    return switch (pair) {
      '100-200/10-20' => 'balanced',
      '4-16/5-12' => 'strong',
      '200-400/20-30' => 'gentle',
      _ => 'custom',
    };
  }

  void _applyFragPreset(String preset) {
    final values = switch (preset) {
      'strong' => ('4-16', '5-12'),
      'gentle' => ('200-400', '20-30'),
      _ => ('100-200', '10-20'),
    };
    s.fragLen = values.$1;
    s.fragInt = values.$2;
    _fragLen.text = values.$1;
    _fragInt.text = values.$2;
  }

  Future<void> _reconnect() async {
    setState(() => _dirtyConnection = false);
    await s.disconnectAll();
    await s.connect();
  }

  @override
  Widget build(BuildContext context) {
    if (_seenDataGen != s.dataGeneration) {
      _seenDataGen = s.dataGeneration;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(_refreshControllers);
      });
    }
    final accent = Theme.of(context).colorScheme.primary;
    final modeNames = <String, String>{
      'smart': s.t('smart'),
      'auto': s.t('auto'),
      'cdn': s.t('cdn'),
      'personal': s.t('personal'),
      'psiphon': s.t('psiphon'),
      'warp': s.t('warp'),
    };
    final sections = <Widget>[
      _section(
        id: 'appearance',
        icon: Icons.palette_outlined,
        color: const Color(0xFFA58BFF),
        title: s.t('cat_appearance'),
        desc: s.t('cat_appearance_d'),
        keywords: 'language theme accent color appearance english persian farsi dark light زبان پوسته رنگ تأکید فارسی انگلیسی روشن تیره',

        children: [
          _label(s.t('language')),
          _chips(
            [
              (value: 'en', label: 'English', icon: Icons.language),
              (value: 'fa', label: 'فارسی', icon: Icons.translate),
            ],
            s.lang,
            (v) => s.lang = v,
          ),
          _label(s.t('theme')),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final theme in Store.themes)
                ChoiceChip(
                  avatar: Icon(
                    theme == 'light'
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined,
                    size: 17,
                  ),
                  label: Text(s.t('theme_$theme')),
                  selected: s.theme == theme,
                  onSelected: (_) {
                    s.theme = theme;
                    _changed();
                  },
                ),
            ],
          ),
          _label(s.t('accent')),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final c in Store.accents)
                InkWell(
                  borderRadius: BorderRadius.circular(24),
                  onTap: () {
                    s.accent = c;
                    _changed();
                  },
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: Color(c),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: s.accent == c
                            ? Theme.of(context).colorScheme.onSurface
                            : Colors.transparent,
                        width: 3,
                      ),
                    ),
                    child: s.accent == c
                        ? const Icon(Icons.check, color: Colors.black)
                        : null,
                  ),
                ),
            ],
          ),
        ],
      ),
      _section(
        id: 'connection',
        icon: Icons.vpn_lock_outlined,
        color: const Color(0xFF2BD67B),
        title: s.t('cat_connection'),
        desc: s.t('cat_connection_d'),
        keywords: 'mode vpn proxy apps bypass strict failover notification traffic personal smart automatic حالت پروکسی برنامه اعلان ترافیک شخصی هوشمند خودکار',

        children: [
          _label(s.t('defaultmode'), s.t('defaultmode_d')),
          _chips(
            [
              (value: 'smart', label: s.t('smart'), icon: Icons.auto_awesome),
              (value: 'auto', label: s.t('auto'), icon: Icons.bolt),
              (value: 'cdn', label: s.t('cdn'), icon: Icons.cloud_outlined),
              (
                value: 'personal',
                label: s.t('personal'),
                icon: Icons.person_outline,
              ),
              (
                value: 'psiphon',
                label: s.t('psiphon'),
                icon: Icons.shield_moon_outlined,
              ),
              (
                value: 'warp',
                label: s.t('warp'),
                icon: Icons.cloud_done_outlined,
              ),
            ],
            s.mode,
            (v) {
              s.mode = v;
              s.single = null;
              s.activeSub = null;
            },
            connection: true,
          ),
          _label(s.t('conntype'), s.t('conntype_h')),
          _chips(
            [
              (value: 'vpn', label: s.t('vpnmode'), icon: Icons.vpn_lock),
              (
                value: 'proxy',
                label: s.t('proxymode'),
                icon: Icons.dns_outlined,
              ),
            ],
            s.connType,
            (v) => s.connType = v,
            connection: true,
          ),
          _nav(
            icon: Icons.apps,
            title: s.t('apps'),
            subtitle:
                s.t('apps_${s.appMode}') +
                (s.appMode == 'all' ? '' : '  (${s.appSet.length})'),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => AppsPage(s)),
            ),
          ),
          _field(
            controller: _bypass,
            label: s.t('bypass'),
            helper: s.t('bypass_h'),
            maxLines: 3,
            onApply: () {
              final tokens = _bypass.text
                  .split(RegExp(r'[\s,]+'))
                  .where((e) => e.isNotEmpty)
                  .toList();
              final valid = tokens.every(
                (e) => RegExp(r'^[A-Za-z][\w]*(\.[\w]+)+$').hasMatch(e),
              );
              if (!valid) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.bypass = tokens.join('\n');
              _bypass.text = s.bypass;
              _changed(connection: true);
              _toast(s.t('set_saved'));
            },
          ),
          _switch(
            icon: Icons.verified_user_outlined,
            title: s.t('strict'),
            desc: s.t('strict_h'),
            value: s.strict,
            connection: true,
            onChanged: (v) => s.strict = v,
          ),
          _switch(
            icon: Icons.swap_horiz_outlined,
            title: s.t('autofailover'),
            desc: s.t('autofailover_d'),
            value: s.autoFailover,
            connection: true,
            onChanged: (v) => s.autoFailover = v,
          ),
          _switch(
            icon: Icons.notifications_active_outlined,
            title: s.t('notiftraffic'),
            desc: s.notifPermissionDenied
                ? _tr2(
                    s,
                    'Notification permission is denied in Android settings, so this cannot show.',
                    'اجازه اعلان در تنظیمات اندروید رد شده، پس این نشان داده نمی‌شود.',
                  )
                : s.t('notiftrafficdesc'),
            value: s.notifTraffic,
            onChanged: (v) async {
              final on = await s.setNotifTraffic(v);
              if (v && !on) {
                _toast(
                  _tr2(
                    s,
                    'Notification permission denied — enable it in Android settings',
                    'اجازه اعلان رد شد — از تنظیمات اندروید فعالش کن',
                  ),
                );
              }
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      _section(
        id: 'routing',
        icon: Icons.alt_route_outlined,
        color: const Color(0xFF5AA2FF),
        title: s.t('cat_routing'),
        desc: s.t('cat_routing_d'),
        keywords: 'dns routing iran ipv6 quic kill switch leak ads malicious block extra tools مسیریابی نشت تبلیغات مسدودسازی ابزار',
        children: [
          _label(s.t('dnsmode'), s.t('dnsmode_d')),
          _chips(
            [
              (
                value: 'auto',
                label: s.t('dns_auto'),
                icon: Icons.auto_fix_high_outlined,
              ),
              (
                value: 'cloudflare',
                label: s.t('dns_cloudflare'),
                icon: Icons.cloud_outlined,
              ),
              (value: 'google', label: s.t('dns_google'), icon: Icons.public),
              (value: 'doh', label: s.t('dns_doh'), icon: Icons.lock_outline),
              (
                value: 'system',
                label: s.t('dns_system'),
                icon: Icons.phone_android_outlined,
              ),
              if (s.extra.customDns.isNotEmpty)
                (
                  value: 'custom',
                  label: '${_tr2(s, 'Custom', 'سفارشی')} ${s.extra.customDns}',
                  icon: Icons.dns_outlined,
                ),
            ],
            s.dnsMode,
            (v) => s.dnsMode = v,
            connection: true,
          ),
          _switch(
            icon: Icons.flag_outlined,
            title: s.t('irandirect'),
            desc: s.t('irandirect_d'),
            value: s.iranDirect,
            connection: true,
            onChanged: (v) => s.iranDirect = v,
          ),
          _switch(
            icon: Icons.network_check_outlined,
            title: s.t('ipv6'),
            desc: s.t('ipv6_h'),
            value: s.useIpv6,
            connection: true,
            onChanged: (v) => s.useIpv6 = v,
          ),
          _switch(
            icon: Icons.block_outlined,
            title: s.t('blockquic'),
            desc: s.t('blockquic_d'),
            value: s.blockQuic,
            connection: true,
            onChanged: (v) => s.blockQuic = v,
          ),
          _switch(
            icon: Icons.ad_units_outlined,
            title: _tr2(s, 'Ads Block', 'مسدودسازی تبلیغات'),
            desc: _tr2(
              s,
              'Real routing rules to blackhole; full list after geo update in Extra tools.',
              'قانون مسیریابی واقعی به بلک‌هول؛ لیست کامل بعد از به‌روزرسانی ژئو در ابزارهای اضافه.',
            ),
            value: s.extra.blockAds,
            connection: true,
            onChanged: (v) => s.extra.blockAds = v,
          ),
          _switch(
            icon: Icons.gpp_bad_outlined,
            title: _tr2(s, 'Block malicious links', 'مسدودسازی لینک‌های مخرب'),
            desc: _tr2(
              s,
              'Malware/phishing/miner domains to blackhole; full list after geo update.',
              'دامنه‌های بدافزار/فیشینگ/ماینر به بلک‌هول؛ لیست کامل بعد از به‌روزرسانی ژئو.',
            ),
            value: s.extra.blockMalicious,
            connection: true,
            onChanged: (v) => s.extra.blockMalicious = v,
          ),
          _nav(
            icon: Icons.auto_fix_high_outlined,
            title: _tr2(s, 'Extra tools', 'ابزارهای اضافه'),
            subtitle: _tr2(
              s,
              'Geo files, anti-censorship update, free configs, scanners.',
              'فایل‌های ژئو، به‌روزرسانی ضد فیلتر، کانفیگ رایگان، اسکنرها.',
            ),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => ExtraToolsPage(s)),
            ),
          ),
          _nav(
            icon: Icons.shield_outlined,
            title: s.t('cat_leak'),
            subtitle: s.t('cat_leak_d'),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => LeakTestPage(s)),
            ),
          ),
          _nav(
            icon: Icons.lock_outline,
            title: s.t('kill_title'),
            subtitle: s.t('kill_d'),
            onTap: () async {
              final ok = await Native.openVpnSettings();
              if (!ok) _toast(s.t('kill_openfail'));
            },
          ),
        ],
      ),
      _section(
        id: 'antifilter',
        icon: Icons.waves_outlined,
        color: const Color(0xFFF0B429),
        title: s.t('cat_antifilter'),
        desc: s.t('cat_antifilter_d'),
        keywords: 'fragment clean ip front host sni cdn preset balanced strong gentle فرگمنت آیپی تمیز هاست پیش‌تنظیم',
        children: [
          _switch(
            icon: Icons.call_split_outlined,
            title: s.t('fragall'),
            desc: s.t('fragment_h'),
            value: s.fragAll,
            connection: true,
            onChanged: (v) => s.fragAll = v,
          ),
          _switch(
            icon: Icons.merge_type_outlined,
            title: _tr2(s, 'Mux', 'مکس (Mux)'),
            desc: _tr2(
              s,
              'Multiplex streams over one connection (concurrency 8), like other clients. Skipped automatically for flow configs.',
              'چند جریان روی یک اتصال (هم‌زمانی ۸)، مثل بقیه کلاینت‌ها. برای کانفیگ‌های flow خودکار رد می‌شود.',
            ),
            value: s.extra.muxEnabled,
            connection: true,
            onChanged: (v) => s.extra.muxEnabled = v,
          ),
          _switch(
            icon: Icons.cloud_outlined,
            title: '${s.t('fragment')} — CDN',
            desc: s.t('fragment_h'),
            value: s.fragment,
            connection: true,
            onChanged: (v) => s.fragment = v,
          ),
          _label(s.t('fragpreset')),
          _chips(
            [
              (
                value: 'balanced',
                label: s.t('frag_balanced'),
                icon: Icons.balance_outlined,
              ),
              (
                value: 'strong',
                label: s.t('frag_strong'),
                icon: Icons.bolt_outlined,
              ),
              (
                value: 'gentle',
                label: s.t('frag_gentle'),
                icon: Icons.spa_outlined,
              ),
              (value: 'custom', label: s.t('frag_custom'), icon: Icons.tune),
            ],
            _fragPreset,
            (v) {
              if (v != 'custom')
                _applyFragPreset(
                  v,
                ); // custom = edit fields below; preset derives from values
            },
            connection: true,
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _field(
                  controller: _fragLen,
                  label: s.t('fraglen'),
                  keyboardType: TextInputType.text,
                  onApply: () {
                    if (!validFragRange(_fragLen.text, min: 1, max: 1000) ||
                        !validFragRange(_fragInt.text, min: 0, max: 1000)) {
                      _toast(s.t('frag_values_invalid'));
                      return;
                    }
                    s.fragLen = _fragLen.text.trim();
                    s.fragInt = _fragInt.text.trim();
                    _changed(connection: true);
                    _toast(s.t('set_saved'));
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _field(
                  controller: _fragInt,
                  label: s.t('fragint'),
                  keyboardType: TextInputType.text,
                  onApply: () {
                    if (!validFragRange(_fragLen.text, min: 1, max: 1000) ||
                        !validFragRange(_fragInt.text, min: 0, max: 1000)) {
                      _toast(s.t('frag_values_invalid'));
                      return;
                    }
                    s.fragLen = _fragLen.text.trim();
                    s.fragInt = _fragInt.text.trim();
                    _changed(connection: true);
                    _toast(s.t('set_saved'));
                  },
                ),
              ),
            ],
          ),
          _field(
            controller: _cleanIp,
            label: s.t('cleanip'),
            helper: s.t('clean_h'),
            keyboardType: TextInputType.url,
            onApply: () {
              final v = _cleanIp.text.trim();
              if (!validCleanIp(v)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.cleanIp = v;
              _changed(connection: true);
              _toast(s.t('set_saved'));
            },
          ),
          _field(
            controller: _frontHost,
            label: s.t('fronthost'),
            helper: s.t('clean_h'),
            keyboardType: TextInputType.url,
            onApply: () {
              final v = _frontHost.text.trim();
              if (!validFrontHost(v)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.frontHost = v;
              _changed(connection: true);
              _toast(s.t('set_saved'));
            },
          ),
        ],
      ),
      _section(
        id: 'tls',
        icon: Icons.lock_outline,
        color: const Color(0xFFA58BFF),
        title: 'ECH / TLS',
        desc: s.t('ech_d'),
        keywords: 'ech cipher suites tls encrypted client hello رمز',
        children: [
          _field(
            controller: _ech,
            label: s.t('ech'),
            helper: s.t('ech_d'),
            onApply: () {
              if (!validEchConfig(_ech.text)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.echConfig = _ech.text.trim();
              _changed(connection: true);
              _toast(s.t('set_saved'));
            },
          ),
          _field(
            controller: _ciphers,
            label: s.t('ciphers'),
            helper: s.t('ciphers_d'),
            onApply: () {
              if (!validCipherSuites(_ciphers.text)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.cipherSuites = _ciphers.text.trim();
              _changed(connection: true);
              _toast(s.t('set_saved'));
            },
          ),
        ],
      ),
      _section(
        id: 'modes',
        icon: Icons.hub_outlined,
        color: const Color(0xFF3CC4BA),
        title: s.t('cat_modes'),
        desc: s.t('cat_modes_d'),
        keywords: 'psiphon warp masque cdn emergency key identity country region سایفون وارپ کلید کشور منطقه هویت',
        children: [
          _nav(
            icon: Icons.shield_moon_outlined,
            title: s.t('psisettings'),
            subtitle:
                '${s.t(s.psiMode == 'proxy' ? 'psi_mode_proxy' : (s.psiMode == 'combo' ? 'psi_mode_combo' : 'psi_mode_vpn'))} · ${s.psiCountry.isEmpty ? s.t('all_regions') : '${flagOf(s.psiCountry)} ${psiCountries[s.psiCountry] ?? s.psiCountry}'}',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => PsiphonSettingsPage(s)),
            ),
          ),
          _nav(
            icon: Icons.cloud_outlined,
            title: s.t('cdnsetup'),
            subtitle:
                '${s.cdnLinks.length} ${s.t('configs')} · ${s.cleanIp.isEmpty ? s.t('cleanip') : s.cleanIp}',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => CdnPage(s)),
            ),
          ),
          const Divider(height: 28),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.cloud_done_outlined),
            title: Text(
              s.t('warpidentity'),
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            subtitle: Text(
              '${s.t('warp')}: ${s.warpAccount == null ? s.t('warp_notregistered') : s.t('warp_registered')}\nMASQUE: ${s.masqueAccount == null ? s.t('warp_notregistered') : s.t('warp_registered')}\n${s.t('warp_key_h')}',
              style: TextStyle(
                color: mutedColor(context),
                fontSize: 12,
                height: 1.4,
              ),
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                icon: _warpBusy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.key_outlined, size: 18),
                label: Text(s.t('warp_refreshkey')),
                onPressed: _connected || _busy || _warpBusy
                    ? null
                    : () async {
                        if (!await confirm(
                          context,
                          s,
                          _tr2(
                            s,
                            'Replace the saved WARP identity with a new one?',
                            'هویت ذخیره‌شده WARP با یک هویت جدید جایگزین شود؟',
                          ),
                        ))
                          return;
                        setState(() => _warpBusy = true);
                        try {
                          final ok = await s.refreshWarpIdentity();
                          _toast(
                            ok
                                ? _tr2(
                                    s,
                                    'New WARP identity saved; it applies on next connect',
                                    'هویت جدید WARP ذخیره شد؛ از اتصال بعدی اعمال می‌شود',
                                  )
                                : s.t('warp_key_failed'),
                          );
                        } finally {
                          if (mounted) setState(() => _warpBusy = false);
                        }
                      },
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.delete_outline, size: 18),
                label: Text(s.t('warp_resetkey')),
                onPressed:
                    _connected ||
                        _busy ||
                        _warpBusy ||
                        (s.warpAccount == null && s.masqueAccount == null)
                    ? null
                    : () async {
                        if (!await confirm(context, s, s.t('warp_resetkey')))
                          return;
                        if (s.clearWarpIdentity())
                          _toast(s.t('warp_key_removed'));
                      },
              ),
            ],
          ),
        ],
      ),
      _section(
        id: 'providers',
        icon: Icons.dns_outlined,
        color: const Color(0xFF5FD068),
        title: s.t('cat_providers'),
        desc: s.t('cat_providers_d'),
        keywords: 'providers subscriptions update order enable disable پروایدر اشتراک به‌روزرسانی ترتیب فعال',
        children: [ProvidersPanel(s: s, locked: _connected || _busy)],
      ),
      _section(
        id: 'testing',
        icon: Icons.speed_outlined,
        color: const Color(0xFFFF6B6B),
        title: s.t('cat_testing'),
        desc: s.t('cat_testing_d'),
        keywords: 'ping delay test sort delete url confirm auto sort پینگ تست مرتب حذف تأیید',
        children: [
          _label(s.t('rd_title')),
          _label(s.t('rd_type')),
          _segmented(
            [
              (value: 'url', label: s.t('rd_url')),
              (value: 'tcp', label: s.t('rd_tcp')),
              (value: 'icmp', label: s.t('rd_icmp')),
            ],
            s.delayTestType,
            (v) => s.delayTestType = v,
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              s.t('rd_type_h'),
              style: TextStyle(
                color: mutedColor(context),
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
          _field(
            controller: _testUrl,
            label: s.t('testurl2'),
            helper: s.t('testurl2_h'),
            keyboardType: TextInputType.url,
            maxLines: 2,
            suffix: IconButton(
              tooltip: s.t('set_reset_default'),
              icon: const Icon(Icons.restart_alt),
              onPressed: () {
                _testUrl.text = 'http://cp.cloudflare.com/';
                s.testUrl = _testUrl.text;
                s.syncDelaySettings();
                _changed();
                _toast(s.t('set_saved'));
              },
            ),
            onApply: () {
              final v = _testUrl.text.trim();
              final uri = Uri.tryParse(v);
              if (uri == null ||
                  !(uri.scheme == 'http' || uri.scheme == 'https') ||
                  uri.host.isEmpty) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.testUrl = v;
              s.syncDelaySettings();
              _changed();
              _toast(s.t('set_saved'));
            },
          ),
          _field(
            controller: _delayTimeout,
            label: s.t('rd_timeout'),
            keyboardType: TextInputType.number,
            onApply: () {
              final v = int.tryParse(_delayTimeout.text.trim());
              if (v == null || v < 2 || v > 30) {
                _toast(s.t('set_invalid'));
                _delayTimeout.text = '${s.delayTimeoutSec}';
                return;
              }
              s.delayTimeoutSec = v;
              s.syncDelaySettings();
              _changed();
              _toast(s.t('set_saved'));
            },
          ),
          const SizedBox(height: 12),
          _segmented(
            [
              (value: 'cold', label: s.t('rd_cold')),
              (value: 'warm', label: s.t('rd_warm')),
            ],
            s.delayWarm ? 'warm' : 'cold',
            (v) => s.delayWarm = v == 'warm',
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              s.t(s.delayWarm ? 'rd_warm_h' : 'rd_cold_h'),
              style: TextStyle(
                color: mutedColor(context),
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              s.t('rd_note'),
              style: TextStyle(
                color: mutedColor(context),
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
          _switch(
            icon: Icons.play_circle_outline,
            title: s.t('autoconnect'),
            desc: s.t('autoconnect_h'),
            value: s.autoConnect,
            onChanged: (v) => s.autoConnect = v,
          ),
          _switch(
            icon: Icons.sort_outlined,
            title: s.t('autosort'),
            desc: s.t('autosort_h'),
            value: s.autoSortAfterTest,
            onChanged: (v) => s.autoSortAfterTest = v,
          ),
          _switch(
            icon: Icons.delete_outline,
            title: s.t('deleteconfirm'),
            desc: s.t('deleteconfirm_h'),
            value: s.deleteConfirm,
            onChanged: (v) => s.deleteConfirm = v,
          ),
        ],
      ),
      _section(
        id: 'sharing',
        icon: Icons.share_outlined,
        color: const Color(0xFF4DA3FF),
        title: s.t('cat_sharing'),
        desc: s.t('cat_sharing_d'),
        keywords: 'share lan hotspot proxy join port اشتراک هات‌اسپات پورت',
        children: [
          _nav(
            icon: Icons.share_outlined,
            title: s.t('sharevpn'),
            subtitle:
                '${s.t(s.sharing ? 'share_status_on' : 'share_status_off')} · ${s.t('shareport')} ${s.sharePort}',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => ShareVpnPage(s)),
            ),
          ),
        ],
      ),
      _section(
        id: 'ai',
        icon: Icons.auto_awesome_outlined,
        color: const Color(0xFFB388FF),
        title: s.t('cat_ai'),
        desc: s.t('cat_ai_d'),
        keywords: 'ai chat model key remote psiphon cloudflare account هوش مصنوعی چت مدل کلید حساب',
        children: [
          _nav(
            icon: Icons.auto_awesome,
            title: s.t('ai_open'),
            subtitle: s.t(
              (s.cfReady || s.aiReady || s.gonkaReady || s.customReady)
                  ? 'ai_status_ready'
                  : 'ai_status_none',
            ),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => AiChatPage(s)),
            ),
          ),
          _switch(
            icon: Icons.shield_moon_outlined,
            title: s.t('aipsi_set'),
            desc: s.t('aipsi_set_h'),
            value: s.aiViaPsiphon,
            onChanged: (v) => s.aiViaPsiphon = v,
          ),
          _field(
            controller: _aiRemote,
            label: s.t('airemote'),
            keyboardType: TextInputType.url,
            onApply: () {
              final v = _aiRemote.text.trim();
              final uri = Uri.tryParse(v);
              if (v.isNotEmpty &&
                  (uri == null ||
                      !(uri.scheme == 'http' || uri.scheme == 'https') ||
                      uri.host.isEmpty)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.aiRemoteUrl = v;
              _changed();
              _toast(s.t('set_saved'));
            },
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton.icon(
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(s.t('airefresh')),
              onPressed: () async {
                final r = await s.refreshAiRemote();
                _toast(r);
              },
            ),
          ),
          const Divider(height: 28),
          _label(s.t('aisettings'), s.t('cfhint')),
          _field(
            controller: _cfAccount,
            label: s.t('cfaccount'),
            onApply: () {
              if (!validKeyField(_cfAccount.text)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.cfAccountId = _cfAccount.text.trim();
              _changed();
              _toast(s.t('set_saved'));
            },
          ),
          _field(
            controller: _cfKey,
            label: s.t('cfapikey'),
            obscure: !_showCfKey,
            suffix: IconButton(
              tooltip: _showCfKey
                  ? _tr2(s, 'Hide key', 'پنهان کردن کلید')
                  : _tr2(s, 'Show key', 'نمایش کلید'),
              icon: Icon(
                _showCfKey
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
              ),
              onPressed: () => setState(() => _showCfKey = !_showCfKey),
            ),
            onApply: () {
              if (!validKeyField(_cfKey.text)) {
                _toast(s.t('set_invalid'));
                return;
              }
              s.cfApiKey = _cfKey.text.trim();
              _changed();
              _toast(s.t('set_saved'));
            },
          ),
        ],
      ),
      _section(
        id: 'data',
        icon: Icons.backup_outlined,
        color: const Color(0xFF26A69A),
        title: s.t('cat_data'),
        desc: s.t('cat_data_d'),
        keywords: 'backup restore export reset data delete clear پشتیبان بازیابی بازنشانی حذف پاک',
        children: [
          Text(
            s.t('cat_backup_d'),
            style: TextStyle(
              color: mutedColor(context),
              fontSize: 12,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: warningColor(context).withOpacity(.12),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: warningColor(context).withOpacity(.45)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.warning_amber_outlined,
                  color: warningColor(context),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    s.t('backup_warn'),
                    style: const TextStyle(fontSize: 12, height: 1.4),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  icon: const Icon(Icons.upload_outlined, size: 18),
                  label: Text(s.t('backup_export')),
                  onPressed: () async {
                    final includeSecrets = await showDialog<bool>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: Text(s.t('backup_export')),
                        content: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.t('backup_nosecrets_d'),
                              style: const TextStyle(fontSize: 12, height: 1.4),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              s.t('backup_withsecrets_d'),
                              style: const TextStyle(fontSize: 12, height: 1.4),
                            ),
                          ],
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(c),
                            child: Text(s.t('cancel')),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(c, true),
                            child: Text(s.t('backup_withsecrets')),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(c, false),
                            child: Text(s.t('backup_nosecrets')),
                          ),
                        ],
                      ),
                    );
                    if (includeSecrets == null) return;
                    if (includeSecrets &&
                        !await confirm(context, s, s.t('backup_secrets_warn')))
                      return;
                    final text = await s.backupJsonAsync(
                      includeSecrets: includeSecrets,
                    );
                    if (text.isEmpty) {
                      _toast(s.t('backup_empty'));
                      return;
                    }
                    final uri = await FilePicker.saveFile(
                      dialogTitle: s.t('cat_backup'),
                      fileName: 'v2rayag-backup.json',
                      bytes: Uint8List.fromList(utf8.encode(text)),
                    );
                    if (uri != null) _toast(s.t('backup_exported'));
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: Text(s.t('backup_restore')),
                  onPressed: () async {
                    if (!await confirm(context, s, s.t('backup_confirm')))
                      return;
                    try {
                      final file = await FilePicker.pickFile();
                      if (file == null) return;
                      String content;
                      try {
                        content = utf8.decode(await file.readAsBytes());
                      } catch (_) {
                        final path = file.path;
                        if (path == null) return;
                        content = await File(path).readAsString();
                      }
                      final parsed = parseBackup(content);
                      if (parsed != null && parsed['secretsIncluded'] != true) {
                        if (!context.mounted) return;
                        if (!await confirm(
                          context,
                          s,
                          s.t('backup_restore_nosecrets'),
                        ))
                          return;
                      }
                      final r = await s.restoreBackup(content);
                      _toast(s.t(r));
                    } catch (_) {
                      _toast(s.t('backup_invalid'));
                    }
                  },
                ),
              ),
            ],
          ),
          const Divider(height: 28),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.restart_alt, color: dangerColor(context)),
            title: Text(
              s.t('reset'),
              style: TextStyle(
                color: dangerColor(context),
                fontWeight: FontWeight.w800,
              ),
            ),
            subtitle: Text(
              s.t('data_reset_d'),
              style: TextStyle(
                color: mutedColor(context),
                fontSize: 12,
                height: 1.35,
              ),
            ),
            onTap: () async {
              if (await confirm(context, s, s.t('reset'))) {
                await s.resetAll();
                _refreshControllers();
                if (mounted) setState(() {});
                _toast(_tr2(s, 'All data reset', 'همه داده‌ها بازنشانی شد'));
              }
            },
          ),
        ],
      ),
      _section(
        id: 'about',
        icon: Icons.info_outline,
        color: const Color(0xFF90A4AE),
        title: s.t('cat_about'),
        desc: s.t('cat_about_d'),
        keywords: 'logs update version about telegram developer diagnostics battery گزارش نسخه به‌روزرسانی عیب‌یابی باتری',
        children: [
          _label(s.t('coreloglevel'), s.t('coreloglevel_d')),
          _chips(
            [
              (
                value: 'error',
                label: s.t('log_error'),
                icon: Icons.error_outline,
              ),
              (
                value: 'warning',
                label: s.t('log_warning'),
                icon: Icons.warning_amber_outlined,
              ),
              (value: 'info', label: s.t('log_info'), icon: Icons.info_outline),
              (
                value: 'debug',
                label: s.t('log_debug'),
                icon: Icons.bug_report_outlined,
              ),
            ],
            s.coreLogLevel,
            (v) => s.coreLogLevel = v,
            connection: true,
          ),
          _nav(
            icon: Icons.article_outlined,
            title: s.t('logs'),
            subtitle: '${s.logs.length} ${s.t('logs')}',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => LogsPage(s)),
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.system_update_outlined,
              color: s.updateAvailable ? dangerColor(context) : null,
            ),
            title: Text(
              s.t('update'),
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            subtitle: Text(
              '${s.t('version')} $kAppVersion${s.latestTag.isEmpty ? '' : ' · ${s.t('latestversion')} ${s.latestTag}'}',
              style: TextStyle(color: mutedColor(context), fontSize: 12),
            ),
            trailing: _updateBusy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(
                    s.updateAvailable
                        ? Icons.new_releases_outlined
                        : Icons.chevron_right,
                    color: s.updateAvailable ? dangerColor(context) : null,
                  ),
            onTap: _updateBusy
                ? null
                : () async {
                    setState(() => _updateBusy = true);
                    try {
                      _toast(await s.checkUpdate());
                    } finally {
                      if (mounted) setState(() => _updateBusy = false);
                    }
                  },
          ),
          _nav(
            icon: Icons.bug_report_outlined,
            title: s.t('diag_export'),
            subtitle: _tr2(
              s,
              'Copy a redacted report for support',
              'گزارش پاک‌سازی‌شده برای پشتیبانی کپی کن',
            ),
            trailing: const Icon(Icons.copy_outlined),
            onTap: () => copyText(context, s, s.diagnosticsText()),
          ),
          _nav(
            icon: Icons.battery_saver_outlined,
            title: s.t('battery'),
            subtitle: s.t('battery_d'),
            onTap: () => Native.openBatterySettings(),
          ),
          if (s.updateAvailable)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                Icons.download_outlined,
                color: dangerColor(context),
              ),
              title: Text(
                s.updateProgress >= 0
                    ? '${s.t('downloading')} ${(s.updateProgress * 100).round()}%'
                    : s.t('dlupdate'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: s.updateProgress >= 0
                  ? LinearProgressIndicator(value: s.updateProgress)
                  : Text(
                      s.latestTag,
                      style: TextStyle(
                        color: mutedColor(context),
                        fontSize: 12,
                      ),
                    ),
              onTap: s.updateProgress >= 0
                  ? null
                  : () async => _toast(await s.downloadUpdate()),
            ),
          _nav(
            icon: Icons.send_outlined,
            title: s.t('telegram'),
            subtitle: kTelegram,
            trailing: const Icon(Icons.copy_outlined),
            onTap: () => copyText(context, s, kTelegram),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.person_outline),
            title: Text(s.t('dev')),
            subtitle: Text(s.t('powered')),
          ),
        ],
      ),
    ];
    final visible = sections.where((w) => w is! SizedBox).length;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            gradient: LinearGradient(
              begin: AlignmentDirectional.topStart,
              end: AlignmentDirectional.bottomEnd,
              colors: [accent.withOpacity(.34), accent.withOpacity(.08)],
            ),
            border: Border.all(color: accent.withOpacity(.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: accent.withOpacity(.2),
                      borderRadius: BorderRadius.circular(15),
                    ),
                    child: Icon(Icons.tune, color: accent, size: 27),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.t('settings'),
                          style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                        Text(
                          s.t('set_sub'),
                          style: TextStyle(
                            color: mutedColor(context),
                            fontSize: 12,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Chip(
                    avatar: Icon(
                      _connected
                          ? Icons.verified_user_outlined
                          : Icons.power_off_outlined,
                      size: 16,
                    ),
                    label: Text(
                      s.t(_connected ? 'set_connected' : 'set_disconnected'),
                    ),
                  ),
                  Chip(
                    avatar: const Icon(Icons.route_outlined, size: 16),
                    label: Text(modeNames[s.mode] ?? s.mode),
                  ),
                  Chip(
                    avatar: const Icon(Icons.info_outline, size: 16),
                    label: Text('${s.t('version')} $kAppVersion'),
                  ),
                  if (s.updateAvailable)
                    Chip(
                      avatar: Icon(
                        Icons.new_releases_outlined,
                        size: 16,
                        color: dangerColor(context),
                      ),
                      label: Text(s.latestTag),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _search,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.clear),
                    tooltip: s.t('clear'),
                    onPressed: () {
                      _deb.cancel();
                      _search.clear();
                      setState(() {
                        _query = '';
                        _queryLower = '';
                      });
                    },
                  ),
            hintText: s.t('set_search'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(18)),
            filled: true,
          ),
          // Debounced: rebuilding all 12 sections (hundreds of
          // widgets) per keystroke was the settings jank.
          onChanged: (v) => _deb.run(() {
            if (!mounted) return;
            setState(() {
              _query = v;
              _queryLower = v.trim().toLowerCase();
            });
          }),
        ),
        if (s.storeWriteError.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: dangerColor(context).withOpacity(.12),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: dangerColor(context).withOpacity(.5)),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline, color: dangerColor(context)),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _tr2(
                      s,
                      'Saving failed — changes may not persist. Free some storage and restart the app.',
                      'ذخیره نشد — تغییرات ممکن است نماند. کمی فضا خالی کن و برنامه را دوباره باز کن.',
                    ),
                    style: const TextStyle(height: 1.4),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_dirtyConnection && _connected) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: warningColor(context).withOpacity(.13),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: warningColor(context).withOpacity(.5)),
            ),
            child: Row(
              children: [
                Icon(Icons.sync_problem_outlined, color: warningColor(context)),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    s.t('set_reconnect_needed'),
                    style: const TextStyle(height: 1.4),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _busy ? null : _reconnect,
                  child: Text(s.t('set_reconnect')),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (visible == 0)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Text(
              s.t('set_no_results'),
              textAlign: TextAlign.center,
              style: TextStyle(color: mutedColor(context)),
            ),
          )
        else
          ...sections,
      ],
    );
  }
}

/// Vital log events only: connects, disconnects, errors,
/// provider updates, sharing — the things a user actually needs
/// to see. Everything else (per-server probes, cache notes,
/// core state dumps) lives behind the bug toggle.
/// Log tint class: 'fail' (red), 'conn' (green) or 'neutral'.
/// A real-delay timeout/cancel is NOT a failure — the result is
/// unknown, the config was not marked failed — so those lines
/// stay neutral even though they contain the word "failed"
/// ("unknown, not marked failed", "Real test cancelled: …
/// failed traffic"). Pure, so it is unit-tested directly.
String logTintKind(String msg) {
  final low = msg.toLowerCase();
  // Exact real-delay lines first: classifyLog's neutral list
  // has 'unknown, not failed' but the store logs 'unknown, not
  // marked failed', and its error list would catch 'timed out'.
  final neutral =
      low.contains('unknown, not marked failed') ||
      low.contains('unknown not failed') ||
      low.contains('not marked failed') ||
      low.contains('delay test timed out') ||
      (low.contains('real test') &&
          (low.contains('cancelled') ||
              low.contains('canceled') ||
              low.contains('timed out') ||
              low.contains('timeout')));
  if (neutral) return 'neutral';
  return switch (classifyLog(msg)) {
    LogKind.error => 'fail',
    LogKind.success => 'conn',
    LogKind.neutral => 'neutral',
  };
}

bool _isVitalLog(String line) {
  final low = line.toLowerCase();
  // Raw core state transitions are noise in the vital view ("Core
  // state: CONNECTED" fires for every attempt, even ones the app
  // then rejects as no-traffic): the real verdicts are the
  // "CONNECTED via ..." and disconnect lines. Keep DISCONNECTED:
  // it is the only signal the tunnel dropped.
  if (low.contains('core state:') && !low.contains('disconnected'))
    return false;
  const keys = [
    'connected',
    'disconnected',
    'disconnect',
    'error',
    'failed',
    'failure',
    'gave up',
    'refreshed',
    'pool refreshed',
    'share vpn',
    'traffic failed',
    'no working server',
    'no traffic',
    'session',
    'providers in order',
    'mode:',
  ];
  return keys.any(low.contains);
}

class LogsPage extends StatefulWidget {
  const LogsPage(this.s, {super.key});
  final Store s;

  @override
  State<LogsPage> createState() => _LogsState();
}

class _LogsState extends State<LogsPage> {
  // Default: vital events only, so the page is readable. The
  // bug icon shows the full detailed log, exactly as before.
  bool detailed = false;

  // line -> (time, msg, tintKind, isVital), computed once.
  final _rowCache = <String, (String, String, String, bool)>{};
  static final _timeRe = RegExp(r'^(\d{2}:\d{2}:\d{2})\s+(.*)$');

  (String, String, String, bool) _rowOf(String line) {
    final hit = _rowCache[line];
    if (hit != null) return hit;
    final m = _timeRe.firstMatch(line);
    final msg = m?.group(2) ?? line;
    final row = (
      m?.group(1) ?? '',
      msg,
      logTintKind(msg),
      _isVitalLog(line) && !isNoiseLog(line),
    );
    if (_rowCache.length > 4000) {
      for (final k in _rowCache.keys.take(1000).toList()) {
        _rowCache.remove(k);
      }
    }
    return _rowCache[line] = row;
  }

  // Memoized filtered list; logs only prepend/clear, so
  // (detailed, length, first, last) identifies the content.
  List<String>? _linesCache;
  (bool, int, String, String)? _linesKey;

  List<String> _lines(Store s) {
    if (detailed) return s.logs;
    final key = (
      detailed,
      s.logs.length,
      s.logs.isEmpty ? '' : s.logs.first,
      s.logs.isEmpty ? '' : s.logs.last,
    );
    if (_linesKey == key && _linesCache != null) return _linesCache!;
    _linesKey = key;
    return _linesCache = s.logs.where((l) => _rowOf(l).$4).toList();
  }

  Future<void> _exportLogs(BuildContext ctx) async {
    final s = widget.s;
    final text = s.logs.reversed.join('\n');
    final uri = await FilePicker.saveFile(
      dialogTitle: s.t('logexport'),
      fileName: 'v2rayag-logs.txt',
      bytes: Uint8List.fromList(utf8.encode(text)),
    );
    if (uri != null && ctx.mounted) toast(ctx, s.t('logexported'));
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return ListenableBuilder(
      listenable: s,
      builder: (ctx, _) {
        final lines = _lines(s);
        return Scaffold(
          appBar: AppBar(
            title: Text(s.t('logs')),
            actions: [
              IconButton(
                icon: const Icon(Icons.auto_awesome),
                tooltip: s.t('aichat'),
                onPressed: () => Navigator.push(
                  ctx,
                  MaterialPageRoute(
                    builder: (_) => AiChatPage(
                      s,
                      attachment: s.logs.reversed.join('\n'),
                      attachmentLabel: '${s.logs.length} ${s.t('logs')}',
                    ),
                  ),
                ),
              ),
              // Bug toggle: vital-only ⇄ full detailed log.
              // Long-press still captures the system log, as before.
              IconButton(
                icon: Icon(
                  detailed ? Icons.bug_report : Icons.bug_report_outlined,
                ),
                tooltip: detailed ? s.t('logvital') : s.t('logdetail'),
                onPressed: () => setState(() => detailed = !detailed),
                onLongPress: s.captureSystemLog,
              ),
              IconButton(
                icon: const Icon(Icons.file_download_outlined),
                tooltip: s.t('logexport'),
                onPressed: () => _exportLogs(ctx),
              ),
              IconButton(
                icon: const Icon(Icons.copy),
                tooltip: s.t('copy'),
                onPressed: () => copyText(ctx, s, s.logs.reversed.join('\n')),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: s.t('delete'),
                onPressed: () {
                  s.logs.clear();
                  s.refresh();
                },
              ),
            ],
          ),
          // v45: tidy log table. Each log sits in its own grey-bordered
          // box with its time on one side and its text on the other.
          // Connected logs tint green, failed/error logs tint red, the
          // rest stay plain. Text color is inherited, so it stays
          // light on dark themes and dark on light themes; borders are
          // always grey.
          body: lines.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      detailed ? s.t('nologs') : s.t('logvitalempty'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: mutedColor(context)),
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  cacheExtent: 250,
                  addAutomaticKeepAlives: false,
                  itemCount: lines.length,
                  itemBuilder: (_, i) {
                    final line = lines[i];
                    // Cached parse+tint (see _rowOf).
                    final (time, msg, kind, _) = _rowOf(line);
                    final tint = kind == 'fail'
                        ? dangerColor(context)
                        : (kind == 'conn' ? successColor(context) : null);
                    // v1.0.7: tapping a log box opens the AI chat with
                    // exactly that line attached, and the AI starts
                    // explaining it in plain language right away.
                    return InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => Navigator.push(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) => AiChatPage(
                            s,
                            attachment: line,
                            attachmentLabel: s.t('ailogline'),
                            autoAsk: s.t('aiexplain_q'),
                          ),
                        ),
                      ),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          border: Border.all(color: mutedColor(context)),
                          borderRadius: BorderRadius.circular(8),
                          color: tint?.withOpacity(0.10),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (time.isNotEmpty) ...[
                              Text(
                                time,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                  color: mutedColor(context),
                                ),
                              ),
                              const SizedBox(width: 10),
                            ],
                            Expanded(
                              child: SelectableText(
                                msg,
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        );
      },
    );
  }
}
