#!/bin/bash
# check_dist_clean.sh — 防止 dist 构建产物再次入库（v0.9.344 产物污染回归门禁）
#
# 背景：dist/SHA256SUMS_v0.9.121 曾被 git 跟踪，.gitignore 对已跟踪文件无效，
# workflow 的 dist/SHA256SUMS_v* 上传路径把它带进每个 package artifact。
# 本脚本只检查“是否有 dist 产物被 git 跟踪”，不删除任何文件。
#
# 用法：
#   bash scripts/check_dist_clean.sh [仓库根目录]
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

if ! git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    echo "DIST_CLEAN SKIP: $ROOT 不是 git 仓库"
    exit 0
fi

tracked="$(git -C "$ROOT" ls-files -- 'dist/*')"
if [ -n "$tracked" ]; then
    echo "DIST_CLEAN FAIL: dist 产物不应入库（只应由构建生成）" >&2
    printf '%s\n' "$tracked" | sed 's/^/  - /' >&2
    echo "修复：git rm --cached <file>，并确认 .gitignore 已覆盖该文件" >&2
    exit 1
fi

echo "DIST_CLEAN OK: dist 无入库产物"
