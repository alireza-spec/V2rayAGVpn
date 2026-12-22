import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/providers.dart';
import 'package:v2rayag/engine/pool_engine.dart';

void main() {
  test('default order strongest first, Fast last', () {
    expect(kDefaultProviderOrder.first, 'v2rayag');
    expect(kDefaultProviderOrder.indexOf('fast'), greaterThan(kDefaultProviderOrder.indexOf('antifilter')));
  });
  test('untouched old default migrates, custom order kept', () {
    final known = kOldDefaultProviderOrder;
    expect(migrateProviderOrder(kOldDefaultProviderOrder, known), kDefaultProviderOrder);
    final custom = ['ai', 'fast', 'update', 'v2rayag', 'antifilter', 'hiddify', 'unlimited'];
    expect(migrateProviderOrder(custom, known), custom);
  });
  test('bundle carries prewarm winner', () {
    final b = ProviderBundle('v2rayag', 'X', ['a', 'b'], const {}, 'b');
    expect(b.preferredLink, 'b');
  });
  test('verify budget is 8 seconds', () {
    expect(PoolEngine.verifyBudget, const Duration(seconds: 8));
  });
}
