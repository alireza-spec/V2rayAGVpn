import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/ui/flag_sprite.dart';
import 'package:v2rayag/ui/pages.dart';
import 'package:v2rayag/ui/share_links.dart';
import 'package:v2rayag/ui/theme_colors.dart';

// v10.1.22 phone-test UI fixes: vector-sharp connected flag,
// Psiphon/WARP center letters, Favorites ping feedback + import
// dedupe, neutral real-delay log lines, unmixed Wild label.

void main() {
  group('vector flags', () {
    test('common flags are vector, emblem flags stay sprite', () {
      for (final c in ['us', 'de', 'tr', 'jp', 'ae', 'fr']) {
        expect(hasVectorFlag(c), isTrue, reason: c);
      }
      // Union Jack / Iran emblem are not simple geometry: sprite.
      expect(hasVectorFlag('gb'), isFalse);
      expect(hasVectorFlag('ir'), isTrue); // Lion and Sun
      expect(hasVectorFlag('US'), isTrue);
    });

    testWidgets('US flag paints vector, not the sprite future', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: SizedBox(
            width: 176,
            height: 176,
            child: FlagSprite(code: 'us'),
          ),
        ),
      );
      expect(find.byType(CustomPaint), findsWidgets);
      expect(find.byType(FutureBuilder<ui.Image>), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('every vector flag paints without error', (tester) async {
      for (final c in vectorFlagCodes) {
        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(width: 176, height: 176, child: FlagSprite(code: c)),
          ),
        );
        expect(tester.takeException(), isNull, reason: c);
      }
    });

    testWidgets('US flag pixels: blue canton, red/white stripes', (
      tester,
    ) async {
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: key,
              child: const SizedBox(
                width: 200,
                height: 200,
                child: FlagSprite(code: 'us'),
              ),
            ),
          ),
        ),
      );
      late ui.Image img;
      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject() as RenderRepaintBoundary;
        img = await boundary.toImage(pixelRatio: 2);
      });
      final bytes = await tester.runAsync(
        () => img.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      Color at(int x, int y) {
        final i = (y * img.width + x) * 4;
        final b = bytes!.buffer.asUint8List();
        return Color.fromARGB(255, b[i], b[i + 1], b[i + 2]);
      }

      // Cover-fit: flag is 1.9 aspect in a square, so the canton
      // (left 40%) is partly cropped; its right part still shows
      // near the top-left. Sample inside it, away from stars.
      final canton = at(30, 30);
      expect(canton.b, greaterThan(canton.r), reason: 'canton blue: $canton');
      // Bottom stripe is red, the one above it white.
      final bottom = at(200, 390);
      expect(bottom.r, greaterThan(0.47), reason: 'red stripe: $bottom');
      expect(bottom.g, lessThan(0.35), reason: 'red stripe: $bottom');
      final above = at(200, 360);
      expect(above.r, greaterThan(0.78), reason: 'white stripe: $above');
      expect(above.g, greaterThan(0.78), reason: 'white stripe: $above');
    });
  });

  group('connected center letter', () {
    Future<void> pumpButton(WidgetTester tester, String? letter) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PowerButton(
              color: Colors.green,
              state: 2,
              countryCode: 'us',
              centerLetter: letter,
              onTap: () {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('Psiphon shows white P, no shield', (tester) async {
      await pumpButton(tester, 'P');
      expect(find.text('P'), findsOneWidget);
      expect(find.byIcon(Icons.verified_user_rounded), findsNothing);
      final style = tester.widget<Text>(find.text('P')).style!;
      expect(style.color, Colors.white);
      expect(style.shadows, isNotEmpty); // readable on light flags
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('WARP shows white W, no shield', (tester) async {
      await pumpButton(tester, 'W');
      expect(find.text('W'), findsOneWidget);
      expect(find.byIcon(Icons.verified_user_rounded), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('no letter keeps the shield', (tester) async {
      await pumpButton(tester, null);
      expect(find.byIcon(Icons.verified_user_rounded), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('log tint', () {
    test('real-delay timeout/cancel/unknown are neutral, never red', () {
      expect(
        logTintKind(
          'Real test stopped: delay test timed out on X; '
          'result unknown, not marked failed',
        ),
        'neutral',
      );
      expect(
        logTintKind('Real test cancelled: 2 verified, 1 failed traffic'),
        'neutral',
      );
      expect(logTintKind('result unknown not failed'), 'neutral');
    });

    test('real failures stay red, connections green', () {
      expect(logTintKind('Connection failed: core rejected'), 'fail');
      expect(logTintKind('Psiphon failed to connect'), 'fail');
      expect(logTintKind('CONNECTED via Germany'), 'conn');
    });
  });

  group('favorites import plan', () {
    const a = 'vless://a@host-a.example:443#Alpha';
    const b = 'vless://b@host-b.example:443#Beta';
    const c = 'trojan://pw@host-c.example:443#Gamma';

    test('bundle import dedupes against existing and itself', () {
      final bundle = encodeBundleLink([a, b, b, c], name: 'favorites');
      final r = planFavoritesImport(
        'here you go $bundle enjoy',
        existing: [a],
        configJsonOf: (_) => null,
      );
      expect(r.newLinks, [b, c]);
      expect(r.duplicates, 1); // a already there; repeated b deduped in plan
      expect(r.rejected, 0);
    });

    test('plain config links import too', () {
      final r = planFavoritesImport(
        '$a\n$c',
        existing: [c],
        configJsonOf: (_) => null,
      );
      expect(r.newLinks, [a]);
      expect(r.duplicates, 1);
    });

    test('broken bundle is rejected, not silently dropped', () {
      final r = planFavoritesImport(
        'bundle://not-valid!!!',
        existing: const [],
        configJsonOf: (_) => null,
      );
      expect(r.newLinks, isEmpty);
      expect(r.rejected, 1);
    });
  });

  group('ping feedback', () {
    test('pending while running, verdict on change, unknown if skipped', () {
      PingFeedback.beginFrom(
        ['a', 'b', 'c'],
        pings: {'a': 100, 'b': 200},
        pingAt: {'a': 10, 'b': 10},
        trafficFailed: {},
      );
      String state(
        String l, {
        required bool testing,
        Map<String, int> pings = const {'a': 100, 'b': 200},
        Map<String, int> pingAt = const {'a': 10, 'b': 10},
        Set<String> failed = const {},
      }) => PingFeedback.stateFor(
        l,
        testing: testing,
        pings: pings,
        pingAt: pingAt,
        trafficFailed: failed,
      );

      // All rows pending at the start of the run.
      expect(state('a', testing: true), 'pending');
      expect(state('b', testing: true), 'pending');
      expect(state('c', testing: true), 'pending');
      expect(state('z', testing: true), 'not-covered');

      // a got a fresh verdict (same ms, new timestamp): resolved.
      expect(state('a', testing: true, pingAt: {'a': 99, 'b': 10}), 'verdict');
      // b failed traffic: resolved.
      expect(state('b', testing: true, failed: {'b'}), 'verdict');

      // Run ended (stopped early) before c: unknown, not stale.
      expect(state('c', testing: false), 'unknown');
      expect(state('a', testing: false), 'unknown');
    });
  });

  group('light theme contrast', () {
    double contrast(Color a, Color b) {
      final la = a.computeLuminance(), lb = b.computeLuminance();
      final hi = la > lb ? la : lb, lo = la > lb ? lb : la;
      return (hi + .05) / (lo + .05);
    }

    // Light palette: base #E7EDF1, surface white, onSurface
    // from the seed scheme (near-black).
    const base = Color(0xFFE7EDF1);
    const surface = Color(0xFFFFFFFF);
    const onSurface = Color(0xFF191C1E);

    test('muted text readable on light surfaces, dark unchanged', () {
      final m = mutedFor(Brightness.light, onSurface);
      final blended = Color.alphaBlend(m, surface);
      expect(contrast(blended, surface), greaterThan(4.5));
      expect(contrast(Color.alphaBlend(m, base), base), greaterThan(4.5));
      expect(mutedFor(Brightness.dark, Colors.white), Colors.grey);
    });

    test('status colours readable on white, dark unchanged', () {
      for (final c in [
        successFor(Brightness.light),
        warningFor(Brightness.light),
        amberFor(Brightness.light),
        dangerFor(Brightness.light),
        infoFor(Brightness.light),
        connectedGreenFor(Brightness.light),
      ]) {
        expect(contrast(c, surface), greaterThan(4.5), reason: '$c');
      }
      expect(successFor(Brightness.dark), Colors.greenAccent);
      expect(warningFor(Brightness.dark), Colors.orangeAccent);
      expect(dangerFor(Brightness.dark), Colors.redAccent);
      expect(infoFor(Brightness.dark), const Color(0xFF4DA3FF));
      expect(connectedGreenFor(Brightness.dark), const Color(0xFF2BD67B));
    });

    test('card border clearly visible in light', () {
      final border = cardBorderFor(Brightness.light, onSurface);
      final blended = Color.alphaBlend(border, surface);
      expect(contrast(blended, surface), greaterThan(1.8));
      expect(cardBorderFor(Brightness.dark, Colors.white).a, closeTo(.14, .01));
    });

    test('section icon accents darkened only in light', () {
      const pastel = Color(0xFFF0B429);
      expect(contrast(pastel, surface), lessThan(2)); // was invisible
      expect(
        contrast(readableAccentFor(Brightness.light, pastel), surface),
        greaterThan(3),
      );
      expect(readableAccentFor(Brightness.dark, pastel), pastel);
    });
  });

  testWidgets('GlassCard has visible border/surface in light theme', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: Brightness.light,
          colorScheme: const ColorScheme.light(
            surface: Colors.white,
            onSurface: Color(0xFF191C1E),
          ),
        ),
        home: const Scaffold(body: GlassCard(child: Text('x'))),
      ),
    );
    final container = tester.widget<AnimatedContainer>(
      find.descendant(
        of: find.byType(GlassCard),
        matching: find.byType(AnimatedContainer),
      ),
    );
    final deco = container.decoration! as BoxDecoration;
    expect(deco.border!.top.color.a, closeTo(.30, .01));
    expect(deco.color!.a, closeTo(.94, .01));
  });

  group('wild label', () {
    test('no mixed Wild/وحشی label anywhere in the UI', () {
      for (final f in Directory('lib/ui').listSync().whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        final src = f.readAsStringSync();
        expect(src.contains('Wild وحشی'), isFalse, reason: f.path);
        expect(src.contains('وحشی Wild'), isFalse, reason: f.path);
      }
      final pages = File('lib/ui/pages.dart').readAsStringSync();
      expect(pages.contains("'Wild Mode ON'"), isTrue);
      expect(pages.contains('حالت وحشی روشن است'), isTrue);
    });
  });
}
