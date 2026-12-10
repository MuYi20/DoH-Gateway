#!/system/bin/sh
# 早期阶段：只做目录与配置的准备，不启网络相关逻辑

MODDIR=${0%/*}
DATA_DIR=/data/adb/doh_gateway

mkdir -p "$DATA_DIR/log" 2>/dev/null
chmod 700 "$DATA_DIR" 2>/dev/null

# 首次启动兜底：配置缺失时从模块默认值初始化
if [ ! -f "$DATA_DIR/runtime.env" ]; then
    cp -f "$MODDIR/config/default-runtime.env" "$DATA_DIR/runtime.env" 2>/dev/null
    chmod 600 "$DATA_DIR/runtime.env" 2>/dev/null
fi
if [ ! -f "$DATA_DIR/config.json" ]; then
    cp -f "$MODDIR/config/default-config.json" "$DATA_DIR/config.json" 2>/dev/null
    chmod 600 "$DATA_DIR/config.json" 2>/dev/null
fi

# 清理上次异常退出的残留 pid
if [ -f "$DATA_DIR/dnsproxy.pid" ]; then
    p=$(cat "$DATA_DIR/dnsproxy.pid" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null || rm -f "$DATA_DIR/dnsproxy.pid"
fi

exit 0
