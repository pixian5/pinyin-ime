#!/bin/bash
# addon 长句重试分支端到端自测（v0.9.444）
#
# 只跑最长的那条短语，并在首轮成功时人为注入一次失败，
# 强制经过「↻ 长句失败，原样重试一次」分支；第二次必须真实上屏通过。
# 依赖与 addon-acceptance 相同：fcitx5 / Xvfb / xdotool / GTK3。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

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

check_any() { # 说明 固定串A 固定串B
    if grep -Fq "$2" "$LOG" || grep -Fq "$3" "$LOG"; then
        echo "  ok   $1"
    else
        echo "  FAIL $1：日志既无「$2」也无「$3」"
        tail -20 "$LOG" | sed 's/^/  /'
        exit 1
    fi
}

echo "=== addon 长句重试分支端到端 ==="
# v0.9.449：首轮可以是“人为注入”，也可能真实抖动失败并落证据；
# 两者都必须进入重试，不能只认注入标记（0.9.448 CI 真实抖动即因此误判）。
check_any "首轮失败（注入或真实证据）" "⚠ 自测注入" "🧾 首轮失败证据"
check "打印重试标记" "↻ 长句失败，原样重试一次"
check "第二次真实通过" "✅ wangjuchuan"
check "最终 0 失败 0 跳过" "addon 多短语验收：1 通过，0 失败，0 跳过"
echo "ADDON_RETRY_PATH_TEST 4/4"
