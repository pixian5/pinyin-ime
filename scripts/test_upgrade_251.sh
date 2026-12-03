#!/bin/bash
# v0.9.251 升级路径验收：0.9.248 已装 → 直接 dpkg -i 覆盖 0.9.251 →
# user.dict/配置保留、旧 fcitx5 被单一新进程替换、卸载残留逐项列；
# 再装 0.9.251、坏包失败、回滚 0.9.248 可用。
# 必须在 Ubuntu 24.04 chroot 内 root 运行，外层包 xvfb-run + dbus-run-session。
set -uo pipefail
OLD="${1:-/pkgs/pinyin-ime_0.9.248_amd64.deb}"
NEW="${2:-/pkgs/pinyin-ime_0.9.251_amd64.deb}"
OLD_VER=0.9.248
NEW_VER=0.9.251
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }
check(){ local n="$1"; shift; if "$@" >/tmp/upg251_out.log 2>&1; then ok "$n"; else ng "$n"; sed -n '1,6p' /tmp/upg251_out.log | sed 's/^/     /'; fi; }
need(){ [ -f "$1" ] || { echo "缺文件: $1"; exit 2; }; }
need "$OLD"; need "$NEW"

echo "=== 升级路径验收：$OLD_VER → $NEW_VER，再坏包回滚 ==="
echo "DISPLAY=${DISPLAY:-} DBUS=${DBUS_SESSION_BUS_ADDRESS:-}"
[ -n "${DISPLAY:-}" ] && [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || {
  echo "必须在 xvfb-run -a dbus-run-session 内运行"; exit 2; }

export HOME=/tmp/upg251_home
rm -rf "$HOME"; mkdir -p "$HOME/.config/fcitx5/conf" \
  "$HOME/.local/share/pinyin-ime" "$HOME/.local/share/fcitx5/themes/test-theme"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_RUNTIME_DIR="$HOME/runtime"
mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
export NO_AT_BRIDGE=1

CFG="$HOME/.config/fcitx5/conf/pinyinime.conf"
SKIN="$HOME/.config/fcitx5/conf/classicui.conf"
PROFILE="$HOME/.config/fcitx5/profile"
THEME="$HOME/.local/share/fcitx5/themes/test-theme/theme.conf"
UD="$HOME/.local/share/pinyin-ime/user.dict"
UH="$HOME/.local/share/pinyin-ime/user.history"

cat > "$CFG" <<'EOF'
NBest=37
PageSize=7
UserDataDir=~/.local/share/pinyin-ime
EOF
cat > "$SKIN" <<'EOF'
Theme=test-theme
DarkTheme=test-theme
UseDarkTheme=False
EOF
cat > "$PROFILE" <<'EOF'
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
cat > "$THEME" <<'EOF'
Name=test-theme
DefaultFont=Sans 10
EOF

LM=$(ls /usr/share/libime/zh_CN.lm /usr/lib/*/libime/zh_CN.lm 2>/dev/null | head -1)
DICT=$(ls /usr/share/libime/sc.dict /usr/lib/*/libime/sc.dict 2>/dev/null | head -1)
[ -n "$LM" ] && [ -n "$DICT" ] || { echo "缺 libime 数据"; exit 2; }

# 清干净旧包和残留进程，保证从“已装 0.9.248”开始。
pkill -x fcitx5 >/dev/null 2>&1 || true
for _ in $(seq 1 30); do pgrep -x fcitx5 >/dev/null || break; sleep .1; done
dpkg -r pinyin-ime >/dev/null 2>&1 || true
dpkg --purge --force-all pinyin-ime >/dev/null 2>&1 || true

echo "[1] 安装 0.9.248 并造用户数据"
dpkg -i "$OLD" >/tmp/upg251_old.log 2>&1 || { ng "旧版安装失败"; tail -8 /tmp/upg251_old.log; exit 1; }
[ "$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')" = "$OLD_VER" ] && ok "旧版版本 = $OLD_VER" || ng "旧版版本异常"

WORDS=/tmp/upg251_words.tsv
: > "$WORDS"
for i in 1 2 3 4 5; do
  for w in "nihao	你好" "shijie	世界" "zhongguo	中国" "pinyin	拼音" "shurufa	输入法" "ceshi	测试" "gongzuo	工作" "xuexi	学习" "diannao	电脑" "chengxu	程序" "wendang	文档" "xiangmu	项目"; do
    printf '%s\n' "$w" >> "$WORDS"
  done
done
printf 'dummy\n' | pinyin_ime_cli --quiet --learn-file "$WORDS" \
  --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" >/tmp/upg251_learn.log 2>&1
[ -s "$UD" ] && ok "user.dict 已生成（$(stat -c%s "$UD")B）" || ng "user.dict 未生成"
[ -s "$UH" ] && ok "user.history 已生成（$(stat -c%s "$UH")B）" || ng "user.history 未生成"
BEFORE_DUMP=$(printf 'dummy\n' | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" 2>/dev/null | grep -c .)
[ "$BEFORE_DUMP" -gt 0 ] && ok "旧版词库基线 $BEFORE_DUMP 条" || ng "旧版词库为空"

ITEMS=("$CFG" "$SKIN" "$UD" "$UH" "$THEME")
BEFORE_HASHES=()
for f in "${ITEMS[@]}"; do BEFORE_HASHES+=("$(sha256sum "$f" | cut -d' ' -f1)"); done

echo "[2] 启动 0.9.248 fcitx5，记录旧 PID"
fcitx5 -D --verbose default=4 >/tmp/upg251_fcitx_old.log 2>&1 &
OLD_PID=$!
for _ in $(seq 1 100); do grep -q 'Loaded addon pinyinime' /tmp/upg251_fcitx_old.log 2>/dev/null && break; sleep .1; done
grep -q 'Loaded addon pinyinime' /tmp/upg251_fcitx_old.log && ok "旧 addon 已加载" || ng "旧 addon 未加载"
kill -0 "$OLD_PID" 2>/dev/null && ok "旧进程存活（PID $OLD_PID）" || ng "旧进程未存活（PID $OLD_PID）"

echo "[3] 直接 dpkg -i 覆盖到 0.9.251"
dpkg -i "$NEW" >/tmp/upg251_new.log 2>&1 || { ng "覆盖安装失败"; tail -8 /tmp/upg251_new.log; exit 1; }
[ "$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')" = "$NEW_VER" ] && ok "升级后 CLI = $NEW_VER" || ng "升级后 CLI 版本异常"
grep -qx "Version=$NEW_VER" /usr/share/fcitx5/addon/pinyinime.conf && ok "addon 配置 = $NEW_VER" || ng "addon 配置版本异常"
test -s /usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc && ok "包内字体在位" || ng "包内字体缺失"
test -s /etc/xdg/fcitx5/conf/classicui.conf && ok "classicui 默认配置在位" || ng "classicui 默认配置缺失"
check "dpkg 状态 installed" bash -c 'dpkg -s pinyin-ime 2>/dev/null | grep -q "Status: install ok installed"'

echo "[4] 旧进程替换（fcitx5 --replace），要求单进程"
fcitx5 --replace -D --verbose default=4 >/tmp/upg251_fcitx_new.log 2>&1 &
NEW_PID=$!
for _ in $(seq 1 100); do grep -q 'Loaded addon pinyinime' /tmp/upg251_fcitx_new.log 2>/dev/null && break; sleep .1; done
sleep 0.5
kill -0 "$OLD_PID" 2>/dev/null && ng "旧进程仍存活（PID $OLD_PID）" || ok "旧进程已退出（PID $OLD_PID）"
kill -0 "$NEW_PID" 2>/dev/null && ok "新进程存活（PID $NEW_PID）" || ng "新进程未存活（PID $NEW_PID）"
[ "$NEW_PID" != "$OLD_PID" ] && ok "PID 已变化：$OLD_PID → $NEW_PID" || ng "PID 未变化，旧进程未被替换"
grep -q 'Loaded addon pinyinime' /tmp/upg251_fcitx_new.log && ok "新进程加载 pinyinime" || ng "新进程未加载 pinyinime"
# 再启动一个不带 --replace 的实例：应因已有实例而退出，证明没有重复 fcitx5。
fcitx5 -D --verbose default=4 >/tmp/upg251_fcitx_dup.log 2>&1 &
DUP_PID=$!
sleep 1
if kill -0 "$DUP_PID" 2>/dev/null; then
  ng "重复启动的 fcitx5 未退出（PID $DUP_PID）"
  kill "$DUP_PID" 2>/dev/null || true
else
  ok "重复启动被拒绝（第二实例已退出，无重复 fcitx5）"
fi

echo "[5] 配置/用户数据保留（5 项逐项）"
KEPT=0
for i in "${!ITEMS[@]}"; do
  f="${ITEMS[$i]}"
  after=$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)
  if [ -n "$after" ] && [ "$after" = "${BEFORE_HASHES[$i]}" ]; then
    ok "保留 $f"
    KEPT=$((KEPT+1))
  else
    ng "变化/丢失 $f"
  fi
done
AFTER_DUMP=$(printf 'dummy\n' | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" 2>/dev/null | grep -c .)
[ "$BEFORE_DUMP" = "$AFTER_DUMP" ] && ok "user.dict 条数保留（$AFTER_DUMP）" || ng "user.dict 条数变化：$BEFORE_DUMP → $AFTER_DUMP"
grep -q 'DefaultIM=pinyinime' "$PROFILE" && ok "fcitx profile DefaultIM=pinyinime（运行时管理，单独检查）" || ng "fcitx profile DefaultIM 丢失"
echo "  KEPT_CONFIG=$KEPT/5（不含 fcitx 运行时 profile）"

echo "[6] 记录包文件清单并卸载，逐项查残留"
dpkg -L pinyin-ime > /tmp/upg251_pkg_files.txt
pkill -x fcitx5 >/dev/null 2>&1 || true
for _ in $(seq 1 30); do pgrep -x fcitx5 >/dev/null || break; sleep .1; done
dpkg -r pinyin-ime >/tmp/upg251_remove.log 2>&1 && ok "dpkg -r 返回 0" || ng "dpkg -r 失败"
RESIDUE=0
while IFS= read -r p; do
  case "$p" in
    /usr/share/pinyin-ime/*|/usr/share/fcitx5/addon/pinyinime.conf|/usr/share/fcitx5/conf/pinyinime.conf|/usr/bin/pinyin_ime_cli|/usr/lib/*/fcitx5/libpinyinime.so|/usr/share/doc/pinyin-ime/*)
      if [ -e "$p" ]; then echo "  RESIDUE $p"; RESIDUE=$((RESIDUE+1)); fi ;;
  esac
done < /tmp/upg251_pkg_files.txt
[ "$RESIDUE" -eq 0 ] && ok "包文件卸载后无残留（逐项扫描 $(wc -l < /tmp/upg251_pkg_files.txt) 项）" || ng "包文件残留 $RESIDUE 项"
echo "  /usr/share 相关残留："
for p in /usr/share/pinyin-ime /usr/share/fcitx5/addon/pinyinime.conf /usr/share/fcitx5/conf/pinyinime.conf; do
  if [ -e "$p" ]; then echo "    EXISTS $p"; else echo "    ABSENT $p"; fi
done
echo "  ~/.local/share/fcitx5 逐项："
find "$HOME/.local/share/fcitx5" -maxdepth 4 -printf '    %y %p\n' 2>/dev/null | sort
echo "  用户配置/词库（卸载不应删除）："
for p in "$CFG" "$SKIN" "$PROFILE" "$UD" "$UH" "$THEME"; do
  [ -e "$p" ] && echo "    USER_KEEP $p" || echo "    USER_MISSING $p"
done

echo "[7] 装 0.9.251，坏包失败，回滚 0.9.248"
dpkg -i "$NEW" >/tmp/upg251_reinstall.log 2>&1 || { ng "重装 0.9.251 失败"; exit 1; }
head -c 4096 "$NEW" > /tmp/upg251_bad.deb
if dpkg -i /tmp/upg251_bad.deb >/tmp/upg251_bad.log 2>&1; then
  ng "坏包竟然安装成功"
else
  ok "坏包 dpkg -i 按预期失败（rc=$?）"
fi
[ "$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')" = "$NEW_VER" ] && ok "坏包失败后仍为 $NEW_VER（未被破坏）" || ng "坏包失败后版本异常"
dpkg -i --force-downgrade "$OLD" >/tmp/upg251_rollback.log 2>&1 || { ng "回滚 0.9.248 失败"; tail -8 /tmp/upg251_rollback.log; }
[ "$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')" = "$OLD_VER" ] && ok "回滚后 CLI = $OLD_VER" || ng "回滚后版本异常"
printf 'nihao\n' | pinyin_ime_cli --quiet --top1 2>/dev/null | grep -qx '你好' && ok "回滚后解码 nihao → 你好" || ng "回滚后解码失败"
RB_KEPT=0
for i in "${!ITEMS[@]}"; do
  after=$(sha256sum "${ITEMS[$i]}" 2>/dev/null | cut -d' ' -f1)
  [ -n "$after" ] && [ "$after" = "${BEFORE_HASHES[$i]}" ] && RB_KEPT=$((RB_KEPT+1))
done
[ "$RB_KEPT" -eq 5 ] && ok "回滚后 5/5 配置/数据保留" || ng "回滚后只保留 $RB_KEPT/5"

echo ""
echo "===== 升级+回滚：通过 $PASS / 失败 $FAIL；升级保留 $KEPT/5；回滚保留 $RB_KEPT/5 ====="
[ "$FAIL" -eq 0 ] || exit 1
