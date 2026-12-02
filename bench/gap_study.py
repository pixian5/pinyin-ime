#!/usr/bin/env python3
"""排序器兑现率归因（v0.9.231）。

输入一份 NBest100 dump（默认 v0.9.230 的 w=0.02 适配模型 dump：recall@100 59.92%、
Top1 32.83%），在**同一批 1200 句**上拆 27pp 缺口：

  1) 召回命中时正确候选落在 1–10 / 11–50 / 51–100 哪个位次区间；
  2) 候选列表长度 k、词频先验权重 p、CharLM 上下文阶数 w 的逐项开关（ΔTop1 + McNemar）；
  3) 重排公式 base / char / single / gate 各项的贡献与"压下去的主导项"；
  4) 导出 Top50 典型错例，供人工归类。

用法：
  python3 bench/gap_study.py --dump bench/results/lm_swap230/dumps/0.02.txt
"""
from __future__ import annotations

import argparse
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from rerank_study import Cand, add_features, load_dump, load_gold  # noqa: E402
from stats import mcnemar_exact, paired_bootstrap_ci  # noqa: E402

ALPHA = 0.25   # 产品 CharLM 权重
SINGLE = 0.4   # 产品单字词惩罚
GATE = 1.0
PENALTY = 1.0


def scored(cands: list[Cand], k: int = 0, alpha: float = ALPHA,
           single: float = SINGLE, p_uni: float = 0.0, gate: bool = True,
           char_override: dict[str, float] | None = None,
           use_char: bool = True, use_single: bool = True) -> list[tuple[str, float]]:
    """按产品公式给候选打分，返回 [(text, score)]（保持候选原顺序）。"""
    cs = cands[:k] if k else cands
    if not cs:
        return []
    base_top = max(c.base for c in cs)
    long_text = len(cs[0].text) >= 18
    out = []
    for c in cs:
        ch = c.char if char_override is None else char_override.get(c.text, c.char)
        s = c.base
        if use_char:
            s += alpha * ch
        if use_single:
            s += single * c.feats.get("single", 0.0)
        if p_uni:
            s += p_uni * (c.uni_sum / max(c.word_count, 1))
        if gate and long_text and c.base < base_top - GATE:
            s -= PENALTY
        out.append((c.text, s))
    return out


def pick(cands: list[Cand], **kw) -> str:
    sc = scored(cands, **kw)
    if not sc:
        return ""
    best = max(range(len(sc)), key=lambda i: (sc[i][1], -i))
    return sc[best][0]


def evaluate(rows: dict[str, list[Cand]], gold: dict[str, str], **kw) -> list[int]:
    return [1 if pick(rows.get(py, []), **kw) == g else 0
            for py, g in gold.items()]


def compare(name: str, base_hits: list[int], hits: list[int]) -> None:
    n = len(hits)
    a = sum(base_hits) / n
    b = sum(hits) / n
    n10 = sum(1 for x, y in zip(base_hits, hits) if not x and y)
    n01 = sum(1 for x, y in zip(base_hits, hits) if x and not y)
    p = mcnemar_exact(n10, n01)
    d, lo, hi = paired_bootstrap_ci(base_hits, hits, iters=2000)
    print(f"{name:<24}{b:>9.2%}{(b - a) * 100:>+9.2f}pp{n10:>5}/{n01:<5}{p:>9.3f}"
          f"  CI [{lo * 100:+.2f},{hi * 100:+.2f}]")


def position_hist(rows, gold) -> None:
    buckets = Counter()
    top1_in_bucket = Counter()
    missing = 0
    for py, g in gold.items():
        texts = [c.text for c in rows.get(py, [])]
        if g not in texts[:100]:
            missing += 1
            continue
        r = texts.index(g)
        b = "1-10" if r < 10 else "11-50" if r < 50 else "51-100"
        buckets[b] += 1
        if texts and texts[0] == g:
            top1_in_bucket[b] += 1
    hit = sum(buckets.values())
    print(f"召回命中 {hit}/1200，缺 {missing} 句")
    for b in ("1-10", "11-50", "51-100"):
        c = buckets[b]
        print(f"  {b:>7}: {c:>4} 句 ({c / hit:>6.2%})，其中当前首选正确 "
              f"{top1_in_bucket[b]:>3} ({top1_in_bucket[b] / max(c, 1):>6.2%})")


def term_analysis(rows, gold) -> None:
    """错例里 gold 相对 pred 的逐项 margin，找压下去的主导项。"""
    dominant = Counter()
    sums = Counter()
    total_errors = 0
    for py, g in gold.items():
        cs = rows.get(py, [])
        if not cs:
            continue
        pred = pick(cs)
        if pred == g:
            continue
        gm = next((c for c in cs if c.text == g), None)
        pm = next((c for c in cs if c.text == pred), None)
        if gm is None or pm is None:
            continue
        total_errors += 1
        base_top = max(c.base for c in cs)
        long_text = len(cs[0].text) >= 18
        g_gate = -PENALTY if (long_text and gm.base < base_top - GATE) else 0.0
        p_gate = -PENALTY if (long_text and pm.base < base_top - GATE) else 0.0
        margins = {
            "base": gm.base - pm.base,
            "char": ALPHA * (gm.char - pm.char),
            "single": SINGLE * (gm.feats["single"] - pm.feats["single"]),
            "gate": g_gate - p_gate,
        }
        for key, v in margins.items():
            sums[key] += v
        dominant[min(margins, key=margins.get)] += 1
    print(f"\n错例（gold 在池内但 Top1 错）共 {total_errors} 句")
    print("逐项平均 margin（gold - pred，负值=对 gold 不利）：")
    for key in ("base", "char", "single", "gate"):
        print(f"  {key:>6}: {sums[key] / max(total_errors, 1):>+8.3f}")
    print("把 gold 压下去的主导项（margin 最负）：")
    for key, c in dominant.most_common():
        print(f"  {key:>6}: {c:>4} 句 ({c / max(total_errors, 1):>6.2%})")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", type=Path,
                    default=Path("bench/results/lm_swap230/dumps/0.02.txt"))
    ap.add_argument("--corpus", type=Path, default=Path("bench/holdout"))
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--out", type=Path, default=Path("bench/results/gap231"))
    args = ap.parse_args()

    gold = load_gold(args.corpus)
    if args.limit:
        gold = dict(list(gold.items())[: args.limit])
    rows = load_dump(args.dump)
    for cs in rows.values():
        for c in cs:
            add_features(c, len(c.text))

    base_hits = evaluate(rows, gold)
    n = len(gold)
    print(f"dump={args.dump} 句数={n} recall@100="
          f"{sum(1 for py, g in gold.items() if g in [c.text for c in rows.get(py, [])][:100]) / n:.2%}"
          f" Top1={sum(base_hits) / n:.2%}")

    print("\n== 1. 召回命中的位次分布 ==")
    position_hist(rows, gold)

    print("\n== 2a. 候选列表长度 k（重排只用前 k 个） ==")
    for k in (5, 10, 20, 45, 60, 100):
        hits = evaluate(rows, gold, k=k)
        compare(f"k={k}", base_hits, hits)

    print("\n== 2b. 词频先验权重 p（uni_avg） ==")
    for p in (-0.4, -0.2, -0.1, 0.0, 0.1, 0.2, 0.3, 0.5, 0.8):
        hits = evaluate(rows, gold, p_uni=p)
        compare(f"p={p:+.2f}", base_hits, hits)

    print("\n== 3a. 公式项消融 ==")
    variants = {
        "base only": dict(use_char=False, use_single=False),
        "base+char": dict(use_single=False),
        "base+single": dict(use_char=False),
        "full(no gate)": dict(gate=False),
        "full": dict(),
    }
    for name, kw in variants.items():
        compare(name, base_hits, evaluate(rows, gold, **kw))

    print("\n== 3b. 错例逐项 margin ==")
    term_analysis(rows, gold)

    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        lines = ["pinyin\tgold\tpred\tgold_rank\tpred_rank\tbase_g\tbase_p\t"
                 "char_g\tchar_p\tsingle_g\tsingle_p\twords_g\twords_p"]
        for py, g in gold.items():
            cs = rows.get(py, [])
            texts = [c.text for c in cs]
            pred = pick(cs)
            if pred == g or g not in texts:
                continue
            gm = cs[texts.index(g)]
            pm = cs[texts.index(pred)]
            lines.append(f"{py}\t{g}\t{pred}\t{texts.index(g)}\t{texts.index(pred)}\t"
                         f"{gm.base:g}\t{pm.base:g}\t{gm.char:g}\t{pm.char:g}\t"
                         f"{gm.feats['single']:g}\t{pm.feats['single']:g}\t"
                         f"{'|'.join(gm.words)}\t{'|'.join(pm.words)}")
        (args.out / "errors.tsv").write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"\n错例明细：{args.out / 'errors.tsv'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
