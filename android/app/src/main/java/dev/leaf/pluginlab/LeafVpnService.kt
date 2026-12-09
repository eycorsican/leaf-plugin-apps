package dev.leaf.pluginlab

import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.util.Log

/**
 * The lab's VPN: leaf, in this process, on the TUN device this service
 * establishes. The conf gets `tun-fd`, and FakeDNS for every name unless it
 * says otherwise, so traffic is routed by name as leaf's rules expect. The app
 * itself is left out of the VPN, so leaf's own connections go straight to the
 * network; the app's own requests go through leaf's SOCKS inbound instead.
 */
class LeafVpnService : VpnService() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> intent.getStringExtra(EXTRA_CONF)?.let { startVpn(it) }
            ACTION_STOP -> Leaf.shutdown(RT_ID)
        }
        return START_NOT_STICKY
    }

    private fun startVpn(conf: String) {
        if (running) return
        val tun = try {
            Builder()
                .setSession("Leaf Lab")
                .addAddress("172.19.0.1", 30)
                .addRoute("0.0.0.0", 0)
                // Every query goes to an address in the tunnel, which leaf's
                // FakeDNS answers.
                .addDnsServer("172.19.0.2")
                .setMtu(1500)
                // leaf runs in this app: leaving the app out keeps leaf's own
                // connections off the VPN, which would otherwise loop back.
                .addDisallowedApplication(packageName)
                .establish()
        } catch (e: Exception) {
            Log.e(TAG, "establish failed", e)
            null
        }
        if (tun == null) {
            lastError = "建立 VPN 失败（没有 VPN 权限？）"
            stopSelf()
            notifyChange()
            return
        }
        // leaf owns the descriptor from here and closes it when it stops.
        val fd = tun.detachFd()
        running = true
        lastError = null
        notifyChange()
        Thread {
            val code = Leaf.run(RT_ID, tunnelConf(conf, fd))
            running = false
            lastExit = code
            if (code != 0) lastError = "leaf 启动失败：${Leaf.describe(code)}，详见日志"
            stopSelf()
            notifyChange()
        }.start()
    }

    override fun onRevoke() {
        // Another VPN took over, or the user turned this one off in Settings.
        Leaf.shutdown(RT_ID)
        super.onRevoke()
    }

    override fun onDestroy() {
        Leaf.shutdown(RT_ID)
        super.onDestroy()
    }

    companion object {
        private const val TAG = "LeafVpnService"
        const val RT_ID = 1
        const val ACTION_START = "dev.leaf.pluginlab.START"
        const val ACTION_STOP = "dev.leaf.pluginlab.STOP"
        const val EXTRA_CONF = "conf"

        @Volatile var running = false
            private set
        @Volatile var lastExit = 0
            private set
        @Volatile var lastError: String? = null

        /** Called, on some thread, whenever running or lastError changes. */
        @Volatile var onChange: () -> Unit = {}

        private fun notifyChange() = onChange()

        fun start(context: Context, conf: String) {
            context.startService(Intent(context, LeafVpnService::class.java)
                .setAction(ACTION_START).putExtra(EXTRA_CONF, conf))
        }

        fun stop(context: Context) {
            context.startService(Intent(context, LeafVpnService::class.java).setAction(ACTION_STOP))
        }

        /**
         * The conf with the TUN's file descriptor, and, unless it names its
         * own, FakeDNS for every name and a DNS server. A tun the conf names is
         * not this one.
         */
        fun tunnelConf(conf: String, fd: Int): String {
            val lines = conf.lines().filterNot {
                val key = it.substringBefore('=').trim()
                it.contains('=') && (key == "tun-fd" || key == "tun")
            }.toMutableList()
            fun has(key: String) = lines.any { it.trim().startsWith(key) }
            val added = mutableListOf("tun-fd = $fd")
            if (!has("always-fake-ip") && !has("always-real-ip")) added += "always-fake-ip = *"
            if (!has("dns-server")) added += "dns-server = 223.5.5.5, 1.1.1.1"
            val general = lines.indexOfFirst { it.trim().equals("[General]", ignoreCase = true) }
            if (general >= 0) lines.addAll(general + 1, added) else lines.addAll(0, listOf("[General]") + added + "")
            return lines.joinToString("\n")
        }
    }
}
