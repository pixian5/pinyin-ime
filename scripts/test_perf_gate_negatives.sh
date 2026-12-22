#!/bin/bash
# v0.9.254 性能门负例：冷启动 10ms / 热路径 8ms 双阈值超限必须非 0，正例必须 0。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# v0.9.618：日志别写 /tmp 固定名。/tmp 带 sticky 位，一旦先用 sudo 跑过门禁（本机常态：
# preflight 要 chroot，必须 root），root 建的同名日志就让普通用户连重定向都打不开，
# 现象是「正例 -> 1（期望 0）」并 tail 出上一次跑的旧日志（看着像性能真的超了，其实没跑）。
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/perf-gate-neg.XXXXXX")"
trap 'rm -rf "$TMPD"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }
run_expect(){ local name="$1" want="$2"; shift 2; python3 scripts/perf_gate.py "$@" >$TMPD/case.log 2>&1; local rc=$?; if [ "$rc" -eq "$want" ]; then ok "$name -> $rc"; else ng "$name -> $rc（期望 $want）"; tail -3 $TMPD/case.log | sed 's/^/     /'; fi; }
run_expect "正例" 0 --whole-rss-kb 78796 --addon-rss-kb 66984 --cold-p95-ms 5.755 --hot-p95-ms 5.100
run_expect "整进程负例" 1 --whole-rss-kb 82001 --addon-rss-kb 66984 --cold-p95-ms 5.755 --hot-p95-ms 5.100
run_expect "addon 负例" 1 --whole-rss-kb 78796 --addon-rss-kb 70001 --cold-p95-ms 5.755 --hot-p95-ms 5.100
run_expect "冷启动负例" 1 --whole-rss-kb 78796 --addon-rss-kb 66984 --cold-p95-ms 10.001 --hot-p95-ms 5.100
run_expect "热路径负例" 1 --whole-rss-kb 78796 --addon-rss-kb 66984 --cold-p95-ms 5.755 --hot-p95-ms 8.001
echo "性能门负例：通过 $PASS / 失败 $FAIL"
[ "$FAIL" -eq 0 ]
