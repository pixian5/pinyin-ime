#!/usr/bin/env python3
"""词表 cost 扫描：召回涨了但重排吃不到（v0.9.227 实验脚本）。

背景：v0.9.226 把 18333 条语料词表以 cost=0 塞进 UserDict，recall@100 从
56.42% 掉到 44.92%。怀疑是 cost=0 让这批词"过便宜"、把解码挤向短词切分。
本脚本固定词表、只扫 cost（libime 文本词典第三列，越小越优先），看：
  1) recall@K 能不能超过不加载词表的 56.42%；
  2) 产品重排（rerank_study.product_top1）后的 Top1 是否跟着涨。

结论（v0.9.227）：cost=1.0 时 recall@100 到 59.17%（+2.75pp），但重排 Top1
32.00% vs 32.08%（p=1.0）——多出来的候选没有被选中，词表路线到此为止。
根因不是 cost 没调对，而是重排缺"识别正确切分"的信号，加词只会让候选更杂。

用法（需在 chroot 内跑 nbest_dump）：
  python3 bench/lex_cost_study.py --lexicon /tmp/corpus_lex.txt \
      --pinyin bench/results/all_pinyin224.txt --costs 0.5,1,3,6,10
"""
from __future__ import annotations

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

CHROOT = "/home/user/chroots/noble24"
DUMP_BIN = "/src/cpp/build/nbest_dump"


def write_cost_variant(src: list[str], cost: float) -> str:
    """把词表第三列统一改成 cost，返回文本内容。"""
    out = []
    for line in src:
        f = line.split("\t")
        if len(f) < 3:
            continue
        out.append(f"{f[0]}\t{f[1]}\t{cost:.6f}")
    return "\n".join(out) + "\n"


def run_dump(lex_text: str, pinyin_path: Path, nbest: int) -> list[list[str]]:
    """在 chroot 里跑 nbest_dump，返回逐行切分后的字段。"""
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as tf:
        tf.write(lex_text)
        host_lex = tf.name
    inner_lex = Path(host_lex).name
    subprocess.run(["sudo", "-n", "cp", host_lex, f"{CHROOT}/tmp/{inner_lex}"], check=True)
    r = subprocess.run(
        ["sudo", "-n", "chroot", CHROOT, "/bin/bash", "-c",
         f"HOME=/home/user {DUMP_BIN} /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict "
         f"{nbest} /tmp/{inner_lex} < /tmp/allp.txt"],
        capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr[-800:], file=sys.stderr)
        raise SystemExit(1)
    return [line.split("\t") for line in r.stdout.splitlines() if line.count("\t") >= 10]


def split_sentences(fields: list[list[str]]) -> list[list[list[str]]]:
    """按 rank 归零切句；nbest_dump 的 rank 从 0 开始。"""
    groups: list[list[list[str]]] = []
    cur: list[list[str]] = []
    for f in fields:
        if int(f[1]) == 0 and cur:
            groups.append(cur)
            cur = []
        cur.append(f)
    if cur:
        groups.append(cur)
    return groups


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--lexicon", type=Path, default=None,
                    help="词表文件；不给则用 --corpus 现场挖词（v0.9.229）")
    ap.add_argument("--corpus", type=Path, default=None,
                    help="评测集目录（统一入口；与 --holdout 同义）")
    ap.add_argument("--lexicon-corpus", type=Path, default=Path("bench/corpus"),
                    help="挖词用的训练语料目录（与评测集分开，避免泄漏）")
    ap.add_argument("--pinyin", type=Path, default=Path("bench/results/all_pinyin224.txt"))
    ap.add_argument("--holdout", type=Path, default=Path("bench/holdout"),
                    help="(兼容) 同 --corpus")
    ap.add_argument("--limit", type=int, default=0, help="只用前 N 句（0=全量）")
    ap.add_argument("--costs", default="0.5,1,3,6,10")
    ap.add_argument("--nbest", type=int, default=100)
    ap.add_argument("--out", type=Path, default=Path("bench/results/nbest100_lexc1_cost1.tsv"),
                    help="最佳 cost 的 dump 另存，供 dump_hits.py 回放")
    ap.add_argument("--save-cost", type=float, default=1.0)
    args = ap.parse_args()

    holdout = args.corpus or args.holdout
    if args.lexicon is None:
        # v0.9.229：不传词表就现场从语料挖词，换语料只要改 --lexicon-corpus。
        import subprocess as _sp
        tmp_lex = Path("/tmp/lex_cost_study_lex.txt")
        _sp.run([sys.executable, str(Path(__file__).resolve().parent /
                                     "build_corpus_lexicon.py"),
                 "--corpus", str(args.lexicon_corpus), "--out", str(tmp_lex)],
                check=True)
        args.lexicon = tmp_lex
    src = args.lexicon.read_text(encoding="utf-8").splitlines()
    hold: list[str] = []
    hold_py: list[str] = []
    for f in sorted(holdout.glob("*.tsv")):
        for line in f.read_text(encoding="utf-8").splitlines():
            if line.strip():
                parts = line.split("\t")
                hold_py.append(parts[0])
                hold.append(parts[1])
    # nbest_dump 从 stdin 读拼音，chroot 里固定用 /tmp/allp.txt
    if args.limit > 0:
        # v0.9.229：限制句数时，dump 的输入也要同步截断，且顺序必须与 hold 一致。
        hold = hold[: args.limit]
        hold_py = hold_py[: args.limit]
        args.pinyin = Path("/tmp/lex_cost_pinyin.txt")
        args.pinyin.write_text("\n".join(hold_py) + "\n", encoding="utf-8")
    subprocess.run(["sudo", "-n", "cp", str(args.pinyin), f"{CHROOT}/tmp/allp.txt"], check=True)

    for cost in [float(x) for x in args.costs.split(",") if x.strip()]:
        fields = run_dump(write_cost_variant(src, cost), args.pinyin, args.nbest)
        groups = split_sentences(fields)
        if len(groups) != len(hold):
            print(f"❌ 句数不一致：{len(groups)} vs {len(hold)}", file=sys.stderr)
            return 2
        rec = {10: 0, 45: 0, 100: 0}
        top1 = 0
        for gs, gold in zip(groups, hold):
            gs = sorted(gs, key=lambda f: int(f[1]))
            texts = [f[10] for f in gs]
            for k in rec:
                if gold in texts[:k]:
                    rec[k] += 1
            if texts and texts[0] == gold:
                top1 += 1
        n = len(hold)
        print(f"cost={cost:<5} recall@10 {rec[10] / n:.2%} @45 {rec[45] / n:.2%} "
              f"@100 {rec[100] / n:.2%} rank0 {top1 / n:.2%}", flush=True)
        if abs(cost - args.save_cost) < 1e-9:
            text = write_cost_variant(src, cost)
            inner = "lexsave.txt"
            with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as tf:
                tf.write(text)
                tmp = tf.name
            subprocess.run(["sudo", "-n", "cp", tmp, f"{CHROOT}/tmp/{inner}"], check=True)
            subprocess.run(
                ["sudo", "-n", "chroot", CHROOT, "/bin/bash", "-c",
                 f"HOME=/home/user {DUMP_BIN} /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict "
                 f"{args.nbest} /tmp/{inner} < /tmp/allp.txt > /tmp/lexsave.tsv 2>/dev/null"],
                check=True)
            subprocess.run(["sudo", "-n", "cp", f"{CHROOT}/tmp/lexsave.tsv", str(args.out)], check=True)
            print(f"   最佳 cost 的 dump 已存 {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
