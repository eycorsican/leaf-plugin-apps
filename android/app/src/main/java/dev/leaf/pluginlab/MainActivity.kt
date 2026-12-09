package dev.leaf.pluginlab

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.graphics.Typeface
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/** One screen, top to bottom: the conf, the controls, the plugins, a test request, the log. */
class MainActivity : Activity() {
    private lateinit var lab: Lab
    private val main = Handler(Looper.getMainLooper())

    private lateinit var confUrl: EditText
    private lateinit var conf: EditText
    private lateinit var insecure: CheckBox
    private lateinit var runButton: Button
    private lateinit var status: TextView
    private lateinit var plugins: TextView
    private lateinit var testUrl: EditText
    private lateinit var testButton: Button
    private lateinit var testResult: TextView
    private lateinit var log: TextView

    private val refreshLog = object : Runnable {
        override fun run() {
            log.text = lab.logTail()
            showPlugins()
            main.postDelayed(this, 1000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        lab = Lab(this)
        setContentView(layout())
        lab.onChange = { message -> render(message) }
        render("空闲")
        SelfTest.runIfAsked(this, lab, intent)
    }

    override fun onResume() {
        super.onResume()
        main.post(refreshLog)
    }

    /**
     * Connects the VPN, asking for the permission first if the app does not
     * have it yet; [onActivityResult] goes on from there.
     */
    fun connect() {
        val ask = VpnService.prepare(this)
        if (ask == null) {
            lab.start()
        } else {
            render("请在系统对话框里允许 VPN")
            startActivityForResult(ask, REQUEST_VPN)
        }
    }

    @Deprecated("Activity result API, kept for a plain Activity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_VPN) {
            if (resultCode == RESULT_OK) lab.start() else render("没有 VPN 权限")
        }
    }

    override fun onPause() {
        super.onPause()
        main.removeCallbacks(refreshLog)
        pullFields()
        lab.save()
    }

    /** Copies what the user typed into the lab. */
    private fun pullFields() {
        lab.confUrl = confUrl.text.toString().trim()
        lab.conf = conf.text.toString()
        lab.testUrl = testUrl.text.toString().trim()
        lab.insecure = insecure.isChecked
    }

    fun render(message: String) {
        status.text = message
        runButton.text = if (lab.running) "断开 VPN" else "连接 VPN"
        showPlugins()
    }

    /** Where each plugin outbound stands while leaf runs. */
    private fun showPlugins() {
        if (!lab.running) {
            plugins.text = "VPN 连接后在这里显示每个插件出站的状态"
            return
        }
        val rows = lab.pluginOutbounds()
        plugins.text = if (rows.isEmpty()) "conf 里没有插件出站" else
            rows.entries.joinToString("\n") { (tag, value) ->
                val (state, error) = value
                "$tag  $state" + if (error.isNotEmpty()) "\n  ✗ $error" else ""
            }
    }

    /** Shows the conf the lab now holds, after it changed it. */
    fun showConf() {
        conf.setText(lab.conf)
    }

    private fun background(work: () -> String) {
        Thread {
            val message = work()
            main.post { render(message) }
        }.start()
    }

    // layout ----------------------------------------------------------------

    private fun layout(): View {
        val pad = dp(12)
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad, pad, pad)
        }

        column.addView(heading("Leaf Plugin Lab"))

        confUrl = edit(lab.confUrl, singleLine = true)
        column.addView(row(confUrl, button("从服务器加载") {
            pullFields()
            background {
                val (_, message) = lab.fetchConf()
                main.post { showConf() }
                message
            }
        }))

        conf = edit(lab.conf, singleLine = false).apply {
            typeface = Typeface.MONOSPACE
            textSize = 11f
            minLines = 12
            gravity = Gravity.TOP or Gravity.START
            setHorizontallyScrolling(true)
        }
        column.addView(HorizontalScrollView(this).apply { addView(conf) })
        column.addView(row(button("保存 conf") { pullFields(); lab.save(); render("conf 已保存") }))

        insecure = CheckBox(this).apply {
            text = "加载 conf 时跳过证书检查（dev server 用自签证书）"
            isChecked = lab.insecure
        }
        column.addView(insecure)

        runButton = button("连接 VPN") {
            pullFields()
            if (lab.running) lab.stop() else connect()
        }
        column.addView(row(runButton))

        status = TextView(this).apply { textSize = 13f }
        column.addView(status)

        column.addView(heading("插件出站"))
        plugins = mono()
        column.addView(plugins)

        column.addView(heading("测试（经 leaf 的 SOCKS 入站）"))
        testUrl = edit(lab.testUrl, singleLine = true)
        testButton = button("发请求") {
            pullFields()
            testResult.text = "请求中：${lab.testUrl}（经 SOCKS 127.0.0.1:${lab.socksPort}）"
            Thread {
                val (_, text) = lab.test()
                main.post { testResult.text = text }
            }.start()
        }
        column.addView(row(testUrl, testButton))
        testResult = mono()
        column.addView(testResult)

        column.addView(row(heading("leaf 日志"), button("清空") { lab.clearLog(); log.text = "" }))
        log = mono().apply { textSize = 9f }
        column.addView(HorizontalScrollView(this).apply { addView(log) })

        return ScrollView(this).apply { addView(column) }
    }

    private companion object {
        const val REQUEST_VPN = 1
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()

    private fun heading(text: String) = TextView(this).apply {
        this.text = text
        textSize = 16f
        setTypeface(typeface, Typeface.BOLD)
        setPadding(0, dp(10), 0, dp(4))
    }

    private fun mono() = TextView(this).apply {
        typeface = Typeface.MONOSPACE
        textSize = 11f
        setTextIsSelectable(true)
    }

    private fun edit(value: String, singleLine: Boolean) = EditText(this).apply {
        setText(value)
        if (singleLine) {
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        } else {
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        }
    }

    private fun button(text: String, onClick: () -> Unit) = Button(this).apply {
        this.text = text
        isAllCaps = false
        setOnClickListener { onClick() }
    }

    private fun row(vararg views: View) = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        views.forEachIndexed { index, view ->
            val weight = if (index == 0 && view is EditText) 1f else 0f
            val width = if (weight > 0f) 0 else LinearLayout.LayoutParams.WRAP_CONTENT
            addView(view, LinearLayout.LayoutParams(width, LinearLayout.LayoutParams.WRAP_CONTENT, weight))
        }
    }
}
