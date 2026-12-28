#!/bin/bash
# BarKit 统一质量门禁：单元测试 + Release 构建 + 代码签名校验。
# CI 与本地 pre-push hook 共用此脚本，避免两处标准漂移。
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== 1/3 swift test =="
swift test --disable-sandbox

echo "== 2/3 build_app.sh =="
bash scripts/build_app.sh

echo "== 3/3 codesign --verify --deep --strict =="
codesign --verify --deep --strict build/BarKit.app

echo "✅ BarKit 门禁通过"
