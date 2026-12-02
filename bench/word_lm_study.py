#!/usr/bin/env python3
"""词级 bigram 重排信号可行性（v0.9.231）。

不引入新语料：用项目 clean 语料（12130 句）自建词表与词 bigram，给候选加一项
「词序列概率」重排分，看在 1200 句 holdout 上能否把 recall 命中兑现成 Top1。

做法：
  1) 统计语料 1~4 字子串频次，DP 切分出词序列（最大化 sum log p(word)）；
  2) 词 bigram 用 stupid backoff：P(w|prev) = c(prev,w)/c(prev)，未见回退 0.4*P(w)；
  3) 候选文本用同一词表 DP 切分，得分 = sum log P；加权重 beta 进产品公式；
  4) 600/600 train/val，train 选 beta，val 过 McNemar。

用法：
  python3 bench/word_lm_study.py --corpus-dir /tmp/clean231/corpus \
      --dump bench/results/lm_swap230/dumps/none.txt
"""
from __future__ import annotations

import argparse
import math
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from rerank_study import load_dump, load_gold, add_features  # noqa: E402
from stats import mcnemar_exact  # noqa: E402

MAX_WORD = 4


def read_corpus(d: Path) -> list[str]:
    out = []
    for p in sorted(d.glob("*.txt")):
        out += [ln.strip() for ln in p.read_text(encoding="utf-8").splitlines() if ln.strip()]
    return out


class WordLM:
    def __init__(self, sents: list[str]) -> None:
        sub: Counter[str] = Counter()
        for s in sents:
            for n in range(1, MAX_WORD + 1):
                for i in range(len(s) - n + 1):
                    sub[s[i:i + n]] += 1
        self.freq = {w: c for w, c in sub.items() if len(w) == 1 or c >= 4}
        self.total = sum(self.freq.values())
        self.uni = {w: math.log((c + 0.1) / self.total) for w, c in self.freq.items()}
        self.bi: Counter[tuple[str, str]] = Counter()
        self.ctx: Counter[str] = Counter()
        for s in sents:
            words = self.segment(s)
            prev = "<s>"
            for w in words:
                self.bi[(prev, w)] += 1
                self.ctx[prev] += 1
                prev = w
            self.bi[(prev, "</s>")] += 1
            self.ctx[prev] += 1
        self.vocab = len(self.freq) + 1

    def segment(self, text: str) -> list[str]:
        n = len(text)
        best = [(-1e30, 0)] * (n + 1)  # (score, prev)
        best[0] = (0.0, -1)
        for i in range(n):
            if best[i][0] <= -1e29:
                continue
            for L in range(1, MAX_WORD + 1):
                if i + L > n:
                    break
                w = text[i:i + L]
                p = self.uni.get(w)
                if p is None:
                    continue
                sc = best[i][0] + p
                if sc > best[i + L][0]:
                    best[i + L] = (sc, i)
        if best[n][1] < 0:
            return list(text)
        out = []
        j = n
        while j > 0:
            i = best[j][1]
            out.append(text[i:j])
            j = i
        return out[::-1]

    def score(self, text: str) -> float:
        words = self.segment(text)
        total = 0.0
        prev = "<s>"
        for w in words:
            c = self.bi.get((prev, w), 0)
            if c and self.ctx[prev]:
                p = c / self.ctx[prev]
            else:
                p = 0.4 * math.exp(self.uni.get(w, math.log(0.1 / self.total)))
            total += math.log(max(p, 1e-9))
            prev = w
        c = self.bi.get((prev, "</s>"), 0)
        total += math.log(max(c / self.ctx[prev] if c else 0.4 * 0.1 / self.total, 1e-9))
        return total


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus-dir", type=Path, default=Path("/tmp/clean231/corpus"))
    ap.add_argument("--dump", type=Path, default=Path("bench/results/lm_swap230/dumps/none.txt"))
    ap.add_argument("--holdout", type=Path, default=Path("bench/holdout"))
    args = ap.parse_args()

    sents = read_corpus(args.corpus_dir)
    lm = WordLM(sents)
    print(f"语料 {len(sents)} 句，词表 {len(lm.freq)}，bigram {len(lm.bi)}")
    sample = sents[0][:40]
    print(f"切分示例：{sample} -> {' '.join(lm.segment(sample))}")

    rows = load_dump(args.dump)
    gold = load_gold(args.holdout)
    items = list(gold.items())
    train, val = dict(items[0::2]), dict(items[1::2])
    for cs in rows.values():
        for c in cs:
            add_features(c, len(c.text))

    cache: dict[str, float] = {}
    def wscore(t: str) -> float:
        if t not in cache:
            cache[t] = lm.score(t)
        return cache[t]

    def evaluate(g: dict[str, str], beta: float) -> list[int]:
        out = []
        for py, gg in g.items():
            cs = rows.get(py, [])
            if not cs:
                out.append(0)
                continue
            bt = max(c.base for c in cs)
            long_text = len(cs[0].text) >= 18
            best, bs = 0, -1e30
            for i, c in enumerate(cs):
                s = c.base + 0.25 * c.char + 0.4 * c.feats["single"] + beta * wscore(c.text)
                if long_text and c.base < bt - 1.0:
                    s -= 1.0
                if s > bs:
                    best, bs = i, s
            out.append(1 if cs[best].text == gg else 0)
        return out

    base_val = evaluate(val, 0.0)
    print(f"val baseline Top1={sum(base_val) / len(base_val):.2%}")
    best = None
    for b in (-0.5, -0.3, -0.2, -0.1, -0.05, 0.05, 0.1, 0.2, 0.3, 0.5):
        ht = evaluate(train, b)
        print(f"beta={b:+.2f} train={sum(ht) / len(ht):.2%}")
        if best is None or sum(ht) > sum(best[1]):
            best = (b, ht)
    b = best[0]
    hv = evaluate(val, b)
    n10 = sum(1 for x, y in zip(base_val, hv) if not x and y)
    n01 = sum(1 for x, y in zip(base_val, hv) if x and not y)
    print(f"train-best beta={b:+.2f}：val Top1={sum(hv) / len(hv):.2%} "
          f"Δ={(sum(hv) - sum(base_val)) / len(base_val) * 100:+.2f}pp "
          f"{n10}/{n01} p={mcnemar_exact(n10, n01):.3f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
