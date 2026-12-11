#!/usr/bin/env python3
"""趋势记录资格判定（本机表 + CI 表）。

把 gate-stable.sh 里的 CI 趋势条件收敛到一个纯函数，方便单测覆盖
“总开关”和“分组开关”的组合，避免只靠 shell 文本检查。

语义：
- PINYIN_IME_TREND_RECORD=0：关闭所有趋势记录（本机与 CI）。
- PINYIN_IME_TREND_GROUP=0：关闭 CI 多阈值分组，只记录 thr=trend_thr_ms（默认 4.0）的 CI 行。
- 默认两者都为 1，保持 0.9.342 的“任意 thr 都记录、按 thr_ms 分组”行为。
- v0.9.380：gate_mode 放行 ratio。0.9.361 起 ratio 成了 CI 默认判定模式，而这里只认
  abs/relative，导致 20 多个 run 全部 `GATE TREND | skipped | gate_mode=ratio`，
  CI 趋势表（bench/perf-trend-ci.tsv）自 0.9.347 之后停更。
- v0.9.383：同一类病在本机表上重演。本机条件写死 `gate_mode == "relative"` 且
  `thr == 4.0`，而 0.9.361 起本机也走 ratio（thr = baseline×1.15，3.5 上下），
  于是本机趋势表 bench/perf-trend.tsv 停在 0.9.347，`gate-status` 一直报
  `trend stale:local` 且永远不会自愈。现在本机表也按「实际 thr + judge」记录，
  与 CI 表同义：同一 env 下允许多个 thr_ms，比较时按 thr_ms 分组。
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
    data: str = "host",
) -> Tuple[bool, str]:
    """返回 (是否写 CI 趋势, 跳过原因)。

    只负责 CI 表；本机 10 次稳定表的条件仍留在 gate-stable.sh 中，
    避免把两套采样口径混在一起。
    """
    if not trend_enabled:
        return False, "disabled by PINYIN_IME_TREND_RECORD=0"
    if env != "ci":
        return False, f"env={env}"
    # v0.9.390：趋势表还没有口径列（history 有了）。chroot 行的 thr 是「借宿主基线
    # ×1.15」，与 host 行的 thr 不可比；混进 `--drift` 的利用率会把「换了一套数据」
    # 读成「变快了 15%」。宁可先不收，也不要在表里留一条无法解释的行。
    if data != "host":
        return False, f"data={data}"
    if gate_mode not in {"abs", "relative", "ratio"}:
        return False, f"gate_mode={gate_mode}"
    if not history_ok:
        return False, "history not writable"
    if runs < 3:
        return False, f"runs={runs} < 3"
    if not group_enabled and abs(thr - TREND_THR_MS) >= 1e-9:
        return False, f"PINYIN_IME_TREND_GROUP=0 only records thr={TREND_THR_MS:g}"
    return True, ""


def local_trend_eligible(
    *,
    path_label: str,
    env: str,
    gate_mode: str,
    runs: int,
    history_ok: bool,
    trend_enabled: bool,
    thr: float,
    min_runs: int,
    trend_thr: float | None = None,
    data: str = "host",
) -> Tuple[bool, str]:
    """返回 (是否写本机趋势, 跳过原因)。

    v0.9.383：只放宽判定规则，不改记录内容——thr_ms 记**当次真实阈值**，
    judge 记当次判定方式，和 CI 表同一语义。因此本机表里会出现多个 thr_ms，
    任何跨行汇总都必须先按 thr_ms 分组，不能拿 3.574 的行和 4.000 的旧行算同一均值。

    仍保留的门槛：必须是 full 路径（3 次 fast-pass 与单次快测不写）、runs>=min_runs
    （默认 10）、thr 不超过 trend_thr_ms（超 cap 的行不进这条「健康曲线」）。
    """
    cap = TREND_THR_MS if trend_thr is None else trend_thr
    if not trend_enabled:
        return False, "disabled by PINYIN_IME_TREND_RECORD=0"
    if not history_ok:
        return False, "history not writable or gate failed"
    if env != "local":
        return False, f"env={env}"
    if path_label != "full":
        return False, f"path={path_label}"
    # v0.9.390：同上——本机趋势表没有口径列，chroot 行先不收。
    if data != "host":
        return False, f"data={data}"
    if gate_mode not in {"abs", "relative", "ratio"}:
        return False, f"gate_mode={gate_mode}"
    if runs < min_runs:
        return False, f"runs={runs} < {min_runs}"
    if thr > cap + 1e-9:
        return False, f"thr={thr:g} > cap {cap:g}"
    return True, ""
