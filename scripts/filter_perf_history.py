#!/usr/bin/env python3
"""按样本口径过滤 bench/perf-history.tsv。

合格样本条件（与 docs/20261208-0542-样本口径-豆包.md 对齐）：
- mode=decode-gate；
- version 为 x.y.z，可用 --version 限定当次版本；
- p50_ms、p95_ms > 0；
- 0 < thr_ms <= cap_ms（默认 4.0）；
- margin_pct >= 0，且与 (thr-p95)/thr*100 的误差不超过 0.1（兼容一位小数）；
- cpu_model、cpu_cores、host_name 完整，cpu_cores 为正整数；
- data（第 18 列）只允许 host/chroot/unknown，写错会让基线选样静默串口径；
- host 指纹非空时必须是 `CPU|核数|MemTotal` 三段，且 CPU/核数与列一致，
  防止机型字段和宿主指纹互相矛盾。

v0.9.370 起 gate-stable 会把门禁失败行也落盘（gate=fail）留痕，这类行一律丢弃
（原因 `gate_fail`），不进基线样本；旧 history 没有 gate 状态（或为 unknown），
margin<0 仍作为部分 fail 行识别。
"""
from __future__ import annotations

import argparse
import math
import re
import sys
from collections import Counter
from datetime import datetime
from pathlib import Path

import perf_thresholds

HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\t"
    "run_id\trun_attempt"
)
# v0.9.411：19 列前的表仍可读入，run_id/run_attempt 补 `-`
# （本地/旧 CI 行没有 run 标识，也没有重跑 attempt）。
HEADER_19 = HEADER.rsplit("\t", 1)[0]
HEADER_18 = HEADER_19.rsplit("\t", 1)[0]
COLUMNS = HEADER.split("\t")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")
MARGIN_TOLERANCE = 0.1
try:
    CAP_MS = float(perf_thresholds.load()["cap_ms"])
except perf_thresholds.ThresholdError as exc:
    print(f"PERF_FILTER FAIL: {exc}", file=sys.stderr)
    raise SystemExit(2)


def normalize_cpu(value: str) -> str:
    return " ".join(value.strip().lower().split())


def host_key_reason(row: dict[str, str], cores: int) -> str:
    """校验 host 指纹里的机型字段；空指纹视为旧行，保留。"""
    fingerprint = row["host"].strip()
    if not fingerprint:
        return ""
    parts = fingerprint.split("|")
    if len(parts) != 3 or not parts[2].strip():
        return "host_key_invalid"
    if (
        normalize_cpu(parts[0]) != normalize_cpu(row["cpu_model"])
        or parts[1].strip() != str(cores)
    ):
        return "host_key_mismatch"
    return ""


def fail(message: str) -> "None":
    print(f"PERF_FILTER FAIL: {message}", file=sys.stderr)
    raise SystemExit(2)


def read_rows(path: Path) -> list[tuple[int, str, dict[str, str]]]:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        fail(f"history 为空: {path}")
    header = lines[0].lstrip("\ufeff")
    if header == HEADER:
        expected = 20
    elif header == HEADER_19:
        expected = 19
    elif header == HEADER_18:
        expected = 18
    else:
        fail(f"表头不匹配，期望 18/19/20 列: {path}")
    rows: list[tuple[int, str, dict[str, str]]] = []
    seen_timestamps: dict[str, int] = {}
    for lineno, raw in enumerate(lines[1:], start=2):
        line = raw.rstrip("\r")
        if not line.strip():
            continue
        fields = line.split("\t")
        if len(fields) != expected:
            fail(f"{path} 第 {lineno} 行: 列数 {len(fields)} != {expected}")
        # 18/19 列旧行统一补 run_id/run_attempt=`-`，输出始终是 20 列。
        if expected == 18:
            fields.extend(["-", "-"])
        elif expected == 19:
            fields.append("-")
        row = dict(zip(COLUMNS, fields))
        for key in ("timestamp", "version", "mode"):
            if not row[key].strip():
                fail(f"{path} 第 {lineno} 行: {key} 为空")
        try:
            datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00"))
        except ValueError:
            fail(f"{path} 第 {lineno} 行: 非法 timestamp {row['timestamp']!r}")
        previous = seen_timestamps.get(row["timestamp"])
        if previous is not None:
            fail(f"{path} 第 {lineno} 行: timestamp 与第 {previous} 行重复")
        seen_timestamps[row["timestamp"]] = lineno
        # v0.9.374：第 17 列 judge 只允许四种值，写错会让回放静默跳过整批行。
        judge = row.get("judge", "").strip().lower()
        if judge not in ("ratio", "relative", "abs", "unknown", ""):
            fail(f"{path} 第 {lineno} 行: judge 非法 {row['judge']!r}")
        # v0.9.389：第 18 列 data（这条样本是 CLI 自解析数据还是 pin 的 chroot 参考数据）。
        # 两套数据实测差 3.6~9.6%，与 15% 的 ratio 容差同量级，混表会让基线不可解释。
        data = row.get("data", "").strip().lower()
        if data not in ("host", "chroot", "unknown", ""):
            fail(f"{path} 第 {lineno} 行: data 非法 {row['data']!r}")
        # v0.9.403：第 19 列 run_id。CI 行是纯数字，本地/旧行是 `-`。
        run_id = row.get("run_id", "").strip() or "-"
        if run_id != "-" and not run_id.isdigit():
            fail(f"{path} 第 {lineno} 行: run_id 非法 {row.get('run_id')!r}")
        # v0.9.411：第 20 列 run_attempt。gh run rerun 复用 run_id，只有 attempt
        # 能区分同一 run 的两套样本；本地/旧行写 `-`。
        run_attempt = row.get("run_attempt", "").strip() or "-"
        if run_attempt != "-" and (not run_attempt.isdigit() or int(run_attempt) < 1):
            fail(f"{path} 第 {lineno} 行: run_attempt 非法 {row.get('run_attempt')!r}")
        for key in ("p50_ms", "p95_ms", "p99_ms", "mean_ms", "thr_ms", "margin_pct"):
            try:
                value = float(row[key])
            except ValueError:
                fail(f"{path} 第 {lineno} 行: {key} 不是数字: {row[key]!r}")
            if not math.isfinite(value):
                fail(f"{path} 第 {lineno} 行: {key} 不是有限数字: {row[key]!r}")
        rows.append((lineno, "\t".join(fields), row))
    return rows


def classify(row: dict[str, str], wanted_version: str | None) -> str:
    """返回空字符串表示保留，否则返回丢弃原因。"""
    if row["mode"] != "decode-gate":
        return "mode"
    # v0.9.370：失败行也落盘（留痕），但绝不参与基线；unknown/缺失按旧行处理。
    if row.get("gate", "").strip().lower() == "fail":
        return "gate_fail"
    if wanted_version is not None and row["version"] != wanted_version:
        return "version"
    if not SEMVER_RE.fullmatch(row["version"]):
        return "version_format"

    if not row["cpu_model"].strip() or not row["cpu_cores"].strip() or not row["host_name"].strip():
        return "host_missing"
    try:
        cores = int(row["cpu_cores"])
    except ValueError:
        return "cores_invalid"
    if cores < 1:
        return "cores_invalid"

    fp_reason = host_key_reason(row, cores)
    if fp_reason:
        return fp_reason

    p50 = float(row["p50_ms"])
    p95 = float(row["p95_ms"])
    thr = float(row["thr_ms"])
    margin = float(row["margin_pct"])

    if p50 <= 0:
        return "p50_nonpositive"
    if p95 <= 0:
        return "p95_nonpositive"
    if thr <= 0:
        return "thr_nonpositive"
    if thr > CAP_MS:
        return "thr_over_cap"
    if margin < 0:
        return "margin_negative"

    calculated = (thr - p95) / thr * 100.0
    if abs(calculated - margin) > MARGIN_TOLERANCE:
        return "margin_mismatch"
    return ""


def write_output(path: Path | None, lines: list[str]) -> None:
    text = "\n".join([HEADER, *lines]) + "\n"
    if path is None:
        sys.stdout.write(text)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(text, encoding="utf-8")
    temporary.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser(description="按样本口径过滤 perf-history.tsv")
    parser.add_argument("--history", default="bench/perf-history.tsv", help="输入 history TSV")
    parser.add_argument("--output", help="输出 TSV；省略则写 stdout")
    parser.add_argument("--version", help="只保留指定版本，例如 0.9.344")
    parser.add_argument("--host", help="只保留指定 host_name")
    parser.add_argument("--data", choices=("any", "host", "chroot"), default="any",
                        help="只保留指定数据口径（host 含 unknown 老行；默认 any）")
    args = parser.parse_args()

    history = Path(args.history)
    output = Path(args.output) if args.output else None
    if not history.is_file():
        fail(f"history 不存在: {history}")
    if output is not None and output.resolve() == history.resolve():
        fail("输出不能覆盖输入 history")

    rows = read_rows(history)
    kept: list[str] = []
    dropped = Counter()
    kept_judge = Counter()
    kept_data = Counter()
    kept_hosts = Counter()
    version_total = 0
    version_kept = 0

    for lineno, line, row in rows:
        if args.version is not None and row["mode"] == "decode-gate" and row["version"] == args.version:
            version_total += 1
        if args.host is not None and row["host_name"] != args.host:
            dropped["host_filter"] += 1
            continue
        # v0.9.389：unknown 归 host 家族——0.9.388 之前不存在 chroot 行（A/B 显式关写），
        # 老行无法追溯，按「未 pin」处理才与历史基线口径一致。
        family = "chroot" if row.get("data", "").strip().lower() == "chroot" else "host"
        if args.data != "any" and family != args.data:
            dropped["data_filter"] += 1
            continue
        reason = classify(row, args.version)
        if reason:
            dropped[reason] += 1
            continue
        kept.append(line)
        # v0.9.374：kept 里按判定方式分桶（ratio 才是 ratio 门禁的证据量）。
        kept_judge[row.get("judge", "").strip().lower() or "unknown"] += 1
        kept_data[row.get("data", "").strip().lower() or "unknown"] += 1
        kept_hosts[row["host_name"]] += 1
        if args.version is not None and row["version"] == args.version:
            version_kept += 1

    write_output(output, kept)

    target = str(output) if output is not None else "stdout"
    version_text = (
        f"version {args.version} kept {version_kept}/{version_total}"
        if args.version is not None
        else f"versions {len({row['version'] for _, _, row in rows})}"
    )
    # v0.9.374：kept 里各判定方式的行数。ratio 是「ratio 门禁真正判过」的证据量，
    # 回放/拍板看它；abs 行只说明当时 thr 落到 env abs，不能拿来验 ratio 口径。
    judge_text = " ".join(f"{name} {kept_judge[name]}" for name in
                          ("ratio", "relative", "abs", "unknown"))
    # v0.9.389：kept 里各数据口径的行数——回答「这批基线是同一种数据测的吗」。
    data_text = " ".join(f"{name} {kept_data[name]}" for name in ("host", "chroot", "unknown"))
    print(
        f"PERF_FILTER OK | input {len(rows)} | kept {len(kept)} | "
        f"dropped {sum(dropped.values())} | {version_text} | output {target} | "
        f"judge {judge_text} | data {data_text}",
        file=sys.stderr,
    )
    for reason, count in sorted(dropped.items()):
        print(f"PERF_FILTER DROP | {reason} {count}", file=sys.stderr)
    print(
        "PERF_FILTER NOTE | v0.9.370 起失败行也落盘（gate=fail），一律按 gate_fail 剔除；旧行无 gate 状态，margin<0 仍作为部分 fail 识别",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
