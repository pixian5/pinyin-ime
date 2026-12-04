#!/bin/bash
# v0.9.254 CI 门：读取真实测量摘要，整进程 <=82MB、addon <=70MB、
# 冷启动 P95 <=10ms、热路径 P95 <=8ms。
# 摘要 JSON 至少包含 whole_rss_kb / addon_rss_kb / cold_p95_ms / hot_p95_ms
# （或 perf_gate.py 支持的别名；旧摘要缺 hot_p95_ms 时按 cold 同值兼容）。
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
