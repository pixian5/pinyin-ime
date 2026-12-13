#!/usr/bin/env python3
"""check_repeat_sidecar.py 的离线自测（v0.9.429）。"""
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


def row(gate: str = "ok", run: str = "123", attempt: str = "1", version: str = "") -> str:
    version = version or CURRENT_VERSION
    return "\t".join(
        [
            "2026-12-13T13:02:14+00:00",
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
        ("filename mismatch", HEADER + "\n" + row() + "\n", 1, ["--run", "999"]),
        ("explicit run/attempt", HEADER + "\n" + row() + "\n", 0, ["--run", "123", "--attempt", "1"]),
    ]
    passed = 0
    for name, text, expect, extra in cases:
        if run_case(name, text, expect, extra):
            passed += 1
    total = len(cases)
    print(f"CHECK_REPEAT_SIDECAR_TEST {passed}/{total}")
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
