import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';
import 'package:v2rayag/engine/vpn_core.dart';
import 'package:v2rayag/ui/ai_chat.dart';
import 'package:v2rayag/ui/pages.dart';

class _FakeCore extends VpnCore {
  @override
  Stream<CoreStatus> get status => const Stream.empty();
  @override
  String get lastError => '';
  @override
  Future<void> init() async {}
  @override
  Future<bool> requestPermission() async => true;
  @override
  ParsedConfig? parse(String link) => null;
  @override
  Future<int> delay(
    String config,
    String url,
    Duration timeout, {
    int samples = 3,
    bool forceUrl = false,
  }) async => -1;
  @override
  Future<int> connectedDelay({
    String url = 'http://cp.cloudflare.com/',
  }) async => -1;
  @override
  Future<void> start(
    String remark,
    String config, {
    List<String>? blockedApps,
    bool proxyOnly = false,
  }) async {}
  @override
  Future<void> stop() async {}
}

Store _store() => Store(_FakeCore(), const []);

void main() {
  test(
    'unified glass theme: one palette, no two-tone seam, all themes/accents',
    () {
      final s = _store();
      for (final theme in Store.themes) {
        for (final accent in Store.accents) {
          s.theme = theme;
          s.accent = accent;
          final t = s.themeData;
          final cs = t.colorScheme;
          // Top seam: app bar is exactly the scaffold/gradient-top color.
          expect(
            t.appBarTheme.backgroundColor,
            t.scaffoldBackgroundColor,
            reason: '$theme/$accent appbar vs scaffold',
          );
          // Bottom seam: nav is exactly the glass surface the shell
          // gradient lands on, and cards share that same surface.
          expect(
            t.navigationBarTheme.backgroundColor,
            cs.surface,
            reason: '$theme/$accent nav vs surface',
          );
          expect(t.cardTheme.color, cs.surface, reason: '$theme/$accent card');
          expect(t.canvasColor, cs.surface, reason: '$theme/$accent canvas');
          // Floating glass surfaces share one lifted tint.
          expect(
            t.dialogTheme.backgroundColor,
            t.bottomSheetTheme.backgroundColor,
          );
          expect(t.dialogTheme.backgroundColor, t.popupMenuTheme.color);
          expect(t.dialogTheme.backgroundColor, t.drawerTheme.backgroundColor);
          expect(t.dialogTheme.backgroundColor, cs.surfaceContainerHigh);
          // No M3 tint recolors a surface on its own.
          expect(t.appBarTheme.surfaceTintColor, Colors.transparent);
          expect(t.navigationBarTheme.surfaceTintColor, Colors.transparent);
          expect(t.dialogTheme.surfaceTintColor, Colors.transparent);
          expect(t.bottomSheetTheme.surfaceTintColor, Colors.transparent);
          expect(t.cardTheme.surfaceTintColor, Colors.transparent);
          // Light theme is really light, the rest really dark.
          expect(
            cs.brightness,
            theme == 'light' ? Brightness.light : Brightness.dark,
          );
          expect(
            t.scaffoldBackgroundColor.computeLuminance(),
            theme == 'light' ? greaterThan(.7) : lessThan(.05),
          );
          // Accent is the primary everywhere: exact in dark
          // themes, darkened for contrast on the light theme.
          if (theme == 'light') {
            expect(cs.primary, isNot(Color(accent)));
          } else {
            expect(cs.primary, Color(accent));
            expect(
              t.filledButtonTheme.style?.backgroundColor?.resolve({}),
              Color(accent),
            );
          }
        }
      }
    },
  );

  testWidgets('power button: connecting animates, tap fires, states render', (
    tester,
  ) async {
    var taps = 0;
    for (final state in [0, 1, 2]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: PowerButton(
                color: Colors.teal,
                state: state,
                countryCode: state == 2 ? 'us' : null,
                onTap: () => taps++,
              ),
            ),
          ),
        ),
      );
      // Advance the solar/rings animation through several frames.
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(tester.takeException(), isNull, reason: 'state $state');
      await tester.tap(find.byType(PowerButton));
      expect(taps, state + 1);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('AI chat fa/RTL: real FlagChip, RTL field, mirrored back arrow', (
    tester,
  ) async {
    // Store starts app-lifetime 30-min timers; create it in real
    // async so the fake-async zone does not flag them pending.
    late Store s;
    await tester.runAsync(
      () async => s = _store()
        ..lang = 'fa'
        ..theme = 'midnight',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: s.themeData,
        builder: (c, w) =>
            Directionality(textDirection: TextDirection.rtl, child: w!),
        home: AiChatPage(s),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    // Suggestion chips carry the real sprite flag, not an emoji.
    expect(find.byType(FlagChip), findsWidgets);
    expect(find.text('🇺🇸'), findsNothing);
    expect(find.text('🇬🇧'), findsNothing);
    expect(find.text(readyQuestions[0][1]), findsOneWidget);
    // Composer field is RTL in the Persian UI.
    final field = tester.widget<TextField>(find.byType(TextField).last);
    expect(field.textDirection, TextDirection.rtl);
    // Back arrow points right (forward) in RTL.
    expect(find.byIcon(Icons.arrow_forward), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('AI chat en/LTR: UK chip flag reachable by scrolling the row', (
    tester,
  ) async {
    late Store s;
    await tester.runAsync(() async => s = _store()..theme = 'light');
    await tester.pumpWidget(
      MaterialApp(theme: s.themeData, home: AiChatPage(s)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text(readyQuestions[0][0]), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField).last);
    expect(field.textDirection, TextDirection.ltr);
    // Scroll the suggestion row until the UK connect chip builds,
    // then prove its avatar is a real FlagChip with code gb.
    await tester.drag(find.byType(ActionChip).first, const Offset(-500, 0));
    await tester.pump();
    final uk = find.text(readyQuestions[3][0]);
    expect(uk, findsOneWidget);
    final chip = tester.widget<ActionChip>(
      find.ancestor(of: uk, matching: find.byType(ActionChip)),
    );
    expect(chip.avatar, isA<FlagChip>());
    expect((chip.avatar! as FlagChip).code, 'gb');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
