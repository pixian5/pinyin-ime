#!/usr/bin/env python3
"""按最长匹配给训练语料分词，供 libime 的历史 bigram 使用（v0.9.230）。

为什么要分词：`UserLanguageModel::history().add(vector<string>)` 需要词序列；
我们又不能联网下载分词器，所以用「本项目自己挖出来的词表 + 单字兜底」做
最长匹配。它不追求语言学正确，只要能给 bigram 提供稳定的词边界即可。

用法：
  python3 bench/segment_corpus.py --corpus /tmp/clean/corpus \
      --lexicon /tmp/clean/lex.txt --out /tmp/clean/seg.txt
"""
from __future__ import annotations

import argparse
from pathlib import Path

EVAL_ONLY = {"lccc_eval.txt", "daily.txt", "dialogue.txt"}
MAX_WORD = 4


def load_lexicon(path: Path) -> set[str]:
    words = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        f = line.split("\t")
        if f and f[0]:
            words.add(f[0])
    return words


def segment(text: str, lexicon: set[str]) -> list[str]:
    """向前最长匹配；找不到词就单字成词。"""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        for w in range(min(MAX_WORD, n - i), 0, -1):
            cand = text[i : i + w]
            if w == 1 or cand in lexicon:
                out.append(cand)
                i += w
                break
        else:  # pragma: no cover - w==1 永远命中
            out.append(text[i])
            i += 1
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus", default="bench/corpus")
    ap.add_argument("--lexicon", required=True)
    ap.add_argument("--out", default="/tmp/seg.txt")
    args = ap.parse_args()

    lexicon = load_lexicon(Path(args.lexicon))
    lines: list[str] = []
    for p in sorted(Path(args.corpus).glob("*.txt")):
        if p.name in EVAL_ONLY:
            continue
        for raw in p.read_text(encoding="utf-8").splitlines():
            s = raw.strip()
            if not s:
                continue
            words = segment(s, lexicon)
            if len(words) > 1:
                lines.append(" ".join(words))
    Path(args.out).write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"分词完成：{len(lines)} 句，词表 {len(lexicon)} → {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
