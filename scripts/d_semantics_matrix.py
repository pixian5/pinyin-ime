#!/usr/bin/env python3
# D 语义四口径只读对比矩阵（v0.9.446）
#
# 对同一份 history + calib 数据，分别按用户待拍板的四种 D 口径跑
# gate-calib-join.py，输出一张 TSV，便于比较：
#   global+4.0 / host+4.0 / host+run / global+run
# 只读，不改任何阈值、判定或数据文件。
import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JOIN = ROOT / "scripts" / "gate-calib-join.py"

MODES = (
    ("global+4.0", "global", "4.0"),
    ("host+4.0", "host", "4.0"),
    ("host+run", "host", "run"),
    ("global+run", "global", "run"),
)

COLUMNS = (
    "mode", "runs", "gate_ok", "gate_fail", "d_pass", "d_fail",
    "flips_green", "flips_red", "d_margin_min_pct",
    "adjusted_spread_pct", "raw_spread_pct",
)


def run_mode(scope: str, d_thr: str, args) -> dict:
    cmd = [
        sys.executable, str(JOIN),
        "--env", args.env,
        "--ref-scope", scope,
        "--d-thr", d_thr,
        "--json",
    ]
    if args.history:
        cmd += ["--history", args.history]
    if args.calib_dir:
        cmd += ["--calib-dir", args.calib_dir]
    out = subprocess.check_output(cmd, stderr=subprocess.DEVNULL, text=True)
    return json.loads(out)


def summarize(name: str, data: dict) -> dict:
    runs = data["runs"]
    summary = data["summary"]
    gate_ok = sum(1 for r in runs if r.get("gate") == "ok")
    d_pass = sum(1 for r in runs if r.get("d_state") == "pass")
    return {
        "mode": name,
        "runs": len(runs),
        "gate_ok": gate_ok,
        "gate_fail": len(runs) - gate_ok,
        "d_pass": d_pass,
        "d_fail": len(runs) - d_pass,
        "flips_green": summary.get("flips_green", 0),
        "flips_red": summary.get("flips_red", 0),
        "d_margin_min_pct": round(float(summary.get("d_margin_min_pct", 0.0)), 1),
        "adjusted_spread_pct": round(float(summary.get("adj_spread_pct", 0.0)), 1),
        "raw_spread_pct": round(float(summary.get("raw_spread_pct", 0.0)), 1),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="D 语义四口径只读对比矩阵")
    ap.add_argument("--env", default="ci", choices=("ci", "local", "all"))
    ap.add_argument("--history", help="history 表路径（透传给 gate-calib-join.py）")
    ap.add_argument("--calib-dir", help="calib 目录（透传给 gate-calib-join.py）")
    ap.add_argument("--json", action="store_true", help="输出 JSON 而不是 TSV")
    args = ap.parse_args()

    rows = []
    for name, scope, d_thr in MODES:
        rows.append(summarize(name, run_mode(scope, d_thr, args)))

    if args.json:
        print(json.dumps({"modes": rows}, ensure_ascii=False, indent=1))
        return 0

    print("\t".join(COLUMNS))
    for row in rows:
        print("\t".join(str(row[c]) for c in COLUMNS))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
