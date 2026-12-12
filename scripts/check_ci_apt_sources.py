#!/usr/bin/env python3
"""
check_ci_apt_sources.py — 检查 CI 里每个跑 `apt-get update` 的 job 都先移除坏掉的微软源。

背景（v0.9.398）：
  GitHub ubuntu-24.04 runner 预置 `packages.microsoft.com` apt 源，偶尔返回 403
  （`InRelease 403 Forbidden` / `no longer signed`），任何 `apt-get update` 直接
  exit 100。2026-12-12 的 run `48910632355` 就是这么把 addon-acceptance 打红的：
  纯文档提交、build-eval 全绿，只有 addon 在装 fcitx5 时挂；重跑失败 job 后变绿。
  0.9.208 只在 build-eval 里加了移除步骤，package 后来补上；install-matrix /
  addon-acceptance / usability-bench / addon-full-eval 一直裸跑 apt。本脚本把
  「哪些 job 有 apt、哪些 job 没移除微软源」变成静态检查，避免只修一个 job。

口径：
  - 只扫 `.github/workflows/ci.yml`（本项目唯一 workflow）；
  - job 名是顶格 2 空格、以 `:` 结尾的行；
  - job 内同时出现 `apt-get update` 与 `microsoft-prod` 视为已防护；
  - 还要求移除步骤出现在 `apt-get update` 之前，顺序错了也会被打回；
  - 没有 apt 的 job 不参与统计。
退出码：0 通过；1 有未防护 job；2 文件读不到/没有 job。
"""
import argparse
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_WORKFLOW = REPO / ".github" / "workflows" / "ci.yml"
JOB_RE = re.compile(r"^  ([A-Za-z0-9_-]+):\s*$")


def parse_jobs(text):
    """只解析 jobs: 段，按 2 空格 job 名切块并保留行号。"""
    jobs = []
    current = None
    in_jobs = False
    for lineno, line in enumerate(text.splitlines(), 1):
        if line.startswith("jobs:"):
            in_jobs = True
            continue
        if not in_jobs:
            continue
        # 下一个顶格键（如 permissions/环境变量）表示 jobs 段结束。
        if line and not line.startswith(" "):
            break
        match = JOB_RE.match(line)
        if match and not line.lstrip().startswith("#"):
            current = {"name": match.group(1), "lines": []}
            jobs.append(current)
            continue
        if current is not None:
            current["lines"].append((lineno, line))
    return jobs


def audit(text):
    """返回 (apt_jobs, unguarded, bad_order, details)。"""
    apt_jobs = []
    unguarded = []
    bad_order = []
    for job in parse_jobs(text):
        body = job["lines"]
        apt_at = next((i for i, (_, line) in enumerate(body) if "apt-get update" in line), None)
        guard_at = next((i for i, (_, line) in enumerate(body) if "microsoft-prod" in line), None)
        if apt_at is None:
            continue
        apt_jobs.append(job["name"])
        if guard_at is None:
            unguarded.append(job["name"])
        elif guard_at > apt_at:
            bad_order.append(job["name"])
    return apt_jobs, unguarded, bad_order


def main(argv=None):
    ap = argparse.ArgumentParser(description="检查 CI apt job 是否移除微软 403 源")
    ap.add_argument("--workflow", default=str(DEFAULT_WORKFLOW))
    args = ap.parse_args(argv)

    path = Path(args.workflow)
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        print(f"CI APT SOURCES FAIL: 读不到 {path}: {exc}", file=sys.stderr)
        return 2
    jobs = parse_jobs(text)
    if not jobs:
        print(f"CI APT SOURCES FAIL: {path} 里没找到 job", file=sys.stderr)
        return 2

    apt_jobs, unguarded, bad_order = audit(text)
    if unguarded or bad_order:
        if unguarded:
            print(f"CI APT SOURCES FAIL: 未移除微软源 {', '.join(unguarded)}", file=sys.stderr)
        if bad_order:
            print(f"CI APT SOURCES FAIL: 移除步骤在 apt 之后 {', '.join(bad_order)}", file=sys.stderr)
        print("  修法：在 Checkout 后加 Remove broken Microsoft apt source，"
              "再跑 sudo apt-get update", file=sys.stderr)
        return 1

    print(f"CI APT SOURCES OK | jobs {len(jobs)} | apt {len(apt_jobs)} | "
          f"guarded {len(apt_jobs)} | {' '.join(apt_jobs)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
