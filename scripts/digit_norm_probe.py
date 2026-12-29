#!/usr/bin/env python3
"""digit_norm_probe.py — 数字形态规整的离线对照原型（v0.9.758）

目的：验证「把输入里的半角阿拉伯数字改写成中文数字拼音后重新解码」能否救回
      v0.9.757 对照实验里 5/5 全错的阿拉伯数字句。**不接线、不改产品行为**，
      只产出对照数据供决策。

用法：
    python3 -S scripts/digit_norm_probe.py <批文件> [--cli PATH]
输出：
    每行「原文 -> 规整后 -> 原始解码 | 规整解码 | 是否与中文版一致」
"""
import re
import subprocess
import sys

D = {"0": "ling", "1": "yi", "2": "er", "3": "san", "4": "si", "5": "wu",
     "6": "liu", "7": "qi", "8": "ba", "9": "jiu"}
UNIT = {"十": "shi", "百": "bai", "千": "qian"}


def int_to_pinyin(n: int) -> list[str]:
    """整数 → 中文数字拼音音节序列（覆盖 0-9999，够本实验用）。"""
    if n == 0:
        return [D["0"]]
    if n == 2:
        # 量词前口语读「两」：2 个/2 套/2 张/2 天（v0.9.758 实测：写 er 会出「而逃」）
        return ["liang"]
    out: list[str] = []
    s = str(n)
    for i, ch in enumerate(s):
        d = int(ch)
        pos = len(s) - i  # 位数：4=千 3=百 2=十 1=个
        if d == 0:
            continue
        if pos == 1:
            out.append(D[ch])
        elif pos == 2:
            if d != 1:
                out.append(D[ch])
            out.append(UNIT["十"])
        elif pos == 3:
            out.append(D[ch])
            out.append(UNIT["百"])
        else:
            out.append(D[ch])
            out.append(UNIT["千"])
    return out


def normalize(line: str) -> str:
    """把行内的半角整数替换成中文数字拼音（保留其他 token 原样）。"""
    parts = line.split()
    out: list[str] = []
    for tok in parts:
        if re.fullmatch(r"\d+", tok):
            out.extend(int_to_pinyin(int(tok)))
        else:
            out.append(tok)
    return " ".join(out)


def run(cli: str, path: str) -> list[str]:
    r = subprocess.run([cli, "--batch", path, "--top1", "--quiet"],
                       capture_output=True, text=True)
    return [l for l in r.stdout.splitlines() if l.strip()]


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    src = sys.argv[1]
    cli = "/tmp/pinyin_ime_cli.sh"
    if "--cli" in sys.argv:
        cli = sys.argv[sys.argv.index("--cli") + 1]
    lines = [l.rstrip("\n") for l in open(src, encoding="utf-8") if l.strip()]
    norm = [normalize(l) for l in lines]
    with open("/tmp/_digit_norm.txt", "w", encoding="utf-8") as f:
        f.write("\n".join(norm) + "\n")
    raw_out = run(cli, src)
    norm_out = run(cli, "/tmp/_digit_norm.txt")
    changed = sum(1 for a, b in zip(lines, norm) if a != b)
    print(f"DIGIT NORM | 输入 {len(lines)} 行 | 含数字被改写 {changed} 行 | cli {cli}")
    for i, (a, b) in enumerate(zip(lines, norm), 1):
        ro = raw_out[i - 1] if i - 1 < len(raw_out) else "<空>"
        no = norm_out[i - 1] if i - 1 < len(norm_out) else "<空>"
        mark = "同" if a == b else "改"
        print(f"{i:3d} [{mark}] {a}\n      → {b}\n      原始: {ro}\n      规整: {no}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
