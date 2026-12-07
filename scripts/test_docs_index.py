#!/usr/bin/env python3
"""check_docs_index.py 的负例/正例自测。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_docs_index.py")


def run(root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--root", str(root)],
        capture_output=True,
        text=True,
        check=False,
    )


def make_root(tmp: Path, links: list[str], *, readme_has_index: bool = True) -> None:
    (tmp / "docs").mkdir(parents=True, exist_ok=True)
    (tmp / "docs" / "a.md").write_text("# A\n", encoding="utf-8")
    (tmp / "docs" / "b.md").write_text("# B\n", encoding="utf-8")
    rows = "\n".join(f"| [x]({link}) | x | x |" for link in links)
    (tmp / "文档索引.md").write_text(
        "# 文档索引\n\n| 文档 | 摘要 | 场景 |\n|---|---|---|\n" + rows + "\n",
        encoding="utf-8",
    )
    (tmp / "README.md").write_text(
        "# test\n\n" + ("文档索引.md\n" if readme_has_index else ""),
        encoding="utf-8",
    )


def case(name: str, links: list[str], want_rc: int, want: str, readme_has_index: bool = True) -> bool:
    with tempfile.TemporaryDirectory(prefix="docs-index-test-") as td:
        root = Path(td)
        make_root(root, links, readme_has_index=readme_has_index)
        proc = run(root)
        output = proc.stdout + proc.stderr
        ok = proc.returncode == want_rc and want in output
        print(f"{'PASS' if ok else 'FAIL'} {name} rc={proc.returncode}")
        if not ok:
            print(output)
        return ok


def main() -> int:
    cases = [
        ("valid", ["docs/a.md", "docs/b.md"], 0, "DOCS_INDEX OK"),
        ("missing_doc", ["docs/a.md"], 1, "未索引 docs/b.md"),
        ("broken_link", ["docs/a.md", "docs/b.md", "docs/missing.md"], 1, "链接指向不存在的文件"),
        ("duplicate", ["docs/a.md", "docs/a.md", "docs/b.md"], 1, "重复索引 docs/a.md"),
        ("readme_no_index", ["docs/a.md", "docs/b.md"], 1, "README.md 未引用", False),
    ]
    passed = sum(case(*item) for item in cases)
    print(f"DOCS_INDEX_TEST {'OK' if passed == len(cases) else 'FAIL'} ({passed}/{len(cases)})")
    return 0 if passed == len(cases) else 1


if __name__ == "__main__":
    sys.exit(main())
