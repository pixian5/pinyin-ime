#!/usr/bin/env python3
"""CharLM 上下文窗口阶数消融（v0.9.231）。

产品 CharLM 对 >=6 汉字的候选走 4-gram（带 0.4 回退），短候选走 trigram。
本脚本用同一份 clean 语料重建 1/2/3/4 阶计数，按产品同样的平滑/回退公式打分，
再固定产品权重 alpha=0.25 或扫最优 alpha，看"打分看多长上下文"对 Top1 的影响。

注意：不同阶数的 log 概率刻度不同，固定 alpha 比较会偏向某一阶；因此同时给
"最优 alpha" 的上界（在同一 1200 句上扫，属乐观上界，需在独立集复核）。

用法：
  python3 bench/char_window_study.py --dump bench/results/lm_swap230/dumps/0.02.txt \
      --corpus-dir /tmp/clean231/corpus
"""
from __future__ import annotations

import argparse
import math
import sys
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from rerank_study import Cand, add_features, load_dump, load_gold  # noqa: E402
from stats import mcnemar_exact  # noqa: E402

BOS, EOS = "\x00", "\x01"


def read_corpus(d: Path) -> list[str]:
    lines = []
    for p in sorted(d.glob("*.txt")):
        for line in p.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line:
                lines.append(line)
    return lines


class CharNGram:
    def __init__(self, sents: list[str], max_order: int = 4) -> None:
        self.max_order = max_order
        self.uni: Counter[str] = Counter()
        self.bi: Counter[tuple[str, str]] = Counter()
        self.tri: Counter[tuple[str, str, str]] = Counter()
        self.quad: Counter[tuple[str, str, str, str]] = Counter()
        self.quin: Counter[tuple[str, str, str, str, str]] = Counter()
        self.bi_ctx: Counter[str] = Counter()
        self.tri_ctx: Counter[tuple[str, str]] = Counter()
        self.quad_ctx: Counter[tuple[str, str, str]] = Counter()
        self.quin_ctx: Counter[tuple[str, str, str, str]] = Counter()
        for s in sents:
            seq = [BOS] + list(s) + [EOS]
            for i, ch in enumerate(seq):
                if ch not in (BOS,):
                    self.uni[ch] += 1
                if i >= 1:
                    self.bi[(seq[i - 1], ch)] += 1
                    self.bi_ctx[seq[i - 1]] += 1
                if i >= 2:
                    self.tri[(seq[i - 2], seq[i - 1], ch)] += 1
                    self.tri_ctx[(seq[i - 2], seq[i - 1])] += 1
                if i >= 3:
                    self.quad[(seq[i - 3], seq[i - 2], seq[i - 1], ch)] += 1
                    self.quad_ctx[(seq[i - 3], seq[i - 2], seq[i - 1])] += 1
                if i >= 4:
                    self.quin[(seq[i - 4], seq[i - 3], seq[i - 2], seq[i - 1], ch)] += 1
                    self.quin_ctx[(seq[i - 4], seq[i - 3], seq[i - 2], seq[i - 1])] += 1
        self.uni_total = sum(self.uni.values())
        self.vocab = len(self.uni) + 2

    def p1(self, ch: str) -> float:
        return (self.uni[ch] + 0.5) / (self.uni_total + 0.5 * self.vocab)

    def p2(self, a: str, ch: str) -> float:
        if a not in self.bi_ctx:
            return self.p1(ch)
        return (self.bi[(a, ch)] + 0.1) / (self.bi_ctx[a] + 0.1 * self.vocab)

    def p3(self, a: str, b: str, ch: str) -> float:
        if (a, b) not in self.tri_ctx:
            return self.p2(b, ch)
        return (self.tri[(a, b, ch)] + 0.1) / (self.tri_ctx[(a, b)] + 0.1 * self.vocab)

    def logp3(self, a: str, b: str, ch: str) -> float:
        p1, p2, p3 = self.p1(ch), self.p2(b, ch), self.p3(a, b, ch)
        return math.log(0.55 * p3 + 0.30 * p2 + 0.15 * p1)

    def logp4(self, a: str, b: str, c: str, ch: str) -> float:
        ctx = (a, b, c)
        if ctx in self.quad_ctx and self.quad[(a, b, c, ch)] > 0:
            return math.log(self.quad[(a, b, c, ch)] / self.quad_ctx[ctx])
        if (b, c) in self.tri_ctx and self.tri[(b, c, ch)] > 0:
            return math.log(0.4 * self.tri[(b, c, ch)] / self.tri_ctx[(b, c)])
        if c in self.bi_ctx and self.bi[(c, ch)] > 0:
            return math.log(0.4 * self.bi[(c, ch)] / self.bi_ctx[c])
        return math.log(0.4 * max(self.uni[ch], 0.1) / self.uni_total)

    def logp5(self, a: str, b: str, c: str, d: str, ch: str) -> float:
        ctx = (a, b, c, d)
        if ctx in self.quin_ctx and self.quin[(a, b, c, d, ch)] > 0:
            return math.log(self.quin[(a, b, c, d, ch)] / self.quin_ctx[ctx])
        return 0.4 * self.logp4(b, c, d, ch)

    def score(self, text: str, order: int) -> float:
        seq = [BOS, BOS, BOS] + list(text) + [EOS]
        total = 0.0
        for i in range(3, len(seq)):
            ch = seq[i]
            if order == 1:
                total += math.log(self.p1(ch))
            elif order == 2:
                total += math.log(0.7 * self.p2(seq[i - 1], ch) + 0.3 * self.p1(ch))
            elif order == 3:
                total += self.logp3(seq[i - 2], seq[i - 1], ch)
            elif order == 4:
                total += self.logp4(seq[i - 3], seq[i - 2], seq[i - 1], ch)
            else:
                total += self.logp5(seq[i - 4], seq[i - 3], seq[i - 2], seq[i - 1], ch)
        return total


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", type=Path,
                    default=Path("bench/results/lm_swap230/dumps/0.02.txt"))
    ap.add_argument("--corpus", type=Path, default=Path("bench/holdout"))
    ap.add_argument("--corpus-dir", type=Path, default=Path("/tmp/clean231/corpus"))
    ap.add_argument("--limit", type=int, default=0)
    args = ap.parse_args()

    gold = load_gold(args.corpus)
    if args.limit:
        gold = dict(list(gold.items())[: args.limit])
    rows = load_dump(args.dump)
    for cs in rows.values():
        for c in cs:
            add_features(c, len(c.text))
    lm = CharNGram(read_corpus(args.corpus_dir))
    print(f"语料句数={len(read_corpus(args.corpus_dir))} vocab={lm.vocab}")

    # 预先算好每个候选在各阶数下的分数
    scores: dict[int, dict[str, float]] = {o: {} for o in (1, 2, 3, 4, 5)}
    for cs in rows.values():
        for c in cs:
            if c.text in scores[5]:
                continue
            for o in (1, 2, 3, 4, 5):
                scores[o][c.text] = lm.score(c.text, o)

    def evaluate(order: int, alpha: float) -> list[int]:
        hits = []
        for py, g in gold.items():
            cs = rows.get(py, [])
            if not cs:
                hits.append(0)
                continue
            base_top = max(c.base for c in cs)
            long_text = len(cs[0].text) >= 18
            best_i, best_s = 0, -1e30
            for i, c in enumerate(cs):
                s = c.base + alpha * scores[order][c.text] + 0.4 * c.feats["single"]
                if long_text and c.base < base_top - 1.0:
                    s -= 1.0
                if s > best_s:
                    best_i, best_s = i, s
            hits.append(1 if cs[best_i].text == g else 0)
        return hits

    base = evaluate(4, 0.25)  # 产品同构：4 阶 + alpha 0.25
    print(f"复现 baseline（4 阶, alpha=0.25）Top1={sum(base) / len(base):.2%}")

    for o in (1, 2, 3, 4, 5):
        best_a, best_h = 0.0, None
        for a in [x / 100 for x in range(0, 101, 5)]:
            h = evaluate(o, a)
            if best_h is None or sum(h) > sum(best_h):
                best_a, best_h = a, h
        fixed = evaluate(o, 0.25)
        n10 = sum(1 for x, y in zip(base, fixed) if not x and y)
        n01 = sum(1 for x, y in zip(base, fixed) if x and not y)
        b10 = sum(1 for x, y in zip(base, best_h) if not x and y)
        b01 = sum(1 for x, y in zip(base, best_h) if x and not y)
        print(f"阶数 {o}: alpha=0.25 Top1={sum(fixed) / len(fixed):.2%} "
              f"(Δ{(sum(fixed) - sum(base)) / len(base) * 100:+.2f}pp, "
              f"{n10}/{n01}, p={mcnemar_exact(n10, n01):.3f}) | "
              f"最优 alpha={best_a:.2f} Top1={sum(best_h) / len(best_h):.2%} "
              f"(Δ{(sum(best_h) - sum(base)) / len(base) * 100:+.2f}pp, "
              f"{b10}/{b01}, p={mcnemar_exact(b10, b01):.3f})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
