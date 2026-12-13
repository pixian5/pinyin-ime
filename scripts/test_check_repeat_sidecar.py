#!/usr/bin/env python3
"""check_repeat_sidecar.py 的离线自测（v0.9.437）。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "check_repeat_sidecar.py"
CURRENT_VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
HEADER = "\t".join(
    [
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
)


def row(
    gate: str = "ok",
    run: str = "123",
    attempt: str = "1",
    version: str = "",
    ts: str = "2026-12-13T13:02:14+00:00",
) -> str:
    version = version or CURRENT_VERSION
    return "\t".join(
        [
            ts,
            version,
            "decode-gate",
            "2.152",
            "3.035",
            "0.000",
            "0.000",
            "ci",
            "3.512",
            "13.57",
            "fake-cpu",
            "4",
            "fake-host",
            "fake|4",
            "1.26",
            gate,
            "ratio",
            "host",
            run,
            attempt,
        ]
    )


def run_case(name: str, text: str, expect: int, extra: list[str] | None = None) -> bool:
    with tempfile.TemporaryDirectory() as td:
        path = Path(td) / "perf-repeat-123-a1.tsv"
        path.write_text(text, encoding="utf-8")
        cmd = [sys.executable, str(SCRIPT), "--file", str(path)]
        if extra:
            cmd.extend(extra)
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    good = proc.returncode == expect
    print(f"{'PASS' if good else 'FAIL'} {name} rc={proc.returncode} expect={expect}")
    if not good:
        print(proc.stdout.strip())
        print(proc.stderr.strip())
    return good


def run_dir_case(name: str, files: list[tuple[str, str]], expect: int) -> bool:
    """目录审计用例：文件名与内容一起给定，验证跨版本与坏文件拦截。"""
    with tempfile.TemporaryDirectory() as td:
        for filename, text in files:
            (Path(td) / filename).write_text(text, encoding="utf-8")
        cmd = [sys.executable, str(SCRIPT), "--dir", td]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    good = proc.returncode == expect
    print(f"{'PASS' if good else 'FAIL'} {name} rc={proc.returncode} expect={expect}")
    if not good:
        print(proc.stdout.strip())
        print(proc.stderr.strip())
    return good


def run_history_case(
    name: str,
    side_text: str,
    hist_rows: list[str],
    expect: int,
    extra: list[str] | None = None,
) -> bool:
    """--history 覆盖校验：sidecar 必须包含 history 中同 run/attempt 的每条时间戳。"""
    with tempfile.TemporaryDirectory() as td:
        side = Path(td) / "perf-repeat-123-a1.tsv"
        side.write_text(side_text, encoding="utf-8")
        hist = Path(td) / "history.tsv"
        hist.write_text(HEADER + "\n" + "\n".join(hist_rows) + "\n", encoding="utf-8")
        cmd = [
            sys.executable,
            str(SCRIPT),
            "--file",
            str(side),
            "--history",
            str(hist),
        ]
        if extra:
            cmd.extend(extra)
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    good = proc.returncode == expect
    print(f"{'PASS' if good else 'FAIL'} {name} rc={proc.returncode} expect={expect}")
    if not good:
        print(proc.stdout.strip())
        print(proc.stderr.strip())
    return good


def main() -> int:
    cases: list[tuple[str, str, int, list[str] | None]] = [
        ("good", HEADER + "\n" + row() + "\n", 0, None),
        ("good fail row", HEADER + "\n" + row("ok") + "\n" + row("fail") + "\n", 0, None),
        ("empty", "", 1, None),
        ("header only", HEADER + "\n", 1, None),
        ("header wrong order", HEADER.replace("p95_ms\tp99_ms", "p99_ms\tp95_ms") + "\n" + row() + "\n", 1, None),
        ("short row", HEADER + "\n" + "\t".join(row().split("\t")[:19]) + "\n", 1, None),
        ("bad gate", HEADER + "\n" + row("unknown") + "\n", 1, None),
        ("bad run", HEADER + "\n" + row(run="456") + "\n", 1, None),
        ("bad attempt", HEADER + "\n" + row(attempt="2") + "\n", 1, None),
        ("bad version", HEADER + "\n" + row(version="0.0.1") + "\n", 1, None),
        ("bad p95", HEADER + "\n" + row().replace("\t3.035\t", "\tNaN\t") + "\n", 1, None),
        ("bad timestamp", HEADER + "\n" + row().replace("2026-12-13T13:02:14+00:00", "not-a-time") + "\n", 1, None),
        (
            "infer-version 接受历史版本",
            HEADER + "\n" + row(version="0.9.429") + "\n",
            0,
            ["--infer-version"],
        ),
        (
            "默认按当前 VERSION 拒绝历史版本",
            HEADER + "\n" + row(version="0.9.429") + "\n",
            1,
            None,
        ),
        ("filename mismatch", HEADER + "\n" + row() + "\n", 1, ["--run", "999"]),
        ("explicit run/attempt", HEADER + "\n" + row() + "\n", 0, ["--run", "123", "--attempt", "1"]),
    ]
    passed = 0
    for name, text, expect, extra in cases:
        if run_case(name, text, expect, extra):
            passed += 1

    dir_cases: list[tuple[str, list[tuple[str, str]], int]] = [
        (
            "dir 跨版本两份",
            [
                ("perf-repeat-101-a1.tsv", HEADER + "\n" + row(run="101", version="0.9.429") + "\n"),
                ("perf-repeat-102-a2.tsv", HEADER + "\n" + row(run="102", attempt="2") + "\n"),
            ],
            0,
        ),
        (
            "dir 忽略非 tsv",
            [
                ("perf-repeat-101-a1.tsv", HEADER + "\n" + row(run="101") + "\n"),
                ("notes.txt", "not a sidecar\n"),
            ],
            0,
        ),
        (
            "dir 第二份坏 gate",
            [
                ("perf-repeat-201-a1.tsv", HEADER + "\n" + row(run="201") + "\n"),
                ("perf-repeat-202-a1.tsv", HEADER + "\n" + row(run="202", gate="bad") + "\n"),
            ],
            1,
        ),
        ("dir 空目录", [], 1),
        (
            "dir 非约定文件名",
            [("foo.tsv", HEADER + "\n" + row(run="303") + "\n")],
            1,
        ),
        (
            "dir 文件内版本不一致",
            [
                (
                    "perf-repeat-301-a1.tsv",
                    HEADER
                    + "\n"
                    + row(run="301", version="0.9.429")
                    + "\n"
                    + row(run="301", version=CURRENT_VERSION)
                    + "\n",
                )
            ],
            1,
        ),
    ]
    for name, files, expect in dir_cases:
        if run_dir_case(name, files, expect):
            passed += 1

    side_ts = [f"2026-12-13T13:02:{14 + i}+00:00" for i in range(4)]
    side_gates = ["fail", "ok", "fail", "ok"]
    side_text = HEADER + "\n" + "\n".join(
        row(gate=g, ts=ts) for g, ts in zip(side_gates, side_ts)
    ) + "\n"
    history_cases: list[tuple[str, str, list[str], int]] = [
        (
            "history 子集全覆盖",
            side_text,
            [row(gate="fail", ts=side_ts[0]), row(gate="fail", ts=side_ts[2])],
            0,
        ),
        (
            "history 有一条漏在 sidecar",
            side_text,
            [row(gate="fail", ts=side_ts[0]), row(gate="fail", ts="2026-12-13T13:02:18+00:00")],
            1,
        ),
        (
            "history 同时间戳重复但 sidecar 只有一次",
            side_text,
            [row(gate="fail", ts=side_ts[0]), row(gate="fail", ts=side_ts[0])],
            1,
        ),
        (
            "history fail 行被 sidecar 改成 ok",
            HEADER + "\n" + "\n".join(
                row(gate=("ok" if i == 0 else g), ts=ts)
                for i, (g, ts) in enumerate(zip(side_gates, side_ts))
            ) + "\n",
            [row(gate="fail", ts=side_ts[0])],
            1,
        ),
    ]
    for name, text, hist_rows, expect in history_cases:
        if run_history_case(name, text, hist_rows, expect):
            passed += 1

    orphan_hist = [row(run="999", gate="fail", ts=side_ts[0])]
    if run_history_case("孤立 sidecar 默认不判坏", side_text, orphan_hist, 0):
        passed += 1
    if run_history_case(
        "孤立 sidecar require-history 拒绝",
        side_text,
        orphan_hist,
        1,
        ["--require-history"],
    ):
        passed += 1
    total = len(cases) + len(dir_cases) + len(history_cases) + 2
    print(f"CHECK_REPEAT_SIDECAR_TEST {passed}/{total}")
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
