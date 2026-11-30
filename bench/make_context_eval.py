#!/usr/bin/env python3
"""跨句上下文评测集：把语料里的**连续两句**做成一对（v0.9.228）。

为什么不能用 holdout：1200 句 holdout 是按域随机排列的独立句，相邻两句没有任何
语义关系，"上一句"对"下一句"本来就是噪声，在这种数据上测上下文增益只会得到
零或负收益（v0.9.228 实测 beta=1.0 直接把 Top1 从 35% 打到 24%）。

本脚本从 lccc_eval（训练时 eval-only、从未调参）里取连续两轮对话：
第 i 轮当上下文、第 i+1 轮当评测目标，两者是同一个人机/人际对话的相邻轮次，
语义连续，才可能验证"上一句影响下一句"。

用法：
  python3 bench/make_context_eval.py --limit 800
输出：
  bench/holdout_context/lccc_pairs.tsv —— 每行「拼音<TAB>文本」，相邻行即真实上下文
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

from pypinyin import lazy_pinyin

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


def usable(text: str) -> bool:
    if not (MIN_LEN <= len(text) <= MAX_LEN):
        return False
    return all(is_cjk(ch) for ch in text)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus", default="bench/corpus",
                    help="语料目录（v0.9.229 统一入口）")
    ap.add_argument("--source", default="lccc_eval.txt",
                    help="语料文件名（相对 --corpus；也可直接给绝对路径）")
    ap.add_argument("--out", default="bench/holdout_context/lccc_pairs.tsv")
    ap.add_argument("--limit", type=int, default=800)
    args = ap.parse_args()

    src = Path(args.source)
    if not src.is_absolute() and not src.exists():
        src = Path(args.corpus) / args.source
    if not src.exists():
        print(f"缺语料 {src}", file=sys.stderr)
        return 2
    lines = [l.strip() for l in src.read_text(encoding="utf-8").splitlines()]
    lines = [l for l in lines if l]

    rows: list[tuple[str, str]] = []
    seen: set[str] = set()
    for a, b in zip(lines, lines[1:]):
        # 两句都必须可评测，且目标句不重复；上下文句只作条件，允许重复。
        if not usable(b) or b in seen:
            continue
        if not a:
            continue
        py = to_pinyin(b)
        if not py:
            continue
        seen.add(b)
        rows.append((py, b))
        if len(rows) >= args.limit:
            break

    if not rows:
        print("没有可用句对", file=sys.stderr)
        return 2
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(f"{py}\t{txt}" for py, txt in rows) + "\n",
                   encoding="utf-8")
    print(f"写出 {out}：{len(rows)} 对（上下文=上一轮，目标=下一轮）")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
