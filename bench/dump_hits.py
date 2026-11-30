#!/usr/bin/env python3
"""把 NBest dump 回放成"逐句命中"文件，供 compare_runs.py 做配对检验（v0.9.227）。

为什么需要它：`eval.py --dump-hits` 只能跑真实引擎（CLI/addon），离线实验
（扩池、加词表、调 cost）没有产品入口。本脚本用 rerank_study 里复现的产品
公式回放 dump，产出与 eval 完全同构的 hits TSV，离线实验也能过统计门禁。

用法：
  python3 bench/dump_hits.py --dump bench/results/nbest224.tsv --out bench/results/hits_base.tsv
  python3 bench/compare_runs.py --a hits_base.tsv --b hits_lex.tsv

注意：回放公式必须与 addon `shadowRerank` 保持一致（见 rerank_study.product_top1）；
产品权重一改，这里要同步改，否则离线结论与线上不一致。
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from rerank_study import Cand, add_features, load_dump, load_gold, product_top1  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", type=Path, default=Path("bench/results/nbest224.tsv"))
    ap.add_argument("--corpus", type=Path, default=None,
                    help="评测集目录（v0.9.229 统一入口；与 --holdout 同义）")
    ap.add_argument("--holdout", type=Path, default=Path("bench/holdout"),
                    help="(兼容) 同 --corpus")
    ap.add_argument("--limit", type=int, default=0, help="只用前 N 句（0=全量）")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--topk", type=int, default=0, help="只看前 k 个候选（0=全部）")
    args = ap.parse_args()

    gold = load_gold(args.corpus or args.holdout)
    if args.limit > 0:
        gold = dict(list(gold.items())[: args.limit])
    rows = load_dump(args.dump)
    if not rows:
        print(f"dump 为空：{args.dump}", file=sys.stderr)
        return 2

    lines = ["# py\tgold\thit\tpred"]
    hit = 0
    for py, g in gold.items():
        cands: list[Cand] = rows.get(py, [])
        if args.topk > 0:
            cands = cands[: args.topk]
        for c in cands:
            add_features(c, len(c.text))
        pred = product_top1(cands) if cands else ""
        ok = 1 if pred == g else 0
        hit += ok
        lines.append(f"{py}\t{g}\t{ok}\t{pred}")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(lines) + "\n", encoding="utf-8")
    n = len(gold)
    print(f"写出 {args.out}：{n} 句，Top1 {hit / max(n, 1):.2%}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
