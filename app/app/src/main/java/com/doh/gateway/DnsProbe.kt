package com.doh.gateway

import android.util.Base64
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.URL

/**
 * DNS 探针：直连 DoH / 本地代理 / 系统解析 三种路径，用于诊断与验收。
 */
object DnsProbe {

    data class Reply(
        val ok: Boolean,
        val rcode: Int,
        val answers: Int,
        val ms: Long,
        val via: String,
        val detail: String = ""
    ) {
        val rcodeText: String
            get() = when (rcode) {
                0 -> "NOERROR"
                2 -> "SERVFAIL"
                3 -> "NXDOMAIN"
                5 -> "REFUSED"
                else -> "RCODE=$rcode"
            }
    }

    private fun buildQuery(name: String, id: Int = (System.nanoTime() and 0xFFFF).toInt()): ByteArray {
        val bos = ByteArrayOutputStream()
        val d = DataOutputStream(bos)
        d.writeShort(id)
        d.writeShort(0x0100) // RD=1
        d.writeShort(1)
        d.writeShort(0)
        d.writeShort(0)
        d.writeShort(0)
        name.trim('.').split('.').forEach { label ->
            val b = label.toByteArray(Charsets.US_ASCII)
            d.writeByte(b.size)
            d.write(b)
        }
        d.writeByte(0)
        d.writeShort(1) // A
        d.writeShort(1) // IN
        d.flush()
        return bos.toByteArray()
    }

    private fun parse(resp: ByteArray, ms: Long, via: String): Reply {
        if (resp.size < 12) return Reply(false, -1, 0, ms, via, "响应过短")
        val rcode = resp[3].toInt() and 0x0F
        val answers = ((resp[6].toInt() and 0xFF) shl 8) or (resp[7].toInt() and 0xFF)
        return Reply(true, rcode, answers, ms, via)
    }

    /** 直接向本地 dnsproxy 端口查询（UDP） */
    fun queryLocal(name: String, port: Int = 1053, timeoutMs: Int = 3000): Reply {
        val q = buildQuery(name)
        val start = System.currentTimeMillis()
        return runCatching {
            DatagramSocket().use { s ->
                s.soTimeout = timeoutMs
                s.send(DatagramPacket(q, q.size, InetSocketAddress(InetAddress.getByName("127.0.0.1"), port)))
                val buf = ByteArray(1500)
                val pkt = DatagramPacket(buf, buf.size)
                s.receive(pkt)
                parse(buf.copyOf(pkt.length), System.currentTimeMillis() - start, "local:$port")
            }
        }.getOrElse { e ->
            Reply(false, -1, 0, System.currentTimeMillis() - start, "local:$port", e.message ?: "无响应")
        }
    }

    /** 直连 DoH 端点（绕过本地代理），验证上游可用性 */
    fun queryDoh(url: String, name: String, timeoutMs: Int = 6000): Reply {
        val q = buildQuery(name)
        val start = System.currentTimeMillis()
        return runCatching {
            val conn = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                doOutput = true
                setRequestProperty("Content-Type", "application/dns-message")
                setRequestProperty("Accept", "application/dns-message")
                setRequestProperty("User-Agent", "DoHManager/1.0")
            }
            conn.outputStream.use { it.write(q) }
            val code = conn.responseCode
            if (code != 200) {
                return Reply(false, -1, 0, System.currentTimeMillis() - start, "doh", "HTTP $code")
            }
            val body = conn.inputStream.use { it.readBytes() }
            parse(body, System.currentTimeMillis() - start, "doh")
        }.getOrElse { e ->
            Reply(false, -1, 0, System.currentTimeMillis() - start, "doh", e.message ?: "请求失败")
        }
    }

    /** 走系统解析链路（会被模块透明接管） */
    fun querySystem(name: String): Reply {
        val start = System.currentTimeMillis()
        return runCatching {
            val addrs = InetAddress.getAllByName(name)
            Reply(true, 0, addrs.size, System.currentTimeMillis() - start, "system")
        }.getOrElse { e ->
            Reply(false, -1, 0, System.currentTimeMillis() - start, "system", e.message ?: "解析失败")
        }
    }

    /** GET 形式 DoH（RFC8484 支持的服务端）用于兼容性交叉验证 */
    fun queryDohGet(url: String, name: String, timeoutMs: Int = 6000): Reply {
        val q = buildQuery(name)
        val b64 = Base64.encodeToString(q, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        val start = System.currentTimeMillis()
        return runCatching {
            val conn = (URL("$url?dns=$b64").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                setRequestProperty("Accept", "application/dns-message")
            }
            if (conn.responseCode != 200) {
                return Reply(false, -1, 0, System.currentTimeMillis() - start, "doh-get", "HTTP ${conn.responseCode}")
            }
            val body = conn.inputStream.use { it.readBytes() }
            parse(body, System.currentTimeMillis() - start, "doh-get")
        }.getOrElse { e ->
            Reply(false, -1, 0, System.currentTimeMillis() - start, "doh-get", e.message ?: "请求失败")
        }
    }
}

data class DiagItem(val label: String, val detail: String, val ok: Boolean)
