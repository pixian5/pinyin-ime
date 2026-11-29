#!/bin/bash
# tsan_test.sh — shadow 工作线程 ThreadSanitizer 并发自测（v0.9.222）
#
# 构建独立 shadow_tsan_test（-DPINYINIME_BUILD_TSAN_TEST=ON），运行：
#   快速连续按键、6ms 请求合并、长态退格、reset、空格/数字键提交、
#   析构时 worker 正在解码、两端交替重建输入上下文。
# 需要 libime 数据；在 chroot/本机安装 libime 后运行。
# 用法：
#   bash scripts/tsan_test.sh
#   TSAN_OPTIONS="halt_on_error=0" bash scripts/tsan_test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
BUILD="${TSAN_BUILD_DIR:-/tmp/tsan_build}"
JOBS="${JOBS:-$(nproc)}"
rm -rf "$BUILD"
if ! cmake -S fcitx5-addon -B "$BUILD" -DCMAKE_BUILD_TYPE=Debug \
        -DPINYINIME_BUILD_TSAN_TEST=ON >/tmp/tsan_cfg.log 2>&1; then
    echo "❌ TSan 配置失败"; tail -20 /tmp/tsan_cfg.log; exit 1
fi
if ! cmake --build "$BUILD" -j"$JOBS" --target shadow_tsan_test \
        >/tmp/tsan_build.log 2>&1; then
    echo "❌ TSan 构建失败"; tail -30 /tmp/tsan_build.log; exit 1
fi
export TSAN_OPTIONS="${TSAN_OPTIONS:-halt_on_error=1:exitcode=66:second_deadlock_stack=1}"
# 自测在 chroot 的 /src 下运行；数据路径用仓库根。HOME 指到 /tmp，
# 避免把测试自学习写进真实用户目录，也避免只读 HOME 导致用户词库保存异常。
TEST_HOME="${TSAN_TEST_HOME:-/tmp/tsan_home}"
mkdir -p "$TEST_HOME/.config" "$TEST_HOME/.local/share/pinyin-ime"
HOME="$TEST_HOME" XDG_CONFIG_HOME="$TEST_HOME/.config" \
    "$BUILD/shadow_tsan_test"
rc=$?
[ "$rc" -eq 0 ] && echo "TSan 并发门禁通过 ✅" || echo "TSan 并发门禁失败 ❌ rc=$rc"
exit "$rc"
