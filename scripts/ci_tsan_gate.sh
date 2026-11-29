#!/bin/bash
# ci_tsan_gate.sh — CI 环境下的 TSan 并发门禁包装（v0.9.224 补）
#
# 为什么单独一层：
#   GitHub ubuntu-24.04 runner 的 vm.mmap_rnd_bits=32，TSan 启动即报
#   "unexpected memory mapping"，必须降到 28（官方推荐做法）。
#   而 .github/workflows/ci.yml 需要 workflow scope 才能改，当前 PAT 没有，
#   所以把这一步放进普通脚本，由 ci_build.sh 调用，workflow 文件保持原样。
#
# 行为：
#   1) 有 sudo 且当前 rnd_bits > 28 时尝试降；无权限/无 sudo 只告警不失败。
#   2) 跑 scripts/tsan_test.sh（构建 + 8 类用例 + 压力测试）。
#
# 用法：bash scripts/ci_tsan_gate.sh
# 退出码：tsan_test.sh 的退出码（0 为通过）
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RND_BITS="$(cat /proc/sys/vm/mmap_rnd_bits 2>/dev/null || echo '')"
if [ -n "$RND_BITS" ] && [ "$RND_BITS" -gt 28 ] 2>/dev/null; then
    if command -v sudo >/dev/null 2>&1; then
        sudo sysctl -w vm.mmap_rnd_bits=28 >/dev/null 2>&1 || true
    fi
    AFTER="$(cat /proc/sys/vm/mmap_rnd_bits 2>/dev/null || echo '')"
    if [ "$AFTER" = "28" ]; then
        echo "ASLR 已降到 28（原 $RND_BITS），TSan 可用"
    else
        echo "⚠️  ASLR 仍为 ${AFTER:-未知}（原 $RND_BITS），TSan 可能报 unexpected memory mapping"
    fi
fi

bash scripts/tsan_test.sh
