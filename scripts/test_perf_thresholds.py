#!/usr/bin/env python3
"""perf_thresholds.py 的配置自测：默认值、上限、覆盖路径和非法值。"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("perf_thresholds.py")
DEFAULT = Path(__file__).resolve().parents[1] / "bench" / "perf" / "thresholds.json"


def run(*args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        text=True,
        capture_output=True,
        env=env,
    )


def main() -> int:
    checks = 0
    proc = run("--json")
    assert proc.returncode == 0, proc.stderr
    data = json.loads(proc.stdout)
    assert data["local_abs_ms"] == 3.3, data
    assert data["ci_abs_ms"] == 4.0, data
    assert data["cap_ms"] == 4.0, data
    assert data["relative_guard_ms"] == 3.9, data
    assert data["relative_guard_ms"] <= data["cap_ms"], data
    assert data["relative_factor"] == 1.25, data
    assert data["ratio_factor"] == 1.15, data
    assert data["baseline_stat"] == "median", data
    assert data["ratio_global_fallback"] is False, data
    assert data["trend_thr_ms"] == 4.0, data
    assert data["ci_abs_ms"] <= data["cap_ms"], data
    checks += 1

    proc = run("--get", "CI_ABS_MS")
    assert proc.returncode == 0 and proc.stdout.strip() == "4.0", proc
    checks += 1

    proc = run("--shell")
    assert proc.returncode == 0, proc.stderr
    assert "LOCAL_ABS_MS=3.3" in proc.stdout, proc.stdout
    assert "RELATIVE_GUARD_MS=3.9" in proc.stdout, proc.stdout
    assert "RATIO_FACTOR=1.15" in proc.stdout, proc.stdout
    assert "BASELINE_STAT=median" in proc.stdout, proc.stdout
    assert "RATIO_GLOBAL_FALLBACK=0" in proc.stdout, proc.stdout
    assert "TREND_THR_MS=4.0" in proc.stdout, proc.stdout
    checks += 1

    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)
        custom = tmp / "thresholds.json"
        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["ci_abs_ms"] = 3.8
        custom.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(custom), "--get", "ci_abs_ms")
        assert proc.returncode == 0 and proc.stdout.strip() == "3.8", proc
        checks += 1

        env = os.environ.copy()
        env["PINYIN_IME_THRESHOLD_CONFIG"] = str(custom)
        proc = run("--get", "ci_abs_ms", env=env)
        assert proc.returncode == 0 and proc.stdout.strip() == "3.8", proc
        checks += 1

        bad = tmp / "bad.json"
        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["relative_factor"] = 1.0
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "relative_factor" in proc.stderr, proc.stderr
        checks += 1

        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["ratio_factor"] = 1.0
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "ratio_factor" in proc.stderr, proc.stderr
        checks += 1

        # v0.9.396：baseline_stat 只允许 median/p75，拼错必须拒绝，不能静默落回中位。
        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["baseline_stat"] = "max"
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "baseline_stat" in proc.stderr, proc.stderr
        checks += 1

        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["ratio_global_fallback"] = "yes"
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "ratio_global_fallback" in proc.stderr, proc.stderr
        checks += 1

        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        del payload["cap_ms"]
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "cap_ms" in proc.stderr, proc.stderr
        checks += 1

        # v0.9.375：ci_mode 是「CI 口径不改 workflow 就能切换」的唯一开关。
        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["ci_mode"] = "abs"
        custom.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(custom), "--shell")
        assert proc.returncode == 0, proc.stderr
        assert "CI_MODE=abs" in proc.stdout, proc.stdout
        checks += 1

        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["ci_mode"] = "bogus"
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "ci_mode" in proc.stderr, proc.stderr
        checks += 1

        # v0.9.376：group_min_samples 必须能导出到 shell，且非法值拒绝。
        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["group_min_samples"] = 3
        custom.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(custom), "--shell")
        assert proc.returncode == 0, proc.stderr
        assert "GROUP_MIN_SAMPLES=3" in proc.stdout, proc.stdout
        checks += 1

        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["group_min_samples"] = 0
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "group_min_samples" in proc.stderr, proc.stderr
        checks += 1

        payload = json.loads(DEFAULT.read_text(encoding="utf-8"))
        payload["relative_guard_ms"] = 4.1
        bad.write_text(json.dumps(payload), encoding="utf-8")
        proc = run("--config", str(bad))
        assert proc.returncode == 2, proc
        assert "relative_guard_ms" in proc.stderr, proc.stderr
        checks += 1

    print(f"PERF_THRESHOLDS_TEST OK ({checks}/15)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
