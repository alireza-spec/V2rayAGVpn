// Smart group auto-fastest + shareable routing profile.
//
// Smart group: pick a group (personal, favorites, a profile, a
// subscription), the app real-delay tests what is stale, ranks
// by the measured results and connects the fastest, falling
// over to the next candidates. Routing profile: export the
// current routing settings as one routing:// link, or import
// one from the clipboard. Both run on the store's real
// machinery; this page is only the glass surface.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/store.dart';
import '../engine/routing_profile.dart';
import 'share_links.dart' show shareTr, showShareLinkSheet;
import 'theme_colors.dart';

BoxDecoration _glass(BuildContext context, {double radius = 20}) {
  final cs = Theme.of(context).colorScheme;
  return BoxDecoration(
    color: cs.surface.withValues(alpha: .72),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(color: cs.onSurface.withValues(alpha: .10)),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: .14),
        blurRadius: 14,
        offset: const Offset(0, 4),
      ),
    ],
  );
}

class SmartToolsPage extends StatefulWidget {
  const SmartToolsPage(this.s, {super.key});
  final Store s;
  @override
  State<SmartToolsPage> createState() => _SmartToolsState();
}

class _SmartToolsState extends State<SmartToolsPage> {
  final _nameCtl = TextEditingController();

  @override
  void dispose() {
    _nameCtl.dispose();
    super.dispose();
  }

  String _tr(String en, String fa) => shareTr(widget.s, en, fa);

  int? _bestPing(List<String> links) {
    int? best;
    for (final l in links) {
      final p = widget.s.pings[l];
      if (p != null && p > 0 && (best == null || p < best)) best = p;
    }
    return best;
  }

  Widget _groupRow(String name, List<String> links) {
    final s = widget.s;
    final best = _bestPing(links);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                Text(
                  '${links.length} ${_tr('configs', 'کانفیگ')}'
                  '${best == null ? '' : ' · ${_tr('best known', 'بهترین شناخته‌شده')} $best ms'}',
                  style: TextStyle(color: mutedColor(context), fontSize: 12),
                ),
              ],
            ),
          ),
          FilledButton.tonalIcon(
            icon: const Icon(Icons.bolt, size: 18),
            label: Text(_tr('Fastest', 'سریع‌ترین')),
            onPressed: links.isEmpty || s.smartGroupBusy
                ? null
                : () => s.connectSmartGroup(links, label: name),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return Scaffold(
      appBar: AppBar(
        title: Text(_tr('Smart group & routing', 'گروه هوشمند و مسیریابی')),
      ),
      body: ListenableBuilder(
        listenable: s,
        builder: (ctx, _) {
          final groups = <(String, List<String>)>[
            (_tr('Personal', 'شخصی'), s.myLinks),
            (_tr('Favorites', 'علاقه‌مندی‌ها'), s.favorites),
            for (final e in s.profiles.entries) (e.key, e.value),
            for (final u in s.mySubs)
              (
                s.subNames[u] ?? Uri.tryParse(u)?.host ?? u,
                s.subLinks[u] ?? const <String>[],
              ),
          ];
          final rp = s.routingProfile;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: _glass(ctx),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.auto_awesome_outlined),
                        const SizedBox(width: 10),
                        Text(
                          _tr(
                            'Smart group: auto-fastest',
                            'گروه هوشمند: سریع‌ترین خودکار',
                          ),
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _tr(
                        'Real-delay tests the stale configs in the group (up to 80), ranks by the measured ping, connects the fastest and falls over to the next ones if a connect fails. Fresh results are reused, proven-dead configs are skipped.',
                        'کانفیگ‌های کهنه گروه را با تست واقعی تأخیر می‌سنجد (تا ۸۰ تا)، بر اساس پینگ اندازه‌گیری‌شده مرتب می‌کند، سریع‌ترین را وصل می‌کند و اگر اتصالی fail شد سراغ بعدی‌ها می‌رود. نتیجه‌های تازه دوباره استفاده می‌شوند و کانفیگ‌های مرده رد می‌شوند.',
                      ),
                      style: TextStyle(
                        color: mutedColor(context),
                        fontSize: 12,
                      ),
                    ),
                    if (s.smartGroupBusy || s.smartGroupStatus.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          if (s.smartGroupBusy)
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          if (s.smartGroupBusy) const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              s.smartGroupStatus,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 6),
                    for (final g in groups) _groupRow(g.$1, g.$2),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: _glass(ctx),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.alt_route_outlined),
                        const SizedBox(width: 10),
                        Text(
                          _tr('Routing profile link', 'لینک پروفایل مسیریابی'),
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _tr(
                        'One link carrying only your routing settings: Iran-direct, DNS, QUIC block, IPv6, per-app mode and bypass apps. No config and no key inside. Importing applies it from the next connect.',
                        'یک لینک که فقط تنظیمات مسیریابی تو را دارد: مستقیم ایران، DNS، بستن QUIC، IPv6، حالت برنامه‌ها و برنامه‌های دورزننده. هیچ کانفیگ و کلیدی داخلش نیست. وارد کردنش از اتصال بعدی اعمال می‌شود.',
                      ),
                      style: TextStyle(
                        color: mutedColor(context),
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '${_tr('Iran direct', 'مستقیم ایران')}: ${rp.iranDirect ? _tr('on', 'روشن') : _tr('off', 'خاموش')} · '
                      'DNS: ${rp.dnsMode} · QUIC: ${rp.blockQuic ? _tr('blocked', 'بسته') : _tr('open', 'باز')} · '
                      'IPv6: ${rp.useIpv6 ? _tr('on', 'روشن') : _tr('off', 'خاموش')} · '
                      '${_tr('apps', 'برنامه‌ها')}: ${rp.appMode}/${rp.appSet.length} · '
                      '${_tr('bypass', 'دورزننده')}: ${rp.bypass.length}',
                      style: const TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _nameCtl,
                      decoration: InputDecoration(
                        labelText: _tr(
                          'Profile name (optional)',
                          'نام پروفایل (اختیاری)',
                        ),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.upload_outlined, size: 18),
                          label: Text(_tr('Export link', 'خروجی لینک')),
                          onPressed: () {
                            final base = s.routingProfile;
                            final named = RoutingProfile(
                              name: _nameCtl.text.trim(),
                              iranDirect: base.iranDirect,
                              dnsMode: base.dnsMode,
                              blockQuic: base.blockQuic,
                              useIpv6: base.useIpv6,
                              appMode: base.appMode,
                              appSet: base.appSet,
                              bypass: base.bypass,
                            );
                            showShareLinkSheet(
                              ctx,
                              s,
                              title: _tr('Routing profile', 'پروفایل مسیریابی'),
                              link: encodeRoutingLink(named),
                            );
                          },
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.content_paste, size: 18),
                          label: Text(
                            _tr(
                              'Import from clipboard',
                              'وارد کردن از کلیپ‌بورد',
                            ),
                          ),
                          onPressed: () async {
                            final text =
                                (await Clipboard.getData('text/plain'))?.text ??
                                '';
                            RoutingProfile? found;
                            for (final link in extractRoutingLinks(text)) {
                              found = decodeRoutingLink(link);
                              if (found != null) break;
                            }
                            if (!ctx.mounted) return;
                            if (found == null) {
                              ScaffoldMessenger.of(ctx).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    _tr(
                                      'No routing profile link in the clipboard',
                                      'لینک پروفایل مسیریابی در کلیپ‌بورد نیست',
                                    ),
                                  ),
                                ),
                              );
                              return;
                            }
                            s.applyRoutingProfile(found);
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text(
                                  _tr(
                                    'Routing profile applied — takes effect on the next connect',
                                    'پروفایل مسیریابی اعمال شد — از اتصال بعدی اثر می‌کند',
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
