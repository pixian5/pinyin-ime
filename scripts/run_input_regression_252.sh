#!/bin/bash
# v0.9.255 20 条真实输入回归统一入口。
# 翻页会改变 fcitx 输入上下文里的候选页号，因此 3 条翻页用例各自独立进程执行，
# 其余 17 条同一进程执行，最后合并 summary 并统一计算冷/热 P95。
# 计时走外部 LD_PRELOAD 探针，运行前置 PINYIN_PROFILE=0，不生成 input_lag.tsv。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT="${1:-/tmp/input254-all}"
PROBE="${PINYIN_GATE_PROBE:-$ROOT/scripts/build/liblatency_probe.so}"
if [ ! -x "$PROBE" ]; then
    bash "$ROOT/scripts/build_latency_probe.sh" "$PROBE"
fi
export PINYIN_GATE_PROBE="$PROBE"
export PINYIN_PROFILE=0
# v0.9.562：addon 若自编译在仓库内（未装到系统目录），探针默认只在
# /usr/lib/*/fcitx5 下找 libpinyinime.so，会静默 hook 不到。这里自动探测本地 build 目录，
# 显式给了 PINYIN_ADDON_DIR 时以用户为准（不改任何已有行为）。
if [ -z "${PINYIN_ADDON_DIR:-}" ]; then
    for d in "$ROOT/fcitx5-addon/build" "$ROOT/cpp/build"; do
        if [ -f "$d/libpinyinime.so" ]; then
            export PINYIN_ADDON_DIR="$d"
            echo "REGRESSION | addon dir=$d（自编译产物）"
            break
        fi
    done
fi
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

if find "$OUT" -name input_lag.tsv -print -quit | grep -q .; then
    echo "!! 仍生成了 input_lag.tsv，说明 PINYIN_PROFILE=0 未生效" >&2
    exit 4
fi

python3 - "$OUT" <<'PY'
import json
import statistics
import sys
from pathlib import Path

out = Path(sys.argv[1])
# 仓库根：wrapper 自己会 cd 到仓库根再跑（chroot 里就是 /src347），VERSION 就在当前目录。
# 注意 heredoc 里没有 __file__，只能靠 cwd。
repo = Path.cwd()
cases = []
for d in [out / "main", out / "P01", out / "P02", out / "P03"]:
    s = json.loads((d / "summary.json").read_text(encoding="utf-8"))
    cases.extend(s["cases"])

def p95(values):
    if not values:
        return 0.0
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1,
                       int(round(0.95 * (len(ordered) - 1))))]

cold = [c["cold_first_ms"] for c in cases if c.get("cold_first_ms") is not None]
hot = [v for c in cases for v in c.get("gate_values_ms", [])[1:]]
latency_cases = [c for c in cases if c.get("latency_pass") is not None]
latency_failures = [
    {"cid": c["cid"], "cold_first_ms": c.get("cold_first_ms"),
     "hot_p95_ms": c.get("hot_p95_ms")}
    for c in latency_cases if not c.get("latency_pass")
]
# v0.9.617：以前这里也写死 0.9.255，会把上游 input_regression_252.py 里读仓库 VERSION 的结果
# 覆盖掉（合并段是重建摘要，所以两处都要改）。保留一个真版本号：读仓库 VERSION。
_v = repo / "VERSION"
summary = {
    "version": _v.read_text(encoding="utf-8").strip() if _v.exists() else "unknown",
    "toolkit": "gtk3",
    "cases": cases,
    "passed": sum(1 for c in cases if c["pass"]),
    "total": len(cases),
    "candidate_window_passed": sum(1 for c in cases if c["candidate_window_visible"]),
    "gate_samples": len(cold) + len(hot),
    "cold_samples": len(cold),
    "hot_samples": len(hot),
    "cold_p95_ms": round(p95(cold), 3),
    "hot_p95_ms": round(p95(hot), 3),
    "first_p95_ms": round(p95(cold), 3),
    "first_key_p95_ms": round(p95(cold), 3),
    "first_key_p50_ms": round(statistics.median(cold), 3) if cold else 0.0,
    "first_key_max_ms": round(max(cold), 3) if cold else 0.0,
    "latency_passed": sum(1 for c in latency_cases if c.get("latency_pass")),
    "latency_total": len(latency_cases),
    "latency_failures": latency_failures,
    "gate_error": "" if cold else "未捕获 gate 样本（探针未注入或 addon 未加载）",
    "paging_isolated": True,
}
# v0.9.615：RSS 也是「同一趟里的真实测量」。每个子进程各采一份，取最大值；
# 分进程跑时每条通道单独一个 fcitx5，所以整进程取各子进程最大、样本数相加。
# addon 真实映射路径：证明这次测的是「装出来的 .so」而不是仓库自编译产物
main_sum = json.loads((out / "main" / "summary.json").read_text(encoding="utf-8"))
if main_sum.get("addon_path"):
    summary["addon_path"] = main_sum["addon_path"]
rss_keys = ("whole_rss_start_kb", "whole_rss_kb", "addon_rss_kb",
            "whole_rss_start_samples", "whole_rss_samples", "addon_samples")
for key in rss_keys:
    vals = [json.loads((d / "summary.json").read_text(encoding="utf-8")).get(key)
            for d in [out / "main", out / "P01", out / "P02", out / "P03"]]
    vals = [v for v in vals if v is not None]
    if vals:
        summary[key] = max(vals)
(out / "summary.json").write_text(
    json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"===== 汇总：功能 {summary['passed']}/{summary['total']}；"
      f"延迟 {summary['latency_passed']}/{summary['latency_total']}；"
      f"冷 P95 {summary['cold_p95_ms']}ms（{summary['cold_samples']} 样本），"
      f"热 P95 {summary['hot_p95_ms']}ms（{summary['hot_samples']} 样本）=====")
for c in cases:
    print(("PASS" if c["pass"] else "FAIL"), c["cid"], c["category"],
          "cold=", c.get("cold_first_ms"), "hot=", c.get("hot_p95_ms"),
          "latency=", c.get("latency_pass"))
raise SystemExit(0 if summary["passed"] == summary["total"] and summary["gate_error"] == "" else 1)
PY
