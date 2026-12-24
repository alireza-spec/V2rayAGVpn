/// The only thing the engine knows about the VPN plugin.
class CoreStatus {
  final int durationSec,
      upSpeed,
      downSpeed,
      upTotal,
      downTotal; // bytes, bytes/s
  final String state;
  const CoreStatus({
    this.durationSec = 0,
    this.upSpeed = 0,
    this.downSpeed = 0,
    this.upTotal = 0,
    this.downTotal = 0,
    this.state = 'DISCONNECTED',
  });
}

class ParsedConfig {
  final String remark, config;
  const ParsedConfig(this.remark, this.config);
}

abstract class VpnCore {
  /// Real-delay test settings, synced from Store. Type is
  /// 'url' | 'tcp' | 'icmp'; warm reuses one connection.
  String delayTestType = 'url';
  bool delayWarm = true;

  Stream<CoreStatus> get status;
  String get lastError;
  Future<void> init();
  Future<bool> requestPermission();
  ParsedConfig? parse(String link);

  /// Delay test per [delayTestType]: URL through a throwaway
  /// core, TCP to the server port, or ICMP ping. [samples]
  /// requests, median shown; [timeout] is per request.
  /// [forceUrl] keeps internal traffic-proof paths on the URL
  /// test even when the user picked TCP/ICMP for ping lists.
  /// -1 = failed, -2 = timed out (unknown).
  Future<int> delay(
    String config,
    String url,
    Duration timeout, {
    int samples = 3,
    bool forceUrl = false,
  });

  /// Real HTTP round trip through the running tunnel. -1 = failed.
  Future<int> connectedDelay({String url = 'http://cp.cloudflare.com/'});
  Future<void> start(
    String remark,
    String config, {
    List<String>? blockedApps,
    bool proxyOnly = false,
  });
  Future<void> stop();
}
