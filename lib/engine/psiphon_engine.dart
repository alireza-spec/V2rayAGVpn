import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'log_filter.dart';
import 'native.dart';
import 'pool_engine.dart' show geoConsensus, parseGeoBody;
import 'psiphon_wild.dart';

/// Countries the app offers for Psiphon (dropdown in the UI,
/// and the chat's fallback when no provider has the requested
/// country). Keys are uppercase ISO codes.
const psiCountries = {
  'AT': 'Austria',
  'AU': 'Australia',
  'BE': 'Belgium',
  'BR': 'Brazil',
  'CA': 'Canada',
  'CZ': 'Czech Republic',
  'DK': 'Denmark',
  'FI': 'Finland',
  'FR': 'France',
  'DE': 'Germany',
  'HU': 'Hungary',
  'IN': 'India',
  'IE': 'Ireland',
  'IT': 'Italy',
  'JP': 'Japan',
  'LV': 'Latvia',
  'NL': 'Netherlands',
  'NZ': 'New Zealand',
  'NO': 'Norway',
  'PL': 'Poland',
  'RO': 'Romania',
  'RS': 'Serbia',
  'SG': 'Singapore',
  'SK': 'Slovakia',
  'ES': 'Spain',
  'SE': 'Sweden',
  'CH': 'Switzerland',
  'GB': 'United Kingdom',
  'US': 'United States',
};

/// Live egress regions reported by tunnel-core after connect
/// (onAvailableEgressRegions). Empty until the first connect;
/// the dropdown prefers this real list over the static one.
List<String> livePsiRegions = [];

/// Real bridge to ca.psiphon:psiphontunnel (Psiphon-Labs/psiphon-tunnel-core-Android-library)
/// via MainActivity.kt's PsiphonBridge. This talks to Psiphon's actual, documented API
/// (PsiphonTunnel.HostService); it does not simulate a connection.
///
/// How other Psiphon-based apps actually do this, and what changed here:
/// Shir o Khorshid and the official client embed a full bootstrap set at
/// build time (SponsorId, PropagationChannelId, plus a remote server list
/// URL and its signature key). They do not ask the user to type IDs, and
/// they do not start with no servers at all. The previous V2rayAG build
/// did both of those things wrong: it sent only SponsorId/ChannelId and
/// no server-list bootstrap, so even a valid pair had nowhere to go.
/// This build therefore supplies a bootstrap by default, from the PUBLIC
/// sample config published for tunnel-core (the same sample used in
/// public docs and sample configs, not another app's private IDs):
/// generic sample Sponsor/Channel values plus the public remote server
/// list URL and its public signature key. A repo secret can replace the
/// whole bootstrap without a code change (PSIPHON_JSON, base64 in
/// dart-define PSIPHON_B64, JSON keys: sponsorId, propagationChannelId,
/// remoteServerListUrl, remoteServerListSignaturePublicKey). Manually
/// entered IDs in the app still override the built-in bootstrap.
/// Honest limit, unchanged: "connected" is only reported after real
/// traffic passes through the local proxy (see _verify). If the public
/// sample bootstrap does not connect from the user's network, the app
/// reports failure, it does not fake a connection. That outcome can only
/// be settled by testing the built app on a real phone, which this
/// environment cannot do.
/// Kept fully independent of PoolEngine (the VLESS/V2ray engine): different lifecycle, different
/// native library, no shared state, so it can be changed or removed without touching Automatic,
/// CDN or Personal mode.
enum PsiphonPhase { idle, needsConfig, connecting, connected, failed }

// Compiled once (inproxy notices can arrive in bursts).
final _inproxyAnnouncingRe = RegExp(r'"announcing"\s*:\s*true');
final _inproxyConnectedRe = RegExp(r'"connectedClients"\s*:\s*(\d+)');
final _inproxyConnectingRe = RegExp(r'"connectingClients"\s*:\s*(\d+)');

class PsiphonState {
  final PsiphonPhase phase;
  final String message;
  final int? socksPort, httpPort;
  final String? exitIp, location, region;
  final int? pingMs;
  final DateTime? connectedAt;
  final double downSpeed, upSpeed;
  final int downTotal, upTotal;
  // v1.0.7: same meaning as EngineState.geoLoading — the card shows
  // a spinner for IP/Location while the background lookup runs.
  final bool geoLoading;
  // Volunteer inproxy (Conduit-style) activity, from tunnel-core
  // InproxyProxyActivity notices. Zero/false until a notice says
  // otherwise: announcing is never assumed from the toggle alone.
  final bool inproxyAnnouncing;
  final int inproxyClients;
  const PsiphonState({
    this.phase = PsiphonPhase.idle,
    this.message = '',
    this.socksPort,
    this.httpPort,
    this.exitIp,
    this.location,
    this.region,
    this.pingMs,
    this.connectedAt,
    this.downSpeed = 0,
    this.upSpeed = 0,
    this.downTotal = 0,
    this.upTotal = 0,
    this.geoLoading = false,
    this.inproxyAnnouncing = false,
    this.inproxyClients = 0,
  });

  // stage5: partial updates must go through copyWith. Hand-built
  // PsiphonState(...) copies kept forgetting fields: a socksPort /
  // httpPort event wiped exitIp, ping, connectedAt and the traffic
  // totals, and the 1s live tick wiped geoLoading (killing the
  // location spinner). Nullable fields use a sentinel so callers can
  // still clear them explicitly (copyWith(exitIp: null)); omitting a
  // field always preserves it. Fresh-session resets (connect,
  // disconnect, restore) still construct a new state on purpose.
  static const _unset = Object();
  PsiphonState copyWith({
    PsiphonPhase? phase,
    String? message,
    Object? socksPort = _unset,
    Object? httpPort = _unset,
    Object? exitIp = _unset,
    Object? location = _unset,
    Object? region = _unset,
    Object? pingMs = _unset,
    Object? connectedAt = _unset,
    double? downSpeed,
    double? upSpeed,
    int? downTotal,
    int? upTotal,
    bool? geoLoading,
    bool? inproxyAnnouncing,
    int? inproxyClients,
  }) {
    return PsiphonState(
      phase: phase ?? this.phase,
      message: message ?? this.message,
      socksPort: identical(socksPort, _unset)
          ? this.socksPort
          : socksPort as int?,
      httpPort: identical(httpPort, _unset) ? this.httpPort : httpPort as int?,
      exitIp: identical(exitIp, _unset) ? this.exitIp : exitIp as String?,
      location: identical(location, _unset)
          ? this.location
          : location as String?,
      region: identical(region, _unset) ? this.region : region as String?,
      pingMs: identical(pingMs, _unset) ? this.pingMs : pingMs as int?,
      connectedAt: identical(connectedAt, _unset)
          ? this.connectedAt
          : connectedAt as DateTime?,
      downSpeed: downSpeed ?? this.downSpeed,
      upSpeed: upSpeed ?? this.upSpeed,
      downTotal: downTotal ?? this.downTotal,
      upTotal: upTotal ?? this.upTotal,
      geoLoading: geoLoading ?? this.geoLoading,
      inproxyAnnouncing: inproxyAnnouncing ?? this.inproxyAnnouncing,
      inproxyClients: inproxyClients ?? this.inproxyClients,
    );
  }
}

/// tunnel-core notices that mean the established tunnel is gone
/// (phone log 2026-12-22: VPN layer came up, meek closed, then
/// "no active tunnels" while the UI stayed CONNECTED).
bool isPsiphonTunnelDeadNotice(String msg) {
  // Cheap gate: every pattern below contains one of these stems, so
  // the common notice never pays for a lowercased copy + 5 scans.
  if (!msg.contains('unnel') &&
      !msg.contains('meek') &&
      !msg.contains('Meek') &&
      !msg.contains('count')) {
    return false;
  }
  final low = msg.toLowerCase();
  return low.contains('tunnel failed') ||
      low.contains('no active tunnels') ||
      low.contains('meek connection has closed') ||
      low.contains('close tunnel ssh error') ||
      (low.startsWith('tunnels:') && low.contains('"count":0'));
}

enum PsiphonRecheckAction { keep, restartTunnel, fail }

/// Seconds tunnel-core gets to re-establish on its own after a
/// network change (the VPN layer coming up IS one: Android
/// reports a new default network, tunnel-core tears its
/// tunnels down and re-dials, even though this app's package
/// is excluded from the TUN). A fresh dial on the user's
/// network took 13-57s in the 2026-12-22 phone log, so the old
/// verdict — dead after 2 failed probes ~8s in — restarted a
/// tunnel that was still legitimately re-dialing, and the
/// restart then raced the old tunnel's exit event. Probes
/// keep running during the grace; traffic returning ends it.
const kPsiphonRedialGraceSeconds = 15;

/// Recheck verdict, pure for tests: a tunnel-dead notice plus 2
/// consecutive failed traffic rechecks acts (restart the
/// tunnel, bounded) once the re-dial grace has passed; without
/// a notice, 3 fails act. Never stay fake-CONNECTED, never
/// restart forever.
PsiphonRecheckAction psiphonRecheckAction({
  required int consecutiveFails,
  required bool tunnelDeadNotice,
  required int recoveriesUsed,
  int maxRecoveries = 2,
  int redialAgeSeconds = 1 << 30,
}) {
  if (tunnelDeadNotice && redialAgeSeconds < kPsiphonRedialGraceSeconds) {
    return PsiphonRecheckAction.keep;
  }
  final threshold = tunnelDeadNotice ? 2 : 3;
  if (consecutiveFails < threshold) return PsiphonRecheckAction.keep;
  return recoveriesUsed < maxRecoveries
      ? PsiphonRecheckAction.restartTunnel
      : PsiphonRecheckAction.fail;
}

/// Honest recheck counter for the log. The old
/// 'fails/threshold' shape printed 3/2 and 4/2 during the
/// re-dial grace: the threshold (2 with a tunnel-dead notice)
/// was already met, but the grace deliberately keeps probing
/// instead of acting, so the numerator legitimately passes
/// the denominator. During grace the label counts grace
/// seconds instead; past grace (or without a notice) the
/// denominator is dynamic — max(threshold, fails) — so the
/// fraction never exceeds itself.
String psiphonRecheckLabel({
  required int consecutiveFails,
  required bool tunnelDeadNotice,
  required int redialAgeSeconds,
}) {
  final threshold = tunnelDeadNotice ? 2 : 3;
  if (tunnelDeadNotice && redialAgeSeconds < kPsiphonRedialGraceSeconds) {
    return '$consecutiveFails failed, tunnel re-establishing '
        '${redialAgeSeconds}s/${kPsiphonRedialGraceSeconds}s grace, waiting';
  }
  final denom = consecutiveFails > threshold ? consecutiveFails : threshold;
  return '$consecutiveFails/$denom'
      '${tunnelDeadNotice ? ', tunnel-dead notice seen' : ''}';
}

class PsiphonEngine {
  static const _m = MethodChannel('v2rayag/psiphon');
  static const _e = EventChannel('v2rayag/psiphon/events');

  final _ctrl = StreamController<PsiphonState>.broadcast();
  Stream<PsiphonState> get states => _ctrl.stream;
  void Function(String) log = (_) {};
  final LogDeduper _deduper = LogDeduper();
  void _emitLog(String m) {
    for (final line in _deduper.add(m)) {
      log(line);
    }
  }

  void _flushLog() {
    for (final line in _deduper.flush()) {
      log(line);
    }
  }

  // Wild sweep drives attempts itself, so the engine's own
  // region-rotating auto-retry must stand down during a sweep.
  bool autoRetryEnabled = true;

  // Volunteer inproxy settings, synced by the store and sent on
  // every configure() so no caller can silently reset them.
  bool inproxyEnabled = false;
  int inproxyMaxClients = 10;
  int inproxyLimitMbps = 2;

  // Built-in public sample bootstrap (see comment above). Not private IDs.
  static const _publicSponsor = 'FFFFFFFFFFFFFFFF';
  static const _publicChannel = 'FFFFFFFFFFFFFFFF';
  static const _publicRemoteUrl =
      'https://s3.amazonaws.com//psiphon/web/mjr4-p23r-puwl/server_list_compressed';
  static const _publicRemoteKey =
      'MIICIDANBgkqhkiG9w0BAQEFAAOCAg0AMIICCAKCAgEAt7Ls+/39r+T6zNW7GiVpJfzq/xvL9SBH5rIFnk0RXYEYavax3WS6HOD35eTAqn8AniOwiH+DOkvgSKF2caqk/y1dfq47Pdymtwzp9ikpB1C5OfAysXzBiwVJlCdajBKvBZDerV1cMvRzCKvKwRmvDmHgphQQ7WfXIGbRbmmk6opMBh3roE42KcotLFtqp0RRwLtcBRNtCdsrVsjiI1Lqz/lH+T61sGjSjQ3CHMuZYSQJZo/KrvzgQXpkaCTdbObxHqb6/+i1qaVOfEsvjoiyzTxJADvSytVtcTjijhPEV6XskJVHE1Zgl+7rATr/pDQkw6DPCNBS1+Y6fy7GstZALQXwEDN/qhQI9kWkHijT8ns+i1vGg00Mk/6J75arLhqcodWsdeG/M/moWgqQAnlZAGVtJI1OgeF5fsPpXu4kctOfuZlGjVZXQNW34aOzm8r8S0eVZitPlbhcPiR4gT/aSMz/wd8lZlzZYsje/Jr8u/YtlwjjreZrGRmG8KMOzukV3lLmMppXFMvl4bxv6YFEmIuTsOhbLTwFgh7KYNjodLj/LsqRVfwz31PgWQFTEPICV7GCvgVlPRxnofqKSjgTWI4mxDhBpVcATvaoBl1L/6WLbFvBsoAUBItWwctO2xalKxF5szhGm8lccoc5MZr8kfE0uxMgsxz4er68iCID+rsCAQM=';

  String _remoteUrl = _publicRemoteUrl;
  String _remoteKey = _publicRemoteKey;

  Map<String, String>? _secretBootstrap() {
    const b64 = String.fromEnvironment('PSIPHON_B64');
    if (b64.isEmpty) return null;
    try {
      final decoded = jsonDecode(utf8.decode(base64Decode(b64)));
      if (decoded is! Map) return null;
      return {for (final e in decoded.entries) '${e.key}': '${e.value ?? ''}'};
    } catch (_) {
      return null;
    }
  }

  StreamSubscription? _sub;
  Timer? _tick;
  Timer? _liveTick;
  int? _baseRx, _baseTx, _lastRx, _lastTx;
  DateTime? _lastLiveAt;
  PsiphonState _s = const PsiphonState();
  bool _wanted = false;
  int _gen = 0; // disconnect/connect generation: stale async work dies
  bool _retrying = false;
  Timer? _watchdog;
  // v48: a verification already in flight (duplicate 'connected'
  // events must not run a second one concurrently and reset the timer).
  bool _verifying = false;
  int _recheckFails = 0;
  bool _tunnelDead = false;
  int _recoveries = 0;
  bool _recovering = false;
  // Bounded recovery after an established tunnel dies: a plan
  // of fresh dials (psiRecoveryPlan, max 4, each a different
  // family/region), driven until real traffic passes again or
  // the plan is exhausted and the session fails honestly.
  // _inRecovery spans the whole plan; _recovering only guards
  // one attempt's start against re-entry.
  bool _inRecovery = false;
  List<WildAttempt> _recoveryPlan = const [];
  Timer? _recoveryTimer;
  DateTime? _lastRecoveryStartAt;
  String _lastUpstreamProxy = '';
  bool _rechecking = false;
  Timer? _fastTimer;
  String _lastRegions = '';
  // v1.0.3: one automatic re-dial for a first attempt that failed
  // before ever connecting. Psiphon server selection is per-dial, so
  // a fresh dial often succeeds where the first one failed — the user
  // currently has to tap connect a second time by hand for the same
  // effect. Exactly one retry per user connect, never after a manual
  // disconnect, never once this attempt has connected.
  // v1.0.6: up to 3 automatic re-dials for a first attempt that never
  // connected (was 1). On a filtered network the first dial often
  // runs on a stale server list; each re-dial warms the core's list,
  // so one retry was not enough. Never after a manual disconnect,
  // never once connected (see _autoRetry's guards).
  int _autoRetryCount = 0;
  bool _connectedOnce = false;
  // v48: when a connected tunnel starts re-dialing (see 'connecting'
  // below), the moment the re-dial began. After 60s without
  // re-establishing, the session honestly drops to connecting.
  DateTime? _redialAt;

  PsiphonState get state => _s;
  void _set(PsiphonState s) {
    _s = s;
    if (s.phase == PsiphonPhase.connecting && _wanted) {
      _watchdog ??= Timer(const Duration(seconds: 180), () async {
        _watchdog = null;
        // A recovery plan (up to 4 dials) can legitimately run
        // past 180s; its per-attempt timer governs, not this.
        if (_inRecovery) return;
        if (!_wanted || _s.phase != PsiphonPhase.connecting) return;
        _emitLog('Psiphon: connecting watchdog fired, treating as failure');
        if (!await _autoRetry()) {
          _wanted = false;
          _set(
            _s.copyWith(
              phase: PsiphonPhase.failed,
              message: 'Psiphon timed out',
              geoLoading: false,
            ),
          );
        }
      });
    } else if (s.phase != PsiphonPhase.connecting) {
      _watchdog?.cancel();
      _watchdog = null;
    }
    if (s.phase == PsiphonPhase.connected) _connectedOnce = true;
    _ctrl.add(s);
  }

  void init() {
    _sub ??= _e.receiveBroadcastStream().listen(
      _onEvent,
      onError: (e) => _emitLog('Psiphon event error: $e'),
    );
  }

  Future<bool> isConfigured() async {
    try {
      return await _m.invokeMethod<bool>('configured') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// v48: current native tunnel state, for session restore on app
  /// reopen. Ports above zero mean the tunnel process is still alive
  /// and listening; Dart still re-probes traffic before restoring.
  Future<Map<String, dynamic>?> status() async {
    try {
      final r = await _m.invokeMethod('status');
      return r is Map ? Map<String, dynamic>.from(r) : null;
    } catch (_) {
      return null;
    }
  }

  /// v48: restore a previously verified session (app reopened while
  /// the tunnel kept running). The caller already confirmed live
  /// listening ports via [status]; the bridge's re-emitted 'connected'
  /// event then refreshes ping/location without resetting the timer.
  void restoreConnected({
    required int socksPort,
    required int httpPort,
    String? exitIp,
    String? location,
    String? region,
    DateTime? connectedAt,
  }) {
    _wanted = true;
    _clearRecovery();
    _redialAt = null;
    _set(
      PsiphonState(
        phase: PsiphonPhase.connected,
        message: 'Connected',
        socksPort: socksPort,
        httpPort: httpPort,
        exitIp: exitIp,
        location: location,
        region: region,
        connectedAt: connectedAt ?? DateTime.now(),
      ),
    );
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 20), (_) => _recheck());
    _startLive();
  }

  // v46: no manual IDs any more (the setup page no longer asks for
  // them). The secret bootstrap wins, otherwise the built-in public
  // sample bootstrap is used, so Psiphon always has servers to try.
  String _region = '';
  bool _userRegion = false;
  // The egress country the user pinned ('' = none). Auto-retry
  // and tunnel recovery must stay inside it: dropping the pin
  // on a retry silently exits in a country the user excluded.
  String _regionPin = '';
  // False while a VPN/combo layer will sit on top of the tunnel:
  // the TUN coming up kills meek transports, so recovery must
  // not re-dial them. The store sets this before configure().
  bool allowMeek = true;
  int _regionIdx = 0;
  // Near-Iran egress first when the user picked no country:
  // JP/SG/US exits add 100+ ms and meek to JP took 48s on phone.
  static const _preferredRegions = [
    'DE',
    'NL',
    'GB',
    'FR',
    'AT',
    'CH',
    'SE',
    'PL',
    '',
  ];
  static String _lastGoodRegion = '';
  String? _nextRegion;
  int _diagCandidates = 0, _diagMissingKey = 0;

  // Last explicit protocol/port choices, kept across the internal
  // auto-retry re-configure so a user restriction (protocol select,
  // custom local ports) is never silently dropped on retry.
  List<String> _lastProtocols = const [];
  int _lastSocksPort = 10818;
  int _lastHttpPort = 10819;

  /// Returns false when the native bridge rejected the setup.
  /// The failure is surfaced in state (phase failed + message),
  /// never swallowed: connecting on a stale previous setup
  /// silently ignored the user's country/proxy/protocol picks.
  Future<bool> configure({
    String egressRegion = '',
    String upstreamProxy = '',
    List<String>? protocols,
    bool exactRegion = false,
    int? socksPort,
    int? httpPort,
  }) async {
    if (protocols != null) _lastProtocols = protocols;
    _lastUpstreamProxy = upstreamProxy;
    // exactRegion = the caller named the region deliberately
    // (user pin, Wild attempt, internal retry): '' then means
    // explicit all-regions, not "keep the old pin".
    if (exactRegion || egressRegion.isNotEmpty) {
      _regionPin = egressRegion.trim().toUpperCase();
    } else {
      _regionPin = '';
    }
    if (socksPort != null && socksPort >= 1024 && socksPort <= 65535) {
      _lastSocksPort = socksPort;
    }
    if (httpPort != null && httpPort >= 1024 && httpPort <= 65535) {
      _lastHttpPort = httpPort;
    }
    _userRegion = exactRegion || egressRegion.isNotEmpty;
    _regionIdx = 0;
    _region = _userRegion
        ? egressRegion
        : (_nextRegion ??
              (_lastGoodRegion.isNotEmpty
                  ? _lastGoodRegion
                  : _preferredRegions.first));
    _nextRegion = null;
    if (!_userRegion) _emitLog('Psiphon: preferring near region $_region');
    final secret = _secretBootstrap();
    var s = '';
    var c = '';
    _remoteUrl = _publicRemoteUrl;
    _remoteKey = _publicRemoteKey;
    if (secret != null) {
      s = (secret['sponsorId'] ?? '').trim();
      c = (secret['propagationChannelId'] ?? '').trim();
      if ((secret['remoteServerListUrl'] ?? '').isNotEmpty)
        _remoteUrl = secret['remoteServerListUrl']!;
      if ((secret['remoteServerListSignaturePublicKey'] ?? '').isNotEmpty)
        _remoteKey = secret['remoteServerListSignaturePublicKey']!;
    }
    if (s.isEmpty && c.isEmpty) {
      s = _publicSponsor;
      c = _publicChannel;
      _emitLog('Psiphon: using built-in public sample bootstrap');
    }
    try {
      await _m.invokeMethod('setup', {
        'sponsorId': s,
        'propagationChannelId': c,
        'remoteServerListUrl': _remoteUrl,
        'remoteServerListSignaturePublicKey': _remoteKey,
        'egressRegion': _region,
        'upstreamProxy': upstreamProxy,
        // Empty = bridge default (every protocol). A Wild attempt
        // passes one family here to force that transport.
        'protocols': _lastProtocols,
        'socksPort': _lastSocksPort,
        'httpPort': _lastHttpPort,
        'inproxyEnabled': inproxyEnabled,
        'inproxyMaxClients': inproxyMaxClients,
        'inproxyLimitMbps': inproxyLimitMbps,
      });
      return true;
    } catch (e) {
      _emitLog('Psiphon configure failed: $e');
      if (_s.phase != PsiphonPhase.connected) {
        _set(
          _s.copyWith(
            phase: PsiphonPhase.failed,
            message: 'Psiphon configure failed: $e',
            geoLoading: false,
          ),
        );
      }
      return false;
    }
  }

  /// One automatic re-dial for a failed first attempt. Returns true
  /// when a retry was started (the caller must not also report
  /// failed); false when no retry applies, in which case the caller
  /// reports the failure itself. Never sets a failure state itself.
  Future<bool> _autoRetry() async {
    if (!autoRetryEnabled ||
        _retrying ||
        !_wanted ||
        _autoRetryCount >= 3 ||
        _connectedOnce)
      return false;
    _retrying = true;
    final gen = _gen;
    try {
      _autoRetryCount++;
      // A pinned country is honoured on every retry: the pin is
      // the user's word, and silently widening to all regions
      // exits in a country they excluded. The retry re-dials
      // the same pin (server selection is per-dial, so a fresh
      // dial still helps) and preserves the upstream proxy,
      // protocols and ports of the original attempt — the old
      // configure(egressRegion: '') reset upstreamProxy to ''
      // and dropped the pin in one call.
      if (_regionPin.isNotEmpty) {
        _emitLog(
          'Psiphon: retrying pinned region $_regionPin '
          '(country pin honoured, upstream proxy preserved)',
        );
        if (!await configure(
          egressRegion: _regionPin,
          upstreamProxy: _lastUpstreamProxy,
          exactRegion: true,
          socksPort: _lastSocksPort,
          httpPort: _lastHttpPort,
        )) {
          return false;
        }
      } else if (!_userRegion && _regionIdx < _preferredRegions.length - 1) {
        _regionIdx++;
        _nextRegion = _preferredRegions[_regionIdx];
        _emitLog(
          'Psiphon: rotating to region ${_nextRegion!.isEmpty ? 'all' : _nextRegion}',
        );
        final idx = _regionIdx;
        if (!await configure(
          egressRegion: '',
          upstreamProxy: _lastUpstreamProxy,
          socksPort: _lastSocksPort,
          httpPort: _lastHttpPort,
        )) {
          return false;
        }
        _regionIdx = idx;
      }
      _emitLog(
        'Psiphon: first dial failed, retrying automatically ($_autoRetryCount/3)',
      );
      _set(_s.copyWith(phase: PsiphonPhase.connecting, message: 'Retrying'));
      if (gen != _gen || !_wanted) return false;
      try {
        await _m.invokeMethod('start');
        return gen == _gen && _wanted;
      } catch (e) {
        if (gen == _gen) _wanted = false;
        _emitLog('Psiphon retry start failed: $e');
        return false;
      }
    } finally {
      _retrying = false;
    }
  }

  Future<void> connect() async {
    if (_wanted) return;
    final gen = ++_gen;
    _wanted = true;
    _autoRetryCount = 0;
    _connectedOnce = false;
    _tunnelDead = false;
    _recoveries = 0;
    _clearRecovery();
    _recheckFails = 0;
    init();
    if (!await isConfigured()) {
      if (gen != _gen) return;
      _wanted = false;
      _emitLog('Psiphon: bridge reports not configured');
      _set(
        const PsiphonState(
          phase: PsiphonPhase.needsConfig,
          message:
              'Psiphon could not be configured. Check the build bootstrap.',
        ),
      );
      return;
    }
    if (gen != _gen || !_wanted) return;
    _set(
      const PsiphonState(
        phase: PsiphonPhase.connecting,
        message: 'Starting Psiphon',
      ),
    );
    try {
      await _m.invokeMethod('start');
    } on PlatformException catch (e) {
      _wanted = false;
      _emitLog('Psiphon start failed: ${e.message}');
      _set(
        _s.copyWith(
          phase: PsiphonPhase.failed,
          message: e.message ?? 'Could not start',
          geoLoading: false,
        ),
      );
    }
  }

  Future<void> disconnect() async {
    _gen++;
    _wanted = false;
    _flushLog();
    _fastTimer?.cancel();
    _clearRecovery();
    _tunnelDead = false;
    _watchdog?.cancel();
    _watchdog = null;
    _redialAt = null;
    _tick?.cancel();
    _liveTick?.cancel();
    try {
      await _m.invokeMethod('stop');
    } catch (_) {}
    _set(const PsiphonState());
  }

  void _onEvent(dynamic raw) {
    final j = Map<String, dynamic>.from(raw as Map);
    final event = '${j['event']}';
    switch (event) {
      case 'connecting':
        // v48: tunnel-core re-dials on its own when the network
        // changes, and starting the VPN layer IS a network change
        // (the VPN interface comes up). That re-dial used to surface
        // as a full disconnect right after the first connect: the UI
        // dropped to CONNECTING, the timer and exit info were thrown
        // away, then it all came back. The session never actually
        // stopped (the VPN layer keeps running through the proxy
        // listeners, which stay up across a re-dial), so while a
        // re-dial is in progress the connected state is kept, with
        // live speeds showing the real gap (0 while it re-establishes).
        // A genuine failure still ends the session via 'failed' below,
        // and a re-dial longer than 60s drops to connecting in _recheck.
        if (!_wanted) break;
        if (_s.phase == PsiphonPhase.connected) {
          _redialAt ??= DateTime.now();
          _emitLog('Psiphon: tunnel re-establishing, keeping session');
          _scheduleFastRecheck(const Duration(seconds: 3));
        } else {
          _emitLog('Psiphon: connecting');
          _set(
            _s.copyWith(phase: PsiphonPhase.connecting, message: 'Connecting'),
          );
        }
        break;
      case 'waitingForNetwork':
        if (!_wanted) break;
        if (_s.phase == PsiphonPhase.connected) {
          _redialAt ??= DateTime.now();
          _emitLog('Psiphon: tunnel re-establishing, keeping session');
          _scheduleFastRecheck(const Duration(seconds: 3));
        } else {
          _emitLog('Psiphon: waiting for network connectivity');
          _set(
            _s.copyWith(
              phase: PsiphonPhase.connecting,
              message: 'Waiting for network',
            ),
          );
        }
        break;
      case 'socksPort':
        _s = _s.copyWith(socksPort: j['port'] as int);
        break;
      case 'httpPort':
        _s = _s.copyWith(httpPort: j['port'] as int);
        break;
      case 'connected':
        // v48: late events after a user disconnect must not start a
        // verification that then reports failure over a clean stop.
        if (!_wanted) break;
        _redialAt = null;
        _tunnelDead = false;
        // v10.1.15: take ports from the connected event itself;
        // relying on earlier port events could leave verify
        // probing the fail-closed discard port forever.
        final sp = j['socksPort'] as int?, hp = j['httpPort'] as int?;
        if (sp != null || hp != null) {
          _s = _s.copyWith(
            socksPort: sp ?? _s.socksPort,
            httpPort: hp ?? _s.httpPort,
          );
        }
        if (_s.phase == PsiphonPhase.connected) {
          // Re-dial or re-emit for an already verified session: one
          // light probe to refresh ping/location, never a failure
          // verdict from this path, and the timer is preserved.
          _verify(light: true);
        } else {
          _emitLog(
            'Psiphon: tunnel-core reports connected, verifying real traffic',
          );
          _verify();
        }
        break;
      case 'failed':
        final wasWanted = _wanted;
        if (!wasWanted) break; // late failure after manual disconnect: ignore
        if (_isStaleExit()) {
          // Exit/failure of the tunnel a recovery restart just
          // replaced, arriving after the new dial started. The
          // bridge suppresses these too; belt and braces, since
          // acting on one used to mark the recovery failed and
          // orphan the new tunnel (phone log 2026-12-22).
          _emitLog('Psiphon: ignoring stale exit from replaced tunnel');
          break;
        }
        _redialAt = null;
        _emitLog('Psiphon failed: ${j['error']}');
        if (_inRecovery) {
          _recoverDeadTunnel('tunnel failed during recovery');
          break;
        }
        _watchdog?.cancel();
        _watchdog = null;
        // Fire-and-forget by design: _onEvent is synchronous, and
        // _autoRetry reports nothing itself when it does not retry.
        _autoRetry().then((retried) {
          if (!retried) {
            _wanted = false;
            _set(
              _s.copyWith(
                phase: PsiphonPhase.failed,
                message: '${j['error'] ?? 'Connection failed'}',
                geoLoading: false,
              ),
            );
          }
        });
        break;
      case 'stopped':
        if (_wanted && _isStaleExit()) {
          _emitLog('Psiphon: ignoring stale exit from replaced tunnel');
          break;
        }
        _tick?.cancel();
        _redialAt = null;
        if (_wanted && _inRecovery) {
          _emitLog('Psiphon: tunnel exited during recovery, next attempt');
          _recoverDeadTunnel('tunnel exited during recovery');
          break;
        }
        if (_wanted) {
          // tunnel-core exited on its own; honest state, not a silent
          // "still connected". v1.0.6: a first-dial exit also spends
          // the automatic retry budget (same rules as 'failed'),
          // instead of ending the attempt outright.
          _emitLog('Psiphon: tunnel exited');
          _autoRetry().then((retried) {
            if (!retried) {
              _wanted = false;
              _set(
                _s.copyWith(
                  phase: PsiphonPhase.failed,
                  message: 'The Psiphon tunnel stopped',
                  geoLoading: false,
                ),
              );
            }
          });
        }
        break;
      case 'regions':
        final rs = (j['regions'] as List?)?.map((x) => '$x').toList() ?? [];
        if (rs.isNotEmpty) {
          livePsiRegions = rs;
          final joined = rs.join(', ');
          if (joined != _lastRegions) {
            _lastRegions = joined;
            _emitLog('Psiphon regions available: $joined');
          }
        }
        break;
      case 'inproxy':
        // Raw InproxyProxyActivity notice from tunnel-core. Parse
        // defensively: field names have grown across versions, so
        // read what is present and never invent a count.
        final rawMsg = '${j['message'] ?? ''}';
        int field(RegExp re) {
          final m = re.firstMatch(rawMsg);
          return m == null ? 0 : int.tryParse(m.group(1)!) ?? 0;
        }

        final announcing = _inproxyAnnouncingRe.hasMatch(rawMsg);
        final clients =
            field(_inproxyConnectedRe) + field(_inproxyConnectingRe);
        if (announcing != _s.inproxyAnnouncing ||
            clients != _s.inproxyClients) {
          _emitLog('Psiphon inproxy: announcing=$announcing clients=$clients');
          _set(
            _s.copyWith(inproxyAnnouncing: announcing, inproxyClients: clients),
          );
        }
        break;
      case 'log':
        final msg = '${j['message']}';
        if (_wanted &&
            _s.phase == PsiphonPhase.connected &&
            isPsiphonTunnelDeadNotice(msg)) {
          // Tunnel died under a CONNECTED UI (VPN layer coming up
          // kills meek). Do not wait for the 20s recheck: probe
          // real traffic in 2s; 2 failed probes restart the tunnel.
          if (!_tunnelDead) {
            _emitLog(
              'Psiphon: tunnel died (no active tunnels); rechecking real traffic now',
            );
          }
          _tunnelDead = true;
          _redialAt ??= DateTime.now();
          _scheduleFastRecheck(const Duration(seconds: 2));
        }
        // v46: tunnel-core SOCKS warnings about clients probing UDP
        // (command 0x03) are benign noise: the tunnel carries traffic
        // fine while they spam, and logging each one turns Logs red
        // for a healthy connection. Drop them, keep everything else.
        // Diagnostic notices flood Logs (hundreds of candidate
        // lines); summarize the noisy kinds, keep the signal.
        if (msg.contains('SOCKS proxy accept error')) break;
        if (msg.startsWith('PruneServerEntry') ||
            msg.startsWith('Homepage:') ||
            msg.contains('secret=') ||
            msg.startsWith('CandidateServers:') ||
            msg.startsWith('SkipServerEntry'))
          break;
        if (msg.startsWith('ConnectingServer:')) {
          _diagCandidates++;
          if (_diagCandidates % 50 == 0)
            _emitLog('[psiphon] trying servers… $_diagCandidates candidates');
          break;
        }
        if (msg.contains('missing public key')) {
          _diagMissingKey++;
          if (_diagMissingKey == 1)
            _emitLog(
              '[psiphon] some server entries lack public keys (sample list), skipping them',
            );
          break;
        }
        if (msg.startsWith('Info:') &&
            !msg.contains('stopped') &&
            !msg.contains('peak concurrent'))
          break;
        // MeekConn warnings during a forced non-meek family
        // (e.g. Wild "direct") are tunnel-core's untunneled
        // tactics / server-list fetches, which use a meek
        // round-tripper regardless of LimitTunnelProtocols —
        // not a meek tunnel sneaking past the family. Say so,
        // or the log reads as if the family was ignored.
        if (msg.contains('MeekConn') &&
            _lastProtocols.isNotEmpty &&
            !_lastProtocols.any((p) => p.contains('MEEK'))) {
          _emitLog(
            '[psiphon] $msg (meek tactics/server-list fetch, not the forced tunnel family)',
          );
        } else {
          _emitLog('[psiphon] $msg');
        }
        break;
    }
  }

  HttpClient _client(Duration ct) {
    final c = HttpClient()..connectionTimeout = ct;
    final p = _s.httpPort;
    // v10.1.12: fail closed. With no known proxy port the old
    // client went DIRECT, so verify/geo/ping measured the bare
    // network and could show the real IP as the Psiphon exit.
    // Port 9 (discard) makes the request fail instead.
    c.findProxy = (_) => 'PROXY 127.0.0.1:${(p != null && p > 0) ? p : 9}';
    return c;
  }

  /// Proof, not assumption: a request must actually succeed through Psiphon's local proxy
  /// before this reports "connected". Mirrors the same honesty rule used for VLESS servers
  /// elsewhere in this app.
  /// Full verification for a fresh connect: up to 10 traffic probes,
  /// then connected (with timer and live speeds) or an honest failure.
  /// Light verification for an already connected session (re-dial or
  /// restore re-emit): a single probe that refreshes ping/location
  /// and preserves the timer; a failed light probe never ends the
  /// session, the periodic recheck keeps trying.
  Future<void> _verify({bool light = false}) async {
    if (_verifying) return;
    _verifying = true;
    try {
      if (light) {
        final ping = await _ping();
        if (ping > 0) {
          _tunnelDead = false;
          _recoveries = 0;
          _clearRecovery();
          _recheckFails = 0;
          _set(
            _s.copyWith(
              phase: PsiphonPhase.connected,
              message: 'Connected',
              pingMs: ping,
              connectedAt: _s.connectedAt ?? DateTime.now(),
            ),
          );
          _refreshGeo();
        }
        return;
      }
      for (var i = 0; i < 15 && _wanted; i++) {
        final ping = await _ping();
        if (ping > 0) {
          // v1.0.5: the verdict is the traffic proof, not the geo
          // lookup — an IP lookup was never proof, and ip services
          // can hang for seconds behind a tunnel. Report connected
          // now (keeping any previously known location); the fresh
          // location arrives in the background and updates the card.
          _set(
            _s.copyWith(
              phase: PsiphonPhase.connected,
              message: 'Connected',
              pingMs: ping,
              connectedAt: DateTime.now(),
              downSpeed: 0,
              upSpeed: 0,
              downTotal: 0,
              upTotal: 0,
              geoLoading: false,
            ),
          );
          _tunnelDead = false;
          _recoveries = 0;
          _clearRecovery();
          _recheckFails = 0;
          _emitLog('Psiphon CONNECTED: ping $ping ms (location follows)');
          // The VPN layer is applied right after this and its
          // network change can kill the tunnel within a second:
          // recheck real traffic in 4s instead of trusting CONNECTED.
          _scheduleFastRecheck(const Duration(seconds: 4));
          if (_region.isNotEmpty) _lastGoodRegion = _region;
          _tick?.cancel();
          _tick = Timer.periodic(
            const Duration(seconds: 20),
            (_) => _recheck(),
          );
          _startLive();
          _refreshGeo();
          return;
        }
        await Future.delayed(const Duration(seconds: 1));
      }
      // A disconnect during verification is a clean stop, not a
      // failure: never report failed over it.
      if (!_wanted) return;
      _emitLog(
        'Psiphon: tunnel-core connected but no traffic passed through its local proxy',
      );
      if (_inRecovery) {
        await _recoverDeadTunnel('recovery attempt carried no traffic');
        return;
      }
      if (await _autoRetry()) return;
      _set(
        _s.copyWith(
          phase: PsiphonPhase.failed,
          message: 'Psiphon reported connected, but no traffic passed through the tunnel',
          geoLoading: false,
        ),
      );
      _wanted = false;
    } finally {
      _verifying = false;
    }
  }

  /// Location lookup, off the connect path: when it lands on a still-
  /// connected session, it fills exit IP / location / region on the
  /// card (keeping live speeds and totals); it never delays or fails
  /// the connection itself. The session's connectedAt pins the
  /// lookup: if a new session started meanwhile, the stale answer
  /// is dropped instead of overwriting the new session's location.
  /// v1.0.6: one retry after 20s when every source fails, instead of
  /// leaving the card blank forever (same verify-speedup guarantee
  /// as v1.0.5: this never blocks "Connected").
  /// v1.0.7: flips only the geoLoading flag on the current state,
  /// keeping every other field (speeds, totals, ports) intact.
  void _setGeoLoading(bool v) {
    _set(_s.copyWith(geoLoading: v));
  }

  int _geoGen = 0;

  Future<void> _refreshGeo() async {
    final at = _s.connectedAt;
    final gen = ++_geoGen;
    // Only this generation may clear the flag: a stale lookup must
    // never switch off a newer session's spinner.
    void clear() {
      if (_geoGen == gen && _s.connectedAt == at) _setGeoLoading(false);
    }

    _setGeoLoading(true);
    var geo = await _lookupIp();
    if (geo == null) {
      await Future.delayed(const Duration(seconds: 20));
      if (!_wanted ||
          _s.phase != PsiphonPhase.connected ||
          _s.connectedAt != at) {
        clear();
        return;
      }
      geo = await _lookupIp();
    }
    if (geo == null ||
        !_wanted ||
        _s.phase != PsiphonPhase.connected ||
        _s.connectedAt != at) {
      clear();
      return;
    }
    _set(
      _s.copyWith(
        exitIp: geo['ip'],
        location: geo['loc'],
        region: (geo['cc'] ?? '').isEmpty ? _s.region : geo['cc'],
        geoLoading: false,
      ),
    );
  }

  bool _liveBusy = false;

  void _startLive() {
    _liveTick?.cancel();
    _baseRx = _baseTx = _lastRx = _lastTx = null;
    _lastLiveAt = null;
    _liveTick = Timer.periodic(const Duration(seconds: 1), (_) async {
      // Skip a tick while the previous channel call is still in
      // flight: overlapping ticks queued up behind a slow bridge
      // and then emitted a burst of stale states. The 1 s cadence
      // itself stays — it drives the timer/speed display.
      if (!_wanted || _s.phase != PsiphonPhase.connected || _liveBusy) return;
      _liveBusy = true;
      try {
        final b = await Native.bytes();
        if (b == null || b.length < 2) return;
        final now = DateTime.now();
        final prevRx = _lastRx, prevTx = _lastTx, prevAt = _lastLiveAt;
        _baseRx ??= b[0];
        _baseTx ??= b[1];
        _lastRx = b[0];
        _lastTx = b[1];
        _lastLiveAt = now;
        double down = _s.downSpeed, up = _s.upSpeed;
        if (prevRx != null && prevTx != null && prevAt != null) {
          final sec = now.difference(prevAt).inMilliseconds / 1000.0;
          if (sec > 0) {
            down = (b[0] - prevRx) / sec;
            up = (b[1] - prevTx) / sec;
            if (down < 0) down = 0;
            if (up < 0) up = 0;
          }
        }
        _set(
          _s.copyWith(
            downSpeed: down,
            upSpeed: up,
            downTotal: b[0] - (_baseRx ?? b[0]),
            upTotal: b[1] - (_baseTx ?? b[1]),
          ),
        );
      } catch (_) {
      } finally {
        _liveBusy = false;
      }
    });
  }

  void _scheduleFastRecheck(Duration d) {
    _fastTimer?.cancel();
    _fastTimer = Timer(d, () => _recheck());
  }

  void _clearRecovery() {
    _inRecovery = false;
    _recoveryPlan = const [];
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _lastRecoveryStartAt = null;
  }

  /// An exit/failure event within 3s of a recovery restart is
  /// the replaced tunnel dying, not the new dial: bridge start
  /// stops the old tunnel and its onExiting can land after the
  /// new tunnel is already dialing.
  bool _isStaleExit() {
    final at = _lastRecoveryStartAt;
    return _inRecovery &&
        at != null &&
        DateTime.now().difference(at) < const Duration(seconds: 3);
  }

  /// Bounded recovery after proven tunnel death: fresh dials
  /// while the VPN layer (if any) stays up. The bridge stops
  /// and restarts tunnel-core on the same fixed local ports,
  /// so a VPN layer pointing at the SOCKS port survives, and
  /// this app's package is excluded from that layer
  /// (blockedApps), so each re-dial goes direct on the
  /// physical network — the end state "VPN first, then
  /// Psiphon" would have produced, without tearing the TUN
  /// down and up again. Attempts follow psiRecoveryPlan
  /// (max 4, each a different family/region); a short settle
  /// delay lets the TUN/network change finish first. Success
  /// is real-traffic proof in _verify; exhausting the plan
  /// fails honestly instead of fake CONNECTED.
  Future<void> _recoverDeadTunnel(String why) async {
    if (_recovering || !_wanted) return;
    if (!_inRecovery) {
      _inRecovery = true;
      _recoveries = 0;
      _recoveryPlan = psiRecoveryPlan(
        currentProtocols: _lastProtocols,
        currentRegion: _region,
        pinnedRegion: _regionPin,
        meekAllowed: allowMeek,
      );
    }
    if (_recoveries >= _recoveryPlan.length) {
      _emitLog(
        'Psiphon failed: tunnel died and did not recover '
        '(${_recoveryPlan.length} attempts, $why)',
      );
      _clearRecovery();
      _wanted = false;
      _tick?.cancel();
      _fastTimer?.cancel();
      _flushLog();
      _set(
        _s.copyWith(
          phase: PsiphonPhase.failed,
          message: 'Psiphon tunnel died and did not recover',
          geoLoading: false,
        ),
      );
      return;
    }
    _recovering = true;
    final attempt = _recoveryPlan[_recoveries];
    _recoveries++;
    _recheckFails = 0;
    _tunnelDead = false;
    _redialAt = null;
    final gen = _gen;
    final regionLabel = attempt.region.isEmpty ? 'all regions' : attempt.region;
    _emitLog(
      'Psiphon: restarting tunnel after death '
      '($_recoveries/${_recoveryPlan.length}, ${attempt.family.id} '
      'via $regionLabel, $why)',
    );
    _set(_s.copyWith(phase: PsiphonPhase.connecting, message: 'Reconnecting'));
    try {
      // Let the TUN / network change settle before dialing
      // into it; later attempts already dialed under it.
      await Future.delayed(Duration(seconds: _recoveries == 1 ? 2 : 1));
      if (gen != _gen || !_wanted) return;
      final sameConfig =
          attempt.region == _region &&
          attempt.family.protocols.length == _lastProtocols.length &&
          attempt.family.protocols.toSet().containsAll(_lastProtocols);
      if (!sameConfig) {
        final userPin = _regionPin;
        final configured = await configure(
          egressRegion: attempt.region,
          upstreamProxy: _lastUpstreamProxy,
          protocols: attempt.family.protocols,
          exactRegion: true,
          socksPort: _lastSocksPort,
          httpPort: _lastHttpPort,
        );
        if (gen != _gen || !_wanted) return;
        if (!configured) {
          _emitLog('Psiphon: recovery configure failed, next attempt');
          _recovering = false;
          await _recoverDeadTunnel('recovery configure failed');
          return;
        }
        // configure() recorded the attempt region as the pin;
        // restore the user's pin so later attempts/plans keep
        // honouring it instead of the recovery attempt's region.
        _regionPin = userPin;
      }
      _lastRecoveryStartAt = DateTime.now();
      await _m.invokeMethod('start');
      if (gen != _gen || !_wanted) return;
      // Per-attempt bound, same window a Wild attempt gets:
      // a dial that has not carried traffic in 60s is spent,
      // move to the next family/region instead of waiting
      // out tunnel-core's 120s establish timeout.
      _recoveryTimer?.cancel();
      _recoveryTimer = Timer(const Duration(seconds: 60), () {
        if (!_wanted || !_inRecovery) return;
        if (_s.phase == PsiphonPhase.connected) return;
        _emitLog(
          'Psiphon: recovery attempt $_recoveries timed out, next attempt',
        );
        _recoverDeadTunnel('recovery attempt timed out');
      });
    } catch (e) {
      if (gen == _gen && _wanted) {
        _emitLog('Psiphon: tunnel restart failed: $e, next attempt');
        _recovering = false;
        await _recoverDeadTunnel('tunnel restart failed');
        return;
      }
    } finally {
      _recovering = false;
    }
  }

  Future<void> _recheck() async {
    if (!_wanted || _s.phase != PsiphonPhase.connected || _rechecking) return;
    _rechecking = true;
    try {
      // A kept-connected re-dial that does not re-establish is
      // acted on, not watched: 25s with a tunnel-dead notice, 60s
      // otherwise, then restart/fail honestly.
      if (_redialAt != null) {
        final age = DateTime.now().difference(_redialAt!).inSeconds;
        if ((_tunnelDead && age > 25) || age > 60) {
          await _recoverDeadTunnel('re-establishing for ${age}s');
          return;
        }
      }
      final p = await _ping();
      if (!_wanted || _s.phase != PsiphonPhase.connected) return;
      if (p > 0) {
        _recheckFails = 0;
        _tunnelDead = false;
        _redialAt = null;
        _set(_s.copyWith(pingMs: p));
        return;
      }
      _recheckFails++;
      final redialAge = _redialAt == null
          ? 1 << 30
          : DateTime.now().difference(_redialAt!).inSeconds;
      final action = psiphonRecheckAction(
        consecutiveFails: _recheckFails,
        tunnelDeadNotice: _tunnelDead,
        recoveriesUsed: _recoveries,
        maxRecoveries: 4,
        redialAgeSeconds: redialAge,
      );
      _emitLog(
        'Psiphon recheck failed (${psiphonRecheckLabel(consecutiveFails: _recheckFails, tunnelDeadNotice: _tunnelDead, redialAgeSeconds: redialAge)})',
      );
      if (action != PsiphonRecheckAction.keep) {
        await _recoverDeadTunnel('$_recheckFails failed traffic rechecks');
      } else {
        // Probe again in seconds, not at the 20s tick.
        _scheduleFastRecheck(const Duration(seconds: 3));
      }
    } finally {
      _rechecking = false;
    }
  }

  Future<int> _ping() async {
    // v1.0.5: both endpoints are tried concurrently; the first
    // positive answer (in the original URL order) wins. Same URLs
    // and timeouts as before — only the waiting is parallel, so a
    // slow first endpoint no longer delays the verdict by its full
    // timeout.
    Future<int> attempt(String u) async {
      final c = _client(const Duration(seconds: 4));
      final sw = Stopwatch()..start();
      try {
        final r = await (await c.getUrl(Uri.parse(u)))
            .close()
            .timeout(const Duration(seconds: 5));
        await r.drain();
        if (r.statusCode == 204 || r.statusCode == 200)
          return sw.elapsedMilliseconds;
      } catch (_) {
      } finally {
        c.close(force: true);
      }
      return -1;
    }

    final socksPing = await _socksPing();
    if (socksPing > 0) return socksPing;
    final results = await Future.wait([
      attempt('http://cp.cloudflare.com/'),
      attempt('http://www.gstatic.com/generate_204'),
      attempt('https://cp.cloudflare.com/'),
    ]);
    for (final p in results) {
      if (p > 0) return p;
    }
    return -1;
  }

  /// Traffic proof through the SOCKS listener (the same path the
  /// VPN layer uses), not only the HTTP proxy: the phone log showed
  /// HTTP-proxy channel errors while the tunnel itself was fine.
  Future<int> _socksPing() async {
    final port = _s.socksPort;
    if (port == null || port <= 0) return -1;
    for (final host in ['cp.cloudflare.com', 'www.gstatic.com']) {
      final sw = Stopwatch()..start();
      Socket? sock;
      try {
        sock = await Socket.connect(
          '127.0.0.1',
          port,
          timeout: const Duration(seconds: 3),
        );
        final data = <int>[];
        final done = Completer<void>();
        sock.listen(
          (c) {
            // Bounded: only the greeting/reply/status line matter.
            // Was: unbounded buffer + String.fromCharCodes(data)
            // rescan of the whole buffer on every chunk.
            final tailStart = data.length > 4 ? data.length - 4 : 0;
            final window = [...data.sublist(tailStart), ...c];
            if (data.length < 8192) data.addAll(c);
            if (!done.isCompleted &&
                String.fromCharCodes(window).contains('HTTP/')) {
              done.complete();
            } else if (!done.isCompleted && data.length >= 8192) {
              done.complete();
            }
          },
          onError: (_) {
            if (!done.isCompleted) done.complete();
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
        );
        sock.add([0x05, 0x01, 0x00]);
        await sock.flush();
        await Future.delayed(const Duration(milliseconds: 300));
        if (data.length < 2 || data[0] != 0x05) continue;
        data.clear();
        final hb = host.codeUnits;
        sock.add([0x05, 0x01, 0x00, 0x03, hb.length, ...hb, 0x00, 0x50]);
        await sock.flush();
        await Future.delayed(const Duration(milliseconds: 500));
        if (data.length < 2 || data[1] != 0x00) continue;
        data.clear();
        sock.add('GET / HTTP/1.0\r\nHost: $host\r\n\r\n'.codeUnits);
        await sock.flush();
        await done.future.timeout(const Duration(seconds: 4));
        final text = String.fromCharCodes(data);
        if (text.contains(' 200') ||
            text.contains(' 204') ||
            text.contains(' 301') ||
            text.contains(' 302')) {
          return sw.elapsedMilliseconds;
        }
      } catch (_) {
      } finally {
        sock?.destroy();
      }
    }
    return -1;
  }

  Future<Map<String, String>?> _lookupIp() async {
    // All sources are tried concurrently through Psiphon's local
    // proxy (_client fails closed with no proxy port) and must
    // reach consensus: a lone or disagreeing answer is unknown,
    // never a guessed city. No direct (non-tunnel) fallback: it
    // would return the real IP, which must never be shown as the
    // exit IP. JSON sources first (city/country), plain-IP last.
    Future<Map<String, String>?> attempt(String u) async {
      final c = _client(const Duration(seconds: 5));
      try {
        final res = await (await c.getUrl(Uri.parse(u)))
            .close()
            .timeout(const Duration(seconds: 6));
        if (res.statusCode != 200) return null;
        final body = await res.transform(utf8.decoder).join();
        return parseGeoBody(body);
      } catch (_) {
        return null;
      } finally {
        c.close(force: true);
      }
    }

    final results = await Future.wait([
      attempt('http://ip-api.com/json'),
      attempt('https://ipwho.is/'),
      attempt('https://ipinfo.io/json'),
      attempt('https://ipapi.co/json/'),
      attempt('https://api.ipify.org?format=json'),
      attempt('https://api64.ipify.org?format=json'),
      attempt('https://checkip.amazonaws.com'),
      attempt('https://ifconfig.me/ip'),
    ]);
    return geoConsensus(results);
  }

  /// Real download speed through Psiphon's local proxy, bounded to ~8s / ~6MB.
  Future<String> speedTest() async {
    final c = _client(const Duration(seconds: 6));
    final sw = Stopwatch()..start();
    var bytes = 0;
    try {
      final r = await (await c.getUrl(
        Uri.parse('https://speed.cloudflare.com/__down?bytes=6000000'),
      )).close().timeout(const Duration(seconds: 8));
      await for (final chunk in r.timeout(const Duration(seconds: 10))) {
        bytes += chunk.length;
        if (sw.elapsedMilliseconds > 8000) break;
      }
    } catch (_) {
    } finally {
      c.close(force: true);
    }
    final sec = sw.elapsedMilliseconds / 1000.0;
    if (bytes < 50000 || sec <= 0) return 'failed';
    return '${(bytes * 8 / sec / 1e6).toStringAsFixed(1)} Mbps';
  }
}
