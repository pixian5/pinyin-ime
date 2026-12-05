#!/bin/bash
# 稳定 decode 门禁：预热 1 次 + 测量 10 次，取中位数判定绝对阈值。
# 单次采样用 gate-decode.js --defer-abs，避免一次离群 p95 直接判红；
# 相对收益/候选差异仍在每次采样里硬失败。
#
# 用法：
#   npm run --silent gate:decode          # 默认稳定模式
#   npm run --silent gate:decode -- --fast  # 单次自查
#   GATE_STABLE_RUNS=10 GATE_STABLE_WARMUP=1 GATE_STABLE_CPU=1 npm run --silent gate:stable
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
if [ "$RUNS" -lt 1 ]; then echo "GATE STABLE FAIL: RUNS 必须 >=1" >&2; exit 2; fi

CMD=(node bench/perf/gate-decode.js --defer-abs)
CPU_LABEL="$CPU"
if [ -n "$CPU" ] && command -v taskset >/dev/null 2>&1; then
  CMD=(taskset -c "$CPU" "${CMD[@]}")
else
  CPU_LABEL="none"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 10 次采样只是子样本；历史表只落一行中位数汇总，避免一次 gate 写 10 行。
export PINYIN_IME_GATE_HISTORY=0

for i in $(seq 1 "$WARMUP"); do
  if ! "${CMD[@]}" >/dev/null 2>&1; then
    echo "GATE STABLE WARN: 预热 $i 失败（继续测量）" >&2
  fi
done

for i in $(seq 1 "$RUNS"); do
  rc=0
  out="$("${CMD[@]}" 2>&1)" || rc=$?
  printf '%s\n' "$out" > "$TMP/$i.log"
  printf '%s\n' "$rc" > "$TMP/$i.rc"
  echo "GATE STABLE run $i/$RUNS rc=$rc" >&2
done

python3 - "$TMP" "$RUNS" "$WARMUP" "$ENV_LABEL" "$THR" "$CPU_LABEL" "$ROOT/bench/perf-history.tsv" "$ROOT/VERSION" <<'PY'
import re
import statistics
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
runs = int(sys.argv[2])
warmup = int(sys.argv[3])
env_label = sys.argv[4]
thr_label = sys.argv[5]
cpu_label = sys.argv[6]
history_file = Path(sys.argv[7])
version_file = Path(sys.argv[8])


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
abs_fail = (
    med_fast_p50 > thr
    or med_fast_p95 > thr
    or med_batch_p50 > 3.0
    or med_batch_p95 > 5.0
)
gate_ok = not hard_fail and not abs_fail
margin = ((thr - med_fast_p95) / thr * 100.0) if thr else 0.0
history_ok = False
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
    ])
    with history_file.open("a", encoding="utf-8") as fh:
        fh.write(row + "\n")
    history_ok = True
except OSError as exc:
    print(f"GATE STABLE FAIL: 无法追加历史 {history_file}: {exc}", file=sys.stderr)

print(
    f"GATE STABLE | runs {runs} | warmup {warmup} | p95-range "
    f"{min(fast_p95):.3f}-{max(fast_p95):.3f} | median {med_fast_p95:.3f} | "
    f"mean {mean_p95:.3f} | cv {cv:.2f}% | env {env_label} | thr {thr_label} | cpu {cpu_label} | "
    f"fails {fails} | fast-p50 {med_fast_p50:.3f} | batch-p50 {med_batch_p50:.3f} | "
    f"batch-p95 {med_batch_p95:.3f} | gate {'ok' if gate_ok else 'fail'} | "
    f"history {'y' if history_ok else 'n'}"
)
if not gate_ok or not history_ok:
    raise SystemExit(1)
PY
