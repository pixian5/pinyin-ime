#!/usr/bin/env bash
# deb_lifecycle_smoke.sh — deb 安装生命周期真验（v0.9.577）
#
# 三段：
#   A) conffile 语义：/etc 下配置被标记成 conffile，升级/重装时保留用户修改
#   B) purge 干净度：卸完之后包带的所有文件都得消失（不残留垃圾）
#   C) 双通道对齐：A 通道（packaging/debian）与 B 通道（scripts/build_packages.sh）
#      装出来的「行为文件集合」必须一致——0.9.577 之前 A 通道少 4 项，
#      同版本用两条通道装出来效果不同（候选窗字体、配置模板、许可证）。
#
# 为什么单独做：deb_build_smoke 只验「装上去能用」，不验「升级不丢配置」「卸载不留垃圾」，
# 而这两件事恰恰是用户最容易踩、又最难自己排查的。
#
# 用法：
#   bash packaging/deb_lifecycle_smoke.sh            # 用 /tmp/debbuild 里已有的 A 包
#   bash packaging/deb_lifecycle_smoke.sh --build-b  # 额外构建 B 通道包做集合对比
#   bash packaging/deb_lifecycle_smoke.sh --quick    # 只跑 A/B/C 段（deb_build_smoke 尾部挂载用）
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、OUT（默认 /tmp/debbuild）
# 退出码：0 全通过；非 0 有断言失败。
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1

CHROOT=${CHROOT:-/home/user/chroots/noble24}
OUT=${OUT:-/tmp/debbuild}
VER=$(tr -d '[:space:]' < VERSION)
ARCH=${ARCH_DEB:-amd64}
DO_BUILD_B=0
QUICK=0
for a in "$@"; do
    case "$a" in
        --build-b) DO_BUILD_B=1 ;;
        # --quick：跳过 D 段（双通道集合对比）与 addon 重编，只跑 conffile/字体/purge。
        # 给 deb_build_smoke --install 的尾部挂载用：常规门禁不该再花 1 分钟编 addon。
        --quick)   QUICK=1 ;;
        *) echo "未知参数: $a" >&2; exit 2 ;;
    esac
done

MAIN="$OUT/pinyin-ime_${VER}-1_${ARCH}.deb"
CLI="$OUT/pinyin-ime-cli_${VER}-1_${ARCH}.deb"
CONF=/etc/xdg/fcitx5/conf/classicui.conf

ok_n=0; fail_n=0; skip_n=0
ok()   { ok_n=$((ok_n+1));   printf '  ok   %s\n' "$1"; }
bad()  { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
skip() { skip_n=$((skip_n+1)); printf '  SKIP %s\n' "$1"; }
log()  { printf '\n[LIFECYCLE] %s\n' "$1"; }

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"
in_chroot() { $SUDO chroot "$CHROOT" bash -lc "$1"; }

# v0.9.594：日志/中间文件改用本次独占的临时目录。
# 以前写死 /tmp/lifecycle_*.log、/tmp/lc_*.norm，在「上一次以别的用户跑过」的机器上
# 会因文件属主不同而 Permission denied（本机实测：root 覆盖 user 的 /tmp 文件被拒），
# 于是日志写不进去、读到的还是上一次的旧内容，断言全红/全绿都可能，且极难定位。
LCM_TMP="$(mktemp -d /tmp/lifecycle-smoke.XXXXXX)" || { echo "!! mktemp 失败"; exit 2; }
trap 'rm -rf "$LCM_TMP"' EXIT
L_INSTALL="$LCM_TMP/install.log"; L_REINSTALL="$LCM_TMP/reinstall.log"
L_PURGE="$LCM_TMP/purge.log"; L_ADDON="$LCM_TMP/addon.log"; L_BBUILD="$LCM_TMP/b_build.log"
F_A_LIST="$LCM_TMP/a.list"; F_B_LIST="$LCM_TMP/b.list"
F_A_NORM="$LCM_TMP/a.norm"; F_B_NORM="$LCM_TMP/b.norm"
F_A_BEH="$LCM_TMP/a.beh";   F_B_BEH="$LCM_TMP/b.beh"

[ -d "$CHROOT" ] || { echo "!! 缺 chroot $CHROOT"; exit 2; }
for f in "$CHROOT$MAIN" "$CHROOT$CLI"; do
    [ -f "$f" ] || { echo "!! 缺 A 通道包 $f（先跑 packaging/deb_build_smoke.sh）"; exit 2; }
done

# ---------- A) conffile 语义 ----------
log "A) conffile：升级/重装保留用户修改"
in_chroot "dpkg -i --auto-deconfigure --force-confold $MAIN $CLI" >$L_INSTALL 2>&1 \
    && ok "A 包安装成功" || { bad "A 包安装失败（$L_INSTALL）"; tail -5 $L_INSTALL; }

# ---------- A2) 装出来的 CLI 真的出对字（v0.9.594）----------
# 与 tar/rpm 同一套 helper。deb 走真实 dpkg -i 装到 chroot 的 /usr，所以这里跑的是
# 「用户装完就用」的那个二进制（tar 是 DESTDIR 副本、rpm 是隔离 root 副本）。
log "A2) 装出来的 CLI 出字核对（10 例）"
source "$ROOT/packaging/lib/cli_top1_check.sh"
HAVE_LM=1
for f in /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict; do
    in_chroot "[ -f $f ]" || HAVE_LM=0
done
if [ "$HAVE_LM" -eq 0 ]; then
    skip "chroot 内缺 libime 数据，出字核对跳过"
elif CLI_TOP1_GROUPS=1 CLI_TOP1_JAIL="$CHROOT" cli_top1_check /usr/bin/pinyin_ime_cli \
        /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict \
        10 "$ROOT/bench/snapshots/cli_expected.tsv"; then
    ok "deb 装出来的 CLI 出字正确（${CLI_TOP1_GOOD}/${CLI_TOP1_N} 例 top1 一致）"
elif [ "$CLI_TOP1_N" -eq 0 ]; then
    bad "deb 出字核对没跑起来（缺 CLI 或期望文件）"
else
    bad "deb 装出来的 CLI 出字不符（${CLI_TOP1_GOOD}/${CLI_TOP1_N}）—— 包里的二进制可能是错的"
fi

# v0.9.609 设计口径变更：classicui.conf **不再随包安装进 /etc**。
# 0.9.608 实测的真实故障：机器上已有一份「非本包所有」的 /etc/xdg/fcitx5/conf/classicui.conf 时，
# dpkg 把它当 conffile 冲突 → 非交互安装（脚本 / Ansible / 容器）直接
# `end of file on stdin at conffile prompt` 失败，包停在 unconfigured。用户装不上。
# 现在的口径：模板在 /usr/share/pinyin-ime/classicui.conf，postinst「目标不存在时才创建」，
# postrm 只删「与模板逐字节相同」的副本。下面三段就是这三条口径的护栏。
if in_chroot "test -f /usr/share/pinyin-ime/classicui.conf"; then
    ok "模板已随包（/usr/share/pinyin-ime/classicui.conf）"
else
    bad "包内缺 /usr/share/pinyin-ime/classicui.conf（postinst 无从创建）"
fi
if in_chroot "test -f $CONF"; then
    ok "装完 /etc 下已有 classicui.conf（postinst 按需创建成功）"
else
    bad "装完 /etc 下没有 classicui.conf（候选窗字体设置不会生效）"
fi
# 场景②：机器上早就有「别人的」全局设置 —— 直接 dpkg -i（**不加 --force-confold**，
# 就是用户/安装脚本会敲的那条命令），必须成功且不动用户内容。
in_chroot "printf 'Font=\"Noto Sans CJK SC 12\"\nTheme=user-own\n' > $CONF" >/dev/null 2>&1
if in_chroot "DEBIAN_FRONTEND=noninteractive dpkg -i --auto-deconfigure $MAIN $CLI" >$L_REINSTALL 2>&1; then
    ok "已存在用户全局 classicui 时，非交互 dpkg -i 仍返回 0（不再卡 conffile 提示）"
else
    bad "已存在用户全局 classicui 时 dpkg -i 失败（用户装不上）见 $L_REINSTALL"
fi
if in_chroot "grep -q 'Theme=user-own' $CONF" >/dev/null 2>&1; then
    ok "用户已有的全局 classicui 内容未被覆盖"
else
    bad "用户已有的全局 classicui 被覆盖（postinst 覆盖了非本包文件）"
fi
# 恢复成随包设置，后续 C 段要核对字体链路
in_chroot "cp -f /usr/share/pinyin-ime/classicui.conf $CONF" >/dev/null 2>&1
if in_chroot "grep -q 'WenQuanYi Micro Hei' $CONF" >/dev/null 2>&1; then
    ok "classicui.conf 指向随包字体 WenQuanYi Micro Hei"
else
    bad "classicui.conf 未指向随包字体（配置与字体可能不匹配）"
fi

# ---------- B) 字体可见性（classicui 指向的字体必须真被 fontconfig 认识） ----------
log "B) 字体可见性：classicui 的字体名必须解析到随包文件"
FAMILY=$(in_chroot "grep -m1 '^Font=' $CONF 2>/dev/null" | sed 's/^Font=//; s/^"//; s/".*$//; s/[[:space:]]*[0-9]*$//')
if [ -n "$FAMILY" ]; then
    MATCH=$(in_chroot "fc-match '$FAMILY' 2>/dev/null")
    case "$MATCH" in
        *wqy-microhei*) ok "fc-match \"$FAMILY\" → $(printf '%s' "$MATCH" | cut -d: -f1)" ;;
        *) bad "fc-match \"$FAMILY\" 未命中随包字体（得到：${MATCH:-空}）——可能 fc-cache 未刷新" ;;
    esac
    N=$(in_chroot "fc-list 2>/dev/null | grep -ci wqy-microhei" | tr -d '[:space:]')
    [ "${N:-0}" -ge 1 ] && ok "fc-list 能看到随包字体（$N 条）" || bad "fc-list 看不到 wqy-microhei（fontconfig 未收录）"
else
    bad "classicui.conf 里没有 Font= 行，无法验证字体链路"
fi

# ---------- C) purge 干净度 ----------
log "C) purge：不残留包文件"
# 用户数据不属于包，purge 后必须还在（否则就是动了用户数据）
in_chroot "mkdir -p /root/.local/share/pinyin-ime && echo smoke > /root/.local/share/pinyin-ime/user_dict.txt" >/dev/null 2>&1
in_chroot "dpkg --purge pinyin-ime-cli pinyin-ime" >$L_PURGE 2>&1 \
    && ok "purge 成功" || { bad "purge 失败"; tail -5 $L_PURGE; }

LEFTOVER=0
for p in \
    /usr/share/pinyin-ime \
    /usr/share/fcitx5/addon/pinyinime.conf \
    /usr/share/fcitx5/inputmethod/pinyinime.inputmethod \
    /usr/share/fcitx5/conf/pinyinime.conf \
    /usr/share/fonts/truetype/pinyin-ime \
    /usr/bin/pinyin_ime_cli ; do
    if in_chroot "[ -e $p ]" ; then bad "purge 后仍残留 $p"; LEFTOVER=1; fi
done
# addon .so 路径带 multiarch，单独判
if in_chroot "ls /usr/lib/*/fcitx5/libpinyinime.so 2>/dev/null | grep -q ." ; then
    bad "purge 后仍残留 addon .so"; LEFTOVER=1
fi
[ "$LEFTOVER" -eq 0 ] && ok "包文件全部清除（7 类路径）"

# purge 后 /etc 下那份副本应消失（v0.9.609 起由 prerm 在「与模板完全相同」时删除；
# 放在 prerm 是因为到 postrm 时模板已随包删除，比对判据就没了）
if in_chroot "[ -e $CONF ]" ; then
    bad "purge 后 /etc 下的 classicui 副本仍在（prerm 清理失效）"
else
    ok "purge 清理了我们创建的 classicui 副本"
fi

if in_chroot "[ -f /root/.local/share/pinyin-ime/user_dict.txt ]" ; then
    ok "用户数据未被 purge 删除（不属于包）"
else
    bad "purge 连用户数据一起删了（严重：用户词库丢失）"
fi

# ---------- D) 双通道文件集合对齐 ----------
log "D) 双通道文件集合对齐"
if [ "$QUICK" -eq 1 ]; then
    skip "--quick：跳过双通道集合对比（需 B 通道包与 addon 重编）"
elif [ "$DO_BUILD_B" -eq 1 ]; then
    echo "  重编 addon（B 包要用当前源码的 so/conf，不能拿旧版本）…"
    if bash scripts/addon_build_test.sh >$L_ADDON 2>&1; then
        ok "addon 重编通过"
    else
        bad "addon 重编失败（$L_ADDON）"
    fi
    echo "  构建 B 通道包…"
    $SUDO rsync -a --exclude .git --exclude 'cpp/build' --exclude '/build/' \
        "$ROOT/" "$CHROOT/src347/" >/dev/null 2>&1
    in_chroot "cd /src347 && ADDON_SO=/tmp/addon_build_ci/libpinyinime.so \
        ADDON_CONF=/tmp/addon_build_ci/pinyinime.conf \
        CLI=/src347/cpp/build/pinyin_ime_cli ARCH_DEB=$ARCH \
        FCITX5_LIBDIR=/usr/lib/x86_64-linux-gnu/fcitx5 \
        bash scripts/build_packages.sh deb" >$L_BBUILD 2>&1 \
        && ok "B 通道包构建成功" || { bad "B 通道包构建失败（$L_BBUILD）"; tail -8 $L_BBUILD; }
fi
B_DEB="/src347/dist/pinyin-ime_${VER}_${ARCH}.deb"
if in_chroot "[ -f $B_DEB ]" ; then
    in_chroot "dpkg-deb -c $MAIN"    > $F_A_LIST 2>/dev/null
    in_chroot "dpkg-deb -c $B_DEB"   > $F_B_LIST 2>/dev/null
    norm() { awk '{print $6}' "$1" | sed 's#^\./##' | grep -v '^$' | grep -v '/$' | sort; }
    norm $F_A_LIST > $F_A_NORM
    norm $F_B_LIST > $F_B_NORM
    # doc 与 man 允许差异（两条通道的文档取舍不同），只比对「行为文件」
    filt() { grep -vE '^usr/share/(doc|man)/' "$1"; }
    filt $F_A_NORM > $F_A_BEH
    filt $F_B_NORM > $F_B_BEH
    ONLY_A=$(comm -23 $F_A_BEH $F_B_BEH)
    ONLY_B=$(comm -13 $F_A_BEH $F_B_BEH)
    if [ -z "$ONLY_A" ] && [ -z "$ONLY_B" ]; then
        ok "A/B 行为文件集合一致（$(wc -l < $F_A_BEH) 项，doc 差异不计）"
    else
        [ -n "$ONLY_A" ] && bad "仅 A 通道有：$(echo "$ONLY_A" | tr '\n' ' ')"
        [ -n "$ONLY_B" ] && bad "仅 B 通道有：$(echo "$ONLY_B" | tr '\n' ' ')"
    fi
else
    skip "没有 B 通道包 $B_DEB（加 --build-b 构建）"
fi

# ---------- D) postinst 的字体缓存刷新失败，不许阻塞安装（负例）----------
# 设计口径（postinst 注释里写着）：随包字体装进去后立刻 `fc-cache -f`，
# 但**刷新失败只是延后生效，不该让 dpkg 红**。这条以前只有正向覆盖（跑一次装包），
# 从没证明过「fc-cache 挂了也不会失败」——万一哪天有人把 `|| true` 删了，正向路径照样全绿。
log "D) postinst 的 fc-cache 失败不阻塞安装（负例）"
LC_CTRL="/tmp/lc_ctrl_$$"
LC_FAKE="/tmp/lc_fakebin_$$"
in_chroot "rm -rf $LC_CTRL $LC_FAKE && mkdir -p $LC_CTRL $LC_FAKE && \
    dpkg-deb -e $MAIN $LC_CTRL && chmod +x $LC_CTRL/postinst && \
    printf '#!/bin/sh\\nexit 1\\n' > $LC_FAKE/fc-cache && chmod +x $LC_FAKE/fc-cache" >/dev/null 2>&1
if in_chroot "[ -x $LC_CTRL/postinst ]"; then
    # 负对照：确认这个假 fc-cache 真的会失败（否则后面的「装成功」毫无意义）
    if in_chroot "PATH=$LC_FAKE:\$PATH fc-cache -f"; then
        bad "假 fc-cache 竟然返回 0（负例失去判别力）"
    else
        ok "负对照：假 fc-cache 返回非 0"
        if in_chroot "PATH=$LC_FAKE:\$PATH DEBIAN_FRONTEND=noninteractive sh $LC_CTRL/postinst configure" \
                >$LCM_TMP/inst_fc_fail.log 2>&1; then
            ok "fc-cache 失败时 postinst 仍返回 0（安装不会被拖红）"
        else
            bad "fc-cache 失败导致 postinst 非 0（安装会被拖红）"
        fi
    fi
else
    skip "包里取不到 postinst（$MAIN）"
fi
in_chroot "rm -rf $LC_CTRL $LC_FAKE" >/dev/null 2>&1

# ---------- 收尾：把包装回去，保持 chroot 状态可用 ----------
log "恢复：重新装上 A 通道包"
in_chroot "dpkg -i --auto-deconfigure $MAIN $CLI" >/dev/null 2>&1 \
    && ok "已恢复安装" || bad "恢复安装失败（chroot 里现在没装 pinyin-ime）"

log "汇总：ok=$ok_n fail=$fail_n skip=$skip_n"
if [ "$fail_n" -ne 0 ]; then
    echo "LIFECYCLE SMOKE | FAIL"
    exit 1
fi
echo "LIFECYCLE SMOKE | OK"
exit 0
