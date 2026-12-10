package com.doh.gateway

import org.json.JSONArray
import org.json.JSONObject

/** 路径常量：模块目录 / 配置目录 */
object P {
    const val DATA = "/data/adb/doh_gateway"
    const val CONFIG = "$DATA/config.json"
    const val RUNTIME = "$DATA/runtime.env"
    const val STATE = "$DATA/state.json"
    const val MODULE = "/data/adb/modules/doh_gateway"
    const val MODULE_PROP = "$MODULE/module.prop"
    const val DOHCTL = "$MODULE/bin/dohctl"
    const val APK = "$MODULE/app/DoHManager.apk"
}

data class Profile(
    val id: String,
    val name: String,
    val url: String,
    val bootstrap: String,
    /** DoH 用 IP 直连时必须跳过证书校验（证书 SAN 只有域名，没有 IP SAN） */
    val insecure: Boolean = false
)

data class Config(
    val enabled: Boolean = false,
    val activeId: String = "ali",
    val blockDot: Boolean = true,
    val allowPlainFallback: Boolean = true,
    val fallbackUpstream: String = "223.5.5.5:53",
    val listenPort: Int = 1053,
    val profiles: List<Profile> = emptyList()
) {
    fun active(): Profile? = profiles.firstOrNull { it.id == activeId } ?: profiles.firstOrNull()

    fun toJson(): String {
        val root = JSONObject()
        root.put("version", 1)
        root.put("enabled", enabled)
        root.put("activeId", activeId)
        root.put("blockDot", blockDot)
        root.put("allowPlainFallback", allowPlainFallback)
        root.put("fallbackUpstream", fallbackUpstream)
        root.put("listenPort", listenPort)
        val arr = JSONArray()
        profiles.forEach { p ->
            arr.put(
                JSONObject()
                    .put("id", p.id)
                    .put("name", p.name)
                    .put("url", p.url)
                    .put("bootstrap", p.bootstrap)
                    .put("insecure", p.insecure)
            )
        }
        root.put("profiles", arr)
        return root.toString(2)
    }

    /** 生成 worker 直接 source 的运行时配置（Shell 侧唯一读取源） */
    fun runtimeEnv(): String {
        val p = active()
        val bootstrap = p?.bootstrap?.ifBlank { "223.5.5.5:53" } ?: "223.5.5.5:53"
        val bypass = bootstrap.split(',')
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .map { it.removePrefix("[").substringBeforeLast(':').removeSuffix("]") }
            .filter { it.isNotEmpty() }
            .joinToString(" ")
        return buildString {
            appendLine("MODULE_VERSION=v1.0.0")
            appendLine("ENABLED=${if (enabled) 1 else 0}")
            appendLine("PROFILE_ID=${q(p?.id ?: "")}")
            appendLine("PROFILE_NAME=${q(p?.name ?: "")}")
            appendLine("UPSTREAM=${q(p?.url ?: "")}")
            if (p?.insecure == true) appendLine("UPSTREAM_INSECURE=1")
            appendLine("BOOTSTRAP=${q(bootstrap)}")
            appendLine("BYPASS_IPS=${q(bypass)}")
            appendLine("LISTEN_ADDR=${q("127.0.0.1,::1")}")
            appendLine("LISTEN_PORT=$listenPort")
            appendLine("BLOCK_DOT=${if (blockDot) 1 else 0}")
            appendLine("ALLOW_PLAIN_FALLBACK=${if (allowPlainFallback) 1 else 0}")
            appendLine("FALLBACK_UPSTREAM=${q(fallbackUpstream.ifBlank { bootstrap })}")
            appendLine("TIMEOUT=3")
            appendLine("CACHE_SIZE=4194304")
        }
    }

    private fun q(s: String): String {
        val safe = s.replace("\\", "").replace("\"", "").replace("\$", "").replace("`", "")
        return "\"$safe\""
    }

    companion object {
        fun parse(text: String): Config {
            val o = JSONObject(text)
            val list = mutableListOf<Profile>()
            o.optJSONArray("profiles")?.let { arr ->
                for (i in 0 until arr.length()) {
                    val j = arr.getJSONObject(i)
                    list.add(
                        Profile(
                            id = j.optString("id"),
                            name = j.optString("name"),
                            url = j.optString("url"),
                            bootstrap = j.optString("bootstrap"),
                            insecure = j.optBoolean("insecure", false)
                        )
                    )
                }
            }
            return Config(
                enabled = o.optBoolean("enabled", false),
                activeId = o.optString("activeId", list.firstOrNull()?.id ?: ""),
                blockDot = o.optBoolean("blockDot", true),
                allowPlainFallback = o.optBoolean("allowPlainFallback", true),
                fallbackUpstream = o.optString("fallbackUpstream", "223.5.5.5:53"),
                listenPort = o.optInt("listenPort", 1053),
                profiles = list
            )
        }
    }
}

data class DaemonState(
    val status: String = "unknown",
    val pid: String = "",
    val rules: Boolean = false,
    val upstream: String = "",
    val profile: String = "",
    val backend: String = "",
    val restarts: Int = 0,
    val message: String = ""
) {
    val running: Boolean get() = status == "running" && rules

    companion object {
        fun parse(text: String): DaemonState = runCatching {
            val o = JSONObject(text)
            DaemonState(
                status = o.optString("status", "unknown"),
                pid = o.optString("pid", ""),
                rules = o.optString("rules") == "1" || o.optBoolean("rules", false),
                upstream = o.optString("upstream", ""),
                profile = o.optString("profile", ""),
                backend = o.optString("backend", ""),
                restarts = o.optInt("restarts", 0),
                message = o.optString("message", "")
            )
        }.getOrElse { DaemonState(status = "unknown", message = "状态解析失败") }
    }
}

object Store {

    fun moduleInstalled(): Boolean = RootShell.exists(P.MODULE_PROP)

    fun loadConfig(): Config {
        val text = RootShell.readText(P.CONFIG) ?: return defaultConfig()
        return runCatching { Config.parse(text) }.getOrElse { defaultConfig() }
    }

    fun saveConfig(cfg: Config): RootShell.Res {
        val r1 = RootShell.writeText(P.CONFIG, cfg.toJson())
        if (!r1.ok) return r1
        return RootShell.writeText(P.RUNTIME, cfg.runtimeEnv())
    }

    fun state(): DaemonState {
        val text = RootShell.readText(P.STATE) ?: return DaemonState()
        return DaemonState.parse(text)
    }

    fun dohctl(vararg args: String): RootShell.Res {
        val cmd = "${P.DOHCTL} ${args.joinToString(" ")}"
        return RootShell.exec(cmd, 30_000)
    }

    fun verify(): String = dohctl("verify").text()

    fun logTail(lines: Int = 120): String {
        val r = RootShell.exec("tail -n $lines ${P.DATA}/log/doh.log 2>/dev/null")
        return r.out.ifBlank { "（暂无日志）" }
    }

    fun clearConfigDir() {
        RootShell.exec("rm -f ${P.STATE} ${P.DATA}/.restart_request")
    }

    fun privateDnsMode(): String =
        RootShell.exec("settings get global private_dns_mode", 8_000).out.trim()

    /**
     * 把系统「私人 DNS」改为关闭；部分 ROM 会拒绝，返回是否成功。
     */
    fun disablePrivateDns(): Boolean {
        RootShell.exec("settings put global private_dns_mode off", 8_000)
        return privateDnsMode() == "off"
    }

    fun moduleVersion(): String {
        val t = RootShell.readText(P.MODULE_PROP) ?: return ""
        return t.lineSequence().firstOrNull { it.startsWith("version=") }?.removePrefix("version=") ?: ""
    }

    /**
     * 切换前预检上游可达性：DoH 端点不可达时切过去会直接让整机 DNS 失效，
     * 必须先探测再决定是否要提示 / 自动开启明文回退。
     */
    fun probeUpstream(url: String): Boolean {
        // 只有 DoH 能可靠预检；明文 ip:53 / DoT 不做预检，避免误判为不可达
        if (!url.trim().startsWith("https://")) return true
        val r = DnsProbe.queryDoh(url, "www.example.com", 3500)
        return r.ok
    }

    fun defaultConfig(): Config = Config(
        enabled = false,
        activeId = "ali",
        blockDot = true,
        allowPlainFallback = true,
        fallbackUpstream = "223.5.5.5:53",
        listenPort = 1053,
        profiles = listOf(
            Profile("ali", "阿里 DoH", "https://dns.alidns.com/dns-query", "223.5.5.5:53"),
            Profile("dnspod", "DNSPod DoH", "https://doh.pub/dns-query", "223.5.5.5:53"),
            Profile("cf", "Cloudflare", "https://cloudflare-dns.com/dns-query", "1.1.1.1:53"),
            Profile("google", "Google", "https://dns.google/dns-query", "8.8.8.8:53")
        )
    )
}
