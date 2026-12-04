#!/usr/bin/env python3
"""--print-baseline 两例自检（0.9.263）。

第一例用当前宿主，应该命中默认档并返回 0。
第二例只 monkeypatch current_host() 为 Intel 8457C，不碰 /proc/cpuinfo；
应该打印全部候选档、建议 0.9.259-intel-8457c，并按跨宿主语义返回 2。
"""
from __future__ import annotations

import contextlib
import io
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import compare_version as cv  # noqa: E402

INTEL_8457C = {
    "model_name": "Intel(R) Xeon(R) Platinum 8457C",
    "nproc": 2,
}


def run_print_baseline(host: dict | None) -> tuple[int, str]:
    old_host = cv.current_host
    old_argv = sys.argv
    try:
        if host is not None:
            cv.current_host = lambda: host
        sys.argv = ["compare_version.py", "--print-baseline"]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = cv.main()
        return rc, out.getvalue()
    finally:
        cv.current_host = old_host
        sys.argv = old_argv


def main() -> int:
    rc, current = run_print_baseline(None)
    print("=== 当前宿主 ===")
    print(current.rstrip())
    if rc != 0:
        raise AssertionError(f"当前宿主应返回 0，实际 {rc}")
    for needle in (
        "档文件名: 0.9.260-amd-epyc.json",
        "hostslug: amd-epyc",
        "选中原因: 默认档",
        "宿主匹配: OK",
    ):
        if needle not in current:
            raise AssertionError(f"当前宿主输出缺少: {needle}")

    rc, intel = run_print_baseline(INTEL_8457C)
    print("=== 模拟 Intel 8457C ===")
    print(intel.rstrip())
    if rc != 2:
        raise AssertionError(f"模拟 Intel 应返回 2，实际 {rc}")
    for needle in (
        "当前宿主 hostslug: intel-8457c",
        "0.9.259-intel-8457c.json",
        "建议命令：",
        "bench/compare-version.sh HEAD HEAD 20 --baseline 0.9.259-intel-8457c",
    ):
        if needle not in intel:
            raise AssertionError(f"模拟 Intel 输出缺少: {needle}")
    print("print-baseline 两例自检: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
