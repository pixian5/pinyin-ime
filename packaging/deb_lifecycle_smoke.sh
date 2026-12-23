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
# v0.9.613：分段时间观测。此前只有全段总耗时（125s），说不清哪段贵，
# 优化全靠猜。这里每进一段就报「本段/累计」，只在输出多几行、不参与断言。
START_T0=$(date +%s)
MARK_T0=$START_T0
mark() {
    local now; now=$(date +%s)
    printf '  ..   计时 %-30s %3ss（累计 %ss）\n' "$1" "$((now - MARK_T0))" "$((now - START_T0))"
    MARK_T0=$now
}

log "A) conffile：升级/重装保留用户修改"
in_chroot "dpkg -i --auto-deconfigure --force-confold $MAIN $CLI" >$L_INSTALL 2>&1 \
    && ok "A 包安装成功" || { bad "A 包安装失败（$L_INSTALL）"; tail -5 $L_INSTALL; }

# ---------- A2) 装出来的 CLI 真的出对字（v0.9.594）----------
# 与 tar/rpm 同一套 helper。deb 走真实 dpkg -i 装到 chroot 的 /usr，所以这里跑的是
# 「用户装完就用」的那个二进制（tar 是 DESTDIR 副本、rpm 是隔离 root 副本）。
mark "A 段（装/重装/升级）"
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
mark "A2 段（CLI 出字 10 例）"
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
mark "B 段（字体可见性）"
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
mark "C 段（purge）"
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
mark "D 段（B 通道构建+集合对比）"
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

# ---------- E) 旧布局（/etc 归包 conffile）→ 新布局升级 ----------
# 0.9.577~0.9.609 的包把 /etc/xdg/fcitx5/conf/classicui.conf 当 conffile 直接投放；
# 0.9.610 起改成「模板随包(/usr/share/pinyin-ime/) + postinst 按需创建」。
# 用户 apt upgrade 走的是「旧包把这条路径登记成 conffile、新包不再带它」这条 dpkg 分支
# （obsolete conffile），与「同一个包重装」语义不同：重装时 conffile 一直归 dpkg 所有，
# 永远不会触发 obsolete 逻辑。这条路径此前没有任何护栏，而它恰恰是升级用户的必经之路。
#
# 现场实测结论（2026-12-22，chroot noble24）：升级 rc=0、用户改过的内容原样保留、
# 不产生 .dpkg-bak、`dpkg -L` 不再列 /etc 路径。E 段把这个结论钉住。
mark "D 段（fc-cache 负例）"
log "E) 旧布局（/etc 归包 conffile）→ 新布局升级"
E_OLD=/tmp/lifecycle-oldlayout.deb
E_SYNTH_LOG="$LCM_TMP/synth.log"
if in_chroot "set -e
rm -rf /tmp/lifecycle-oldlayout && mkdir -p /tmp/lifecycle-oldlayout
cd /tmp/lifecycle-oldlayout && dpkg-deb -R '$MAIN' src
mkdir -p src/etc/xdg/fcitx5/conf
cp src/usr/share/pinyin-ime/classicui.conf src/etc/xdg/fcitx5/conf/classicui.conf
printf '%s\n' /etc/xdg/fcitx5/conf/classicui.conf >> src/DEBIAN/conffiles
( cd src && md5sum etc/xdg/fcitx5/conf/classicui.conf >> DEBIAN/md5sums )
# 版本必须 >= 0.9.592：pinyin-ime-cli 带 Breaks: pinyin-ime (<< 0.9.592)，
# 拿 0.9.1 这类更老的版本号配新版 CLI 会被 dpkg 以「dependency problems」拒绝（本脚本首版就踩了）。
# v0.9.632：这段注释里原本用反引号包着 Breaks 那一行——它位于双引号包裹的 in_chroot 脚本串里，
# 反引号会被当成命令替换去执行，报 "syntax error near unexpected token" 并让 E 段直接判红。
# 结论：这段字符串内部**任何**反引号都是炸弹，注释也不例外。
sed -i 's/^Version: .*/Version: 0.9.609-1/' src/DEBIAN/control
rm -f src/DEBIAN/prerm
printf '#!/bin/sh\nexit 0\n' > src/DEBIAN/postinst && chmod 755 src/DEBIAN/postinst
dpkg-deb -b src $E_OLD >/dev/null
" >"$E_SYNTH_LOG" 2>&1; then
    ok "合成旧布局包（conffile 归包、无 prerm）"
else
    bad "合成旧布局包失败（E 段无法继续）"; tail -5 "$E_SYNTH_LOG"
fi
if [ "$fail_n" -eq 0 ]; then
    in_chroot "DEBIAN_FRONTEND=noninteractive dpkg --purge --force-all pinyin-ime pinyin-ime-cli; rm -f $CONF $CONF.dpkg-*" >/dev/null 2>&1
    if in_chroot "DEBIAN_FRONTEND=noninteractive dpkg -i $E_OLD $CLI" >"$LCM_TMP/e_old.log" 2>&1; then
        ok "旧布局包（0.9.609 布局）装上，/etc 由包投放"
    else
        bad "旧布局包装不上"; tail -5 "$LCM_TMP/e_old.log"
    fi
    # 用户改过的 conffile：升级时 dpkg 必须保留
    in_chroot "printf 'Font=\"User Own Font 14\"\nTheme=user-own\n' > $CONF" >/dev/null 2>&1
    if in_chroot "DEBIAN_FRONTEND=noninteractive dpkg -i $MAIN $CLI" >"$LCM_TMP/e_up.log" 2>&1; then
        ok "旧布局 → 新布局升级返回 0"
    else
        bad "旧布局 → 新布局升级失败（用户升级会卡住）"; tail -5 "$LCM_TMP/e_up.log"
    fi
    if in_chroot "grep -q 'Theme=user-own' $CONF" >/dev/null 2>&1; then
        ok "升级保留用户改过的 classicui.conf"
    else
        bad "升级把用户的 classicui.conf 覆盖了"
    fi
    if in_chroot "ls $CONF.dpkg-* 2>/dev/null | grep -q ."; then
        bad "升级把用户配置改名成 .dpkg-*（用户会找不到自己的设置）"
    else
        ok "升级未产生 .dpkg-bak/.dpkg-dist 旁支文件"
    fi
    # 两条新布局不变量：
    # 1) 新 deb 载荷里不能再出现 /etc 路径（否则又回到「包投放 /etc」的老布局）；
    # 2) 升级后 dpkg 把这条路径标成 obsolete conffile —— 内容继续归用户、
    #    purge 时才清理。注意 `dpkg -L` 仍会列出该路径（属 dpkg 的 obsolete 语义），
    #    所以不能拿 dpkg -L 当判据，要看 status 里的 conffile 标记。
    if in_chroot "dpkg-deb -c '$MAIN' | grep -q '/etc/'"; then
        bad "新 deb 载荷仍包含 /etc 路径（又回到包投放全局配置的老布局）"
    else
        ok "新 deb 载荷不含 /etc 路径"
    fi
    if in_chroot "sed -n '/^Package: pinyin-ime$/,/^$/p' /var/lib/dpkg/status | grep -q 'classicui.conf.*obsolete'"; then
        ok "升级后该路径被标记 obsolete（用户内容归用户、purge 才清理）"
    else
        bad "升级后 /etc 下 classicui.conf 未标记 obsolete（apt 升级会再纠缠 conffile）"
    fi
fi

# ---------- 收尾：把包装回去，保持 chroot 状态可用 ----------
mark "E 段（旧布局升级）"
log "恢复：把包装回去"
# v0.9.613：E 段跑成功时，chroot 里已经是「新包 + CLI 都 configured」的状态，
# 再 `dpkg -i` 一遍纯属重复（实测 19s，占全段 15%）。只在状态不对时才重装。
RESTORED=0
if in_chroot "dpkg-query -W -f='\${Status} \${Version}\n' pinyin-ime-cli pinyin-ime 2>/dev/null | grep -c '^install ok installed ${VER}-1\$' | grep -qx 2"; then
    ok "E 段结束时包已是当前版本且 configured（跳过重复重装）"
    RESTORED=1
fi
if [ "$RESTORED" -eq 0 ]; then
    in_chroot "dpkg -i --auto-deconfigure $MAIN $CLI" >/dev/null 2>&1 \
        && ok "已恢复安装" || bad "恢复安装失败（chroot 里现在没装 pinyin-ime）"
fi

# v0.9.612：E 段会把「用户改过的 classicui.conf」（Font="User Own Font 14"）留在 chroot 里。
# postinst 的语义是「目标已存在就不动」，所以收尾重装也不会把它换回来 —— 于是后面任何
# 依赖这份配置的步骤都会跟着红（实测：install_selftest 的 font_match 变成 fc-match
# "User Own Font 14" ⇒ DejaVu）。测试痕迹必须自己收拾干净，不能留给下一步。
if in_chroot "grep -q 'User Own Font 14' $CONF" >/dev/null 2>&1; then
    in_chroot "cp /usr/share/pinyin-ime/classicui.conf $CONF && rm -f $CONF.dpkg-bak $CONF.dpkg-dist $CONF.dpkg-old $CONF.dpkg-new" >/dev/null 2>&1 \
        && ok "已清掉 E 段留下的用户配置痕迹（恢复随包模板）" \
        || bad "清理 E 段用户配置痕迹失败（后续步骤可能受影响）"
fi

mark "收尾重装"
mark "收尾"
log "汇总：ok=$ok_n fail=$fail_n skip=$skip_n"
if [ "$fail_n" -ne 0 ]; then
    echo "LIFECYCLE SMOKE | FAIL"
    exit 1
fi
echo "LIFECYCLE SMOKE | OK"
exit 0
