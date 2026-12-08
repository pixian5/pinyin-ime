#!/usr/bin/env python3
"""gate-threshold.py 的宿主维度 + relative 护栏自测。"""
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
    margin = (4.0 - p95) / 4.0 * 100.0
    return "\t".join([
        "2026-12-07T20:00:00+08:00", "0.9.999", "decode-gate",
        "2.500", f"{p95:.3f}", "0.000", "0.000", env, "4.000", f"{margin:.2f}",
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
    guard_ms: str | None = None,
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
            *(["--guard", guard_ms] if guard_ms is not None else []),
        ],
        text=True, capture_output=True,
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.rstrip("\n").split("\t")


def main() -> int:
    checks = 0
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)

        # 同宿主满 3 条：relative 3.9ms。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)])
        assert fields[1] == "relative", fields
        assert fields[12] == "same", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        # 只有另一台宿主满 3 条：禁止跨宿主，回退 abs 3.3ms。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-b") for i in range(3)])
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # 当前宿主只有 2 条，另一台有 3 条：仍不得借另一台。
        rows = [history_row(3.0, "host-a") for _ in range(2)]
        rows += [history_row(3.0 + i / 10, "host-b") for i in range(3)]
        fields = run_case(tmp, rows)
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # 宿主指纹 CPU 不匹配的行必须被过滤，剩余 3 条仍可算 relative。
        rows = [history_row(2.0, "host-b") for _ in range(3)]
        bad = history_row(3.0, "host-b").split("\t")
        bad[13] = "Other CPU|2|4129432 kB"
        rows.append("\t".join(bad))
        fields = run_case(tmp, rows, host="host-b")
        assert fields[12] == "same", fields
        assert float(fields[0]) == 2.5, fields
        checks += 1

        # 同宿主 raw 4.25：默认软护栏 3.9，不允许顶到 4.0 cap。
        fields = run_case(tmp, [history_row(3.3 + i / 10, "host-a") for i in range(3)])
        assert fields[1] == "relative", fields
        assert fields[12] == "same", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        # 自定义软护栏 3.7：同一组 raw 4.25 被压到 3.7。
        fields = run_case(
            tmp, [history_row(3.3 + i / 10, "host-a") for i in range(3)],
            guard_ms="3.7",
        )
        assert float(fields[0]) == 3.7, fields
        checks += 1

        # 旧 history 的负 margin 坏行必须被阈值窗口过滤；否则 7 条坏行会把
        # 中位数抬到 3.9，剩下的 3 条好样本应只算出 2.7。
        good = [history_row(2.0 + i / 10, "host-a") for i in range(3)]
        bad = history_row(3.9, "host-a").split("\t")
        bad[8] = "3.600"
        bad[9] = "-8.33"
        fields = run_case(tmp, good + ["\t".join(bad) for _ in range(7)])
        assert fields[1] == "relative", fields
        assert float(fields[0]) == 2.7, fields
        checks += 1

        # 空 history：abs + none。
        fields = run_case(tmp, [])
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # 同 CPU、不同宿主：abs + none，不再 latest。
        fields = run_case(
            tmp,
            [history_row(3.0 + i / 10, "host-b") for i in range(3)],
            host="host-a", cpu="Other CPU",
        )
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # CI 新宿主：abs-ci 4.0 + none，不借其他 CI 宿主。
        fields = run_case(
            tmp,
            [history_row(2.8 + i / 10, "host-b", env="ci") for i in range(3)],
            host="host-a", cpu="Other CPU", env="ci", abs_ms="4.0",
        )
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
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

        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--guard", "4.1",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 2, proc
        assert "guard 必须在" in proc.stderr, proc.stderr
        checks += 1

    print(f"GATE_THRESHOLD_TEST OK ({checks}/12)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
