#!/usr/bin/env python3
"""
gate-baseline-audit.py — 按宿主审计 ratio 基线的「自伤率」，并对比 median / p75 两种取法。

背景（0.9.395）：
  9V45 那台 CI 机器的 host 窗口 n=9、med 1.996、p75 2.233、max 2.497，
  而当前 thr = 1.996 × 1.15 = 2.295——**基线自己那批样本里就有 2/9 超过自己的阈值**。
  也就是说，不管你代码多稳，只要这次落到慢一点的那台同标签机器，按 median 判就必然红。
  这不是「机器今天慢」一句话能解释的，是 median ×1.15 比窗口自身的 p75 还窄。

0.9.447：新增 --include-red 只读对比。默认仍只收 gate=ok（现行门禁口径）；
加该开关后把数值合法的 gate=fail 行也算进窗口，用来量化“基线吸收红样本”会让
自伤率/阈值变成什么，不改变任何 gate 行为。
  - 默认选样与门禁一致：只取同 env、host 指纹合法、sample_usable（gate=fail 不进基线）；
    --include-red 只放宽 gate/margin 检查，仍要求 p95/thr 数值合法；
  - 每个宿主只取最近 --window 条（默认 10）；
  - 对每个宿主同时算 median×factor 与 p75×factor 两档 thr（都受 cap 封顶），
    并数「窗口内有多少条样本会超过自己的 thr」；
  - 输出的自伤率是**静态上界**，不代表首跑必红（慢样本自己会托高后续 baseline）；
    它回答的是「这批样本的分布与当前阈值是否自洽」。

用法：
  python3 scripts/gate-baseline-audit.py                 # env ci，只看 >=3 条的宿主
  python3 scripts/gate-baseline-audit.py --env all --min-n 2
  python3 scripts/gate-baseline-audit.py --json
退出码：0 正常；2 参数/输入错误。
"""
import argparse
import importlib.util
import json
import statistics
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_HISTORY = REPO / "bench" / "perf-history.tsv"
DEFAULT_CONFIG = REPO / "bench" / "perf" / "thresholds.json"


def load_gate_module():
    """复用 gate-threshold.py 的选样口径，避免第二份 sample_usable 定义漂移。"""
    path = REPO / "scripts" / "gate-threshold.py"
    spec = importlib.util.spec_from_file_location("_gate_threshold", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def p75(values):
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    _, _, q75 = statistics.quantiles(ordered, n=4, method="inclusive")
    return q75


def numeric_ok(row, cap):
    """只校验数值字段，不看 gate/margin；用于 --include-red。"""
    try:
        p95 = float(row[4])
        thr = float(row[8])
    except (IndexError, ValueError):
        return False
    return p95 > 0 and 0 < thr <= cap


def audit(rows, env, window, cap, factor, min_n, include_red=False):
    gate = load_gate_module()
    groups = {}
    for row in rows:
        if env != "all" and row[7] != env:
            continue
        if not gate.host_key_matches(row):
            continue
        if include_red:
            if not numeric_ok(row, cap):
                continue
        elif not gate.sample_usable(row):
            continue
        key = (row[10].strip() or "-", row[11].strip() or "-", row[12].strip() or "-")
        groups.setdefault(key, []).append(row)

    out = []
    for key, group_rows in groups.items():
        cpu, cores, host = key
        rows_window = group_rows[-window:]
        vals = [float(r[4]) for r in rows_window]
        if len(vals) < min_n:
            continue
        # v0.9.448：基线窗口覆盖了几个 run；只有一个 run 时阈值等于用同一轮自证。
        run_keys = set()
        for r in rows_window:
            rid = r[18].strip() if len(r) > 18 else ""
            run_keys.add(rid if rid and rid != "-" else "ts:" + r[0])
        runs = len(run_keys)
        med = statistics.median(vals)
        q75 = p75(vals)
        row = {
            "cpu": cpu,
            "cores": cores,
            "host": host,
            "n": len(vals),
            "runs": runs,
            "single_run": runs == 1 and len(vals) > 1,
            "min": min(vals),
            "median": med,
            "p75": q75,
            "max": max(vals),
            "thr_median": min(cap, med * factor),
            "over_median": sum(1 for v in vals if v > min(cap, med * factor) + 1e-9),
            "thr_p75": min(cap, q75 * factor),
            "over_p75": sum(1 for v in vals if v > min(cap, q75 * factor) + 1e-9),
        }
        out.append(row)
    out.sort(key=lambda r: (-(r["over_median"] / r["n"]), -r["n"], r["cpu"], r["host"]))
    return out


def pct(over, n):
    return (over / n * 100.0) if n else 0.0


def main(argv=None):
    ap = argparse.ArgumentParser(description="按宿主审计 ratio 基线的自伤率（median vs p75，只读）")
    ap.add_argument("--history", default=str(DEFAULT_HISTORY))
    ap.add_argument("--config", default=str(DEFAULT_CONFIG))
    ap.add_argument("--env", default="ci", choices=["ci", "local", "all"])
    ap.add_argument("--window", type=int, default=None, help="每个宿主取最近 N 条（默认读配置 window=10）")
    ap.add_argument("--cap", type=float, default=None)
    ap.add_argument("--factor", type=float, default=None)
    ap.add_argument("--min-n", type=int, default=3, help="只审计窗口 >= N 条的宿主（默认 3）")
    ap.add_argument("--include-red", action="store_true",
                    help="只读对比：把数值合法的 gate=fail 行也算进窗口（默认不收）")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    try:
        cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"BASELINE AUDIT FAIL: 读配置失败 {args.config}: {exc}", file=sys.stderr)
        return 2
    window = args.window if args.window is not None else int(cfg.get("window", 10))
    cap = args.cap if args.cap is not None else float(cfg.get("cap_ms", 4.0))
    factor = args.factor if args.factor is not None else float(cfg.get("ratio_factor", 1.15))
    if window < 1 or cap <= 0 or factor <= 1.0:
        print(f"BASELINE AUDIT FAIL: 非法参数 window={window} cap={cap} factor={factor}", file=sys.stderr)
        return 2

    gate = load_gate_module()
    rows = gate.read_rows(Path(args.history))
    if not rows:
        print(f"BASELINE AUDIT FAIL: history 为空或不可读 {args.history}", file=sys.stderr)
        return 2

    result = audit(rows, args.env, window, cap, factor, args.min_n, args.include_red)
    total = sum(r["n"] for r in result)
    over_med = sum(r["over_median"] for r in result)
    over_p75 = sum(r["over_p75"] for r in result)
    if args.json:
        print(json.dumps({"env": args.env, "window": window, "cap": cap, "factor": factor,
                          "policy": "all" if args.include_red else "green",
                          "hosts": result, "total": total, "over_median": over_med,
                          "over_p75": over_p75}, ensure_ascii=False))
        return 0

    print(f"BASELINE AUDIT | env {args.env} | window {window} | cap {cap:g} | factor {factor:g} | "
          f"policy {'all' if args.include_red else 'green'} | "
          f"hosts {len(result)} | samples {total} | self-over median {over_med}/{total} "
          f"({pct(over_med, total):.1f}%) | p75 {over_p75}/{total} ({pct(over_p75, total):.1f}%)")
    for r in result:
        print(f"  {r['cpu']} | cores {r['cores']} | host {r['host']} | n {r['n']} | runs {r['runs']} | "
              f"{'single-run | ' if r['single_run'] else ''}"
              f"min {r['min']:.3f} | med {r['median']:.3f} | p75 {r['p75']:.3f} | max {r['max']:.3f} | "
              f"thr-med {r['thr_median']:.3f} over {r['over_median']}/{r['n']} "
              f"({pct(r['over_median'], r['n']):.1f}%) | "
              f"thr-p75 {r['thr_p75']:.3f} over {r['over_p75']}/{r['n']} "
              f"({pct(r['over_p75'], r['n']):.1f}%)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
