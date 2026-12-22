package com.v2rayag.v2rayag

import android.content.Context
import ca.psiphon.PsiphonTunnel
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors

/**
 * Real wrapper around ca.psiphon:psiphontunnel (https://github.com/Psiphon-Labs/psiphon-tunnel-core-Android-library).
 * This talks to the actual Psiphon library API (PsiphonTunnel.HostService); it does not simulate
 * anything. Whether a tunnel can actually be established depends on the SponsorId and
 * PropagationChannelId supplied from Dart (see PsiphonBridge.setup) -- values that only
 * Psiphon Inc. can issue (see developer-support@psiphon.ca). Without them tunnel-core will run
 * but will not be authorized to use the Psiphon-operated network; this bridge reports that
 * honestly via the "failed" event rather than pretending to connect.
 *
 * Mode used here: local-proxy mode, exactly as Psiphon's own TunneledWebView sample app does
 * (PsiphonTunnel.startTunneling() + the HTTP/SOCKS local proxy ports it reports). Whole-device
 * mode is layered on top in Dart (v37): once this tunnel is connected, the app starts the
 * plugin core in VPN mode with an Xray config whose only outbound is a SOCKS proxy pointing
 * at this bridge's SOCKS port, so the plugin's VpnService + tun2socks forwards the whole
 * device through Psiphon. This bridge itself still opens no VpnService / TUN interface.
 *
 * protect()/routing: Psiphon's sockets live inside tunnel-core (Go) in this
 * process, so there is no socket here to VpnService.protect(). The exclusion
 * that keeps Psiphon's own traffic out of the VPN layer is the plugin's
 * blockedApps (addDisallowedApplication), and the store passes this app's
 * own package there. If the tunnel still dies when the VPN layer comes up
 * (network-change re-dial, meek closed), Dart detects the tunnel-dead
 * notices, rechecks real traffic within seconds, and restarts the tunnel
 * on the same fixed ports instead of staying fake-CONNECTED.
 */
/**
 * v48: application-scoped holder. The bridge used to live on MainActivity,
 * so when Android destroyed and recreated the activity (app window
 * closed and reopened while the tunnel/VPN kept running), the new
 * activity got a fresh bridge that knew nothing about the running
 * tunnel: the UI showed NOT CONNECTED while the device was still
 * connected, and nothing could stop the orphaned tunnel. One bridge
 * per process fixes both: a recreated activity reuses the same tunnel,
 * ports and state.
 */
object PsiphonBridgeHolder {
    private var instance: PsiphonBridge? = null
    // stage5: two activities racing get() must not build two bridges
    // (two tunnels, one orphaned). One lock, held only for the check.
    @Synchronized
    fun get(ctx: Context): PsiphonBridge =
        instance ?: PsiphonBridge(ctx.applicationContext).also { instance = it }
}

class PsiphonBridge(private val context: Context) : PsiphonTunnel.HostService {

    // stage5: start/stop are serialized on one single-thread executor.
    // Before, each ran on its own raw Thread, so a stop issued while a
    // start was mid-flight (or a start right after a stop) could
    // interleave: stop() could kill the NEW tunnel, or start() could
    // resurrect state a stop had just cleared, leaving Dart showing
    // stopped while a tunnel ran (or connected over a dead one).
    // Queued in call order now: stop always lands after the start it
    // was meant to stop, and a later start runs after that stop.
    // HostService callbacks stay off this executor on purpose:
    // tunnel.stop() may wait on tunnel-core threads that deliver
    // callbacks, so queueing callbacks behind stop could deadlock.
    private val lifecycle = Executors.newSingleThreadExecutor { r ->
        Thread(r, "psiphon-lifecycle").apply { isDaemon = true }
    }
    // Written from the lifecycle thread, tunnel-core callback threads
    // and the platform thread (setup/status); @Volatile so every
    // reader sees the latest value instead of a stale cached one.
    @Volatile private var tunnel: PsiphonTunnel? = null
    // Exits we caused ourselves by stopping a tunnel to replace
    // or end it. HostService callbacks do not say which tunnel
    // instance they came from, and a replaced tunnel's
    // onExiting lands after the new tunnel is already dialing:
    // forwarding it made Dart mark the recovery failed and
    // orphan the new tunnel, and zeroing the ports here
    // clobbered the new tunnel's state (phone log 2026-12-22:
    // restart -> "tunnel exited" -> Tunnels count 1 ignored).
    // Count expected exits and swallow exactly those.
    private val expectedExits = java.util.concurrent.atomic.AtomicInteger(0)
    @Volatile private var sink: EventChannel.EventSink? = null
    @Volatile private var connected = false
    @Volatile private var sponsorId = ""
    @Volatile private var propagationChannelId = ""
    @Volatile private var egressRegion = ""
    @Volatile private var remoteServerListUrl = ""
    @Volatile private var remoteServerListSignaturePublicKey = ""
    @Volatile private var upstreamProxyUrl = ""
    // Wild sweep: one forced protocol family per attempt; empty
    // means the full default list below.
    @Volatile private var forcedProtocols: List<String> = emptyList()
    // Volunteer inproxy (Conduit-style relay for other users).
    @Volatile private var inproxyEnabled = false
    @Volatile private var inproxyMaxClients = 10
    @Volatile private var inproxyLimitMbps = 2
    @Volatile private var socksPort = 0
    @Volatile private var httpPort = 0
    // User-chosen local proxy ports (Psiphon Settings). Validated
    // here too: an out-of-range or colliding pair falls back to
    // the defaults instead of breaking the tunnel start.
    // Diagnostic-notice dedupe: first occurrence forwarded, repeats
    // (LocalProxyError / Warning floods while a tunnel re-establishes)
    // suppressed here so they never reach the main looper / Dart log.
    private val seenNotices = HashMap<String, Int>()
    @Volatile private var configSocksPort = 10818
    @Volatile private var configHttpPort = 10819

    fun attach(events: EventChannel) {
        events.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, s: EventChannel.EventSink) {
                sink = s
                // v48: a fresh Dart isolate (app reopened) subscribing
                // to a still-running tunnel must learn the current
                // state immediately, not wait for the next tunnel event
                // (which may never come). Re-emit ports + connected so
                // the new isolate can re-verify and restore the session.
                if (socksPort > 0) emit("socksPort", mapOf("port" to socksPort))
                if (httpPort > 0) emit("httpPort", mapOf("port" to httpPort))
                if (connected) emit("connected", mapOf("socksPort" to socksPort, "httpPort" to httpPort))
            }

            override fun onCancel(args: Any?) {
                sink = null
            }
        })
    }

    private fun emit(event: String, data: Map<String, Any?> = emptyMap()) {
        val m = HashMap<String, Any?>(data)
        m["event"] = event
        android.os.Handler(android.os.Looper.getMainLooper()).post { sink?.success(m) }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "configured" -> result.success(sponsorId.isNotBlank() && propagationChannelId.isNotBlank())
            // v48: current tunnel state for session restore (Dart
            // re-probes traffic itself before trusting these ports).
            "status" -> result.success(mapOf(
                "socksPort" to socksPort,
                "httpPort" to httpPort,
                "connected" to connected,
                "configured" to (sponsorId.isNotBlank() && propagationChannelId.isNotBlank()),
            ))
            "setup" -> {
                sponsorId = call.argument<String>("sponsorId") ?: ""
                propagationChannelId = call.argument<String>("propagationChannelId") ?: ""
                egressRegion = call.argument<String>("egressRegion") ?: ""
                remoteServerListUrl = call.argument<String>("remoteServerListUrl") ?: ""
                remoteServerListSignaturePublicKey = call.argument<String>("remoteServerListSignaturePublicKey") ?: ""
                upstreamProxyUrl = call.argument<String>("upstreamProxy") ?: ""
                forcedProtocols = call.argument<List<String>>("protocols") ?: emptyList()
                inproxyEnabled = call.argument<Boolean>("inproxyEnabled") ?: false
                inproxyMaxClients = (call.argument<Int>("inproxyMaxClients") ?: 10).coerceIn(1, 50)
                inproxyLimitMbps = (call.argument<Int>("inproxyLimitMbps") ?: 2).coerceIn(1, 20)
                val wantSocks = call.argument<Int>("socksPort") ?: 10818
                val wantHttp = call.argument<Int>("httpPort") ?: 10819
                if (wantSocks in 1024..65535 && wantHttp in 1024..65535 && wantSocks != wantHttp) {
                    configSocksPort = wantSocks
                    configHttpPort = wantHttp
                } else {
                    configSocksPort = 10818
                    configHttpPort = 10819
                }
                result.success(null)
            }
            "start" -> {
                if (sponsorId.isBlank() || propagationChannelId.isBlank()) {
                    result.error("NOT_CONFIGURED", "SponsorId / PropagationChannelId not set", null)
                    return
                }
                lifecycle.execute {
                    try {
                        synchronized(seenNotices) { seenNotices.clear() }
                        if (tunnel != null) expectedExits.incrementAndGet()
                        tunnel?.stop()
                        connected = false
                        tunnel = PsiphonTunnel.newPsiphonTunnel(this)
                        emit("connecting")
                        // Prove in the phone log which family/region
                        // this dial is actually forced to (a Wild
                        // "direct" attempt must show no MEEK here;
                        // MeekConn warnings after it are tactics /
                        // server-list fetches, not the tunnel).
                        val forced = forcedProtocols
                        emit("log", mapOf("message" to
                            "Psiphon dial: region=${egressRegion.ifBlank { "all" }} " +
                            "protocols=${if (forced.isEmpty()) "all" else forced.joinToString(",")} " +
                            "socks=$configSocksPort http=$configHttpPort"))
                        tunnel!!.startTunneling("")
                        android.os.Handler(android.os.Looper.getMainLooper()).post { result.success(null) }
                    } catch (e: Exception) {
                        emit("failed", mapOf("error" to (e.message ?: e.toString())))
                        android.os.Handler(android.os.Looper.getMainLooper()).post {
                            result.error("START_FAILED", e.message, null)
                        }
                    }
                }
            }
            "stop" -> {
                lifecycle.execute {
                    if (tunnel != null) expectedExits.incrementAndGet()
                    try {
                        tunnel?.stop()
                    } catch (e: Exception) {
                        // ignore: stop() is best-effort
                    }
                    tunnel = null
                    connected = false
                    socksPort = 0
                    httpPort = 0
                    // No "stopped" emit here: Dart's disconnect()
                    // already set idle/wanted=false, and a queued
                    // stopped event landing after the next
                    // connect() would fail that fresh attempt.
                    // A tunnel exiting on its own still emits
                    // via onExiting below.
                    android.os.Handler(android.os.Looper.getMainLooper()).post { result.success(null) }
                }
            }
            else -> result.notImplemented()
        }
    }

    // ---------------------------------------------------------------------------------------
    // PsiphonTunnel.HostService -- real callbacks from ca.psiphon:psiphontunnel
    // ---------------------------------------------------------------------------------------

    override fun getContext(): Context = context

    /**
     * Required fields (per Psiphon's own config.go / MobileLibrary docs):
     * PropagationChannelId and SponsorId must be supplied by Psiphon Inc. for this build.
     * Ports 0 = let tunnel-core pick a free local port; it is reported back via
     * onListeningSocksProxyPort / onListeningHttpProxyPort below.
     */
    override fun getPsiphonConfig(): String {
        val dataDir = File(context.filesDir, "psiphon").apply { mkdirs() }
        val cfg = JSONObject()
        cfg.put("PropagationChannelId", propagationChannelId)
        cfg.put("SponsorId", sponsorId)
        cfg.put("DataStoreDirectory", dataDir.absolutePath)
        if (remoteServerListUrl.isNotBlank()) {
            cfg.put("RemoteServerListUrl", remoteServerListUrl)
            cfg.put("RemoteServerListDownloadFilename", "remote_server_list")
        }
        if (remoteServerListSignaturePublicKey.isNotBlank()) {
            cfg.put("RemoteServerListSignaturePublicKey", remoteServerListSignaturePublicKey)
        }
        // v46: user-chosen upstream SOCKS proxy (Custom Proxy option);
        // empty means the tunnel dials directly, as before.
        if (upstreamProxyUrl.isNotBlank()) {
            cfg.put("UpstreamProxyUrl", upstreamProxyUrl)
        }
        // v45: user-chosen egress country ('' = all regions). Psiphon
        // config field EgressRegion (ISO code); the tunnel then only
        // tries servers in that country.
        if (egressRegion.isNotBlank()) {
            cfg.put("EgressRegion", egressRegion)
        }
        // Fixed ports: re-dials reuse them, so the VPN layer
        // survives a tunnel re-establish instead of pointing
        // at a dead random port.
        cfg.put("LocalSocksProxyPort", configSocksPort)
        cfg.put("LocalHttpProxyPort", configHttpPort)
        // Fast protocols first (phone log 2026-12-22: FRONTED-MEEK
        // took 48s to JP and died; SSH to GB re-established in 2s).
        // Meek/fronted stays as fallback for DPI-heavy networks.
        val allProtocols = listOf(
            "SSH", "OSSH", "TLS-OSSH", "QUIC-OSSH", "SHADOWSOCKS-OSSH",
            "UNFRONTED-MEEK-HTTPS-OSSH", "UNFRONTED-MEEK-OSSH",
            "FRONTED-MEEK-OSSH", "FRONTED-MEEK-HTTP-OSSH",
            "FRONTED-MEEK-QUIC-OSSH",
            "INPROXY-WEBRTC-SSH", "INPROXY-WEBRTC-OSSH",
            "INPROXY-WEBRTC-QUIC-OSSH", "INPROXY-WEBRTC-FRONTED-MEEK-OSSH")
        // Wild attempt: force exactly the requested family
        // (unknown names are dropped; an all-unknown request
        // falls back to the full list instead of no protocols).
        val forced = forcedProtocols.filter { it in allProtocols }
        val protocols = if (forced.isEmpty()) allProtocols else forced
        cfg.put("LimitTunnelProtocols", org.json.JSONArray(protocols))
        cfg.put("PrioritizeTunnelProtocols", org.json.JSONArray(protocols))
        cfg.put("InitialLimitTunnelProtocols", org.json.JSONArray(
            protocols.filter { it in listOf("SSH", "OSSH", "TLS-OSSH", "QUIC-OSSH") }
                .ifEmpty { protocols }))
        // Strength: 3 parallel tunnels multiplexed; when the VPN
        // layer coming up kills one (network-change re-dial, phone
        // log 14:23:37), the others keep traffic flowing.
        cfg.put("TunnelPoolSize", 3)
        cfg.put("ConnectionWorkerPoolSize", 60)
        cfg.put("EstablishTunnelTimeoutSeconds", 120)
        // v10.1.12: diagnostics off in production (battery + log flood);
        // real errors still arrive via onExiting/onUpstreamProxyError.
        cfg.put("EmitDiagnosticNotices", true)
        // Volunteer inproxy proxy, alongside the user's own
        // tunnel (DisableTunnels stays off: this phone still
        // connects for itself). Fields are tunnel-core's
        // documented inproxy config; the session private key is
        // omitted, so tunnel-core uses an ephemeral identity.
        // Whether the broker accepts announcements depends on
        // the network/sponsor authorization; activity notices
        // (forwarded below) are the only proof it is relaying.
        if (inproxyEnabled) {
            val bytesPerSecond = inproxyLimitMbps * 1000000 / 8
            cfg.put("InproxyEnableProxy", true)
            cfg.put("InproxyMaxClients", inproxyMaxClients)
            cfg.put("InproxyLimitUpstreamBytesPerSecond", bytesPerSecond)
            cfg.put("InproxyLimitDownstreamBytesPerSecond", bytesPerSecond)
            cfg.put("EmitInproxyProxyActivity", true)
        }
        return cfg.toString()
    }

    override fun onListeningSocksProxyPort(port: Int) {
        socksPort = port
        emit("socksPort", mapOf("port" to port))
    }

    override fun onListeningHttpProxyPort(port: Int) {
        httpPort = port
        emit("httpPort", mapOf("port" to port))
    }

    override fun onConnecting() {
        emit("connecting")
    }

    override fun onConnected() {
        connected = true
        emit("connected", mapOf("socksPort" to socksPort, "httpPort" to httpPort))
    }

    override fun onStartedWaitingForNetworkConnectivity() {
        emit("waitingForNetwork")
    }

    override fun onAvailableEgressRegions(regions: MutableList<String>) {
        emit("regions", mapOf("regions" to regions))
    }

    override fun onDiagnosticMessage(message: String) {
        // Inproxy activity is a structured notice, not log noise:
        // forward it raw so Dart can show announcing/clients.
        if (message.contains("InproxyProxyActivity")) {
            emit("inproxy", mapOf("message" to message))
            return
        }
        // Drop high-volume notices before the channel; Dart
        // summarises the rest. Hundreds of main-looper posts
        // during a 50-way establish jank a 4 GB phone.
        if (message.startsWith("ConnectingServer") ||
            message.contains("missing public key") ||
            message.contains("Memory metrics") ||
            message.contains("in-proxy protocol preferred") ||
            message.startsWith("PruneServerEntry") ||
            message.startsWith("Homepage:") ||
            message.startsWith("SkipServerEntry") ||
            message.startsWith("CandidateServers:") ||
            message.startsWith("BuildInfo:") ||
            message.startsWith("SessionId:") ||
            message.startsWith("NetworkID:") ||
            message.startsWith("ApplicationParameters:") ||
            // Pure diagnostic dumps (Dart logs readable versions):
            message.startsWith("AvailableEgressRegions:") ||
            message.contains("IP is bogon") ||
            message.startsWith("TotalBytesTransferred:") ||
            message.startsWith("ClientUpgradeAvailable:") ||
            message.startsWith("ServerTimestamp:") ||
            message.startsWith("ActiveAuthorizationIDs:") ||
            message.startsWith("TrafficRateLimits:") ||
            message.startsWith("ConnectedServer:") ||
            message.contains("peak concurrent") ||
            message.startsWith("ListeningSocksProxyPort:") ||
            message.startsWith("ListeningHttpProxyPort:") ||
            message.startsWith("NetworkMonitor:") ||
            message.startsWith("ClientRegion:") ||
            message.startsWith("ActiveTunnel:") ||
            message.startsWith("ConnectedServerRegion:") ||
            message.contains("secret=")) return
        // Repeat suppression, keyed on the notice with volatile
        // diagnostic IDs / repeat counts stripped. Tunnel-dead
        // notices still reach Dart on first occurrence (it acts
        // on them); the flood after that does not.
        val key = message
            .replace(Regex("\"diagnosticID\"\\s*:\\s*\"[^\"]*\""), "")
            .replace(Regex(",?\"repeats\"\\s*:\\s*\\d+"), "")
        synchronized(seenNotices) {
            val n = (seenNotices[key] ?: 0) + 1
            seenNotices[key] = n
            if (seenNotices.size > 512) seenNotices.clear()
            if (n > 1) return
        }
        emit("log", mapOf("message" to message))
    }

    // v10.1.12: tunnel-core giving up must reach Dart. Without
    // onExiting the UI stayed "connecting"/"connected" forever
    // with stale ports, and restore trusted a dead tunnel.
    override fun onExiting() {
        // Swallow exits we caused by replacing/ending a tunnel:
        // they belong to the old instance and must not zero the
        // new tunnel's ports or tell Dart the session stopped.
        while (true) {
            val n = expectedExits.get()
            if (n <= 0) break
            if (expectedExits.compareAndSet(n, n - 1)) return
        }
        connected = false
        socksPort = 0
        httpPort = 0
        emit("stopped")
    }

    override fun onUpstreamProxyError(message: String) {
        emit("failed", mapOf("error" to "Upstream proxy error: $message"))
    }
}
