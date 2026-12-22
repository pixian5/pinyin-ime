#!/usr/bin/env python3
"""v0.9.255 性能门：整进程 RSS / addon RSS / 冷启动与热路径 P95。

阈值（十进制 MB）：
  整进程 <= 82,000 kB
  addon  <= 70,000 kB
  冷启动 P95 <= 10.000 ms   （每个用例的首键）
  热路径 P95 <= 8.000 ms    （同一用例首键之后的按键）

性能摘要由 scripts/run_input_regression_252.sh 产出；它用外部 LD_PRELOAD
探针计时，运行前置 PINYIN_PROFILE=0，不再读取 input_lag.tsv。

用法：
  python3 scripts/perf_gate.py --whole-rss-kb 78796 --addon-rss-kb 66984 \
      --cold-p95-ms 7.708 --hot-p95-ms 5.1
  python3 scripts/perf_gate.py --summary /tmp/input254-all/summary.json --latency-only
  python3 scripts/perf_gate.py --self-test

退出码：0=全部通过，1=有指标超阈值，2=参数/输入错误。
"""
from __future__ import annotations

import argparse
import json
import sys

LIMITS = {
    "whole_rss_kb": 82000.0,
    # 真实打字一轮后的整进程稳态（缓存驻留）。82MB 那条是「启动稳态」，两者不是一回事；
    # 这条只抓失控增长，阈值给宽，但没有它「输入后越来越胖」就完全没人看。
    "whole_rss_loaded_kb": 120000.0,
    "addon_rss_kb": 70000.0,
    "cold_p95_ms": 10.0,
    "hot_p95_ms": 8.0,
}
LABELS = {
    "whole_rss_kb": "整进程 RSS（启动稳态）",
    "whole_rss_loaded_kb": "整进程 RSS（真实输入后）",
    "addon_rss_kb": "addon RSS",
    "cold_p95_ms": "冷启动 P95",
    "hot_p95_ms": "热路径 P95",
}
UNITS = {"whole_rss_kb": "kB", "whole_rss_loaded_kb": "kB", "addon_rss_kb": "kB",
         "cold_p95_ms": "ms", "hot_p95_ms": "ms"}


def evaluate(values: dict[str, float], keys=None) -> tuple[bool, list[str]]:
    fails = []
    for key in (keys or LIMITS):
        limit = LIMITS[key]
        value = float(values[key])
        if value > limit:
            fails.append(
                f"{LABELS[key]} {value:.3f}{UNITS[key]} > {limit:.3f}{UNITS[key]}"
            )
    return (not fails), fails


def parse_summary(path: str, latency_only: bool = False) -> dict[str, float]:
    data = json.loads(open(path, encoding="utf-8").read())
    aliases = {
        "whole_rss_kb": ("whole_rss_kb", "whole_rss_peak_kb", "rss_peak_kb"),
        "addon_rss_kb": ("addon_rss_kb", "addon_rss_peak_kb"),
        "cold_p95_ms": ("cold_p95_ms", "cold_p95", "first_p95_ms",
                        "first_key_p95_ms", "p95_ms"),
        "hot_p95_ms": ("hot_p95_ms", "hot_p95"),
    }
    out = {}
    for key, names in aliases.items():
        if latency_only and key not in ("cold_p95_ms", "hot_p95_ms"):
            continue
        for name in names:
            if name in data:
                out[key] = float(data[name])
                break
        if key not in out:
            if key == "hot_p95_ms" and "cold_p95_ms" in out:
                # 旧摘要没有热路径字段；按冷路径同值兼容，仍受 8ms 热路径限制。
                out[key] = out["cold_p95_ms"]
            else:
                raise KeyError(f"{path} 缺少 {key}（可用键：{', '.join(names)}）")
    # 可选：真实输入后的整进程稳态。老摘要没有这个键，不能因此报错。
    if not latency_only and "whole_rss_loaded_kb" in data:
        out["whole_rss_loaded_kb"] = float(data["whole_rss_loaded_kb"])
    return out


def run(values: dict[str, float], latency_only: bool = False) -> int:
    # loaded 是「有值才判」的可选键：老摘要/老发布目录里没有这个字段，不能因此报错，
    # 但一旦新摘要带了它（现在回归脚本都会带），就必须过 120MB 的宽限。
    keys = (["cold_p95_ms", "hot_p95_ms"] if latency_only
            else [k for k in LIMITS if k in values])
    ok, fails = evaluate(values, keys)
    print("=== 性能门（v0.9.255%s）===" % ("，仅延迟" if latency_only else ""))
    for key in keys:
        print(f"  {LABELS[key]}: {values[key]:.3f}{UNITS[key]} / ≤{LIMITS[key]:.3f}{UNITS[key]}")
    if ok:
        print("  ✅ 全部通过")
        return 0
    for msg in fails:
        print(f"  ❌ {msg}")
    return 1


def self_test() -> int:
    cases = [
        ("正例", {"whole_rss_kb": 78796, "addon_rss_kb": 66984,
                  "cold_p95_ms": 5.755, "hot_p95_ms": 5.1}, 0),
        ("整进程负例", {"whole_rss_kb": 82001, "addon_rss_kb": 66984,
                        "cold_p95_ms": 5.755, "hot_p95_ms": 5.1}, 1),
        ("addon 负例", {"whole_rss_kb": 78796, "addon_rss_kb": 70001,
                        "cold_p95_ms": 5.755, "hot_p95_ms": 5.1}, 1),
        ("冷启动负例", {"whole_rss_kb": 78796, "addon_rss_kb": 66984,
                        "cold_p95_ms": 10.001, "hot_p95_ms": 5.1}, 1),
        ("热路径负例", {"whole_rss_kb": 78796, "addon_rss_kb": 66984,
                        "cold_p95_ms": 5.755, "hot_p95_ms": 8.001}, 1),
        ("输入后内存正例", {"whole_rss_kb": 69568, "whole_rss_loaded_kb": 107072,
                            "addon_rss_kb": 680, "cold_p95_ms": 5.1, "hot_p95_ms": 4.2}, 0),
        ("输入后内存负例", {"whole_rss_kb": 69568, "whole_rss_loaded_kb": 120001,
                            "addon_rss_kb": 680, "cold_p95_ms": 5.1, "hot_p95_ms": 4.2}, 1),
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
    ap.add_argument("--cold-p95-ms", type=float)
    ap.add_argument("--hot-p95-ms", type=float)
    ap.add_argument("--first-p95-ms", type=float,
                    help="兼容旧参数：同时作为 cold/hot P95")
    ap.add_argument("--summary", help="含 RSS/冷热 P95 的 JSON")
    ap.add_argument("--latency-only", action="store_true",
                    help="只校验冷/热 P95（用于 20 用例输入回归摘要，不校验 RSS）")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    if args.summary:
        try:
            values = parse_summary(args.summary, args.latency_only)
        except Exception as exc:
            print(f"读性能摘要失败: {exc}", file=sys.stderr)
            return 2
    else:
        cold = args.cold_p95_ms if args.cold_p95_ms is not None else args.first_p95_ms
        hot = args.hot_p95_ms if args.hot_p95_ms is not None else cold
        missing = [x for x in ("whole_rss_kb", "addon_rss_kb")
                   if getattr(args, x) is None]
        if cold is None:
            missing.append("cold_p95_ms")
        if hot is None:
            missing.append("hot_p95_ms")
        if missing:
            print(f"缺少参数: {', '.join(missing)}（或用 --summary/--self-test）",
                  file=sys.stderr)
            return 2
        values = {
            "whole_rss_kb": args.whole_rss_kb,
            "addon_rss_kb": args.addon_rss_kb,
            "cold_p95_ms": cold,
            "hot_p95_ms": hot,
        }
    return run(values, args.latency_only)


if __name__ == "__main__":
    raise SystemExit(main())
