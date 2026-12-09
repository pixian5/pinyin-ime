#!/usr/bin/env python3
"""perf_trend.py 的最小自测：追加、去重、dry-run、拒绝低采样、拒绝坏表头。"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("perf_trend.py")


def payload(**overrides):
    data = {
        "version": "0.9.999",
        "timestamp": "2026-12-07T18:50:00+08:00",
        "env": "local",
        "host_cpu": "Test CPU",
        "cores": 2,
        "host_name": "test-host",
        "load1": "0.10",
        "thr_ms": 4.0,
        "p50_ms": 2.7,
        "p95_min_ms": 3.6,
        "p95_median_ms": 3.8,
        "p95_max_ms": 3.9,
        "cv_pct": 2.0,
        "margin_pct": 5.0,
        "runs": 10,
        "source": "run test",
        "over_thr": 0,
    }
    data.update(overrides)
    return data


def run(trend: Path, data: dict, *extra: str):
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--json", "--trend", str(trend), *extra],
        input=json.dumps(data),
        text=True,
        capture_output=True,
    )


def run_merge(trend: Path, artifact: Path, *extra: str):
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--trend", str(trend), "--merge", str(artifact), *extra],
        text=True,
        capture_output=True,
    )


def main() -> int:
    checks = 0
    with tempfile.TemporaryDirectory() as tmp:
        trend = Path(tmp) / "perf-trend.tsv"
        first = run(trend, payload())
        assert first.returncode == 0, first.stderr
        assert "TREND RECORDED" in first.stdout, first.stdout
        lines = trend.read_text(encoding="utf-8").splitlines()
        assert len(lines) == 2, lines
        assert lines[0].split("\t")[0] == "version", lines[0]
        assert len(lines[1].split("\t")) == 17, lines[1]
        checks += 1

        duplicate = run(trend, payload())
        assert duplicate.returncode == 0, duplicate.stderr
        assert "TREND SKIP" in duplicate.stdout, duplicate.stdout
        assert len(trend.read_text(encoding="utf-8").splitlines()) == 2
        checks += 1

        dry = Path(tmp) / "dry.tsv"
        result = run(dry, payload(source="run dry"), "--dry-run")
        assert result.returncode == 0, result.stderr
        assert "TREND DRY-RUN" in result.stdout, result.stdout
        assert not dry.exists()
        checks += 1

        low = run(Path(tmp) / "low.tsv", payload(runs=3, source="run low"))
        assert low.returncode != 0, low.stdout
        assert "runs 小于 10" in low.stderr, low.stderr
        checks += 1

        bad = Path(tmp) / "bad.tsv"
        bad.write_text("bad-header\n", encoding="utf-8")
        result = run(bad, payload(source="run bad"))
        assert result.returncode != 0, result.stdout
        assert "表头不匹配" in result.stderr, result.stderr
        checks += 1

        ci_trend = Path(tmp) / "ci.tsv"
        result = run(ci_trend, payload(runs=3, env="ci", source="ci run"), "--min-runs", "3")
        assert result.returncode == 0, result.stderr
        assert "TREND RECORDED" in result.stdout, result.stdout
        checks += 1

        # 0.9.342：同一 CI 表可同时容纳不同 thr 的行，比较时必须按 thr_ms 分组。
        ci_grouped = Path(tmp) / "ci-grouped.tsv"
        result = run(
            ci_grouped,
            payload(
                runs=3, env="ci", thr_ms=3.4, p50_ms=2.0,
                p95_min_ms=2.6, p95_median_ms=2.763, p95_max_ms=2.9,
                margin_pct=18.74, source="ci run 3.4",
            ),
            "--min-runs", "3",
        )
        assert result.returncode == 0, result.stderr
        result = run(
            ci_grouped,
            payload(
                runs=3, env="ci", thr_ms=3.8, p50_ms=2.0,
                p95_min_ms=2.9, p95_median_ms=3.0, p95_max_ms=3.1,
                margin_pct=21.05, source="ci run 3.8",
            ),
            "--min-runs", "3",
        )
        assert result.returncode == 0, result.stderr
        grouped_rows = ci_grouped.read_text(encoding="utf-8").splitlines()[1:]
        assert len(grouped_rows) == 2, grouped_rows
        assert {row.split("\t")[7] for row in grouped_rows} == {"3.400", "3.800"}, grouped_rows
        checks += 1

        artifact = Path(tmp) / "artifact.tsv"
        row = (Path(tmp) / "perf-trend.tsv").read_text(encoding="utf-8").splitlines()[1]
        artifact.write_text(
            "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\t"
            "thr_ms\tp50_ms\tp95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\t"
            "margin_pct\truns\tsource\tover_thr\n"
            + row.replace("\trun test", "\trun merge")
            + "\n",
            encoding="utf-8",
        )
        merge_target = Path(tmp) / "merge.tsv"
        result = run_merge(merge_target, artifact)
        assert result.returncode == 0, result.stderr
        assert "added 1" in result.stdout, result.stdout
        again = run_merge(merge_target, artifact)
        assert again.returncode == 0, again.stderr
        assert "added 0" in again.stdout, again.stdout
        checks += 1

        legacy = Path(tmp) / "legacy.tsv"
        legacy_row = "\t".join(row.split("\t")[:16]).replace("\trun test", "\trun legacy")
        legacy.write_text(
            "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\t"
            "thr_ms\tp50_ms\tp95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\t"
            "margin_pct\truns\tsource\n"
            + legacy_row
            + "\n",
            encoding="utf-8",
        )
        legacy_target = Path(tmp) / "legacy-target.tsv"
        result = run_merge(legacy_target, legacy)
        assert result.returncode == 0, result.stderr
        assert "added 1" in result.stdout, result.stdout
        assert legacy_target.read_text(encoding="utf-8").splitlines()[1].endswith("\t-")
        checks += 1

        # v0.9.358：--export-legacy 给旧消费方输出末列仍叫 over_cap 的副本。
        exported = Path(tmp) / "export-legacy.tsv"
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(trend),
             "--export-legacy", "--out", str(exported)],
            text=True, capture_output=True,
        )
        assert result.returncode == 0, result.stderr
        assert "TREND EXPORT LEGACY" in result.stdout, result.stdout
        export_lines = exported.read_text(encoding="utf-8").splitlines()
        assert export_lines[0].endswith("\tover_cap"), export_lines[0]
        assert len(export_lines) == 2, export_lines
        checks += 1

        legacy_export = Path(tmp) / "export-from-16col.tsv"
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(legacy),
             "--export-legacy", "--out", str(legacy_export)],
            text=True, capture_output=True,
        )
        assert result.returncode == 0, result.stderr
        legacy_lines = legacy_export.read_text(encoding="utf-8").splitlines()
        assert legacy_lines[0].endswith("\tover_cap"), legacy_lines[0]
        assert legacy_lines[1].endswith("\t-"), legacy_lines[1]
        checks += 1

    print(f"PERF_TREND_TEST OK ({checks}/11)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
