#!/bin/bash
# v0.9.250 weston headless Wayland 验收：先查协议，再起 fcitx5/GTK3。
# 结论只写本脚本真实观察；weston 缺 input-method 时必须明确失败，不拿 X11 结果冒充。
set -uo pipefail
OUT="${1:-/tmp/weston250}"
RT="$OUT/runtime"
CFG="$OUT/config"
rm -rf "$OUT"; mkdir -p "$RT" "$CFG/fcitx5"; chmod 700 "$RT"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }

export XDG_RUNTIME_DIR="$RT"
export XDG_CONFIG_HOME="$CFG"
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

WS_PID=""; FC_PID=""; APP_PID=""
cleanup(){
  [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null || true
  [ -n "$FC_PID" ] && kill "$FC_PID" 2>/dev/null || true
  [ -n "$WS_PID" ] && kill "$WS_PID" 2>/dev/null || true
}
trap cleanup EXIT

echo "=== weston headless Wayland 验收 ==="
weston --backend=headless --socket=wayland-250 --width=1024 --height=768 \
  --idle-time=0 --log="$OUT/weston.log" >"$OUT/weston.out" 2>&1 &
WS_PID=$!
for _ in $(seq 1 80); do [ -S "$RT/wayland-250" ] && break; sleep .1; done
[ -S "$RT/wayland-250" ] && ok "weston headless 已建立（PID $WS_PID）" || { ng "weston 未建立 socket"; exit 1; }

export WAYLAND_DISPLAY=wayland-250
wayland-info >"$OUT/wayland-info.txt" 2>&1 || true
grep -E "zwp_input_method_manager|zwp_text_input_manager|zwp_virtual_keyboard" "$OUT/wayland-info.txt" >"$OUT/input-protocols.txt" || true
cat "$OUT/input-protocols.txt"
if grep -q 'zwp_input_method_manager' "$OUT/wayland-info.txt"; then
  ok "weston 暴露 input-method manager"
  IM_OK=1
else
  ng "weston 未暴露 zwp_input_method_manager_v1/v2（fcitx5 waylandim 无协议入口）"
  IM_OK=0
fi
if grep -q 'zwp_virtual_keyboard_manager' "$OUT/wayland-info.txt"; then
  ok "weston 暴露 virtual-keyboard"
  VK_OK=1
else
  ng "weston 未暴露 zwp_virtual_keyboard_manager（无法注入按键）"
  VK_OK=0
fi

# 默认 UI 先跑一次，保留真实崩溃证据。
fcitx5 -D --verbose default=5 >"$OUT/fcitx-default.log" 2>&1 &
FC_PID=$!
sleep 2
if kill -0 "$FC_PID" 2>/dev/null; then
  ok "默认 fcitx5 进程存活"
else
  ng "默认 fcitx5 进程退出（见 fcitx-default.log）"
fi
grep -E "zwp_input_panel|Wayland connection got error|Loaded addon pinyinime|Loaded addon waylandim" \
  "$OUT/fcitx-default.log" | head -20 >"$OUT/fcitx-default-key.log" || true
cat "$OUT/fcitx-default-key.log"
kill "$FC_PID" 2>/dev/null || true; wait "$FC_PID" 2>/dev/null || true
FC_PID=""

# 禁用 classicui 再跑，确认 waylandim 能加载但仍缺协议。
fcitx5 -D --disable=classicui --verbose default=5 >"$OUT/fcitx-noui.log" 2>&1 &
FC_PID=$!
for _ in $(seq 1 100); do grep -q 'Loaded addon pinyinime' "$OUT/fcitx-noui.log" 2>/dev/null && break; sleep .1; done
sleep 1
grep -q 'Loaded addon waylandim' "$OUT/fcitx-noui.log" && ok "waylandim addon 可加载" || ng "waylandim addon 未加载"
grep -qE 'input method.*(not|fail|error)|zwp_input_method' "$OUT/fcitx-noui.log" && \
  ng "fcitx5 日志显示 input-method 协议不可用" || true

# GTK3 真 Wayland 客户端：能起窗口，但没有输入注入器，不能把“窗口起来”算上屏。
GDK_BACKEND=wayland WAYLAND_PROBE_OUT="$OUT/wayland_gtk_out.txt" python3 /src/scripts/wayland_gtk_app.py >"$OUT/gtk.log" 2>&1 &
APP_PID=$!
sleep 2
if kill -0 "$APP_PID" 2>/dev/null; then
  ok "GTK3 Wayland 客户端进程存活（未证明上屏）"
else
  ng "GTK3 Wayland 客户端未存活"
fi
if [ "$IM_OK" = 1 ] && [ "$VK_OK" = 1 ]; then
  command -v wtype >/dev/null && wtype -s 200 'nihao ' >/dev/null 2>&1 || true
  sleep 1
fi
if [ -s "$OUT/wayland_gtk_out.txt" ] && grep -q '你好' "$OUT/wayland_gtk_out.txt"; then
  ok "Wayland 真链路上屏：$OUT/wayland_gtk_out.txt"
else
  ng "Wayland 未上屏（输出：$(cat "$OUT/wayland_gtk_out.txt" 2>/dev/null | head -c 80)）"
fi

echo ""
echo "===== weston：通过 $PASS / 失败 $FAIL；input_method=$IM_OK virtual_keyboard=$VK_OK ====="
[ "$FAIL" -eq 0 ] || exit 1
