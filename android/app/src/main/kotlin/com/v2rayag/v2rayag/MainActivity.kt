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

    // Pending Dart result for requestNotificationPermission:
    // resolved with the user's real answer, never assumed.
    private var notifPermResult: MethodChannel.Result? = null

    private fun notificationGranted(): Boolean =
        Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(
                this, Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // No permission request on launch: it is asked when the
        // user turns the traffic notification on (Settings), so
        // a denial is a deliberate choice the UI can report.
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            notifPermResult?.success(granted)
            notifPermResult = null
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
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong() ?: 8000L)
                        .coerceIn(1000L, 30000L)
                    val samples = (call.argument<Number>("samples")?.toInt() ?: 3)
                        .coerceIn(1, 5)
                    val warm = call.argument<Boolean>("warm") ?: false
                    Thread {
                        val values = realDelay(cfg, url, timeoutMs, samples, warm)
                        Handler(Looper.getMainLooper()).post { result.success(values) }
                    }.start()
                }
                "geoLookup" -> {
                    val cfg = call.argument<String>("config") ?: ""
                    val urls = call.argument<List<String>>("urls") ?: emptyList()
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong() ?: 25000L)
                        .coerceIn(1000L, 60000L)
                    Thread {
                        val bodies = geoLookup(cfg, urls, timeoutMs)
                        Handler(Looper.getMainLooper()).post { result.success(bodies) }
                    }.start()
                }
                "trafficNotification" -> result.success(
                    trafficNotification(
                        call.argument<String>("title") ?: "V2rayAG",
                        call.argument<String>("text") ?: ""
                    )
                )
                "notificationPermission" -> result.success(notificationGranted())
                "requestNotificationPermission" -> {
                    if (notificationGranted()) {
                        result.success(true)
                    } else {
                        notifPermResult?.success(false)
                        notifPermResult = result
                        requestPermissions(
                            arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1
                        )
                    }
                }
                "shareText" -> {
                    try {
                        val i = Intent(Intent.ACTION_SEND)
                        i.type = "text/plain"
                        i.putExtra(Intent.EXTRA_TEXT, call.argument<String>("text") ?: "")
                        startActivity(Intent.createChooser(i, "V2rayAG"))
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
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
    private fun realDelay(configJson: String, url: String, timeoutMs: Long, samples: Int, warm: Boolean): List<Int> {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000L
        var process: java.lang.Process? = null
        val file = File(noBackupFilesDir, "delay-" + UUID.randomUUID() + ".json")
        try {
            val uri = URI(url)
            val host = uri.host ?: return listOf(-1)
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
            if (!exe.exists()) return listOf(-1)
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
            // Wait for the inbound (core boot) before measuring, so
            // boot time never pollutes a sample or eats its budget.
            var up = false
            while (System.nanoTime() < deadline && !up) {
                if (!process.isAlive) return listOf(-1)
                try {
                    Socket().use { it.connect(InetSocketAddress("127.0.0.1", socksPort), 300) }
                    up = true
                } catch (_: Exception) { Thread.sleep(120) }
            }
            if (!up) return listOf(-2)
            // Per-request timeout, [samples] requests. Cold: a new
            // SOCKS+TCP(+TLS) connection per sample. Warm: one
            // connection, warmed up unmeasured, then reused.
            val budget = timeoutMs.toInt()
            return if (warm) {
                socksHttpWarm(socksPort, host, targetPort, secure, uri, budget, samples)
            } else {
                val out = ArrayList<Int>()
                for (i in 0 until samples) {
                    if (!process.isAlive) { out.add(-1); break }
                    val v = socksHttpGet(socksPort, host, targetPort, secure, uri, budget)
                    out.add(v)
                    if (v == -2) break // timeout: never pay it 3x
                }
                out
            }
        } catch (_: Exception) {
            return listOf(-1)
        } finally {
            try {
                process?.destroy()
                if (process?.waitFor(1, TimeUnit.SECONDS) == false) process.destroyForcibly()
            } catch (_: Exception) {}
            file.delete()
        }
    }

    /**
     * Exit geo through a throwaway Xray core built from the
     * connected config: a SOCKS inbound on a free port with
     * generated username/password auth that this app sets and
     * therefore knows (never the plugin's random unknown
     * credentials — in VPN mode flutter_vless rewrites every
     * managed live inbound to a secret Dart never sees, which
     * is why config connects showed blank IP/location). Each
     * geo URL is fetched through that inbound; bodies go back
     * to Dart, which alone decides consensus (>=2 agreeing
     * sources, strict majority) — a lone or disagreeing answer
     * stays unknown there. The config arrives routing-pinned
     * to its proxy outbound (delayTestConfig), and this core
     * runs under our UID (excluded from our TUN), so answers
     * describe the connected config's exit, never the phone.
     * Sequential, hard deadline, process always destroyed.
     */
    private fun geoLookup(configJson: String, urls: List<String>, timeoutMs: Long): List<String> {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000L
        var process: java.lang.Process? = null
        val file = File(noBackupFilesDir, "geo-" + UUID.randomUUID() + ".json")
        val bodies = ArrayList<String>()
        try {
            val socksPort = ServerSocket(0).use { it.localPort }
            val user = "v2rayag-" + UUID.randomUUID().toString().replace("-", "").take(16)
            val pass = UUID.randomUUID().toString().replace("-", "")
            val json = JSONObject(configJson)
            json.put("log", JSONObject().put("loglevel", "none"))
            json.remove("api"); json.remove("stats")
            json.remove("observatory"); json.remove("burstObservatory")
            json.put("inbounds", JSONArray().put(
                JSONObject().put("tag", "socks-in").put("listen", "127.0.0.1")
                    .put("port", socksPort).put("protocol", "socks")
                    .put("settings", JSONObject().put("auth", "password")
                        .put("accounts", JSONArray().put(
                            JSONObject().put("user", user).put("pass", pass)))
                        .put("udp", false))
                    .put("sniffing", JSONObject().put("enabled", true)
                        .put("routeOnly", true)
                        .put("destOverride", JSONArray().put("http").put("tls")))
            ))
            file.writeText(json.toString())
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
            if (!exe.exists()) return bodies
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
            // Wait for the inbound to accept (core boot), bounded.
            var up = false
            while (System.nanoTime() < deadline && !up) {
                if (!process.isAlive) return bodies
                try {
                    Socket().use { it.connect(InetSocketAddress("127.0.0.1", socksPort), 300) }
                    up = true
                } catch (_: Exception) { Thread.sleep(150) }
            }
            if (!up) return bodies
            var locatedBodies = 0
            for ((index, url) in urls.withIndex()) {
                if (System.nanoTime() >= deadline) break
                if (!process.isAlive) break
                // Four located answers are enough for consensus;
                // plain-IP sources only matter when located ones fail.
                if (locatedBodies >= 4) break
                val remaining = ((deadline - System.nanoTime()) / 1_000_000L).toInt()
                if (remaining <= 0) break
                val uri = try { URI(url) } catch (_: Exception) { continue }
                val host = uri.host ?: continue
                val secure = uri.scheme == "https"
                val targetPort = if (uri.port >= 0) uri.port else if (secure) 443 else 80
                val body = socksHttpGetBody(
                    socksPort, host, targetPort, secure, uri,
                    remaining.coerceAtMost(6000), user, pass)
                if (body != null) {
                    bodies.add(body)
                    if (index < 4) locatedBodies++
                }
            }
            return bodies
        } catch (_: Exception) {
            return bodies
        } finally {
            try {
                process?.destroy()
                if (process?.waitFor(1, TimeUnit.SECONDS) == false) process.destroyForcibly()
            } catch (_: Exception) {}
            file.delete()
        }
    }

    /** SOCKS5 CONNECT (known auth) + HTTP GET; response body on
     *  HTTP 200 (chunked decoded), else null. Capped at 64 KiB. */
    private fun socksHttpGetBody(
        socksPort: Int, host: String, targetPort: Int,
        secure: Boolean, uri: URI, budgetMs: Int,
        user: String, pass: String
    ): String? {
        var socket: Socket? = null
        try {
            socket = Socket()
            socket.connect(InetSocketAddress("127.0.0.1", socksPort),
                budgetMs.coerceIn(200, 2000))
            socket.soTimeout = budgetMs.coerceAtLeast(200)
            val input = socket.getInputStream()
            val output = socket.getOutputStream()
            output.write(byteArrayOf(5, 2, 0, 2)); output.flush()
            if (input.read() != 5) return null
            when (input.read()) {
                0 -> {}
                2 -> {
                    val u = user.toByteArray(Charsets.US_ASCII)
                    val pw = pass.toByteArray(Charsets.US_ASCII)
                    output.write(byteArrayOf(1, u.size.toByte()) + u +
                        byteArrayOf(pw.size.toByte()) + pw)
                    output.flush()
                    if (input.read() != 1 || input.read() != 0) return null
                }
                else -> return null
            }
            val name = host.toByteArray(Charsets.US_ASCII)
            output.write(byteArrayOf(5, 1, 0, 3, name.size.toByte()) + name +
                byteArrayOf((targetPort shr 8).toByte(), targetPort.toByte()))
            output.flush()
            val head = ByteArray(4)
            if (!readFully(input, head)) return null
            if (head[0].toInt() != 5 || head[1].toInt() != 0) return null
            val addrLen = when (head[3].toInt()) {
                1 -> 4; 4 -> 16; 3 -> input.read(); else -> return null
            }
            if (addrLen < 0 || !readFully(input, ByteArray(addrLen + 2))) return null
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
                    "User-Agent: V2rayAG\r\nAccept: application/json\r\n" +
                    "Connection: close\r\n\r\n")
                    .toByteArray(Charsets.US_ASCII))
            transport.getOutputStream().flush()
            val raw = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            val tin = transport.getInputStream()
            while (raw.size() <= 65536) {
                val n = tin.read(buf)
                if (n < 0) break
                raw.write(buf, 0, n)
            }
            return httpBody(raw.toByteArray())
        } catch (_: Exception) {
            return null
        } finally {
            try { socket?.close() } catch (_: Exception) {}
        }
    }

    /** Body of a raw HTTP/1.1 response; only 200 counts,
     *  chunked and content-length both decoded, else null. */
    private fun httpBody(bytes: ByteArray): String? {
        val text = String(bytes, Charsets.ISO_8859_1)
        val headEnd = text.indexOf("\r\n\r\n")
        if (headEnd < 0) return null
        val headLines = text.substring(0, headEnd).split("\r\n")
        if (headLines.isEmpty() || !headLines.first().contains(" 200")) return null
        var chunked = false
        var length: Int? = null
        for (line in headLines.drop(1)) {
            val i = line.indexOf(':')
            if (i <= 0) continue
            val k = line.substring(0, i).trim().lowercase()
            val v = line.substring(i + 1).trim().lowercase()
            if (k == "transfer-encoding" && v.contains("chunked")) chunked = true
            if (k == "content-length") length = v.toIntOrNull()
        }
        var body = bytes.copyOfRange(headEnd + 4, bytes.size)
        if (chunked) {
            val out = ByteArrayOutputStream()
            var pos = 0
            while (true) {
                var eol = -1
                for (i in pos until body.size - 1) {
                    if (body[i] == 13.toByte() && body[i + 1] == 10.toByte()) { eol = i; break }
                }
                if (eol < 0) return null
                val size = String(body, pos, eol - pos, Charsets.US_ASCII)
                    .trim().split(';').first().toIntOrNull(16) ?: return null
                if (size == 0) break
                val start = eol + 2
                if (start + size > body.size) return null
                out.write(body, start, size)
                pos = start + size + 2
                if (pos > body.size) return null
            }
            body = out.toByteArray()
        } else if (length != null && body.size > length) {
            body = body.copyOfRange(0, length)
        }
        return String(body, Charsets.UTF_8)
    }

    /** SOCKS5 CONNECT + HTTP GET; ms to the status line, or -1. */
    private fun socksHttpGet(
        socksPort: Int, host: String, targetPort: Int,
        secure: Boolean, uri: URI, budgetMs: Int,
        user: String = "", pass: String = ""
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
            if (user.isEmpty()) {
                output.write(byteArrayOf(5, 1, 0)); output.flush()
                if (input.read() != 5 || input.read() != 0) return -1
            } else {
                // Known-auth inbound: offer username/password
                // (RFC 1929) alongside no-auth, answer if picked.
                output.write(byteArrayOf(5, 2, 0, 2)); output.flush()
                if (input.read() != 5) return -1
                when (input.read()) {
                    0 -> {}
                    2 -> {
                        val u = user.toByteArray(Charsets.US_ASCII)
                        val pw = pass.toByteArray(Charsets.US_ASCII)
                        output.write(byteArrayOf(1, u.size.toByte()) + u +
                            byteArrayOf(pw.size.toByte()) + pw)
                        output.flush()
                        if (input.read() != 1 || input.read() != 0) return -1
                    }
                    else -> return -1
                }
            }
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
        } catch (_: java.net.SocketTimeoutException) {
            return -2
        } catch (_: Exception) {
            return -1
        } finally {
            try { socket?.close() } catch (_: Exception) {}
        }
    }

    /** Warm URL test: one SOCKS+TCP(+TLS) connection through the
     *  throwaway core, one unmeasured warm-up request, then
     *  [samples] measured requests reusing that connection
     *  (keep-alive, bodies consumed). Returns sample ms values,
     *  or a single -1/-2 when the connection never came up. */
    private fun socksHttpWarm(
        socksPort: Int, host: String, targetPort: Int,
        secure: Boolean, uri: URI, budgetMs: Int, samples: Int
    ): List<Int> {
        var socket: Socket? = null
        try {
            socket = Socket()
            socket.connect(InetSocketAddress("127.0.0.1", socksPort),
                budgetMs.coerceIn(200, 2000))
            socket.soTimeout = budgetMs.coerceAtLeast(200)
            val input = socket.getInputStream()
            val output = socket.getOutputStream()
            output.write(byteArrayOf(5, 1, 0)); output.flush()
            if (input.read() != 5 || input.read() != 0) return listOf(-1)
            val name = host.toByteArray(Charsets.US_ASCII)
            output.write(byteArrayOf(5, 1, 0, 3, name.size.toByte()) + name +
                byteArrayOf((targetPort shr 8).toByte(), targetPort.toByte()))
            output.flush()
            val head = ByteArray(4)
            if (!readFully(input, head)) return listOf(-1)
            if (head[0].toInt() != 5 || head[1].toInt() != 0) return listOf(-1)
            val addrLen = when (head[3].toInt()) {
                1 -> 4; 4 -> 16; 3 -> input.read(); else -> return listOf(-1)
            }
            if (addrLen < 0 || !readFully(input, ByteArray(addrLen + 2)))
                return listOf(-1)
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
            val request = ("GET " + path + " HTTP/1.1\r\nHost: " + host +
                "\r\nUser-Agent: V2rayAG\r\nConnection: keep-alive\r\n\r\n")
                .toByteArray(Charsets.US_ASCII)
            val tin = java.io.BufferedInputStream(transport.getInputStream())
            val tout = transport.getOutputStream()
            fun oneRequest(): Int {
                val started = System.nanoTime()
                tout.write(request); tout.flush()
                // Status line + headers.
                var status = -1
                var length: Int? = null
                var chunked = false
                while (true) {
                    val line = StringBuilder()
                    while (line.length < 4096) {
                        val v = tin.read()
                        if (v < 0) return -1
                        if (v == 10) break
                        line.append(v.toChar())
                    }
                    val text = line.toString().trimEnd('\r')
                    if (text.isEmpty()) break
                    if (status < 0) {
                        val m = Regex("HTTP/1\\.[01] ([1-5][0-9]{2}).*")
                            .matchEntire(text) ?: return -1
                        status = m.groupValues[1].toInt()
                    } else {
                        val low = text.lowercase()
                        if (low.startsWith("content-length:"))
                            length = low.substringAfter(':').trim().toIntOrNull()
                        if (low.startsWith("transfer-encoding:") &&
                            low.contains("chunked")) chunked = true
                    }
                }
                // Consume the body so the connection stays reusable.
                if (status != 204 && status != 304) {
                    if (chunked) {
                        while (true) {
                            val sizeLine = StringBuilder()
                            while (sizeLine.length < 64) {
                                val v = tin.read()
                                if (v < 0) return -1
                                if (v == 10) break
                                sizeLine.append(v.toChar())
                            }
                            val size = sizeLine.toString().trim()
                                .substringBefore(';').toIntOrNull(16)
                                ?: return -1
                            if (size == 0) {
                                // Trailer lines until blank.
                                while (true) {
                                    var blank = true
                                    while (true) {
                                        val v = tin.read()
                                        if (v < 0) return -1
                                        if (v == 10) break
                                        if (v != 13) blank = false
                                    }
                                    if (blank) break
                                }
                                break
                            }
                            if (!readFully(tin, ByteArray(size + 2))) return -1
                        }
                    } else if (length != null && length!! > 0) {
                        if (!readFully(tin, ByteArray(length!!))) return -1
                    }
                }
                return ((System.nanoTime() - started) / 1_000_000L)
                    .toInt().coerceAtLeast(1)
            }
            if (oneRequest() < 0) return listOf(-1)
            val out = ArrayList<Int>()
            repeat(samples) {
                try {
                    out.add(oneRequest())
                } catch (_: java.net.SocketTimeoutException) {
                    out.add(-2)
                } catch (_: Exception) {
                    out.add(-1)
                }
            }
            return out
        } catch (_: java.net.SocketTimeoutException) {
            return listOf(-2)
        } catch (_: Exception) {
            return listOf(-1)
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
            // IMPORTANCE_DEFAULT (silent): a LOW channel's icon
            // is shade-only on stock/OEM SystemUI, so the
            // antlered V never reached the status bar and only
            // the plugin foreground notification's generic "i"
            // showed there. New channel id because importance
            // cannot be raised on an existing channel. Sound
            // and vibration stay off; onlyAlertOnce below keeps
            // the per-second updates silent.
            nm.createNotificationChannel(
                NotificationChannel(
                    TRAFFIC_CHANNEL_ID,
                    "Live traffic",
                    NotificationManager.IMPORTANCE_DEFAULT
                ).apply {
                    description = "Download/upload speed and session total while connected"
                    setShowBadge(false)
                    setSound(null, null)
                    enableVibration(false)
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
        private const val TRAFFIC_CHANNEL_ID = "v2rayag_traffic_v2"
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
