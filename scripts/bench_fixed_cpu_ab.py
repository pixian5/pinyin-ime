#!/usr/bin/env python3
"""v0.9.249：固定核 + 固定调频档的 0.9.247 / 0.9.248 CLI A/B。

目的：把 235ms 二进制索引基线从“跨宿主绝对值”改成“同机同核 A/B”。
- 每轮用 taskset 绑同一颗核；
- 若宿主暴露 cpufreq，则 powersave / performance 各跑一轮；
- 每轮旧/新各 30 次，取 P50/P95/P99，输出 JSON + Markdown；
- 宿主没有 cpufreq 接口时明确记录 governor_supported=false，不伪造档位。

用法（在构建 chroot 内执行，避免 sudo 进入计时区间）：
  python3 scripts/bench_fixed_cpu_ab.py \
    --old /tmp/cli247 --new /src/cpp/build/pinyin_ime_cli \
    --index /tmp/lex500k.idx --runs 30 --core 0 \
    --out /src/bench/results/fixed-cpu-ab-249
"""
from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import statistics
import subprocess
import time
from pathlib import Path


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    vals = sorted(values)
    idx = max(0, min(len(vals) - 1, math.ceil(p / 100.0 * len(vals)) - 1))
    return round(vals[idx], 3)


def stats(values: list[float]) -> dict:
    return {
        "n": len(values),
        "p50_ms": percentile(values, 50),
        "p95_ms": percentile(values, 95),
        "p99_ms": percentile(values, 99),
        "mean_ms": round(statistics.fmean(values), 3) if values else 0.0,
        "min_ms": round(min(values), 3) if values else 0.0,
        "max_ms": round(max(values), 3) if values else 0.0,
    }


def governor_path(core: int) -> Path:
    return Path(f"/sys/devices/system/cpu/cpu{core}/cpufreq/scaling_governor")


def set_governor(core: int, profile: str) -> tuple[bool, str]:
    path = governor_path(core)
    if not path.exists():
        return False, f"缺少 {path}"
    try:
        path.write_text(profile + "\n", encoding="ascii")
        got = path.read_text(encoding="ascii").strip()
    except OSError as exc:
        return False, f"{path}: {exc}"
    return got == profile, f"{path} -> {got}"


def one_run(binary: str, index: str, user_data: str, input_text: str,
            core: int, use_taskset: bool) -> float:
    cmd = [binary, "--extra-dict-index", index, "--top-k", "3",
           "--quiet", "--user-data", user_data]
    if use_taskset:
        cmd = ["taskset", "-c", str(core)] + cmd
    t0 = time.perf_counter()
    p = subprocess.run(cmd, input=input_text + "\n", text=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=30)
    elapsed = (time.perf_counter() - t0) * 1000.0
    if p.returncode != 0:
        raise RuntimeError(f"命令失败 rc={p.returncode}: {' '.join(cmd)}")
    return round(elapsed, 3)


def run_pair(old: str, new: str, index: str, user_data: str, input_text: str,
             runs: int, core: int, use_taskset: bool) -> dict:
    # 预热，排除首次 mmap/page cache 的冷启动差异。
    for _ in range(3):
        one_run(old, index, user_data, input_text, core, use_taskset)
        one_run(new, index, user_data, input_text, core, use_taskset)
    old_ms: list[float] = []
    new_ms: list[float] = []
    for i in range(runs):
        # 交替执行，降低宿主负载随时间漂移对某一版本的系统偏差。
        if i % 2 == 0:
            old_ms.append(one_run(old, index, user_data, input_text, core, use_taskset))
            new_ms.append(one_run(new, index, user_data, input_text, core, use_taskset))
        else:
            new_ms.append(one_run(new, index, user_data, input_text, core, use_taskset))
            old_ms.append(one_run(old, index, user_data, input_text, core, use_taskset))
    so, sn = stats(old_ms), stats(new_ms)
    delta = ((sn["p95_ms"] - so["p95_ms"]) / so["p95_ms"] * 100.0) if so["p95_ms"] else 0.0
    return {
        "old": {**so, "samples_ms": old_ms},
        "new": {**sn, "samples_ms": new_ms},
        "p95_delta_pct": round(delta, 2),
        "same_host_gate_3pct": abs(delta) <= 3.0,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--old", required=True, help="0.9.247 CLI 路径")
    ap.add_argument("--new", required=True, help="0.9.248/0.9.249 CLI 路径")
    ap.add_argument("--index", required=True, help="50 万词二进制 mmap 索引")
    ap.add_argument("--input", default="dachengdanghen")
    ap.add_argument("--runs", type=int, default=30)
    ap.add_argument("--core", type=int, default=0)
    ap.add_argument("--out", type=Path, default=Path("bench/results/fixed-cpu-ab-249"))
    args = ap.parse_args()

    if not Path(args.old).is_file() or not Path(args.new).is_file():
        raise SystemExit("CLI 路径不存在")
    if not Path(args.index).is_file():
        raise SystemExit(f"索引不存在: {args.index}")
    use_taskset = shutil.which("taskset") is not None
    user_data = "/tmp/pinyin-ime-ab-249-user"
    Path(user_data).mkdir(parents=True, exist_ok=True)

    governor_supported = governor_path(args.core).exists()
    profiles = ["powersave", "performance"] if governor_supported else ["default"]
    result = {
        "version": "0.9.249",
        "core": args.core,
        "runs": args.runs,
        "taskset": use_taskset,
        "governor_supported": governor_supported,
        "governor_note": (
            "宿主暴露 cpufreq；按 powersave/performance 各跑一轮"
            if governor_supported else
            "宿主未暴露 /sys/devices/system/cpu/cpu*/cpufreq；无法切换 governor，"
            "仅保留 taskset 固定核默认档，不把 default 冒充 powersave/performance"
        ),
        "input": args.input,
        "index": args.index,
        "profiles": {},
    }
    for profile in profiles:
        if governor_supported:
            ok, msg = set_governor(args.core, profile)
            if not ok:
                result["profiles"][profile] = {"error": msg}
                continue
            governor_note = msg
        else:
            governor_note = "cpufreq 不可用"
        pair = run_pair(args.old, args.new, args.index, user_data,
                        args.input, args.runs, args.core, use_taskset)
        pair["governor_note"] = governor_note
        result["profiles"][profile] = pair
        print(f"[{profile}] old P95={pair['old']['p95_ms']}ms "
              f"new P95={pair['new']['p95_ms']}ms delta={pair['p95_delta_pct']}%")

    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "result.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    lines = [
        "# v0.9.249 固定核 A/B（0.9.247 vs 0.9.248）",
        "",
        f"- core: `{args.core}`；taskset: `{use_taskset}`；runs: {args.runs}",
        f"- governor_supported: `{governor_supported}`；{result['governor_note']}",
        f"- 输入: `{args.input}`；索引: `{args.index}`",
        "",
        "| 档位 | 版本 | P50 | P95 | P99 | mean | min | max |",
        "|---|---|---:|---:|---:|---:|---:|---:|",
    ]
    for profile, pair in result["profiles"].items():
        if "error" in pair:
            lines.append(f"| {profile} | - | - | - | - | - | - | - | 错误：{pair['error']} |")
            continue
        for ver in ("old", "new"):
            s = pair[ver]
            lines.append(f"| {profile} | {ver} | {s['p50_ms']} | {s['p95_ms']} | "
                         f"{s['p99_ms']} | {s['mean_ms']} | {s['min_ms']} | {s['max_ms']} |")
        lines.append(f"| {profile} | **delta P95** | - | **{pair['p95_delta_pct']}%** | - | - | - | - |")
    (args.out / "result.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"写入 {args.out}/result.json 与 result.md")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
