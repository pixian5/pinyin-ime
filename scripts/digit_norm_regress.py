#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""digit_norm_regress.py —— 数字规整的全表回归（v0.9.761）

对 `scripts/path_consistency_test.sh` 里的**全部期望句**跑两条路径：
  原始拼音  → top1
  规整拼音  → top1   （把半角整数改写成中文数字拼音）
然后统计：
  rescue  原始错、规整对  → 规整真正救回的
  damage  原始对、规整错  → 规整会打坏的
  neutral 两边结果一样

**只读、不接线、不改产品行为**：用来判断「数字规整」值不值得上产品、
以及上产品时必须先解决哪些误伤。默认只跑含数字的期望句（其余规整后与原始
完全相同，白跑）。

用法：
  python3 -S scripts/digit_norm_regress.py            # 摘要
  python3 -S scripts/digit_norm_regress.py --all      # 连不含数字的也跑（很慢）
  python3 -S scripts/digit_norm_regress.py --list     # 打印 rescue/damage 明细
  python3 -S scripts/digit_norm_regress.py --cli PATH
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
TSV_SRC = REPO / "scripts" / "path_consistency_test.sh"

D = {"0": "ling", "1": "yi", "2": "er", "3": "san", "4": "si", "5": "wu",
     "6": "liu", "7": "qi", "8": "ba", "9": "jiu"}
U = {"shi": "shi", "bai": "bai", "qian": "qian"}


def int_to_pinyin(n: int) -> list[str]:
    """整数 → 中文数字拼音。（2 在量词前读「两」，v0.9.758 实测：写 er 会出「而逃」）"""
    if n == 0:
        return [D["0"]]
    if n == 2:
        return ["liang"]
    out: list[str] = []
    s = str(n)
    for i, ch in enumerate(s):
        d = int(ch)
        pos = len(s) - i
        if d == 0:
            continue
        if pos == 1:
            out.append(D[ch])
        elif pos == 2:
            if d != 1:
                out.append(D[ch])
            out.append("shi")
        elif pos == 3:
            out += [D[ch], "bai"]
        else:
            out += [D[ch], "qian"]
    return out


# 量词 / 单位音节：只有「数字 + 这些词」的口语场景才值得规整。
# 纯数字（日期 2026 12 26、时刻 12 25、号码）必须原样保留 —— v0.9.761 全表回归发现
# 激进规整会打坏 43 条，几乎全是纯数字行。
MEASURE = {
    "ge", "tao", "zhang", "pian", "tian", "kuai", "yuan", "ren", "fen", "ci",
    "xiao shi", "zhou", "yue", "nian", "ceng", "zhong", "tai", "jian", "ben",
    "zhi", "tiao", "gong jin", "gong li", "mi", "ping fang", "hao", "dian",
}


def normalize_conservative(line: str) -> str:
    """保守规整：只把「数字 + 量词/单位」里的数字换成中文数字拼音；其余原样。"""
    toks = line.split()
    out: list[str] = []
    i = 0
    while i < len(toks):
        t = toks[i]
        if re.fullmatch(r"\d+", t) and i + 1 < len(toks):
            nxt = toks[i + 1]
            if nxt in MEASURE:
                out.extend(int_to_pinyin(int(t)))
                i += 1
                continue
        out.append(t)
        i += 1
    return " ".join(out)


def normalize(line: str) -> str:
    parts = line.split()
    out: list[str] = []
    for tok in parts:
        if re.fullmatch(r"\d+", tok):
            out.extend(int_to_pinyin(int(tok)))
        else:
            out.append(tok)
    return " ".join(out)


def load_expect() -> list[tuple[str, str]]:
    """从 path_consistency_test.sh 的 expect heredoc 读 (拼音, 期望)。"""
    text = TSV_SRC.read_text(encoding="utf-8")
    m = re.search(r"<<'?\"?TSV\"?'?\n(.*?)\nTSV\n", text, re.S)
    if not m:
        raise SystemExit("找不到 expect TSV heredoc")
    rows: list[tuple[str, str]] = []
    for line in m.group(1).splitlines():
        if "\t" in line:
            pin, exp = line.split("\t", 1)
            rows.append((pin.strip(), exp.strip()))
    return rows


def run_batch(cli: str, lines: list[str]) -> list[str]:
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
        path = f.name
    r = subprocess.run([cli, "--batch", path, "--top1", "--quiet"],
                       capture_output=True)
    # CLI 输出可能夹非 UTF-8 字节（历史上遇到过 0xef 之类），按替换模式解码，避免整批失败
    out = r.stdout.decode("utf-8", errors="replace")
    return [l for l in out.splitlines() if l.strip()]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="数字规整全表回归（只读）")
    ap.add_argument("--cli", default="/tmp/pinyin_ime_cli.sh")
    ap.add_argument("--all", action="store_true", help="连不含数字的行也跑")
    ap.add_argument("--list", action="store_true", help="打印 rescue/damage 明细")
    ap.add_argument("--limit", type=int, default=0, help="只跑前 N 条（调试用）")
    ap.add_argument("--mode", choices=["aggressive", "conservative"], default="aggressive",
                    help="aggressive=所有整数都规整（v0.9.758 原型口径）；conservative=只规整「数字+量词」")
    args = ap.parse_args(argv)

    rows = load_expect()
    if args.limit:
        rows = rows[: args.limit]
    picked = [(p, e) for p, e in rows if args.all or re.search(r"(?<![a-z])\d+", p)]
    if not args.all:
        print(f"DIGIT REGRESS | 期望表 {len(rows)} 条，含数字 {len(picked)} 条 | mode={args.mode}")
    else:
        print(f"DIGIT REGRESS | 期望表 {len(rows)} 条（全跑）")

    raw_out = run_batch(args.cli, [p for p, _ in picked])
    norm_fn = normalize if args.mode == "aggressive" else normalize_conservative
    norm_lines = [norm_fn(p) for p, _ in picked]
    norm_out = run_batch(args.cli, norm_lines)

    rescue: list[tuple[str, str, str, str]] = []
    damage: list[tuple[str, str, str, str]] = []
    neutral = 0
    mismatch = 0
    for i, (pin, exp) in enumerate(picked):
        raw = raw_out[i] if i < len(raw_out) else ""
        nrm = norm_out[i] if i < len(norm_out) else ""
        raw_ok = (raw == exp)
        nrm_ok = (nrm == exp)
        if raw_ok and nrm_ok:
            neutral += 1
        elif raw_ok and not nrm_ok:
            damage.append((pin, exp, raw, nrm))
        elif nrm_ok and not raw_ok:
            rescue.append((pin, exp, raw, nrm))
        else:
            # 两条路径都错、或都对但形态不同（规整把半角数字换成汉字，与半数字形态的期望不相等）
            mismatch += 1

    print(f"DIGIT REGRESS | RESCUE {len(rescue)} | DAMAGE {len(damage)} | NEUTRAL {neutral} | MISMATCH {mismatch}")
    if args.list:
        for tag, items in (("RESCUE", rescue), ("DAMAGE", damage)):
            for pin, exp, raw, nrm in items:
                print(f"  [{tag}] {pin}\n         期望 {exp}\n         原始 {raw}\n         规整 {nrm}")
    if mismatch and not damage:
        print("DIGIT REGRESS | 注意：MISMATCH 多为「两路径都对但数字形态不同」——"
              "期望表里已固化的行是半角形态，规整后变汉字形态，与期望字面不等。\n"
              "                  这说明接线前必须先定「期望形态口径」，否则白名单会与规整互相打架。")
    if damage:
        print("DIGIT REGRESS | 存在误伤 → 规整不能直接接输入侧（须走解码层双路径取分高者）")
    else:
        print("DIGIT REGRESS | 无误伤 → 可评估接线")
    return 0


if __name__ == "__main__":
    sys.exit(main())
