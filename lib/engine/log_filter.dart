/// Pure log classification / noise filtering / dedupe for the Logs
/// screen and for engine log emission.
///
/// Phone log 2026-12-22 showed three problems this fixes:
///  1. Red lines that were not errors (a real-delay timeout is
///     "unknown, not failed", a cancelled test is the user acting,
///     an empty optional pool is a build note) — red must mean a
///     real failure only.
///  2. Spam: [sys] avc-denied/somaxconn/Unknown-chunk/SESSION_STOP
///     dumps (each line repeated 2-3x by logcat capture), Psiphon
///     bogon warnings, the AvailableEgressRegions dump duplicating
///     the readable regions line, and LocalProxyError/Warning
///     repeats while a tunnel re-establishes.
///  3. The same line many times: [LogDeduper] emits the first
///     occurrence and later one summary "(repeated N times)".
///
/// UI integration: tint by [classifyLog], hide [isNoiseLog] lines
/// in the vital view (or drop them in Store.log), and run
/// captureSystemLog output through [filterSystemLogLines].
library;

enum LogKind { neutral, error, success }

// Compiled once. Log lines arrive in floods (Psiphon notices,
// logcat dumps) and every line passes several of these functions;
// a fresh RegExp per call was measurable main-isolate work.
final _timePrefixRe = RegExp(r'^\d{2}:\d{2}:\d{2}\s+');
final _repeatsRe = RegExp(r',?"repeats"\s*:\s*\d+');
final _diagIdRe = RegExp(r'"diagnosticID"\s*:\s*"[^"]*"');
final _auditRe = RegExp(r'audit\([\d.:]+\)');
final _inoRe = RegExp(r'\bino=\d+');
final _logcatPrefixRe = RegExp(r'^\d{2}-\d{2} [\d:.]+ \d+ \d+ [A-Z] ');
final _wsRunRe = RegExp(r'\s+');

String _stripTime(String line) => line.replaceFirst(_timePrefixRe, '').trim();

// Single-entry memos: the same line is classified/filtered/keyed
// several times in a row (engine deduper -> store filter -> store
// deduper -> UI vital/tint), each pass scanning ~100 substring
// checks over a lowercased copy. One cached line covers that
// pipeline; the next different line simply replaces it.
String? _noiseLine;
bool _noiseVal = false;
String? _kindLine;
LogKind _kindVal = LogKind.neutral;
String? _keyLine;
String _keyVal = '';

/// Lines that must never be red, whatever keywords they contain:
/// unknown/cancelled outcomes, probing verdicts for a single
/// config, optional-build notes, and progress counters.
bool _isNeutralOverride(String low) {
  const neutral = [
    'unknown, not failed',
    'not marked failed',
    'result unknown',
    'timed out (unknown',
    'cancelled',
    'canceled',
    'stopped by user',
    'pool is empty',
    'pool_list secret was not included',
    'provider secret', // summary line; a missing optional secret is a note
    'previous session was still stopping',
    'still stopping; waiting',
    'recheck failed', // progress counter; the final verdict logs itself
    'tunnel re-establishing',
    'tunnel died (no active', // recovery in progress; failure logs itself
    'start rejected; skipping',
    'will retry on the next connect',
    'core state:',
    'disconnected',
    'disconnect',
    'real-delay ranking:',
    'real test finished:',
    'real test stopped:',
    'diagnosis:', // summary of a failure already logged as an error
    'server check:',
    'pool refreshed',
    'sources:',
    'trying ',
    'real delay ',
    'no traffic via resolved ip',
    'location lookup failed',
    'regions available',
    'using built-in public sample bootstrap',
    'fresh identity registered',
    'retrying candidates',
    'skipped ', // configs skipped by design (rejected/incomplete)
    'ignored (expired',
    'localproxyerror',
    'meek connection has closed',
    'no active tunnels',
    'close tunnel ssh error',
    'tunnel failed:',
    'meek round trip failed',
    'restarting tunnel after death',
  ];
  return neutral.any(low.contains);
}

/// Classify one log line for tinting. Red ([LogKind.error]) only
/// for real failures; green ([LogKind.success]) only for a proven
/// connection / measured result; everything else neutral.
LogKind classifyLog(String line) {
  if (line == _kindLine) return _kindVal;
  final v = _classifyLog(line);
  _kindLine = line;
  _kindVal = v;
  return v;
}

LogKind _classifyLog(String line) {
  final low = _stripTime(line).toLowerCase();
  if (low.isEmpty || isNoiseLog(line)) return LogKind.neutral;
  if (_isNeutralOverride(low)) return LogKind.neutral;
  const success = [
    'connected via',
    'psiphon connected',
    'wild connected',
    'smart group connected',
    'connected: ping',
    'location:',
    'remembered working',
    'whole device now routes',
    'identity registered',
    'registration ok',
  ];
  if (success.any(low.contains)) return LogKind.success;
  const errors = [
    'gave up',
    'start failed',
    'core rejected this config',
    'psiphon failed',
    'connection failed',
    'could not connect',
    'no working server',
    'no enabled provider',
    'no mode connected',
    'all providers failed',
    'providers, cdn and psiphon all failed',
    'permission was not granted',
    'permission not granted',
    'registration failed',
    're-registration failed',
    'no traffic passed',
    'carried no traffic',
    'never reported an active vpn',
    'tunnel stopped',
    'tunnel exited',
    'timed out', // a final timeout (unknown ones are overridden above)
    'error:',
    ' error ',
    'failed:',
    'failed (',
    'failure',
    'invalid_config',
    'not configured',
    'could not be configured',
    'vpn mode failed',
    'watchdog fired',
  ];
  if (errors.any(low.contains)) return LogKind.error;
  // A bare "failed" that survived the neutral overrides is a real
  // failure verdict (single-config probe lines are overridden).
  if (low.contains('failed')) return LogKind.error;
  return LogKind.neutral;
}

/// Pure noise: lines with no diagnostic value for the user, safe
/// to drop at emission or hide in the UI. Repeat-prone but
/// meaningful lines (LocalProxyError, meek warnings) are NOT
/// noise here — [LogDeduper] collapses them to first + count.
bool isNoiseLog(String line) {
  if (line == _noiseLine) return _noiseVal;
  final v = _isNoiseLog(line);
  _noiseLine = line;
  _noiseVal = v;
  return v;
}

bool _isNoiseLog(String line) {
  final s = _stripTime(line);
  final low = s.toLowerCase();
  // Android system-log dump noise (captureSystemLog).
  if (low.contains('avc:') && low.contains('denied')) return true;
  if (low.contains('somaxconn')) return true;
  if (low.contains('unknown chunk type')) return true;
  if (low.contains('fluttervlessruntime:')) return true; // SESSION_STOP etc.
  if (low.contains('session_stop') || low.contains('session_start')) {
    return true;
  }
  // Android runtime chatter in every [sys] dump (phone log
  // 2026-12-22: ~90 ApkAssets lines for other apps' splits, the
  // missing profile file, GC collector banner from both the app
  // and SoLibXrayDaemon). Meaningful daemon/app errors (FATAL,
  // failed starts) match none of these and stay.
  if (low.contains('apkassets')) return true;
  if (low.contains('could not open the profile file')) return true;
  if (low.contains('collectortype')) return true;
  if (low.contains('concurrent copying gc') || low.contains('gc freed')) {
    return true;
  }
  if (low.contains('system log unchanged since')) return true;
  // Psiphon diagnostic dumps. The readable "Psiphon regions
  // available: ..." line is kept; the raw JSON duplicate is not.
  if (low.contains('availableegressregions')) return true;
  if (low.contains('ip is bogon')) return true;
  if (low.contains('totalbytestransferred')) return true;
  if (low.contains('clientupgradeavailable')) return true;
  if (low.contains('servertimestamp')) return true;
  if (low.contains('activeauthorizationids')) return true;
  if (low.contains('trafficratelimits')) return true;
  if (low.contains('connectedserver:')) return true;
  if (low.contains('peak concurrent')) return true;
  if (low.contains('listeningSocksProxyPort'.toLowerCase()) ||
      low.contains('listeninghttpproxyport')) {
    return true;
  }
  if (low.contains('[psiphon] info:')) return true;
  // Raw tunnel-core error JSON: the engine logs one readable
  // neutral summary itself; these must never flood/redden Logs.
  if (low.contains('localproxyerror')) return true;
  if (low.contains('meek connection has closed')) return true;
  if (low.contains('no active tunnels')) return true;
  if (low.contains('close tunnel ssh error')) return true;
  if (low.contains('tunnel failed:')) return true;
  if (low.contains('meek round trip failed')) return true;
  if (low.contains('networkmonitor:')) return true;
  if (low.contains('clientregion:')) return true;
  if (low.contains('activetunnel:')) return true;
  if (low.contains('connectedserverregion:')) return true;
  // Library start/stop chatter: the engine logs connecting /
  // connected / failed itself in readable form.
  if (low.endsWith('stopping psiphon library') ||
      low.endsWith('psiphon library stopped') ||
      low.endsWith('starting psiphon library') ||
      low.endsWith('psiphon library started')) {
    return true;
  }
  return false;
}

/// Normalized dedupe key: same event with a different timestamp,
/// repeat count, diagnostic ID, audit serial, pid, or redacted
/// address collapses to one key. Names/remarks are kept, so
/// "Trying A" and "Trying B" stay distinct.
String logDedupeKey(String line) {
  if (line == _keyLine) return _keyVal;
  var s = _stripTime(line);
  // Guard each rewrite with a cheap contains: most lines need none
  // of them, and replaceAll scans the whole string regardless.
  if (s.contains('"repeats"')) s = s.replaceAll(_repeatsRe, '');
  if (s.contains('"diagnosticID"')) {
    s = s.replaceAll(_diagIdRe, '"diagnosticID":""');
  }
  if (s.contains('audit(')) s = s.replaceAll(_auditRe, 'audit()');
  if (s.contains('ino=')) s = s.replaceAll(_inoRe, 'ino=');
  // logcat prefix: MM-DD HH:MM:SS.mmm pid tid level tag:
  if (s.length > 18 && s[2] == '-') s = s.replaceAll(_logcatPrefixRe, '');
  if (s.contains('[redacted]')) s = s.replaceAll('[redacted]', '[]');
  s = s.replaceAll(_wsRunRe, ' ').trim().toLowerCase();
  _keyLine = line;
  _keyVal = s;
  return s;
}

/// First occurrence now, repeats summarized later. Feed every
/// line through [add]; emit the returned lines. A summary for a
/// suppressed run is returned when a different line arrives, when
/// [window] passes, or on [flush] — whichever comes first, so a
/// summary is never lost and never spams.
class LogDeduper {
  LogDeduper({this.window = const Duration(seconds: 30)});

  final Duration window;
  String? _key;
  String? _first;
  int _suppressed = 0;
  DateTime? _since;

  List<String> add(String line, {DateTime? now}) {
    if (isNoiseLog(line)) return const [];
    final t = now ?? DateTime.now();
    final key = logDedupeKey(line);
    if (key == _key && _since != null && t.difference(_since!) < window) {
      _suppressed++;
      return const [];
    }
    final out = <String>[..._summary(), line];
    _key = key;
    // Only the first 140 chars are ever shown in a summary; don't
    // pin a multi-KB notice line for the whole window.
    _first = line.length > 160 ? line.substring(0, 160) : line;
    _suppressed = 0;
    _since = t;
    return out;
  }

  List<String> _summary() {
    if (_first == null || _suppressed == 0) return const [];
    final first = _first!.length > 140
        ? '${_first!.substring(0, 140)}…'
        : _first!;
    return [
      '$first (repeated $_suppressed more time${_suppressed == 1 ? '' : 's'})',
    ];
  }

  /// Emit any pending repeat summary (call on disconnect/failure).
  List<String> flush() {
    final out = _summary();
    _key = null;
    _first = null;
    _suppressed = 0;
    _since = null;
    return out;
  }
}

/// For Store.captureSystemLog: drop noise, collapse the 2-3x
/// logcat duplicates, keep order. Returns lines ready to log
/// (without the "[sys] " prefix; the caller adds it).
List<String> filterSystemLogLines(Iterable<String> lines) {
  final seen = <String>{};
  final out = <String>[];
  for (final l in lines) {
    final t = l.trim();
    if (t.isEmpty || isNoiseLog(t)) continue;
    if (seen.add(logDedupeKey(t))) out.add(t);
  }
  return out;
}

/// Vital-view predicate for the UI: proven connections, real
/// failures, mode/provider verdicts. Probing chatter stays behind
/// the detailed toggle. Noise is never vital.
bool isVitalLog(String line) {
  if (isNoiseLog(line)) return false;
  final kind = classifyLog(line);
  if (kind != LogKind.neutral) return true;
  final low = _stripTime(line).toLowerCase();
  const keys = [
    'mode:',
    'providers in order',
    'pool refreshed',
    'disconnected',
    'share vpn',
    'diagnosis:',
    'location:',
  ];
  return keys.any(low.contains);
}

/// One neutral line for the optional build-time pool, or null
/// when there is nothing worth saying (pool unused/empty is a
/// build note, not an error — main.dart can log this or nothing).
String? poolStatusLog(int poolLength) => poolLength > 0
    ? 'Pool loaded: $poolLength subscriptions'
    : 'Pool: no built-in subscription list in this build (providers/personal configs are used instead)';
