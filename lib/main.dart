import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'app/store.dart';
import 'engine/flutter_vless_core.dart';
import 'engine/native.dart';
import 'ui/pages.dart';

/// Build-time pool: --dart-define=POOL_LIST=url1,url2,...  or  --dart-define=POOL_URL=https://...
const kPoolUrl = String.fromEnvironment('POOL_URL');
const kPoolList = String.fromEnvironment('POOL_LIST');

Future<List<String>> loadPool() async {
  final fixed = kPoolList.split(',').where((e) => e.startsWith('http')).toList();
  if (fixed.isNotEmpty) return fixed;
  if (kPoolUrl.isEmpty) return [];
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    // v10.1.12: bounded — a blackholed pool URL must never hold
    // the first frame hostage (permanent black screen).
    final r = await (await c.getUrl(Uri.parse(kPoolUrl)).timeout(const Duration(seconds: 5))).close().timeout(const Duration(seconds: 5));
    final body = await r.transform(utf8.decoder).join().timeout(const Duration(seconds: 5));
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
  await s.load();
  await s.restoreSession();
  s.prewarmBackground(); // immediate, on cached configs
  s.initAllProviders().then((_) => s.prewarmBackground()); // again after refresh
  s.checkUpdateSilent(); // fire-and-forget: raises the red update badge when GitHub has a newer release
  s.log(s.pool.isEmpty ? 'Pool is EMPTY: the POOL_LIST secret was not included in this build' : 'Pool loaded: ${s.pool.length} subscriptions');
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
  }
}

class V2rayAgApp extends StatelessWidget {
  const V2rayAgApp(this.s, {super.key});
  final Store s;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: s,
        builder: (_, __) => MaterialApp(
          title: 'V2rayAG',
          debugShowCheckedModeBanner: false,
          theme: s.themeData,
          builder: (c, w) => Directionality(textDirection: s.fa ? TextDirection.rtl : TextDirection.ltr, child: w!),
          home: Shell(s),
        ),
      );
}
