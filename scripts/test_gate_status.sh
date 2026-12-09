#!/bin/bash
# test_gate_status.sh — gate-status.sh 自测（v0.9.363）
#
# 只锁「输出契约」，不锁具体数字：宿主机型、history 行数每轮都在变，
# 断言数字就会变成第二个易碎门禁。这里检查：语法、用法、必需行存在、
# 缺 history/非法参数报错、--strict 下 CLI 不匹配 exit 3。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

PASS=0
FAIL=0

ok() { echo "  ✅ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ❌ $1 ${2:+($2)}"; FAIL=$((FAIL + 1)); }

echo "=== 1. 语法 ==="
if bash -n scripts/gate-status.sh 2>/dev/null; then ok "bash -n"; else bad "bash -n"; fi

echo "=== 2. --help ==="
OUT="$(bash scripts/gate-status.sh --help 2>&1)"
RC=$?
if [ "$RC" = "0" ] && grep -q "用法: bash scripts/gate-status.sh" <<< "$OUT"; then
    ok "--help exit 0 且含用法"
else
    bad "--help" "rc=$RC"
fi

echo "=== 3. 正常输出契约 ==="
OUT="$(bash scripts/gate-status.sh 2>&1)"
RC=$?
if [ "$RC" = "0" ]; then ok "exit 0"; else bad "exit 0" "rc=$RC"; fi
for key in "GATE STATUS |" "GATE STATUS HOST |" "GATE STATUS CLI |" "GATE STATUS HISTORY |" \
           "GATE STATUS THR |" "GATE STATUS BASE |" "GATE STATUS SPREAD |" ; do
    if grep -qF "$key" <<< "$OUT"; then ok "含 $key"; else bad "含 $key"; fi
done
# 结论行二选一：有 CLI 才 READY，无 CLI 必须 NOT-READY（CI 里没有 CLI，不能要求 READY）。
if grep -qE "^GATE STATUS (READY|NOT-READY) \\|" <<< "$OUT"; then
    ok "含结论行"
else
    bad "含结论行"
fi
# 分散度行：字段齐全且 n 与 BASE 的 baseline-n 一致（两行同源，不许各算一套）。
if grep -qE "^GATE STATUS SPREAD \| level (host|cpu-group|global-skip|none) \| n [0-9]+ \| min [0-9.]+ \| p25 [0-9.]+ \| med [0-9.]+ \| p75 [0-9.]+ \| max [0-9.]+ \| range [0-9.]+%$" <<< "$OUT"; then
    ok "SPREAD 行格式"
else
    bad "SPREAD 行格式"
fi
BASE_N="$(awk -F'baseline-n ' '/^GATE STATUS BASE \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
SP_N="$(awk -F'n ' '/^GATE STATUS SPREAD \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
if [ -n "$BASE_N" ] && [ "$BASE_N" = "$SP_N" ]; then
    ok "SPREAD n = BASE baseline-n ($BASE_N)"
else
    bad "SPREAD n = BASE baseline-n" "base=$BASE_N spread=$SP_N"
fi

# 自伤行：over 必落在 [0, n] 内，worst-margin 带正负号，state 只允许四值。
# 不锁具体数字：history 每轮都在长，锁数字等于造第二个易碎门禁。
if grep -qE "^GATE STATUS RISK \| level (host|cpu-group|global-skip|none) \| n [0-9]+ \| thr [0-9.]+ \| over-thr [0-9]+/[0-9]+ [0-9.]+% \| max [0-9.]+ \| worst-margin [-+][0-9.]+% \| state (ok|warn|high|none)$" <<< "$OUT"; then
    ok "RISK 行格式"
else
    bad "RISK 行格式"
fi
RK_N="$(awk -F'n ' '/^GATE STATUS RISK \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
RK_OVER="$(awk -F'over-thr ' '/^GATE STATUS RISK \|/{split($2,a,"/"); print a[1]}' <<< "$OUT")"
if [ -n "$RK_N" ] && [ "$RK_N" = "$SP_N" ] && [ -n "$RK_OVER" ] && [ "$RK_OVER" -le "$RK_N" ]; then
    ok "RISK n = SPREAD n 且 over <= n ($RK_OVER/$RK_N)"
else
    bad "RISK n/over 自洽" "risk_n=$RK_N spread_n=$SP_N over=$RK_OVER"
fi

# CLI 缺失时必须是 NOT-READY，不能假装 READY。
if grep -qF "GATE STATUS CLI |" <<< "$OUT" && ! grep -qF "GATE STATUS CLI | path  | version" <<< "$OUT"; then
    ok "CLI 行有 path/version"
else
    bad "CLI 行有 path/version"
fi

echo "=== 4. 缺 history 必须 exit 2 ==="
OUT="$(HISTORY=/tmp/definitely-missing-history.tsv bash scripts/gate-status.sh 2>&1)"
RC=$?
if [ "$RC" = "2" ] && grep -q "GATE STATUS FAIL: history 不存在" <<< "$OUT"; then
    ok "缺 history exit 2"
else
    bad "缺 history exit 2" "rc=$RC"
fi

echo "=== 5. 非法 --env 必须 exit 2 ==="
OUT="$(bash scripts/gate-status.sh --env bogus 2>&1)"
RC=$?
if [ "$RC" = "2" ] && grep -q "env 只能是 local 或 ci" <<< "$OUT"; then
    ok "非法 env exit 2"
else
    bad "非法 env exit 2" "rc=$RC"
fi

echo "=== 6. --strict 下 CLI 不匹配 exit 3 ==="
OUT="$(PINYIN_IME_CLI=/bin/true bash scripts/gate-status.sh --strict 2>&1)"
RC=$?
if [ "$RC" = "3" ] && grep -q "GATE STATUS NOT-READY" <<< "$OUT"; then
    ok "CLI unknown → exit 3"
else
    bad "CLI unknown → exit 3" "rc=$RC"
fi

echo ""
if [ "$FAIL" = "0" ]; then
    echo "GATE_STATUS_TEST OK ($PASS/$PASS)"
    exit 0
fi
echo "GATE_STATUS_TEST FAIL ($PASS pass / $FAIL fail)"
exit 1
