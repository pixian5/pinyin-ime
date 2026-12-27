#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""词表类 token 的双形态守卫（v0.9.718）。

背景（v0.9.714 / v0.9.717 两次踩坑）：
`has_tok("baoxiao")` 这类「连写判断」在**分词输入**（`bao xiao`）下永远为假，
规则写了却不生效，门禁还是绿的——因为期望表当时只放了连写形式。

本脚本对「词表类 token 清单」逐个检查：源码里每处 `has_tok("<tok>")` 附近
（同行 + 上下两行窗口）必须同时出现 `has_pair(` 或 `has_seq(`，否则报为待复核。

清单里的 token 都是多音节合成词（分词后必然拆成 ≥2 个 token）。
单音节 token（`dian` / `kuan` / `wei` / `yuan` 等）不在清单里：分词后本来就是
单个 token，不存在这个坑。
"""
import re
import sys
import pathlib

# 词表类 token 清单：新增这类判断时，把 token 加进来
WATCH = [
    "baoxiao", "fapiao", "dianzi", "shengyu", "chalvfei", "duijie", "nianjia",
    "zhiwei", "biangeng", "yanshou", "hetong", "dianhua", "baojia", "zongjia",
    "youxiaoqi", "baoxiuqi", "queren", "dizhi", "liucheng", "shuliang", "jiage",
]
WINDOW = 2  # 上下文窗口（行）

src = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "cpp/pinyin_ime_cli.cpp")
if not src.exists():
    print(f"TOKEN PAIRING | 找不到源文件 {src}")
    sys.exit(2)
lines = src.read_text(encoding="utf-8").splitlines()

bad = []
for tok in WATCH:
    pat = re.compile(r'has_tok\("' + re.escape(tok) + r'"\)')
    for i, line in enumerate(lines):
        if not pat.search(line):
            continue
        lo = max(0, i - WINDOW)
        hi = min(len(lines), i + WINDOW + 1)
        window = "\n".join(lines[lo:hi])
        if "has_pair(" in window or "has_seq(" in window:
            continue
        bad.append((tok, i + 1, line.strip()))

if bad:
    print(f"TOKEN PAIRING | {len(bad)} 处词表类判断只认连写（分词输入下规则永不生效）：")
    for tok, ln, code in bad:
        print(f"  ❌ {tok} @ cpp/pinyin_ime_cli.cpp:{ln}  {code}")
    sys.exit(1)
print(f"TOKEN PAIRING | OK（{len(WATCH)} 个词表类 token 每处 has_tok 都有 has_pair/has_seq 兜底）")
