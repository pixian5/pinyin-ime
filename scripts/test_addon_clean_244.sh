#!/bin/bash
# v0.9.244 干净环境 addon 20 项验收（deb/rpm 通用）。
#
# 与 test_fcitx5_addon.sh 的 18 项区别：
#   - 包完整性自动识别 dpkg / rpm，不把 RPM 环境硬套 dpkg；
#   - 增加 ELF 类型与“重启后仍在”2 项，固定 20 项。
#
# 必须由 xvfb-run + dbus-run-session 包住，例如：
#   xvfb-run -a dbus-run-session -- bash scripts/test_addon_clean_244.sh
set -uo pipefail

PASS=0; FAIL=0
check() { if [ "$1" = "0" ]; then echo "  ✓ $2"; PASS=$((PASS+1)); else echo "  ✗ $2"; FAIL=$((FAIL+1)); fi; }

ADDON_SO=$(ls /usr/lib/*/fcitx5/libpinyinime.so /usr/lib64/fcitx5/libpinyinime.so 2>/dev/null | head -1)
CONF=$(ls /usr/share/fcitx5/addon/pinyinime.conf 2>/dev/null | head -1)
LM=$(ls /usr/share/libime/zh_CN.lm /usr/lib/*/libime/zh_CN.lm /usr/lib64/libime/zh_CN.lm 2>/dev/null | head -1)
DICT=$(ls /usr/share/libime/sc.dict /usr/lib/*/libime/sc.dict 2>/dev/null | head -1)
FCITX_BIN=$(command -v fcitx5 || true)

echo "=== 干净环境 addon 20 项验收 ==="
echo "  addon: ${ADDON_SO:-<未找到>}"
echo "  conf : ${CONF:-<未找到>}"
echo "  lm   : ${LM:-<未找到>}"
echo "  dict : ${DICT:-<未找到>}"

[ -n "$FCITX_BIN" ] || { echo "SKIP: 找不到 fcitx5"; exit 2; }
[ -n "$DISPLAY" ] || { echo "SKIP: 无 DISPLAY"; exit 2; }
[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || { echo "SKIP: 无 DBus session"; exit 2; }

echo "[1] addon 二进制"
test -f "$ADDON_SO"; check $? "libpinyinime.so 存在"
echo "[2] 导出符号"
nm -D "$ADDON_SO" 2>/dev/null | grep -q "fcitx_addon_factory"; check $? "fcitx_addon_factory 符号导出"
echo "[3] addon 配置"
test -f "$CONF"; check $? "pinyinime.conf 存在"
grep -q "\[Addon\]" "$CONF" 2>/dev/null; check $? "conf 含 [Addon]"
grep -q "Library=libpinyinime" "$CONF" 2>/dev/null; check $? "conf 指定 Library=libpinyinime"
echo "[4] libime 数据"
test -s "$LM"; check $? "zh_CN.lm 存在"
test -s "$DICT"; check $? "sc.dict 存在"
test -r "$LM" && test -r "$DICT"; check $? "libime 数据可读"
echo "[5] 图形与会话"
if command -v xdpyinfo >/dev/null 2>&1; then xdpyinfo >/dev/null 2>&1; check $? "Xvfb/显示可用"; else XN=${DISPLAY#*:}; XN=${XN%%.*}; test -S "/tmp/.X11-unix/X$XN"; check $? "Xvfb/显示可用"; fi
test -n "${DBUS_SESSION_BUS_ADDRESS:-}"; check $? "DBus session 可用"
echo "[6] 包归属与完整性"
PKG=""
if command -v dpkg-query >/dev/null 2>&1; then
    PKG=$(dpkg-query -S "$ADDON_SO" 2>/dev/null | head -1 | cut -d: -f1)
    DPKG_V_LOG=/tmp/addon_clean_dpkgV.log
    if [ -n "$PKG" ]; then
        dpkg -V "$PKG" >"$DPKG_V_LOG" 2>&1 || true
        BAD=$(grep -vE '^missing[[:space:]]+/usr/share/doc/' "$DPKG_V_LOG" || true)
        [ -n "$PKG" ] && [ -z "$BAD" ]; check $? "dpkg -V $PKG 无差异"
    else
        check 1 "dpkg 能查到 addon 所属包"
    fi
elif command -v rpm >/dev/null 2>&1; then
    PKG=$(rpm -qf "$ADDON_SO" 2>/dev/null | head -1)
    RPM_V_LOG=/tmp/addon_clean_rpmV.log
    if [ -n "$PKG" ]; then
        rpm -V --nodeps "$PKG" >"$RPM_V_LOG" 2>&1 || true
        BAD=$(grep -vE '^missing[[:space:]]+/usr/share/doc/' "$RPM_V_LOG" || true)
        [ -n "$PKG" ] && [ -z "$BAD" ]; check $? "rpm -V $PKG 无差异"
    else
        check 1 "rpm 能查到 addon 所属包"
    fi
else
    check 1 "找不到 dpkg/rpm，无法验证包归属"
fi
OWN_BAD=""
for f in "$ADDON_SO" "$CONF"; do
    [ "$(stat -c '%u:%g' "$f" 2>/dev/null)" = "0:0" ] || OWN_BAD="$OWN_BAD $f(owner)"
    [ -L "$f" ] && OWN_BAD="$OWN_BAD $f(symlink)"
done
[ -z "$OWN_BAD" ]; check $? "addon/conf 为 root:root 且非符号链接"
echo "[7] ELF 类型"
if command -v readelf >/dev/null 2>&1; then
    readelf -h "$ADDON_SO" 2>/dev/null | grep -q 'DYN (Shared object file)'; check $? "libpinyinime.so 是共享库 ELF"
else
    file "$ADDON_SO" 2>/dev/null | grep -q 'ELF.*shared object'; check $? "libpinyinime.so 是共享库 ELF"
fi

# 独立运行目录；不污染系统配置。
RUNTIME=$(mktemp -d /tmp/fcitx-addon-clean-XXXXXX)
chmod 700 "$RUNTIME"
export XDG_RUNTIME_DIR="$RUNTIME"
export XDG_CONFIG_HOME="$RUNTIME/config"
export XDG_DATA_HOME="$RUNTIME/data"
mkdir -p "$XDG_CONFIG_HOME/fcitx5" "$XDG_DATA_HOME"
cat > "$XDG_CONFIG_HOME/fcitx5/profile" << 'PROFILE'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyinime

[Groups/0/Items/0]
Name=pinyinime
Layout=

[GroupOrder]
0=Default
PROFILE

LOG=/tmp/fcitx5_addon_clean_244.log
rm -f "$LOG"
echo "[8] 启动 fcitx5"
"$FCITX_BIN" --replace >"$LOG" 2>&1 &
FCITX_PID=$!
for _ in $(seq 1 80); do
    grep -q "Loaded addon pinyinime" "$LOG" 2>/dev/null && break
    kill -0 "$FCITX_PID" 2>/dev/null || break
    sleep 0.1
done
sleep 0.5
kill -0 "$FCITX_PID" 2>/dev/null; check $? "fcitx5 进程存活"
grep -q "Loaded addon pinyinime" "$LOG" 2>/dev/null; check $? "加载 pinyinime addon"
grep -q "pinyinime: loaded lm=" "$LOG" 2>/dev/null; check $? "语言模型加载成功"
grep -q "Found 1 input method(s) in addon pinyinime" "$LOG" 2>/dev/null; check $? "注册 pinyinime 输入法"
if grep -qi "FATAL\|SEGFAULT\|core dump" "$LOG" 2>/dev/null; then check 1 "无致命错误"; else check 0 "无致命错误"; fi
busctl --user --no-pager list 2>/dev/null | grep -q "org.fcitx.Fcitx5"; check $? "DBus 服务已注册"
echo "[9] 重启 fcitx5（-r）"
fcitx5-remote -r >/tmp/fcitx5_remote_r.log 2>&1
RC=$?
sleep 0.8
kill -0 "$FCITX_PID" 2>/dev/null && [ "$RC" = "0" ]; check $? "fcitx5-remote -r 成功且进程未退出"

kill "$FCITX_PID" 2>/dev/null
wait "$FCITX_PID" 2>/dev/null
rm -rf "$RUNTIME"

echo ""
echo "=== addon 20 项结果 ==="
echo "  通过: $PASS"
echo "  失败: $FAIL"
echo "  总计: $((PASS+FAIL))"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 20 ] && exit 0
exit 1
