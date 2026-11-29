#!/usr/bin/env python3
"""重排离线研究：训练/验证切分 + 新特征评估（v0.9.225）。

背景：v0.9.224 在同一 1200 句 holdout 上做过 base/char/单字/二字 的网格，
结论是四特征已到局部上限（train 34.00%、val 31.33% 为最高点）。
本脚本把流程固定下来：
  1) 解析 bench/results/nbest224.tsv（nbest_dump 导出：score/lmScore/uniSum/uniMin/charScore/分词）
  2) 复现产品 addon 的首选公式（base + 0.25*char + 0.4*单字数，含 base 门限与 Top1 保护）
  3) 按句序奇偶切 train/val 各 600，避免"调完看全量"的自欺
  4) 逐个加入可解释的新特征，只在 train 上搜权重，看 val 是否真的涨

用法：
  python3 bench/rerank_study.py --dump bench/results/nbest224.tsv
  python3 bench/rerank_study.py --dump bench/results/nbest224.tsv --topk 10
"""
from __future__ import annotations

import argparse
import math
import statistics
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path

K_ALPHA = 0.25          # 产品 CharLM 权重
K_SINGLE = 0.4          # 产品单字词惩罚
K_TWO = 0.5             # 产品二字词奖励（v0.9.217 起只影响第 2 名以后）
K_GATE = 1.0            # base 门限
K_PENALTY = 1.0         # 门限外惩罚


@dataclass
class Cand:
    rank: int
    base: float
    word_count: int
    words: list[str]
    lm: float
    uni_sum: float
    uni_min: float
    char: float
    text: str
    feats: dict[str, float] = field(default_factory=dict)


def load_gold(holdout_dir: Path) -> dict[str, str]:
    gold: dict[str, str] = {}
    for name in ("baike", "news", "recent", "wiki"):
        p = holdout_dir / f"{name}.tsv"
        for line in p.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            py, txt = line.split("\t")[:2]
            gold[py] = txt
    return gold


def load_dump(path: Path) -> dict[str, list[Cand]]:
    rows: dict[str, list[Cand]] = defaultdict(list)
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        f = line.split("\t")
        if len(f) < 11:
            continue
        py, rank, score, wc, words, _costs, lm, uni_sum, uni_min, char, text = f[:11]
        c = Cand(
            rank=int(rank),
            base=float(score),
            word_count=int(wc),
            words=[w for w in words.split("|") if w],
            lm=float(lm),
            uni_sum=float(uni_sum),
            uni_min=float(uni_min),
            char=float(char),
            text=text,
        )
        rows[py].append(c)
    return rows


def add_features(c: Cand, py_len: int) -> None:
    n = max(len(c.text), 1)
    wc = max(c.word_count, 1)
    lens = [len(w) for w in c.words] or [n]
    singles = sum(1 for w in c.words if len(w) == 1)
    twos = sum(1 for w in c.words if len(w) == 2)
    c.feats = {
        "base": c.base,
        "char": c.char,
        "single": float(singles),
        "two": float(twos),
        "wc": float(c.word_count),
        "wc_per_char": c.word_count / n,
        "uni_min": c.uni_min,
        "uni_avg": c.uni_sum / wc,
        "lm_per_char": c.lm / n,
        "char_per_char": c.char / n,
        "first_len": float(lens[0]),
        "last_len": float(lens[-1]),
        "max_len": float(max(lens)),
        "len_var": statistics.pvariance(lens) if len(lens) > 1 else 0.0,
        "single_ratio": singles / wc,
        "two_ratio": twos / wc,
        "coverage": min(len(c.text) / max(py_len, 1), 1.0),
    }


def product_top1(cands: list[Cand]) -> str:
    """复现 addon shadowRerank 的首选：门限 + legacyScore 最高。"""
    if not cands:
        return ""
    top_text_len = len(cands[0].text)
    legacy = []
    for c in cands:
        legacy.append(c.base + K_ALPHA * c.char + K_SINGLE * c.feats["single"])
    if top_text_len >= 18:
        base_top = max(c.base for c in cands)
        for i, c in enumerate(cands):
            if c.base < base_top - K_GATE:
                legacy[i] -= K_PENALTY
    best = max(range(len(cands)), key=lambda i: (legacy[i], -cands[i].rank))
    return cands[best].text


def score_with(cands: list[Cand], weights: dict[str, float]) -> str:
    """通用线性打分；weights 里可含任何 feats 键，正负号由调用方给。"""
    if not cands:
        return ""
    legacy = [sum(w * c.feats[k] for k, w in weights.items()) for c in cands]
    if len(cands[0].text) >= 18:
        base_top = max(c.base for c in cands)
        for i, c in enumerate(cands):
            if c.base < base_top - K_GATE:
                legacy[i] -= K_PENALTY
    best = max(range(len(cands)), key=lambda i: (legacy[i], -cands[i].rank))
    return cands[best].text


def accuracy(rows: dict[str, list[Cand]], gold: dict[str, str],
             keys: list[str], weights: dict[str, float]) -> float:
    hit = 0
    for k in keys:
        if score_with(rows[k], weights) == gold.get(k, ""):
            hit += 1
    return hit / max(len(keys), 1)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", default="bench/results/nbest224.tsv")
    ap.add_argument("--holdout", default="bench/holdout")
    ap.add_argument("--topk", type=int, default=0, help="只看前 k 个候选（0=全部）")
    ap.add_argument("--grid", default="", help="额外网格，如 'twos:0,0.2,0.4'")
    args = ap.parse_args()

    gold = load_gold(Path(args.holdout))
    rows = load_dump(Path(args.dump))
    keys = [k for k in gold if k in rows]
    keys.sort(key=lambda k: list(gold).index(k))  # 保持 holdout 原始顺序
    print(f"句子 {len(keys)}，dump 行 {sum(len(v) for v in rows.values())}")

    for k in keys:
        cands = rows[k]
        if args.topk:
            cands = [c for c in cands if c.rank < args.topk]
            rows[k] = cands
        for c in cands:
            add_features(c, len(k))

    train = keys[0::2]
    val = keys[1::2]
    base_w = {"base": 1.0, "char": K_ALPHA, "single": K_SINGLE}
    print(f"产品公式：train {accuracy(rows, gold, train, base_w):.2%} "
          f"val {accuracy(rows, gold, val, base_w):.2%} "
          f"all {accuracy(rows, gold, keys, base_w):.2%}")

    # 1) 结构特征单独加、只在 train 上搜一个权重，val 复核
    single_feats = ["wc", "wc_per_char", "uni_min", "uni_avg", "lm_per_char",
                    "char_per_char", "first_len", "last_len", "max_len",
                    "len_var", "single_ratio", "two_ratio", "coverage"]
    print("\n== 单特征增量（train 搜权，val 复核）==")
    base_train = accuracy(rows, gold, train, base_w)
    base_val = accuracy(rows, gold, val, base_w)
    results = []
    for name in single_feats:
        best = None
        for w in [x / 10 for x in range(-20, 21)]:
            if w == 0:
                continue
            wt = dict(base_w)
            wt[name] = wt.get(name, 0.0) + w
            acc = accuracy(rows, gold, train, wt)
            if best is None or acc > best[1]:
                best = (w, acc)
        if not best:
            continue
        w, acc_train = best
        wt = dict(base_w)
        wt[name] = wt.get(name, 0.0) + w
        acc_val = accuracy(rows, gold, val, wt)
        results.append((name, w, acc_train, acc_val))
        print(f"{name:14s} w={w:+.1f} train {acc_train:.2%} "
              f"({acc_train - base_train:+.2%}) val {acc_val:.2%} "
              f"({acc_val - base_val:+.2%})")

    # 2) 取 val 也涨的特征，两两组合再搜
    good = [r for r in results if r[3] > base_val]
    print(f"\nval 有提升的特征：{[g[0] for g in good]}")
    if len(good) >= 2:
        print("\n== 两两组合 ==")
        for i in range(len(good)):
            for j in range(i + 1, len(good)):
                n1, w1 = good[i][0], good[i][1]
                n2, w2 = good[j][0], good[j][1]
                best = None
                for d1 in (-0.1, 0, 0.1):
                    for d2 in (-0.1, 0, 0.1):
                        wt = dict(base_w)
                        wt[n1] = wt.get(n1, 0.0) + w1 + d1
                        wt[n2] = wt.get(n2, 0.0) + w2 + d2
                        acc = accuracy(rows, gold, train, wt)
                        if best is None or acc > best[0]:
                            best = (acc, dict(wt))
                acc_val = accuracy(rows, gold, val, best[1])
                acc_all = accuracy(rows, gold, keys, best[1])
                print(f"{n1}+{n2}: train {best[0]:.2%} val {acc_val:.2%} "
                      f"all {acc_all:.2%} weights={ {k: round(v,2) for k,v in best[1].items()} }")


if __name__ == "__main__":
    main()
