import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;

import '../engine/chain.dart';
import '../engine/delay_test.dart';
import '../engine/fronting.dart';
import '../engine/native.dart';
import '../engine/pool_engine.dart';
import '../engine/share_relay.dart';
import '../engine/speed_test.dart';
import '../engine/psiphon_engine.dart';
import '../engine/psiphon_wild.dart';
import '../engine/edge_scanner.dart';
import '../engine/extra_settings.dart';
import '../engine/ip_scanner.dart' show LanRelay, fetchBunnyEdgeIps;
import '../engine/log_filter.dart';
import '../engine/routing_profile.dart';
import '../engine/smart_group.dart';
import '../engine/providers.dart';
import '../engine/scanner.dart';
import '../engine/tcp_probe.dart';
import '../engine/vpn_core.dart';
import '../engine/warp.dart';
import '../ui/share_links.dart';
import '../ui/theme_colors.dart' show accentForBrightness;

String _encodeStoreJson(Map<String, dynamic> j) => jsonEncode(j);

Map<String, dynamic> _decodeStoreJson(String text) =>
    jsonDecode(text) as Map<String, dynamic>;

String _encodeJsonValue(Object? v) => jsonEncode(v);

Object? _decodeJsonValue(String text) => jsonDecode(text);

/// Recursive copy of a JSON-shaped value. The old
/// jsonDecode(jsonEncode(x)) deep copy built a multi-MB string
/// and re-parsed it on the UI isolate for every backup
/// strip/merge; this walks the structure once, allocating only
/// the copy itself.
Object? _deepCopyJson(Object? v) {
  if (v is Map) {
    return <String, dynamic>{
      for (final e in v.entries) '${e.key}': _deepCopyJson(e.value),
    };
  }
  if (v is List) return [for (final e in v) _deepCopyJson(e)];
  return v;
}

const kBuildNum = String.fromEnvironment('BUILD_NUM', defaultValue: '0');

// v10.1.1: the version shown in the app (About dialog + footer).
// Shown as the version itself ("10.1.1"), never as a build
// number. Keep in sync with pubspec.yaml's version (the part
// before the +build number). kBuildNum above stays for the
// in-app update check's digit comparison only.
const kAppVersion = '10.1.31';

/// Cloudflare Workers AI OpenAI-compatible base URL for an
/// account ID typed by the user. Empty ID → empty base, so the
/// provider is never called with a malformed URL.
String cfBaseFromAccountId(String accountId) {
  final id = accountId.trim();
  if (id.isEmpty) return '';
  return 'https://api.cloudflare.com/client/v4/accounts/$id/ai/v1';
}

/// v10.1.12: real semver comparison. The old digit-strip
/// comparison (tag digits vs BUILD_NUM digits) breaks on minor
/// bumps: v10.2.0 → 1020 < 10112, so it would never badge.
/// Compares numeric components of [a] and [b] ('v' prefix and
/// +build ignored); returns >0 when a is newer, 0 when equal,
/// <0 when older.
int compareVersions(String a, String b) {
  List<int> parts(String s) => s
      .split('+')
      .first
      .split('-')
      .first
      .replaceAll(RegExp(r'[^0-9.]'), '')
      .split('.')
      .map((e) => int.tryParse(e) ?? 0)
      .toList();
  final pa = parts(a);
  final pb = parts(b);
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

/// Pure update comparison: latest release tag against the
/// running app version. True only when strictly newer.
bool updateAvailableFor(String tagName, String buildNum) {
  // buildNum kept for signature compatibility; the running
  // version is the honest baseline.
  return compareVersions(tagName, kAppVersion) > 0;
}

/// One-time default migrations for accent + mode, gated by
/// persisted version flags. Without the flags the old code
/// re-migrated on EVERY launch: an explicit teal pick turned
/// blue again, and a saved Personal mode was forced back to
/// Automatic, so neither choice could ever stick. Pure.
int _nearestOffered(int v, List<int> offered) =>
    offered.reduce((a, b) => (v - a).abs() <= (v - b).abs() ? a : b);

({int accent, String mode, int accentVersion, int modeVersion, bool changed})
migrateAccentMode({
  required int accent,
  required String mode,
  required int accentVersion,
  required int modeVersion,
}) {
  var changed = false;
  if (accentVersion < 1) {
    // Old teal default -> blue, once. Teal stays pickable after.
    if (accent == 0xFF3CC4BA) accent = 0xFF5AA2FF;
    accentVersion = 1;
    changed = true;
  }
  if (modeVersion < 1) {
    // Installs saved before Personal could persist: start on
    // Automatic once; a later Personal pick is kept.
    if (mode == 'personal') mode = 'auto';
    modeVersion = 1;
    changed = true;
  }
  return (
    accent: accent,
    mode: mode,
    accentVersion: accentVersion,
    modeVersion: modeVersion,
    changed: changed,
  );
}

/// How old a ping verdict may be and still justify deleting a
/// config as invalid. Verdicts persist forever; deleting on a
/// weeks-old timeout removes configs that may work today.
const kInvalidVerdictMaxAgeSec = 7 * 24 * 3600;

/// Links whose latest verdict is invalid AND fresh enough to
/// delete on, plus how many invalid verdicts were too stale
/// (or undated) to act on. One predicate for Favorites,
/// Configs and Subscriptions: timeout (-1) or traffic-failed.
/// Pure.
({List<String> fresh, int stale}) invalidLinks(
  List<String> links, {
  required Map<String, int> pings,
  required Set<String> trafficFailed,
  required Map<String, int> pingAt,
  required int nowSec,
  int maxAgeSec = kInvalidVerdictMaxAgeSec,
}) {
  final fresh = <String>[];
  var stale = 0;
  for (final l in links) {
    if (pings[l] != -1 && !trafficFailed.contains(l)) continue;
    final at = pingAt[l] ?? 0;
    if (at > 0 && nowSec - at <= maxAgeSec) {
      fresh.add(l);
    } else {
      stale++;
    }
  }
  return (fresh: fresh, stale: stale);
}

const _tr = <String, List<String>>{
  'home': ['Home', 'خانه'],
  'servers': ['Servers', 'سرورها'],
  'subs': ['Subscriptions', 'اشتراک‌ها'],
  'tools': ['Tools', 'ابزارها'],
  'settings': ['Settings', 'تنظیمات'],
  'auto': ['Automatic', 'خودکار'],
  'smart': ['Smart', 'هوشمند'],
  'cdn': ['CDN Fronting', 'فرانتینگ CDN'],
  'personal': ['Personal', 'شخصی'],
  'mode': ['CONNECTION MODE', 'حالت اتصال'],
  'auto_d': [
    'Connects you to the best server in the V2rayAG pool. No setup needed.',
    'شما را به بهترین سرور مجموعه V2rayAG وصل می‌کند. بدون نیاز به تنظیمات.',
  ],
  'smart_d': [
    'Tries providers, then CDN, then Psiphon automatically, until one carries real traffic.',
    'خودکار پروایدرها، بعد CDN، بعد سایفون را امتحان می‌کند تا یکی واقعاً ترافیک بدهد.',
  ],
  'cdn_d': [
    'Uses CDN configs with your clean IP and host from Tools.',
    'از کانفیگ‌های CDN با آی‌پی تمیز و هاست شما از بخش ابزارها استفاده می‌کند.',
  ],
  'personal_d': [
    'Uses only the servers and subscriptions you added.',
    'فقط از سرورها و اشتراک‌هایی که خودتان اضافه کرده‌اید استفاده می‌کند.',
  ],
  'pool': ['Pool', 'مجموعه'],
  'connected': ['CONNECTED', 'متصل'],
  'notconn': ['NOT CONNECTED', 'قطع'],
  'drawer_psi': ['Psiphon Connected', 'سایفون متصل است'],
  'drawer_combo': ['Psiphon+V2ray Connected', 'سایفون + V2ray متصل است'],
  'server': ['Server', 'سرور'],
  'ip': ['Exit IP', 'آی‌پی خروجی'],
  'serverip': ['Server IP', 'آی‌پی سرور'],
  'imported': ['Imported', 'وارد شد'],
  'filereadfail': ['Could not read that file', 'فایل خوانده نشد'],
  'searchservers': ['Search servers', 'جستجوی سرور'],
  'locmismatch': [
    'remark claims another country',
    'نام سرور کشور دیگری می‌گوید',
  ],
  'loc': ['Location', 'موقعیت'],
  'ping': ['Ping', 'پینگ'],
  'time': ['Time', 'زمان'],
  'down': ['Download', 'دانلود'],
  'up': ['Upload', 'آپلود'],
  'total': ['Total usage', 'مصرف کل'],
  'remain': ['Remaining', 'باقیمانده'],
  'expires': ['Expires', 'انقضا'],
  'left': ['Time left', 'زمان باقیمانده'],
  'unl': ['Unlimited', 'نامحدود'],
  'never': ['Never', 'ندارد'],
  'nousage': ['No usage info', 'اطلاعات مصرف موجود نیست'],
  'addfirst': [
    'Add a server or subscription first',
    'ابتدا سرور یا اشتراک اضافه کنید',
  ],
  'paste': ['Paste', 'چسباندن'],
  'test': ['Test all', 'تست همه'],
  'sort': ['Sort by ping', 'مرتب‌سازی با پینگ'],
  'copy': ['Copy', 'کپی'],
  'delete': ['Delete', 'حذف'],
  'connect': ['Connect', 'اتصال'],
  'psiphon': ['Psiphon', 'سایفون'],
  'warp': ['WARP', 'وارپ'],
  'more': ['More', 'بیشتر'],
  'chain': ['Chain configs', 'زنجیره کانفیگ'],
  'chain_d': [
    'Connect through two servers: entry first, then exit. Harder to filter, exit country is the second server.',
    'اتصال از دو سرور: اول ورودی، بعد خروجی. سخت‌تر فیلتر می‌شود و کشور خروجی سرور دوم است.',
  ],
  'chain_entry': ['Entry server', 'سرور ورودی'],
  'chain_exit': ['Exit server', 'سرور خروجی'],
  'chain_connect': ['Connect chain', 'اتصال زنجیره‌ای'],
  'chain_bad': [
    'These two configs cannot be chained',
    'این دو کانفیگ زنجیره نمی‌شوند',
  ],
  'qr_share': ['QR code', 'کد QR'],
  'speed_link': ['Speed test', 'تست سرعت'],
  'irandirect': ['Iran direct', 'مستقیم ایران'],
  'irandirect_d': [
    '.ir sites and local network bypass the tunnel',
    'سایت‌های .ir و شبکه محلی از تونل رد نمی‌شوند',
  ],
  'warp_d': [
    'Cloudflare WARP over WireGuard, registered automatically. Exit may geolocate to your own country.',
    'وارپ کلادفلر روی WireGuard، ثبت‌نام خودکار. خروجی ممکن است کشور خودتان نشان داده شود.',
  ],
  'connecting': ['CONNECTING', 'در حال اتصال'],
  'psisettings': ['Psiphon settings', 'تنظیمات سایفون'],
  'warpsettings': ['WARP settings', 'تنظیمات WARP'],
  'warp_only': ['WARP only', 'فقط WARP'],
  'warp_before': ['WARP before config', 'WARP قبل از کانفیگ'],
  'warp_after': ['WARP after config', 'WARP بعد از کانفیگ'],
  'psivpn': ['Whole device (VPN)', 'کل گوشی (VPN)'],
  'psivpn_h': [
    'Route the whole phone through Psiphon: Android shows the VPN key icon and every app uses the tunnel, not just apps with their own proxy setting. Takes effect on the next connect. If VPN mode fails to start, Psiphon keeps working as a local proxy.',
    'کل گوشی را از سایفون رد کن: اندروید آیکن کلید VPN را نشان می‌دهد و همه اپ‌ها از تونل استفاده می‌کنند، نه فقط اپ‌هایی که خودشان پروکسی دارند. از اتصال بعدی اعمال می‌شود. اگر حالت VPN شروع نشد، سایفون همچنان به‌صورت پروکسی محلی کار می‌کند.',
  ],
  'psivpn_on': [
    'VPN mode: whole device routes through Psiphon',
    'حالت VPN: کل گوشی از سایفون رد می‌شود',
  ],
  'psi_proxy_use': [
    'Use Psiphon in other apps (proxy)',
    'استفاده از سایفون در اپ‌های دیگر (پروکسی)',
  ],
  'psi_proxy_how': [
    'Psiphon here is a local proxy, not a system VPN, so other apps do not use it automatically. In an app that supports proxies (for example Telegram: Settings → Data and Storage → Proxy → Add Proxy), add a SOCKS5 proxy with the address below while Psiphon is connected. Android only shows the VPN key icon for a system VPN, so its absence here does not mean the tunnel is broken.',
    'سایفون در اینجا پروکسی محلی است، نه VPN سیستمی، پس بقیه اپ‌ها خودکار از آن استفاده نمی‌کنند. در اپی که پروکسی پشتیبانی می‌کند (مثلاً تلگرام: تنظیمات → داده و حافظه → پروکسی → افزودن پروکسی)، یک پروکسی SOCKS5 با آدرس زیر اضافه کن، وقتی سایفون متصل است. آیکن کلید VPN اندروید فقط برای VPN سیستمی نشان داده می‌شود، پس نبودنش به معنی خراب بودن تونل نیست.',
  ],
  'psi_proxy_copy': ['Copy proxy address', 'کپی آدرس پروکسی'],
  'testurl2': [
    'HTTPS test URL · must return 204',
    'آدرس تست HTTPS · باید 204 برگرداند',
  ],
  'testurl2_h': [
    'Fetched through each server in the URL test. Leave the default unless you know a better endpoint.',
    'در تست URL از داخل هر سرور گرفته می‌شود. مگر اینکه آدرس بهتری بشناسید، پیش‌فرض را عوض نکنید.',
  ],
  'rd_title': ['Real delay', 'تأخیر واقعی'],
  'rd_type': ['Test type', 'نوع تست'],
  'rd_url': ['URL test', 'تست URL'],
  'rd_tcp': ['TCP', 'TCP'],
  'rd_icmp': ['ICMP', 'ICMP'],
  'rd_type_h': [
    'URL test measures a real request through each server. TCP only connects to the server port. ICMP pings the server.',
    'تست URL یک درخواست واقعی از داخل هر سرور می‌فرستد. TCP فقط به پورت سرور وصل می‌شود. ICMP سرور را پینگ می‌کند.',
  ],
  'rd_timeout': [
    'Timeout per request · 2–30 seconds',
    'مهلت هر درخواست · ۲ تا ۳۰ ثانیه',
  ],
  'rd_cold': ['Cold', 'سرد'],
  'rd_warm': ['Warm', 'گرم'],
  'rd_cold_h': [
    'Cold tests include the HTTPS connection to the test target. Three samples per server, median shown.',
    'تست سرد اتصال HTTPS به مقصد تست را هم حساب می‌کند. سه نمونه برای هر سرور، میانه نشان داده می‌شود.',
  ],
  'rd_warm_h': [
    'Warm tests reuse one connection to the test target. Three samples per server, median shown.',
    'تست گرم از یک اتصال به مقصد تست دوباره استفاده می‌کند. سه نمونه برای هر سرور، میانه نشان داده می‌شود.',
  ],
  'rd_note': [
    'Tests contact the configured target through each tested server. WireGuard, OpenConnect, OpenVPN and IKEv2 profiles have no delay test.',
    'تست‌ها از داخل هر سرور تست‌شده با مقصد تنظیم‌شده تماس می‌گیرند. پروفایل‌های WireGuard و OpenConnect و OpenVPN و IKEv2 تست تأخیر ندارند.',
  ],
  'autoconnect': ['Auto-connect on open', 'اتصال خودکار هنگام باز شدن'],
  'autoconnect_h': [
    'Connect the last mode/server automatically when the app opens.',
    'هنگام باز شدن اپ، آخرین حالت و سرور خودکار وصل شود.',
  ],
  'autosort': ['Auto sort after testing', 'مرتب‌سازی خودکار پس از تست'],
  'autosort_h': [
    'Sort configs by ping after a test finishes. Turn off to keep the original order.',
    'پس از پایان تست، کانفیگ‌ها بر اساس پینگ مرتب شوند. با خاموش کردن، ترتیب اصلی حفظ می‌شود.',
  ],
  'deleteconfirm': ['Delete config confirmation', 'تأیید حذف کانفیگ'],
  'deleteconfirm_h': [
    'Ask before deleting a single config. Delete-all already asks.',
    'پیش از حذف یک کانفیگ بپرسد. حذف همه از قبل تأیید می‌خواهد.',
  ],
  'psiphon_d': [
    'Independent emergency transport (Psiphon). Starts with a built-in public bootstrap, like other Psiphon apps. Only real traffic through the tunnel counts as connected.',
    'انتقال اضطراری مستقل (سایفون). با بوت‌استرپ عمومی داخلی شروع می‌شود، مثل بقیه اپ‌های سایفونی. فقط ترافیک واقعی از تونل، به‌معنای متصل بودن است.',
  ],
  'psiphon_hint': [
    'Psiphon is trying servers one by one. On a filtered network this can take several minutes, and some networks block every server. Logs show each attempt.',
    'سایفون دارد سرورها را یکی‌یکی امتحان می‌کند. در شبکه‌های فیلترشده این کار چند دقیقه طول می‌کشد و بعضی شبکه‌ها همه سرورها را مسدود می‌کنند. جزئیات هر تلاش در لاگ‌هاست.',
  ],
  'psi_proxy_warn': [
    'Psiphon is a local proxy, NOT a system VPN: your browser and other apps do NOT use it automatically, so a browser page will not load through it even while Psiphon shows connected. Use the in-app speed test to check the tunnel itself.',
    'سایفون یک پروکسی محلی است، نه VPN سیستمی: مرورگر و بقیه اپ‌ها خودکار از آن استفاده نمی‌کنند، پس حتی وقتی سایفون متصل نشان می‌دهد، صفحه مرورگر از آن رد نمی‌شود. برای بررسی خود تونل، از تست سرعت داخل اپ استفاده کن.',
  ],
  'trafficfailed': ['Traffic failed', 'ترافیک نگرفت'],
  'deselectall': ['Deselect all', 'لغو انتخاب همه'],
  'retry': ['Retry', 'تلاش دوباره'],
  'psi_mode': ['Psiphon Mode', 'حالت سایفون'],
  'psi_mode_vpn': ['VPN (whole device)', 'VPN (کل گوشی)'],
  'psi_mode_proxy': ['Proxy (local only)', 'پروکسی (فقط محلی)'],
  'psi_mode_proxy_h': [
    'Only apps with their own proxy setting use Psiphon. No VPN key icon.',
    'فقط اپ‌هایی که خودشان تنظیم پروکسی دارند از سایفون استفاده می‌کنند. آیکن کلید VPN ندارد.',
  ],
  'psi_country': ['Country', 'کشور'],
  'psi_country_h': [
    'Psiphon will only try servers in this country. Takes effect on the next connect.',
    'سایفون فقط سرورهای این کشور را امتحان می‌کند. از اتصال بعدی اعمال می‌شود.',
  ],
  'all_regions': ['All regions', 'همه مناطق'],
  'close': ['Close', 'بستن'],
  'psisetup': ['Psiphon setup', 'تنظیم سایفون'],
  'psisetup_h': [
    'Psiphon starts with its built-in public bootstrap, so the tunnel itself needs no setup. Choose the mode and the country below; they take effect on the next connect.',
    'سایفون با بوت‌استرپ عمومی داخلی شروع می‌شود، پس خود تونل نیازی به تنظیم ندارد. حالت و کشور را پایین انتخاب کن؛ از اتصال بعدی اعمال می‌شوند.',
  ],
  'psi_mode_combo': ['Psiphon+V2ray', 'سایفون + V2ray'],
  'psi_combo_h': [
    'Chain a V2Ray config through the Psiphon tunnel: the config is reached through Psiphon, so it works where the config alone is blocked. Connects as a VPN, with the key icon.',
    'یک کانفیگ V2ray را از تونل سایفون رد کن: کانفیگ از طریق سایفون به سرورش می‌رسد، پس جایی که کانفیگ تنها مسدود است کار می‌کند. به‌صورت VPN وصل می‌شود، با آیکن کلید.',
  ],
  'psi_combo_links': ['V2Ray configs', 'کانفیگ‌های V2ray'],
  'psi_combo_links_h': [
    'Enter one config per line. They are tried in order, with a long timeout each, until one connects.',
    'هر خط یک کانفیگ. به ترتیب امتحان می‌شوند، هر کدام با تایم‌اوت طولانی، تا یکی وصل شود.',
  ],
  'psi_combo_useapp': ['Use the app\'s configs', 'استفاده از کانفیگ‌های اپ'],
  'psi_combo_useapp_h': [
    'Try the provider pool instead of your own configs: configs that already ping well first, then the next ones, never repeating within one attempt.',
    'به‌جای کانفیگ‌های خودت، از مجموعه پروایدرها امتحان کن: اول کانفیگ‌هایی که پینگ خوبی دارند، بعد بعدی‌ها، بدون تکرار در یک تلاش.',
  ],
  'psi_combo_on': ['Psiphon+V2ray Connected', 'سایفون + V2ray متصل شد'],
  'psi_combo_need': [
    'Enter at least one config, or turn on "Use the app\'s configs".',
    'دست‌کم یک کانفیگ وارد کن، یا «استفاده از کانفیگ‌های اپ» را روشن کن.',
  ],
  'psi_combo_nopool': [
    'No provider configs available. Refresh providers, or paste your own configs.',
    'کانفیگی از پروایدرها در دسترس نیست. پروایدرها را به‌روز کن، یا کانفیگ خودت را وارد کن.',
  ],
  'psi_combo_fail': [
    'Psiphon+V2ray: no config connected. Psiphon local proxy still works.',
    'سایفون + V2ray: هیچ کانفیگی وصل نشد. پروکسی محلی سایفون هنوز کار می‌کند.',
  ],
  'psi_proxy_local': ['Local proxy (default)', 'پروکسی محلی (پیش‌فرض)'],
  'psi_proxy_custom': ['Custom Proxy', 'پروکسی سفارشی'],
  'psi_proxy_custom_h': [
    'Psiphon connects through your own SOCKS proxy below, instead of dialing directly.',
    'سایفون به‌جای اتصال مستقیم، از طریق پروکسی SOCKS خودت که پایین می‌دهی وصل می‌شود.',
  ],
  'psi_proxy_ip': ['Proxy IP', 'آیپی پروکسی'],
  'psi_proxy_port': ['Proxy port', 'پورت پروکسی'],
  'ping_h': [
    'Ping is measured through the Psiphon tunnel, to an external endpoint, not to the Psiphon server itself.',
    'پینگ از طریق تونل سایفون و به یک سرور خارجی اندازه‌گیری می‌شود، نه خود سرور سایفون.',
  ],

  'providers': ['Subscription providers', 'ارائه‌دهندگان اشتراک'],
  'providers_h': [
    'Choose which providers Automatic is allowed to use, and the order it tries them in.',
    'انتخاب کنید خودکار از کدام ارائه‌دهندگان و با چه ترتیبی استفاده کند.',
  ],
  'updateselected': ['Update selected', 'به‌روزرسانی انتخاب‌شده‌ها'],
  'updateall': ['Update all', 'به‌روزرسانی همه'],
  'configs': ['Configs', 'کانفیگ‌ها'],
  'lastupdate': ['Updated', 'به‌روزرسانی شد'],
  'noneyet': ['not yet', 'هنوز نشده'],
  'fastlimit': ['once a day', 'یک‌بار در روز'],
  'enabledcount': ['enabled', 'فعال'],
  'trynext': ['Try next subscription', 'امتحان اشتراک بعدی'],
  'nomoresubs': [
    'No more subscriptions to try. Add or enable another one.',
    'اشتراک دیگری برای امتحان نیست. یکی دیگر اضافه یا فعال کنید.',
  ],
  'navigate': ['NAVIGATE', 'پیمایش'],
  'shortcuts': ['SHORTCUTS', 'میانبرها'],
  'quick': ['QUICK SETTINGS', 'تنظیمات سریع'],
  'aboutsec': ['ABOUT', 'درباره'],
  'update': ['Check for updates', 'بررسی به‌روزرسانی'],
  'share': ['Share the app', 'اشتراک‌گذاری برنامه'],
  'openapp': ['Open', 'باز کردن'],
  'scan_h': [
    'Three stages on your own network: a quick probe, five repeat probes on the fastest, then a real download. Only stable IPs are kept.',
    'سه مرحله روی اینترنت خودتان: بررسی سریع، پنج بار تکرار روی سریع‌ترین‌ها، و سپس دانلود واقعی. فقط آی‌پی‌های پایدار می‌مانند.',
  ],
  'updateranges': ['Update ranges', 'به‌روزرسانی رنج‌ها'],
  'usebest': ['Use the best', 'استفاده از بهترین'],
  'copytop': ['Copy top 20', 'کپی ۲۰ تای برتر'],
  'stage1': ['Stage 1 of 3: quick probe', 'مرحله ۱ از ۳: بررسی سریع'],
  'stage2': [
    'Stage 2 of 3: stability (5 tries each)',
    'مرحله ۲ از ۳: پایداری (۵ بار برای هر کدام)',
  ],
  'stage3': [
    'Stage 3 of 3: real download speed',
    'مرحله ۳ از ۳: سرعت دانلود واقعی',
  ],
  'conntype': ['Connection type', 'نوع اتصال'],
  'conntype_h': [
    'VPN tunnels the whole phone. Proxy only opens a local proxy (127.0.0.1) that apps can be pointed to.',
    'وی‌پی‌ان کل گوشی را تونل می‌کند. پروکسی فقط یک پروکسی محلی (127.0.0.1) باز می‌کند که برنامه‌ها به آن وصل می‌شوند.',
  ],
  'vpnmode': ['VPN', 'وی‌پی‌ان'],
  'proxymode': ['Proxy 127.0.0.1', 'پروکسی 127.0.0.1'],
  'strict': ['Strict traffic check', 'بررسی دقیق ترافیک'],
  'strict_h': [
    'Only show Connected when the server really answers. Turn off only to troubleshoot.',
    'فقط وقتی سرور واقعاً پاسخ می‌دهد متصل نشان بده. فقط برای عیب‌یابی خاموش کنید.',
  ],
  'apps': ['Apps', 'برنامه‌ها'],
  'apps_all': [
    'All apps use the VPN',
    'همه برنامه‌ها از وی‌پی‌ان استفاده می‌کنند',
  ],
  'apps_only': [
    'Only selected apps use the VPN',
    'فقط برنامه‌های انتخاب‌شده از وی‌پی‌ان استفاده می‌کنند',
  ],
  'apps_except': [
    'Selected apps skip the VPN',
    'برنامه‌های انتخاب‌شده از وی‌پی‌ان عبور می‌کنند',
  ],
  'search': ['Search apps', 'جستجوی برنامه‌ها'],
  'selectall': ['Select all', 'انتخاب همه'],
  'clearsel': ['Clear', 'پاک کردن'],
  'userapps': ['User', 'کاربر'],
  'sysapps': ['System', 'سیستم'],
  'chosen': ['Selected', 'انتخاب‌شده'],
  'proxyinfo': ['Local proxy', 'پروکسی محلی'],
  'deleteall': ['Delete all', 'حذف همه'],
  'deleteinvalid': ['Delete invalid', 'حذف نامعتبرها'],
  'testfirst': ['Test the configs first', 'ابتدا کانفیگ‌ها را تست کنید'],
  'cdnsetup': ['CDN Fronting setup', 'تنظیم فرانتینگ CDN'],
  'cdncfg': ['CDN configs (optional)', 'کانفیگ‌های CDN (اختیاری)'],
  'cdncfg_h': [
    'Paste vless / trojan / vmess WebSocket or gRPC configs that sit behind a CDN. Leave empty to use the pool.',
    'کانفیگ‌های وی‌لس / تروجان / وی‌مس وب‌سوکت یا gRPC پشت CDN را بچسبانید. خالی بگذارید تا از مجموعه استفاده شود.',
  ],
  'cdnfromproviders': ['Provider configs', 'کانفیگ‌های پروایدرها'],
  'cdnconfigs': ['CDN configs', 'کانفیگ‌های CDN'],
  'dnstest': ['DNS latency test', 'تست تأخیر DNS'],
  'portcheck': ['Port checker', 'بررسی پورت'],
  'portcheck_d': [
    'Check which TCP ports answer on a host',
    'ببین کدوم پورت‌های TCP روی یه هاست جواب می‌دن',
  ],
  'host': ['Host', 'هاست'],
  'ports': ['Ports (comma separated)', 'پورت‌ها (با ویرگول)'],
  'check': ['Check', 'بررسی'],
  'open': ['open', 'باز'],
  'closed': ['closed', 'بسته'],
  'dnstest_d': [
    'Measures how fast well-known DNS servers answer, from this phone.',
    'سرعت پاسخ سرورهای DNS معروف را از همین گوشی می‌سنجد.',
  ],
  'domaincheck': ['Domain checker', 'بررسی دامنه‌ها'],
  'domaincheck_d': [
    'Checks which popular sites are reachable through the current connection.',
    'بررسی می‌کند کدام سایت‌های معروف از طریق اتصال فعلی در دسترس‌اند.',
  ],
  'vlessmod': ['Vless config modifier', 'تغییر آی‌پی کانفیگ'],
  'vlessmod_d': [
    'Swaps the address in a vless/trojan config for a list of IPs. Useful for fronting through clean IPs.',
    'آدرس کانفیگ vless/trojan را با فهرستی از آی‌پی‌ها عوض می‌کند. برای فرانتینگ با آی‌پی تمیز کاربرد دارد.',
  ],
  'psi_attempts_total': ['Total Psiphon attempts', 'مجموع تلاش‌های سایفون'],
  'noreply': ['no reply', 'بدون پاسخ'],
  'reachable': ['reachable', 'در دسترس'],
  'blocked': ['blocked', 'مسدود'],
  'generate': ['Generate', 'ساختن'],
  'pasteconfig': [
    'Paste a vless / trojan config',
    'یک کانفیگ vless / trojan بچسبانید',
  ],
  'iplist': [
    'IPs: one per line, a range (a-b), or CIDR',
    'آی‌پی‌ها: هر خط یکی، بازه (a-b) یا CIDR',
  ],
  'customdns': ['Custom DNS IP', 'آی‌پی DNS دلخواه'],
  'customdomain': ['Custom domain', 'دامنه دلخواه'],
  'nettools': ['Network tools', 'ابزارهای شبکه'],
  'nettools_d': [
    'DNS, domain and config tools, so a separate checker app is not needed.',
    'ابزارهای DNS، دامنه و کانفیگ، تا به اپ بررسی جداگانه نیازی نباشد.',
  ],
  'addcustom': ['Add', 'افزودن'],
  'invalidconfig': [
    'That is not a vless/trojan link',
    'این لینک vless/trojan نیست',
  ],
  'fragment': ['TLS fragment', 'فرگمنت TLS'],
  'fragment_h': [
    'Cuts the TLS hello into pieces so filtering cannot read the host name.',
    'پیام TLS را تکه‌تکه می‌کند تا فیلترینگ نتواند نام هاست را بخواند.',
  ],
  'fraglen': ['Fragment length', 'طول فرگمنت'],
  'fragint': ['Interval (ms)', 'فاصله (میلی‌ثانیه)'],
  'fragall': ['Use fragment in all modes', 'استفاده از فرگمنت در همه حالت‌ها'],
  'save': ['Save and connect', 'ذخیره و اتصال'],
  'tun': ['VPN interface', 'رابط VPN'],
  'active': ['Active', 'فعال'],
  'missing': ['Not found', 'یافت نشد'],
  'copyall': ['Copy all', 'کپی همه'],
  'delsub': ['Delete subscription', 'حذف اشتراک'],
  'testsub': ['Test ping', 'تست پینگ'],
  'usesub': ['Use this subscription', 'استفاده از این اشتراک'],
  'volume': ['Usage', 'مصرف'],
  'inuse': ['In use', 'در حال استفاده'],
  'nocfg': [
    'No configs yet. Tap refresh.',
    'هنوز کانفیگی نیست. به‌روزرسانی را بزنید.',
  ],
  'clean_h': [
    'Leave empty to use each config as it is.',
    'خالی بگذارید تا هر کانفیگ همان‌طور که هست استفاده شود.',
  ],
  'disconnect': ['Disconnect', 'قطع اتصال'],
  'hosts': ['Host / SNI finder', 'یابنده هاست / SNI'],
  'hosttest': [
    'Find the best host for my network',
    'بهترین هاست را برای شبکه من پیدا کن',
  ],
  'hostnote': [
    'Tests real handshakes on your own internet, so the result fits your operator.',
    'روی اینترنت خودتان تست واقعی انجام می‌دهد، پس برای اپراتور شما مناسب است.',
  ],
  'selftest': ['Core self-test', 'آزمون هسته'],
  'realip': ['IP before VPN', 'آی‌پی قبل از VPN'],
  'speedtest': ['Speed test', 'تست سرعت'],
  'speedneedconn': [
    'Connect to a server first to run a speed test.',
    'برای تست سرعت اول به یک سرور وصل شو.',
  ],
  'spd_measuring_ping': ['Measuring ping…', 'در حال اندازه‌گیری پینگ…'],
  'spd_measuring_download': [
    'Measuring download…',
    'در حال اندازه‌گیری دانلود…',
  ],
  'spd_measuring_upload': ['Measuring upload…', 'در حال اندازه‌گیری آپلود…'],
  'spd_done': ['Done', 'انجام شد'],
  'spd_failed': [
    'Speed test failed. Check the connection and try again.',
    'تست سرعت ناموفق بود. اتصال را بررسی کن و دوباره تلاش کن.',
  ],
  'spd_cancelled': ['Test cancelled', 'تست لغو شد'],
  'spd_not_connected': ['not connected', 'متصل نیست'],
  'spd_via_tunnel': ['via active tunnel', 'از طریق تونل فعال'],
  'spd_bare_network': [
    'bare network (app bypasses its own tunnel in VPN mode)',
    'شبکه بدون تونل (اپ در حالت VPN از تونل خودش رد نمی‌شود)',
  ],
  'spd_mbps_download': ['Mbps download', 'Mbps دانلود'],
  'spd_jitter': ['Jitter', 'جیتر'],
  'spd_failed_probes': ['Failed probes', 'پروب‌های ناموفق'],
  'spd_duration': ['Duration', 'مدت'],
  'spd_mode': ['Mode', 'حالت'],
  'spd_dl_unfinished': [
    'Download did not finish on this tunnel',
    'دانلود روی این تونل کامل نشد',
  ],
  'spd_ul_unavailable': ['Upload unavailable', 'آپلود در دسترس نیست'],
  'spd_packet_loss': [
    'Packet loss is not claimed from HTTP probes; only failed probe counts are shown.',
    'از روی پروب‌های HTTP نمی‌شود قطعی بسته را گفت؛ فقط تعداد پروب‌های ناموفق نشان داده می‌شود.',
  ],
  'spd_graph': ['Download speed over time', 'سرعت دانلود در طول زمان'],
  'spd_no_tests': ['No completed tests yet.', 'هنوز تست کاملی انجام نشده.'],
  'spd_na': ['N/A', 'ناموجود'],
  'history': ['History', 'تاریخچه'],
  'retest': ['Retest', 'تست دوباره'],
  'step1': ['Pool', 'مجموعه'],
  'step2': ['Test', 'تست'],
  'step3': ['Connect', 'اتصال'],
  'step4': ['Verify', 'تأیید'],
  'subtext': ['Copy as sub', 'کپی به صورت ساب'],
  'empty': [
    'Nothing here yet. Tap Paste to add configs or subscription links.',
    'هنوز چیزی نیست. برای افزودن کانفیگ یا لینک اشتراک روی چسباندن بزنید.',
  ],
  'favorites': ['Favorites', 'موردعلاقه‌ها'],
  'nofav': [
    'Add a config to favorites first',
    'اول یک کانفیگ را به موردعلاقه‌ها اضافه کن',
  ],
  'favdelall': ['Delete all favorites', 'حذف همه موردعلاقه‌ها'],
  'added': ['Added', 'اضافه شد'],
  'copied': ['Copied', 'کپی شد'],
  'selected': [
    'Selected. Go to Home and tap the button.',
    'انتخاب شد. به خانه بروید و دکمه را بزنید.',
  ],
  'addsub': ['Add subscription', 'افزودن اشتراک'],
  'refresh': ['Refresh', 'به‌روزرسانی'],
  'refreshsubinfo': [
    'Refresh remaining usage and time',
    'به‌روزرسانی مصرف و زمان باقی‌مانده',
  ],
  'import': ['Import configs', 'وارد کردن کانفیگ‌ها'],
  'profiles': ['Profiles', 'پروفایل‌ها'],
  'mkprofile': [
    'Create profile from selected servers',
    'ساخت پروفایل از سرورهای انتخاب‌شده',
  ],
  'name': ['Name', 'نام'],
  'use': ['Use', 'استفاده'],
  'fronting': ['CDN Fronting', 'فرانتینگ CDN'],
  'cleanip': ['Clean IP', 'آی‌پی تمیز'],
  'fronthost': ['Host / SNI domain', 'دامنه هاست / SNI'],
  'scanner': ['Clean IP scanner', 'اسکنر آی‌پی تمیز'],
  'start': ['Start', 'شروع'],
  'stop': ['Stop', 'توقف'],
  'scanned': ['Scanned', 'اسکن‌شده'],
  'found': ['Found', 'یافت‌شده'],
  'myip': ['Check my IP', 'بررسی IP من'],
  'language': ['Language', 'زبان'],
  'theme': ['Theme', 'پوسته'],
  'accent': ['Accent color', 'رنگ تأکید'],
  'bypass': [
    'Bypass apps (package names)',
    'برنامه‌های خارج از VPN (نام بسته)',
  ],
  'logs': ['Logs', 'گزارش‌ها'],
  'selectnone': ['Clear selection', 'پاک کردن انتخاب'],
  'selectedcount': ['selected', 'انتخاب‌شده'],
  'searchsubs': [
    'Search subscriptions and configs',
    'جستجوی اشتراک‌ها و کانفیگ‌ها',
  ],
  'searchfav': ['Search favourites', 'جستجوی علاقه‌مندی‌ها'],
  'sortspeed': ['Sort by speed', 'مرتب‌سازی بر اساس سرعت'],
  'ech': ['ECH config list (base64)', 'لیست کانفیگ ECH (بیس۶۴)'],
  'ech_d': [
    'Optional. Applied to TLS configs that have no ECH of their own.',
    'اختیاری. روی کانفیگ‌های TLS که ECH خودشان را ندارند اعمال می‌شود.',
  ],
  'ciphers': ['TLS cipher suites', 'مجموعه رمزهای TLS'],
  'ciphers_d': [
    'Optional, colon-separated. Empty keeps the core default.',
    'اختیاری، جدا شده با دونقطه. خالی یعنی پیش‌فرض هسته.',
  ],
  'diag_export': [
    'Export diagnostics (redacted)',
    'خروجی عیب‌یابی (بدون اطلاعات حساس)',
  ],
  'battery': ['Background / battery exemption', 'معافیت پس‌زمینه و باتری'],
  'battery_d': [
    'Let Android keep V2rayAG running in the background so tunnels and prewarm are not killed.',
    'بگذار اندروید V2rayAG را در پس‌زمینه نگه دارد تا تونل و تست پس‌زمینه کشته نشوند.',
  ],
  'dlupdate': ['Download update in app', 'دانلود آپدیت داخل اپ'],
  'downloading': ['Downloading update', 'در حال دانلود آپدیت'],
  'welcome': ['Welcome to V2rayAG', 'به V2rayAG خوش آمدی'],
  'welcome_d': [
    'Tap the power button with Automatic mode and the app finds the best real server for you. Add your own subscriptions any time from the Subscriptions tab.',
    'با حالت خودکار دکمه پاور را بزن؛ اپ بهترین سرور واقعی را برایت پیدا می‌کند. هر وقت خواستی از تب اشتراک‌ها اشتراک خودت را اضافه کن.',
  ],
  'gotit': ['Got it', 'فهمیدم'],
  'validate': ['Validate with real delay', 'اعتبارسنجی با پینگ واقعی'],

  'about': ['About', 'درباره'],
  'dev': ['Developer: HashtagAlireza', 'توسعه‌دهنده: HashtagAlireza'],
  'aboutdesc': [
    'A fast, reliable proxy client built for filtered networks: automatic connection picks the strongest working server, with Psiphon and WARP built in.',
    'کلاینت پروکسی سریع و مطمئن برای شبکه‌های فیلترشده: اتصال خودکار قوی‌ترین سرور سالم را انتخاب می‌کند و سایفون و WARP هم داخلش هست.',
  ],
  'aboutfeatures': [
    'Automatic / Smart connect with real-traffic testing\nPsiphon (Wild mode) and WARP\nSubscriptions, favorites and share links\nClean-IP, host and edge scanners\nPer-app routing, ads and malicious-link blocking\nLive traffic, speed test and AI assistant',
    'اتصال خودکار و هوشمند با تست ترافیک واقعی\nسایفون (حالت وحشی) و WARP\nاشتراک‌ها، موردعلاقه‌ها و لینک اشتراک‌گذاری\nاسکنر آی‌پی تمیز، هاست و لبه\nمسیریابی per-app و بلاک تبلیغات و لینک مخرب\nترافیک زنده، تست سرعت و دستیار هوش مصنوعی',
  ],
  'github': ['GitHub', 'گیت‌هاب'],
  'reset': ['Reset all data', 'بازنشانی همه داده‌ها'],
  'clear': ['Clear', 'پاک کردن'],
  'cancel': ['Cancel', 'انصراف'],
  'ok': ['OK', 'تأیید'],
  'link': ['Subscription link', 'لینک اشتراک'],
  // v1.0.7
  'copyaddr': ['Copy address', 'کپی آدرس'],
  'detecting': ['Detecting…', 'در حال تشخیص…'],
  'cat_fronting': ['CDN fronting', 'فرانتینگ CDN'],
  'cat_fronting_d': [
    'Your clean IP and front host for CDN mode.',
    'آی‌پی تمیز و هاست فرانت شما برای حالت CDN.',
  ],
  'cat_scan': ['IP scanner', 'اسکنر آی‌پی'],
  'cat_scan_d': [
    'Finds clean, fast IPs on your own network.',
    'آی‌پی‌های تمیز و سریع را روی اینترنت خودتان پیدا می‌کند.',
  ],
  'cat_hosts': ['Host / SNI finder', 'یابنده هاست / SNI'],
  'cat_hosts_d': [
    'Tests which hosts work as a fronting SNI on your operator. Only hosts that answer Cloudflare pass.',
    'تست می‌کند کدام هاست‌ها روی اپراتور شما به‌عنوان SNI فرانت کار می‌کنند. فقط هاست‌هایی که به کلادفلر جواب بدهند قبول می‌شوند.',
  ],
  'cat_checks': ['Connection checks', 'بررسی‌های اتصال'],
  'cat_checks_d': [
    'Quick self-tests and your current IP.',
    'تست‌های سریع خودکار و آی‌پی فعلی شما.',
  ],
  'cat_net': ['Network tools', 'ابزارهای شبکه'],
  'cat_net_d': [
    'DNS speed, domain reachability and config editing.',
    'سرعت DNS، دسترسی دامین‌ها و ویرایش کانفیگ.',
  ],
  'cat_codec': ['Base64 encode / decode', 'انکود / دیکود Base64'],
  'cat_codec_d': [
    'Encode or decode any text, link or config, both directions.',
    'هر متن، لینک یا کانفیگی را در هر دو جهت انکود یا دیکود کنید.',
  ],
  'cat_leak': ['Leak test & kill switch', 'تست نشت و کیل‌سوئیچ'],
  'cat_leak_d': [
    'Check what the internet sees with the VPN on, and lock the device to the VPN.',
    'بررسی کنید با روشن بودن VPN اینترنت چه چیزی می‌بیند، و دستگاه را به VPN قفل کنید.',
  ],
  // Tools tab groups (Connect/Chain/Share, Scan/Find, Test/Check, Convert)
  'tools_g_connect': ['Connect, chain & share', 'اتصال، زنجیره و اشتراک'],
  'tools_g_connect_d': [
    'CDN fronting address, two-server chain and sharing your tunnel.',
    'آدرس فرانتینگ CDN، زنجیره دو سروره و اشتراک‌گذاری تونل شما.',
  ],
  'tools_g_scan': ['Scan & find', 'اسکن و پیدا کردن'],
  'tools_g_scan_d': [
    'Find clean IPs and a working front host on your own network.',
    'آی‌پی تمیز و هاست فرانت سالم را روی شبکه خودتان پیدا کنید.',
  ],
  'tools_g_test': ['Test & check', 'تست و بررسی'],
  'tools_g_test_d': [
    'Self-test, your IP, DNS, domains, ports and leak check.',
    'آزمون هسته، آی‌پی شما، DNS، دامنه‌ها، پورت‌ها و تست نشت.',
  ],
  'tools_g_convert': ['Convert', 'تبدیل'],
  'tools_g_convert_d': [
    'Rewrite a config address, or encode and decode Base64.',
    'آدرس کانفیگ را بازنویسی کنید، یا Base64 انکود و دیکود کنید.',
  ],
  'tools_chain_d': [
    'Connect through two servers: entry, then exit.',
    'از دو سرور وصل شوید: اول ورودی، بعد خروجی.',
  ],
  'tools_share_d': [
    'Share your tunnel on Wi-Fi or hotspot, or join a shared one.',
    'تونلتان را روی وای‌فای یا هات‌اسپات به اشتراک بگذارید، یا به تونل اشتراکی وصل شوید.',
  ],
  'useip': ['Use this IP', 'استفاده از این آی‌پی'],
  'scanresults': ['Scan results', 'نتایج اسکن'],
  'importedips': ['Imported IPs', 'آی‌پی‌های واردشده'],
  'invaliddomain': ['That is not a valid domain', 'دامنه معتبر نیست'],
  'invalidip': ['That is not a valid IPv4 address', 'آدرس IPv4 معتبر نیست'],
  'checkfailed': ['Check failed', 'بررسی ناموفق بود'],
  'realms': ['real', 'واقعی'],
  'realnotraffic': ['real: no traffic', 'واقعی: ترافیک نگرفت'],
  'leak_realip': [
    'Real IP (direct, no tunnel)',
    'آی‌پی واقعی (مستقیم، بدون تونل)',
  ],
  'leak_exitip': ['Exit IP (through the tunnel)', 'آی‌پی خروجی (از طریق تونل)'],
  'leak_capture': ['Capture real IP', 'ثبت آی‌پی واقعی'],
  'leak_refresh': ['Refresh', 'به‌روزرسانی'],
  'leak_dns': [
    'DNS servers declared by the connected config',
    'سرورهای DNS اعلام‌شده در کانفیگ متصل',
  ],
  'leak_dns_none': [
    'None declared: the system resolver is used.',
    'چیزی اعلام نشده: از resolver سیستم استفاده می‌شود.',
  ],
  'leak_ok': [
    'No IP leak: sites see the exit IP, not your real IP.',
    'نشت آی‌پی نیست: سایت‌ها آی‌پی خروجی را می‌بینند، نه آی‌پی واقعی شما.',
  ],
  'leak_warn': [
    'LEAK: the exit IP equals your real IP — traffic is not tunneled.',
    'نشت: آی‌پی خروجی با آی‌پی واقعی یکی است — ترافیک از تونل نمی‌گذرد.',
  ],
  'leak_unknown': [
    'Cannot verify: the exit IP is unknown (geo lookup failed).',
    'قابل بررسی نیست: آی‌پی خروجی نامشخص است (تشخیص لوکیشن ناموفق بود).',
  ],
  'leak_off': [
    'VPN is off: everything sees your real IP. This is not a leak, it is unprotected.',
    'VPN خاموش است: همه آی‌پی واقعی شما را می‌بینند. این نشت نیست، بدون محافظت است.',
  ],
  'leak_noconfig': ['No config connected.', 'کانفیگی متصل نیست.'],
  'kill_title': [
    'Kill switch (Android system setting)',
    'کیل‌سوئیچ (تنظیم سیستمی اندروید)',
  ],
  'kill_d': [
    'In the VPN settings, turn on "Always-on VPN" and "Block connections without VPN" for V2rayAG. Then, if the tunnel drops, Android blocks all traffic instead of leaking it.',
    'در تنظیمات VPN، برای V2rayAG گزینه‌های «VPN همیشه روشن» و «مسدود کردن اتصالات بدون VPN» را فعال کنید. آن‌وقت اگر تونل قطع شود، اندروید همه ترافیک را مسدود می‌کند به‌جای اینکه نشت بدهد.',
  ],
  'kill_open': ['Open VPN settings', 'باز کردن تنظیمات VPN'],
  'kill_note': [
    'Android does not let apps read these toggles, so check them yourself on that screen.',
    'اندروید اجازه نمی‌دهد اپ‌ها این گزینه‌ها را بخوانند، پس خودتان روی همان صفحه بررسی کنید.',
  ],
  'kill_openfail': ['Could not open VPN settings', 'تنظیمات VPN باز نشد'],
  'pingall': ['Ping all', 'پینگ همه'],
  'sortall': ['Sort all', 'مرتب‌سازی همه'],
  'sortedall': ['All subscriptions sorted', 'همه اشتراک‌ها مرتب شدند'],
  'createprofile': ['Create profile', 'ساخت پروفایل'],
  'subname': ['Subscription name', 'نام اشتراک'],
  'suburl': ['Subscription link', 'لینک اشتراک'],
  'addfav': ['Add to Favourite', 'افزودن به علاقه‌مندی‌ها'],
  'faved': ['Favourited', 'در علاقه‌مندی‌ها'],
  'cat_backup': ['Backup & restore', 'پشتیبان و بازیابی'],
  'cat_backup_d': [
    'Export everything (servers, subscriptions, favorites, settings, chat history) to one file, and restore it after a reinstall.',
    'همه‌چیز (سرورها، اشتراک‌ها، علاقه‌مندی‌ها، تنظیمات، تاریخچه چت) را در یک فایل خروجی بگیرید و بعد از نصب دوباره برگردانید.',
  ],
  'backup_export': ['Export backup', 'خروجی پشتیبان'],
  'backup_restore': ['Restore backup', 'بازیابی پشتیبان'],
  'backup_exported': ['Backup exported', 'پشتیبان خروجی گرفته شد'],
  'backup_restored': ['Backup restored', 'پشتیبان بازیابی شد'],
  'backup_invalid': [
    'Not a valid V2rayAG backup',
    'پشتیبان معتبر V2rayAG نیست',
  ],
  'backup_connected': [
    'Disconnect first, then restore',
    'اول قطع کنید، بعد بازیابی کنید',
  ],
  'backup_confirm': [
    'Restore this backup? Current servers, settings and chats will be replaced.',
    'این پشتیبان بازیابی شود؟ سرورها، تنظیمات و چت‌های فعلی جایگزین می‌شوند.',
  ],
  'codec_input': ['Text', 'متن'],
  'codec_decode': ['Decode', 'دیکود'],
  'codec_encode': ['Encode', 'انکود'],
  'codec_output': ['Result', 'نتیجه'],
  'codec_copy': ['Copy result', 'کپی نتیجه'],
  'codec_clear': ['Clear', 'پاک کردن'],
  'codec_invalid': ['Not valid base64', 'Base64 معتبر نیست'],
  'hostgrid_d': [
    'Tap a host to use it as the front host. Green = works on your network, red = no reply.',
    'برای استفاده به‌عنوان هاست فرانت روی یک هاست بزنید. سبز یعنی روی شبکه شما کار می‌کند، قرمز یعنی جواب نداد.',
  ],
  'importfile': ['Import .txt file', 'وارد کردن فایل txt'],
  'copyhealthy': ['Copy healthy', 'کپی سالم‌ها'],
  'copyworking': ['Copy working', 'کپی موارد سالم'],
  'importips': ['Import IPs (.txt)', 'وارد کردن آی‌پی‌ها (txt)'],
  'importdomains': ['Import domains (.txt)', 'وارد کردن دامین‌ها (txt)'],
  'importdns': ['Import DNS (.txt)', 'وارد کردن DNS (txt)'],
  'testimported': ['Test imported', 'تست واردشده‌ها'],
  'ipv6': ['IPv6 DNS', 'DNS نسخه ۶'],
  'ipv6_h': [
    'On by default, like other clients: core-mode configs resolve both IPv4 and IPv6 (Xray queryStrategy UseIP). Off = IPv4 only. Core modes only, never Psiphon; configs with a literal IP are unaffected.',
    'پیش‌فرض روشن است، مثل بقیه کلاینت‌ها: کانفیگ‌های حالت‌های اصلی هر دو IPv4 و IPv6 را resolve می‌کنند (queryStrategy UseIP در Xray). خاموش = فقط IPv4. فقط حالت‌های اصلی، هرگز سایفون؛ کانفیگ‌هایی که آی‌پی مستقیم دارند تأثیری نمی‌گیرند.',
  ],
  'sharevpn': ['Share VPN', 'اشتراک‌گذاری VPN'],
  'sharenotconn': [
    'Connect first, then share.',
    'اول وصل شوید، بعد اشتراک بگذارید.',
  ],
  'shareunavail': [
    'No shareable local proxy found. In VPN mode the local proxy needs credentials only the system knows, so sharing needs Proxy mode: switch the connection type to Proxy and reconnect, then start sharing.',
    'پروکسی محلی قابل اشتراک پیدا نشد. در حالت VPN پروکسی محلی به رمزهایی نیاز دارد که فقط سیستم می‌داند، پس اشتراک‌گذاری به حالت پروکسی نیاز دارد: نوع اتصال را به پروکسی تغییر بدهید و دوباره وصل شوید، بعد اشتراک را شروع کنید.',
  ],
  'sharefailed': ['Sharing failed:', 'اشتراک‌گذاری ناموفق بود:'],
  'sharewarn': [
    'Warning: anyone on the same Wi-Fi or hotspot can use your tunnel while sharing is on. Sharing stops the moment you disconnect.',
    'هشدار: هر کسی که روی همان وای‌فای یا هات‌اسپات باشد، تا وقتی اشتراک روشن است می‌تواند از تونل شما استفاده کند. اشتراک با قطع اتصال شما متوقف می‌شود.',
  ],
  'sharestart': ['Start sharing', 'شروع اشتراک‌گذاری'],
  'sharestop': ['Stop sharing', 'توقف اشتراک‌گذاری'],
  'shareaddr': ['Share address', 'آدرس اشتراک'],
  'sharecopy': ['Copy share address', 'کپی آدرس اشتراک'],
  'sharevia': ['Sharing via', 'اشتراک از طریق'],
  'sharejoin': ['Join a shared VPN', 'وصل شدن به VPN اشتراکی'],
  'sharejoin_d': [
    'Enter the address someone sharing their VPN gave you. No subscription or config of your own is needed.',
    'آدرسی را که کسی که VPN خودش را به اشتراک گذاشته به شما داده وارد کنید. به اشتراک یا کانفیگ خودتان نیازی نیست.',
  ],
  'sharehost': ['Sharer IP', 'آیپی اشتراک‌گذارنده'],
  'shareport': ['Port', 'پورت'],
  'shareuser': ['Username (optional)', 'نام کاربری (اختیاری)'],
  'sharepass': ['Password (optional)', 'رمز (اختیاری)'],
  'shareconnect': ['Connect via shared proxy', 'اتصال از طریق پروکسی اشتراکی'],
  'shareinfo': ['How sharing works', 'اشتراک‌گذاری چطور کار می‌کند'],
  'shareswitchproxy': [
    'Switch to Proxy mode and reconnect',
    'تغییر به حالت پروکسی و اتصال دوباره',
  ],
  'shareswitchproxy_d': [
    'Sharing needs Proxy mode (in VPN mode the local proxy is locked). This disconnects and reconnects in Proxy mode; start sharing afterwards.',
    'اشتراک‌گذاری به حالت پروکسی نیاز دارد (در حالت VPN پروکسی محلی قفل است). این کار اتصال را قطع و در حالت پروکسی دوباره وصل می‌کند؛ بعد از آن اشتراک را شروع کنید.',
  ],
  'shareinfo1': [
    'Shared Wi-Fi: both phones on the same Wi-Fi. The sharer connects V2rayAG (Proxy mode) and starts sharing; the joiner enters the sharer\'s IP and port in this page (or as a SOCKS5 proxy in another app) and connects. The joiner\'s traffic then rides the sharer\'s tunnel.',
    'وای‌فای مشترک: هر دو گوشی روی یک وای‌فای باشند. اشتراک‌گذارنده V2rayAG را (در حالت پروکسی) وصل می‌کند و اشتراک را شروع می‌کند؛ وصل‌شونده آیپی و پورت او را در همین صفحه (یا به‌عنوان پروکسی SOCKS5 در اپ دیگر) وارد می‌کند و وصل می‌شود. ترافیک وصل‌شونده بعد از تونل اشتراک‌گذارنده رد می‌شود.',
  ],
  'shareinfo2': [
    'Hotspot: the sharer turns on the phone hotspot and connects V2rayAG (Proxy mode). The joiner joins the hotspot, then enters the sharer\'s hotspot IP (usually 192.168.43.1) and the share port here and connects. Note: Android hotspot clients bypass the sharer\'s VPN by default — that is exactly why the joiner must set the proxy; without it, the joiner is NOT tunneled.',
    'هات‌اسپات: اشتراک‌گذارنده هات‌اسپات گوشی را روشن و V2rayAG را (در حالت پروکسی) وصل می‌کند. وصل‌شونده به هات‌اسپات وصل می‌شود، بعد آیپی هات‌اسپات اشتراک‌گذارنده (معمولاً 192.168.43.1) و پورت اشتراک را اینجا وارد می‌کند و وصل می‌شود. توجه: کلاینت‌های هات‌اسپات اندروید به‌طور پیش‌فرض VPN اشتراک‌گذارنده را دور می‌زنند — دقیقاً به همین دلیل وصل‌شونده باید پروکسی را تنظیم کند؛ بدون آن، وصل‌شونده تونل نمی‌شود.',
  ],
  'shareinfo3': [
    'Through the V2rayAG app (recommended): the joiner needs no subscription and no config — just the sharer\'s IP and port (and username/password only if the sharer set them; V2rayAG shares need none). Enter them above and tap Connect: the whole device routes through the sharer\'s tunnel, verified with the same real-traffic check as any other connection. In another app (for example Telegram: Settings → Data and Storage → Proxy), add the same address as a SOCKS5 proxy — only that app is tunneled, not the whole device.',
    'از طریق اپ V2rayAG (پیشنهادی): وصل‌شونده به اشتراک یا کانفیگ نیازی ندارد — فقط آیپی و پورت اشتراک‌گذارنده (و نام کاربری/رمز فقط اگر اشتراک‌گذارنده گذاشته باشد؛ اشتراک V2rayAG نیازی به آن ندارد). آن‌ها را بالا وارد کنید و «اتصال» را بزنید: کل گوشی از تونل اشتراک‌گذارنده رد می‌شود، با همان بررسی ترافیک واقعی مثل هر اتصال دیگر. در اپ دیگر (مثلاً تلگرام: تنظیمات → داده و حافظه → پروکسی)، همان آدرس را به‌عنوان پروکسی SOCKS5 اضافه کنید — فقط همان اپ تونل می‌شود، نه کل گوشی.',
  ],
  'aichat': ['AI chat', 'چت هوش مصنوعی'],
  'aiask': ['Ask about V2rayAG…', 'درباره V2rayAG بپرسید…'],
  'ainokey': [
    'No AI key is set yet. The key comes from the project\'s AI_API_KEY secret (or type your own key in Settings → AI). Nothing was sent.',
    'هنوز کلید هوش مصنوعی تنظیم نشده است. کلید از سکرت AI_API_KEY پروژه می‌آید (یا کلید خودتان را در تنظیمات → هوش مصنوعی وارد کنید). چیزی ارسال نشد.',
  ],
  'aifailed': ['AI request failed', 'درخواست هوش مصنوعی ناموفق بود'],
  'aithinking': ['Thinking…', 'در حال فکر کردن…'],
  'aiattach': ['log attached', 'لاگ پیوست شد'],
  'ailogline': ['log line attached', 'یک خط لاگ پیوست شد'],
  'aiquestions': ['Questions you can tap', 'سؤال‌هایی که می‌توانید بزنید'],
  'aisettings': ['AI settings', 'تنظیمات هوش مصنوعی'],
  'aikey': ['Your AI key (optional)', 'کلید هوش مصنوعی شما (اختیاری)'],
  'aikey_h': [
    'Leave empty to use the key built into the app (project secret AI_API_KEY). Your own key here overrides it on this phone only, and is never sent anywhere except the AI provider when you ask a question.',
    'خالی بگذارید تا از کلید داخل اپ استفاده شود (سکرت AI_API_KEY پروژه). کلید خودتان در اینجا فقط روی همین گوشی جایگزین آن می‌شود و جز هنگام پرسیدن سؤال به ارائه‌دهنده هوش مصنوعی، هیچ‌جا ارسال نمی‌شود.',
  ],
  'aiexplain_q': [
    'Explain this log line in simple language.',
    'این خط لاگ را به زبان ساده توضیح بده.',
  ],
  'aikey_own': [
    'Your own key is set on this phone.',
    'کلید خودتان روی همین گوشی تنظیم شده است.',
  ],
  'aikey_builtin': [
    'Built-in project key is active.',
    'کلید داخلی پروژه فعال است.',
  ],
  'aikey_none': [
    'No key yet — AI chat will explain how to set one.',
    'هنوز کلیدی نیست — چت هوش مصنوعی نحوه تنظیم آن را توضیح می‌دهد.',
  ],
  'aimodel': [
    'Model (GLM-4.5 Flash is the default — changeable)',
    'مدل (پیش‌فرض GLM-4.5 Flash است — قابل تغییر)',
  ],
  'gonkakey': ['GonkaRouter API key', 'کلید API گونکا راوتر'],
  'gonkakey_h': [
    'Optional: the GonkaRouter key from gonkarouter.io (or the GONKA_API_KEY repo secret, baked at build). Overrides the baked key on this device.',
    'اختیاری: کلید گونکا راوتر از gonkarouter.io (یا سکرت GONKA_API_KEY که در بیلد پخته می‌شود). روی همین گوشی جایگزین کلید پخته‌شده می‌شود.',
  ],
  'gonkanokey': [
    'No GonkaRouter key set. Add it in Settings → AI, or set the GONKA_API_KEY repo secret and rebuild.',
    'کلید گونکا راوتر تنظیم نشده. آن را در Settings → AI وارد کنید، یا سکرت GONKA_API_KEY را بگذارید و دوباره بیلد بگیرید.',
  ],
  'cfaccount': ['Cloudflare account ID', 'شناسه حساب Cloudflare'],
  'cfapikey': ['Cloudflare API key', 'کلید API Cloudflare'],
  'cfhint': [
    'Used only by the V2rayAG Ai provider, on this phone only. Your key is never sent anywhere except Cloudflare when you ask a question.',
    'فقط برای ارائه‌دهنده V2rayAG Ai و فقط روی همین گوشی استفاده می‌شود. کلید شما جز هنگام پرسیدن سؤال به Cloudflare، هیچ‌جا ارسال نمی‌شود.',
  ],
  'cfnokey': [
    'V2rayAG Ai is not set up yet. Enter your Cloudflare account ID and API key in Settings → AI.',
    'V2rayAG Ai هنوز تنظیم نشده است. شناسه حساب و کلید API خود را در تنظیمات → هوش مصنوعی وارد کنید.',
  ],
  'gonkacredit': [
    'AI credit exhausted — top up the provider account.',
    'اعتبار هوش مصنوعی تمام شده — حساب ارائه‌دهنده را شارژ کنید.',
  ],
  'aionline': ['Online', 'آنلاین'],
  'aioffline': ['Offline — no key', 'آفلاین — بدون کلید'],
  'aiattachlogs': ['Attach current logs', 'پیوست لاگ‌های فعلی'],
  'aiattachmenu': ['Attach', 'پیوست'],
  'aiphotos': ['Send Photos', 'ارسال عکس'],
  'aifiles': ['Send Files', 'ارسال فایل'],
  'ailogs': ['Send current Logs', 'ارسال لاگ‌های فعلی'],
  'ainovision': [
    'This model cannot see images — pick a vision-capable model, or send your question as text.',
    'این مدل نمی‌تواند عکس ببیند — یک مدل با قابلیت دیدن عکس انتخاب کنید، یا سؤالتان را متنی بفرستید.',
  ],
  'aibigimage': [
    'That image is too large to send (max 4 MB).',
    'این عکس برای ارسال خیلی بزرگ است (حداکثر ۴ مگابایت).',
  ],
  'aibigfile': [
    'That file is too large to attach (max 2 MB of text).',
    'این فایل برای پیوست خیلی بزرگ است (حداکثر ۲ مگابایت متن).',
  ],
  'aibadfile': [
    'Could not read that file as text.',
    'نتوانستم آن فایل را به‌صورت متن بخوانم.',
  ],
  'aiaddmine': ['Add yours', 'افزودن مدل خودم'],
  'aicustom': ['Add your own model', 'افزودن مدل خودت'],
  'aiprovider': ['Provider name', 'نام ارائه‌دهنده'],
  'aibaseurl': ['Base URL', 'آدرس پایه'],
  'aiapikey': ['API key', 'کلید API'],
  'aitestadd': ['Test & Add', 'تست و افزودن'],
  'aitestok': [
    'Provider added with its real models.',
    'ارائه‌دهنده با مدل‌های واقعی‌اش اضافه شد.',
  ],
  'aitestfail': ['Test failed', 'تست ناموفق بود'],
  'aifillall': ['Fill in all three fields.', 'هر سه کادر را پر کنید.'],
  'ainewchat': ['New chat', 'چت جدید'],
  'aichats': ['Chats', 'چت‌ها'],
  'aichatempty': ['No chats yet', 'هنوز چتی نیست'],
  'aideletechat': ['Delete chat', 'حذف چت'],
  'customnokey': [
    'That custom provider is gone — pick a model again.',
    'آن ارائه‌دهنده دیگر نیست — دوباره یک مدل انتخاب کنید.',
  ],
  'airemote': [
    'AI remote config URL (optional)',
    'آدرس فایل تنظیمات از راه دور هوش مصنوعی (اختیاری)',
  ],
  'airemote_h': [
    'A JSON file you host anywhere (for example {"key": "…", "base_url": "…", "model": "…"}). When AI work starts, the app fetches it once and applies the key, base URL and model — so a rotated key reaches all phones with no new app version. Empty = off. Note: anyone with this URL can read the key inside it, just like a key baked into the app.',
    'یک فایل JSON که هرجا می‌خواهید میزبانی می‌کنید (مثلاً {"key": "…", "base_url": "…", "model": "…"}). موقع شروع کار با هوش مصنوعی، اپ یک بار آن را می‌خواند و کلید، آدرس پایه و مدل را اعمال می‌کند — پس کلید چرخانده‌شده بدون نسخه جدید اپ به همه گوشی‌ها می‌رسد. خالی = خاموش. توجه: هرکس این آدرس را داشته باشد می‌تواند کلید داخلش را بخواند، درست مثل کلیدی که داخل اپ جاسازی شده است.',
  ],
  'airemoteempty': [
    'No remote config URL is set.',
    'آدرس تنظیمات از راه دور تنظیم نشده است.',
  ],
  'airefresh': ['Refresh AI settings', 'به‌روزرسانی تنظیمات هوش مصنوعی'],
  'airemoteok': [
    'AI settings updated from the remote config.',
    'تنظیمات هوش مصنوعی از فایل از راه دور به‌روز شد.',
  ],
  'airemotefail': [
    'Could not fetch the remote AI settings',
    'دریافت تنظیمات از راه دور هوش مصنوعی ممکن نشد',
  ],
  'aikeybad': [
    'The AI key looks invalid or expired (HTTP 401). Check the key in Settings → AI, or the project secret if you use the built-in key.',
    'کلید هوش مصنوعی نامعتبر یا منقضی به نظر می‌رسد (خطای HTTP 401). کلید را در تنظیمات → هوش مصنوعی بررسی کنید، یا اگر از کلید داخلی استفاده می‌کنید سکرت پروژه را.',
  ],
  'aiquota': [
    'AI quota or rate limit reached (HTTP 429). Wait a bit and try again, or replace the key.',
    'سهمیه یا محدودیت سرعت هوش مصنوعی تمام شده است (خطای HTTP 429). کمی صبر کنید و دوباره تلاش کنید، یا کلید را عوض کنید.',
  ],
  'aiforbidden': [
    'AI access forbidden (HTTP 403). The key may not have access to this model.',
    'دسترسی به هوش مصنوعی ممنوع است (خطای HTTP 403). شاید کلید به این مدل دسترسی ندارد.',
  ],
  'aiserver': [
    'AI server error — try again shortly',
    'خطای سرور هوش مصنوعی — کمی بعد دوباره تلاش کنید',
  ],
  'ainet': [
    'Network error reaching the AI service. Check your connection (if the AI endpoint is filtered, connect the VPN first).',
    'خطای شبکه در رسیدن به سرویس هوش مصنوعی. اتصال را بررسی کنید (اگر آدرس هوش مصنوعی فیلتر است، اول VPN را وصل کنید).',
  ],
  'ainetconn': [
    'Network error reaching the AI service even though you are connected — this server may block it. Try another server, or briefly disconnect and retry.',
    'خطای شبکه در رسیدن به سرویس هوش مصنوعی با اینکه وصل هستید — شاید این سرور جلویش را گرفته است. سرور دیگری را امتحان کنید، یا لحظه‌ای قطع کنید و دوباره تلاش کنید.',
  ],
  'aifilter': [
    'The AI provider refused this question (its safety filter flagged the wording). Try rephrasing it — for example, ask about the feature in general terms.',
    'ارائه‌دهنده هوش مصنوعی این سؤال را رد کرد (فیلتر ایمنی‌اش عبارت‌بندی را حساس تشخیص داد). سؤال را جور دیگری بپرسید — مثلاً درباره کلیت قابلیت بپرسید.',
  ],
  'aiwhere': ['You are connected to', 'شما به این وصل هستید'],
  'ainotconn': ['You are not connected.', 'شما وصل نیستید.'],
  'aiconnecting': ['Connecting you to', 'در حال اتصال شما به'],
  'aitesting': ['Testing servers', 'در حال تست سرورها'],
  'aicancelled': ['Cancelled.', 'لغو شد.'],
  'ainopass': [
    'No server passed the test. Try Update all in the Providers tab, then ask again.',
    'هیچ سروری تست را رد نکرد. اول در تب پروایدرها «به‌روزرسانی همه» را بزنید، بعد دوباره بپرسید.',
  ],
  'aipingtraffic': ['Ping & traffic', 'پینگ و ترافیک'],
  'aifavadded': ['Added to favorites.', 'به علاقه‌مندی‌ها اضافه شد.'],
  'aifavremoved': ['Removed from favorites.', 'از علاقه‌مندی‌ها حذف شد.'],
  'aideleteconfirm': ['Delete this chat?', 'این گفتگو حذف شود؟'],
  'aiswitched': ['Switched to', 'تغییر به'],
  'aiconnected': ['Connected to', 'وصل شدید به'],
  'aipsiconnected': ['Connected via Psiphon to', 'از طریق سایفون وصل شدید به'],
  'aistatsnone': [
    'You are not connected right now.',
    'در حال حاضر متصل نیستید.',
  ],
  'aidelprovider': ['Delete this provider?', 'این ارائه‌دهنده حذف شود؟'],
  'aidelprovider_h': [
    'This removes the provider and all its models.',
    'این کار ارائه‌دهنده و همه مدل‌هایش را حذف می‌کند.',
  ],
  'aidelmodel': ['Delete this model?', 'این مدل حذف شود؟'],
  'aidelmodel_h': [
    'Only this model will be removed. The rest stay.',
    'فقط همین مدل حذف می‌شود. بقیه می‌مانند.',
  ],
  'aidelete': ['Delete', 'حذف'],
  'aicountrymismatch': [
    'Tried several servers, but none had an exit IP in',
    'چند سرور امتحان شد ولی هیچ‌کدام آی‌پی خروجی در',
  ],
  'aipsistopped': [
    'Psiphon stopped before connecting.',
    'سایفون پیش از اتصال متوقف شد.',
  ],
  'airetry': ['Try again', 'تلاش مجدد'],
  'aireply': ['Reply', 'پاسخ دادن'],
  'aireplying': ['Replying to', 'در حال پاسخ به'],
  'airename': ['Rename chat', 'تغییر نام چت'],
  'aipin': ['Pin chat', 'سنجاق کردن چت'],
  'aiunpin': ['Unpin chat', 'برداشتن سنجاق'],
  'aisave': ['Save', 'ذخیره'],
  'aiconnectfail': ['Could not connect:', 'اتصال ممکن نشد:'],
  'aiconnectwait': [
    'Still connecting — check the Home tab for the result.',
    'هنوز در حال اتصال است — نتیجه را در تب خانه ببینید.',
  ],
  'aifound': ['Found these servers:', 'این سرورها پیدا شد:'],
  'ainofound': [
    'No server for that country in the app\'s current lists (providers and Psiphon). A very rare country may simply not be offered; otherwise try Update all in the Providers tab, then ask again.',
    'برای آن کشور در لیست‌های فعلی اپ (پروایدرها و سایفون) سروری نیست. اگر کشور خیلی کمیابی است، ممکن است اصلاً ارائه نشود؛ وگرنه اول در تب پروایدرها «به‌روزرسانی همه» را بزنید، بعد دوباره بپرسید.',
  ],
  'aidisconnected': ['Disconnected.', 'قطع شد.'],
  'aimodeset': ['Mode set to', 'حالت تنظیم شد به'],
  'nologs': ['No logs yet.', 'هنوز لاگی نیست.'],
  'logdetail': ['Full logs', 'لاگ کامل'],
  'logvital': ['Important only', 'فقط مهم‌ها'],
  'logexport': ['Export logs as .txt', 'خروجی لاگ به‌صورت txt'],
  'logexported': ['Logs saved.', 'لاگ‌ها ذخیره شد.'],
  'logvitalempty': [
    'No important events yet — tap the bug icon for the full log.',
    'هنوز رویداد مهمی نیست — برای لاگ کامل آیکن سوسک را بزنید.',
  ],
  'aipsi': [
    'VPN is off, so I am starting Psiphon in proxy mode just for this answer…',
    'چون VPN خاموش است، سایفون را فقط برای همین پاسخ در حالت پروکسی روشن می‌کنم…',
  ],
  'aipsifail': [
    'Psiphon could not start, so the AI service is unreachable while the VPN is off. Connect the VPN (or Psiphon) and try again.',
    'سایفون روشن نشد، پس تا وقتی VPN خاموش است به سرویس هوش مصنوعی دسترسی نیست. VPN (یا سایفون) را وصل کنید و دوباره تلاش کنید.',
  ],
  'aipsi_set': [
    'Use Psiphon for AI when VPN is off',
    'وقتی VPN خاموش است، برای هوش مصنوعی از سایفون استفاده کن',
  ],
  'aipsi_set_h': [
    'When the AI endpoint is unreachable with the VPN off, the chat starts Psiphon in proxy mode for that answer only, and stops it when the chat closes.',
    'وقتی با VPN خاموش به هوش مصنوعی دسترسی نیست، چت سایفون را فقط برای همان پاسخ در حالت پروکسی روشن می‌کند و با بستن چت خاموشش می‌کند.',
  ],

  'set_sub': [
    'Everything in one place, grouped by job. Changes that affect a live tunnel ask for one reconnect.',
    'همه‌چیز در یک جا و دسته‌بندی‌شده. تغییرهایی که روی اتصال فعلی اثر می‌گذارند، یک بار اتصال دوباره می‌خواهند.',
  ],
  'set_search': ['Search settings', 'جستجو در تنظیمات'],
  'set_no_results': [
    'No setting matches that search.',
    'تنظیمی با این جستجو پیدا نشد.',
  ],
  'set_connected': ['Connected', 'متصل'],
  'set_disconnected': ['Disconnected', 'قطع'],
  'set_reconnect_needed': [
    'Connection settings changed. Reconnect once to apply them to the live tunnel.',
    'تنظیمات اتصال عوض شده. برای اعمال روی اتصال فعلی، یک بار دوباره وصل شو.',
  ],
  'set_reconnect': ['Reconnect now', 'همین حالا دوباره وصل شو'],
  'set_apply': ['Apply', 'اعمال'],
  'set_saved': ['Saved', 'ذخیره شد'],
  'set_invalid': [
    'Check the value and try again.',
    'مقدار را بررسی کن و دوباره تلاش کن.',
  ],
  'set_reset_default': ['Default', 'پیش‌فرض'],
  'cat_appearance': ['Appearance & language', 'ظاهر و زبان'],
  'cat_appearance_d': [
    'Language, theme and accent color.',
    'زبان، پوسته و رنگ تأکید.',
  ],
  'cat_connection': ['Connection', 'اتصال'],
  'cat_connection_d': [
    'Default mode, VPN/proxy type, per-app routing and traffic proof.',
    'حالت پیش‌فرض، نوع VPN/پروکسی، مسیریابی برنامه‌ها و بررسی ترافیک.',
  ],
  'cat_routing': ['Routing & DNS', 'مسیریابی و DNS'],
  'cat_routing_d': [
    'DNS resolver, Iran-direct, IPv6, QUIC and kill-switch guidance.',
    'DNS، مستقیم ایران، IPv6، QUIC و راهنمای کیل‌سوئیچ.',
  ],
  'cat_antifilter': ['Anti-filter transport', 'انتقال ضدفیلتر'],
  'cat_antifilter_d': [
    'TLS fragment, clean IP and front host.',
    'فرگمنت TLS، آی‌پی تمیز و هاست فرانت.',
  ],
  'cat_modes': ['Modes & emergency lanes', 'حالت‌ها و مسیرهای اضطراری'],
  'cat_modes_d': [
    'Psiphon, WARP identity and CDN fronting setup.',
    'تنظیم سایفون، هویت WARP و فرانتینگ CDN.',
  ],
  'cat_providers': ['Providers', 'پروایدرها'],
  'cat_providers_d': [
    'Enabled providers, order and manual refresh. Ticking never refreshes by itself.',
    'پروایدرهای فعال، ترتیب و به‌روزرسانی دستی. تیک زدن به‌تنهایی به‌روزرسانی نمی‌کند.',
  ],
  'cat_testing': ['Testing & servers', 'تست و سرورها'],
  'cat_testing_d': [
    'Real-delay test type, URL, timeout, cold/warm, sorting and delete confirmation.',
    'نوع تست تأخیر واقعی، آدرس، مهلت، سرد/گرم، مرتب‌سازی و تأیید حذف.',
  ],
  'cat_sharing': ['Sharing', 'اشتراک‌گذاری'],
  'cat_sharing_d': [
    'Share this tunnel on the local network, or join another shared tunnel.',
    'این تونل را در شبکه محلی به اشتراک بگذار یا به تونل اشتراکی دیگری وصل شو.',
  ],
  'cat_ai': ['AI assistant', 'دستیار هوش مصنوعی'],
  'cat_ai_d': [
    'Chat, emergency routing and optional provider settings.',
    'چت، مسیر اضطراری و تنظیمات اختیاری ارائه‌دهنده.',
  ],
  'cat_data': ['Data & backup', 'داده و پشتیبان'],
  'cat_data_d': [
    'Export, restore and reset local data.',
    'خروجی، بازیابی و بازنشانی داده‌های محلی.',
  ],
  'cat_about': ['Diagnostics & about', 'عیب‌یابی و درباره'],
  'cat_about_d': [
    'Logs, updates, version and support.',
    'گزارش‌ها، به‌روزرسانی، نسخه و پشتیبانی.',
  ],
  'defaultmode': ['Default connection mode', 'حالت اتصال پیش‌فرض'],
  'defaultmode_d': [
    'The mode selected on Home and used by the Quick Settings tile.',
    'حالتی که در خانه انتخاب شده و کاشی تنظیمات سریع هم از آن استفاده می‌کند.',
  ],
  'dnsmode': ['DNS resolver', 'DNS Resolver'],
  'dnsmode_d': [
    'Used when a config has no DNS of its own. TCP/DoH choices avoid plain UDP DNS inside the tunnel.',
    'وقتی کانفیگ DNS خودش را ندارد استفاده می‌شود. گزینه‌های TCP/DoH از DNS ساده UDP داخل تونل جلوگیری می‌کنند.',
  ],
  'dns_auto': ['Automatic (TCP)', 'خودکار (TCP)'],
  'dns_cloudflare': ['Cloudflare TCP', 'Cloudflare TCP'],
  'dns_google': ['Google TCP', 'Google TCP'],
  'dns_doh': ['Cloudflare DoH', 'Cloudflare DoH'],
  'dns_system': ['System only', 'فقط سیستم'],
  'blockquic': ['Block QUIC (UDP 443)', 'مسدود کردن QUIC (UDP 443)'],
  'blockquic_d': [
    'Forces browsers back to TCP when HTTP/3 would stall inside the tunnel.',
    'مرورگر را به TCP برمی‌گرداند تا HTTP/3 داخل تونل گیر نکند.',
  ],
  'autofailover': ['Automatic server switching', 'تعویض خودکار سرور'],
  'autofailover_d': [
    'If the connected server stops carrying traffic, move to the next working server automatically.',
    'اگر سرور متصل دیگر ترافیک نداد، خودکار به سرور سالم بعدی برو.',
  ],
  'notiftraffic': ['Live traffic notification', 'اعلان ترافیک زنده'],
  'notiftrafficdesc': [
    'Show download/upload speed and the session total in an ongoing notification while connected.',
    'سرعت دانلود و آپلود و مجموع ترافیک این اتصال را وقتی وصل هستی در یک اعلان ثابت نشان بده.',
  ],
  'fragpreset': ['Fragment preset', 'پیش‌تنظیم فرگمنت'],
  'frag_balanced': ['Balanced', 'متعادل'],
  'frag_strong': ['Strong', 'قوی'],
  'frag_gentle': ['Gentle', 'ملایم'],
  'frag_custom': ['Custom', 'سفارشی'],
  'frag_values_invalid': [
    'Use ranges like 4-16 and 5-12, with the smaller number first.',
    'بازه‌هایی مثل 4-16 و 5-12 وارد کن؛ عدد کوچک‌تر اول باشد.',
  ],
  'warpidentity': ['WARP identity', 'هویت WARP'],
  'warp_registered': ['Registered and ready', 'ثبت شده و آماده است'],
  'warp_notregistered': [
    'Not registered yet; first WARP connect registers it.',
    'هنوز ثبت نشده؛ اولین اتصال WARP آن را ثبت می‌کند.',
  ],
  'warp_refreshkey': ['Register a fresh key', 'ثبت کلید تازه'],
  'warp_resetkey': ['Remove saved identity', 'حذف هویت ذخیره‌شده'],
  'warp_key_h': [
    'A fresh key replaces the saved WARP identity. Do it while disconnected; the next WARP connect uses the new key.',
    'کلید تازه جای هویت ذخیره‌شده WARP را می‌گیرد. وقتی قطع هستی انجامش بده؛ اتصال بعدی WARP با کلید جدید است.',
  ],
  'warp_key_done': [
    'Fresh WARP identity registered.',
    'هویت تازه WARP ثبت شد.',
  ],
  'warp_key_failed': [
    'WARP registration failed. The registration service may be filtered on this network.',
    'ثبت WARP ناموفق بود. ممکن است سرویس ثبت‌نام روی این شبکه فیلتر باشد.',
  ],
  'warp_key_removed': [
    'Saved WARP identity removed.',
    'هویت ذخیره‌شده WARP حذف شد.',
  ],
  'share_status_on': ['Sharing is on', 'اشتراک‌گذاری روشن است'],
  'share_status_off': ['Sharing is off', 'اشتراک‌گذاری خاموش است'],
  'backup_warn': [
    'The backup file is not encrypted and can contain keys and subscription links. Keep it private.',
    'فایل پشتیبان رمزگذاری نشده و ممکن است کلیدها و لینک اشتراک‌ها داخلش باشد. خصوصی نگهش دار.',
  ],
  'backup_empty': [
    'There is no valid data to export yet.',
    'هنوز داده معتبری برای خروجی گرفتن نیست.',
  ],
  'backup_nosecrets': ['Export without secrets', 'خروجی بدون کلیدها'],
  'backup_nosecrets_d': [
    'Removes WARP/MASQUE keys, AI keys, subscription links and chat connection links. Server configs stay in the file, so still keep it private.',
    'کلیدهای WARP/MASQUE، کلیدهای هوش مصنوعی، لینک اشتراک‌ها و لینک اتصال چت‌ها حذف می‌شوند. کانفیگ سرورها داخل فایل می‌ماند، پس باز هم خصوصی نگهش دار.',
  ],
  'backup_withsecrets': [
    'Export with secrets (full backup)',
    'خروجی با کلیدها (پشتیبان کامل)',
  ],
  'backup_withsecrets_d': [
    'Includes every key and subscription link, so a restore brings everything back. Anyone with this file can use them.',
    'همه کلیدها و لینک اشتراک‌ها داخلش است تا بازیابی همه‌چیز را برگرداند. هرکسی این فایل را داشته باشد می‌تواند از آن‌ها استفاده کند.',
  ],
  'backup_secrets_warn': [
    'This file contains live keys and subscription links and is not encrypted. Keep it private and never share it.',
    'این فایل کلیدهای فعال و لینک اشتراک‌ها را دارد و رمزگذاری نشده است. خصوصی نگهش دار و هرگز به اشتراک نگذار.',
  ],
  'backup_restore_nosecrets': [
    'This backup has no secrets. Your saved keys, subscriptions and WARP identity on this phone will be kept; everything else is restored from the backup.',
    'این پشتیبان کلید ندارد. کلیدها، اشتراک‌ها و هویت وارپ ذخیره‌شده روی این گوشی می‌مانند؛ بقیه از پشتیبان بازیابی می‌شود.',
  ],
  'version': ['Version', 'نسخه'],
  'latestversion': ['Latest known', 'آخرین نسخه شناخته‌شده'],
  'update_none': ['You have the latest version.', 'آخرین نسخه را داری.'],
  'update_new': ['New version available', 'نسخه جدید موجود است'],
  'update_fail': [
    'Could not check for updates.',
    'بررسی به‌روزرسانی ممکن نشد.',
  ],
  'telegram': ['Telegram channel', 'کانال تلگرام'],
  'powered': ['Powered by HashtagAlireza', 'ساخته HashtagAlireza'],
  'coreloglevel': ['Core log level', 'سطح گزارش هسته'],
  'coreloglevel_d': [
    'Warning is enough for normal use. Debug helps diagnosis but makes core logs much larger.',
    'برای استفاده عادی Warning کافی است. Debug برای عیب‌یابی کمک می‌کند ولی گزارش هسته را خیلی بزرگ می‌کند.',
  ],
  'log_error': ['Error', 'خطا'],
  'log_warning': ['Warning', 'هشدار'],
  'log_info': ['Info', 'اطلاعات'],
  'log_debug': ['Debug', 'عیب‌یابی'],
  'theme_forest': ['Forest', 'جنگلی'],
  'theme_black': ['Black', 'مشکی'],
  'theme_graphite': ['Graphite', 'گرافیتی'],
  'theme_midnight': ['Midnight', 'نیمه‌شب'],
  'theme_light': ['Light', 'روشن'],
  'bypass_h': [
    'One package name per line or separated by spaces. These apps always skip the VPN.',
    'هر خط یک نام بسته یا با فاصله جدا کن. این برنامه‌ها همیشه از VPN رد نمی‌شوند.',
  ],
  'data_reset_d': [
    'Disconnects, then clears servers, subscriptions, favorites, proxies, history, provider cache, WARP/Psiphon settings and connection settings. Language, appearance and AI keys stay.',
    'اول قطع می‌کند، بعد سرورها، اشتراک‌ها، علاقه‌مندی‌ها، پروکسی‌ها، تاریخچه، کش پروایدرها، تنظیمات WARP و سایفون و تنظیمات اتصال پاک می‌شوند. زبان، ظاهر و کلیدهای هوش مصنوعی می‌مانند.',
  ],
  'ai_open': ['Open AI chat', 'باز کردن چت هوش مصنوعی'],
  'ai_status_ready': ['A provider is ready', 'یک ارائه‌دهنده آماده است'],
  'ai_status_none': [
    'No provider key is ready yet',
    'هنوز کلید ارائه‌دهنده‌ای آماده نیست',
  ],
  'shareaddr_h': [
    'Give this address to the other phone — this is the Share IP they must enter:',
    'این آدرس را به گوشی دیگر بدهید — همین آیپی اشتراکی است که باید وارد کنند:',
  ],
  'shareaddr_n': [
    'The other phone must be on the same Wi-Fi or hotspot as this phone.',
    'گوشی دیگر باید به همان وای‌فای یا هات‌اسپاتی وصل باشد که این گوشی به آن وصل است.',
  ],
  'sharehost_h': [
    'The Share IP shown on the sharer’s Share VPN page (the SOCKS5 address).',
    'آیپی اشتراکی که در صفحه Share VPN گوشی اشتراک‌گذارنده نمایش داده می‌شود (همان آدرس SOCKS5).',
  ],
};

/// Stage 5: field names that carry a live secret wherever they
/// appear in the store/chat JSON (WARP/MASQUE private keys and
/// tokens, AI provider keys, chat connection links). Scrubbed
/// recursively from a secret-free backup, so a future field with
/// one of these names is stripped by default too.
const _backupSecretKeys = {
  'privateKey',
  'warpPrivateKey',
  'warpPresharedKey',
  'token',
  'apiKey',
  'password',
  'passwd',
  'secret',
  'authorization',
  'connLink',
  'cl',
  'key',
};

void _scrubSecretKeys(Object? v) {
  if (v is Map) {
    v.removeWhere((k, _) => _backupSecretKeys.contains(k));
    for (final e in v.values) {
      _scrubSecretKeys(e);
    }
  } else if (v is List) {
    for (final e in v) {
      _scrubSecretKeys(e);
    }
  }
}

/// Stage 5: a copy of the store JSON with live secrets removed:
/// WARP/MASQUE identities, AI keys (in-app, Gonka, Cloudflare,
/// remote-config URL/key, custom-provider keys), subscription
/// URLs and every map keyed by one, the cached provider sources
/// (keyed by source URL), the last WARP config link (it embeds
/// the WARP private key), the live session (link + sub URL) and
/// the shared-proxy credentials. Server configs themselves
/// (myLinks/favorites/profiles) stay: they are the user's data,
/// so a stripped backup is still private, just key-free.
/// Only fields already present are touched, and the input is
/// deep-copied first — the live store is never mutated.
Map<String, dynamic> stripBackupStoreSecrets(Map<String, dynamic> storeJson) {
  final s = _deepCopyJson(storeJson) as Map<String, dynamic>;
  for (final k in const [
    'aiApiKey',
    'gonkaApiKey',
    'cfApiKey',
    'cfAccountId',
    'aiRemoteKey',
    'aiRemoteUrl',
    'lastWarpLink',
    'sharedProxyUser',
    'sharedProxyPass',
  ]) {
    if (s.containsKey(k)) s[k] = '';
  }
  for (final k in const [
    'warpAccount',
    'masqueAccount',
    'session',
    'psiSession',
  ]) {
    if (s.containsKey(k)) s[k] = null;
  }
  if (s.containsKey('mySubs')) s['mySubs'] = <String>[];
  // Persisted log lines name servers/IPs; they never ride a
  // secret-free backup.
  if (s.containsKey('logs')) s['logs'] = <String>[];
  for (final k in const [
    'subNames',
    'subLinks',
    'subRemoved',
    'subFirst',
    'subUpdated',
    'subInfo',
    'bestBySub',
    'srcCache',
  ]) {
    if (s.containsKey(k)) s[k] = <String, dynamic>{};
  }
  _scrubSecretKeys(s);
  return s;
}

/// Stage 5: a copy of the chat-history JSON with each message's
/// connection link ('cl') removed; titles and texts stay.
Object? stripBackupChatSecrets(Object? chatsJson) {
  if (chatsJson == null) return null;
  final c = _deepCopyJson(chatsJson);
  _scrubSecretKeys(c);
  return c;
}

/// v10.1.8: backup envelope. 'store' is the whole v2rayag.json
/// object, 'chats' the whole aichats.json array (or null when
/// there is no chat history). Restore validates the envelope
/// strictly and never overwrites with anything else.
/// Stage 5: secrets are stripped unless [includeSecrets] is
/// explicitly true; 'secretsIncluded' records which kind of
/// backup this is (older builds ignore the extra field).
String buildBackup(
  Map<String, dynamic> storeJson,
  Object? chatsJson, {
  bool includeSecrets = false,
}) => jsonEncode({
  'app': 'V2rayAG',
  'v': 1,
  'secretsIncluded': includeSecrets,
  'store': includeSecrets ? storeJson : stripBackupStoreSecrets(storeJson),
  'chats': includeSecrets ? chatsJson : stripBackupChatSecrets(chatsJson),
});

/// Stage 6: when restoring a secret-free backup over an
/// existing install, carry the phone's current secret fields
/// (keys, subscription URLs and their maps, WARP/MASQUE
/// identities) into the restored store instead of wiping
/// them. Only fields the strip step empties are preserved,
/// and only when the current value is non-empty.
Map<String, dynamic> mergePreservedSecrets(
  Map<String, dynamic> restored,
  Map<String, dynamic> current,
) {
  final out = _deepCopyJson(restored) as Map<String, dynamic>;
  bool filled(Object? v) =>
      v != null &&
      !(v is String && v.isEmpty) &&
      !(v is List && v.isEmpty) &&
      !(v is Map && v.isEmpty);
  // Internal WARP keys live inside the extra map; a secret-free
  // restore must not wipe them from this phone.
  final curExtra = current['extra'];
  if (curExtra is Map &&
      (filled(curExtra['warpPrivateKey']) ||
          filled(curExtra['warpPresharedKey']))) {
    final extra = out['extra'] is Map
        ? Map<String, dynamic>.from(out['extra'] as Map)
        : <String, dynamic>{};
    for (final k in const ['warpPrivateKey', 'warpPresharedKey']) {
      if (filled(curExtra[k])) extra[k] = curExtra[k];
    }
    out['extra'] = extra;
  }
  for (final k in const [
    'aiApiKey',
    'gonkaApiKey',
    'cfApiKey',
    'cfAccountId',
    'aiRemoteKey',
    'aiRemoteUrl',
    'lastWarpLink',
    'sharedProxyUser',
    'sharedProxyPass',
    'warpAccount',
    'masqueAccount',
    'mySubs',
    'subNames',
    'subLinks',
    'tgProxies',
    'subRemoved',
    'subFirst',
    'subUpdated',
    'subInfo',
    'bestBySub',
    'srcCache',
  ]) {
    if (filled(current[k])) out[k] = _deepCopyJson(current[k]);
  }
  return out;
}

/// v10.1.8: parses a backup document, or null when it is not
/// a V2rayAG backup (garbage, wrong app/version, store not an
/// object, chats neither a list nor null).
Map<String, dynamic>? parseBackup(String text) {
  try {
    final d = jsonDecode(text);
    if (d is! Map<String, dynamic>) return null;
    if (d['app'] != 'V2rayAG' || d['v'] != 1) return null;
    if (d['store'] is! Map<String, dynamic>) return null;
    // v10.1.12: an empty/keyless store is not a backup; restoring
    // it would silently wipe everything.
    final store = d['store'] as Map<String, dynamic>;
    if (store.length < 5 || !store.containsKey('myLinks')) return null;
    final chats = d['chats'];
    if (chats != null && chats is! List) return null;
    return d;
  } catch (_) {
    return null;
  }
}

String _buildBackupArgs(
  ({Map<String, dynamic> store, Object? chats, bool includeSecrets}) a,
) => buildBackup(a.store, a.chats, includeSecrets: a.includeSecrets);

Map<String, dynamic> _mergePreservedArgs(
  ({Map<String, dynamic> restored, Map<String, dynamic> current}) a,
) => mergePreservedSecrets(a.restored, a.current);

/// How many log lines survive an app-window close / restart.
/// The in-memory list stays capped at 300; only the newest
/// [kPersistedLogLimit] are written to disk.
const kPersistedLogLimit = 200;

/// Byte formatting shared by the traffic notification (same
/// units/precision as the Home speed cards).
String fmtTrafficBytes(num b) {
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  var v = b.toDouble();
  if (v < 0) v = 0;
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${u[i]}';
}

/// Two-line live-traffic notification body: speeds first (the
/// collapsed line), then the session totals.
String trafficNotificationText({
  required num downSpeed,
  required num upSpeed,
  required num downTotal,
  required num upTotal,
  bool fa = false,
}) {
  final total = fa ? 'مجموع این اتصال' : 'Session';
  return '↓ ${fmtTrafficBytes(downSpeed)}/s   ↑ ${fmtTrafficBytes(upSpeed)}/s\n'
      '$total  ↓ ${fmtTrafficBytes(downTotal)}   ↑ ${fmtTrafficBytes(upTotal)}';
}

/// System-log noise that says nothing about the tunnel:
/// SELinux AVC denials and socket-option chatter the plugin /
/// Android emit on every start. Dropped wherever they appear.
bool isNoiseLogLine(String m) {
  final l = m.toLowerCase();
  return isNoiseLog(m) ||
      l.contains('avc denied') ||
      (l.contains('audit(') && l.contains('avc'));
}

/// Store-side log filter: returns the line to keep (possibly
/// rewritten to a neutral form), or null to drop it. Provider
/// secret diagnostics are summarised into one neutral line at
/// load (see [summarizeProviderSecretDiagnostics]), so the
/// per-secret lines never reach the log individually.
String? filterLogMessage(String m) {
  final t = m.trim();
  if (t.isEmpty) return null;
  if (t.contains('Pool is EMPTY') || t.contains('POOL_LIST secret')) {
    return 'Pool: no subscriptions included in this build';
  }
  if (t.startsWith('Provider secret ')) return null;
  if (isNoiseLogLine(t)) return null;
  final low = t.toLowerCase();
  if (low.contains('localproxyerror') ||
      low.contains('meek connection has closed') ||
      low.contains('no active tunnels') ||
      low.contains('tunnel failed:')) {
    return 'Psiphon: tunnel interrupted, re-establishing';
  }
  return m;
}

/// One neutral line for the per-provider secret diagnostics,
/// keeping the dead-source skip count (the only part that ever
/// needed action). Names/counts only, exactly like the input.
String summarizeProviderSecretDiagnostics(List<String> lines) {
  var ok = 0, builtin = 0, unset = 0, skipped = 0;
  final skipRe = RegExp(r'skipped (\d+) dead');
  for (final line in lines) {
    if (line.contains(': ok')) {
      ok++;
    } else if (line.contains('using built-in')) {
      builtin++;
    } else if (line.contains('not set')) {
      unset++;
    }
    final m = skipRe.firstMatch(line);
    if (m != null) skipped += int.tryParse(m.group(1)!) ?? 0;
  }
  final parts = <String>[
    if (ok > 0) '$ok configured',
    if (builtin > 0) '$builtin built-in',
    if (unset > 0) '$unset not set',
  ];
  final head = parts.isEmpty
      ? 'Providers: none'
      : 'Providers: ${parts.join(', ')}';
  return skipped > 0 ? '$head; skipped $skipped dead sources' : head;
}

/// The log lines written to disk: newest first, bounded.
List<String> boundedPersistedLogs(
  List<String> logs, [
  int limit = kPersistedLogLimit,
]) => logs.take(limit).toList();

/// Log lines read back from disk: strings only, bounded, with
/// noise / per-secret lines from older builds filtered out.
List<String> decodePersistedLogs(
  Object? raw, [
  int limit = kPersistedLogLimit,
]) {
  if (raw is! List) return [];
  final out = <String>[];
  for (final e in raw) {
    if (e is! String || e.isEmpty) continue;
    final body = e.length > 10 ? e.substring(10) : e;
    if (filterLogMessage(body) == null) continue;
    // Startup lines are re-emitted on every launch; restoring
    // yesterday's copy would stack one duplicate per reopen.
    if (body.startsWith('Providers: ') ||
        body.startsWith('Providers in order:') ||
        body.startsWith('Pool loaded:') ||
        body.startsWith('Pool: no')) {
      continue;
    }
    out.add(e);
    if (out.length >= limit) break;
  }
  return out;
}

/// Session snapshot written while connected, so reopening the
/// app window restores server, exit IP, location, ping, sub
/// usage, traffic totals and the timer. [base] is the engine's
/// own sessionJson (link/name/ip/loc/cc/delay/at/b0/subUrl);
/// this layers the live fields that only exist on EngineState.
Map<String, dynamic> buildSessionSnapshot({
  required Map<String, dynamic> base,
  String? providerName,
  String? mode,
  String? connType,
  int? connectedViaTab,
  num downSpeed = 0,
  num upSpeed = 0,
  num downTotal = 0,
  num upTotal = 0,
  int durationSec = 0,
  Map<String, dynamic>? subInfo,
}) => {
  ...base,
  'v': 2,
  'provider': providerName,
  'mode': mode,
  'connType': connType,
  'connectedViaTab': connectedViaTab,
  'traffic': {
    'downSpeed': downSpeed.toInt(),
    'upSpeed': upSpeed.toInt(),
    'downTotal': downTotal.toInt(),
    'upTotal': upTotal.toInt(),
    'durationSec': durationSec,
  },
  'subInfo': subInfo,
};

/// A snapshot read back from disk, or null when it is not one.
/// Old (v1) snapshots without the layered fields still decode:
/// restore only requires the engine's own keys.
Map<String, dynamic>? decodeSessionSnapshot(Object? raw) {
  if (raw is! Map) return null;
  final j = Map<String, dynamic>.from(raw);
  if (j['at'] is! num && j['link'] == null && j['name'] == null) return null;
  return j;
}

class Store extends ChangeNotifier {
  Store(this.core, this.pool) {
    engine = PoolEngine(core, poolUrls: pool)..log = log;
    psiphon = PsiphonEngine()..log = log;
    psiphon.states.listen((e) {
      // Coalesce same-phase ticks (traffic/ping updates can
      // arrive several times a second) to ~1 rebuild/s; a
      // phase change always notifies immediately.
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (e.phase != _lastPsiPhase || nowMs - _lastPsiNotifyMs >= 900) {
        _lastPsiNotifyMs = nowMs;
        notifyListeners();
      }
      _maybeSnapshotPsiSession();
      _syncTrafficNotification();
      // v48: persist the Psiphon session on phase transitions only
      // (never on the 1s live ticks), so reopening the app can
      // restore it. Connecting keeps the last saved session: it is
      // still validated against the live tunnel on restore.
      if (e.phase != _lastPsiPhase) {
        _lastPsiPhase = e.phase;
        _syncPsiSession();
        // v1.0.5: same post-connect zero refresh as the core engine
        // path — the Psiphon tunnel can reach the same hosts.
        if (e.phase == PsiphonPhase.connected) _afterConnectRefresh();
        // Allow LAN relay lives exactly as long as the tunnel.
        if (e.phase == PsiphonPhase.connected && extra.psiAllowLan) {
          unawaited(_startLanRelay());
        } else if (e.phase == PsiphonPhase.idle ||
            e.phase == PsiphonPhase.failed) {
          unawaited(lanRelay.stop());
        }
      }
    });
    engine.states.listen((e) {
      final busy =
          e.phase == Phase.searching ||
          e.phase == Phase.testing ||
          e.phase == Phase.connecting ||
          e.phase == Phase.switching;
      final changed = phase != e.phase;
      phase = e.phase;
      curLink = engine.currentLink;
      if (busy && _pulseT == null) {
        _pulseT = Timer.periodic(const Duration(milliseconds: 900), (_) {
          pulse = !pulse;
          notifyListeners();
        });
      }
      if (!busy && _pulseT != null) {
        _pulseT!.cancel();
        _pulseT = null;
        pulse = false;
      }
      if (changed) notifyListeners();
      if (e.phase == Phase.connected) _maybeSnapshotSession(e);
      _syncTrafficNotification();
      if (changed && e.phase == Phase.connected) {
        _snapshotSession(e, force: true);
        final pn = e.providerName;
        if (pn != null) {
          for (final p in kProviders) {
            if (p.name == pn && lastGoodProvider != p.id) {
              lastGoodProvider = p.id;
              log('Remembered working provider: ${p.name}');
            }
          }
        }
        if (mode == 'warp' && curLink != null && curLink!.startsWith('json:')) {
          lastWarpLink = curLink!;
          log('Remembered working WARP candidate');
        }
        save();
        // v1.0.5: a fresh tunnel can reach hosts the bare network
        // could not — fill zero-config providers from it now.
        _afterConnectRefresh();
      }
      if (changed &&
          (e.phase == Phase.idle || e.phase == Phase.failed) &&
          sessionData != null) {
        sessionData = null;
        _lastSnapshotJson = '';
        save();
      }
      if (changed && e.phase == Phase.failed) captureSystemLog();
    });
    // v10.1.12: personal subs auto-refresh on the provider-style
    // 12h staleness rule, not every 5 minutes forever (battery,
    // data, panel hammering). Manual refresh always forces.
    Timer.periodic(const Duration(minutes: 30), (_) {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final u in List<String>.from(mySubs)) {
        if (now - (subUpdated[u] ?? 0) >= 12 * 3600) refreshOneSub(u);
      }
    });
    // v1.0.5: the 12h rule also applies while the app stays open, not
    // only at startup. Every 30 minutes, refresh stale non-Fast
    // providers (non-force, so fresh sources are untouched and Fast
    // is never auto-refreshed).
    Timer.periodic(const Duration(minutes: 30), (_) {
      if (_hasStaleProvider()) _autoRefresh(_refreshStaleProviders);
    });
  }
  Timer? _pulseT;
  Map<String, dynamic>? sessionData;
  // v48: the Psiphon session (mode, layer flags, exit info, start
  // time), saved on connect and cleared on disconnect/failure, so a
  // reopened app restores it instead of showing NOT CONNECTED while
  // the tunnel is still running. Ports are never saved: restore reads
  // the live ports from the bridge.
  Map<String, dynamic>? psiSessionData;
  PsiphonPhase _lastPsiPhase = PsiphonPhase.idle;
  int _lastPsiNotifyMs = 0;

  /// v48: write (or clear) the saved Psiphon session from the current
  /// engine state and layer flags. Called on phase transitions and
  /// whenever a layer flag flips (VPN/combo layer up).
  // Traffic totals carried over a window close: the Psiphon
  // engine re-baselines its UID counters on restore, so the
  // saved totals ride as a base offset for the same session
  // (same connectedAt) instead of restarting from zero.
  int _psiBaseDown = 0, _psiBaseUp = 0;
  DateTime _lastPsiSnapshotAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastPsiSnapshotJson = '';

  void _syncPsiSession({bool saveIt = true}) {
    if (psiphon.state.phase == PsiphonPhase.connected) {
      final e = psiphon.state;
      final prev = psiSessionData;
      // Same session reopened: keep the saved totals as the base
      // the fresh counters add onto. A genuinely new session
      // (different connectedAt) starts from zero.
      if (prev != null &&
          prev['at'] == e.connectedAt?.millisecondsSinceEpoch &&
          e.downTotal + e.upTotal == 0) {
        _psiBaseDown = (prev['downTotal'] as num?)?.toInt() ?? _psiBaseDown;
        _psiBaseUp = (prev['upTotal'] as num?)?.toInt() ?? _psiBaseUp;
      }
      psiSessionData = {
        'vpnActive': psiphonVpnActive,
        'comboActive': psiComboActive,
        'exitIp': e.exitIp,
        'location': e.location,
        'region': e.region,
        'at': e.connectedAt?.millisecondsSinceEpoch,
        'pingMs': e.pingMs,
        'mode': mode,
        'psiMode': psiMode,
        'downSpeed': e.downSpeed.round(),
        'upSpeed': e.upSpeed.round(),
        'downTotal': _psiBaseDown + e.downTotal,
        'upTotal': _psiBaseUp + e.upTotal,
      };
      _lastPsiSnapshotAt = DateTime.now();
      _lastPsiSnapshotJson = _snapshotKey(psiSessionData!);
    } else if (psiphon.state.phase == PsiphonPhase.idle ||
        psiphon.state.phase == PsiphonPhase.failed) {
      psiSessionData = null;
      _psiBaseDown = 0;
      _psiBaseUp = 0;
      _lastPsiSnapshotJson = '';
    } else {
      return;
    }
    if (saveIt) save();
  }

  /// While Psiphon stays connected its exit IP / location / ping
  /// / traffic keep moving after the phase transition that saved
  /// the session; refresh the snapshot at most every 5 s, and
  /// only when something in it actually changed.
  void _maybeSnapshotPsiSession() {
    if (psiphon.state.phase != PsiphonPhase.connected) return;
    if (DateTime.now().difference(_lastPsiSnapshotAt) <
        const Duration(seconds: 15)) {
      return;
    }
    final before = _lastPsiSnapshotJson;
    _syncPsiSession(saveIt: false);
    if (_lastPsiSnapshotJson != before) save();
  }

  // ---- live traffic notification + session snapshot ----

  /// Settings toggle (default ON, persisted in ExtraSettings).
  /// UI: bind a switch to [notifTraffic] / [setNotifTraffic]
  /// with labels t('notiftraffic') / t('notiftrafficdesc').
  bool get notifTraffic => extra.notifTraffic;

  /// True when the user wants the traffic notification but
  /// Android notification permission is denied, so nothing
  /// can actually show. Settings says so instead of the
  /// switch pretending it works.
  bool notifPermissionDenied = false;

  /// Returns the state the switch should show. Turning on
  /// asks for the Android permission first; a denial keeps
  /// the toggle off and flags [notifPermissionDenied].
  Future<bool> setNotifTraffic(bool v) async {
    if (!v) {
      extra.notifTraffic = false;
      notifPermissionDenied = false;
      save();
      _syncTrafficNotification();
      return false;
    }
    final granted = await Native.requestNotificationPermission();
    notifPermissionDenied = !granted;
    extra.notifTraffic = granted;
    save();
    _syncTrafficNotification();
    return granted;
  }

  Timer? _notifT;
  bool _notifShown = false;
  String _lastNotifText = '';

  bool get _trafficConnected =>
      engine.state.phase == Phase.connected ||
      psiphon.state.phase == PsiphonPhase.connected;

  /// Starts/stops the ~1 s notification update loop. The loop
  /// exists only while the toggle is on AND something is
  /// connected; every tick re-checks, so a disconnect that
  /// arrives without a phase event still stops it and cancels
  /// the notification instead of leaking a timer.
  /// Public re-sync for launch/restore paths: cancels a stale
  /// traffic notification left by a window that closed before
  /// a disconnect, or (re)starts the loop after a restore.
  void syncTrafficNotification() => _syncTrafficNotification();

  void _syncTrafficNotification() {
    if (!extra.notifTraffic || !_trafficConnected) {
      _notifT?.cancel();
      _notifT = null;
      if (_notifShown) {
        _notifShown = false;
        _lastNotifText = '';
        unawaited(Native.cancelTrafficNotification());
      }
      return;
    }
    if (_notifT != null) return;
    _pushTrafficNotification();
    _notifT = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!extra.notifTraffic || !_trafficConnected) {
        _syncTrafficNotification();
        return;
      }
      _pushTrafficNotification();
    });
  }

  void _pushTrafficNotification() {
    final String title;
    final String text;
    if (engine.state.phase == Phase.connected) {
      final e = engine.state;
      final name = (e.configName ?? '').trim();
      title = name.isEmpty ? 'V2rayAG' : 'V2rayAG — $name';
      text = trafficNotificationText(
        downSpeed: e.traffic.downSpeed,
        upSpeed: e.traffic.upSpeed,
        downTotal: e.traffic.downTotal,
        upTotal: e.traffic.upTotal,
        fa: fa,
      );
    } else {
      final e = psiphon.state;
      final loc = (e.location ?? '').trim();
      title = loc.isEmpty ? 'V2rayAG — Psiphon' : 'V2rayAG — Psiphon $loc';
      text = trafficNotificationText(
        downSpeed: e.downSpeed,
        upSpeed: e.upSpeed,
        downTotal: _psiBaseDown + e.downTotal,
        upTotal: _psiBaseUp + e.upTotal,
        fa: fa,
      );
    }
    if (_notifShown && text == _lastNotifText) return;
    _lastNotifText = text;
    // Only claim shown when Android accepted it; a denied
    // permission surfaces in Settings instead of a fake on.
    unawaited(
      Native.trafficNotification(title, text).then((ok) {
        _notifShown = ok;
        if (!ok && !notifPermissionDenied) {
          notifPermissionDenied = true;
          notifyListeners();
        } else if (ok && notifPermissionDenied) {
          notifPermissionDenied = false;
          notifyListeners();
        }
      }),
    );
  }

  DateTime _lastSnapshotAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastSnapshotJson = '';

  /// Writes the connected-session snapshot (server, exit IP,
  /// location, ping, sub usage, traffic totals, connectedAt via
  /// the engine's sessionJson) so reopening the app window
  /// restores the same card. Throttled: at most one save per
  /// 5 s while connected, none when nothing changed; [force]
  /// on the connect transition and on window close.
  void _snapshotSession(EngineState e, {bool force = false}) {
    if (e.phase != Phase.connected) return;
    final sub = e.sub;
    if (sub != null && sub.known && sub.url.isNotEmpty) {
      // Keep the persisted sub-usage map current too, so the
      // remaining/info rows are right immediately on reopen.
      subInfo[sub.url] = sub;
    }
    final snap = buildSessionSnapshot(
      base: engine.sessionJson(),
      providerName: e.providerName,
      mode: mode,
      connType: connType,
      connectedViaTab: connectedViaTab,
      downSpeed: e.traffic.downSpeed,
      upSpeed: e.traffic.upSpeed,
      downTotal: e.traffic.downTotal,
      upTotal: e.traffic.upTotal,
      durationSec: e.traffic.durationSec,
      subInfo: sub == null
          ? null
          : {
              'url': sub.url,
              'u': sub.upload,
              'd': sub.download,
              't': sub.total,
              'e': sub.expire,
              'k': sub.known,
            },
    );
    final encoded = _snapshotKey(snap);
    if (!force && encoded == _lastSnapshotJson) return;
    sessionData = snap;
    _lastSnapshotJson = encoded;
    _lastSnapshotAt = DateTime.now();
    save();
  }

  /// Change-detection key for a snapshot: speeds and the timer
  /// move every second, so they never justify a store write on
  /// their own; totals/identity/sub changes do.
  String _snapshotKey(Map<String, dynamic> snap) {
    final copy = Map<String, dynamic>.from(snap);
    final t = snap['traffic'];
    if (t is Map) {
      copy['traffic'] = {'downTotal': t['downTotal'], 'upTotal': t['upTotal']};
    }
    copy.remove('downSpeed');
    copy.remove('upSpeed');
    return jsonEncode(copy);
  }

  void _maybeSnapshotSession(EngineState e) {
    if (DateTime.now().difference(_lastSnapshotAt) <
        const Duration(seconds: 15)) {
      return;
    }
    _snapshotSession(e);
  }

  /// Window closing / app pausing: persist snapshot + logs now
  /// instead of waiting out the throttles. Safe to call anytime.
  void flushPersist() {
    _flushLogDeduper();
    if (engine.state.phase == Phase.connected) {
      _snapshotSession(engine.state, force: true);
    }
    if (psiphon.state.phase == PsiphonPhase.connected) {
      _syncPsiSession();
    }
    _logSaveT?.cancel();
    _logSaveT = null;
    _saveTimer?.cancel();
    unawaited(_writeStore());
  }

  final VpnCore core;
  final List<String> pool;
  late final PoolEngine engine;
  late final PsiphonEngine psiphon;

  String lang = 'en',
      theme = 'graphite',
      mode = 'auto',
      cleanIp = '',
      frontHost = '',
      bypass = '',
      activeProfile = '';
  String? single, activeSub, curLink;
  // v46: Psiphon mode: 'vpn' (whole device, default), 'proxy' (local
  // only), 'combo' (Psiphon+V2ray). Migrated from the old psiphonVpn
  // bool on load: true/absent -> vpn, false -> proxy.
  String psiMode = 'vpn';
  // v46: combo-mode user configs (one per line) + pool option.
  String psiComboLinks = '';
  bool psiComboUseApp = false;
  // v46: Custom Proxy sub-option of proxy mode (upstream SOCKS).
  bool psiProxyCustom = false;
  String psiProxyIp = '';
  String psiProxyPort = '';
  bool psiComboActive = false;
  bool psiComboBusy = false;
  // Egress country for Psiphon (ISO code, '' = all regions). v45.
  String psiCountry = '';
  // Advanced settings (Psiphon page, CDN fronting, ads/malicious
  // blocking, custom DNS, geo status) in one persisted map.
  ExtraSettings extra = ExtraSettings();
  final LanRelay lanRelay = LanRelay();
  bool geoBusy = false;
  String geoStatus = '';
  bool antiBusy = false;
  String antiStatus = '';
  // Wild sweep: remembered winning family/region, live progress
  // and per-attempt results for the setup page.
  String psiWildFamily = '';
  String psiWildRegion = '';
  bool wildRunning = false;
  bool _wildCancel = false;
  String wildStatus = '';
  List<WildResult> wildResults = [];
  // Volunteer inproxy relay (off by default; uses this phone's
  // bandwidth/IP for other users while Psiphon runs).
  bool psiInproxy = false;
  int psiInproxyMaxClients = 10;
  int psiInproxyMbps = 2;
  // Smart group connect progress.
  bool smartGroupBusy = false;
  String smartGroupStatus = '';
  Phase phase = Phase.idle;
  bool pulse = false,
      fragment = true,
          // Fragment in every mode is the safe default (applyFragment
          // only touches TLS/REALITY proxy outbounds); CDN-only was
          // the old default and left Auto/Personal SNI exposed.
          fragAll =
          false,
      strict = true,
      appsLoading = false;
  String connType = 'vpn', appMode = 'all';
  Map<String, bool> providerEnabled = {
    for (final p in kProviders)
      p.id: (String.fromEnvironment('PROVIDERS_B64').isNotEmpty
          ? p.defaultEnabled
          : true),
  };
  // v1.0.6: the order is always the full provider list. The old
  // default fell back to a hardcoded 5-item list whenever the Fast
  // secret define was empty, so a fresh install hid the AI provider
  // (it still refreshed — initAllProviders iterates kProviders — but
  // the panel, servers and subs all iterate providerOrder). kProviders
  // already embodies "secrets merged over fallback", so it is the
  // only correct default; the migration below re-sorts it to the
  // user's priority order on first run.
  List<String> providerOrder = [
    ...kDefaultProviderOrder.where((id) => kProviders.any((p) => p.id == id)),
    ...kProviders
        .map((p) => p.id)
        .where((id) => !kDefaultProviderOrder.contains(id)),
  ];
  Map<String, int> providerLastRefresh = {};
  Map<String, Map<String, dynamic>> srcCache = {};
  int _cacheVersion = 0;
  // Bumped only when srcCache content itself changes, so the
  // cached srcCache JSON text (see _writeStore) survives
  // unrelated bundle invalidations (toggles, prewarm).
  int _srcCacheVersion = 0;
  int _bundlesVersion = -1;
  List<ProviderBundle>? _bundlesCache;
  List<ProviderBundle>? _allBundlesCache;
  int _allBundlesVersion = -1;
  int? _cdnCountCache;
  int _cdnCountVersion = -1;
  final Map<String, int> _countCache = {};
  int _countVersion = -1;
  final Map<String, String> providerStatus = {};
  // v10.1.12: Fast once-ever seal, keyed to its source set so a
  // changed source list (jetnox -> kahrobas) gets one fresh
  // auto-fetch instead of staying sealed at zero forever.
  String fastSeal = '';
  // v10.1.12: last provider that actually connected; Smart/Auto
  // try it first next time (per-network recipe memory, lite).
  String lastGoodProvider = '';
  String lastWarpLink = '';
  // v10.1.14: background prewarm winners — best tested link per
  // provider / personal sub, tried first on connect.
  Map<String, String> bestByProvider = {};
  Map<String, String> bestBySub = {};
  Map<String, int> bestAt = {};
  bool _prewarming = false;
  WarpAccount? warpAccount;
  MasqueAccount? masqueAccount;
  final Set<String> _refreshing = {};
  bool providersExpanded = false;
  Set<String> appSet = {};
  List<AppInfo> apps = [];
  String fragLen = '100-200', fragInt = '10-20';
  String testUrl = kDefaultDelayTestUrl;
  String delayTestType = 'url';
  int delayTimeoutSec = 5;
  bool delayWarm = true;
  bool autoSortAfterTest = true, deleteConfirm = false, autoConnect = false;
  bool userStopped = false;
  // v46: psiphonVpn is replaced by psiMode above; old saves migrate on load.
  bool psiphonVpnActive = false;
  String psiphonVpnError = '';
  List<String> cdnLinks = [];
  Map<String, List<String>> subLinks = {}, subRemoved = {};
  Map<String, int> subFirst = {};
  int pingDone = 0, pingTotal = 0;
  // v1.0.6: default accent is blue, the graphite-friendly accent the
  // user picked (was teal). Existing installs on the old teal default
  // migrate once in load(); an explicit non-default choice is kept.
  int accent = 0xFF5AA2FF, tab = 0;
  String scanCdn = 'Cloudflare', scanStage = '';
  int scanCount = 300, scanDone = 0, scanTotal = 0, scanStageNo = 0;
  bool scanning = false, _scanStop = false;
  List<CdnHit> scanHits = [];
  final Map<String, List<String>> liveRanges = {};
  final Map<String, String> rangesStamp = {};
  bool sortPing = false,
      testing = false,
      hostTesting = false,
      speedBusy = false;
  String speedResult = '';
  final Map<String, int> hostMs = {};
  // IPv6 on by default like other clients: core-mode configs
  // get DNS queryStrategy UseIP (both families; see
  // tuneConfig). Psiphon never sees it. Iran-direct on by
  // default: .ir domains + LAN bypass the tunnel, the
  // standard Iranian-client routing preset.
  bool useIpv6 = false;
  bool iranDirect = true;
  // One-time best-defaults migration (see load()): 0 = not run.
  int defaultsVersion = 0;
  String dnsMode = 'auto';
  String echConfig = '', cipherSuites = '';
  bool onboarded = false;
  Map<String, double> configSpeeds = {};
  bool blockQuic = true;
  bool autoFailover = true;
  String coreLogLevel = 'warning';
  // v1.0.7: hosts imported from a .txt file (persisted). The Host /
  // SNI finder tests presets + these; the grid shows all of them.
  List<String> userHosts = [];
  // v1.0.7: AI key typed in the app (Settings → AI). Empty means
  // "use the key baked from the AI_API_KEY repo secret".
  String aiApiKey = '';
  // v1.0.7b: model picked in AI chat (glm-4.7-flash is the newer
  // free model, so it is the default) + remote AI config. A JSON
  // file at aiRemoteUrl lets the key/base URL/model be rotated
  // WITHOUT a new app version: when AI work starts, the app
  // fetches it once and applies what it finds. Precedence:
  // in-app key > remote key > baked key; remote base > baked
  // base; remote model wins until the user picks a model in
  // chat (that clears the remote model until next refresh).
  // The remote file is only as private as its URL — anyone
  // with the URL can read the key inside, the same exposure
  // as a key baked into a public APK.
  // Chat-picked Z.ai model. Fresh installs default to glm-4.5-flash
  // (the user's chosen default); existing installs keep their saved
  // pick, which is never force-migrated.
  String aiModel = 'glm-4.5-flash';
  // AI backend: 'cf', 'zai', 'gonka' or 'custom'. Fresh installs
  // default to 'cf' (V2rayAG Ai); see load() for the one-time
  // migration of installs on the old default. GonkaRouter's own
  // picked model lives separately so switching back never sends
  // a Gonka model ID to Z.ai (or vice versa).
  String aiProvider = 'cf';
  String gonkaModel = 'zai-org/GLM-5.3-Flash';
  String gonkaApiKey = '';
  // v10.1.11: V2rayAG Ai (Cloudflare Workers AI, OpenAI-compatible).
  // The account ID + API key come baked from the CF_ACCOUNT_ID /
  // CF_API_KEY repo secrets, so the provider works with no manual
  // entry; values typed in Settings → AI override them on this
  // phone only (in-app file, never in chat or code).
  String cfAccountId = '';
  String cfApiKey = '';
  String cfModel = '@cf/meta/llama-3.3-70b-instruct-fp8-fast';
  // One-time default-provider migration (see load()): 0 = not run.
  int aiDefaultVersion = 0;
  // v10.1.11: update badge — latest release tag seen on GitHub
  // and whether it is newer than this build. Persisted so the
  // red dot survives restarts until the user actually updates.
  bool updateAvailable = false;
  String latestTag = '';
  // User-added providers (Add yours): each carries its own base
  // URL, key, and the real model list fetched at Test & Add time.
  // Stored as maps {name, base, key, models}. The keys live only
  // in this app-private file, never in chat or code.
  List<Map<String, dynamic>> customProviders = [];
  String customName = '';
  String customModel = '';
  // Providers the user collapsed in the model menu (default:
  // expanded, so a freshly added provider shows its models).
  List<String> collapsedProviders = [];
  String aiRemoteUrl = '';
  String aiRemoteKey = '';
  String aiRemoteBase = '';
  String aiRemoteModel = '';
  // AI via Psiphon when the VPN is off: the AI endpoint is filtered
  // on the bare network exactly when the user needs help most, so
  // the chat may start Psiphon in proxy form for one answer (local
  // ports only, no VPN layer, no mode change) and stop it when the
  // chat closes. Off means the chat just reports the network error.
  bool aiViaPsiphon = true;
  // v1.0.7: last-used Share-joiner values, so the form is prefilled.
  // The live session itself is `single` (a socks:// link).
  String sharedProxyHost = '';
  int sharedProxyPort = 18080;
  String sharedProxyUser = '', sharedProxyPass = '';
  bool sharedProxyActive = false;
  // v1.0.7: Share-relay listen port (sharer side) + live relay.
  int sharePort = 18080;
  ShareRelay? shareRelay;
  String shareUser = '';
  String sharePass = '';
  bool get sharing => shareRelay != null;
  List<String> myLinks = [], mySubs = [];
  // v10.1.9: custom display names for subscriptions, keyed by
  // URL (set by the top "Create profile" flow; a sub without
  // an entry shows its URL host, exactly as before).
  Map<String, String> subNames = {};
  List<String> favorites = [];
  // User-added Telegram MTProto proxies as plain maps
  // ({name, server, port, secret}); see share_links.dart.
  // Plain maps keep backup secret-stripping automatic: the
  // scrubber removes every 'secret' key recursively.
  List<Map<String, dynamic>> tgProxies = [];
  int psiphonAttempts = 0;
  // Links that answered a TCP/TLS ping but failed a real connect attempt
  // (core rejected the config, or the server carried no traffic). A ping
  // only proves the endpoint answers; it never proves the account works,
  // so a failed connect must override a good ping in the UI, not the
  // other way round. Persisted, so an expired config does not look good
  // again after every restart; cleared only by a successful connect.
  Set<String> trafficFailed = {};
  int themeDefaultsVersion = 1;
  int pingVerdictVersion = 0;
  // One-time accent/mode default migrations (migrateAccentMode).
  int accentDefaultsVersion = 0;
  int modeDefaultsVersion = 0;
  // Last store-write failure, surfaced in Settings/Logs instead
  // of silently losing every change. '' = last write was fine.
  String storeWriteError = '';
  // v10.1.13: which bottom tab started the current connection
  // (1 Servers merged tab, 2 Tools, -1 none/Home mode). Drives the
  // small blue check on that tab; Personal has no Home button.
  int connectedViaTab = -1;
  final List<String> unlimitedEmbedded = unlimitedEmbeddedLinks();
  int providerDefaultsVersion = 1;
  List<Map<String, dynamic>> speedHistory = [];
  Map<String, List<String>> profiles = {};
  final Map<String, int> pings = {};
  final Map<String, int> pingAt = {};
  bool _pingCancel = false;
  void cancelPingTest() {
    _pingCancel = true;
    notifyListeners();
  }

  /// True after the user cancelled the running ping test;
  /// multi-sub ping-all loops check this between subs so a
  /// cancel stops the whole run, not just the current sub.
  bool get pingCancelled => _pingCancel;

  final Map<String, SubInfo> subInfo = {};
  // v10.1.12: per-sub refresh outcome, so a failed refresh is
  // visible instead of old data posing as fresh.
  final Map<String, String> subError = {};
  final Map<String, int> subUpdated = {};
  final Set<String> sel = {};
  final List<String> logs = [];

  bool get fa => lang == 'fa';
  String t(String k) => (_tr[k] ?? [k, k])[fa ? 1 : 0];
  // Same lookup as [t] but for an explicit language instead of
  // the app's UI language — chat replies mirror the language
  // the user wrote in, not the language of the menus.
  String tLang(String k, bool fa) => (_tr[k] ?? [k, k])[fa ? 1 : 0];
  void refresh() => notifyListeners();
  // Merged tabs: 0 Home, 1 Servers (Configs|Subscriptions
  // segments), 2 Tools, 3 Settings.
  static const int kTabHome = 0,
      kTabServers = 1,
      kTabTools = 2,
      kTabSettings = 3;
  int serversSegment = 0; // 0 Configs, 1 Subscriptions
  static int mapLegacyTab(int i) => switch (i) {
    0 => 0,
    1 => 1,
    2 => 1,
    3 => 2,
    4 => 3,
    _ => 0,
  };
  static int normalizeViaTab(int i) => switch (i) {
    1 => 1,
    2 => 1,
    3 => 2,
    _ => i,
  };
  void go(int i) {
    tab = i.clamp(0, 3);
    notifyListeners();
  }

  void goServers(int segment) {
    serversSegment = segment.clamp(0, 1);
    go(kTabServers);
  }

  Timer? _logSaveT;
  // Set once load() has read (or proven absent) the store file.
  // Log-triggered saves wait for it, so a line logged during
  // startup can never overwrite the saved store with defaults.
  bool _logsPersistOk = false;

  final LogDeduper _deduper = LogDeduper();

  void log(String m) {
    final kept = filterLogMessage(m);
    if (kept == null) return;
    // System-log lines repeat verbatim across captures; the same
    // [sys] line already anywhere in the list adds nothing.
    if (kept.startsWith('[sys] ') &&
        logs.any((l) => l.length >= 10 && l.substring(10) == kept)) {
      return;
    }
    // Repeat runs collapse to first occurrence + one
    // "(repeated N more times)" summary (log_filter.LogDeduper).
    final emitted = _deduper.add(kept);
    if (emitted.isEmpty) return;
    for (final e in emitted) {
      _insertLog(e);
    }
    _notifyCoalesced();
    _scheduleLogPersist();
  }

  Timer? _logNotifyT;
  void _notifyCoalesced() {
    if (_logNotifyT != null) return;
    _logNotifyT = Timer(const Duration(milliseconds: 300), () {
      _logNotifyT = null;
      notifyListeners();
    });
  }

  void _insertLog(String m) {
    final n = DateTime.now();
    String z(int v) => v.toString().padLeft(2, '0');
    logs.insert(0, '${z(n.hour)}:${z(n.minute)}:${z(n.second)}  $m');
    if (logs.length > 300) logs.removeLast();
  }

  /// Emit any pending repeat summary (disconnect / window close),
  /// so a suppressed run is never silently lost.
  void _flushLogDeduper() {
    final out = _deduper.flush();
    if (out.isEmpty) return;
    for (final e in out) {
      _insertLog(e);
    }
    notifyListeners();
    _scheduleLogPersist();
  }

  /// Persist logs (bounded, in _storeJson) on change, coalesced:
  /// a burst of lines costs one store write after 2 s of quiet,
  /// never one write per line.
  void _scheduleLogPersist() {
    if (!_logsPersistOk || _logSaveT != null) return;
    _logSaveT = Timer(const Duration(seconds: 10), () {
      _logSaveT = null;
      save();
    });
  }

  File? _fileCache;
  File get _file {
    final hit = _fileCache;
    if (hit != null) return hit;
    final d = Directory('/data/data/com.v2rayag.v2rayag/files');
    try {
      if (!d.existsSync()) d.createSync(recursive: true);
    } catch (_) {}
    final f = File(
      '${d.existsSync() ? d.path : Directory.systemTemp.path}/v2rayag.json',
    );
    // Cache only the real app-files path; a temp-dir fallback
    // (files dir not ready yet) is re-resolved next time.
    if (f.path.startsWith(d.path)) _fileCache = f;
    return f;
  }

  Future<void> load() async {
    final storeExisted = _file.existsSync();
    try {
      Map<String, dynamic> j;
      // The store is multi-MB once srcCache fills (~17k
      // configs): decoding it on the UI isolate froze the
      // first frame. Big files decode via compute(); small
      // ones stay inline (isolate spawn costs more).
      Future<Map<String, dynamic>> decodeFile(File f) async {
        final text = await f.readAsString();
        return text.length > 262144
            ? compute(_decodeStoreJson, text)
            : _decodeStoreJson(text);
      }

      try {
        j = await decodeFile(_file);
      } catch (_) {
        // v10.1.12: main store unreadable (truncated write, bad
        // byte) — fall back to the .bak copy instead of silently
        // resetting subs/favorites/settings to defaults.
        j = await decodeFile(File('${_file.path}.bak'));
        log('Store file was damaged; restored from backup copy');
      }
      // Restore persisted logs first (newest first), below any
      // line already logged this launch, so the Logs page shows
      // the previous window's history after a reopen.
      final restoredLogs = decodePersistedLogs(j['logs']);
      if (restoredLogs.isNotEmpty) {
        final seen = logs
            .map((l) => l.length >= 10 ? l.substring(10) : l)
            .toSet();
        logs.addAll(
          restoredLogs.where(
            (l) => !seen.contains(l.length >= 10 ? l.substring(10) : l),
          ),
        );
        if (logs.length > 300) logs.removeRange(300, logs.length);
      }
      lang = j['lang'] ?? lang;
      theme = j['theme'] ?? theme;
      mode = j['mode'] ?? mode;
      if (!const {
        'smart',
        'auto',
        'cdn',
        'personal',
        'psiphon',
        'warp',
      }.contains(mode))
        mode = 'auto';
      cleanIp = j['cleanIp'] ?? '';
      frontHost = j['frontHost'] ?? '';
      bypass = j['bypass'] ?? '';
      activeProfile = j['activeProfile'] ?? '';
      accent = j['accent'] ?? accent;
      myLinks = List<String>.from(j['myLinks'] ?? []);
      mySubs = List<String>.from(j['mySubs'] ?? []);
      subNames = Map<String, String>.from(
        (j['subNames'] as Map<String, dynamic>? ?? {}).map(
          (k, v) => MapEntry(k, '$v'),
        ),
      );
      favorites = List<String>.from(j['favorites'] ?? []);
      // Only complete entries load: a secret-free backup restore
      // leaves proxy maps without secrets, and a proxy without
      // its secret is a dead entry, not data worth keeping.
      if (j['tgProxies'] is List) {
        tgProxies = (j['tgProxies'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .where(
              (e) =>
                  '${e['server'] ?? ''}'.isNotEmpty &&
                  '${e['secret'] ?? ''}'.isNotEmpty,
            )
            .toList();
      }
      psiphonAttempts = j['psiphonAttempts'] ?? 0;
      if (j['trafficFailed'] is List)
        trafficFailed = Set<String>.from(j['trafficFailed']);
      if (j['pings'] is Map)
        (j['pings'] as Map).forEach(
          (k, v) => pings['$k'] = (v as num?)?.toInt() ?? -1,
        );
      if (j['pingAt'] is Map)
        (j['pingAt'] as Map).forEach(
          (k, v) => pingAt['$k'] = (v as num?)?.toInt() ?? 0,
        );
      themeDefaultsVersion = j['themeDefaultsVersion'] ?? 1;
      pingVerdictVersion = j['pingVerdictVersion'] ?? 0;
      var migrated = false;
      if (pingVerdictVersion < 1) {
        // v10.1.13: v10.1.12's parallel delay test produced false
        // timeout/traffic-failed verdicts on healthy configs.
        // Drop those marks once; fresh sequential tests re-decide.
        trafficFailed.clear();
        pings.removeWhere((k, v) => v < 0);
        pingVerdictVersion = 1;
        migrated = true;
      }
      if (themeDefaultsVersion < 2 && theme == 'forest') {
        // Default theme is graphite now. One-time: an existing install
        // that never chose a theme (still on the old forest default)
        // moves to graphite; the flag is saved so a later choice of
        // forest is never overridden again.
        theme = 'graphite';
        themeDefaultsVersion = 2;
        migrated = true;
      }
      // Accent + mode defaults migrate ONCE behind version
      // flags (see migrateAccentMode): after that an explicit
      // teal accent and a saved Personal mode both persist.
      accentDefaultsVersion = j['accentDefaultsVersion'] ?? 0;
      modeDefaultsVersion = j['modeDefaultsVersion'] ?? 0;
      final am = migrateAccentMode(
        accent: accent,
        mode: mode,
        accentVersion: accentDefaultsVersion,
        modeVersion: modeDefaultsVersion,
      );
      accent = am.accent;
      mode = am.mode;
      accentDefaultsVersion = am.accentVersion;
      modeDefaultsVersion = am.modeVersion;
      if (am.changed) migrated = true;
      if (j['speedHistory'] is List)
        speedHistory = (j['speedHistory'] as List)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
      cdnLinks = List<String>.from(j['cdnLinks'] ?? []);
      fragment = j['fragment'] ?? true;
      fragAll = j['fragAll'] ?? false;
      fragLen = j['fragLen'] ?? fragLen;
      strict = j['strict'] ?? true;
      extra = ExtraSettings.fromJson(j['extra']);
      psiCountry = j['psiCountry'] ?? '';
      if (psiCountry.isNotEmpty && !psiCountries.containsKey(psiCountry))
        psiCountry = '';
      psiMode = j['psiMode'] ?? (j['psiphonVpn'] == false ? 'proxy' : 'vpn');
      psiComboLinks = j['psiComboLinks'] ?? '';
      psiComboUseApp = j['psiComboUseApp'] == true;
      psiProxyCustom = j['psiProxyCustom'] == true;
      psiProxyIp = j['psiProxyIp'] ?? '';
      psiProxyPort = j['psiProxyPort'] ?? '';
      psiWildFamily = j['psiWildFamily'] ?? '';
      psiWildRegion = j['psiWildRegion'] ?? '';
      psiInproxy = j['psiInproxy'] == true;
      psiInproxyMaxClients = _nearestOffered(
        (j['psiInproxyMaxClients'] as num?)?.toInt() ?? 10,
        const [5, 10, 20, 50],
      );
      psiInproxyMbps = _nearestOffered(
        (j['psiInproxyMbps'] as num?)?.toInt() ?? 2,
        const [1, 2, 5, 10, 20],
      );
      _syncInproxy();
      if (j['providerEnabled'] is Map)
        (j['providerEnabled'] as Map).forEach(
          (k, v) => providerEnabled[k as String] = v == true,
        );
      providerDefaultsVersion = j['providerDefaultsVersion'] ?? 1;
      if (j['providerOrder'] is List)
        providerOrder = List<String>.from(j['providerOrder']);
      for (final p in kProviders) {
        if (!providerOrder.contains(p.id)) providerOrder.add(p.id);
      }
      if (providerDefaultsVersion < 2 &&
          String.fromEnvironment('PROVIDERS_B64').isEmpty) {
        // One-time migration to the new defaults: Fast first, Update
        // second, then the rest in their previous order, and every
        // provider enabled, so a fresh install (and an existing install
        // upgrading to this build) tries everything instead of only
        // V2rayAG Exclusive. The user can change this afterwards; the
        // version flag stops it from resetting on every launch.
        const desired = [
          'fast',
          'update',
          'v2rayag',
          'antifilter',
          'hiddify',
          'ai',
          'unlimited',
        ];
        final rest = providerOrder
            .where((id) => !desired.contains(id))
            .toList();
        providerOrder = [
          ...desired.where((id) => kProviders.any((p) => p.id == id)),
          ...rest,
        ];
        for (final id in providerOrder) {
          providerEnabled[id] = true;
        }
        providerDefaultsVersion = 2;
        migrated = true;
      }
      if (providerDefaultsVersion < 3) {
        // Strongest-first default; custom orders untouched.
        providerOrder = migrateProviderOrder(
          providerOrder,
          kProviders.map((p) => p.id).toList(),
        );
        providerDefaultsVersion = 3;
        migrated = true;
      }
      // v1.0.6: the order must always cover every provider and never
      // carry a stale id (a removed secret's id would crash the panel
      // in providerById). The append runs again after the migration,
      // so a desired-list omission can never drop a provider, and a
      // stale id is dropped instead of crashing the list.
      providerOrder = providerOrder
          .where((id) => kProviders.any((p) => p.id == id))
          .toList();
      for (final p in kProviders) {
        if (!providerOrder.contains(p.id)) providerOrder.add(p.id);
      }
      // One neutral summary line for the per-provider secrets
      // (names/counts only, never values; dead-source skips
      // kept), instead of one line per secret.
      log(summarizeProviderSecretDiagnostics(providerSecretDiagnostics()));
      // v1.0.6: one line naming the final provider order, so a
      // "missing provider" report is diagnosable from Logs alone.
      log(
        'Providers in order: ${providerOrder.map(providerById).map((p) => p.name).join(' → ')} (${providerOrder.length})',
      );
      providerLastRefresh = Map<String, int>.from(
        j['providerLastRefresh'] ?? {},
      );
      if (j['bestByProvider'] is Map)
        bestByProvider = Map<String, String>.from(
          (j['bestByProvider'] as Map).map((k, v) => MapEntry('$k', '$v')),
        );
      if (j['bestBySub'] is Map)
        bestBySub = Map<String, String>.from(
          (j['bestBySub'] as Map).map((k, v) => MapEntry('$k', '$v')),
        );
      if (j['bestAt'] is Map)
        bestAt = Map<String, int>.from(
          (j['bestAt'] as Map).map(
            (k, v) => MapEntry('$k', (v as num?)?.toInt() ?? 0),
          ),
        );
      srcCache = (j['srcCache'] as Map<String, dynamic>? ?? {}).map(
        (k, v) => MapEntry(k, Map<String, dynamic>.from(v)),
      );
      providersExpanded = j['providersExpanded'] == true;
      sessionData = decodeSessionSnapshot(j['session']);
      psiSessionData = j['psiSession'] is Map
          ? Map<String, dynamic>.from(j['psiSession'])
          : null;
      connType = j['connType'] ?? 'vpn';
      appMode = j['appMode'] ?? 'all';
      appSet = Set<String>.from(j['appSet'] ?? []);
      fragInt = j['fragInt'] ?? fragInt;
      testUrl = j['testUrl'] ?? testUrl;
      // Old defaults migrate to the captive endpoint (the
      // reference-proven test target); a deliberately typed
      // custom URL is left alone.
      if (testUrl == 'http://captive.apple.com/hotspot-detect.html')
        testUrl = kDefaultDelayTestUrl;
      delayTestType = sanitizeDelayTestType(j['delayTestType']);
      delayTimeoutSec = sanitizeDelayTimeoutSec(j['delayTimeoutSec']);
      delayWarm = j['delayWarm'] != false;
      syncDelaySettings();
      autoSortAfterTest = j['autoSortAfterTest'] ?? true;
      autoConnect = j['autoConnect'] == true;
      userStopped = j['userStopped'] == true;
      deleteConfirm = j['deleteConfirm'] ?? false;
      // v1.0.7
      useIpv6 = j['useIpv6'] == true;
      iranDirect = j['iranDirect'] != false;
      defaultsVersion = j['defaultsVersion'] ?? 0;
      dnsMode = j['dnsMode'] as String? ?? 'auto';
      echConfig = j['echConfig'] as String? ?? '';
      cipherSuites = j['cipherSuites'] as String? ?? '';
      onboarded = j['onboarded'] == true;
      if (j['configSpeeds'] is Map)
        configSpeeds = (j['configSpeeds'] as Map).map(
          (k, v) => MapEntry('$k', (v as num?)?.toDouble() ?? 0),
        );
      blockQuic = j['blockQuic'] != false;
      autoFailover = j['autoFailover'] != false;
      coreLogLevel = j['coreLogLevel'] as String? ?? 'warning';
      if (j['userHosts'] is List) userHosts = List<String>.from(j['userHosts']);
      aiApiKey = j['aiApiKey'] ?? '';
      aiModel = j['aiModel'] ?? 'glm-4.5-flash';
      aiProvider = j['aiProvider'] ?? 'cf';
      gonkaModel = j['gonkaModel'] ?? 'zai-org/GLM-5.3-Flash';
      gonkaApiKey = j['gonkaApiKey'] ?? '';
      cfAccountId = j['cfAccountId'] ?? '';
      cfApiKey = j['cfApiKey'] ?? '';
      cfModel = j['cfModel'] ?? '@cf/meta/llama-3.3-70b-instruct-fp8-fast';
      aiDefaultVersion = j['aiDefaultVersion'] ?? 0;
      updateAvailable = j['updateAvailable'] == true;
      latestTag = j['latestTag'] ?? '';
      customProviders = (j['customProviders'] as List? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      customName = j['customName'] ?? '';
      customModel = j['customModel'] ?? '';
      collapsedProviders = (j['collapsedProviders'] as List? ?? [])
          .map((e) => '$e')
          .toList();
      aiRemoteUrl = j['aiRemoteUrl'] ?? '';
      aiRemoteKey = j['aiRemoteKey'] ?? '';
      aiRemoteBase = j['aiRemoteBase'] ?? '';
      aiRemoteModel = j['aiRemoteModel'] ?? '';
      aiViaPsiphon = j['aiViaPsiphon'] ?? true;
      // v10.1.11: the app's default AI provider is now V2rayAG Ai.
      // One-time: installs on the old default ('zai') move to it;
      // explicit Gonka/custom picks are left alone, and the model
      // pick itself is never force-migrated. The flag makes it
      // run once; `migrated` persists it via save() below.
      if (aiDefaultVersion < 1) {
        if (aiProvider == 'zai') aiProvider = 'cf';
        aiDefaultVersion = 1;
        migrated = true;
      }
      sharedProxyHost = j['sharedProxyHost'] ?? '';
      sharedProxyPort = j['sharedProxyPort'] ?? 18080;
      sharedProxyUser = j['sharedProxyUser'] ?? '';
      sharedProxyPass = j['sharedProxyPass'] ?? '';
      sharePort = j['sharePort'] ?? 18080;
      // v46: old psiphonVpn bool migrates into psiMode above; no longer read here.
      subFirst = Map<String, int>.from(j['subFirst'] ?? {});
      if (j['subUpdated'] is Map)
        (j['subUpdated'] as Map).forEach(
          (k, v) => subUpdated['$k'] = (v as num?)?.toInt() ?? 0,
        );
      subLinks = (j['subLinks'] as Map<String, dynamic>? ?? {}).map(
        (k, v) => MapEntry(k, List<String>.from(v)),
      );
      subRemoved = (j['subRemoved'] as Map<String, dynamic>? ?? {}).map(
        (k, v) => MapEntry(k, List<String>.from(v)),
      );
      profiles = (j['profiles'] as Map<String, dynamic>? ?? {}).map(
        (k, v) => MapEntry(k, List<String>.from(v)),
      );
      // Last connection survives reopen: mode + the exact
      // single config / subscription it pointed at. Restored
      // only while they still exist; a deleted sub/config
      // falls back cleanly instead of reconnecting a ghost.
      single = j['single'] as String?;
      activeSub = j['activeSub'] as String?;
      if (activeSub != null && !mySubs.contains(activeSub)) {
        activeSub = null;
      }
      if (single != null &&
          !single!.startsWith('json:') &&
          !myLinks.contains(single) &&
          !favorites.contains(single) &&
          !profiles.values.any((l) => l.contains(single)) &&
          !subLinks.values.any((l) => l.contains(single))) {
        single = null;
      }
      if (mode == 'personal' &&
          single == null &&
          activeSub == null &&
          mySubs.isEmpty &&
          personalLinks.isEmpty) {
        mode = 'auto';
      }
      // Persist one-time migrations immediately. Previously the provider
      // migration only lived in memory, so a user's later provider
      // changes could be reset by the next launch; now the flag is on
      // disk and the migration truly runs once.
      // v10.1.12: last-known sub usage survives restart (no
      // infinite loading bar); Fast seal is per source-set.
      if (j['subInfo'] is Map) {
        (j['subInfo'] as Map).forEach((k, v) {
          if (v is Map) {
            subInfo['$k'] = SubInfo(
              url: '$k',
              upload: (v['u'] as num?)?.toInt() ?? 0,
              download: (v['d'] as num?)?.toInt() ?? 0,
              total: (v['t'] as num?)?.toInt() ?? 0,
              expire: (v['e'] as num?)?.toInt() ?? 0,
              known: v['k'] == true,
            );
          }
        });
      }
      fastSeal = j['fastSeal'] as String? ?? '';
      warpAccount = WarpAccount.fromJson(j['warpAccount']);
      masqueAccount = MasqueAccount.fromJson(j['masqueAccount']);
      lastGoodProvider = j['lastGoodProvider'] as String? ?? '';
      lastWarpLink = j['lastWarpLink'] as String? ?? '';
      // Update badge: clear a stale badge when the installed
      // version already reached the recorded latest tag.
      if (updateAvailable &&
          latestTag.isNotEmpty &&
          compareVersions(latestTag, kAppVersion) <= 0) {
        updateAvailable = false;
        migrated = true;
      }
      // Cap the per-config verdict maps: they grow one entry
      // per tested config forever (17k+ links), inflating
      // every store encode/write. Oldest ping verdicts go
      // first; 20k kept is far beyond one pool generation.
      if (pings.length > 20000) {
        final keys = pings.keys.toList()
          ..sort((a, b) => (pingAt[a] ?? 0).compareTo(pingAt[b] ?? 0));
        for (final k in keys.take(pings.length - 20000)) {
          pings.remove(k);
          pingAt.remove(k);
        }
        migrated = true;
      }
      if (trafficFailed.length > 20000) {
        trafficFailed = trafficFailed
            .skip(trafficFailed.length - 10000)
            .toSet();
        migrated = true;
      }
      if (configSpeeds.length > 5000) {
        final keys = configSpeeds.keys.toList();
        for (final k in keys.take(keys.length - 5000)) {
          configSpeeds.remove(k);
        }
        migrated = true;
      }
      if (defaultsVersion < 1) {
        // Best safe defaults, one time: fragment in all modes,
        // IPv6 (UseIP), Iran-direct routing, malicious-domain
        // blocking, mux (new toggle, defaults on in
        // ExtraSettings). Only values still sitting on the OLD
        // defaults move; anything the user changed away from
        // them (dnsMode, blockAds, fragment preset, ...) is
        // untouched, and the version flag means a later
        // deliberate switch-off is never overridden again.
        // DNS already defaults to auto (TCP 1.1.1.1/8.8.8.8 +
        // localhost fallback) and sniffing is already injected
        // by tuneConfig, so neither needs migrating.
        if (!fragAll) fragAll = true;
        if (!useIpv6) useIpv6 = true;
        if (!iranDirect) iranDirect = true;
        if (!extra.blockMalicious) extra.blockMalicious = true;
        defaultsVersion = 1;
        migrated = true;
      }
      if (defaultsVersion < 2) {
        // Lean connect defaults (phone disaster 2026-12-24:
        // fragment+mux+IPv6+malicious rules on every config made
        // working subs fail/slow vs lean clients). Plain config
        // first; extras are opt-in in Settings.
        fragAll = false;
        extra.muxEnabled = false;
        extra.blockMalicious = false;
        useIpv6 = false;
        delayWarm = true;
        if (delayTimeoutSec == 8) delayTimeoutSec = 5;
        syncDelaySettings();
        defaultsVersion = 2;
        migrated = true;
        log(
          'Lean defaults: fragment/mux/IPv6 off, warm delay test '
          '(Settings can change each)',
        );
      }
      // load() replaces srcCache/providerOrder wholesale
      // (also on backup restore): every memoized bundle/count
      // and the cached srcCache encoding must be rebuilt.
      _cacheVersion++;
      _srcCacheVersion++;
      if (migrated && !_loadFailed) save();
      _logsPersistOk = true;
      // Values were replaced wholesale (startup / backup
      // restore): persistent pages refresh their controllers.
      dataGeneration++;
    } catch (_) {
      _cacheVersion++;
      _srcCacheVersion++;
      _loadFailed = true;
      // A fresh install has no file to protect; a damaged one
      // keeps log-triggered saves off so defaults never clobber it.
      _logsPersistOk = !storeExisted;
    }
  }

  Timer? _saveTimer;
  bool _loadFailed = false;

  /// v10.1.12: debounced, atomic persistence. The old save() did a
  /// synchronous whole-store JSON write (srcCache included, MBs)
  /// on the UI thread on every tap and keystroke — the main jank
  /// source — and wrote directly over the only copy, so a kill
  /// mid-write truncated the file and the next load silently
  /// reset everything. Now: notify immediately, write after
  /// 200 ms of quiet to a temp file, keep the previous good file
  /// as .bak, then rename over the main file.
  DateTime _lastStoreWrite = DateTime.fromMillisecondsSinceEpoch(0);
  bool _writeInFlight = false;
  bool _writeDirty = false;

  void save() {
    if (_loadFailed) {
      // Damaged store: never overwrite the recoverable file
      // with half-default in-memory state.
      notifyListeners();
      return;
    }
    // Coalesce hard: whole-store JSON (srcCache ~17k configs) must
    // never encode back-to-back on the UI isolate (v10.1.23 ANR:
    // log persist + snapshot + refresh saves stacked up).
    final since = DateTime.now().difference(_lastStoreWrite);
    final wait = since < const Duration(seconds: 3)
        ? const Duration(seconds: 3) - since
        : const Duration(milliseconds: 300);
    _saveTimer?.cancel();
    _saveTimer = Timer(wait, _writeStore);
    notifyListeners();
  }

  Map<String, dynamic> _storeJson() => {
    'lang': lang,
    'theme': theme,
    'mode': mode,
    'single': single,
    'activeSub': activeSub,
    'cleanIp': cleanIp,
    'frontHost': frontHost,
    'bypass': bypass,
    'activeProfile': activeProfile,
    'accent': accent,
    'myLinks': myLinks,
    'mySubs': mySubs,
    'subNames': subNames,
    'profiles': profiles,
    'favorites': favorites,
    'tgProxies': tgProxies,
    'psiphonAttempts': psiphonAttempts,
    'trafficFailed': trafficFailed.toList(),
    'themeDefaultsVersion': themeDefaultsVersion,
    'pingVerdictVersion': pingVerdictVersion,
    'accentDefaultsVersion': accentDefaultsVersion,
    'modeDefaultsVersion': modeDefaultsVersion,
    'speedHistory': speedHistory,
    'session': sessionData,
    'psiSession': psiSessionData,
    'logs': boundedPersistedLogs(logs),
    'strict': strict,
    'psiCountry': psiCountry,
    'extra': extra.toJson(),
    'psiMode': psiMode,
    'psiComboLinks': psiComboLinks,
    'psiComboUseApp': psiComboUseApp,
    'psiProxyCustom': psiProxyCustom,
    'psiProxyIp': psiProxyIp,
    'psiProxyPort': psiProxyPort,
    'psiWildFamily': psiWildFamily,
    'psiWildRegion': psiWildRegion,
    'psiInproxy': psiInproxy,
    'psiInproxyMaxClients': psiInproxyMaxClients,
    'psiInproxyMbps': psiInproxyMbps,
    'providerEnabled': providerEnabled,
    'providerDefaultsVersion': providerDefaultsVersion,
    'providerOrder': providerOrder,
    'providerLastRefresh': providerLastRefresh,
    'srcCache': srcCache,
    'providersExpanded': providersExpanded,
    'connType': connType,
    'appMode': appMode,
    'appSet': appSet.toList(),
    'cdnLinks': cdnLinks,
    'fragment': fragment,
    'fragAll': fragAll,
    'fragLen': fragLen,
    'fragInt': fragInt,
    'testUrl': testUrl,
    'delayTestType': delayTestType,
    'delayTimeoutSec': delayTimeoutSec,
    'delayWarm': delayWarm,
    'autoSortAfterTest': autoSortAfterTest,
    'autoConnect': autoConnect,
    'userStopped': userStopped,
    'deleteConfirm': deleteConfirm,
    'subFirst': subFirst,
    'subLinks': subLinks,
    'subRemoved': subRemoved,
    'subUpdated': subUpdated,
    'pings': pings,
    'pingAt': pingAt,
    'useIpv6': useIpv6,
    'iranDirect': iranDirect,
    'defaultsVersion': defaultsVersion,
    'dnsMode': dnsMode,
    'echConfig': echConfig,
    'cipherSuites': cipherSuites,
    'onboarded': onboarded,
    'configSpeeds': configSpeeds,
    'blockQuic': blockQuic,
    'autoFailover': autoFailover,
    'coreLogLevel': coreLogLevel,
    'userHosts': userHosts,
    'aiApiKey': aiApiKey,
    'aiModel': aiModel,
    'aiProvider': aiProvider,
    'gonkaModel': gonkaModel,
    'gonkaApiKey': gonkaApiKey,
    'customProviders': customProviders,
    'customName': customName,
    'customModel': customModel,
    'collapsedProviders': collapsedProviders,
    'aiRemoteUrl': aiRemoteUrl,
    'aiRemoteKey': aiRemoteKey,
    'aiRemoteBase': aiRemoteBase,
    'aiRemoteModel': aiRemoteModel,
    'aiViaPsiphon': aiViaPsiphon,
    'cfAccountId': cfAccountId,
    'cfApiKey': cfApiKey,
    'cfModel': cfModel,
    'aiDefaultVersion': aiDefaultVersion,
    'updateAvailable': updateAvailable,
    'latestTag': latestTag,
    'sharedProxyHost': sharedProxyHost,
    'sharedProxyPort': sharedProxyPort,
    'sharedProxyUser': sharedProxyUser,
    'sharedProxyPass': sharedProxyPass,
    'sharePort': sharePort,
    'subInfo': subInfo.map(
      (k, v) => MapEntry(k, {
        'u': v.upload,
        'd': v.download,
        't': v.total,
        'e': v.expire,
        'k': v.known,
      }),
    ),
    'fastSeal': fastSeal,
    'bestByProvider': bestByProvider,
    'bestBySub': bestBySub,
    'bestAt': bestAt,
    'warpAccount': warpAccount?.toJson(),
    'masqueAccount': masqueAccount?.toJson(),
    'lastGoodProvider': lastGoodProvider,
    'lastWarpLink': lastWarpLink,
  };

  String? _srcCacheJson;
  int _srcCacheJsonVersion = -1;
  DateTime _lastBakCopy = DateTime.fromMillisecondsSinceEpoch(0);

  /// Encoded srcCache, cached by [_srcCacheVersion]. srcCache
  /// is the multi-MB bulk of the store (~17k configs) and only
  /// changes on a provider refresh, while saves fire for logs,
  /// snapshots and settings every few seconds: re-encoding (and
  /// isolate-copying) it on every save was the ANR fuel.
  Future<String> _srcCacheText() async {
    final hit = _srcCacheJson;
    if (hit != null && _srcCacheJsonVersion == _srcCacheVersion) return hit;
    final v = _srcCacheVersion;
    final text = await compute(_encodeJsonValue, srcCache);
    // Cache only if nothing changed under the encode.
    if (_srcCacheVersion == v) {
      _srcCacheJson = text;
      _srcCacheJsonVersion = v;
    }
    return text;
  }

  Future<void> _writeStore() async {
    if (_writeInFlight) {
      _writeDirty = true;
      return;
    }
    _writeInFlight = true;
    _lastStoreWrite = DateTime.now();
    try {
      // Encode everything EXCEPT srcCache on a background
      // isolate, then splice the cached srcCache JSON in at
      // write time (streamed, no multi-MB string concat).
      final map = _storeJson();
      map['srcCache'] = null;
      final rest = await compute(_encodeStoreJson, map);
      // Neighbouring keys included: a bare '"srcCache":null'
      // could appear inside a user string value earlier in
      // the document and splice into the wrong place.
      const marker = ',"srcCache":null,"providersExpanded":';
      final at = rest.indexOf(marker);
      final f = _file;
      final tmp = File('${f.path}.tmp');
      if (at < 0) {
        // Marker missing (shape changed): fall back to a full
        // encode rather than writing a store without srcCache.
        map['srcCache'] = srcCache;
        await tmp.writeAsString(
          await compute(_encodeStoreJson, map),
          flush: true,
        );
      } else {
        final src = await _srcCacheText();
        final sink = tmp.openWrite();
        try {
          sink.write(rest.substring(0, at));
          sink.write(',"srcCache":');
          sink.write(src);
          sink.write(',"providersExpanded":');
          sink.write(rest.substring(at + marker.length));
          await sink.flush();
        } finally {
          await sink.close();
        }
      }
      try {
        // .bak is a damage fallback, not a journal: copying
        // the multi-MB file on every save doubled write IO.
        // Refresh it at most every 5 minutes.
        if (DateTime.now().difference(_lastBakCopy) >=
                const Duration(minutes: 5) &&
            await f.exists() &&
            await f.length() > 0) {
          _lastBakCopy = DateTime.now();
          await f.copy('${f.path}.bak');
        }
      } catch (_) {}
      await tmp.rename(f.path);
      if (storeWriteError.isNotEmpty) {
        storeWriteError = '';
        notifyListeners();
      }
    } catch (e) {
      // Never silent: a failing write means every change is
      // being lost. Surface it (Settings + Logs) once per
      // failure streak; log() would schedule another save, so
      // insert directly and notify without re-arming a write.
      final msg = '$e';
      if (storeWriteError != msg) {
        storeWriteError = msg;
        _insertLog('Store write failed, changes may not persist: $msg');
      }
      notifyListeners();
    } finally {
      _writeInFlight = false;
      if (_writeDirty) {
        _writeDirty = false;
        save();
      }
    }
  }

  List<String> get personalLinks =>
      profiles.containsKey(activeProfile) ? profiles[activeProfile]! : myLinks;

  // Token bumped by every user disconnect, so a Smart Connect chain
  // that is still awaiting a step never resumes into the next step
  // (CDN, then Psiphon) after the user stopped it.
  int _connectToken = 0;
  // Reentrancy guards, generation-owned: only the run that
  // raised a flag may clear it, so a superseded run finishing
  // late cannot unlock (or lock) its replacement.
  bool _connecting = false;
  int _connectGen = 0;
  int _wildGen = 0;
  int _comboGen = 0;
  int _smartGen = 0;

  Future<void> disconnectAll() async {
    userStopped = true;
    _connectToken++;
    _linkGen++; // a pending server-tap connect must not resume
    // A disconnect supersedes any in-flight connect/Wild/smart
    // run: releasing the guards here lets the very next tap
    // (or connectLink's disconnect-then-connect) start at
    // once instead of being refused as "already connecting".
    // The superseded runs see the token change and abort;
    // their finally blocks are generation-owned and cannot
    // clear the new run's flags.
    _connectGen++;
    _connecting = false;
    _wildGen++;
    _wildCancel = true;
    wildRunning = false;
    _flushLogDeduper();
    // Last connection stays selected after disconnect:
    // mode/single/activeSub/connectedViaTab are NOT reset,
    // so tapping Connect reconnects the same mode/server.
    // Only the user picking another mode changes it.
    // Every step is guarded: one failing stop (relay, engine,
    // Psiphon) must never leave the rest running or the flags
    // claiming a session the user just ended.
    try {
      // v1.0.7: sharing only ever lives while connected. Stop the
      // relay first: a relay with no tunnel behind it would hand
      // joiners a dead proxy instead of failing cleanly.
      await stopShare();
    } catch (e) {
      log('Disconnect: share relay stop failed: $e');
    }
    try {
      await lanRelay.stop();
    } catch (e) {
      log('Disconnect: LAN relay stop failed: $e');
    }
    sharedProxyActive = false;
    try {
      await engine.disconnect();
    } catch (e) {
      log('Disconnect: engine stop failed: $e');
    }
    // engine.disconnect() already stopped the plugin core (the VPN layer);
    // only the flags need clearing here.
    psiphonVpnActive = false;
    psiComboActive = false;
    psiComboBusy = false;
    psiphonVpnError = '';
    // v48: an explicit user disconnect must also clear the saved
    // Psiphon session, or the next launch would try to restore a
    // session the user deliberately ended.
    psiSessionData = null;
    sessionData = null;
    _lastSnapshotJson = '';
    _psiBaseDown = 0;
    _psiBaseUp = 0;
    save();
    _syncTrafficNotification();
    try {
      if (psiphon.state.phase != PsiphonPhase.idle) await psiphon.disconnect();
    } catch (e) {
      log('Disconnect: Psiphon stop failed: $e');
    }
    _syncTrafficNotification();
    notifyListeners();
  }

  /// Whole-device Psiphon (v44, reverted base v37 + this fix): after the
  /// Psiphon tunnel itself is connected, start the plugin core in VPN mode
  /// with an Xray config whose only outbound is a SOCKS proxy pointing at
  /// Psiphon's own SOCKS port, and NO hand-built inbounds. v37's version
  /// had socks 10808 + http 10809 inbounds and was rejected on device
  /// with INVALID_CONFIG ("VPN configuration or local inbound policy is
  /// incompatible"): in VPN mode the plugin injects its own local inbound
  /// for tun2socks, so a hand-built inbound on the same job clashes with
  /// it. Letting the plugin own the inbound is the shape its own generated
  /// configs use. The app's own package is excluded from the VPN
  /// (blockedApps): without that, Psiphon's own tunnel traffic would loop
  /// back into the VPN. Returns true only when Android really reports a
  /// VPN active; on any failure the Psiphon local proxy keeps working and
  /// the error is shown, never a fake "VPN mode" badge.
  Future<bool> startPsiphonVpn() async {
    final token = _connectToken;
    psiphonVpnError = '';
    final socks = psiphon.state.socksPort;
    if (psiphon.state.phase != PsiphonPhase.connected ||
        socks == null ||
        socks <= 0) {
      psiphonVpnError = 'Psiphon is not connected yet';
      notifyListeners();
      return false;
    }
    try {
      if (!await core.requestPermission()) {
        psiphonVpnError = 'VPN permission was not granted';
        log('Psiphon VPN mode: permission not granted, staying on local proxy');
        notifyListeners();
        return false;
      }
      // The user disconnected while the permission dialog was
      // up: starting the VPN layer now would resurrect a
      // session they just ended.
      if (token != _connectToken) return false;
      engine.proxyOnly = false;
      final cfg = jsonEncode({
        'log': {'loglevel': 'warning'},
        'dns': {'servers': dnsServersFor(dnsMode, customDns: extra.customDns)},
        'outbounds': [
          {
            'protocol': 'socks',
            'settings': {
              'servers': [
                {'address': '127.0.0.1', 'port': socks},
              ],
            },
            'tag': 'psiphon',
          },
          {'protocol': 'blackhole', 'tag': 'blackhole'},
          {'protocol': 'freedom', 'tag': 'direct'},
        ],
        // v10.1.12: Psiphon carries TCP only; reject QUIC so
        // browsers fall back to TCP instead of stalling on UDP.
        'routing': {
          'rules': [
            // Ads/malicious blocking applies in Psiphon VPN mode
            // too, before the catch-all Psiphon rule.
            ...blockRules(
              blockAds: extra.blockAds,
              blockMalicious: extra.blockMalicious,
              geoExtReady: extra.geoReady,
            ),
            {
              'type': 'field',
              'ip': ['127.0.0.0/8'],
              'outboundTag': 'direct',
            },
            if (blockQuic)
              {
                'type': 'field',
                'network': 'udp',
                'port': '443',
                'outboundTag': 'blackhole',
              },
            {'type': 'field', 'outboundTag': 'psiphon', 'network': 'tcp,udp'},
          ],
        },
      });
      final blocked = <String>{
        'com.v2rayag.v2rayag',
        ...bypass.split(RegExp(r'[\s,]+')).where((x) => x.contains('.')),
      };
      await core.start(
        'Psiphon VPN',
        cfg,
        blockedApps: blocked.toList(),
        proxyOnly: false,
      );
      if (token != _connectToken) {
        // Disconnect landed while the core was starting: stop
        // the layer again instead of leaving a VPN running
        // behind a disconnected UI.
        try {
          await core.stop();
        } catch (_) {}
        psiphonVpnActive = false;
        return false;
      }
      for (var i = 0; i < 20; i++) {
        if (token != _connectToken) {
          try {
            await core.stop();
          } catch (_) {}
          psiphonVpnActive = false;
          return false;
        }
        if (await Native.vpnActive() == true) {
          psiphonVpnActive = true;
          log(
            'Psiphon VPN mode: whole device now routes through Psiphon (SOCKS 127.0.0.1:$socks)',
          );
          notifyListeners();
          _syncPsiSession();
          return true;
        }
        await Future.delayed(const Duration(milliseconds: 500));
      }
      try {
        await core.stop();
      } catch (_) {}
      psiphonVpnError = 'VPN mode did not start (Android reports no VPN); Psiphon local proxy is still working';
      log(
        'Psiphon VPN mode: start did not produce an active VPN, staying on local proxy',
      );
      notifyListeners();
      return false;
    } catch (e) {
      try {
        await core.stop();
      } catch (_) {}
      psiphonVpnError = 'VPN mode failed: $e';
      log('Psiphon VPN mode failed: $e (local proxy still working)');
      notifyListeners();
      return false;
    }
  }

  /// Meek/fronted transports die when the TUN comes up (network
  /// change closes the meek connection; phone logs 2026-12-22,
  /// same diagnostic twice). In VPN/combo mode force direct
  /// transports (SSH/OSSH/TLS/QUIC/Shadowsocks), which re-dial
  /// cleanly; proxy-only mode keeps the user's full choice.
  List<String> _psiProtocols() {
    final all = extra.effectiveProtocols();
    if (psiMode == 'proxy') return all;
    // Empty = bridge default (every protocol, meek included):
    // expand it before filtering, or VPN mode silently dials
    // meek and the TUN kills it on arrival.
    final expanded = all.isEmpty ? kPsiAllProtocols : all;
    final direct = expanded.where((p) => !p.contains('MEEK')).toList();
    if (direct.isNotEmpty) return direct;
    // Meek-only selection (family or custom) under a VPN/combo
    // layer cannot survive the TUN coming up. Fall back to
    // the direct family and say so, instead of dialing a
    // transport that is guaranteed to die.
    log(
      'Psiphon: meek-only protocols cannot survive VPN mode; '
      'falling back to direct transports for this connect '
      '(proxy mode keeps meek)',
    );
    psiphonVpnError =
        'Meek cannot run under the VPN layer; direct transports used instead';
    return [...kPsiDirectProtocols];
  }

  /// One configure path for every Psiphon connect: sets the
  /// meek policy for the layer that will sit on top, honours
  /// the country pin exactly ('' = explicit all-regions), and
  /// surfaces a native configure failure instead of connecting
  /// on a stale setup. False = do not connect.
  Future<bool> _configurePsiphon({
    required List<String> protocols,
    String? region,
    bool? exactRegion,
  }) async {
    psiphon.allowMeek = psiMode == 'proxy';
    final target = region ?? psiCountry;
    final ok = await psiphon.configure(
      egressRegion: target,
      upstreamProxy: _upstreamProxy(),
      protocols: protocols,
      // A named country is an exact pin. No country keeps the
      // engine's near-region preference (not explicit
      // all-regions, which dials far exits first). Wild passes
      // exactRegion: true for its all-regions attempts.
      exactRegion: exactRegion ?? target.isNotEmpty,
      socksPort: extra.psiSocksPort,
      httpPort: extra.psiHttpPort,
    );
    if (!ok) {
      psiphonVpnError = 'Psiphon configure failed: ${psiphon.state.message}';
      log('Psiphon: configure failed, not connecting on a stale setup');
      notifyListeners();
    }
    return ok;
  }

  /// v46: the layer on top of a connected Psiphon, by mode. Proxy mode
  /// needs nothing more; VPN mode layers the Xray SOCKS tunnel; combo
  /// mode chains a V2Ray config through the tunnel.
  Future<void> _applyPsiphonLayer() async {
    if (psiMode == 'vpn') {
      await startPsiphonVpn();
    } else if (psiMode == 'combo') {
      await startPsiphonV2ray();
    }
  }

  /// v46: the upstream SOCKS proxy for proxy mode's Custom Proxy
  /// sub-option, or '' for the default local proxy. Only used when
  /// proxy mode + Custom Proxy are both selected and the IP/port are
  /// valid; anything else silently means "no upstream proxy".
  String _upstreamProxy() {
    if (psiMode != 'proxy' || !psiProxyCustom) return '';
    final ip = psiProxyIp.trim();
    final port = int.tryParse(psiProxyPort.trim());
    if (ip.isEmpty || port == null || port < 1 || port > 65535) return '';
    // v47: Psiphon's UpstreamProxyURL only accepts socks5:// (or
    // socks4a://) for SOCKS, per its own DialConfig docs; a bare
    // socks:// scheme is not documented and would fail to parse.
    return 'socks5://$ip:$port';
  }

  /// v46: candidate configs for combo mode, in try order.
  /// User configs: exactly what was pasted, deduplicated.
  /// App pool: provider bundles from cache, configs that already have
  /// a good ping first, then the rest, in provider order, never
  /// repeating within one attempt.
  List<String> _comboCandidates() {
    if (!psiComboUseApp) {
      final seen = <String>{};
      return extractLinks(psiComboLinks).where((l) => seen.add(l)).toList();
    }
    final all = <String>[];
    final seen = <String>{};
    for (final b in buildBundles()) {
      for (final l in b.links) {
        if (seen.add(l)) all.add(l);
      }
    }
    final good = all.where((l) => (pings[l] ?? -1) > 0).toList();
    final rest = all.where((l) => (pings[l] ?? -1) <= 0).toList();
    return [...good, ...rest];
  }

  /// v46: chain one parsed Xray config through Psiphon's SOCKS proxy.
  /// Adds a SOCKS outbound (tag 'psiphon') and points every chainable
  /// outbound at it via proxySettings, so the config's server is
  /// reached through the Psiphon tunnel. Returns null when the config
  /// has no chainable outbound (freedom/blackhole/dns only).
  String? _chainThroughPsiphon(String configJson, int socksPort) {
    try {
      final cfg = jsonDecode(configJson);
      if (cfg is! Map) return null;
      final outbounds = cfg['outbounds'];
      if (outbounds is! List) return null;
      var chained = false;
      for (final o in outbounds) {
        if (o is! Map) continue;
        final proto = '${o['protocol'] ?? ''}';
        if (proto == 'freedom' || proto == 'blackhole' || proto == 'dns')
          continue;
        // proxySettings was removed in Xray 26.9.9; dialerProxy is current.
        final ss =
            (o['streamSettings'] as Map?)?.cast<String, dynamic>() ??
            <String, dynamic>{};
        final so =
            (ss['sockopt'] as Map?)?.cast<String, dynamic>() ??
            <String, dynamic>{};
        so['dialerProxy'] = 'psiphon';
        ss['sockopt'] = so;
        o['streamSettings'] = ss;
        chained = true;
      }
      if (!chained) return null;
      outbounds.add({
        'protocol': 'socks',
        'settings': {
          'servers': [
            {'address': '127.0.0.1', 'port': socksPort},
          ],
        },
        'tag': 'psiphon',
      });
      return jsonEncode(cfg);
    } catch (_) {
      return null;
    }
  }

  /// v48: ping through the running core's local HTTP proxy, i.e.
  /// through the chained route itself (core -> Psiphon -> server).
  /// Same proof the normal engine uses: the chained config's own http
  /// inbound port, else 10809. Returns milliseconds, or -1.
  Future<int> _comboProxyPing(String cfgJson) async {
    final ports = <int>{};
    final hp = inboundPort(cfgJson, 'http');
    if (hp != null) ports.add(hp);
    ports.add(10809);
    for (final p in ports) {
      try {
        (await Socket.connect(
          '127.0.0.1',
          p,
          timeout: const Duration(milliseconds: 400),
        )).destroy();
      } catch (_) {
        continue;
      }
      for (final u in ['http://cp.cloudflare.com/']) {
        final c = HttpClient()..connectionTimeout = const Duration(seconds: 4);
        c.findProxy = (_) => 'PROXY 127.0.0.1:$p';
        final sw = Stopwatch()..start();
        try {
          final r = await (await c.getUrl(Uri.parse(u)))
              .close()
              .timeout(const Duration(seconds: 5));
          await r.drain();
          if (r.statusCode == 204 || r.statusCode == 200)
            return sw.elapsedMilliseconds;
        } catch (_) {
        } finally {
          c.close(force: true);
        }
      }
    }
    return -1;
  }

  /// v46: Psiphon+V2ray. Psiphon is already connected when this runs.
  /// Tries each candidate config in order (long timeout each): parse
  /// it, chain it through Psiphon's SOCKS proxy, start the Xray core
  /// in VPN mode, and prove real traffic with the core's own delay
  /// test. A merely "VPN up" badge is NOT success: the server must
  /// answer through the tunnel. App-pool attempts stop after 30
  /// configs in one tap; user-pasted configs are all tried. On any
  /// failure the Psiphon local proxy keeps working and the error is
  /// shown, never a fake "Psiphon+V2ray" badge.
  Future<bool> startPsiphonV2ray() async {
    final token = _connectToken;
    final gen = ++_comboGen;
    // A disconnect/superseding connect must never leave the
    // busy flag stuck (Home would spin forever over a live
    // Psiphon proxy): every token-mismatch exit clears it,
    // but only if this run still owns it.
    bool abort() {
      if (gen == _comboGen) {
        psiComboBusy = false;
        notifyListeners();
      }
      return false;
    }

    psiComboBusy = true;
    psiComboActive = false;
    psiphonVpnError = '';
    notifyListeners();
    final socks = psiphon.state.socksPort;
    if (psiphon.state.phase != PsiphonPhase.connected ||
        socks == null ||
        socks <= 0) {
      psiComboBusy = false;
      psiphonVpnError = 'Psiphon is not connected yet';
      notifyListeners();
      return false;
    }
    if (psiComboUseApp && buildBundles().isEmpty) {
      psiComboBusy = false;
      psiphonVpnError = t('psi_combo_nopool');
      log('Psiphon+V2ray: provider pool is empty, nothing to try');
      notifyListeners();
      return false;
    }
    final raw = _comboCandidates();
    if (raw.isEmpty) {
      psiComboBusy = false;
      psiphonVpnError = t('psi_combo_need');
      log('Psiphon+V2ray: no configs to try');
      notifyListeners();
      return false;
    }
    // v48: parse + chain FIRST, so configs the plugin cannot parse or
    // that have no chainable outbound never eat one of the 30 slots of
    // a tap. Previously the cap cut the raw list, so a tap could spend
    // all 30 tries on unusable configs and report failure without ever
    // reaching a workable one. User-pasted configs are all tried.
    final tried = <({String remark, String cfg})>[];
    var skippedParse = 0, skippedChain = 0;
    for (final link in raw) {
      if (psiComboUseApp && tried.length >= 30) break;
      final parsed = core.parse(link);
      if (parsed == null) {
        skippedParse++;
        continue;
      }
      final cfg = _chainThroughPsiphon(parsed.config, socks);
      if (cfg == null) {
        skippedChain++;
        continue;
      }
      tried.add((remark: parsed.remark, cfg: cfg));
    }
    if (skippedParse > 0 || skippedChain > 0) {
      log(
        'Psiphon+V2ray: skipped $skippedParse unparseable and $skippedChain unchainable configs',
      );
    }
    if (tried.isEmpty) {
      psiComboBusy = false;
      psiphonVpnError = t('psi_combo_fail');
      log(
        'Psiphon+V2ray: no config could be chained through Psiphon (Psiphon local proxy still works)',
      );
      notifyListeners();
      return false;
    }
    if (psiComboUseApp && tried.length >= 30) {
      log(
        'Psiphon+V2ray: trying 30 chainable configs this tap, the rest wait for the next tap',
      );
    }
    final blocked = <String>{
      'com.v2rayag.v2rayag',
      ...bypass.split(RegExp(r'[\s,]+')).where((x) => x.contains('.')),
    };
    for (final c in tried) {
      if (token != _connectToken) return abort();
      try {
        engine.proxyOnly = false;
        await core.start(
          'Psiphon+V2ray',
          tuneConfig(
            c.cfg,
            ipv6: useIpv6,
            iranDirect: iranDirect,
            dnsMode: dnsMode,
            blockQuic: blockQuic,
            logLevel: coreLogLevel,
            echConfig: echConfig,
            cipherSuites: cipherSuites,
            blockAds: extra.blockAds,
            blockMalicious: extra.blockMalicious,
            geoExtReady: extra.geoReady,
            customDns: extra.customDns,
            mux: extra.muxEnabled,
          ),
          blockedApps: blocked.toList(),
          proxyOnly: false,
        );
      } catch (e) {
        log('Psiphon+V2ray: core start failed for ${c.remark}: $e');
        continue;
      }
      var ok = false;
      for (var i = 0; i < 60; i++) {
        if (token != _connectToken) return abort();
        if (await Native.vpnActive() == true &&
            psiphon.state.phase == PsiphonPhase.connected) {
          ok = true;
          break;
        }
        await Future.delayed(const Duration(milliseconds: 500));
      }
      if (!ok) {
        log(
          'Psiphon+V2ray: ${c.remark}: VPN did not come up, trying the next one',
        );
        try {
          await core.stop();
        } catch (_) {}
        continue;
      }
      // VPN up is not proof: the server must answer through the tunnel.
      // v48: prove it the way the normal engine does: a real request
      // through the core's own local proxy FIRST (it travels the
      // chained route: core -> Psiphon -> server), the plugin's delay
      // test only as a fallback. The delay test alone rejects chained
      // configs whose servers are only reachable through Psiphon,
      // because it can measure the server directly instead.
      var proved = false;
      final proxyPing = await _comboProxyPing(c.cfg);
      if (proxyPing > 0) {
        proved = true;
        log(
          'Psiphon+V2ray: ${c.remark} carried traffic through its local proxy (${proxyPing} ms)',
        );
      } else {
        try {
          final d = await core.connectedDelay().timeout(
            const Duration(seconds: 15),
          );
          proved = d >= 0;
        } catch (_) {
          proved = false;
        }
      }
      if (token != _connectToken) return abort();
      if (proved) {
        psiComboBusy = false;
        psiComboActive = true;
        log('Psiphon+V2ray CONNECTED via ${c.remark}');
        notifyListeners();
        _syncPsiSession();
        return true;
      }
      try {
        await core.stop();
      } catch (_) {}
      log(
        'Psiphon+V2ray: ${c.remark} did not carry traffic, trying the next one',
      );
    }
    psiComboBusy = false;
    psiphonVpnError = t('psi_combo_fail');
    log('Psiphon+V2ray: no config connected (Psiphon local proxy still works)');
    notifyListeners();
    return false;
  }

  // ---------------------------------------------------------------
  // Extra features: CDN export bases, free configs, WARP/MASQUE
  // entries, YouTube split, geo assets, anti-censorship refresh,
  // LAN relay. Every method reports what really happened; counts
  // in the return values are what the UI shows.
  // ---------------------------------------------------------------

  Future<void> _startLanRelay() async {
    final socks = psiphon.state.socksPort ?? extra.psiSocksPort;
    final http = psiphon.state.httpPort ?? extra.psiHttpPort;
    final eps = await lanRelay.start(socksPort: socks, httpPort: http);
    if (eps.isEmpty) {
      log(
        'Allow LAN: no LAN interface could be bound; '
        'proxies stay on this phone only',
      );
    } else {
      log(
        'Allow LAN: Psiphon proxies reachable on ${eps.join(', ')} '
        '(no password: anyone on this network can use them)',
      );
    }
    notifyListeners();
  }

  /// Applies the Allow LAN toggle immediately when Psiphon is
  /// already connected; otherwise it takes effect on connect.
  Future<void> syncLanRelay() async {
    if (extra.psiAllowLan && psiphon.state.phase == PsiphonPhase.connected) {
      await _startLanRelay();
    } else if (!extra.psiAllowLan) {
      await lanRelay.stop();
      notifyListeners();
    }
  }

  /// Adds generated links to the personal list, deduplicated.
  /// Returns how many were actually new.
  int addGeneratedLinks(List<String> links) {
    final seen = myLinks.toSet();
    var added = 0;
    for (final l in links) {
      if (l.trim().isNotEmpty && seen.add(l)) {
        myLinks.add(l);
        added++;
      }
    }
    if (added > 0) save();
    return added;
  }

  /// Base configs for the CDN fronting export: built-in provider
  /// configs (CDN-type first, then TLS) or the personal list,
  /// per the built-in toggle.
  List<String> cdnBaseLinks() {
    if (!extra.useBuiltinConfigs) return [...personalLinks];
    final all = buildBundles().expand((b) => b.links).toList();
    final cdn = all.where(isCdnLink).toList();
    final tls = all.where((l) => isTlsLink(l) && !isCdnLink(l)).toList();
    // Best measured ping first within each group.
    int rank(String l) {
      final p = pings[l] ?? -1;
      return p > 0 ? p : 1 << 30;
    }

    cdn.sort((a, b) => rank(a).compareTo(rank(b)));
    tls.sort((a, b) => rank(a).compareTo(rank(b)));
    return [...cdn, ...tls];
  }

  /// Get Free Config: refreshes the existing providers (never a
  /// new source) and returns their configs, best ping first,
  /// capped so one tap cannot flood the personal list.
  Future<List<String>> getFreeConfigs({int cap = 100}) async {
    // Enabled providers only: the Fast host's once-ever refresh
    // rule (v1.0.3) is not this button's to break; its cached
    // configs are still included below.
    await refreshEnabledProviders(force: true);
    final seen = <String>{};
    final all = <String>[];
    for (final b in buildBundles()) {
      for (final l in b.links) {
        if (seen.add(l)) all.add(l);
      }
    }
    int rank(String l) {
      final p = pings[l] ?? -1;
      return p > 0 ? p : 1 << 30;
    }

    all.sort((a, b) => rank(a).compareTo(rank(b)));
    log(
      'Get Free Config: ${all.length} configs from '
      '${buildBundles().length} providers',
    );
    return all.take(cap).toList();
  }

  String _jsonEntry(String cfgJson) =>
      'json:${base64Url.encode(utf8.encode(cfgJson))}';

  /// Adds WARP (WireGuard) and MASQUE config entries to the
  /// personal list, registering identities first when missing.
  /// Entries carry the private key, like every WARP config; the
  /// UI warns before adding. Returns new entries added.
  Future<int> addWarpMasqueEntries() async {
    if (masqueAccount == null) {
      masqueAccount = await registerMasque(log: log);
    }
    if (warpAccount == null) {
      warpAccount = await registerWarp(log: log);
    }
    save();
    final options = extra.warpOptions();
    final wg = effectiveWarpAccount;
    final entries = <String>[
      if (wg != null) _jsonEntry(warpConfigJson(wg, options: options)),
      if (masqueAccount != null)
        _jsonEntry(masqueConfigJson(masqueAccount!, options: options)),
      if (masqueAccount != null)
        _jsonEntry(
          // H3 belongs on the registered endpoint (.1), not
          // the H2 edge .2 whose certificate differs.
          masqueConfigJson(
            masqueAccount!,
            address: masqueAccount!.endpoint.isEmpty
                ? '162.159.198.1'
                : warpEndpointHost(masqueAccount!.endpoint),
            h3: true,
            options: options,
          ),
        ),
    ];
    final added = addGeneratedLinks(entries);
    log(
      'WARP/MASQUE entries: $added new of ${entries.length} '
      '(WARP ${wg != null ? 'ok' : 'registration failed'}, '
      'MASQUE ${masqueAccount != null ? 'ok' : 'registration failed'})',
    );
    return added;
  }

  /// YouTube split config: best available base config with
  /// YouTube domains routed through it and everything else
  /// direct. False when no base config exists (nothing added).
  bool addYoutubeEntry() {
    final candidates = <String>[
      ...personalLinks,
      ...buildBundles().expand((b) => b.links),
    ];
    int rank(String l) {
      final p = pings[l] ?? -1;
      return p > 0 ? p : 1 << 30;
    }

    candidates.sort((a, b) => rank(a).compareTo(rank(b)));
    for (final l in candidates.take(40)) {
      final cfg = l.startsWith('json:')
          ? decodeJsonLink(l)
          : core.parse(l)?.config;
      if (cfg == null) continue;
      final yt = buildYoutubeConfig(cfg);
      if (yt == null) continue;
      final added = addGeneratedLinks([_jsonEntry(yt)]);
      log(
        'YouTube config: ${added > 0 ? 'added' : 'already in list'} '
        '(YouTube via proxy, everything else direct)',
      );
      return true;
    }
    log(
      'YouTube config: no base config available; '
      'refresh providers or add a config first',
    );
    return false;
  }

  /// Real WARP endpoint proof for the IP scanner: sequential core
  /// delay tests through a WARP config per candidate endpoint.
  /// A candidate counts only when traffic really passed.
  Future<int> warpDelayForIp(String ip) async {
    if (warpAccount == null) {
      warpAccount = await registerWarp(log: log);
      save();
    }
    if (warpAccount == null) return -1;
    final cfg = warpConfigJson(warpAccount!, endpoint: '$ip:2408');
    return core.delay(
      cfg,
      testUrl,
      const Duration(seconds: 8),
      samples: 1,
      forceUrl: true,
    );
  }

  Directory get _filesDir => _file.parent;

  /// Geo asset files update. The bundled geoip/geosite assets are
  /// re-copied by the core plugin on every start, so downloaded
  /// files use extra names (geosite-extra.dat / geoip-extra.dat)
  /// in the same resource directory and are referenced by Xray
  /// `ext:` rules. A file is only accepted after its categories
  /// parse and the needed ones verify present; a failed download
  /// keeps the previous files and status.
  Future<bool> updateGeoAssets() async {
    if (geoBusy) return false;
    geoBusy = true;
    geoStatus = 'downloading';
    notifyListeners();
    const sources = {
      'geosite-extra.dat': 'https://raw.githubusercontent.com/Chocolate4U/Iran-v2ray-rules/release/geosite.dat',
      'geoip-extra.dat': 'https://raw.githubusercontent.com/Chocolate4U/Iran-v2ray-rules/release/geoip.dat',
    };
    try {
      final parsed = <String, Map<String, int>>{};
      final bodies = <String, List<int>>{};
      for (final e in sources.entries) {
        geoStatus = 'downloading ${e.key}';
        notifyListeners();
        final body = await _downloadBytes(e.value);
        if (body == null || body.length < 10000) {
          throw StateError('${e.key}: download failed or too small');
        }
        parsed[e.key] = parseGeoCounts(Uint8List.fromList(body));
        bodies[e.key] = body;
      }
      final site = parsed['geosite-extra.dat']!;
      for (final cat in ['category-ads-all', 'malware', 'phishing']) {
        if ((site[cat] ?? 0) == 0) {
          throw StateError('geosite file has no $cat category');
        }
      }
      // Write only after both files verified: tmp + rename, so a
      // crash mid-write never leaves a half file the core loads.
      for (final e in bodies.entries) {
        final tmp = File('${_filesDir.path}/${e.key}.tmp');
        await tmp.writeAsBytes(e.value, flush: true);
        await tmp.rename('${_filesDir.path}/${e.key}');
      }
      extra.geoCounts = {
        'category-ads-all': site['category-ads-all'] ?? 0,
        'malware': site['malware'] ?? 0,
        'phishing': site['phishing'] ?? 0,
        'cryptominers': site['cryptominers'] ?? 0,
        'geoip-ir': parsed['geoip-extra.dat']!['ir'] ?? 0,
        'geoip-categories': parsed['geoip-extra.dat']!.length,
        'geosite-categories': site.length,
      };
      extra.geoUpdatedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      geoStatus = 'updated';
      log(
        'Geo assets updated: ads ${extra.geoCounts['category-ads-all']}, '
        'malware ${extra.geoCounts['malware']}, '
        'phishing ${extra.geoCounts['phishing']} domains',
      );
      save();
      return true;
    } catch (e) {
      geoStatus = 'failed: $e';
      log('Geo asset update failed, previous files kept: $e');
      return false;
    } finally {
      geoBusy = false;
      notifyListeners();
    }
  }

  Future<List<int>?> _downloadBytes(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await c.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', 'Mozilla/5.0');
      final r = await req.close().timeout(const Duration(seconds: 60));
      if (r.statusCode != 200) return null;
      final out = <int>[];
      await for (final chunk in r) {
        out.addAll(chunk);
        if (out.length > 64 * 1024 * 1024) return null;
      }
      return out;
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  /// Update anti-censorship parameters. What can really be
  /// refreshed from the app: provider configs, CDN range lists
  /// (Cloudflare/Fastly/Akamai), the Bunny edge list count, and
  /// the geo asset files. Psiphon's own tactics/parameters are
  /// fetched by its tunnel core from its servers on every
  /// connect; no app API can force that, and the status text
  /// says so instead of claiming a refresh that did not happen.
  Future<String> updateAntiCensorship() async {
    if (antiBusy) return antiStatus;
    antiBusy = true;
    final parts = <String>[];
    try {
      antiStatus = 'providers';
      notifyListeners();
      await refreshEnabledProviders(force: true);
      final n = buildBundles().fold(0, (a, b) => a + b.links.length);
      parts.add('providers: $n configs');
      for (final cdn in ['Cloudflare', 'Fastly', 'Akamai']) {
        antiStatus = '$cdn ranges';
        notifyListeners();
        final r = cdn == 'Akamai'
            ? await fetchAkamaiRanges()
            : await fetchLiveRanges(cdn);
        if (r != null && r.isNotEmpty) {
          liveRanges[cdn] = r;
          rangesStamp[cdn] =
              'updated ${DateTime.now().toString().split(' ').first}';
          parts.add('$cdn ranges: ${r.length}');
        } else {
          parts.add('$cdn ranges: download failed, built-in kept');
        }
      }
      antiStatus = 'Bunny edge list';
      notifyListeners();
      final bunny = await fetchBunnyEdgeIps();
      parts.add(
        bunny != null
            ? 'Bunny edge list: ${bunny.length} IPs reachable'
            : 'Bunny edge list: download failed',
      );
      antiStatus = 'geo assets';
      notifyListeners();
      final geoOk = await updateGeoAssets();
      parts.add(
        geoOk ? 'geo assets: updated' : 'geo assets: failed, previous kept',
      );
      parts.add(
        'Psiphon parameters: fetched by its tunnel core '
        'on connect (no app-side refresh exists)',
      );
      antiStatus = parts.join('\n');
      log('Anti-censorship update: ${parts.join(' · ')}');
      return antiStatus;
    } finally {
      antiBusy = false;
      notifyListeners();
    }
  }

  void _syncInproxy() {
    psiphon.inproxyEnabled = psiInproxy;
    psiphon.inproxyMaxClients = psiInproxyMaxClients;
    psiphon.inproxyLimitMbps = psiInproxyMbps;
  }

  /// Applies inproxy settings from the setup page and persists.
  void setInproxy({
    required bool enabled,
    required int maxClients,
    required int mbps,
  }) {
    psiInproxy = enabled;
    psiInproxyMaxClients = maxClients.clamp(1, 50);
    psiInproxyMbps = mbps.clamp(1, 20);
    _syncInproxy();
    save();
  }

  void stopWild() {
    userStopped = true;
    save();
    _wildCancel = true;
    _connectToken++;
    // Release the run flag at once (generation bump makes the
    // old run's finally a no-op): stop-then-connect must not
    // be refused as "Wild already running" while the old
    // sweep is still unwinding its current attempt.
    _wildGen++;
    wildRunning = false;
    _connectGen++;
    _connecting = false;
    wildStatus = 'stopping';
    notifyListeners();
    unawaited(psiphon.disconnect());
  }

  /// Wild mode: systematic protocol-family x region sweep over
  /// the existing Psiphon engine. Each attempt forces one family
  /// and one egress region, gets a bounded window, and only the
  /// engine's real-traffic proof counts as success. The winning
  /// combination is remembered and tried first next time. The
  /// user's psiMode layer (VPN/proxy/combo) is applied on top of
  /// the winning tunnel, exactly like a normal Psiphon connect.
  Future<bool> connectWild({
    Duration attemptTimeout = const Duration(seconds: 60),
  }) async {
    if (wildRunning) return false;
    if (engine.testingReal || testing) {
      log('Wild: wait for the real test to finish first');
      return false;
    }
    final gen = ++_wildGen;
    wildRunning = true;
    _wildCancel = false;
    wildResults = [];
    mode = 'psiphon';
    single = null;
    psiphonAttempts++;
    save();
    final token = ++_connectToken;
    bool cancelled() =>
        gen != _wildGen || _wildCancel || token != _connectToken;
    try {
      if (engine.state.phase != Phase.idle &&
          engine.state.phase != Phase.failed) {
        await engine.disconnect();
      }
      psiphonVpnActive = false;
      psiComboActive = false;
      psiComboBusy = false;
      psiphonVpnError = '';
      if (psiMode != 'proxy' && !await core.requestPermission()) {
        psiphonVpnError = 'VPN permission was not granted';
        wildStatus = 'failed';
        log('Wild: VPN permission not granted, not connecting');
        return false;
      }
      final plan = wildPlan(
        userRegion: psiCountry,
        lastWinFamily: psiWildFamily,
        lastWinRegion: psiWildRegion,
        // VPN/combo layer on top kills meek: don't sweep it.
        meekAllowed: psiMode == 'proxy',
      );
      if (psiCountry.isNotEmpty) {
        log('Wild: country pin $psiCountry honoured for every attempt');
      }
      log(
        'Wild: sweeping ${plan.length} protocol/region combinations, '
        '${attemptTimeout.inSeconds}s each, first real traffic wins',
      );
      psiphon.autoRetryEnabled = false;
      for (var i = 0; i < plan.length; i++) {
        if (cancelled()) break;
        final a = plan[i];
        final regionLabel = a.region.isEmpty ? 'all regions' : a.region;
        wildStatus = '${i + 1}/${plan.length} ${a.family.id} · $regionLabel';
        notifyListeners();
        log('Wild ${i + 1}/${plan.length}: ${a.family.id} via $regionLabel');
        if (psiphon.state.phase != PsiphonPhase.idle) {
          await psiphon.disconnect();
        }
        if (cancelled()) break;
        final sw = Stopwatch()..start();
        if (!await _configurePsiphon(
          protocols: a.family.protocols,
          region: a.region,
          exactRegion: true,
        )) {
          // Configure failure is a bridge failure, not this
          // combination's verdict: stop the sweep and surface
          // it instead of burning every attempt on it.
          wildStatus = 'failed';
          return false;
        }
        if (cancelled()) break;
        await psiphon.connect();
        var settled = false;
        while (!cancelled() && sw.elapsed < attemptTimeout) {
          final ph = psiphon.state.phase;
          if (ph == PsiphonPhase.connected) {
            settled = true;
            break;
          }
          if (ph == PsiphonPhase.failed || ph == PsiphonPhase.needsConfig)
            break;
          await Future.delayed(const Duration(seconds: 1));
        }
        if (cancelled()) break;
        if (settled && psiphon.state.phase == PsiphonPhase.connected) {
          wildResults = [
            ...wildResults,
            WildResult(
              familyId: a.family.id,
              region: a.region,
              ok: true,
              ms: sw.elapsedMilliseconds,
              note: psiphon.state.pingMs == null
                  ? ''
                  : 'ping ${psiphon.state.pingMs} ms',
            ),
          ];
          psiWildFamily = a.family.id;
          psiWildRegion = a.region;
          wildStatus = 'connected ${a.family.id} · $regionLabel';
          save();
          log(
            'Wild CONNECTED: ${a.family.id} via $regionLabel '
            'in ${sw.elapsed.inSeconds}s (attempt ${i + 1}/${plan.length})',
          );
          if (psiMode != 'proxy') await _applyPsiphonLayer();
          return true;
        }
        final timedOut =
            sw.elapsed >= attemptTimeout &&
            psiphon.state.phase == PsiphonPhase.connecting;
        wildResults = [
          ...wildResults,
          WildResult(
            familyId: a.family.id,
            region: a.region,
            ok: false,
            ms: sw.elapsedMilliseconds,
            note: timedOut ? 'timeout' : psiphon.state.message,
          ),
        ];
        notifyListeners();
        log(
          'Wild: ${a.family.id} via $regionLabel '
          '${timedOut ? 'timed out' : 'failed'}, next combination',
        );
        await psiphon.disconnect();
      }
      if (cancelled()) {
        wildStatus = 'stopped';
        log('Wild: stopped by user after ${wildResults.length} attempts');
      } else {
        wildStatus = 'failed';
        psiphonVpnError =
            'Wild: no protocol/region combination carried traffic';
        log('Wild: all ${plan.length} combinations failed on this network');
      }
      return false;
    } catch (e) {
      if (gen == _wildGen) {
        wildStatus = 'failed';
        psiphonVpnError = 'Wild failed: $e';
      }
      log('Wild: sweep failed: $e');
      return false;
    } finally {
      // Generation-owned cleanup: a superseded sweep must not
      // re-enable auto-retry or clear the flag under its
      // replacement.
      if (gen == _wildGen) {
        psiphon.autoRetryEnabled = true;
        wildRunning = false;
        notifyListeners();
      }
    }
  }

  /// Current routing settings as a shareable profile.
  RoutingProfile get routingProfile => RoutingProfile(
    iranDirect: iranDirect,
    dnsMode: dnsMode,
    blockQuic: blockQuic,
    useIpv6: useIpv6,
    appMode: appMode,
    appSet: appSet.toList()..sort(),
    bypass: bypass
        .split(RegExp(r'[\s,]+'))
        .where((x) => x.contains('.'))
        .toList(),
    customDns: extra.customDns,
  );

  /// Applies an imported routing profile. Takes effect on the
  /// next connect, like every routing setting in this app.
  void applyRoutingProfile(RoutingProfile p) {
    iranDirect = p.iranDirect;
    dnsMode = p.dnsMode;
    if (p.customDns.isNotEmpty) extra.customDns = p.customDns;
    blockQuic = p.blockQuic;
    useIpv6 = p.useIpv6;
    appMode = p.appMode;
    appSet = p.appSet.toSet();
    bypass = p.bypass.join(' ');
    save();
    log(
      'Routing profile applied${p.name.isEmpty ? '' : ': ${p.name}'} '
      '(iranDirect=$iranDirect dns=$dnsMode quicBlock=$blockQuic '
      'ipv6=$useIpv6 apps=$appMode/${appSet.length})',
    );
  }

  /// Smart group: real-delay test what is stale, rank by the
  /// measured results, connect the fastest, fall over to the
  /// next candidates when a connect fails. Returns true only
  /// when the engine ends connected.
  Future<bool> connectSmartGroup(
    List<String> links, {
    String label = '',
  }) async {
    if (smartGroupBusy || links.isEmpty) return false;
    final gen = ++_smartGen;
    smartGroupBusy = true;
    smartGroupStatus = 'testing';
    notifyListeners();
    try {
      if (engine.state.phase == Phase.connected ||
          psiphon.state.phase == PsiphonPhase.connected) {
        await disconnectAll();
      }
      // Captured after our own disconnect-first: only a LATER
      // user disconnect aborts the group.
      final token = _connectToken;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final need = smartNeedsTest(
        links,
        pings: pings,
        pingAt: pingAt,
        trafficFailed: trafficFailed,
        nowSeconds: now,
      );
      if (need.isNotEmpty) {
        smartGroupStatus = 'testing ${need.length}';
        notifyListeners();
        log(
          'Smart group${label.isEmpty ? '' : ' $label'}: '
          'real-delay testing ${need.length} of ${links.length} configs',
        );
        await testPings(need);
        if (token != _connectToken) {
          smartGroupStatus = 'stopped';
          return false; // user disconnected during the test
        }
      }
      final ranked = rankSmartGroup(
        links,
        pings: pings,
        pingAt: pingAt,
        speeds: configSpeeds,
        trafficFailed: trafficFailed,
        nowSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      final candidates = smartCandidates(ranked);
      if (candidates.isEmpty) {
        smartGroupStatus = 'all-dead';
        log('Smart group: every config in the group is proven dead');
        return false;
      }
      for (var i = 0; i < candidates.length; i++) {
        if (token != _connectToken) {
          smartGroupStatus = 'stopped';
          return false;
        }
        smartGroupStatus = 'connecting ${i + 1}/${candidates.length}';
        notifyListeners();
        final r = ranked.firstWhere((x) => x.link == candidates[i]);
        log(
          'Smart group: trying #${i + 1} '
          '(${r.pingMs > 0 ? '${r.pingMs} ms' : 'untested'})',
        );
        await connectLink(candidates[i], viaTab: kTabTools);
        if (engine.state.phase == Phase.connected) {
          smartGroupStatus = 'connected';
          log('Smart group CONNECTED via candidate #${i + 1}');
          return true;
        }
        if (engine.state.phase == Phase.idle) {
          smartGroupStatus = 'stopped';
          return false; // user cancelled
        }
      }
      smartGroupStatus = 'failed';
      log(
        'Smart group: top ${candidates.length} candidates all failed to connect',
      );
      return false;
    } catch (e) {
      if (gen == _smartGen) smartGroupStatus = 'failed';
      log('Smart group failed: $e');
      return false;
    } finally {
      if (gen == _smartGen) {
        smartGroupBusy = false;
        notifyListeners();
      }
    }
  }

  /// Psiphon fallback (Auto/Smart) connected: Home must show
  /// the live tunnel, not the providers' failure. Mode moves
  /// to Psiphon (Home renders the Psiphon view from mode) and
  /// the engine's failed phase is cleared; the Psiphon phase
  /// itself is already connected.
  void _psiphonFallbackConnected(String fromMode) {
    mode = 'psiphon';
    engine.clearFailure();
    save();
    log(
      '$fromMode: connected via Psiphon fallback; '
      'Home now shows Psiphon mode',
    );
    notifyListeners();
  }

  /// Auto-connect on open: last mode/server, only when idle.
  bool maybeAutoConnect() {
    if (!autoConnect || userStopped) return false;
    if (engine.state.phase != Phase.idle &&
        engine.state.phase != Phase.failed) {
      return false;
    }
    if (psiphon.state.phase != PsiphonPhase.idle) return false;
    log('Auto-connect on open: $mode');
    unawaited(connect());
    return true;
  }

  Future<void> connect() async {
    userStopped = false;
    if (_connecting) {
      log('Connect already in progress; ignoring the extra tap');
      return;
    }
    final gen = ++_connectGen;
    _connecting = true;
    try {
      await _connect();
    } catch (e) {
      // A connect must never die as an unhandled async error
      // with the UI stuck on CONNECTING: surface it on the
      // surface the user is looking at.
      log('Connect failed: $e');
      if (mode == 'psiphon') {
        psiphonVpnError = 'Connect failed: $e';
      } else if (engine.state.phase != Phase.connected &&
          psiphon.state.phase != PsiphonPhase.connected) {
        engine.failWith('Connect failed: $e');
      }
      notifyListeners();
    } finally {
      if (gen == _connectGen) {
        _connecting = false;
        notifyListeners();
      }
    }
  }

  Future<void> _connect() async {
    final token0 = _connectToken;
    if (wildRunning) {
      log('Wild sweep already running; stop it before connecting');
      return;
    }
    // A real test is using the core right now; starting a connect on
    // top of it would corrupt both. The test is short per config, and
    // the log tells the user to wait for it.
    if (engine.testingReal || testing) {
      // One tap connects: cancel the test and continue this
      // same connect once it winds down (never refuse the tap).
      cancelPingTest();
      engine.cancelRealTest();
      log('Real test cancelled by connect tap; connecting now');
      engine.announce(t('connecting'));
      for (var i = 0; i < 60 && (testing || engine.testingReal); i++) {
        await Future.delayed(const Duration(milliseconds: 100));
        if (token0 != _connectToken) return;
      }
    }
    // Leaving Psiphon VPN/combo mode for another mode: the plugin core
    // running the Psiphon layer config must stop first, or the next
    // start is refused ("active session was preserved").
    // engine.disconnect() stops the core.
    if (psiphonVpnActive || psiComboActive || psiComboBusy) {
      await engine.disconnect();
      psiphonVpnActive = false;
      psiComboActive = false;
      psiComboBusy = false;
      psiphonVpnError = '';
    }
    if (mode == 'psiphon' && extra.psiWild && !wildRunning) {
      // وحشی toggle: a Psiphon connect runs the family x region
      // sweep instead of one attempt. connectWild owns the mode,
      // permission and layer steps from here.
      log('Psiphon: Wild (وحشی) is on, sweeping protocol families');
      await connectWild();
      return;
    }
    if (mode == 'psiphon') {
      psiphonAttempts++;
      save();
      if (engine.state.phase != Phase.idle &&
          engine.state.phase != Phase.failed)
        await engine.disconnect();
      psiphonVpnActive = false;
      psiComboActive = false;
      psiComboBusy = false;
      psiphonVpnError = '';
      // v46: VPN-capable modes need the system VPN permission BEFORE
      // the tunnel starts. Asking after connect breaks the connection:
      // the tunnel comes up, the dialog appears, and the grant tears
      // it down. So permission first, tunnel second.
      if (psiMode != 'proxy' && !await core.requestPermission()) {
        psiphonVpnError = 'VPN permission was not granted';
        log('Psiphon: VPN permission not granted, not connecting');
        notifyListeners();
        return;
      }
      final upstream = _upstreamProxy();
      if (psiMode == 'proxy' && psiProxyCustom && upstream.isEmpty) {
        log('Psiphon: custom proxy IP/port invalid, using the local proxy');
      }
      // v10.1.2: one store-level retry for a first attempt that
      // fails without ever connecting. The engine already spends
      // its own 3 re-dials inside one connect(); when those are
      // spent and the phase still settles failed, a fresh
      // connect() (which resets the engine budget) usually lands
      // where the user previously had to tap connect a second
      // time by hand. Never after a manual disconnect (token
      // guard), never once connected.
      for (var attempt = 0; attempt < 2; attempt++) {
        if (token0 != _connectToken) return;
        if (!await _configurePsiphon(protocols: _psiProtocols())) return;
        if (token0 != _connectToken) return;
        await psiphon.connect();
        if (psiMode == 'proxy') return;
        // Wait for the tunnel itself (no artificial timeout: Psiphon can
        // take minutes on a filtered network), then layer VPN/combo on top.
        final token = token0;
        while (token == _connectToken &&
            psiphon.state.phase == PsiphonPhase.connecting) {
          await Future.delayed(const Duration(seconds: 1));
        }
        if (token != _connectToken) return;
        if (psiphon.state.phase == PsiphonPhase.connected) {
          await _applyPsiphonLayer();
          return;
        }
        if (attempt == 0) {
          log(
            'Psiphon: first attempt failed, retrying automatically (store-level 2/2)',
          );
        }
      }
      return;
    }
    if (psiphon.state.phase != PsiphonPhase.idle) await psiphon.disconnect();
    if (mode == 'warp' || _warpChainWanted) {
      engine.announce(t('connecting'));
      if (!await _ensureWarpIdentities()) {
        if (mode == 'warp') {
          engine.failWith(
            'WARP registration failed. The registration service may be filtered on this network; try again or use another mode.',
          );
          return;
        }
        log(
          'WARP: no identity available for chaining; '
          'connecting the config without WARP',
        );
      }
      if (mode == 'warp') await _buildWarpCandidates();
    }
    await _prepare();
    if (token0 != _connectToken) return;
    log('Mode: $mode');
    if (mode == 'smart') {
      // Smart Connect: providers first, then CDN fronting, then Psiphon,
      // automatically, without the user switching modes. Each step only
      // counts as success if real traffic passes, exactly like the
      // individual modes do. A step is only entered when the previous
      // step genuinely FAILED (phase failed); a user disconnect leaves
      // the engine idle and must stop the chain here, never jump to
      // CDN or Psiphon on its own. The token below is the second guard
      // for disconnects that happen while a refresh is still running.
      final token = _connectToken;
      engine.announce(t('connecting'));
      log(
        'Smart Connect order: ${providerOrder.where((id) => providerEnabled[id] == true).map(providerById).map((p) => p.name).join(' → ')} (prewarm winner first, up to 3 configs each)',
      );
      final bundles = buildBundles();
      // v10.1.12: cap raised 5 → 12. With real-delay ranking the
      // best configs go first, but five tries still abandoned a
      // provider whose top configs failed the traffic proof for
      // transient reasons while working ones sat untried.
      await engine.connectOrdered(
        bundles,
        maxTriesPerBundle: 5,
        fastAuto: true,
        refetch: () async {
          // v34: a connect never refreshes providers. The refetch callback only
          // rebuilds bundles from the cache (e.g. after a mid-session recovery),
          // so Smart Connect can no longer hammer provider hosts or stall on
          // their update limits. Fresh data arrives at app start (after the
          // 12h/24h interval) or when the user taps Update manually.
          return buildBundles();
        },
      );
      if (engine.state.phase == Phase.connected) {
        return;
      }
      if (token != _connectToken || engine.state.phase != Phase.failed) {
        mode = 'smart';
        return;
      }
      log('Smart Connect: providers failed, trying CDN');
      mode = 'cdn';
      await _prepare();
      await engine.connect();
      mode = 'smart';
      if (engine.state.phase == Phase.connected) {
        return;
      }
      if (token != _connectToken || engine.state.phase != Phase.failed) {
        return;
      }
      log('Smart Connect: CDN failed, trying Psiphon');
      if (psiMode != 'proxy' && !await core.requestPermission()) {
        engine.failWith('Smart Connect: VPN permission was not granted.');
        return;
      }
      psiphonAttempts++;
      save();
      if (!await _configurePsiphon(protocols: _psiProtocols())) {
        engine.failWith(
          'Smart Connect: providers and CDN failed, Psiphon configure failed. Tap again to retry.',
        );
        return;
      }
      if (token != _connectToken) return;
      await psiphon.connect();
      // Psiphon starts event-driven and keeps trying on its own: wait
      // for it to settle instead of inventing a timeout that would cut
      // a slow tunnel off. Only when Psiphon itself reports failure do
      // we report the final error: no mode connected.
      while (token == _connectToken &&
          psiphon.state.phase == PsiphonPhase.connecting) {
        await Future.delayed(const Duration(seconds: 1));
      }
      if (token != _connectToken) return;
      if (psiphon.state.phase == PsiphonPhase.connected) {
        // Whole-device mode is a bonus layer on top of a connected
        // Psiphon: if it fails, Smart still counts Psiphon itself as
        // connected (local proxy), exactly like direct Psiphon mode.
        if (psiMode != 'proxy') await _applyPsiphonLayer();
        if (token == _connectToken) _psiphonFallbackConnected('Smart');
        return;
      }
      engine.failWith(
        'No mode connected: providers, CDN and Psiphon all failed. Tap again to retry from the start.',
      );
      return;
    }
    if (mode == 'auto') {
      engine.announce(t('connecting'));
      final token = _connectToken;
      final bundles = buildBundles();
      log(
        'Automatic: prewarm winner first, max 3 configs per provider, then Psiphon, then WARP',
      );
      await engine.connectOrdered(
        bundles,
        maxTriesPerBundle: 5,
        fastAuto: true,
        refetch: () async {
          return buildBundles();
        },
      );
      if (engine.state.phase == Phase.connected ||
          token != _connectToken ||
          engine.state.phase != Phase.failed)
        return;
      log('Automatic: all providers failed, trying Psiphon');
      if (psiMode != 'proxy' && !await core.requestPermission()) {
        engine.failWith('Automatic: VPN permission was not granted.');
        return;
      }
      psiphonAttempts++;
      save();
      if (!await _configurePsiphon(protocols: _psiProtocols())) {
        log('Automatic: Psiphon configure failed, trying WARP');
      } else {
        if (token != _connectToken) return;
        await psiphon.connect();
      }
      final psiDeadline = DateTime.now().add(const Duration(seconds: 60));
      while (token == _connectToken &&
          psiphon.state.phase == PsiphonPhase.connecting &&
          DateTime.now().isBefore(psiDeadline)) {
        await Future.delayed(const Duration(seconds: 1));
      }
      if (token != _connectToken) return;
      if (psiphon.state.phase == PsiphonPhase.connected) {
        if (psiMode != 'proxy') await _applyPsiphonLayer();
        if (token == _connectToken) _psiphonFallbackConnected('Automatic');
        return;
      }
      if (psiphon.state.phase == PsiphonPhase.connecting) {
        log('Automatic: Psiphon too slow (60s), moving to WARP');
        await psiphon.disconnect();
      }
      log('Automatic: Psiphon failed, trying WARP');
      if (!await _ensureWarpIdentities()) {
        engine.failWith(
          'Automatic failed: providers, Psiphon and WARP all failed. Tap again to retry.',
        );
        return;
      }
      if (token != _connectToken) return;
      mode = 'warp';
      await _buildWarpCandidates();
      await _connectWarpRounds(token, maxRounds: 2);
      mode = 'auto';
      if (engine.state.phase != Phase.connected) {
        engine.failWith(
          'Automatic failed: providers, Psiphon and WARP all failed. Tap again to retry.',
        );
      }
      return;
    } else {
      final warpToken = _connectToken;
      if (mode == 'warp') {
        // Bounded rounds over disjoint candidate windows: the
        // engine's 8-attempt cap per run no longer decides
        // which transports get tried (2026-12-22 log: 8 MASQUE
        // attempts, WireGuard never reached).
        await _connectWarpRounds(warpToken, maxRounds: 4);
      } else {
        await engine.connect();
      }
      // Stage5: WARP all-candidates-failed with a saved WireGuard
      // identity: clear it, re-register exactly once, retry the
      // top window once. Never after a manual disconnect (token
      // guard), never loop. A saved internal setup is the user's
      // own keys: it is never cleared by this path.
      if (mode == 'warp' &&
          engine.state.phase == Phase.failed &&
          warpAccount != null &&
          !extra.warpOptions().hasInternal &&
          warpToken == _connectToken) {
        log(
          'WARP: all candidates failed with saved identity; clearing and re-registering once',
        );
        warpAccount = null;
        masqueAccount = null;
        lastWarpLink = '';
        save();
        final ok = await _ensureWarpIdentities();
        if (ok && warpToken == _connectToken) {
          log('WARP: fresh identity registered; retrying top candidates once');
          await _buildWarpCandidates();
          await _connectWarpRounds(warpToken, maxRounds: 2);
        } else {
          log('WARP: re-registration failed; saved identity was cleared');
          save();
        }
      }
      // A single personal config that was just tried: a good TCP/TLS
      // ping must not outlive a failed real connect. The core's
      // CONFIG_REJECTED / no-traffic failure (e.g. an expired account
      // whose server still answers) marks the config, so the list
      // shows "traffic failed" instead of a green ping, until it
      // connects successfully again.
      if (mode == 'personal' && single != null) {
        if (engine.state.phase == Phase.connected) {
          trafficFailed.remove(single);
          save();
          notifyListeners();
        } else if (engine.state.phase == Phase.failed) {
          trafficFailed.add(single!);
          save();
          notifyListeners();
        }
        // Idle/connecting here means the user cancelled: a
        // cancel is not a traffic verdict, so the config's
        // ping/verdict stays exactly as it was.
      }
    }
  }

  // ---------------------------------------------------------------
  // WARP candidates, rounds and chaining.
  //
  // The engine tries at most 8 candidates per connect run, so a
  // single run can never scan the WARP port/host space. WARP
  // connect therefore runs bounded rounds over windows of the
  // interleaved candidate list (MASQUE + WireGuard mixed from
  // the first window), after a reorder-only endpoint probe.
  // ---------------------------------------------------------------
  int _warpRound = 0;
  List<String> _warpCandidateCache = const [];

  /// Effective WireGuard identity: the saved internal setup
  /// wins over the auto-registered account when it has keys.
  WarpAccount? get effectiveWarpAccount =>
      warpInternalAccount(extra.warpOptions()) ?? warpAccount;

  bool get _warpChainWanted =>
      extra.warpMode != 'only' && mode == 'personal' && single != null;

  /// Builds (and probes/reorders) the candidate list for one
  /// WARP connect. Probe responders go first; nothing is cut.
  Future<void> _buildWarpCandidates() async {
    final options = extra.warpOptions();
    final wg = effectiveWarpAccount;
    var candidates = warpCandidateConfigs(
      wg: wg,
      masque: masqueAccount,
      options: options,
    );
    if (options.remark.trim().isNotEmpty) {
      log('WARP: internal setup "${options.remark.trim()}"');
    }
    if (wg != null && options.hasInternal) {
      log(
        'WARP: using saved internal WireGuard setup '
        '(${options.ip.isEmpty ? 'scan endpoints' : '${options.ip}:${options.port}'}, '
        'reserved ${options.reserved.join(',')}, MTU ${options.mtu})',
      );
    }
    // Endpoint probes before any VPN-up attempt: real WG
    // handshake initiations + MASQUE TLS handshakes, in
    // parallel, reorder-only.
    final alive = <String>{};
    final probes = <Future<void>>[];
    if (wg != null) {
      probes.add(
        probeWarpEndpoints(
          wg,
          warpCandidateEndpoints(wg, options: options),
          log: log,
        ).then(alive.addAll),
      );
    }
    if (masqueAccount != null) {
      probes.add(
        probeMasqueEndpoints(const [
          (host: '162.159.198.2', port: 443),
          (host: '162.159.198.2', port: 8443),
          (host: '162.159.198.2', port: 8095),
          (host: '162.159.198.2', port: 4443),
        ], log: log).then(alive.addAll),
      );
    }
    if (probes.isNotEmpty) {
      try {
        await Future.wait(probes).timeout(const Duration(seconds: 6));
      } catch (_) {
        log('WARP probe: timed out; trying candidates in scan order');
      }
    }
    candidates = promoteProbedWarpCandidates(candidates, alive);
    // A previously proven candidate still goes first overall.
    if (lastWarpLink.isNotEmpty) {
      final cfg = decodeJsonLink(lastWarpLink);
      if (cfg != null && candidates.remove(cfg)) {
        candidates.insert(0, cfg);
      }
    }
    _warpCandidateCache = candidates;
    _warpRound = 0;
    for (final line in warpIdentityDiagnostics(wg: wg, masque: masqueAccount)) {
      log(line);
    }
    // Name the whole first round: it must visibly cover
    // MASQUE H3 + H2 and several WireGuard host/ports.
    log(
      'WARP: ${candidates.length} candidates, round 1: '
      '${candidates.take(8).map(warpCandidateLabel).join(' | ')}',
    );
  }

  /// One window of candidates for the current round, as json:
  /// links for the engine. Windows are disjoint, so rounds
  /// never re-grind a failed candidate.
  List<String> _warpWindowLinks() {
    const window = 8;
    final start = _warpRound * window;
    if (start >= _warpCandidateCache.length) return const [];
    return [
      for (final cfg in _warpCandidateCache.skip(start).take(window))
        _jsonEntry(cfg),
    ];
  }

  int get _warpRoundsTotal => (_warpCandidateCache.length + 7) ~/ 8;

  /// Bounded WARP connect: up to [maxRounds] windows of 8
  /// traffic-proven attempts. Stops on connect, on user
  /// disconnect (token), or when windows run out.
  Future<void> _connectWarpRounds(int token, {int maxRounds = 4}) async {
    if (_warpCandidateCache.isEmpty) await _buildWarpCandidates();
    final rounds = maxRounds.clamp(
      1,
      _warpRoundsTotal == 0 ? 1 : _warpRoundsTotal,
    );
    for (var round = 0; round < rounds; round++) {
      if (token != _connectToken) return;
      _warpRound = round;
      if (_warpWindowLinks().isEmpty) break;
      if (round > 0) {
        log(
          'WARP: round ${round + 1}/$rounds '
          '(${_warpWindowLinks().length} more candidates: '
          '${_warpCandidateCache.skip(round * 8).take(3).map(warpCandidateLabel).join(' | ')})',
        );
      }
      await _prepare();
      await engine.connect();
      if (engine.state.phase == Phase.connected) return;
      if (token != _connectToken || engine.state.phase != Phase.failed) {
        return;
      }
    }
  }

  /// Registers whichever WARP identities are missing (internal
  /// setup covers WireGuard, so only MASQUE registers then).
  /// Returns false when neither transport can be tried.
  Future<bool> _ensureWarpIdentities() async {
    final options = extra.warpOptions();
    if (masqueAccount == null) {
      log('WARP: registering MASQUE identity (HTTP/2 first, HTTP/3 fallback)');
      masqueAccount = await registerMasque(log: log);
      if (masqueAccount != null) log('WARP: MASQUE identity registered');
    }
    // Saved identity from before warp_enabled was set at
    // registration is disabled server-side and tokenless: it can
    // never connect. Treat as missing so first connect registers
    // an enabled identity instead of burning all rounds on it.
    if (warpAccount != null &&
        !warpAccount!.warpEnabled &&
        !options.hasInternal) {
      log('WARP: saved identity was never enabled; registering a fresh one');
      warpAccount = null;
    }
    if (warpAccount == null && !options.hasInternal) {
      log('WARP: registering WireGuard identity');
      warpAccount = await registerWarp(log: log);
      if (warpAccount != null) log('WARP: WireGuard identity registered');
    }
    save();
    return masqueAccount != null || effectiveWarpAccount != null;
  }

  /// Create new (WARP Settings): registers a fresh WireGuard
  /// identity and fills the internal setup from it, exactly as
  /// MahsaNG's Create new does. MASQUE identity refreshes too.
  Future<bool> createInternalWarp() async {
    if (engine.state.phase == Phase.connected ||
        psiphon.state.phase == PsiphonPhase.connected) {
      return false;
    }
    log('WARP: creating a new internal setup (fresh registration)');
    final warp = await registerWarp(log: log);
    if (warp == null) return false;
    warpAccount = warp;
    final masque = await registerMasque(log: log);
    if (masque != null) masqueAccount = masque;
    final ep = parseWarpEndpoint(warp.endpointHost);
    final o = extra.warpOptions().copyWith(
      ip: ep.host,
      port: ep.port ?? 2408,
      publicKey: warp.peerPublicKey,
      privateKey: warp.privateKey,
      presharedKey: '',
      localAddress: '${warp.addressV4}/32',
      reserved: warp.reserved,
      remark: extra.warpRemark.isEmpty ? 'Internal WARP' : extra.warpRemark,
    );
    final ok = extra.applyWarpOptions(o);
    if (ok) save();
    log(
      'WARP: internal setup created '
      '(${ep.host}:${ep.port ?? 2408}, reserved ${warp.reserved.join(',')})',
    );
    notifyListeners();
    return ok;
  }

  /// Clear (WARP Settings): wipes the internal setup fields.
  /// Mode and fragment tuning stay; the auto-registered
  /// identities stay too (Remove saved identity is separate).
  void clearInternalWarp() {
    final o = extra.warpOptions().copyWith(
      ip: '',
      port: 2408,
      publicKey: '',
      privateKey: '',
      presharedKey: '',
      localAddress: '172.16.0.2/32',
      reserved: const [0, 0, 0],
      mtu: 1280,
      keepAlive: 5,
      wnoise: 'quic',
      wnoiseCount: 15,
      wnoiseDelay: '1-2',
      wpayloadSize: '5-10',
      remark: '',
    );
    extra.applyWarpOptions(o);
    save();
    log('WARP: internal setup cleared');
    notifyListeners();
  }

  Future<bool> refreshWarpIdentity() async {
    if (engine.state.phase == Phase.connected ||
        psiphon.state.phase == PsiphonPhase.connected)
      return false;
    log('WARP: registering fresh MASQUE and WireGuard identities');
    final masque = await registerMasque(log: log);
    final warp = await registerWarp(log: log);
    if (masque == null && warp == null) return false;
    if (masque != null) masqueAccount = masque;
    if (warp != null) warpAccount = warp;
    save();
    log(
      'WARP: fresh identity registered (${masque != null ? 'MASQUE' : 'no MASQUE'}, ${warp != null ? 'WireGuard' : 'no WireGuard'})',
    );
    return true;
  }

  bool clearWarpIdentity() {
    if (engine.state.phase == Phase.connected ||
        psiphon.state.phase == PsiphonPhase.connected)
      return false;
    warpAccount = null;
    masqueAccount = null;
    save();
    log('WARP: saved identities removed');
    return true;
  }

  // ---------------------------------------------------------------- providers

  ProviderDef providerById(String id) =>
      kProviders.firstWhere((p) => p.id == id);

  void toggleProvider(String id) {
    // User rule (v1.0.4): ticking or unticking a provider NEVER
    // refreshes it. Refresh happens only on first app open, after the
    // 12h interval, or on a manual tap (row arrow, Update selected,
    // Update all). The old forced refresh on enable is what made
    // re-ticking a provider start an update.
    final on = !(providerEnabled[id] ?? false);
    providerEnabled[id] = on;
    _cacheVersion++;
    save();
  }

  void selectAllProviders(bool on) {
    for (final id in providerOrder) {
      providerEnabled[id] = on;
    }
    _cacheVersion++;
    save();
  }

  void moveProvider(int from, int to) {
    if (to < 0 || to >= providerOrder.length) return;
    final id = providerOrder.removeAt(from);
    providerOrder.insert(to, id);
    _cacheVersion++;
    save();
  }

  // Refresh policy (v34, user-set; Fast rule tightened in v48 and
  // v1.0.3): a connect tap NEVER refreshes. Automatic refresh happens
  // only at app start (first use, and again once the interval has
  // elapsed: every other provider once per 12 hours, per source).
  // Fast is different: it auto-refreshes exactly ONCE, on the first
  // run after install, and NEVER again automatically — even if that
  // first fetch failed and it still has zero configs, because
  // retrying on every startup is what hammers its host's daily limit
  // (the old "has configs" check retried forever while the count was
  // zero). The timestamp below is written on every Fast refresh, so
  // a single attempt, manual or automatic, already seals it. A manual
  // tap (per provider, Update selected, Update all) always forces a
  // refresh.
  String _sourceKey(ProviderDef p) {
    var h = 0x811c9dc5;
    for (final unit in p.sources.map((e) => e.url).join('|').codeUnits) {
      h ^= unit;
      h = (h * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  bool _fresh(ProviderDef p) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (p.id == 'fast') {
      return fastSeal == _sourceKey(p);
    }
    for (final src in p.sources) {
      final c = srcCache[src.url];
      if (c == null ||
          now - ((c['fetchedAt'] as num?)?.toInt() ?? 0) >= 12 * 3600)
        return false;
    }
    return true;
  }

  Future<String?> _refreshSource(ProviderSource src) async {
    var r = await engine.inspectSub(src.url, quiet: true);
    if (r == null) {
      // Direct fetch failed. If a tunnel is already active, retry through
      // it: Psiphon's local proxy, or the core's local proxy. This is the
      // only way a host that is unreachable from the user's own network
      // can be fetched at all.
      final psiPort = psiphon.state.httpPort;
      if (r == null &&
          psiphon.state.phase == PsiphonPhase.connected &&
          psiPort != null &&
          psiPort > 0) {
        r = await engine.inspectSubViaProxy(src.url, psiPort, quiet: true);
        if (r != null)
          log(
            'Refreshed ${Uri.tryParse(src.url)?.host ?? src.url} via the active Psiphon tunnel',
          );
      }
      if (r == null && engine.state.phase == Phase.connected) {
        r = await engine.inspectSubViaTunnel(src.url, quiet: true);
        if (r != null)
          log(
            'Refreshed ${Uri.tryParse(src.url)?.host ?? src.url} via the active tunnel',
          );
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (r == null) {
      // Neutral, coalesced by refreshProvider: kept cache is not an
      // error, and 8 identical red lines at startup help nobody.
      return Uri.tryParse(src.url)?.host ?? src.url;
    }
    if ((r['links'] as List).isEmpty) {
      // v10.1.12: HTTP 200 with zero configs (panel error page,
      // expired-sub page) is a failure, not fresh data: keep the
      // last known configs and do not stamp fetchedAt, or the
      // provider zeroes out and blocks retry for 12 hours.
      return Uri.tryParse(src.url)?.host ?? src.url;
    }
    final info = r['info'] as SubInfo;
    _cacheVersion++;
    _srcCacheVersion++;
    srcCache[src.url] = {
      'label': src.label,
      'links': List<String>.from(r['links']),
      'fetchedAt': now,
      'total': info.total,
      'upload': info.upload,
      'download': info.download,
      'expire': info.expire,
      'known': info.known,
    };
    // v1.0.7: one line per fetched source (host only, never the URL:
    // subscription URLs carry private UUIDs). This is what answers
    // "why does provider X show only N configs": N sources OK vs
    // total, and how many links each one actually returned.
    log(
      '${Uri.tryParse(src.url)?.host ?? src.url}: ${(r['links'] as List).length} configs',
    );
    return null;
  }

  /// Refreshes a provider's sources, but only if its interval has elapsed
  /// (others: once per 12 hours, per source; Fast: only once ever, on
  //  the first run after install — see _fresh) unless [force] is set.
  /// A failed source keeps its last known-good data; it is never cleared.
  /// Only stale sources are fetched: a provider with one dead source no longer
  /// re-fetches all of its healthy sources on every refresh, which is what was
  /// hammering provider hosts and slowing connects down.
  Future<void> refreshProvider(ProviderDef p, {bool force = false}) async {
    if (!force && _fresh(p)) {
      log('${p.name}: cache still fresh, using it');
      return;
    }
    final now0 = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final stale = force
        ? p.sources
        : p.sources.where((src) {
            final c = srcCache[src.url];
            return c == null ||
                now0 - ((c['fetchedAt'] as num?)?.toInt() ?? 0) >= 12 * 3600;
          }).toList();
    if (stale.isEmpty) {
      log('${p.name}: cache still fresh, using it');
      return;
    }
    if (!_refreshing.add(p.id)) {
      log('${p.name}: refresh already running');
      return;
    }
    providerStatus[p.id] = 'loading';
    notifyListeners();
    try {
      // v1.0.7: fetch in small batches, not one N-way storm: 30
      // concurrent TLS handshakes to one small host rate-limit and
      // time out, which is how a provider ends up with only the few
      // sources that won the race. Then one retry pass for sources
      // that still have no cache at all (never-succeeded ones only;
      // a failed source with old data keeps that data by design).
      final unreachable = <String, int>{};
      Future<void> batch(List<ProviderSource> list) async {
        for (var i = 0; i < list.length; i += 5) {
          final end = i + 5 < list.length ? i + 5 : list.length;
          for (final host in await Future.wait(
            list.sublist(i, end).map(_refreshSource),
          )) {
            if (host != null) unreachable[host] = (unreachable[host] ?? 0) + 1;
          }
        }
      }

      await batch(stale);
      final missing = p.sources
          .where((src) => srcCache[src.url] == null)
          .toList();
      if (missing.isNotEmpty) {
        await Future.delayed(const Duration(seconds: 1));
        await batch(missing);
      }
      if (p.id == 'fast') {
        providerLastRefresh['fast'] =
            DateTime.now().millisecondsSinceEpoch ~/ 1000;
        fastSeal = _sourceKey(p);
      }
      if (unreachable.isNotEmpty) {
        final parts = unreachable.entries
            .map((e) => e.value > 1 ? '${e.key} x${e.value}' : e.key)
            .join(', ');
        final total = unreachable.values.fold<int>(0, (a, b) => a + b);
        log(
          '${p.name}: $total source(s) unreachable ($parts), kept last known configs',
        );
      }
      providerStatus[p.id] = 'done';
      save();
      final ok = p.sources.where((src) => srcCache[src.url] != null).length;
      log(
        '${p.name}: refreshed, ${providerConfigCount(p.id)} configs from $ok/${p.sources.length} sources',
      );
    } catch (e) {
      providerStatus[p.id] = 'error';
      log('${p.name}: refresh failed: $e');
    } finally {
      _refreshing.remove(p.id);
      notifyListeners();
    }
  }

  Future<void> refreshEnabledProviders({bool force = false}) async {
    // User rule (v1.0.4): "Update selected" never touches Fast. Fast
    // refreshes only on the first run after install, on its own row
    // arrow, or via "Update all" (refreshAllProviders below). Skipping
    // it here keeps a manual multi-provider update from burning its
    // host's daily limit.
    for (final id in providerOrder) {
      if (id == 'fast') continue;
      if (providerEnabled[id] == true)
        await refreshProvider(providerById(id), force: force);
    }
  }

  /// Refreshes only providers that currently have no configs at all
  /// (fresh installs, or a host that failed directly). Callers are
  /// expected to be connected already, so _refreshSource can retry via
  /// the active tunnel.
  Future<void> refreshZeroProviders() async {
    for (final id in providerOrder) {
      // v1.0.5: Fast is never auto-refreshed, not even here — its
      // once-ever rule (v1.0.3/v1.0.4) covers automatic refreshes too.
      if (id == 'fast') continue;
      if (providerEnabled[id] == true && providerConfigCount(id) == 0) {
        await refreshProvider(providerById(id));
      }
    }
  }

  /// Automatic refreshes (post-connect zero refresh, periodic 12h
  /// check) never overlap each other: if one is already running, the
  /// new one is skipped. Manual taps are not routed through here, so
  /// a user tap is never swallowed by a background refresh.
  bool _autoRefreshing = false;

  Future<void> _autoRefresh(Future<void> Function() job) async {
    if (_autoRefreshing) return;
    _autoRefreshing = true;
    try {
      await job();
    } finally {
      _autoRefreshing = false;
    }
  }

  /// Candidates the CDN tab will actually try, in the same priority
  /// as _prepare: registered CDN configs, else the pool, else the
  /// enabled providers' configs (CDN-type first, then TLS). Never 0
  /// while any provider has configs.
  int get cdnCandidateCount {
    if (cdnLinks.isNotEmpty) return cdnLinks.length;
    if (pool.isNotEmpty) return pool.length;
    // Memoized by cache version: this getter runs in build()
    // and used to expand + scan all ~17k links twice per frame.
    final hit = _cdnCountCache;
    if (hit != null && _cdnCountVersion == _cacheVersion) return hit;
    var cdn = 0, tls = 0;
    for (final b in buildBundles()) {
      for (final l in b.links) {
        if (isCdnLink(l)) {
          cdn++;
        } else if (isTlsLink(l)) {
          tls++;
        }
      }
    }
    _cdnCountVersion = _cacheVersion;
    return _cdnCountCache = cdn > 0 ? cdn : tls;
  }

  /// True when the CDN tab falls back to provider configs (no CDN
  /// configs registered and no pool in this build).
  bool get cdnUsingProviderFallback => cdnLinks.isEmpty && pool.isEmpty;

  /// After a successful connect, fill providers that still have zero
  /// configs (fresh installs, or a host that failed directly) using
  /// the fresh tunnel. This is what makes "nothing stays zero" true
  /// for a host that is unreachable without a VPN: direct fetch at
  /// startup cannot reach it, but the tunnel retry can.
  /// v1.0.6: the first pass can race tunnel setup (the TUN routes app
  /// traffic a moment after the core reports connected), so if zeros
  /// remain it re-checks at 30s and 90s while still connected —
  /// bounded, logged, and never overlapping another automatic refresh.
  void _afterConnectRefresh() {
    _autoRefresh(refreshZeroProviders);
    for (final delay in [
      const Duration(seconds: 30),
      const Duration(seconds: 90),
    ]) {
      Future.delayed(delay, () {
        if (engine.state.phase != Phase.connected &&
            psiphon.state.phase != PsiphonPhase.connected)
          return;
        final zeros = providerOrder
            .where(
              (id) =>
                  id != 'fast' &&
                  providerEnabled[id] == true &&
                  providerConfigCount(id) == 0,
            )
            .toList();
        if (zeros.isEmpty) return;
        log(
          'Post-connect refresh: still empty (${zeros.map(providerById).map((p) => p.name).join(', ')}), retrying',
        );
        _autoRefresh(refreshZeroProviders);
      });
    }
  }

  /// True when any non-Fast provider has a source older than 12h (or
  /// never fetched). The periodic timer checks this first so it stays
  /// silent when nothing is due, instead of logging "cache still
  /// fresh" for every provider every 30 minutes.
  bool _hasStaleProvider() {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final p in kProviders) {
      if (p.id == 'fast') continue;
      if (providerEnabled[p.id] != true) continue;
      for (final src in p.sources) {
        final c = srcCache[src.url];
        if (c == null ||
            now - ((c['fetchedAt'] as num?)?.toInt() ?? 0) >= 12 * 3600)
          return true;
      }
    }
    return false;
  }

  /// Non-force refresh of every non-Fast provider: only stale sources
  /// are fetched (refreshProvider filters them), so fresh sources are
  /// untouched and Fast is never auto-refreshed.
  Future<void> _refreshStaleProviders() async {
    for (final p in kProviders) {
      if (p.id == 'fast') continue;
      // v10.1.12: steady-state auto-refresh is enabled-only; a
      // disabled provider no longer re-downloads every 12h.
      // First-open-all still happens in initAllProviders.
      if (providerEnabled[p.id] != true) continue;
      await refreshProvider(p);
    }
  }

  Future<void> refreshAllProviders({bool force = false}) async {
    for (final p in kProviders) {
      await refreshProvider(p, force: force);
    }
  }

  /// Called once at app startup (never awaited by main(), so the UI is never blocked):
  /// populates every provider's config count, whether or not it is enabled, respecting
  /// each one's normal freshness interval. Never touches providerEnabled.
  Future<void> initAllProviders() async {
    // User rule: first open updates every provider once, in
    // order (Fast first). Sources batch 5-wide inside each
    // provider; a failing provider no longer kills the chain
    // (refreshProvider catches), so the rest still populate.
    // v10.1.14 user order: every app open updates every provider
    // and every personal subscription in the background, then
    // prewarm tests them so connect is fast.
    // v10.1.24: force-refreshing every provider on every open
    // (17k configs parsed + whole-store saves) froze the phone
    // (ANR) and starved connect. Cached pool is used instantly;
    // only stale/empty providers refresh in background.
    for (final id in providerOrder) {
      final p = providerById(id);
      if (!_fresh(p) || providerConfigCount(id) == 0) {
        await refreshProvider(p);
      }
    }
    for (final u in List<String>.from(mySubs)) {
      await refreshOneSub(u);
    }
  }

  /// Background prewarm: handshake-probe a sample per provider /
  /// personal sub, real-delay test the best few sequentially
  /// (raw config), remember the winner. Stops the moment the
  /// user connects or runs a manual test.
  Future<void> prewarmBackground() async {
    if (_prewarming) return;
    _prewarming = true;
    try {
      bool busy() =>
          testing ||
          (engine.state.phase != Phase.idle &&
              engine.state.phase != Phase.failed) ||
          psiphon.state.phase != PsiphonPhase.idle;
      Future<String?> bestOf(List<String> links, String label) async {
        if (links.isEmpty || busy()) return null;
        final sample = [...links]..shuffle(Random());
        final probe = <String, int>{};
        var i = 0;
        Future<void> w() async {
          while (i < sample.length && i < 60 && !busy()) {
            final l = sample[i++];
            if (l.startsWith('json:')) continue;
            probe[l] = (await probeLink(l)).ms;
          }
        }

        await Future.wait(List.generate(16, (_) => w()));
        final ranked =
            probe.entries.where((e) => e.value > 0 && e.value != 9000).toList()
              ..sort((a, b) => a.value.compareTo(b.value));
        String? best;
        var bestMs = 1 << 30;
        for (final e in ranked.take(6)) {
          if (busy()) return best;
          if (trafficFailed.contains(e.key)) continue;
          final parsed = core.parse(e.key);
          if (parsed == null || !configLooksValid(parsed.config)) continue;
          final ms = await core.delay(
            delayTestConfig(parsed.config),
            testUrl,
            const Duration(seconds: 5),
            samples: 1,
            forceUrl: true,
          );
          if (ms == -2) continue; // unknown, try the next
          if (ms > 0 && ms < bestMs) {
            bestMs = ms;
            best = e.key;
            // Prewarm is background work: it must never
            // overwrite a ping value the user measured in
            // Servers (subs/single configs). Only the user's
            // own ping action updates those rows.
            if (!myLinks.contains(e.key) &&
                !subLinks.values.any((l) => l.contains(e.key))) {
              pings[e.key] = ms;
              pingAt[e.key] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
              trafficFailed.remove(e.key);
            }
            if (ms <= 300) break;
          }
        }
        // Handshake-only is never crowned: an unproven winner
        // burned Automatic attempts and could be core-rejected.
        if (best != null)
          log(
            'Prewarm $label: best ready${bestMs == 1 << 30 ? ' (handshake)' : ' $bestMs ms'}',
          );
        return best;
      }

      for (final b in buildBundles()) {
        if (busy()) return;
        final best = await bestOf(b.links, b.name);
        if (best != null) {
          bestByProvider[b.id] = best;
          _cacheVersion++;
          bestAt[b.id] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          save();
        }
      }
      for (final u in List<String>.from(mySubs)) {
        if (busy()) return;
        final best = await bestOf(subLinks[u] ?? [], 'personal sub');
        if (best != null) {
          bestBySub[u] = best;
          bestAt[u] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          save();
        }
      }
      log('Prewarm finished: best servers ready for fast connect');
    } finally {
      _prewarming = false;
    }
  }

  /// The next personal subscription (after [current], in list order) that has at
  /// least one usable config. Forward-only: never wraps back to one already tried,
  /// so a failed subscription is never retried in the same pass.
  String? nextPersonalSub(String current) {
    final i = mySubs.indexOf(current);
    for (var k = i + 1; k < mySubs.length; k++) {
      final u = mySubs[k];
      if ((subLinks[u] ?? []).isNotEmpty) return u;
    }
    return null;
  }

  int providerConfigCount(String id) {
    if (_countVersion != _cacheVersion) {
      _countVersion = _cacheVersion;
      _countCache.clear();
    }
    final hit = _countCache[id];
    if (hit != null) return hit;
    final p = providerById(id);
    final seen = <String>{};
    if (id == 'unlimited') seen.addAll(unlimitedEmbedded);
    for (final src in p.sources) {
      final c = srcCache[src.url];
      if (c == null) continue;
      for (final l in (c['links'] as List)) {
        seen.add(l as String);
      }
    }
    return _countCache[id] = seen.length;
  }

  DateTime? providerLastUpdated(String id) {
    final p = providerById(id);
    int? best;
    for (final src in p.sources) {
      final t = srcCache[src.url]?['fetchedAt'] as int?;
      if (t != null && (best == null || t < best)) best = t;
    }
    return best == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(best * 1000);
  }

  /// Every enabled provider's configs, in priority order, deduplicated within
  /// each provider but never across providers (a provider with no cached data
  /// yet simply contributes nothing, rather than blocking the others).
  // v10.1.12: a source's cached usage header as SubInfo, so bundles
  // can carry each config's origin subscription. Old caches written
  // before these fields existed read as unknown, never as fake data.
  SubInfo _srcInfo(String url, Map<String, dynamic> c) => SubInfo(
    url: url,
    upload: (c['upload'] as num?)?.toInt() ?? 0,
    download: (c['download'] as num?)?.toInt() ?? 0,
    total: (c['total'] as num?)?.toInt() ?? 0,
    expire: (c['expire'] as num?)?.toInt() ?? 0,
    known: c['known'] == true,
  );

  List<ProviderBundle> buildBundles() {
    if (_bundlesCache != null && _bundlesVersion == _cacheVersion) {
      return _bundlesCache!;
    }
    final out = <ProviderBundle>[];
    for (final id in providerOrder) {
      if (providerEnabled[id] != true) continue;
      final p = providerById(id);
      final links = <String>[], seen = <String>{};
      final origin = <String, SubInfo>{};
      if (id == 'unlimited') {
        for (final l in unlimitedEmbedded) {
          if (seen.add(l)) links.add(l);
        }
      }
      for (final src in p.sources) {
        final c = srcCache[src.url];
        if (c == null) continue;
        final info = _srcInfo(src.url, c);
        // v10.1.12: known-expired/exhausted sources contribute
        // nothing instead of dead configs counted as usable.
        if (info.known &&
            !info.usableAt(DateTime.now().millisecondsSinceEpoch ~/ 1000))
          continue;
        for (final l in (c['links'] as List)) {
          final link = l as String;
          if (seen.add(link)) {
            links.add(link);
            origin[link] = info;
          }
        }
      }
      // Ping is momentary: a prewarm winner older than 2h is
      // not trusted first; fresh winners still fail over to the
      // next candidate immediately if they stopped carrying
      // traffic (connect loop never sticks on one config).
      final bestFresh =
          DateTime.now().millisecondsSinceEpoch ~/ 1000 - (bestAt[id] ?? 0) <
          2 * 3600;
      final best = bestFresh ? bestByProvider[id] : null;
      if (best != null && links.remove(best)) links.insert(0, best);
      if (links.isNotEmpty)
        out.add(
          ProviderBundle(
            p.id,
            p.name,
            links,
            origin,
            (best != null && links.contains(best)) ? best : null,
          ),
        );
    }
    // Strict user-visible provider order:
    // no last-good jumping; only best-in-provider goes first.
    _bundlesVersion = _cacheVersion;
    return _bundlesCache = out;
  }

  /// v10.1.2: every provider's configs, enabled or not, each link
  /// once (first provider in providerOrder wins). The AI chat
  /// connects through this, not buildBundles: an explicit "connect
  /// me to X" must search Fast, AI and the rest even when the
  /// Home panel has some unticked — the old chat pool came only
  /// from enabled providers and stranded on one core-rejected
  /// config while thousands of provider configs went untried.
  List<ProviderBundle> allBundles() {
    // Memoized like buildBundles: deduping ~17k links and
    // building the origin map on every chat connect/find was
    // a visible hitch. Callers only read the result.
    final hit = _allBundlesCache;
    if (hit != null && _allBundlesVersion == _cacheVersion) return hit;
    final out = <ProviderBundle>[];
    final seen = <String>{};
    for (final id in providerOrder) {
      final p = providerById(id);
      final links = <String>[];
      final origin = <String, SubInfo>{};
      if (id == 'unlimited') {
        for (final l in unlimitedEmbedded) {
          if (seen.add(l)) links.add(l);
        }
      }
      for (final src in p.sources) {
        final c = srcCache[src.url];
        if (c == null) continue;
        final info = _srcInfo(src.url, c);
        for (final l in (c['links'] as List)) {
          final link = l as String;
          if (seen.add(link)) {
            links.add(link);
            origin[link] = info;
          }
        }
      }
      if (links.isNotEmpty)
        out.add(ProviderBundle(p.id, p.name, links, origin));
    }
    _allBundlesVersion = _cacheVersion;
    return _allBundlesCache = out;
  }

  /// Push real-delay settings into core + engine (both measure).
  void syncDelaySettings() {
    core.delayTestType = delayTestType;
    core.delayWarm = delayWarm;
    engine.testUrl = testUrl;
    engine.delayTestType = delayTestType;
    engine.delayTimeoutSec = delayTimeoutSec;
    engine.delayWarm = delayWarm;
  }

  Future<void> _prepare() async {
    final e = engine;
    var blocked = bypass
        .split(RegExp(r'[\s,]+'))
        .where((x) => x.contains('.'))
        .toList();
    if (connType == 'vpn') {
      if (appMode == 'except') blocked = {...blocked, ...appSet}.toList();
      if (appMode == 'only') {
        final all = await loadApps();
        blocked = all
            .map((a) => a.pkg)
            .where((x) => !appSet.contains(x))
            .toList();
      }
    }
    // v10.1.3: the app itself always bypasses its own tunnel, exactly
    // like the Psiphon branches already do (they pass
    // 'com.v2rayag.v2rayag' in their blocked list). The app's own
    // traffic — AI chat, Psiphon bootstrap — must never be forced
    // through a half-built tunnel: while a core config is still
    // proving, that traffic blackholes and the AI chat hangs behind
    // model timeouts for minutes. Connection behavior is untouched:
    // server selection, traffic proof and failover still run
    // through the tunnel; only this app's UID traffic goes direct.
    // (Geo's primary path uses the tunnel's local proxy, so it is
    // unaffected; see the guard in _refreshGeoInBackground.)
    blocked = {'com.v2rayag.v2rayag', ...blocked}.toList();
    e.blockedApps = blocked;
    e.proxyOnly = connType == 'proxy';
    e.strictVerify = strict;
    e.testUrl = testUrl;
    syncDelaySettings();
    e.useIpv6 = useIpv6;
    e.iranDirect = iranDirect;
    e.dnsMode = dnsMode;
    e.blockQuic = blockQuic;
    e.muxEnabled = extra.muxEnabled;
    e.blockAds = extra.blockAds;
    e.blockMalicious = extra.blockMalicious;
    e.geoExtReady = extra.geoReady;
    e.customDns = extra.customDns;
    e.autoFailover = autoFailover;
    e.coreLogLevel = coreLogLevel;
    e.echConfig = echConfig;
    e.cipherSuites = cipherSuites;
    if (mode == 'cdn') {
      // v1.0.6: the tab must always have something to try. Registered
      // CDN configs first; with none, the pool's CDN (then TLS)
      // configs; with neither (this build has no pool), the enabled
      // providers' configs — CDN-type first, then any TLS config —
      // with the same fronting applied. Empty clean-IP/host fields no
      // longer mean an instant failure: the configs are tried as-is,
      // with no custom IP set.
      if (cdnLinks.isNotEmpty) {
        e.poolUrls = [];
        e.directLinks = [...cdnLinks];
        e.linkFilter = (_) => true;
        e.fallbackFilter = null;
      } else if (pool.isNotEmpty) {
        e.poolUrls = [...pool];
        e.directLinks = [];
        e.linkFilter = isCdnLink;
        e.fallbackFilter = isTlsLink;
      } else {
        final all = buildBundles().expand((b) => b.links).toList();
        final cdn = all.where(isCdnLink).toList();
        e.poolUrls = [];
        e.directLinks = cdn.isNotEmpty ? cdn : all.where(isTlsLink).toList();
        e.linkFilter = (_) => true;
        e.fallbackFilter = null;
        if (e.directLinks.isEmpty)
          log(
            'CDN mode: no provider configs available either — add a provider or CDN configs first',
          );
      }
      e.keepOriginal = cleanIp.isNotEmpty || frontHost.isNotEmpty;
      e.transform = (l) => applyFronting(l, ip: cleanIp, host: frontHost);
    } else if (mode == 'warp') {
      // Interleaved MASQUE+WireGuard candidates, one window of
      // 8 per round (see _connectWarpRounds); the engine proves
      // real traffic like any other config. The cache is built
      // (and probe-reordered) in connect(); build synchronously
      // here only if some other path reached _prepare first.
      e.fallbackFilter = null;
      e.poolUrls = [];
      if (_warpCandidateCache.isEmpty) {
        _warpCandidateCache = warpCandidateConfigs(
          wg: effectiveWarpAccount,
          masque: masqueAccount,
          options: extra.warpOptions(),
        );
        _warpRound = 0;
      }
      e.directLinks = _warpWindowLinks();
      e.linkFilter = (_) => true;
      e.keepOriginal = false;
      e.transform = (l) => l;
    } else if (mode == 'personal') {
      e.fallbackFilter = null;
      // Cached sub configs first: re-fetching the panel live
      // on every connect fails when the panel host is
      // filtered, despite good cached configs + ping order.
      final cachedSub = activeSub != null
          ? (subLinks[activeSub!] ?? const <String>[])
          : const <String>[];
      e.poolUrls = single != null
          ? []
          : (activeSub != null
                ? (cachedSub.isEmpty ? [activeSub!] : <String>[])
                : [...mySubs]);
      e.directLinks = single != null
          ? [single!]
          : (activeSub != null ? [...cachedSub] : [...personalLinks]);
      // WARP before/after config (WARP Settings): a single
      // config connect chains through WARP candidates via
      // dialerProxy. before = config dials through WARP (exit
      // is the config); after = WARP dials through the config
      // (exit is WARP). Each chained candidate is traffic-
      // proven by the engine like any other config.
      if (_warpChainWanted &&
          (masqueAccount != null || effectiveWarpAccount != null)) {
        final options = extra.warpOptions();
        final cfgJson = configJsonOf(single!);
        final warpCfgs = warpCandidateConfigs(
          wg: effectiveWarpAccount,
          masque: masqueAccount,
          options: options,
        ).take(8).toList();
        final chained = <String>[];
        if (cfgJson != null) {
          final tuned = applyWarpFragment(cfgJson, options);
          for (final warpCfg in warpCfgs) {
            final built = options.mode == 'before'
                ? buildChainConfig(warpCfg, tuned)
                : buildChainConfig(tuned, warpCfg);
            if (built != null) chained.add(_jsonEntry(built));
          }
        }
        if (chained.isNotEmpty) {
          e.poolUrls = [];
          e.directLinks = chained;
          log(
            'WARP ${options.mode} config: chaining '
            '${chained.length} WARP candidates '
            '(${warpCfgs.take(3).map(warpCandidateLabel).join(' | ')})',
          );
        } else {
          log(
            'WARP ${options.mode} config: this config cannot be '
            'chained; connecting it without WARP',
          );
        }
      }
      e.linkFilter = (_) => true;
      e.keepOriginal = false;
      e.transform = (l) => l;
    } else {
      // Automatic mode is driven entirely by the provider system (see connect());
      // the engine's poolUrls/directLinks are set per provider as it is tried.
      e.fallbackFilter = null;
    }
    e.cdnFragment = mode == 'cdn' ? fragment : fragAll;
    e.fragLen = fragLen;
    e.fragInt = fragInt;
  }

  /// Imports configs from a file's text: only real, deduplicated
  /// config links are added; surrounding text is ignored. Returns
  /// "added/duplicates/subs" for the result message.
  Future<String> importFileText(String text) async {
    var subs = 0;
    final subSeen = mySubs.toSet();
    // v10.1.9: one extractor for every entry point, so a
    // comma-separated, labelled or prose-mixed block yields
    // every sub URL instead of one broken token. A Telegram
    // proxy link is an https URL too, but it is a proxy, never
    // a subscription.
    for (final u in extractSubUrls(
      text,
    ).where((u) => parseTgProxyLink(u) == null)) {
      if (subSeen.add(u)) {
        mySubs.add(u);
        subs++;
      }
    }
    final linkSeen = myLinks.toSet();
    final links = text.length > 20000
        ? await compute(extractConfigLinks, text)
        : extractConfigLinks(text);
    var linkAdded = 0;
    for (final l in links) {
      if (linkSeen.add(l)) {
        myLinks.add(l);
        linkAdded++;
      }
    }
    final jsonAdded = _addJsonLinks(text, linkSeen);
    // Share links (chain/json/bundle/psiphon/Telegram proxy)
    // import through the same pipeline as pasting.
    final share = importShareText(text, saveAfter: false);
    var routingApplied = 0;
    for (final link in extractRoutingLinks(text)) {
      final profile = decodeRoutingLink(link);
      if (profile != null) {
        applyRoutingProfile(profile);
        routingApplied = 1;
      }
    }
    save();
    final extra = share.tg + (share.psiphon ? 1 : 0) + routingApplied;
    return '${linkAdded + jsonAdded + share.configs}/${links.length - linkAdded}/$subs${extra > 0 ? '/+$extra' : ''}';
  }

  /// v10.1.7: shared by paste and file import — adds a pasted
  /// full-JSON config (plain or base64) and any 'json:' links
  /// already in the text (e.g. re-importing a previous export).
  /// Returns how many were added.
  int _addJsonLinks(String text, Set<String> linkSeen) {
    var n = 0;
    final jl = jsonLinkFromText(text);
    if (jl != null && linkSeen.add(jl)) {
      myLinks.add(jl);
      n++;
    }
    for (final m in RegExp(r'json:[A-Za-z0-9_\-+/=]+').allMatches(text)) {
      final t = m.group(0)!;
      if (decodeJsonLink(t) != null && linkSeen.add(t)) {
        myLinks.add(t);
        n++;
      }
    }
    return n;
  }

  /// Adds configs and subscription links found in [text]. Returns "configs/subs".
  Future<String> addText(String text) async {
    var c = 0, s = 0;
    final subSeen = mySubs.toSet();
    // Telegram proxy links are https URLs but never subscriptions.
    for (final u in extractSubUrls(
      text,
    ).where((u) => parseTgProxyLink(u) == null)) {
      if (subSeen.add(u)) {
        mySubs.add(u);
        s++;
      }
    }
    // Parsing a large pasted body (1000+ lines) off the UI isolate keeps the app responsive.
    var links = text.length > 20000
        ? await compute(extractLinks, text)
        : extractLinks(text);
    // Whole-body base64 is decoded by extractLinks, but links not
    // at a line start (comma-separated, labelled) are missed there.
    if (links.isEmpty) links = extractConfigLinks(text);
    final linkSeen = myLinks.toSet();
    for (final l in links) {
      if (linkSeen.add(l)) {
        myLinks.add(l);
        c++;
      }
    }
    c += _addJsonLinks(text, linkSeen);
    // Share links (chain/json/bundle/psiphon/Telegram proxy)
    // import through the same pipeline as the Share links page.
    final share = importShareText(text, saveAfter: false);
    c += share.configs;
    var routingApplied = 0;
    for (final link in extractRoutingLinks(text)) {
      final profile = decodeRoutingLink(link);
      if (profile != null) {
        applyRoutingProfile(profile);
        routingApplied = 1;
      }
    }
    save();
    final extra = share.tg + (share.psiphon ? 1 : 0) + routingApplied;
    return extra > 0 ? '$c / $s / +$extra' : '$c / $s';
  }

  String subText(Iterable<String> links) =>
      base64.encode(utf8.encode(links.join('\n')));

  /// v10.1.7: raw TCP reachability of a pasted JSON config's
  /// server, in ms, or -1 when it cannot be reached. This is
  /// only stage 1's filter — the verdict still comes from the
  /// core's real delay test in stage 2.
  Future<int> _probeJsonHost(String link) async {
    final cfg = decodeJsonLink(link);
    if (cfg == null) return -1;
    final hp = jsonServerHostPort(cfg);
    if (hp == null) return -1;
    final sw = Stopwatch()..start();
    try {
      final s = await Socket.connect(
        hp.host,
        hp.port,
        timeout: const Duration(seconds: 3),
      );
      s.destroy();
      return sw.elapsedMilliseconds;
    } catch (_) {
      return -1;
    }
  }

  Future<void> testPings(List<String> links) async {
    if (testing) return;
    // Ping while CONNECTED is allowed: the app's own UID is in
    // blockedApps, so it bypasses the TUN, and the throwaway
    // delay core measures the tested config directly without
    // disturbing the live session. Only a connect in flight
    // (searching/testing/connecting/switching) refuses, because
    // the engine is mid-selection then.
    if (engine.state.phase == Phase.searching ||
        engine.state.phase == Phase.testing ||
        engine.state.phase == Phase.connecting ||
        engine.state.phase == Phase.switching ||
        engine.testingReal) {
      log('Real test skipped: a connection attempt is in progress');
      return;
    }
    testing = true;
    _pingCancel = false;
    pingDone = 0;
    pingTotal = links.length;
    // Fresh test, fresh verdicts: a previous run's "traffic failed" marks
    // must not survive into this run, or a config fixed since then would
    // still show red even before it is tested.
    for (final l in links) {
      trafficFailed.remove(l);
    }
    notifyListeners();
    // try/finally: an exception in either stage must never
    // leave `testing` stuck true (every ping button dead).
    try {
      await _testPingsStages(links);
    } finally {
      testing = false;
      notifyListeners();
    }
  }

  Future<void> _testPingsStages(List<String> links) async {
    // Stage 1: fast TCP/TLS probe, only to filter out unreachable hosts.
    // Its results are deliberately NOT written to pings: in v34 they were,
    // so the list first showed every config green and then flipped them
    // one by one to red as stage 2 ran, which looked like the test itself
    // was breaking healthy configs. Only stage 2's verdict is shown.
    final probe = <String, int>{};
    var i = 0;
    DateTime lastUi = DateTime.now();
    Future<void> worker() async {
      while (i < links.length && !_pingCancel) {
        final l = links[i++];
        // v10.1.7: a pasted JSON config has no share link to
        // probe — probe its server host:port directly, so it can
        // reach stage 2 instead of being stuck at -1 forever.
        if (l.startsWith('json:')) {
          probe[l] = await _probeJsonHost(l);
        } else {
          final p = core.parse(l);
          probe[l] = p == null ? -1 : (await probeLink(l)).ms;
        }
        pingDone++;
        final now = DateTime.now();
        if (pingDone == pingTotal ||
            now.difference(lastUi).inMilliseconds > 180) {
          lastUi = now;
          notifyListeners();
        }
      }
    }

    await Future.wait(List.generate(16, (_) => worker()));
    // Stage 2: real delay test, the way real-delay clients
    // Happ do it: the CORE itself measures the delay (the plugin's
    // getServerDelay), running the config and fetching the test URL
    // through the tunnel internally. v34 instead started the core in
    // local-proxy mode, guessed its proxy port, and fetched through an
    // external HTTP client, which systematically failed healthy configs
    // whenever the proxy port, the HTTP/SOCKS mode or the HTTPS CONNECT
    // step did not line up, and then marked every one of them
    // "traffic failed". The core's own delay test removes all three
    // failure modes, and it is also what "real delay" means in those
    // apps: a config only passes if the account actually works.
    // v10.1.12: stage 2 real-tests EVERY config, including ones
    // the handshake probe could not reach. Under DPI a working
    // tunnel can fail the TCP/TLS probe (RST, poisoned DNS), and
    // the old gate then showed it as "timeout" forever and let
    // delete-invalid remove it, while another client showed its real
    // delay. The displayed ping is now always the real delay
    // through the tunnel, never the handshake time. Reachable
    // configs go first so good results land early.
    final ordered = [...links]
      ..sort((a, b) {
        final pa = probe[a] ?? -1, pb = probe[b] ?? -1;
        final ra = pa > 0 && pa != 9000, rb = pb > 0 && pb != 9000;
        if (ra != rb) return ra ? -1 : 1;
        return pa.compareTo(pb);
      });
    syncDelaySettings();
    log(
      'Real test stage: $delayTestType delay testing ${ordered.length} configs',
    );
    pingDone = 0;
    var verified = 0, failed = 0, timedOut = 0;
    // Stage 2 is the pool engine's sequential batch: one
    // config's timeout never aborts the rest (the old loop set
    // _pingCancel on the first -2 and left every remaining
    // config "unknown"), timeouts retry once at the end, and
    // every config gets a final verdict: ms, failed, or
    // timeout. The raw parsed config is tested; the batch
    // sanitizes routing/DNS for the measurement itself.
    final batchResults = await engine.testRealDelayBatch(
      ordered,
      configOf: (l) =>
          l.startsWith('json:') ? decodeJsonLink(l) : core.parse(l)?.config,
      labelOf: (l) => core.parse(l)?.remark ?? 'config',
      cancelled: () => _pingCancel,
      onProgress: (d, t) {
        pingDone = d;
        notifyListeners();
      },
      onResult: (l, r) {
        pingAt[l] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (r.verdict == RealDelayVerdict.ok) {
          pings[l] = r.ms;
          trafficFailed.remove(l);
          verified++;
        } else {
          // -1 shows as "timeout" in the row; trafficFailed
          // (only a proven failure, never a timeout) shows as
          // "traffic failed". No verdict is left unknown.
          pings[l] = -1;
          if (r.verdict == RealDelayVerdict.failed && delayTestType == 'url') {
            trafficFailed.add(l);
            failed++;
          } else {
            trafficFailed.remove(l);
            timedOut++;
          }
        }
        notifyListeners();
      },
    );
    // Counts from the batch's final verdicts, not onResult
    // tallies: cancelled-before-retry timeouts and untested
    // configs were dropped by the tally (0/0/0 phone log).
    verified = batchResults
        .where((r) => r.verdict == RealDelayVerdict.ok)
        .length;
    failed = batchResults
        .where((r) => r.verdict == RealDelayVerdict.failed)
        .length;
    timedOut = batchResults
        .where((r) => r.verdict == RealDelayVerdict.timeout)
        .length;
    if (failed > 0 || verified > 0 || timedOut > 0) {
      save();
      // Ping verdicts are user data: write now, not only on
      // the coalesced timer, so leaving/killing the app
      // right after a ping test cannot lose them.
      unawaited(_writeStore());
    }
    log(
      _pingCancel
          ? 'Real test cancelled: $verified verified, $failed failed traffic, $timedOut timeout'
          : 'Real test finished: $verified verified, $failed failed traffic, $timedOut timeout',
    );
  }

  Future<void> refreshSubs() async {
    for (final u in List<String>.from(mySubs)) {
      await refreshOneSub(u);
    }
    log('Subscriptions updated');
  }

  bool subInfoRefreshing = false;

  /// Home card refresh icon: headers-only usage refresh for the
  /// connected subscription. Never disconnects, never re-fetches
  /// configs; updates card + persisted snapshot in place.
  Future<bool> refreshSubInfoOnly(String u) async {
    if (u.isEmpty || subInfoRefreshing) return false;
    subInfoRefreshing = true;
    notifyListeners();
    try {
      var info = await engine.fetchSubInfoOnly(u, lenientTls: true);
      if (info == null) {
        final psiPort = psiphon.state.httpPort;
        if (psiphon.state.phase == PsiphonPhase.connected &&
            psiPort != null &&
            psiPort > 0) {
          info = await engine.fetchSubInfoOnly(u, viaProxyPort: psiPort);
        }
      }
      if (info == null && engine.state.phase == Phase.connected) {
        info = await engine.fetchSubInfoOnlyViaTunnel(u);
      }
      if (info == null) return false;
      subInfo[u] = info;
      subError.remove(u);
      subUpdated[u] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      engine.updateConnectedSubInfo(info);
      if (engine.state.phase == Phase.connected) {
        _snapshotSession(engine.state, force: true);
      }
      save();
      return true;
    } finally {
      subInfoRefreshing = false;
      notifyListeners();
    }
  }

  /// Manual refresh of ONE subscription only (v34): the per-sub Refresh button
  /// in the Subs tab no longer re-fetches every subscription.
  /// Identity key for a share link (endpoint+credential+
  /// transport, remark/cosmetics ignored) so a subscription
  /// refresh that rewrites the link text still matches the
  /// config the user pinged/starred/connected.
  String _linkIdentity(String l) {
    final cfg = l.startsWith('json:')
        ? decodeJsonLink(l)
        : core.parse(l)?.config;
    if (cfg == null) return l.split('#').first;
    return candidateIdentityKey(
      Candidate(l, '', cfg, const SubInfo(url: '', known: false)),
    );
  }

  Future<void> refreshOneSub(String u) async {
    // v10.1.12: same fallback chain as provider sources (direct,
    // then Psiphon proxy, then core tunnel) — a panel blocked
    // from Iran now updates while connected. Personal panels may
    // have broken TLS certs, so lenient TLS is allowed here and
    // logged. Empty response = failure: old configs stay.
    var r = await engine.inspectSub(u, lenientTls: true);
    if (r == null) {
      final psiPort = psiphon.state.httpPort;
      if (psiphon.state.phase == PsiphonPhase.connected &&
          psiPort != null &&
          psiPort > 0) {
        r = await engine.inspectSubViaProxy(u, psiPort);
      }
    }
    if (r == null && engine.state.phase == Phase.connected) {
      r = await engine.inspectSubViaTunnel(u);
    }
    if (r != null && (r['links'] as List).isNotEmpty) {
      subError.remove(u);
      subUpdated[u] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      subInfo[u] = r['info'] as SubInfo;
      final all = List<String>.from(r['links']);
      final gone = (subRemoved[u] ?? []).toSet();
      final fresh = all.where((l) => !gone.contains(l)).toList();
      final freshSet = fresh.toSet();
      final old = subLinks[u] ?? [];
      final oldSet = old.toSet();
      // Carry ping verdicts across a refresh by config
      // identity: panels routinely rewrite remark/params, so
      // exact-link keys orphaned the user's measured pings
      // (helixgaming screenshot: pings gone after revisit).
      final oldByIdentity = <String, String>{};
      for (final l in old) {
        oldByIdentity.putIfAbsent(_linkIdentity(l), () => l);
      }
      for (final l in fresh) {
        if (oldSet.contains(l) || pings.containsKey(l)) continue;
        final prev = oldByIdentity[_linkIdentity(l)];
        if (prev == null || prev == l) continue;
        if (pings.containsKey(prev)) pings[l] = pings[prev]!;
        if (pingAt.containsKey(prev)) pingAt[l] = pingAt[prev]!;
        if (trafficFailed.contains(prev)) trafficFailed.add(l);
        if (favorites.contains(prev) && !favorites.contains(l)) {
          favorites[favorites.indexOf(prev)] = l;
        }
        if (single == prev) single = l;
      }
      subLinks[u] = [
        ...old.where(freshSet.contains),
        ...fresh.where((l) => !oldSet.contains(l)),
      ];
      subFirst.putIfAbsent(
        u,
        () => DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      save();
    } else {
      subError[u] = 'refresh failed';
      log(
        'Subscription refresh failed, kept last known configs: ${Uri.tryParse(u)?.host ?? ''}',
      );
    }
    notifyListeners();
  }

  int _k(String l) {
    if (trafficFailed.contains(l)) return 99999;
    final p = pings[l];
    return p == null ? 50000 : (p < 0 ? 99999 : p);
  }

  void _stableSort(List<String> l) {
    final idx = {for (var i = 0; i < l.length; i++) l[i]: i};
    l.sort((a, b) {
      final c = _k(a).compareTo(_k(b));
      return c != 0 ? c : (idx[a] ?? 0).compareTo(idx[b] ?? 0);
    });
  }

  void sortMy() {
    _stableSort(myLinks);
    save();
  }

  /// Stage 3: sort by recorded real download speed (from speed
  /// tests run while connected to that config), fastest first;
  /// unmeasured configs keep ping order after measured ones.
  void sortBySpeed(List<String> list) {
    final idx = {for (var i = 0; i < list.length; i++) list[i]: i};
    list.sort((a, b) {
      final sa = configSpeeds[a] ?? -1, sb = configSpeeds[b] ?? -1;
      if (sa != sb) return sb.compareTo(sa);
      return idx[a]!.compareTo(idx[b]!);
    });
    save();
  }

  bool isFavorite(String l) => favorites.contains(l);
  void toggleFavorite(String l) {
    if (favorites.contains(l)) {
      favorites.remove(l);
    } else {
      favorites.add(l);
    }
    save();
  }

  void removeFavorite(String l) {
    favorites.remove(l);
    save();
  }

  void clearFavorites() {
    favorites.clear();
    save();
  }

  Future<void> testFavorites() async {
    await testPings(favorites);
    if (autoSortAfterTest) sortFavorites();
  }

  void sortFavorites() {
    _stableSort(favorites);
    save();
  }

  /// Fresh-invalid links in [links] (see [invalidLinks]):
  /// the count a delete-invalid confirm shows, and the exact
  /// set the delete then removes. Stale verdicts never count.
  ({List<String> fresh, int stale}) invalidIn(List<String> links) =>
      invalidLinks(
        links,
        pings: pings,
        trafficFailed: trafficFailed,
        pingAt: pingAt,
        nowSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );

  int deleteInvalidFavorites() {
    final dead = invalidIn(favorites).fresh;
    for (final l in dead) {
      forgetLink(l);
    }
    if (dead.isNotEmpty) save();
    return dead.length;
  }

  void connectFavorite(String l) => connectLink(l);

  void addSpeedResult(SpeedResult r, String modeLabel) {
    speedHistory.insert(0, {
      'at': DateTime.now().millisecondsSinceEpoch,
      'mode': modeLabel,
      'download': r.downloadMbps,
      'upload': r.uploadMbps,
      'ping': r.pingMs,
      'jitter': r.jitterMs,
      'failedProbes': r.failedProbes,
      'duration': r.durationSec,
    });
    if (speedHistory.length > 50) speedHistory = speedHistory.sublist(0, 50);
    save();
  }

  void clearSpeedHistory() {
    speedHistory.clear();
    save();
  }

  Future<void> testMy() async {
    await testPings(myLinks);
    if (autoSortAfterTest) sortMy();
  }

  // v10.1.12: delete-invalid acts on the subset that has a
  // verdict; one untested/new config no longer blocks it, and
  // persisted trafficFailed verdicts count after a restart.
  bool tested(List<String> l) =>
      l.any((x) => pings.containsKey(x) || trafficFailed.contains(x));

  int deleteInvalidMy() {
    final dead = invalidIn(myLinks).fresh;
    myLinks.removeWhere(dead.contains);
    for (final l in dead) {
      forgetLink(l);
    }
    if (dead.isNotEmpty) save();
    return dead.length;
  }

  /// Same delete-invalid for one subscription: same predicate,
  /// same forgetLink cleanup as Configs/Favorites (the sub
  /// path used to skip trafficFailed verdicts and leave the
  /// stale verdict behind to resurrect on refresh).
  int deleteInvalidSub(String u) {
    final dead = invalidIn(subLinks[u] ?? const []).fresh;
    if (dead.isEmpty) return 0;
    removeFromSub(u, dead);
    return dead.length;
  }

  Future<void> testSub(String u) async {
    await testPings(subLinks[u] ?? []);
    if (autoSortAfterTest) sortSub(u);
  }

  void sortSub(String u) {
    final l = subLinks[u];
    if (l != null) _stableSort(l);
    save();
  }

  void removeFromSub(String u, Iterable<String> ls) {
    // v10.1.12: no permanent blacklist. A config removed after
    // one transient test failure used to be filtered out of
    // every future refresh forever; sub contents are
    // server-owned, so removal hides until
    // the next refresh brings the current list back.
    subLinks[u]?.removeWhere((l) => ls.contains(l));
    // Same cleanup as every other delete path: verdict and
    // favourite go too, so a refresh re-adding the link does
    // not resurrect a stale red verdict.
    for (final l in ls) {
      forgetLink(l);
      sel.remove(l);
    }
    save();
  }

  /// v10.1.12: one cleanup for every delete path, so re-adding a
  /// link never resurrects a stale verdict or favourite.
  void forgetLink(String l) {
    pings.remove(l);
    pingAt.remove(l);
    trafficFailed.remove(l);
    favorites.remove(l);
  }

  void removeSub(String u) {
    mySubs.remove(u);
    subLinks.remove(u);
    subInfo.remove(u);
    subRemoved.remove(u);
    subNames.remove(u);
    if (activeSub == u) activeSub = null;
    save();
  }

  /// True while any session is live or coming up. Entry
  /// points disconnect first when this holds: connecting over
  /// a live session silently kept the old server (engine
  /// returns early while a session is wanted).
  bool get _sessionActive =>
      (engine.state.phase != Phase.idle &&
          engine.state.phase != Phase.failed) ||
      psiphon.state.phase != PsiphonPhase.idle ||
      psiphonVpnActive ||
      psiComboActive ||
      psiComboBusy ||
      wildRunning;

  void startCdn() {
    final gen = ++_linkGen;
    mode = 'cdn';
    single = null;
    activeSub = null;
    save();
    go(0);
    unawaited(() async {
      try {
        if (_sessionActive) await disconnectAll();
        if (gen != _linkGen) return;
        await connect();
      } catch (e) {
        log('CDN connect failed: $e');
      }
    }());
  }

  // v10.1.4: tapping a server while another session is active used
  // to silently do nothing — engine.connect() returns early while
  // a session is wanted, so the app stayed on the old server and
  // every tapped config showed the old server's location.
  // Disconnect first, then connect to the tapped config for real.
  int _linkGen = 0;

  Future<void> connectLink(String l, {int viaTab = 1, String? subUrl}) async {
    // v10.1.12: generation guard — rapid taps on two servers no
    // longer interleave disconnect/connect sequences; only the
    // last tap proceeds. Awaits connect() so ordered callers
    // see the real outcome instead of a stale state.
    final gen = ++_linkGen;
    mode = 'personal';
    connectedViaTab = normalizeViaTab(viaTab);
    single = l;
    activeSub = subUrl;
    save();
    go(0);
    if (_sessionActive) {
      await disconnectAll();
    }
    if (gen != _linkGen) return;
    await connect();
  }

  /// v10.1.2: AI-chat Automatic connect. Runs the Automatic engine
  /// flow over caller-supplied bundles (already country-filtered,
  /// ordered and deduped) and returns true only when the engine
  /// ends connected. Unlike connectLink this never flips the Home
  /// tab to Personal: the mode stays Automatic, and the engine —
  /// not a chat-side probe filter — tests the pool (its probe
  /// still attempts configs the handshake probe could not reach)
  /// and tries providers in order with priority handling.
  Future<bool> connectAutoBundles(
    List<ProviderBundle> bundles, {
    bool keepBad = false,
  }) async {
    try {
      // Disconnect first: over a live Psiphon/engine session
      // the ordered connect would silently keep the old
      // tunnel and report its state as this call's result.
      if (_sessionActive) await disconnectAll();
      final token = _connectToken;
      mode = 'auto';
      save();
      engine.announce(t('connecting'));
      await _prepare();
      if (token != _connectToken) return false;
      await engine.connectOrdered(
        bundles,
        refetch: () async => bundles,
        keepBad: keepBad,
      );
      return engine.state.phase == Phase.connected;
    } catch (e) {
      log('Automatic (chat) connect failed: $e');
      return false;
    }
  }

  Future<bool> connectChain(String entryLink, String exitLink) async {
    // configJsonOf also reads internal 'json:' configs, so a
    // saved JSON/chain config can be a hop too.
    final a = configJsonOf(entryLink);
    final b = configJsonOf(exitLink);
    if (a == null || b == null) return false;
    final cfg = buildChainConfig(a, b);
    if (cfg == null) return false;
    log(
      'Chain: ${core.parse(entryLink)?.remark ?? 'JSON'} -> ${core.parse(exitLink)?.remark ?? 'JSON'}',
    );
    await connectLink(
      'json:${base64Url.encode(utf8.encode(cfg))}',
      viaTab: kTabTools,
    );
    return engine.state.phase == Phase.connected;
  }

  void connectSub(String u) {
    final gen = ++_linkGen;
    mode = 'personal';
    connectedViaTab = kTabServers;
    activeSub = u;
    single = null;
    save();
    go(0);
    unawaited(() async {
      try {
        if (_sessionActive) await disconnectAll();
        if (gen != _linkGen) return;
        await connect();
      } catch (e) {
        log('Subscription connect failed: $e');
      }
    }());
  }

  /// v10.1.9: the Subs tab's Connect button. Tries the sub's
  /// configs strictly in their current list order — after
  /// Ping all + Sort all that is best-ping-first — one at a
  /// time, stopping at the first that connects. The Personal
  /// pool flow cannot do this: it shuffles and samples the
  /// list, so the displayed order would be ignored. A link
  /// that never settles within 120s is skipped; a user
  /// disconnect mid-loop aborts the whole loop instead of
  /// reconnecting to the next link.
  Future<void> connectSubOrdered(String u) async {
    final links = [...(subLinks[u] ?? [])];
    final bestFresh =
        DateTime.now().millisecondsSinceEpoch ~/ 1000 - (bestAt[u] ?? 0) <
        2 * 3600;
    final bestSub = bestFresh ? bestBySub[u] : null;
    if (bestSub != null && links.remove(bestSub)) links.insert(0, bestSub);
    for (final l in links) {
      if (engine.state.phase == Phase.connected ||
          psiphon.state.phase == PsiphonPhase.connected)
        return;
      // connectLink now awaits the real outcome; the old
      // firstWhere waiter could match the previous attempt's
      // stale failed state and skip configs untested.
      await connectLink(l, viaTab: kTabServers, subUrl: u);
      if (engine.state.phase == Phase.connected) return;
      if (engine.state.phase == Phase.idle) return; // user cancelled
    }
  }

  Future<int> importSub(String u) async {
    final r = await engine.inspectSub(u);
    if (r == null) return 0;
    var c = 0;
    final seen = myLinks.toSet();
    for (final l in List<String>.from(r['links'])) {
      if (seen.add(l)) {
        myLinks.add(l);
        c++;
      }
    }
    save();
    return c;
  }

  static const hostPresets = [
    // Audited 2026-12-22: only Cloudflare-fronted hosts (cf-ray /
    // CF DNS verified where VM network allowed; in-app probe on the
    // user's operator remains the decider). Removed 176->76: dead
    // sigs.k8s.io subdomains and non-Cloudflare big-tech hosts that
    // can never answer a fronting probe. Added verified AI hosts.
    'speed.cloudflare.com',
    'www.cloudflare.com',
    'cdnjs.cloudflare.com',
    'developers.cloudflare.com',
    'dash.cloudflare.com',
    'blog.cloudflare.com',
    'workers.cloudflare.com',
    'pages.cloudflare.com',
    'one.one.one.one',
    'cloudflare.com',
    'static.cloudflareinsights.com',
    'discord.com',
    'canva.com', 'medium.com', 'gitlab.com', 'nodejs.org',
    'chatgpt.com', 'openai.com', 'claude.ai', 'anthropic.com',
    'perplexity.ai', 'notion.so', 'linear.app', 'npmjs.com',
    'cdn.jsdelivr.net', 'codepen.io', 'signal.org', 'shopify.com',
    'www.shopify.com', 'udemy.com', 'sourceforge.net', 'creativecommons.org',
    'phpbb.com', 'artstation.com', 'www.speedtest.net', 'www.digitalocean.com',
    'www.fiverr.com', 'fiverr.com', 'netlify.com', 'helm.sh',
    'vuejs.org', 'nuxt.com', 'vitejs.dev', 'kubernetes.io',
    'letsencrypt.org', 'e7.c.lencr.org', 'cdnjs.com', 'jsdelivr.com',
    'coingecko.cfd',
    'chat.deepseek.com',
    'www.hcaptcha.com',
    'sciencedirect.com',
    'stackoverflow.com', 'etsy.com', 'glassdoor.com', 'upwork.com',
    'coursera.org', 'khanacademy.org', 'edx.org', 'duolingo.com',
    'figma.com', 'asana.com', 'slack.com', 'mastodon.social',
    'bluesky.social', 'deviantart.com', 'behance.net', 'dribbble.com',
    'pnpm.io', 'cert-manager.io', 'smashingmagazine.com', 'istio.io',
    'cilium.io', 'linkerd.io', 'tekton.dev', 'crossplane.io',
  ];

  /// Presets + user-imported hosts, deduplicated (case-insensitive).
  /// This is the list the finder tests and the grid shows.
  List<String> get allHosts {
    final seen = <String>{};
    final out = <String>[];
    for (final h in [...hostPresets, ...userHosts]) {
      if (seen.add(h.toLowerCase())) out.add(h);
    }
    return out;
  }

  /// Adds hosts from imported text (one per line). Returns how many
  /// new hosts were added. Lines without a dot, with spaces or a
  /// scheme, and duplicates are skipped, never stored.
  int addUserHosts(String text) {
    var added = 0;
    final known = allHosts.map((h) => h.toLowerCase()).toSet();
    for (final raw in text.split(RegExp(r'[\s,;]+'))) {
      final h = raw
          .trim()
          .toLowerCase()
          .replaceAll(RegExp(r'^https?://'), '')
          .split('/')
          .first;
      if (h.isEmpty || !h.contains('.') || h.contains(' ') || h.contains(':'))
        continue;
      if (known.add(h)) {
        userHosts.add(h);
        added++;
      }
    }
    if (added > 0) save();
    return added;
  }

  /// Real TLS handshake with each candidate host as SNI against a Cloudflare IP.
  /// Only hosts that answer with Cloudflare's trace page pass, on YOUR operator.
  Future<void> testHosts() async {
    if (hostTesting) return;
    hostTesting = true;
    hostMs.clear();
    notifyListeners();
    try {
      await _testHostsRun();
    } finally {
      hostTesting = false;
      notifyListeners();
    }
  }

  Future<void> _testHostsRun() async {
    final rng = Random();
    final ip = cleanIp.isNotEmpty ? cleanIp : randomIpIn('104.16.0.0/13', rng);
    // v1.0.7: tests presets + user-imported hosts (allHosts), not
    // just the presets, so an imported list is actually scanned.
    final hosts = allHosts;
    var i = 0;
    Future<void> worker() async {
      while (i < hosts.length) {
        final h = hosts[i++];
        var ms = -1;
        for (var k = 0; k < 3 && ms < 0; k++) {
          final r = await probeIp(
            k == 0 ? ip : randomIpIn('104.16.0.0/13', rng),
            h,
          );
          if (r != null) ms = r.ms;
        }
        hostMs[h] = ms;
        notifyListeners();
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    final ok = hostMs.entries.where((e) => e.value > 0).toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    if (ok.isNotEmpty) frontHost = ok.first.key;
    log(
      'Host finder: ${ok.length}/${hosts.length} hosts work${ok.isEmpty ? '' : ', best ${ok.first.key} (${ok.first.value} ms)'}',
    );
    save();
  }

  // --- v1.0.7: AI (OpenAI-compatible chat, Z.ai by default) -----
  // The key and base URL are baked at build time from the repo
  // secrets AI_API_KEY / AI_BASE_URL (the workflow base64s them
  // into dart-defines). Rotating a secret alone does NOT change
  // installed apps — a rebuild publishes the new key. Two
  // no-rebuild paths exist: the in-app aiApiKey field (one
  // device) and the remote config below (all devices at once).
  static String _bakedAiKey() {
    try {
      const v = String.fromEnvironment('AI_API_KEY_B64', defaultValue: '');
      if (v.isEmpty) return '';
      return utf8.decode(base64.decode(base64.normalize(v)));
    } catch (_) {
      return '';
    }
  }

  static String get bakedAiBase {
    try {
      const v = String.fromEnvironment('AI_BASE_URL_B64', defaultValue: '');
      if (v.isEmpty) return 'https://api.z.ai/api/paas/v4';
      return utf8.decode(base64.decode(base64.normalize(v)));
    } catch (_) {
      return 'https://api.z.ai/api/paas/v4';
    }
  }

  /// Effective key: in-app override, then remote config, then
  /// the baked secret. Effective base: remote, then baked.
  /// Effective model: remote, then the chat-picked model.
  String get aiKey => aiApiKey.trim().isNotEmpty
      ? aiApiKey.trim()
      : aiRemoteKey.isNotEmpty
      ? aiRemoteKey
      : _bakedAiKey();
  String get aiBase => aiRemoteBase.isNotEmpty ? aiRemoteBase : bakedAiBase;
  String get aiModelEff => aiRemoteModel.isNotEmpty ? aiRemoteModel : aiModel;
  bool get aiReady => aiKey.isNotEmpty;

  /// GonkaRouter (second AI backend, OpenAI-compatible): base/key
  /// baked at build time from the GONKA_BASE_URL / GONKA_API_KEY
  /// repo secrets, with an in-app key override on this device.
  /// Same no-rebuild story as the Z.ai key: a secret rotation
  /// alone never reaches installed apps.
  static String get bakedGonkaBase {
    try {
      const v = String.fromEnvironment('GONKA_BASE_URL_B64', defaultValue: '');
      if (v.isEmpty) return 'https://api.gonkarouter.io/v1';
      return utf8.decode(base64.decode(base64.normalize(v)));
    } catch (_) {
      return 'https://api.gonkarouter.io/v1';
    }
  }

  static String _bakedGonkaKey() {
    try {
      const v = String.fromEnvironment('GONKA_API_KEY_B64', defaultValue: '');
      if (v.isEmpty) return '';
      return utf8.decode(base64.decode(base64.normalize(v)));
    } catch (_) {
      return '';
    }
  }

  String get gonkaBase => bakedGonkaBase;
  String get gonkaKey =>
      gonkaApiKey.trim().isNotEmpty ? gonkaApiKey.trim() : _bakedGonkaKey();
  bool get gonkaReady => gonkaKey.isNotEmpty;

  static String _bakedCfAccountId() {
    try {
      const v = String.fromEnvironment('CF_ACCOUNT_ID_B64', defaultValue: '');
      if (v.isEmpty) return '';
      return utf8.decode(base64.decode(base64.normalize(v)));
    } catch (_) {
      return '';
    }
  }

  static String _bakedCfKey() {
    try {
      const v = String.fromEnvironment('CF_API_KEY_B64', defaultValue: '');
      if (v.isEmpty) return '';
      return utf8.decode(base64.decode(base64.normalize(v)));
    } catch (_) {
      return '';
    }
  }

  /// V2rayAG Ai (Cloudflare Workers AI, OpenAI-compatible): the
  /// base URL is built from the account ID; in-app values typed
  /// in Settings → AI override the baked ones on this phone.
  /// Baked values come from the CF_ACCOUNT_ID / CF_API_KEY repo
  /// secrets, so the provider works with no manual entry.
  String get cfBase => cfBaseFromAccountId(
    cfAccountId.trim().isNotEmpty ? cfAccountId.trim() : _bakedCfAccountId(),
  );
  String get cfKey =>
      cfApiKey.trim().isNotEmpty ? cfApiKey.trim() : _bakedCfKey();
  bool get cfReady => cfBase.isNotEmpty && cfKey.isNotEmpty;

  /// Effective model for the current provider: Gonka models are
  /// picked in chat only (the Z.ai remote config never overrides
  /// them); Z.ai keeps remote-then-picked.
  String get aiChatModel => aiProvider == 'cf'
      ? (cfReady ? cfModel : aiModelEff)
      : aiProvider == 'gonka'
      ? gonkaModel
      : (aiProvider == 'custom' && customReady ? customModel : aiModelEff);
  Map<String, dynamic>? get customProvider {
    if (customName.isEmpty) return null;
    for (final p in customProviders) {
      if (p['name'] == customName) return p;
    }
    return null;
  }

  String get customBase =>
      (customProvider?['base'] as String? ?? '').replaceAll(RegExp(r'/+$'), '');
  String get customKey => (customProvider?['key'] as String? ?? '');
  bool get customReady =>
      customProvider != null && customKey.isNotEmpty && customModel.isNotEmpty;

  /// Fetches the remote AI config JSON once (called when AI work
  /// starts, and from the manual refresh button). Accepted fields
  /// (all optional, strings): key / api_key, base_url / baseUrl,
  /// model. Returns '' on success or a translated error string.
  /// A fetched value replaces the previous remote value; an
  /// absent field leaves the previous remote value untouched, so
  /// a partial file cannot wipe the working config.
  Future<String> refreshAiRemote() async {
    final url = aiRemoteUrl.trim();
    if (url.isEmpty) return t('airemoteempty');
    HttpClient? c;
    try {
      c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      final req = await c.getUrl(Uri.parse(url));
      final res = await req.close().timeout(const Duration(seconds: 15));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode != 200) {
        return '${t('airemotefail')} (HTTP ${res.statusCode})';
      }
      final j = jsonDecode(body);
      if (j is! Map) return t('airemotefail');
      String str(String a, [String? b]) {
        final v = j[a] ?? (b != null ? j[b] : null);
        return v is String ? v.trim() : '';
      }

      final key = str('key', 'api_key');
      final base = str('base_url', 'baseUrl').replaceAll(RegExp(r'/+$'), '');
      final model = str('model');
      var changed = false;
      if (key.isNotEmpty && key != aiRemoteKey) {
        aiRemoteKey = key;
        changed = true;
      }
      if (base.isNotEmpty &&
          (base.startsWith('http://') || base.startsWith('https://')) &&
          base != aiRemoteBase) {
        aiRemoteBase = base;
        changed = true;
      }
      if (model.isNotEmpty && model != aiRemoteModel) {
        aiRemoteModel = model;
        changed = true;
      }
      save();
      log(
        'AI remote config: ${changed ? 'updated' : 'unchanged'}'
        '${aiRemoteModel.isNotEmpty ? ' (model $aiRemoteModel)' : ''}',
      );
      return t('airemoteok');
    } on TimeoutException {
      return '${t('airemotefail')}: timed out';
    } on SocketException {
      return t('ainet');
    } catch (e) {
      return '${t('airemotefail')}: $e';
    } finally {
      c?.close(force: true);
    }
  }

  // --- v1.0.7: Share VPN ----------------------------------------
  /// Starts the LAN relay. Returns '' on success or a translated
  /// error string. Only while connected; only one relay at a time.
  Future<String> startShare() async {
    if (shareRelay != null) return '';
    final engOn = engine.state.phase == Phase.connected;
    final psiOn = psiphon.state.phase == PsiphonPhase.connected;
    if (!engOn && !psiOn) return t('sharenotconn');
    final relay = ShareRelay();
    final coreCands = <int>[kLocalSocksPort, 10807];
    if (engOn && engine.localProxyPort != null)
      coreCands.add(engine.localProxyPort!);
    final coreAuth = engOn ? engine.localProxyAuth : null;
    final target = await relay.detectTarget(
      psiphonSocks: psiOn ? psiphon.state.socksPort : null,
      coreCandidates: coreCands,
      coreUser: coreAuth?.user ?? '',
      corePass: coreAuth?.pass ?? '',
    );
    if (target == null) return t('shareunavail');
    // v10.1.12: fresh credentials per share session.
    final r = Random.secure();
    shareUser = 'v2rayag';
    sharePass = List.generate(
      8,
      (_) => 'abcdefghjkmnpqrstuvwxyz23456789'[r.nextInt(31)],
    ).join();
    try {
      await relay.start(
        listenPort: sharePort,
        targetPort: target.port,
        user: shareUser,
        pass: sharePass,
        upstreamUser: target.user,
        upstreamPass: target.pass,
      );
    } catch (e) {
      return '${t('sharefailed')} $e';
    }
    shareRelay = relay;
    sharePort = relay.port;
    log(
      'Share VPN: SOCKS5 relay ${relay.lanIps.join(', ')}:${relay.port} -> 127.0.0.1:${target.port} (${target.source})',
    );
    save();
    notifyListeners();
    return '';
  }

  Future<void> stopShare() async {
    final r = shareRelay;
    if (r == null) return;
    shareRelay = null;
    await r.stop();
    log('Share VPN: relay stopped');
    notifyListeners();
  }

  /// Joiner side: connect the whole device through someone else's
  /// shared proxy, with no subscription or config of your own. The
  /// session is a plain socks:// single config in Personal mode, so
  /// it goes through the same plugin start + traffic-proof verify
  /// as any other config, and disconnects with disconnectAll.
  Future<void> connectSharedProxy(
    String host,
    int port, {
    String user = '',
    String pass = '',
  }) async {
    sharedProxyHost = host;
    sharedProxyPort = port;
    sharedProxyUser = user;
    sharedProxyPass = pass;
    final auth = user.isEmpty
        ? ''
        : '${Uri.encodeComponent(user)}:${Uri.encodeComponent(pass)}@';
    single = 'socks://$auth$host:$port#Shared%20proxy';
    mode = 'personal';
    sharedProxyActive = true;
    save();
    await connect();
  }

  String _lastSysDumpKey = '';

  /// This app's own Android system log (the VPN plugin writes its errors there).
  /// Noise lines (AVC denials, somaxconn) are filtered, repeats
  /// inside one dump collapse, and a dump identical to the last
  /// capture is a single line instead of the same 60 again.
  Future<void> captureSystemLog() async {
    try {
      final r = await Process.run('logcat', ['-d', '-t', '800']);
      final re = RegExp(
        r'vpn|xray|v2ray|vless|AndroidRuntime|FATAL|ForegroundService|v2rayag|tun2socks|libv2ray',
        caseSensitive: false,
      );
      final lines = filterSystemLogLines(
        '${r.stdout}'
            .split('\n')
            .where(re.hasMatch)
            .map((l) => l.length > 230 ? l.substring(0, 230) : l),
      );
      if (lines.isEmpty) {
        log('[sys] nothing relevant in the system log');
        return;
      }
      final tail = lines.length > 60 ? lines.sublist(lines.length - 60) : lines;
      final key = tail.join('\n').hashCode.toString();
      if (key == _lastSysDumpKey) {
        log('[sys] system log unchanged since the last capture');
        return;
      }
      _lastSysDumpKey = key;
      for (final l in tail) {
        log('[sys] $l');
      }
    } catch (e) {
      log('[sys] could not read the system log: $e');
    }
  }

  /// The VPN keeps running when the app window is closed. When the app is opened again,
  /// show that connection (timer, server, usage) instead of pretending nothing is connected.
  /// v48: the engine session and the Psiphon session restore
  /// independently, mode-matching one first. Two old defects fixed
  /// here: the Psiphon session was never saved at all, and a single
  /// lagging VPN-status check at startup permanently deleted a live
  /// engine session. A failed check now only skips this launch's
  /// restore; the saved session survives for the next launch and is
  /// cleared by the next real connect/disconnect.
  Future<void> restoreSession() async {
    try {
      if (mode == 'psiphon') {
        if (await _restorePsiphonSession()) return;
        await _restoreEngineSession();
      } else {
        if (await _restoreEngineSession()) return;
        await _restorePsiphonSession();
      }
    } finally {
      // Neither session alive (e.g. disconnected from the plugin
      // notification while the window was closed): the traffic
      // notification must not linger with stale numbers.
      _notifShown = true;
      _syncTrafficNotification();
    }
  }

  /// v48: is anything actually still running? Retried, because the
  /// VPN status lags on reopen even while the tunnel is alive.
  Future<bool> _aliveCheck() async {
    for (var i = 0; i < 3; i++) {
      if (connType == 'proxy') {
        try {
          (await Socket.connect(
            '127.0.0.1',
            10809,
            timeout: const Duration(milliseconds: 500),
          )).destroy();
          return true;
        } catch (_) {}
      } else {
        if (await Native.vpnActive() == true) return true;
        try {
          (await Socket.connect(
            '127.0.0.1',
            10809,
            timeout: const Duration(milliseconds: 500),
          )).destroy();
          return true;
        } catch (_) {}
      }
      if (i < 2) await Future.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  Future<bool> _restoreEngineSession() async {
    final j = sessionData;
    if (j == null) return false;
    if (!await _aliveCheck()) return false;
    // Sub remaining/info and the originating tab ride the
    // snapshot, so the restored card is complete before the
    // first background refresh lands.
    final si = j['subInfo'];
    if (si is Map && '${si['url'] ?? ''}'.isNotEmpty) {
      subInfo['${si['url']}'] = SubInfo(
        url: '${si['url']}',
        upload: (si['u'] as num?)?.toInt() ?? 0,
        download: (si['d'] as num?)?.toInt() ?? 0,
        total: (si['t'] as num?)?.toInt() ?? 0,
        expire: (si['e'] as num?)?.toInt() ?? 0,
        known: si['k'] == true,
      );
    }
    final via = (j['connectedViaTab'] as num?)?.toInt();
    if (via != null) connectedViaTab = via;
    await _prepare();
    final ok = await engine.restore(j);
    if (ok) _syncTrafficNotification();
    return ok;
  }

  /// v48: restore a saved Psiphon session when the native tunnel is
  /// really still listening (bridge status ports). Layer flags
  /// (VPN/combo) are only restored when Android also reports a VPN:
  /// a live tunnel alone means local-proxy mode.
  Future<bool> _restorePsiphonSession() async {
    final j = psiSessionData;
    if (j == null) return false;
    final st = await psiphon.status();
    final socks = (st?['socksPort'] as num?)?.toInt() ?? 0;
    final http = (st?['httpPort'] as num?)?.toInt() ?? 0;
    if (socks <= 0 && http <= 0) {
      // No tunnel is actually listening: nothing to restore. Clear
      // the stale session so the next launch does not retry it.
      psiSessionData = null;
      save();
      return false;
    }
    final vpnUp = await Native.vpnActive() == true;
    psiphonVpnActive = (j['vpnActive'] == true) && vpnUp;
    psiComboActive = (j['comboActive'] == true) && vpnUp;
    final at = j['at'];
    psiphon.restoreConnected(
      socksPort: socks,
      httpPort: http,
      exitIp: j['exitIp'] as String?,
      location: j['location'] as String?,
      region: j['region'] as String?,
      connectedAt: at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null,
    );
    // Subscribing re-emits the bridge's current state, which refreshes
    // ping/location without resetting the restored timer.
    psiphon.init();
    mode = 'psiphon';
    log('Reopened: the Psiphon connection is still active');
    _syncTrafficNotification();
    notifyListeners();
    return true;
  }

  Future<List<AppInfo>> loadApps({bool force = false}) async {
    if (apps.isNotEmpty && !force) return apps;
    appsLoading = true;
    notifyListeners();
    apps = await Native.apps();
    appsLoading = false;
    notifyListeners();
    return apps;
  }

  List<String> rangesFor(String cdn) =>
      liveRanges[cdn] ??
      (cdn == 'Akamai'
          ? kAkamaiRanges
          : cdn == 'Fastly'
          ? kFastlyRanges
          : kCfRanges);
  String rangesInfo(String cdn) =>
      '${rangesFor(cdn).length} ranges, ${rangesStamp[cdn] ?? 'built-in list'}';

  Future<void> updateRanges() async {
    final r = scanCdn == 'Akamai'
        ? await fetchAkamaiRanges()
        : await fetchLiveRanges(scanCdn);
    if (r == null) {
      log('Could not download the $scanCdn range list. Using the built-in one');
    } else {
      liveRanges[scanCdn] = r;
      rangesStamp[scanCdn] =
          'updated ${DateTime.now().toString().split(' ').first}';
      log('$scanCdn ranges updated: ${r.length}');
    }
    notifyListeners();
  }

  Future<void> runScan() async {
    if (scanning) return;
    scanning = true;
    _scanStop = false;
    scanHits = [];
    scanDone = 0;
    scanTotal = 0;
    scanStageNo = 1;
    notifyListeners();
    try {
      await _runScanRun();
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  Future<void> _runScanRun() async {
    if (scanCdn == 'Akamai' || scanCdn == 'Fastly') {
      // Edge scan: DNS-seeded neighbourhoods + range-random,
      // TLS-cert-validated (see edge_scanner.dart).
      await scanEdge(
        cdn: scanCdn,
        ranges: rangesFor(scanCdn),
        count: scanCount,
        onProgress: (st, d, t) {
          scanStageNo = st;
          scanDone = d;
          scanTotal = t;
          if (d % 8 == 0 || d == t) notifyListeners();
        },
        onResults: (l) {
          scanHits = l;
          notifyListeners();
        },
        cancelled: () => _scanStop,
      );
      log('Scan finished: ${scanHits.length} stable IPs on $scanCdn');
      notifyListeners();
      return;
    }
    final sni = frontHost.isNotEmpty ? frontHost : 'speed.cloudflare.com';
    await scanSmart(
      ranges: rangesFor(scanCdn),
      count: scanCount,
      sni: sni,
      onProgress: (st, d, t) {
        scanStageNo = st;
        scanDone = d;
        scanTotal = t;
        if (d % 8 == 0 || d == t) notifyListeners();
      },
      onResults: (l) {
        scanHits = l;
        notifyListeners();
      },
      cancelled: () => _scanStop,
    );
    log('Scan finished: ${scanHits.length} stable IPs on $scanCdn');
    notifyListeners();
  }

  void stopScan() => _scanStop = true;

  bool validatingScan = false;

  /// Stage 3: validate top clean IPs with a real delay test
  /// through an actual fronted config, sequentially (native
  /// delay queue is single-thread). Hits with real traffic
  /// sort first by real ms.
  Future<void> validateScanHits() async {
    if (validatingScan || scanHits.isEmpty) return;
    final base = cdnLinks.isNotEmpty
        ? cdnLinks.first
        : buildBundles().expand((b) => b.links).where(isTlsLink).firstOrNull;
    if (base == null) {
      log('Clean-IP validation needs a CDN/TLS config first');
      return;
    }
    validatingScan = true;
    notifyListeners();
    try {
      await _validateScanRun(base);
    } finally {
      validatingScan = false;
      notifyListeners();
    }
  }

  Future<void> _validateScanRun(String base) async {
    for (final h in scanHits.take(10)) {
      final link = applyFronting(base, ip: h.ip, host: frontHost);
      final parsed = core.parse(link);
      if (parsed == null) continue;
      final ms = await core.delay(
        parsed.config,
        testUrl,
        const Duration(seconds: 10),
        samples: 1,
        forceUrl: true,
      );
      if (ms == -2) break;
      h.realMs = ms > 0 ? ms : -1;
      log('Clean IP ${h.ip} real delay: ${ms > 0 ? '$ms ms' : 'no traffic'}');
      notifyListeners();
    }
    scanHits.sort((a, b) {
      final ra = (a.realMs ?? 0) > 0 ? a.realMs! : 1 << 30;
      final rb = (b.realMs ?? 0) > 0 ? b.realMs! : 1 << 30;
      return ra != rb ? ra.compareTo(rb) : b.score.compareTo(a.score);
    });
  }

  /// Latest release tag + page URL from GitHub, or null when the
  /// check itself failed (network/API). Never throws.
  Future<({String tag, String url, String apk})?> _fetchLatestRelease() async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final r = await (await c.getUrl(
        Uri.parse(
          'https://api.github.com/repos/alireza-spec/V2rayAGVpn/releases/latest',
        ),
      )).close().timeout(const Duration(seconds: 8));
      if (r.statusCode != 200) return null;
      final j = jsonDecode(await r.transform(utf8.decoder).join());
      final tag = '${j['tag_name']}';
      final url = '${j['html_url']}';
      if (tag.isEmpty || url.isEmpty) return null;
      var apk = '';
      final assets = j['assets'];
      if (assets is List) {
        for (final a in assets) {
          if (a is Map &&
              '${a['name']}'.contains('arm64') &&
              '${a['name']}'.endsWith('.apk'))
            apk = '${a['browser_download_url']}';
        }
      }
      return (tag: tag, url: url, apk: apk);
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  /// Manual check (the drawer's Check for updates row): same
  /// comparison as before, but it also raises/lowers the red
  /// badge, and opens the release page when an update exists.
  /// Stage 3: diagnostics export with secrets redacted —
  /// config links, subscription URLs, UUIDs, IPs in URLs and
  /// long tokens never leave the phone in a shared report.
  static String redact(String text) {
    var out = text;
    out = out.replaceAllMapped(
      RegExp(r'(vless|vmess|trojan|ss|hysteria2?|tuic|socks)://\S+'),
      (m) => '${m.group(1)}://[redacted]',
    );
    out = out.replaceAll(RegExp(r'https?://\S+'), '[url-redacted]');
    out = out.replaceAll(
      RegExp(
        r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
      ),
      '[uuid-redacted]',
    );
    out = out.replaceAll(RegExp(r'json:\S+'), 'json:[redacted]');
    out = out.replaceAllMapped(
      RegExp(
        r'(password|passwd|token|key|secret)\s*[=:]\s*\S+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}=[redacted]',
    );
    out = out.replaceAll(RegExp(r'\b(\d{1,3}\.){3}\d{1,3}\b'), 'x.x.x.*');
    out = out.replaceAll(RegExp(r'[A-Za-z0-9+/=_\-]{32,}'), '[token-redacted]');
    return out;
  }

  String diagnosticsText() {
    final b = StringBuffer()
      ..writeln('V2rayAG diagnostics (redacted)')
      ..writeln('version: $kAppVersion build $kBuildNum')
      ..writeln('mode: $mode connType: $connType')
      ..writeln('engine: ${engine.state.phase} ${engine.state.message}')
      ..writeln('psiphon: ${psiphon.state.phase} ${psiphon.state.message}')
      ..writeln(
        'providers: ${providerOrder.map((id) => '$id=${providerConfigCount(id)}').join(' ')}',
      )
      ..writeln(
        'personal subs: ${mySubs.length}, servers: ${myLinks.length}, favourites: ${favorites.length}',
      )
      ..writeln('--- logs ---');
    for (final l in logs) {
      b.writeln(l);
    }
    return redact(b.toString());
  }

  double updateProgress = -1;
  Future<String> downloadUpdate() async {
    final rel = await _fetchLatestRelease();
    if (rel == null || rel.apk.isEmpty) return t('update_fail');
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final resp = await (await c.getUrl(Uri.parse(rel.apk))).close();
      if (resp.statusCode != 200) return t('update_fail');
      final dir = Directory('/data/data/com.v2rayag.v2rayag/files');
      final file = File('${dir.path}/V2rayAG-${rel.tag}.apk');
      final sink = file.openWrite();
      var got = 0;
      final total = resp.contentLength;
      updateProgress = 0;
      notifyListeners();
      await for (final chunk in resp) {
        sink.add(chunk);
        got += chunk.length;
        if (total > 0) {
          updateProgress = got / total;
          notifyListeners();
        }
      }
      await sink.close();
      updateProgress = -1;
      notifyListeners();
      log('Update downloaded: ${file.path} ($got bytes)');
      await Native.installApk(file.path);
      return '${t('update_new')}: ${rel.tag}';
    } catch (e) {
      updateProgress = -1;
      notifyListeners();
      log('Update download failed: $e');
      return t('update_fail');
    } finally {
      c.close(force: true);
    }
  }

  Future<String> checkUpdate() async {
    final rel = await _fetchLatestRelease();
    if (rel == null) return t('update_fail');
    if (updateAvailableFor(rel.tag, kBuildNum)) {
      updateAvailable = true;
      latestTag = rel.tag;
      save();
      await Native.openUrl(rel.url);
      return '${t('update_new')}: ${rel.tag}';
    }
    updateAvailable = false;
    latestTag = '';
    save();
    return t('update_none');
  }

  /// Silent startup check: same comparison, but never opens
  /// anything and never toasts. Only raises/lowers the badge.
  Future<void> checkUpdateSilent() async {
    final rel = await _fetchLatestRelease();
    if (rel == null) return;
    final avail = updateAvailableFor(rel.tag, kBuildNum);
    if (avail != updateAvailable || (avail && latestTag != rel.tag)) {
      updateAvailable = avail;
      latestTag = avail ? rel.tag : '';
      save();
    }
  }

  Future<void> speedTest() async {
    if (speedBusy) return;
    speedBusy = true;
    speedResult = '';
    notifyListeners();
    try {
      await _speedTestRun();
    } finally {
      speedBusy = false;
      notifyListeners();
    }
  }

  Future<void> _speedTestRun() async {
    speedResult = await engine.speedTest();
    final m = RegExp(r'([0-9]+(?:\.[0-9]+)?)\s*Mbps').firstMatch(speedResult);
    final link = engine.currentLink;
    if (m != null && link != null) {
      configSpeeds[link] = double.parse(m.group(1)!);
      save();
    }
    log('Speed test through the tunnel: $speedResult');
  }

  /// v10.1.8: DNS servers declared by the currently connected
  /// config, or [] when nothing is connected or the config
  /// declares none. Used by the leak-test page.
  List<String> connectedDnsServers() {
    final link = engine.currentLink;
    if (link == null) return [];
    if (link.startsWith('json:')) {
      final cfg = decodeJsonLink(link);
      return cfg == null ? [] : dnsServersOf(cfg);
    }
    final p = core.parse(link);
    return p == null ? [] : dnsServersOf(p.config);
  }

  /// v10.1.8: chat history file: same directory rule as the
  /// Store file (app-private files dir, temp dir fallback).
  File? _chatsFileCache;
  File get _chatsFile {
    final hit = _chatsFileCache;
    if (hit != null) return hit;
    const d = '/data/data/com.v2rayag.v2rayag/files';
    final dir = Directory(d);
    final f = File(
      '${dir.existsSync() ? d : Directory.systemTemp.path}/aichats.json',
    );
    if (f.path.startsWith(d)) _chatsFileCache = f;
    return f;
  }

  /// v10.1.8: the backup document: the whole store file plus
  /// the whole chat history, in a versioned envelope.
  /// Stage 5: live secrets (WARP/MASQUE keys, AI keys,
  /// subscription URLs, chat connection links) are stripped by
  /// default; pass includeSecrets: true only for a full backup
  /// the user explicitly asked for (see backup_secrets_warn).
  String backupJson({bool includeSecrets = false}) {
    // Current in-memory state, not whatever the debounced writer
    // last flushed: an export right after a change must contain
    // that change, and an unreadable file must not turn into an
    // empty backup that later wipes a restore.
    final storeJson = _storeJson();
    Object? chatsJson;
    try {
      if (_chatsFile.existsSync())
        chatsJson = jsonDecode(_chatsFile.readAsStringSync());
    } catch (_) {}
    return buildBackup(storeJson, chatsJson, includeSecrets: includeSecrets);
  }

  /// Stage 5: export entry point for the Settings UI choice
  /// (backup_nosecrets / backup_withsecrets). Same document as
  /// [backupJson]; stripped unless secrets are opted into.
  String exportBackup({bool includeSecrets = false}) =>
      backupJson(includeSecrets: includeSecrets);

  /// Async export: chat history is read/decoded off the UI
  /// isolate and the whole envelope (strip + encode of the
  /// multi-MB store) runs via compute(). Prefer this over
  /// [backupJson] from UI code; the sync form stays for
  /// existing callers/tests.
  Future<String> backupJsonAsync({bool includeSecrets = false}) async {
    final storeJson = _storeJson();
    Object? chatsJson;
    try {
      final f = _chatsFile;
      if (await f.exists()) {
        final text = await f.readAsString();
        chatsJson = text.length > 262144
            ? await compute(_decodeJsonValue, text)
            : jsonDecode(text);
      }
    } catch (_) {}
    return compute(_buildBackupArgs, (
      store: storeJson,
      chats: chatsJson,
      includeSecrets: includeSecrets,
    ));
  }

  Future<String> exportBackupAsync({bool includeSecrets = false}) =>
      backupJsonAsync(includeSecrets: includeSecrets);

  /// v10.1.8: restores a backup document. Refuses while
  /// connected (restoring under a live tunnel would desync
  /// the session) and refuses anything that is not a valid
  /// V2rayAG backup. Returns a _tr key for the toast.
  Future<String> restoreBackup(String text) async {
    // Parsing a multi-MB backup on the UI isolate froze the
    // tap; big documents parse via compute().
    final b = text.length > 262144
        ? await compute(parseBackup, text)
        : parseBackup(text);
    if (b == null) return 'backup_invalid';
    if (engine.state.phase != Phase.idle && engine.state.phase != Phase.failed)
      return 'backup_connected';
    if (psiphon.state.phase != PsiphonPhase.idle &&
        psiphon.state.phase != PsiphonPhase.failed)
      return 'backup_connected';
    try {
      // Snapshot current store first (undo copy beside the file).
      try {
        if (await _file.exists()) {
          await _file.copy('${_file.path}.pre-restore');
        }
      } catch (_) {}
      var storeToWrite = b['store'] as Map<String, dynamic>;
      // Stage 6: secret-free backup keeps this phone's keys,
      // subscriptions and WARP identity (see mergePreservedSecrets).
      if (b['secretsIncluded'] != true && await _file.exists()) {
        try {
          final curText = await _file.readAsString();
          final cur = curText.length > 262144
              ? await compute(_decodeJsonValue, curText)
              : jsonDecode(curText);
          if (cur is Map<String, dynamic>) {
            storeToWrite = await compute(_mergePreservedArgs, (
              restored: storeToWrite,
              current: cur,
            ));
          }
        } catch (_) {}
      }
      await _file.writeAsString(
        await compute(_encodeStoreJson, storeToWrite),
        flush: true,
      );
      final chats = b['chats'];
      if (chats is List) {
        await _chatsFile.writeAsString(
          await compute(_encodeJsonValue, chats),
          flush: true,
        );
      }
      await load();
      log('Backup restored');
      return 'backup_restored';
    } catch (_) {
      return 'backup_invalid';
    }
  }

  Future<String> selfTest() async {
    if (myLinks.isEmpty) return 'Add a server first (Servers tab, Paste)';
    final l = myLinks.first;
    final p = core.parse(l);
    if (p == null) return 'The core could not read this config';
    final r = await probeLink(l);
    syncDelaySettings();
    final d = await core.delay(
      p.config,
      testUrl,
      Duration(seconds: delayTimeoutSec),
    );
    final m =
        'Handshake: ${r.ms} ms, core delay: ${d == -2 ? 'unknown (timed out)' : '$d ms'}${core.lastError.isEmpty ? '' : ', error: ${core.lastError}'}';
    log(m);
    return m;
  }

  /// Bumped by resetAll (and backup restore via load) so
  /// persistent pages (Settings/Tools) refresh their text
  /// controllers instead of showing pre-reset values that a
  /// later Apply would write back.
  int dataGeneration = 0;

  Future<void> resetAll() async {
    // Reset means reset: disconnect first (a live tunnel must
    // not keep running on data that no longer exists), stop
    // background work, then clear every user-data field.
    // Language/theme/accent and AI provider keys stay — they
    // are preferences/credentials the reset text names.
    cancelPingTest();
    stopScan();
    stopWild();
    await disconnectAll();
    mode = 'auto';
    connType = 'vpn';
    appMode = 'all';
    appSet = {};
    cleanIp = '';
    frontHost = '';
    bypass = '';
    myLinks = [];
    mySubs = [];
    cdnLinks = [];
    subLinks = {};
    subRemoved = {};
    subFirst = {};
    subNames = {};
    subInfo.clear();
    subError.clear();
    subUpdated.clear();
    profiles = {};
    activeProfile = '';
    activeSub = null;
    single = null;
    curLink = null;
    favorites = [];
    tgProxies = [];
    trafficFailed.clear();
    speedHistory = [];
    configSpeeds = {};
    pings.clear();
    pingAt.clear();
    sel.clear();
    userHosts = [];
    hostMs.clear();
    scanHits = [];
    liveRanges.clear();
    rangesStamp.clear();
    srcCache = {};
    _cacheVersion++;
    _srcCacheVersion++;
    providerLastRefresh = {};
    providerStatus.clear();
    providerEnabled = {
      for (final p in kProviders)
        p.id: (String.fromEnvironment('PROVIDERS_B64').isNotEmpty
            ? p.defaultEnabled
            : true),
    };
    providerOrder = [
      ...kDefaultProviderOrder.where((id) => kProviders.any((p) => p.id == id)),
      ...kProviders
          .map((p) => p.id)
          .where((id) => !kDefaultProviderOrder.contains(id)),
    ];
    fastSeal = '';
    lastGoodProvider = '';
    lastWarpLink = '';
    bestByProvider = {};
    bestBySub = {};
    bestAt = {};
    warpAccount = null;
    masqueAccount = null;
    // Extra settings carry WARP keys, Psiphon ports/combo and
    // blocking choices: back to defaults wholesale.
    extra = ExtraSettings();
    psiMode = 'vpn';
    psiCountry = '';
    psiComboLinks = '';
    psiComboUseApp = false;
    psiProxyCustom = false;
    psiProxyIp = '';
    psiProxyPort = '';
    psiWildFamily = '';
    psiWildRegion = '';
    wildResults = [];
    wildStatus = '';
    psiInproxy = false;
    psiInproxyMaxClients = 10;
    psiInproxyMbps = 2;
    _syncInproxy();
    fragment = true;
    fragAll = false;
    fragLen = '100-200';
    fragInt = '10-20';
    strict = true;
    testUrl = kDefaultDelayTestUrl;
    delayTestType = 'url';
    delayTimeoutSec = 5;
    delayWarm = true;
    syncDelaySettings();
    autoSortAfterTest = true;
    deleteConfirm = false;
    autoConnect = false;
    useIpv6 = false;
    iranDirect = true;
    dnsMode = 'auto';
    echConfig = '';
    cipherSuites = '';
    blockQuic = true;
    autoFailover = true;
    coreLogLevel = 'warning';
    sharedProxyHost = '';
    sharedProxyPort = 18080;
    sharedProxyUser = '';
    sharedProxyPass = '';
    sharePort = 18080;
    shareUser = '';
    sharePass = '';
    sessionData = null;
    psiSessionData = null;
    psiphonAttempts = 0;
    logs.clear();
    dataGeneration++;
    save();
    log('All data reset');
  }

  static const _pal = {
    'forest': [0xFF081110, 0xFF101C1A],
    'black': [0xFF000000, 0xFF0D0D0D],
    'graphite': [0xFF1B1C1E, 0xFF26282B],
    'midnight': [0xFF080D1A, 0xFF101A30],
    'light': [0xFFE7EDF1, 0xFFFFFFFF],
  };
  static const themes = ['forest', 'black', 'graphite', 'midnight', 'light'];
  static const accents = [
    0xFF3CC4BA,
    0xFF5FD068,
    0xFF5AA2FF,
    0xFFA58BFF,
    0xFFF0B429,
    0xFFFF6B6B,
  ];

  ThemeData get themeData {
    final p = _pal[theme] ?? _pal['graphite']!;
    final light = theme == 'light';
    final base = Color(p[0]);
    final surf = Color(p[1]);
    // Light theme: darken the accent until it reads on
    // near-white (yellow/green/teal were ~2:1 raw). Dark
    // themes keep the picked colour exactly.
    final acc = accentForBrightness(
      light ? Brightness.light : Brightness.dark,
      Color(accent),
    );
    // Unified glass palette: ONE hue family for the whole app.
    // Every surface (scaffold, app bar, nav, drawer, dialogs,
    // sheets, menus, cards, chips, inputs) is derived from the
    // same base/surface pair with the same faint accent wash, so
    // no screen reads two-tone (dark top over a blue body) and
    // M3 surface tint can never recolor one surface on its own
    // (surfaceTintColor is transparent everywhere below). Glass
    // here is a translucent-looking tint + hairline border, not
    // a live blur, so it costs nothing per frame on a 4 GB phone.
    final glass = Color.alphaBlend(acc.withOpacity(light ? .04 : .07), surf);
    final glassHi = Color.alphaBlend(acc.withOpacity(light ? .07 : .11), surf);
    final onAcc = acc.computeLuminance() > .45 ? Colors.black87 : Colors.white;
    final seed = ColorScheme.fromSeed(
      seedColor: acc,
      brightness: light ? Brightness.light : Brightness.dark,
    );
    final hair = seed.onSurface.withOpacity(light ? .20 : .14);
    final cs = seed.copyWith(
      primary: acc,
      onPrimary: onAcc,
      surface: glass,
      surfaceDim: base,
      surfaceBright: glassHi,
      surfaceContainerLowest: base,
      surfaceContainerLow: glass,
      surfaceContainer: glass,
      surfaceContainerHigh: glassHi,
      surfaceContainerHighest: glassHi,
      outline: seed.onSurface.withOpacity(light ? .42 : .28),
      outlineVariant: hair,
    );
    final shape20 = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(20),
      side: BorderSide(color: hair),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: cs,
      // Scaffold and app bar share the exact base color; the
      // shell gradient (pages.dart) starts at this same color
      // and lands on the nav color, so top, body and bottom
      // bar meet with no seam in light or dark.
      scaffoldBackgroundColor: base,
      canvasColor: glass,
      cardColor: glass,
      dividerColor: hair,
      appBarTheme: AppBarTheme(
        backgroundColor: base,
        foregroundColor: cs.onSurface,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: glass,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        elevation: 0,
        indicatorColor: acc.withOpacity(.22),
        iconTheme: WidgetStateProperty.resolveWith(
          (st) => IconThemeData(
            color: st.contains(WidgetState.selected)
                ? acc
                : cs.onSurface.withOpacity(.72),
          ),
        ),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (st) => TextStyle(
            fontSize: 12,
            fontWeight: st.contains(WidgetState.selected)
                ? FontWeight.w700
                : FontWeight.w500,
            color: st.contains(WidgetState.selected)
                ? acc
                : cs.onSurface.withOpacity(.72),
          ),
        ),
      ),
      drawerTheme: DrawerThemeData(
        backgroundColor: glassHi,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadiusDirectional.horizontal(
            end: Radius.circular(24),
          ),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: glassHi,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: hair),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: glassHi,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          side: BorderSide(color: hair),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: glassHi,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: hair),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: glassHi,
        contentTextStyle: TextStyle(color: cs.onSurface),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: hair),
        ),
      ),
      dividerTheme: DividerThemeData(color: hair),
      cardTheme: CardThemeData(
        color: glass,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        elevation: 0,
        shape: shape20,
      ),
      chipTheme: ChipThemeData(
        backgroundColor: glass,
        selectedColor: acc.withOpacity(.22),
        disabledColor: glass.withOpacity(.5),
        side: BorderSide(color: hair),
        labelStyle: TextStyle(color: cs.onSurface),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      ),
      listTileTheme: ListTileThemeData(
        tileColor: Colors.transparent,
        selectedTileColor: acc.withOpacity(.14),
        iconColor: cs.onSurface.withOpacity(.85),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      iconTheme: IconThemeData(color: cs.onSurface.withOpacity(.88)),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: acc,
        linearTrackColor: cs.onSurface.withOpacity(.12),
        circularTrackColor: cs.onSurface.withOpacity(.12),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (st) => st.contains(WidgetState.selected)
              ? onAcc
              : cs.onSurface.withOpacity(.7),
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (st) => st.contains(WidgetState.selected)
              ? acc
              : cs.onSurface.withOpacity(.18),
        ),
        trackOutlineColor: WidgetStatePropertyAll(hair),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith(
          (st) => st.contains(WidgetState.selected) ? acc : Colors.transparent,
        ),
        checkColor: WidgetStatePropertyAll(onAcc),
        side: BorderSide(color: cs.onSurface.withOpacity(.4)),
      ),
      radioTheme: RadioThemeData(fillColor: WidgetStatePropertyAll(acc)),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: acc,
          foregroundColor: onAcc,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: acc,
          side: BorderSide(color: hair),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: acc,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: light ? glassHi : glass,
        hintStyle: TextStyle(color: cs.onSurface.withOpacity(light ? .62 : .5)),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: hair),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: hair),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: acc, width: 1.4),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {TargetPlatform.android: FadeUpwardsPageTransitionsBuilder()},
      ),
    );
  }
}
