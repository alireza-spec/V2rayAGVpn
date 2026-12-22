package com.v2rayag.v2rayag

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.net.ConnectivityManager
import android.net.Uri
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.util.UUID
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject
import androidx.core.content.FileProvider

class MainActivity : FlutterActivity() {
    // v48: application-scoped bridge (see PsiphonBridgeHolder): a
    // recreated activity must reuse the running tunnel, not orphan it.
    private val psiphon get() = PsiphonBridgeHolder.get(applicationContext)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= 33) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "v2rayag/psiphon").setMethodCallHandler { call, result ->
            psiphon.handle(call, result)
        }
        psiphon.attach(EventChannel(flutterEngine.dartExecutor.binaryMessenger, "v2rayag/psiphon/events"))

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "v2rayag/native").setMethodCallHandler { call, result ->
            when (call.method) {
                "vpnActive" -> result.success(vpnActive())
                "realDelay" -> {
                    val cfg = call.argument<String>("config") ?: ""
                    val url = call.argument<String>("url") ?: "http://cp.cloudflare.com/"
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong() ?: 10000L)
                        .coerceIn(1000L, 30000L)
                    Thread {
                        val ms = realDelay(cfg, url, timeoutMs)
                        Handler(Looper.getMainLooper()).post { result.success(ms) }
                    }.start()
                }
                "trafficNotification" -> result.success(
                    trafficNotification(
                        call.argument<String>("title") ?: "V2rayAG",
                        call.argument<String>("text") ?: ""
                    )
                )
                "cancelTrafficNotification" -> {
                    trafficNotificationManager().cancel(TRAFFIC_NOTIFICATION_ID)
                    result.success(true)
                }
                "bytes" -> {
                    val uid = Process.myUid()
                    result.success(listOf(TrafficStats.getUidRxBytes(uid), TrafficStats.getUidTxBytes(uid)))
                }
                "openUrl" -> {
                    try {
                        val i = Intent(Intent.ACTION_VIEW, Uri.parse(call.argument<String>("url") ?: ""))
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(i)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "launchAction" -> {
                    // v10.1.8: the Quick Settings tile's action,
                    // consumed once so a later launch does not
                    // repeat it.
                    val a = intent.getStringExtra("v2rayag_action")
                    if (a != null) intent.removeExtra("v2rayag_action")
                    result.success(a)
                }
                "openVpnSettings" -> {
                    try {
                        val i = Intent(Settings.ACTION_VPN_SETTINGS)
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(i)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "openBatterySettings" -> {
                    try {
                        val i = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(i)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "installApk" -> {
                    try {
                        val f = File(call.argument<String>("path") ?: "")
                        val uri = FileProvider.getUriForFile(this, "com.v2rayag.v2rayag.fileprovider", f)
                        val i = Intent(Intent.ACTION_VIEW)
                        i.setDataAndType(uri, "application/vnd.android.package-archive")
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        startActivity(i)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "shareImage" -> {
                    try {
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes == null) { result.success(false) } else {
                            val f = File(cacheDir, "v2rayag-qr.png")
                            f.writeBytes(bytes)
                            val uri = FileProvider.getUriForFile(this, "com.v2rayag.v2rayag.fileprovider", f)
                            val i = Intent(Intent.ACTION_SEND)
                            i.type = "image/png"
                            i.putExtra(Intent.EXTRA_STREAM, uri)
                            i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            startActivity(Intent.createChooser(i, "QR"))
                            result.success(true)
                        }
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "launch" -> {
                    val pkg = call.argument<String>("pkg")
                    val i = if (pkg == null) null else packageManager.getLaunchIntentForPackage(pkg)
                    if (i != null) {
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(i)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "apps" -> {
                    Thread {
                        val list = installedApps()
                        Handler(Looper.getMainLooper()).post { result.success(list) }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * Own real-delay measurement, v2rayNG measureDelay shape:
     * throwaway Xray core (same libxray.so the plugin ships) with
     * a noauth SOCKS inbound on a free port, HTTP GET through it,
     * hard deadline, process always destroyed. Returns ms > 0,
     * -1 failed (core died / rejected), -2 deadline. Replaces the
     * plugin getServerDelay: its single-thread executor ran up to
     * 20 measure retries per job and Dart timeouts abandoned jobs
     * in the queue, so one blackholed config made every later
     * config time out (phone log 2026-12-22), and a connect during
     * a queued backlog crashed the app. This core is a separate
     * process under our UID (excluded from our TUN), so it works
     * connected and disconnected and never touches the session.
     */
    private fun realDelay(configJson: String, url: String, timeoutMs: Long): Int {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000L
        var process: java.lang.Process? = null
        val file = File(noBackupFilesDir, "delay-" + UUID.randomUUID() + ".json")
        try {
            val uri = URI(url)
            val host = uri.host ?: return -1
            val secure = uri.scheme == "https"
            val targetPort = if (uri.port >= 0) uri.port else if (secure) 443 else 80
            val socksPort = ServerSocket(0).use { it.localPort }
            val json = JSONObject(configJson)
            json.put("log", JSONObject().put("loglevel", "none"))
            json.remove("api"); json.remove("stats")
            json.remove("observatory"); json.remove("burstObservatory")
            json.put("inbounds", JSONArray().put(
                JSONObject().put("tag", "socks-in").put("listen", "127.0.0.1")
                    .put("port", socksPort).put("protocol", "socks")
                    .put("settings", JSONObject().put("auth", "noauth").put("udp", false))
                    .put("sniffing", JSONObject().put("enabled", true)
                        .put("routeOnly", true)
                        .put("destOverride", JSONArray().put("http").put("tls")))
            ))
            file.writeText(json.toString())
            // Geo assets: plugin copies them to filesDir on start;
            // a delay test before any connect still needs them.
            for (name in listOf("geoip.dat", "geosite.dat")) {
                val out = File(filesDir, name)
                if (!out.exists()) {
                    try {
                        assets.open(name).use { input ->
                            out.outputStream().use { input.copyTo(it) }
                        }
                    } catch (_: Exception) {}
                }
            }
            val exe = File(applicationInfo.nativeLibraryDir, "libxray.so")
            if (!exe.exists()) return -1
            val builder = ProcessBuilder(exe.absolutePath, "run", "-config", file.absolutePath)
                .directory(noBackupFilesDir).redirectErrorStream(true)
            builder.environment()["XRAY_LOCATION_ASSET"] = filesDir.absolutePath
            process = builder.start()
            Thread {
                try {
                    process.inputStream.use { stream ->
                        val buf = ByteArray(4096)
                        while (stream.read(buf) >= 0) {}
                    }
                } catch (_: Exception) {}
            }.apply { isDaemon = true; start() }
            // Measure until the deadline: early attempts fail while
            // the core boots; a live config answers in one attempt.
            while (System.nanoTime() < deadline) {
                if (!process.isAlive) return -1
                val remaining = ((deadline - System.nanoTime()) / 1_000_000L).toInt()
                if (remaining <= 0) break
                val ms = socksHttpGet(socksPort, host, targetPort, secure, uri, remaining)
                if (ms > 0) return ms
                if (ms == -1 && System.nanoTime() + 300_000_000L >= deadline) break
                Thread.sleep(150)
            }
            return -2
        } catch (_: Exception) {
            return -1
        } finally {
            try {
                process?.destroy()
                if (process?.waitFor(1, TimeUnit.SECONDS) == false) process.destroyForcibly()
            } catch (_: Exception) {}
            file.delete()
        }
    }

    /** SOCKS5 CONNECT + HTTP GET; ms to the status line, or -1. */
    private fun socksHttpGet(
        socksPort: Int, host: String, targetPort: Int,
        secure: Boolean, uri: URI, budgetMs: Int
    ): Int {
        var socket: Socket? = null
        try {
            val started = System.nanoTime()
            socket = Socket()
            socket.connect(InetSocketAddress("127.0.0.1", socksPort),
                budgetMs.coerceIn(200, 2000))
            socket.soTimeout = budgetMs.coerceAtLeast(200)
            val input = socket.getInputStream()
            val output = socket.getOutputStream()
            output.write(byteArrayOf(5, 1, 0)); output.flush()
            if (input.read() != 5 || input.read() != 0) return -1
            val name = host.toByteArray(Charsets.US_ASCII)
            output.write(byteArrayOf(5, 1, 0, 3, name.size.toByte()) + name +
                byteArrayOf((targetPort shr 8).toByte(), targetPort.toByte()))
            output.flush()
            val head = ByteArray(4)
            if (!readFully(input, head)) return -1
            if (head[0].toInt() != 5 || head[1].toInt() != 0) return -1
            val addrLen = when (head[3].toInt()) {
                1 -> 4; 4 -> 16; 3 -> input.read(); else -> return -1
            }
            if (addrLen < 0 || !readFully(input, ByteArray(addrLen + 2))) return -1
            var transport: Socket = socket
            if (secure) {
                val factory = javax.net.ssl.SSLSocketFactory.getDefault()
                        as javax.net.ssl.SSLSocketFactory
                val tls = factory.createSocket(socket, host, targetPort, true)
                        as javax.net.ssl.SSLSocket
                tls.sslParameters = tls.sslParameters.apply {
                    endpointIdentificationAlgorithm = "HTTPS"
                }
                tls.soTimeout = budgetMs.coerceAtLeast(200)
                tls.startHandshake()
                transport = tls
            }
            val path = (uri.rawPath.takeUnless { it.isNullOrEmpty() } ?: "/") +
                (uri.rawQuery?.let { "?" + it } ?: "")
            transport.getOutputStream().write(
                ("GET " + path + " HTTP/1.1\r\nHost: " + host + "\r\n" +
                    "User-Agent: V2rayAG\r\nConnection: close\r\n\r\n")
                    .toByteArray(Charsets.US_ASCII))
            transport.getOutputStream().flush()
            val line = StringBuilder()
            val tin = transport.getInputStream()
            while (line.length < 1024) {
                val v = tin.read()
                if (v < 0) return -1
                if (v == 10) break
                line.append(v.toChar())
            }
            if (!line.toString().trimEnd('\r')
                    .matches(Regex("HTTP/1\\.[01] [1-5][0-9]{2}.*"))) return -1
            return ((System.nanoTime() - started) / 1_000_000L).toInt().coerceAtLeast(1)
        } catch (_: Exception) {
            return -1
        } finally {
            try { socket?.close() } catch (_: Exception) {}
        }
    }

    private fun readFully(input: java.io.InputStream, buf: ByteArray): Boolean {
        var off = 0
        while (off < buf.size) {
            val n = input.read(buf, off, buf.size - off)
            if (n < 0) return false
            off += n
        }
        return true
    }

    private fun trafficNotificationManager(): NotificationManager =
        getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    /**
     * Ongoing live-traffic notification, updated about once a
     * second from Dart while connected. It is deliberately a
     * separate notification (own channel + id) from the
     * flutter_vless foreground-service notification, which the
     * plugin owns and which carries the Disconnect button.
     * Returns false when notifications are not permitted.
     */
    private fun trafficNotification(title: String, text: String): Boolean {
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(
                this, Manifest.permission.POST_NOTIFICATIONS
            ) != PackageManager.PERMISSION_GRANTED
        ) return false
        val nm = trafficNotificationManager()
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(
                    TRAFFIC_CHANNEL_ID,
                    "Live traffic",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "Download/upload speed and session total while connected"
                    setShowBadge(false)
                }
            )
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            ),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val n = NotificationCompat.Builder(this, TRAFFIC_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_v2rayag)
            .setContentTitle(title)
            .setContentText(text.lineSequence().firstOrNull() ?: text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setContentIntent(open)
            .build()
        nm.notify(TRAFFIC_NOTIFICATION_ID, n)
        return true
    }

    companion object {
        private const val TRAFFIC_CHANNEL_ID = "v2rayag_traffic"
        private const val TRAFFIC_NOTIFICATION_ID = 741001
    }

    /** True when Android itself reports an active VPN network. */
    private fun vpnActive(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        for (n in cm.allNetworks) {
            val c = cm.getNetworkCapabilities(n) ?: continue
            if (c.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return true
        }
        return false
    }

    private fun installedApps(): List<Map<String, Any>> {
        val pm = packageManager
        val out = ArrayList<Map<String, Any>>()
        for (a in pm.getInstalledApplications(0)) {
            if (a.packageName == packageName) continue
            val system = (a.flags and ApplicationInfo.FLAG_SYSTEM) != 0
            if (system && pm.getLaunchIntentForPackage(a.packageName) == null) continue
            val m = HashMap<String, Any>()
            m["pkg"] = a.packageName
            m["name"] = pm.getApplicationLabel(a).toString()
            m["system"] = system
            m["icon"] = iconBytes(a.loadIcon(pm))
            out.add(m)
        }
        out.sortBy { (it["name"] as String).lowercase() }
        return out
    }

    private fun iconBytes(d: Drawable): ByteArray {
        val size = 64
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        d.setBounds(0, 0, size, size)
        d.draw(canvas)
        val s = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.PNG, 90, s)
        return s.toByteArray()
    }
}
