#!/system/bin/sh
# 卸载脚本：立即恢复系统 DNS → 停止守护 → 卸载 App → 清理数据
# 保留配置开关量：KEEP_CONFIG=1 可保留 /data/adb/doh_gateway（默认删除）

MODDIR=${0%/*}
DATA_DIR=/data/adb/doh_gateway
APP_PKG=com.doh.gateway
KEEP_CONFIG=0

log_u() { echo "[doh-gateway uninstall] $*"; }

# 1. 先摘规则（保证 DNS 立刻回落到系统默认，不等重启）
if command -v iptables >/dev/null 2>&1; then
    iptables -t nat -D OUTPUT -j DOH_DNS 2>/dev/null
    iptables -t nat -F DOH_DNS 2>/dev/null
    iptables -t nat -X DOH_DNS 2>/dev/null
    iptables -t filter -D OUTPUT -j DOH_DOT 2>/dev/null
    iptables -t filter -F DOH_DOT 2>/dev/null
    iptables -t filter -X DOH_DOT 2>/dev/null
fi
if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -t nat -D OUTPUT -j DOH_DNS 2>/dev/null
    ip6tables -t nat -F DOH_DNS 2>/dev/null
    ip6tables -t nat -X DOH_DNS 2>/dev/null
    ip6tables -t filter -D OUTPUT -j DOH_DOT 2>/dev/null
    ip6tables -t filter -F DOH_DOT 2>/dev/null
    ip6tables -t filter -X DOH_DOT 2>/dev/null
fi
if command -v nft >/dev/null 2>&1; then
    nft delete table ip doh_gateway 2>/dev/null
    nft delete table ip6 doh_gateway6 2>/dev/null
    nft delete table inet doh_gateway_filter 2>/dev/null
fi
log_u "netfilter 规则已摘除"

# 2. 停止 worker 与 dnsproxy
if [ -f "$DATA_DIR/worker.pid" ]; then
    w=$(cat "$DATA_DIR/worker.pid" 2>/dev/null)
    [ -n "$w" ] && kill "$w" 2>/dev/null
fi
if [ -f "$DATA_DIR/dnsproxy.pid" ]; then
    p=$(cat "$DATA_DIR/dnsproxy.pid" 2>/dev/null)
    if [ -n "$p" ]; then
        kill "$p" 2>/dev/null
        sleep 0.5
        kill -9 "$p" 2>/dev/null
    fi
fi
for p in $(pgrep -f "dnsproxy -l" 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
log_u "守护进程已停止"

# 3. 卸载配套 App（模块消失后系统扫描也会移除，这里主动清以释放 /data/data）
if pm list packages 2>/dev/null | grep -q "$APP_PKG"; then
    pm uninstall --user 0 "$APP_PKG" >/dev/null 2>&1
    if pm list packages 2>/dev/null | grep -q "$APP_PKG"; then
        pm uninstall "$APP_PKG" >/dev/null 2>&1
    fi
    log_u "App 卸载: $(pm list packages 2>/dev/null | grep -q "$APP_PKG" && echo 失败 || echo 成功)"
fi

# 4. 清理数据
if [ "$KEEP_CONFIG" = "1" ]; then
    log_u "按配置保留 $DATA_DIR"
else
    rm -rf "$DATA_DIR"
    log_u "已清理 $DATA_DIR"
fi

exit 0
