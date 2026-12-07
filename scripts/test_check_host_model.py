#!/usr/bin/env python3
"""check_host_model.py 的正例/负例自测。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_host_model.py")


def make_proc(root: Path, *, cpu: str = "Test CPU", cores: int = 2, mem: str = "1024 kB",
              uptime: str = "100.00 50.00") -> Path:
    root.mkdir(parents=True)
    proc = root / "proc"
    proc.mkdir()
    lines = []
    for index in range(cores):
        lines.extend([f"processor\t: {index}", f"model name\t: {cpu}"])
    (proc / "cpuinfo").write_text("\n".join(lines) + "\n", encoding="utf-8")
    (proc / "meminfo").write_text(f"MemTotal:        {mem}\n", encoding="utf-8")
    (proc / "uptime").write_text(f"{uptime}\n", encoding="utf-8")
    return proc


def run(proc: Path, *extra: str, cores: str = "2", boot: str = "100.5") -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable, str(SCRIPT),
            "--cpu", "Test CPU", "--cores", cores, "--mem", "1024 kB",
            "--proc", str(proc), "--boot-uptime", boot,
            *extra,
        ],
        capture_output=True,
        text=True,
        check=False,
    )


def main() -> int:
    cases: list[tuple[str, Path, list[str], str, str, int, str]] = []
    with tempfile.TemporaryDirectory(prefix="host-model-test-") as td:
        root = Path(td)
        cases.append(("valid", make_proc(root / "valid"), [], "2", "100.5", 0, "HOST_MODEL OK"))
        cases.append(("stale_proc", make_proc(root / "stale"), [], "2", "1000", 2, "静态副本"))
        cases.append(("cpu_mismatch", make_proc(root / "cpu", cpu="Other CPU"), [], "2", "100.5", 2, "CPU 型号不一致"))
        cases.append(("expect_cpu", make_proc(root / "expect"), ["--expect-cpu", "Other CPU"], "2", "100.5", 2, "期望 CPU"))
        cases.append(("host_fp", make_proc(root / "fp"), ["--host-fp", "Other CPU|2|1024 kB"], "2", "100.5", 2, "host 指纹 CPU"))
        cases.append(("cores_over", make_proc(root / "cores"), [], "3", "100.5", 2, "大于 cpuinfo"))
        passed = 0
        for name, proc, extra, cores, boot, want_rc, want_text in cases:
            result = run(proc, *extra, cores=cores, boot=boot)
            text = result.stdout + result.stderr
            ok = result.returncode == want_rc and want_text in text
            print(f"{'PASS' if ok else 'FAIL'} {name} rc={result.returncode}")
            if not ok:
                print(text)
            passed += int(ok)
    print(f"HOST_MODEL_TEST {'OK' if passed == len(cases) else 'FAIL'} ({passed}/{len(cases)})")
    return 0 if passed == len(cases) else 1


if __name__ == "__main__":
    sys.exit(main())
