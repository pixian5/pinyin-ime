#!/usr/bin/env python3
"""check_calib_snapshot.py 的离线自测（v0.9.438）。"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_calib_snapshot.py")
H15 = (
    "timestamp\tcli_version\tphase\trun_id\thost_name\tcpu_model\tcores\t"
    "reps\tloop\ttotal_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\t"
    "type_med_ms\tcand_med_ms"
)
H16 = (
    "timestamp\tcli_version\tphase\trun_id\trun_attempt\thost_name\tcpu_model\tcores\t"
    "reps\tloop\ttotal_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\t"
    "type_med_ms\tcand_med_ms"
)
TS = "2026-12-14T01:00:00+00:00"


def row15(phase="pre", run="123", version="0.9.403", ts=TS) -> str:
    return f"{ts}\t{version}\t{phase}\t{run}\th\tc\t4\t3\t100\t20.0\t19.0\t21.0\t1.0\t20.0\t0.1"


def row16(phase="pre", run="123", attempt="1", version="0.9.438", ts=TS) -> str:
    return (
        f"{ts}\t{version}\t{phase}\t{run}\t{attempt}\th\tc\t4\t3\t100\t"
        "20.0\t19.0\t21.0\t1.0\t20.0\t0.1"
    )


def run(args: list[str]) -> tuple[int, str, str]:
    proc = subprocess.run(
        [sys.executable, str(SCRIPT), *args], capture_output=True, text=True
    )
    return proc.returncode, proc.stdout, proc.stderr


def case(name: str, args: list[str], want: int) -> bool:
    rc, out, err = run(args)
    ok = rc == want
    print(f"{'PASS' if ok else 'FAIL'} {name} rc={rc} expect={want}")
    if not ok:
        print(out)
        print(err)
    return ok


def main() -> int:
    passed = 0
    total = 0
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        good16 = root / "perf-calib-123-a1.tsv"
        good16.write_text(H16 + "\n" + row16("pre") + "\n" + row16("post") + "\n", encoding="utf-8")
        good15 = root / "perf-calib-123.tsv"
        good15.write_text(H15 + "\n" + row15("pre") + "\n" + row15("post") + "\n", encoding="utf-8")

        cases = [
            ("16列正常", ["--file", str(good16), "--infer-version", "--run", "123", "--attempt", "1", "--require-attempt"], 0),
            ("15列历史正常", ["--file", str(good15), "--infer-version", "--run", "123"], 0),
            ("run 与文件名不符", ["--file", str(good16), "--run", "999"], 1),
            ("attempt 与文件名不符", ["--file", str(good16), "--attempt", "2"], 1),
            ("缺 attempt 被 require 拒绝", ["--file", str(good15), "--require-attempt"], 1),
            ("默认按当前版本拒绝历史版本", ["--file", str(good15)], 1),
            ("infer 接受历史版本", ["--file", str(good15), "--infer-version"], 0),
        ]
        for name, args, want in cases:
            total += 1
            passed += case(name, args, want)

        bad_ts = root / "perf-calib-123-a1.tsv"
        bad_ts.write_text(H16 + "\n" + row16("pre", ts="2026-13-14T01:00:00+00:00") + "\n", encoding="utf-8")
        total += 1
        passed += case("坏时间戳拒绝", ["--file", str(bad_ts), "--infer-version"], 1)

        bad_phase = root / "perf-calib-123-a2.tsv"
        bad_phase.write_text(H16 + "\n" + row16("pre", attempt="2") + "\n" + row16("pre", attempt="2") + "\n", encoding="utf-8")
        total += 1
        passed += case("重复 phase 拒绝", ["--file", str(bad_phase), "--infer-version"], 1)

        bad_width = root / "perf-calib-123-a3.tsv"
        bad_width.write_text(H16 + "\n" + "\t".join(["x"] * 15) + "\n", encoding="utf-8")
        total += 1
        passed += case("列宽不足拒绝", ["--file", str(bad_width), "--infer-version"], 1)

        bad_num = root / "perf-calib-123-a4.tsv"
        bad_num.write_text(H16 + "\n" + row16("pre", attempt="4").replace("\t20.0\t19.0\t21.0\t", "\t-20.0\t19.0\t21.0\t") + "\n", encoding="utf-8")
        total += 1
        passed += case("负 total_med 拒绝", ["--file", str(bad_num), "--infer-version"], 1)

        bad_order = root / "perf-calib-123-a5.tsv"
        bad_order.write_text(H16 + "\n" + row16("pre", attempt="5").replace("\t20.0\t19.0\t21.0\t", "\t20.0\t22.0\t19.0\t") + "\n", encoding="utf-8")
        total += 1
        passed += case("median 超出 min/max 拒绝", ["--file", str(bad_order), "--infer-version"], 1)

        dir_ok = root / "okdir"
        dir_ok.mkdir()
        (dir_ok / "perf-calib-123.tsv").write_text(H15 + "\n" + row15() + "\n", encoding="utf-8")
        (dir_ok / "perf-calib-123-a1.tsv").write_text(H16 + "\n" + row16() + "\n", encoding="utf-8")
        total += 1
        passed += case("目录审计正常", ["--dir", str(dir_ok)], 0)

        dir_bad = root / "baddir"
        dir_bad.mkdir()
        (dir_bad / "perf-calib-123-a1.tsv").write_text(H16 + "\n" + row16(ts="not-a-date") + "\n", encoding="utf-8")
        total += 1
        passed += case("目录审计坏文件拒绝", ["--dir", str(dir_bad)], 1)

        total += 1
        passed += case("--dir 与 --version 互斥", ["--dir", str(dir_ok), "--version", "0.9.438"], 2)

    print(f"CHECK_CALIB_SNAPSHOT_TEST {passed}/{total}")
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
