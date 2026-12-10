#!/system/bin/sh
# DoH Gateway 守护循环（由 service.sh 用 setsid 拉起，独立会话，重启/卸载不残留）

MODDIR=${0%/*}
DOH_BIN="$MODDIR/dnsproxy"
. "$MODDIR/dohlib.sh"

ensure_dirs
rotate_log

# 单实例保护
if [ -f "$WORKER_PID" ]; then
    old=$(cat "$WORKER_PID" 2>/dev/null)
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null && [ "$old" != "$$" ]; then
        log "worker 已在运行(pid=$old)，退出"
        exit 1
    fi
fi
echo $$ >"$WORKER_PID"

on_exit() {
    log "worker 收到退出信号，摘除规则并停止代理（fail-open）"
    stop_proxy
    remove_rules
    state_write stopped "worker 已退出"
    rm -f "$WORKER_PID"
    exit 0
}
trap on_exit TERM INT HUP

log "=== worker 启动 pid=$$ ==="

fails=0
while true; do
    load_runtime

    # 用户关闭总开关
    if [ "$ENABLED" != "1" ]; then
        stop_proxy
        remove_rules
        fails=0
        clear_crashes
        state_write disabled "用户已关闭转发"
        sleep 10
        continue
    fi

    # 配置变更请求（App 保存后 touch）
    if [ -f "$RESTART_REQ" ]; then
        log "检测到配置变更，重启代理"
        rm -f "$RESTART_REQ"
        stop_proxy
    fi

    # 代理未存活：先摘规则（避免 DNS 黑洞），再尝试拉起
    if ! proxy_alive; then
        if rules_present; then
            remove_rules
            log "代理不可用，已临时摘除规则（fail-open）"
        fi
        if start_proxy "$DOH_BIN"; then
            fails=0
        else
            # 参数写错重试无意义：直接报错 + 长冷却，避免反复拉起烧电
            if [ "${PROXY_PARAM_ERR:-0}" = "1" ]; then
                remove_rules
                state_write error "dnsproxy 参数错误（不可自愈）：请检查 DoH 地址 / bootstrap，详见日志"
                log "参数错误，进入 300s 冷却"
                fails=0
                sleep 300
                continue
            fi
            fails=$((fails + 1))
            cnt=$(record_crash)
            log "代理启动失败，连续失败 $fails 次，近 5 分钟崩溃 $cnt 次"
            if [ "$fails" -ge 5 ] || [ "${cnt:-0}" -ge 5 ]; then
                remove_rules
                state_write error "连续失败 ${fails} 次，已回退系统 DNS；请检查 DoH 地址/网络"
                log "触发熔断，进入 60s 冷却"
                fails=0
                clear_crashes
                sleep 60
                continue
            fi
            state_write error "代理未运行（第 ${fails} 次尝试重启）"
            sleep 5
            continue
        fi
    fi

    # 网络就绪后再挂规则
    if proxy_alive; then
        if net_ready; then
            if ! rules_present; then
                if apply_rules; then
                    log "规则已挂载"
                else
                    log "规则挂载失败"
                fi
            fi
            state_write running "运行中"
        else
            state_write waiting "等待网络就绪"
        fi
    fi

    sleep 10
done
