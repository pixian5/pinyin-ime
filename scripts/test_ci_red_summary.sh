#!/usr/bin/env bash
# ci-red-summary.sh 单测（v0.9.526）
#
# 这个脚本只往 Step Summary 写只读结论，任何情况都不能拖红 job：
#   1. history 为空 → 一行「取证跳过」，退出 0；
#   2. 无红 → 明说「无红」，不编造 run；
#   3. 有红且有 superseded → 同时给结论行与跳过条数；
#   4. 输出必须是 markdown 小节（`### `）+ bullet（`- `），否则 Step Summary 里渲染成一坨；
#   5. v0.9.528：窗口内每条红都被同 run 更晚的全绿 attempt 覆盖 → 仍要明说「无红」，并说清跳过了几条；
#   6. v0.9.532：run 审计（attempts / run-red / superseded / 最近 run）也进 summary，且跟着 HISTORY 走。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
SCRIPT="scripts/ci-red-summary.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

checks=0
fails=0
expect() {
    checks=$((checks + 1))
    if [ "$1" = "1" ]; then echo "PASS $2"; else echo "FAIL $2"; fails=$((fails + 1)); fi
}

HEADER=$'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata'
# 一行红（p95 4.30 > 4.0）+ 一行绿，用来验「有红」形态。
printf '%s\n2026-12-21T00:00:00+00:00\t0.9.526\tdecode-ci\t2.000\t4.300\t0.000\t0.000\tci\t4.000\t-7.50\tCPU-A\t4\th\t\t0.5\tfail\tabs\thost\n2026-12-21T00:10:00+00:00\t0.9.526\tdecode-ci\t2.000\t3.000\t0.000\t0.000\tci\t4.000\t25.00\tCPU-A\t4\th\t\t0.5\tok\tabs\thost\n' "$HEADER" > "$TMP/red.tsv"
printf '%s\n2026-12-21T00:10:00+00:00\t0.9.526\tdecode-ci\t2.000\t3.000\t0.000\t0.000\tci\t4.000\t25.00\tCPU-A\t4\th\t\t0.5\tok\tabs\thost\n' "$HEADER" > "$TMP/green.tsv"
: > "$TMP/empty.tsv"

OUT_RED="$(HISTORY="$TMP/red.tsv" bash "$SCRIPT" 2>&1)"
OUT_GREEN="$(HISTORY="$TMP/green.tsv" bash "$SCRIPT" 2>&1)"
OUT_EMPTY="$(HISTORY="$TMP/empty.tsv" bash "$SCRIPT" 2>&1)"
# 全被覆盖：5080:1 红 → 5080:2 全绿。旧脚本此时精确比对 `none | red 0` 失败，「无红」这句话会消失。
HEADER20="${HEADER}"$'\trun_id\trun_attempt'
printf '%s\n2026-12-21T09:00:00+00:00\t0.9.528\tdecode-ci\t2.000\t4.400\t0.000\t0.000\tci\t4.000\t-10.00\tCPU-B\t4\th\t\t0.5\tfail\tabs\thost\t5080\t1\n2026-12-21T09:30:00+00:00\t0.9.528\tdecode-ci\t2.000\t3.100\t0.000\t0.000\tci\t4.000\t22.50\tCPU-B\t4\th\t\t0.5\tok\tabs\thost\t5080\t2\n' "$HEADER20" > "$TMP/superseded.tsv"
OUT_SUP="$(HISTORY="$TMP/superseded.tsv" bash "$SCRIPT" 2>&1)"

expect "$(printf '%s' "$OUT_RED" | grep -q '^### 最近一次红' && echo 1 || echo 0)" "输出 markdown 小节标题"
expect "$(printf '%s' "$OUT_RED" | grep -q '^- `' && echo 1 || echo 0)" "有红时打一条结论 bullet"
expect "$(printf '%s' "$OUT_GREEN" | grep -q '无红' && echo 1 || echo 0)" "无红时明说无红"
expect "$(printf '%s' "$OUT_EMPTY" | grep -q '取证跳过' && echo 1 || echo 0)" "history 为空时给「取证跳过」"
expect "$(printf '%s' "$OUT_SUP" | grep -q '无红' && echo 1 || echo 0)" "全被覆盖时仍明说无红（不因带 superseded 尾巴而丢）"
expect "$(printf '%s' "$OUT_SUP" | grep -q '窗口内曾有 1 次红' && echo 1 || echo 0)" "全被覆盖时说清跳过了几条"
expect "$(printf '%s' "$OUT_RED" | grep -q '^- run 审计：`attempts 1 / attempt-red 1 / runs 1 / run-red 1 / superseded 0`' && echo 1 || echo 0)" \
    "有红时带 run 审计一行（attempts/run-red/superseded）"
expect "$(printf '%s' "$OUT_SUP" | grep -q 'run-red 0 / superseded 1' && echo 1 || echo 0)" \
    "run 审计跟随 HISTORY（夹具里 a1 红被 a2 覆盖 → run-red 0 / superseded 1）"
# v0.9.542：无托管 CI 时必须明说「这些是历史记录」，否则 reader 会把旧 run 当新 run 读。
expect "$(printf '%s' "$OUT_RED" | grep -q '不会再有新样本' && echo 1 || echo 0)" \
    "无托管 CI 时头部说明 run 是历史记录"
touch "$TMP/fake-ci.yml"
OUT_WITH_CI="$(HISTORY="$TMP/red.tsv" PINYIN_IME_CI_YML="$TMP/fake-ci.yml" bash "$SCRIPT" 2>&1)"
expect "$(printf '%s' "$OUT_WITH_CI" | grep -q '不会再有新样本' && echo 0 || echo 1)" \
    "有 CI 工作流文件时不打「历史记录」说明"
OUT_NOTE_OFF="$(HISTORY="$TMP/red.tsv" PINYIN_IME_NO_CI_NOTE=0 bash "$SCRIPT" 2>&1)"
expect "$(printf '%s' "$OUT_NOTE_OFF" | grep -q '不会再有新样本' && echo 0 || echo 1)" \
    "PINYIN_IME_NO_CI_NOTE=0 可关掉该说明"

# 退出码必须恒为 0：探针/报表可以挂，但不能把红跑变成「因取证而红」。
HISTORY="$TMP/red.tsv" bash "$SCRIPT" >/dev/null 2>&1
expect "$( [ "$?" = "0" ] && echo 1 || echo 0 )" "退出码恒为 0（不拖红 job）"

if [ "$fails" -ne 0 ]; then
    echo "CI_RED_SUMMARY_TEST FAIL $fails/$checks"
    exit 1
fi
echo "CI_RED_SUMMARY_TEST $checks/$checks OK"
