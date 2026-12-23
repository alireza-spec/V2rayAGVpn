import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'delay_test.dart';

class AppInfo {
  final String pkg, name;
  final bool system;
  final Uint8List icon;
  AppInfo(this.pkg, this.name, this.system, this.icon);
}

/// Bridge to MainActivity.kt: things only Android can tell us truthfully.
class Native {
  static const _c = MethodChannel('v2rayag/native');

  /// Android's own answer to "is a VPN network active?". Null if unknown.
  static Future<bool?> vpnActive() async {
    try {
      return await _c.invokeMethod<bool>('vpnActive');
    } catch (_) {
      return null;
    }
  }

  /// Own real-delay measurement (MainActivity): throwaway Xray
  /// core on a free SOCKS port + HTTP through it, hard deadline,
  /// process always destroyed. Returns ms > 0, -1 failed,
  /// -2 timeout, or null when the native side is unavailable
  /// (caller may fall back). Replaces flutter_vless
  /// getServerDelay, whose single-thread executor queued every
  /// call behind abandoned 20-retry jobs: one blackholed config
  /// made every later config time out at exactly the Dart
  /// deadline, including known-good ones (phone log 2026-12-22).
  /// [timeout] is per request; [samples] requests run through
  /// one throwaway core and the median of the successful ones
  /// is returned. Cold = new SOCKS+TCP(+TLS) connection per
  /// sample; warm = one connection reused for every sample.
  static Future<int?> realDelay(
    String config,
    String url,
    Duration timeout, {
    int samples = kDelaySamples,
    bool warm = false,
  }) async {
    try {
      final r = await _c
          .invokeMethod<List<dynamic>>('realDelay', {
            'config': config,
            'url': url,
            'timeoutMs': timeout.inMilliseconds,
            'samples': samples,
            'warm': warm,
          })
          .timeout(timeout * samples + const Duration(seconds: 5));
      if (r == null) return null;
      final values = [for (final e in r) (e as num).toInt()];
      final median = medianOfSamples(values);
      if (median != null) return median;
      if (values.contains(-2)) return -2;
      return -1;
    } on TimeoutException {
      return -2;
    } catch (_) {
      return null;
    }
  }

  /// Exit geo through a throwaway Xray core built from the
  /// connected config (MainActivity): known free SOCKS port +
  /// generated auth the app itself sets, each geo URL fetched
  /// through it, bodies returned for Dart-side consensus
  /// (parseGeoBody/geoConsensus). This is the VPN-mode path:
  /// flutter_vless's native side rewrites every managed live
  /// inbound to random credentials Dart never sees, so the
  /// live inbounds cannot answer a geo lookup there. Returns
  /// null when the native side is unavailable.
  static Future<List<String>?> geoLookup(
    String config,
    List<String> urls,
    Duration timeout,
  ) async {
    try {
      final r = await _c
          .invokeMethod<List<dynamic>>('geoLookup', {
            'config': config,
            'urls': urls,
            'timeoutMs': timeout.inMilliseconds,
          })
          .timeout(timeout + const Duration(seconds: 3));
      if (r == null) return null;
      return [for (final e in r) '$e'];
    } catch (_) {
      return null;
    }
  }

  /// System share sheet for plain text (sidebar Share).
  /// False when no share target handled it; caller falls
  /// back to copying, and says so.
  static Future<bool> shareText(String text) async {
    try {
      return await _c.invokeMethod<bool>('shareText', {'text': text}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Whether Android currently allows this app to post
  /// notifications (always true before Android 13).
  static Future<bool> notificationPermission() async {
    try {
      return await _c.invokeMethod<bool>('notificationPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Asks for the notification permission and resolves with
  /// the user's actual answer, never an assumed yes.
  static Future<bool> requestNotificationPermission() async {
    try {
      return await _c.invokeMethod<bool>('requestNotificationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> shareImage(Uint8List bytes) async {
    try {
      return await _c.invokeMethod<bool>('shareImage', {'bytes': bytes}) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Bytes received/sent by this app's UID (the VPN service runs in it): [rx, tx].
  static Future<List<int>?> bytes() async {
    try {
      final r = await _c.invokeMethod<List<dynamic>>('bytes');
      if (r == null || r.length < 2) return null;
      final a = (r[0] as num).toInt(), b = (r[1] as num).toInt();
      return (a < 0 || b < 0) ? null : [a, b];
    } catch (_) {
      return null;
    }
  }

  /// Ongoing live-traffic notification (own id/channel, distinct
  /// from the flutter_vless foreground-service notification).
  /// Updating the same id replaces the text in place.
  static Future<bool> trafficNotification(String title, String text) async {
    try {
      return await _c.invokeMethod<bool>('trafficNotification', {
            'title': title,
            'text': text,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> cancelTrafficNotification() async {
    try {
      return await _c.invokeMethod<bool>('cancelTrafficNotification') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openUrl(String url) async {
    try {
      return await _c.invokeMethod<bool>('openUrl', {'url': url}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// v10.1.8: the Quick Settings tile's action ("connect" or
  /// "disconnect"), or null when the app was not launched from
  /// the tile. Consumed once on the native side.
  static Future<String?> launchAction() async {
    try {
      return await _c.invokeMethod<String>('launchAction');
    } catch (_) {
      return null;
    }
  }

  /// Opens Android's system VPN settings, where Always-on VPN
  /// and "Block connections without VPN" live. Those toggles
  /// are system-only: no app can flip or read them, so the
  /// kill-switch guide can only take the user to the screen.
  static Future<bool> openVpnSettings() async {
    try {
      return await _c.invokeMethod<bool>('openVpnSettings') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openBatterySettings() async {
    try {
      return await _c.invokeMethod<bool>('openBatterySettings') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> installApk(String path) async {
    try {
      return await _c.invokeMethod<bool>('installApk', {'path': path}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> launch(String pkg) async {
    try {
      return await _c.invokeMethod<bool>('launch', {'pkg': pkg}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<List<AppInfo>> apps() async {
    try {
      final r = await _c.invokeMethod<List<dynamic>>('apps') ?? [];
      return r.map((e) {
        final m = Map<String, dynamic>.from(e as Map);
        return AppInfo(
          '${m['pkg']}',
          '${m['name']}',
          m['system'] == true,
          m['icon'] as Uint8List,
        );
      }).toList();
    } catch (_) {
      return [];
    }
  }
}
