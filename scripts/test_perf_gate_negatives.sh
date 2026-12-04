#!/bin/bash
# v0.9.254 性能门负例：冷启动 10ms / 热路径 8ms 双阈值超限必须非 0，正例必须 0。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }
run_expect(){ local name="$1" want="$2"; shift 2; python3 scripts/perf_gate.py "$@" >/tmp/perf_gate_case.log 2>&1; local rc=$?; if [ "$rc" -eq "$want" ]; then ok "$name -> $rc"; else ng "$name -> $rc（期望 $want）"; tail -3 /tmp/perf_gate_case.log | sed 's/^/     /'; fi; }
run_expect "正例" 0 --whole-rss-kb 78796 --addon-rss-kb 66984 --cold-p95-ms 5.755 --hot-p95-ms 5.100
run_expect "整进程负例" 1 --whole-rss-kb 82001 --addon-rss-kb 66984 --cold-p95-ms 5.755 --hot-p95-ms 5.100
run_expect "addon 负例" 1 --whole-rss-kb 78796 --addon-rss-kb 70001 --cold-p95-ms 5.755 --hot-p95-ms 5.100
run_expect "冷启动负例" 1 --whole-rss-kb 78796 --addon-rss-kb 66984 --cold-p95-ms 10.001 --hot-p95-ms 5.100
run_expect "热路径负例" 1 --whole-rss-kb 78796 --addon-rss-kb 66984 --cold-p95-ms 5.755 --hot-p95-ms 8.001
echo "性能门负例：通过 $PASS / 失败 $FAIL"
[ "$FAIL" -eq 0 ]
