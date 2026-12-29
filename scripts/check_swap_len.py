#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""规则表等字节自查：扫描 cpp/pinyin_ime_cli.cpp 里 swap_all / replace_first_v708 的字面量对，
校验「错形」与「正确形」的 **UTF-8 字节数**相等（与 `replace_first_v708` 的判等口径一致）。

v0.9.758 修正：早期版本比对的是**字符数**，与 `replace_first_v708` 实际按 `std::string::size()`
（字节数）判等不一致，导致「字符数相等但字节数不等」的规则被漏检 —— 典型如一边写半角数字
「换5个水龙头」、另一边写「换五个水龙头」，两者都是 5 个字，但字节数 13 vs 15，规则静默失效。

已知基线：v0.9.749 首次扫描出 14 条历史遗留「不等长」规则（v739–v746 期间写入），均从未生效；
v0.9.750 已全部删除（删除前后三口径全表与单测逐项一致，确认零行为变化），基线降为 **0**——
此后任何字数不等的规则都会立刻判红。

背景：`replace_first_v708` 是等字节替换，字数不等的规则会被静默丢弃（w.size()!=r.size() 直接 return），
编译不报错、单测也不报错，只有跑期望表时才表现为「改了跟没改一样」。v0.9.749 靠临时 python assert
拦下过一条臆造变体（11 vs 12 字），本脚本把这条护栏固化下来。

只做静态扫描，不执行任何解码；解析不了的行跳过并计数，不影响退出码（避免误报把门禁搞红）。
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

# 只要名字里带 swap_all / replace_first_v708 的调用形态：swap_all({"a","b"}, "c");
CALL = re.compile(r'(?:swap_all|replace_first_v708)\s*\(\s*(\{[^}]*\}|"[^"]*")\s*,\s*"([^"]*)"\s*\)')
STR = re.compile(r'"([^"]*)"')


def u8len(s: str) -> int:
    """UTF-8 字节长度（与 std::string::size() 口径一致）。"""
    return len(s.encode("utf-8"))


def scan(path: Path) -> tuple[list[tuple[int, str, str, int, int]], int]:
    bad: list[tuple[int, str, str, int, int]] = []
    naive = 0
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if "swap_all(" not in line and "replace_first_v708(" not in line:
            continue
        m = CALL.search(line)
        if not m:
            # 跨行写法 / 变量入参：跳过
            naive += 1
            continue
        wrong_block, right = m.group(1), m.group(2)
        wrongs = STR.findall(wrong_block) if wrong_block.startswith("{") else [wrong_block.strip('"')]
        if not wrongs:
            naive += 1
            continue
        for w in wrongs:
            # 按字节数判等（v0.9.758 起：与 replace_first_v708 同口径）
            if u8len(w) != u8len(right):
                bad.append((lineno, w, right, u8len(w), u8len(right)))
    return bad, naive


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="规则表等字节自查（UTF-8 字节数相等，只读）")
    ap.add_argument("--repo", default=str(REPO), help="仓库根（自测用）")
    ap.add_argument("--warn-only", action="store_true", help="发现不等长也只报不判（exit 0）")
    ap.add_argument("--max", type=int, default=0,
                    help="允许的不等长条数上限（v0.9.750 已清理全部历史死规则，基线为 0）")
    args = ap.parse_args(argv)
    src = Path(args.repo) / "cpp" / "pinyin_ime_cli.cpp"
    if not src.exists():
        print(f"SWAP LEN | 源文件不存在：{src}", file=sys.stderr)
        return 2
    bad, naive = scan(src)
    print(f"SWAP LEN | 扫描 {src.name} | 不等长 {len(bad)} 条 | 跳过未解析 {naive} 行")
    for lineno, w, r, lw, lr in bad[:20]:
        print(f"  !! L{lineno} 错形「{w}」{lw} 字节 / {len(w)} 字 vs 正确形「{r}」{lr} 字节 / {len(r)} 字")
    if bad:
        print("SWAP LEN | 存在字节数不等的规则（会被 replace_first_v708 静默丢弃）", file=sys.stderr)
        if args.warn_only:
            return 0
        if len(bad) > args.max:
            print(f"SWAP LEN | 超过基线 {args.max} 条 → 判失败（新增了不受保护的规则）", file=sys.stderr)
            return 1
        print(f"SWAP LEN | 未超基线 {args.max} 条 → 通过（历史死规则待逐条收录探针后清理）")
        return 0
    print("SWAP LEN | OK（全部等字节）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
