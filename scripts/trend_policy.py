#!/usr/bin/env python3
"""CI 趋势记录资格判定。

把 gate-stable.sh 里的 CI 趋势条件收敛到一个纯函数，方便单测覆盖
“总开关”和“分组开关”的组合，避免只靠 shell 文本检查。

语义：
- PINYIN_IME_TREND_RECORD=0：关闭所有趋势记录（本机与 CI）。
- PINYIN_IME_TREND_GROUP=0：关闭 CI 多阈值分组，只记录 thr=trend_thr_ms（默认 4.0）的 CI 行。
- 默认两者都为 1，保持 0.9.342 的“任意 thr 都记录、按 thr_ms 分组”行为。
- v0.9.380：gate_mode 放行 ratio。0.9.361 起 ratio 成了 CI 默认判定模式，而这里只认
  abs/relative，导致 20 多个 run 全部 `GATE TREND | skipped | gate_mode=ratio`，
  CI 趋势表（bench/perf-trend-ci.tsv）自 0.9.347 之后停更。
"""

from __future__ import annotations

from typing import Tuple

import perf_thresholds

TREND_THR_MS = float(perf_thresholds.load()["trend_thr_ms"])


def ci_trend_eligible(
    *,
    env: str,
    gate_mode: str,
    runs: int,
    history_ok: bool,
    thr: float,
    trend_enabled: bool,
    group_enabled: bool,
) -> Tuple[bool, str]:
    """返回 (是否写 CI 趋势, 跳过原因)。

    只负责 CI 表；本机 10 次稳定表的条件仍留在 gate-stable.sh 中，
    避免把两套采样口径混在一起。
    """
    if not trend_enabled:
        return False, "disabled by PINYIN_IME_TREND_RECORD=0"
    if env != "ci":
        return False, f"env={env}"
    if gate_mode not in {"abs", "relative", "ratio"}:
        return False, f"gate_mode={gate_mode}"
    if not history_ok:
        return False, "history not writable"
    if runs < 3:
        return False, f"runs={runs} < 3"
    if not group_enabled and abs(thr - TREND_THR_MS) >= 1e-9:
        return False, f"PINYIN_IME_TREND_GROUP=0 only records thr={TREND_THR_MS:g}"
    return True, ""
