#!/bin/bash
# v0.9.240 升级安装验证：0.9.239 -> 0.9.240
# 必须在 chroot/容器内以 root 运行（dpkg）。输出 JSON 供发布检查引用。
set -u
DIST=${1:-/src/dist}
OLD="${OLD_PKG:-$DIST/pinyin-ime_0.9.239_amd64.deb}"
NEW_VER=${NEW_VER:-0.9.240}
NEW="${NEW_PKG:-$DIST/pinyin-ime_${NEW_VER}_amd64.deb}"
export HOME=/tmp/upg_home
rm -rf "$HOME"; mkdir -p "$HOME/.config/fcitx5/conf" "$HOME/.local/share/pinyin-ime"
CFG="$HOME/.config/fcitx5/conf/pinyinime.conf"
cat > "$CFG" <<'EOF'
NBest=37
PageSize=7
UserDataDir=~/.local/share/pinyin-ime
EOF
dpkg -i "$OLD" >/tmp/upg_old.log 2>&1 || { echo '{"error":"install old failed"}'; exit 1; }
V0=$(pinyin_ime_cli --version 2>/dev/null | tail -1)
WORDS=/tmp/upg_words.tsv
: > "$WORDS"
for i in 1 2 3 4 5; do
  for w in "nihao	你好" "shijie	世界" "zhongguo	中国" "pinyin	拼音" "shurufa	输入法" "ceshi	测试" "gongzuo	工作" "xuexi	学习" "diannao	电脑" "chengxu	程序" "wendang	文档" "xiangmu	项目"; do
    printf '%s\n' "$w" >> "$WORDS"
  done
done
echo dummy | pinyin_ime_cli --quiet --learn-file "$WORDS" --user-data "$HOME/.local/share/pinyin-ime" /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict >/tmp/upg_learn.log 2>&1
BEFORE_DUMP=$(echo dummy | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict 2>/dev/null | grep -c .)
BEFORE_SHA=$(sha256sum "$HOME/.local/share/pinyin-ime/user.dict" 2>/dev/null | cut -d' ' -f1)
BEFORE_CFG=$(sha256sum "$CFG" | cut -d' ' -f1)
dpkg -i "$NEW" >/tmp/upg_new.log 2>&1 || { echo '{"error":"upgrade new failed"}'; exit 1; }
V1=$(pinyin_ime_cli --version 2>/dev/null | tail -1)
AFTER_DUMP=$(echo dummy | pinyin_ime_cli --dump-user --user-data "$HOME/.local/share/pinyin-ime" /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict 2>/dev/null | grep -c .)
AFTER_SHA=$(sha256sum "$HOME/.local/share/pinyin-ime/user.dict" 2>/dev/null | cut -d' ' -f1)
AFTER_CFG=$(sha256sum "$CFG" | cut -d' ' -f1)
TOP1=$(echo nihao | pinyin_ime_cli --quiet --top1 --user-data "$HOME/.local/share/pinyin-ime" /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict 1 2>/dev/null | head -1)
CHECKS=$(python3 - "$NEW_VER" "$V0" "$V1" "$BEFORE_DUMP" "$AFTER_DUMP" "$BEFORE_SHA" "$AFTER_SHA" "$BEFORE_CFG" "$AFTER_CFG" "$TOP1" <<'PY'
import json,sys
ver,v0,v1,bd,ad,bs,as_,bc,ac,top=sys.argv[1:]
checks={
 "version_"+ver: v1.endswith(ver),
 "config_preserved": bc==ac,
 "user_dict_count_preserved": bd==ad and int(bd)>0,
 "user_dict_sha_preserved": bool(bs) and bs==as_,
 "top1_nihao": top=="你好",
}
print(json.dumps({"version_before":v0,"version_after":v1,"dump_before":int(bd),"dump_after":int(ad),
 "dict_sha_before":bs,"dict_sha_after":as_,"top1":top,"checks":checks,
 "passed":sum(checks.values()),"total":len(checks)},ensure_ascii=False))
PY
)
echo "$CHECKS" | tee /tmp/upgrade_result.json
