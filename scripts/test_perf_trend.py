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


def run_drift(trend: Path, *extra: str):
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--trend", str(trend), "--drift", *extra],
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
        assert len(lines[1].split("\t")) == 19, lines[1]
        assert lines[1].split("\t")[-1] == "unknown", lines[1]  # 缺省 data
        assert lines[1].split("\t")[-2] == "unknown", lines[1]  # 缺省 judge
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
        # 17 列旧 artifact（无 judge）：合并时补 unknown
        artifact.write_text(
            "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\t"
            "thr_ms\tp50_ms\tp95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\t"
            "margin_pct\truns\tsource\tover_thr\n"
            + "\t".join(row.split("\t")[:17]).replace("\trun test", "\trun merge")
            + "\n",
            encoding="utf-8",
        )
        merge_target = Path(tmp) / "merge.tsv"
        result = run_merge(merge_target, artifact)
        assert result.returncode == 0, result.stderr
        assert "added 1" in result.stdout, result.stdout
        merged_row = merge_target.read_text(encoding="utf-8").splitlines()[1]
        assert merged_row.endswith("\tunknown\tunknown"), merged_row  # judge + data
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
        legacy_merged = legacy_target.read_text(encoding="utf-8").splitlines()[1]
        assert legacy_merged.endswith("\t-\tunknown\tunknown"), legacy_merged
        checks += 1

        header = (Path(tmp) / "perf-trend.tsv").read_text(encoding="utf-8").splitlines()[0]
        ci_artifact = Path(tmp) / "ci-artifact.tsv"
        ci_artifact.write_text(
            header + "\n" + row.replace("\trun test", "\tci-run 123 a1") + "\n",
            encoding="utf-8",
        )
        ci_target = Path(tmp) / "ci-target.tsv"
        result = run_merge(ci_target, ci_artifact, "--expect-run", "123", "--expect-attempt", "1")
        assert result.returncode == 0, result.stderr
        assert "added 1" in result.stdout, result.stdout
        checks += 1

        result = run_merge(Path(tmp) / "ci-bad-run.tsv", ci_artifact, "--expect-run", "999")
        assert result.returncode != 0 and "与期望 999" in result.stderr, result.stderr
        checks += 1

        result = run_merge(Path(tmp) / "ci-bad-attempt.tsv", ci_artifact, "--expect-run", "123", "--expect-attempt", "2")
        assert result.returncode != 0 and "与期望 2" in result.stderr, result.stderr
        checks += 1

        # v0.9.380/v0.9.391：17 列旧表（末列 over_thr）读入时就地迁移成 19 列，
        # 行补 judge 与 data（都记 unknown，读侧 unknown 归 host 家族）。
        old17 = Path(tmp) / "old17.tsv"
        old17.write_text(
            "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\t"
            "thr_ms\tp50_ms\tp95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\t"
            "margin_pct\truns\tsource\tover_thr\n"
            + "\t".join(row.split("\t")[:17]).replace("\trun test", "\trun old17")
            + "\n",
            encoding="utf-8",
        )
        result = run(old17, payload(source="run new18"))
        assert result.returncode == 0, result.stderr
        assert "TREND MIGRATE" in result.stdout, result.stdout
        migrated = old17.read_text(encoding="utf-8").splitlines()
        assert migrated[0].endswith("\tjudge\tdata"), migrated[0]
        assert all(len(line.split("\t")) == 19 for line in migrated[1:]), migrated
        assert migrated[1].endswith("\tunknown\tunknown"), migrated[1]
        checks += 1

        # judge 显式写入与非法值拒绝
        judged = Path(tmp) / "judged.tsv"
        result = run(judged, payload(source="run ratio", judge="ratio"), "--min-runs", "1")
        assert result.returncode == 0, result.stderr
        assert judged.read_text(encoding="utf-8").splitlines()[1].endswith("\tratio\tunknown")
        bad_judge = run(Path(tmp) / "bad-judge.tsv", payload(source="run bad judge", judge="strict"), "--min-runs", "1")
        assert bad_judge.returncode != 0, bad_judge.stdout
        assert "judge 必须是" in bad_judge.stderr, bad_judge.stderr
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
        assert len(export_lines[1].split("\t")) == 17, export_lines[1]  # judge 列被砍掉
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

        # v0.9.381：--status 把「末行多大年纪」变成可解析字段（0.9.380 停更靠它才看得见）。
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(trend), "--status"],
            text=True, capture_output=True,
        )
        assert result.returncode == 0, result.stderr
        line = result.stdout.strip()
        assert line.startswith("TREND STATUS | file "), line
        assert "| rows 1 |" in line, line
        assert "| version 0.9.999 |" in line, line
        assert "| judge unknown | data host |" in line, line
        assert "| source run_test |" in line, line      # 空格替成 _，方便按空格取字段
        age_field = [part for part in line.split(" | ") if part.startswith("age_h ")][0]
        assert float(age_field.split()[1]) >= 0, line
        checks += 1

        empty = Path(tmp) / "empty.tsv"
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(empty), "--status"],
            text=True, capture_output=True,
        )
        assert result.returncode == 0, result.stderr
        assert "| rows 0 | last - | version - | judge - | data - | source - | age_h -" in result.stdout, result.stdout
        checks += 1

        # v0.9.384：--drift 只比同口径（env+机型+核数+judge）的利用率 p95/thr，
        # 同机型的 abs/unknown 旧行必须被显式跳过，否则「abs 余量 20%」会把 ratio 的 15% 比成假信号。
        drift_tbl = Path(tmp) / "drift.tsv"
        for p95, margin, source in ((3.150, 10.0, "run d1"), (3.185, 9.0, "run d2"), (3.325, 5.0, "run d3")):
            result = run(
                drift_tbl,
                payload(thr_ms=3.5, p95_min_ms=p95 - 0.1, p95_median_ms=p95,
                        p95_max_ms=p95 + 0.1, margin_pct=margin, source=source, judge="ratio"),
            )
            assert result.returncode == 0, result.stderr
        result = run(
            drift_tbl,
            payload(thr_ms=4.0, p95_min_ms=3.6, p95_median_ms=3.8, p95_max_ms=3.9,
                    margin_pct=5.0, source="run abs", judge="unknown"),
        )
        assert result.returncode == 0, result.stderr
        out = run_drift(drift_tbl)
        assert out.returncode == 0, out.stderr
        assert "| data host | judge ratio | n 3 | skip-judge 1 |" in out.stdout, out.stdout
        assert "last 0.950 | prev-med 0.905 | delta +5.0% | tol 3.0% | reason - | state up" in out.stdout, out.stdout
        checks += 1

        # window 大于可用行数时退化成「前 n-1 行」，不能算进末行自己。
        out = run_drift(drift_tbl, "--window", "10")
        assert out.returncode == 0, out.stderr
        assert "| window 10 | prev-n 2 |" in out.stdout, out.stdout
        checks += 1

        # v0.9.417：同一 CI run 的 a1/a2 只留最高 attempt，避免漂移窗口重复计权。
        dup = Path(tmp) / "dup-attempts.tsv"
        for source, p95 in (
            ("ci-run 700 a1", 3.10),
            ("ci-run 700 a2", 3.12),
            ("ci-run 701 a1", 3.15),
            ("ci-run 702 a1", 3.18),
        ):
            result = run(
                dup,
                payload(env="ci", source=source, p95_min_ms=p95 - 0.05,
                        p95_median_ms=p95, p95_max_ms=p95 + 0.05,
                        margin_pct=(3.5 - p95) / 3.5 * 100,
                        thr_ms=3.5, judge="ratio", data="host"),
            )
            assert result.returncode == 0, result.stderr
        out = run_drift(dup)
        assert out.returncode == 0, out.stderr
        assert "| n 3 | skip-judge 0 |" in out.stdout, out.stdout
        assert "| dedupe 1" in out.stdout, out.stdout
        assert "| state flat" in out.stdout, out.stdout
        checks += 1

        # 同口径只有 1 行时给 unknown，不猜。
        solo = Path(tmp) / "solo.tsv"
        result = run(solo, payload(source="run solo", judge="ratio"))
        assert result.returncode == 0, result.stderr
        out = run_drift(solo)
        assert out.returncode == 0, out.stderr
        assert "| data host | judge ratio | n 1 | skip-judge 0 | reason few | state unknown | note 同口径不足 2 行" in out.stdout, out.stdout
        checks += 1

        # 只有 judge unknown 的旧行时，宁可说「口径未记录」也不给数字。
        legacy_only = Path(tmp) / "legacy-only.tsv"
        result = run(legacy_only, payload(source="run legacy"))
        assert result.returncode == 0, result.stderr
        out = run_drift(legacy_only)
        assert out.returncode == 0, out.stderr
        assert "| n 0 | rows 1 | reason no-judge | state unknown | note 只有 judge unknown 的旧行，口径未记录" in out.stdout, out.stdout
        checks += 1

        # v0.9.385：unknown 的原因必须是 ascii 字段（reason），gate-status.sh 才能整行消费；
        # 空表和缺文件都按 unknown 处理、退出码 0，绝不阻塞开工。
        missing = Path(tmp) / "no-such-trend.tsv"
        out = run_drift(missing)
        assert out.returncode == 0, out.stderr
        assert "| n 0 | reason empty | state unknown | note 空表" in out.stdout, out.stdout
        checks += 1

        # 只读子命令不许和写盘模式混用。
        out = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(solo), "--drift",
             "--merge", str(solo)],
            text=True, capture_output=True,
        )
        assert out.returncode != 0, out.stdout
        assert "--drift 不能与" in out.stderr, out.stderr
        checks += 1

        # 无时区的时间戳没法算年龄，必须报错而不是猜成本地时区。
        naive = Path(tmp) / "naive.tsv"
        naive.write_text(
            "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\tthr_ms\tp50_ms\t"
            "p95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\tmargin_pct\truns\tsource\tover_thr\tjudge\n"
            "0.9.999\t2026-12-07T18:50:00\tlocal\tTest CPU\t2\ttest-host\t0.10\t4.0\t2.7\t"
            "3.6\t3.8\t3.9\t2.0\t5.0\t10\trun test\t0\tunknown\n",
            encoding="utf-8",
        )
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(naive), "--status"],
            text=True, capture_output=True,
        )
        assert result.returncode != 0, result.stdout
        assert "缺少时区" in result.stderr, result.stderr
        checks += 1

        # v0.9.391：18 列旧表（0.9.380~0.9.390 写的）读入时就地补 data=unknown，
        # 并打 `+data`；不能悄悄当成 host，否则「事实上只跑过 host」会变成不可追溯的断言。
        old18 = Path(tmp) / "old18.tsv"
        old18.write_text(
            "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\ttr_ms\tp50_ms\t"
            "p95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\tmargin_pct\truns\tsource\tover_thr\tjudge\n"
            "0.9.390\t2026-12-11T14:32:59+08:00\tlocal\tTest CPU\t2\ttest-host\t0.10\t3.574\t2.7\t"
            "3.4\t3.439\t3.6\t2.8\t3.8\t10\trun old18\t0\tratio\n".replace("\ttr_ms", "\tthr_ms"),
            encoding="utf-8",
        )
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--trend", str(old18), "--status"],
            text=True, capture_output=True,
        )
        assert result.returncode == 0, result.stderr
        assert "+data" in result.stdout, result.stdout
        migrated18 = old18.read_text(encoding="utf-8").splitlines()
        assert migrated18[0].endswith("\tdata"), migrated18[0]
        assert migrated18[1].endswith("\tunknown"), migrated18[1]
        assert len(migrated18[1].split("\t")) == 19, migrated18[1]
        checks += 1

        # 同机型并存 host/chroot 时，--drift 只比末行所属口径；混组会把「换了套
        # 更快的数据」读成漂移（chroot 的 thr 是 seed 借来的宿主基线 ×1.15）。
        mixed = Path(tmp) / "mixed.tsv"
        for p95 in (3.10, 3.12, 3.14):
            run(mixed, payload(thr_ms=3.5, p95_min_ms=p95 - 0.1, p95_median_ms=p95,
                               p95_max_ms=p95 + 0.1, margin_pct=(3.5 - p95) / 3.5 * 100,
                               source=f"run host {p95}", judge="ratio", data="host"))
        for p95 in (3.20, 3.30):
            run(mixed, payload(thr_ms=3.8, p95_min_ms=p95 - 0.1, p95_median_ms=p95,
                               p95_max_ms=p95 + 0.1, margin_pct=(3.8 - p95) / 3.8 * 100,
                               source=f"run chroot {p95}", judge="ratio", data="chroot"))
        out = run_drift(mixed)
        assert out.returncode == 0, out.stderr
        assert "| data chroot | judge ratio | n 2 |" in out.stdout, out.stdout
        assert "| data host |" not in out.stdout, out.stdout
        # chroot 行成为末行后，host 的漂移不在默认视图里；--data-family 要能指定。
        out_host = run_drift(mixed, "--data-family", "host")
        assert out_host.returncode == 0, out_host.stderr
        assert "| data host | judge ratio | n 3 |" in out_host.stdout, out_host.stdout
        # 上面两条：分组隔离 + --data-family 指定口径。
        checks += 2

        # data 只认三值：手滑写成别的值要直接失败，不能落进表再说。
        bad_data = run(Path(tmp) / "bad-data.tsv", payload(source="run bad data", data="reference"), "--min-runs", "1")
        assert bad_data.returncode != 0, bad_data.stdout
        assert "data 必须是" in bad_data.stderr, bad_data.stderr
        checks += 1

    print(f"PERF_TREND_TEST OK ({checks}/30)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
