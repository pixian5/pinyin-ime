#!/bin/bash
# ci-red-attrib.sh 的自测（v0.9.453）：正常路径、缺标定退化、找不到 run 退化、CI 接线。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TOTAL=0
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { # 说明 条件命令...
    TOTAL=$((TOTAL + 1))
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}

check "脚本可执行" test -x scripts/ci-red-attrib.sh
check "脚本语法" bash -n scripts/ci-red-attrib.sh

OUT1="$(bash scripts/ci-red-attrib.sh 2>&1)"
TOTAL=$((TOTAL + 1))
if printf '%s' "$OUT1" | grep -q '^GATE RED ATTRIB |'; then
    ok "无参数：输出一行归因"
else
    bad "无参数：输出一行归因"; printf '%s\n' "$OUT1" | tail -3
fi

TOTAL=$((TOTAL + 1))
if printf '%s' "$OUT1" | grep -q 'hint '; then
    ok "无参数：带 hint 分档"
else
    bad "无参数：带 hint 分档"
fi

# 指定一个不存在的 run，必须退化到最近一次红跑，且退出码仍为 0。
OUT2="$(bash scripts/ci-red-attrib.sh 999999999 1 2>&1)"
RC2=$?
TOTAL=$((TOTAL + 1))
if [ "$RC2" -eq 0 ] && printf '%s' "$OUT2" | grep -q '^GATE RED ATTRIB |'; then
    ok "找不到 run：退化并退出 0"
else
    bad "找不到 run：退化并退出 0（rc=$RC2）"; printf '%s\n' "$OUT2" | tail -3
fi

# 退化必须显式标记（v0.9.459）：否则日志里那一行看起来就是本 run 的归因。
# 0.9.458 的 build-eval 是 ci_static 红、门禁没跑，日志默默打出了上一个红跑的归因。
TOTAL=$((TOTAL + 1))
if printf '%s' "$OUT2" | grep -q '^CI RED ATTRIB | 本 run 未进 history'; then
    ok "退化时说明不是本 run"
else
    bad "退化时未说明原因"; printf '%s\n' "$OUT2" | tail -3
fi
TOTAL=$((TOTAL + 1))
if printf '%s' "$OUT2" | grep -q '^GATE RED ATTRIB | fallback |'; then
    ok "退化行归因带 fallback 前缀"
else
    bad "退化行未标 fallback"; printf '%s\n' "$OUT2" | tail -3
fi

TOTAL=$((TOTAL + 1))
if printf '%s' "$OUT2" | grep -q 'FAIL'; then
    bad "找不到 run：日志不出现 FAIL"
else
    ok "找不到 run：日志不出现 FAIL"
fi

# CI 接线：build-eval 失败时必须调它。
# v0.9.537：托管 CI 已移除（3581e28），yml 不在时这条没有校验对象，跳过一次而不是判红——
# 判红会让「本地唯一门禁」永远显示红，把真正的失败藏起来。yml 恢复后自动重新校验。
TOTAL=$((TOTAL + 1))
if [ ! -f .github/workflows/ci.yml ]; then
    ok "CI：无托管 CI（跳过接线校验）"
elif grep -q 'name: Attribute red run' .github/workflows/ci.yml \
   && grep -q 'bash scripts/ci-red-attrib.sh' .github/workflows/ci.yml; then
    ok "CI：失败步骤已接线"
else
    bad "CI：失败步骤已接线"
fi

echo "CI_RED_ATTRIB_TEST $PASS/$TOTAL"
[ "$FAIL" -eq 0 ]