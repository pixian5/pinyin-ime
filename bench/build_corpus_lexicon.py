#!/usr/bin/env python3
"""从 clean 语料里挖词，生成 libime 文本词典（v0.9.226 召回实验）。

目的：验证"召回是不是被词典覆盖卡住"。做法是从训练语料里抽 2~4 字高频串，
用 pypinyin 注音，按 libime 文本词典格式落盘，再用 nbest_dump 的额外词典口子
重新导出 NBest，比较 recall@100 与重排后 Top1。

注意：
  - 只读非 eval-only 语料（lccc_eval/daily/dialogue 排除），避免评测句直接进词典。
  - 这是"语料自建词表"，属于正常的学习式词表来源，不是从 holdout 抄答案；
    但仍与 holdout 同域，收益会偏乐观，结论必须标注。
  - cost 统一给 0：词频交给语言模型，不要用原始频次压 LM（v0.9.181 的坑）。

用法：
  python3 bench/build_corpus_lexicon.py --min-freq 4 --out /tmp/corpus_lex.txt
"""
from __future__ import annotations

import argparse
import sys
from collections import Counter
from pathlib import Path

from pypinyin import Style, lazy_pinyin

EVAL_ONLY = {"lccc_eval.txt", "daily.txt", "dialogue.txt"}
SENT_END = set("。！？；…")


def is_cjk(ch: str) -> bool:
    return 0x3400 <= ord(ch) <= 0x4DBF or 0x4E00 <= ord(ch) <= 0x9FFF


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus", default="bench/corpus")
    ap.add_argument("--min-freq", type=int, default=4)
    ap.add_argument("--min-len", type=int, default=2)
    ap.add_argument("--max-len", type=int, default=4)
    ap.add_argument("--out", default="corpus_lex.txt")
    args = ap.parse_args()

    root = Path(args.corpus)
    files = [p for p in sorted(root.glob("*.txt")) if p.name not in EVAL_ONLY]
    if not files:
        print("没有可用语料", file=sys.stderr)
        return 2

    counts: Counter[str] = Counter()
    lines_seen: Counter[str] = Counter()
    total_lines = 0
    for p in files:
        for line in p.read_text(encoding="utf-8").splitlines():
            s = line.strip()
            if not s:
                continue
            total_lines += 1
            # 句子级去重，避免同一句反复出现把词频刷高
            grams = set()
            for i in range(len(s)):
                for ln in range(args.min_len, args.max_len + 1):
                    w = s[i:i + ln]
                    if len(w) != ln:
                        continue
                    if any(not is_cjk(ch) for ch in w):
                        continue
                    grams.add(w)
            for w in grams:
                counts[w] += 1
            for w in grams:
                lines_seen[w] += 1

    words = [w for w, c in counts.items() if c >= args.min_freq]
    words.sort(key=lambda w: (-counts[w], w))

    out = Path(args.out)
    written = 0
    with out.open("w", encoding="utf-8") as f:
        for w in words:
            py = lazy_pinyin(w, style=Style.NORMAL, errors="ignore")
            if len(py) != len(w) or not py:
                continue
            joined = "'".join(py)
            if not joined or not all(c.isascii() and (c.isalpha() or c == "'") for c in joined):
                continue
            f.write(f"{w}\t{joined}\t0.000000\n")
            written += 1

    print(f"语料文件 {len(files)} 个、句子 {total_lines}；"
          f"候选串 {len(counts)}，min_freq={args.min_freq} 保留 {len(words)}，"
          f"成功注音 {written} -> {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
