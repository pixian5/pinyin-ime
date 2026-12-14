#!/bin/bash
# addon 长句重试判定单测（v0.9.443）
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
. "$ROOT/scripts/addon_retry_lib.sh"

TOTAL=0 PASS=0 FAIL=0
check() { # 期望 字母数 尝试 说明
    local want="$1" len="$2" attempt="$3" desc="$4"
    TOTAL=$((TOTAL + 1))
    if addon_should_retry_long_sentence "$len" "$attempt"; then got=retry; else got=no; fi
    if [ "$got" = "$want" ]; then
        PASS=$((PASS + 1)); echo "  ok   $desc -> $got"
    else
        FAIL=$((FAIL + 1)); echo "  FAIL $desc 期望 $want 实际 $got (len=$len attempt=$attempt)"
    fi
}

check no    30 1 "短句首次失败不重试"
check no    53 1 "差一个字母不算长句"
check retry 54 1 "54 字母首次失败重试"
check retry 70 1 "超长句首次失败重试"
check no    54 2 "长句第二次失败不重试"
check no    54 3 "长句第三次失败不重试"
check no    80 0 "非法尝试次数不重试"
check no    "" 1 "空长度不重试"
check no    "abc" 1 "非法长度不重试"

echo "ADDON_RETRY_LIB_TEST $PASS/$TOTAL"
[ "$FAIL" -eq 0 ]
