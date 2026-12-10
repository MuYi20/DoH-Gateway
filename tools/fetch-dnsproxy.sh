#!/usr/bin/env bash
# 下载 AdGuard dnsproxy 静态二进制并放到 module/bin/dnsproxy
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/module/bin/dnsproxy"
ABI="${1:-arm64}"

case "$ABI" in
  arm64|aarch64)  KW="linux-arm64" ;;
  arm|armv7)      KW="linux-arm"   ;;
  x86_64|amd64)   KW="linux-amd64" ;;
  *) echo "!! 不支持的 ABI: $ABI（可选 arm64 / arm / x86_64）"; exit 1 ;;
esac

ABI_FILE="$ROOT/module/bin/.dnsproxy.abi"
if [ -x "$DEST" ] && [ "$(cat "$ABI_FILE" 2>/dev/null)" = "$KW" ]; then
  echo "-- 已存在 $KW 架构的 dnsproxy，跳过（--force 重新下载）"
  [ "${2:-}" = "--force" ] || exit 0
fi

command -v curl >/dev/null 2>&1 || { echo "!! 需要 curl"; exit 1; }

# 不用 mktemp(/tmp 在部分环境不可写)；临时目录放在工程内，且只删单文件不递归删除
TMP="$ROOT/.tmp-dnsproxy"
mkdir -p "$TMP"

TAG="${DNS_PROXY_VERSION:-}"
if [ -z "$TAG" ]; then
  TAG="$(curl -fsSL --max-time 30 https://api.github.com/repos/AdguardTeam/dnsproxy/releases/latest \
        | grep -m1 '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/')" || true
fi
[ -n "$TAG" ] || { echo "!! 无法获取 dnsproxy 版本，可设置 DNS_PROXY_VERSION=v0.xx.x"; exit 1; }
echo "-- dnsproxy $TAG ($KW)"

URL="https://github.com/AdguardTeam/dnsproxy/releases/download/${TAG}/dnsproxy-${KW}-${TAG}.tar.gz"

# 直连 objects.githubusercontent.com 在部分网络下 TLS 被阻断，按序尝试加速代理
CANDIDATES="$URL"
[ -n "${GH_PROXY:-}" ] && CANDIDATES="$GH_PROXY/$URL $CANDIDATES"
CANDIDATES="$CANDIDATES https://ghproxy.net/$URL https://gh-proxy.com/$URL https://ghfast.top/$URL"

OK=0
for u in $CANDIDATES; do
  echo "-- 下载 $(echo "$u" | cut -d/ -f3)"
  if curl -fL --retry 2 --max-time 300 -sS "$u" -o "$TMP/dnsproxy.tar.gz"; then
    OK=1
    break
  fi
  echo "   ! 失败，换下一个源"
done
[ "$OK" = "1" ] || { echo "!! 所有下载源均失败，可手动下载后放到 $DEST"; exit 1; }

tar -xzf "$TMP/dnsproxy.tar.gz" -C "$TMP"
BIN="$(find "$TMP" -type f -name dnsproxy | head -n1)"
[ -n "$BIN" ] || { echo "!! 压缩包内未找到 dnsproxy"; exit 1; }

mkdir -p "$(dirname "$DEST")"
cp "$BIN" "$DEST"
chmod 755 "$DEST"
printf '%s\n' "$KW" >"$ABI_FILE"
rm -f "$TMP/dnsproxy.tar.gz"
echo "-- 完成：$DEST ($(wc -c <"$DEST") bytes, $KW)"
