#!/bin/bash
# addon 长句重试分支端到端自测（v0.9.444）
#
# 只跑最长的那条短语，并在首轮成功时人为注入一次失败，
# 强制经过「↻ 长句失败，原样重试一次」分支；第二次必须真实上屏通过。
# 依赖与 addon-acceptance 相同：fcitx5 / Xvfb / xdotool / GTK3。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# v0.9.450：断言只引用共享日志标记，不再写字面量（0.9.444→0.9.445 文案漂移的根因）。
# shellcheck source=/dev/null
. "$ROOT/scripts/addon_log_lib.sh"

LOG="$(mktemp /tmp/pinyin-addon-retry-self.XXXXXX)"
trap 'rm -f "$LOG"' EXIT

if ADDON_RETRY_SELFTEST=1 bash scripts/test_addon_phrases.sh >"$LOG" 2>&1; then
    :
else
    echo "ADDON_RETRY_PATH_TEST FAIL | 脚本退出非 0"
    tail -20 "$LOG" | sed 's/^/  /'
    exit 1
fi

check() { # 说明 固定串
    if grep -Fq "$2" "$LOG"; then
        echo "  ok   $1"
    else
        echo "  FAIL $1：日志缺少「$2」"
        tail -20 "$LOG" | sed 's/^/  /'
        exit 1
    fi
}

echo "=== addon 长句重试分支端到端 ==="
# v0.9.449：首轮可以是“人为注入”，也可能真实抖动失败并落证据；
# 两者都必须进入重试，不能只认注入标记（0.9.448 CI 真实抖动即因此误判）。
# v0.9.450：形态判定走 addon_log_lib.sh，避免生产端改文案后断言再次漂移。
KIND="$(addon_log_first_fail_kind "$LOG")"
if [ "$KIND" = inject ] || [ "$KIND" = evidence ]; then
    echo "  ok   首轮失败形态：$KIND"
else
    echo "  FAIL 首轮失败未发生：既无注入标记也无首轮证据（kind=$KIND）"
    tail -20 "$LOG" | sed 's/^/  /'
    exit 1
fi
check "打印重试标记" "$ADDON_LOG_RETRY"
check "第二次真实通过" "${ADDON_LOG_PASS}wangjuchuan"
check "最终 0 失败 0 跳过" "$(addon_log_summary_line 1 0 0)"
echo "ADDON_RETRY_PATH_TEST 4/4"
