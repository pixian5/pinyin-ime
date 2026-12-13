#!/usr/bin/env python3
"""校验 CI 标定 artifact perf-calib-<run>[-a<attempt>].tsv 的完整契约。

背景：标定数据参与 D（同 run 标定折算）分析，此前 pull-ci-calib.sh 只检查表头含
total_med_ms，坏行/错 run/坏时间戳照样落盘，且已存在的坏文件永远 skip。本脚本把
schema、文件名、run/attempt、phase、version、时间戳与数值范围收成一套入口契约，
供 pull-ci-calib.sh 下载后校验、ci_static 全目录审计。

用法：
  check_calib_snapshot.py --file bench/calib/perf-calib-49173197961-a1.tsv
  check_calib_snapshot.py --file ... --infer-version --run 123 --attempt 1 --require-attempt
  check_calib_snapshot.py --dir bench/calib

退出码：0 通过；1 契约失败；2 参数错误。
"""

from __future__ import annotations

import argparse
import math
import re
import sys
from collections import Counter
from datetime import datetime
from pathlib import Path

HEADER_15 = (
    "timestamp\tcli_version\tphase\trun_id\thost_name\tcpu_model\tcores\t"
    "reps\tloop\ttotal_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\t"
    "type_med_ms\tcand_med_ms"
)
HEADER_16 = (
    "timestamp\tcli_version\tphase\trun_id\trun_attempt\thost_name\tcpu_model\tcores\t"
    "reps\tloop\ttotal_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\t"
    "type_med_ms\tcand_med_ms"
)
HEADERS = {15: HEADER_15, 16: HEADER_16}
NAME_RE = re.compile(r"perf-calib-([0-9]+)(?:-a([0-9]+))?\.tsv$")
VERSION_PATH = Path(__file__).resolve().parent.parent / "VERSION"


class ContractError(Exception):
    pass


def fail(msg: str) -> None:
    raise ContractError(msg)


def current_version() -> str:
    try:
        return VERSION_PATH.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def parse_int(value: str, label: str) -> int:
    try:
        return int(value)
    except ValueError:
        fail(f"{label} 不是整数: {value!r}")


def parse_positive(value: str, label: str) -> float:
    try:
        number = float(value)
    except ValueError:
        fail(f"{label} 不是数字: {value!r}")
    if not math.isfinite(number) or number <= 0:
        fail(f"{label} 必须是有限正数: {value!r}")
    return number


def validate_file(
    path: Path,
    expect_run: str | None = None,
    expect_attempt: str | None = None,
    expect_version: str | None = None,
    require_attempt: bool = False,
) -> tuple[int, str]:
    if not path.is_file():
        fail(f"{path}: 不是文件")
    match = NAME_RE.search(path.name)
    if not match:
        fail(f"{path.name}: 文件名不符合 perf-calib-<run>[-a<attempt>].tsv")
    name_run, name_attempt = match.group(1), match.group(2)
    if expect_run is not None and name_run != expect_run:
        fail(f"{path.name}: 文件名 run={name_run} 与期望 {expect_run} 不一致")
    if expect_attempt is not None and name_attempt != expect_attempt:
        fail(f"{path.name}: 文件名 attempt={name_attempt or '-'} 与期望 {expect_attempt} 不一致")
    if require_attempt and name_attempt is None:
        fail(f"{path.name}: 新下载 artifact 必须带 -a<attempt>")

    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        fail(f"{path.name}: 空文件")
    header = lines[0].lstrip("\ufeff")
    width = next((n for n, expected in HEADERS.items() if header == expected), None)
    if width is None:
        fail(f"{path.name}: 表头必须是 15 或 16 列固定顺序")
    if name_attempt is not None and width == 15:
        fail(f"{path.name}: 文件名带 attempt，数据必须是 16 列")

    rows: list[list[str]] = []
    phases: Counter[str] = Counter()
    version: str | None = None
    for lineno, raw in enumerate(lines[1:], start=2):
        line = raw.rstrip("\r")
        if not line or line.startswith("#"):
            continue
        cols = line.split("\t")
        if len(cols) != width:
            fail(f"{path.name} line {lineno}: 期望 {width} 列，实际 {len(cols)} 列")
        if width == 15:
            cols = cols[:4] + ["-"] + cols[4:]
        timestamp, cli_version, phase, run_id, run_attempt = cols[:5]
        try:
            dt = datetime.fromisoformat(timestamp)
        except ValueError:
            fail(f"{path.name} line {lineno}: timestamp 不是 ISO 8601: {timestamp!r}")
        if dt.tzinfo is None:
            fail(f"{path.name} line {lineno}: timestamp 缺时区: {timestamp!r}")
        if phase not in ("pre", "post"):
            fail(f"{path.name} line {lineno}: phase 非法 {phase!r}")
        if phases[phase]:
            fail(f"{path.name} line {lineno}: phase {phase!r} 重复")
        phases[phase] += 1
        if not run_id.isdigit() or run_id != name_run:
            fail(f"{path.name} line {lineno}: run_id={run_id!r} 与文件名 {name_run} 不一致")
        if width == 16:
            if not run_attempt.isdigit():
                fail(f"{path.name} line {lineno}: run_attempt 非法 {run_attempt!r}")
            if name_attempt is not None and run_attempt != name_attempt:
                fail(
                    f"{path.name} line {lineno}: run_attempt={run_attempt} "
                    f"与文件名 a{name_attempt} 不一致"
                )
        if version is None:
            version = cli_version
        elif cli_version != version:
            fail(f"{path.name} line {lineno}: cli_version 与首行不一致")
        if expect_version is not None and cli_version != expect_version:
            fail(f"{path.name} line {lineno}: cli_version={cli_version!r} 与期望 {expect_version} 不一致")
        if not cols[5] or not cols[6]:
            fail(f"{path.name} line {lineno}: host_name/cpu_model 为空")
        parse_int(cols[7], f"{path.name} line {lineno}: cores")
        parse_int(cols[8], f"{path.name} line {lineno}: reps")
        parse_int(cols[9], f"{path.name} line {lineno}: loop")
        total_med = parse_positive(cols[10], f"{path.name} line {lineno}: total_med_ms")
        total_min = parse_positive(cols[11], f"{path.name} line {lineno}: total_min_ms")
        total_max = parse_positive(cols[12], f"{path.name} line {lineno}: total_max_ms")
        if not (total_min <= total_med <= total_max):
            fail(
                f"{path.name} line {lineno}: total_med_ms={total_med} 不在 "
                f"[{total_min}, {total_max}] 内"
            )
        cv = float(cols[13]) if cols[13] else float("nan")
        if not math.isfinite(cv) or cv < 0:
            fail(f"{path.name} line {lineno}: cv_pct 必须是非负有限数")
        parse_positive(cols[14], f"{path.name} line {lineno}: type_med_ms")
        parse_positive(cols[15], f"{path.name} line {lineno}: cand_med_ms")
        rows.append(cols)

    if not rows:
        fail(f"{path.name}: 没有数据行")
    if version is None:
        fail(f"{path.name}: 没有 cli_version")
    return len(rows), version


def main() -> int:
    parser = argparse.ArgumentParser(description="校验标定 artifact 契约")
    parser.add_argument("--file", help="单个 perf-calib-*.tsv")
    parser.add_argument("--dir", help="审计目录下全部 *.tsv")
    parser.add_argument("--run", help="期望 run id")
    parser.add_argument("--attempt", help="期望 run attempt")
    parser.add_argument("--version", help="期望 cli_version（精确）")
    parser.add_argument(
        "--infer-version",
        action="store_true",
        help="按文件首条数据行的 cli_version 校验（用于刚下载的 artifact）",
    )
    parser.add_argument(
        "--require-attempt",
        action="store_true",
        help="要求文件名带 -a<attempt> 且数据为 16 列",
    )
    args = parser.parse_args()

    if bool(args.file) == bool(args.dir):
        parser.error("--file 与 --dir 必须且只能给一个")
    if args.dir and (args.run or args.attempt or args.version or args.require_attempt):
        parser.error("--dir 不能与 --run/--attempt/--version/--require-attempt 同用")
    if args.infer_version and args.version is not None:
        parser.error("--infer-version 与 --version 不能同用")

    try:
        if args.dir:
            files = sorted(Path(args.dir).glob("*.tsv"))
            if not files:
                fail(f"{args.dir}: 没有 *.tsv")
            total_rows = 0
            versions: set[str] = set()
            for path in files:
                rows, version = validate_file(path, expect_version=None)
                total_rows += rows
                versions.add(version)
                print(f"CALIB SNAPSHOT OK | {path.name} | rows {rows} | version {version}")
            print(
                "CALIB SNAPSHOT DIR OK | files "
                f"{len(files)} | rows {total_rows} | versions {', '.join(sorted(versions))}"
            )
        else:
            expect_version = None
            if not args.infer_version:
                expect_version = args.version or current_version() or None
            rows, version = validate_file(
                Path(args.file),
                expect_run=args.run,
                expect_attempt=args.attempt,
                expect_version=expect_version,
                require_attempt=args.require_attempt,
            )
            print(f"CALIB SNAPSHOT OK | {Path(args.file).name} | rows {rows} | version {version}")
        return 0
    except ContractError as exc:
        print(f"CALIB SNAPSHOT FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
