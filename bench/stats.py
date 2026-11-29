#!/usr/bin/env python3
"""配对统计工具：把"涨了 0.3pp"变成"能不能算涨"（v0.9.225）。

背景：这个项目多次被小样本噪声骗过——300 句单跑能差 20pp，1200 句上 ±0.5pp
的差异也可能只是七八句的抖动。本模块只做两件事：

  1) McNemar 精确检验：同一批句子、两个版本，只看"一个对一个错"的配对格
     （n10 / n01），二项分布双边 p 值。它比直接比准确率敏感得多，因为把
     "两句都对的稳定样本"排除了。
  2) 配对 bootstrap：对句子重采样，给 Δ 一个 95% 置信区间。

用法（作为库）：
    from stats import mcnemar_exact, paired_bootstrap_ci
作为脚本自检：
    python3 bench/stats.py --selftest
"""
from __future__ import annotations

import argparse
import math
import random
from typing import Sequence


def mcnemar_exact(n10: int, n01: int) -> float:
    """McNemar 精确检验（二项分布，双侧）。

    n10：A 错 B 对；n01：A 对 B 错。返回 p 值。
    没有任何不一致对时 p=1.0。
    """
    n = n10 + n01
    if n == 0:
        return 1.0
    k = min(n10, n01)
    # 双侧：2 * P(X <= k)，X ~ B(n, 0.5)，上限截到 1
    tail = sum(math.comb(n, i) for i in range(k + 1)) / (2 ** n)
    return min(1.0, 2.0 * tail)


def paired_bootstrap_ci(hits_a: Sequence[int], hits_b: Sequence[int],
                        iters: int = 10000, alpha: float = 0.05,
                        seed: int = 20261129) -> tuple[float, float, float]:
    """配对 bootstrap：返回 (Δ, 下界, 上界)，Δ = acc_B - acc_A（单位：比例）。"""
    n = len(hits_a)
    if n == 0 or n != len(hits_b):
        raise ValueError("两组命中序列必须等长且非空")
    diffs = [b - a for a, b in zip(hits_a, hits_b)]
    point = sum(diffs) / n
    rng = random.Random(seed)
    means = []
    for _ in range(iters):
        s = 0
        for _ in range(n):
            s += diffs[rng.randrange(n)]
        means.append(s / n)
    means.sort()
    lo = means[int(iters * (alpha / 2))]
    hi = means[min(iters - 1, int(iters * (1 - alpha / 2)))]
    return point, lo, hi


def verdict(n10: int, n01: int, delta: float, lo: float, hi: float,
            min_delta: float = 0.0, p: float | None = None) -> str:
    """把统计量翻成人话。min_delta 是"值得发布"的最小实际增益（比例）。"""
    if p is None:
        p = mcnemar_exact(n10, n01)
    if lo > 0 and p < 0.05:
        if delta >= min_delta:
            return "显著提升"
        return "显著但幅度不足以发布"
    if hi < 0 and p < 0.05:
        return "显著下降"
    return "无显著差异（差异落在噪声内）"


def _selftest() -> int:
    fails = 0

    def check(name, cond):
        nonlocal fails
        if not cond:
            fails += 1
            print(f"  ❌ {name}")
        else:
            print(f"  ✅ {name}")

    # 完全一致 -> p=1
    check("无不一致对 p=1", abs(mcnemar_exact(0, 0) - 1.0) < 1e-12)
    # 8:0 应该显著（p≈0.0078）
    check("8:0 p<0.01", mcnemar_exact(8, 0) < 0.01)
    # 3:0 不显著（p=0.25）
    check("3:0 p≈0.25", abs(mcnemar_exact(3, 0) - 0.25) < 1e-9)
    # 对称性
    check("对称性", abs(mcnemar_exact(5, 2) - mcnemar_exact(2, 5)) < 1e-12)

    # bootstrap：全体 +1 应给出 Δ=1、区间也在 1
    d, lo, hi = paired_bootstrap_ci([0] * 50, [1] * 50, iters=500)
    check("全提升 Δ=1", abs(d - 1) < 1e-12 and abs(lo - 1) < 1e-12)
    # 随机噪声：Δ=0 附近，区间跨 0
    a = [1, 0] * 50
    b = [0, 1] * 50
    d, lo, hi = paired_bootstrap_ci(a, b, iters=500)
    check("对称噪声跨 0", lo < 0 < hi and abs(d) < 1e-12)

    # 判词
    check("显著提升判词", verdict(10, 0, 0.01, 0.002, 0.02) == "显著提升")
    check("噪声判词", verdict(3, 2, 0.001, -0.01, 0.012).startswith("无显著"))

    print("stats 自检通过 ✅" if not fails else f"stats 自检失败 {fails} 项 ❌")
    return 0 if not fails else 1


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        return _selftest()
    ap.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
