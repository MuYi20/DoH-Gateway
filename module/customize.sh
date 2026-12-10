#!/system/bin/sh
# DoH Gateway 安装脚本（KernelSU / APatch 兼容）
SKIPUNZIP=0

command -v ui_print >/dev/null 2>&1 || ui_print() { echo "$1"; }
command -v abort >/dev/null 2>&1 || abort() { ui_print "$1"; exit 1; }
command -v set_perm >/dev/null 2>&1 || set_perm() { chown "$1:$2" "$4" 2>/dev/null; chmod "$3" "$4" 2>/dev/null; }
command -v set_perm_recursive >/dev/null 2>&1 || set_perm_recursive() {
    chown -R "$1:$2" "$4" 2>/dev/null
    chmod "$3" "$4" 2>/dev/null
}

MODDIR=${MODPATH:-${0%/*}}
DATA_DIR=/data/adb/doh_gateway
APP_PKG=com.doh.gateway
TMPAPK=/data/local/tmp/DoHManager.apk

ui_print "****************************************"
ui_print " DoH Gateway v1.0.0"
ui_print " 系统级 DoH 转发 / Android 12-15 / APatch"
ui_print "****************************************"

# ---------- 1. 架构校验 ----------
ABI=$(getprop ro.product.cpu.abi)
case "$ABI" in
arm64*|armeabi*|x86_64*|x86*) : ;;
*) abort "! 不支持的 CPU 架构: $ABI" ;;
esac
[ -f "$MODDIR/bin/dnsproxy" ] || abort "! 缺少 bin/dnsproxy，模块包不完整（请用 tools/build.sh 打包）"
ui_print "- 架构: $ABI"

# ---------- 2. 旧实例处理（保留用户开关状态，不调用 dohctl stop）----------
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
    rm -f "$DATA_DIR/dnsproxy.pid"
fi
# 旧版本残留的 netfilter 规则先摘掉，由新版本重新挂
if command -v iptables >/dev/null 2>&1; then
    iptables -t nat -F DOH_DNS 2>/dev/null
fi

# ---------- 3. 配置持久化目录（升级不清空）----------
ui_print "- 初始化配置目录 $DATA_DIR"
mkdir -p "$DATA_DIR/log" 2>/dev/null
chmod 700 "$DATA_DIR" 2>/dev/null

if [ ! -f "$DATA_DIR/config.json" ]; then
    cp -f "$MODDIR/config/default-config.json" "$DATA_DIR/config.json"
    ui_print "  已写入默认配置（默认 DoH: 阿里）"
else
    ui_print "  检测到已有配置，保留不覆盖"
fi
if [ ! -f "$DATA_DIR/runtime.env" ]; then
    cp -f "$MODDIR/config/default-runtime.env" "$DATA_DIR/runtime.env"
fi
chmod 600 "$DATA_DIR/config.json" "$DATA_DIR/runtime.env" 2>/dev/null

# ---------- 4. 权限 ----------
set_perm_recursive 0 0 755 755 "$MODDIR/bin"
set_perm 0 0 644 "$MODDIR/bin/cacert.pem"
[ -s "$MODDIR/bin/cacert.pem" ] || ui_print "  ! 缺少 CA bundle（bin/cacert.pem），DoH 可能证书校验失败"
set_perm 0 0 755 "$MODDIR/service.sh"
set_perm 0 0 755 "$MODDIR/post-fs-data.sh"
set_perm 0 0 755 "$MODDIR/uninstall.sh"
set_perm 0 0 644 "$MODDIR/module.prop"

# ---------- 5. 配套 App 自动安装 ----------
ui_print "- 安装配套 App ($APP_PKG)"
if [ -f "$MODDIR/app/DoHManager.apk" ]; then
    cp -f "$MODDIR/app/DoHManager.apk" "$TMPAPK"
    chmod 644 "$TMPAPK"
    INSTALLED=0
    if pm install -r -d -g "$TMPAPK" >/dev/null 2>&1; then
        INSTALLED=1
    elif pm install -r -d "$TMPAPK" >/dev/null 2>&1; then
        INSTALLED=1
    fi
    if [ $INSTALLED -eq 1 ] && pm list packages 2>/dev/null | grep -q "$APP_PKG"; then
        ui_print "  App 安装成功，可在桌面找到「DoH 网关」"
    else
        ui_print "  ! App 自动安装失败（部分 ROM 限制 root 调用 pm）"
        ui_print "  ! 请手动安装：$MODDIR/app/DoHManager.apk"
    fi
    rm -f "$TMPAPK"
else
    ui_print "  ! 模块内未内置 App（仅源码构建），请手动安装 app/ 工程产物"
fi

ui_print "- 完成。请重启设备，然后在 App 内开启转发。"
ui_print "- 建议同时关闭系统「私人 DNS」（App 会提示）"
