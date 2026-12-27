#!/usr/bin/env python3
"""
check_replace_len.py — 静态守卫：`replace_first_v708(cands, "A", "B")` 的字面量必须等字节。

动机（v0.9.722）：`replace_first_v708` 在 `w.size() != r.size()` 时**静默 return**，
不做任何替换也不报错。本项目已因此踩过 5 次：
  一岁或提供→一并随货提供(5→6)、条修需要→条需要(4→3)、父亲归还→请归还(4→3)、
  时尚约→显示上月(3→4)、考勤机路线→考勤记录(6→4)、需要福建→需要附(4→3)。
每次都靠「期望值为啥没变成」人工发现，代价太大。

判据：只检查**两边都是字符串字面量**的调用（变量无法静态求值，跳过并计数）。
不等字节的字面量替换属于写错用法，应改成手写 find/replace 循环。

用法：python3 -S scripts/check_replace_len.py cpp/pinyin_ime_cli.cpp
退出码：0 通过；1 发现不等字节字面量；2 文件读不到。
"""
import re
import sys


def main() -> int:
    if len(sys.argv) < 2:
        print("用法: check_replace_len.py <cpp文件>")
        return 2
    try:
        src = open(sys.argv[1], encoding="utf-8").read()
    except OSError as exc:
        print(f"REPLACE_LEN | 读不到源码：{exc}")
        return 2

    # 只匹配两边都是双引号字面量的形式，允许中间任意空白/换行
    pattern = re.compile(
        r'replace_first_v708\s*\(\s*[\w&*\s]+,?\s*"((?:[^"\\]|\\.)*)"\s*,\s*"((?:[^"\\]|\\.)*)"\s*\)'
    )
    bad = []
    total = 0
    for m in pattern.finditer(src):
        total += 1
        wrong, right = m.group(1), m.group(2)
        wb, rb = len(wrong.encode("utf-8")), len(right.encode("utf-8"))
        if wb != rb:
            line_no = src[: m.start()].count("\n") + 1
            bad.append((line_no, wrong, right, wb, rb))

    for line_no, wrong, right, wb, rb in bad:
        print(
            f"REPLACE_LEN FAIL | L{line_no} | {wrong}({wb}B) -> {right}({rb}B) | "
            f"字节不等会被静默跳过，改成手写 find/replace"
        )
    if bad:
        print(f"REPLACE_LEN | 共 {total} 处字面量替换，其中 {len(bad)} 处字节不等")
        return 1
    print(f"REPLACE_LEN | OK（{total} 处字面量替换全部等字节）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
