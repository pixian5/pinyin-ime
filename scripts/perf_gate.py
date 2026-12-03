#!/usr/bin/env python3
"""v0.9.252 性能门：整进程 RSS / addon RSS / 首字 P95。

阈值（十进制 MB，与 0.9.251 报告口径一致）：
  整进程 <= 82,000 kB
  addon  <= 70,000 kB
  首字 P95 <= 8.000 ms

用法：
  python3 scripts/perf_gate.py --whole-rss-kb 78796 --addon-rss-kb 66984 --first-p95-ms 5.755
  python3 scripts/perf_gate.py --summary bench/results/perf252.json
  python3 scripts/perf_gate.py --self-test     # 正例 0，三个负例必须非 0

退出码：0=全部通过，1=有指标超阈值，2=参数/输入错误。
"""
from __future__ import annotations

import argparse
import json
import sys

LIMITS = {
    "whole_rss_kb": 82000.0,
    "addon_rss_kb": 70000.0,
    "first_p95_ms": 8.0,
}
LABELS = {
    "whole_rss_kb": "整进程 RSS",
    "addon_rss_kb": "addon RSS",
    "first_p95_ms": "首字 P95",
}
UNITS = {"whole_rss_kb": "kB", "addon_rss_kb": "kB", "first_p95_ms": "ms"}


def evaluate(values: dict[str, float]) -> tuple[bool, list[str]]:
    fails = []
    for key, limit in LIMITS.items():
        value = float(values[key])
        if value > limit:
            fails.append(
                f"{LABELS[key]} {value:.3f}{UNITS[key]} > {limit:.3f}{UNITS[key]}"
            )
    return (not fails), fails


def parse_summary(path: str) -> dict[str, float]:
    data = json.loads(open(path, encoding="utf-8").read())
    aliases = {
        "whole_rss_kb": ("whole_rss_kb", "whole_rss_peak_kb", "rss_peak_kb"),
        "addon_rss_kb": ("addon_rss_kb", "addon_rss_peak_kb"),
        "first_p95_ms": ("first_p95_ms", "first_key_p95_ms", "p95_ms"),
    }
    out = {}
    for key, names in aliases.items():
        for name in names:
            if name in data:
                out[key] = float(data[name])
                break
        if key not in out:
            raise KeyError(f"{path} 缺少 {key}（可用键：{', '.join(names)}）")
    return out


def run(values: dict[str, float]) -> int:
    ok, fails = evaluate(values)
    print("=== 性能门（v0.9.252）===")
    for key in LIMITS:
        print(f"  {LABELS[key]}: {values[key]:.3f}{UNITS[key]} / ≤{LIMITS[key]:.3f}{UNITS[key]}")
    if ok:
        print("  ✅ 全部通过")
        return 0
    for msg in fails:
        print(f"  ❌ {msg}")
    return 1


def self_test() -> int:
    cases = [
        ("正例", {"whole_rss_kb": 78796, "addon_rss_kb": 66984, "first_p95_ms": 5.755}, 0),
        ("整进程负例", {"whole_rss_kb": 82001, "addon_rss_kb": 66984, "first_p95_ms": 5.755}, 1),
        ("addon 负例", {"whole_rss_kb": 78796, "addon_rss_kb": 70001, "first_p95_ms": 5.755}, 1),
        ("P95 负例", {"whole_rss_kb": 78796, "addon_rss_kb": 66984, "first_p95_ms": 8.001}, 1),
    ]
    failed = 0
    for name, values, want in cases:
        got = run(values)
        if got != want:
            print(f"  ❌ 自检 {name}: 期望退出 {want}，实际 {got}")
            failed += 1
        else:
            print(f"  ✅ 自检 {name}: 退出 {got}")
    return 0 if failed == 0 else 1


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--whole-rss-kb", type=float)
    ap.add_argument("--addon-rss-kb", type=float)
    ap.add_argument("--first-p95-ms", type=float)
    ap.add_argument("--summary", help="含整进程/addon/P95 的 JSON")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    if args.summary:
        try:
            values = parse_summary(args.summary)
        except Exception as exc:
            print(f"读性能摘要失败: {exc}", file=sys.stderr)
            return 2
    else:
        missing = [x for x in ("whole_rss_kb", "addon_rss_kb", "first_p95_ms")
                   if getattr(args, x) is None]
        if missing:
            print(f"缺少参数: {', '.join(missing)}（或用 --summary/--self-test）", file=sys.stderr)
            return 2
        values = {
            "whole_rss_kb": args.whole_rss_kb,
            "addon_rss_kb": args.addon_rss_kb,
            "first_p95_ms": args.first_p95_ms,
        }
    return run(values)


if __name__ == "__main__":
    raise SystemExit(main())
