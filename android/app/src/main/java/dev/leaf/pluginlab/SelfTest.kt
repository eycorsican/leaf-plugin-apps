package dev.leaf.pluginlab

import android.content.Intent
import android.net.VpnService
import android.util.Log

/**
 * `adb shell am start -n dev.leaf.pluginlab/.MainActivity --es selftest <conf url>
 * [--es testurl <test url>] [--es only <proxy,proxy>] [--ei repeat <n>]
 * [--es alsourl <url>]`:
 * what a person does on the screen, in order, logged under the tag
 * PluginLabSelfTest and ending with SELFTEST PASSED or SELFTEST FAILED. Loads
 * the conf from the dev server (an empty url keeps the saved one's), checks it
 * downloads nothing, then for each proxy in the conf's [Proxy] section
 * connects the VPN with FINAL set to it, checks a plugin outbound is ready at
 * once (a builtin needs no download), fetches the test url through leaf's
 * SOCKS inbound (the app is outside its own VPN; the page has to say the
 * request came through the proxy) and disconnects.
 * The app needs the VPN permission already: tap 连接 VPN once, or
 * `adb shell appops set dev.leaf.pluginlab ACTIVATE_VPN allow`.
 * `only` limits it to the proxies named; `repeat` fetches that many times
 * through each; `alsourl` is fetched too each time, a site on the internet
 * say, so a proxy is seen carrying more than the test page.
 */
object SelfTest {
    private const val TAG = "PluginLabSelfTest"

    private var only: Set<String> = emptySet()
    private var repeat = 1
    private var alsoUrl: String? = null

    fun runIfAsked(activity: MainActivity, lab: Lab, intent: Intent) {
        val url = intent.getStringExtra("selftest") ?: return
        only = intent.getStringExtra("only")?.split(',')?.map { it.trim() }?.filter { it.isNotEmpty() }?.toSet()
            ?: emptySet()
        repeat = intent.getIntExtra("repeat", 1).coerceAtLeast(1)
        alsoUrl = intent.getStringExtra("alsourl")?.takeIf { it.isNotEmpty() }
        // Starting leaf saves the conf; a test's conf and urls are not the
        // screen's, so what was saved is put back afterwards.
        val saved = Triple(lab.conf, lab.confUrl, lab.testUrl)
        if (url.isNotEmpty()) lab.confUrl = url
        intent.getStringExtra("testurl")?.takeIf { it.isNotEmpty() }?.let { lab.testUrl = it }
        Thread {
            val ok = run(activity, lab)
            lab.conf = saved.first
            lab.confUrl = saved.second
            lab.testUrl = saved.third
            lab.save()
            activity.runOnUiThread { activity.showConf() }
            Log.i(TAG, if (ok) "SELFTEST PASSED" else "SELFTEST FAILED")
        }.start()
    }

    private fun step(name: String, ok: Boolean, detail: String): Boolean {
        Log.i(TAG, "${if (ok) "ok  " else "FAIL"} $name: ${detail.replace('\n', ' ')}")
        return ok
    }

    private fun run(activity: MainActivity, lab: Lab): Boolean {
        val (loaded, message) = lab.fetchConf()
        activity.runOnUiThread { activity.showConf() }
        if (!step("load conf", loaded, message)) return false
        val permitted = VpnService.prepare(activity) == null
        if (!step("vpn permission", permitted, if (permitted) "已允许" else
                "没有 VPN 权限：先在 app 里点一次「连接 VPN」，或 adb shell appops set dev.leaf.pluginlab ACTIVATE_VPN allow")) {
            return false
        }
        val urls = Regex("""(?m)^[^#\n]*\burl\s*=""").findAll(lab.conf).count()
        var ok = step("builtins only", urls == 0, if (urls == 0) "conf 不下载插件" else "conf 里有 $urls 个 url=")

        val original = lab.conf
        val chosen = proxies(original).filter { only.isEmpty() || it in only }
        ok = step("proxies", chosen.isNotEmpty(), chosen.joinToString(", ")) && ok
        for (proxy in chosen) {
            lab.conf = withFinal(original, proxy)
            lab.start()
            if (!step("connect $proxy", lab.waitForRunning(20_000), LeafVpnService.lastError ?: "VPN 已连接")) {
                ok = false
                lab.stop()
                lab.waitForStop(10_000)
                continue
            }
            val states = lab.pluginOutbounds()
            for (tag in listOf(proxy) + chainLayers(original, proxy)) {
                states[tag]?.let { (state, error) ->
                    ok = step("$tag loaded", state == "ready", "$state $error".trim()) && ok
                }
            }
            if (repeat == 1 && alsoUrl == null) {
                val (fetched, text) = viaProxy(lab.test(), lab.testUrl, lab.testUrl)
                ok = step("test via $proxy", fetched, text) && ok
            } else {
                ok = fetchRepeatedly(lab, proxy) && ok
            }
            lab.stop()
            ok = step("disconnect $proxy", lab.waitForStop(10_000), "") && ok
        }
        lab.conf = original
        lab.save()
        activity.runOnUiThread { activity.showConf() }
        return ok
    }

    /** `repeat` rounds of the test url, and `alsourl` with each; a line per failure. */
    private fun fetchRepeatedly(lab: Lab, proxy: String): Boolean {
        val testUrl = lab.testUrl
        val urls = listOfNotNull(testUrl, alsoUrl)
        val passed = IntArray(urls.size)
        val millis = LongArray(urls.size)
        for (round in 1..repeat) {
            urls.forEachIndexed { i, url ->
                lab.testUrl = url
                val began = System.currentTimeMillis()
                val (fetched, text) = viaProxy(lab.test(), url, testUrl)
                millis[i] += System.currentTimeMillis() - began
                if (fetched) passed[i]++ else step("test via $proxy #$round $url", false, text)
            }
        }
        lab.testUrl = testUrl
        var ok = true
        urls.forEachIndexed { i, url ->
            val which = if (url == testUrl) "test page" else url
            ok = step("test via $proxy x$repeat $which", passed[i] == repeat,
                "${passed[i]}/$repeat ok, avg ${millis[i] / repeat} ms") && ok
        }
        return ok
    }

    /**
     * A fetch of the test page passes only if the page says it came through a
     * proxy: with the VPN up, a request that went around leaf would still
     * get the page.
     */
    private fun viaProxy(result: Pair<Boolean, String>, url: String, testUrl: String): Pair<Boolean, String> {
        val (fetched, text) = result
        if (!fetched || url != testUrl || "through the proxy" in text) return result
        return false to "没有经过代理：$text"
    }

    /**
     * What the test goes through: each proxy and group of the conf, except the
     * layers a chain is made of (a transport such as ShadowTLS cannot carry
     * traffic on its own) and the groups that only pick among others.
     */
    fun proxies(conf: String): List<String> {
        var section = ""
        val proxies = mutableListOf<String>()
        val chains = mutableListOf<String>()
        val layers = mutableSetOf<String>()
        for (raw in conf.lines()) {
            val line = raw.trim()
            if (line.startsWith("[")) {
                section = line.lowercase()
                continue
            }
            if (line.isEmpty() || line.startsWith("#") || '=' !in line) continue
            val name = line.substringBefore('=').trim()
            val fields = line.substringAfter('=').split(',').map { it.trim() }
            if (section == "[proxy]") {
                proxies.add(name)
            } else if (section == "[proxy group]" && fields.firstOrNull() == "chain") {
                chains.add(name)
                layers.addAll(fields.drop(1))
            }
        }
        return proxies.filter { it !in layers } + chains
    }

    /** The layers of a chain group, or nothing for anything else. */
    private fun chainLayers(conf: String, group: String): List<String> {
        var inGroups = false
        for (raw in conf.lines()) {
            val line = raw.trim()
            if (line.startsWith("[")) {
                inGroups = line.equals("[proxy group]", ignoreCase = true)
                continue
            }
            if (!inGroups || line.substringBefore('=').trim() != group) continue
            val fields = line.substringAfter('=').split(',').map { it.trim() }
            return if (fields.firstOrNull() == "chain") fields.drop(1) else emptyList()
        }
        return emptyList()
    }

    fun withFinal(conf: String, proxy: String) =
        conf.lines().joinToString("\n") { if (it.trim().startsWith("FINAL")) "FINAL, $proxy" else it }
}
