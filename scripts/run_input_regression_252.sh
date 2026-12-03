#!/bin/bash
# 20 条真实输入回归的统一入口。
# 翻页会改变 fcitx 输入上下文里的候选页号，因此 3 条翻页用例各自独立进程执行，
# 其余 17 条同一进程执行，最后合并 summary 并统一计算首字 P95。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT="${1:-/tmp/input252-all}"
MAIN_CASES="L01,L02,L03,L04,L05,L06,M01,M02,M03,M04,E01,E02,E03,X01,X02,L07,M05"
rm -rf "$OUT"; mkdir -p "$OUT"
run_one() {
    local name="$1" cases="$2"
    rm -rf "$OUT/$name"; mkdir -p "$OUT/$name"
    dbus-run-session -- python3 scripts/input_regression_252.py \
        --out "$OUT/$name" --only "$cases" >"$OUT/$name/run.log" 2>&1
    local rc=$?
    echo "[$name] rc=$rc $(grep -E '^===== ' "$OUT/$name/run.log" | tail -1)"
    return $rc
}
run_one main "$MAIN_CASES" || true
for c in P01 P02 P03; do run_one "$c" "$c" || true; done
python3 - "$OUT" <<'PY'
import json, sys
from pathlib import Path
out = Path(sys.argv[1])
cases = []
lags = []
for d in [out / "main", out / "P01", out / "P02", out / "P03"]:
    s = json.loads((d / "summary.json").read_text())
    cases.extend(s["cases"])
    lag = d / "input_lag.tsv"
    if lag.exists():
        for line in lag.read_text(errors="ignore").splitlines():
            p = line.split("\t")
            if len(p) >= 2 and p[0] == "key_to_cand":
                try:
                    v = float(p[1])
                except ValueError:
                    continue
                if v > 0:
                    lags.append(v)
lags.sort()
p95 = lags[min(len(lags) - 1, int(round(0.95 * (len(lags) - 1))))] if lags else 0.0
summary = {
    "version": "0.9.252",
    "toolkit": "gtk3",
    "cases": cases,
    "passed": sum(1 for c in cases if c["pass"]),
    "total": len(cases),
    "candidate_window_passed": sum(1 for c in cases if c["candidate_window_visible"]),
    "first_key_samples": len(lags),
    "first_key_p50_ms": round(sorted(lags)[len(lags)//2], 3) if lags else 0.0,
    "first_key_p95_ms": round(p95, 3),
    "first_key_max_ms": round(max(lags), 3) if lags else 0.0,
    "paging_isolated": True,
}
(out / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"===== 汇总：{summary['passed']}/{summary['total']} 通过；"
      f"首字 P95 {summary['first_key_p95_ms']}ms（{summary['first_key_samples']} 样本）；"
      f"P50 {summary['first_key_p50_ms']}ms =====")
for c in cases:
    print(("PASS" if c["pass"] else "FAIL"), c["cid"], c["category"], repr(c["actual"]))
raise SystemExit(0 if summary["passed"] == summary["total"] else 1)
PY
