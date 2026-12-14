#!/usr/bin/env python3
"""gate-red-attrib.py 的自测：六档归因优先级、汇总行字段、真实数据冒烟。"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = Path(__file__).with_name("gate-red-attrib.py")
EXPECTED_CHECKS = 9


def load_module():
    spec = importlib.util.spec_from_file_location("_gate_red_attrib", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main() -> int:
    mod = load_module()
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    base = dict(cap=4.0, factor=1.15, prev_gate="ok")

    # 1. cap 钉住 + 越 cap：优先于其他口径（0.9.448 现场）。
    expect(mod.classify(p95_med=4.188, thr=4.0, probe_ratio=3.3, residual_pp=0.9, **base) == "cap-wall",
           "cap 钉住且越 cap → cap-wall")
    # 2. 同机上一次也红：0.9.451 现场，红灯进不了 green-only 基线。
    expect(mod.classify(p95_med=2.434, thr=2.362, probe_ratio=-11.3, residual_pp=-2.5,
                        cap=4.0, factor=1.15, prev_gate="fail") == "baseline-deadlock",
           "同机连红 → baseline-deadlock")
    # 3. 探针更快但 p95 越高基线。
    expect(mod.classify(p95_med=2.500, thr=2.362, probe_ratio=-11.0, residual_pp=-2.0, **base) == "path-jitter",
           "探针更快 + p95 超基线 → path-jitter")
    # 4. 探针同向变慢（0.9.446 现场：probe +32%、p95 +41%、残差 +8.8pp）。
    expect(mod.classify(p95_med=2.804, thr=2.345, probe_ratio=32.2, residual_pp=8.8, **base) == "host-slow",
           "探针变慢 → host-slow")
    # 5. 探针没变慢而 p95 明显抬高。
    expect(mod.classify(p95_med=2.800, thr=2.362, probe_ratio=1.0, residual_pp=15.0, **base) == "suspected-regression",
           "探针不变 + 残差 >=12pp → suspected-regression")
    # 6. 全部贴着阈值。
    expect(mod.classify(p95_med=2.380, thr=2.362, probe_ratio=1.0, residual_pp=2.0, **base) == "boundary-noise",
           "各指标贴边 → boundary-noise")

    # 7. 汇总行字段：ratio-base = p95 × factor / thr，cap_bind 按 thr≈cap 判定。
    run = {"run": "1", "run_attempt": "1", "host": "h", "cpu": "c", "p95_med": 2.434,
           "p95_min": 2.383, "p95_max": 2.486, "thr": 2.362, "probe": 14.25,
           "gate": "fail", "d_state": "fail", "d_margin": -6.1}
    pair = {"probe_ratio_pct": -11.3, "p95_ratio_pct": -13.7, "residual_pp": -2.5,
            "prev": "0", "prev_attempt": "1"}
    info = mod.summary_line(run, {("1", "1"): ("0.9.999", "fail", "-"),
                                  ("0", "1"): ("0.9.998", "fail", "-")},
                            4.0, 1.15, {("1", "1"): pair})
    expect(abs(info["ratio_base"] - 1.185) < 0.002 and info["bucket"] == "baseline-deadlock"
           and info["cap_bind"] is False,
           "汇总行：ratio-base/bucket/cap_bind 一致")

    # 8. 真实数据冒烟：仓库内直接跑，必须一行输出且退出 0。
    proc = subprocess.run([sys.executable, str(SCRIPT)], text=True, capture_output=True)
    expect(proc.returncode == 0 and proc.stdout.startswith("GATE RED ATTRIB |")
           and "hint " in proc.stdout,
           "真实数据冒烟：一行输出且退出 0")

    # 9. 不带 --run 时目标是「最近一次红跑」，必须在行首标 last，否则会被读成本次归因。
    expect(proc.stdout.startswith("GATE RED ATTRIB | last | run "),
           "无 --run 时标 last（不是本次）")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"GATE_RED_ATTRIB_TEST {checks}/{EXPECTED_CHECKS}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())