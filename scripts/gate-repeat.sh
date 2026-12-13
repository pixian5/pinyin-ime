#!/bin/bash
# v0.9.344：同一 CI job 内重复门禁，补同宿样本。
#
# 默认 4 次：前 3 次追加 3 条同宿 history，第 4 次用这 3 条验证 host-match same；
# 0.9.349 起 host_name 进入阈值 key，前 3 次宿主样本不足，走 abs。
# 前 N-1 次关闭趋势记录；最后一次仅在本轮此前全绿时按原设置记录。
# v0.9.421：只要前序有 fail，最后一次即使门禁绿也不写趋势——该 job 仍退出 1，
# 否则失败 job 会留下一条 gate=ok 的绿色趋势行，污染健康曲线。
# v0.9.422：修 addon 长句提前 dump 误红（见 test_runtime_fcitx5.sh）。
# v0.9.424：把逐次重复的完整 history 行抄到 PINYIN_IME_REPEAT_OUT 指定的 sidecar，
# 失败回滚后仍能看到 repeats N / ok K / fail F，避免 artifact 只剩 fail 行。
# 任何一次 fail 都会在结束时回滚本次新增 history，避免失败门禁的（部分）样本
# 进入下一次重复的阈值窗口；逐次指标仍保留在 bench/perf-runs 和 job 日志里。
# v0.9.372：回滚只撤「非 fail 行」。0.9.370 起失败本身会写一条 gate=fail 留痕，
# 而选样侧（sample_usable）已按 gate 列剔除，fail 行不可能污染阈值窗口；整文件
# 还原只会把唯一会失败的场景（CI）里的留痕一起抹掉，等于白写。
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
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# v0.9.424：失败 job 会回滚本次新增的绿行，只留下 gate=fail 留痕，
# 于是 4 次重复的门禁结果在 artifact 里只剩「失败的那几条」。这里把逐次
# 新增的 history 行先抄一份 sidecar，和 history 是否回滚解耦：artifact 里
# 能看到 repeats 4 / ok 2 / fail 2 的完整分布，而不是只剩 2 条 fail。
REPEAT_OUT="${PINYIN_IME_REPEAT_OUT:-}"
REPEAT_ROWS="$TMP/perf-repeat-rows.tsv"
: > "$REPEAT_ROWS"
HISTORY_EXISTED=0
if [ -f "$HISTORY" ]; then
  HISTORY_EXISTED=1
fi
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
  # v0.9.421：只要前序重复已失败，最后一次即使门禁绿也不记趋势。
  # 该 job 最终仍因 fails 退出 1，history 只留 fail 行；若最后一次照常写趋势，
  # 会出现「失败 job 的 artifact 里有一条 gate ok 的绿色趋势行」，污染健康曲线。
  if [ "$i" -lt "$REPEATS" ] || [ "$fails" -gt 0 ]; then
    export PINYIN_IME_TREND_RECORD=0
  else
    if [ "$ORIG_TREND_RECORD" = "__unset__" ]; then
      unset PINYIN_IME_TREND_RECORD
    else
      export PINYIN_IME_TREND_RECORD="$ORIG_TREND_RECORD"
    fi
  fi
  echo "GATE REPEAT | $i/$REPEATS | trend-record ${PINYIN_IME_TREND_RECORD:-default}" >&2
  before_i="$(history_rows)"
  bash scripts/gate-stable.sh
  rc=$?
  after_i="$(history_rows)"
  if [ "$after_i" -gt "$before_i" ]; then
    tail -n "$((after_i - before_i))" "$HISTORY" >> "$REPEAT_ROWS"
  elif [ "$REPEAT_OUT" != "" ]; then
    # gate-stable 在写 history 前就失败时不会有行；sidecar 里留一条显式提示，
    # 避免「repeats 4 但 sidecar rows 3」被误读成丢失。
    echo "GATE REPEAT SIDECAR | $i/$REPEATS | no new history row | rc=$rc" >&2
  fi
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
if [ "$fails" -gt 0 ]; then
  RAW_ADDED=$ADDED
  # 保留表头与原始行，末尾新增行里只留 gate=fail（第 16 列）；ok/unknown 一律撤掉。
  # 旧 history 没有第 16 列，NF>=16 不成立，等价于旧版整文件还原。
  # 必须 -F'\t'：CPU 型号与 host 列本身带空格（如 "AMD EPYC 9V45 96-Core Processor"），
  # 用默认空白分隔会把一行折成 25 个字段，$16 就取到 "2" 之类的东西，fail 行全部漏判。
  awk -F'\t' -v keep="$BEFORE" '
    NR == 1 { print; next }
    NF == 0 { next }
    { n++ }
    n <= keep { print; next }
    NF >= 16 && tolower($16) == "fail" { print }
  ' "$HISTORY" > "$TMP/perf-history.keep.tsv"
  KEPT_ROWS="$(awk 'NR > 1 && NF > 0 { n++ } END { print n + 0 }' "$TMP/perf-history.keep.tsv")"
  if [ "$HISTORY_EXISTED" -eq 1 ] || [ "$KEPT_ROWS" -gt 0 ]; then
    cp "$TMP/perf-history.keep.tsv" "$HISTORY"
  else
    rm -f "$HISTORY"
  fi
  AFTER="$(history_rows)"
  ADDED=$((AFTER - BEFORE))
  if [ "$ADDED" -lt 0 ]; then
    ADDED=0
  fi
  # KEPT_ROWS 是「表头之外的全部行」（含 BEFORE 老行），不是本次保留的 fail 行数。
  # 0.9.392 之前把两者混着算，CI 上 BEFORE=252 时报出 `removed -251 rows`（负数），
  # 看起来像回滚反而加行。这里拆成 kept-new（本次保留）与 removed（本次撤掉）。
  KEPT_NEW=$((KEPT_ROWS - BEFORE))
  if [ "$KEPT_NEW" -lt 0 ]; then
    KEPT_NEW=0
  fi
  echo "GATE REPEAT ROLLBACK | removed $((RAW_ADDED - KEPT_NEW)) rows | kept fail $KEPT_NEW | total $AFTER | fails $fails" >&2
fi

# v0.9.424：sidecar 在 history 回滚之后写，内容来自 REPEAT_ROWS（回滚前逐次抄下的行），
# 因此失败 job 也能保留完整 4 次分布。只做取证，不参与阈值/判定，也不并入 history。
SIDE_N="$(awk 'NF > 0 { n++ } END { print n + 0 }' "$REPEAT_ROWS")"
SIDE_OK="$(awk -F'\t' 'NF >= 16 && tolower($16) == "ok" { n++ } END { print n + 0 }' "$REPEAT_ROWS")"
SIDE_FAIL="$(awk -F'\t' 'NF >= 16 && tolower($16) == "fail" { n++ } END { print n + 0 }' "$REPEAT_ROWS")"
if [ "$REPEAT_OUT" != "" ]; then
  mkdir -p "$(dirname "$REPEAT_OUT")"
  {
    if [ -f "$HISTORY" ]; then
      head -n 1 "$HISTORY"
    fi
    cat "$REPEAT_ROWS"
  } > "$REPEAT_OUT"
  echo "GATE REPEAT SIDECAR | rows $SIDE_N | ok $SIDE_OK | fail $SIDE_FAIL | path $REPEAT_OUT" >&2
else
  echo "GATE REPEAT SIDECAR | skipped | PINYIN_IME_REPEAT_OUT not set" >&2
fi
echo "GATE REPEAT SUMMARY | repeats $REPEATS | history +$ADDED | total $AFTER | fails $fails" >&2

if [ "$fails" -gt 0 ]; then
  echo "GATE REPEAT TREND | skipped | fails $fails（失败 job 不写绿色趋势行）" >&2
  exit 1
fi
