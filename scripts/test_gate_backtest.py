#!/usr/bin/env python3
"""gate-backtest.py 的判定回放自测（合成 history，不依赖真实样本）。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-backtest.py")
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1"
)
CPU = "Test CPU"


def history_row(ts: str, p95: float, host: str, *, mode: str = "decode-gate",
                margin: float | None = None, cpu: str = CPU) -> str:
    real_margin = (4.0 - p95) / 4.0 * 100.0 if margin is None else margin
    return "\t".join([
        ts, "0.9.999", mode, "2.500", f"{p95:.3f}", "0.000", "0.000", "local",
        "4.000", f"{real_margin:.2f}", cpu, "2", host,
        f"{cpu}|2|4129432 kB", "0.47",
    ])


def run_history(rows: list[str], extra: list[str] | None = None) -> tuple[int, str]:
    with tempfile.TemporaryDirectory() as tmp:
        history = Path(tmp) / "perf-history.tsv"
        history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--history", str(history),
             "--factor", "1.15", "--cap", "4.0", "--host-min", "1", *(extra or [])],
            capture_output=True, text=True,
        )
    return proc.returncode, proc.stdout + proc.stderr


def policy_counts(text: str) -> dict[str, dict[str, int]]:
    """把 POLICY 表解析成 {policy: {scored, fail, false, first}}。"""
    counts: dict[str, dict[str, int]] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 5 and parts[0] in ("host-first", "hybrid", "group-med", "group-p75", "group-max"):
            counts[parts[0]] = dict(zip(("scored", "fail", "false", "first"),
                                        (int(value) for value in parts[1:])))
    return counts


def main() -> int:
    checks: list[tuple[str, bool, str]] = []

    def check(name: str, ok: bool, detail: str = "") -> None:
        checks.append((name, ok, detail))

    # host-a 四条自身有抖动（med 3.1 / p75 3.25），host-b 首跑 3.6：
    # 分组中位口径 thr 3.565 会误判，p75/max 口径不会。
    base_rows = [
        history_row("2026-12-10T09:00:00+08:00", 2.800, "host-a"),
        history_row("2026-12-10T09:01:00+08:00", 3.000, "host-a"),
        history_row("2026-12-10T09:02:00+08:00", 3.200, "host-a"),
        history_row("2026-12-10T09:03:00+08:00", 3.400, "host-a"),
        history_row("2026-12-10T09:04:00+08:00", 3.600, "host-b"),
    ]
    code, text = run_history(base_rows)
    check("退出码 0", code == 0, f"exit {code}")
    check("分组可用样本 5 条", "usable 5" in text, text.splitlines()[0] if text else "")
    check("实例数 2", "instances 2" in text)
    counts = policy_counts(text)
    check("五种口径都输出", len(counts) == 5, str(sorted(counts)))
    check("group-med 判 1 条 fail", counts.get("group-med", {}).get("fail") == 1,
          str(counts.get("group-med")))
    check("group-p75 全过（3.6 < p75 口径 thr）", counts.get("group-p75", {}).get("fail") == 0,
          str(counts.get("group-p75")))
    check("group-max 全过", counts.get("group-max", {}).get("fail") == 0)
    check("hybrid 首跑放宽后全过", counts.get("hybrid", {}).get("fail") == 0,
          str(counts.get("hybrid")))
    med, p75, mx = (counts.get(key, {}).get("fail", -1) for key in ("group-med", "group-p75", "group-max"))
    check("fail 数随口径放宽单调不增", med >= p75 >= mx, f"{med}/{p75}/{mx}")
    check("first 计数=实例数", counts.get("host-first", {}).get("first") == 2)

    check("口径边界有明示（只量误判）", "只能量误判" in text)

    # 全平的样本不应产生任何 fail。
    flat_rows = [history_row(f"2026-12-10T09:0{i}:00+08:00", 3.000, f"host-{i % 2}")
                 for i in range(4)]
    _, flat_text = run_history(flat_rows)
    flat = policy_counts(flat_text)
    check("全平样本零 fail", all(values["fail"] == 0 for values in flat.values()), str(flat))

    # 不用口径的样本（mode=core）与负 margin 行必须被排除。
    noisy_rows = base_rows + [
        history_row("2026-12-10T09:05:00+08:00", 2.000, "host-a", mode="core"),
        history_row("2026-12-10T09:06:00+08:00", 3.900, "host-c", margin=-5.0),
    ]
    _, noisy_text = run_history(noisy_rows)
    check("mode/margin 坏样本被排除", "usable 5" in noisy_text and "instances 2" in noisy_text,
          noisy_text.splitlines()[0] if noisy_text else "")

    # 显式指定不存在的分组要报错而不是沉默输出。
    _, empty_text = run_history(base_rows, ["--cpu", "No Such CPU", "--cores", "8"])
    check("不存在的分组给出提示", "no usable samples" in empty_text, empty_text.strip()[:60])

    proc = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True, text=True)
    check("--help 可用", proc.returncode == 0 and "--host-min" in proc.stdout)

    passed = sum(1 for _, ok, _ in checks if ok)
    for name, ok, detail in checks:
        print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else f'  <- {detail}'}")
    print(f"GATE_BACKTEST_TEST {'OK' if passed == len(checks) else 'FAIL'} "
          f"({passed}/{len(checks)})")
    return 0 if passed == len(checks) else 1


if __name__ == "__main__":
    sys.exit(main())
