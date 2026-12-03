#!/bin/bash
# v0.9.252 CI 门：读取真实测量摘要，整进程 <=82MB、addon <=70MB、首字 P95 <=8ms。
# 摘要 JSON 至少包含 whole_rss_kb / addon_rss_kb / first_p95_ms（或 perf_gate.py 支持的别名）。
# 缺摘要或任一指标超限都必须非 0，禁止用“没有数据”放行。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
SUMMARY="${1:-${PERF_GATE_SUMMARY:-release/$(cat VERSION)/perf-summary.json}}"
if [ ! -s "$SUMMARY" ]; then
    echo "!! 性能门缺少摘要: $SUMMARY" >&2
    exit 2
fi
python3 scripts/perf_gate.py --summary "$SUMMARY"
