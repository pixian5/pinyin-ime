#!/bin/bash
# v0.9.244 升级与回滚验收：0.9.241 → 0.9.243 → 回滚 0.9.241。
# 5 项升级检查（版本/配置/词库条数/词库 SHA/皮肤）+ 7 项回滚检查（含 addon 可加载）。
# 必须在 Ubuntu 24.04 chroot 内 root 运行；失败即非 0。
set -uo pipefail
OLD="${1:-/pkgs/pinyin-ime_0.9.241_amd64.deb}"
NEW="${2:-/pkgs/pinyin-ime_0.9.243_amd64.deb}"
OLD_VER=0.9.241
NEW_VER=0.9.243
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); echo "  ❌ $*"; }
check(){ local n="$1"; shift; if "$@" >/tmp/upg244_out.log 2>&1; then ok "$n"; else ng "$n"; sed -n '1,5p' /tmp/upg244_out.log | sed 's/^/     /'; fi; }

echo "=== 升级回滚验收：$OLD_VER → $NEW_VER → $OLD_VER ==="
[ -f "$OLD" ] && [ -f "$NEW" ] || { echo "缺旧/新包"; exit 2; }
LM=$(ls /usr/share/libime/zh_CN.lm /usr/lib/*/libime/zh_CN.lm /usr/lib64/libime/zh_CN.lm 2>/dev/null | head -1)
DICT=$(ls /usr/share/libime/sc.dict /usr/lib/*/libime/sc.dict /usr/lib64/libime/sc.dict 2>/dev/null | head -1)
[ -n "$LM" ] && [ -n "$DICT" ] || { echo "缺 libime 数据"; exit 2; }
export HOME=/tmp/upg244_home
rm -rf "$HOME"; mkdir -p "$HOME/.config/fcitx5/conf" "$HOME/.local/share/pinyin-ime"
CFG="$HOME/.config/fcitx5/conf/pinyinime.conf"
SKIN="$HOME/.config/fcitx5/conf/classicui.conf"
cat > "$CFG" <<'EOF'
NBest=37
PageSize=7
UserDataDir=~/.local/share/pinyin-ime
EOF
cat > "$SKIN" <<'EOF'
Theme=sogou-light
DarkTheme=sogou-dark
UseDarkTheme=False
EOF

dpkg -r pinyin-ime >/dev/null 2>&1 || true
dpkg --purge --force-all pinyin-ime >/dev/null 2>&1 || true

echo "[1] 安装旧版 $OLD_VER"
dpkg -i "$OLD" >/tmp/upg244_old.log 2>&1 || { ng "旧版安装失败"; tail -8 /tmp/upg244_old.log; exit 1; }
V0=$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')
[ "$V0" = "$OLD_VER" ] && ok "旧版版本 = $OLD_VER" || ng "旧版版本异常：$V0"

WORDS=/tmp/upg244_words.tsv
: > "$WORDS"
for i in 1 2 3 4 5; do
  for w in "nihao	你好" "shijie	世界" "zhongguo	中国" "pinyin	拼音" "shurufa	输入法" "ceshi	测试" "gongzuo	工作" "xuexi	学习" "diannao	电脑" "chengxu	程序" "wendang	文档" "xiangmu	项目"; do
    printf '%s\n' "$w" >> "$WORDS"
  done
done
echo dummy | pinyin_ime_cli --quiet --learn-file "$WORDS" --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" >/tmp/upg244_learn.log 2>&1
BEFORE_DUMP=$(echo dummy | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" 2>/dev/null | grep -c .)
BEFORE_SHA=$(sha256sum "$HOME/.local/share/pinyin-ime/user.dict" 2>/dev/null | cut -d' ' -f1)
BEFORE_CFG=$(sha256sum "$CFG" | cut -d' ' -f1)
BEFORE_SKIN=$(sha256sum "$SKIN" | cut -d' ' -f1)
[ "$BEFORE_DUMP" -gt 0 ] && ok "旧版词库基线 $BEFORE_DUMP 条" || ng "旧版词库为空"

echo "[2] 升级到 $NEW_VER"
dpkg -i "$NEW" >/tmp/upg244_new.log 2>&1 || { ng "升级失败"; tail -8 /tmp/upg244_new.log; exit 1; }
V1=$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')
AFTER_DUMP=$(echo dummy | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" 2>/dev/null | grep -c .)
AFTER_SHA=$(sha256sum "$HOME/.local/share/pinyin-ime/user.dict" 2>/dev/null | cut -d' ' -f1)
AFTER_CFG=$(sha256sum "$CFG" | cut -d' ' -f1)
AFTER_SKIN=$(sha256sum "$SKIN" | cut -d' ' -f1)
[ "$V1" = "$NEW_VER" ] && ok "升级后版本 = $NEW_VER" || ng "升级后版本异常：$V1"
[ "$BEFORE_CFG" = "$AFTER_CFG" ] && ok "升级后配置保留" || ng "升级后配置被改动"
[ "$BEFORE_DUMP" = "$AFTER_DUMP" ] && ok "升级后词库条数保留（$AFTER_DUMP）" || ng "升级后词库条数变化：$BEFORE_DUMP → $AFTER_DUMP"
[ -n "$BEFORE_SHA" ] && [ "$BEFORE_SHA" = "$AFTER_SHA" ] && ok "升级后词库 SHA 保留" || ng "升级后词库 SHA 变化"
[ "$BEFORE_SKIN" = "$AFTER_SKIN" ] && ok "升级后皮肤配置保留" || ng "升级后皮肤配置被改动"

echo "[3] 回滚到 $OLD_VER"
dpkg -i --force-downgrade "$OLD" >/tmp/upg244_rollback.log 2>&1 || { ng "回滚失败"; tail -8 /tmp/upg244_rollback.log; exit 1; }
V2=$(pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')
RB_DUMP=$(echo dummy | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" 2>/dev/null | grep -c .)
RB_SHA=$(sha256sum "$HOME/.local/share/pinyin-ime/user.dict" 2>/dev/null | cut -d' ' -f1)
RB_CFG=$(sha256sum "$CFG" | cut -d' ' -f1)
RB_SKIN=$(sha256sum "$SKIN" | cut -d' ' -f1)
TOP1=$(echo nihao | pinyin_ime_cli --quiet --top1 --user-data "$HOME/.local/share/pinyin-ime" "$LM" "$DICT" 2>/dev/null | head -1)
[ "$V2" = "$OLD_VER" ] && ok "回滚后版本 = $OLD_VER" || ng "回滚后版本异常：$V2"
[ "$TOP1" = "你好" ] && ok "回滚后 CLI 可用（nihao → 你好）" || ng "回滚后 CLI 异常：$TOP1"
[ "$BEFORE_CFG" = "$RB_CFG" ] && ok "回滚后配置保留" || ng "回滚后配置被改动"
[ "$BEFORE_DUMP" = "$RB_DUMP" ] && ok "回滚后词库条数保留（$RB_DUMP）" || ng "回滚后词库条数变化"
[ -n "$BEFORE_SHA" ] && [ "$BEFORE_SHA" = "$RB_SHA" ] && ok "回滚后词库 SHA 保留" || ng "回滚后词库 SHA 变化"
[ "$BEFORE_SKIN" = "$RB_SKIN" ] && ok "回滚后皮肤配置保留" || ng "回滚后皮肤配置被改动"

echo "[4] 回滚后 addon 可加载"
cat > /tmp/upg244_login.sh <<'EOF'
set -e
export XDG_RUNTIME_DIR=$(mktemp -d /tmp/fcitx-rb-XXXX)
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
fcitx5 --replace > /tmp/fcitx-rb.log 2>&1 & P=$!
for i in $(seq 1 80); do grep -q 'Loaded addon pinyinime' /tmp/fcitx-rb.log && break; sleep .1; done
grep -q 'Loaded addon pinyinime' /tmp/fcitx-rb.log
fcitx5-remote -e >/dev/null 2>&1 || true
wait $P 2>/dev/null || true
EOF
if xvfb-run -a dbus-run-session -- bash /tmp/upg244_login.sh >/tmp/upg244_rb_load.log 2>&1; then
    ok "回滚后 addon 加载"
else
    ng "回滚后 addon 未加载"; tail -10 /tmp/upg244_rb_load.log | sed 's/^/     /'
fi

echo ""
echo "===== 升级+回滚：通过 $PASS / 失败 $FAIL ====="
[ "$FAIL" -eq 0 ] || exit 1
