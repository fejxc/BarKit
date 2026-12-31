#!/bin/bash
# BarKit 统一质量门禁：静态检查 + 单元测试（零警告）+ Release 构建 + 代码签名校验。
# CI 与本地 pre-push hook 共用此脚本，避免两处标准漂移。
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== 1/4 静态检查 =="
bash -n scripts/*.sh
if grep -rnE 'import (NetSwitch|FrpBar|ProxyBridge)Module' Sources/Modules/; then
  echo "禁止模块之间直接 import" >&2
  exit 1
fi

echo "== 2/4 swift test（警告视为错误）=="
swift test --disable-sandbox -Xswiftc -warnings-as-errors

echo "== 3/4 build_app.sh =="
bash scripts/build_app.sh

echo "== 4/4 codesign --verify --deep --strict =="
codesign --verify --deep --strict build/BarKit.app

echo "✅ BarKit 门禁通过"
