#!/usr/bin/env bash
# 一键构建：App APK -> 塞进模块 -> 拉 dnsproxy -> 打 zip
# 用法： bash tools/build.sh [arm64|x86_64|arm]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOD="$ROOT/module"
OUT="$ROOT/out"
ABI="${1:-arm64}"
# 版本号以 module.prop 为唯一来源，避免包名与模块元数据不一致
MOD_VER="$(sed -n 's/^version=//p' "$MOD/module.prop" 2>/dev/null | head -1)"
[ -n "$MOD_VER" ] || MOD_VER="v0.0.0"
ZIP_NAME="DoH-Gateway-${MOD_VER}-${ABI}.zip"

echo "== 0/4 环境检查 =="
if [ -d "${ANDROID_HOME:-/nonexistent}" ] || [ -d "${ANDROID_SDK_ROOT:-/nonexistent}" ] || [ -f "$ROOT/app/local.properties" ]; then
  echo "   SDK: OK"
else
  echo "   !! 未检测到 Android SDK，请安装后设置 ANDROID_HOME 或在 app/local.properties 写 sdk.dir"
  exit 1
fi

# ---- JDK：AGP 8.7 只支持 17~21，需跳过系统里的 JDK 27 ----
java_major() { "$1/bin/java" -version 2>&1 | head -n1 | sed -E 's/.*"([0-9]+)([."].*)?/\1/'; }
JAVA_OK=""
for cand in "${DOH_JAVA_HOME:-}" "${JAVA_HOME:-}" /f/Java/jdk-17* /f/Java/jdk-21* \
            "/c/Program Files/Eclipse Adoptium/jdk-17"* "/c/Program Files/Java/jdk-17"* \
            "/c/Program Files/Microsoft/jdk-17"*; do
  [ -n "$cand" ] && [ -x "$cand/bin/java" ] || continue
  v=$(java_major "$cand")
  if [ "${v:-0}" -ge 17 ] && [ "${v:-0}" -le 21 ]; then JAVA_OK="$cand"; break; fi
done
if [ -z "$JAVA_OK" ]; then
  echo "   !! 未找到 JDK 17~21（当前系统 JDK 可能是 27，AGP 8.7 不支持）"
  echo "      设置 DOH_JAVA_HOME=/path/to/jdk-17 后重跑"
  exit 1
fi
export JAVA_HOME="$JAVA_OK"
export PATH="$JAVA_HOME/bin:$PATH"
echo "   JDK: $JAVA_HOME ($(java_major "$JAVA_OK"))"

echo "== 1/4 构建 App (assembleDebug，debug 签名可直接安装) =="
GRADLE=""
for cand in "${GRADLE_BIN:-}" "$(command -v gradle 2>/dev/null || true)" "$ROOT/app/gradlew" /f/Gradle/gradle-*/bin/gradle; do
  [ -n "$cand" ] && [ -x "$cand" ] && { GRADLE="$cand"; break; }
done
if [ -z "$GRADLE" ]; then
  echo "   !! 未找到 gradle。安装 Gradle 8.9+ 或设置 GRADLE_BIN=/path/to/gradle"
  exit 1
fi
echo "   Gradle: $GRADLE"
# Gradle 缓存默认写 ~/.gradle；此处改到工程内，避免 C 盘用户目录写入受限
export GRADLE_USER_HOME="${DOH_GRADLE_HOME:-$ROOT/.gradle-home}"
(cd "$ROOT/app" && "$GRADLE" --no-daemon :app:assembleDebug)
APK="$ROOT/app/app/build/outputs/apk/debug/app-debug.apk"
[ -f "$APK" ] || { echo "!! 未找到产物 $APK"; exit 1; }
mkdir -p "$MOD/app"
cp -f "$APK" "$MOD/app/DoHManager.apk"
echo "   -> module/app/DoHManager.apk ($(wc -c <"$MOD/app/DoHManager.apk") bytes)"

echo "== 2/4 获取 dnsproxy 二进制 =="
bash "$ROOT/tools/fetch-dnsproxy.sh" "$ABI"

CA="$MOD/bin/cacert.pem"
if [ ! -s "$CA" ]; then
  echo "-- 下载 CA bundle（dnsproxy 是 Go 静态二进制，Android 上没有系统 CA 路径）"
  curl -fsSL --max-time 60 "https://curl.se/ca/cacert.pem" -o "$CA" || {
    echo "   !! CA bundle 下载失败：DoH 会报 x509 unknown authority"
    rm -f "$CA"
  }
fi
[ -s "$CA" ] && echo "   -> bin/cacert.pem ($(wc -c <"$CA") bytes)"

echo "== 3/4 设置脚本权限 =="
chmod 755 "$MOD/service.sh" "$MOD/post-fs-data.sh" "$MOD/uninstall.sh" "$MOD/customize.sh" \
          "$MOD/bin/dohctl" "$MOD/bin/worker.sh" 2>/dev/null || true
chmod 644 "$MOD/module.prop" "$MOD/bin/dohlib.sh" "$MOD/bin/cacert.pem" 2>/dev/null || true
chmod 755 "$MOD/bin/dnsproxy" 2>/dev/null || true

echo "== 4/4 打包模块 zip =="
mkdir -p "$OUT"
rm -f "$OUT/$ZIP_NAME"
if command -v zip >/dev/null 2>&1; then
  (cd "$MOD" && zip -r -q "$OUT/$ZIP_NAME" . -x '*.DS_Store' -x '__MACOSX/*')
elif command -v python >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then
  PY=$(command -v python3 || command -v python)
  "$PY" - "$MOD" "$OUT/$ZIP_NAME" <<'PYEOF'
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk(src):
        for f in files:
            full = os.path.join(root, f)
            z.write(full, os.path.relpath(full, src))
print("zip written:", dst)
PYEOF
else
  echo "!! 缺少 zip / python，无法打包"; exit 1
fi

echo
echo "✅ 完成：$OUT/$ZIP_NAME"
echo "   安装：APatch -> 模块 -> 从本地安装，选择该 zip，重启设备"
echo "   注意：zip 内 dnsproxy 为目标架构静态二进制（$ABI），切勿跨架构使用"
