#!/system/bin/sh
# DoH Gateway 公共函数库
# 被 service.sh / bin/worker.sh / bin/dohctl 引用（. 方式加载）

DATA_DIR=/data/adb/doh_gateway
LOG_DIR="$DATA_DIR/log"
LOG_FILE="$LOG_DIR/doh.log"
STATE_FILE="$DATA_DIR/state.json"
RUNTIME="$DATA_DIR/runtime.env"
PIDFILE="$DATA_DIR/dnsproxy.pid"
CRASHFILE="$DATA_DIR/.crashes"
RESTART_REQ="$DATA_DIR/.restart_request"
WORKER_PID="$DATA_DIR/worker.pid"

DOH_CHAIN=DOH_DNS
DOT_CHAIN=DOH_DOT
NFT4=doh_gateway
NFT6=doh_gateway6
NFTF=doh_gateway_filter

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ap/bin:/data/adb/ksu/bin:$PATH"
export PATH

# ---- 运行时配置默认值（会被 runtime.env 覆盖）----
ENABLED=0
PROFILE_ID=""
PROFILE_NAME=""
UPSTREAM=""
BOOTSTRAP="223.5.5.5:53"
BYPASS_IPS=""
LISTEN_ADDR="127.0.0.1,::1"
LISTEN_PORT=1053
BLOCK_DOT=1
ALLOW_PLAIN_FALLBACK=0
FALLBACK_UPSTREAM="223.5.5.5:53"
TIMEOUT=5
CACHE_SIZE=4194304
BACKEND=""

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE" 2>/dev/null
}

ensure_dirs() {
    mkdir -p "$LOG_DIR" 2>/dev/null
}

rotate_log() {
    local s
    [ -f "$LOG_FILE" ] || return 0
    s=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
    if [ "${s:-0}" -gt 524288 ]; then mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null; fi
    return 0
}

derive_bypass() {
    local e ip list=""
    for e in $(printf '%s' "$BOOTSTRAP" | tr ',' ' '); do
        [ -n "$e" ] || continue
        ip=${e%:*}
        [ "$ip" = "$e" ] && ip=$e
        case "$ip" in
            \[*\]) ip=${ip#\[}; ip=${ip%\]} ;;
        esac
        list="$list $ip"
    done
    BYPASS_IPS=$list
}

# 当前默认网关。注意 Android 的 default 路由在 per-network 表（如 table 1027），
# main 表里看不到，必须用 `ip route show table all`。
gateway_ip() {
    local gw
    gw=$(ip route show table all 2>/dev/null | awk '/^default/ && / via / {print $3; exit}')
    [ -n "$gw" ] || gw=$(ip route show table all 2>/dev/null | awk '/default/ && /via/ {print $3; exit}')
    [ -n "$gw" ] || gw=$(ip route 2>/dev/null | awk '/default/ && /via/ {print $3; exit}')
    printf '%s' "$gw"
}

# 把网关 DNS 作为最后一路 bootstrap（任何网络下都可达），并同步进规则豁免，
# 避免用户填的公共 DNS 被运营商拦截时整个 DoH 起不来。
append_gateway_bootstrap() {
    local gw
    gw=$(gateway_ip)
    [ -n "$gw" ] || return 0
    case " $BYPASS_IPS " in
        *" $gw "*) ;;
        *) BYPASS_IPS="$BYPASS_IPS $gw" ;;
    esac
    case ",$BOOTSTRAP," in
        *",$gw:53,"*) ;;
        *) BOOTSTRAP="$BOOTSTRAP,$gw:53" ;;
    esac
    return 0
}

# 明文 / DoT 上游（如 NextDNS 的 45.90.28.x:53）本身也要绕过重定向，
# 否则自己的上游查询会被 DOH_DNS 抓回本地，形成死循环
add_upstream_bypass() {
    local u ip
    [ -n "$UPSTREAM" ] || return 0
    for u in $(printf '%s' "$UPSTREAM" | tr ',' ' '); do
        case "$u" in
            https://*|http://*|quic://*|h3://*) continue ;;
        esac
        u=${u#tls://}
        case "$u" in
            \[*\]:*) ip=${u#\[}; ip=${ip%%\]*} ;;
            *:*) ip=${u%%:*} ;;
            *) ip=$u ;;
        esac
        [ -n "$ip" ] || continue
        case " $BYPASS_IPS " in
            *" $ip "*) ;;
            *) BYPASS_IPS="$BYPASS_IPS $ip" ;;
        esac
    done
    return 0
}

load_runtime() {
    ENABLED=0
    [ -f "$RUNTIME" ] && . "$RUNTIME" 2>/dev/null
    [ -n "$UPSTREAM" ] || ENABLED=0
    [ -n "$BOOTSTRAP" ] || BOOTSTRAP="223.5.5.5:53"
    [ -n "$LISTEN_ADDR" ] || LISTEN_ADDR="127.0.0.1,::1"
    [ -n "$LISTEN_PORT" ] || LISTEN_PORT=1053
    [ -n "$TIMEOUT" ] || TIMEOUT=5
    [ -n "$CACHE_SIZE" ] || CACHE_SIZE=4194304
    [ -n "$FALLBACK_UPSTREAM" ] || FALLBACK_UPSTREAM="223.5.5.5:53"
    [ -n "$BYPASS_IPS" ] || derive_bypass
    append_gateway_bootstrap
    add_upstream_bypass
    return 0
}

# ---------- netfilter 后端探测 ----------
detect_backend() {
    if command -v iptables >/dev/null 2>&1 && iptables -t nat -L -n >/dev/null 2>&1; then
        BACKEND=iptables
        return 0
    fi
    if command -v nft >/dev/null 2>&1; then
        BACKEND=nft
        return 0
    fi
    BACKEND=none
    return 1
}

# ---------- 规则：iptables ----------
apply_iptables() {
    local ipt ipt6 ip
    ipt=$(command -v iptables)
    [ -n "$ipt" ] || return 1
    ipt6=$(command -v ip6tables)

    $ipt -t nat -N "$DOH_CHAIN" 2>/dev/null
    $ipt -t nat -F "$DOH_CHAIN" 2>/dev/null || return 1
    $ipt -t nat -A "$DOH_CHAIN" -d 127.0.0.1/32 -j RETURN
    for ip in $BYPASS_IPS; do
        case "$ip" in *:*) continue ;; esac
        $ipt -t nat -A "$DOH_CHAIN" -d "$ip" -p udp --dport 53 -j RETURN
        $ipt -t nat -A "$DOH_CHAIN" -d "$ip" -p tcp --dport 53 -j RETURN
    done
    $ipt -t nat -A "$DOH_CHAIN" -p udp --dport 53 -j DNAT --to-destination "127.0.0.1:$LISTEN_PORT"
    $ipt -t nat -A "$DOH_CHAIN" -p tcp --dport 53 -j DNAT --to-destination "127.0.0.1:$LISTEN_PORT"
    $ipt -t nat -C OUTPUT -j "$DOH_CHAIN" 2>/dev/null || $ipt -t nat -A OUTPUT -j "$DOH_CHAIN"

    # IPv6：内核未编译 IP6_NF_NAT 时静默跳过（不影响 IPv4 接管）
    if [ -n "$ipt6" ] && $ipt6 -t nat -L -n >/dev/null 2>&1; then
        $ipt6 -t nat -N "$DOH_CHAIN" 2>/dev/null
        $ipt6 -t nat -F "$DOH_CHAIN" 2>/dev/null
        $ipt6 -t nat -A "$DOH_CHAIN" -d ::1/128 -j RETURN
        for ip in $BYPASS_IPS; do
            case "$ip" in *:*) ;; *) continue ;; esac
            $ipt6 -t nat -A "$DOH_CHAIN" -d "$ip" -p udp --dport 53 -j RETURN
            $ipt6 -t nat -A "$DOH_CHAIN" -d "$ip" -p tcp --dport 53 -j RETURN
        done
        $ipt6 -t nat -A "$DOH_CHAIN" -p udp --dport 53 -j DNAT --to-destination "[::1]:$LISTEN_PORT"
        $ipt6 -t nat -A "$DOH_CHAIN" -p tcp --dport 53 -j DNAT --to-destination "[::1]:$LISTEN_PORT"
        $ipt6 -t nat -C OUTPUT -j "$DOH_CHAIN" 2>/dev/null || $ipt6 -t nat -A OUTPUT -j "$DOH_CHAIN"
    fi

    if [ "$BLOCK_DOT" = "1" ]; then
        $ipt -t filter -N "$DOT_CHAIN" 2>/dev/null
        $ipt -t filter -F "$DOT_CHAIN" 2>/dev/null
        for ip in $BYPASS_IPS; do
            case "$ip" in *:*) ;; *) $ipt -t filter -A "$DOT_CHAIN" -d "$ip" -p tcp --dport 853 -j RETURN ;; esac
        done
        $ipt -t filter -A "$DOT_CHAIN" -p tcp --dport 853 -j REJECT --reject-with tcp-reset
        $ipt -t filter -C OUTPUT -j "$DOT_CHAIN" 2>/dev/null || $ipt -t filter -A OUTPUT -j "$DOT_CHAIN"
        if [ -n "$ipt6" ]; then
            $ipt6 -t filter -N "$DOT_CHAIN" 2>/dev/null
            $ipt6 -t filter -F "$DOT_CHAIN" 2>/dev/null
            $ipt6 -t filter -A "$DOT_CHAIN" -p tcp --dport 853 -j REJECT --reject-with tcp-reset
            $ipt6 -t filter -C OUTPUT -j "$DOT_CHAIN" 2>/dev/null || $ipt6 -t filter -A OUTPUT -j "$DOT_CHAIN"
        fi
    else
        clean_dot_iptables
    fi
    return 0
}

clean_dot_iptables() {
    local b
    for b in "$(command -v iptables)" "$(command -v ip6tables)"; do
        [ -n "$b" ] || continue
        while $b -t filter -C OUTPUT -j "$DOT_CHAIN" 2>/dev/null; do
            $b -t filter -D OUTPUT -j "$DOT_CHAIN" 2>/dev/null || break
        done
        $b -t filter -F "$DOT_CHAIN" 2>/dev/null
    done
}

remove_iptables() {
    local b
    for b in "$(command -v iptables)" "$(command -v ip6tables)"; do
        [ -n "$b" ] || continue
        while $b -t nat -C OUTPUT -j "$DOH_CHAIN" 2>/dev/null; do
            $b -t nat -D OUTPUT -j "$DOH_CHAIN" 2>/dev/null || break
        done
        $b -t nat -F "$DOH_CHAIN" 2>/dev/null
        $b -t nat -X "$DOH_CHAIN" 2>/dev/null
        while $b -t filter -C OUTPUT -j "$DOT_CHAIN" 2>/dev/null; do
            $b -t filter -D OUTPUT -j "$DOT_CHAIN" 2>/dev/null || break
        done
        $b -t filter -F "$DOT_CHAIN" 2>/dev/null
        $b -t filter -X "$DOT_CHAIN" 2>/dev/null
    done
    return 0
}

rules_present_iptables() {
    iptables -t nat -C OUTPUT -j "$DOH_CHAIN" >/dev/null 2>&1
}

# ---------- 规则：nftables（iptables 不可用时的后备）----------
apply_nft() {
    local f="$DATA_DIR/nft.rules" ip
    {
        echo "table ip $NFT4 {"
        echo "  chain out {"
        echo "    type nat hook output priority -100; policy accept;"
        echo "    ip daddr 127.0.0.1 return"
        for ip in $BYPASS_IPS; do
            case "$ip" in *:*) continue ;; esac
            echo "    ip daddr $ip udp dport 53 return"
            echo "    ip daddr $ip tcp dport 53 return"
        done
        echo "    udp dport 53 dnat to 127.0.0.1:$LISTEN_PORT"
        echo "    tcp dport 53 dnat to 127.0.0.1:$LISTEN_PORT"
        echo "  }"
        echo "}"
        echo "table ip6 $NFT6 {"
        echo "  chain out {"
        echo "    type nat hook output priority -100; policy accept;"
        echo "    ip6 daddr ::1 return"
        for ip in $BYPASS_IPS; do
            case "$ip" in *:*) ;; *) continue ;; esac
            echo "    ip6 daddr $ip udp dport 53 return"
            echo "    ip6 daddr $ip tcp dport 53 return"
        done
        echo "    udp dport 53 dnat to [::1]:$LISTEN_PORT"
        echo "    tcp dport 53 dnat to [::1]:$LISTEN_PORT"
        echo "  }"
        echo "}"
        if [ "$BLOCK_DOT" = "1" ]; then
            echo "table inet $NFTF {"
            echo "  chain out {"
            echo "    type filter hook output priority 0; policy accept;"
            echo "    tcp dport 853 reject with tcp reset"
            echo "  }"
            echo "}"
        fi
    } >"$f"

    nft delete table ip "$NFT4" 2>/dev/null
    nft delete table ip6 "$NFT6" 2>/dev/null
    nft delete table inet "$NFTF" 2>/dev/null
    nft -f "$f" >/dev/null 2>&1 || { log "nft -f 失败"; return 1; }
    return 0
}

remove_nft() {
    nft delete table ip "$NFT4" 2>/dev/null
    nft delete table ip6 "$NFT6" 2>/dev/null
    nft delete table inet "$NFTF" 2>/dev/null
    return 0
}

# ---------- 统一入口 ----------
apply_rules() {
    load_runtime
    detect_backend || { log "无可用 netfilter 后端"; return 1; }
    enable_route_localnet
    case "$BACKEND" in
        iptables) apply_iptables ;;
        nft) apply_nft ;;
        *) return 1 ;;
    esac
    local rc=$?
    if [ $rc -eq 0 ]; then log "规则已应用（$BACKEND, port=$LISTEN_PORT, dot_block=$BLOCK_DOT）"; fi
    return $rc
}

remove_rules() {
    detect_backend >/dev/null 2>&1
    case "$BACKEND" in
        iptables) remove_iptables ;;
        nft) remove_nft ;;
    esac
    return 0
}

rules_present() {
    detect_backend >/dev/null 2>&1 || return 1
    case "$BACKEND" in
        iptables) rules_present_iptables ;;
        nft) nft list table ip "$NFT4" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

# ---------- dnsproxy 进程管理 ----------
proxy_alive() {
    local pid
    [ -f "$PIDFILE" ] || return 1
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null
}

proxy_listening() {
    local h
    h=$(printf '%04X' "$LISTEN_PORT" 2>/dev/null)
    [ -n "$h" ] || return 1
    grep -qi ":$h " /proc/net/udp 2>/dev/null || grep -qi ":$h " /proc/net/tcp 2>/dev/null
}

start_proxy() {
    local bin="$1" args a b u f tdur ca before
    PROXY_PARAM_ERR=0
    load_runtime
    proxy_alive && return 0
    [ -n "$bin" ] && [ -x "$bin" ] || { log "dnsproxy 二进制缺失或不可执行: $bin"; return 1; }

    # v0.87.1 实测：--timeout 是 Go duration（必须带单位，纯 "5" 会被拒）
    case "$TIMEOUT" in
        *s|*m|*h) tdur="$TIMEOUT" ;;
        *) tdur="${TIMEOUT}s" ;;
    esac

    # -l/-u/-b/-f 在 v0.87.1 是「可重复指定」的 flag，逐个展开，不用逗号串
    args=""
    for a in $(printf '%s' "$LISTEN_ADDR" | tr ',' ' '); do
        [ -n "$a" ] && args="$args -l $a"
    done
    args="$args -p $LISTEN_PORT"
    for u in $(printf '%s' "$UPSTREAM" | tr ',' ' '); do
        [ -n "$u" ] && args="$args -u $u"
    done
    for b in $(printf '%s' "$BOOTSTRAP" | tr ',' ' '); do
        [ -n "$b" ] && args="$args -b $b"
    done
    args="$args --timeout $tdur --cache --cache-size $CACHE_SIZE --verbose"
    # 上游用 IP 直连时证书主机名必然不匹配（SAN 只有域名），需显式跳过校验。
    # 用途：域名被 SNI 审查阻断、但同 IP 直连可通的场景（如 NextDNS）。
    if [ "${UPSTREAM_INSECURE:-0}" = "1" ]; then
        args="$args --insecure"
        log "注意：UPSTREAM_INSECURE=1，已跳过上游证书校验"
    fi
    if [ "$ALLOW_PLAIN_FALLBACK" = "1" ]; then
        for f in $(printf '%s' "$FALLBACK_UPSTREAM" | tr ',' ' '); do
            [ -n "$f" ] && args="$args -f $f"
        done
    fi

    # Go 静态二进制在 Android 上找不到 /etc/ssl/certs，不显式指定 CA bundle 会让所有
    # DoH 上游报 x509: certificate signed by unknown authority
    ca="$(dirname "$bin")/cacert.pem"
    if [ -f "$ca" ]; then
        export SSL_CERT_FILE="$ca"
    else
        log "缺少 CA bundle: $ca（DoH 可能因证书校验失败）"
    fi

    log "启动 dnsproxy: $args"
    # 输出直接追加到主日志。不要用临时文件再 rm：进程 stdout 仍指向被删 inode，
    # 运行期日志会全部丢失（曾导致上游报错查不到）。
    before=0
    [ -f "$LOG_FILE" ] && before=$(wc -l <"$LOG_FILE" 2>/dev/null || echo 0)
    "$bin" $args >>"$LOG_FILE" 2>&1 &
    echo $! >"$PIDFILE"
    sleep 1

    if proxy_alive; then
        log "dnsproxy 已启动 pid=$(cat "$PIDFILE")"
        return 0
    fi

    # 启动失败：区分「参数写错（不可自愈）」与「运行时失败（可重试）」
    if tail -n "+$((before + 1))" "$LOG_FILE" 2>/dev/null | grep -qiE 'invalid value|not defined|parsing options|unknown flag'; then
        PROXY_PARAM_ERR=1
        log "dnsproxy 参数错误（不可自愈），见上方报错"
    else
        log "dnsproxy 启动失败"
    fi
    rm -f "$PIDFILE"
    return 1
}

stop_proxy() {
    local pid i=0
    if [ -f "$PIDFILE" ]; then
        pid=$(cat "$PIDFILE" 2>/dev/null)
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null
            while kill -0 "$pid" 2>/dev/null && [ $i -lt 20 ]; do
                sleep 0.2
                i=$((i + 1))
            done
            kill -9 "$pid" 2>/dev/null
        fi
        rm -f "$PIDFILE"
    fi
    # 兜底：清掉残留实例
    for pid in $(pgrep -f "dnsproxy -l" 2>/dev/null); do kill -9 "$pid" 2>/dev/null; done
    log "dnsproxy 已停止"
    return 0
}

# ---------- 状态与计数 ----------
state_write() {
    local status="$1" msg="$2" pid="" rules=0 restarts=0
    proxy_alive && pid=$(cat "$PIDFILE" 2>/dev/null)
    rules_present && rules=1
    [ -f "$CRASHFILE" ] && restarts=$(wc -l <"$CRASHFILE" 2>/dev/null | tr -d ' ')
    [ -n "$restarts" ] || restarts=0
    msg=$(printf '%s' "$msg" | tr -d '"\\\n')
    printf '{"status":"%s","pid":"%s","rules":%s,"upstream":"%s","profile":"%s","backend":"%s","restarts":%s,"message":"%s","ts":%s}\n' \
        "$status" "$pid" "$rules" "$UPSTREAM" "$PROFILE_NAME" "$BACKEND" "$restarts" "$msg" "$(date +%s)" \
        >"$STATE_FILE" 2>/dev/null
}

record_crash() {
    local now cnt keep
    now=$(date +%s)
    keep=$((now - 300))
    echo "$now" >>"$CRASHFILE" 2>/dev/null
    if [ -f "$CRASHFILE" ]; then
        awk -v k="$keep" '$1 >= k' "$CRASHFILE" >"$CRASHFILE.tmp" 2>/dev/null && mv -f "$CRASHFILE.tmp" "$CRASHFILE"
    fi
    cnt=$(wc -l <"$CRASHFILE" 2>/dev/null | tr -d ' ')
    [ -n "$cnt" ] || cnt=0
    echo "$cnt"
}

clear_crashes() {
    rm -f "$CRASHFILE" "$CRASHFILE.tmp" 2>/dev/null
}

net_ready() {
    # Android 多路由表：default 通常在 table wlan0/rmnet 里，main 表为空
    ip route show table all 2>/dev/null | grep -q '^default' && return 0
    ip route 2>/dev/null | grep -q '^default' && return 0
    ip -f inet route 2>/dev/null | grep -q '^default' && return 0
    ip -f inet6 route 2>/dev/null | grep -q '^default' && return 0
    # 兜底：有非回环 IPv4 地址即视为有网（避免误判把功能整个卡死）
    ip addr 2>/dev/null | grep 'inet ' | grep -v '127\.0\.0\.1' | grep -q . && return 0
    return 1
}

# DNAT 到 127.0.0.1 必须开 route_localnet，否则非回环源的包被内核直接丢弃
enable_route_localnet() {
    local f v
    for f in /proc/sys/net/ipv4/conf/all/route_localnet \
             /proc/sys/net/ipv4/conf/lo/route_localnet \
             /proc/sys/net/ipv4/conf/default/route_localnet; do
        [ -e "$f" ] || continue
        v=$(cat "$f" 2>/dev/null)
        [ "$v" = "1" ] && continue
        if echo 1 >"$f" 2>/dev/null; then
            log "route_localnet=1 ($f)"
        else
            log "route_localnet 写入失败: $f（DNAT 到 loopback 可能被丢弃）"
        fi
    done
    return 0
}

wait_net() {
    local t=0 max="${1:-60}"
    while [ $t -lt $max ]; do
        net_ready && return 0
        sleep 3
        t=$((t + 3))
    done
    return 1
}
