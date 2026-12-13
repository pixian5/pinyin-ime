#!/bin/bash
# v0.9.344：gate-repeat.sh 的离线自测。
# 用假 gate-stable 验证重复次数、history 行数、趋势开关只在最后一次恢复；
# 不跑真实 benchmark，不联网。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

case_4() {
  local dir="$TMP/four"
  mkdir -p "$dir/scripts" "$dir/bench" "$dir/run"
  cp "$ROOT/scripts/gate-repeat.sh" "$dir/scripts/gate-repeat.sh"
  printf 'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\n' > "$dir/bench/perf-history.tsv"

  # 假门禁：每调用一次追加 1 条 history，并记录当时的趋势开关值。
  cat > "$dir/scripts/gate-stable.sh" <<'FAKE'
#!/bin/bash
set -euo pipefail
printf '2026-12-08T00:00:00+08:00\t0.9.344\tdecode-gate\t2.000\t3.000\t0.000\t0.000\tci\t3.400\t11.76\tfake\t2\tfake-host\tfake|2\t0.10\tok\n' >> bench/perf-history.tsv
printf '%s\n' "${PINYIN_IME_TREND_RECORD-__unset__}" >> calls.log
exit "${FAKE_GATE_RC:-0}"
FAKE
  chmod +x "$dir/scripts/gate-stable.sh"

  set +e
  RUNNER_TEMP="$dir/run" GATE_REPEATS=4 PINYIN_IME_REPEAT_OUT="$dir/repeat.tsv" \
    bash "$dir/scripts/gate-repeat.sh" >"$dir/out" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "FAIL: four-repeat exit=$rc"
    sed -n '1,80p' "$dir/out"
    fail=1; return
  fi
  local rows
  rows="$(awk 'NR > 1 && NF > 0 {n++} END{print n+0}' "$dir/bench/perf-history.tsv")"
  if [ "$rows" -ne 4 ]; then
    echo "FAIL: four-repeat history rows=$rows expected=4"
    fail=1
  fi
  if [ "$(cat "$dir/run/perf-history-before.txt" 2>/dev/null || true)" != "0" ]; then
    echo "FAIL: baseline marker != 0"
    fail=1
  fi
  local calls
  calls="$(paste -sd, "$dir/calls.log" 2>/dev/null || true)"
  if [ "$calls" != "0,0,0,__unset__" ]; then
    echo "FAIL: trend calls=$calls expected=0,0,0,__unset__"
    fail=1
  fi
  local side_rows
  side_rows="$(awk 'NR > 1 && NF > 0 {n++} END{print n+0}' "$dir/repeat.tsv")"
  if [ "$side_rows" -ne 4 ]; then
    echo "FAIL: full-green sidecar rows=$side_rows expected=4"
    fail=1
  fi
  if ! grep -q 'GATE REPEAT SIDECAR | rows 4 | ok 4 | fail 0' "$dir/out"; then
    echo "FAIL: full-green sidecar 计数不对"
    fail=1
  fi
}

case_fail_rollback() {
  local dir="$TMP/fail"
  mkdir -p "$dir/scripts" "$dir/bench"
  cp "$ROOT/scripts/gate-repeat.sh" "$dir/scripts/gate-repeat.sh"
  printf 'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\n' > "$dir/bench/perf-history.tsv"

  # 假门禁：每次都追加一行；第 2 次返回 1，验证 gate-repeat 会回滚本次全部行。
  cat > "$dir/scripts/gate-stable.sh" <<'FAKE'
#!/bin/bash
set -euo pipefail
count=$(( $(cat calls.count 2>/dev/null || echo 0) + 1 ))
echo "$count" > calls.count
printf '2026-12-08T00:00:00+08:00\t0.9.351\tdecode-gate\t2.000\t3.000\t0.000\t0.000\tci\t3.400\t11.76\tfake\t2\tfake-host\tfake|2\t0.10\n' >> bench/perf-history.tsv
if [ "$count" -eq 2 ]; then exit 1; fi
exit 0
FAKE
  chmod +x "$dir/scripts/gate-stable.sh"

  set +e
  GATE_REPEATS=4 bash "$dir/scripts/gate-repeat.sh" >"$dir/out" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 1 ]; then
    echo "FAIL: fail-rollback exit=$rc expected=1"
    fail=1
  fi
  local rows
  rows="$(awk 'NR > 1 && NF > 0 {n++} END{print n+0}' "$dir/bench/perf-history.tsv")"
  if [ "$rows" -ne 0 ]; then
    echo "FAIL: fail-rollback rows=$rows expected=0"
    fail=1
  fi
  if ! grep -q 'GATE REPEAT ROLLBACK' "$dir/out"; then
    echo "FAIL: fail-rollback missing ROLLBACK"
    fail=1
  fi
  if ! grep -q 'history +0' "$dir/out"; then
    echo "FAIL: fail-rollback summary not +0"
    fail=1
  fi
}

# v0.9.372：失败回滚不能连 gate=fail 留痕一起撤。
case_fail_keep() {
  local dir="$TMP/failkeep"
  mkdir -p "$dir/scripts" "$dir/bench"
  cp "$ROOT/scripts/gate-repeat.sh" "$dir/scripts/gate-repeat.sh"
  printf 'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\n' > "$dir/bench/perf-history.tsv"

  # 假门禁：16 列，且 CPU 型号带空格（真实 history 就长这样，默认空白分隔会把一行折成 25 段）。
  # 第 2 次写 gate=fail 并返回 1，其余写 gate=ok 返回 0。
  cat > "$dir/scripts/gate-stable.sh" <<'FAKE'
#!/bin/bash
set -euo pipefail
count=$(( $(cat calls.count 2>/dev/null || echo 0) + 1 ))
echo "$count" > calls.count
printf '%s\n' "${PINYIN_IME_TREND_RECORD-__unset__}" >> calls.log
if [ "$count" -eq 2 ]; then
  printf '2026-12-10T00:00:00+08:00\t0.9.372\tdecode-gate\t2.000\t3.000\t0.000\t0.000\tci\t2.267\t-32.3\tAMD EPYC 9V45 96-Core Processor\t4\trunnervmdxvd2\trunnervmdxvd2|4\t0.10\tfail\n' >> bench/perf-history.tsv
  exit 1
fi
printf '2026-12-10T00:00:00+08:00\t0.9.372\tdecode-gate\t1.700\t2.000\t0.000\t0.000\tci\t2.267\t11.7\tAMD EPYC 9V45 96-Core Processor\t4\trunnervmdxvd2\trunnervmdxvd2|4\t0.10\tok\n' >> bench/perf-history.tsv
exit 0
FAKE
  chmod +x "$dir/scripts/gate-stable.sh"

  set +e
  GATE_REPEATS=4 bash "$dir/scripts/gate-repeat.sh" >"$dir/out" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 1 ]; then
    echo "FAIL: fail-keep exit=$rc expected=1"
    fail=1
  fi
  local rows gate ok_rows
  rows="$(awk 'NR > 1 && NF > 0 {n++} END{print n+0}' "$dir/bench/perf-history.tsv")"
  if [ "$rows" -ne 1 ]; then
    echo "FAIL: fail-keep rows=$rows expected=1（只留 fail 行）"
    fail=1
  fi
  gate="$(awk -F'\t' 'NR > 1 && NF >= 16 {print $16}' "$dir/bench/perf-history.tsv" | paste -sd, -)"
  if [ "$gate" != "fail" ]; then
    echo "FAIL: fail-keep gate=$gate expected=fail"
    fail=1
  fi
  ok_rows="$(awk -F'\t' 'NR > 1 && NF >= 16 && $16 == "ok" {n++} END{print n+0}' "$dir/bench/perf-history.tsv")"
  if [ "$ok_rows" -ne 0 ]; then
    echo "FAIL: fail-keep 残留 ok 行 $ok_rows"
    fail=1
  fi
  if ! grep -q 'kept fail 1' "$dir/out"; then
    echo "FAIL: fail-keep 缺少 kept fail 计数"
    fail=1
  fi
  if ! grep -q 'history +1' "$dir/out"; then
    echo "FAIL: fail-keep summary 不是 +1"
    fail=1
  fi
  local trend_calls
  trend_calls="$(paste -sd, "$dir/calls.log" 2>/dev/null || true)"
  if [ "$trend_calls" != "0,0,0,0" ]; then
    echo "FAIL: fail-keep trend calls=$trend_calls expected=0,0,0,0（前序失败后最后一次也不许写趋势）"
    fail=1
  fi
  if ! grep -q 'GATE REPEAT TREND | skipped | fails 1' "$dir/out"; then
    echo "FAIL: fail-keep 缺少 TREND skipped 说明"
    fail=1
  fi
}

# v0.9.393：回滚计数必须区分「本次保留」与「表里原有的行」。
# 0.9.392 在 CI 上 BEFORE=252 时报 `removed -251 rows / kept fail 255`，
# 其实是把全部老行当成 kept fail。这里预置 2 条老行验证真实增量。
case_fail_keep_with_history() {
  local dir="$TMP/failkeep-hist"
  mkdir -p "$dir/scripts" "$dir/bench"
  cp "$ROOT/scripts/gate-repeat.sh" "$dir/scripts/gate-repeat.sh"
  printf 'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\n' > "$dir/bench/perf-history.tsv"
  # 两条老 ok 行（BEFORE=2）
  printf '2026-12-09T00:00:00+08:00\t0.9.390\tdecode-gate\t1.700\t2.000\t0.000\t0.000\tci\t2.335\t11.7\tAMD EPYC 9V45 96-Core Processor\t4\trunnervmdxvd2\trunnervmdxvd2|4\t0.10\tok\n' >> "$dir/bench/perf-history.tsv"
  printf '2026-12-09T01:00:00+08:00\t0.9.390\tdecode-gate\t1.700\t2.000\t0.000\t0.000\tci\t2.335\t11.7\tAMD EPYC 9V45 96-Core Processor\t4\trunnervmdxvd2\trunnervmdxvd2|4\t0.10\tok\n' >> "$dir/bench/perf-history.tsv"

  # 第 2 次失败（写 fail），其余成功（写 ok）：4 条新增里只应保留 1 条 fail。
  cat > "$dir/scripts/gate-stable.sh" <<'FAKE'
#!/bin/bash
set -euo pipefail
count=$(( $(cat calls.count 2>/dev/null || echo 0) + 1 ))
echo "$count" > calls.count
if [ "$count" -eq 2 ]; then
  printf '2026-12-10T00:00:00+08:00\t0.9.392\tdecode-gate\t2.000\t3.000\t0.000\t0.000\tci\t2.335\t-4.9\tAMD EPYC 9V45 96-Core Processor\t4\trunnervmdxvd2\trunnervmdxvd2|4\t0.10\tfail\n' >> bench/perf-history.tsv
  exit 1
fi
printf '2026-12-10T00:00:00+08:00\t0.9.392\tdecode-gate\t1.661\t2.548\t0.000\t0.000\tci\t2.335\t-9.1\tAMD EPYC 9V45 96-Core Processor\t4\trunnervmdxvd2\trunnervmdxvd2|4\t0.10\tok\n' >> bench/perf-history.tsv
exit 0
FAKE
  chmod +x "$dir/scripts/gate-stable.sh"

  set +e
  GATE_REPEATS=4 PINYIN_IME_REPEAT_OUT="$dir/repeat.tsv" \
    bash "$dir/scripts/gate-repeat.sh" >"$dir/out" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 1 ]; then
    echo "FAIL: fail-keep-hist exit=$rc expected=1"
    fail=1
  fi
  local rows
  rows="$(awk 'NR > 1 && NF > 0 {n++} END{print n+0}' "$dir/bench/perf-history.tsv")"
  if [ "$rows" -ne 3 ]; then
    echo "FAIL: fail-keep-hist rows=$rows expected=3（2 老 + 1 fail）"
    fail=1
  fi
  if ! grep -q 'GATE REPEAT ROLLBACK | removed 3 rows | kept fail 1 | total 3 | fails 1' "$dir/out"; then
    echo "FAIL: fail-keep-hist ROLLBACK 计数不对"
    grep 'GATE REPEAT ROLLBACK' "$dir/out" || true
    fail=1
  fi
  if ! grep -q 'history +1' "$dir/out"; then
    echo "FAIL: fail-keep-hist summary 不是 +1"
    fail=1
  fi
  local side_rows side_gate
  side_rows="$(awk 'NR > 1 && NF > 0 {n++} END{print n+0}' "$dir/repeat.tsv")"
  side_gate="$(awk -F'\t' 'NR > 1 && NF >= 16 {print $16}' "$dir/repeat.tsv" | paste -sd, -)"
  if [ "$side_rows" -ne 4 ]; then
    echo "FAIL: fail-keep-hist sidecar rows=$side_rows expected=4（history 回滚不撤 sidecar）"
    fail=1
  fi
  if [ "$side_gate" != "ok,fail,ok,ok" ]; then
    echo "FAIL: fail-keep-hist sidecar gate=$side_gate expected=ok,fail,ok,ok"
    fail=1
  fi
  if ! grep -q 'GATE REPEAT SIDECAR | rows 4 | ok 3 | fail 1' "$dir/out"; then
    echo "FAIL: fail-keep-hist sidecar 计数不对"
    fail=1
  fi
}

case_zero() {
  local dir="$TMP/zero"
  mkdir -p "$dir/scripts" "$dir/bench"
  cp "$ROOT/scripts/gate-repeat.sh" "$dir/scripts/gate-repeat.sh"
  printf 'header\n' > "$dir/bench/perf-history.tsv"
  set +e
  GATE_REPEATS=0 bash "$dir/scripts/gate-repeat.sh" >"$dir/out" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 2 ]; then
    echo "FAIL: zero-repeat exit=$rc expected=2"
    fail=1
  fi
  if ! grep -q 'GATE_REPEATS 必须 >=1' "$dir/out"; then
    echo "FAIL: zero-repeat missing message"
    fail=1
  fi
}

case_4
case_fail_rollback
case_fail_keep
case_fail_keep_with_history
case_zero
if [ "$fail" -ne 0 ]; then
  echo "GATE_REPEAT_TEST FAIL"
  exit 1
fi
echo "GATE_REPEAT_TEST OK (5/5)"
