#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_expect_semantics.py —— 期望句「语义假阳性」告警（warn-only，v0.9.762）

背景：期望表只校验「三口径是否一致」。如果三口径**一致地错**（例如 v0.9.760 的
`张百分之十`（应「涨」）、`五点而是能到`（应「五点二十」）、v0.9.762 的 `记号能安排外景`
（应「几号」）），位置对比永远抓不到，只能人工读语义。

本检查做三件可机械化的事，只告警不判红（退出码恒 0，除非 --strict）：

1. **繁体字**：简体输入法输出繁体必是错（如「六十六會流」的「會」）。
2. **拉丁字母 / 全角符号混入期望**：中文期望句里出现 a-z、Ａ-Ｚ 之外的非预期字符。
3. **已知同音错配黑名单**：把历史上人工发现的「一致但错」的词对固化成表，命中即告警。
   黑名单条目格式：(错误片段, 正确片段, 说明)。

用法：
  python3 -S scripts/check_expect_semantics.py            # 告警，退出码 0
  python3 -S scripts/check_expect_semantics.py --strict   # 有告警即退出码 1（用于阶段性收紧）
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
TSV_SRC = REPO / "scripts" / "path_consistency_test.sh"

# 常见繁体字（Big5 高频字）；命中说明期望句写了繁体，简体输入法不可能输出它
TRAD = set("會個來時說為對學國實們過還開關電點號樓單門車後發經現動麼樣臺灣體聲義務認識")

# 已知「三口径一致但语义错」的黑名单：(错片段, 正片段, 出处)
BLACKLIST = [
    ("张百分之", "涨百分之", "v0.9.760 折扣：涨→张"),
    ("而是能到", "二十能到", "v0.9.760 钟点：二十→而是"),
    ("记号能", "几号能", "v0.9.762 日期：几号→记号"),
    ("纪念保修", "几年保修", "v0.9.762 保修年限：几年→纪念"),
]


def load_expect() -> list[tuple[str, str]]:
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


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="期望句语义假阳性告警（warn-only）")
    ap.add_argument("--strict", action="store_true", help="有告警即退出码 1")
    args = ap.parse_args(argv)

    rows = load_expect()
    trad_hits: list[tuple[str, str]] = []
    latin_hits: list[tuple[str, str]] = []
    black_hits: list[tuple[str, str, str]] = []

    for pin, exp in rows:
        for ch in exp:
            if ch in TRAD:
                trad_hits.append((exp, ch))
                break
        # 拉丁字符只有在「输入里没有对应拉丁 token」时才算异常：
        # 期望表里有大量合法的英数混输用例（HK$100 / OK go / ~ tmp / 我爱你CA1234），
        # 它们的拼音侧本来就带同样的拉丁串，属于正确行为，不能告警。
        for frag in re.findall(r"[A-Za-z][A-Za-z0-9$~]*", exp):
            if frag.lower() not in pin.lower():
                latin_hits.append((exp, f"拉丁「{frag}」输入侧不存在"))
                break
        for wrong, right, why in BLACKLIST:
            if wrong in exp:
                black_hits.append((exp, wrong, why))

    warn = len(trad_hits) + len(latin_hits) + len(black_hits)
    print(f"EXPECT SEMANTICS | 期望 {len(rows)} 条 | 繁体 {len(trad_hits)} | 拉丁 {len(latin_hits)} | 黑名单 {len(black_hits)} | 告警合计 {warn}")
    for exp, ch in trad_hits[:10]:
        print(f"  !! 繁体「{ch}」出现在期望：{exp}")
    for exp, why in latin_hits[:10]:
        print(f"  !! {why}出现在期望：{exp}")
    for exp, wrong, why in black_hits[:10]:
        print(f"  !! 已知错配「{wrong}」：{exp}　（{why}）")
    if warn and args.strict:
        print("EXPECT SEMANTICS | --strict：有告警 → 判失败", file=sys.stderr)
        return 1
    print("EXPECT SEMANTICS | OK（仅告警口径，不影响门禁）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
