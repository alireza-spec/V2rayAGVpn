// Network tools (v1.0.6): DNS latency, domain reachability and a
// vless/trojan address modifier, inspired by the feature set of the
// network-checker app (mirarr-app/network-checker) but implemented
// here from scratch, in this app's own style, with no extra packages:
// plain dart:io (UDP DNS, HTTPS checks, string surgery). They live in
// Tools so a separate checker app is not needed. All three test
// through the current connection: with the VPN on, everything
// answers through the tunnel; with it off, they show the bare
// network, which is the interesting case.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/store.dart';
import '../engine/fronting.dart';
import '../engine/native.dart';
import '../engine/pool_engine.dart';
import '../engine/psiphon_engine.dart';
import 'pages.dart' show FlagChip;
import 'share_links.dart';
import 'theme_colors.dart';

void _copy(BuildContext c, String text, String done) {
  Clipboard.setData(ClipboardData(text: text));
  ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(done)));
}

/// Perf: coalesces probe-result rebuilds. The test pages run
/// 12-13 probes at once and each result used to setState the
/// whole page (re-sort + rebuild every row) — dozens of full
/// rebuilds a second on a weak phone. First result paints at
/// once, the rest batch into one rebuild per 150 ms; the
/// caller's final setState still shows the complete result.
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

class DnsEntry {
  final String name, ip;
  const DnsEntry(this.name, this.ip);
}

/// True only for a dotted-quad IPv4 address with every octet in
/// 0-255. A bare regex accepts 999.999.999.999, which then sits
/// in the list forever as a fake "no reply" entry.
bool isValidIpv4(String v) {
  final parts = v.trim().split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    if (part.isEmpty || part.length > 3) return false;
    final n = int.tryParse(part);
    if (n == null ||
        n < 0 ||
        n > 255 ||
        '$n' != part.replaceFirst(RegExp(r'^0+(?=\d)'), ''))
      return false;
  }
  return true;
}

/// Normalises typed/pasted domain input (full URL, host:port,
/// trailing dot, upper case) to a bare host name, or null when
/// it is not a plausible domain. Custom/imported entries used to
/// accept anything with a dot in it, including spaces and ports,
/// which then always reported "blocked" for a typing mistake.
String? normalizeDomainInput(String raw) {
  var v = raw.trim().toLowerCase();
  v = v.replaceFirst(RegExp(r'^[a-z][a-z0-9+.-]*://'), '');
  v = v.split('/').first.split('?').first.split('#').first;
  if (v.contains('@')) v = v.split('@').last;
  if (v.contains(':')) v = v.split(':').first;
  if (v.endsWith('.')) v = v.substring(0, v.length - 1);
  if (v.isEmpty || v.length > 253 || !v.contains('.')) return null;
  if (isValidIpv4(v)) return v;
  for (final label in v.split('.')) {
    if (label.isEmpty || label.length > 63) return null;
    if (!RegExp(r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?$').hasMatch(label))
      return null;
  }
  // The last label of a real domain is never all-numeric.
  if (RegExp(r'^\d+$').hasMatch(v.split('.').last)) return null;
  return v;
}

/// Runs [job] over [items] with at most [width] in flight, so a
/// 60-domain check does not open 60 sockets at once on a phone.
Future<void> _runPool<T>(
  List<T> items,
  int width,
  Future<void> Function(T) job,
) async {
  var i = 0;
  Future<void> worker() async {
    while (i < items.length) {
      await job(items[i++]);
    }
  }

  await Future.wait(
    List.generate(math.min(width, items.length), (_) => worker()),
  );
}

const dnsProviderDefaults = [
  DnsEntry('Cloudflare', '1.1.1.1'),
  DnsEntry('Cloudflare 2', '1.0.0.1'),
  DnsEntry('Google', '8.8.8.8'),
  DnsEntry('Google 2', '8.8.4.4'),
  DnsEntry('Quad9', '9.9.9.9'),
  DnsEntry('Quad9 2', '149.112.112.112'),
  DnsEntry('Shecan (Iran)', '178.22.122.100'),
  DnsEntry('Shecan 2 (Iran)', '185.51.200.2'),
  DnsEntry('Electro (Iran)', '78.157.42.100'),
  DnsEntry('Electro 2 (Iran)', '78.157.42.101'),
  DnsEntry('AdGuard', '94.140.14.14'),
  DnsEntry('AdGuard 2', '94.140.15.15'),
  DnsEntry('OpenDNS', '208.67.222.222'),
  DnsEntry('OpenDNS 2', '208.67.220.220'),
  DnsEntry('Control D', '76.76.2.0'),
  DnsEntry('Control D 2', '76.76.10.0'),
  DnsEntry('CleanBrowsing Security', '185.228.168.9'),
  DnsEntry('CleanBrowsing Security 2', '185.228.169.9'),
  DnsEntry('Yandex', '77.88.8.8'),
  DnsEntry('Yandex 2', '77.88.8.1'),
  DnsEntry('Comodo', '8.26.56.26'),
  DnsEntry('Comodo 2', '8.20.247.20'),
  DnsEntry('Cloudflare Malware', '1.1.1.2'),
  DnsEntry('Cloudflare Malware 2', '1.0.0.2'),
  DnsEntry('OpenDNS Family', '208.67.222.123'),
  DnsEntry('OpenDNS Family 2', '208.67.220.123'),
];

/// One minimal DNS query (A record for example.com) over UDP, timed.
/// Returns milliseconds, or null on timeout / bad reply. Two attempts,
/// best wins; the caller runs providers concurrently.
Future<int?> _dnsQuery(String ip) async {
  for (var attempt = 0; attempt < 2; attempt++) {
    final ms = await _dnsOnce(ip);
    if (ms != null) return ms;
  }
  return null;
}

Future<int?> _dnsOnce(String ip) async {
  RawDatagramSocket? sock;
  try {
    sock = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      0,
    ).timeout(const Duration(seconds: 3));
    final id = math.Random().nextInt(65536);
    final q = <int>[
      id >> 8,
      id & 0xFF,
      0x01,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      7,
      ...utf8.encode('example'),
      3,
      ...utf8.encode('com'),
      0,
      0x00,
      0x01,
      0x00,
      0x01,
    ];
    final sw = Stopwatch()..start();
    sock.send(q, InternetAddress(ip), 53);
    final done = Completer<int?>();
    final timer = Timer(const Duration(seconds: 3), () {
      if (!done.isCompleted) done.complete(null);
    });
    late StreamSubscription sub;
    sub = sock.listen((e) {
      if (e == RawSocketEvent.read) {
        final d = sock?.receive();
        // v10.1.12: verify the reply really is this resolver's
        // answer: source address, ID, QR bit, rcode 0, at least
        // one answer, question echo. DPI-injected or SERVFAIL
        // replies used to count as fast healthy DNS.
        if (d != null &&
            d.address.address == ip &&
            d.data.length >= 12 + 13 &&
            d.data[0] == (id >> 8) &&
            d.data[1] == (id & 0xFF) &&
            (d.data[2] & 0x80) != 0 &&
            (d.data[3] & 0x0F) == 0 &&
            ((d.data[6] << 8) | d.data[7]) >= 1 &&
            d.data[12] == 7) {
          if (!done.isCompleted) done.complete(sw.elapsedMilliseconds);
        }
      }
    });
    final r = await done.future;
    timer.cancel();
    await sub.cancel();
    return r;
  } catch (_) {
    return null;
  } finally {
    sock?.close();
  }
}

class DnsTestPage extends StatefulWidget {
  const DnsTestPage(this.s, {super.key});
  final Store s;
  @override
  State<DnsTestPage> createState() => _DnsTestState();
}

class _DnsTestState extends State<DnsTestPage> {
  final _throttle = _RebuildThrottle();
  final customCtl = TextEditingController();
  final entries = <DnsEntry>[...dnsProviderDefaults];
  final results = <String, int>{};
  bool testing = false;

  @override
  void dispose() {
    _throttle.dispose();
    customCtl.dispose();
    super.dispose();
  }

  Future<void> _testAll() async {
    setState(() {
      testing = true;
      results.clear();
    });
    try {
      await _runPool(entries, 13, (e) async {
        final ms = await _dnsQuery(e.ip);
        results[e.ip] = ms ?? -1;
        _throttle.poke(() {
          if (mounted) setState(() {});
        });
      });
    } finally {
      if (mounted) setState(() => testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final rows = [...entries];
    rows.sort((a, b) {
      final ma = results[a.ip], mb = results[b.ip];
      if (ma == null && mb == null) return 0;
      if (ma == null) return 1;
      if (mb == null) return -1;
      if (ma < 0 && mb < 0) return 0;
      if (ma < 0) return 1;
      if (mb < 0) return -1;
      return ma.compareTo(mb);
    });
    return Scaffold(
      appBar: AppBar(title: Text(s.t('dnstest'))),
      // Lazy rows: imported lists reach 100+ entries; a plain
      // ListView built and laid out every row on every rebuild.
      body: CustomScrollView(
        cacheExtent: 250,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    s.t('dnstest_d'),
                    style: TextStyle(color: mutedColor(context), fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: customCtl,
                          decoration: InputDecoration(
                            labelText: s.t('customdns'),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: () {
                          final v = customCtl.text.trim();
                          if (v.isEmpty || entries.any((e) => e.ip == v))
                            return;
                          if (!isValidIpv4(v)) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(s.t('invalidip'))),
                            );
                            return;
                          }
                          setState(() {
                            entries.add(DnsEntry(v, v));
                            customCtl.clear();
                          });
                        },
                        child: Text(s.t('addcustom')),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    icon: const Icon(Icons.speed),
                    label: Text(testing ? '...' : s.t('test')),
                    onPressed: testing ? null : _testAll,
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        icon: const Icon(Icons.file_upload_outlined, size: 18),
                        label: Text(s.t('importdns')),
                        onPressed: () async {
                          final text = await _pickTxt();
                          if (text == null || !mounted) return;
                          var added = 0;
                          for (final raw in text.split(RegExp(r'[\r\n]+'))) {
                            final line = raw.trim();
                            if (line.isEmpty) continue;
                            final parts = line.split(RegExp(r'\s+'));
                            String name, ip;
                            if (parts.length >= 2 && isValidIpv4(parts[1])) {
                              name = parts[0];
                              ip = parts[1];
                            } else if (isValidIpv4(parts[0])) {
                              name = parts[0];
                              ip = parts[0];
                            } else {
                              continue;
                            }
                            if (entries.any((e) => e.ip == ip)) continue;
                            entries.add(DnsEntry(name, ip));
                            added++;
                            if (added >= 100) break;
                          }
                          if (mounted) setState(() {});
                          if (mounted)
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('${s.t('added')}: $added'),
                              ),
                            );
                        },
                      ),
                      if (results.values.any((v) => v >= 0))
                        OutlinedButton.icon(
                          icon: const Icon(Icons.copy, size: 18),
                          label: Text(s.t('copyworking')),
                          onPressed: () {
                            final working =
                                entries
                                    .where((e) => (results[e.ip] ?? -1) >= 0)
                                    .toList()
                                  ..sort(
                                    (a, b) => results[a.ip]!.compareTo(
                                      results[b.ip]!,
                                    ),
                                  );
                            _copy(
                              context,
                              working
                                  .map(
                                    (e) =>
                                        '${e.name} ${e.ip} ${results[e.ip]} ms',
                                  )
                                  .join('\n'),
                              s.t('copy'),
                            );
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverList.builder(
              itemCount: rows.length,
              addAutomaticKeepAlives: false,
              itemBuilder: (_, i) {
                final e = rows[i];
                return ListTile(
                  dense: true,
                  title: Text(
                    e.name,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(e.ip),
                  trailing: results[e.ip] == null
                      ? null
                      : Text(
                          results[e.ip]! < 0
                              ? s.t('noreply')
                              : '${results[e.ip]} ms',
                          style: TextStyle(
                            color: results[e.ip]! < 0
                                ? dangerColor(context)
                                : (results[e.ip]! < 200
                                      ? connectedGreenColor(context)
                                      : (results[e.ip]! < 500
                                            ? amberColor(context)
                                            : warningColor(context))),
                          ),
                        ),
                  onTap: () => _copy(context, e.ip, s.t('copy')),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _DomResult {
  final bool ok;
  final int ms;
  final int? code;
  const _DomResult(this.ok, this.ms, this.code);
}

const defaultCheckDomains = [
  // AI
  'chatgpt.com',
  'claude.ai',
  'gemini.google.com',
  'perplexity.ai',
  'grok.com',
  'deepseek.com',
  'copilot.microsoft.com',
  'huggingface.co',
  // Social / messaging
  'telegram.org',
  'web.telegram.org',
  'instagram.com',
  'x.com',
  'whatsapp.com',
  'facebook.com',
  'threads.com',
  'tiktok.com',
  'discord.com',
  'reddit.com',
  'snapchat.com',
  'signal.org',
  'linkedin.com',
  'pinterest.com',
  'bsky.app',
  // Streaming / media
  'youtube.com',
  'netflix.com',
  'twitch.tv',
  'spotify.com',
  'soundcloud.com',
  'vimeo.com',
  'bbc.com',
  // Dev
  'github.com',
  'gitlab.com',
  'stackoverflow.com',
  'npmjs.com',
  'pypi.org',
  'docker.com',
  'vercel.com',
  'netlify.com',
  'nodejs.org',
  'developer.mozilla.org',
  'arxiv.org',
  // Google / cloud / everyday services
  'google.com',
  'mail.google.com',
  'drive.google.com',
  'play.google.com',
  'translate.google.com',
  'wikipedia.org',
  'cloudflare.com',
  'apple.com',
  'microsoft.com',
  'amazon.com',
  'aws.amazon.com',
  'digitalocean.com',
  'paypal.com',
  'dropbox.com',
  'zoom.us',
  'adobe.com',
  // Gaming
  'store.steampowered.com',
  'epicgames.com',
  'playstation.com',
  'xbox.com',
  // Domestic (Iran): if these answer and nothing above does,
  // the phone is on the national network only.
  'aparat.com',
  'digikala.com',
  'divar.ir',
  'snapp.ir',
  'varzesh3.com',
  'rubika.ir',
];

Future<_DomResult> _checkDomain(String d) async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  final sw = Stopwatch()..start();
  try {
    final req = await c.getUrl(Uri.parse('https://$d/'));
    req.followRedirects = false;
    req.headers.set(
      HttpHeaders.userAgentHeader,
      'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Mobile Safari/537.36',
    );
    req.headers.set(
      HttpHeaders.acceptHeader,
      'text/html,application/xhtml+xml',
    );
    final res = await req.close().timeout(const Duration(seconds: 6));
    // v10.1.12: headers only (ms = time to first response, not
    // full homepage download), and status-aware: an ISP block
    // page (403/451) is not "reachable". 2xx/3xx = reachable.
    final code = res.statusCode;
    unawaited(res.drain().catchError((_) => null));
    final ok = code >= 200 && code < 400;
    return _DomResult(ok, sw.elapsedMilliseconds, code);
  } catch (_) {
    return const _DomResult(false, -1, null);
  } finally {
    c.close(force: true);
  }
}

class DomainCheckPage extends StatefulWidget {
  const DomainCheckPage(this.s, {super.key});
  final Store s;
  @override
  State<DomainCheckPage> createState() => _DomainCheckState();
}

class _DomainCheckState extends State<DomainCheckPage> {
  final _throttle = _RebuildThrottle();
  final customCtl = TextEditingController();
  final domains = <String>[...defaultCheckDomains];
  final results = <String, _DomResult>{};
  bool testing = false;

  @override
  void dispose() {
    _throttle.dispose();
    customCtl.dispose();
    super.dispose();
  }

  Future<void> _testAll() async {
    setState(() {
      testing = true;
      results.clear();
    });
    try {
      await _runPool(domains, 12, (d) async {
        results[d] = await _checkDomain(d);
        _throttle.poke(() {
          if (mounted) setState(() {});
        });
      });
    } finally {
      if (mounted) setState(() => testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final rows = [...domains];
    rows.sort((a, b) {
      final ra = results[a], rb = results[b];
      if (ra == null && rb == null) return 0;
      if (ra == null) return 1;
      if (rb == null) return -1;
      if (ra.ok != rb.ok) return ra.ok ? -1 : 1;
      if (ra.ok) return ra.ms.compareTo(rb.ms);
      // Blocked rows: an HTTP answer (403/451) before silence.
      if ((ra.code == null) != (rb.code == null))
        return ra.code == null ? 1 : -1;
      return 0;
    });
    return Scaffold(
      appBar: AppBar(title: Text(s.t('domaincheck'))),
      // Lazy rows, same reason as the DNS page (70 defaults +
      // up to 200 imported domains).
      body: CustomScrollView(
        cacheExtent: 250,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    s.t('domaincheck_d'),
                    style: TextStyle(color: mutedColor(context), fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: customCtl,
                          decoration: InputDecoration(
                            labelText: s.t('customdomain'),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: () {
                          final v = normalizeDomainInput(customCtl.text);
                          if (v == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(s.t('invaliddomain'))),
                            );
                            return;
                          }
                          if (domains.contains(v)) return;
                          setState(() {
                            domains.add(v);
                            customCtl.clear();
                          });
                        },
                        child: Text(s.t('addcustom')),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    icon: const Icon(Icons.language_outlined),
                    label: Text(testing ? '...' : s.t('test')),
                    onPressed: testing ? null : _testAll,
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        icon: const Icon(Icons.file_upload_outlined, size: 18),
                        label: Text(s.t('importdomains')),
                        onPressed: () async {
                          final text = await _pickTxt();
                          if (text == null || !mounted) return;
                          var added = 0;
                          for (final raw in text.split(RegExp(r'[\s,;]+'))) {
                            final v = normalizeDomainInput(raw);
                            if (v == null || domains.contains(v)) continue;
                            domains.add(v);
                            added++;
                            if (added >= 200) break;
                          }
                          if (mounted) setState(() {});
                          if (mounted)
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('${s.t('added')}: $added'),
                              ),
                            );
                        },
                      ),
                      if (results.values.any((r) => r.ok))
                        OutlinedButton.icon(
                          icon: const Icon(Icons.copy, size: 18),
                          label: Text(s.t('copyhealthy')),
                          onPressed: () {
                            final ok =
                                domains
                                    .where((d) => results[d]?.ok == true)
                                    .toList()
                                  ..sort(
                                    (a, b) => results[a]!.ms.compareTo(
                                      results[b]!.ms,
                                    ),
                                  );
                            _copy(
                              context,
                              ok
                                  .map((d) => '$d ${results[d]!.ms} ms')
                                  .join('\n'),
                              s.t('copy'),
                            );
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverList.builder(
              itemCount: rows.length,
              addAutomaticKeepAlives: false,
              itemBuilder: (_, i) {
                final d = rows[i];
                return ListTile(
                  dense: true,
                  title: Text(
                    d,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  trailing: results[d] == null
                      ? null
                      : Text(
                          results[d]!.ok
                              ? '${s.t('reachable')} ${results[d]!.ms} ms (${results[d]!.code})'
                              : '${s.t('blocked')} (${results[d]!.code ?? s.t('noreply')})',
                          style: TextStyle(
                            color: results[d]!.ok
                                ? connectedGreenColor(context)
                                : dangerColor(context),
                          ),
                        ),
                  onTap: () => _copy(context, d, s.t('copy')),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Expands one-per-line IPs, dash ranges (a-b) and CIDR blocks into
/// individual IPv4 addresses, capped at 256 (a /24 is 254 hosts; a
/// careless /16 would otherwise produce 65k configs).
List<String> expandIps(String input) {
  final out = <String>[];
  final ipRe = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');
  int? parseIp(String v) {
    if (!ipRe.hasMatch(v)) return null;
    final p = v.split('.').map(int.tryParse).toList();
    if (p.any((e) => e == null || e > 255)) return null;
    return (p[0]! << 24) | (p[1]! << 16) | (p[2]! << 8) | p[3]!;
  }

  String fmt(int v) =>
      '${(v >> 24) & 0xFF}.${(v >> 16) & 0xFF}.${(v >> 8) & 0xFF}.${v & 0xFF}';
  for (final token
      in input.split(RegExp(r'[\s,;]+')).where((e) => e.isNotEmpty)) {
    if (out.length >= 256) break;
    if (token.contains('/')) {
      final parts = token.split('/');
      final base = parseIp(parts[0]);
      final prefix = parts.length > 1 ? int.tryParse(parts[1]) : null;
      if (base == null || prefix == null || prefix < 24 || prefix > 32)
        continue;
      final count = 1 << (32 - prefix);
      final mask = 0xFFFFFFFF << (32 - prefix);
      final net = base & mask;
      final start = count > 2 ? 1 : 0;
      final end = count > 2 ? count - 1 : count;
      for (var i = start; i < end && out.length < 256; i++) {
        out.add(fmt(net + i));
      }
      continue;
    }
    if (token.contains('-')) {
      final parts = token.split('-');
      if (parts.length != 2) continue;
      final a = parseIp(parts[0].trim());
      final b = parseIp(parts[1].trim());
      if (a == null || b == null || b < a) continue;
      for (var v = a; v <= b && out.length < 256; v++) {
        out.add(fmt(v));
      }
      continue;
    }
    if (parseIp(token) != null) out.add(token);
  }
  return out;
}

class VlessModifierPage extends StatefulWidget {
  const VlessModifierPage(this.s, {super.key});
  final Store s;
  @override
  State<VlessModifierPage> createState() => _VlessModifierState();
}

class _VlessModifierState extends State<VlessModifierPage> {
  final cfgCtl = TextEditingController();
  final ipsCtl = TextEditingController();
  List<String> outputs = [];
  String outputsJoined = '';
  String note = '';

  @override
  void dispose() {
    cfgCtl.dispose();
    ipsCtl.dispose();
    super.dispose();
  }

  void _generate() {
    final s = widget.s;
    final cfg = cfgCtl.text.trim();
    final u = Uri.tryParse(cfg);
    if (cfg.isEmpty ||
        u == null ||
        (u.scheme != 'vless' && u.scheme != 'trojan') ||
        u.host.isEmpty ||
        u.userInfo.isEmpty) {
      setState(() {
        outputs = [];
        outputsJoined = '';
        note = s.t('invalidconfig');
      });
      return;
    }
    final ips = expandIps(ipsCtl.text);
    setState(() {
      // applyFronting preserves SNI/Host; a naive host swap
      // generated dead links when the host was a domain.
      outputs = ips
          .map((ip) => applyFronting(cfg, ip: ip, host: ''))
          .toSet()
          .toList();
      // Joined once here, not on every build.
      outputsJoined = outputs.join('\n');
      note = '${outputs.length} ${s.t('configs')}';
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return Scaffold(
      appBar: AppBar(title: Text(s.t('vlessmod'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            s.t('vlessmod_d'),
            style: TextStyle(color: mutedColor(context), fontSize: 12),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: cfgCtl,
            minLines: 3,
            maxLines: 6,
            decoration: InputDecoration(
              labelText: s.t('pasteconfig'),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: ipsCtl,
            minLines: 3,
            maxLines: 6,
            decoration: InputDecoration(
              labelText: s.t('iplist'),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            icon: const Icon(Icons.swap_horiz_outlined),
            label: Text(s.t('generate')),
            onPressed: _generate,
          ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                note,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          if (outputs.isNotEmpty) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.copy, size: 18),
              label: Text(s.t('copy')),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: outputsJoined));
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(s.t('copy'))));
              },
            ),
            const SizedBox(height: 8),
            SelectableText(outputsJoined, style: const TextStyle(fontSize: 12)),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- base64 codec

/// v10.1.7: Base64 encode/decode for any text, link or config,
/// both directions, in Tools. Decode accepts standard and
/// URL-safe alphabets and repairs missing padding, so pasted
/// encoded config blobs decode even when they were wrapped or
/// copied without padding. The result is selectable and
/// copyable; nothing is sent anywhere.
class CodecPage extends StatefulWidget {
  const CodecPage(this.s, {super.key});
  final Store s;
  @override
  State<CodecPage> createState() => _CodecState();
}

class _CodecState extends State<CodecPage> {
  final inCtl = TextEditingController();
  String out = '';
  String err = '';
  bool decode = true;

  @override
  void dispose() {
    inCtl.dispose();
    super.dispose();
  }

  void _run() {
    final text = inCtl.text.trim();
    if (text.isEmpty) {
      setState(() {
        out = '';
        err = '';
      });
      return;
    }
    if (decode) {
      final d = decodeBase64Loose(text);
      setState(() {
        out = d ?? '';
        err = d == null ? widget.s.t('codec_invalid') : '';
      });
    } else {
      setState(() {
        out = base64.encode(utf8.encode(inCtl.text));
        err = '';
      });
    }
  }

  void _clear() {
    inCtl.clear();
    setState(() {
      out = '';
      err = '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return Scaffold(
      appBar: AppBar(title: Text(s.t('cat_codec'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Expanded(
                child: decode
                    ? FilledButton.icon(
                        icon: const Icon(Icons.lock_open_outlined, size: 18),
                        label: Text(s.t('codec_decode')),
                        onPressed: () => setState(() => decode = true),
                      )
                    : OutlinedButton.icon(
                        icon: const Icon(Icons.lock_open_outlined, size: 18),
                        label: Text(s.t('codec_decode')),
                        onPressed: () => setState(() => decode = true),
                      ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: !decode
                    ? FilledButton.icon(
                        icon: const Icon(Icons.lock_outlined, size: 18),
                        label: Text(s.t('codec_encode')),
                        onPressed: () => setState(() => decode = false),
                      )
                    : OutlinedButton.icon(
                        icon: const Icon(Icons.lock_outlined, size: 18),
                        label: Text(s.t('codec_encode')),
                        onPressed: () => setState(() => decode = false),
                      ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: inCtl,
            minLines: 4,
            maxLines: 12,
            decoration: InputDecoration(
              labelText: s.t('codec_input'),
              border: const OutlineInputBorder(),
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  icon: const Icon(Icons.swap_horiz_outlined, size: 18),
                  label: Text(
                    decode ? s.t('codec_decode') : s.t('codec_encode'),
                  ),
                  onPressed: _run,
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.clear, size: 18),
                label: Text(s.t('codec_clear')),
                onPressed: _clear,
              ),
            ],
          ),
          if (err.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                err,
                style: TextStyle(
                  color: dangerColor(context),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          if (out.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              s.t('codec_output'),
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                border: Border.all(color: mutedColor(context)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(out, style: const TextStyle(fontSize: 13)),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.copy, size: 18),
              label: Text(s.t('codec_copy')),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: out));
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(s.t('copied'))));
              },
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- leak test

/// v10.1.8: leak test + kill-switch guide, in Tools. The real
/// IP is fetched directly: the app itself bypasses its own
/// tunnel (it is in the blocked-apps list), so this fetch
/// always shows the phone's real IP, connected or not. The
/// exit IP comes from the engine session (tunnel-measured geo
/// only), never from this direct fetch. The verdict
/// is IP-based only (see leakVerdict); the DNS section only
/// lists what the connected config declares. The kill switch
/// itself is Android's system setting — the page opens that
/// screen, because no app can flip or read those toggles.
class LeakTestPage extends StatefulWidget {
  const LeakTestPage(this.s, {super.key});
  final Store s;
  @override
  State<LeakTestPage> createState() => _LeakState();
}

class _LeakState extends State<LeakTestPage> {
  String realIp = '';
  bool fetching = false;

  @override
  void initState() {
    super.initState();
    _fetchRealIp();
  }

  Future<void> _fetchRealIp() async {
    if (fetching) return;
    setState(() => fetching = true);
    try {
      await _fetchRealIpRun();
    } finally {
      if (mounted) setState(() => fetching = false);
    }
  }

  Future<void> _fetchRealIpRun() async {
    var ip = '';
    for (final url in [
      'https://ipwho.is/',
      'https://api.ipify.org?format=json',
    ]) {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
      try {
        final res = await () async {
          final r = await (await c.getUrl(Uri.parse(url))).close();
          final body = await r.transform(utf8.decoder).join();
          return (r.statusCode, jsonDecode(body));
        }().timeout(const Duration(seconds: 8));
        final r = res.$1;
        final j = res.$2;
        // ipwho.is reports failure as HTTP 200 + success:false;
        // only a real ip field counts, anything else falls
        // through to the next endpoint instead of posing as data.
        if (r == 200 &&
            j is Map &&
            j['success'] != false &&
            '${j['ip'] ?? ''}'.isNotEmpty) {
          ip = '${j['ip']}';
          break;
        }
      } catch (_) {
        // try the next endpoint
      } finally {
        c.close(force: true);
      }
    }
    if (mounted) setState(() => realIp = ip);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return Scaffold(
      appBar: AppBar(title: Text(s.t('cat_leak'))),
      body: ListenableBuilder(
        listenable: s,
        builder: (_, _) {
          final e = s.engine.state;
          final engOn = e.phase == Phase.connected;
          final psiOn = s.psiphon.state.phase == PsiphonPhase.connected;
          final connected = engOn || psiOn;
          final exitIp = engOn
              ? (e.exitIp ?? '')
              : (psiOn ? (s.psiphon.state.exitIp ?? '') : '');
          final exitLoc = engOn
              ? (e.location ?? '')
              : (psiOn ? (s.psiphon.state.location ?? '') : '');
          // Only an exit IP measured THROUGH the tunnel can
          // pass; an unknown exit stays unknown, never a fake
          // pass.
          final measuredExit = engOn
              ? (e.exitIpMeasured ? exitIp : '')
              : exitIp;
          final verdict = leakVerdict(
            connected: connected,
            realIp: realIp,
            exitIp: measuredExit,
          );
          final vColor = verdict == 'leak_ok'
              ? Colors.green
              : verdict == 'leak_warn'
              ? dangerColor(context)
              : verdict == 'leak_off'
              ? mutedColor(context)
              : amberColor(context);
          final dns = s.connectedDnsServers();
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              s.t('leak_realip'),
                              style: TextStyle(color: mutedColor(context)),
                            ),
                          ),
                          if (fetching)
                            const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          else
                            TextButton(
                              onPressed: _fetchRealIp,
                              child: Text(s.t('leak_refresh')),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        realIp.isEmpty ? '-' : realIp,
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 16,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        s.t('leak_exitip'),
                        style: TextStyle(color: mutedColor(context)),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        exitIp.isEmpty ? '-' : exitIp,
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 16,
                        ),
                      ),
                      if (exitLoc.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            exitLoc,
                            style: TextStyle(color: mutedColor(context)),
                          ),
                        ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: vColor.withOpacity(.15),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          s.t(verdict),
                          style: TextStyle(
                            color: vColor,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t('leak_dns'),
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        connected
                            ? (dns.isEmpty
                                  ? s.t('leak_dns_none')
                                  : dns.join(', '))
                            : s.t('leak_noconfig'),
                        style: TextStyle(color: mutedColor(context)),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t('kill_title'),
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 8),
                      Text(s.t('kill_d')),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        icon: const Icon(Icons.shield_outlined, size: 18),
                        label: Text(s.t('kill_open')),
                        onPressed: () async {
                          final ok = await Native.openVpnSettings();
                          if (!ok && context.mounted)
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(s.t('kill_openfail'))),
                            );
                        },
                      ),
                      const SizedBox(height: 8),
                      Text(
                        s.t('kill_note'),
                        style: TextStyle(
                          color: mutedColor(context),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// TCP port checker: real socket connects with timing.
class PortCheckPage extends StatefulWidget {
  const PortCheckPage(this.s, {super.key});
  final Store s;
  @override
  State<PortCheckPage> createState() => _PortCheckState();
}

class _PortCheckState extends State<PortCheckPage> {
  final _throttle = _RebuildThrottle();
  final hostCtl = TextEditingController(text: '1.1.1.1');
  final portsCtl = TextEditingController(text: '443, 80, 53, 853, 8443, 2053');
  final results = <int, int>{};
  bool busy = false;

  Future<void> _run() async {
    final host = normalizeDomainInput(hostCtl.text) ?? hostCtl.text.trim();
    final ports = portsCtl.text
        .split(RegExp(r'[^0-9]+'))
        .map(int.tryParse)
        .whereType<int>()
        .where((p) => p > 0 && p < 65536)
        .toSet()
        .take(32)
        .toList();
    if (host.isEmpty || ports.isEmpty || busy) return;
    setState(() {
      busy = true;
      results.clear();
    });
    try {
      await Future.wait(
        ports.map((port) async {
          final sw = Stopwatch()..start();
          try {
            final sock = await Socket.connect(
              host,
              port,
              timeout: const Duration(seconds: 4),
            );
            sock.destroy();
            results[port] = sw.elapsedMilliseconds;
          } catch (_) {
            results[port] = -1;
          }
          _throttle.poke(() {
            if (mounted) setState(() {});
          });
        }),
      );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    _throttle.dispose();
    hostCtl.dispose();
    portsCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final ports = results.keys.toList()..sort();
    return Scaffold(
      appBar: AppBar(title: Text(s.t('portcheck'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            s.t('portcheck_d'),
            style: TextStyle(color: mutedColor(context)),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: hostCtl,
            decoration: InputDecoration(labelText: s.t('host')),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: portsCtl,
            decoration: InputDecoration(labelText: s.t('ports')),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: busy ? null : _run,
            icon: busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.radar),
            label: Text(s.t('check')),
          ),
          const SizedBox(height: 12),
          for (final port in ports)
            Card(
              child: ListTile(
                leading: Icon(
                  results[port]! >= 0 ? Icons.check_circle : Icons.cancel,
                  color: results[port]! >= 0 ? Colors.green : Colors.red,
                ),
                title: Text('$port'),
                trailing: Text(
                  results[port]! >= 0
                      ? '${s.t('open')} · ${results[port]} ms'
                      : s.t('closed'),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Two-hop chain: pick entry + exit from own/sub configs.
class ChainPage extends StatefulWidget {
  const ChainPage(this.s, {super.key});
  final Store s;
  @override
  State<ChainPage> createState() => _ChainState();
}

class _ChainState extends State<ChainPage> {
  String? entry, exit;
  bool busy = false;

  // Perf: links/labels/items are computed once and cached.
  // The old getter re-deduped every personal+sub config on
  // each access and label() ran core.parse() per config for
  // BOTH pickers on every build — with big subscriptions that
  // is thousands of parses just to open the page. The cache
  // is dropped after a clipboard import (the only way the
  // config set changes while this page is open).
  List<String>? _links;
  List<DropdownMenuItem<String>>? _items;
  final _labels = <String, String>{};

  List<String> get links {
    final hit = _links;
    if (hit != null) return hit;
    final seen = <String>{};
    final out = <String>[];
    for (final l in [
      ...widget.s.personalLinks,
      for (final v in widget.s.subLinks.values) ...v,
    ]) {
      if (seen.add(l)) out.add(l);
    }
    return _links = out;
  }

  String label(String l) {
    final hit = _labels[l];
    if (hit != null) return hit;
    final String r;
    if (l.startsWith('json:')) {
      final cfg = decodeJsonLink(l);
      r = cfg == null ? 'JSON' : 'JSON ${jsonConfigName(cfg)}';
    } else {
      final remark = widget.s.core.parse(l)?.remark ?? '';
      if (remark.isNotEmpty) {
        r = remark;
      } else {
        final u = Uri.tryParse(l);
        r = (u != null && u.host.isNotEmpty)
            ? '${u.scheme} ${u.host}:${u.port}'
            : l.split('://').first;
      }
    }
    return _labels[l] = r;
  }

  Widget picker(String title, String? value, ValueChanged<String?> onChanged) =>
      DropdownButtonFormField<String>(
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(
          labelText: title,
          border: const OutlineInputBorder(),
        ),
        // One shared item list for both pickers.
        items: _items ??= links
            .map(
              (l) => DropdownMenuItem(
                value: l,
                child: Text(label(l), overflow: TextOverflow.ellipsis),
              ),
            )
            .toList(),
        onChanged: onChanged,
      );

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return Scaffold(
      appBar: AppBar(title: Text(s.t('chain'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(s.t('chain_d')),
          const SizedBox(height: 16),
          if (links.length < 2)
            Text(s.t('chain_bad'))
          else ...[
            picker(s.t('chain_entry'), entry, (v) => setState(() => entry = v)),
            const SizedBox(height: 12),
            const Icon(Icons.arrow_downward),
            const SizedBox(height: 12),
            picker(s.t('chain_exit'), exit, (v) => setState(() => exit = v)),
            const SizedBox(height: 20),
            FilledButton.icon(
              icon: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.link),
              label: Text(s.t('chain_connect')),
              onPressed: busy || entry == null || exit == null || entry == exit
                  ? null
                  : () async {
                      setState(() => busy = true);
                      try {
                        final ok = await s.connectChain(entry!, exit!);
                        if (!ok && mounted && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(s.t('chain_bad'))),
                          );
                        }
                      } finally {
                        if (mounted) setState(() => busy = false);
                      }
                    },
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.share_outlined, size: 18),
                  label: Text(
                    shareTr(s, 'Export chain link', 'خروجی لینک زنجیره'),
                  ),
                  onPressed: entry == null || exit == null || entry == exit
                      ? null
                      : () {
                          final link = s.chainShareLink(
                            entry!,
                            exit!,
                            name: '${label(entry!)} → ${label(exit!)}',
                          );
                          if (link == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(s.t('chain_bad'))),
                            );
                          } else {
                            showShareLinkSheet(
                              context,
                              s,
                              title: s.t('chain'),
                              link: link,
                            );
                          }
                        },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                  label: Text(
                    shareTr(
                      s,
                      'Save chain to Servers',
                      'ذخیره زنجیره در سرورها',
                    ),
                  ),
                  onPressed: entry == null || exit == null || entry == exit
                      ? null
                      : () {
                          final r = s.saveChainConfig(entry!, exit!);
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                r < 0
                                    ? s.t('chain_bad')
                                    : r == 0
                                    ? shareTr(
                                        s,
                                        'Already in Servers',
                                        'از قبل در سرورها هست',
                                      )
                                    : '${s.t('added')}: 1',
                              ),
                            ),
                          );
                        },
                ),
              ],
            ),
          ],
          const SizedBox(height: 16),
          OutlinedButton.icon(
            icon: const Icon(Icons.content_paste, size: 18),
            label: Text(
              shareTr(
                s,
                'Import chain link from clipboard',
                'وارد کردن لینک زنجیره از کلیپ‌بورد',
              ),
            ),
            onPressed: () async {
              final text = (await Clipboard.getData('text/plain'))?.text ?? '';
              final r = s.importShareText(text);
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    r.configs > 0
                        ? '${s.t('added')}: ${r.configs}'
                        : shareTr(
                            s,
                            'No chain link imported',
                            'لینک زنجیره‌ای وارد نشد',
                          ),
                  ),
                ),
              );
              if (mounted) {
                // Import may have added configs: drop the cache.
                _links = null;
                _items = null;
                setState(() {});
              }
            },
          ),
        ],
      ),
    );
  }
}

/// IP location lookup tool: enter any IPv4/IPv6, get
/// country/city/region + ISP/org/timezone/flag from several
/// independent sources (plurality consensus for country/city,
/// richest record for details). Copyable result.
class IpLookupPage extends StatefulWidget {
  const IpLookupPage(this.s, {super.key});
  final Store s;
  @override
  State<IpLookupPage> createState() => _IpLookupState();
}

class _IpLookupState extends State<IpLookupPage> {
  final _ctl = TextEditingController();
  bool _busy = false;
  String _error = '';
  Map<String, String> _r = {};

  String _tr(String en, String fa) => widget.s.fa ? fa : en;

  Future<Map<String, dynamic>?> _get(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final res = await (await c.getUrl(Uri.parse(url)))
          .close()
          .timeout(const Duration(seconds: 9));
      if (res.statusCode != 200) return null;
      final body = await res.transform(utf8.decoder).join();
      final j = jsonDecode(body);
      return j is Map<String, dynamic> ? j : null;
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  Future<void> _lookup() async {
    final ip = _ctl.text.trim();
    if (InternetAddress.tryParse(ip) == null) {
      setState(() => _error = _tr('Enter a valid IP address.', 'یه آی‌پی معتبر وارد کن.'));
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
      _r = {};
    });
    final urls = [
      'http://ip-api.com/json/$ip?fields=status,country,countryCode,regionName,city,timezone,isp,org,as,query',
      'https://ipwho.is/$ip',
      'https://ipapi.co/$ip/json/',
      'https://api.db-ip.com/v2/free/$ip',
      'https://freeipapi.com/api/json/$ip',
    ];
    final answers = await Future.wait(urls.map(_get));
    final rows = <Map<String, String>>[];
    for (final j in answers) {
      if (j == null || j['success'] == false || j['status'] == 'fail') continue;
      String v(List<String> ks) {
        for (final k in ks) {
          final x = j[k];
          if (x != null && '$x'.isNotEmpty && '$x' != 'null') return '$x';
        }
        // Nested: ipwho.is connection/timezone objects.
        for (final k in ks) {
          final parts = k.split('.');
          if (parts.length == 2 && j[parts[0]] is Map) {
            final x = (j[parts[0]] as Map)[parts[1]];
            if (x != null && '$x'.isNotEmpty) return '$x';
          }
        }
        return '';
      }

      final cc = v(['countryCode', 'country_code', 'country_code2', 'countryCode2']);
      if (cc.length != 2) continue;
      rows.add({
        'country': v(['country', 'country_name', 'countryName']),
        'cc': cc.toUpperCase(),
        'region': v(['regionName', 'region', 'region_name', 'stateProv']),
        'city': v(['city', 'cityName']),
        'timezone': v(['timezone', 'timeZone', 'timezone.id']),
        'isp': v(['isp', 'connection.isp']),
        'org': v(['org', 'connection.org', 'organization']),
        'asn': v(['as', 'asn', 'connection.asn']),
      });
    }
    if (!mounted) return;
    if (rows.isEmpty) {
      setState(() {
        _busy = false;
        _error = _tr('No source answered for this IP. Try again.', 'هیچ منبعی واسه این آی‌پی جواب نداد. دوباره بزن.');
      });
      return;
    }
    String mode(String k) {
      final counts = <String, int>{};
      var best = '', bestN = 0;
      for (final r in rows) {
        final x = (r[k] ?? '').trim();
        if (x.isEmpty) continue;
        final n = (counts[x] ?? 0) + 1;
        counts[x] = n;
        if (n > bestN) {
          best = x;
          bestN = n;
        }
      }
      return best;
    }

    // Richest record from the winning country fills details.
    final cc = mode('cc');
    final win = rows.where((r) => r['cc'] == cc).toList()
      ..sort((a, b) => b.values.where((x) => x.isNotEmpty).length
          .compareTo(a.values.where((x) => x.isNotEmpty).length));
    String pick(String k) {
      final m = mode(k);
      if (m.isNotEmpty) return m;
      for (final r in win) {
        if ((r[k] ?? '').isNotEmpty) return r[k]!;
      }
      return '';
    }

    setState(() {
      _busy = false;
      _r = {
        'ip': ip,
        'country': pick('country'),
        'cc': cc,
        'region': pick('region'),
        'city': pick('city'),
        'timezone': pick('timezone'),
        'isp': pick('isp'),
        'org': pick('org'),
        'asn': pick('asn'),
        'sources': '${rows.length}',
      };
    });
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = _r;
    Widget row(String label, String value) => value.isEmpty
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 110,
                  child: Text(label, style: TextStyle(color: mutedColor(context))),
                ),
                Expanded(
                  child: SelectableText(
                    value,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.copy_outlined, size: 18),
                  tooltip: _tr('Copy', 'کپی'),
                  onPressed: () => _copy(context, value, _tr('Copied', 'کپی شد')),
                ),
              ],
            ),
          );
    final summary = r.isEmpty
        ? ''
        : [
            r['ip'],
            [r['city'], r['region'], r['country']]
                .where((x) => (x ?? '').isNotEmpty)
                .join(', '),
            if ((r['isp'] ?? '').isNotEmpty) 'ISP: ${r['isp']}',
            if ((r['org'] ?? '').isNotEmpty) 'Org: ${r['org']}',
            if ((r['timezone'] ?? '').isNotEmpty) 'Timezone: ${r['timezone']}',
          ].join('\n');
    return Scaffold(
      appBar: AppBar(title: Text(_tr('IP location lookup', 'موقعیت آی‌پی'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  TextField(
                    controller: _ctl,
                    keyboardType: TextInputType.text,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: _tr('IP address', 'آدرس آی‌پی'),
                      hintText: '8.8.8.8',
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.content_paste_outlined),
                        tooltip: _tr('Paste', 'چسباندن'),
                        onPressed: () async {
                          final d = await Clipboard.getData('text/plain');
                          if (d?.text != null) _ctl.text = d!.text!.trim();
                        },
                      ),
                    ),
                    onSubmitted: (_) => _lookup(),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _busy ? null : _lookup,
                      icon: _busy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.travel_explore_outlined),
                      label: Text(_tr('Look up', 'جستجو')),
                    ),
                  ),
                  if (_error.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(_error, style: TextStyle(color: dangerColor(context))),
                  ],
                ],
              ),
            ),
          ),
          if (r.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        // Clean real flag (Iran = Lion and Sun).
                        FlagChip((r['cc'] ?? '').toLowerCase(), width: 64),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SelectableText(
                                [r['city'], r['country']]
                                    .where((x) => (x ?? '').isNotEmpty)
                                    .join(', '),
                                style: const TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              SelectableText(
                                r['ip'] ?? '',
                                style: TextStyle(color: mutedColor(context)),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.copy_all_outlined),
                          tooltip: _tr('Copy all', 'کپی همه'),
                          onPressed: () =>
                              _copy(context, summary, _tr('Copied', 'کپی شد')),
                        ),
                      ],
                    ),
                    const Divider(height: 28),
                    row(_tr('Country', 'کشور'), '${r['country']} (${r['cc']})'),
                    row(_tr('Region', 'استان/ایالت'), r['region'] ?? ''),
                    row(_tr('City', 'شهر'), r['city'] ?? ''),
                    row('ISP', r['isp'] ?? ''),
                    row(_tr('Organization', 'سازمان'), r['org'] ?? ''),
                    row('ASN', r['asn'] ?? ''),
                    row(_tr('Timezone', 'منطقه زمانی'), r['timezone'] ?? ''),
                    row(_tr('Sources', 'منابع'), r['sources'] ?? ''),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
