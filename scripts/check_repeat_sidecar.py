#!/usr/bin/env python3
"""校验 repeat sidecar 的完整契约（v0.9.437）。

生产端（CI 的 Export repeat snapshot）与取数端（pull-ci-repeat / history-sync）
各自校验过一部分，但生产端此前只统计 ok/fail，坏文件仍会被上传，等回捡时才
暴露。本脚本是生产端的第一道闸：文件名、20 列顺序、行宽、gate 取值、
run_id/run_attempt、version、p95 与时间戳全部对齐后才允许作为证据上传。

v0.9.431：新增 `--dir` 全目录审计。`--file` 仍按当前 VERSION（或用 `--version`
指定）校验；`--dir` 逐个 sidecar 读取文件内首条数据行的 version，因此能一次
审计跨版本的历史 sidecar。CI 的 `ci_static` 用 `--dir bench/repeat` 防止仓库
中已存在的坏文件长期静默。

用法：
  python3 scripts/check_repeat_sidecar.py --file perf-repeat-123-a1.tsv
  python3 scripts/check_repeat_sidecar.py --file x.tsv --run 123 --attempt 1
  python3 scripts/check_repeat_sidecar.py --dir bench/repeat
  python3 scripts/check_repeat_sidecar.py --dir bench/repeat --history bench/perf-history.tsv
退出码：0 通过；1 契约不符；2 参数/文件错误。
"""
from __future__ import annotations

import argparse
import datetime as dt
import math
import re
import sys
from collections import Counter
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


class ContractError(Exception):
    """sidecar 契约不符；调用方既可走 CLI 退出 1，也可在 --dir 聚合时逐份捕获。"""


def fail(message: str) -> "NoReturn":
    raise ContractError(message)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="校验 repeat sidecar 契约")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--file", help="单个 sidecar TSV 路径")
    source.add_argument("--dir", help="sidecar 目录，审计其中全部 .tsv")
    parser.add_argument("--run", help="期望的 GitHub run id；省略时从文件名解析")
    parser.add_argument("--attempt", help="期望的 run attempt；省略时从文件名解析")
    parser.add_argument(
        "--version",
        help="期望的源码版本；省略时读仓库根目录 VERSION（--dir 时按文件内 version）",
    )
    parser.add_argument(
        "--infer-version",
        action="store_true",
        help="单文件模式按首条数据行 version 校验（用于刚下载、尚未改名的 artifact）",
    )
    parser.add_argument(
        "--history",
        help="perf-history.tsv；给定时要求每份 sidecar 原样包含同 run/attempt 的全部 history 行",
    )
    parser.add_argument(
        "--require-history",
        action="store_true",
        help="要求 sidecar 的 run/attempt 必须存在于 history（防止孤立证据通过目录审计）",
    )
    args = parser.parse_args()
    if args.dir and args.version is not None:
        parser.error("--version 不能与 --dir 同用：目录审计按每个文件内部的 version")
    if args.dir and (args.run is not None or args.attempt is not None):
        parser.error("--run/--attempt 不能与 --dir 同用：目录审计按每个文件名解析")
    if args.dir and args.infer_version:
        parser.error("--infer-version 只能用于 --file：目录模式本来就按文件内 version")
    if args.infer_version and args.version is not None:
        parser.error("--infer-version 与 --version 不能同用")
    if args.require_history and args.history is None:
        parser.error("--require-history 必须配合 --history 使用")
    return args


def load_history_rows(path: Path) -> dict[tuple[str, str], Counter[str]]:
    """按 (run_id, run_attempt) 汇总 history 的完整行，用于检查 sidecar 是否漏行/改值。"""
    if not path.is_file():
        fail(f"history 文件不存在：{path}")
    lines = [ln.rstrip("\r\n") for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if len(lines) < 2:
        fail(f"history 没有数据行：{path}")
    header = lines[0].split("\t")
    hmap = {name: i for i, name in enumerate(header)}
    need = {"run_id", "run_attempt", "timestamp"}
    if not need.issubset(hmap):
        fail(f"history 缺少列：{sorted(need - set(hmap))}")
    out: dict[tuple[str, str], Counter[str]] = {}
    for lineno, line in enumerate(lines[1:], 2):
        row = line.split("\t")
        if len(row) != len(header):
            fail(f"history 第 {lineno} 行宽度 {len(row)}，期望 {len(header)}")
        key = (row[hmap["run_id"]], row[hmap["run_attempt"]])
        out.setdefault(key, Counter())[line] += 1
    return out


def validate_file(
    path: Path,
    expect_run: str | None = None,
    expect_attempt: str | None = None,
    version: str | None = None,
    history_by_key: dict[tuple[str, str], Counter[str]] | None = None,
    require_history: bool = False,
) -> tuple[int, int, int, str]:
    """校验单个文件，返回 (rows, ok, fail, version)。

    version=None 表示从首条数据行读取，供跨版本目录审计使用；否则必须精确匹配。
    """
    if not path.is_file():
        fail(f"文件不存在：{path}")
    if path.stat().st_size == 0:
        fail(f"文件为空：{path}")

    match = NAME_RE.search(path.name)
    if not match:
        fail(f"文件名不是 perf-repeat-<run>-a<attempt>.tsv：{path.name}")
    name_run, name_attempt = match.group(1), match.group(2)
    expect_run = str(expect_run) if expect_run is not None else name_run
    expect_attempt = str(expect_attempt) if expect_attempt is not None else name_attempt
    if not expect_run.isdigit():
        fail(f"{path.name}: --run 必须是纯数字：{expect_run}")
    if not expect_attempt.isdigit() or int(expect_attempt) < 1:
        fail(f"{path.name}: --attempt 必须是正整数：{expect_attempt}")
    if expect_run != name_run or expect_attempt != name_attempt:
        fail(
            f"{path.name}: 文件名与参数不符："
            f"文件名 run={name_run} attempt={name_attempt}，"
            f"参数 run={expect_run} attempt={expect_attempt}"
        )

    text = path.read_text(encoding="utf-8")
    lines = [ln.rstrip("\r\n") for ln in text.splitlines() if ln.strip()]
    if len(lines) < 2:
        fail(f"{path.name}: 没有数据行")
    header = lines[0].split("\t")
    if header != EXPECTED_HEADER:
        fail(f"{path.name}: 表头不是 20 列固定顺序：实际 {len(header)} 列")
    hmap = {name: i for i, name in enumerate(header)}

    if version is None:
        # 目录审计：按该文件自己的首条数据行取 version，历史 sidecar 不强制等于当前 VERSION。
        first = lines[1].split("\t")
        if len(first) != len(header):
            fail(f"{path.name}: 第 2 行宽度 {len(first)}，期望 {len(header)}")
        version = first[hmap["version"]]
    if not version:
        fail(f"{path.name}: 期望版本为空")

    rows = ok = fail_n = 0
    seen_lines: Counter[str] = Counter()
    for lineno, line in enumerate(lines[1:], 2):
        row = line.split("\t")
        if len(row) != len(header):
            fail(f"{path.name}: 第 {lineno} 行宽度 {len(row)}，期望 {len(header)}")
        gate = row[hmap["gate"]]
        if gate not in {"ok", "fail"}:
            fail(f"{path.name}: 第 {lineno} 行 gate={gate!r}，只允许 ok/fail")
        run_id = row[hmap["run_id"]]
        if run_id != expect_run:
            fail(f"{path.name}: 第 {lineno} 行 run_id={run_id!r}，期望 {expect_run}")
        run_attempt = row[hmap["run_attempt"]]
        if run_attempt != expect_attempt:
            fail(
                f"{path.name}: 第 {lineno} 行 run_attempt={run_attempt!r}，"
                f"期望 {expect_attempt}"
            )
        row_version = row[hmap["version"]]
        if row_version != version:
            fail(f"{path.name}: 第 {lineno} 行 version={row_version!r}，期望 {version}")
        p95 = row[hmap["p95_ms"]]
        try:
            p95_value = float(p95)
        except ValueError:
            fail(f"{path.name}: 第 {lineno} 行 p95_ms 不是数字：{p95!r}")
        if not math.isfinite(p95_value) or p95_value <= 0:
            fail(f"{path.name}: 第 {lineno} 行 p95_ms 非正或非有限：{p95!r}")
        stamp = row[hmap["timestamp"]]
        try:
            dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        except ValueError:
            fail(f"{path.name}: 第 {lineno} 行 timestamp 不是 ISO 8601：{stamp!r}")
        seen_lines[line] += 1
        rows += 1
        if gate == "ok":
            ok += 1
        else:
            fail_n += 1

    if history_by_key is not None and require_history:
        # 孤立证据：sidecar 有 run/attempt，history 里却找不到对应行。开工快照会显示
        # partial，但目录审计不能把它当通过；否则一份手工 sidecar 可以绕过取证链。
        if (expect_run, expect_attempt) not in history_by_key:
            fail(
                f"{path.name}: history 中没有 run={expect_run} attempt={expect_attempt} "
                f"的记录，sidecar 是孤立证据"
            )
    if history_by_key is not None:
        # 完整取证：sidecar 必须原样包含 history 中同 run/attempt 的每一条完整行。
        # history 在失败回滚后只剩 fail 行，sidecar 则是完整重复分布；漏行、改 gate、
        # 改 p95 或改 host 都不会破坏 sidecar 内部 schema，但会让证据链静默失真。
        expected = history_by_key.get((expect_run, expect_attempt), Counter())
        for hist_line, count in expected.items():
            if seen_lines[hist_line] < count:
                stamp = hist_line.split("\t")[EXPECTED_HEADER.index("timestamp")]
                fail(
                    f"{path.name}: history 行 timestamp={stamp!r} 未在 sidecar 原样出现"
                    f"（{seen_lines[hist_line]} 次，少于 history 的 {count} 次）"
                )
    return rows, ok, fail_n, version


def current_version() -> str:
    version_file = Path(__file__).resolve().parent.parent / "VERSION"
    if not version_file.is_file():
        fail(f"缺少 VERSION，无法校验版本：{version_file}")
    version = version_file.read_text(encoding="utf-8").strip()
    if not version:
        fail("期望版本为空")
    return version


def run(args: argparse.Namespace) -> int:
    history_by_key = (
        load_history_rows(Path(args.history)) if args.history else None
    )
    if args.file:
        path = Path(args.file)
        if args.infer_version:
            version = None  # 由 validate_file 从首条数据行读取
        elif args.version is not None:
            version = args.version
        else:
            version = current_version()
        rows, ok, fail_n, version = validate_file(
            path, args.run, args.attempt, version, history_by_key, args.require_history
        )
        print(
            "REPEAT SIDECAR OK | "
            f"{path.name} | rows {rows} | ok {ok} | fail {fail_n} | version {version}"
        )
        return 0

    directory = Path(args.dir)
    if not directory.is_dir():
        fail(f"目录不存在：{directory}")
    files = sorted(p for p in directory.iterdir() if p.is_file() and p.suffix == ".tsv")
    if not files:
        fail(f"目录内没有 .tsv sidecar：{directory}")

    total_rows = total_ok = total_fail = 0
    versions: set[str] = set()
    for path in files:
        # 跨版本审计：version=None 时由每个文件的首条数据行决定，单文件内部仍严格一致。
        rows, ok, fail_n, version = validate_file(
            path, None, None, None, history_by_key, args.require_history
        )
        total_rows += rows
        total_ok += ok
        total_fail += fail_n
        versions.add(version)
        print(
            "REPEAT SIDECAR OK | "
            f"{path.name} | rows {rows} | ok {ok} | fail {fail_n} | version {version}"
        )
    print(
        "REPEAT SIDECAR DIR OK | "
        f"files {len(files)} | rows {total_rows} | ok {total_ok} | "
        f"fail {total_fail} | versions {','.join(sorted(versions))}"
    )
    return 0


def main() -> int:
    try:
        args = parse_args()
        return run(args)
    except ContractError as error:
        print(f"REPEAT SIDECAR FAIL: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
