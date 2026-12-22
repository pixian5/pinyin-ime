#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""三通道/ deb 阶段耗时的趋势守卫（v0.9.607）。

为什么需要：`bench/perf/all_smoke.tsv` 里已经有每轮的耗时，但没人看就等于没有。
这里只做一件事：把「最近 3 次的中位数」和「之前 3 次的中位数」比一下，
超过 1.5 倍就提示——**默认不判死**（耗时受机器负载影响，单次波动 165–253s 都是真实的）。

口径（踩过的坑）：
- 必须用中位数：同配置下构建耗时实测 165s 与 253s 都出现过，单次对比会把噪声当回归。
- 必须按版本过滤可选：同一版本重复跑（调门禁）会有多行，用「最近 3 次」而不是「上一行」。
- 缺列/空值跳过，不要当成 0——0 会把中位数拉低，反而漏报。

用法：
  python3 scripts/check_perf_trend.py                # 只提示
  python3 scripts/check_perf_trend.py --strict       # 有超阈值就 exit 1
  python3 scripts/check_perf_trend.py --self-test    # 自测守卫本身有判别力
"""
from __future__ import annotations

import argparse
import statistics
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TSV = ROOT / "bench" / "perf" / "all_smoke.tsv"

# 只监控「变慢会真影响开发」的列；verdict 之类不参与
METRICS = ["tar_s", "rpm_s", "deb_s", "deb_build_s", "deb_lifecycle_s"]
RATIO = 1.5
WINDOW = 3
MIN_ROWS = 2 * WINDOW  # 至少 6 行才有「最近 3 / 之前 3」


def load(path: Path) -> tuple[list[str], list[dict[str, str]]]:
    if not path.exists():
        return [], []
    lines = [l.rstrip("\n") for l in path.read_text(encoding="utf-8").splitlines() if l.strip()]
    if not lines:
        return [], []
    header = lines[0].split("\t")
    rows = []
    for line in lines[1:]:
        cols = line.split("\t")
        rows.append(dict(zip(header, cols)))
    return header, rows


def _num(row: dict[str, str], key: str):
    v = row.get(key, "")
    if v is None or v == "":
        return None
    try:
        return float(v)
    except ValueError:
        return None


def scan(rows: list[dict[str, str]]) -> list[tuple[str, float, float, float]]:
    """返回 [(指标, 之前中位数, 最近中位数, 倍数)]，只含超阈值的。"""
    out = []
    for m in METRICS:
        vals = [v for v in (_num(r, m) for r in rows) if v is not None]
        if len(vals) < MIN_ROWS:
            continue
        old = statistics.median(vals[-2 * WINDOW:-WINDOW])
        new = statistics.median(vals[-WINDOW:])
        # 基线为 0（例如 tar 通道被跳过）时不做倍数判断，避免除零把提示刷满
        if old <= 0:
            continue
        ratio = new / old
        if ratio >= RATIO:
            out.append((m, old, new, ratio))
    return out


def report(rows: list[dict[str, str]]) -> int:
    if len(rows) < MIN_ROWS:
        print(f"PERF TREND | 样本不足（{len(rows)} 行，需 >= {MIN_ROWS}），跳过")
        return 0
    hits = scan(rows)
    if not hits:
        print(f"PERF TREND | OK（最近 {WINDOW} 次中位数未超上次 {WINDOW} 次的 {RATIO}x）")
        return 0
    for m, old, new, ratio in hits:
        print(f"PERF TREND | WARN {m}: 上次中位数 {old:.0f}s → 最近中位数 {new:.0f}s（{ratio:.2f}x）")
    return 1


def self_test() -> int:
    """守卫必须有判别力：造一组「基线平稳 + 突然变慢」的数据，必须报出 deb_build_s。"""
    header = "timestamp\tversion\tverdict\ttar_s\trpm_s\tdeb_s\tdeb_build_s\tdeb_list_s\tdeb_install_s\tdeb_lifecycle_s\tccache_hits\tccache_miss"
    rows = []
    # 前 3 次：构建 160s 上下；后 3 次：构建 480s（3x）
    for i, b in enumerate([158, 162, 160, 470, 486, 478]):
        rows.append(
            f"2026-01-0{i+1}T00:00:00+0800\t0.0.{i}\tok\t21\t30\t{b+150}\t{b}\t3\t61\t90\t15\t0"
        )
    with tempfile.TemporaryDirectory() as td:
        p = Path(td) / "all_smoke.tsv"
        p.write_text("\n".join([header] + rows) + "\n", encoding="utf-8")
        h, r = load(p)
        hits = scan(r)
    got = {m for m, *_ in hits}
    if "deb_build_s" not in got:
        print(f"SELF-TEST FAIL | 3x 变慢没被报出（实际 {got or '无'}）", file=sys.stderr)
        return 1
    # 反向：平稳数据必须不报
    with tempfile.TemporaryDirectory() as td:
        p = Path(td) / "all_smoke.tsv"
        flat = [f"2026-02-0{i+1}T00:00:00+0800\t0.1.{i}\tok\t21\t30\t310\t160\t3\t61\t90\t15\t0" for i in range(6)]
        p.write_text("\n".join([header] + flat) + "\n", encoding="utf-8")
        h, r = load(p)
        if scan(r):
            print("SELF-TEST FAIL | 平稳数据被误报", file=sys.stderr)
            return 1
    print("PERF TREND SELF-TEST | OK（3x 变慢被抓、平稳不误报）")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--strict", action="store_true", help="超阈值时 exit 1（默认只提示）")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--file", default=str(TSV))
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    _, rows = load(Path(args.file))
    rc = report(rows)
    return rc if args.strict else 0


if __name__ == "__main__":
    sys.exit(main())
