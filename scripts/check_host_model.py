#!/usr/bin/env python3
"""机型校验：采样前确认 /proc 里的 CPU/核数/内存与当前机型一致。

背景：chroot 里的 /proc 可能是静态副本，曾把 9Y24 误报成 9Y25，导致
host-key 阈值匹配到另一台宿主，产生假失败。这里做三件事：

1. /proc/cpuinfo 的 model name 与传入 CPU 完全一致；
2. /proc/meminfo 的 MemTotal 与传入内存一致；
3. /proc/uptime 与内核 CLOCK_BOOTTIME 的偏差不超过阈值；静态 /proc
   副本会明显偏离真实开机时长，直接拒绝采样。

可选 --expect-cpu/--expect-cores（或环境变量 PINYIN_IME_EXPECT_CPU/
PINYIN_IME_EXPECT_CORES）用于把机型钉死；CI 可据此防止宿主漂移。
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import time
from pathlib import Path

DEFAULT_MAX_UPTIME_SKEW = 120.0


def normalize(value: str) -> str:
    """统一大小写与空白，避免 awk/sed 多空格造成假不一致。"""
    return " ".join(value.strip().lower().split())


def fail(message: str) -> "None":
    print(f"HOST_MODEL FAIL: {message}", file=sys.stderr)
    raise SystemExit(2)


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        fail(f"无法读取 {path}: {exc}")


def cpuinfo_model(text: str) -> str:
    match = re.search(r"^model name\s*:\s*(.+)$", text, re.MULTILINE)
    return match.group(1).strip() if match else ""


def cpuinfo_processors(text: str) -> int:
    return sum(1 for line in text.splitlines() if line.startswith("processor"))


def memtotal(text: str) -> str:
    match = re.search(r"^MemTotal:\s*(.+)$", text, re.MULTILINE)
    return " ".join(match.group(1).split()) if match else ""


def uptime_seconds(text: str) -> float:
    try:
        first = text.split()[0]
        return float(first)
    except (IndexError, ValueError):
        fail(f"/proc/uptime 内容非法: {text!r}")


def kernel_boottime() -> float | None:
    """返回内核真实开机时长；非 Linux 或缺少 CLOCK_BOOTTIME 时返回 None。"""
    if not hasattr(time, "CLOCK_BOOTTIME"):
        return None
    try:
        return time.clock_gettime(time.CLOCK_BOOTTIME)
    except OSError:
        return None


def main() -> int:
    parser = argparse.ArgumentParser(description="采样前机型校验")
    parser.add_argument("--cpu", default="", help="/proc/cpuinfo 的 model name；省略则读取 /proc")
    parser.add_argument("--cores", type=int, default=None, help="nproc/逻辑核数；省略则读取 /proc")
    parser.add_argument("--mem", default="", help="/proc/meminfo 的 MemTotal；省略则读取 /proc")
    parser.add_argument("--host-fp", default="", help="history 里的 CPU|核数|MemTotal 指纹")
    parser.add_argument("--proc", default="/proc", help="proc 目录，测试时可指向临时目录")
    parser.add_argument(
        "--boot-uptime",
        type=float,
        default=None,
        help="内核真实开机秒数；省略则读取 CLOCK_BOOTTIME（测试用）",
    )
    parser.add_argument(
        "--max-uptime-skew",
        type=float,
        default=DEFAULT_MAX_UPTIME_SKEW,
        help="允许的 /proc/uptime 与内核开机时长偏差（秒）",
    )
    parser.add_argument(
        "--expect-cpu",
        default=os.environ.get("PINYIN_IME_EXPECT_CPU", ""),
        help="期望 CPU 型号；也可用 PINYIN_IME_EXPECT_CPU",
    )
    parser.add_argument(
        "--expect-cores",
        default=os.environ.get("PINYIN_IME_EXPECT_CORES", ""),
        help="期望逻辑核数；也可用 PINYIN_IME_EXPECT_CORES",
    )
    args = parser.parse_args()

    proc = Path(args.proc)
    cpuinfo_text = read_text(proc / "cpuinfo")
    actual_cpu = cpuinfo_model(cpuinfo_text)
    if not actual_cpu:
        fail(f"{proc / 'cpuinfo'} 里没有 model name")
    cpu = args.cpu.strip() or actual_cpu
    if not cpu or cpu.lower() == "unknown":
        fail("CPU 型号为空或 unknown")
    if normalize(actual_cpu) != normalize(cpu):
        fail(f"CPU 型号不一致: 参数={cpu!r} cpuinfo={actual_cpu!r}")

    processors = cpuinfo_processors(cpuinfo_text)
    cores = args.cores if args.cores is not None else processors
    if cores < 1:
        fail(f"核数非法: {cores}")
    if processors and cores > processors:
        fail(f"核数 {cores} 大于 cpuinfo 逻辑 processor 数 {processors}")

    actual_mem = memtotal(read_text(proc / "meminfo"))
    if not actual_mem:
        fail(f"{proc / 'meminfo'} 里没有 MemTotal")
    mem = " ".join((args.mem.strip() or actual_mem).split())
    if not mem or mem.lower() == "unknown":
        fail("MemTotal 为空或 unknown")
    if normalize(actual_mem) != normalize(mem):
        fail(f"MemTotal 不一致: 参数={mem!r} meminfo={actual_mem!r}")

    fingerprint = args.host_fp.strip() or f"{cpu}|{cores}|{mem}"
    if args.host_fp.strip():
        parts = args.host_fp.split("|")
        if len(parts) != 3:
            fail(f"host 指纹不是 CPU|核数|MemTotal 三段: {args.host_fp!r}")
        fp_cpu, fp_cores, fp_mem = (part.strip() for part in parts)
        if normalize(fp_cpu) != normalize(cpu):
            fail(f"host 指纹 CPU 不一致: {fp_cpu!r} != {cpu!r}")
        if fp_cores != str(cores):
            fail(f"host 指纹核数不一致: {fp_cores!r} != {cores}")
        if normalize(fp_mem) != normalize(mem):
            fail(f"host 指纹 MemTotal 不一致: {fp_mem!r} != {mem!r}")

    if args.expect_cpu.strip() and normalize(args.expect_cpu) != normalize(cpu):
        fail(f"期望 CPU 不匹配: {args.expect_cpu!r} != {cpu!r}")
    if args.expect_cores.strip():
        try:
            expect_cores = int(args.expect_cores)
        except ValueError:
            fail(f"期望核数不是整数: {args.expect_cores!r}")
        if expect_cores != cores:
            fail(f"期望核数不匹配: {expect_cores} != {cores}")

    proc_uptime = uptime_seconds(read_text(proc / "uptime"))
    boot = args.boot_uptime if args.boot_uptime is not None else kernel_boottime()
    if boot is None:
        fail("当前环境没有 CLOCK_BOOTTIME，无法校验 /proc 是否为静态副本")
    skew = abs(proc_uptime - boot)
    if skew > args.max_uptime_skew:
        fail(
            f"/proc/uptime 与内核开机时长偏差 {skew:.1f}s，超过 "
            f"{args.max_uptime_skew:.1f}s；/proc 很可能是静态副本"
        )

    print(
        f"HOST_MODEL OK | cpu {cpu} | cores {cores} | "
        f"mem {mem} | uptime_delta {skew:.2f}s | fp {fingerprint}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
