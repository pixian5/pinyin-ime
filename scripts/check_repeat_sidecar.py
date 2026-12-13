#!/usr/bin/env python3
"""校验 repeat sidecar 的完整契约（v0.9.429）。

生产端（CI 的 Export repeat snapshot）与取数端（pull-ci-repeat / history-sync）
各自校验过一部分，但生产端此前只统计 ok/fail，坏文件仍会被上传，等回捡时才
暴露。本脚本是生产端的第一道闸：文件名、20 列顺序、行宽、gate 取值、
run_id/run_attempt、version、p95 与时间戳全部对齐后才允许作为证据上传。

用法：
  python3 scripts/check_repeat_sidecar.py --file perf-repeat-123-a1.tsv
  python3 scripts/check_repeat_sidecar.py --file x.tsv --run 123 --attempt 1
退出码：0 通过；1 契约不符；2 参数/文件错误。
"""
from __future__ import annotations

import argparse
import datetime as dt
import math
import re
import sys
from pathlib import Path

EXPECTED_HEADER = [
    "timestamp",
    "version",
    "mode",
    "p50_ms",
    "p95_ms",
    "p99_ms",
    "mean_ms",
    "env",
    "thr_ms",
    "margin_pct",
    "cpu_model",
    "cpu_cores",
    "host_name",
    "host",
    "load1",
    "gate",
    "judge",
    "data",
    "run_id",
    "run_attempt",
]
NAME_RE = re.compile(r"perf-repeat-([0-9]+)-a([0-9]+)\.tsv$")


def fail(message: str) -> "NoReturn":
    print(f"REPEAT SIDECAR FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="校验 repeat sidecar 契约")
    parser.add_argument("--file", required=True, help="sidecar TSV 路径")
    parser.add_argument("--run", help="期望的 GitHub run id；省略时从文件名解析")
    parser.add_argument("--attempt", help="期望的 run attempt；省略时从文件名解析")
    parser.add_argument(
        "--version",
        help="期望的源码版本；省略时读仓库根目录 VERSION",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    path = Path(args.file)
    if not path.is_file():
        fail(f"文件不存在：{path}")
    if path.stat().st_size == 0:
        fail(f"文件为空：{path}")

    match = NAME_RE.search(path.name)
    if not match:
        fail(f"文件名不是 perf-repeat-<run>-a<attempt>.tsv：{path.name}")
    name_run, name_attempt = match.group(1), match.group(2)
    expect_run = str(args.run) if args.run is not None else name_run
    expect_attempt = str(args.attempt) if args.attempt is not None else name_attempt
    if not expect_run.isdigit():
        fail(f"--run 必须是纯数字：{expect_run}")
    if not expect_attempt.isdigit() or int(expect_attempt) < 1:
        fail(f"--attempt 必须是正整数：{expect_attempt}")
    if expect_run != name_run or expect_attempt != name_attempt:
        fail(
            "文件名与参数不符："
            f"文件名 run={name_run} attempt={name_attempt}，"
            f"参数 run={expect_run} attempt={expect_attempt}"
        )

    version = args.version
    if version is None:
        version_file = Path(__file__).resolve().parent.parent / "VERSION"
        if not version_file.is_file():
            fail(f"缺少 VERSION，无法校验版本：{version_file}")
        version = version_file.read_text(encoding="utf-8").strip()
    if not version:
        fail("期望版本为空")

    text = path.read_text(encoding="utf-8")
    lines = [ln.rstrip("\r\n") for ln in text.splitlines() if ln.strip()]
    if len(lines) < 2:
        fail("没有数据行")
    header = lines[0].split("\t")
    if header != EXPECTED_HEADER:
        fail(f"表头不是 20 列固定顺序：实际 {len(header)} 列")
    hmap = {name: i for i, name in enumerate(header)}

    rows = ok = fail_n = 0
    for lineno, line in enumerate(lines[1:], 2):
        row = line.split("\t")
        if len(row) != len(header):
            fail(f"第 {lineno} 行宽度 {len(row)}，期望 {len(header)}")
        gate = row[hmap["gate"]]
        if gate not in {"ok", "fail"}:
            fail(f"第 {lineno} 行 gate={gate!r}，只允许 ok/fail")
        run_id = row[hmap["run_id"]]
        if run_id != expect_run:
            fail(f"第 {lineno} 行 run_id={run_id!r}，期望 {expect_run}")
        run_attempt = row[hmap["run_attempt"]]
        if run_attempt != expect_attempt:
            fail(f"第 {lineno} 行 run_attempt={run_attempt!r}，期望 {expect_attempt}")
        row_version = row[hmap["version"]]
        if row_version != version:
            fail(f"第 {lineno} 行 version={row_version!r}，期望 {version}")
        p95 = row[hmap["p95_ms"]]
        try:
            p95_value = float(p95)
        except ValueError:
            fail(f"第 {lineno} 行 p95_ms 不是数字：{p95!r}")
        if not math.isfinite(p95_value) or p95_value <= 0:
            fail(f"第 {lineno} 行 p95_ms 非正或非有限：{p95!r}")
        stamp = row[hmap["timestamp"]]
        try:
            dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        except ValueError:
            fail(f"第 {lineno} 行 timestamp 不是 ISO 8601：{stamp!r}")
        rows += 1
        if gate == "ok":
            ok += 1
        else:
            fail_n += 1

    print(
        "REPEAT SIDECAR OK | "
        f"{path.name} | rows {rows} | ok {ok} | fail {fail_n} | version {version}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
