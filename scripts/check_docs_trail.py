#!/usr/bin/env python3
"""
check_docs_trail.py — 最新版本的「三篇 docs + README + 文档索引」是否齐全（只读）。

动机（v0.9.472）：
  每一轮源码改动都要写三篇 docs（正文 / 当前开发进度 / 下一步待实现）、在 README 指向它们、
  在 `文档索引.md` 各列一行——这是总输g 定的规矩，已经手工维持了两百多个版本。
  但**没有任何东西检查它**：漏写一篇、忘了加 README 链接、忘了登记索引，
  当前一律静默通过。三轮之后接手的人只看得到「README 没有这一版」，分不清是没做还是没写文档。

  这和本仓库反复踩的「静默跳过」是同一类问题（0.9.380 趋势停写、0.9.461 测试条数漂移、
  0.9.471 丢行无声）。区别是这次要防的不是数据，而是交接链本身。

检查项（只针对 VERSION 指向的那一版）：
  1. VERSION 与 CHANGELOG 最新一条标题一致（防只改一处）；
  2. 三篇 docs 存在且正文里出现该版本号（按文件名时间戳取最新匹配）；
  3. README 里出现三篇的文件名（链接）；
  4. `文档索引.md` 里出现三篇的文件名（登记）。

用法：
  python3 scripts/check_docs_trail.py            # 一行结论；不全时 exit 3
  python3 scripts/check_docs_trail.py --repo /tmp/fake   # 自测用：指向一棵合成仓库
  python3 scripts/check_docs_trail.py --warn-only  # 只报不判（exit 0）
  python3 scripts/check_docs_trail.py --json
退出码：0 齐全；2 VERSION/CHANGELOG 读不到或版本不一致；3 轨迹不全（--warn-only 除外）。
"""
import argparse
import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DOCS = REPO / "docs"
PROGRESS_TAG = "当前开发进度"
NEXT_TAG = "下一步待实现"


def read_version(repo: Path) -> str:
    try:
        return (repo / "VERSION").read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def changelog_version(repo: Path) -> str:
    """CHANGELOG 第一条 `## vX.Y.Z` 的版本号。"""
    try:
        text = (repo / "CHANGELOG.md").read_text(encoding="utf-8")
    except OSError:
        return ""
    m = re.search(r"^## v(\d+\.\d+\.\d+)", text, re.MULTILINE)
    return m.group(1) if m else ""


def version_re(version: str) -> re.Pattern:
    """版本号必须整段匹配：0.9.47 不能命中 0.9.471。"""
    return re.compile(r"(?<![\d.])" + re.escape(version) + r"(?![\d])")


def pick_doc(repo: Path, version: str, tag: str | None) -> str:
    """按文件名时间戳取最新一篇「含该版本号」的 docs；tag=None 表示正文（排除进度/下一步）。"""
    pattern = version_re(version)
    docs = repo / "docs"
    if not docs.is_dir():
        return "-"
    cands = []
    for path in docs.glob("*.md"):
        if not re.match(r"^\d{8}-\d{4}-", path.name):
            continue
        is_progress = PROGRESS_TAG in path.name
        is_next = NEXT_TAG in path.name
        if tag == PROGRESS_TAG and not is_progress:
            continue
        if tag == NEXT_TAG and not is_next:
            continue
        if tag is None and (is_progress or is_next):
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        if pattern.search(text):
            cands.append(path.name)
    return max(cands) if cands else "-"


MARKDOWN_LINK = re.compile(r"\]\(([^)\s]+)\)")
INDEX_ROW = re.compile(r"^\|\s*\[([^\]]+)\]\((docs/[^)]+)\)\s*\|\s*([^|]*)\|")


def link_targets(path: Path) -> set[str]:
    """文件里所有 markdown 链接的目标路径（原样字符串）。

    v0.9.541：以前是 `name in text` 子串匹配——只要文件名在正文任意位置出现过就算登记，
    写成纯文本、写进注释、甚至写两次都能过。这里只认真正的 `](docs/xxx.md)`。
    """
    if not path.exists():
        return set()
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return set()
    return set(MARKDOWN_LINK.findall(text))


def index_rows(repo: Path) -> list[tuple[str, str, str]]:
    """`文档索引.md` 的表格行 → (显示名, 目标, 摘要)。摘要空串保留，交给调用方判。"""
    path = repo / "文档索引.md"
    if not path.exists():
        return []
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return []
    rows = []
    for line in text.splitlines():
        m = INDEX_ROW.match(line)
        if m:
            rows.append((m.group(1).strip(), m.group(2).strip(), m.group(3).strip()))
    return rows


def linked(name: str, path: Path) -> bool:
    if name == "-":
        return False
    return f"docs/{name}" in link_targets(path)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="最新版本的三篇 docs / README / 索引是否齐全（只读）")
    ap.add_argument("--warn-only", action="store_true", help="轨迹不全也只报不判（exit 0）")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--repo", default=str(REPO), help="仓库根（自测用；默认本仓库）")
    ap.add_argument("--audit-index", action="store_true",
                    help="只读：扫全表索引，报「链接目标不存在 / 摘要为空」的条数（exit 0）")
    ap.add_argument("--audit-orphan", action="store_true",
                    help="只读：报 docs/ 里未被索引收录的正式文档数（exit 0）")
    ap.add_argument("--audit", action="store_true",
                    help="只读：一次跑正向（断链/空摘要）+ 反向（孤儿）两行（exit 0）")
    args = ap.parse_args(argv)

    repo = Path(args.repo).resolve()
    if args.audit_orphan or args.audit:
        # v0.9.543：索引完备性的另一面——文件在 docs/ 里但没人能从索引找到它。
        # 只数正式文档（`YYYYMMDD-HHMM-` 前缀），杂项 md 不算；历史无规矩，所以只报不判死。
        # 这里用「全文所有 markdown 链接」而不是表格行解析：索引里存在少量非标准表格行
        # （早期手工补的），按行解析会把它们漏成孤儿——实测误报 18 个，实际一个都没有。
        indexed = {t for t in link_targets(repo / "文档索引.md") if t.startswith("docs/")}
        docs_dir = repo / "docs"
        docs = sorted(p.name for p in docs_dir.glob("*.md")
                      if re.match(r"^\d{8}-\d{4}-", p.name)) if docs_dir.is_dir() else []
        orphan = [n for n in docs if f"docs/{n}" not in indexed]
        print(f"DOCS ORPHAN AUDIT | docs {len(docs)} | indexed {len(docs) - len(orphan)}"
              f" | orphan {len(orphan)}"
              + (f" | first-orphan {orphan[0]}" if orphan else ""))
        # --audit 继续往下走正向那段；单独 --audit-orphan 到此为止。
        if not args.audit:
            return 0
    if args.audit_index or args.audit:
        rows = index_rows(repo)
        broken = [r for r in rows if not (repo / r[1]).is_file()]
        empty = [r for r in rows if not r[2]]
        print(f"DOCS INDEX AUDIT | rows {len(rows)} | broken {len(broken)} | empty-summary {len(empty)}"
              + (f" | first-broken {broken[0][1]}" if broken else "")
              + (f" | first-empty {empty[0][1]}" if empty else ""))
        return 0
    version = read_version(repo)
    changelog = changelog_version(repo)
    if not version:
        print("DOCS TRAIL FAIL: 读不到 VERSION", file=sys.stderr)
        return 2
    if version != changelog:
        # 只改一边是最常见的漏改：版本号在 VERSION 里动了，CHANGELOG 没跟上（或反之）。
        print(f"DOCS TRAIL FAIL: VERSION {version} 与 CHANGELOG 最新 {changelog or '-'} 不一致",
              file=sys.stderr)
        return 2

    body = pick_doc(repo, version, None)
    progress = pick_doc(repo, version, PROGRESS_TAG)
    nxt = pick_doc(repo, version, NEXT_TAG)
    readme = repo / "README.md"
    index = repo / "文档索引.md"
    docs_list = [body, progress, nxt]
    readme_hits = sum(1 for name in docs_list if linked(name, readme))
    rows = index_rows(repo)
    # 当前版本三篇在索引里的行：目标精确匹配 docs/<name>。0 行=没登记，2 行=重复登记。
    per_doc_rows = {name: [r for r in rows if r[1] == f"docs/{name}"] for name in docs_list}
    index_hits = sum(1 for name in docs_list if per_doc_rows[name])
    # v0.9.541：摘要列不能空、不能重复登记、目标文件必须真的存在。
    # 这三件事此前一律静默通过：空摘要读起来不像「漏填」，重复行会让「有几批文档」直接数错。
    empty_summary = [name for name in docs_list
                     if per_doc_rows[name] and not per_doc_rows[name][0][2]]
    dup_index = [name for name in docs_list if len(per_doc_rows[name]) > 1]

    missing = [label for label, name in
               (("body", body), ("progress", progress), ("next", nxt)) if name == "-"]
    complete = (not missing and readme_hits == 3 and index_hits == 3
                and not empty_summary and not dup_index)
    if complete:
        verdict = "ok"
    elif missing:
        verdict = "missing:" + ",".join(missing)
    elif readme_hits < 3:
        verdict = "readme"
    elif index_hits < 3:
        verdict = "index"
    elif empty_summary:
        verdict = "index-empty-summary"
    else:
        verdict = "index-dup"

    if args.json:
        print(json.dumps({"version": version, "changelog": changelog, "body": body,
                          "progress": progress, "next": nxt, "readme_hits": readme_hits,
                          "index_hits": index_hits, "verdict": verdict,
                          "complete": complete, "empty_summary": empty_summary,
                          "dup_index": dup_index},
                         ensure_ascii=False))
    else:
        print(f"DOCS TRAIL | version {version} | body {body} | progress {progress} | "
              f"next {nxt} | readme {readme_hits}/3 | index {index_hits}/3 | verdict {verdict}")

    if not complete and not args.warn_only:
        return 3
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
