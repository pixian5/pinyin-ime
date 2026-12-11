#!/usr/bin/env python3
"""test_check_cli_data.py — check_cli_data.py 的自测（v0.9.386）。

覆盖五种情形：数据一致（ok）、数据不同（mismatch，默认退出 0）、
--strict 下不一致退出 3、期望文件没有指纹（unknown）、CLI 取不到 --stats（unknown）。
全部用临时文件与假 CLI，不依赖真实 libime。
"""

from __future__ import annotations

import hashlib
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "check_cli_data.py"


def md5(text: str) -> str:
    return hashlib.md5(text.encode()).hexdigest()


def run(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args], text=True, capture_output=True
    )


def main() -> int:
    checks = 0
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        lm = root / "zh_CN.lm"
        dt = root / "sc.dict"
        lm.write_text("LM-PAYLOAD", encoding="utf-8")
        dt.write_text("DICT-PAYLOAD", encoding="utf-8")
        lm_md5, dt_md5 = md5("LM-PAYLOAD"), md5("DICT-PAYLOAD")

        fake = root / "fake_cli.sh"
        fake.write_text(
            "#!/bin/bash\n"
            'if [ "$1" = "--stats" ]; then\n'
            '  echo "字符重排序模型: /x/char_trigram.bin"\n'
            f'  echo \'{{"lm_path": "{lm}", "dict_path": "{dt}"}}\'\n'
            "fi\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)

        ok_expect = root / "ok.tsv"
        ok_expect.write_text(
            f"# lm_md5={lm_md5} dict_md5={dt_md5}\nnihao\t你好\n", encoding="utf-8"
        )
        res = run(["--cli", str(fake), "--expect", str(ok_expect)])
        assert res.returncode == 0, res.stderr
        assert "state ok" in res.stdout, res.stdout
        checks += 1

        bad_expect = root / "bad.tsv"
        bad_expect.write_text(
            f"# lm_md5={'0' * 32} dict_md5={dt_md5}\n", encoding="utf-8"
        )
        res = run(["--cli", str(fake), "--expect", str(bad_expect)])
        assert res.returncode == 0, res.stderr
        assert "state mismatch" in res.stdout, res.stdout
        assert "不可直接对比" in res.stdout, res.stdout
        checks += 1

        res = run(["--cli", str(fake), "--expect", str(bad_expect), "--strict"])
        assert res.returncode == 3, res.stdout
        checks += 1

        no_fp = root / "nofp.tsv"
        no_fp.write_text("# cli snapshot v9.9.9\n", encoding="utf-8")
        res = run(["--cli", str(fake), "--expect", str(no_fp)])
        assert res.returncode == 0 and "state unknown" in res.stdout, res.stdout
        checks += 1

        res = run(["--cli", str(root / "nosuch_cli"), "--expect", str(ok_expect)])
        assert res.returncode == 0 and "state unknown" in res.stdout, res.stdout
        checks += 1

    print(f"CHECK_CLI_DATA_TEST OK ({checks}/5)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
