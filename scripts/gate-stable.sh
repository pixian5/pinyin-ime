#!/bin/bash
# 稳定测量 decode 门禁 p95：固定 CPU、丢弃预热、连续 N 次取中位/CV。
# 不改变 gate 的阈值和 pass/fail，只减少调度迁移/冷启动对单次读数的影响。
#
# 用法：
#   npm run --silent gate:stable
#   GATE_STABLE_RUNS=10 GATE_STABLE_WARMUP=2 GATE_STABLE_CPU=1 npm run --silent gate:stable
#   PINYIN_IME_GATE_ENV=ci PINYIN_IME_DECODE_ABS_INC_MS=5.1 npm run --silent gate:stable
#
# 注意：容器内 /proc/sys/vm/drop_caches 可能只读，脚本不强行清缓存；
# 固定 CPU + 顺序执行 + 预热已经能覆盖主要抖动。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RUNS="${GATE_STABLE_RUNS:-10}"
WARMUP="${GATE_STABLE_WARMUP:-1}"
CPU="${GATE_STABLE_CPU:-1}"
ENV_LABEL="${PINYIN_IME_GATE_ENV:-local}"
if [ -z "${PINYIN_IME_GATE_ENV:-}" ] && [ "${CI:-}" = "true" ]; then
  ENV_LABEL=ci
fi
THR="${PINYIN_IME_DECODE_ABS_INC_MS:-3.3}"

case "$RUNS" in ''|*[!0-9]*) echo "GATE STABLE FAIL: RUNS=$RUNS 非整数" >&2; exit 2;; esac
case "$WARMUP" in ''|*[!0-9]*) echo "GATE STABLE FAIL: WARMUP=$WARMUP 非整数" >&2; exit 2;; esac

CMD=(npm run --silent gate:decode)
if [ -n "$CPU" ] && command -v taskset >/dev/null 2>&1; then
  CMD=(taskset -c "$CPU" "${CMD[@]}")
fi

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
fails=0

for i in $(seq 1 "$WARMUP"); do
  if ! "${CMD[@]}" >/dev/null 2>&1; then
    echo "GATE STABLE WARN: 预热 $i 失败（继续测量）" >&2
  fi
done

for i in $(seq 1 "$RUNS"); do
  rc=0
  out="$("${CMD[@]}" 2>&1)" || rc=$?
  p95="$(printf '%s\n' "$out" | sed -n 's/^GATE MARGIN | thr [0-9.]* | p95 \([0-9.]*\).*/\1/p' | tail -1)"
  if [ -z "$p95" ]; then
    printf '%s\n' "$out" >&2
    echo "GATE STABLE FAIL: 第 $i 次未解析到 GATE MARGIN p95" >&2
    exit 2
  fi
  printf '%s\n' "$p95" >> "$TMP"
  if [ "$rc" -ne 0 ]; then
    fails=$((fails + 1))
    echo "GATE STABLE WARN: 第 $i 次 gate rc=$rc，p95=$p95" >&2
  fi
done

python3 - "$TMP" "$RUNS" "$WARMUP" "$ENV_LABEL" "$CPU" "$THR" "$fails" <<'PY'
import statistics
import sys
from pathlib import Path

path = Path(sys.argv[1])
runs = int(sys.argv[2])
warmup = int(sys.argv[3])
env_label = sys.argv[4]
cpu = sys.argv[5] or "-"
thr = sys.argv[6]
fails = int(sys.argv[7])
values = [float(line) for line in path.read_text().splitlines() if line.strip()]
if len(values) != runs:
    raise SystemExit(f"GATE STABLE FAIL: 期望 {runs} 次，实际 {len(values)} 次")
mean = statistics.mean(values)
median = statistics.median(values)
sd = statistics.stdev(values) if len(values) > 1 else 0.0
cv = (sd / mean * 100.0) if mean else 0.0
print(
    f"GATE STABLE | runs {runs} | warmup {warmup} | p95-range "
    f"{min(values):.3f}-{max(values):.3f} | median {median:.3f} | mean {mean:.3f} | "
    f"cv {cv:.2f}% | env {env_label} | thr {thr} | cpu {cpu} | fails {fails}"
)
raise SystemExit(1 if fails else 0)
PY
