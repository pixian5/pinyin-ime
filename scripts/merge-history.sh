#!/bin/bash
# 把 CI artifact（perf-history-<run>.tsv）合并进本地 bench/perf-history.tsv。
# - 支持 .tsv / .zip / 解压后的目录；
# - 只追加表头 + 本次宿主行的 artifact，去重、保持原有行顺序；
# - 新行必须是 16 列（第 16 列 gate=ok/unknown）（旧 10/13 列行补空，保持可读）；
# - 合并后打印该宿主样本数，便于确认 bootstrap 状态。
#
# 用法：
#   scripts/merge-history.sh perf-history-<run>.tsv
#   scripts/merge-history.sh perf-history-<run>.tsv.zip
#   scripts/merge-history.sh /path/to/downloaded-artifact-dir
#   scripts/merge-history.sh <artifact> --history bench/perf-history.tsv
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SRC="${1:-}"
shift || true
HISTORY="bench/perf-history.tsv"
EXPECT_RUN=""
EXPECT_ATTEMPT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --history) HISTORY="${2:?--history 需要值}"; shift 2 ;;
    --expect-run) EXPECT_RUN="${2:?--expect-run 需要值}"; shift 2 ;;
    --expect-attempt) EXPECT_ATTEMPT="${2:?--expect-attempt 需要值}"; shift 2 ;;
    *) echo "MERGE HISTORY FAIL: 未知参数 $1" >&2; exit 2 ;;
  esac
done
case "$EXPECT_RUN" in
  ''|*[!0-9]*) [ -n "$EXPECT_RUN" ] && { echo "MERGE HISTORY FAIL: --expect-run 必须是数字：$EXPECT_RUN" >&2; exit 2; } ;;
esac
case "$EXPECT_ATTEMPT" in
  ''|*[!0-9]*) [ -n "$EXPECT_ATTEMPT" ] && { echo "MERGE HISTORY FAIL: --expect-attempt 必须是数字：$EXPECT_ATTEMPT" >&2; exit 2; } ;;
esac
if [ -z "$SRC" ]; then
  echo "usage: $0 <artifact.tsv|artifact.zip|dir> [--history bench/perf-history.tsv]" >&2
  exit 2
fi
if [ ! -e "$SRC" ]; then
  echo "MERGE HISTORY FAIL: not found: $SRC" >&2
  exit 2
fi
if [ ! -f "$HISTORY" ]; then
  echo "MERGE HISTORY FAIL: history not found: $HISTORY" >&2
  exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SOURCE_FILE=""
if [ -d "$SRC" ]; then
  SOURCE_FILE="$(find "$SRC" -type f -name '*.tsv' | head -n 1)"
elif [ "${SRC##*.}" = "zip" ]; then
  unzip -q "$SRC" -d "$TMP"
  SOURCE_FILE="$(find "$TMP" -type f -name '*.tsv' | head -n 1)"
else
  SOURCE_FILE="$SRC"
fi
if [ -z "$SOURCE_FILE" ] || [ ! -f "$SOURCE_FILE" ]; then
  echo "MERGE HISTORY FAIL: no .tsv in artifact: $SRC" >&2
  exit 2
fi

python3 - "$SOURCE_FILE" "$HISTORY" "$EXPECT_RUN" "$EXPECT_ATTEMPT" <<'PY'
import os
import sys
import tempfile
from pathlib import Path

# v0.9.379：先按整行去重、再只校验要追加的行。
# 起因：cancelled / 早期 run 的 artifact 里可能带整份 history（128 行），
# 其中 0.9.29x 的老行 `env` 是 `-`、cpu_model/host_name 为空——这些行本地早就有了，
# 却因为「先校验」被当成非法新行，整次合并直接失败（run 48618048311 就是这么挂的）。
src_path, history_path = Path(sys.argv[1]), Path(sys.argv[2])
expect_run, expect_attempt = sys.argv[3], sys.argv[4]
HEADER = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id\trun_attempt"
# v0.9.411：19 列 artifact（0.9.403–0.9.410 的 CI run）仍可合并，run_attempt 补 `-`。
HEADER_19 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id"
# v0.9.403：18 列 artifact（0.9.389–0.9.402 的 CI run）仍可合并，run_id 补 `-`。
HEADER_18 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata"
# v0.9.389：17 列 artifact（0.9.374–0.9.388 的 CI run）仍可合并，data 补 unknown。
HEADER_17 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge"
# v0.9.374：16 列 artifact（0.9.370–0.9.373 的 CI run）仍可合并，judge+data 补 unknown。
HEADER_16 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate"
HEADER_15 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1"
HEADER_13 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name"
HEADER_10 = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct"


def fail(msg: str) -> "None":
    print(f"MERGE HISTORY FAIL: {msg}", file=sys.stderr)
    raise SystemExit(2)


def read_tsv(path: Path, label: str) -> tuple[str, list[str]]:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        fail(f"{label} is empty")
    header = lines[0].lstrip("\ufeff")
    if header == HEADER:
        expected = 20
    elif header == HEADER_19:
        expected = 19
    elif header == HEADER_18:
        expected = 18
    elif header == HEADER_17:
        expected = 17
    elif header == HEADER_16:
        expected = 16
    elif header == HEADER_15:
        expected = 15
    elif header == HEADER_13:
        expected = 13
    elif header == HEADER_10:
        expected = 10
    else:
        fail(f"{label} header mismatch: expected 10/13/15/16/17/18/19/20 columns")
    rows = []
    for lineno, raw in enumerate(lines[1:], start=2):
        line = raw.rstrip("\r")
        if not line:
            continue
        if line.startswith("#"):
            continue
        cols = line.split("\t")
        if len(cols) != expected:
            fail(f"{label} line {lineno}: expected {expected} columns, got {len(cols)}")
        # v0.9.411：所有老列数都补到 20 列，末尾是 gate/judge/data/run_id/run_attempt。
        if expected == 10:
            cols += ["-", "-", "-", "-", "-", "unknown", "unknown", "unknown", "-", "-"]
        elif expected == 13:
            cols += ["-", "-", "unknown", "unknown", "unknown", "-", "-"]
        elif expected == 15:
            cols += ["unknown", "unknown", "unknown", "-", "-"]
        elif expected == 16:
            cols += ["unknown", "unknown", "-", "-"]
        elif expected == 17:
            cols += ["unknown", "-", "-"]
        elif expected == 18:
            cols += ["-", "-"]
        elif expected == 19:
            cols.append("-")
        rows.append((lineno, "\t".join(cols)))
    return header, rows


def validate_new(lineno: int, line: str) -> None:
    fields = line.split("\t")
    if len(fields) != 20:
        fail(f"artifact line {lineno}: expected 20 columns, got {len(fields)}")
    if fields[16].strip().lower() not in ("ratio", "relative", "abs", "unknown"):
        fail(f"artifact line {lineno}: judge 非法 {fields[16]!r}")
    if fields[17].strip().lower() not in ("host", "chroot", "unknown"):
        fail(f"artifact line {lineno}: data 非法 {fields[17]!r}")
    run_id = fields[18].strip() or "-"
    if run_id != "-" and not run_id.isdigit():
        fail(f"artifact line {lineno}: run_id 非法 {fields[18]!r}")
    run_attempt = fields[19].strip() or "-"
    if run_attempt != "-" and (not run_attempt.isdigit() or int(run_attempt) < 1):
        fail(f"artifact line {lineno}: run_attempt 非法 {fields[19]!r}")
    if not fields[0] or not fields[1] or not fields[2] or not fields[7]:
        fail(f"artifact line {lineno}: empty timestamp/version/mode/env")
    try:
        float(fields[3]); float(fields[4]); float(fields[5]); float(fields[6])
        float(fields[8]); float(fields[9])
        int(fields[11])
    except ValueError:
        fail(f"artifact line {lineno}: numeric column is not numeric")
    if not fields[10] or not fields[12]:
        fail(f"artifact line {lineno}: empty cpu_model/host_name")


_, local_rows = read_tsv(history_path, "history")
local_lines = [line for _, line in local_rows]
existing = set(local_lines)
local_run_ids = {
    line.split("\t")[18].strip()
    for line in local_lines
    if len(line.split("\t")) == 20 and line.split("\t")[18].strip() not in ("", "-")
}
local_run_keys = {
    (line.split("\t")[18].strip(), line.split("\t")[19].strip())
    for line in local_lines
    if len(line.split("\t")) == 20
    and line.split("\t")[18].strip() not in ("", "-")
    and line.split("\t")[19].strip() not in ("", "-")
}
_, artifact_rows = read_tsv(src_path, "artifact")

added: list[str] = []
for lineno, line in artifact_rows:
    if line in existing or line in added:
        continue
    validate_new(lineno, line)
    # v0.9.439：只校验真正要追加的新行，要求它们属于本次下载的 run/attempt。
    # artifact 带整份 history 时，旧行已在本地，走不到这里；不会误伤。
    if expect_run:
        run_id = line.split("\t")[18].strip()
        if run_id != expect_run:
            fail(f"artifact line {lineno}: run_id={run_id!r} 与期望 {expect_run} 不一致")
    if expect_attempt:
        run_attempt = line.split("\t")[19].strip()
        if run_attempt != "-" and run_attempt != expect_attempt:
            fail(f"artifact line {lineno}: run_attempt={run_attempt} 与期望 {expect_attempt} 不一致")
    # GitHub Actions 重跑 attempt 会复用同一个 run_id，但 run_attempt 不同。
    # 只有 (run_id, run_attempt) 完全相同才是真重复；允许 attempt 2 的 ok 行
    # 与 attempt 1 的 fail 行并存，gate-run-audit 会按 attempt 分开聚 run。
    run_id = line.split("\t")[18].strip()
    run_attempt = line.split("\t")[19].strip()
    if run_id not in ("", "-"):
        if run_attempt in ("", "-"):
            # 旧 19 列 artifact 没有 attempt，无法证明它是另一套样本，仍按 run_id 拒绝。
            if run_id in local_run_ids:
                fail(f"artifact line {lineno}: run {run_id} 已在 history 中且 attempt 未知；"
                     f"拒绝无法区分的重跑样本")
        elif (run_id, run_attempt) in local_run_keys:
            fail(f"artifact line {lineno}: run {run_id} attempt {run_attempt} 已在 history 中，"
                 f"拒绝重复混入同一 (run_id, run_attempt) 的多套样本")
    added.append(line)
    existing.add(line)

out_lines = [HEADER]
out_lines.extend(local_lines)
out_lines.extend(added)
fd, tmp_name = tempfile.mkstemp(prefix=history_path.name + ".", dir=str(history_path.parent))
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    fh.write("\n".join(out_lines) + "\n")
os.replace(tmp_name, history_path)

# 以最后一条新增行为准统计同宿主样本数；没有新增则看本地最后一条 20 列行。
probe = added[-1] if added else next((line for line in reversed(local_lines)
                                      if len(line.split("\t")) == 20), "")
host_samples = 0
host = ""
if probe:
    f = probe.split("\t")
    host = f"{f[10]} / {f[11]}c / {f[12]}"
    for line in out_lines[1:]:
        g = line.split("\t")
        if len(g) == 20 and g[10] == f[10] and g[11] == f[11] and g[12] == f[12]:
            host_samples += 1

bootstrap = "y" if host_samples < 3 else "n"
print(f"MERGE HISTORY | source {src_path} | added {len(added)} | total {len(out_lines)-1} "
      f"| host {host} | host-samples {host_samples} | bootstrap {bootstrap}")
PY
