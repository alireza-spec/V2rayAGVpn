// Brightness-aware UI colours.
//
// The dark themes were designed first, so much of the UI used
// hardcoded dark-theme colours (Colors.grey text, greenAccent,
// orangeAccent, white12 tracks, 10%-alpha borders). On the
// light theme (near-white surfaces) those are faded or
// invisible: grey #9E9E9E on white is ~2.7:1, greenAccent
// ~1.4:1. These helpers return the EXACT old colour in dark
// themes (dark stays as-is) and a readable equivalent in the
// light theme. Pure `*For` variants take brightness + onSurface
// so contrast is unit-testable without a widget tree.
import 'package:flutter/material.dart';

bool isLightTheme(BuildContext context) =>
    Theme.of(context).brightness == Brightness.light;

ColorScheme _cs(BuildContext context) => Theme.of(context).colorScheme;

/// Secondary/muted text and icons (was Colors.grey everywhere).
Color mutedFor(Brightness b, Color onSurface) =>
    b == Brightness.light ? onSurface.withValues(alpha: .74) : Colors.grey;
Color mutedColor(BuildContext context) =>
    mutedFor(Theme.of(context).brightness, _cs(context).onSurface);

/// Success green (was Colors.greenAccent).
Color successFor(Brightness b) =>
    b == Brightness.light ? const Color(0xFF15803D) : Colors.greenAccent;
Color successColor(BuildContext context) =>
    successFor(Theme.of(context).brightness);

/// Warning orange (was Colors.orangeAccent / Colors.orange).
Color warningFor(Brightness b) =>
    b == Brightness.light ? const Color(0xFFC2410C) : Colors.orangeAccent;
Color warningColor(BuildContext context) =>
    warningFor(Theme.of(context).brightness);

/// Amber (was Colors.amber; also the Wild label gold).
Color amberFor(Brightness b) =>
    b == Brightness.light ? const Color(0xFFB45309) : Colors.amber;
Color amberColor(BuildContext context) =>
    amberFor(Theme.of(context).brightness);

/// Danger red (was Colors.redAccent).
Color dangerFor(Brightness b) =>
    b == Brightness.light ? const Color(0xFFC62828) : Colors.redAccent;
Color dangerColor(BuildContext context) =>
    dangerFor(Theme.of(context).brightness);

/// Connecting/info blue (was 0xFF4DA3FF).
Color infoFor(Brightness b) =>
    b == Brightness.light ? const Color(0xFF1565C0) : const Color(0xFF4DA3FF);
Color infoColor(BuildContext context) => infoFor(Theme.of(context).brightness);

/// Card/section border. Light surfaces are near-white on a
/// near-white base, so the dark theme's hairline vanishes;
/// light needs a clearly visible edge.
Color cardBorderFor(Brightness b, Color onSurface) =>
    onSurface.withValues(alpha: b == Brightness.light ? .30 : .14);
Color cardBorderColor(BuildContext context) =>
    cardBorderFor(Theme.of(context).brightness, _cs(context).onSurface);

/// Inactive track/dot fill (was Colors.white12).
Color faintTrackFor(Brightness b, Color onSurface) =>
    b == Brightness.light ? onSurface.withValues(alpha: .22) : Colors.white12;
Color faintTrackColor(BuildContext context) =>
    faintTrackFor(Theme.of(context).brightness, _cs(context).onSurface);

/// Darkens a decorative colour (Settings section icons) enough
/// to read on a light surface; unchanged in dark themes.
Color readableAccentFor(Brightness b, Color c) =>
    b == Brightness.light ? Color.lerp(c, Colors.black, .42)! : c;
Color readableAccent(BuildContext context, Color c) =>
    readableAccentFor(Theme.of(context).brightness, c);

/// WCAG contrast ratio between two colours (1..21). Pure.
double contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

/// The accent as actually used for primary text/icons/buttons.
/// Dark themes keep the picked colour exactly. On the light
/// theme several accents (yellow, green, teal) sit near 2:1 on
/// near-white, so darken toward black until the accent reads
/// at >= 4.5:1 against the light surface; hue is preserved.
/// Pure, so every accent x theme pair is unit-tested.
Color accentForBrightness(Brightness b, Color accent) {
  if (b != Brightness.light) return accent;
  const surface = Color(0xFFFFFFFF);
  var c = accent;
  for (var i = 0; i < 40 && contrastRatio(c, surface) < 4.5; i++) {
    c = Color.lerp(c, Colors.black, .08)!;
  }
  return c;
}

/// Connected/ok green (was 0xFF2BD67B, ~1.9:1 on white).
Color connectedGreenFor(Brightness b) =>
    b == Brightness.light ? const Color(0xFF15803D) : const Color(0xFF2BD67B);
Color connectedGreenColor(BuildContext context) =>
    connectedGreenFor(Theme.of(context).brightness);
