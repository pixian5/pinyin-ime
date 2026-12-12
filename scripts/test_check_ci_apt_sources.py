#!/usr/bin/env python3
"""check_ci_apt_sources.py 的自测：防护/漏防护/顺序/无 apt/缺文件。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_ci_apt_sources.py")
EXPECTED_CHECKS = 6
JOB = "    runs-on: ubuntu-24.04\n    steps:\n"


def workflow(*jobs: str) -> str:
    body = "jobs:\n" + "".join(jobs)
    return "name: ci\non:\n  push:\n" + body + "permissions:\n  contents: read\n"


def job(name: str, block: str) -> str:
    return f"  {name}:\n" + JOB + block


GUARD = (
    "      - name: Remove broken Microsoft apt source\n"
    "        run: |\n"
    "          sudo rm -f /etc/apt/sources.list.d/microsoft-prod.list \\\n"
    "            /etc/apt/sources.list.d/microsoft-prod.sources\n"
)
APT = "      - name: Install deps\n        run: sudo apt-get update\n"


def run(text: str | None) -> subprocess.CompletedProcess:
    with tempfile.TemporaryDirectory() as name:
        path = Path(name) / "ci.yml"
        if text is not None:
            path.write_text(text, encoding="utf-8")
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--workflow", str(path)],
            text=True, capture_output=True,
        )


def main() -> int:
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    proc = run(workflow(job("good", GUARD + APT), job("noapt", "      - name: Test\n        run: echo ok\n")))
    expect(proc.returncode == 0 and "jobs 2 | apt 1 | guarded 1" in proc.stdout,
           "防护 job 通过，无 apt job 不计数")

    proc = run(workflow(job("bare", APT)))
    expect(proc.returncode == 1 and "未移除微软源 bare" in proc.stderr,
           "裸跑 apt 的 job 被点名")

    proc = run(workflow(job("late", APT + GUARD)))
    expect(proc.returncode == 1 and "移除步骤在 apt 之后 late" in proc.stderr,
           "移除步骤在 apt 之后也打回")

    proc = run(workflow(job("skip", "      - name: Test\n        run: echo ok\n")))
    expect(proc.returncode == 0 and "apt 0 | guarded 0" in proc.stdout,
           "全无 apt 时正常通过")

    proc = run(None)
    expect(proc.returncode == 2 and "读不到" in proc.stderr, "文件缺失退出 2")

    repo = subprocess.run(
        [sys.executable, str(SCRIPT)], text=True, capture_output=True,
    )
    expect(repo.returncode == 0 and "jobs 8 | apt 6 | guarded 6" in repo.stdout,
           "仓库真实 workflow：8 job / 6 个 apt 全防护")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"CI APT SOURCES TEST {checks}/{EXPECTED_CHECKS} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
