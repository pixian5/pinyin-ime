#!/bin/bash
# fcitx5 addon 实机验收脚本（v0.9.237）
#
# 兼容两种安装布局：
#   1) 系统包安装：/usr/lib/<triplet>/fcitx5/libpinyinime.so
#   2) 旧 native-build：$NB/opt/fcitx5/...（保留，但不再作为唯一路径）
#
# 环境能力（Xvfb / DBus）缺失时脚本自己起 xvfb-run / dbus-run-session；
# 仍缺失则明确 SKIP 并以 2 退出，不把“环境缺失”算成通过。
set -uo pipefail

# 需要图形显示时用 xvfb-run 起独立 Xvfb（-a 自动挑空闲 display）。
if [ -z "${DISPLAY:-}" ] && command -v xvfb-run >/dev/null 2>&1; then
    exec xvfb-run -a "$0" "$@"
fi
# 需要会话总线时用 dbus-run-session 起独立会话，避免 pkill 掉别的 fcitx。
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-run-session >/dev/null 2>&1; then
    exec dbus-run-session -- "$0" "$@"
fi

first_file() {
    local p
    for p in "$@"; do
        if [ -f "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

NB="${NB:-}"
if [ -n "$NB" ] && [ -d "$NB" ]; then
    ENV="$NB/mamba-env"
    OPT="$NB/opt"
    export PATH="$ENV/bin:$OPT/fcitx5-server/bin:$PATH"
    export LD_LIBRARY_PATH="$ENV/lib:$OPT/fcitx5-server/lib:$OPT/libime/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export XDG_DATA_DIRS="$OPT/fcitx5-server/share:$ENV/share:/usr/share"
    export XDG_CONFIG_DIRS="$OPT/fcitx5-server/etc/xdg:/etc/xdg"
    ADDON_SO=$(first_file "$OPT/fcitx5/lib/fcitx5/libpinyinime.so" \
                          "$OPT/fcitx5-server/lib/fcitx5/libpinyinime.so")
    CONF=$(first_file "$OPT/fcitx5/share/fcitx5/addon/pinyinime.conf" \
                      "$OPT/fcitx5-server/share/fcitx5/addon/pinyinime.conf")
    LM=$(first_file "$OPT/libime/lib/libime/zh_CN.lm" \
                    "$OPT/libime/share/libime/zh_CN.lm")
    DICT=$(first_file "$OPT/libime/share/libime/sc.dict" \
                      "$OPT/libime/lib/libime/sc.dict")
    FCITX_BIN=$(command -v fcitx5 || true)
else
    ADDON_SO=$(first_file /usr/lib/*/fcitx5/libpinyinime.so \
                          /usr/local/lib/fcitx5/libpinyinime.so)
    CONF=$(first_file /usr/share/fcitx5/addon/pinyinime.conf \
                      /usr/local/share/fcitx5/addon/pinyinime.conf)
    LM=$(first_file /usr/lib/*/libime/zh_CN.lm /usr/share/libime/zh_CN.lm)
    DICT=$(first_file /usr/share/libime/sc.dict /usr/lib/*/libime/sc.dict)
    FCITX_BIN=$(command -v fcitx5 || true)
fi

echo "=== fcitx5 addon 实机验收 ==="
echo "  addon: ${ADDON_SO:-<未找到>}"
echo "  conf : ${CONF:-<未找到>}"
echo ""

if [ -z "$ADDON_SO" ] || [ -z "$CONF" ] || [ -z "$LM" ] || [ -z "$DICT" ]; then
    echo "SKIP: 缺少 addon 数据文件，无法验收："
    [ -z "$ADDON_SO" ] && echo "  - libpinyinime.so（检查是否已 dpkg -i / make install）"
    [ -z "$CONF" ] && echo "  - pinyinime.conf"
    [ -z "$LM" ] && echo "  - zh_CN.lm"
    [ -z "$DICT" ] && echo "  - sc.dict"
    exit 2
fi
if [ -z "$FCITX_BIN" ]; then
    echo "SKIP: 找不到 fcitx5 可执行文件"
    exit 2
fi

PASS=0; FAIL=0
check() { if [ "$1" = "0" ]; then echo "  ✓ $2"; PASS=$((PASS+1)); else echo "  ✗ $2"; FAIL=$((FAIL+1)); fi; }

# 1. 检查 addon 二进制
echo "[1] 检查 addon 二进制"
test -f "$ADDON_SO"; check $? "libpinyinime.so 存在"

# 2. 检查 addon 导出符号
echo "[2] 检查 addon 导出符号"
nm -D "$ADDON_SO" 2>/dev/null | grep -q "fcitx_addon_factory"; check $? "fcitx_addon_factory 符号导出"

# 3. 检查 addon 配置文件
echo "[3] 检查 addon 配置"
test -f "$CONF"; check $? "addon pinyinime.conf 存在"
grep -q "\[Addon\]" "$CONF" 2>/dev/null; check $? "addon conf 含 [Addon] 段"
grep -q "Library=libpinyinime" "$CONF" 2>/dev/null; check $? "addon conf 指定 Library=libpinyinime"

# 4. 检查 libime 数据
echo "[4] 检查 libime 数据"
test -f "$LM"; check $? "zh_CN.lm 存在"
test -f "$DICT"; check $? "sc.dict 存在"

# 5. 图形显示（xvfb-run 已启动时直接验证）
echo "[5] 检查 Xvfb 虚拟显示"
if command -v xdpyinfo >/dev/null 2>&1; then
    xdpyinfo >/dev/null 2>&1; check $? "Xvfb 运行中"
else
    echo "  ✗ 缺少 xdpyinfo"; FAIL=$((FAIL+1))
fi

# 6. 检查 DBus session
echo "[6] 检查 DBus session"
test -n "${DBUS_SESSION_BUS_ADDRESS:-}"; check $? "DBus session 已启动"

# 7. 确保 libime 数据可被 addon 找到
echo "[7] 检查 libime 数据可读"
test -r "$LM" && test -r "$DICT"; check $? "libime 数据可读"

# 8. addon 安装位置（系统路径或 native-build 路径）
echo "[8] 检查 addon 安装位置"
test -f "$ADDON_SO"; check $? "addon 已安装"

# 9. 启动 fcitx5 并等待 addon 加载
echo "[9] 启动 fcitx5 server"
RUNTIME=$(mktemp -d /tmp/fcitx-addon-XXXXXX)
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

LOG=/tmp/fcitx5_addon_test.log
rm -f "$LOG"
"$FCITX_BIN" --replace >"$LOG" 2>&1 &
FCITX_PID=$!
for _ in $(seq 1 60); do
    grep -q "Loaded addon pinyinime" "$LOG" 2>/dev/null && break
    sleep 0.1
done
sleep 0.5

# 10. 验证 addon 被加载
echo "[10] 验证 pinyinime addon 加载"
grep -q "Loaded addon pinyinime" "$LOG" 2>/dev/null; check $? "fcitx5 日志含 'Loaded addon pinyinime'"

# 11. 验证 LM 和 dict 加载
echo "[11] 验证语言模型和字典加载"
grep -q "pinyinime: loaded lm=" "$LOG" 2>/dev/null; check $? "fcitx5 日志含 LM 加载成功"

# 12. 验证输入法注册
echo "[12] 验证输入法注册"
grep -q "Found 1 input method(s) in addon pinyinime" "$LOG" 2>/dev/null; check $? "fcitx5 注册了 pinyinime 输入法"

# 13. 验证无致命错误
echo "[13] 验证无致命错误"
if grep -qi "FATAL\|SEGFAULT\|core dump" "$LOG" 2>/dev/null; then
    echo "  ✗ 发现致命错误"; FAIL=$((FAIL+1))
else
    echo "  ✓ 无致命错误"; PASS=$((PASS+1))
fi

# 14. 验证 DBus 服务注册
echo "[14] 验证 DBus 服务注册"
if busctl --user --no-pager list 2>/dev/null | grep -q "org.fcitx.Fcitx5"; then
    echo "  ✓ fcitx5 DBus 服务名已注册"; PASS=$((PASS+1))
else
    echo "  ✗ fcitx5 DBus 服务名未注册"; FAIL=$((FAIL+1))
fi

# 清理：只结束本次启动的 fcitx，不 pkill 其他测试会话
kill "$FCITX_PID" 2>/dev/null
wait "$FCITX_PID" 2>/dev/null
rm -rf "$RUNTIME"

echo ""
echo "=== 验收结果 ==="
echo "  通过: $PASS"
echo "  失败: $FAIL"
echo "  总计: $((PASS+FAIL))"
echo ""

if [ "$FAIL" -eq 0 ]; then
    echo "✓ fcitx5 addon 实机验收全部通过"
    exit 0
else
    echo "✗ 有 $FAIL 项未通过"
    echo "日志: $LOG"
    exit 1
fi
