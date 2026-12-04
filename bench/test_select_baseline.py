#!/usr/bin/env python3
"""离线自检 select_default_baseline 的四个边界。

只使用标准库和临时目录夹具，不构建、不采样、不联网。
每个用例打印一行：PASS/FAIL <用例名> <选中档文件名>。
任一用例失败，进程退出 1。
"""
from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(BENCH_DIR))

import compare_version as cv  # noqa: E402


HOST_INTEL = {
    "model_name": "Intel(R) Xeon(R) Platinum 8457C",
    "nproc": 2,
}
HOST_AMD = {
    "model_name": "AMD EPYC 9Y24 96-Core Processor",
    "nproc": 2,
}


def metric_fixture(version: str, host: dict, created_at: str,
                   role: str | None = None) -> dict:
    """造一份能通过 load_baseline 校验的最小档。"""
    data = {
        "version": version,
        "host": host,
        "runs": 30,
        "created_at": created_at,
        "metrics": {
            "ctx_type": {"p50": 4.0, "p95": 5.0, "p95_gate": 6.0},
            "first_to_pinyin": {"p50": 300.0, "p95": 350.0, "p95_gate": 400.0},
            "loaded_lm_to_pinyin": {"p50": 4.0, "p95": 5.0, "p95_gate": 6.0},
        },
    }
    if role is not None:
        data["role"] = role
    return data


def write_profile(root: Path, stem: str, version: str, host: dict,
                  created_at: str, role: str | None = None) -> Path:
    path = root / f"{stem}.json"
    path.write_text(
        json.dumps(metric_fixture(version, host, created_at, role),
                   ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    return path


def with_temp_baseline(fn) -> tuple[Path | None, str, str]:
    """在临时 BASELINE_DIR 中执行 fn，返回 (选中路径, stdout, stderr)。"""
    old = cv.BASELINE_DIR
    with tempfile.TemporaryDirectory(prefix="pinyin-select-baseline-") as td:
        cv.BASELINE_DIR = Path(td)
        out, err = io.StringIO(), io.StringIO()
        selected = None
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                selected = fn(Path(td))
        finally:
            cv.BASELINE_DIR = old
        return selected, out.getvalue(), err.getvalue()


def case_single_profile() -> tuple[Path, str, str]:
    def run(root: Path):
        expected = write_profile(
            root, "0.9.260-intel-8457c", "0.9.260", HOST_INTEL,
            "2026-12-05T05:00:00+08:00",
        )
        # 回退档存在但不是同宿主，不能干扰“只有一档”的结果。
        write_profile(
            root, "0.9.260-amd-epyc", "0.9.260", HOST_AMD,
            "2026-12-05T03:00:00+08:00",
        )
        selected, reason, fallback = cv.select_default_baseline(HOST_INTEL)
        assert selected == expected, (selected, expected)
        assert fallback is False, fallback
        return selected

    selected, _out, err = with_temp_baseline(run)
    return selected, "单档", err


def case_highest_version_and_created_at() -> tuple[Path, str, str]:
    def run(root: Path):
        # 版本低但 created_at 更晚：版本优先，不能选 0.9.266。
        write_profile(
            root, "0.9.266-intel-8457c", "0.9.266", HOST_INTEL,
            "2026-12-05T05:00:00+08:00",
        )
        # 同版本两个档：created_at 更晚的 late 胜出。
        write_profile(
            root, "0.9.270-intel-8457c", "0.9.270", HOST_INTEL,
            "2026-12-05T01:00:00+08:00",
        )
        expected = write_profile(
            root, "0.9.270-intel-8457c-late", "0.9.270", HOST_INTEL,
            "2026-12-05T03:00:00+08:00",
        )
        selected, reason, fallback = cv.select_default_baseline(HOST_INTEL)
        assert selected == expected, (selected, expected)
        assert selected.name == "0.9.270-intel-8457c-late.json", selected.name
        assert fallback is False, fallback
        return selected

    selected, _out, err = with_temp_baseline(run)
    return selected, "多档取最高版本/最新created_at", err


def case_observe_excluded() -> tuple[Path, str, str]:
    def run(root: Path):
        formal = write_profile(
            root, "0.9.270-intel-8457c", "0.9.270", HOST_INTEL,
            "2026-12-05T01:00:00+08:00",
        )
        # 观察档版本更高、时间更新；如果不排除 role，会误选它。
        write_profile(
            root, "0.9.900-intel-8457c-slow", "0.9.900", HOST_INTEL,
            "2026-12-05T05:30:00+08:00", role="host-drift-observe",
        )
        selected, reason, fallback = cv.select_default_baseline(HOST_INTEL)
        assert selected == formal, (selected, formal)
        assert selected.name != "0.9.900-intel-8457c-slow.json", selected.name
        assert fallback is False, fallback
        return selected

    selected, _out, err = with_temp_baseline(run)
    return selected, "排除host-drift-observe", err


def case_fallback() -> tuple[Path, str, str]:
    def run(root: Path):
        expected = write_profile(
            root, "0.9.260-amd-epyc", "0.9.260", HOST_AMD,
            "2026-12-05T03:00:00+08:00",
        )
        # 只有 AMD 档，当前 Intel 无同宿主档。
        selected, reason, fallback = cv.select_default_baseline(HOST_INTEL)
        assert selected == expected, (selected, expected)
        assert fallback is True, fallback
        assert "回退 0.9.260-amd-epyc" in reason, reason

        # default_baseline_info 必须把回退原因写到 stderr。
        selected_info, _info_reason = cv.default_baseline_info(HOST_INTEL)
        assert selected_info == expected, (selected_info, expected)
        return selected

    selected, _out, err = with_temp_baseline(run)
    assert "默认档回退" in err, err
    assert "回退 0.9.260-amd-epyc" in err, err
    return selected, "无同宿主回退0.9.260", err


def main() -> int:
    cases = [
        ("单档", case_single_profile),
        ("多档取最高版本/最新created_at", case_highest_version_and_created_at),
        ("排除host-drift-observe", case_observe_excluded),
        ("无同宿主回退0.9.260", case_fallback),
    ]
    failed = 0
    for label, fn in cases:
        try:
            selected, _name, extra_err = fn()
            print(f"PASS {label} {selected.name}")
            if extra_err:
                # 第 4 例把回退原因原样补在 stderr，便于人工核对。
                print(extra_err, end="", file=sys.stderr)
        except Exception as exc:  # noqa: BLE001
            failed += 1
            print(f"FAIL {label} -", file=sys.stderr)
            print(f"  {type(exc).__name__}: {exc}", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
