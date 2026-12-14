#!/bin/bash
# D 语义四口径矩阵结构单测（v0.9.446）
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

OUT="$(python3 scripts/d_semantics_matrix.py --env ci)"
TOTAL=0
PASS=0
FAIL=0

check() { # 说明 表达式
    local desc="$1"; shift
    TOTAL=$((TOTAL + 1))
    if "$@"; then
        PASS=$((PASS + 1)); echo "  ok   $desc"
    else
        FAIL=$((FAIL + 1)); echo "  FAIL $desc"
    fi
}

check "输出 5 行（表头 + 四口径）" test "$(printf '%s\n' "$OUT" | wc -l)" -eq 5
check "表头 11 列" test "$(printf '%s\n' "$OUT" | head -1 | awk -F'\t' '{print NF}')" -eq 11
check "包含 host+run" bash -c 'printf "%s\n" "$1" | grep -q "^host+run	"' _ "$OUT"
check "每行 11 列" bash -c 'awk -F"\t" "NF!=11{exit 1}" <<< "$1"' _ "$OUT"
check "四口径 runs 一致" bash -c 'awk -F"\t" "NR>1{print \$2}" <<< "$1" | sort -u | wc -l | grep -qx 1' _ "$OUT"

echo "D_SEMANTICS_MATRIX_TEST $PASS/$TOTAL"
[ "$FAIL" -eq 0 ]
