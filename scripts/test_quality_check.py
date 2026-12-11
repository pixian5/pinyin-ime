#!/usr/bin/env python3
"""test_quality_check.py — quality_check.py 的自测（v0.9.387）。

覆盖六种情形：全部一致（ok）、有差异（fail + 退出 1）、缺期望文件（2）、
缺结果文件（2）、期望表无指纹（data unknown 仍可比）、用例为空（2）。
全部走 --results 离线比对，不依赖 chroot、sudo 与真实 libime。
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "quality_check.py"


def run(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *args], text=True, capture_output=True)


def main() -> int:
    checks = 0
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        cases = root / "cases.txt"
        cases.write_text("nihao\nxingqi\nhuiyi\n", encoding="utf-8")
        cases_empty = root / "cases_empty.txt"
        cases_empty.write_text("\n\n", encoding="utf-8")

        expected = root / "expected.tsv"
        expected.write_text(
            "# cli snapshot v0.9.999\n"
            "# lm_md5=aaaa dict_md5=bbbb\n"
            "nihao\t你好\n"
            "xingqi\t兴起\n"
            "huiyi\t回忆\n",
            encoding="utf-8",
        )
        nofp = root / "expected_nofp.tsv"
        nofp.write_text("nihao\t你好\n", encoding="utf-8")

        good = root / "good.out"
        good.write_text("你好\n兴起\n回忆\n", encoding="utf-8")
        bad = root / "bad.out"
        bad.write_text("你好\n星期五 周五\n回忆\n", encoding="utf-8")

        # 1) 全部一致
        res = run(["--results", str(good), "--cases", str(cases), "--expected", str(expected)])
        assert res.returncode == 0, res.stderr + res.stdout
        assert "n 3 pass 3 fail 0" in res.stdout, res.stdout
        assert "state ok" in res.stdout, res.stdout
        checks += 1

        # 2) 一条差异：退出 1、点名具体 case
        res = run(["--results", str(bad), "--cases", str(cases), "--expected", str(expected)])
        assert res.returncode == 1, (res.returncode, res.stdout)
        assert "fail 1" in res.stdout and "state fail" in res.stdout, res.stdout
        assert "xingqi" in res.stdout, res.stdout
        checks += 1

        # 3) 缺期望文件
        res = run(["--results", str(good), "--cases", str(cases), "--expected", str(root / "nope.tsv")])
        assert res.returncode == 2, res.returncode
        checks += 1

        # 4) 缺结果文件
        res = run(["--results", str(root / "nope.out"), "--cases", str(cases), "--expected", str(expected)])
        assert res.returncode == 2, res.returncode
        checks += 1

        # 5) 期望表没有数据指纹：标 data unknown，仍按内容比对
        one = root / "one.txt"
        one.write_text("nihao\n", encoding="utf-8")
        only = root / "only.out"
        only.write_text("你好\n", encoding="utf-8")
        res = run(["--results", str(only), "--cases", str(one), "--expected", str(nofp)])
        assert res.returncode == 0, res.stderr + res.stdout
        assert "data unknown" in res.stdout, res.stdout
        checks += 1

        # 6) 用例为空
        res = run(["--results", str(good), "--cases", str(cases_empty), "--expected", str(expected)])
        assert res.returncode == 2, res.returncode
        checks += 1

    print(f"QUALITY_CHECK_TEST OK ({checks}/{checks})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
