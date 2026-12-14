#!/bin/bash
# addon 验收日志标记契约单测（v0.9.450）
#
# 目的：锁定「生产端打印什么、校验端认什么」只有一份定义。
# 0.9.448 的误红就是两端各写一份、改一端没改另一端。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
. "$ROOT/scripts/addon_log_lib.sh"

TOTAL=0
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check_eq() { # 说明 期望 实际
    TOTAL=$((TOTAL + 1))
    if [ "$2" = "$3" ]; then ok "$1 -> $3"; else bad "$1 期望「$2」实际「$3」"; fi
}
check_nonempty() { # 说明 值
    TOTAL=$((TOTAL + 1))
    if [ -n "$2" ]; then ok "$1"; else bad "$1 为空"; fi
}

check_nonempty "注入标记已定义" "$ADDON_LOG_INJECT"
check_nonempty "首轮证据标记已定义" "$ADDON_LOG_EVIDENCE"
check_nonempty "证据落盘失败标记已定义" "$ADDON_LOG_EVIDENCE_FAIL"
check_nonempty "重试标记已定义" "$ADDON_LOG_RETRY"
check_nonempty "通过标记已定义" "$ADDON_LOG_PASS"

check_eq "汇总行格式" "addon 多短语验收：22 通过，0 失败，0 跳过" "$(addon_log_summary_line 22 0 0)"
check_eq "汇总行含跳过数" "addon 多短语验收：1 通过，0 失败，2 跳过" "$(addon_log_summary_line 1 0 2)"

TMP="$(mktemp -d /tmp/pinyin-addon-log.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

printf '  %s：首轮成功按失败处理\n  %s（排除一次性时序抖动）\n' \
    "$ADDON_LOG_INJECT" "$ADDON_LOG_RETRY" >"$TMP/inject.log"
check_eq "识别人为注入" inject "$(addon_log_first_fail_kind "$TMP/inject.log")"

printf '  %s：/tmp/x.log | TEXT=[abeijgnang ]\n  %s（排除一次性时序抖动）\n' \
    "$ADDON_LOG_EVIDENCE" "$ADDON_LOG_RETRY" >"$TMP/evidence.log"
check_eq "识别真实首轮证据" evidence "$(addon_log_first_fail_kind "$TMP/evidence.log")"

printf '  %s：...\n  %s：/tmp/x.log | TEXT=[ab ]\n' \
    "$ADDON_LOG_INJECT" "$ADDON_LOG_EVIDENCE" >"$TMP/both.log"
check_eq "两种都出现按注入" inject "$(addon_log_first_fail_kind "$TMP/both.log")"

printf '  %s（继续重试，不改变判定）\n  %s（排除一次性时序抖动）\n' \
    "$ADDON_LOG_EVIDENCE_FAIL" "$ADDON_LOG_RETRY" >"$TMP/evfail.log"
check_eq "证据落盘失败不算首轮失败" none "$(addon_log_first_fail_kind "$TMP/evfail.log")"

printf '  %s wangjuchuan + 空格 → 王据传\n' "$ADDON_LOG_PASS" >"$TMP/pass.log"
check_eq "只有通过不算首轮失败" none "$(addon_log_first_fail_kind "$TMP/pass.log")"

check_eq "文件不存在返回 none" none "$(addon_log_first_fail_kind "$TMP/nope.log")"

# 两个端脚本不得再写死标记字面量：改文案时只改库。
for f in scripts/test_addon_phrases.sh scripts/test_addon_retry_path.sh; do
    TOTAL=$((TOTAL + 1))
    if grep -Fq "$ADDON_LOG_INJECT" "$ROOT/$f" || grep -Fq "$ADDON_LOG_EVIDENCE" "$ROOT/$f"; then
        bad "$f 仍硬编码首轮失败标记"
    else
        ok "$f 已改用共享常量"
    fi
done

echo "ADDON_LOG_LIB_TEST $PASS/$TOTAL"
[ "$FAIL" -eq 0 ]