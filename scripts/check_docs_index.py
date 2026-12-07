#!/usr/bin/env python3
"""校验文档索引：docs/ 下每篇 Markdown 必须且只能被索引一次。

用法：
    python3 scripts/check_docs_index.py
    python3 scripts/check_docs_index.py --root .

检查项：
1. 文档索引.md 存在；
2. 每个 docs/**/*.md 在索引里恰好出现一次；
3. 索引中的每个 docs/*.md 链接都指向真实文件；
4. README.md 指向 文档索引.md。
"""
from __future__ import annotations

import argparse
import re
import sys
from collections import Counter
from pathlib import Path

# 只认相对仓库根目录的 docs/ 链接；允许 #锚点。
LINK_RE = re.compile(r"\]\((docs/[^)#]+\.md)(?:#[^)]*)?\)")


def fail(message: str) -> None:
    print(f"DOCS_INDEX FAIL: {message}")


def check(root: Path) -> int:
    index = root / "文档索引.md"
    docs_dir = root / "docs"
    readme = root / "README.md"

    if not index.is_file():
        fail(f"索引不存在 {index}")
        return 1
    if not docs_dir.is_dir():
        fail(f"docs 目录不存在 {docs_dir}")
        return 1

    text = index.read_text(encoding="utf-8", errors="replace")
    links = LINK_RE.findall(text)
    counts = Counter(links)
    failures = 0

    # 索引里的链接必须存在，且不能重复。
    for link, count in sorted(counts.items()):
        if not (root / link).is_file():
            fail(f"链接指向不存在的文件 {link}")
            failures += 1
        if count > 1:
            fail(f"重复索引 {link} ({count} 次)")
            failures += 1

    # docs 下的每篇 md 必须被索引。
    docs = sorted(
        p.relative_to(root).as_posix()
        for p in docs_dir.rglob("*.md")
        if p.is_file()
    )
    indexed = set(links)
    for doc in docs:
        if doc not in indexed:
            fail(f"未索引 {doc}")
            failures += 1

    # README 必须提供索引入口。
    if readme.is_file() and "文档索引.md" not in readme.read_text(encoding="utf-8", errors="replace"):
        fail("README.md 未引用 文档索引.md")
        failures += 1

    if failures:
        print(f"DOCS_INDEX SUMMARY | docs {len(docs)} | links {len(links)} | fail {failures}")
        return 1

    print(f"DOCS_INDEX OK | docs {len(docs)} | links {len(links)}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="校验 docs/ 与 文档索引.md 的一致性")
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[1]),
                        help="仓库根目录，默认取脚本上一级")
    args = parser.parse_args()
    return check(Path(args.root).resolve())


if __name__ == "__main__":
    sys.exit(main())
