import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';

void main() {
  test('legacy tabs map to merged tabs', () {
    expect(Store.mapLegacyTab(0), Store.kTabHome);
    expect(Store.mapLegacyTab(1), Store.kTabServers);
    expect(Store.mapLegacyTab(2), Store.kTabServers);
    expect(Store.mapLegacyTab(3), Store.kTabTools);
    expect(Store.mapLegacyTab(4), Store.kTabSettings);
  });
  test('blue check viaTab: configs and subs both merged Servers', () {
    expect(Store.normalizeViaTab(1), Store.kTabServers);
    expect(Store.normalizeViaTab(2), Store.kTabServers);
    expect(Store.normalizeViaTab(3), Store.kTabTools);
    expect(Store.normalizeViaTab(-1), -1);
  });
}
