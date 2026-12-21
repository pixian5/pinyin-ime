#!/usr/bin/env python3
"""gate_data_ab.py — 同一宿主上 A/B 两种「数据口径」的门禁读数（v0.9.388）。

背景：门禁 CLI 是 chroot 里编的二进制，但用 ld-linux 包装在宿主机跑，动态库来自
chroot、**数据文件（zh_CN.lm / sc.dict）来自宿主机**（2022 版，17MB），而 CI 与
生产用 chroot 的 2024 版（22MB）。同一份代码两套数据，门禁数字与 CI 不可比，
但「到底差多少」一直只有猜测——0.9.386 只做到把它报出来（`GATE STATUS DATA`）。

本脚本把两套数据各跑一遍 gate-stable（默认 10 次），并排打出 p95 / fast-p50 /
batch-p50 / ratio，给出差值，用于决定「门禁是否 pin 数据」。**不写 history、
不写趋势表**（`PINYIN_IME_GATE_HISTORY=0` / `PINYIN_IME_TREND_RECORD=0`），
因为两种口径的行在 history 里长得一样，混进去会污染基线。

用法：
    python3 scripts/gate_data_ab.py                      # 默认 10 次 × host/chroot
    python3 scripts/gate_data_ab.py --samples 5          # 少跑几次先看量级
    python3 scripts/gate_data_ab.py --modes chroot       # 只跑一种口径
    python3 scripts/gate_data_ab.py --cli /tmp/pinyin_ime_cli.sh

退出码：0 = 两种口径都跑完；2 = 环境/参数问题（含「pin 没生效」）；
        3 = 某一种口径的门禁步骤失败（读数仍会打印）。

前置：`bash scripts/rebuild_gate_cli.sh` 生成 wrapper（0.9.388 起支持 pin）。
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
def _repo_root() -> str:
    from pathlib import Path
    return str(Path(__file__).resolve().parent.parent)


# v0.9.575：先找仓库内 build/，再回落 /tmp（/tmp 会被系统清理）。
def _default_cli() -> str:
    import os
    persist = _repo_root() + "/build/pinyin_ime_cli.sh"
    if os.access(persist, os.X_OK):
        return persist
    return "/tmp/pinyin_ime_cli.sh"


DEFAULT_CLI = _default_cli()

# gate-stable 收尾行：GATE STABLE | path … | runs 10 | … | median 3.439 | … | gate ok | history off
STABLE_PREFIX = "GATE STABLE | "


def cli_stats(cli: str, mode: str) -> dict:
    """问 CLI 自己加载了哪两份数据（--stats 是产品自带输出，最接近实际行为）。"""
    env = dict(os.environ, PINYIN_IME_GATE_DATA=mode)
    proc = subprocess.run([cli, "--stats"], capture_output=True, text=True, timeout=120, env=env)
    if proc.returncode != 0:
        raise RuntimeError(f"`{cli} --stats` 失败（mode {mode}）：{(proc.stderr or proc.stdout).strip()[:200]}")
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"`{cli} --stats` 输出不是 JSON（mode {mode}）：{exc}") from exc


def parse_stable_line(line: str) -> dict[str, str]:
    """把 GATE STABLE 行拆成 {键: 值}，键是每段的首个 token。"""
    fields: dict[str, str] = {}
    for part in line.split(" | ")[1:]:
        key, _, value = part.partition(" ")
        fields[key] = value
    return fields


def run_mode(cli: str, mode: str, samples: int, warmup: int, timeout: int) -> tuple[dict[str, str] | None, str]:
    env = dict(os.environ)
    env.update(
        {
            "PINYIN_IME_GATE_DATA": mode,
            "PINYIN_IME_CLI": cli,
            "GATE_SAMPLES": str(samples),
            "GATE_STABLE_WARMUP": str(warmup),
            "PINYIN_IME_GATE_HISTORY": "0",
            "PINYIN_IME_TREND_RECORD": "0",
        }
    )
    proc = subprocess.run(
        ["bash", "scripts/gate-stable.sh"],
        cwd=REPO,
        capture_output=True,
        text=True,
        timeout=timeout,
        env=env,
    )
    stable = ""
    for line in proc.stdout.splitlines():
        if line.startswith(STABLE_PREFIX):
            stable = line
    if not stable:
        tail = "\n".join((proc.stdout + proc.stderr).splitlines()[-4:])
        return None, tail
    return parse_stable_line(stable), ""


def pct(new: float, old: float) -> str:
    if not old:
        return "-"
    return f"{(new - old) / old * 100.0:+.1f}%"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="同一宿主上 A/B 门禁的数据口径（宿主 libime vs chroot 参考数据）")
    ap.add_argument("--cli", default=os.environ.get("PINYIN_IME_CLI", DEFAULT_CLI), help=f"门禁 CLI 包装（默认 {DEFAULT_CLI}）")
    ap.add_argument("--modes", default="host,chroot", help="要跑的口径，逗号分隔（host / chroot）")
    ap.add_argument("--samples", type=int, default=10, help="每种口径采样次数（>=3，默认 10）")
    ap.add_argument("--warmup", type=int, default=1, help="每种口径的预热次数（默认 1）")
    ap.add_argument("--timeout", type=int, default=1800, help="单种口径的超时秒数（默认 1800）")
    args = ap.parse_args(argv)

    modes = [m.strip() for m in args.modes.split(",") if m.strip()]
    bad = [m for m in modes if m not in ("host", "chroot")]
    if bad or not modes:
        print(f"!! --modes 只认 host/chroot，收到 {args.modes!r}", file=sys.stderr)
        return 2
    if args.samples < 3:
        print(f"!! --samples 必须 >=3（gate-stable 自适应下限），收到 {args.samples}", file=sys.stderr)
        return 2

    cli = args.cli
    if not Path(cli).is_file() or not os.access(cli, os.X_OK):
        print(f"!! 找不到可执行的门禁 CLI：{cli}（先跑 bash scripts/rebuild_gate_cli.sh）", file=sys.stderr)
        return 2

    # 守卫：先确认 pin 真的生效，别把同一套数据跑两遍还报「无差异」
    paths: dict[str, tuple[str, str]] = {}
    try:
        for mode in modes:
            st = cli_stats(cli, mode)
            paths[mode] = (st.get("lm_path", "-"), st.get("dict_path", "-"))
    except (RuntimeError, subprocess.SubprocessError) as exc:
        print(f"!! {exc}", file=sys.stderr)
        return 2
    if "host" in paths and "chroot" in paths and paths["host"] == paths["chroot"]:
        print("!! PINYIN_IME_GATE_DATA=chroot 没生效（两种口径加载同一份数据）", file=sys.stderr)
        print(f"   lm {paths['host'][0]}", file=sys.stderr)
        print("   先跑 bash scripts/rebuild_gate_cli.sh 重新生成包装脚本", file=sys.stderr)
        return 2

    results: dict[str, dict[str, str]] = {}
    rc = 0
    for mode in modes:
        lm, dic = paths[mode]
        print(f"DATA AB RUN | mode {mode} | samples {args.samples} | lm {lm} | dict {dic}", flush=True)
        fields, tail = run_mode(cli, mode, args.samples, args.warmup, args.timeout)
        if fields is None:
            print(f"DATA AB FAIL | mode {mode} | 门禁没跑完：{tail}", file=sys.stderr)
            return 3
        results[mode] = fields
        print(
            f"DATA AB | mode {mode} | p95 {fields.get('median', '-')} "
            f"(range {fields.get('p95-range', '-')}) | fast-p50 {fields.get('fast-p50', '-')} "
            f"| batch-p50 {fields.get('batch-p50', '-')} | batch-p95 {fields.get('batch-p95', '-')} "
            f"| ratio {fields.get('ratio', '-')} | thr {fields.get('thr', '-')} "
            f"| cv {fields.get('cv', '-')} | gate {fields.get('gate', '-')} | history {fields.get('history', '-')}",
            flush=True,
        )

    if len(results) == 2:
        a, b = results["host"], results["chroot"]
        print(
            "DATA AB DELTA | p95 "
            f"{b.get('median', '-')} vs {a.get('median', '-')} ({pct(float(b['median']), float(a['median']))}) "
            f"| fast-p50 {pct(float(b['fast-p50']), float(a['fast-p50']))} "
            f"| batch-p50 {pct(float(b['batch-p50']), float(a['batch-p50']))} "
            f"| note chroot/host，正数=参考数据更慢；两套数据的历史行互不可比"
        )
    return rc


if __name__ == "__main__":
    sys.exit(main())
