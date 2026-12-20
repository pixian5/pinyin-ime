#!/usr/bin/env python3
"""perf_archive.py 自测：清单读写、缺省视为空、add/remove 往返、坏键拒绝。"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("perf_archive.py")
EXPECTED_CHECKS = 8


def load_module():
    spec = importlib.util.spec_from_file_location("_perf_archive", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main() -> int:
    mod = load_module()
    checks = 0

    def expect(cond: bool, msg: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {msg}")
            raise SystemExit(1)
        print(f"PASS {msg}")

    expect(mod.load_archived(Path("/nonexistent/perf-archive.tsv")) == {}, "清单不存在视为空（零影响）")

    with tempfile.TemporaryDirectory() as td:
        path = Path(td) / "archive.tsv"
        out = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(path),
                              "--add", "123:1", "--reason", "历史红"],
                             text=True, capture_output=True)
        expect(out.returncode == 0 and "added" in out.stdout, "--add 写入成功")
        entries = mod.load_archived(path)
        expect(entries.get(("123", "1"), {}).get("reason") == "历史红", "写入后可读回原因")

        # attempt 缺省统一成 '-'
        subprocess.run([sys.executable, str(SCRIPT), "--archive", str(path), "--add", "456"],
                       text=True, capture_output=True)
        expect(("456", "-") in mod.load_archived(path), "--add 不写 attempt 时记为 '-'")

        out_rm = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(path), "--remove", "123:1"],
                                text=True, capture_output=True)
        expect(out_rm.returncode == 0 and ("123", "1") not in mod.load_archived(path), "--remove 生效")

        out_miss = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(path), "--remove", "999:1"],
                                  text=True, capture_output=True)
        expect(out_miss.returncode == 3, "--remove 找不到条目 exit 3")

        out_bad = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(path), "--add", ":1"],
                                 text=True, capture_output=True)
        expect(out_bad.returncode == 2, "--add 缺 run_id exit 2")

        out_json = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(path), "--json"],
                                  text=True, capture_output=True)
        expect('"entries"' in out_json.stdout and "456" in out_json.stdout, "--json 输出条目")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"PERF_ARCHIVE_TEST {checks}/{EXPECTED_CHECKS}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
