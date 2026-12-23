import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'app/store.dart';
import 'engine/flutter_vless_core.dart';
import 'engine/log_filter.dart' show poolStatusLog;
import 'engine/native.dart';
import 'ui/pages.dart';

/// Build-time pool: --dart-define=POOL_LIST=url1,url2,...  or  --dart-define=POOL_URL=https://...
const kPoolUrl = String.fromEnvironment('POOL_URL');
const kPoolList = String.fromEnvironment('POOL_LIST');

Future<List<String>> loadPool() async {
  final fixed = kPoolList
      .split(',')
      .where((e) => e.startsWith('http'))
      .toList();
  if (fixed.isNotEmpty) return fixed;
  if (kPoolUrl.isEmpty) return [];
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    // v10.1.12: bounded — a blackholed pool URL must never hold
    // the first frame hostage (permanent black screen).
    final r =
        await (await c
                .getUrl(Uri.parse(kPoolUrl))
                .timeout(const Duration(seconds: 5)))
            .close()
            .timeout(const Duration(seconds: 5));
    final body = await r
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 5));
    return List<String>.from(jsonDecode(body));
  } catch (_) {
    return [];
  } finally {
    c.close(force: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final core = FlutterVlessCore();
  try {
    await core.init().timeout(const Duration(seconds: 10));
  } catch (_) {
    // A stuck core init must not black-screen the app; connect
    // paths surface the real error when the user taps connect.
  }
  final s = Store(core, await loadPool());
  try {
    await s.load().timeout(const Duration(seconds: 15));
    await s.restoreSession().timeout(const Duration(seconds: 15));
  } catch (_) {
    // Never black-screen on a damaged store / stale session:
    // the UI opens and connect paths surface real errors.
  }
  s.prewarmBackground(); // immediate, on cached configs
  s.initAllProviders().then(
    (_) => s.prewarmBackground(),
  ); // again after refresh
  s.checkUpdateSilent(); // fire-and-forget: raises the red update badge when GitHub has a newer release
  s.log(poolStatusLog(s.pool.length)!);
  runApp(V2rayAgApp(s));
  // v10.1.8: Quick Settings tile action, after session
  // restore so it has the last word. Connect uses the
  // current mode and cached configs, so it works on a cold
  // start; disconnect is a no-op when already idle.
  final tileAction = await Native.launchAction();
  if (tileAction == 'connect') {
    s.connect();
  } else if (tileAction == 'disconnect') {
    s.disconnectAll();
  } else {
    s.maybeAutoConnect();
  }
}

class V2rayAgApp extends StatefulWidget {
  const V2rayAgApp(this.s, {super.key});
  final Store s;

  @override
  State<V2rayAgApp> createState() => _V2rayAgAppState();
}

class _V2rayAgAppState extends State<V2rayAgApp> with WidgetsBindingObserver {
  Store get s => widget.s;

  // Stage 5: MaterialApp rebuilds only when what it reads
  // changes (language/direction, theme, accent). Log lines, the
  // busy pulse and Psiphon ticks notify the store constantly;
  // they used to rebuild MaterialApp and the whole shell.
  late String _lang = s.lang, _theme = s.theme;
  late int _accent = s.accent;

  // Identical instance: a theme/language rebuild propagates via
  // inherited widgets without recreating the shell subtree.
  late final _shell = Shell(s);

  void _onStore() {
    if (s.lang != _lang || s.theme != _theme || s.accent != _accent) {
      _lang = s.lang;
      _theme = s.theme;
      _accent = s.accent;
      if (mounted) setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    s.addListener(_onStore);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Closing the app window while connected must not lose the
    // session snapshot or the last log lines: flush both to disk
    // as soon as the window goes away (the tunnel keeps running).
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      s.flushPersist();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    s.removeListener(_onStore);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'V2rayAG',
    debugShowCheckedModeBanner: false,
    theme: s.themeData,
    builder: (c, w) => Directionality(
      textDirection: s.fa ? TextDirection.rtl : TextDirection.ltr,
      child: w!,
    ),
    home: _shell,
  );
}
