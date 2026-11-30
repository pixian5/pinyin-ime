#!/usr/bin/env python3
"""前缀一致性实验：上一键首选能不能当提交时的锚点（v0.9.226）。

流程：
  1) 把 holdout 的连续拼音切成音节，去掉最后一个音节得到"前缀拼音"；
  2) 用 nbest_dump 对前缀解码，取 rank0 文本作为 prefixTop；
  3) 对完整候选打分：base + 0.25*char + 0.4*single + β*agree，
     agree = 候选是否以 prefixTop 开头（允许差 1 字）；
  4) train 600 搜 β，val 600 复核，再用 compare_runs 的统计口径判定。

用法（在仓库根、能调用 cpp/build/nbest_dump 的环境）：
  python3 bench/prefix_study.py --dump-bin cpp/build/nbest_dump \
      --lm /usr/share/libime/zh_CN.lm --dict /usr/share/libime/sc.dict
"""
from __future__ import annotations

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from rerank_study import add_features, load_dump, load_gold, product_top1  # noqa: E402
from stats import mcnemar_exact, paired_bootstrap_ci, verdict  # noqa: E402

# 常见音节集合：用穷举生成不现实，这里用"最长匹配 + 许可表"的近似做法。
# 许可表来自拼音方案的全部合法音节（无声调），足够切分连续拼音。
INITIALS = ["zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l",
            "g", "k", "h", "j", "q", "x", "r", "z", "c", "s", "y", "w", ""]
FINALS = ["iang", "iong", "uang", "ueng", "ang", "eng", "ing", "ong", "ian",
          "iao", "uai", "uan", "van", "üan", "ai", "ei", "ui", "ao", "ou",
          "iu", "ie", "üe", "ve", "er", "an", "en", "in", "un", "vn", "ia",
          "ua", "uo", "ai", "a", "o", "e", "i", "u", "v"]


def syllables() -> set[str]:
    s = set()
    for ini in INITIALS:
        for fin in FINALS:
            cand = ini + fin
            if not cand:
                continue
            # 粗过滤：j/q/x 后不接 u 开头的合口呼（写成 v 的除外）
            s.add(cand.replace("ü", "v"))
    return s


SYL = syllables()


def split_pinyin(py: str) -> list[str] | None:
    """最长匹配切音节；失败返回 None。"""
    out: list[str] = []
    i = 0
    while i < len(py):
        for ln in range(6, 0, -1):
            chunk = py[i:i + ln]
            if chunk in SYL:
                out.append(chunk)
                i += ln
                break
        else:
            return None
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump-bin", default="cpp/build/nbest_dump")
    ap.add_argument("--lm", default="/usr/share/libime/zh_CN.lm")
    ap.add_argument("--dict", default="/usr/share/libime/sc.dict")
    ap.add_argument("--dump", default="bench/results/nbest224.tsv")
    ap.add_argument("--corpus", default=None,
                    help="评测集目录（v0.9.229 统一入口；与 --holdout 同义）")
    ap.add_argument("--holdout", default="bench/holdout", help="(兼容) 同 --corpus")
    ap.add_argument("--limit", type=int, default=0, help="只用前 N 句（0=全量）")
    args = ap.parse_args()

    gold = load_gold(Path(args.corpus or args.holdout))
    rows = load_dump(Path(args.dump))
    keys = [k for k in gold if k in rows]
    if args.limit > 0:
        keys = keys[: args.limit]

    prefix_lines: list[str] = []
    kept: list[str] = []
    pref_of: dict[str, str] = {}
    for k in keys:
        syl = split_pinyin(k)
        if not syl or len(syl) < 2:
            continue
        pref = "".join(syl[:-1])
        prefix_lines.append(pref)
        pref_of[k] = pref
        kept.append(k)
    print(f"可切分 {len(kept)}/{len(keys)} 句")

    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as f:
        f.write("\n".join(prefix_lines) + "\n")
        inp = f.name
    out = subprocess.run([args.dump_bin, args.lm, args.dict, "1"],
                         stdin=open(inp, encoding="utf-8"),
                         capture_output=True, text=True)
    if out.returncode != 0:
        print("前缀解码失败：", out.stderr[-500:], file=sys.stderr)
        return 2

    prefix_top: dict[str, str] = {}
    for line in out.stdout.splitlines():
        f = line.split("\t")
        if len(f) >= 11 and f[1] == "0":
            prefix_top[f[0]] = f[10]

    for k in kept:
        for c in rows[k]:
            add_features(c, len(k))

    def agree(cand_text: str, pt: str) -> float:
        if not pt:
            return 0.0
        if cand_text.startswith(pt):
            return 1.0
        # 允许末尾一字之差（前缀解码本身可能少/多一个字）
        if len(pt) >= 2 and cand_text.startswith(pt[:-1]):
            return 0.5
        return 0.0

    def score(k: str, beta: float) -> str:
        cs = rows[k]
        pt = prefix_top.get(pref_of[k], "")
        vals = []
        for c in cs:
            v = c.base + 0.25 * c.char + 0.4 * c.feats["single"] + beta * agree(c.text, pt)
            vals.append(v)
        if cs and len(cs[0].text) >= 18:
            bt = max(c.base for c in cs)
            vals = [v - (1.0 if c.base < bt - 1.0 else 0) for v, c in zip(vals, cs)]
        i = max(range(len(cs)), key=lambda j: (vals[j], -cs[j].rank))
        return cs[i].text

    def acc(ks, beta):
        return sum(1 for k in ks if score(k, beta) == gold[k]) / len(ks)

    tr, va = kept[0::2], kept[1::2]
    print(f"β=0：train {acc(tr, 0):.2%} val {acc(va, 0):.2%} all {acc(kept, 0):.2%}")
    best = None
    for b in [x / 10 for x in range(0, 21)]:
        a = acc(tr, b)
        if best is None or a > best[1]:
            best = (b, a)
    beta, tr_acc = best
    va_acc = acc(va, beta)
    all_acc = acc(kept, beta)
    print(f"最优 β={beta}：train {tr_acc:.2%} val {va_acc:.2%} all {all_acc:.2%}")

    ha = [1 if score(k, 0) == gold[k] else 0 for k in kept]
    hb = [1 if score(k, beta) == gold[k] else 0 for k in kept]
    n10 = sum(1 for x, y in zip(ha, hb) if x == 0 and y == 1)
    n01 = sum(1 for x, y in zip(ha, hb) if x == 1 and y == 0)
    d, lo, hi = paired_bootstrap_ci(ha, hb, iters=5000)
    p = mcnemar_exact(n10, n01)
    print(f"配对：A错B对 {n10}，A对B错 {n01}，Δ {d*100:+.2f}pp，"
          f"95% CI [{lo*100:+.2f}, {hi*100:+.2f}]pp，p={p:.4f}")
    print("结论：" + verdict(n10, n01, d, lo, hi, p=p))

    # 前缀首选本身有多准：等于 gold 前缀的比例
    hit = sum(1 for k in kept if prefix_top.get(pref_of[k]) and gold[k].startswith(prefix_top[pref_of[k]]))
    print(f"前缀首选是 gold 前缀的比例：{hit}/{len(kept)} = {hit/len(kept):.2%}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
