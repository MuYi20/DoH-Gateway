#!/system/bin/sh
# late_start service：拉起独立会话的 worker（不阻塞开机）

MODDIR=${0%/*}
WORKER="$MODDIR/bin/worker.sh"

# 等待 /data 就绪
i=0
while [ ! -d /data/adb ] && [ $i -lt 20 ]; do
    sleep 1
    i=$((i + 1))
done

chmod 755 "$MODDIR/bin/dnsproxy" 2>/dev/null
chmod 755 "$WORKER" "$MODDIR/bin/dohctl" 2>/dev/null
chmod 644 "$MODDIR/bin/dohlib.sh" 2>/dev/null

# 停掉旧 worker（模块热更新场景）
if [ -f /data/adb/doh_gateway/worker.pid ]; then
    old=$(cat /data/adb/doh_gateway/worker.pid 2>/dev/null)
    [ -n "$old" ] && kill "$old" 2>/dev/null
    sleep 1
fi

if command -v setsid >/dev/null 2>&1; then
    setsid sh "$WORKER" >/dev/null 2>&1 &
else
    sh "$WORKER" >/dev/null 2>&1 &
fi

exit 0
