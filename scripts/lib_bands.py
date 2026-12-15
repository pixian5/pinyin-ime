#!/usr/bin/env python3
"""档位（band）切分与格式化——**唯一一份口径**。

v0.9.468：0.9.465 把 `band_profile` 写在 `gate-baseline-audit.py` 里，0.9.467 之后
开工快照也要报「本机窗口有几档」，于是出现第二个调用方。这个项目为「同一份数据两套口径」
已经付过三次学费（0.9.454~0.9.456 cap 分叉、0.9.464 尾扫复用 `collect_groups`），
所以在第二次复用出现的这一刻就把它抽成库，而不是等两边数字对不上再回头收口。

调用方：`gate-baseline-audit.py`（审计）、`gate-threshold.py --bands-line`（开工快照）。

口径：
- 先按 p95 排序，从每档第一条起算，与新值相差超过 `bin_ms`（默认 0.3ms）就另起一档；
- **不能「与上一条比」**：那是单链接式切分，样本只要每 0.2ms 一条，2.0~3.0 整整 1ms 会连成一档，
  多峰反而看不出来；
- 每档带 `newest_h`：再快的档，最新一条是三天前的就是历史不是现状（`wall` 旧账教训的档位版）。
"""
from __future__ import annotations

import statistics


def format_age(hours):
    """把小时数写成 `12m / 3.4h / 2.1d`，三类单位与日志其他部分一致。"""
    if hours is None:
        return "-"
    if hours < 0:
        hours = 0.0
    if hours < 1.0:
        return f"{hours * 60:.0f}m"
    if hours < 48.0:
        return f"{hours:.1f}h"
    return f"{hours / 24.0:.1f}d"


def band_profile(items, now, bin_ms=0.3):
    """把一批 `(p95, 时间戳或 None)` 切成「档位」。

    返回按条数降序的档列表，每项：`median / n / min / max / newest_h`。
    `now` 为 None 时不报 `newest_h`（调用方没有 clock 时不该编造年龄）。
    """
    ordered = sorted((float(v), t) for v, t in items)
    if not ordered:
        return []
    buckets = [[ordered[0]]]
    for item in ordered[1:]:
        if item[0] - buckets[-1][0][0] > bin_ms + 1e-9:
            buckets.append([item])
        else:
            buckets[-1].append(item)
    bands = []
    for bucket in buckets:
        vals = [v for v, _ in bucket]
        stamps = [t for _, t in bucket if t is not None]
        newest = None
        if now is not None and stamps:
            newest = max(0.0, (now - max(stamps)).total_seconds() / 3600.0)
        bands.append({
            "median": statistics.median(vals),
            "n": len(vals),
            "min": min(vals),
            "max": max(vals),
            # 档的「新」按该档里最新一条算：拍板关心的是这一档还在不在继续产出样本。
            "newest_h": newest,
        })
    # 条数多的档排前面：拍板时先看「主力档」，零星的边界样本不该抢头条。
    bands.sort(key=lambda x: (-x["n"], x["median"]))
    return bands


def render_bands(bands, bin_ms=0.3):
    """把档列表渲染成 `档位 2.0×4 [1.99-2.01] 新 3.0h | …`（不含前缀）。"""
    parts = []
    for band in bands:
        age = f" 新 {format_age(band['newest_h'])}" if band.get("newest_h") is not None else ""
        parts.append(
            f"档位 {band['median']:.1f}×{band['n']} [{band['min']:.2f}-{band['max']:.2f}]{age}"
        )
    return f"档位 {len(bands)}（{bin_ms:g}ms 间隔）| " + " | ".join(parts)