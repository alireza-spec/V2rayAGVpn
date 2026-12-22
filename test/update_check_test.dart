import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';

void main() {
  test('newer tag is an update (semver, minor bump included)', () {
    expect(updateAvailableFor('v10.1.13', '10112'), true);
    // The old digit-strip comparison missed this: 1020 < 10112.
    expect(updateAvailableFor('v10.2.0', '10112'), true);
    expect(updateAvailableFor('v11.0.0', '10112'), true);
  });

  test('same or older tag is not an update', () {
    expect(updateAvailableFor('v$kAppVersion', '10112'), false);
    expect(updateAvailableFor('v10.1.11', '10112'), false);
    // A version reset (2.0.0 after 10.1.x) must never badge.
    expect(updateAvailableFor('v2.0.0', '10112'), false);
  });

  test('garbage tag is not an update', () {
    expect(updateAvailableFor('draft', '10112'), false);
    expect(compareVersions('v10.1.12', '10.1.12'), 0);
    expect(compareVersions('10.2', '10.1.12') > 0, true);
  });
}
