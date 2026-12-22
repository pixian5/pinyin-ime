#!/usr/bin/env python3
"""filter_perf_history.py 的正例/负例自测。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("filter_perf_history.py")
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\t"
    "run_id\trun_attempt"
)


def row(
    ts: str,
    version: str = "0.9.346",
    mode: str = "decode-gate",
    p50: str = "1.500",
    p95: str = "2.000",
    thr: str = "2.500",
    margin: str = "20.00",
    host: str = "hostA",
    cores: str = "2",
    cpu: str = "CPU",
    host_fp: str | None = None,
    gate: str = "ok",
    judge: str = "ratio",
    data: str = "host",
    run_id: str = "-",
    run_attempt: str = "-",
) -> str:
    fingerprint = host_fp if host_fp is not None else f"{cpu}|{cores}|1 kB"
    return "\t".join(
        [ts, version, mode, p50, p95, "0.000", "0.000", "local",
         thr, margin, cpu, cores, host, fingerprint, "0.10", gate, judge, data, run_id,
         run_attempt]
    )


def run(history: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--history", str(history), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def check(
    name: str,
    rows: list[str],
    *args: str,
    rc: int,
    want: str,
    output: Path | None = None,
) -> bool:
    with tempfile.TemporaryDirectory(prefix="perf-filter-test-") as td:
        history = Path(td) / "history.tsv"
        history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
        if output is not None:
            args = (*args, "--output", str(output))
        proc = run(history, *args)
        text = proc.stdout + proc.stderr
        ok = proc.returncode == rc and want in text
        if output is not None and ok and rc == 0:
            ok = output.is_file() and HEADER in output.read_text(encoding="utf-8")
        print(f"{'PASS' if ok else 'FAIL'} {name} rc={proc.returncode}")
        if not ok:
            print(text)
        return ok


def main() -> int:
    valid_a = row("2026-12-08T01:00:00Z")
    valid_b = row("2026-12-08T01:01:00Z", version="0.9.345", host="hostB",
                  p50="1.400", p95="2.200", thr="3.300", margin="33.33")
    mixed = [
        valid_a,
        valid_b,
        row("2026-12-08T01:02:00Z", mode="ipc"),
        row("2026-12-08T01:03:00Z", p95="3.000", thr="5.100", margin="41.18"),
        row("2026-12-08T01:04:00Z", p95="3.500", thr="3.300", margin="-6.06"),
        row("2026-12-08T01:05:00Z", host="", cpu=""),
        row("2026-12-08T01:06:00Z", p50="0.000"),
    ]
    cases = [
        check("mixed", mixed, rc=0, want="kept 2"),
        check("version_filter", mixed, "--version", "0.9.346", rc=0,
              # v0.9.618：固定写 /tmp/perf-filter-version.tsv 在「先 sudo 跑门禁、再以普通用户跑」
              # 时会炸——/tmp 带 sticky，root 建的同名文件普通用户 replace 不上去，现象是这条自测
              # 突然红而逻辑没坏（本机实测过一次）。改成每次运行自己的临时目录。
              want="version 0.9.346 kept 1/5",
              output=Path(tempfile.mkdtemp(prefix="perf-filter-test.")) / "version.tsv"),
        check("host_filter", mixed, "--host", "hostB", rc=0, want="kept 1"),
        check(
            "host_key_mismatch",
            [row("2026-12-08T01:07:00Z", host_fp="Other CPU|2|1 kB")],
            rc=0,
            want="host_key_mismatch 1",
        ),
        check("bad_columns", [valid_a, "\t".join(["x"] * 17)], rc=2, want="列数"),
        check("duplicate_timestamp", [valid_a, valid_a], rc=2, want="timestamp 与第 2 行重复"),
        # v0.9.370：失败行留痕但不进基线；unknown（旧行/旧快测行）仍按可用来。
        check(
            "gate_fail_dropped",
            [row("2026-12-08T01:08:00Z", gate="fail")],
            rc=0,
            want="gate_fail 1",
        ),
        check(
            "gate_fail_mixed",
            [valid_a, row("2026-12-08T01:09:00Z", gate="fail")],
            rc=0,
            want="kept 1",
        ),
        check(
            "gate_unknown_kept",
            [row("2026-12-08T01:10:00Z", gate="unknown")],
            rc=0,
            want="kept 1",
        ),
        # v0.9.374：judge 四值 + 汇总行按判定方式分桶（ratio 才是 ratio 门禁的证据量）。
        check(
            "judge_counts",
            [row("2026-12-08T01:11:00Z", judge="ratio"),
             row("2026-12-08T01:12:00Z", judge="abs"),
             row("2026-12-08T01:13:00Z", judge="unknown")],
            rc=0,
            want="judge ratio 1 relative 0 abs 1 unknown 1",
        ),
        check(
            "judge_illegal",
            [row("2026-12-08T01:14:00Z", judge="relative-ish")],
            rc=2,
            want="judge 非法",
        ),
        # v0.9.389：第 18 列 data。unknown 归 host 家族，chroot 样本不得混进 host 基线。
        check(
            "data_counts",
            [row("2026-12-08T01:15:00Z", data="host"),
             row("2026-12-08T01:16:00Z", data="chroot"),
             row("2026-12-08T01:17:00Z", data="unknown")],
            rc=0,
            want="data host 1 chroot 1 unknown 1",
        ),
        check(
            "data_illegal",
            [row("2026-12-08T01:18:00Z", data="chroot-ish")],
            rc=2,
            want="data 非法",
        ),
        check(
            "data_filter_chroot",
            [row("2026-12-08T01:19:00Z", data="host"),
             row("2026-12-08T01:20:00Z", data="chroot"),
             row("2026-12-08T01:21:00Z", data="unknown")],
            "--data", "chroot",
            rc=0,
            want="kept 1",
        ),
        check(
            "data_filter_host_includes_unknown",
            [row("2026-12-08T01:22:00Z", data="host"),
             row("2026-12-08T01:23:00Z", data="chroot"),
             row("2026-12-08T01:24:00Z", data="unknown")],
            "--data", "host",
            rc=0,
            want="kept 2",
        ),
        # v0.9.403：第 19 列 run_id。CI 行纯数字，本机/旧行 `-`；18 列旧表读入补 `-`。
        check(
            "run_id_illegal",
            [row("2026-12-08T01:25:00Z", run_id="run-1")],
            rc=2,
            want="run_id 非法",
        ),
        check(
            "run_id_kept",
            [row("2026-12-08T01:26:00Z", run_id="48952913335")],
            rc=0,
            want="kept 1",
        ),
        # v0.9.411：第 20 列 run_attempt。同 run_id 的 attempt 1/2 都是合法样本。
        check(
            "run_attempt_illegal",
            [row("2026-12-08T01:27:00Z", run_id="48998064566", run_attempt="zero")],
            rc=2,
            want="run_attempt 非法",
        ),
        check(
            "run_attempt_kept",
            [row("2026-12-08T01:28:00Z", run_id="48998064566", run_attempt="2")],
            rc=0,
            want="kept 1",
        ),
    ]
    # 旧 18/19 列表头仍可读，输出必须升级为 20 列并给旧行补 `-`。
    for legacy_cols in (18, 19):
        with tempfile.TemporaryDirectory(prefix="perf-filter-legacy-") as td:
            history = Path(td) / "history.tsv"
            out = Path(td) / "out.tsv"
            trim = HEADER.count("\t") + 1 - legacy_cols
            legacy_header = "\t".join(HEADER.split("\t")[:-trim])
            legacy_row = "\t".join(valid_a.split("\t")[:-trim])
            history.write_text(legacy_header + "\n" + legacy_row + "\n", encoding="utf-8")
            proc = run(history, "--output", str(out))
            text = proc.stdout + proc.stderr
            out_text = out.read_text(encoding="utf-8") if out.is_file() else ""
            ok = (proc.returncode == 0 and out.is_file()
                  and HEADER + "\n" in out_text
                  and out_text.rstrip().endswith("\t-\t-"))
            print(f"{'PASS' if ok else 'FAIL'} legacy_{legacy_cols}_upgrade rc={proc.returncode}")
            if not ok:
                print(text)
            cases.append(ok)
    passed = sum(cases)
    print(f"PERF_FILTER_TEST {'OK' if passed == len(cases) else 'FAIL'} ({passed}/{len(cases)})")
    return 0 if passed == len(cases) else 1


if __name__ == "__main__":
    sys.exit(main())
