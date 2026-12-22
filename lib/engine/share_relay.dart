// Share VPN relay (v1.0.7): exposes the phone's tunnel on the LAN
// as a SOCKS5 proxy, so a second device can ride this phone's
// tunnel with no subscription of its own.
//
// The relay itself speaks no proxy protocol: it forwards raw TCP
// between a LAN client and the phone's own local SOCKS5 proxy.
// The relay terminates the joiner's auth itself and then
// authenticates upstream with the known credentials when the
// target inbound has them (the core's known-auth SOCKS inbound
// in proxy mode), or no-auth for Psiphon. In VPN mode the
// plugin locks its loopback inbounds with random credentials
// only the system knows, so the probe fails there and sharing
// honestly reports unavailable instead of handing joiners a
// proxy that always rejects them. The relay binds 0.0.0.0, which covers both the
// Wi-Fi interface and the hotspot interface, and it dies with the
// connection (Store.disconnectAll stops it): a relay with no
// tunnel behind it would hand joiners a dead proxy.

import 'dart:async';
import 'dart:io';

/// Exact-length reads over one socket subscription (a socket
/// stream can only be listened to once, so greeting and auth
/// replies must share it; leftover bytes stay buffered).
class _ReplyReader {
  final List<int> _buf = [];
  late final StreamSubscription<List<int>> _sub;
  Completer<void>? _waiter;
  bool _done = false;

  _ReplyReader(Socket s) {
    _sub = s.listen(
      (chunk) {
        _buf.addAll(chunk);
        _wake();
      },
      onError: (_) {
        _done = true;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
    );
  }

  void _wake() {
    final w = _waiter;
    _waiter = null;
    w?.complete();
  }

  Future<List<int>?> read(int n, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (_buf.length < n) {
      if (_done) return null;
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) return null;
      _waiter = Completer<void>();
      await _waiter!.future.timeout(left, onTimeout: () {});
    }
    final out = _buf.sublist(0, n);
    _buf.removeRange(0, n);
    return out;
  }

  List<int> get leftover => List.of(_buf);

  Future<void> cancel() => _sub.cancel();
}

class ShareTarget {
  final int port;
  final String source; // 'Psiphon' or 'Core'
  // Upstream credentials the relay itself presents to the
  // target inbound ('' = no-auth target, e.g. Psiphon).
  final String user, pass;
  const ShareTarget(this.port, this.source, {this.user = '', this.pass = ''});
}

/// True only when the target accepts a SOCKS5 greeting: no-auth
/// (0x05 0x00), or username/password (0x05 0x02) that the known
/// [user]/[pass] actually satisfy (RFC 1929 reply 0x01 0x00).
/// A port demanding unknown auth, speaking HTTP, or staying
/// silent is NOT usable as a relay target.
Future<bool> probeSocksTarget(
  int port, {
  String user = '',
  String pass = '',
}) async {
  Socket? s;
  try {
    s = await Socket.connect(
      '127.0.0.1',
      port,
      timeout: const Duration(milliseconds: 600),
    );
    final reader = _ReplyReader(s);
    s.add(user.isEmpty ? [0x05, 0x01, 0x00] : [0x05, 0x02, 0x00, 0x02]);
    final greet = await reader.read(2, const Duration(milliseconds: 800));
    if (greet == null || greet[0] != 0x05) return false;
    if (greet[1] == 0x00) return true;
    if (greet[1] != 0x02 || user.isEmpty) return false;
    final u = user.codeUnits;
    final pw = pass.codeUnits;
    s.add([0x01, u.length, ...u, pw.length, ...pw]);
    final auth = await reader.read(2, const Duration(milliseconds: 800));
    return auth != null && auth[0] == 0x01 && auth[1] == 0x00;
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
  // Upstream (target inbound) credentials, '' for no-auth.
  String upstreamUser = '';
  String upstreamPass = '';
  final Set<Socket> _live = {};

  /// Finds a shareable local SOCKS5 proxy: Psiphon's SOCKS port
  /// first (it carries the Psiphon tunnel, including combo mode's
  /// Psiphon leg), then the core's candidates (probed with the
  /// known local-inbound auth when given). Returns null when
  /// nothing accepts — the honest "cannot share from this mode"
  /// signal, not a relay that fails later.
  Future<ShareTarget?> detectTarget({
    int? psiphonSocks,
    required List<int> coreCandidates,
    String coreUser = '',
    String corePass = '',
  }) async {
    if (psiphonSocks != null &&
        psiphonSocks > 0 &&
        await probeSocksTarget(psiphonSocks)) {
      return ShareTarget(psiphonSocks, 'Psiphon');
    }
    for (final p in coreCandidates) {
      if (p > 0 && await probeSocksTarget(p, user: coreUser, pass: corePass)) {
        return ShareTarget(p, 'Core', user: coreUser, pass: corePass);
      }
    }
    return null;
  }

  /// Binds [listenPort], falling back to the next 9 ports when it
  /// is taken, and forwards every LAN connection to the local
  /// SOCKS proxy on [targetPort]. Throws when no port binds.
  Future<void> start({
    required int listenPort,
    required int targetPort,
    String user = '',
    String pass = '',
    String upstreamUser = '',
    String upstreamPass = '',
  }) async {
    this.targetPort = targetPort;
    this.user = user;
    this.pass = pass;
    this.upstreamUser = upstreamUser;
    this.upstreamPass = upstreamPass;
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
        if (name.contains('tun') ||
            name.contains('vpn') ||
            name.contains('ppp') ||
            name.contains('dummy') ||
            name == 'lo')
          continue;
        for (final a in ni.addresses) {
          if (a.type == InternetAddressType.IPv4 &&
              !a.isLoopback &&
              isPrivate(a.address))
            out.add(a.address);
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
            b
                .flush()
                .then((_) {
                  if (!closed) sub.resume();
                })
                .catchError((_) => kill());
          } catch (_) {
            kill();
          }
        },
        onError: (_) => kill(),
        onDone: () => kill(),
      );
    }

    Future<void> connectUp(List<int> leftoverIn) async {
      var leftover = leftoverIn;
      try {
        final u = await Socket.connect(
          '127.0.0.1',
          targetPort,
          timeout: const Duration(seconds: 5),
        );
        if (closed) {
          u.destroy();
          return;
        }
        up = u;
        _live.add(u);
        if (user.isNotEmpty) {
          // Terminate the joiner's auth here; upstream, present
          // the known credentials when the target inbound has
          // them, else no-auth (Psiphon). The joiner's CONNECT
          // bytes (leftover) follow the greeting.
          final reader = _ReplyReader(u);
          u.add(
            upstreamUser.isEmpty
                ? [0x05, 0x01, 0x00]
                : [0x05, 0x02, 0x00, 0x02],
          );
          final greet = await reader.read(2, const Duration(seconds: 5));
          if (greet == null || greet[0] != 0x05) {
            kill();
            return;
          }
          if (greet[1] == 0x02) {
            if (upstreamUser.isEmpty) {
              kill();
              return;
            }
            final uu = upstreamUser.codeUnits;
            final pp = upstreamPass.codeUnits;
            u.add([0x01, uu.length, ...uu, pp.length, ...pp]);
            final auth = await reader.read(2, const Duration(seconds: 5));
            if (auth == null || auth[0] != 0x01 || auth[1] != 0x00) {
              kill();
              return;
            }
          } else if (greet[1] != 0x00) {
            kill();
            return;
          }
          // Any bytes past the greeting/auth replies belong to
          // the upstream stream; keep them for the pipe. The
          // reader's subscription must end before pipe() listens.
          final extra = reader.leftover;
          await reader.cancel();
          if (extra.isNotEmpty) leftover = [...extra, ...leftover];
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
            final pw = String.fromCharCodes(
              buf.sublist(3 + ulen, 3 + ulen + plen),
            );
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
