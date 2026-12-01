#!/usr/bin/env python3
"""换 LM 上界实验（v0.9.230）：同一批候选生成器，只改打分模型。

做法：用 libime 的 `UserLanguageModel` 在**基础模型不变**的前提下叠一层
「历史 bigram」，用本项目 clean 语料分词后训练（`--adapt`），`--adapt-weight`
控制权重。词表（UserDict）、nbest、beam 等全部不动；对照组 weight=0 与
原模型完全一致，同一次运行里跑完。

指标：
  - recall@K：更强的 LM 能不能把正确句生成进前 K（解码层面的上界）；
  - Top1：用产品重排公式（rerank_study.product_top1）在候选内选一个；
  - 配对 McNemar：与对照组逐句比较，避免被 ±0.5pp 抖动骗。

用法（需在 chroot 内跑 nbest_dump）：
  python3 bench/lm_swap_study.py --adapt /tmp/seg.txt --weights 0,0.5,1.0 \
      --corpus bench/holdout --limit 1200
"""
from __future__ import annotations

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from rerank_study import Cand, add_features, product_top1  # noqa: E402
from stats import mcnemar_exact  # noqa: E402

CHROOT = "/home/user/chroots/noble24"
DUMP_BIN = "/src/cpp/build/nbest_dump"
CHAR_LM = "/src/data/char_trigram.bin"
LM = "/usr/share/libime/zh_CN.lm"
DICT = "/usr/share/libime/sc.dict"


def load_eval(corpus: Path) -> list[tuple[str, str]]:
    rows: list[tuple[str, str]] = []
    for f in sorted(corpus.glob("*.tsv")):
        for line in f.read_text(encoding="utf-8").splitlines():
            if line.strip():
                py, txt = line.split("\t")[:2]
                rows.append((py, txt))
    return rows


def run_dump(pinyin: list[str], adapt: str, weight: float | None, nbest: int) -> str:
    """在 chroot 里跑一次 nbest_dump，返回 dump 文本。"""
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False,
                                     encoding="utf-8") as f:
        f.write("\n".join(pinyin) + "\n")
        host_in = f.name
    in_name = Path(host_in).name
    args = ["sudo", "-n", "cp", host_in, f"{CHROOT}/tmp/{in_name}"]
    subprocess.run(args, check=True)
    # chroot 里没有安装 char 模型，必须显式指到源码 data 目录，否则
    # charScore 列恒为 0，Top1 复现会假性偏低（实测 26.92% vs 32.08%）。
    cmd = (f"HOME=/home/user PINYINIME_CHAR_LM={CHAR_LM} "
           f"{DUMP_BIN} {LM} {DICT} {nbest}")
    if adapt and weight is not None:
        cmd += f" --adapt /tmp/{Path(adapt).name} --adapt-weight {weight:g}"
    cmd += f" < /tmp/{in_name}"
    r = subprocess.run(["sudo", "-n", "chroot", CHROOT, "/bin/bash", "-c", cmd],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr[-800:], file=sys.stderr)
        raise SystemExit(1)
    for line in r.stdout.splitlines()[:2000]:
        f = line.split("\t")
        if len(f) >= 11 and f[9] not in ("0", "0.0", ""):
            break
    else:
        print("charScore 全为 0：chroot 内 CharLM 未加载", file=sys.stderr)
        raise SystemExit(1)
    return r.stdout


def parse(dump: str) -> dict[str, list[Cand]]:
    rows: dict[str, list[Cand]] = {}
    for line in dump.splitlines():
        f = line.split("\t")
        if len(f) < 11:
            continue
        py, rank, score, wc, words, _costs, lm, uni_sum, uni_min, char, text = f[:11]
        c = Cand(rank=int(rank), base=float(score), word_count=int(wc),
                 words=[w for w in words.split("|") if w], lm=float(lm),
                 uni_sum=float(uni_sum), uni_min=float(uni_min),
                 char=float(char), text=text)
        add_features(c, len(text))
        rows.setdefault(py, []).append(c)
    for v in rows.values():
        v.sort(key=lambda c: c.rank)
    return rows


def metrics(rows: dict[str, list[Cand]], gold: dict[str, str]) -> dict:
    n = h10 = h45 = h100 = top1 = 0
    hits: dict[str, int] = {}
    recall_hits: dict[str, int] = {}
    for py, g in gold.items():
        cs = rows.get(py, [])
        if not cs:
            continue
        n += 1
        texts = [c.text for c in cs]
        if g in texts[:10]:
            h10 += 1
        if g in texts[:45]:
            h45 += 1
        if g in texts[:100]:
            h100 += 1
            recall_hits[py] = 1
        else:
            recall_hits[py] = 0
        pred = product_top1(cs)
        hit = 1 if pred == g else 0
        top1 += hit
        hits[py] = hit
    return {"n": n, "recall@10": h10 / n, "recall@45": h45 / n,
            "recall@100": h100 / n, "top1": top1 / n, "hits": hits,
            "recall_hits": recall_hits}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus", type=Path, default=Path("bench/holdout"))
    ap.add_argument("--adapt", default="", help="空格分词的训练语料（chroot 内可读的绝对路径）")
    ap.add_argument("--weights", default="0,0.5,1.0")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--nbest", type=int, default=100)
    ap.add_argument("--out", type=Path, default=Path("bench/results/lm_swap"))
    args = ap.parse_args()

    rows = load_eval(args.corpus)
    if args.limit > 0:
        rows = rows[: args.limit]
    gold = dict(rows)
    pinyin = [py for py, _ in rows]

    if args.adapt:
        subprocess.run(["sudo", "-n", "cp", args.adapt,
                        f"{CHROOT}/tmp/{Path(args.adapt).name}"], check=True)

    base = None
    print(f"{'weight':>8}{'recall@10':>11}{'recall@45':>11}{'recall@100':>12}"
          f"{'Top1':>9}{'ΔTop1':>9}{'p':>10}")
    # "none" = 完全不传 --adapt，作为原始模型对照组。显式 --adapt-weight 0
    # 仍会改变 libime 的未知词/索引路径，dump 与原始 LM 不一致，不能当对照。
    for w in [None if x.strip() == "none" else float(x)
              for x in args.weights.split(",") if x.strip()]:
        label = "none" if w is None else f"{w:g}"
        # dump 缓存：同一 out 目录下重复跑只补新权重，对照组不必重算。
        cache = args.out / "dumps" / f"{label}.txt"
        if cache.exists():
            dump = cache.read_text(encoding="utf-8")
            print(f"[cache] {cache}", file=sys.stderr)
        else:
            dump = run_dump(pinyin, args.adapt, w, args.nbest)
            cache.parent.mkdir(parents=True, exist_ok=True)
            cache.write_text(dump, encoding="utf-8")
        m = metrics(parse(dump), gold)
        p_recall = 1.0
        if base is None:
            base = m
            delta = p = 0.0
        else:
            d = m["top1"] - base["top1"]
            b = c = 0
            for py in gold:
                a_hit, b_hit = base["hits"].get(py, 0), m["hits"].get(py, 0)
                if not a_hit and b_hit:
                    b += 1
                elif a_hit and not b_hit:
                    c += 1
            p = mcnemar_exact(b, c)
            delta = d
            # 召回也做配对检验：只涨召回不涨 Top1 的"上界"不能算收益。
            rb = rc = 0
            for py in gold:
                ar, br = base["recall_hits"].get(py, 0), m["recall_hits"].get(py, 0)
                if not ar and br:
                    rb += 1
                elif ar and not br:
                    rc += 1
            p_recall = mcnemar_exact(rb, rc)
        print(f"{label:>8}{m['recall@10']:>10.2%}{m['recall@45']:>10.2%}"
              f"{m['recall@100']:>11.2%}{m['top1']:>8.2%}"
              f"{delta * 100:>+8.2f}pp{p:>10.3f}"
              f"   (recall p={p_recall if base is not m else 0:.3f})")
        if args.out:
            args.out.mkdir(parents=True, exist_ok=True)
            (args.out / f"summary_w{label}.txt").write_text(
                f"weight={label} n={m['n']} recall@10={m['recall@10']:.4f} "
                f"recall@45={m['recall@45']:.4f} recall@100={m['recall@100']:.4f} "
                f"top1={m['top1']:.4f}\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
