#!/bin/bash
# v0.9.240：VS Code CDP DOM 就绪的 3 主题 × 2 缩放识别矩阵。
#
# 每个组合只启动 VS Code 并等 CDP DOM 就绪，不跑输入用例；完整 7/7 由
# run_real_app_matrix_proot.sh 单独跑。CDP 不可用时 Python 侧会记录回退原因。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PROOT_BIN=${PROOT_BIN:-}
if [ -z "$PROOT_BIN" ] || [ ! -x "$PROOT_BIN" ]; then
    echo "SKIP: 需要 PROOT_BIN 指向 proot 5.5" >&2
    exit 2
fi

THEMES=("Default Dark+" "Default Light+" "Default High Contrast")
SCALES=(0 1)
IDX=0
PASS=0
TOTAL=0
ROWS=()
for theme in "${THEMES[@]}"; do
    for scale in "${SCALES[@]}"; do
        IDX=$((IDX + 1)); TOTAL=$((TOTAL + 1))
        LOG="/tmp/vscode_cdp_${IDX}.log"
        JSON="/tmp/vscode_cdp_${IDX}.json"
        echo "== [$IDX] theme=$theme scale=$scale =="
        VSCODE_THEME="$theme" VSCODE_SCALE="$scale" \
        VSCODE_DATA_DIR="/tmp/vscode-data-cdp-${IDX}" \
        REAL_APP_FILTER=electron-vscode REAL_APP_READY_ONLY=1 \
        PROOT_BIN="$PROOT_BIN" \
            bash scripts/run_real_app_matrix_proot.sh >"$LOG" 2>&1
        rc=$?
        cp /tmp/real_app_matrix.json "$JSON" 2>/dev/null || true
        read -r ok method wb launch < <(python3 - "$JSON" <<'PY'
import json, sys
try:
    d=json.load(open(sys.argv[1]))
    row=d["rows"][0]
    w=row.get("vscode_workbench", {})
    print("1" if row.get("pass") else "0",
          w.get("method", "none"),
          w.get("ms", ""),
          row.get("timings", {}).get("since_launch_ms", ""))
except Exception:
    print("0 none - -")
PY
)
        [ "$rc" = 0 ] && [ "$ok" = 1 ] && PASS=$((PASS+1))
        echo "  pass=$ok method=$method workbench_ms=$wb since_launch_ms=$launch rc=$rc"
        ROWS+=("$IDX|$theme|$scale|$ok|$method|$wb|$launch|$rc")
    done
done

echo ""
echo "=== CDP 就绪矩阵：$PASS/$TOTAL ==="
printf '%s\n' "${ROWS[@]}"
[ "$PASS" -eq "$TOTAL" ]
