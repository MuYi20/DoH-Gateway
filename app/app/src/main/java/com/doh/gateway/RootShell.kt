package com.doh.gateway

import android.util.Base64
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * 所有特权操作统一走 su + shell，避免要求系统签名或 priv-app 权限。
 */
object RootShell {

    private val SU_CANDIDATES = listOf(
        "/system/bin/su",
        "/system/xbin/su",
        "/su/bin/su",
        "/data/adb/ap/bin/su",
        "/data/adb/ksu/bin/su"
    )

    val suPath: String by lazy {
        SU_CANDIDATES.firstOrNull { File(it).exists() } ?: "su"
    }

    data class Res(val code: Int, val out: String, val err: String) {
        val ok: Boolean get() = code == 0
        fun text(): String = (out + "\n" + err).trim()
    }

    fun exec(cmd: String, timeoutMs: Long = 25_000): Res {
        return try {
            val p = ProcessBuilder(suPath, "-c", cmd)
                .redirectErrorStream(false)
                .start()
            val out = StringBuilder()
            val err = StringBuilder()
            val t1 = Thread {
                runCatching { p.inputStream.bufferedReader().forEachLine { out.appendLine(it) } }
            }
            val t2 = Thread {
                runCatching { p.errorStream.bufferedReader().forEachLine { err.appendLine(it) } }
            }
            t1.isDaemon = true
            t2.isDaemon = true
            t1.start()
            t2.start()

            val finished = p.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
            if (!finished) {
                p.destroy()
                return Res(-2, out.toString(), "命令执行超时（${timeoutMs}ms）")
            }
            t1.join(800)
            t2.join(800)
            Res(p.exitValue(), out.toString(), err.toString())
        } catch (e: Exception) {
            Res(-1, "", e.message ?: "无法执行 su，请确认已通过 APatch 授权 root")
        }
    }

    fun readText(path: String): String? {
        val r = exec("cat '$path' 2>/dev/null")
        return if (r.ok && r.out.isNotBlank()) r.out else null
    }

    /** base64 传输，规避引号/中文/换行在 shell 中的转义问题 */
    fun writeText(path: String, content: String): Res {
        val b64 = Base64.encodeToString(content.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
        return exec(
            "printf '%s' '$b64' | base64 -d > '$path.tmp' && " +
                "chmod 600 '$path.tmp' && mv -f '$path.tmp' '$path'"
        )
    }

    fun exists(path: String): Boolean =
        exec("[ -e '$path' ] && echo 1", 8_000).out.trim() == "1"
}
