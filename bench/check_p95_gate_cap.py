#!/usr/bin/env python3
"""P95 gate 防漂移上限自检（0.9.262）。

模拟连续两次 --update-baseline：第一次以默认档为正式档，第二次以第一次
写出的档为正式档，且两次实测 P95 都明显变高。第二次 gate 必须仍被
“第一次 gate × 1.05”截住，不能随实测逐轮抬高。

另外覆盖“正式档无 p95_gate”的回退：上限应取
正式档 P95 × (1 + thresholds.json 的 p95_pct/100)。

只写临时目录，不修改仓库基线。
"""
from __future__ import annotations

import copy
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import compare_version as cv  # noqa: E402

HOST = {"model_name": "AMD EPYC 9Y24 96-Core Processor", "nproc": 2}


def make_stats(p95: dict[str, float]) -> dict:
    return {
        key: {"stats": {"p50": 1.0, "p95": p95[key]}}
        for key in cv.GATE_METRICS
    }


def main() -> int:
    official_path = cv.default_baseline_path()
    official = cv.load_baseline(official_path)
    thresholds = cv.load_thresholds(cv.ROOT / cv.DEFAULT_THRESHOLDS_PATH)

    first_stats = make_stats({
        "ctx_type": 6.5,
        "first_to_pinyin": 430.0,
        "loaded_lm_to_pinyin": 6.0,
    })
    second_stats = make_stats({
        "ctx_type": 7.5,
        "first_to_pinyin": 500.0,
        "loaded_lm_to_pinyin": 7.0,
    })

    with tempfile.TemporaryDirectory(prefix="p95-gate-cap-") as td:
        tmp = Path(td)
        first_path = tmp / "first.json"
        second_path = tmp / "second.json"

        rc = cv.write_baseline(
            first_path, "0.9.262-selftest", HOST, 30, first_stats,
            {"cpu": HOST["model_name"], "nproc": HOST["nproc"]},
            "selftest-first", thresholds, (official_path, official),
        )
        if rc:
            print(f"第一次写档失败: rc={rc}", file=sys.stderr)
            return 1
        first = cv.load_baseline(first_path)

        rc = cv.write_baseline(
            second_path, "0.9.262-selftest", HOST, 30, second_stats,
            {"cpu": HOST["model_name"], "nproc": HOST["nproc"]},
            "selftest-second", thresholds, (first_path, first),
        )
        if rc:
            print(f"第二次写档失败: rc={rc}", file=sys.stderr)
            return 1
        second = cv.load_baseline(second_path)

        print("指标                 第一次 gate  第二次 gate  增幅")
        print("-" * 58)
        for key, name in cv.GATE_METRICS.items():
            g1 = float(first["metrics"][key]["p95_gate"])
            g2 = float(second["metrics"][key]["p95_gate"])
            inc = (g2 / g1 - 1.0) * 100.0
            print(f"{name:<20} {g1:>10.3f}  {g2:>11.3f}  {inc:>+7.2f}%")
            if g2 > g1 * 1.05 + 1e-9:
                raise AssertionError(f"{key}: 第二次 gate {g2} 超过第一次 {g1} 的 5%")
            if "截住" not in first["metrics"][key]["p95_gate_cap"]:
                raise AssertionError(f"{key}: 第一次 gate 未被上限截住")
            if "截住" not in second["metrics"][key]["p95_gate_cap"]:
                raise AssertionError(f"{key}: 第二次 gate 未被上限截住")

        # 正式档没有 gate 时，上限应回退到 thresholds.json 的 p95_pct。
        no_gate = copy.deepcopy(official)
        for item in no_gate["metrics"].values():
            item.pop("p95_gate", None)
            item.pop("p95_gate_cap", None)
        fallback = cv.p95_gates_for_stats(
            second_stats, (official_path, no_gate), thresholds)
        for key in cv.GATE_METRICS:
            cap_text = fallback[key]["p95_gate_cap"]
            if "thresholds.json" not in cap_text or "截住" not in cap_text:
                raise AssertionError(f"{key}: 无 gate 回退未写清 thresholds.json 上限")
            p95 = float(official["metrics"][key]["p95"])
            pct = cv.threshold_for(thresholds, key, "p95")
            expected_cap = round(p95 * (1.0 + pct / 100.0), 3)
            gate = float(fallback[key]["p95_gate"])
            if gate > expected_cap + 1e-9:
                raise AssertionError(
                    f"{key}: 回退 gate {gate} 超过阈值上限 {expected_cap}")
        print("无 gate 回退上限: OK（thresholds.json p95_pct）")
        print("连续两次 update-baseline 上限自检: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
