#!/usr/bin/env python3
"""独立验证集：从 lccc_eval 构建"不同来源"的评测集（v0.9.226）。

为什么要它：现有 1200 句 holdout 与训练语料同域（baike/news/recent/wiki），
只能证明"这个域上调得怎样"。lccc_eval 是口语对话语料，训练时被 clean_corpus
显式排除（eval-only），而且没参与过任何调参，适合当泛化验证。

规则：
  - 只保留纯 CJK 句子，长度 6~40；
  - 与训练语料逐行比对，重复句直接剔除；与 1200 句 holdout 也不允许重复；
  - pypinyin 注音，必须是纯 ASCII 小写字母；
  - 固定种子抽样，默认 800 句。

用法：
  python3 bench/make_indep_eval.py --limit 800
"""
from __future__ import annotations

import argparse
import random
import sys
from pathlib import Path

from pypinyin import lazy_pinyin

EVAL_ONLY = {"lccc_eval.txt"}
MIN_LEN = 6
MAX_LEN = 40


def is_cjk(ch: str) -> bool:
    return 0x3400 <= ord(ch) <= 0x4DBF or 0x4E00 <= ord(ch) <= 0x9FFF


def to_pinyin(text: str) -> str | None:
    syl = lazy_pinyin(text)
    if not syl:
        return None
    py = "".join(syl)
    if not py or not all("a" <= c <= "z" for c in py):
        return None
    return py


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus", default="bench/corpus")
    ap.add_argument("--holdout", default="bench/holdout")
    ap.add_argument("--source", default="lccc_eval.txt")
    ap.add_argument("--out", default="bench/holdout_indep/lccc.tsv")
    ap.add_argument("--limit", type=int, default=800)
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    corpus = Path(args.corpus)
    src = corpus / args.source
    if not src.exists():
        print(f"缺语料 {src}", file=sys.stderr)
        return 2

    banned: set[str] = set()
    for p in sorted(corpus.glob("*.txt")):
        if p.name in EVAL_ONLY:
            continue
        banned.update(line.strip() for line in p.read_text(encoding="utf-8").splitlines() if line.strip())
    for p in sorted(Path(args.holdout).glob("*.tsv")):
        for line in p.read_text(encoding="utf-8").splitlines():
            if line.strip() and not line.startswith("#"):
                parts = line.split("\t")
                if len(parts) >= 2:
                    banned.add(parts[1].strip())

    cands: list[tuple[str, str]] = []
    seen: set[str] = set()
    for line in src.read_text(encoding="utf-8").splitlines():
        text = line.strip()
        if not (MIN_LEN <= len(text) <= MAX_LEN):
            continue
        if not all(is_cjk(ch) for ch in text):
            continue
        if text in banned or text in seen:
            continue
        py = to_pinyin(text)
        if not py:
            continue
        seen.add(text)
        cands.append((py, text))

    rng = random.Random(args.seed)
    rng.shuffle(cands)
    picked = cands[: args.limit]

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("w", encoding="utf-8") as f:
        for py, text in picked:
            f.write(f"{py}\t{text}\n")

    print(f"候选 {len(cands)}，抽样 {len(picked)} -> {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
