#!/usr/bin/env python3
"""check_docs_trail.py 的自测：轨迹不全必须报，齐全必须静默通过。

锁六件事：
  1. 三篇齐全 + README/索引都登记 → verdict ok、exit 0；
  2. 缺任何一篇 → verdict missing:<篇名>、exit 3（--warn-only 时仍 exit 0）；
  3. README 少一条链接 / 索引少一行登记 → 分别报 readme / index；
  4. VERSION 与 CHANGELOG 不一致 → exit 2（只改一边是最常见的漏改）；
  5. 版本号必须整段匹配：`0.9.47` 不能命中 `0.9.471` 的文档；
  6. 正文篇不能拿「进度/下一步」顶替。
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_docs_trail.py")
EXPECTED_CHECKS = 10
VERSION = "0.9.999"


def build(tmp: Path, *, version: str = VERSION, changelog: str = VERSION,
          docs: tuple[str, ...] = ("正文", "当前开发进度", "下一步待实现"),
          readme_all: bool = True, index_all: bool = True,
          doc_version: str = VERSION) -> Path:
    """造一棵最小仓库：VERSION + CHANGELOG + docs/ + README + 文档索引。"""
    repo = tmp / "repo"
    (repo / "docs").mkdir(parents=True)
    (repo / "VERSION").write_text(version + "\n", encoding="utf-8")
    (repo / "CHANGELOG.md").write_text(f"## v{changelog}（2026-12-15）\n\n- x\n", encoding="utf-8")
    names = []
    for label in docs:
        name = f"20261215-1300-{label}-豆包.md"
        (repo / "docs" / name).write_text(
            f"# {label}\n\n- 版本：0.9.998 → {doc_version}\n", encoding="utf-8")
        names.append(name)
    readme_lines = ["# repo", ""]
    index_lines = ["| 文档 | 说明 |", "| --- | --- |"]
    for name in names:
        if readme_all or "正文" not in name:
            readme_lines.append(f"- 详见 [{name}](docs/{name})")
        if index_all or "正文" not in name:
            index_lines.append(f"| [{name}](docs/{name}) | x |")
    (repo / "README.md").write_text("\n".join(readme_lines) + "\n", encoding="utf-8")
    (repo / "文档索引.md").write_text("\n".join(index_lines) + "\n", encoding="utf-8")
    return repo


def run(repo: Path, *extra: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), "--repo", str(repo), *extra],
                          text=True, capture_output=True)


def main() -> int:
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    with tempfile.TemporaryDirectory() as name:
        tmp = Path(name)
        ok_repo = build(tmp / "ok")
        out = run(ok_repo)
        expect(out.returncode == 0 and "verdict ok" in out.stdout and "readme 3/3" in out.stdout
               and "index 3/3" in out.stdout,
               "齐全：verdict ok、readme 3/3、index 3/3、exit 0")

        miss_next = build(tmp / "miss_next", docs=("正文", "当前开发进度"))
        out = run(miss_next)
        expect(out.returncode == 3 and "missing:next" in out.stdout,
               "缺「下一步待实现」→ missing:next 且 exit 3")
        expect(run(miss_next, "--warn-only").returncode == 0, "--warn-only 时不判死（exit 0）")

        no_readme = build(tmp / "no_readme", readme_all=False)
        out = run(no_readme)
        expect(out.returncode == 3 and "readme 2/3" in out.stdout and "verdict readme" in out.stdout,
               "README 少一条正文链接 → readme 2/3")

        no_index = build(tmp / "no_index", index_all=False)
        out = run(no_index)
        expect(out.returncode == 3 and "index 2/3" in out.stdout and "verdict index" in out.stdout,
               "索引少一行登记 → index 2/3")

        mismatch = build(tmp / "mismatch", changelog="0.9.998")
        out = run(mismatch)
        expect(out.returncode == 2 and "不一致" in out.stderr,
               "VERSION 与 CHANGELOG 不一致 → exit 2")

        # 版本号整段匹配：文档里只写了 0.9.99（前缀），不能算这一版。
        prefix = build(tmp / "prefix", doc_version="0.9.99")
        out = run(prefix)
        expect(out.returncode == 3 and "missing:body,progress,next" in out.stdout,
               "版本号整段匹配：0.9.99 不命中 0.9.999")

        # 正文篇不许拿「进度/下一步」顶替：只有那两篇时 body 必须是 -。
        only_progress = build(tmp / "only_progress", docs=("当前开发进度", "下一步待实现"))
        out = run(only_progress)
        expect("body -" in out.stdout and "missing:body" in out.stdout,
               "正文篇不拿进度/下一步顶替（body -）")

        payload = json.loads(run(ok_repo, "--json").stdout)
        expect(payload["complete"] is True and payload["readme_hits"] == 3
               and payload["index_hits"] == 3,
               "--json 字段一致（complete/readme_hits/index_hits）")

        # 只改 VERSION、CHANGELOG 没跟上这一种的另一种形态：CHANGELOG 缺条目。
        empty_changelog = build(tmp / "empty_cl")
        (empty_changelog / "CHANGELOG.md").write_text("# 空\n", encoding="utf-8")
        out = run(empty_changelog)
        expect(out.returncode == 2, "CHANGELOG 没有版本标题 → exit 2")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"DOCS TRAIL TEST {checks}/{EXPECTED_CHECKS} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
