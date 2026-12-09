package dev.leaf.pluginlab

import android.content.Context
import android.os.Handler
import android.os.Looper
import java.io.File
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URL
import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * What the lab does: keeps the conf, runs it as a VPN -- leaf in
 * [LeafVpnService], on the device's traffic, with the plugins linked into the
 * app -- and sends a request through leaf's SOCKS inbound: the app is left out
 * of its own VPN, as leaf runs in it. It downloads no plugin:
 * an app on Google Play may not load code it downloads. Every blocking call
 * runs on a thread of its own; results come back on the main thread.
 */
class Lab(context: Context) {
    private val app = context.applicationContext
    private val prefs = context.getSharedPreferences("lab", Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())

    val logFile = File(context.filesDir, "leaf.log")
    private val confFile = File(context.filesDir, "lab.conf")

    var conf: String = if (confFile.exists()) confFile.readText() else PLACEHOLDER_CONF
    var confUrl: String = prefs.getString("confUrl", null) ?: "https://10.0.2.2:8443/android.conf"
    var testUrl: String = prefs.getString("testUrl", null) ?: "http://127.0.0.1:8080/"
    var insecure: Boolean = prefs.getBoolean("insecure", true)

    val running: Boolean get() = LeafVpnService.running

    /** Called on the main thread whenever something shown has changed. */
    var onChange: (String) -> Unit = {}

    private fun post(status: String) = main.post { onChange(status) }

    fun save() {
        confFile.writeText(conf)
        prefs.edit().putString("confUrl", confUrl).putString("testUrl", testUrl)
            .putBoolean("insecure", insecure).apply()
    }

    /** The conf as leaf gets it: {LOG_FILE} becomes the file the log view shows. */
    private val effectiveConf get() = conf.replace("{LOG_FILE}", logFile.absolutePath)

    // conf ------------------------------------------------------------------

    /** Fetches the conf the dev server rendered. Blocking. */
    fun fetchConf(): Pair<Boolean, String> = try {
        val connection = URL(confUrl).openConnection() as HttpURLConnection
        // Only the conf comes from the dev server, whose certificate comes from
        // a CA made for it.
        if (insecure && connection is HttpsURLConnection) trustAnything(connection)
        connection.connectTimeout = 10_000
        connection.readTimeout = 10_000
        val code = connection.responseCode
        if (code != 200) {
            false to "加载 conf 失败：HTTP $code"
        } else {
            conf = connection.inputStream.bufferedReader().readText()
            save()
            true to "已从服务器加载 conf"
        }
    } catch (e: Exception) {
        false to "加载 conf 失败：$e"
    }

    // the VPN ---------------------------------------------------------------

    init {
        LeafVpnService.onChange = {
            post(LeafVpnService.lastError ?: if (running) "VPN 已连接" else "VPN 已断开")
        }
    }

    /** Connects the VPN with the current conf. The caller has the VPN permission. */
    fun start() {
        if (running) return
        save()
        logFile.writeText("")
        LeafVpnService.lastError = null
        post("VPN 连接中…")
        LeafVpnService.start(app, effectiveConf)
    }

    fun stop() = LeafVpnService.stop(app)

    /** Plugin outbound tag to (state, error) while leaf runs: ready, loading or failed. */
    fun pluginOutbounds(): Map<String, Pair<String, String>> =
        Leaf.pluginOutbounds(LeafVpnService.RT_ID).filterNotNull().associate { line ->
            val parts = line.split('\t', limit = 3)
            parts[0] to (parts.getOrElse(1) { "" } to parts.getOrElse(2) { "" })
        }

    /**
     * Whether the VPN comes up and leaf is still running a moment later (a
     * start that fails returns at once). Blocking.
     */
    fun waitForRunning(timeoutMs: Long): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!running && System.currentTimeMillis() < deadline) {
            if (LeafVpnService.lastError != null) return false
            Thread.sleep(100)
        }
        if (!running) return false
        Thread.sleep(1000)
        return running
    }

    fun waitForStop(timeoutMs: Long): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (running && System.currentTimeMillis() < deadline) Thread.sleep(100)
        return !running
    }

    // test ------------------------------------------------------------------

    /** The conf's socks-port, which the test request goes through. */
    val socksPort: Int
        get() = Regex("""(?m)^\s*socks-port\s*=\s*(\d+)""").find(conf)?.groupValues?.get(1)?.toIntOrNull() ?: 1086

    /**
     * Fetches the test url through leaf's SOCKS inbound. Blocking; true for
     * HTTP 200. The app is outside its VPN, so a plain request would go
     * around leaf; other apps' go through the VPN.
     */
    fun test(): Pair<Boolean, String> {
        save()
        val began = System.currentTimeMillis()
        return try {
            val proxy = Proxy(Proxy.Type.SOCKS, InetSocketAddress("127.0.0.1", socksPort))
            val connection = URL(testUrl).openConnection(proxy) as HttpURLConnection
            connection.connectTimeout = 10_000
            connection.readTimeout = 10_000
            val code = connection.responseCode
            val body = (if (code < 400) connection.inputStream else connection.errorStream)
                ?.bufferedReader()?.readText()?.take(2048) ?: ""
            connection.disconnect()
            val ms = System.currentTimeMillis() - began
            (code == 200) to "HTTP $code，${body.length} 字符，$ms ms\n\n$body"
        } catch (e: Exception) {
            false to "请求失败：$e"
        }
    }

    // log -------------------------------------------------------------------

    fun logTail(max: Long = 48 * 1024): String {
        if (!logFile.exists()) return ""
        RandomAccessFile(logFile, "r").use { file ->
            val start = maxOf(0, file.length() - max)
            file.seek(start)
            val bytes = ByteArray((file.length() - start).toInt())
            file.readFully(bytes)
            return String(bytes).replace(Regex("\u001b\\[[0-9;]*m"), "")
        }
    }

    fun clearLog() = logFile.writeText("")

    companion object {
        /**
         * Accepts any certificate, for fetching the conf from the dev server,
         * whose certificate comes from a CA made for the run. Development only.
         */
        private fun trustAnything(connection: HttpsURLConnection) {
            val trustAll = object : X509TrustManager {
                override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {}
                override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {}
                override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
            }
            val tls = SSLContext.getInstance("TLS")
            tls.init(null, arrayOf<TrustManager>(trustAll), SecureRandom())
            connection.sslSocketFactory = tls.socketFactory
            connection.setHostnameVerifier { _, _ -> true }
        }

        const val PLACEHOLDER_CONF = """# 点「从服务器加载」获取 dev server 渲染好的 conf（leaf-plugin-apps/dev-server/run.sh），
# 或者直接在这里编辑。{LOG_FILE} 会被替换成日志视图显示的文件。
# VPN 连接时会自动加上 tun-fd 和 FakeDNS。app 自己不走 VPN，测试请求经 SOCKS 入站。

[General]
loglevel = debug
logoutput = {LOG_FILE}
socks-interface = 127.0.0.1
socks-port = 1086
"""
    }
}
