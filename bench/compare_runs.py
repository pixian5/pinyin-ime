#!/usr/bin/env python3
"""比较两次评测的逐句命中：配对 McNemar + bootstrap 置信区间（v0.9.225）。

为什么需要它：1200 句上 0.5pp 只有 6 句，单看总体准确率根本分不清是改进还是抖动。
本脚本读两份 `eval.py --dump-hits` 产出的 TSV，做配对检验，直接给"能不能算涨"。

用法：
  python3 bench/eval.py ... --dump-hits bench/results/hits_v224.tsv
  python3 bench/eval.py ... --dump-hits bench/results/hits_v225.tsv
  python3 bench/compare_runs.py --a hits_v224.tsv --b hits_v225.tsv
  python3 bench/compare_runs.py --a a.tsv --b b.tsv --min-delta 0.005 --json out.json
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from stats import mcnemar_exact, paired_bootstrap_ci, verdict  # noqa: E402


def load_hits(path: Path) -> dict[tuple[str, str], int]:
    rows: dict[tuple[str, str], int] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        f = line.split("\t")
        if len(f) < 3:
            continue
        rows[(f[0], f[1])] = int(f[2])
    return rows


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--a", type=Path, required=True, help="基线版本的 hits TSV")
    ap.add_argument("--b", type=Path, required=True, help="候选版本的 hits TSV")
    ap.add_argument("--min-delta", type=float, default=0.0,
                    help="值得发布的最小实际增益（比例，如 0.005 = 0.5pp）")
    ap.add_argument("--iters", type=int, default=10000, help="bootstrap 次数")
    ap.add_argument("--json", type=Path, default=None, help="把结论写成 JSON")
    args = ap.parse_args()

    a, b = load_hits(args.a), load_hits(args.b)
    if set(a) != set(b):
        only_a = len(set(a) - set(b))
        only_b = len(set(b) - set(a))
        print(f"❌ 两份 hits 的句子集合不一致：仅 A {only_a} 句、仅 B {only_b} 句", file=sys.stderr)
        print("   同一 holdout、同一分域顺序才能配对比较", file=sys.stderr)
        return 2

    keys = list(a)
    ha = [a[k] for k in keys]
    hb = [b[k] for k in keys]
    n = len(keys)
    acc_a = sum(ha) / n
    acc_b = sum(hb) / n
    n10 = sum(1 for x, y in zip(ha, hb) if x == 0 and y == 1)
    n01 = sum(1 for x, y in zip(ha, hb) if x == 1 and y == 0)
    delta, lo, hi = paired_bootstrap_ci(ha, hb, iters=args.iters)
    p = mcnemar_exact(n10, n01)
    v = verdict(n10, n01, delta, lo, hi, min_delta=args.min_delta, p=p)

    print(f"句子 {n}")
    print(f"A（基线） {acc_a:.2%}　B（候选） {acc_b:.2%}　Δ {delta * 100:+.2f}pp")
    print(f"配对格：A错B对 {n10}，A对B错 {n01}")
    print(f"McNemar 精确 p = {p:.4f}")
    print(f"bootstrap 95% CI = [{lo * 100:+.2f}pp, {hi * 100:+.2f}pp]")
    print(f"结论：{v}")

    if args.json:
        args.json.write_text(json.dumps({
            "n": n, "acc_a": round(acc_a, 6), "acc_b": round(acc_b, 6),
            "delta": round(delta, 6), "ci95": [round(lo, 6), round(hi, 6)],
            "n10": n10, "n01": n01, "p_mcnemar": round(p, 6),
            "min_delta": args.min_delta, "verdict": v,
        }, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"结论已写入 {args.json}")

    # 显著下降返回 2，方便 CI/脚本拦截
    return 2 if v == "显著下降" else 0


if __name__ == "__main__":
    raise SystemExit(main())
