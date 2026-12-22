import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:v2rayag/engine/share_relay.dart';

/// Minimal fake SOCKS5 server: no-auth when [user] is empty,
/// otherwise demands username/password and checks them.
Future<ServerSocket> fakeSocks({String user = '', String pass = ''}) async {
  final server = await ServerSocket.bind('127.0.0.1', 0);
  server.listen((sock) {
    final buf = <int>[];
    var stage = 0;
    sock.listen((chunk) {
      buf.addAll(chunk);
      if (stage == 0 && buf.length >= 2) {
        final n = buf[1];
        if (buf.length < 2 + n) return;
        final methods = buf.sublist(2, 2 + n);
        buf.removeRange(0, 2 + n);
        if (user.isEmpty) {
          sock.add([0x05, 0x00]);
          stage = 2;
        } else if (methods.contains(0x02)) {
          sock.add([0x05, 0x02]);
          stage = 1;
        } else {
          sock.add([0x05, 0xFF]);
          sock.destroy();
        }
      }
      if (stage == 1 && buf.length >= 2) {
        final ulen = buf[1];
        if (buf.length < 2 + ulen + 1) return;
        final plen = buf[2 + ulen];
        if (buf.length < 2 + ulen + 1 + plen) return;
        final u = String.fromCharCodes(buf.sublist(2, 2 + ulen));
        final pw = String.fromCharCodes(buf.sublist(3 + ulen, 3 + ulen + plen));
        sock.add([0x01, (u == user && pw == pass) ? 0x00 : 0x01]);
        stage = 2;
      }
    });
  });
  return server;
}

void main() {
  group('probeSocksTarget', () {
    test('no-auth target accepts', () async {
      final srv = await fakeSocks();
      addTearDown(srv.close);
      expect(await probeSocksTarget(srv.port), isTrue);
    });

    test('known-auth target accepts only with the right credentials', () async {
      final srv = await fakeSocks(user: 'v2rayag-x', pass: 'secret');
      addTearDown(srv.close);
      expect(await probeSocksTarget(srv.port), isFalse);
      expect(
        await probeSocksTarget(srv.port, user: 'v2rayag-x', pass: 'wrong'),
        isFalse,
      );
      expect(
        await probeSocksTarget(srv.port, user: 'v2rayag-x', pass: 'secret'),
        isTrue,
      );
    });

    test('closed port rejects', () async {
      final srv = await fakeSocks();
      final port = srv.port;
      await srv.close();
      expect(await probeSocksTarget(port), isFalse);
    });
  });
}
