#!/usr/bin/env python3
"""check_docs_trail.py 的自测：轨迹不全必须报，齐全必须静默通过。

锁十件事（v0.9.541 起加后四件）：
  1. 三篇齐全 + README/索引都登记 → verdict ok、exit 0；
  2. 缺任何一篇 → verdict missing:<篇名>、exit 3（--warn-only 时仍 exit 0）；
  3. README 少一条链接 / 索引少一行登记 → 分别报 readme / index；
  4. VERSION 与 CHANGELOG 不一致 → exit 2（只改一边是最常见的漏改）；
  5. 版本号必须整段匹配：`0.9.47` 不能命中 `0.9.471` 的文档；
  6. 正文篇不能拿「进度/下一步」顶替；
  7. 索引摘要列不能为空（空串看起来不像漏填，必须显式报）；
  8. 同一篇文档不许在索引登记两行（会让「有几批文档」直接数错）；
  9. 索引链接目标必须真实存在（写 docs/不存在.md 也是假登记）；
 10. README 只写文件名、不写成 markdown 链接 → 不算登记（子串匹配会误过）。
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_docs_trail.py")
EXPECTED_CHECKS = 19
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

        # v0.9.541：索引行本身要真。以前只做 `名字 in 全文` 子串匹配，四种坏行都能过。
        body_name = f"20261215-1300-正文-豆包.md"
        empty_sum = build(tmp / "empty_sum")
        idx = empty_sum / "文档索引.md"
        idx.write_text(idx.read_text(encoding="utf-8").replace(
            f"| [{body_name}](docs/{body_name}) | x |",
            f"| [{body_name}](docs/{body_name}) |  |"), encoding="utf-8")
        out = run(empty_sum)
        expect(out.returncode == 3 and "verdict index-empty-summary" in out.stdout,
               "索引摘要为空 → index-empty-summary 且 exit 3")

        dup = build(tmp / "dup")
        dup_idx = dup / "文档索引.md"
        dup_idx.write_text(dup_idx.read_text(encoding="utf-8")
                           + f"| [{body_name}](docs/{body_name}) | x |\n", encoding="utf-8")
        out = run(dup)
        expect(out.returncode == 3 and "verdict index-dup" in out.stdout,
               "同一篇登记两行 → index-dup 且 exit 3")

        no_target = build(tmp / "no_target")
        nt_idx = no_target / "文档索引.md"
        nt_idx.write_text(nt_idx.read_text(encoding="utf-8").replace(
            f"[{body_name}](docs/{body_name})", "[正文](docs/20260101-0000-不存在-豆包.md)"),
            encoding="utf-8")
        out = run(no_target)
        # 目标被换成别的文件，等于这篇没登记：按 index 报；断链清点交给 --audit-index。
        expect(out.returncode == 3 and "verdict index" in out.stdout,
               "索引指向别的文件 → 当作未登记（verdict index）")

        plain = build(tmp / "plain")
        (plain / "README.md").write_text(
            (plain / "README.md").read_text(encoding="utf-8").replace(
                f"- 详见 [{body_name}](docs/{body_name})", f"- 详见 {body_name}"),
            encoding="utf-8")
        out = run(plain)
        expect(out.returncode == 3 and "readme 2/3" in out.stdout,
               "README 只写文件名不算链接（子串匹配会误过）")

        audit = run(no_target, "--audit-index")
        expect(audit.returncode == 0 and "broken 1" in audit.stdout,
               "--audit-index 报断链条数且 exit 0（历史批次不判死）")

        # v0.9.543：docs/ 里有、索引里没有的正式文档 = 孤儿，谁也找不到它。
        orphan = build(tmp / "orphan")
        (orphan / "docs" / "20261215-1400-没登记-豆包.md").write_text(
            "# 没人登记\n\n- 版本：0.9.999\n", encoding="utf-8")
        out = run(orphan, "--audit-orphan")
        expect(out.returncode == 0 and "orphan 1" in out.stdout
               and "20261215-1400-没登记-豆包.md" in out.stdout,
               "--audit-orphan 报孤儿文档（含文件名）且 exit 0")
        out = run(ok_repo, "--audit-orphan")
        expect("orphan 0" in out.stdout, "--audit-orphan 齐全时为 0")
        # v0.9.544：--audit 一次给两行，正向在前（断链/空摘要）、反向在后（孤儿）。
        out = run(ok_repo, "--audit")
        lines = [l for l in out.stdout.splitlines() if l.strip()]
        expect(out.returncode == 0 and len(lines) == 2
               and lines[0].startswith("DOCS ORPHAN AUDIT") and "orphan 0" in lines[0]
               and lines[1].startswith("DOCS INDEX AUDIT") and "broken 0" in lines[1],
               "--audit 输出两行（孤儿 + 索引），齐全时均为 0")
        out = run(orphan, "--audit")
        expect("orphan 1" in out.stdout and out.returncode == 0,
               "--audit 也报孤儿，仍 exit 0")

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
