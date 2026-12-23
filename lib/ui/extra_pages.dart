// Advanced pages: full Psiphon Settings, extra tools (ads /
// malicious blocking, geo assets, anti-censorship refresh, free
// configs, WARP/MASQUE entries, YouTube split), DNS Scanner and
// IP Scanner. Glass style + EN/FA literals, matching the app.
//
// Every control here is wired to a real mechanism (see
// extra_settings.dart / ip_scanner.dart / store extra methods);
// scope limits are written on the page itself, in both
// languages, instead of being hidden.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard;

import '../app/store.dart';
import '../engine/edge_scanner.dart';
import '../engine/extra_settings.dart';
import '../engine/ip_scanner.dart';
import '../engine/psiphon_engine.dart';
import '../engine/psiphon_wild.dart';
import '../engine/warp.dart'
    show WarpOptions, parseWarpReserved, parseWireGuardConfig;
import 'pages.dart'
    show
        FlagChip,
        GlassCard,
        PsiphonSetupPage,
        copyText,
        startWildToHome,
        toast;
import 'theme_colors.dart';

String _tr(Store s, String en, String fa) => s.fa ? fa : en;

bool _anyConnected(Store s) =>
    s.engine.state.phase.name == 'connected' ||
    s.psiphon.state.phase == PsiphonPhase.connected ||
    s.psiComboActive;

/// Settings changed while connected do not rebuild the live
/// tunnel; say so instead of letting the user believe the
/// running connection already uses the new value.
void _nextConnectNotice(BuildContext context, Store s) {
  if (!_anyConnected(s)) return;
  toast(
    context,
    _tr(
      s,
      'Saved — applies on next connect',
      'ذخیره شد — از اتصال بعدی اعمال می‌شود',
    ),
  );
}

Future<bool> _confirmX(
  BuildContext context,
  Store s,
  String en,
  String fa,
) async =>
    (await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(_tr(s, en, fa)),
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

/// Perf: coalesces scanner-progress rebuilds (see the same
/// helper in net_tools.dart). Scanners complete dozens of
/// probes a second; each one used to setState + re-sort +
/// rebuild the whole results list.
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
    _timer = Timer(const Duration(milliseconds: 200), () {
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

/// Probes ride the active tunnel when one is up, which would
/// measure the tunnel, not the scanned IP/DNS. Warn, never hide.
void _warnIfTunnelUp(BuildContext context, Store s) {
  if (s.phase.name == 'connected' ||
      s.psiphon.state.phase == PsiphonPhase.connected) {
    toast(
      context,
      _tr(
        s,
        'A tunnel is connected: probes may ride it. Disconnect for clean results.',
        'یک تونل وصل است: تست‌ها ممکن است از داخل آن بروند. برای نتیجه تمیز قطع کن.',
      ),
    );
  }
}

Widget _section(
  BuildContext context,
  Store s,
  IconData icon,
  String en,
  String fa,
  List<Widget> children,
) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: GlassCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _tr(s, en, fa),
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 16,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );
}

Widget _hint(Store s, String en, String fa) => Builder(
  builder: (context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      _tr(s, en, fa),
      style: TextStyle(color: mutedColor(context), fontSize: 12),
    ),
  ),
);

Widget _switch(
  Store s,
  String en,
  String fa,
  bool value,
  ValueChanged<bool> onChanged, {
  String? subEn,
  String? subFa,
}) {
  return SwitchListTile(
    contentPadding: EdgeInsets.zero,
    dense: true,
    title: Text(_tr(s, en, fa)),
    subtitle: subEn == null
        ? null
        : Text(
            _tr(s, subEn, subFa ?? subEn),
            style: const TextStyle(fontSize: 12),
          ),
    value: value,
    onChanged: onChanged,
  );
}

// ------------------------------------------------------------------
// Psiphon Settings (full)
// ------------------------------------------------------------------

class PsiphonSettingsPage extends StatefulWidget {
  const PsiphonSettingsPage(this.s, {super.key});
  final Store s;
  @override
  State<PsiphonSettingsPage> createState() => _PsiphonSettingsState();
}

class _PsiphonSettingsState extends State<PsiphonSettingsPage> {
  Store get s => widget.s;
  ExtraSettings get x => s.extra;
  late final _socksCtl = TextEditingController(text: '${x.psiSocksPort}');
  late final _httpCtl = TextEditingController(text: '${x.psiHttpPort}');
  late final _cdnIpsCtl = TextEditingController(text: x.cdnIps.join('\n'));
  late final _sniCtl = TextEditingController(text: x.sniName);
  final _passCtl = TextEditingController();
  final _aesImportCtl = TextEditingController();
  List<String> _generated = [];

  @override
  void dispose() {
    _socksCtl.dispose();
    _httpCtl.dispose();
    _cdnIpsCtl.dispose();
    _sniCtl.dispose();
    _passCtl.dispose();
    _aesImportCtl.dispose();
    super.dispose();
  }

  void _save() {
    s.save();
    setState(() {});
  }

  String _countryValue() {
    final codes = livePsiRegions.isEmpty
        ? psiCountries.keys.toList()
        : livePsiRegions.where(psiCountries.containsKey).toList();
    return codes.contains(s.psiCountry) ? s.psiCountry : '';
  }

  List<String> _generate() {
    x.cdnIps = parseCdnIps(_cdnIpsCtl.text);
    x.sniName = _sniCtl.text.trim();
    final links = generateCdnLinks(baseLinks: s.cdnBaseLinks(), s: x);
    s.save();
    setState(() => _generated = links);
    return links;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_tr(s, 'Psiphon Settings', 'تنظیمات سایفون'))),
      body: ListenableBuilder(
        listenable: s,
        builder: (ctx, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Mode + country (real flags), applied immediately.
            _section(ctx, s, Icons.public, 'Mode & country', 'حالت و کشور', [
              Wrap(
                spacing: 8,
                children: [
                  for (final m in ['vpn', 'proxy', 'combo'])
                    ChoiceChip(
                      label: Text(s.t('psi_mode_$m')),
                      selected: s.psiMode == m,
                      onSelected: (_) {
                        s.psiMode = m;
                        _save();
                        _nextConnectNotice(ctx, s);
                      },
                    ),
                ],
              ),
              const SizedBox(height: 10),
              DropdownButton<String>(
                value: _countryValue(),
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
                  if (v != null) {
                    s.psiCountry = v;
                    _save();
                    _nextConnectNotice(ctx, s);
                  }
                },
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.tune, size: 18),
                label: Text(
                  _tr(
                    s,
                    'Combo configs, custom proxy, volunteer relay, setup link',
                    'کانفیگ‌های ترکیبی، پروکسی سفارشی، رله داوطلبانه، لینک تنظیمات',
                  ),
                ),
                onPressed: () => Navigator.push(
                  ctx,
                  MaterialPageRoute(builder: (_) => PsiphonSetupPage(s)),
                ),
              ),
            ]),

            // Protocol select + Wild toggle.
            _section(ctx, s, Icons.hub_outlined, 'Protocol', 'پروتکل', [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final f in const [
                    ('all', 'All', 'همه'),
                    ('direct', 'Direct', 'مستقیم'),
                    ('inproxy', 'Volunteer relay', 'رله داوطلبانه'),
                    ('meek', 'Fronted (meek)', 'فرانت‌شده'),
                    ('custom', 'Custom', 'سفارشی'),
                  ])
                    ChoiceChip(
                      label: Text(_tr(s, f.$2, f.$3)),
                      selected: x.psiProtocolFamily == f.$1,
                      onSelected: (_) {
                        x.psiProtocolFamily = f.$1;
                        _save();
                        _nextConnectNotice(ctx, s);
                      },
                    ),
                ],
              ),
              if (x.psiProtocolFamily == 'custom') ...[
                const SizedBox(height: 8),
                _hint(
                  s,
                  'Pick the exact tunnel protocols. Empty = all.',
                  'پروتکل‌های دقیق تونل را انتخاب کن. خالی یعنی همه.',
                ),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final p in kPsiAllProtocols)
                      FilterChip(
                        label: Text(p, style: const TextStyle(fontSize: 11)),
                        selected: x.psiProtocols.contains(p),
                        onSelected: (v) {
                          if (v) {
                            x.psiProtocols.add(p);
                          } else {
                            x.psiProtocols.remove(p);
                          }
                          _save();
                        },
                      ),
                  ],
                ),
              ],
              _switch(
                s,
                'Wild on connect',
                'وحشی هنگام اتصال',
                x.psiWild,
                (v) {
                  x.psiWild = v;
                  _save();
                  // Enabling Wild goes straight Home in the
                  // connecting state and starts the sweep;
                  // turning it off just saves the preference.
                  if (v && !s.wildRunning) startWildToHome(ctx, s);
                },
                subEn: 'A Psiphon connect sweeps protocol families x regions; first real traffic wins.',
                subFa: 'اتصال سایفون خانواده‌های پروتکل و منطقه‌ها را یکی‌یکی امتحان می‌کند؛ اولین ترافیک واقعی برنده است.',
              ),
              if (s.wildRunning || s.wildStatus.isNotEmpty)
                Text(
                  s.wildStatus,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton.icon(
                    icon: const Icon(Icons.pets, size: 18),
                    label: Text(_tr(s, 'Start Wild now', 'وحشی را شروع کن')),
                    onPressed: s.wildRunning
                        ? null
                        : () => startWildToHome(ctx, s),
                  ),
                  if (s.wildRunning)
                    OutlinedButton.icon(
                      icon: const Icon(Icons.stop_circle_outlined, size: 18),
                      label: Text(s.t('stop')),
                      onPressed: s.stopWild,
                    ),
                ],
              ),
            ]),

            // Local ports + Allow LAN.
            _section(ctx, s, Icons.lan_outlined, 'Local proxy', 'پروکسی محلی', [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _socksCtl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'SOCKS port',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _httpCtl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'HTTP port',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    onPressed: () {
                      final a = int.tryParse(_socksCtl.text.trim());
                      final b = int.tryParse(_httpCtl.text.trim());
                      if (a == null ||
                          b == null ||
                          a < 1024 ||
                          a > 65535 ||
                          b < 1024 ||
                          b > 65535 ||
                          a == b) {
                        toast(
                          ctx,
                          _tr(
                            s,
                            'Ports must be 1024-65535 and different',
                            'پورت‌ها باید بین ۱۰۲۴ تا ۶۵۵۳۵ و متفاوت باشند',
                          ),
                        );
                        return;
                      }
                      x.psiSocksPort = a;
                      x.psiHttpPort = b;
                      _save();
                      toast(
                        ctx,
                        _tr(
                          s,
                          'Ports saved; they apply on next connect',
                          'پورت‌ها ذخیره شد؛ از اتصال بعدی اعمال می‌شود',
                        ),
                      );
                    },
                    child: Text(s.t('save')),
                  ),
                ],
              ),
              _switch(
                s,
                'Allow LAN',
                'اجازه شبکه محلی (LAN)',
                x.psiAllowLan,
                (v) async {
                  if (v &&
                      !await _confirmX(
                        ctx,
                        s,
                        'Allow LAN with no password? Anyone on this Wi-Fi can use the proxy while Psiphon is connected.',
                        'اجازه LAN بدون رمز؟ تا وقتی سایفون وصل است هر کسی روی این وای‌فای می‌تواند از پروکسی استفاده کند.',
                      )) {
                    setState(() {});
                    return;
                  }
                  x.psiAllowLan = v;
                  s.save();
                  unawaited(s.syncLanRelay());
                  setState(() {});
                },
                subEn: 'Other devices on this Wi-Fi can use the Psiphon SOCKS/HTTP proxy. No password: anyone on the network can use it while Psiphon is connected.',
                subFa: 'دستگاه‌های دیگر روی همین وای‌فای می‌توانند از پروکسی سایفون استفاده کنند. رمز ندارد: تا وقتی سایفون وصل است هر کسی روی شبکه می‌تواند استفاده کند.',
              ),
              if (s.lanRelay.endpoints.isNotEmpty)
                SelectableText(
                  s.lanRelay.endpoints.join('\n'),
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
            ]),

            // CDN fronting.
            _section(
              ctx,
              s,
              Icons.cloud_outlined,
              'CDN fronting',
              'فرانتینگ CDN',
              [
                _hint(
                  s,
                  'Fronting toggles remove those transports from Psiphon (fronted meek) and from the generated CDN configs below.',
                  'کلیدهای فرانتینگ آن انتقال‌ها را از سایفون (میک فرانت‌شده) و از کانفیگ‌های CDN ساخته‌شده پایین حذف می‌کنند.',
                ),
                _switch(s, 'Fronting TLS', 'فرانتینگ TLS', x.frontTls, (v) {
                  x.frontTls = v;
                  _save();
                }),
                _switch(s, 'Fronting HTTP', 'فرانتینگ HTTP', x.frontHttp, (v) {
                  x.frontHttp = v;
                  _save();
                }),
                _switch(s, 'Fronting QUIC', 'فرانتینگ QUIC', x.frontQuic, (v) {
                  x.frontQuic = v;
                  _save();
                }),
                _switch(
                  s,
                  'Skip certificate verify',
                  'رد کردن بررسی گواهی',
                  x.skipCertVerify,
                  (v) async {
                    if (v &&
                        !await _confirmX(
                          ctx,
                          s,
                          'Skip certificate verification? Generated configs will accept any certificate.',
                          'بررسی گواهی رد شود؟ کانفیگ‌های ساخته‌شده هر گواهی‌ای را قبول می‌کنند.',
                        )) {
                      setState(() {});
                      return;
                    }
                    x.skipCertVerify = v;
                    _save();
                    _nextConnectNotice(ctx, s);
                  },
                  subEn: 'Applies to generated CDN configs (allowInsecure) and scanner export. Psiphon\'s own tunnel has no such setting, so it is not faked there.',
                  subFa: 'برای کانفیگ‌های CDN ساخته‌شده و خروجی اسکنر است. تونل خود سایفون چنین تنظیمی ندارد، پس آنجا جعل نمی‌شود.',
                ),
                _switch(
                  s,
                  'Built-in configs',
                  'کانفیگ‌های داخلی',
                  x.useBuiltinConfigs,
                  (v) {
                    x.useBuiltinConfigs = v;
                    _save();
                  },
                  subEn: 'On: generate from provider configs. Off: from your personal list.',
                  subFa: 'روشن: از کانفیگ‌های ارائه‌دهنده بساز. خاموش: از لیست شخصی خودت.',
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final t in ExtraSettings.kCdnTypes)
                      ChoiceChip(
                        label: Text(t),
                        selected: x.cdnType == t,
                        onSelected: (_) {
                          x.cdnType = t;
                          _save();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _cdnIpsCtl,
                  minLines: 3,
                  maxLines: 8,
                  decoration: InputDecoration(
                    labelText: _tr(
                      s,
                      'CDN IPs (max 64, one per line)',
                      'آی‌پی‌های CDN (حداکثر ۶۴، هر خط یکی)',
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      icon: const Icon(Icons.radar, size: 18),
                      label: Text(
                        _tr(
                          s,
                          'Find IPs (IP Scanner)',
                          'پیدا کردن آی‌پی (اسکنر آی‌پی)',
                        ),
                      ),
                      onPressed: () =>
                          Navigator.push(
                            ctx,
                            MaterialPageRoute(
                              builder: (_) => IpScannerPage(
                                s,
                                initialType: x.cdnType == 'Custom'
                                    ? 'Cloudflare'
                                    : x.cdnType,
                              ),
                            ),
                          ).then((_) {
                            _cdnIpsCtl.text = x.cdnIps.join('\n');
                            setState(() {});
                          }),
                    ),
                    OutlinedButton(
                      onPressed: () {
                        x.cdnIps = parseCdnIps(_cdnIpsCtl.text);
                        _cdnIpsCtl.text = x.cdnIps.join('\n');
                        _save();
                        toast(ctx, '${x.cdnIps.length} IPs');
                      },
                      child: Text(_tr(s, 'Clean list', 'تمیز کردن لیست')),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _switch(
                  s,
                  'No SNI',
                  'بدون SNI',
                  x.noSni,
                  (v) {
                    x.noSni = v;
                    _save();
                  },
                  subEn: 'Generated configs dial the CDN IP with no SNI extension (host header kept).',
                  subFa: 'کانفیگ‌های ساخته‌شده بدون SNI به آی‌پی CDN وصل می‌شوند (هدر هاست می‌ماند).',
                ),
                TextField(
                  controller: _sniCtl,
                  enabled: !x.noSni,
                  decoration: InputDecoration(
                    labelText: _tr(
                      s,
                      'SNI name (empty = keep config SNI)',
                      'نام SNI (خالی یعنی SNI خود کانفیگ)',
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: x.tlsProfile,
                  decoration: InputDecoration(
                    labelText: _tr(
                      s,
                      'TLS profile (fingerprint)',
                      'پروفایل TLS (اثر انگشت)',
                    ),
                    border: const OutlineInputBorder(),
                  ),
                  items: [
                    for (final p in ExtraSettings.kTlsProfiles)
                      DropdownMenuItem(
                        value: p,
                        child: Text(p.isEmpty ? _tr(s, 'None', 'هیچ‌کدام') : p),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      x.tlsProfile = v;
                      _save();
                    }
                  },
                ),
              ],
            ),

            // Export: Raw URL + AES encrypted URL.
            _section(
              ctx,
              s,
              Icons.ios_share_outlined,
              'Export generated configs',
              'خروجی کانفیگ‌های ساخته‌شده',
              [
                _hint(
                  s,
                  'Generates fronted variants from the base configs x CDN IPs (max 256). Raw URL = the links themselves. AES URL = the same links encrypted with your password (AES-256); without the password nobody can read them.',
                  'از کانفیگ‌های پایه و آی‌پی‌های CDN نسخه فرانت‌شده می‌سازد (حداکثر ۲۵۶). لینک خام خود کانفیگ‌هاست. لینک AES همان‌ها را با رمز تو رمزگذاری می‌کند؛ بدون رمز خوانده نمی‌شود.',
                ),
                if (_generated.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '${_generated.length} ${_tr(s, 'configs generated', 'کانفیگ ساخته شد')}',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.copy_all_outlined, size: 18),
                      label: Text(_tr(s, 'Copy Raw URL', 'کپی لینک خام')),
                      onPressed: () {
                        final links = _generate();
                        if (links.isEmpty) {
                          toast(
                            ctx,
                            _tr(
                              s,
                              'No base configs: refresh providers first',
                              'کانفیگ پایه‌ای نیست: اول ارائه‌دهنده‌ها را به‌روز کن',
                            ),
                          );
                          return;
                        }
                        copyText(ctx, s, links.join('\n'));
                      },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.playlist_add, size: 18),
                      label: Text(
                        _tr(s, 'Add Raw to list', 'افزودن خام به لیست'),
                      ),
                      onPressed: () {
                        final links = _generate();
                        final added = s.addGeneratedLinks(links);
                        toast(
                          ctx,
                          '$added ${_tr(s, 'added', 'اضافه شد')} / ${links.length}',
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _passCtl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: _tr(s, 'AES password', 'رمز AES'),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.lock_outline, size: 18),
                      label: Text(_tr(s, 'Copy AES URL', 'کپی لینک AES')),
                      onPressed: () {
                        if (_passCtl.text.isEmpty) {
                          toast(
                            ctx,
                            _tr(
                              s,
                              'Enter a password first',
                              'اول رمز را وارد کن',
                            ),
                          );
                          return;
                        }
                        final links = _generate();
                        if (links.isEmpty) {
                          toast(
                            ctx,
                            _tr(
                              s,
                              'No base configs: refresh providers first',
                              'کانفیگ پایه‌ای نیست: اول ارائه‌دهنده‌ها را به‌روز کن',
                            ),
                          );
                          return;
                        }
                        copyText(
                          ctx,
                          s,
                          aesExportUrl(links.join('\n'), _passCtl.text),
                        );
                      },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.lock_open_outlined, size: 18),
                      label: Text(
                        _tr(s, 'Add AES to list', 'افزودن AES به لیست'),
                      ),
                      onPressed: () {
                        if (_passCtl.text.isEmpty) {
                          toast(
                            ctx,
                            _tr(
                              s,
                              'Enter a password first',
                              'اول رمز را وارد کن',
                            ),
                          );
                          return;
                        }
                        final links = _generate();
                        // Round-trip through the encrypted form so what
                        // lands in the list is exactly what the AES URL
                        // carries, decrypted with the same password.
                        final plain = aesImportUrl(
                          aesExportUrl(links.join('\n'), _passCtl.text),
                          _passCtl.text,
                        );
                        if (plain == null) {
                          toast(
                            ctx,
                            _tr(s, 'Encryption failed', 'رمزگذاری نشد'),
                          );
                          return;
                        }
                        final added = s.addGeneratedLinks(plain.split('\n'));
                        toast(
                          ctx,
                          '$added ${_tr(s, 'added', 'اضافه شد')} / ${links.length}',
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _aesImportCtl,
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: _tr(
                      s,
                      'Paste an AES URL to import',
                      'لینک AES را برای وارد کردن بچسبان',
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: Text(
                    _tr(
                      s,
                      'Decrypt + add to list',
                      'رمزگشایی و افزودن به لیست',
                    ),
                  ),
                  onPressed: () {
                    final plain = aesImportUrl(
                      _aesImportCtl.text,
                      _passCtl.text,
                    );
                    if (plain == null) {
                      toast(
                        ctx,
                        _tr(
                          s,
                          'Wrong password or bad AES URL',
                          'رمز اشتباه است یا لینک AES خراب است',
                        ),
                      );
                      return;
                    }
                    final added = s.addGeneratedLinks(plain.split('\n'));
                    toast(ctx, '$added ${_tr(s, 'added', 'اضافه شد')}');
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------
// WARP Settings (MahsaNG-style): mode toggles, Internal WARP
// Setup, fragment tuning. Every control writes ExtraSettings
// and is consumed by the connect path (store _prepare /
// _connectWarpRounds / chain dialerProxy); scope limits are
// written on the page in both languages.
// ------------------------------------------------------------------

class WarpSettingsPage extends StatefulWidget {
  const WarpSettingsPage(this.s, {super.key});
  final Store s;
  @override
  State<WarpSettingsPage> createState() => _WarpSettingsState();
}

class _WarpSettingsState extends State<WarpSettingsPage> {
  Store get s => widget.s;
  ExtraSettings get x => s.extra;
  bool _busy = false;

  late final _ip = TextEditingController(text: x.warpIp);
  late final _port = TextEditingController(text: '${x.warpPort}');
  late final _pub = TextEditingController(text: x.warpPublicKey);
  late final _priv = TextEditingController(text: x.warpPrivateKey);
  late final _psk = TextEditingController(text: x.warpPresharedKey);
  late final _local = TextEditingController(text: x.warpLocalAddress);
  late final _reserved = TextEditingController(text: x.warpReserved);
  late final _mtu = TextEditingController(text: '${x.warpMtu}');
  late final _keepAlive = TextEditingController(text: '${x.warpKeepAlive}');
  late final _wnoiseCount = TextEditingController(text: '${x.warpWnoiseCount}');
  late final _wnoiseDelay = TextEditingController(text: x.warpWnoiseDelay);
  late final _wpayload = TextEditingController(text: x.warpWpayloadSize);
  late final _remark = TextEditingController(text: x.warpRemark);
  late final _fakeHost = TextEditingController(text: x.warpFragFakeHost);
  late final _fragPackets = TextEditingController(text: x.warpFragPackets);
  late final _fragLength = TextEditingController(text: x.warpFragLength);
  late final _fragInterval = TextEditingController(text: x.warpFragInterval);
  late final _fragBatch = TextEditingController(text: x.warpFragBatch);

  List<TextEditingController> get _ctls => [
    _ip,
    _port,
    _pub,
    _priv,
    _psk,
    _local,
    _reserved,
    _mtu,
    _keepAlive,
    _wnoiseCount,
    _wnoiseDelay,
    _wpayload,
    _remark,
    _fakeHost,
    _fragPackets,
    _fragLength,
    _fragInterval,
    _fragBatch,
  ];

  @override
  void dispose() {
    for (final c in _ctls) {
      c.dispose();
    }
    super.dispose();
  }

  void _reloadFields() {
    _ip.text = x.warpIp;
    _port.text = '${x.warpPort}';
    _pub.text = x.warpPublicKey;
    _priv.text = x.warpPrivateKey;
    _psk.text = x.warpPresharedKey;
    _local.text = x.warpLocalAddress;
    _reserved.text = x.warpReserved;
    _mtu.text = '${x.warpMtu}';
    _keepAlive.text = '${x.warpKeepAlive}';
    _wnoiseCount.text = '${x.warpWnoiseCount}';
    _wnoiseDelay.text = x.warpWnoiseDelay;
    _wpayload.text = x.warpWpayloadSize;
    _remark.text = x.warpRemark;
    _fakeHost.text = x.warpFragFakeHost;
    _fragPackets.text = x.warpFragPackets;
    _fragLength.text = x.warpFragLength;
    _fragInterval.text = x.warpFragInterval;
    _fragBatch.text = x.warpFragBatch;
  }

  /// Reads the form into options, or null with a toast naming
  /// the broken field. Nothing is saved on a bad form.
  WarpOptions? _readForm() {
    String bad(String en, String fa) {
      toast(context, _tr(s, en, fa));
      return '';
    }

    final reserved = parseWarpReserved(_reserved.text);
    if (reserved == null) {
      bad(
        'Reserved must be 3 bytes, like 0,0,0',
        'Reserved باید ۳ بایت باشد، مثل 0,0,0',
      );
      return null;
    }
    final port = int.tryParse(_port.text.trim());
    final mtu = int.tryParse(_mtu.text.trim());
    final keepAlive = int.tryParse(_keepAlive.text.trim());
    final wnoiseCount = int.tryParse(_wnoiseCount.text.trim());
    if (port == null ||
        mtu == null ||
        keepAlive == null ||
        wnoiseCount == null) {
      bad(
        'Port, MTU, keep alive and Wnoise count must be numbers',
        'پورت، MTU، Keep alive و تعداد Wnoise باید عدد باشند',
      );
      return null;
    }
    final o = x.warpOptions().copyWith(
      ip: _ip.text.trim(),
      port: port,
      publicKey: _pub.text.trim(),
      privateKey: _priv.text.trim(),
      presharedKey: _psk.text.trim(),
      localAddress: _local.text.trim(),
      reserved: reserved,
      mtu: mtu,
      keepAlive: keepAlive,
      wnoiseCount: wnoiseCount,
      wnoiseDelay: _wnoiseDelay.text.trim(),
      wpayloadSize: _wpayload.text.trim(),
      remark: _remark.text.trim(),
      fragFakeHost: _fakeHost.text.trim(),
      fragPackets: _fragPackets.text.trim(),
      fragLength: _fragLength.text.trim(),
      fragInterval: _fragInterval.text.trim(),
      fragBatch: _fragBatch.text.trim(),
    );
    // Validate through the same gate the save uses, on a copy.
    final probe = ExtraSettings()..applyWarpOptions(x.warpOptions());
    if (!probe.applyWarpOptions(o)) {
      bad(
        'A field is out of range (port/MTU/ranges); nothing saved',
        'یک فیلد خارج از محدوده است (پورت/MTU/بازه‌ها)؛ چیزی ذخیره نشد',
      );
      return null;
    }
    return o;
  }

  void _saveForm() {
    final o = _readForm();
    if (o == null) return;
    x.applyWarpOptions(o);
    s.save();
    setState(() {});
    toast(
      context,
      _anyConnected(s)
          ? _tr(
              s,
              'Saved to internal WARP — applies on next connect',
              'در WARP داخلی ذخیره شد — از اتصال بعدی اعمال می‌شود',
            )
          : _tr(s, 'Saved to internal WARP', 'در WARP داخلی ذخیره شد'),
    );
  }

  Widget _field(
    TextEditingController ctl,
    String en,
    String fa, {
    bool number = false,
    bool obscure = false,
    String? hint,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: ctl,
        keyboardType: number ? TextInputType.number : TextInputType.text,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(
          labelText: _tr(s, en, fa),
          hintText: hint,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
      ),
    );
  }

  Widget _pair(Widget a, Widget b) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(child: a),
      const SizedBox(width: 10),
      Expanded(child: b),
    ],
  );

  void _setMode(String mode) {
    x.warpMode = mode;
    // WARP only is the Home WARP mode itself, not a label.
    if (mode == 'only') {
      s.mode = 'warp';
      s.single = null;
      s.activeSub = null;
    }
    s.save();
    setState(() {});
    _nextConnectNotice(context, s);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(s.t('warpsettings'))),
      body: ListenableBuilder(
        listenable: s,
        builder: (ctx, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _section(ctx, s, Icons.cloud_done_outlined, 'WARP mode', 'حالت WARP', [
              _hint(
                s,
                'Before/after chain WARP with the single config you connect (Personal / server list). WARP only is the Home WARP mode: MASQUE + WireGuard endpoint scan.',
                'قبل/بعد، WARP را با همان یک کانفیگی که وصل می‌کنی زنجیره می‌کند (شخصی / لیست سرور). فقط WARP همان حالت WARP صفحه اصلی است: اسکن نقطه‌های MASQUE و WireGuard.',
              ),
              _switch(
                s,
                'WARP only',
                'فقط WARP',
                x.warpMode == 'only',
                (v) {
                  if (v) _setMode('only');
                },
                subEn: 'Connect through WARP alone (MASQUE H2/H3 + WireGuard scan).',
                subFa: 'اتصال فقط از WARP (MASQUE روی H2/H3 + اسکن WireGuard).',
              ),
              _switch(
                s,
                'WARP before config',
                'WARP قبل از کانفیگ',
                x.warpMode == 'before',
                (v) {
                  if (v) _setMode('before');
                },
                subEn:
                    'The config dials through WARP; exit is the config server.',
                subFa: 'کانفیگ از داخل WARP وصل می‌شود؛ خروجی سرور کانفیگ است.',
              ),
              _switch(
                s,
                'WARP after config',
                'WARP بعد از کانفیگ',
                x.warpMode == 'after',
                (v) {
                  if (v) _setMode('after');
                },
                subEn: 'WARP dials through the config; exit is WARP.',
                subFa: 'WARP از داخل کانفیگ وصل می‌شود؛ خروجی WARP است.',
              ),
              Text(
                '${s.t('warp')}: ${s.warpAccount == null ? s.t('warp_notregistered') : s.t('warp_registered')}'
                '\nMASQUE: ${s.masqueAccount == null ? s.t('warp_notregistered') : s.t('warp_registered')}'
                '\n${_tr(s, 'Internal setup', 'تنظیم داخلی')}: '
                '${x.warpOptions().hasInternal ? _tr(s, 'saved (used first)', 'ذخیره شده (اول استفاده می‌شود)') : _tr(s, 'empty (auto-registered identity is used)', 'خالی (هویت ثبت خودکار استفاده می‌شود)')}',
                style: const TextStyle(fontSize: 12),
              ),
            ]),
            _section(
              ctx,
              s,
              Icons.key_outlined,
              'Internal WARP Setup',
              'تنظیم داخلی WARP',
              [
                _hint(
                  s,
                  'Saved keys replace the auto-registered WireGuard identity. IP is the clean IP tried first; the endpoint scan still follows as fallback. Keys stay on this phone and are stripped from secret-free backups.',
                  'کلیدهای ذخیره‌شده جای هویت WireGuard ثبت خودکار را می‌گیرند. IP همان آی‌پی تمیزی است که اول امتحان می‌شود؛ اسکن نقطه‌ها بعدش به‌عنوان جایگزین می‌آید. کلیدها روی همین گوشی می‌مانند و از بکاپ بدون راز حذف می‌شوند.',
                ),
                _pair(
                  _field(
                    _ip,
                    'IP (clean IP)',
                    'IP (آی‌پی تمیز)',
                    hint: '162.159.192.1',
                  ),
                  _field(_port, 'Port', 'پورت', number: true),
                ),
                _field(_pub, 'Public key', 'کلید عمومی'),
                _field(_priv, 'Private key', 'کلید خصوصی', obscure: true),
                _field(
                  _psk,
                  'Preshared key',
                  'کلید از پیش مشترک',
                  obscure: true,
                ),
                _pair(
                  _field(
                    _local,
                    'Local address',
                    'آدرس محلی',
                    hint: '172.16.0.2/32',
                  ),
                  _field(_reserved, 'Reserved', 'Reserved', hint: '0,0,0'),
                ),
                _pair(
                  _field(_mtu, 'MTU', 'MTU', number: true),
                  _field(_keepAlive, 'Keep alive', 'Keep alive', number: true),
                ),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButton<String>(
                        value: x.warpWnoise,
                        isExpanded: true,
                        items: const [
                          DropdownMenuItem(
                            value: 'quic',
                            child: Text('Wnoise: quic'),
                          ),
                          DropdownMenuItem(
                            value: 'random',
                            child: Text('Wnoise: random'),
                          ),
                          DropdownMenuItem(
                            value: 'none',
                            child: Text('Wnoise: none'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            x.warpWnoise = v;
                            s.save();
                            setState(() {});
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _field(
                        _wnoiseCount,
                        'Wnoise count',
                        'تعداد Wnoise',
                        number: true,
                      ),
                    ),
                  ],
                ),
                _pair(
                  _field(
                    _wnoiseDelay,
                    'Wnoise delay',
                    'تأخیر Wnoise',
                    hint: '1-2',
                  ),
                  _field(
                    _wpayload,
                    'Wpayload size',
                    'اندازه Wpayload',
                    hint: '5-10',
                  ),
                ),
                _hint(
                  s,
                  'Wnoise sends decoy packets before the WireGuard handshake (finalmask noise). Plain candidates are always tried too, so noise can never strand the connect.',
                  'Wnoise قبل از هندشیک WireGuard بسته‌های فریب می‌فرستد (نویز finalmask). کاندیداهای ساده هم همیشه امتحان می‌شوند، پس نویز نمی‌تواند اتصال را گیر بیندازد.',
                ),
                _field(_remark, 'Remark', 'نام (Remark)'),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.add_circle_outline, size: 18),
                      label: Text(_tr(s, 'Create new', 'ساخت جدید')),
                      onPressed: _busy
                          ? null
                          : () async {
                              if (x.warpOptions().hasInternal &&
                                  !await _confirmX(
                                    context,
                                    s,
                                    'Replace the saved internal WARP keys with new ones?',
                                    'کلیدهای ذخیره‌شده WARP داخلی با کلید جدید جایگزین شود؟',
                                  ))
                                return;
                              setState(() => _busy = true);
                              try {
                                final ok = await s.createInternalWarp();
                                if (mounted && ok) {
                                  setState(_reloadFields);
                                }
                                if (context.mounted) {
                                  toast(
                                    context,
                                    ok
                                        ? _tr(
                                            s,
                                            'New internal WARP created — applies on next connect',
                                            'WARP داخلی جدید ساخته شد — از اتصال بعدی اعمال می‌شود',
                                          )
                                        : s.t('warp_key_failed'),
                                  );
                                }
                              } finally {
                                if (mounted) setState(() => _busy = false);
                              }
                            },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.clear_all, size: 18),
                      label: Text(_tr(s, 'Clear', 'پاک کردن')),
                      onPressed: _busy || !x.warpOptions().hasInternal
                          ? null
                          : () async {
                              if (!await _confirmX(
                                context,
                                s,
                                'Clear the saved internal WARP keys?',
                                'کلیدهای ذخیره‌شده WARP داخلی پاک شود؟',
                              ))
                                return;
                              s.clearInternalWarp();
                              setState(_reloadFields);
                              if (context.mounted) {
                                _nextConnectNotice(context, s);
                              }
                            },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.content_paste, size: 18),
                      label: Text(
                        _tr(
                          s,
                          'Paste WireGuard config',
                          'چسباندن کانفیگ WireGuard',
                        ),
                      ),
                      onPressed: _busy
                          ? null
                          : () async {
                              final data = await Clipboard.getData(
                                Clipboard.kTextPlain,
                              );
                              final parsed = parseWireGuardConfig(
                                data?.text ?? '',
                              );
                              if (!mounted || !context.mounted) return;
                              if (parsed == null) {
                                toast(
                                  context,
                                  _tr(
                                    s,
                                    'Clipboard has no WireGuard config with both keys',
                                    'کلیپ‌بورد کانفیگ WireGuard با هر دو کلید ندارد',
                                  ),
                                );
                                return;
                              }
                              if (x.warpOptions().hasInternal &&
                                  context.mounted &&
                                  !await _confirmX(
                                    context,
                                    s,
                                    'Replace the saved internal WARP keys with the pasted config?',
                                    'کلیدهای ذخیره‌شده WARP داخلی با کانفیگ چسبانده‌شده جایگزین شود؟',
                                  ))
                                return;
                              if (!mounted || !context.mounted) return;
                              // Keep mode/fragment choices; the paste
                              // only fills the setup fields.
                              final merged = parsed.copyWith(
                                mode: x.warpMode,
                                fragEnabled: x.warpFragEnabled,
                                fragMux: x.warpFragMux,
                                fragFakeHost: x.warpFragFakeHost,
                                fragPackets: x.warpFragPackets,
                                fragLength: x.warpFragLength,
                                fragInterval: x.warpFragInterval,
                                fragBatch: x.warpFragBatch,
                              );
                              x.applyWarpOptions(merged);
                              s.save();
                              setState(_reloadFields);
                              toast(
                                context,
                                _tr(
                                  s,
                                  'WireGuard config pasted and saved',
                                  'کانفیگ WireGuard چسبانده و ذخیره شد',
                                ),
                              );
                            },
                    ),
                    FilledButton.icon(
                      icon: const Icon(Icons.save_outlined, size: 18),
                      label: Text(
                        _tr(s, 'Save to internal Warp', 'ذخیره در WARP داخلی'),
                      ),
                      onPressed: _busy ? null : _saveForm,
                    ),
                  ],
                ),
              ],
            ),
            _section(
              ctx,
              s,
              Icons.call_split_outlined,
              'Fragment tuning',
              'تنظیم فرگمنت',
              [
                _hint(
                  s,
                  'Applies to MASQUE H2 and to a chained config\'s TLS outbound (finalmask fragment). WireGuard has no TLS hello to fragment, so it is never faked there. Fake host replaces the SNI; the MASQUE certificate stays pinned by public key.',
                  'روی MASQUE H2 و خروجی TLS کانفیگ زنجیره‌شده اعمال می‌شود (فرگمنت finalmask). WireGuard هندشیک TLS ندارد که فرگمنت شود، پس آنجا جعل نمی‌شود. Fake host جای SNI را می‌گیرد؛ گواهی MASQUE همچنان با کلید عمومی پین است.',
                ),
                _switch(s, 'Fragment', 'فرگمنت', x.warpFragEnabled, (v) {
                  // Persist the form first so tuning edits are
                  // not lost when the toggle flips.
                  final o = _readForm();
                  if (o != null) x.applyWarpOptions(o);
                  x.warpFragEnabled = v;
                  s.save();
                  setState(() {});
                }),
                _switch(
                  s,
                  'Mux',
                  'Mux',
                  x.warpFragMux,
                  (v) {
                    x.warpFragMux = v;
                    s.save();
                    setState(() {});
                  },
                  subEn: 'Multiplex streams over one connection (MASQUE / chained config).',
                  subFa:
                      'چند استریم روی یک اتصال (MASQUE / کانفیگ زنجیره‌شده).',
                ),
                _field(
                  _fakeHost,
                  'Fake host',
                  'Fake host',
                  hint: 'www.cloudflare.com',
                ),
                _pair(
                  _field(_fragPackets, 'Packets', 'Packets', hint: 'tlshello'),
                  _field(_fragLength, 'Length', 'Length', hint: '10-20'),
                ),
                _pair(
                  _field(_fragInterval, 'Interval', 'Interval', hint: '10-20'),
                  _field(_fragBatch, 'Batch', 'Batch', hint: '3-6'),
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: Text(
                    _tr(s, 'Save fragment tuning', 'ذخیره تنظیم فرگمنت'),
                  ),
                  onPressed: _saveForm,
                ),
              ],
            ),
            _section(ctx, s, Icons.shield_outlined, 'Identity', 'هویت', [
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  s.t('warp_key_h'),
                  style: TextStyle(color: mutedColor(ctx), fontSize: 12),
                ),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.refresh, size: 18),
                    label: Text(s.t('warp_refreshkey')),
                    onPressed: _busy || _anyConnected(s)
                        ? null
                        : () async {
                            if (!await _confirmX(
                              context,
                              s,
                              'Replace the saved WARP identity with a new one?',
                              'هویت ذخیره‌شده WARP با یک هویت جدید جایگزین شود؟',
                            ))
                              return;
                            setState(() => _busy = true);
                            try {
                              final ok = await s.refreshWarpIdentity();
                              if (context.mounted) {
                                toast(
                                  context,
                                  ok
                                      ? _tr(
                                          s,
                                          'New WARP identity saved; it applies on next connect',
                                          'هویت جدید WARP ذخیره شد؛ از اتصال بعدی اعمال می‌شود',
                                        )
                                      : s.t('warp_key_failed'),
                                );
                              }
                            } finally {
                              if (mounted) setState(() => _busy = false);
                            }
                          },
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: Text(s.t('warp_resetkey')),
                    onPressed:
                        _busy ||
                            _anyConnected(s) ||
                            (s.warpAccount == null && s.masqueAccount == null)
                        ? null
                        : () async {
                            if (!await _confirmX(
                              context,
                              s,
                              'Remove the saved WARP identity?',
                              'هویت ذخیره‌شده WARP حذف شود؟',
                            ))
                              return;
                            if (s.clearWarpIdentity() && context.mounted) {
                              toast(context, s.t('warp_key_removed'));
                              setState(() {});
                            }
                          },
                  ),
                ],
              ),
            ]),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------
// Extra tools: blocking, geo, anti-censorship, free configs,
// WARP/MASQUE entries, YouTube split, scanner navigation.
// ------------------------------------------------------------------

class ExtraToolsPage extends StatefulWidget {
  const ExtraToolsPage(this.s, {super.key});
  final Store s;
  @override
  State<ExtraToolsPage> createState() => _ExtraToolsState();
}

class _ExtraToolsState extends State<ExtraToolsPage> {
  Store get s => widget.s;
  ExtraSettings get x => s.extra;
  bool _freeBusy = false;
  bool _warpBusy = false;
  String _freeStatus = '';

  String _geoLine() {
    if (x.geoUpdatedAt == 0) {
      return _tr(
        s,
        'Geo files: never downloaded. Blocking uses the built-in short lists below.',
        'فایل‌های ژئو: هنوز دانلود نشده. مسدودسازی از لیست‌های کوتاه داخلی پایین استفاده می‌کند.',
      );
    }
    final d = DateTime.fromMillisecondsSinceEpoch(x.geoUpdatedAt * 1000);
    return '${_tr(s, 'Geo files updated', 'فایل‌های ژئو به‌روز شد')}: '
        '${d.toString().split('.').first}\n'
        'ads ${x.geoCounts['category-ads-all'] ?? 0} · '
        'malware ${x.geoCounts['malware'] ?? 0} · '
        'phishing ${x.geoCounts['phishing'] ?? 0} · '
        'cryptominers ${x.geoCounts['cryptominers'] ?? 0}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_tr(s, 'Extra tools', 'ابزارهای اضافه'))),
      body: ListenableBuilder(
        listenable: s,
        builder: (ctx, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _section(
              ctx,
              s,
              Icons.block_outlined,
              'Ads & malicious blocking',
              'مسدودسازی تبلیغ و لینک مخرب',
              [
                _hint(
                  s,
                  'Real routing rules to the blackhole outbound, applied on every connect (including Psiphon VPN mode). Before a geo update: built-in lists (${kBuiltinAdsDomains.length} ad/tracker domains, ${kBuiltinMaliciousDomains.length} miner domains). After: the full downloaded categories.',
                  'قانون مسیریابی واقعی به خروجی بلک‌هول، در هر اتصال اعمال می‌شود (حالت VPN سایفون هم). قبل از به‌روزرسانی ژئو: لیست‌های داخلی (${kBuiltinAdsDomains.length} دامنه تبلیغ/ردیاب، ${kBuiltinMaliciousDomains.length} دامنه ماینر). بعد از آن: دسته‌های کامل دانلودشده.',
                ),
                _switch(s, 'Ads Block', 'مسدودسازی تبلیغات', x.blockAds, (v) {
                  x.blockAds = v;
                  s.save();
                  setState(() {});
                }),
                _switch(
                  s,
                  'Block malicious links',
                  'مسدودسازی لینک‌های مخرب',
                  x.blockMalicious,
                  (v) {
                    x.blockMalicious = v;
                    s.save();
                    setState(() {});
                  },
                ),
                Text(_geoLine(), style: const TextStyle(fontSize: 12)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.public, size: 18),
                      label: Text(
                        _tr(
                          s,
                          'Update geo asset files',
                          'به‌روزرسانی فایل‌های ژئو',
                        ),
                      ),
                      onPressed: s.geoBusy
                          ? null
                          : () async {
                              final ok = await s.updateGeoAssets();
                              if (!ctx.mounted) return;
                              toast(
                                ctx,
                                ok
                                    ? _tr(
                                        s,
                                        'Geo files updated',
                                        'فایل‌های ژئو به‌روز شد',
                                      )
                                    : _tr(
                                        s,
                                        'Geo update failed, previous kept',
                                        'به‌روزرسانی ژئو نشد، قبلی ماند',
                                      ),
                              );
                              setState(() {});
                            },
                    ),
                    if (s.geoBusy)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Text(s.geoStatus),
                        ],
                      ),
                  ],
                ),
                _hint(
                  s,
                  'Downloaded as extra geo files beside the bundled ones (the core plugin re-copies its bundled files on every start, so replacing those would be undone). Rules reference the extra files directly.',
                  'به‌صورت فایل ژئوی اضافه کنار فایل‌های داخلی دانلود می‌شود (پلاگین هسته در هر شروع فایل‌های داخلی را دوباره کپی می‌کند، پس جایگزینی آن‌ها برمی‌گشت). قانون‌ها مستقیم به فایل‌های اضافه اشاره می‌کنند.',
                ),
              ],
            ),
            _section(
              ctx,
              s,
              Icons.shield_outlined,
              'Anti-censorship parameters',
              'پارامترهای ضد فیلتر',
              [
                _hint(
                  s,
                  'Refreshes provider configs, CDN range lists, the Bunny edge list and geo files. Psiphon\'s own parameters are fetched by its tunnel core on every connect; there is no app-side refresh for them, and this page does not pretend otherwise.',
                  'کانفیگ‌های ارائه‌دهنده، لیست رنج‌های CDN، لیست لبه Bunny و فایل‌های ژئو را تازه می‌کند. پارامترهای خود سایفون را هسته تونلش در هر اتصال می‌گیرد؛ از سمت برنامه تازه‌سازی برایشان نیست و این صفحه وانمود نمی‌کند که هست.',
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(
                    _tr(
                      s,
                      'Update anti-censorship parameters',
                      'به‌روزرسانی پارامترهای ضد فیلتر',
                    ),
                  ),
                  onPressed: s.antiBusy
                      ? null
                      : () async {
                          await s.updateAntiCensorship();
                          if (mounted) setState(() {});
                        },
                ),
                if (s.antiStatus.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SelectableText(
                    s.antiStatus,
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ],
            ),
            _section(
              ctx,
              s,
              Icons.card_giftcard_outlined,
              'Get Free Config',
              'گرفتن کانفیگ رایگان',
              [
                _hint(
                  s,
                  'From the existing providers only: refreshes them and adds their best configs (max 100) to your personal list.',
                  'فقط از ارائه‌دهنده‌های موجود: تازه‌شان می‌کند و بهترین کانفیگ‌هایشان (حداکثر ۱۰۰) را به لیست شخصی اضافه می‌کند.',
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: Text(_tr(s, 'Get Free Config', 'گرفتن کانفیگ رایگان')),
                  onPressed: _freeBusy
                      ? null
                      : () async {
                          setState(() {
                            _freeBusy = true;
                            _freeStatus = _tr(
                              s,
                              'Refreshing providers…',
                              'در حال تازه‌سازی ارائه‌دهنده‌ها…',
                            );
                          });
                          try {
                            final links = await s.getFreeConfigs();
                            final added = s.addGeneratedLinks(links);
                            if (mounted) {
                              setState(() {
                                _freeStatus =
                                    '$added ${_tr(s, 'new configs added', 'کانفیگ جدید اضافه شد')} '
                                    '(${links.length} ${_tr(s, 'fetched', 'گرفته شد')})';
                              });
                            }
                          } finally {
                            if (mounted) {
                              setState(() => _freeBusy = false);
                            }
                          }
                        },
                ),
                if (_freeStatus.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    _freeStatus,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ],
              ],
            ),
            _section(
              ctx,
              s,
              Icons.vpn_key_outlined,
              'WARP / MASQUE / YouTube entries',
              'ورودی‌های WARP و MASQUE و یوتیوب',
              [
                _hint(
                  s,
                  'Adds ready entries to your personal list. WARP/MASQUE entries contain their private key, like every such config: do not share them. YouTube entry routes only YouTube through your best config, everything else direct.',
                  'ورودی آماده به لیست شخصی اضافه می‌کند. ورودی‌های WARP و MASQUE کلید خصوصی خودشان را دارند، مثل هر کانفیگ این‌چنینی: به اشتراک نگذار. ورودی یوتیوب فقط یوتیوب را از بهترین کانفیگت رد می‌کند، بقیه مستقیم.',
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.add_link, size: 18),
                      label: Text(
                        _tr(
                          s,
                          'Add WARP/MASQUE entries',
                          'افزودن ورودی WARP/MASQUE',
                        ),
                      ),
                      onPressed: _warpBusy
                          ? null
                          : () async {
                              setState(() => _warpBusy = true);
                              try {
                                final added = await s.addWarpMasqueEntries();
                                if (ctx.mounted) {
                                  toast(
                                    ctx,
                                    '$added ${_tr(s, 'entries added', 'ورودی اضافه شد')}',
                                  );
                                }
                              } finally {
                                if (mounted) {
                                  setState(() => _warpBusy = false);
                                }
                              }
                            },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.smart_display_outlined, size: 18),
                      label: Text(
                        _tr(s, 'Add YouTube config', 'افزودن کانفیگ یوتیوب'),
                      ),
                      onPressed: () {
                        final ok = s.addYoutubeEntry();
                        toast(
                          ctx,
                          ok
                              ? _tr(
                                  s,
                                  'YouTube config in your list',
                                  'کانفیگ یوتیوب در لیستت هست',
                                )
                              : _tr(
                                  s,
                                  'No base config yet',
                                  'هنوز کانفیگ پایه‌ای نیست',
                                ),
                        );
                      },
                    ),
                  ],
                ),
              ],
            ),
            _section(ctx, s, Icons.radar_outlined, 'Scanners', 'اسکنرها', [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    icon: const Icon(Icons.dns_outlined, size: 18),
                    label: Text(_tr(s, 'DNS Scanner', 'اسکنر DNS')),
                    onPressed: () => Navigator.push(
                      ctx,
                      MaterialPageRoute(builder: (_) => DnsScannerPage(s)),
                    ),
                  ),
                  FilledButton.icon(
                    icon: const Icon(Icons.travel_explore_outlined, size: 18),
                    label: Text(_tr(s, 'IP Scanner', 'اسکنر آی‌پی')),
                    onPressed: () => Navigator.push(
                      ctx,
                      MaterialPageRoute(builder: (_) => IpScannerPage(s)),
                    ),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(
                      Icons.settings_ethernet_outlined,
                      size: 18,
                    ),
                    label: Text(_tr(s, 'Psiphon Settings', 'تنظیمات سایفون')),
                    onPressed: () => Navigator.push(
                      ctx,
                      MaterialPageRoute(builder: (_) => PsiphonSettingsPage(s)),
                    ),
                  ),
                ],
              ),
            ]),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------
// DNS Scanner
// ------------------------------------------------------------------

class DnsScannerPage extends StatefulWidget {
  const DnsScannerPage(this.s, {super.key});
  final Store s;
  @override
  State<DnsScannerPage> createState() => _DnsScannerState();
}

class _DnsScannerState extends State<DnsScannerPage> {
  final _throttle = _RebuildThrottle();
  Store get s => widget.s;
  final _input = TextEditingController(
    text:
        '1.1.1.1\n1.0.0.1\n8.8.8.8\n8.8.4.4\n9.9.9.9\n'
        '178.22.122.100\n185.51.200.2\n78.157.42.100\n78.157.42.101\n'
        '94.140.14.14\n208.67.222.222\n77.88.8.8',
  );
  List<DnsProbeResult> _results = [];
  bool _scanning = false;
  bool _cancel = false;
  int _done = 0, _total = 0;

  @override
  void dispose() {
    _cancel = true;
    _throttle.dispose();
    _input.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    _warnIfTunnelUp(context, s);
    final ips = expandIpText(_input.text, cap: 1024);
    if (ips.isEmpty) {
      toast(
        context,
        _tr(s, 'No valid IPs or CIDRs', 'آی‌پی یا رنج معتبری نیست'),
      );
      return;
    }
    setState(() {
      _scanning = true;
      _cancel = false;
      _results = [];
      _done = 0;
      _total = ips.length;
    });
    var i = 0;
    final out = <DnsProbeResult>[];
    Future<void> worker() async {
      while (i < ips.length && !_cancel) {
        final ip = ips[i++];
        out.add(await probeDnsServer(ip));
        _done++;
        // Sort+rebuild at most every 200 ms, not per probe
        // (32 workers, up to 1024 results).
        _throttle.poke(() {
          if (mounted) setState(() => _results = sortDnsResults(out));
        });
      }
    }

    try {
      await Future.wait(List.generate(min(32, ips.length), (_) => worker()));
    } finally {
      if (mounted) {
        setState(() {
          _results = sortDnsResults(out);
          _scanning = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final best = _results.where((r) => r.ok).firstOrNull;
    return Scaffold(
      appBar: AppBar(title: Text(_tr(s, 'DNS Scanner', 'اسکنر DNS'))),
      // Lazy result rows: up to 1024 GlassCards were built and
      // laid out at once by the plain ListView.
      body: CustomScrollView(
        cacheExtent: 250,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            sliver: SliverToBoxAdapter(
              child: _section(
                context,
                s,
                Icons.dns_outlined,
                'Servers to scan',
                'سرورهای اسکن',
                [
                  _hint(
                    s,
                    'IPs or CIDRs (max 1024). Each answer is validated; a private-IP answer for a public name is flagged suspicious, not healthy.',
                    'آی‌پی یا رنج (حداکثر ۱۰۲۴). هر پاسخ بررسی می‌شود؛ جواب آی‌پی خصوصی برای اسم عمومی مشکوک علامت می‌خورد، نه سالم.',
                  ),
                  TextField(
                    controller: _input,
                    minLines: 4,
                    maxLines: 10,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (_scanning) ...[
                    LinearProgressIndicator(
                      value: _total == 0 ? null : _done / _total,
                    ),
                    const SizedBox(height: 6),
                    Text('$_done / $_total'),
                    const SizedBox(height: 6),
                  ],
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        icon: const Icon(Icons.radar, size: 18),
                        label: Text(_tr(s, 'Scan', 'اسکن')),
                        onPressed: _scanning ? null : _run,
                      ),
                      if (_scanning)
                        OutlinedButton.icon(
                          icon: const Icon(
                            Icons.stop_circle_outlined,
                            size: 18,
                          ),
                          label: Text(s.t('stop')),
                          onPressed: () => setState(() => _cancel = true),
                        ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.clear_all, size: 18),
                        label: Text(_tr(s, 'Clear', 'پاک کردن')),
                        onPressed: _scanning
                            ? null
                            : () => setState(() => _results = []),
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.data_object_outlined, size: 18),
                        label: Text(_tr(s, 'Copy JSON', 'کپی JSON')),
                        onPressed: _results.isEmpty
                            ? null
                            : () => copyText(
                                context,
                                s,
                                const JsonEncoder.withIndent('  ').convert([
                                  for (final r in _results) r.toJson(),
                                ]),
                              ),
                      ),
                      if (best != null)
                        FilledButton.icon(
                          icon: const Icon(
                            Icons.check_circle_outline,
                            size: 18,
                          ),
                          label: Text(
                            '${_tr(s, 'Use best', 'استفاده از بهترین')}: ${best.ip}',
                          ),
                          onPressed: () {
                            s.extra.customDns = best.ip;
                            s.dnsMode = 'custom';
                            s.save();
                            toast(
                              context,
                              _tr(
                                s,
                                'DNS set to ${best.ip} (applies on next connect)',
                                'DNS روی ${best.ip} تنظیم شد (از اتصال بعدی)',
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
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverList.builder(
              itemCount: _results.length,
              addAutomaticKeepAlives: false,
              itemBuilder: (_, i) {
                final r = _results[i];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: GlassCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          r.ok
                              ? Icons.check_circle
                              : (r.suspicious
                                    ? Icons.warning_amber_outlined
                                    : Icons.cancel_outlined),
                          size: 18,
                          color: r.ok
                              ? connectedGreenColor(context)
                              : (r.suspicious
                                    ? warningColor(context)
                                    : dangerColor(context)),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.ip,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (r.answers.isNotEmpty)
                                Text(
                                  '${r.answers.join(', ')}'
                                  '${r.suspicious ? ' · ${_tr(s, 'suspicious answer', 'پاسخ مشکوک')}' : ''}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: mutedColor(context),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Text(
                          r.ms >= 0 ? '${r.ms} ms' : '—',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------
// IP Scanner
// ------------------------------------------------------------------

class IpScannerPage extends StatefulWidget {
  const IpScannerPage(this.s, {super.key, this.initialType = 'Cloudflare'});
  final Store s;
  final String initialType;
  @override
  State<IpScannerPage> createState() => _IpScannerState();
}

class _IpScannerState extends State<IpScannerPage> {
  final _throttle = _RebuildThrottle();
  Store get s => widget.s;
  late String _type = kScannerTypes.contains(widget.initialType)
      ? widget.initialType
      : 'Cloudflare';
  late final _sniCtl = TextEditingController(text: defaultSniFor(_type));
  final _portCtl = TextEditingController(text: '443');
  final _customCtl = TextEditingController();
  int _count = 60;
  List<IpProbeResult> _results = [];
  bool _scanning = false;
  bool _cancel = false;
  int _done = 0, _total = 0;
  String _stage = '';

  @override
  void dispose() {
    _cancel = true;
    _throttle.dispose();
    _sniCtl.dispose();
    _portCtl.dispose();
    _customCtl.dispose();
    super.dispose();
  }

  Future<Map<String, List<String>>> _seeds(String type) async {
    final out = <String, List<String>>{};
    for (final host in edgeSeedHosts(type)) {
      try {
        final addrs = await InternetAddress.lookup(host)
            .timeout(const Duration(seconds: 5));
        out[host] = [
          for (final a in addrs)
            if (a.type == InternetAddressType.IPv4) a.address,
        ];
      } catch (_) {
        out[host] = [];
      }
    }
    return out;
  }

  Future<void> _run() async {
    _warnIfTunnelUp(context, s);
    final sni = _sniCtl.text.trim();
    final port = int.tryParse(_portCtl.text.trim()) ?? 443;
    if (_type != 'WARP' && sni.isEmpty) {
      toast(context, _tr(s, 'Enter an SNI name', 'نام SNI را وارد کن'));
      return;
    }
    setState(() {
      _scanning = true;
      _cancel = false;
      _results = [];
      _done = 0;
      _total = 0;
      _stage = _tr(s, 'Preparing candidates…', 'در حال آماده‌سازی…');
    });
    final rng = Random();
    var candidates = <String>[];
    try {
      if (_type == 'Bunny') {
        _stage = _tr(s, 'Downloading edge list…', 'در حال دانلود لیست لبه…');
        if (mounted) setState(() {});
        final ips = await fetchBunnyEdgeIps();
        if (ips == null) {
          if (mounted) {
            toast(
              context,
              _tr(s, 'Edge list download failed', 'دانلود لیست لبه نشد'),
            );
            setState(() => _scanning = false);
          }
          return;
        }
        candidates = scannerCandidates(
          type: _type,
          count: _count,
          rng: rng,
          bunnyIps: ips,
        );
      } else if (_type == 'Akamai' || _type == 'Fastly') {
        final seeds = await _seeds(_type);
        candidates = scannerCandidates(
          type: _type,
          count: _count,
          rng: rng,
          seeds: seeds,
          ranges: s.rangesFor(_type),
        );
      } else if (_type == 'Cloudflare') {
        candidates = scannerCandidates(
          type: _type,
          count: _count,
          rng: rng,
          ranges: s.rangesFor('Cloudflare'),
        );
      } else if (_type == 'WARP') {
        candidates = scannerCandidates(
          type: _type,
          count: min(_count, 30),
          rng: rng,
        );
      } else {
        candidates = scannerCandidates(
          type: _type,
          count: _count,
          rng: rng,
          customText: _customCtl.text,
        );
      }
    } catch (e) {
      if (mounted) {
        toast(context, '$e');
        setState(() => _scanning = false);
      }
      return;
    }
    if (candidates.isEmpty) {
      if (mounted) {
        toast(context, _tr(s, 'No candidates', 'کاندیدایی نیست'));
        setState(() => _scanning = false);
      }
      return;
    }
    setState(() {
      _total = candidates.length;
      _stage = _type == 'WARP'
          ? _tr(
              s,
              'Proving endpoints through the core (sequential)…',
              'اثبات نقطه‌ها از داخل هسته (یکی‌یکی)…',
            )
          : _tr(s, 'TLS + SNI probe…', 'تست TLS و SNI…');
    });
    List<IpProbeResult> results;
    try {
      results = await _scanCandidates(candidates, sni, port);
    } finally {
      if (mounted) {
        setState(() {
          _scanning = false;
          _stage = '';
        });
      }
    }
    if (mounted) {
      setState(() => _results = sortProbeResults(results));
    }
  }

  Future<List<IpProbeResult>> _scanCandidates(
    List<String> candidates,
    String sni,
    int port,
  ) async {
    List<IpProbeResult> results;
    if (_type == 'WARP') {
      // UDP WireGuard: only a real core delay test proves an
      // endpoint, and the native delay queue is sequential.
      results = [];
      for (final ip in candidates) {
        if (_cancel) break;
        final ms = await s.warpDelayForIp(ip);
        results.add(
          IpProbeResult(
            ip: ip,
            ms: ms >= 0 ? ms : -1,
            certStatus: ms >= 0 ? 'traffic' : 'no-traffic',
            detail: ms >= 0
                ? _tr(s, 'traffic passed through core', 'ترافیک از هسته رد شد')
                : _tr(s, 'no traffic proof', 'اثبات ترافیکی نشد'),
          ),
        );
        if (mounted) {
          setState(() {
            _done++;
            _results = sortProbeResults(results);
          });
        }
      }
    } else {
      results = await runIpScan(
        ips: candidates,
        probe: (ip) => probeTlsIp(
          ip,
          sni,
          port: port,
          path: _type == 'Cloudflare' ? '/cdn-cgi/trace' : '/',
          httpRequired: _type != 'Masque',
        ),
        onProgress: (d, t) {
          // Progress ticks per probe (up to 300): batch the
          // page rebuilds instead of one per completion.
          _done = d;
          _throttle.poke(() {
            if (mounted) setState(() {});
          });
        },
        cancelled: () => _cancel,
      );
    }
    return results;
  }

  String _certLabel(IpProbeResult r) => switch (r.certStatus) {
    'valid' => _tr(s, 'cert valid', 'گواهی معتبر'),
    'invalid' => _tr(s, 'cert mismatch', 'گواهی ناهمخوان'),
    'traffic' => _tr(s, 'traffic proven', 'ترافیک اثبات شد'),
    'no-traffic' => _tr(s, 'no traffic', 'بدون ترافیک'),
    _ => _tr(s, 'no TLS answer', 'پاسخ TLS نیست'),
  };

  @override
  Widget build(BuildContext context) {
    final matched = _results.where((r) => r.matched).length;
    return Scaffold(
      appBar: AppBar(title: Text(_tr(s, 'IP Scanner', 'اسکنر آی‌پی'))),
      // Lazy result rows (up to 300), same as the DNS scanner.
      body: CustomScrollView(
        cacheExtent: 250,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            sliver: SliverToBoxAdapter(
              child: _section(
                context,
                s,
                Icons.travel_explore_outlined,
                'Scan clean IPs',
                'اسکن آی‌پی تمیز',
                [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final t in kScannerTypes)
                        ChoiceChip(
                          label: Text(t),
                          selected: _type == t,
                          onSelected: _scanning
                              ? null
                              : (_) => setState(() {
                                  _type = t;
                                  _sniCtl.text = defaultSniFor(t);
                                }),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _hint(
                    s,
                    _type == 'WARP'
                        ? 'WARP endpoints are UDP: each candidate is proven with a real core delay test through a WARP config (max 30, sequential). No ping is presented as proof.'
                        : 'Matched = TLS certificate validates for the SNI and the edge answers. Cert-mismatch IPs are shown with the certificate they presented, never counted as matched.',
                    _type == 'WARP'
                        ? 'نقطه‌های WARP از نوع UDP هستند: هر کاندیدا با تست تأخیر واقعی هسته از داخل کانفیگ WARP اثبات می‌شود (حداکثر ۳۰، یکی‌یکی). هیچ پینگی به‌عنوان اثبات نشان داده نمی‌شود.'
                        : 'همخوان یعنی گواهی TLS برای SNI معتبر است و لبه جواب می‌دهد. آی‌پی‌های با گواهی ناهمخوان با همان گواهی‌ای که نشان دادند نمایش داده می‌شوند و همخوان حساب نمی‌شوند.',
                  ),
                  if (_type != 'WARP')
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: _sniCtl,
                            decoration: const InputDecoration(
                              labelText: 'SNI',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: _portCtl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Port',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  if (_type == 'Custom') ...[
                    const SizedBox(height: 10),
                    TextField(
                      controller: _customCtl,
                      minLines: 3,
                      maxLines: 8,
                      decoration: InputDecoration(
                        labelText: _tr(s, 'IPs or CIDRs', 'آی‌پی یا رنج'),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Text('${_tr(s, 'Count', 'تعداد')}: $_count'),
                      Expanded(
                        child: Slider(
                          value: _count.toDouble(),
                          min: 10,
                          max: 300,
                          divisions: 29,
                          onChanged: _scanning
                              ? null
                              : (v) => setState(() => _count = v.round()),
                        ),
                      ),
                    ],
                  ),
                  if (_scanning) ...[
                    LinearProgressIndicator(
                      value: _total == 0 ? null : _done / _total,
                    ),
                    const SizedBox(height: 6),
                    Text('$_stage $_done / $_total'),
                    const SizedBox(height: 6),
                  ],
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        icon: const Icon(Icons.radar, size: 18),
                        label: Text(_tr(s, 'Scan', 'اسکن')),
                        onPressed: _scanning ? null : _run,
                      ),
                      if (_scanning)
                        OutlinedButton.icon(
                          icon: const Icon(
                            Icons.stop_circle_outlined,
                            size: 18,
                          ),
                          label: Text(s.t('stop')),
                          onPressed: () => setState(() => _cancel = true),
                        ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.clear_all, size: 18),
                        label: Text(_tr(s, 'Clear', 'پاک کردن')),
                        onPressed: _scanning
                            ? null
                            : () => setState(() => _results = []),
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.sort, size: 18),
                        label: Text(
                          _tr(s, 'Sort by latency', 'مرتب‌سازی با تأخیر'),
                        ),
                        onPressed: _results.isEmpty
                            ? null
                            : () => setState(
                                () => _results = sortProbeResults(_results),
                              ),
                      ),
                    ],
                  ),
                  if (_results.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      '$matched ${_tr(s, 'matched', 'همخوان')} / ${_results.length}',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.copy_all_outlined, size: 18),
                          label: Text(
                            _tr(s, 'Copy matched IPs', 'کپی آی‌پی‌های همخوان'),
                          ),
                          onPressed: matched == 0
                              ? null
                              : () => copyText(
                                  context,
                                  s,
                                  exportMatchedIps(_results),
                                ),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(
                            Icons.data_object_outlined,
                            size: 18,
                          ),
                          label: Text(_tr(s, 'Copy JSON', 'کپی JSON')),
                          onPressed: () =>
                              copyText(context, s, exportProbeJson(_results)),
                        ),
                        FilledButton.icon(
                          icon: const Icon(Icons.playlist_add, size: 18),
                          label: Text(
                            _tr(
                              s,
                              'Fill CDN IPs list (max 64)',
                              'پر کردن لیست آی‌پی CDN (حداکثر ۶۴)',
                            ),
                          ),
                          onPressed: matched == 0
                              ? null
                              : () {
                                  s.extra.cdnIps = parseCdnIps(
                                    exportMatchedIps(_results),
                                  );
                                  if (ExtraSettings.kCdnTypes.contains(_type)) {
                                    s.extra.cdnType = _type;
                                  }
                                  s.save();
                                  toast(
                                    context,
                                    '${s.extra.cdnIps.length} ${_tr(s, 'IPs saved to CDN list', 'آی‌پی در لیست CDN ذخیره شد')}',
                                  );
                                },
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverList.builder(
              itemCount: _results.length,
              addAutomaticKeepAlives: false,
              itemBuilder: (_, i) {
                final r = _results[i];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: GlassCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          r.matched
                              ? Icons.check_circle
                              : (r.certStatus == 'invalid'
                                    ? Icons.warning_amber_outlined
                                    : Icons.cancel_outlined),
                          size: 18,
                          color: r.matched
                              ? connectedGreenColor(context)
                              : (r.certStatus == 'invalid'
                                    ? warningColor(context)
                                    : dangerColor(context)),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.ip,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Text(
                                [
                                  _certLabel(r),
                                  if (r.httpStatus > 0) 'HTTP ${r.httpStatus}',
                                  if (r.detail.isNotEmpty) r.detail,
                                  if (r.certSubject.isNotEmpty) r.certSubject,
                                ].join(' · '),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: mutedColor(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Text(
                          r.ms >= 0 ? '${r.ms} ms' : '—',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
