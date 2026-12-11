#!/usr/bin/env python3
"""test_gate_data_ab.py — gate_data_ab.py 的自测（v0.9.388）。

覆盖七种情形：解析 GATE STABLE 行、差值百分比（含除零）、非法 --modes、
--samples 过小、CLI 不存在、**pin 没生效**（两种口径加载同一份数据必须报错，
否则会拿同一套数据跑两遍还报「无差异」）。全部不碰 chroot、sudo、真实门禁。
"""

from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "gate_data_ab.py"

spec = importlib.util.spec_from_file_location("gate_data_ab", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

SAMPLE = (
    "GATE STABLE | path full | runs 10 | warmup 1 | p95-range 3.339-3.598 | over-thr 0/10 | "
    "median 3.439 | mean 3.441 | cv 2.82% | env local | mode ratio | host-match y | thr 3.574 | "
    "cpu 1 | ratio 1.107 | baseline 3.108 (cpu-group) | fails 0 | fast-p50 2.223 | "
    "batch-p50 2.223 | batch-p95 3.117 | gate ok | history off"
)


def run(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *args], text=True, capture_output=True)


def main() -> int:
    checks = 0

    fields = mod.parse_stable_line(SAMPLE)
    assert fields["median"] == "3.439", fields
    checks += 1
    assert fields["gate"] == "ok" and fields["history"] == "off", fields
    checks += 1
    assert fields["fast-p50"] == "2.223" and fields["baseline"] == "3.108 (cpu-group)", fields
    checks += 1

    assert mod.pct(3.438, 3.566) == "-3.6%", mod.pct(3.438, 3.566)
    checks += 1
    assert mod.pct(1.0, 0.0) == "-", mod.pct(1.0, 0.0)
    checks += 1

    proc = run(["--modes", "host,chroot,prod"])
    assert proc.returncode == 2 and "--modes" in proc.stderr, proc
    checks += 1

    proc = run(["--samples", "2"])
    assert proc.returncode == 2 and "--samples" in proc.stderr, proc
    checks += 1

    with tempfile.TemporaryDirectory() as td:
        missing = Path(td) / "nope.sh"
        proc = run(["--cli", str(missing)])
        assert proc.returncode == 2 and "rebuild_gate_cli.sh" in proc.stderr, proc
        checks += 1

        # 假 CLI：两种口径都报同一份 lm/dict ⇒ pin 没生效，必须拒绝开跑
        fake = Path(td) / "fake_cli.sh"
        fake.write_text(
            "#!/bin/bash\n"
            'echo \'{"lm_path": "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm",'
            ' "dict_path": "/usr/share/libime/sc.dict"}\'\n',
            encoding="utf-8",
        )
        fake.chmod(0o755)
        proc = run(["--cli", str(fake)])
        assert proc.returncode == 2 and "没生效" in proc.stderr, proc
        checks += 1

    print(f"GATE_DATA_AB_TEST OK ({checks}/{checks})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
