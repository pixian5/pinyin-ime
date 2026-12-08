#!/bin/bash
# v0.9.344：同一 CI job 内重复门禁，补同宿样本。
#
# 默认 4 次：前 3 次追加 3 条同宿 history，第 4 次用这 3 条验证 host-match same；
# 0.9.349 起 host_name 进入阈值 key，前 3 次宿主样本不足，走 abs。
# 前 N-1 次关闭趋势记录，最后一次按原设置记录，保证每个 CI run 只多一条 CI 趋势行。
# 可用 GATE_REPEATS 覆盖次数；GATE_REPEATS=1 等价于原单次门禁。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

REPEATS="${GATE_REPEATS:-4}"
case "$REPEATS" in
  ''|*[!0-9]*) echo "GATE REPEAT FAIL: GATE_REPEATS=$REPEATS 非整数" >&2; exit 2 ;;
esac
if [ "$REPEATS" -lt 1 ]; then
  echo "GATE REPEAT FAIL: GATE_REPEATS 必须 >=1" >&2
  exit 2
fi

HISTORY="$ROOT/bench/perf-history.tsv"
history_rows() {
  awk 'NR > 1 && NF > 0 { n++ } END { print n + 0 }' "$HISTORY" 2>/dev/null || echo 0
}

BEFORE="$(history_rows)"
# 供 workflow 的导出步骤计算“本 run 新增了哪些 history 行”；本地跑可不设 RUNNER_TEMP。
if [ -n "${RUNNER_TEMP:-}" ] && [ -d "$RUNNER_TEMP" ]; then
  printf '%s\n' "$BEFORE" > "$RUNNER_TEMP/perf-history-before.txt"
fi

ORIG_TREND_RECORD="${PINYIN_IME_TREND_RECORD-__unset__}"
ENV_LABEL="${PINYIN_IME_GATE_ENV:-local}"
echo "GATE REPEAT START | repeats $REPEATS | history-before $BEFORE | env $ENV_LABEL" >&2
if [ "$REPEATS" -lt 4 ]; then
  echo "GATE REPEAT NOTE | repeats<4；同宿主样本可能不足 3 条，最后一条仍走 abs" >&2
fi

fails=0
for i in $(seq 1 "$REPEATS"); do
  if [ "$i" -lt "$REPEATS" ]; then
    export PINYIN_IME_TREND_RECORD=0
  else
    if [ "$ORIG_TREND_RECORD" = "__unset__" ]; then
      unset PINYIN_IME_TREND_RECORD
    else
      export PINYIN_IME_TREND_RECORD="$ORIG_TREND_RECORD"
    fi
  fi
  echo "GATE REPEAT | $i/$REPEATS | trend-record ${PINYIN_IME_TREND_RECORD:-default}" >&2
  bash scripts/gate-stable.sh
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fails=$((fails + 1))
    echo "GATE REPEAT WARN | $i/$REPEATS failed rc=$rc（继续采样）" >&2
  fi
done

AFTER="$(history_rows)"
ADDED=$((AFTER - BEFORE))
if [ "$ADDED" -lt 0 ]; then
  ADDED=0
fi
echo "GATE REPEAT SUMMARY | repeats $REPEATS | history +$ADDED | total $AFTER | fails $fails" >&2

if [ "$fails" -gt 0 ]; then
  exit 1
fi
