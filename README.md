# DoH Gateway —— APatch 系统级 DoH 转发模块（Android 15）

> ## ⚠️ 免责声明
>
> - 本项目在**内核 netfilter 层接管设备全部 DNS 流量**，必须 root（APatch / KernelSU），仅供**自有设备**调试与自用。
> - 配置错误可能导致设备无法解析域名。代码已做 fail-open 兜底（代理不可用即摘规则、连续崩溃熔断），
>   但**不保证覆盖所有 ROM / 内核组合**，请在能随时恢复的环境下使用（保底方案：APatch 里禁用模块 + 重启）。
> - 请遵守所在地区法律法规，不得用于规避监管、劫持他人流量等用途。作者不对任何滥用或由此产生的损失负责。
> - License: MIT（见 LICENSE）。运行时下载的 dnsproxy 为 GPL-3.0 独立进程，不在本仓库内分发。

把系统里所有走 53 端口的 DNS 查询透明重定向到本机 dnsproxy，由 dnsproxy 统一用用户配置的 **DoH（RFC 8484）** 上游解析；配套可视化 App 负责增删改切换 DoH 服务、查看状态与异常。

> 目标设备：Android 12–15（主验 Android 15 / APatch），arm64 为主，x86_64 可选。

---

## 1. 交付物与实现范围

| # | 交付物 | 路径 | 状态 |
|---|--------|------|------|
| 1 | 模块骨架（module.prop / customize / post-fs-data / service / uninstall） | `module/` | 已完成 |
| 2 | 规则与控制库（iptables + nftables 双后端、DNAT 接管、DoT 阻断、熔断） | `module/bin/dohlib.sh` | 已完成 |
| 3 | 守护循环（单实例、健康看门狗、fail-open） | `module/bin/worker.sh` | 已完成 |
| 4 | CLI（App 唯一入口） | `module/bin/dohctl` | 已完成 |
| 5 | 可视化 App（Kotlin + Compose，4 个页签） | `app/` | 已完成（源码） |
| 6 | 构建/打包脚本（拉 dnsproxy 二进制 + 打 zip） | `tools/` | 已完成 |
| 7 | 默认配置 / 验收标准 | `module/config/`、本文档 §11 | 已完成 |

### 明确支持（范围内）

- 全系统（所有 uid、含 netd 解析器）**UDP/TCP 53** 查询 → 本地 dnsproxy → 用户配置的 DoH 上游
- IPv4 + IPv6 双栈接管（内核缺 `IP6_NF_NAT` 时自动降级为仅 IPv4，不影响可用性）
- DoT（853）可选阻断，防止系统「私人 DNS 严格模式」或 App 走 DoT 绕过本模块
- App 增/删/改/切换 DoH 服务；总开关；实时状态；异常原因；一键诊断；日志
- 模块安装即装 App，模块卸载即卸 App；卸载时先摘规则再停进程，DNS 立刻回落系统默认
- 启动失败/连续崩溃自动回退（fail-open），绝不出现"规则挂着但代理已死"的黑洞态

### 明确不支持（范围外，避免误判）

| 场景 | 说明 |
|------|------|
| App 内建 DoH/DoQ/DoH3（Chrome、Firefox 等走 443） | 端口不可区分，无法在不破坏 HTTPS 的前提下拦截 |
| 系统「私人 DNS 严格模式」（DoT 853） | 默认阻断 853 使其回落；但若 DoT 与 DoH 端点同一套证书策略的特殊 ROM 可能仍失败 → 见 §8 回退 |
| 纯 IPv6 / DNS64-NAT64 网络中的 AAAA 合成 | dnsproxy 不含 DNS64，仅双栈网络可用 |
| 每应用差异化 DNS（bypass list） | 当前为全局接管，无 uid 白名单（预留字段） |
| DoH 上游的 ECS/EDNS 定制 | 未暴露 UI，dnsproxy 默认行为 |

---

## 2. 目录结构

```
doh-gateway/
├── module/                          # 打进 zip 的部分（zip 根 = module/ 内容）
│   ├── module.prop                  # id=doh_gateway, version=v1.0.0
│   ├── customize.sh                 # 安装：架构校验→停旧实例→建配置→装 App
│   ├── post-fs-data.sh              # 早期：建目录、补默认配置、清残留 pid
│   ├── service.sh                   # late_start：setsid 拉起 worker.sh（不阻塞开机）
│   ├── uninstall.sh                 # 卸载：摘规则→停进程→卸 App→清数据
│   ├── bin/
│   │   ├── dnsproxy                 # 静态二进制（tools/fetch-dnsproxy.sh 下载）
│   │   ├── dohlib.sh                # 规则/进程/状态公共库
│   │   ├── worker.sh                # 守护循环 + 看门狗 + 熔断
│   │   └── dohctl                   # status/start/stop/reload/rules/log/verify/diag
│   ├── config/
│   │   ├── default-config.json      # App 侧真源（首次安装落地到 /data）
│   │   └── default-runtime.env      # Shell 侧读取的派生运行参数
│   └── app/DoHManager.apk           # 构建产物（build.sh 写入）
├── app/                             # 独立 Gradle 工程（Compose）
│   ├── settings.gradle.kts / build.gradle.kts / gradle.properties
│   └── app/src/main/java/com/doh/gateway/{MainActivity,Model,RootShell,DnsProbe}.kt
├── tools/
│   ├── fetch-dnsproxy.sh            # 从 AdGuard 官方 release 拉对应架构静态二进制
│   └── build.sh                     # APK → module/app → 拉二进制 → 打 zip
└── README.md
```

运行时数据目录（与模块目录分离，**模块升级不丢配置**）：

```
/data/adb/doh_gateway/
├── config.json          # 真源：profiles[]、activeId、enabled、blockDot、fallback…
├── runtime.env          # 派生：worker 直接 source 的 KEY=VALUE
├── state.json           # 运行态：status/pid/rules/restarts/message（App 只读）
├── dnsproxy.pid / worker.pid
├── .crashes             # 近 5 分钟崩溃时间戳（熔断用）
└── log/doh.log          # 500KB 自动滚动
```

---

## 3. 工作原理

```
App / 系统解析器(netd) / 任意进程
        │  UDP|TCP  dport=53
        ▼
[nat OUTPUT: DOH_DNS]  ── DNAT ──►  127.0.0.1:1053 / [::1]:1053
        │                                  │
        │                       ┌──────────▼──────────┐
        │                       │  dnsproxy (root)    │
        │                       │  UDP+TCP listener   │
        │                       └──────────┬──────────┘
        │                                  │ HTTPS POST /dns-query (application/dns-message)
        │                                  ▼
        │                       用户配置的 DoH 服务
        └── conntrack 自动反 NAT：回包源地址仍是原 DNS 服务器 → 解析器/App 无感知
```

**关键设计取舍**

1. **用 DNAT 而不是 REDIRECT**：Android 解析器（libnetd_resolv）用的是 `connect()` 过的 UDP socket，会校验回包源地址。REDIRECT 会把回包源改成 127.0.0.1 而被丢弃；DNAT 依赖 conntrack 自动反向改写，回包仍呈现为原服务器地址，因此 App 和 netd 完全无感。
2. **代理只监听 loopback**：`-l 127.0.0.1,::1`，不对外暴露端口，不引入局域网 DNS 放大风险。
3. **不做 uid 豁免**：不依赖"netd 是哪个 uid"，也不需要 `--uid-owner` 判断；唯一需要的豁免是 **bootstrap DNS 服务器 IP**（见下）。
4. **防自环**：dnsproxy 解析 DoH 域名本身需要 bootstrap 明文 DNS（`--bootstrap 223.5.5.5:53`）。这些包的 dport 也是 53，会被自己的规则抓回去 → 死循环。因此规则里对 `BYPASS_IPS`（由 bootstrap 自动派生）在 53 上 RETURN；dnsproxy 的 DoH 流量走 443，天然不被抓。
5. **规则可热重入**：`dohctl`/worker 每次都「-F 清链 → 重建 → -C 判存在再挂 jump」，幂等，可与其它模块共存，也能被看门狗周期修复。

---

## 4. 安装 / 卸载联动

### 安装（`customize.sh`）

1. 校验架构，确认 `bin/dnsproxy` 存在
2. 停旧 worker/dnsproxy（**不调用 `dohctl stop`**，避免升级时把用户开关重置）
3. `mkdir -p /data/adb/doh_gateway`；`config.json`/`runtime.env` **不存在才写默认值**（升级保留）
4. `set_perm` 修脚本权限
5. **自动装 App**：`cp module/app/DoHManager.apk /data/local/tmp/` → `pm install -r -d -g`，失败再退 `pm install -r -d`；仍失败则打印手动安装路径
6. 重启后 `service.sh` 拉起 worker，worker 读 `ENABLED` 决定是否接管（**默认关闭**，避免首启就在不可用上游上把 DNS 打死）

### 卸载（`uninstall.sh`）

顺序固定，保证"卸载瞬间 DNS 就回来"：

1. `iptables -D/-F/-X DOH_DNS`、`DOH_DOT`（ip6 同理）；有 nft 则删三个表 → **DNS 立即回落系统默认**
2. kill worker → kill dnsproxy → `pgrep -f "dnsproxy -l"` 兜底
3. `pm uninstall --user 0 com.doh.gateway`（失败退全量卸载）→ App 消失
4. `rm -rf /data/adb/doh_gateway`（`KEEP_CONFIG=1` 可保留）
5. 模块目录随之被 APatch 删除，重启后系统扫描不再有该 APK，状态彻底干净

---

## 5. 配置持久化

- **真源**：`/data/adb/doh_gateway/config.json`（App 用 `org.json` 读写，root shell + base64 原子写：`> tmp && chmod 600 && mv -f`）
- **派生**：同一份配置生成 `runtime.env`（纯 `KEY=VALUE`），Shell 侧只 `. runtime.env`，不做 JSON 解析 —— 避免 Android 无 `jq` 的脆弱性
- **写入流程**：App 保存 → 写 config.json → 写 runtime.env → `dohctl reload`（停代理 → 起代理 → 重挂规则）→ 刷新 state.json
- **升级行为**：模块目录整体替换，`/data/adb/doh_gateway` 不受影响；`customize.sh` 只在文件缺失时写默认值
- **权限**：目录 700、配置文件 600、属主 root；App 无直接读权限，全部经 `su` 代理，避免沙箱越权

---

## 6. 接管范围与生效时机

| 阶段 | 动作 | 说明 |
|------|------|------|
| `post-fs-data.sh` | 建目录、补默认配置、清残留 pid | 网络未就绪，**不碰 netfilter** |
| `service.sh`（late_start） | `setsid worker.sh`，立即退出 | 不阻塞开机流程 |
| worker 启动 | 读 `runtime.env`；`ENABLED=1` 才继续 | 代理先起，**再**挂规则 |
| 网络就绪判定 | `ip -4/-6 route` 有 default | 未就绪时状态 `waiting`，不挂规则（避免开机前 30s DNS 黑洞） |
| 运行期 | 每 10s：查进程 → 查规则 → 缺则重建 | 抗其它模块/netd 刷规则 |
| 网络切换（Wi-Fi↔流量↔VPN） | 无需重做：nat OUTPUT 规则与出口接口无关 | VPN 场景下 tun 发出的 53 包同样被抓 |
| 用户关开关 | `dohctl stop`：立即摘规则 + 停代理 | 不用重启，DNS 秒回系统默认 |

**接管对象**：所有 uid 的 UDP/TCP 53 出站包（含 netd 解析器、App 自带 `getaddrinfo`、热点下游经本机 dnsmasq 转发的查询）。
**不接管**：443（DoH/DoQ/DoH3）、853（除被 REJECT 阻断外不转发）、以及 `BYPASS_IPS` 上发给 bootstrap 的 53。

---

## 7. App 界面与交互（4 页签）

| 页签 | 内容 |
|------|------|
| **状态** | 状态灯 + 文案（运行中/已关闭/等待网络/异常已回退/未知）、总开关 Switch、当前服务名/URL、监听地址、接管后端（iptables/nft）、规则是否挂载、异常原因、近 5 分钟重启次数；「私人 DNS 未关闭」黄色告警卡 + 一键关闭按钮；高级设置（阻断 DoT、允许明文回退）；重载配置 / 刷新日志 |
| **服务** | 卡片列表（名称、URL、bootstrap），RadioButton 单击即切换并热重载；每项可编辑/删除；FAB 新增；删除时若为当前项自动切到第一个，且禁止删空 |
| **诊断** | 一键跑 7 项：root 授权 / 模块安装 / 守护进程与规则 / 直连 DoH 上游 / 本地代理 1053 / 系统解析链路 / 私人 DNS 状态；每项带红绿结论与耗时 |
| **日志** | `doh.log` 尾部 200 行，等宽字体，可刷新 |

交互细节：所有按钮在 `installed==false` 或 `rootOk==false` 时禁用并给出黄色告警说明；编辑对话框校验「URL 必须 `https://` 开头」「bootstrap 必须含 `:`」；所有写操作走 `su` 并回显失败原因（不静默）。

---

## 8. 权限需求

| 主体 | 需求 | 说明 |
|------|------|------|
| 模块脚本 | APatch/KernelSU root shell | 修改 netfilter、起进程、`pm` 装卸载 |
| dnsproxy | root 运行（`u:r:su:s0`） | 绑定 1053（非特权端口，root 下无 SELinux 阻碍）；实际端口可改 |
| App | INTERNET（诊断 DoH）、ACCESS_NETWORK_STATE | 无需系统签名、无需 priv-app、无需 MANAGE_EXTERNAL_STORAGE |
| App→模块 | `su -c` 调用 `/data/adb/modules/doh_gateway/bin/dohctl` | root 授权由 APatch 弹窗授予 |

若某些 ROM 在 enforcing 下出现 `avc: denied { bind }`，放一个 `module/sepolicy.rule`（KernelSU/APatch 支持的 magisk 格式）：
```
allow su netd_socket:tcp_socket { bind listen accept read write };
allow su node:{ tcp_socket udp_socket } { create bind listen read write ioctl };
```
（多数设备不需要；本模块默认未附带，避免误伤。）

---

## 9. 兼容性约束

- **APatch 内核需具备**：netfilter + `nat` 表（`CONFIG_NF_NAT`、`CONFIG_NETFILTER_XT_TARGET_DNAT`）；IPv6 接管额外需 `CONFIG_IP6_NF_NAT`（缺失则自动仅 IPv4）
- `/system/bin/iptables` 不可用的 ROM 自动切 `nft`（需系统内存在 `nft` 二进制）；两者皆无 → 状态 `error` + 说明，不装死设备
- 只支持 53 转发；DoH 上游必须是 HTTPS（RFC 8484），不支持 `http://`、不支持 DoT 上游（`tls://` 未暴露到 UI）
- App 侧：minSdk 26 / targetSdk 35；Compose + AGP 8.7 + Kotlin 2.0，需要 JDK 17 与 SDK 35
- MIUI/HyperOS、ColorOS 等可能周期性刷新 netfilter → 由 10s 看门狗自动重挂（已在设计内）
- 与 AdAway（VPN 模式）、其它 iptables 模块共存：本模块链名独立（`DOH_DNS`/`DOH_DOT`），jump 用 `-C` 判重，冲突时仅影响规则顺序，不破坏对方

---

## 10. 失败回退策略（分级）

| 级别 | 触发 | 行为 | 用户可见 |
|------|------|------|----------|
| L0 配置无效 | URL 非 https / bootstrap 为空 | App 侧拦截，不落盘 | 对话框红字 |
| L1 启动即失败 | 二进制缺失/不可执行、端口占用 | **不挂规则**，保持系统 DNS；连续 5 次 → 熔断 60s | 状态「异常·已回退系统 DNS」+ 原因 |
| L2 运行中崩溃 | 进程消失 | **先摘规则**（fail-open）再重启，退避 5s | 状态短暂 `error`，日志留痕 |
| L3 连续崩溃 | 5 分钟内 ≥5 次 | 摘规则 + 熔断 60s + 清计数（避免无限重启烧电） | 状态 `error`，`restarts` 计数 |
| L4 上游不可达 | DoH 全部超时 | 默认返回 SERVFAIL（fail-closed，符合"统一走 DoH"语义）；打开「允许明文回退」则回退 `--fallback` 明文 DNS | 诊断里"直连 DoH"红项 |
| L5 网络未就绪 | 无默认路由 | 不挂规则，状态 `waiting` | 状态卡提示 |
| L6 卸载 | 用户移除模块 | 摘规则 → 杀进程 → 卸 App → 清数据 | DNS 立即恢复 |

设计原则：**任何时刻宁可不接管，也不能让 DNS 全断**。所以「挂规则」永远在「代理已存活」之后，「摘规则」永远在「发现代理已死」的第一步。

---

## 11. 构建步骤

> Windows 无 Android Studio 时的手装 SDK 流程（含腾讯/清华镜像替代被墙的 dl.google.com、
> JDK 版本坑、licenses 文件）见 **`docs/SETUP-WINDOWS.md`**。

```bash
# 1) 需要：JDK 17、Android SDK（platform 35 + build-tools）、Gradle 8.9+（或 Android Studio 同步一次生成 wrapper）
# 2) 指定 SDK 位置（二选一）
export ANDROID_HOME=/path/to/Android/Sdk
# 或：echo "sdk.dir=/path/to/Android/Sdk" > app/local.properties

# 3) 一键构建（默认 arm64）
bash tools/build.sh arm64
# 产物：out/DoH-Gateway-v1.0.0-arm64.zip

# 4) 安装
#    APatch → 模块 → 从本地安装 → 选 zip → 重启
#    （模块会自动装 App；若被 ROM 拦住，手动装 module/app/DoHManager.apk）
# 5) 首次使用
#    App →「状态」→ 打开总开关 → 允许 root → 诊断全绿即生效
```

x86_64 设备（模拟器/WSA 类）用 `bash tools/build.sh x86_64`。二进制不可跨架构混用。

---

## 12. 验收标准

### 12.1 安装/卸载联动

| 项 | 操作 | 期望 |
|---|---|---|
| A1 | APatch 安装 zip 并重启 | 桌面出现「DoH 网关」；`su -c 'pm list packages \| grep com.doh.gateway'` 有输出 |
| A2 | 打开 App | 状态页无红色"未检测到模块"；能读到默认 4 条 DoH 配置 |
| A3 | APatch 移除模块 | App 图标消失；`pm list packages` 无 `com.doh.gateway`；`/data/adb/doh_gateway` 不存在 |
| A4 | 升级（重装同 id 新版本） | 自定义的 DoH 配置与开关状态**保留** |

### 12.2 接管有效性

| 项 | 操作 | 期望 |
|---|---|---|
| B1 | App 开启总开关，等 15s | `su -c 'iptables -t nat -S OUTPUT'` 含 `-j DOH_DNS`；`su -c 'pidof dnsproxy'` 非空 |
| B2 | App 诊断 | "本地代理 127.0.0.1:1053" = NOERROR；"直连 DoH 上游" = NOERROR；"系统解析链路" 拿到地址 |
| B3 | **负向验证（关键）** | 临时把某个配置的 URL 改成 `https://127.0.0.1:9/dns-query`（不可达）并重载 → 全系统 DNS 应失败（App 内网页/浏览器打不开域名、`ping baidu.com` 解析失败）；改回后立即恢复。**能 FAIL 才证明真正接管了**（若改了没影响，说明规则没生效，可能是走了 DoT/私人 DNS） |
| B4 | 抓包对照 | 开飞行模式关掉后，`tcpdump -i any port 53`（设备侧）应只见 127.0.0.1←→1053 的本地流量，**不应**再出现发往运营商 DNS 的公网 53 包 |
| B5 | 切换网络 Wi-Fi→5G | 解析持续可用；规则仍在（`-C` 通过） |
| B6 | 开 VPN 后解析 | 仍可用（DNS 在 OUTPUT 阶段已被本地接管） |

### 12.3 回退与自愈

| 项 | 操作 | 期望 |
|---|---|---|
| C1 | `su -c 'kill -9 $(cat /data/adb/doh_gateway/dnsproxy.pid)'` | ≤15s 内新 pid 出现；期间 DNS 不黑洞（规则被先摘后挂） |
| C2 | 反复触发 C1 六次 | 状态变 `error`，规则被摘除，DNS 回系统默认；日志有"触发熔断" |
| C3 | 关总开关 | 规则链消失、进程退出、`dig`/浏览器解析走运营商；无需重启 |
| C4 | 删除 `bin/dnsproxy` 后重载 | 状态 `error` 且**不挂规则**，设备仍可上网 |

### 12.4 UI

| 项 | 期望 |
|---|---|
| D1 增/改/删 | 保存后 3s 内生效（`dohctl reload`），列表即时更新 |
| D2 切换 | 单选即切换，状态页"DoH 地址"同步 |
| D3 非法输入 | `http://…` 或空 bootstrap 被拦，红字提示 |
| D4 异常提示 | 断网/上游错误时状态页出现红字 reason，且"诊断"能定位到具体红项 |
| D5 日志页 | 显示最近日志，可刷新，无崩溃 |

### 12.5 性能与稳定性

- 常驻内存增量：dnsproxy ≈ 15–25MB，worker shell ≈ 1–2MB
- 解析延迟：首查增加 ≈ DoH RTT − 原 UDP RTT，命中缓存后 ≈ 本地回环（<1ms）
- 24h 挂机：无泄漏（`restarts=0`），开关与网络切换各 10 次后仍 B2 全绿
- 待机/Doze：root 域进程不受应用待机限制，唤醒后解析正常

---

## 13. 真机实测记录（Android 15 / arm64，2026-12-10）

首次装机验证时连续踩到 4 个坑，均已修复并写进代码：

| # | 现象 | 根因 | 修复 |
|---|---|---|---|
| 1 | `dnsproxy` 起来秒退，log 报 `invalid value "5" for flag -timeout` | dnsproxy v0.87.1 的 `--timeout` 是 **Go duration**，裸数字不合法 | `start_proxy` 自动补单位（`5`→`5s`）；`-l/-u/-b/-f` 改为重复 flag 展开 |
| 2 | 状态永久停在「等待网络就绪」，规则不挂 | Android 的 default 路由在 **per-network 表**（`table 1027`），`ip route`（main 表）看不到 | `net_ready` 改用 `ip route show table all` + 非回环 IPv4 兜底 |
| 3 | 规则命中了 8 个包，但 proxy 收不到 | DNAT 到 `127.0.0.1` 时源地址不是回环，被内核丢弃 | `enable_route_localnet()` 在 apply 前写 `net.ipv4.conf.{all,lo}/route_localnet=1` |
| 4 | 上游永远 `SERVFAIL`；换 bootstrap 后报 `x509: certificate signed by unknown authority` | **两件事**：① 用户配的 `1.12.12.12:53` 被线路拦（ICMP 通、UDP53 不通）② Go 静态二进制在 Android 上找不到系统 CA（无 `/etc/ssl/certs`） | ① bootstrap 自动追加网关 DNS 兜底 ② 内置 `bin/cacert.pem` + `SSL_CERT_FILE` |

**附带修掉的诊断盲区**：原来 `start_proxy` 启动成功后 `rm` 掉临时输出文件，进程 stdout 仍指向被删 inode → 运行期日志全丢（这正是第 4 个坑排查耗时最久的原因）。现在 dnsproxy 输出**直接追加主日志**，参数错误用"启动前日志行数偏移"识别。

验收实测结果：

```
state.json  {"status":"running","rules":1,"backend":"iptables","restarts":0}
DNAT 计数   5 packets / 317 bytes（持续增长）
正向        www.taobao.com → 116.169.166.68 (22.7ms)
负向        上游改 https://127.0.0.1:9 → ping unknown host ✓（证明真接管）
```

仍需你在设备上确认的：重启后能否自动 running、kill -9 自愈、开关关闭后恢复系统 DNS。

## 14. 风险与未在本机验证的部分

| 项 | 说明 |
|---|---|
| 已构建、未真机验证 | 2026-12-10 在本机（JDK 17 + 手装 SDK 35 + Gradle 8.9）构建成功：`out/DoH-Gateway-v1.0.0-arm64.zip`（13MB，内含 9.5MB APK + 11.5MB arm64 dnsproxy），APK 为 Android Debug 证书签名可直接安装。B1–B6、C1–C4 仍需在目标 Android 15 设备实测 |
| dnsproxy 参数 | 依赖 AdGuard dnsproxy v0.87.1 的 `-l/-p/-u/--bootstrap/-f/--cache` 语义，如上游改参需同步 `dohlib.sh::start_proxy` |
| GitHub 资产下载 | `objects.githubusercontent.com` 在部分网络下 TLS 被阻断，`tools/fetch-dnsproxy.sh` 已内置 `ghproxy.net` / `gh-proxy.com` / `ghfast.top` 三个加速源自动降级 |
| `pm install` 权限 | 极少数 ROM 禁止 root shell 调 `pm`，已做双重降级 + 手动安装提示 |
| 私人 DNS 自动关闭 | `settings put global private_dns_mode off` 在部分 ROM 被 SELinux 拒绝，App 会提示手动关闭 |
| DoT 阻断副作用 | 若用户确有依赖 DoT 的 App，可关掉"阻断 DoT"，但此时私人 DNS 严格模式将绕过本模块 |
