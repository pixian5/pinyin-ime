#!/bin/bash
# v0.9.239 GitHub runner proot 5.5 ptrace 探针（独立 job 用）。
#
# 只验证 proot 5.5 在 runner 上能否稳定 ptrace / clone 子进程，不跑真实应用
# 矩阵（矩阵需要 chroot、Xvfb、fcitx5 和 7 个客户端）。失败必须显式退出，
# 不能把“没跑”写成通过；真实矩阵是否进入 CI 由 docs/RELEASE_GATE.md 记录。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROOT_BIN="${PROOT_BIN:-}"
if [ -z "$PROOT_BIN" ]; then
    CACHE_DIR="${RUNNER_TEMP:-/tmp}/pinyin-ime-proot"
    mkdir -p "$CACHE_DIR"
    PROOT_BIN="$CACHE_DIR/proot55"
    if [ ! -x "$PROOT_BIN" ]; then
        echo "== 下载 proot 5.5 =="
        curl -L --fail --retry 3 --connect-timeout 15 \
            -o "$PROOT_BIN" \
            https://github.com/proot-me/proot/releases/download/v5.5.0/proot
        chmod +x "$PROOT_BIN"
    fi
fi

if ! "$PROOT_BIN" --version 2>&1 | grep -q 'v5\.5'; then
    echo "FAIL: $PROOT_BIN 不是 proot 5.5" >&2
    exit 1
fi

echo "== runner 环境 =="
uname -a
cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || true
if [ -f /proc/self/status ]; then grep -E 'Seccomp|NoNewPrivs' /proc/self/status || true; fi

echo "== proot 5.5 ptrace 稳定性（5 轮）=="
for i in 1 2 3 4 5; do
    "$PROOT_BIN" -r / /bin/sh -c \
        'test -r /proc/self/status && printf "round-%s pid=%s proc=ok\n" "$1" "$$"' \
        sh "$i"
done
echo "PASS: proot 5.5 ptrace 5/5"
