#!/usr/bin/env python3
"""gate-run-audit.py 的自测：按 run 聚合、gap 切分、hidden-median、env/data/since 过滤。"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-run-audit.py")
EXPECTED_CHECKS = 11
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata"
)


def row(p95: float, *, version: str, ts: str, thr: float = 3.0, gate: str = "ok",
        env: str = "ci", data: str = "host", host: str = "host-a") -> str:
    margin = (thr - p95) / thr * 100.0
    return "\t".join([
        ts, version, "decode-gate", "2.000", f"{p95:.3f}", "0.000", "0.000",
        env, f"{thr:.3f}", f"{margin:.2f}", "Test CPU", "4", host, "", "0.5", gate, "ratio", data,
    ])


def run(tmp: Path, rows: list[str], *extra: str) -> subprocess.CompletedProcess:
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--history", str(history), *extra],
        text=True, capture_output=True,
    )


def main() -> int:
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    with tempfile.TemporaryDirectory() as name:
        tmp = Path(name)
        rows = [
            # run A：4 条全红，spread 23.1%
            row(2.819, version="0.9.393", ts="2026-12-11T19:18:16+00:00", thr=2.295, gate="fail"),
            row(2.952, version="0.9.393", ts="2026-12-11T19:19:02+00:00", thr=2.295, gate="fail"),
            row(2.734, version="0.9.393", ts="2026-12-11T19:19:45+00:00", thr=2.295, gate="fail"),
            row(2.311, version="0.9.393", ts="2026-12-11T19:20:26+00:00", thr=2.295, gate="fail"),
            # run B：同版本、早 11 分钟，gap 600 应切开
            row(3.229, version="0.9.393", ts="2026-12-11T19:05:10+00:00", thr=3.619),
            row(3.283, version="0.9.393", ts="2026-12-11T19:06:01+00:00", thr=3.624),
            row(3.304, version="0.9.393", ts="2026-12-11T19:06:54+00:00", thr=3.622),
            row(3.229, version="0.9.393", ts="2026-12-11T19:07:46+00:00", thr=3.624),
            # run E：中位 2.45 低于 thr 2.5，但 2.60 越线 → hidden-median
            row(2.40, version="0.9.392", ts="2026-12-09T10:00:00+00:00", thr=2.5),
            row(2.60, version="0.9.392", ts="2026-12-09T10:01:00+00:00", thr=2.5),
            row(2.45, version="0.9.392", ts="2026-12-09T10:02:00+00:00", thr=2.5),
            # run D：更早，供 --since 过滤
            row(3.00, version="0.9.379", ts="2026-12-10T10:00:00+00:00", thr=3.5),
            # chroot 行：默认 data host 不参与
            row(3.40, version="0.9.380", ts="2026-12-11T10:00:00+00:00", thr=3.6, data="chroot"),
        ]

        proc = run(tmp, rows)
        expect(proc.returncode == 0, "audit 正常退出")
        expect("runs 4 | samples 12 | red 2 | mixed 1 | hidden-median 1" in proc.stdout,
               "run 聚合：4 run / 12 样本 / 2 红 / 1 mixed / 1 hidden")
        expect("[OK]" not in proc.stdout, "默认只列红 run，不打印绿 run")
        expect("n 4 over 4 fail 4" in proc.stdout and "spread 23.1%" in proc.stdout,
               "94d7662 形态聚成单 run：4/4 红、spread 23.1%")
        expect("[MIXED]" in proc.stdout and "hidden-median yes" in proc.stdout,
               "部分越线 run 标 mixed，并识别 hidden-median")

        proc_all = run(tmp, rows, "--all")
        expect("[OK]" in proc_all.stdout and "2026-12-11T19:05:10" in proc_all.stdout,
               "--all 列出绿 run")

        proc_gap = run(tmp, rows, "--gap", "700")
        expect("runs 3" in proc_gap.stdout and "n 8 over 4 fail 4" in proc_gap.stdout,
               "--gap 700 把相隔 630s 的两次 run 合并为 n 8 / over 4")

        proc_chroot = run(tmp, rows, "--data", "chroot", "--all")
        expect("runs 1 | samples 1" in proc_chroot.stdout, "--data chroot 只选 chroot 行")
        proc_since = run(tmp, rows, "--since", "2026-12-11")
        expect("runs 2 | samples 8" in proc_since.stdout, "--since 按行内日期过滤")

        payload = json.loads(run(tmp, rows, "--json").stdout)
        expect(payload["runs"] == 4 and payload["red"] == 2 and payload["hidden_median"] == 1
               and len(payload["groups"]) == 2, "json 汇总与文本口径一致")

        empty = tmp / "empty.tsv"
        empty.write_text(HEADER + "\n", encoding="utf-8")
        proc_empty = subprocess.run(
            [sys.executable, str(SCRIPT), "--history", str(empty)],
            text=True, capture_output=True,
        )
        expect(proc_empty.returncode == 2 and "history 为空" in proc_empty.stderr,
               "空 history 退出 2")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"GATE RUN AUDIT TEST {checks}/{EXPECTED_CHECKS} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
