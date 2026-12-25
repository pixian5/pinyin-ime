#!/usr/bin/env bash
# packaging/dir_claim_smoke.sh —— 目录归属：便携包卸载不许删掉「系统包管理的目录与文件」（v0.9.638）
#
# 为什么需要这条夹具：
#   0.9.637 给便携包的 uninstall.sh 加了目录清理（从清单反推各级 dirname、深度优先 rmdir），
#   并加了「真装到 / 时被 dpkg/rpm 占用的目录不动」的保护。但那条保护**从来没被单独验过**：
#   - tar_smoke 用 DESTDIR 装到临时前缀，那里没有 dpkg/rpm 数据库，整段保护被跳过；
#   - 发布页复验虽然真装到 /，但验的是官方包自身的装卸，没有「系统包已占住目录」这个前提。
#   现实里这个前提很常见：用户先用仓库 deb 装过（fcitx5-modules / libime-data 早已占了
#   /usr/share/fcitx5/addon、/usr/share/libime），又拿便携包覆盖装一遍，再卸便携包——
#   此时若把 /usr/share/libime 这类**别人的目录**删掉，等于把系统上别的包搞坏。
#
# 做什么（全程在 chroot 内、真 root）：
#   1) 记下 dpkg 现状（装没装 pinyin-ime / pinyin-ime-cli），退出时复原；
#   2) 装官方 deb 两件，让 dpkg 建立归属；
#   3) 断言目标目录确实有 dpkg 归属（否则夹具前提不成立，直接判失败）；
#   4) 便携包**真装到 /**（覆盖官方包文件），再跑便携包 uninstall.sh；
#   5) 断言：dpkg 认领的目录全在、dpkg -L 的文件全在、--check-install 仍 ok、
#      卸载日志里确实有「跳过 N 个由系统包管理的文件」（N>0，guard 真跑过）。
#
# 用法（须 root，须在 chroot 内——要执行 x86_64 二进制并改 /usr）：
#   sudo chroot /home/user/chroots/noble24 bash -lc 'cd /src347 && bash packaging/dir_claim_smoke.sh'
#
# 退出码：0 全过；1 有断言失败；2 环境/产物缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

# VERSION_OVERRIDE 只给「拿历史版本的现成包先练夹具」用，发布路径默认跟着 VERSION 走。
VERSION="${VERSION_OVERRIDE:-$(tr -d '[:space:]' < VERSION)}"
pick_artifact() {
    # v0.9.686：release/<ver> 优先于 dist。
    # dist 是历史堆积（0.9.232…0.9.636 的旧包都躺在里面），独立的 --only 跑法没有
    # all_smoke 先重建 deb，于是夹具会拿**旧版本**的包装进系统，再对**当前版**下断言：
    # v0.9.685 实测 dir_claim 拿着 0.9.636 的 cli deb（那版没有 /usr/bin/pinyin-ime），
    # 于是「--check-install 仍 ok」失败 —— 看起来像产品缺陷，其实是夹具选错了包。
    # 优先当前版本的发布目录，dist 只作兜底；channel_consistency 早已是这个顺序。
    for d in "${ARTIFACT_DIR:-}" "$REPO_DIR/release/$VERSION" "$REPO_DIR/dist"; do
        [ -n "$d" ] || continue
        if [ -f "$d/$1" ]; then printf '%s\n' "$d/$1"; return 0; fi
    done
    return 1
}
# v0.9.641：产物名从 packaging/release_artifacts.list 取，不再写死（写死六处、漏一处就静默 SKIP）
. "$REPO_DIR/scripts/lib_release_artifacts.sh"
if [ "$(ra_names_kind deb | wc -l)" -ne 2 ] || [ "$(ra_names_kind tar | wc -l)" -ne 1 ]; then
    echo "!! 产物清单结构与本夹具假设不符（需要 2 个 deb + 1 个 tar），先同步改 packaging/dir_claim_smoke.sh" >&2
    exit 2
fi
DEB_MAIN="$(pick_artifact "$(ra_names_kind deb | sed -n 1p)" || true)"
DEB_CLI="$(pick_artifact "$(ra_names_kind deb | sed -n 2p)" || true)"
TARBALL="$(pick_artifact "$(ra_names_kind tar)" || true)"
WORK=${DIR_CLAIM_WORK:-/tmp/dir-claim-smoke}
# 本夹具的断言与字体缓存无关，而 %post/%postrm 的 `fc-cache -f` 在本机单次 14s（见 lib 注释）。
source "$(dirname "${BASH_SOURCE[0]}")/lib_empty_fontconfig.sh"
pinyin_ime_speedup_fc_cache

ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n+1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
log() { printf '\n[DIR CLAIM] %s\n' "$1"; }

[ "$(id -u)" = 0 ] || { echo "!! 需要 root（要真装到 /usr 并动 dpkg）" >&2; exit 2; }
for f in "$DEB_MAIN" "$DEB_CLI" "$TARBALL"; do
    [ -n "$f" ] && [ -f "$f" ] || { echo "!! 缺 v$VERSION 的产物（先 scripts/build_packages.sh 或释放目录）" >&2; exit 2; }
done
command -v dpkg >/dev/null 2>&1 || { echo "!! 没有 dpkg" >&2; exit 2; }

rm -rf "$WORK"; mkdir -p "$WORK"
tar xzf "$TARBALL" -C "$WORK" --strip-components=1 || { echo "!! 解包失败" >&2; exit 2; }

# ---------- 0. 记状态并登记复原 ----------
HAD_MAIN=0; HAD_CLI=0
dpkg -s pinyin-ime >/dev/null 2>&1 && HAD_MAIN=1
dpkg -s pinyin-ime-cli >/dev/null 2>&1 && HAD_CLI=1
log "起始状态：pinyin-ime=$HAD_MAIN pinyin-ime-cli=$HAD_CLI"

restore_dpkg() {
    dpkg -r pinyin-ime-cli >/dev/null 2>&1 || true
    dpkg -r pinyin-ime >/dev/null 2>&1 || true
    [ "$HAD_MAIN" -eq 1 ] && dpkg -i "$DEB_MAIN" >/dev/null 2>&1
    [ "$HAD_CLI" -eq 1 ] && dpkg -i "$DEB_CLI" >/dev/null 2>&1
    return 0
}
trap restore_dpkg EXIT

# 便携包此前装过（清单由它的 postinst 写）就先按它自己的 uninstall 清掉，避免残留干扰
if [ -f /usr/share/doc/pinyin-ime/installed-files.txt ]; then
    log "清理此前残留的便携包安装（用便携包自己的 uninstall）"
    ( cd "$WORK" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh uninstall.sh >"$WORK/pre-uninstall.log" 2>&1 ) || true
fi

log "清场（临时卸掉官方包，让归属关系由下面这步重新建立）"
dpkg -r pinyin-ime-cli >/dev/null 2>&1 || true
dpkg -r pinyin-ime >/dev/null 2>&1 || true

# ---------- 1. 装官方 deb 两件 ----------
log "装官方 deb（dpkg 建立归属）"
if dpkg -i "$DEB_MAIN" >"$WORK/deb-main.log" 2>&1; then ok "主包安装成功"; else bad "主包安装失败"; tail -5 "$WORK/deb-main.log"; fi
if dpkg -i "$DEB_CLI" >"$WORK/deb-cli.log" 2>&1; then ok "CLI 包安装成功"; else bad "CLI 包安装失败"; tail -5 "$WORK/deb-cli.log"; fi

# ---------- 2. 断言夹具前提：这些目录真的有主 ----------
log "目录归属核对"
CLAIMED_DIRS="/usr/share/fcitx5/addon /usr/share/libime /usr/share/fonts/truetype /usr/share/pinyin-ime"
CLAIMED_TOTAL=0; CLAIMED_OK=0
for d in $CLAIMED_DIRS; do
    CLAIMED_TOTAL=$((CLAIMED_TOTAL+1))
    if dpkg -S "$d" >/dev/null 2>&1; then
        CLAIMED_OK=$((CLAIMED_OK+1))
        printf '  ..   %s ← %s\n' "$d" "$(dpkg -S "$d" 2>/dev/null | head -1 | cut -d: -f1)"
    else
        printf '  ..   %s 没有 dpkg 归属\n' "$d"
    fi
done
if [ "$CLAIMED_OK" -ge 3 ]; then
    ok "$CLAIMED_OK/$CLAIMED_TOTAL 个目标目录有 dpkg 归属（夹具前提成立）"
else
    bad "只有 $CLAIMED_OK/$CLAIMED_TOTAL 个目录有 dpkg 归属，夹具前提不成立"
fi

dpkg -L pinyin-ime 2>/dev/null | grep -E '^/' | sort > "$WORK/deb-files.txt"
DEB_N=$(grep -c . "$WORK/deb-files.txt" || true)
if [ "$DEB_N" -gt 10 ]; then ok "官方包文件清单 $DEB_N 条"; else bad "官方包文件清单只有 $DEB_N 条，像是没装上"; fi

# v0.9.638：真正要比的是「卸载前后」。dpkg -L 里那些在盘上找不到的文件不一定是被谁删了——
# Ubuntu 默认 /etc/dpkg/dpkg.cfg.d/excludes 就有 path-exclude=/usr/share/doc/*（只保留
# copyright 与 changelog.*），chroot 里 /usr/share/doc/pinyin-ime 本来就只剩两枚文件。
# 夹具第一版直接用 dpkg -L 全量比对，于是把这条**环境策略**当成了产品 bug（6 条 FAIL）。
# 现在先拍一张「装完官方包后盘上真实存在的文件」快照，卸载后逐条比对。
: > "$WORK/present-before.txt"
ABSENT_N=0
while read -r f; do
    [ -n "$f" ] || continue
    if [ -e "$f" ]; then printf '%s\n' "$f" >> "$WORK/present-before.txt"; else ABSENT_N=$((ABSENT_N+1)); fi
done < "$WORK/deb-files.txt"
PRESENT_N=$(grep -c . "$WORK/present-before.txt" || true)
ok "官方包装好后盘上实有 $PRESENT_N 个文件（另 $ABSENT_N 个被 dpkg path-exclude 策略排除，不计入）"
[ "$PRESENT_N" -gt 5 ] || bad "盘上实有文件只有 $PRESENT_N 个，快照不成立"

# ---------- 3. 塞几个「别人的、无主的」文件 ----------
# v0.9.638：dpkg 认领的文件只是第一类「别人的东西」。第二类是**无主**的：用户自己在
# /usr/share/libime 放了自己的词典、在 addon 目录放了第三方 addon、在 /etc/xdg/fcitx5/conf
# 改了自己的配置。这些路径不在便携包的安装清单里，理论上不会被删——但「理论上」没有断言，
# 一旦哪天改成「按目录整棵清理」就会静默带走。这里放三枚探针，卸载后必须原样还在。
log "放入 3 个无主的「别人的文件」作探针"
THIRD_PARTY_FILES="/usr/share/libime/__dir_claim_probe.dict /usr/share/fcitx5/addon/__dir_claim_probe.conf /etc/xdg/fcitx5/conf/__dir_claim_probe.conf"
TP_OK=0
for f in $THIRD_PARTY_FILES; do
    printf 'probe\n' > "$f" 2>/dev/null && TP_OK=$((TP_OK+1)) || printf '  ..   无法写入探针 %s\n' "$f"
done
cleanup_probes() { for f in $THIRD_PARTY_FILES; do rm -f "$f" 2>/dev/null || true; done; }
trap 'cleanup_probes; restore_dpkg' EXIT
if [ "$TP_OK" -eq 3 ]; then ok "3/3 探针已放入（1 个 libime 数据目录、1 个 addon 目录、1 个 conf 目录）"; else bad "只有 $TP_OK/3 个探针写进去了"; fi

# ---------- 4. 便携包真装到 /（覆盖官方包的文件） ----------
log "便携包真装到 /usr（覆盖官方包）"
if ( cd "$WORK" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh install.sh >"$WORK/portable-install.log" 2>&1 ); then
    ok "便携包装上（真 root）"
else
    bad "便携包安装失败"; tail -5 "$WORK/portable-install.log"
fi

# ---------- 5. 卸便携包（关键一步） ----------
log "卸便携包（dpkg 认领的目录与文件必须留下）"
if ( cd "$WORK" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh uninstall.sh >"$WORK/portable-uninstall.log" 2>&1 ); then
    ok "便携包卸载成功"
else
    bad "便携包卸载失败"; tail -5 "$WORK/portable-uninstall.log"
fi

SKIP_N=$(sed -n 's/.*跳过 \([0-9][0-9]*\) 个由系统包管理的文件.*/\1/p' "$WORK/portable-uninstall.log" | head -1)
if [ -n "${SKIP_N:-}" ] && [ "$SKIP_N" -gt 0 ]; then
    ok "卸载日志报「跳过 $SKIP_N 个由系统包管理的文件」（guard 真跑过）"
else
    bad "卸载日志没有「跳过 N 个由系统包管理的文件 / N>0」——guard 没触发或没留痕"
fi

DIR_MISS=0
for d in $CLAIMED_DIRS; do
    if [ -d "$d" ]; then printf '  ..   还在 %s\n' "$d"; else DIR_MISS=$((DIR_MISS+1)); printf '  ..   被删了 %s\n' "$d"; fi
done
if [ "$DIR_MISS" -eq 0 ]; then ok "dpkg 认领的目录一个没少"; else bad "$DIR_MISS 个 dpkg 认领的目录被删了"; fi

TP_MISS=""
for f in $THIRD_PARTY_FILES; do [ -e "$f" ] || TP_MISS="$TP_MISS $f"; done
if [ -z "$TP_MISS" ]; then
    ok "3/3 个无主的「别人的文件」原样还在（按目录整棵清理会把它们带走）"
else
    bad "无主的「别人的文件」被删了:$TP_MISS"
fi

FILE_MISS=0; FILE_MISS_LIST=""
while read -r f; do
    [ -n "$f" ] || continue
    if [ ! -e "$f" ]; then FILE_MISS=$((FILE_MISS+1)); FILE_MISS_LIST="$FILE_MISS_LIST $f"; fi
done < "$WORK/present-before.txt"
if [ "$FILE_MISS" -eq 0 ]; then
    ok "官方包原有 $PRESENT_N 个文件一个没少"
else
    bad "官方包被删了 $FILE_MISS 个文件:$FILE_MISS_LIST"
fi

CLI_OUT="$(/usr/bin/pinyin-ime --check-install 2>&1 || true)"
case "$CLI_OUT" in
    *RESULT*ok*) ok "卸载便携包后 --check-install 仍 ok（官方包没被连坐）" ;;
    *) bad "--check-install 不再 ok：$(printf '%s' "$CLI_OUT" | tail -1)" ;;
esac

printf '\n[DIR CLAIM] 汇总：ok=%d fail=%d\n' "$ok_n" "$fail_n"
if [ "$fail_n" -eq 0 ]; then echo "DIR CLAIM | OK（v$VERSION）"; exit 0; fi
echo "DIR CLAIM | FAIL"; exit 1
