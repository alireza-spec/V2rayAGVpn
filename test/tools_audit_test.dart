import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';
import 'package:v2rayag/engine/flutter_vless_core.dart';
import 'package:v2rayag/ui/net_tools.dart';
import 'package:v2rayag/ui/pages.dart';

// Tools tab audit: the four groups render with every tool, the
// domain/DNS defaults are current and valid, and typed input is
// validated instead of becoming a fake "blocked"/"no reply" row.
void main() {
  group('domain checker defaults', () {
    test('unique, valid, current 2026 Iran-relevant set', () {
      expect(defaultCheckDomains.toSet().length, defaultCheckDomains.length);
      expect(defaultCheckDomains.length, greaterThanOrEqualTo(55));
      for (final d in defaultCheckDomains) {
        expect(normalizeDomainInput(d), d, reason: d);
      }
      // AI / social / streaming / dev / gaming people test in Iran
      for (final d in [
        'chatgpt.com', 'claude.ai', 'gemini.google.com', 'perplexity.ai',
        'deepseek.com', 'telegram.org', 'instagram.com', 'tiktok.com',
        'threads.com', 'discord.com', 'youtube.com', 'netflix.com',
        'github.com', 'store.steampowered.com', 'digikala.com', 'aparat.com',
      ]) {
        expect(defaultCheckDomains, contains(d), reason: d);
      }
      // Stale / low-value entries removed (threads.net moved to
      // threads.com in Apr 2025)
      for (final d in [
        'threads.net', 'codepen.io', 'imgur.com', 'quora.com',
        'salesforce.com', 'etsy.com', 'ebay.com', 'cnn.com',
        'nytimes.com', 'wordpress.com', 'intel.com', 'nvidia.com',
      ]) {
        expect(defaultCheckDomains, isNot(contains(d)), reason: d);
      }
    });

    test('normalizeDomainInput accepts URLs, rejects junk', () {
      expect(normalizeDomainInput('https://ChatGPT.com/path?q=1'), 'chatgpt.com');
      expect(normalizeDomainInput('example.com:8443'), 'example.com');
      expect(normalizeDomainInput('sub.example.co.ir.'), 'sub.example.co.ir');
      expect(normalizeDomainInput('1.1.1.1'), '1.1.1.1');
      expect(normalizeDomainInput('not a domain'), isNull);
      expect(normalizeDomainInput('localhost'), isNull);
      expect(normalizeDomainInput('-bad-.com'), isNull);
      expect(normalizeDomainInput('example.123'), isNull);
      expect(normalizeDomainInput(''), isNull);
    });
  });

  group('DNS defaults', () {
    test('unique valid IPv4, Iran resolvers included', () {
      final ips = dnsProviderDefaults.map((e) => e.ip).toList();
      expect(ips.toSet().length, ips.length);
      for (final ip in ips) {
        expect(isValidIpv4(ip), isTrue, reason: ip);
      }
      expect(ips, containsAll(['178.22.122.100', '78.157.42.100', '76.76.10.0', '1.1.1.1', '8.8.8.8']));
    });

    test('isValidIpv4 rejects out-of-range octets', () {
      expect(isValidIpv4('1.1.1.1'), isTrue);
      expect(isValidIpv4('999.1.1.1'), isFalse);
      expect(isValidIpv4('1.1.1'), isFalse);
      expect(isValidIpv4('a.b.c.d'), isFalse);
      expect(isValidIpv4(''), isFalse);
    });
  });

  test('expandIps handles ranges, CIDR and the cap', () {
    expect(expandIps('10.0.0.1 10.0.0.3-10.0.0.4'), ['10.0.0.1', '10.0.0.3', '10.0.0.4']);
    expect(expandIps('10.0.0.0/30'), ['10.0.0.1', '10.0.0.2']);
    expect(expandIps('999.0.0.1 nope'), isEmpty);
    expect(expandIps('10.0.0.0/24').length, 254);
  });

  Future<Store> pumpTools(WidgetTester tester, {String lang = 'en'}) async {
    tester.view.physicalSize = const Size(900, 5200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Store starts un-cancellable 30-min periodic timers; create
    // it in the real zone so the fake-async invariant does not
    // fail an otherwise passing UI test.
    late Store s;
    await tester.runAsync(() async => s = Store(FlutterVlessCore(), const []));
    s.lang = lang;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ToolsPage(s))));
    await tester.pump();
    return s;
  }

  testWidgets('Tools tab: four groups, every tool present (EN)', (tester) async {
    await pumpTools(tester);
    for (final title in ['Connect, chain & share', 'Scan & find', 'Test & check', 'Convert']) {
      expect(find.text(title), findsOneWidget, reason: title);
    }
    // Connect group: fronting fields + chain + share (labelled
    // Share VPN, not the old misleading "Share the app")
    expect(find.text('Clean IP'), findsOneWidget);
    expect(find.text('Host / SNI domain'), findsOneWidget);
    expect(find.text('Chain configs'), findsOneWidget);
    expect(find.text('Share VPN'), findsOneWidget);
    expect(find.text('Share the app'), findsNothing);
    // Scan group
    expect(find.text('IP scanner'), findsOneWidget);
    expect(find.textContaining('Host / SNI finder'), findsOneWidget);
    // Long host grid starts collapsed: its test button is absent
    // until the section is opened.
    expect(find.text('Find the best host for my network'), findsNothing);
    await tester.tap(find.textContaining('Host / SNI finder'));
    await tester.pumpAndSettle();
    expect(find.text('Find the best host for my network'), findsOneWidget);
    // Test group
    for (final title in ['Core self-test', 'Check my IP', 'DNS latency test', 'Domain checker', 'Port checker', 'Leak test & kill switch']) {
      expect(find.text(title), findsOneWidget, reason: title);
    }
    // Convert group
    expect(find.text('Vless config modifier'), findsOneWidget);
    expect(find.text('Base64 encode / decode'), findsOneWidget);
  });

  testWidgets('Tools tab: group titles in Persian', (tester) async {
    await pumpTools(tester, lang: 'fa');
    for (final title in ['اتصال، زنجیره و اشتراک', 'اسکن و پیدا کردن', 'تست و بررسی', 'تبدیل']) {
      expect(find.text(title), findsOneWidget, reason: title);
    }
  });

  testWidgets('domain checker: defaults listed, junk custom rejected, URL normalised', (tester) async {
    final s = await pumpTools(tester);
    await tester.tap(find.text('Domain checker'));
    await tester.pumpAndSettle();
    expect(find.byType(DomainCheckPage), findsOneWidget);
    expect(find.text('chatgpt.com'), findsOneWidget);
    expect(find.text('threads.com'), findsOneWidget);
    expect(find.text('threads.net'), findsNothing);
    // Junk input: honest error, no fake row added
    await tester.enterText(find.byType(TextField).first, 'not a domain');
    await tester.tap(find.text(s.t('addcustom')));
    await tester.pump();
    expect(find.text(s.t('invaliddomain')), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'not a domain'), findsNothing);
    // Pasted URL normalises to the bare domain
    await tester.enterText(find.byType(TextField).first, 'https://Example.ORG/some/path');
    await tester.tap(find.text(s.t('addcustom')));
    await tester.pump();
    expect(find.text('example.org'), findsOneWidget);
  });

  testWidgets('DNS page rejects a fake custom IP; port defaults are TCP-real', (tester) async {
    tester.view.physicalSize = const Size(900, 5200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late Store s;
    await tester.runAsync(() async => s = Store(FlutterVlessCore(), const []));
    await tester.pumpWidget(MaterialApp(home: DnsTestPage(s)));
    await tester.pump();
    expect(find.text('Electro (Iran)'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '999.999.1.1');
    await tester.tap(find.text(s.t('addcustom')));
    await tester.pump();
    expect(find.text(s.t('invalidip')), findsOneWidget);

    await tester.pumpWidget(MaterialApp(home: PortCheckPage(s)));
    await tester.pump();
    final portsField = tester.widgetList<TextField>(find.byType(TextField)).last;
    // 2408 is WARP/WireGuard UDP; a TCP check of it always read
    // "closed". It must not be a default any more.
    expect(portsField.controller!.text, isNot(contains('2408')));
    expect(portsField.controller!.text, contains('443'));
  });
}
