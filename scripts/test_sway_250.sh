#!/bin/bash
# v0.9.250 sway headless 备用 Wayland 验收：检查 input-method-v2、起 fcitx5/GTK3、wtype 真按键、grim 截图。
# 必须在 chroot 内 root 运行；只跑真实 Wayland，不借用 X11。
set -uo pipefail
OUT="${1:-/tmp/sway250}"
RT="$OUT/runtime"
CFG="$OUT/config"
rm -rf "$OUT"; mkdir -p "$RT" "$CFG/fcitx5"; chmod 700 "$RT"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }

export XDG_RUNTIME_DIR="$RT"
export XDG_CONFIG_HOME="$CFG"
export WLR_BACKENDS=headless
export WLR_LIBINPUT_NO_DEVICES=1
export WLR_RENDERER=pixman
export WLR_HEADLESS_OUTPUTS=1
export WAYLAND_DISPLAY=wayland-sway250
cat > "$CFG/sway.conf" <<'EOF'
output HEADLESS-1 resolution 1024x768
EOF
cat > "$CFG/fcitx5/profile" <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyinime
[Groups/0/Items/0]
Name=pinyinime
Layout=
[GroupOrder]
0=Default
EOF

SWAY_PID=""; FC_PID=""; APP_PID=""
cleanup(){
  [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null || true
  [ -n "$FC_PID" ] && kill "$FC_PID" 2>/dev/null || true
  [ -n "$SWAY_PID" ] && kill "$SWAY_PID" 2>/dev/null || true
}
trap cleanup EXIT

echo "=== sway headless Wayland 验收 ==="
sway -c "$CFG/sway.conf" -d >"$OUT/sway.log" 2>&1 &
SWAY_PID=$!
for _ in $(seq 1 100); do ls "$RT"/wayland-* >/dev/null 2>&1 && break; sleep .1; done
WL_SOCK=$(ls "$RT"/wayland-* 2>/dev/null | grep -v '\.lock' | head -1 || true)
if [ -n "$WL_SOCK" ]; then
  export WAYLAND_DISPLAY="$(basename "$WL_SOCK")"
  ok "sway headless 已建立（PID $SWAY_PID，$WAYLAND_DISPLAY）"
else
  ng "sway 未建立 socket"; tail -20 "$OUT/sway.log"; exit 1
fi
SWAYSOCK=$(ls "$RT"/sway-ipc.*.sock 2>/dev/null | head -1 || true)
[ -n "$SWAYSOCK" ] && export SWAYSOCK || true
sleep 1
wayland-info >"$OUT/wayland-info.txt" 2>&1 || true
grep -E "zwp_input_method_manager|zwp_text_input_manager|zwp_virtual_keyboard" "$OUT/wayland-info.txt" >"$OUT/input-protocols.txt" || true
cat "$OUT/input-protocols.txt"
grep -q 'zwp_input_method_manager_v2' "$OUT/wayland-info.txt" && ok "sway 暴露 input-method-v2" || ng "sway 未暴露 input-method-v2"
grep -q 'zwp_virtual_keyboard_manager_v1' "$OUT/wayland-info.txt" && ok "sway 暴露 virtual-keyboard" || ng "sway 未暴露 virtual-keyboard"

# classicui 依赖 input-panel；headless sway 没有面板协议时禁用 UI，只验 waylandim 提交。
fcitx5 -D --disable=classicui --verbose default=5 >"$OUT/fcitx.log" 2>&1 &
FC_PID=$!
for _ in $(seq 1 100); do grep -q 'Loaded addon pinyinime' "$OUT/fcitx.log" 2>/dev/null && break; sleep .1; done
sleep 1
grep -q 'Loaded addon waylandim' "$OUT/fcitx.log" && ok "waylandim addon 已加载" || ng "waylandim addon 未加载"
grep -q 'Loaded addon pinyinime' "$OUT/fcitx.log" && ok "pinyinime addon 已加载" || ng "pinyinime addon 未加载"

GDK_BACKEND=wayland WAYLAND_PROBE_OUT="$OUT/wayland_gtk_out.txt" \
  python3 /src/scripts/wayland_gtk_app.py >"$OUT/gtk.log" 2>&1 &
APP_PID=$!
sleep 2
kill -0 "$APP_PID" 2>/dev/null && ok "GTK3 Wayland 客户端存活" || ng "GTK3 Wayland 客户端未存活"
if [ -n "${SWAYSOCK:-}" ]; then
  swaymsg -s "$SWAYSOCK" '[title="wayland-250"] focus' >/dev/null 2>&1 || true
fi
sleep 1
command -v wtype >/dev/null && ok "wtype 在位" || ng "wtype 缺失"
wtype -s 300 'nihao ' >"$OUT/wtype.log" 2>&1 || true
sleep 2
if [ -s "$OUT/wayland_gtk_out.txt" ] && grep -q '你好' "$OUT/wayland_gtk_out.txt"; then
  ok "Wayland 真链路上屏：$(cat "$OUT/wayland_gtk_out.txt")"
else
  ng "Wayland 未上屏（输出：$(cat "$OUT/wayland_gtk_out.txt" 2>/dev/null | head -c 120)）"
fi
if command -v grim >/dev/null; then
  grim "$OUT/screen.png" >"$OUT/grim.log" 2>&1 && ok "grim 截图：$OUT/screen.png" || ng "grim 截图失败"
else
  ng "grim 缺失"
fi

echo ""
echo "===== sway：通过 $PASS / 失败 $FAIL ====="
[ "$FAIL" -eq 0 ] || exit 1
