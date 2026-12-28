#!/bin/bash
# 安装本地 pre-push 门禁：每次 git push 前执行 scripts/verify.sh。
# 仅在个人开发机使用，不影响仓库内容（钩子写在 .git/hooks/）。
set -euo pipefail
cd "$(dirname "$0")/.."

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "当前目录不是 git 仓库" >&2
  exit 1
fi

HOOK=".git/hooks/pre-push"
mkdir -p .git/hooks
cat > "$HOOK" <<'HOOK_EOF'
#!/bin/bash
# BarKit pre-push 门禁：测试 + Release 构建 + 签名验证
set -e
REPO_ROOT="$(git rev-parse --show-toplevel)"
exec bash "$REPO_ROOT/scripts/verify.sh"
HOOK_EOF
chmod +x "$HOOK"
echo "✅ 已安装 pre-push 门禁：$HOOK"
echo "   如需临时跳过：git push --no-verify（不推荐）"
