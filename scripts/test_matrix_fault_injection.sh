#!/bin/bash
# v0.9.240 矩阵故障注入：验证诊断码不会被“上屏旧文件”掩盖。
#
# 两种故障都用 electron-vscode 目标，故意把 /tmp/vscode_commit.txt 预置成
# “你好”。如果诊断逻辑偷偷读旧文件，就会误判 PASS；本脚本要求：
#   pass=false、diagnosis 精确匹配、stale_commit_seeded=true、结果里没有 commit。
#
# 需要 proot 5.5（run_real_app_matrix_proot.sh 会检查）；缺失时明确 SKIP。
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROOT_BIN=${PROOT_BIN:-}
if [ -z "$PROOT_BIN" ]; then
    for c in /tmp/proot55 proot55 proot; do
        if command -v "$c" >/dev/null 2>&1; then PROOT_BIN=$(command -v "$c"); break; fi
    done
fi
if [ -z "$PROOT_BIN" ] || ! "$PROOT_BIN" --version 2>&1 | grep -q 'v5\.5'; then
    echo "SKIP: 缺 proot 5.5，无法跑真实应用矩阵故障注入" >&2
    exit 2
fi

run_one() {
    local mode="$1" expected="$2" startup="${3:-}" ready="${4:-}"
    local log="/tmp/matrix_fault_${mode}.log"
    local json="/tmp/matrix_fault_${mode}.json"
    local envs=(REAL_APP_FAULT="$mode" REAL_APP_FILTER=electron-vscode PROOT_BIN="$PROOT_BIN")
    [ -n "$startup" ] && envs+=(REAL_APP_FAULT_STARTUP="$startup")
    [ -n "$ready" ] && envs+=(REAL_APP_READY_TIMEOUT="$ready")
    echo "== 故障注入: $mode =="
    env "${envs[@]}" bash scripts/run_real_app_matrix_proot.sh >"$log" 2>&1
    local rc=$?
    cp /tmp/real_app_matrix.json "$json" 2>/dev/null || true
    if [ ! -s "$json" ]; then
        echo "FAIL: 没有生成 $json（rc=$rc），见 $log" >&2
        return 1
    fi
    python3 - "$json" "$expected" <<'PY'
import json, sys
p, expected = sys.argv[1], sys.argv[2]
d = json.load(open(p))
rows = d.get("rows") or []
if len(rows) != 1:
    print("FAIL: rows=%d，期望 1" % len(rows)); sys.exit(1)
r = rows[0]
checks = {
    "pass_false": r.get("pass") is False,
    "diagnosis": r.get("diagnosis") == expected,
    "stale_seeded": r.get("stale_commit_seeded") is True,
    "commit_not_read": "commit" not in r,
}
print(json.dumps({"mode": expected, "diagnosis": r.get("diagnosis"),
                  "stale_commit_seeded": r.get("stale_commit_seeded"),
                  "commit_present": "commit" in r,
                  "checks": checks}, ensure_ascii=False))
if not all(checks.values()):
    sys.exit(1)
PY
    local prc=$?
    if [ "$prc" -ne 0 ]; then
        echo "FAIL: $mode 诊断断言失败，日志 $log" >&2
        return 1
    fi
    echo "PASS: $mode -> $expected（旧文件未被读取）"
}

fail=0
run_one window_not_found window_not_found 2 || fail=1
run_one workbench_not_ready vscode_workbench_not_ready 2 4 || fail=1
if [ "$fail" -ne 0 ]; then
    echo "✗ 故障注入未全部通过" >&2
    exit 1
fi
echo "✓ 故障注入 2/2：诊断码未被旧上屏文件掩盖"
