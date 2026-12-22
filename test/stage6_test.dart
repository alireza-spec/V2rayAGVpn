import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/app/store.dart';

void main() {
  test('stripped restore preserves current secrets', () {
    final restored = <String, dynamic>{
      'myLinks': ['vless://x'], 'aiApiKey': '', 'mySubs': <String>[],
      'warpAccount': null, 'theme': 'forest',
    };
    final current = <String, dynamic>{
      'aiApiKey': 'k1', 'mySubs': ['https://sub.example/x'],
      'warpAccount': {'privateKey': 'pk'}, 'theme': 'black',
    };
    final out = mergePreservedSecrets(restored, current);
    expect(out['aiApiKey'], 'k1');
    expect(out['mySubs'], ['https://sub.example/x']);
    expect((out['warpAccount'] as Map)['privateKey'], 'pk');
    expect(out['theme'], 'forest'); // non-secret from backup wins
    expect(restored['aiApiKey'], ''); // input untouched
  });
  test('empty current secrets do not overwrite', () {
    final out = mergePreservedSecrets(
        {'aiApiKey': 'from-backup'}, {'aiApiKey': ''});
    expect(out['aiApiKey'], 'from-backup');
  });
}
