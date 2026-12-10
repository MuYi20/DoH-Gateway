package com.doh.gateway

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowInsetsControllerCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Android 15 强制 edge-to-edge，android:statusBarColor 已失效：状态栏透明后露出
        // 白色 windowBackground，而 Material.Light 主题默认 windowLightStatusBar=false
        // → 白底 + 白图标，看不见。这里显式声明「浅色状态栏」（深色图标）。
        WindowInsetsControllerCompat(window, window.decorView).apply {
            isAppearanceLightStatusBars = true
            isAppearanceLightNavigationBars = true
        }
        setContent {
            MaterialTheme(colorScheme = lightColorScheme(primary = Color(0xFF1565C0))) {
                Surface(
                    modifier = Modifier.fillMaxSize(),
                    color = MaterialTheme.colorScheme.background
                ) { AppRoot() }
            }
        }
    }
}

enum class Tab(val label: String) {
    STATUS("状态"), SERVERS("服务"), DIAG("诊断"), LOG("日志")
}

class UiState {
    var config by mutableStateOf(Store.defaultConfig())
    var daemon by mutableStateOf(DaemonState())
    var installed by mutableStateOf(false)
    var rootOk by mutableStateOf(false)
    var version by mutableStateOf("")
    var privateDns by mutableStateOf("")
    var busy by mutableStateOf(false)
    var toast by mutableStateOf("")
    var diag by mutableStateOf<List<DiagItem>>(emptyList())
    var logText by mutableStateOf("")

    suspend fun refresh() = withContext(Dispatchers.IO) {
        installed = Store.moduleInstalled()
        if (!installed) {
            rootOk = false
            return@withContext
        }
        rootOk = RootShell.exec("id -u", 8_000).out.trim() == "0"
        if (!rootOk) return@withContext
        config = Store.loadConfig()
        daemon = Store.state()
        version = Store.moduleVersion()
        privateDns = Store.privateDnsMode()
    }

    suspend fun applyAndReload(successMsg: String) = withContext(Dispatchers.IO) {
        busy = true
        val w = Store.saveConfig(config)
        if (!w.ok) {
            toast = "写入配置失败：${w.text()}"
            busy = false
            return@withContext
        }
        val r = Store.dohctl("reload")
        toast = if (r.ok) successMsg else "重载失败：${r.text()}"
        daemon = Store.state()
        busy = false
    }

    suspend fun setEnabled(on: Boolean) = withContext(Dispatchers.IO) {
        busy = true
        config = config.copy(enabled = on)
        Store.saveConfig(config)
        val r = if (on) Store.dohctl("start") else Store.dohctl("stop")
        toast = if (r.ok) (if (on) "转发已开启" else "转发已关闭，系统 DNS 已恢复") else "操作失败：${r.text()}"
        daemon = Store.state()
        busy = false
    }

    suspend fun upsert(p: Profile) = withContext(Dispatchers.IO) {
        val list = config.profiles.toMutableList()
        val idx = list.indexOfFirst { it.id == p.id }
        if (idx >= 0) list[idx] = p else list.add(p)
        config = config.copy(profiles = list, activeId = if (config.activeId.isBlank()) p.id else config.activeId)
        applyAndReload("已保存：${p.name}")
    }

    suspend fun deleteProfile(id: String) = withContext(Dispatchers.IO) {
        val list = config.profiles.filterNot { it.id == id }
        if (list.isEmpty()) {
            toast = "至少保留一个 DoH 服务"
            return@withContext
        }
        val newActive = if (config.activeId == id) list.first().id else config.activeId
        config = config.copy(profiles = list, activeId = newActive)
        applyAndReload("已删除")
    }

    suspend fun select(id: String) = withContext(Dispatchers.IO) {
        val target = config.profiles.firstOrNull { it.id == id }
        var note = ""
        if (target != null) {
            // 切到不可达的 DoH 会直接让整机 DNS 失效，先探一下再决定要不要兜底
            val reachable = runCatching { Store.probeUpstream(target.url) }.getOrDefault(true)
            if (!reachable) {
                if (!config.allowPlainFallback) {
                    config = config.copy(allowPlainFallback = true)
                    note = "｜该 DoH 当前不可达，已自动开启明文回退保联网"
                } else {
                    note = "｜注意：该 DoH 当前不可达，正靠明文回退保联网"
                }
            }
        }
        config = config.copy(activeId = id)
        applyAndReload("已切换到 ${target?.name ?: id}$note")
    }

    suspend fun loadLog() = withContext(Dispatchers.IO) {
        logText = Store.logTail(200)
    }

    suspend fun fixPrivateDns() = withContext(Dispatchers.IO) {
        busy = true
        val ok = Store.disablePrivateDns()
        privateDns = Store.privateDnsMode()
        toast = if (ok) "私人 DNS 已关闭" else "自动关闭失败，请手动到 设置→网络→私人 DNS 选择「关闭」"
        busy = false
    }

    suspend fun runDiag() = withContext(Dispatchers.IO) {
        busy = true
        val items = mutableListOf<DiagItem>()
        items.add(
            DiagItem(
                "Root 权限",
                if (rootOk) "su 可用：${RootShell.suPath}" else "未授权 root（APatch 中需授予本应用超级权限）",
                rootOk
            )
        )
        items.add(
            DiagItem(
                "模块状态",
                if (installed) "已安装 $version" else "未检测到 /data/adb/modules/doh_gateway",
                installed
            )
        )
        if (installed && rootOk) {
            val v = runCatching { Store.verify() }.getOrDefault("")
            items.add(
                DiagItem(
                    "守护进程 / netfilter 规则",
                    v.ifBlank { "无输出" }.replace("\n", " | "),
                    v.contains("proxy=alive") && v.contains("rules=present")
                )
            )
            config.active()?.let { p ->
                val doh = DnsProbe.queryDoh(p.url, "www.example.com")
                items.add(
                    DiagItem(
                        "直连 DoH 上游（${p.name}）",
                        "${doh.rcodeText} · ${doh.answers} 条应答 · ${doh.ms}ms ${doh.detail}",
                        doh.ok && doh.rcode == 0
                    )
                )
            }
            val local = DnsProbe.queryLocal("www.example.com", config.listenPort)
            items.add(
                DiagItem(
                    "本地代理 127.0.0.1:${config.listenPort}",
                    "${local.rcodeText} · ${local.answers} 条应答 · ${local.ms}ms ${local.detail}",
                    local.ok && local.rcode == 0
                )
            )
            val sys = DnsProbe.querySystem("www.example.com")
            items.add(
                DiagItem(
                    "系统解析链路",
                    "拿到 ${sys.answers} 条地址 · ${sys.ms}ms ${sys.detail}",
                    sys.ok && sys.answers > 0
                )
            )
            items.add(
                DiagItem(
                    "私人 DNS (DoT)",
                    if (privateDns == "off") "已关闭，系统不会绕过 DoH 转发" else "当前=$privateDns；严格模式会跳过本模块",
                    privateDns == "off"
                )
            )
        }
        diag = items
        busy = false
    }

    suspend fun openLog() = withContext(Dispatchers.IO) { loadLog() }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AppRoot() {
    val ui = remember { UiState() }
    val scope = rememberCoroutineScope()
    var tab by remember { mutableStateOf(Tab.STATUS) }
    var editing by remember { mutableStateOf<Profile?>(null) }
    var showEditor by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) { ui.refresh() }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("DoH 网关", fontWeight = FontWeight.SemiBold) },
                actions = {
                    IconButton(onClick = {
                        scope.launch {
                            ui.refresh()
                            ui.toast = "已刷新"
                        }
                    }) { Icon(Icons.Filled.Refresh, contentDescription = "刷新") }
                }
            )
        },
        bottomBar = {
            NavigationBar {
                Tab.entries.forEach { t ->
                    NavigationBarItem(
                        selected = tab == t,
                        onClick = {
                            tab = t
                            if (t == Tab.LOG) scope.launch { ui.loadLog() }
                        },
                        icon = { Text(t.label, fontSize = 18.sp) },
                        label = { Text(t.label) }
                    )
                }
            }
        },
        floatingActionButton = {
            if (tab == Tab.SERVERS) {
                FloatingActionButton(onClick = {
                    editing = null
                    showEditor = true
                }) { Icon(Icons.Filled.Add, contentDescription = "添加") }
            }
        }
    ) { pad ->
        Box(Modifier.padding(pad).fillMaxSize()) {
            when (tab) {
                Tab.STATUS -> StatusScreen(ui, scope)
                Tab.SERVERS -> ServersScreen(
                    ui = ui,
                    onEdit = { editing = it; showEditor = true },
                    scope = scope
                )
                Tab.DIAG -> DiagScreen(ui, scope)
                Tab.LOG -> LogScreen(ui, scope)
            }
            if (ui.busy) {
                LinearProgressIndicator(Modifier.fillMaxWidth().align(Alignment.TopCenter))
            }
        }
    }

    if (showEditor) {
        ProfileEditorDialog(
            initial = editing,
            onDismiss = { showEditor = false },
            onSave = { p -> showEditor = false; scope.launch { ui.upsert(p) } }
        )
    }
}

@Composable
private fun StatusScreen(ui: UiState, scope: kotlinx.coroutines.CoroutineScope) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        if (!ui.installed) {
            WarnCard("未检测到模块", "请先通过 APatch 安装 DoH Gateway 模块并重启。")
        } else if (!ui.rootOk) {
            WarnCard("缺少 root 授权", "请在 APatch 中给「DoH 网关」授予超级用户权限，否则无法读写配置与控制系统 DNS。")
        }

        Card {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(
                        Modifier.size(10.dp)
                            .background(statusColor(ui.daemon.status), shape = MaterialTheme.shapes.small)
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        statusText(ui.daemon.status),
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold
                    )
                    Spacer(Modifier.weight(1f))
                    Switch(
                        checked = ui.config.enabled,
                        enabled = ui.installed && ui.rootOk && !ui.busy,
                        onCheckedChange = { on -> scope.launch { ui.setEnabled(on) } }
                    )
                }
                KeyValue("当前 DoH 服务", ui.config.active()?.name ?: "-")
                KeyValue("DoH 地址", ui.config.active()?.url ?: "-")
                KeyValue("本地监听", "127.0.0.1:${ui.config.listenPort} / [::1]:${ui.config.listenPort}")
                KeyValue("接管后端", ui.daemon.backend.ifBlank { "-" })
                KeyValue("规则已挂载", if (ui.daemon.rules) "是" else "否")
                if (ui.daemon.message.isNotBlank()) {
                    Text(ui.daemon.message, style = MaterialTheme.typography.bodySmall, color = Color(0xFFB00020))
                }
                if (ui.daemon.restarts > 0) {
                    Text("近 5 分钟异常重启 ${ui.daemon.restarts} 次", style = MaterialTheme.typography.bodySmall)
                }
            }
        }

        if (ui.privateDns != "off" && ui.privateDns.isNotBlank()) {
            WarnCard(
                "私人 DNS 未关闭（当前：${ui.privateDns}）",
                "严格模式下系统走 853 端口的 DoT，会绕过本模块。建议关闭私人 DNS 后由本模块统一接管。",
                action = "一键关闭",
                onAction = { scope.launch { ui.fixPrivateDns() } }
            )
        }

        Card {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("高级设置", fontWeight = FontWeight.SemiBold)
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("阻断 DoT (853)", style = MaterialTheme.typography.bodyMedium)
                        Text("防止系统/App 绕过 DoH 转发", style = MaterialTheme.typography.bodySmall)
                    }
                    Switch(
                        checked = ui.config.blockDot,
                        onCheckedChange = { on ->
                            ui.config = ui.config.copy(blockDot = on)
                            scope.launch { ui.applyAndReload("DoT 阻断设置已更新") }
                        }
                    )
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("允许明文 DNS 回退", style = MaterialTheme.typography.bodyMedium)
                        Text("DoH 不可用时回落 53 明文。关闭后一旦上游不可达会整机断网", style = MaterialTheme.typography.bodySmall)
                    }
                    Switch(
                        checked = ui.config.allowPlainFallback,
                        onCheckedChange = { on ->
                            ui.config = ui.config.copy(allowPlainFallback = on)
                            scope.launch { ui.applyAndReload("回退策略已更新") }
                        }
                    )
                }
            }
        }

        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Button(
                onClick = { scope.launch { ui.applyAndReload("配置已重载") } },
                enabled = ui.installed && ui.rootOk && !ui.busy,
                modifier = Modifier.weight(1f)
            ) { Text("重载配置") }
            OutlinedButton(
                onClick = { scope.launch { ui.loadLog(); ui.toast = "日志已刷新" } },
                modifier = Modifier.weight(1f)
            ) { Text("刷新日志") }
        }

        if (ui.toast.isNotBlank()) {
            Text(ui.toast, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
        }
        Text(
            "模块版本 ${ui.version.ifBlank { "-" }} · 能力范围：所有进程的 UDP/TCP 53 查询；不覆盖 App 自建 DoH/DoQ(443)",
            style = MaterialTheme.typography.bodySmall
        )
    }
}

@Composable
private fun ServersScreen(
    ui: UiState,
    onEdit: (Profile) -> Unit,
    scope: kotlinx.coroutines.CoroutineScope
) {
    LazyColumn(
        Modifier.fillMaxSize().padding(horizontal = 16.dp),
        contentPadding = PaddingValues(vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        item {
            Text(
                "选择要统一使用的 DoH 服务；带 https 的 RFC8484 地址均可。",
                style = MaterialTheme.typography.bodySmall
            )
        }
        items(ui.config.profiles, key = { it.id }) { p ->
            val active = p.id == ui.config.activeId
            Card(
                colors = if (active) CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.primaryContainer)
                else CardDefaults.cardColors()
            ) {
                Row(
                    Modifier.fillMaxWidth().padding(12.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    RadioButton(selected = active, onClick = { scope.launch { ui.select(p.id) } })
                    Column(Modifier.weight(1f)) {
                        Text(p.name, fontWeight = FontWeight.Medium)
                        Text(p.url, style = MaterialTheme.typography.bodySmall, maxLines = 2)
                        Text("bootstrap ${p.bootstrap}", style = MaterialTheme.typography.bodySmall)
                    }
                    IconButton(onClick = { onEdit(p) }) { Icon(Icons.Filled.Edit, "编辑") }
                    IconButton(onClick = { scope.launch { ui.deleteProfile(p.id) } }) {
                        Icon(Icons.Filled.Delete, "删除")
                    }
                }
            }
        }
        item { Spacer(Modifier.height(72.dp)) }
    }
}

@Composable
private fun DiagScreen(ui: UiState, scope: kotlinx.coroutines.CoroutineScope) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        Button(
            onClick = { scope.launch { ui.runDiag() } },
            enabled = !ui.busy,
            modifier = Modifier.fillMaxWidth()
        ) { Text("运行诊断") }
        if (ui.diag.isEmpty()) {
            Text("诊断会依次检查：root 授权、模块安装、守护进程与 netfilter 规则、DoH 上游连通性、本地代理应答、系统解析链路、私人 DNS 状态。", style = MaterialTheme.typography.bodySmall)
        }
        ui.diag.forEach { item ->
            Card {
                Column(Modifier.padding(12.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(
                            if (item.ok) Icons.Filled.Check else Icons.Filled.Warning,
                            contentDescription = null,
                            tint = if (item.ok) Color(0xFF2E7D32) else Color(0xFFC62828)
                        )
                        Spacer(Modifier.width(8.dp))
                        Text(item.label, fontWeight = FontWeight.Medium)
                    }
                    Text(item.detail, style = MaterialTheme.typography.bodySmall)
                }
            }
        }
        Text(
            "判读要点：直连 DoH 与本地代理都应 NOERROR；若本地代理失败而直连成功，说明规则未生效或代理未启动。",
            style = MaterialTheme.typography.bodySmall
        )
    }
}

@Composable
private fun LogScreen(ui: UiState, scope: kotlinx.coroutines.CoroutineScope) {
    Column(Modifier.fillMaxSize().padding(16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Button(onClick = { scope.launch { ui.loadLog() } }) { Text("刷新") }
            Spacer(Modifier.width(10.dp))
            Text("/data/adb/doh_gateway/log/doh.log", style = MaterialTheme.typography.bodySmall)
        }
        Spacer(Modifier.height(8.dp))
        Surface(
            color = MaterialTheme.colorScheme.surfaceVariant,
            modifier = Modifier.fillMaxSize()
        ) {
            Text(
                ui.logText,
                fontSize = 11.sp,
                fontFamily = FontFamily.Monospace,
                modifier = Modifier.padding(8.dp).verticalScroll(rememberScrollState())
            )
        }
    }
}

@Composable
private fun WarnCard(title: String, body: String, action: String? = null, onAction: (() -> Unit)? = null) {
    Card(colors = CardDefaults.cardColors(containerColor = Color(0xFFFFF3E0))) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.Warning, null, tint = Color(0xFFE65100))
                Spacer(Modifier.width(8.dp))
                Text(title, fontWeight = FontWeight.SemiBold, color = Color(0xFF8D3B00))
            }
            Text(body, style = MaterialTheme.typography.bodySmall)
            if (action != null && onAction != null) {
                TextButton(onClick = onAction) { Text(action) }
            }
        }
    }
}

@Composable
private fun KeyValue(k: String, v: String) {
    Row {
        Text(k, style = MaterialTheme.typography.bodySmall, modifier = Modifier.width(110.dp))
        Text(v, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
    }
}

@Composable
private fun ProfileEditorDialog(
    initial: Profile?,
    onDismiss: () -> Unit,
    onSave: (Profile) -> Unit
) {
    var name by remember { mutableStateOf(initial?.name ?: "") }
    var url by remember { mutableStateOf(initial?.url ?: "https://") }
    var boot by remember { mutableStateOf(initial?.bootstrap ?: "") }
    var insecure by remember { mutableStateOf(initial?.insecure ?: false) }
    var err by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (initial == null) "添加 DoH 服务" else "编辑 DoH 服务") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = name, onValueChange = { name = it },
                    label = { Text("名称") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                OutlinedTextField(
                    value = url, onValueChange = { url = it },
                    label = { Text("DoH 地址 (https://…)") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                OutlinedTextField(
                    value = boot, onValueChange = { boot = it },
                    label = { Text("bootstrap DNS (IP:53)") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("跳过上游证书校验", style = MaterialTheme.typography.bodyMedium)
                        Text(
                            "DoH 用 IP 直连时必开：证书只签了域名、没有 IP SAN，否则会 x509 报错",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                    Switch(checked = insecure, onCheckedChange = { insecure = it })
                }
                if (err.isNotBlank()) {
                    Text(err, color = Color(0xFFB00020), style = MaterialTheme.typography.bodySmall)
                }
                Text(
                    "https://…/dns-query = DoH（加密）｜tls://host:853 = DoT｜ip:53 = 明文。\n" +
                        "若 DoH 域名被 SNI 阻断（如 NextDNS/AdGuard），可改用其 IP 直连：\n" +
                        "https://37.252.249.233/你的ID，并打开下面的「跳过证书校验」。",
                    style = MaterialTheme.typography.bodySmall
                )
            }
        },
        confirmButton = {
            TextButton(onClick = {
                err = when {
                    name.isBlank() -> "名称不能为空"
                    !isValidUpstream(url) ->
                        "填 https://…/dns-query、tls://host:853，或明文 ip:53"
                    url.trim().startsWith("https://") && (boot.isBlank() || !boot.contains(':')) ->
                        "DoH 需要 bootstrap（IP:端口）"
                    else -> ""
                }
                if (err.isBlank()) {
                    val id = initial?.id ?: "u" + System.currentTimeMillis().toString().takeLast(8)
                    onSave(Profile(id, name.trim(), url.trim(), boot.trim(), insecure))
                }
            }) { Text("保存") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } }
    )
}

private fun isValidUpstream(u: String): Boolean {
    val s = u.trim()
    return when {
        s.startsWith("https://") -> s.length > 15
        s.startsWith("tls://") -> s.length > 9 && s.contains(':')
        else -> Regex("^\\d{1,3}(\\.\\d{1,3}){3}:\\d{1,5}$").matches(s)
    }
}

private fun statusText(s: String): String = when (s) {
    "running" -> "运行中 · 系统 DNS 已走 DoH"
    "disabled" -> "已关闭 · 使用系统默认 DNS"
    "waiting" -> "等待网络就绪"
    "error" -> "异常 · 已回退系统 DNS"
    "stopped" -> "守护进程已停止"
    else -> "未知状态"
}

private fun statusColor(s: String): Color = when (s) {
    "running" -> Color(0xFF2E7D32)
    "waiting" -> Color(0xFFF9A825)
    "error" -> Color(0xFFC62828)
    else -> Color(0xFF757575)
}
