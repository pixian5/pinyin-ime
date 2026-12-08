#!/usr/bin/env python3
# v0.9.341：阈值分组仍按 CPU model + 核数；host_name 参与“是否同一 sandbox”的
# 匹配标签和同宿优先选样，避免把同类宿主标成 same。
# 默认 relative：同 host_name 优先取最近窗口 p95 中位 × 系数，不足退同宿主键；
# 结果硬封顶绝对上限。
import argparse
import os
import math
import platform
import socket
import statistics
import sys
from pathlib import Path

import perf_thresholds

HISTORY_FIELDS = 15
try:
    _CFG = perf_thresholds.load()
except perf_thresholds.ThresholdError as exc:
    print(f"GATE THRESHOLD FAIL: {exc}", file=sys.stderr)
    raise SystemExit(2)
DEFAULT_MIN_SAMPLES = int(_CFG["min_samples"])
DEFAULT_WINDOW = int(_CFG["window"])
DEFAULT_FACTOR = float(_CFG["relative_factor"])
DEFAULT_CAP_MS = float(_CFG["cap_ms"])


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


def host_key_matches(row) -> bool:
    """history 的 host 指纹必须与 CPU/核数列一致；空指纹是旧行，保留。"""
    fingerprint = row[13].strip()
    if not fingerprint:
        return True
    parts = fingerprint.split("|")
    if len(parts) != 3 or not parts[2].strip():
        return False
    return (
        normalize_cpu(parts[0]) == normalize_cpu(row[10].strip())
        and parts[1].strip() == row[11].strip()
    )


def latest_key(rows, env, current_key):
    """返回该 env 最近的宿主类别；当前宿主匹配时优先当前。"""
    env_rows = [r for r in rows if r[7] == env and r[10].strip() and r[11].strip()]
    if env_rows and row_key(env_rows[-1]) == current_key:
        return current_key
    if env_rows:
        return row_key(env_rows[-1])
    return current_key


def pick(rows, env, key, host, abs_ms, factor, cap_ms, window, min_samples, fallback_key=""):
    """同 host_name 优先，再同宿主键，最后同 env 最近宿主 bootstrap。

    阈值仍按 CPU|核数 分组；host_name 只决定选样优先级和匹配标签：
    - same：当前 host_name 有足够样本，阈值用它；
    - same-key：host_name 样本不足，但同 CPU|核数 有足够样本；
    - latest：当前宿主键样本不足，借同 env 最近宿主；借来的 relative 不得低于当前 env 的 abs，
  否则新宿主第一次 bootstrap 会被旧宿主更低的 p95 误判为回归。
    - none：没有可用历史，走绝对阈值。
    """
    def values_for(k, only_host=None):
        out = []
        p50 = []
        last = 0.0
        last_p50 = 0.0
        for row in rows:
            if row[7] != env or row_key(row) != k:
                continue
            if not host_key_matches(row):
                continue
            if only_host is not None and row[12].strip() != only_host:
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

    if host:
        host_vals, host_latest, host_p50s, host_latest_p50 = values_for(key, host)
    else:
        host_vals, host_latest, host_p50s, host_latest_p50 = [], 0.0, [], 0.0
    key_vals, key_latest, key_p50s, key_latest_p50 = values_for(key)
    # host-samples 打印本次实际选样数：same 时为同宿样本，same-key/latest 为同 key 样本。
    same_n = len(key_vals)
    vals, latest, p50s, latest_p50 = key_vals, key_latest, key_p50s, key_latest_p50
    match = "same-key" if key_vals else "none"
    if len(host_vals) >= min_samples:
        vals, latest, p50s, latest_p50 = host_vals, host_latest, host_p50s, host_latest_p50
        match = "same"
        same_n = len(host_vals)
    elif len(key_vals) >= min_samples:
        match = "same-key"
    elif fallback_key and fallback_key != key:
        fvals, flatest, fp50s, flatest_p50 = values_for(fallback_key)
        if len(fvals) >= min_samples:
            vals, latest, p50s, latest_p50 = fvals, flatest, fp50s, flatest_p50
            match = "latest"
    if len(vals) >= min_samples:
        rel = math.ceil(min(cap_ms, statistics.median(vals) * factor) * 10) / 10
        # latest 借的是同 env 最近宿主，不能比当前 env 的 abs 更紧；
        # 否则新宿主第一次 bootstrap 会被旧宿主更低的 p95 误判为回归。
        if match == "latest" and rel < abs_ms:
            return (round(min(abs_ms, cap_ms), 1), "abs", same_n, latest, match,
                    statistics.median(p50s) if p50s else 0.0)
        return (rel, "relative", same_n, latest, match,
                statistics.median(p50s) if p50s else 0.0)
    # 绝对回退也必须守住 cap，不能让任何 env 的回退绕过统一上限。
    return (round(min(abs_ms, cap_ms), 1), "abs", same_n, latest, "none",
            statistics.median(p50s) if p50s else 0.0)



def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--env", choices=("local", "ci"), required=True)
    ap.add_argument("--history", required=True)
    ap.add_argument("--abs", type=float, default=float(_CFG["local_abs_ms"]))
    ap.add_argument("--abs-ci", type=float, default=float(_CFG["ci_abs_ms"]))
    ap.add_argument("--factor", type=float, default=DEFAULT_FACTOR)
    ap.add_argument("--cap", type=float, default=DEFAULT_CAP_MS)
    ap.add_argument("--window", type=int, default=DEFAULT_WINDOW)
    ap.add_argument("--min-samples", type=int, default=DEFAULT_MIN_SAMPLES)
    ap.add_argument("--cpu", default="")
    ap.add_argument("--cores", type=int, default=0)
    ap.add_argument("--host", default="", help=argparse.SUPPRESS)
    ap.add_argument("--mode", choices=("relative", "abs"), default="relative")
    args = ap.parse_args()
    if args.factor <= 1.0:
        print("GATE THRESHOLD FAIL: factor 必须 >1", file=sys.stderr)
        raise SystemExit(2)
    if args.cap <= 0:
        print("GATE THRESHOLD FAIL: cap 必须 >0", file=sys.stderr)
        raise SystemExit(2)
    if args.abs <= 0 or args.abs > args.cap:
        print("GATE THRESHOLD FAIL: abs 必须在 (0, cap] 内", file=sys.stderr)
        raise SystemExit(2)
    if args.abs_ci <= 0 or args.abs_ci > args.cap:
        print("GATE THRESHOLD FAIL: abs-ci 必须在 (0, cap] 内", file=sys.stderr)
        raise SystemExit(2)

    rows = read_rows(Path(args.history))
    cpu = args.cpu or cpu_model()
    cores = args.cores or cpu_cores()
    host = args.host or host_name()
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
        local_host = host if args.env == "local" else ""
        ci_host = host if args.env == "ci" else ""
        local_thr, local_mode, local_n, local_p95, local_match, local_p50 = pick(
            rows, "local", local_key, local_host, args.abs, args.factor, args.cap,
            args.window, args.min_samples, local_fallback)
        ci_thr, ci_mode, ci_n, ci_p95, ci_match, ci_p50 = pick(
            rows, "ci", ci_key, ci_host, args.abs_ci, args.factor, args.cap,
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
