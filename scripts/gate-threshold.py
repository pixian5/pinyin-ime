#!/usr/bin/env python3
# v0.9.308：按宿主类别计算 portable decode 阈值。
# 宿主类别 = CPU model + 核数；hostname 只做审计，不参与分组。
# 默认 relative：最近窗口内同宿主中位 p95 × 系数，并硬封顶绝对上限。
import argparse
import os
import math
import platform
import socket
import statistics
import sys
from pathlib import Path

HISTORY_FIELDS = 13
DEFAULT_MIN_SAMPLES = 3
DEFAULT_WINDOW = 10
DEFAULT_FACTOR = 1.25
DEFAULT_CAP_MS = 4.0


def cpu_model() -> str:
    try:
        for line in Path("/proc/cpuinfo").read_text(errors="replace").splitlines():
            if line.lower().startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor().strip()


def cpu_cores() -> int:
    # 与 Node os.cpus().length 对齐：数 /proc/cpuinfo 的逻辑 processor，
    # 不用 os.cpu_count()/sched_getaffinity（taskset -c 1 或容器 quota 会把它压成 1）。
    try:
        n = sum(1 for line in Path("/proc/cpuinfo").read_text(errors="replace").splitlines()
                if line.startswith("processor"))
        if n:
            return n
    except OSError:
        pass
    try:
        return len(os.sched_getaffinity(0)) or 1
    except AttributeError:
        return os.cpu_count() or 1


def host_name() -> str:
    return socket.gethostname()


def read_rows(path: Path):
    rows = []
    if not path.exists():
        return rows
    for line in path.read_text(errors="replace").splitlines():
        if not line or line.startswith("timestamp\t"):
            continue
        cols = line.split("\t")
        if len(cols) < 10:
            continue
        if len(cols) < HISTORY_FIELDS:
            cols += [""] * (HISTORY_FIELDS - len(cols))
        if cols[2] not in ("decode-gate", "decode-ci"):
            continue
        try:
            p95 = float(cols[4])
        except ValueError:
            continue
        if p95 <= 0:
            continue
        rows.append(cols)
    return rows


def normalize_cpu(cpu: str) -> str:
    s = cpu.lower()
    for token in ("(r)", "(tm)", "cpu", "processor", "64-core", "32-core", "16-core"):
        s = s.replace(token, " ")
    return " ".join(s.split())


def row_key(row) -> str:
    return f"{normalize_cpu(row[10].strip())}|{row[11].strip()}"


def latest_key(rows, env, current_key):
    """返回该 env 最近的宿主类别；当前宿主匹配时优先当前。"""
    env_rows = [r for r in rows if r[7] == env and r[10].strip() and r[11].strip()]
    if env_rows and row_key(env_rows[-1]) == current_key:
        return current_key
    if env_rows:
        return row_key(env_rows[-1])
    return current_key


def pick(rows, env, key, abs_ms, factor, cap_ms, window, min_samples, fallback_key=""):
    """同宿主优先；新宿主没有 3 条历史时，用同 env 最近宿主做 bootstrap。"""
    def values_for(k):
        out = []
        p50 = []
        last = 0.0
        last_p50 = 0.0
        for row in rows:
            if row[7] != env or row_key(row) != k:
                continue
            out.append(float(row[4]))
            last = float(row[4])
            try:
                v50 = float(row[3])
            except ValueError:
                v50 = 0.0
            if v50 > 0:
                p50.append(v50)
                last_p50 = v50
        return out[-window:], last, p50[-window:], last_p50

    vals, latest, p50s, latest_p50 = values_for(key)
    same_n = len(vals)
    match = "same"
    if len(vals) < min_samples and fallback_key and fallback_key != key:
        fvals, flatest, fp50s, flatest_p50 = values_for(fallback_key)
        if len(fvals) >= min_samples:
            vals, latest, p50s, latest_p50 = fvals, flatest, fp50s, flatest_p50
            match = "latest"
    if len(vals) >= min_samples:
        return (math.ceil(min(cap_ms, statistics.median(vals) * factor) * 10) / 10,
                "relative", same_n, latest, match,
                statistics.median(p50s) if p50s else 0.0)
    # 绝对回退也必须守住绝对上限，不能让 5.1 的 CI 回退绕过 4.0。
    return (round(min(abs_ms, cap_ms), 1), "abs", same_n, latest, "none",
            statistics.median(p50s) if p50s else 0.0)



def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--env", choices=("local", "ci"), required=True)
    ap.add_argument("--history", required=True)
    ap.add_argument("--abs", type=float, default=3.3)
    ap.add_argument("--abs-ci", type=float, default=5.1)
    ap.add_argument("--factor", type=float, default=DEFAULT_FACTOR)
    ap.add_argument("--cap", type=float, default=DEFAULT_CAP_MS)
    ap.add_argument("--window", type=int, default=DEFAULT_WINDOW)
    ap.add_argument("--min-samples", type=int, default=DEFAULT_MIN_SAMPLES)
    ap.add_argument("--cpu", default="")
    ap.add_argument("--cores", type=int, default=0)
    ap.add_argument("--mode", choices=("relative", "abs"), default="relative")
    args = ap.parse_args()
    if args.factor <= 1.0:
        raise SystemExit("GATE THRESHOLD FAIL: factor 必须 >1")
    if args.cap <= 0:
        raise SystemExit("GATE THRESHOLD FAIL: cap 必须 >0")

    rows = read_rows(Path(args.history))
    cpu = args.cpu or cpu_model()
    cores = args.cores or cpu_cores()
    host = host_name()
    current_key = f"{normalize_cpu(cpu)}|{cores}"
    local_key = current_key if args.env == "local" else latest_key(rows, "local", current_key)
    ci_key = current_key if args.env == "ci" else latest_key(rows, "ci", current_key)

    if args.mode == "abs":
        local_thr, local_mode, local_n, local_p95, local_match = round(min(args.abs, args.cap), 1), "abs", 0, 0.0, "none"
        ci_thr, ci_mode, ci_n, ci_p95, ci_match = round(min(args.abs_ci, args.cap), 1), "abs", 0, 0.0, "none"
        local_p50 = ci_p50 = 0.0
    else:
        local_fallback = latest_key(rows, "local", local_key)
        ci_fallback = latest_key(rows, "ci", ci_key)
        local_thr, local_mode, local_n, local_p95, local_match, local_p50 = pick(
            rows, "local", local_key, args.abs, args.factor, args.cap,
            args.window, args.min_samples, local_fallback)
        ci_thr, ci_mode, ci_n, ci_p95, ci_match, ci_p50 = pick(
            rows, "ci", ci_key, args.abs_ci, args.factor, args.cap,
            args.window, args.min_samples, ci_fallback)

    mode = local_mode if args.env == "local" else ci_mode
    thr = local_thr if args.env == "local" else ci_thr
    current_match = local_match if args.env == "local" else ci_match
    host_key_ok = "y" if cpu and cores and host else "n"
    # 输出固定 tab 分隔；CPU model 含空格，shell 必须用 IFS=$'\t' 读取。
    print("\t".join([
        f"{thr:.1f}", mode, host_key_ok,
        f"{local_thr:.1f}", f"{ci_thr:.1f}",
        f"{local_p95:.3f}", f"{ci_p95:.3f}",
        str(local_n), str(ci_n),
        cpu, str(cores), host, current_match,
        f"{local_p50:.3f}", f"{ci_p50:.3f}",
    ]))


if __name__ == "__main__":
    main()
