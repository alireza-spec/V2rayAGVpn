import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/providers.dart';

void main() {
  test('dead jetnox sources are filtered', () {
    expect(isDeadSourceUrl('https://api.jetnox.co/sub/abc'), isTrue);
    expect(isDeadSourceUrl('https://bot.kahrobas.shop/sub.txt'), isFalse);
    final live = filterDeadSources(const [
      ProviderSource('https://api.jetnox.co/a'),
      ProviderSource('https://bot.kahrobas.shop/sub.txt'),
    ]);
    expect(live.length, 1);
    expect(countDeadSourcesInText('https://api.jetnox.co/a https://api.jetnox.co/b'), 2);
  });
  test('empty mahsa pointer source is filtered', () {
    expect(isDeadSourceUrl('https://raw.githubusercontent.com/hiddify/hiddify-app/refs/heads/main/test.configs/mahsa#Mahsa'), isTrue);
  });
  test('fallback Fast has a live source', () {
    final fast = kProviders.firstWhere((p) => p.id == 'fast');
    expect(fast.sources, isNotEmpty);
    expect(fast.sources.any((s) => isDeadSourceUrl(s.url)), isFalse);
  });
}
