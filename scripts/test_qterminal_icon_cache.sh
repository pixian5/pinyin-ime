#!/bin/bash
# v0.9.239 qterminal hicolor 缓存双路径验收：
#   1) 有 sudo：sudo chroot 生成 root-owned icon-theme.cache；
#   2) 无 sudo 可移植：复制主题到 /tmp，proot 绑定后生成用户可写缓存。
# 只跑 qt5-qterminal，避免整矩阵；不改输入法。
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PROOT_BIN=${PROOT_BIN:-/tmp/proot55}
[ -x "$PROOT_BIN" ] || { echo "SKIP: 缺 proot 5.5（PROOT_BIN=$PROOT_BIN）" >&2; exit 2; }

CACHE="${REAL_APP_ROOT:-/home/user/chroots/noble24}/usr/share/icons/hicolor/icon-theme.cache"
run_one() {
    local mode="$1" tag="$2"
    local log="/tmp/qcache_${tag}.log" json="/tmp/qcache_${tag}.json"
    echo "== qterminal cache: $mode =="
    ICON_CACHE_MODE="$mode" REAL_APP_FILTER=qt5-qterminal PROOT_BIN="$PROOT_BIN" \
        bash scripts/run_real_app_matrix_proot.sh >"$log" 2>&1
    local rc=$?
    cp /tmp/real_app_matrix.json "$json" 2>/dev/null || true
    if [ ! -s "$json" ]; then
        echo "FAIL: 没有矩阵 JSON（rc=$rc），见 $log" >&2; return 1
    fi
    python3 - "$json" "$tag" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); r = d["rows"][0]
print(json.dumps({"mode": sys.argv[2], "pass": r["pass"],
                  "window_ms": r.get("timings", {}).get("window_ms"),
                  "checks": r.get("checks")}, ensure_ascii=False))
sys.exit(0 if r["pass"] else 1)
PY
}

fail=0
if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    run_one sudo sudo || fail=1
else
    echo "SKIP: 无 sudo，跳过“有 sudo”路径"
fi

# 强制 portable 时先移走 root 缓存，证明不是偷偷复用旧缓存；无 sudo 则
# 只能保留缓存直接验证 proot 绑定路径。
RESTORE=0
if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null && [ -f "$CACHE" ]; then
    sudo mv "$CACHE" "$CACHE.bak239"; RESTORE=1
    trap 'if [ "$RESTORE" = 1 ]; then sudo mv "$CACHE.bak239" "$CACHE" 2>/dev/null || true; fi' EXIT
fi
run_one portable portable || fail=1
if [ "$RESTORE" = 1 ]; then
    sudo mv "$CACHE.bak239" "$CACHE"; RESTORE=0; trap - EXIT
fi

[ "$fail" = 0 ] && echo "✓ qterminal 缓存双路径通过" || echo "✗ qterminal 缓存双路径失败" >&2
exit "$fail"
