#!/usr/bin/env python3
"""gate-calib.py 的自测：中位/CV、JSON、失败、用例不足、TSV 追加、版本读取。"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-calib.py")

FAKE = """#!/usr/bin/env python3
import os
import sys
from pathlib import Path

if "--version" in sys.argv:
    print("pinyin_ime_cli 0.9.399")
    raise SystemExit(0)

if "--bench-loop" not in sys.argv:
    print("bad args", file=sys.stderr)
    raise SystemExit(2)

if not Path("bench/perf/cases.txt").is_file() or not Path("data").is_symlink():
    print("workdir missing", file=sys.stderr)
    raise SystemExit(2)

if os.environ.get("FAKE_CALIB_NO_OUTPUT") == "1":
    print("nothing useful", file=sys.stderr)
    raise SystemExit(0)

counter = Path("fake_counter")
i = int(counter.read_text()) if counter.exists() else 0
counter.write_text(str(i + 1))
type_ms = 10.0 + 0.1 * i
cand_ms = 1.0 + 0.01 * i
print(f"PERF(SPLIT): type p50 {type_ms:.3f}ms | candidates p50 {cand_ms:.3f}ms | ratio 0.1")
"""


def write_fake(directory: Path) -> Path:
    path = directory / "fake-cli"
    path.write_text(FAKE, encoding="utf-8")
    path.chmod(0o755)
    return path


def write_cases(directory: Path, count: int) -> Path:
    perf = directory / "bench" / "perf"
    perf.mkdir(parents=True, exist_ok=True)
    path = perf / "cases.txt"
    path.write_text("\n".join(f"case{i}" for i in range(count)) + "\n", encoding="utf-8")
    return path


def run(args: list[str], env: dict[str, str] | None = None, cwd: Path | None = None) -> subprocess.CompletedProcess:
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        text=True, capture_output=True, env=full_env, cwd=cwd,
    )


def main() -> int:
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            raise AssertionError(message)

    with tempfile.TemporaryDirectory() as name:
        root = Path(name)
        cli = write_fake(root)
        cases = write_cases(root, 70)
        data = root / "data"
        data.mkdir()

        proc = run([
            "--cli", str(cli), "--reps", "5", "--loop", "40",
            "--cases", str(cases), "--data", str(data), "--json",
            "--phase", "pre", "--run-id", "12345", "--run-attempt", "2",
        ])
        expect(proc.returncode == 0, f"正常路径 rc {proc.returncode}: {proc.stderr}")
        payload = json.loads(proc.stdout)
        expect(payload["cli_version"] == "0.9.399", "版本号解析")
        expect(payload["reps"] == 5 and payload["loop"] == 40, "reps/loop 透传")
        expect(payload["phase"] == "pre" and payload["run_id"] == "12345", "phase/run_id 透传")
        expect(payload["run_attempt"] == "2", "run_attempt 透传")
        expect(payload["host"] and payload["cpu_model"] and payload["cores"] >= 1, "host 元数据")
        expect(11.2 <= payload["total"]["median"] <= 11.3, "total 中位")
        expect(payload["total"]["max"] > payload["total"]["min"], "极差")
        expect(0 < payload["total"]["cv"] < 5, "CV 合理")
        # 相对 CLI：调用方 cwd 是 root，脚本内部会切到临时 cwd；必须先把相对路径解析成绝对路径。
        proc = run([
            "--cli", "fake-cli", "--reps", "2", "--loop", "40",
            "--cases", "bench/perf/cases.txt", "--data", "data",
        ], cwd=root)
        expect(proc.returncode == 0, f"相对 CLI 路径 rc {proc.returncode}: {proc.stderr}")


        # 单次失败：输出缺 PERF(SPLIT) 时退出 1，不静默给 0。
        proc = run([
            "--cli", str(cli), "--reps", "2", "--loop", "40",
            "--cases", str(cases), "--data", str(data),
        ], env={"FAKE_CALIB_NO_OUTPUT": "1"})
        expect(proc.returncode == 1, "无输出必须退出 1")

        # 用例不足：20 条预热 + loop 不能超过实际条数，退出 2。
        short_root = root / "short"
        short_root.mkdir()
        short_cases = write_cases(short_root, 10)
        proc = run([
            "--cli", str(cli), "--reps", "2", "--loop", "40",
            "--cases", str(short_cases), "--data", str(data),
        ])
        expect(proc.returncode == 2, "用例不足必须退出 2")

        # --out 追加表头与一行，字段可被 awk 读；v0.9.402 起带 phase/run_id/host 元数据。
        out = root / "calib.tsv"
        proc = run([
            "--cli", str(cli), "--reps", "2", "--loop", "40",
            "--cases", str(cases), "--data", str(data), "--out", str(out),
            "--phase", "post", "--run-id", "999", "--run-attempt", "2",
        ])
        expect(proc.returncode == 0, f"--out rc {proc.returncode}: {proc.stderr}")
        lines = out.read_text(encoding="utf-8").splitlines()
        expect(lines[0].startswith("timestamp\tcli_version\tphase\trun_id\trun_attempt"), "TSV 表头")
        expect(len(lines) == 2 and lines[1].count("\t") == 15, "TSV 一行十六列")
        fields = lines[1].split("\t")
        expect(fields[2] == "post" and fields[3] == "999", "TSV phase/run_id")
        expect(fields[4] == "2", "TSV run_attempt")
        expect(fields[5] and fields[6] and fields[7].isdigit(), "TSV host 元数据")

        # 非法 attempt：只接受正整数或 -，退出 2（0 也不是正整数）。
        for bad_attempt in ("a2", "0"):
            proc = run([
                "--cli", str(cli), "--reps", "2", "--loop", "40",
                "--cases", str(cases), "--data", str(data), "--run-attempt", bad_attempt,
            ])
            expect(proc.returncode == 2, f"非法 run_attempt {bad_attempt} 退出 2")

        # CLI 缺失/不可执行：退出 2，不抛 traceback。
        proc = run([
            "--cli", str(root / "missing"), "--reps", "2", "--loop", "40",
            "--cases", str(cases), "--data", str(data),
        ])
        expect(proc.returncode == 2, "CLI 缺失退出 2")

    print(f"GATE_CALIB_TEST {checks}/{checks}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
