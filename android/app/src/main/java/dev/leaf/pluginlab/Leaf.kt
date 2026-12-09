package dev.leaf.pluginlab

/** leaf-ffi, through the JNI glue in src/main/cpp/pluginlab.c. */
object Leaf {
    init {
        // libleaf.so names libleafgo.so, the Go plugin bundle, as a dependency.
        System.loadLibrary("leafgo")
        System.loadLibrary("leaf")
        System.loadLibrary("pluginlab")
    }

    /** Blocks until leaf stops; returns at once on a failed start. */
    @JvmStatic external fun run(rtId: Int, conf: String): Int

    @JvmStatic external fun shutdown(rtId: Int): Boolean

    /** "tag\tstate\terror" for each plugin outbound of a running instance. */
    @JvmStatic external fun pluginOutbounds(rtId: Int): Array<String?>

    fun describe(code: Int): String = when (code) {
        0 -> "成功 (ERR_OK)"
        1 -> "conf 路径错误"
        2 -> "conf 错误 (ERR_CONFIG)"
        3 -> "IO 错误"
        7 -> "运行时错误"
        12 -> "此构建不支持 (ERR_UNSUPPORTED)"
        else -> "错误码 $code"
    }
}
