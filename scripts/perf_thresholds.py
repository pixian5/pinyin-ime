#!/usr/bin/env python3
"""decode 门禁阈值唯一配置源。

所有 gate 脚本都从这里读取：本地/CI 的绝对回退、relative 系数、ratio 上限、
relative 软护栏、4.0ms cap、趋势固定阈值、批量上限和余量告警线。禁止在脚本里再写第二套默认值。

优先级：
1. ratio：同宿主 history p95 中位 × ratio_factor；无同宿主时按同 CPU+核数
   分组中位，再回退全局中位；
2. legacy relative：同宿/同 key 的 p95 窗口 × relative_factor，再受
   relative_guard_ms 软护栏约束；
3. 无任何 history 时用 env 对应的 abs；
4. 所有结果最后用 cap_ms 硬封顶（abs 本身也必须在 cap 内）。

另有 ci_mode（v0.9.375）：CI 侧默认沿用 ratio，填 abs/relative 可把 CI 判定换成
对应口径。之所以做成配置而不是靠 workflow 注入环境变量，是因为 PAT 没有 workflow
scope、推不动 .github/workflows/*，「CI 一律 abs」这类口径切换在配置里才落得了地。
解析优先级见 scripts/lib_gate_mode.sh：显式 PINYIN_IME_GATE_MODE > ci_mode > ratio。

另有 group_min_samples（v0.9.376）：cpu-group 层的最小样本数，默认 1（旧行为）。
ratio 回退链是 host → cpu-group → global，此前只有 host 层有 host_min_samples 门槛，
分组层无条件接受 n=1——于是「某机型全组只有一条三天前、还偏快的样本」会把阈值锁死。
把它做成配置后，待拍板的 A 方案（分组层套最小样本数）与 B 方案（ci_mode=abs）
都只需改一行 JSON 就能切换/对比，不必等改代码。

另有 data_seed（v0.9.390）：某个数据口径的桶为空时阈值从哪来。默认 host，表示
`--data chroot` 桶还没有任何样本时，借同一 env 的 host 基线起步（只允许这一个方向：
参考数据实测 p95 快 3.6~9.6%，借宿主口径只会偏宽松）。设 off 回到旧行为——直接落
env abs，而 chroot 实测 p95 3.31~3.44 已高于 local_abs 3.3，会判红；fail 行不进基线，
于是 chroot 桶永远长不出第一条，pin 参考数据就等于永久自锁。

另有 baseline_stat（v0.9.396）：ratio 基线取哪个统计量。默认 median（旧行为）；
p75 给 n≈9 的小样本桶留出自身分布宽度（0.9.395 审计：9V45 桶 med 1.996 / p75 2.233 /
max 2.497，median×1.15=2.295 比自家 max 还低，2/9 历史样本会被自己的阈值判红；p75 档 0/9）。
只影响 ratio，不改 abs/relative，也不改 ratio_factor。

环境变量 PINYIN_IME_THRESHOLD_CONFIG 可指向另一份 JSON，供测试/临时任务使用。
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any

DEFAULT_PATH = Path(__file__).resolve().parents[1] / "bench" / "perf" / "thresholds.json"
REQUIRED_KEYS = (
    "local_abs_ms",
    "ci_abs_ms",
    "cap_ms",
    "relative_guard_ms",
    "relative_factor",
    "ratio_factor",
    "trend_thr_ms",
    "trend_min_runs",
    "window",
    "min_samples",
    "batch_p50_ms",
    "batch_p95_ms",
    "local_margin_warn_pct",
    "ci_margin_warn_pct",
)
SHELL_NAMES = {
    "local_abs_ms": "LOCAL_ABS_MS",
    "ci_abs_ms": "CI_ABS_MS",
    "cap_ms": "CAP_MS",
    "relative_guard_ms": "RELATIVE_GUARD_MS",
    "relative_factor": "RELATIVE_FACTOR",
    "ratio_factor": "RATIO_FACTOR",
    "trend_thr_ms": "TREND_THR_MS",
    "trend_min_runs": "TREND_MIN_RUNS",
    "window": "WINDOW",
    "min_samples": "MIN_SAMPLES",
    "batch_p50_ms": "BATCH_P50_MS",
    "batch_p95_ms": "BATCH_P95_MS",
    "local_margin_warn_pct": "LOCAL_MARGIN_WARN_PCT",
    "ci_margin_warn_pct": "CI_MARGIN_WARN_PCT",
    "ratio_global_fallback": "RATIO_GLOBAL_FALLBACK",
    "group_min_samples": "GROUP_MIN_SAMPLES",
    "data_seed": "DATA_SEED",
    "baseline_stat": "BASELINE_STAT",
    "ci_mode": "CI_MODE",
}


class ThresholdError(RuntimeError):
    """配置缺失、非法或越界。"""


def _fail(message: str) -> None:
    raise ThresholdError(message)


def _num(data: dict[str, Any], key: str) -> float:
    if key not in data:
        _fail(f"缺少字段 {key}")
    value = data[key]
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        _fail(f"{key} 不是数字: {value!r}")
    value = float(value)
    if value != value or value in (float("inf"), float("-inf")):
        _fail(f"{key} 不是有限数字")
    return value


def validate(data: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(data, dict):
        _fail("配置根节点必须是对象")
    if data.get("schema") != 1:
        _fail(f"schema 必须是 1，当前 {data.get('schema')!r}")
    for key in REQUIRED_KEYS:
        _num(data, key)

    local_abs = _num(data, "local_abs_ms")
    ci_abs = _num(data, "ci_abs_ms")
    cap = _num(data, "cap_ms")
    guard = _num(data, "relative_guard_ms")
    factor = _num(data, "relative_factor")
    ratio_factor = _num(data, "ratio_factor")
    trend_thr = _num(data, "trend_thr_ms")
    trend_min = _num(data, "trend_min_runs")
    window = _num(data, "window")
    min_samples = _num(data, "min_samples")
    batch_p50 = _num(data, "batch_p50_ms")
    batch_p95 = _num(data, "batch_p95_ms")
    local_warn = _num(data, "local_margin_warn_pct")
    ci_warn = _num(data, "ci_margin_warn_pct")

    if cap <= 0:
        _fail(f"cap_ms 必须 > 0: {cap}")
    if guard <= 0:
        _fail(f"relative_guard_ms 必须 > 0: {guard}")
    if guard > cap:
        _fail(f"relative_guard_ms 不得高于 cap_ms: {guard} > {cap}")
    if not (0 < local_abs <= cap):
        _fail(f"local_abs_ms 必须在 (0, {cap}] 内: {local_abs}")
    if not (0 < ci_abs <= cap):
        _fail(f"ci_abs_ms 必须在 (0, {cap}] 内: {ci_abs}")
    if factor <= 1.0:
        _fail(f"relative_factor 必须 > 1: {factor}")
    if ratio_factor <= 1.0:
        _fail(f"ratio_factor 必须 > 1: {ratio_factor}")
    if not (0 < trend_thr <= cap):
        _fail(f"trend_thr_ms 必须在 (0, {cap}] 内: {trend_thr}")
    if trend_min < 1 or trend_min != int(trend_min):
        _fail(f"trend_min_runs 必须是 >=1 的整数: {trend_min}")
    if window < 1 or window != int(window):
        _fail(f"window 必须是 >=1 的整数: {window}")
    if min_samples < 1 or min_samples != int(min_samples) or min_samples > window:
        _fail(f"min_samples 必须是 1..window 的整数: {min_samples}")
    if "ratio_global_fallback" in data:
        if not isinstance(data["ratio_global_fallback"], bool):
            _fail(f"ratio_global_fallback 必须是布尔值: {data['ratio_global_fallback']!r}")
    if "host_min_samples" in data:
        host_min = _num(data, "host_min_samples")
        if host_min < 1 or host_min != int(host_min) or host_min > window:
            _fail(f"host_min_samples 必须是 1..window 的整数: {host_min}")
    # group_min_samples（v0.9.376）：cpu-group 层的最小样本数。默认 1 即旧行为
    # （分组 1 条也算基线）；设 3 后分组样本不足就降级到 abs——这是「A 方案」的
    # 完整形态，和 ci_mode 一样属于「决定只改配置、不改代码」的开关。
    if "group_min_samples" in data:
        group_min = _num(data, "group_min_samples")
        if group_min < 1 or group_min != int(group_min) or group_min > window:
            _fail(f"group_min_samples 必须是 1..window 的整数: {group_min}")
    # ci_mode 可选：空串表示「CI 侧沿用 ratio」，是默认与现状。
    if "ci_mode" in data:
        ci_mode = data["ci_mode"]
        if not isinstance(ci_mode, str) or ci_mode not in ("", "ratio", "relative", "abs"):
            _fail(f"ci_mode 只能是 \"\"/ratio/relative/abs: {ci_mode!r}")
    # data_seed 可选（v0.9.390）：某个数据口径的桶为空时阈值从哪来。
    # host = chroot 借同一 env 的 host 基线；off = 旧行为（直接落 env abs）。
    if "data_seed" in data:
        data_seed = data["data_seed"]
        if not isinstance(data_seed, str) or data_seed not in ("off", "host"):
            _fail(f"data_seed 只能是 off/host: {data_seed!r}")
    # baseline_stat 可选（v0.9.396）：ratio 基线取中位还是 p75；默认 median。
    if "baseline_stat" in data:
        baseline_stat = data["baseline_stat"]
        if not isinstance(baseline_stat, str) or baseline_stat not in ("median", "p75"):
            _fail(f"baseline_stat 只能是 median/p75: {baseline_stat!r}")
    if batch_p50 <= 0 or batch_p95 <= 0:
        _fail("batch_p50_ms / batch_p95_ms 必须 > 0")
    if local_warn < 0 or ci_warn < 0:
        _fail("margin warn 百分比必须 >= 0")
    return data


def load(path: str | Path | None = None) -> dict[str, Any]:
    config_path = Path(path or os.environ.get("PINYIN_IME_THRESHOLD_CONFIG") or DEFAULT_PATH)
    try:
        raw = config_path.read_text(encoding="utf-8")
    except OSError as exc:
        _fail(f"无法读取 {config_path}: {exc}")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        _fail(f"{config_path} JSON 解析失败: {exc}")
    return validate(data)


def get(data: dict[str, Any], key: str) -> Any:
    normalized = key.strip()
    if normalized in data:
        return data[normalized]
    for config_key, shell_key in SHELL_NAMES.items():
        if normalized == shell_key:
            return data[config_key]
    _fail(f"未知阈值字段 {key!r}")


def shell_lines(data: dict[str, Any]) -> list[str]:
    lines = []
    for key, name in SHELL_NAMES.items():
        if key not in data:
            continue
        value = data[key]
        if isinstance(value, bool):
            value = 1 if value else 0
        elif isinstance(value, float):
            value = f"{value:.1f}" if value.is_integer() else str(value)
        lines.append(f"{name}={value}")
    return lines


def main() -> int:
    parser = argparse.ArgumentParser(description="decode 门禁阈值配置")
    parser.add_argument("--config", default="", help="配置 JSON；缺省读仓库/环境变量")
    parser.add_argument("--get", default="", help="打印单个字段（小写或大写名）")
    parser.add_argument("--json", action="store_true", help="打印完整 JSON")
    parser.add_argument("--shell", action="store_true", help="打印 shell KEY=VALUE")
    args = parser.parse_args()
    try:
        data = load(args.config or None)
        if args.get:
            value = get(data, args.get)
            print(value)
        elif args.shell:
            print("\n".join(shell_lines(data)))
        else:
            print(json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True))
        return 0
    except ThresholdError as exc:
        print(f"THRESHOLD FAIL: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
