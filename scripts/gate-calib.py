#!/usr/bin/env python3
"""
gate-calib.py — 门禁固定微基准标定探针（只读，不写仓库 history/趋势）。

背景（0.9.398 收尾）：
  D（同 run 固定微基准标定）一直卡在两个问题上：跑一次还是每个 gate 样本前后各跑一次？
  现有 history 没有「这次样本当时的机器速度」，无法回答。本脚本先用 CLI 自带的
  `--bench-loop` 做固定工作量探针：在临时目录里跑（临时 history 随目录删除，绝不污染
  仓库 `bench/perf-history.tsv`），重复 N 次，给出 type/candidates p50 中位、极差和 CV。

  这是测量工具，不参与门禁判定，也不改阈值；D 是否接入、标定频率仍由用户拍板。
  默认 `--loop 100` 吃 100 条固定用例，单次约 0.4s，5 次约 3s；loop 越大越稳但越慢。

用法：
  python3 scripts/gate-calib.py
  python3 scripts/gate-calib.py --reps 7 --loop 100
  python3 scripts/gate-calib.py --json
  python3 scripts/gate-calib.py --cli /tmp/pinyin_ime_cli.sh --out bench/perf-calib.tsv
  python3 scripts/gate-calib.py --run-id 12345 --run-attempt 2 --out perf-calib-12345-a2.tsv
  （0.9.412 起 TSV 16 列，第 5 列 run_attempt；本机/旧行为 -）
退出码：0 正常；1 CLI 运行/解析失败；2 参数或用例不足。
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_CASES = REPO / "bench" / "perf" / "cases.txt"
DEFAULT_DATA = REPO / "data"
def _repo_root() -> str:
    from pathlib import Path
    return str(Path(__file__).resolve().parent.parent)


# v0.9.575：先找仓库内 build/（rebuild_gate_cli.sh 持久写一份），再回落 /tmp（会被清）。
def _default_cli() -> str:
    persist = _repo_root() + "/build/pinyin_ime_cli.sh"
    import os
    if os.access(persist, os.X_OK):
        return persist
    return "/tmp/pinyin_ime_cli.sh"


DEFAULT_CLI = _default_cli()
VERSION_FILE = REPO / "VERSION"

SPLIT_RE = re.compile(
    r"PERF\(SPLIT\):\s*type p50\s+([0-9.]+)ms\s*"
    r"\| candidates p50\s+([0-9.]+)ms"
)
VERSION_RE = re.compile(r"([0-9]+(?:\.[0-9]+)+)")


def cli_version(cli: Path, timeout: int) -> str:
    """读 CLI 自己报的版本，避免拿旧二进制测新代码。"""
    proc = subprocess.run(
        [str(cli), "--version"], text=True, capture_output=True, timeout=timeout
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"CLI --version 退出 {proc.returncode}: {(proc.stderr or proc.stdout).strip()}"
        )
    match = VERSION_RE.search(proc.stdout)
    if not match:
        raise RuntimeError(f"CLI --version 无版本号: {proc.stdout.strip()!r}")
    return match.group(1)


def prepare_workdir(root: Path, cases: Path, data: Path) -> None:
    """临时 cwd 只放 cases 和 data 软链；history 由 CLI 写在这里，随目录删除。"""
    perf = root / "bench" / "perf"
    perf.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(cases, perf / "cases.txt")
    link = root / "data"
    if link.exists() or link.is_symlink():
        link.unlink()
    link.symlink_to(data.resolve(), target_is_directory=True)


def run_once(cli: Path, loop: int, root: Path, timeout: int) -> tuple[float, float]:
    env = os.environ.copy()
    # bench-loop 本身不认这个开关，但显式关掉门禁写盘意图，避免未来耦合时误写。
    env["PINYIN_IME_GATE_HISTORY"] = "0"
    proc = subprocess.run(
        [str(cli), "--bench-loop", str(loop)],
        cwd=root,
        env=env,
        text=True,
        capture_output=True,
        timeout=timeout,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"--bench-loop 退出 {proc.returncode}: {(proc.stderr or proc.stdout).strip()[-300:]}"
        )
    match = SPLIT_RE.search(proc.stdout)
    if not match:
        raise RuntimeError(f"--bench-loop 输出缺 PERF(SPLIT): {proc.stdout.strip()[-300:]!r}")
    return float(match.group(1)), float(match.group(2))


def stats(values: list[float]) -> dict[str, float]:
    ordered = sorted(values)
    median = statistics.median(ordered)
    cv = 0.0
    if len(ordered) > 1 and median > 0:
        cv = statistics.stdev(ordered) / median * 100.0
    return {
        "median": median,
        "min": ordered[0],
        "max": ordered[-1],
        "cv": cv,
    }


def host_info() -> tuple[str, str, int]:
    """记录探针跑在哪台机器上；TSV 只要求可读，不参与门禁判定。"""
    host = (platform.node() or "-").strip() or "-"
    model = ""
    try:
        for line in Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace").splitlines():
            if line.lower().startswith("model name"):
                model = line.split(":", 1)[1].strip()
                break
    except OSError:
        pass
    if not model:
        model = (platform.processor() or platform.machine() or "-").strip() or "-"
    try:
        cores = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cores = os.cpu_count() or 1
    return host, model, max(1, cores)


def tsv_field(value: object) -> str:
    """TSV 单元格不能带 tab/换行；主机名/CPU 型号来自系统，仍需归一。"""
    return " ".join(str(value).replace("\t", " ").replace("\n", " ").split())


def append_out(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # v0.9.402：加 phase/run_id/host 元数据，CI 每个 run 落一份 artifact 即可直接配对。
    # v0.9.412：第 5 列补 run_attempt，重跑的两份探针才能与 history 的 a1/a2 精确对齐。
    header = (
        "timestamp\tcli_version\tphase\trun_id\trun_attempt\thost_name\tcpu_model\tcores\t"
        "reps\tloop\ttotal_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\t"
        "type_med_ms\tcand_med_ms\n"
    )
    if not path.exists():
        path.write_text(header, encoding="utf-8")
    row = [
        payload["timestamp"],
        payload["cli_version"],
        payload["phase"],
        payload["run_id"],
        payload["run_attempt"],
        payload["host"],
        payload["cpu_model"],
        str(payload["cores"]),
        str(payload["reps"]),
        str(payload["loop"]),
        f"{payload['total']['median']:.3f}",
        f"{payload['total']['min']:.3f}",
        f"{payload['total']['max']:.3f}",
        f"{payload['total']['cv']:.2f}",
        f"{payload['type']['median']:.3f}",
        f"{payload['candidates']['median']:.3f}",
    ]
    with path.open("a", encoding="utf-8") as handle:
        handle.write("\t".join(tsv_field(value) for value in row) + "\n")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="门禁固定微基准标定探针（只读，不写仓库 history）"
    )
    parser.add_argument("--cli", default=os.environ.get("PINYIN_IME_CLI", DEFAULT_CLI))
    parser.add_argument("--reps", type=int, default=5, help="重复次数，默认 5")
    parser.add_argument("--loop", type=int, default=100, help="每次 bench-loop 用例数，默认 100")
    parser.add_argument("--cases", default=str(DEFAULT_CASES))
    parser.add_argument("--data", default=str(DEFAULT_DATA))
    parser.add_argument("--timeout", type=int, default=120, help="单次超时秒数，默认 120")
    parser.add_argument("--phase", choices=("pre", "post", "single"), default="single",
                        help="这次探针在 gate 前/后；CI 用 pre/post，默认 single")
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", "-"),
                        help="CI run id；默认取 GITHUB_RUN_ID，没有则 -")
    parser.add_argument("--run-attempt", default=os.environ.get("GITHUB_RUN_ATTEMPT", "-"),
                        help="CI run attempt；默认取 GITHUB_RUN_ATTEMPT，没有则 -")
    parser.add_argument("--json", action="store_true", help="输出 JSON")
    parser.add_argument("--out", default="", help="追加一行 TSV（默认不写文件）")
    args = parser.parse_args(argv)

    if args.reps < 2 or args.reps > 50:
        print("gate-calib: --reps 必须在 2..50", file=sys.stderr)
        return 2
    if args.loop < 1 or args.loop > 200:
        print("gate-calib: --loop 必须在 1..200", file=sys.stderr)
        return 2
    run_attempt = tsv_field(args.run_attempt) or "-"
    if run_attempt != "-" and not re.fullmatch(r"[1-9][0-9]*", run_attempt):
        print(f"gate-calib: --run-attempt 必须是正整数或 -（得到 {args.run_attempt}）", file=sys.stderr)
        return 2

    # 相对路径必须先按调用方 cwd 解析成绝对路径：后面 subprocess 会切到临时 cwd，
    # 否则 `--cli cpp/build/pinyin_ime_cli` 在临时目录里会变成 FileNotFoundError。
    cli = Path(args.cli).expanduser()
    if not cli.is_absolute():
        cli = (Path.cwd() / cli).resolve()
    if not cli.is_file() or not os.access(cli, os.X_OK):
        print(f"gate-calib: CLI 不可执行: {cli}", file=sys.stderr)
        return 2
    cases = Path(args.cases).expanduser()
    if not cases.is_absolute():
        cases = (Path.cwd() / cases).resolve()
    data = Path(args.data).expanduser()
    if not data.is_absolute():
        data = (Path.cwd() / data).resolve()
    if not cases.is_file() or not data.is_dir():
        print("gate-calib: cases/data 不存在", file=sys.stderr)
        return 2
    case_count = sum(
        1
        for line in cases.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    )
    # CLI 固定预热 20 条，再顺序取 loop 条，二者之和不能超过用例数。
    if case_count < 20 + args.loop:
        print(
            f"gate-calib: 用例不足，需要 {20 + args.loop} 条，实际 {case_count}",
            file=sys.stderr,
        )
        return 2

    try:
        version = cli_version(cli, args.timeout)
    except (RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"gate-calib: {exc}", file=sys.stderr)
        return 1

    totals: list[float] = []
    types: list[float] = []
    cands: list[float] = []
    try:
        with tempfile.TemporaryDirectory(prefix="pinyin-calib-") as name:
            root = Path(name)
            prepare_workdir(root, cases, data)
            for _ in range(args.reps):
                type_ms, cand_ms = run_once(cli, args.loop, root, args.timeout)
                types.append(type_ms)
                cands.append(cand_ms)
                totals.append(type_ms + cand_ms)
    except (RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"gate-calib: {exc}", file=sys.stderr)
        return 1

    host, cpu_model, cores = host_info()
    payload = {
        "timestamp": datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds"),
        "cli_version": version,
        "phase": args.phase,
        "run_id": tsv_field(args.run_id),
        "run_attempt": run_attempt,
        "host": host,
        "cpu_model": cpu_model,
        "cores": cores,
        "reps": args.reps,
        "loop": args.loop,
        "total": stats(totals),
        "type": stats(types),
        "candidates": stats(cands),
        "raw_total": totals,
    }
    if args.out:
        append_out(Path(args.out).expanduser(), payload)
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
    else:
        total = payload["total"]
        print(
            f"CALIB | cli {version} | phase {args.phase} | run {payload['run_id']} | "
            f"attempt {payload['run_attempt']} | "
            f"reps {args.reps} | loop {args.loop} | "
            f"total-p50 med {total['median']:.3f}ms range {total['min']:.3f}-"
            f"{total['max']:.3f} (cv {total['cv']:.2f}%) | "
            f"type-p50 med {payload['type']['median']:.3f}ms | "
            f"cand-p50 med {payload['candidates']['median']:.3f}ms | history off"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
