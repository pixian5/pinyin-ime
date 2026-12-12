#!/bin/bash
# v0.9.379：merge-history.sh 的离线自测。
# 重点覆盖 0.9.379 的修复：artifact 带整份 history 时，
# 本地已有的老行（env=`-`、cpu/host 为空）不该再被校验成非法新行。
# 所有行都用 printf 的 \t 转义拼接，避免字面制表符在复制/编辑中被折叠。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

H17_FORMAT='timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\n'
# v0.9.403：19 列新表头/新行，末列 run_id。
H19_FORMAT='timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id\n'
H16_FORMAT='timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\n'
# 老行：env 为 `-`、cpu_model / cpu_cores / host_name / host 全空（0.9.29x 的 ipc/core 行）
LEGACY_FORMAT='2026-12-05T19:34:18.907+08:00\t0.9.292\tipc\t21.462\t30.873\t33.856\t20.622\t-\t0.000\t0.000\t\t\t\t\t-\tunknown\tunknown\n'
NEW_FORMAT='2026-12-10T20:42:13+00:00\t0.9.378\tdecode-gate\t2.156\t3.036\t0.000\t0.000\tci\t3.793\t43.1\tAMD EPYC 9V74\t4\trunnervmdxvd2\trunner|4\t0.20\tok\tratio\n'
NEW19_FORMAT='2026-12-12T08:00:00+00:00\t0.9.402\tdecode-gate\t1.900\t2.050\t0.000\t0.000\tci\t2.150\t4.7\tAMD EPYC 9V45\t4\trunnervmdxvd2\trunner|4\t0.20\tok\tratio\thost\t48952913335\n'
BADC_FORMAT='2026-12-10T20:43:03+00:00\t0.9.378\tdecode-gate\tabc\t3.036\t0.000\t0.000\tci\t3.793\t43.1\tAMD EPYC 9V74\t4\trunnervmdxvd2\trunner|4\t0.20\tok\tratio\n'

row() { printf "$@"; }
header() { printf "$H17_FORMAT"; }
header16() { printf "$H16_FORMAT"; }

make_case() {
  local dir="$1"
  mkdir -p "$dir"
  { header; printf "$LEGACY_FORMAT"; } > "$dir/history.tsv"
}

rows() { awk 'NF && $0 !~ /^#/' "$1" | wc -l | awk '{print $1 - 1}'; }

case_run_id_reuse() {
  # GitHub Actions 重跑 attempt 会复用 run_id；同 run_id 的新时间戳不能被静默追加。
  local dir="$TMP/ridreuse" rc=0
  mkdir -p "$dir"
  { printf "$H19_FORMAT"; printf "$NEW19_FORMAT"; } > "$dir/history.tsv"
  {
    printf "$H19_FORMAT"
    printf '2026-12-12T09:00:00+00:00\t0.9.402\tdecode-gate\t1.900\t3.000\t0.000\t0.000\tci\t2.150\t4.7\tAMD EPYC 9V45\t4\trunnervmdxvd2\trunner|4\t0.20\tok\tratio\thost\t48952913335\n'
  } > "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  local n; n="$(rows "$dir/history.tsv")"
  if [ "$rc" -ne 2 ] || [ "$n" -ne 1 ] || ! grep -q 'run_id 48952913335' "$dir/out"; then
    echo "FAIL: 同 run_id 重跑混入 rc=$rc rows=$n"; sed -n '1,4p' "$dir/out"; fail=1
  fi
}

case_append() {
  local dir="$TMP/append" rc=0
  make_case "$dir"
  { header; printf "$NEW_FORMAT"; } > "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  local n; n="$(rows "$dir/history.tsv")"
  if [ "$rc" -ne 0 ] || [ "$n" -ne 2 ] || ! grep -q 'added 1' "$dir/out"; then
    echo "FAIL: 正常追加 rc=$rc rows=$n"; sed -n '1,3p' "$dir/out"; fail=1
  fi
}

case_snapshot_with_legacy() {
  # artifact = 整份 history（含老行）+ 1 条新行：老行去重后不该进校验
  local dir="$TMP/snap" rc=0
  make_case "$dir"
  { header; printf "$LEGACY_FORMAT"; printf "$NEW_FORMAT"; } > "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  local n; n="$(rows "$dir/history.tsv")"
  if [ "$rc" -ne 0 ] || [ "$n" -ne 2 ]; then
    echo "FAIL: 整份快照合并 rc=$rc rows=$n"; sed -n '1,3p' "$dir/out"; fail=1
  fi
}

case_new_bad_numeric() {
  # 新行本身坏掉时仍必须失败（去重不能变成放宽校验）
  local dir="$TMP/bad" rc=0
  make_case "$dir"
  { header; printf "$BADC_FORMAT"; } > "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  if [ "$rc" -ne 2 ] || ! grep -q 'numeric column is not numeric' "$dir/out"; then
    echo "FAIL: 坏新行 rc=$rc"; sed -n '1,3p' "$dir/out"; fail=1
  fi
}

case_legacy16_backfill() {
  local dir="$TMP/h16" rc=0
  make_case "$dir"
  {
    header16
    printf '2026-12-09T10:00:00+00:00\t0.9.373\tdecode-gate\t2.000\t3.000\t0.000\t0.000\tci\t3.480\t15.0\tAMD EPYC 9V74\t4\trunnervmdxvd2\trunner|4\t0.10\tok\n'
  } > "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  local judge; judge="$(awk -F'\t' 'NR>1{print $17}' "$dir/history.tsv" | tail -1)"
  if [ "$rc" -ne 0 ] || [ "$judge" != "unknown" ]; then
    echo "FAIL: 16 列 artifact 补 judge 失败 rc=$rc judge=$judge"; sed -n '1,3p' "$dir/out"; fail=1
  fi
}

case_bad_judge() {
  local dir="$TMP/judge" rc=0
  make_case "$dir"
  { header; printf "$NEW_FORMAT"; } > "$dir/art.tsv"
  sed -i 's/\tratio$/\tbogus/' "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  if [ "$rc" -ne 2 ] || ! grep -q 'judge 非法' "$dir/out"; then
    echo "FAIL: 非法 judge rc=$rc"; sed -n '1,3p' "$dir/out"; fail=1
  fi
}

case_run_id_19() {
  # v0.9.403：19 列 artifact 的 run_id 必须原样落库，不能被当成未知列丢掉。
  local dir="$TMP/rid" rc=0
  make_case "$dir"
  { printf "$H19_FORMAT"; printf "$NEW19_FORMAT"; } > "$dir/art.tsv"
  bash "$ROOT/scripts/merge-history.sh" "$dir/art.tsv" --history "$dir/history.tsv" > "$dir/out" 2>&1 || rc=$?
  local rid; rid="$(awk -F'\t' 'NR>1{print $19}' "$dir/history.tsv" | tail -1)"
  if [ "$rc" -ne 0 ] || [ "$rid" != "48952913335" ]; then
    echo "FAIL: 19 列 artifact run_id 丢失 rc=$rc run_id=$rid"; sed -n '1,3p' "$dir/out"; fail=1
  fi
}

case_append
case_snapshot_with_legacy
case_new_bad_numeric
case_legacy16_backfill
case_bad_judge
case_run_id_19
case_run_id_reuse

if [ "$fail" -ne 0 ]; then
  echo "MERGE_HISTORY_TEST FAIL"
  exit 1
fi
echo "MERGE_HISTORY_TEST OK (7/7)"
