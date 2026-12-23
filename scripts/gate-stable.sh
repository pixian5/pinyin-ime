#!/bin/bash
# 自适应 decode 门禁：先采 3 次；全 <80% 阈值直接 fast-pass；
# 其余情况补到 GATE_SAMPLES（默认 10）取中位数，不在 3 个样本上 early-fail。
# 单次采样用 gate-decode.js --defer-abs，避免一次离群 p95 直接判红；
# 相对收益/候选差异仍在每次采样里硬失败。v0.9.370 起门禁失败行也写 history
# （第 16 列 gate=fail）留痕，但基线选样一律剔除，防止坏样本被当 bootstrap；
# 只想留旧行为（失败不落盘）用 PINYIN_IME_HISTORY_FAIL=0。
# 本地 full/10 次/任意判定（abs|relative|ratio，thr 记当次真值）会把稳定中位追加到 bench/perf-trend.tsv；
# CI 任意 thr 的 relative/abs 行写 bench/perf-trend-ci.tsv，比较时按 thr_ms 分组；
# PINYIN_IME_TREND_GROUP=0 时 CI 只记 thr=4.0（回到 0.9.341 及以前的口径）；
# PINYIN_IME_TREND_RECORD=0 可关闭全部趋势记录（见 scripts/perf_trend.py）。
#
# 用法：
#   npm run --silent gate:decode          # 默认稳定模式
#   npm run --silent gate:decode -- --fast  # 单次自查
#   GATE_SAMPLES=20 GATE_STABLE_WARMUP=1 GATE_STABLE_CPU=1 npm run --silent gate:stable
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RUNS="${GATE_SAMPLES:-${GATE_STABLE_RUNS:-10}}"
RUNS_DIR="$ROOT/bench/perf-runs"
mkdir -p "$RUNS_DIR"
RUNS_TS="$(date -u +%Y%m%dT%H%M%SZ)"
RUNS_FILE="$RUNS_DIR/$RUNS_TS.tsv"
if [ -e "$RUNS_FILE" ]; then RUNS_FILE="$RUNS_DIR/$RUNS_TS-$$.tsv"; fi
HOST_CPU_MODEL="$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
HOST_NPROC="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)"
HOST_MEMTOTAL="$(awk -F': ' '/^MemTotal:/{v=$2; sub(/^[ \t]+/, "", v); print v; exit}' /proc/meminfo 2>/dev/null)"
HOST_FP="${HOST_CPU_MODEL:-unknown}|${HOST_NPROC}|${HOST_MEMTOTAL:-unknown}"
LOAD1="$(awk '{print $1; exit}' /proc/loadavg 2>/dev/null)"
LOAD1="${LOAD1:-unknown}"

# 机型校验：拒绝静态 /proc 副本或错误机型进入采样。
# 例如 chroot 里未挂载实时 /proc 时，cpuinfo/uptime 可能停留在旧宿主，
# 导致 host-key 阈值匹配到另一台机器。PINYIN_IME_EXPECT_CPU/
# PINYIN_IME_EXPECT_CORES 可再钉死期望机型。
# v0.9.646：允许显式放宽 /proc/uptime 偏差（PINYIN_IME_MAX_UPTIME_SKEW，默认不动=120s）。
# 用途只有一个：在 **chroot 内**采样（chroot 不重启内核，/proc/uptime 必然是静态副本，
# 偏差恒超 120s → 永远 exit 3，chroot 侧从此没法记趋势）。放宽是**显式**的：设了这个变量
# 就等于承认「我接受 /proc 可能是副本」，而不是让脚本自己猜。宿主机上不要设。
SKEW_ARGS=()
if [ -n "${PINYIN_IME_MAX_UPTIME_SKEW:-}" ]; then
  SKEW_ARGS=(--max-uptime-skew "$PINYIN_IME_MAX_UPTIME_SKEW")
fi
if ! MODEL_LINE="$(python3 "$ROOT/scripts/check_host_model.py" \
    --cpu "$HOST_CPU_MODEL" --cores "$HOST_NPROC" --mem "$HOST_MEMTOTAL" \
    --host-fp "$HOST_FP" ${SKEW_ARGS[@]+"${SKEW_ARGS[@]}"} 2>&1)"; then
  echo "GATE STABLE FAIL: 机型校验未通过，拒绝采样 | $MODEL_LINE" >&2
  exit 3
fi
echo "GATE MODEL | $MODEL_LINE" >&2

# CLI 版本校验：history 的 version 取自 VERSION 文件，若跑的是旧二进制会把样本记错版本。
if ! "$ROOT/scripts/check_cli_version.sh"; then
  echo "GATE STABLE FAIL: CLI 版本与 VERSION 不一致，拒绝采样" >&2
  exit 3
fi

printf 'run_idx\tp95_ms\tts\n' > "$RUNS_FILE"
printf 'HOST\t%s\n' "$HOST_FP" >> "$RUNS_FILE"
printf 'LOAD\t%s\n' "$LOAD1" >> "$RUNS_FILE"
echo "GATE RUNS | file $RUNS_FILE | host $HOST_FP | load1 $LOAD1" >&2

prune_runs() {
  find "$RUNS_DIR" -maxdepth 1 -type f -name '*.tsv' -printf '%T@ %p\n' \
    | sort -rn | awk 'NR > 50 {print $2}' \
    | while IFS= read -r old; do rm -f -- "$old"; done
}
prune_runs
WARMUP="${GATE_STABLE_WARMUP:-1}"
CPU="${GATE_STABLE_CPU:-1}"
ENV_LABEL="${PINYIN_IME_GATE_ENV:-local}"
if [ -z "${PINYIN_IME_GATE_ENV:-}" ] && [ "${CI:-}" = "true" ]; then
  ENV_LABEL=ci
fi
THRESHOLD_CONFIG="${PINYIN_IME_THRESHOLD_CONFIG:-$ROOT/bench/perf/thresholds.json}"
export PINYIN_IME_THRESHOLD_CONFIG="$THRESHOLD_CONFIG"
if ! THRESHOLD_SHELL="$(python3 "$ROOT/scripts/perf_thresholds.py" --config "$THRESHOLD_CONFIG" --shell 2>&1)"; then
  echo "GATE STABLE FAIL: 阈值配置不可用 | $THRESHOLD_SHELL" >&2
  exit 2
fi
eval "$THRESHOLD_SHELL"
# v0.9.375：模式解析统一收在 lib_gate_mode.sh（显式 env > ci_mode > ratio）。
# shellcheck source=scripts/lib_gate_mode.sh
. "$ROOT/scripts/lib_gate_mode.sh"
export TREND_THR_MS TREND_MIN_RUNS LOCAL_MARGIN_WARN_PCT CI_MARGIN_WARN_PCT CAP_MS
ABS_THR="${PINYIN_IME_DECODE_ABS_INC_MS:-$LOCAL_ABS_MS}"
ABS_CI_THR="${PINYIN_IME_GATE_CI_ABS_MS:-$CI_ABS_MS}"
REL_FACTOR="${PINYIN_IME_GATE_REL_FACTOR:-$RELATIVE_FACTOR}"
ABS_CAP="${PINYIN_IME_GATE_ABS_CAP_MS:-$CAP_MS}"
GUARD_MS="${PINYIN_IME_GATE_GUARD_MS:-$RELATIVE_GUARD_MS}"
GATE_MODE_ENV="$(gate_effective_mode "$ENV_LABEL")"
RATIO_FACTOR="${PINYIN_IME_GATE_RATIO_FACTOR:-$RATIO_FACTOR}"
RATIO_GLOBAL="${PINYIN_IME_GATE_RATIO_GLOBAL:-$RATIO_GLOBAL_FALLBACK}"
RATIO_GLOBAL_ARGS=()
if [ "$RATIO_GLOBAL" = "1" ]; then RATIO_GLOBAL_ARGS=(--ratio-global); fi
echo "GATE THRESHOLD PROFILE | local-abs $ABS_THR | ci-abs $ABS_CI_THR | guard $GUARD_MS | cap $ABS_CAP | factor $REL_FACTOR | ratio-factor $RATIO_FACTOR | baseline-stat ${BASELINE_STAT:-median} | ratio-global $RATIO_GLOBAL | trend $TREND_THR_MS | ci-mode ${CI_MODE:--} | mode $GATE_MODE_ENV" >&2

case "$RUNS" in ''|*[!0-9]*) echo "GATE STABLE FAIL: RUNS=$RUNS 非整数" >&2; exit 2;; esac
case "$WARMUP" in ''|*[!0-9]*) echo "GATE STABLE FAIL: WARMUP=$WARMUP 非整数" >&2; exit 2;; esac
if [ "$RUNS" -lt 3 ]; then echo "GATE STABLE FAIL: RUNS 必须 >=3（自适应最少 3 次）" >&2; exit 2; fi

CMD=(node bench/perf/gate-decode.js --defer-abs)
CPU_LABEL="$CPU"
if [ -n "$CPU" ] && command -v taskset >/dev/null 2>&1; then
  CMD=(taskset -c "$CPU" "${CMD[@]}")
else
  CPU_LABEL="none"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# v0.9.389：数据口径归一。PINYIN_IME_GATE_DATA=chroot 表示包装脚本把 chroot 的
# 参考 lm/dict 作为位置参数 pin 给 CLI；host/default/空 = CLI 自解析（本机宿主数据）。
# 这个值要同时做两件事：① 进 history 第 18 列，事后能分清基线是哪套数据测的；
# ② 传给 gate-threshold.py 选基线，避免 host 与 chroot 的样本混进同一个中位数。
GATE_DATA_RAW="${PINYIN_IME_GATE_DATA:-host}"
case "$GATE_DATA_RAW" in
  chroot) DATA_MODE=chroot ;;
  host|default|"") DATA_MODE=host ;;
  *) echo "GATE STABLE FAIL: PINYIN_IME_GATE_DATA 非法: $GATE_DATA_RAW（host|chroot）" >&2; exit 2 ;;
esac

# --spread（v0.9.373）：多要 9 个诊断字段（分散度 + 新鲜度），判定仍只看第 1 个字段 THR。
# 为什么要进这条热路径：CI 只留日志，命中「该宿主只有一条很老的样本」时，日志里
# `baseline-n 1` 看不出这条样本是今天的还是三天前的，排查要回去翻 history。多打的
# 字段读进独立变量，出错也影响不到 THR；下面 read 的变量数必须与字段数一致，
# 少一个会把剩余字段全塞进最后一个变量（BASELINE_N），把报告行搞坏。
THRESH_LINE="$(python3 scripts/gate-threshold.py \
  --env "$ENV_LABEL" --history "$ROOT/bench/perf-history.tsv" \
  --abs "$ABS_THR" --abs-ci "$ABS_CI_THR" \
  --factor "$REL_FACTOR" --cap "$ABS_CAP" --guard "$GUARD_MS" \
  --ratio-factor "$RATIO_FACTOR" "${RATIO_GLOBAL_ARGS[@]}" --mode "$GATE_MODE_ENV" \
  --data "$DATA_MODE" --spread)"
IFS=$'\t' read -r THR GATE_MODE HOST_KEY LOCAL_THR CI_THR LOCAL_P95 CI_P95 LOCAL_N CI_N HOST_CPU HOST_CORES HOST_NAME HOST_MATCH LOCAL_P50 CI_P50 BASELINE BASELINE_LEVEL BASELINE_N S_N S_MIN S_P25 S_MED S_P75 S_MAX S_SINCE S_UNTIL S_AGE S_MAXAGE <<< "$THRESH_LINE"
case "$GATE_MODE" in ratio|relative|abs) ;; *) echo "GATE STABLE FAIL: GATE_MODE=$GATE_MODE" >&2; exit 2;; esac
export PINYIN_IME_DECODE_ABS_INC_MS="$THR"
echo "GATE STABLE HOST | cpu $HOST_CPU | cores $HOST_CORES | host $HOST_NAME | match $HOST_MATCH | baseline $BASELINE | level $BASELINE_LEVEL | baseline-n $BASELINE_N | since ${S_SINCE:--} | until ${S_UNTIL:--} | age ${S_AGE:--}" >&2

# 采样只是子样本；历史表只落一行中位数汇总；逐次 p95 落 bench/perf-runs。
# 外部显式 PINYIN_IME_GATE_HISTORY=0 表示整轮不写盘：子采样和汇总行都跳过，
# 避免“关了历史仍多一行”。未设置时保持原行为（只写 1 行汇总）。
ORIG_GATE_HISTORY="${PINYIN_IME_GATE_HISTORY-__unset__}"
HISTORY_WRITE=1
if [ "$ORIG_GATE_HISTORY" = "0" ]; then HISTORY_WRITE=0; fi
export PINYIN_IME_GATE_HISTORY=0

for i in $(seq 1 "$WARMUP"); do
  if ! "${CMD[@]}" >/dev/null 2>&1; then
    echo "GATE STABLE WARN: 预热 $i 失败（继续测量）" >&2
  fi
done

p95_of() {
  sed -n 's/^GATE MARGIN | thr [0-9.]* | p95 \([0-9.]*\).*/\1/p' "$TMP/$1.log" | tail -1
}

run_one() {
  local idx="$1"
  local rc=0
  local out
  local p95
  out="$("${CMD[@]}" 2>&1)" || rc=$?
  printf '%s\n' "$out" > "$TMP/$idx.log"
  printf '%s\n' "$rc" > "$TMP/$idx.rc"
  p95="$(p95_of "$idx")"
  if [ -n "$p95" ]; then
    printf '%s\t%s\t%s\n' "$idx" "$p95" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$RUNS_FILE"
  else
    echo "GATE STABLE WARN: 第 $idx 次未解析到 p95" >&2
  fi
  echo "GATE STABLE run $idx rc=$rc" >&2
}

for i in $(seq 1 3); do run_one "$i"; done

all_under=1
for i in 1 2 3; do
  p95="$(p95_of "$i")"
  if [ -z "$p95" ]; then
    echo "GATE STABLE FAIL: 第 $i 次未解析到 GATE MARGIN p95" >&2
    cat "$TMP/$i.log" >&2
    exit 2
  fi
  if ! awk -v p="$p95" -v t="$THR" 'BEGIN{exit !(p < 0.8 * t)}'; then
    all_under=0
  fi
done

if [ "$all_under" -eq 1 ]; then
  path=fast-pass
  runs_done=3
else
  path=full
  runs_done="$RUNS"
  for i in $(seq 4 "$RUNS"); do run_one "$i"; done
fi
saved=$((RUNS - runs_done))
echo "GATE STABLE path=$path runs=$runs_done saved=$saved" >&2

python3 - "$TMP" "$runs_done" "$WARMUP" "$ENV_LABEL" "$THR" "$CPU_LABEL" "$ROOT/bench/perf-history.tsv" "$ROOT/VERSION" "$path" "$saved" "$GATE_MODE" "$HOST_KEY" "$LOCAL_THR" "$CI_THR" "$LOCAL_P95" "$CI_P95" "$HOST_CPU" "$HOST_CORES" "$HOST_NAME" "$HOST_MATCH" "$LOCAL_P50" "$CI_P50" "$LOCAL_N" "$CI_N" "$RUNS_FILE" "$HOST_FP" "$LOAD1" "$ROOT/bench/perf-trend.tsv" "$ROOT/scripts/perf_trend.py" "$ROOT/bench/perf-trend-ci.tsv" "$BASELINE" "$BASELINE_LEVEL" "$RATIO_FACTOR" "$ABS_CAP" "$HISTORY_WRITE" "$DATA_MODE" <<'PY'
import json
import os
import re
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

# 趋势资格判定放在 scripts/trend_policy.py，便于单测覆盖开关组合。
sys.path.insert(0, str(Path(sys.argv[29]).resolve().parent))
import trend_policy

tmp = Path(sys.argv[1])
runs = int(sys.argv[2])
warmup = int(sys.argv[3])
env_label = sys.argv[4]
thr_label = sys.argv[5]
cpu_label = sys.argv[6]
history_file = Path(sys.argv[7])
version_file = Path(sys.argv[8])
path_label = sys.argv[9]
saved = int(sys.argv[10])
gate_mode = sys.argv[11]
host_key_ok = sys.argv[12]
local_thr = float(sys.argv[13])
ci_thr = float(sys.argv[14])
local_p95_hist = float(sys.argv[15])
ci_p95_hist = float(sys.argv[16])
host_cpu = sys.argv[17]
host_cores = sys.argv[18]
host_name = sys.argv[19]
host_match = sys.argv[20]
local_p50_hist = float(sys.argv[21])
ci_p50_hist = float(sys.argv[22])
local_n = int(sys.argv[23])
ci_n = int(sys.argv[24])
runs_file = Path(sys.argv[25])
host_fp = sys.argv[26]
load1 = sys.argv[27]
trend_file = Path(sys.argv[28])
trend_script = Path(sys.argv[29])
ci_trend_file = Path(sys.argv[30])
baseline = float(sys.argv[31])
baseline_level = sys.argv[32]
ratio_factor = float(sys.argv[33])
cap_ms_arg = float(sys.argv[34])
history_write = sys.argv[35] != "0"
# v0.9.403：第 19 列 run_id。CI 由 GITHUB_RUN_ID 提供；本机没有 run 概念，写 `-`。
run_id = os.environ.get("GITHUB_RUN_ID", "-").strip() or "-"
if not run_id.isdigit():
    run_id = "-"
# v0.9.411：第 20 列 run_attempt。gh run rerun 复用 run_id，只有 attempt 能区分
# 同一 run 的 fail/ok 两套样本；本机/旧 CI 没有 attempt，写 `-`。
run_attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "-").strip() or "-"
if not run_attempt.isdigit() or int(run_attempt) < 1:
    run_attempt = "-"
data_mode = sys.argv[36]
runs_ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def one(path: Path):
    text = path.read_text(errors="replace")
    margin = re.search(
        r"^GATE MARGIN \| thr ([\d.]+) \| p95 ([\d.]+) \| margin (-?[\d.]+)% \| state (\w+) \| history ([yn-])",
        text,
        re.M,
    )
    gate2 = re.search(r"^DECODE GATE2 \| p50 ([\d.]+) \| p95 ([\d.]+)", text, re.M)
    batch = re.search(r"^BATCH-ON-PATH: inject p50 ([\d.]+)ms", text, re.M)
    batch_p = re.search(r"^BATCH-ON-PATH-P: inject p95 ([\d.]+)ms", text, re.M)
    if not (margin and gate2 and batch and batch_p):
        raise SystemExit(f"GATE STABLE FAIL: 无法解析 {path.name} 的指标")
    return {
        "thr": float(margin.group(1)),
        "fastP50": float(gate2.group(1)),
        "fastP95": float(gate2.group(2)),
        "batchP50": float(batch.group(1)),
        "batchP95": float(batch_p.group(1)),
    }


rows = []
rcs = []
for i in range(1, runs + 1):
    rows.append(one(tmp / f"{i}.log"))
    rcs.append(int((tmp / f"{i}.rc").read_text().strip()))

thrs = {row["thr"] for row in rows}
if len(thrs) != 1:
    raise SystemExit(f"GATE STABLE FAIL: 阈值不一致 {sorted(thrs)}")
thr = thrs.pop()
fast_p50 = [row["fastP50"] for row in rows]
fast_p95 = [row["fastP95"] for row in rows]
batch_p50 = [row["batchP50"] for row in rows]
batch_p95 = [row["batchP95"] for row in rows]

med_fast_p50 = statistics.median(fast_p50)
med_fast_p95 = statistics.median(fast_p95)
med_batch_p50 = statistics.median(batch_p50)
med_batch_p95 = statistics.median(batch_p95)
mean_p95 = statistics.mean(fast_p95)
sd_p95 = statistics.stdev(fast_p95) if len(fast_p95) > 1 else 0.0
cv = (sd_p95 / mean_p95 * 100.0) if mean_p95 else 0.0
fails = sum(1 for rc in rcs if rc != 0)

hard_fail = fails > 0
ratio = (med_fast_p95 / baseline) if baseline > 0 else 0.0
ratio_fail = baseline > 0 and ratio > ratio_factor
hard_cap_fail = med_fast_p95 > cap_ms_arg
batch_fail = med_batch_p50 > 3.0 or med_batch_p95 > 5.0
if gate_mode == "ratio":
    gate_ok = not hard_fail and not ratio_fail and not hard_cap_fail and not batch_fail
else:
    # legacy relative/abs：保留旧 thr 判定，避免显式回退模式变成只看 cap。
    legacy_thr_fail = med_fast_p50 > thr or med_fast_p95 > thr
    gate_ok = not hard_fail and not legacy_thr_fail and not batch_fail
margin = ((thr - med_fast_p95) / thr * 100.0) if thr else 0.0
summary = (
    f"min={min(fast_p95):.3f};median={med_fast_p95:.3f};"
    f"max={max(fast_p95):.3f};mean={mean_p95:.3f};cv={cv:.2f}%"
)
with runs_file.open("a", encoding="utf-8") as fh:
    fh.write(f"SUMMARY\t{summary}\t{runs_ts}\n")

history_header = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\t"
    "run_id\trun_attempt"
)
try:
    if not history_file.exists():
        history_file.write_text(history_header + "\n", encoding="utf-8")
    old_lines = history_file.read_text(encoding="utf-8", errors="replace").splitlines()
    if old_lines and "load1" not in old_lines[0]:
        migrated = [history_header]
        for line in old_lines[1:]:
            if not line:
                continue
            cols = line.split("\t")
            if len(cols) == 10:
                cols += ["-", "-", "-", "-", "-"]
            elif len(cols) == 13:
                cols += ["-", "-"]
            elif len(cols) == 14:
                cols += ["-"]
            if len(cols) == 15:
                cols.append("unknown")
            # v0.9.374：第 17 列 judge（判定走 ratio 还是 abs），旧 16 列行补 unknown。
            if len(cols) == 16:
                cols.append("unknown")
            # v0.9.389：第 18 列 data。0.9.388 及以前的行无从追溯，补 unknown。
            if len(cols) == 17:
                cols.append("unknown")
            # v0.9.403：第 19 列 run_id。0.9.402 及以前的行没有 run 标识，补 `-`。
            if len(cols) == 18:
                cols.append("-")
            # v0.9.411：第 20 列 run_attempt。0.9.410 及以前的行没有 attempt，补 `-`。
            if len(cols) == 19:
                cols.append("-")
            if len(cols) == 20:
                migrated.append("\t".join(cols))
        history_file.write_text("\n".join(migrated) + "\n", encoding="utf-8")
    elif old_lines and ("\tgate" not in old_lines[0] or "\tjudge" not in old_lines[0]
                        or "\tdata" not in old_lines[0] or "\trun_id" not in old_lines[0]
                        or "\trun_attempt" not in old_lines[0]):
        # 15/16/17 列时代的文件：缺哪列补哪列，已存在的内容一律不动。
        # v0.9.389：第 18 列 data（host/chroot/unknown）。0.9.388 及以前的行无法追溯，
        # 一律补 unknown，由读侧按 host 家族处理。
        migrated = [history_header]
        for line in old_lines[1:]:
            if not line:
                continue
            cols = line.split("\t")
            while len(cols) < 20:
                # 0-based 索引 15/16/17 分别是 gate/judge/data；18/19 是 run_id/attempt。
                cols.append("unknown" if len(cols) in (15, 16, 17) else "-")
            migrated.append("\t".join(cols))
        history_file.write_text("\n".join(migrated) + "\n", encoding="utf-8")
except OSError:
    pass

history_ok = False
# v0.9.370：失败行默认也落盘（gate=fail），只做留痕，基线选样由
# gate-threshold.py / filter_perf_history.py 按 gate 列剔除。
history_fail_record = os.environ.get("PINYIN_IME_HISTORY_FAIL", "1") != "0"
if not history_write:
    print("GATE HISTORY | disabled by PINYIN_IME_GATE_HISTORY=0", file=sys.stderr)
elif not gate_ok and not history_fail_record:
    print(
        f"GATE HISTORY | skipped fail | p95 {med_fast_p95:.3f} | thr {thr:.3f} | "
        f"path {path_label} | runs {runs} | reason gate fail | "
        f"kept off by PINYIN_IME_HISTORY_FAIL=0",
        file=sys.stderr,
    )
else:
    try:
        version = version_file.read_text().strip() or "unknown"
        now = __import__("datetime").datetime.now().astimezone().isoformat(timespec="seconds")
        row = "\t".join([
            now,
            version,
            "decode-gate",
            f"{med_fast_p50:.3f}",
            f"{med_fast_p95:.3f}",
            "0.000",
            "0.000",
            env_label,
            f"{thr:.3f}",
            f"{margin:.2f}",
            host_cpu or '-',
            host_cores,
            host_name or '-',
            host_fp,
            load1,
            "ok" if gate_ok else "fail",
            # v0.9.374：记下这一行是靠哪类阈值判的。回放脚本（gate-backtest.py）
            # 只判 ratio/relative 行，否则会把 abs 判过的行拿去套 ratio 阈值，
            # 凭空造出「fail」（本轮实测 105 条里有 4 条是这种假 fail）。
            gate_mode if gate_mode in ("ratio", "relative", "abs") else "unknown",
            # v0.9.389：这条样本用的是哪套数据（host=CLI 自解析 / chroot=pin 参考数据）。
            # 两套数据实测 p95 差 3.6~9.6%，与 ratio 容差同量级，混表后无法解释判定。
            data_mode,
            # v0.9.403：CI run id，用于把同 run 的 4 条样本与 calib artifact 精确对齐。
            run_id,
            # v0.9.411：重跑 attempt。同一 run_id 的 attempt 1/2 是不同样本，
            # gate-run-audit 按 (run_id, run_attempt) 分开聚 run。
            run_attempt,
        ])
        with history_file.open("a", encoding="utf-8") as fh:
            fh.write(row + "\n")
        history_ok = True
        if not gate_ok:
            print(
                f"GATE HISTORY | fail row | p95 {med_fast_p95:.3f} | thr {thr:.3f} | "
                f"margin {margin:+.2f}% | path {path_label} | runs {runs} | "
                f"note 只留痕，不进基线",
                file=sys.stderr,
            )
    except OSError as exc:
        print(f"GATE STABLE FAIL: 无法追加历史 {history_file}: {exc}", file=sys.stderr)

sorted_p95 = sorted(fast_p95)
# history 列：off=显式关闭，y=已写通过行，fail=已写失败行（仅留痕），
# skip-fail=门禁失败且 PINYIN_IME_HISTORY_FAIL=0 未写，n=写失败。
if not history_write:
    history_label = "off"
elif history_ok:
    history_label = "y" if gate_ok else "fail"
elif not gate_ok:
    history_label = "skip-fail"
else:
    history_label = "n"
# 诊断文案用 over-thr：这里统计 p95 > 当次门禁阈值 thr，不是 4.0ms 硬 cap。
# 趋势列已于 v0.9.356 改名 over_thr，旧表头读入时自动迁移。
over_thr = sum(1 for value in fast_p95 if value > thr)
tail_n = min(3, runs)
tail_top3 = statistics.mean(sorted_p95[-tail_n:])
tail_trim = statistics.mean(sorted_p95[1:-1]) if runs > 2 else statistics.mean(sorted_p95)
print(
    f"GATE RUNS | file {runs_file} | rows {runs} | summary {summary}"
)
print(
    f"GATE STABLE | path {path_label} | runs {runs} | warmup {warmup} | p95-range "
    f"{min(fast_p95):.3f}-{max(fast_p95):.3f} | over-thr {over_thr}/{runs} | median {med_fast_p95:.3f} | "
    f"mean {mean_p95:.3f} | cv {cv:.2f}% | env {env_label} | mode {gate_mode} | host-match {host_match} | thr {thr_label} | cpu {cpu_label} | "
    f"ratio {ratio:.3f} | baseline {baseline:.3f} ({baseline_level}) | "
    f"fails {fails} | fast-p50 {med_fast_p50:.3f} | batch-p50 {med_batch_p50:.3f} | "
    f"batch-p95 {med_batch_p95:.3f} | gate {'ok' if gate_ok else 'fail'} | "
    f"history {history_label} | data {data_mode}"
)
print(
    f"GATE TAIL | over-thr {over_thr}/{runs} | max {max(fast_p95):.3f} | "
    f"top3 {tail_top3:.3f} | trim {tail_trim:.3f} | thr {thr:.3f} | ratio {ratio:.3f}"
)
print(
    f"GATE ADAPTIVE | path {path_label} | runs {runs} | p95 {med_fast_p95:.3f} | "
    f"saved {saved} runs"
)

local_p95_use = med_fast_p95 if env_label == "local" else local_p95_hist
ci_p95_use = med_fast_p95 if env_label == "ci" else ci_p95_hist
local_margin = ((local_thr - local_p95_use) / local_thr * 100.0) if local_thr and local_p95_use else 0.0
ci_margin = ((ci_thr - ci_p95_use) / ci_thr * 100.0) if ci_thr and ci_p95_use else 0.0
print(
    f"GATE PORTABLE | col-added 3 | host-key {host_key_ok} | gate-mode {gate_mode} | "
    f"local-margin {local_margin:.1f}% | ci-margin {ci_margin:.1f}%"
)

host_samples = local_n if env_label == "local" else ci_n
host_p50 = local_p50_hist if env_label == "local" else ci_p50_hist
host_p95 = local_p95_hist if env_label == "local" else ci_p95_hist
local_margin_hist = ((local_thr - local_p95_hist) / local_thr * 100.0) if local_thr and local_p95_hist else 0.0
ci_margin_hist = ((ci_thr - ci_p95_hist) / ci_thr * 100.0) if ci_thr and ci_p95_hist else 0.0
local_warn = float(os.environ.get("LOCAL_MARGIN_WARN_PCT", "9.5"))
ci_warn = float(os.environ.get("CI_MARGIN_WARN_PCT", "21.8"))
cap_ms = cap_ms_arg
trend_thr = float(os.environ["TREND_THR_MS"])
trend_min_runs = int(os.environ.get("TREND_MIN_RUNS", "10"))
ratio_hit = baseline > 0 and ratio > ratio_factor
# 只审计当前 env 的 margin；另一个 env 的 margin 只作为上下文打印，避免
# 本地跑时被 CI 历史 margin 误标成命中。
local_hit = env_label == "local" and local_margin < local_warn
ci_hit = env_label == "ci" and ci_margin < ci_warn
cap_hit = thr >= cap_ms or med_fast_p95 > cap_ms
rel_margin_pass = not (local_hit or ci_hit)
if gate_ok:
    hint = (f"gate ok; host p50 {host_p50:.3f} p95 {host_p95:.3f}; "
            f"sample p95 {med_fast_p95:.3f}; ratio {ratio:.3f}/{ratio_factor:g} baseline {baseline:.3f} ({baseline_level}); "
            f"rel-margin {'pass' if rel_margin_pass else 'fail'}; "
            f"local-margin {local_margin:.1f}% ci-margin {ci_margin:.1f}%; "
            f"samples {host_samples}{' bootstrap' if host_samples < 3 else ''}")
else:
    why = []
    if ratio_hit:
        why.append(f"ratio({ratio:.3f}>{ratio_factor:g})")
    if hard_cap_fail:
        why.append(f"cap({med_fast_p95:.3f}>{cap_ms:.1f})")
    if batch_fail:
        why.append("batch")
    if local_hit:
        why.append(f"local-margin({local_margin:.1f}%<{local_warn:g}%)")
    if ci_hit:
        why.append(f"ci-margin({ci_margin:.1f}%<{ci_warn:g}%)")
    if cap_hit:
        why.append(f"cap({cap_ms:.1f})")
    if not why:
        why.append(f"diff(fails={fails})")
    hint = (f"FAIL by {'+'.join(why)}; host p50 {host_p50:.3f} p95 {host_p95:.3f}; "
            f"sample p95 {med_fast_p95:.3f}; ratio {ratio:.3f}/{ratio_factor:g} baseline {baseline:.3f} ({baseline_level}); "
            f"rel-margin {'pass' if rel_margin_pass else 'fail'}; "
            f"local-margin {local_margin:.1f}% ci-margin {ci_margin:.1f}%; "
            f"samples {host_samples}{' bootstrap' if host_samples < 3 else ''}")
print(
    f"GATE DIAG | ratio {'y' if ratio_hit else 'n'} | local {'y' if local_hit else 'n'} | "
    f"ci {'y' if ci_hit else 'n'} | cap {'y' if cap_hit else 'n'} | "
    f"baseline {baseline:.3f} | level {baseline_level} | host-samples {host_samples} | hint {hint}"
)
trend_enabled = os.environ.get("PINYIN_IME_TREND_RECORD", "1") != "0"
trend_group_enabled = os.environ.get("PINYIN_IME_TREND_GROUP", "1") != "0"
if trend_enabled:
    print(
        f"GATE TREND GROUP | {'on' if trend_group_enabled else 'off'} | "
        f"env {env_label}"
    )
# 趋势只收通过行：失败行虽已落 history 留痕，但趋势表被外部消费方当“健康曲线”读，
# 混入 fail 行会破坏 thr/p95 单调与 over_thr 的口径。v0.9.394 起 gate_ok 与
# history_ok 分开传，跳过原因才能区分「gate failed」和「history not writable」。
# v0.9.383：本机趋势资格也走 trend_policy（纯函数、可单测）。旧条件里既有
# `gate_mode == "relative"` 又有 `thr == 4.0`，ratio 成为默认后两条同时不成立，
# 本机趋势表静默停写，`gate-status` 只能一直报 stale:local。
local_trend_ok, local_trend_reason = trend_policy.local_trend_eligible(
    path_label=path_label,
    env=env_label,
    gate_mode=gate_mode,
    runs=runs,
    gate_ok=gate_ok,
    history_ok=history_ok,
    trend_enabled=trend_enabled,
    thr=thr,
    min_runs=trend_min_runs,
    trend_thr=trend_thr,
)
ci_trend_eligible, ci_trend_reason = trend_policy.ci_trend_eligible(
    env=env_label,
    gate_mode=gate_mode,
    runs=runs,
    gate_ok=gate_ok,
    history_ok=history_ok,
    thr=thr,
    trend_enabled=trend_enabled,
    group_enabled=trend_group_enabled,
)
target = None
min_runs = 0
source = ""
if not trend_enabled:
    print("GATE TREND | skipped | disabled by PINYIN_IME_TREND_RECORD=0")
elif not history_write:
    # 显式关掉 history 时，别把原因说成「不可写」——文件没问题，是开关关的。
    print("GATE TREND | skipped | history disabled by PINYIN_IME_GATE_HISTORY=0")
elif local_trend_ok:
    target = trend_file
    min_runs = trend_min_runs
    source = f"run {runs_file.stem}"
elif ci_trend_eligible:
    target = ci_trend_file
    min_runs = 3
    run_attempt = (os.environ.get("GITHUB_RUN_ATTEMPT", "-").strip() or "-")
    attempt_suffix = "" if run_attempt == "-" else f" a{run_attempt}"
    source = f"ci-run {os.environ.get('GITHUB_RUN_ID', runs_file.stem)}{attempt_suffix}"
elif env_label == "local" and local_trend_reason:
    # 跳过原因显式打印：0.9.380/0.9.383 两次都是「默默跳过」把表养死的。
    print(f"GATE TREND | skipped | local: {local_trend_reason}")
elif env_label == "ci" and ci_trend_reason:
    print(f"GATE TREND | skipped | {ci_trend_reason}")
else:
    print(
        "GATE TREND | skipped | "
        f"path={path_label} env={env_label} mode={gate_mode} thr={thr:.3f} runs={runs}"
    )
if target is not None:
    payload = {
        "version": version,
        "timestamp": now,
        "env": env_label,
        "host_cpu": host_cpu or "-",
        "cores": host_cores,
        "host_name": host_name or "-",
        "load1": load1,
        "thr_ms": thr,
        "p50_ms": med_fast_p50,
        "p95_min_ms": min(fast_p95),
        "p95_median_ms": med_fast_p95,
        "p95_max_ms": max(fast_p95),
        "cv_pct": cv,
        "margin_pct": margin,
        "runs": runs,
        "source": source,
        "over_thr": over_thr,  # v0.9.356 起趋势列改名为 over_thr
        "judge": gate_mode,    # v0.9.380 起趋势第 18 列，记录本行判定规则
        # v0.9.391 起趋势第 19 列：这行测的是哪套数据。chroot 行的 thr 是 seed 起步
        # 借来的宿主基线 ×1.15，与 host 行同列不同义，不记口径就没法分组比较。
        "data": data_mode,
    }
    try:
        proc = subprocess.run(
            [
                sys.executable,
                str(trend_script),
                "--json",
                "--trend",
                str(target),
                "--min-runs",
                str(min_runs),
            ],
            input=json.dumps(payload, ensure_ascii=False),
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.stdout.strip():
            print(proc.stdout.strip())
        if proc.returncode != 0:
            detail = proc.stderr.strip() or "record failed"
            print(f"GATE TREND WARN: {detail}", file=sys.stderr)
    except OSError as exc:
        print(f"GATE TREND WARN: {exc}", file=sys.stderr)

# v0.9.394：显式 PINYIN_IME_GATE_HISTORY=0 是「只测不写」的正常模式（0.9.354 引入），
# 不应因 history_ok=False 判失败；只有「要求写但写失败」（OSError）才连坐退出码。
if not gate_ok or (history_write and not history_ok):
    raise SystemExit(1)
PY

prune_runs
