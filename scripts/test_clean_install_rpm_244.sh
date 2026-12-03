#!/bin/bash
# v0.9.244 Fedora 41 干净环境 rpm 安装/卸载 + 重启/重登验收。
# 包路径默认 /pkgs/pinyin-ime-0.9.244-1.x86_64.rpm；必须在 Fedora chroot/proot 内 root 运行。
set -uo pipefail
PKG="${1:-/pkgs/pinyin-ime-0.9.244-1.x86_64.rpm}"
VER=$(cat /src/VERSION 2>/dev/null || echo 0.9.244)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }
check(){ local n="$1"; shift; if "$@" >/tmp/rpm244_out.log 2>&1; then ok "$n"; else ng "$n"; sed -n '1,5p' /tmp/rpm244_out.log | sed 's/^/     /'; fi; }

echo "=== Fedora 41 干净 rpm 验收（$VER）==="
cat /etc/fedora-release
[ -f "$PKG" ] || { echo "缺包: $PKG"; exit 2; }
rpm -e --nodeps pinyin-ime >/dev/null 2>&1 || true

echo "[1] rpm -ivh 安装（不忽略依赖）"
if rpm -ivh "$PKG" >/tmp/rpm244_install.log 2>&1; then
    ok "rpm -ivh 返回 0，无依赖缺失"
else
    ng "rpm -ivh 失败"; sed -n '1,12p' /tmp/rpm244_install.log | sed 's/^/     /'
    exit 1
fi
check "rpm 已注册且版本 = $VER" bash -c "rpm -q pinyin-ime --qf '%{VERSION}' | grep -qx '$VER'"
check "CLI --version = $VER" bash -c "[ \"\$(pinyin_ime_cli --version 2>/dev/null)\" = \"pinyin_ime_cli $VER\" ]"
check "addon .so 在位" test -f /usr/lib64/fcitx5/libpinyinime.so
check "addon conf 版本 = $VER" bash -c "grep -qx 'Version=$VER' /usr/share/fcitx5/addon/pinyinime.conf"
check "字符重排模型在位" test -s /usr/share/pinyin-ime/char_trigram.bin
check "CLI 解码 nihao → 你好" bash -c "printf 'nihao\n' | pinyin_ime_cli --quiet --top1 2>/dev/null | head -1 | grep -qx '你好'"
check "rpm -V 无差异" bash -c 'rpm -V --nodeps pinyin-ime >/tmp/rpm244_rpmV.log 2>&1; ! grep -vE "^missing[[:space:]]+/usr/share/doc/" /tmp/rpm244_rpmV.log | grep -q .'

echo "[2] addon 20/20（首次加载 + -r 重启）"
rm -f /tmp/.X77-lock /tmp/.X11-unix/X77
if xvfb-run -n 77 dbus-run-session -- bash /src/scripts/test_addon_clean_244.sh >/tmp/rpm244_addon.log 2>&1; then
    grep -q '总计: 20' /tmp/rpm244_addon.log && ok "addon 20/20" || ng "addon 计数不是 20"
else
    ng "addon 20/20 失败"; tail -20 /tmp/rpm244_addon.log | sed 's/^/     /'
fi

echo "[3] 注销重登（新 DBus session 再起 fcitx5）"
cat > /tmp/rpm244_login.sh <<'EOF'
set -e
export XDG_RUNTIME_DIR=$(mktemp -d /tmp/fcitx-login-XXXX)
chmod 700 "$XDG_RUNTIME_DIR"
export XDG_CONFIG_HOME="$XDG_RUNTIME_DIR/config"
mkdir -p "$XDG_CONFIG_HOME/fcitx5"
cat > "$XDG_CONFIG_HOME/fcitx5/profile" <<'P'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyinime
[Groups/0/Items/0]
Name=pinyinime
Layout=
[GroupOrder]
0=Default
P
fcitx5 --replace > /tmp/fcitx-login.log 2>&1 & P=$!
for i in $(seq 1 80); do grep -q 'Loaded addon pinyinime' /tmp/fcitx-login.log && break; sleep .1; done
grep -q 'Loaded addon pinyinime' /tmp/fcitx-login.log
fcitx5-remote -e >/dev/null 2>&1 || true
wait $P 2>/dev/null || true
EOF
rm -f /tmp/.X77-lock /tmp/.X11-unix/X77
if xvfb-run -n 77 dbus-run-session -- bash /tmp/rpm244_login.sh >/tmp/rpm244_relogin.log 2>&1; then
    ok "注销重登后 addon 加载"
else
    ng "注销重登后 addon 未加载"; tail -10 /tmp/rpm244_relogin.log | sed 's/^/     /'
fi

echo "[4] 卸载"
pkill -f '/usr/bin/fcitx5' >/dev/null 2>&1 || true
if rpm -e pinyin-ime >/tmp/rpm244_remove.log 2>&1; then ok "rpm -e 返回 0"; else ng "rpm -e 失败"; sed -n '1,8p' /tmp/rpm244_remove.log | sed 's/^/     /'; fi
check "卸载后 CLI 已移除" bash -c '! test -e /usr/bin/pinyin_ime_cli'
check "卸载后 addon 已移除" bash -c '! test -e /usr/lib64/fcitx5/libpinyinime.so'
check "卸载后字符模型已移除" bash -c '! test -e /usr/share/pinyin-ime/char_trigram.bin'
check "卸载后 libime sc.dict 保留" test -f /usr/share/libime/sc.dict
check "卸载后 libime zh_CN.lm 保留" bash -c 'test -f /usr/share/libime/zh_CN.lm || test -f /usr/lib64/libime/zh_CN.lm'

echo ""
echo "===== Fedora rpm 干净验收：通过 $PASS / 失败 $FAIL ====="
[ "$FAIL" -eq 0 ] || exit 1
