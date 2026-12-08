#!/usr/bin/env python3
"""gate-threshold.py 的宿主匹配自测：same / same-key / latest / none。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-threshold.py")
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1"
)


def history_row(p95: float, host_name: str, *, key: str = "Test CPU", fp_key: str | None = None, env: str = "local") -> str:
    fingerprint_key = fp_key if fp_key is not None else key
    return "\t".join([
        "2026-12-07T20:00:00+08:00", "0.9.999", "decode-gate",
        "2.500", f"{p95:.3f}", "0.000", "0.000", env, "4.000", "37.50",
        key, "2", host_name, f"{fingerprint_key}|2|4129432 kB", "0.47",
    ])


def run_case(
    tmp: Path,
    rows: list[str],
    *,
    host: str = "host-a",
    cpu: str = "Test CPU",
    env: str = "local",
    abs_ms: str = "3.3",
) -> list[str]:
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + ("\n" if rows else ""), encoding="utf-8")
    proc = subprocess.run(
        [
            sys.executable, str(SCRIPT),
            "--env", env, "--history", str(history),
            "--cpu", cpu, "--cores", "2", "--host", host,
            "--abs", abs_ms, "--abs-ci", "4.0", "--cap", "4.0",
            "--factor", "1.25", "--min-samples", "3",
        ],
        text=True, capture_output=True,
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.rstrip("\n").split("\t")


def main() -> int:
    checks = 0
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)

        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)])
        assert fields[1] == "relative", fields
        assert fields[12] == "same", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-b") for i in range(3)])
        assert fields[12] == "same-key", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        rows = [history_row(2.0, "host-b") for _ in range(3)]
        bad = history_row(3.0, "host-b").split("\t")
        bad[13] = "Other CPU|2|4129432 kB"
        rows.append("\t".join(bad))
        fields = run_case(tmp, rows)
        assert fields[12] == "same-key", fields
        assert float(fields[0]) == 2.5, fields
        checks += 1

        rows = [history_row(3.0, "host-a") for _ in range(2)]
        rows += [history_row(3.0, "host-b") for _ in range(3)]
        fields = run_case(tmp, rows)
        assert fields[12] == "same-key", fields
        assert float(fields[0]) == 3.8, fields
        checks += 1

        fields = run_case(tmp, [])
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        fields = run_case(
            tmp,
            [history_row(3.0 + i / 10, "host-b") for i in range(3)],
            host="host-a", cpu="Other CPU",
        )
        assert fields[1] == "relative", fields
        assert fields[12] == "latest", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        fields = run_case(
            tmp,
            [history_row(2.8 + i / 10, "host-b", env="ci") for i in range(3)],
            host="host-a", cpu="Other CPU", env="ci", abs_ms="4.0",
        )
        assert fields[1] == "abs", fields
        assert fields[12] == "latest", fields
        assert float(fields[0]) == 4.0, fields
        checks += 1

        history = tmp / "perf-history.tsv"
        history.write_text(HEADER + "\n", encoding="utf-8")
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--abs", "5.1", "--abs-ci", "4.0", "--cap", "4.0",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 2, proc
        assert "abs 必须在" in proc.stderr, proc.stderr
        checks += 1

    print(f"GATE_THRESHOLD_TEST OK ({checks}/8)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
