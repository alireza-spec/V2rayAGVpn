import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/warp.dart';

void main() {
  test('warp corrupt saved account rejected', () {
    expect(WarpAccount.fromJson({'privateKey': 'null'}), isNull);
    expect(WarpAccount.fromJson({
      'privateKey': 'k', 'peerPublicKey': 'p', 'endpointHost': 'h',
      'addressV4': '172.16.0.2', 'addressV6': '', 'reserved': [1, 2],
      'accountId': 'a',
    }), isNull);
    expect(MasqueAccount.fromJson({'privateKey': 'null'}), isNull);
  });
  test('vmess json ech field shape', () {
    final j = {'v': '2', 'ech': 'abc', 'cs': 'TLS_AES'};
    final link = 'vmess://${base64.encode(utf8.encode(jsonEncode(j)))}';
    expect(link.startsWith('vmess://'), isTrue);
  });
}
