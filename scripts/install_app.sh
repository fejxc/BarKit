#!/bin/bash
# 构建 + 安装到 /Applications（本机日常使用的正式安装方式）。
# 用法：bash scripts/install_app.sh [目标三元组]   # 默认当前架构
set -euo pipefail
cd "$(dirname "$0")/.."

APP_SOURCE="build/BarKit.app"
APP_DEST="/Applications/BarKit.app"
RUN_ID="/Applications/BarKit.app/Contents/MacOS/BarKit"

echo "== 构建 =="
bash scripts/build_app.sh "${1:-}"

echo "== 停止正在运行的实例（仅限本 App 的安装路径/构建路径）=="
pkill -f "$RUN_ID" 2>/dev/null || true
pkill -f "$(pwd)/build/BarKit.app/Contents/MacOS/BarKit" 2>/dev/null || true
sleep 1

echo "== 安装到 /Applications =="
rm -rf "$APP_DEST"
cp -R "$APP_SOURCE" "$APP_DEST"
xattr -dr com.apple.quarantine "$APP_DEST" 2>/dev/null || true

echo "== 启动 =="
open "$APP_DEST"
sleep 2
if pgrep -x BarKit > /dev/null; then
  echo "✅ 已安装并启动：$APP_DEST"
  echo "   菜单栏仅保留一个 BarKit 图标；可在设置中开关 NetSwitch / frpBar / ProxyBridge 模块。"
else
  echo "⚠️ 安装完成但启动确认超时，请手动打开 $APP_DEST" >&2
  exit 1
fi
