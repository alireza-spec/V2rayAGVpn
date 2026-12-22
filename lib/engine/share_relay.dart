// Share VPN relay (v1.0.7): exposes the phone's tunnel on the LAN
// as a SOCKS5 proxy, so a second device can ride this phone's
// tunnel with no subscription of its own.
//
// The relay itself speaks no proxy protocol: it forwards raw TCP
// between a LAN client and the phone's own local SOCKS5 proxy, so
// the SOCKS handshake (including any auth) passes through
// end-to-end. That is also why the target must answer a no-auth
// greeting: in VPN mode the plugin locks its loopback inbounds
// with random credentials only the system knows, so a relay there
// would hand joiners a proxy that always rejects them. Proxy mode
// (core) and Psiphon keep their local SOCKS open, so those are the
// shareable paths. The relay binds 0.0.0.0, which covers both the
// Wi-Fi interface and the hotspot interface, and it dies with the
// connection (Store.disconnectAll stops it): a relay with no
// tunnel behind it would hand joiners a dead proxy.

import 'dart:async';
import 'dart:io';

class ShareTarget {
  final int port;
  final String source; // 'Psiphon' or 'Core'
  const ShareTarget(this.port, this.source);
}

/// True only for a real no-auth SOCKS5 answer (0x05 0x00). A port
/// that demands auth (0x05 0x02), speaks HTTP, or stays silent is
/// NOT usable as a relay target.
Future<bool> _probeSocksNoAuth(int port) async {
  Socket? s;
  try {
    s = await Socket.connect('127.0.0.1', port, timeout: const Duration(milliseconds: 600));
    s.add([0x05, 0x01, 0x00]);
    final reply = await s.first.timeout(const Duration(milliseconds: 800));
    return reply.length >= 2 && reply[0] == 0x05 && reply[1] == 0x00;
  } catch (_) {
    return false;
  } finally {
    try {
      await s?.close();
    } catch (_) {}
  }
}

class ShareRelay {
  ServerSocket? _server;
  StreamSubscription<Socket>? _sub;
  int port = 0;
  int targetPort = 0;
  String targetSource = '';
  List<String> lanIps = [];
  int connections = 0;
  // v10.1.12: per-session credentials. Anyone on the Wi-Fi used
  // to ride the tunnel (and the sub's quota) with no auth.
  String user = '';
  String pass = '';
  final Set<Socket> _live = {};

  /// Finds a shareable local SOCKS5 proxy: Psiphon's SOCKS port
  /// first (it carries the Psiphon tunnel, including combo mode's
  /// Psiphon leg), then the core's candidates. Returns null when
  /// nothing answers a no-auth greeting — the honest "cannot share
  /// from this mode" signal, not a relay that fails later.
  Future<ShareTarget?> detectTarget({int? psiphonSocks, required List<int> coreCandidates}) async {
    if (psiphonSocks != null && psiphonSocks > 0 && await _probeSocksNoAuth(psiphonSocks)) {
      return ShareTarget(psiphonSocks, 'Psiphon');
    }
    for (final p in coreCandidates) {
      if (p > 0 && await _probeSocksNoAuth(p)) return ShareTarget(p, 'Core');
    }
    return null;
  }

  /// Binds [listenPort], falling back to the next 9 ports when it
  /// is taken, and forwards every LAN connection to the local
  /// SOCKS proxy on [targetPort]. Throws when no port binds.
  Future<void> start({required int listenPort, required int targetPort, String user = '', String pass = ''}) async {
    this.targetPort = targetPort;
    this.user = user;
    this.pass = pass;
    ServerSocket? srv;
    Object? lastErr;
    for (var p = listenPort; p < listenPort + 10; p++) {
      try {
        srv = await ServerSocket.bind(InternetAddress.anyIPv4, p);
        break;
      } catch (e) {
        lastErr = e;
      }
    }
    if (srv == null) throw lastErr ?? StateError('Could not bind a share port');
    _server = srv;
    port = srv.port;
    lanIps = await _lanIps();
    _sub = srv.listen(_handle);
  }

  /// LAN addresses the joiner can actually reach: private ranges
  /// only, and never the VPN tunnel or cellular interfaces. The old
  /// version listed every non-loopback IPv4, so the card advertised
  /// the phone's public cellular IP and the tunnel's own address —
  /// neither is reachable from another phone on the Wi-Fi, and the
  /// public one looked like "the Share IP" while it could never work.
  Future<List<String>> _lanIps() async {
    final out = <String>[];
    bool isPrivate(String ip) {
      final p = ip.split('.').map(int.tryParse).toList();
      if (p.length != 4 || p.any((x) => x == null)) return false;
      final a = p[0]!, b = p[1]!;
      if (a == 10) return true;
      if (a == 172 && b >= 16 && b <= 31) return true;
      if (a == 192 && b == 168) return true;
      return false;
    }

    try {
      for (final ni in await NetworkInterface.list()) {
        final name = ni.name.toLowerCase();
        if (name.contains('tun') || name.contains('vpn') || name.contains('ppp') || name.contains('dummy') || name == 'lo') continue;
        for (final a in ni.addresses) {
          if (a.type == InternetAddressType.IPv4 && !a.isLoopback && isPrivate(a.address)) out.add(a.address);
        }
      }
    } catch (_) {}
    return out;
  }

  void _handle(Socket client) {
    connections++;
    _live.add(client);
    Socket? up;
    var closed = false;
    void kill() {
      if (closed) return;
      closed = true;
      _live.remove(client);
      if (up != null) _live.remove(up);
      try {
        client.destroy();
      } catch (_) {}
      try {
        up?.destroy();
      } catch (_) {}
    }

    void pipe(Socket a, Socket b) {
      late StreamSubscription sub;
      sub = a.listen(
        (d) {
          try {
            b.add(d);
            // Backpressure: pause the fast side while the slow
            // side drains, instead of buffering unboundedly.
            sub.pause();
            b.flush().then((_) {
              if (!closed) sub.resume();
            }).catchError((_) => kill());
          } catch (_) {
            kill();
          }
        },
        onError: (_) => kill(),
        onDone: () => kill(),
      );
    }

    Future<void> connectUp(List<int> leftover) async {
      try {
        final u = await Socket.connect('127.0.0.1', targetPort, timeout: const Duration(seconds: 5));
        if (closed) {
          u.destroy();
          return;
        }
        up = u;
        _live.add(u);
        if (user.isNotEmpty) {
          // Terminate auth here; upstream target is no-auth.
          u.add([0x05, 0x01, 0x00]);
          final reply = await u.first.timeout(const Duration(seconds: 5));
          if (reply.length < 2 || reply[1] != 0x00) {
            kill();
            return;
          }
        }
        if (leftover.isNotEmpty) u.add(leftover);
        pipe(client, u);
        pipe(u, client);
      } catch (_) {
        kill();
      }
    }

    if (user.isEmpty) {
      connectUp(const []);
      return;
    }
    // SOCKS5 username/password handshake (RFC 1929).
    final buf = <int>[];
    var stage = 0; // 0 greeting, 1 auth
    late StreamSubscription sub;
    final timer = Timer(const Duration(seconds: 10), kill);
    sub = client.listen(
      (d) {
        buf.addAll(d);
        try {
          if (stage == 0) {
            if (buf.length < 2) return;
            final n = buf[1];
            if (buf.length < 2 + n) return;
            final methods = buf.sublist(2, 2 + n);
            buf.removeRange(0, 2 + n);
            if (methods.isEmpty || !methods.contains(0x02)) {
              client.add([0x05, 0xFF]);
              kill();
              return;
            }
            client.add([0x05, 0x02]);
            stage = 1;
          }
          if (stage == 1) {
            if (buf.length < 2) return;
            final ulen = buf[1];
            if (buf.length < 2 + ulen + 1) return;
            final plen = buf[2 + ulen];
            if (buf.length < 2 + ulen + 1 + plen) return;
            final u = String.fromCharCodes(buf.sublist(2, 2 + ulen));
            final pw = String.fromCharCodes(buf.sublist(3 + ulen, 3 + ulen + plen));
            final leftover = buf.sublist(3 + ulen + plen);
            if (u != user || pw != pass) {
              client.add([0x01, 0x01]);
              kill();
              return;
            }
            client.add([0x01, 0x00]);
            timer.cancel();
            sub.cancel();
            connectUp(leftover);
          }
        } catch (_) {
          kill();
        }
      },
      onError: (_) => kill(),
      onDone: () => kill(),
    );
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    await _server?.close();
    _server = null;
    // v10.1.12: established pairs die with the relay too; they
    // used to keep forwarding after stop.
    for (final s in _live.toList()) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _live.clear();
  }
}
