#!/usr/bin/env bash
# packaging/tar_smoke.sh —— 便携 runtime tar.gz 的「解 → 装 → 能用 → 卸」闭环（v0.9.585）
#
# 为什么需要：
#   tar 通道一直只核「落地清单里有没有这些文件」，从没验过「解出来能不能跑」。
#   而便携包面向的是没有包管理器的环境（容器、只读 rootfs 外挂、云桌面），
#   恰恰最需要「装完就能用」。0.9.584 又发现 addon 探测会扫 /usr/lib*/，
#   如果不把 DESTDIR 顶上去，测到的会是系统里已装的包而不是这个 tar。
#
# 做什么（全程在 chroot 内，装到 /tmp，不碰系统 /usr）：
#   1) 把 dist 里的 runtime tar.gz 解到临时目录；
#   2) DESTDIR=<tmp>/root 跑包内 install.sh（0.9.585 起支持 DESTDIR，无需 root）；
#   3) 核对落地：CLI / addon / 字体 / LM / 词典 / classicui / 用户词典工具；
#   4) 用 DESTDIR 内的一整套路径跑 `--check-install`，必须 `RESULT ok`；
#   5) DESTDIR=<tmp>/root 跑包内 uninstall.sh，断言包内文件被删干净、
#      而 libime 共享数据（zh_CN.lm / sc.dict）必须保留（0.9.197 的既定行为）。
#
# 用法（须在 chroot 内跑，因为要执行 x86_64 二进制）：
#   sudo chroot /home/user/chroots/noble24 bash -lc 'cd /src347 && bash packaging/tar_smoke.sh'
#   bash packaging/tar_smoke.sh --tar /path/to/pinyin-ime-runtime-x.y.z-x86_64.tar.gz
#
# 退出码：0 全绿；1 有失败项；2 环境/产物缺失
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1

VER=$(tr -d '[:space:]' < VERSION)
ARCH=${ARCH_RPM:-x86_64}
DIST=${DIST:-$ROOT/dist}
TARBALL=""
OLD_TAR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --tar) TARBALL="$2"; shift 2 ;;
        --old-tar) OLD_TAR="$2"; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done
[ -n "$TARBALL" ] || TARBALL="$DIST/pinyin-ime-runtime-$VER-$ARCH.tar.gz"
[ -f "$TARBALL" ] || { echo "!! 缺 runtime 包 $TARBALL（先跑 scripts/build_packages.sh runtime）" >&2; exit 2; }

WORK=${WORK:-/tmp/tar-smoke}
rm -rf "$WORK"
mkdir -p "$WORK/pkg" "$WORK/root"

ok_n=0; fail_n=0; skip_n=0
ok()  { ok_n=$((ok_n+1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
# v0.9.609：跳过必须显式打出来（此前只有一句 printf，且只在「没有旧包」时用）
skip() { skip_n=$((skip_n+1)); printf '  --   %s\n' "$1"; }
log() { printf '\n[TAR SMOKE] %s\n' "$1"; }

log "环境：版本 $VER / 包 $TARBALL"
tar -xzf "$TARBALL" -C "$WORK/pkg" || { echo "!! 解包失败" >&2; exit 2; }
TOPDIR=$(find "$WORK/pkg" -maxdepth 1 -mindepth 1 -type d | head -1)
[ -n "$TOPDIR" ] || { echo "!! 包里没有顶层目录" >&2; exit 2; }
ok "解包成功（顶层 $(basename "$TOPDIR")）"

[ -f "$TOPDIR/install.sh" ] || { echo "!! 包里没有 install.sh" >&2; exit 2; }

# ---------- 1. DESTDIR 安装 ----------
log "DESTDIR 安装（不碰系统 /usr）"
DEST="$WORK/root"
# v0.9.637：先放两个「别人的」文件进安装树会碰到的目录。
# 卸载按「清单反推目录 + rmdir」清空目录，多删一层就会把别人的东西带走；
# 这两个文件就是那条款的活体检查（它们在停止表目录里，装也装不掉、卸也不许删）。
mkdir -p "$DEST/usr/share/fcitx5/addon" "$DEST/etc/xdg/fcitx5/conf"
printf '[Addon]\nName=zzz-other\n' > "$DEST/usr/share/fcitx5/addon/zzz-other.conf"
printf '[Appearance]\nFont="Other App 12"\n' > "$DEST/etc/xdg/fcitx5/conf/other-app.conf"
if DESTDIR="$DEST" sh "$TOPDIR/install.sh" >"$WORK/install.log" 2>&1; then
    ok "install.sh 成功（DESTDIR=$DEST）"
else
    bad "install.sh 失败"; tail -5 "$WORK/install.log"
fi

# addon 装到哪由 BUILD-INFO 决定（Fedora 是 lib64、Debian 是 multiarch），别硬编码
ADDON_DIR_REL=$(grep -m1 '^addon_dir=' "$TOPDIR/BUILD-INFO.txt" 2>/dev/null | cut -d= -f2-)
ADDON_DIR_REL=${ADDON_DIR_REL#/}   # 去掉可能的绝对路径前导 /
[ -n "$ADDON_DIR_REL" ] || ADDON_DIR_REL="usr/lib64/fcitx5"
ok "BUILD-INFO 的 addon_dir=$ADDON_DIR_REL"

# ---------- 2. 落地核对 ----------
log "落地核对"
for rel in usr/bin/pinyin_ime_cli \
           "$ADDON_DIR_REL/libpinyinime.so" \
           usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc \
           usr/share/libime/zh_CN.lm \
           usr/share/libime/sc.dict \
           usr/share/pinyin-ime/char_trigram.bin \
           usr/share/pinyin-ime/lexicon.txt \
           usr/share/pinyin-ime/scripts/user_dict.py \
           etc/xdg/fcitx5/conf/classicui.conf \
           usr/share/fcitx5/addon/pinyinime.conf; do
    if [ -s "$DEST/$rel" ]; then ok "落地 $rel"; else bad "缺/空 $rel"; fi
done
# v0.9.636：包名当命令的符号链接。/usr/bin/pinyin-ime 必须存在、且真的指向 CLI。
if [ -L "$DEST/usr/bin/pinyin-ime" ]; then
    if [ "$(readlink "$DEST/usr/bin/pinyin-ime")" = "pinyin_ime_cli" ]; then
        ok "符号链接 usr/bin/pinyin-ime -> pinyin_ime_cli"
    else
        bad "usr/bin/pinyin-ime 指向 $(readlink "$DEST/usr/bin/pinyin-ime")，期望 pinyin_ime_cli"
    fi
else
    bad "缺 usr/bin/pinyin-ime（包名当命令用不了）"
fi
cp "$DEST/usr/share/doc/pinyin-ime/installed-files.txt" "$WORK/installed-files.copy" 2>/dev/null || true
INSTALLED_N=$(grep -c . "$WORK/installed-files.copy" 2>/dev/null || echo 0)
[ "$INSTALLED_N" -gt 10 ] && ok "安装清单记录了 $INSTALLED_N 个文件" \
    || bad "安装清单只记了 $INSTALLED_N 个文件，像是没生成"
# v0.9.595：清单必须含 etc 下的文件。包里有 usr 和 etc，而清单曾只收 usr——
# 于是 /etc/xdg/fcitx5/conf/classicui.conf 卸载时永远删不掉，且「零残留」断言
# 只核清单里的条目，天然看不见（长跨度升级实测时才发现）。
if grep -qx '/etc/xdg/fcitx5/conf/classicui.conf' "$WORK/installed-files.copy" 2>/dev/null; then
    ok "安装清单含 etc 下的配置文件（卸载能删到）"
else
    bad "安装清单缺 /etc/xdg/fcitx5/conf/classicui.conf —— 卸载会漏删"
fi
# v0.9.636：清单只收 `-type f` 时，符号链接会被漏掉——装了却卸不掉，留一个悬空链接。
# 判据用 grep（清单是文本），别用 test -e（悬空链接 test 会骗人）。
if grep -qx '/usr/bin/pinyin-ime' "$WORK/installed-files.copy" 2>/dev/null; then
    ok "安装清单含符号链接 /usr/bin/pinyin-ime（卸载能删到）"
else
    bad "安装清单缺 /usr/bin/pinyin-ime —— 卸载后留悬空链接"
fi

# ---------- 3. 解出来真能用：--check-install ----------
# 关键：所有路径都指到 DEST 内，否则会测到系统里已装的那一套（addon 探测会扫 /usr/lib*/）。
log "DEST 内 --check-install（必须 RESULT ok）"
COUT=$(env \
    PINYIN_IME_SHARE_DIR="$DEST/usr/share/pinyin-ime" \
    PINYIN_ADDON_DIR="$DEST/${ADDON_DIR_REL%/fcitx5}" \
    PINYIN_IME_FONT_FILE="$DEST/usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc" \
    PINYIN_IME_CLASSICUI_CONF="$DEST/etc/xdg/fcitx5/conf/classicui.conf" \
    "$DEST/usr/bin/pinyin_ime_cli" \
    "$DEST/usr/share/libime/zh_CN.lm" "$DEST/usr/share/libime/sc.dict" \
    --check-install 2>&1)
CRC=$?
printf '%s\n' "$COUT" | sed 's/^/      /'
if [ "$CRC" -eq 0 ] && printf '%s\n' "$COUT" | grep -q 'RESULT ok'; then
    ok "--check-install exit 0 且 RESULT ok（便携包解出来真能用）"
else
    bad "--check-install exit $CRC（见上方输出）"
fi
# addon 必须解析到 DEST 内，不能是系统里那个
if printf '%s\n' "$COUT" | grep -q "^DOCTOR | addon $DEST/"; then
    ok "addon 解析到 DEST 内（没被系统已装包抢走）"
else
    bad "addon 没解析到 DEST 内（PINYIN_ADDON_DIR 未生效或被系统包抢走）"
fi

# ---------- 3.05 装出来的 CLI 真的出对字（v0.9.593 / 0.9.594 扩到 10 例） ----------
# 上面两条只证明「自检通过」，自检只看文件在不在。包里若打进了**一个错的二进制**
# （旧版残留、编到一半、数据路径写死），自检照样全绿，用户一打字就发现问题。
# 这里拿仓库里的快照用例喂 DEST 内的 CLI（batch 模式，和 bench/eval.py 同一入口），
# 断言 Top1 与期望一致。0.9.594 起与 rpm/deb 共用 packaging/lib/cli_top1_check.sh，
# 例数从 3 提到 10：3 例只挡「整体错」，挡不住「个别词条解析坏了」。
log "DEST 内 CLI 出字核对（10 例，取自 bench/snapshots）"
source "$ROOT/packaging/lib/cli_top1_check.sh"
# v0.9.599：按「长句 / 撇号多音 / 短码」分组取例（以前取文件开头 10 条，短码与切音路径永远没验）
if CLI_TOP1_GROUPS=1 cli_top1_check "$DEST/usr/bin/pinyin_ime_cli" \
        "$DEST/usr/share/libime/zh_CN.lm" "$DEST/usr/share/libime/sc.dict" \
        10 "$ROOT/bench/snapshots/cli_expected.tsv"; then
    ok "装出来的 CLI 出字正确（${CLI_TOP1_GOOD}/${CLI_TOP1_N} 例 top1 一致）"
elif [ "$CLI_TOP1_N" -eq 0 ]; then
    bad "出字核对没跑起来（缺 CLI 或期望文件）"
else
    bad "装出来的 CLI 出字不符（${CLI_TOP1_GOOD}/${CLI_TOP1_N}）—— 包里那个二进制可能是错的"
fi

# ---------- 3.1 不设 env，靠 lm 路径反推（v0.9.590） ----------
# 便携/DESTDIR 的真实用法是「解包、装到某处、直接跑」，没人会先 export 两个变量。
# 这里只给 lm/词典位置，其余全靠反推：share dir 必须是 DEST 内那份、addon 也必须是 DEST 内那份
# （系统里装着旧包，抢走就说明反推没生效）。
log "DEST 内 --check-install（不给 SHARE/ADDON env，只给 lm 路径）"
COUT2=$(env -u PINYIN_IME_SHARE_DIR -u PINYIN_ADDON_DIR \
    PINYIN_IME_FONT_FILE="$DEST/usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc" \
    PINYIN_IME_CLASSICUI_CONF="$DEST/etc/xdg/fcitx5/conf/classicui.conf" \
    "$DEST/usr/bin/pinyin_ime_cli" \
    "$DEST/usr/share/libime/zh_CN.lm" "$DEST/usr/share/libime/sc.dict" \
    --check-install 2>&1)
C2RC=$?
if [ "$C2RC" -eq 0 ] && printf '%s\n' "$COUT2" | grep -q 'RESULT ok'; then
    ok "不设 env 也能 RESULT ok（share dir 从 lm 路径反推成功）"
else
    bad "不设 env 时 --check-install exit $C2RC（反推没生效）"
    printf '%s\n' "$COUT2" | sed 's/^/      /'
fi
if printf '%s\n' "$COUT2" | grep -q "^DOCTOR | lexicon.txt $DEST/"; then
    ok "lexicon.txt 在 DEST 内被找到（没去读系统 /usr/share/pinyin-ime）"
else
    bad "lexicon.txt 没指到 DEST 内（反推出的 share dir 不对）"
fi
if printf '%s\n' "$COUT2" | grep -q "^DOCTOR | addon $DEST/"; then
    ok "addon 也在 DEST 内（同 prefix 优先，系统旧包没抢走）"
else
    bad "addon 被系统已装包抢走（同 prefix 优先没生效）"
fi

# ---------- 3.5 覆盖升级：旧包装上，再覆盖装新包（v0.9.589） ----------
# 三通道里 deb 有 deb_upgrade_smoke、rpm 有 --replacepkgs，tar 从来没验过「原地覆盖装」。
# 便携包的真实用法恰恰是「解到同一台机器、再解一版盖上去」，这条路不验就是空白。
log "覆盖升级（旧版 → $VER）"
OLD_VER=""
if [ -z "$OLD_TAR" ]; then
    # 默认取 dist 里最新的、版本不等于当前的那个 runtime 包。
    for cand in $(ls -1 "$DIST"/pinyin-ime-runtime-*-"$ARCH".tar.gz 2>/dev/null | sort -Vr); do
        cver=$(basename "$cand" | sed "s/^pinyin-ime-runtime-//; s/-$ARCH\.tar\.gz$//")
        if [ "$cver" != "$VER" ]; then OLD_TAR="$cand"; OLD_VER="$cver"; break; fi
    done
fi
[ -n "$OLD_TAR" ] && [ -z "$OLD_VER" ] && OLD_VER=$(basename "$OLD_TAR" | sed "s/^pinyin-ime-runtime-//; s/-$ARCH\.tar\.gz$//")

if [ -z "$OLD_TAR" ] || [ ! -f "$OLD_TAR" ]; then
    printf '  skip 没有更旧的 runtime 包可用于升级验证\n'
else
    UWORK="$WORK/upgrade"
    UDEST="$WORK/root-up"
    rm -rf "$UWORK" "$UDEST"
    mkdir -p "$UWORK" "$UDEST"
    if tar -xzf "$OLD_TAR" -C "$UWORK" 2>/dev/null; then
        UTOP=$(find "$UWORK" -maxdepth 1 -mindepth 1 -type d | head -1)
    fi
    if [ -z "${UTOP:-}" ] || [ ! -f "$UTOP/install.sh" ]; then
        bad "旧包解不出 install.sh：$OLD_TAR"
    elif ! grep -q 'DESTDIR' "$UTOP/install.sh"; then
        # v0.9.609 实测踩到：DESTDIR 支持是 0.9.585 才有的。拿更旧的包做「覆盖升级」时，
        # 它的 install.sh 会**忽略 DESTDIR 直接写真实 /**，把 chroot 里 dpkg 管的文件覆盖掉
        # （dpkg -V 一片 ??5??????、doc 目录丢文件），然后 $UDEST 里什么都没有，
        # 断言只报一句语焉不详的「旧版 CLI 自报 未知」。这里直接跳过并说明原因。
        skip "旧包 $OLD_VER 的 install.sh 不支持 DESTDIR（< 0.9.585），跳过覆盖升级验证（否则会写进真实 /）"
    elif ! DESTDIR="$UDEST" sh "$UTOP/install.sh" >"$WORK/up-old.log" 2>&1; then
        bad "旧版 $OLD_VER 安装失败"; tail -5 "$WORK/up-old.log"
    elif [ ! -x "$UDEST/usr/bin/pinyin_ime_cli" ]; then
        # 装完 $DEST 里没有 CLI = install.sh 没认 DESTDIR，已经污染了真实 root。
        bad "旧版 $OLD_VER 安装后 DESTDIR 内无 CLI（install.sh 忽略了 DESTDIR，已写进真实 /）"
    else
        ok "旧版 $OLD_VER 装上"
        gotver=$("$UDEST/usr/bin/pinyin_ime_cli" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)
        if [ "$gotver" = "$OLD_VER" ]; then
            ok "旧版 CLI 自报 $gotver"
        else
            bad "旧版 CLI 自报 \"${gotver:-未知}\"，应为 $OLD_VER"
        fi

        # 关键一步：同一 DEST 上覆盖装新版
        if DESTDIR="$UDEST" sh "$TOPDIR/install.sh" >"$WORK/up-new.log" 2>&1; then
            ok "新版 $VER 覆盖安装成功"
        else
            bad "新版覆盖安装失败"; tail -5 "$WORK/up-new.log"
        fi
        gotver=$("$UDEST/usr/bin/pinyin_ime_cli" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)
        if [ "$gotver" = "$VER" ]; then
            ok "覆盖后 CLI 已是 $VER（升级真的生效）"
        else
            bad "覆盖后 CLI 自报 \"${gotver:-未知}\"，应为 $VER"
        fi
        if [ -e "$UDEST/$ADDON_DIR_REL/libpinyinime.so" ]; then
            ok "覆盖后 addon 在位"
        else
            bad "覆盖后 addon 不在原位"
        fi
        # 覆盖装后清单必须被新版重写（不能残留旧清单导致卸载漏删）
        nfiles=$(grep -c . "$UDEST/usr/share/doc/pinyin-ime/installed-files.txt" 2>/dev/null || echo 0)
        if [ "$nfiles" -gt 0 ]; then
            ok "覆盖后安装清单被重写（$nfiles 条）"
        else
            bad "覆盖后安装清单缺失/为空"
        fi
        # 先留一份「升级后清单」副本，因为 uninstall 会把原件删掉。
        cp "$UDEST/usr/share/doc/pinyin-ime/installed-files.txt" "$WORK/up-list.copy" 2>/dev/null || true
        if DESTDIR="$UDEST" sh "$TOPDIR/uninstall.sh" >"$WORK/up-un.log" 2>&1; then
            ok "覆盖升级后再卸载成功"
        else
            bad "覆盖升级后卸载失败"; tail -5 "$WORK/up-un.log"
        fi
        if [ -f "$WORK/up-list.copy" ]; then
            uleft=0; ulist=""
            while read -r rel; do
                [ -z "$rel" ] && continue
                case "$rel" in /usr/share/libime/*) continue ;; esac
                if [ -e "$UDEST$rel" ]; then uleft=$((uleft+1)); ulist="$ulist $rel"; fi
            done < "$WORK/up-list.copy"
            if [ "$uleft" -eq 0 ]; then
                ok "覆盖升级路径也零残留（$(grep -c . "$WORK/up-list.copy") 条）"
            else
                bad "覆盖升级后残留 $uleft 项:$ulist"
            fi
        else
            bad "升级路径没有清单副本，无法核对残留"
        fi
    fi
fi

# ---------- 3.6 升级清掉旧版遗留文件（v0.9.592） ----------
# uninstall 只按**当前**清单删，旧清单在升级时就被覆盖了。于是「旧版有、新版没有」的文件
# 会永远留着：升级过的机器越用越脏，而任何一次卸载核对都发现不了（它不在清单里）。
# 这里用合成旧包（当前包 + 一个多余文件）把这条路走一遍。
log "升级清理旧版遗留文件（合成旧包：多一个 legacy 文件）"
SYN="$WORK/synpkg"
rm -rf "$SYN" "$WORK/root-syn"
mkdir -p "$SYN" "$WORK/root-syn"
if cp -a "$TOPDIR" "$SYN/pkgtop" 2>/dev/null; then
    printf 'legacy\n' > "$SYN/pkgtop/usr/share/pinyin-ime/legacy-removed.txt"
    [ -f "$SYN/pkgtop/BUILD-INFO.txt" ] && \
        sed -i 's/^version=.*/version=0.0.1-synthetic/' "$SYN/pkgtop/BUILD-INFO.txt"
    SDEST="$WORK/root-syn"
    if DESTDIR="$SDEST" sh "$SYN/pkgtop/install.sh" >"$WORK/syn-old.log" 2>&1; then
        ok "合成旧包装上"
        if [ -e "$SDEST/usr/share/pinyin-ime/legacy-removed.txt" ]; then
            ok "旧版多出的文件确实在位（前提成立，否则后面的断言是空转）"
        else
            bad "合成旧包没带上 legacy 文件，本条验证无效"
        fi
        if DESTDIR="$SDEST" sh "$TOPDIR/install.sh" >"$WORK/syn-new.log" 2>&1; then
            ok "新版覆盖装上"
        else
            bad "新版覆盖装失败"; tail -5 "$WORK/syn-new.log"
        fi
        if [ -e "$SDEST/usr/share/pinyin-ime/legacy-removed.txt" ]; then
            bad "升级后旧版遗留文件仍在（卸载永远删不掉它）"
        else
            ok "升级后旧版遗留文件被清掉"
        fi
        if [ -s "$SDEST/usr/share/libime/zh_CN.lm" ] && [ -s "$SDEST/usr/share/libime/sc.dict" ]; then
            ok "清理没误删 libime 共享数据"
        else
            bad "清理误删了 libime 共享数据"
        fi
        if [ -e "$SDEST/etc/xdg/fcitx5/conf/classicui.conf" ]; then
            ok "清理没误删 etc 配置（用户可能改过字体）"
        else
            bad "清理误删了 etc 配置"
        fi
        ver=$("$SDEST/usr/bin/pinyin_ime_cli" --version 2>/dev/null \
              | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)
        if [ "$ver" = "$VER" ]; then
            ok "清理后 CLI 仍是新版 $VER"
        else
            bad "清理后 CLI 版本异常：${ver:-未知}"
        fi
        DESTDIR="$SDEST" sh "$TOPDIR/uninstall.sh" >/dev/null 2>&1 || true
    else
        bad "合成旧包装不上"; tail -5 "$WORK/syn-old.log"
    fi
else
    bad "无法复制包内容做合成旧包"
fi

# ---------- 4. 卸载 ----------
log "DESTDIR 卸载（libime 共享数据必须保留）"
if DESTDIR="$DEST" sh "$TOPDIR/uninstall.sh" >"$WORK/uninstall.log" 2>&1; then
    ok "uninstall.sh 成功"
else
    bad "uninstall.sh 失败"; tail -5 "$WORK/uninstall.log"
fi

LEFT=0; LEFT_LIST=""
# 清单里除 libime 共享数据外的文件都应消失；清单本身应被删。
# 用安装后立刻备份的副本，因为 uninstall.sh 会把原清单也删掉。
if [ -f "$WORK/installed-files.copy" ]; then
    while read -r rel; do
        [ -z "$rel" ] && continue
        case "$rel" in /usr/share/libime/*) continue ;; esac
        # v0.9.636：`-e` 对**悬空符号链接**判 false —— 链接还在、目标已删时这条残留核对
        # 会静默放过。必须 `-e || -L` 才算真的「这个路径不剩东西」。
        if [ -e "$DEST$rel" ] || [ -L "$DEST$rel" ]; then LEFT=$((LEFT+1)); LEFT_LIST="$LEFT_LIST $rel"; fi
    done < "$WORK/installed-files.copy"
    if [ "$LEFT" -eq 0 ]; then
        ok "卸载后包内文件零残留（$(grep -c . "$WORK/installed-files.copy") 条清单逐项核对）"
    else
        bad "卸载后残留 $LEFT 项:$LEFT_LIST"
    fi
else
    bad "没有安装清单副本，无法核对残留（install.sh 没生成清单？）"
fi
if [ -s "$DEST/usr/share/libime/zh_CN.lm" ] && [ -s "$DEST/usr/share/libime/sc.dict" ]; then
    ok "libime 共享数据保留（zh_CN.lm / sc.dict 未删）"
else
    bad "libime 共享数据被卸载删掉了（0.9.197 的既定行为被破坏）"
fi
if [ -L "$DEST/usr/bin/pinyin-ime" ] || [ -e "$DEST/usr/bin/pinyin-ime" ]; then
    bad "卸载后仍留着 usr/bin/pinyin-ime（符号链接没清掉）"
else
    ok "卸载后符号链接 usr/bin/pinyin-ime 已清掉"
fi
if [ -e "$DEST/usr/share/doc/pinyin-ime/installed-files.txt" ]; then
    bad "卸载后安装清单仍在"
else
    ok "卸载后安装清单已删"
fi

# ---------- 4b. 目录也要零残留（v0.9.637） ----------
# 「零残留」此前只说了一半：文件逐条核对了，目录却整片留着。
# uninstall.sh 原来只 rmdir 一串硬编码路径，那串是 0.9.x 早期布局，与现在的安装树对不上。
log "卸载后目录残留"
for rel in usr/share/pinyin-ime/scripts usr/share/pinyin-ime \
           usr/share/fonts/truetype/pinyin-ime usr/share/doc/pinyin-ime; do
    if [ -d "$DEST/$rel" ]; then bad "卸载后留下目录 $rel"; else ok "目录已删 $rel"; fi
done
# 停止表 = 系统/发行版目录，允许留（空也留，那不是我们该删的）。
# 注意用临时文件而不是 `done < <(find …)`：dash/受限 shell 里 /dev/fd 不可用时
# 进程替换会直接失败，循环一次都不跑 —— 断言就成了「恒绿」。第一次写这版就踩了。
EMPTY_LEFT=""
find "$DEST" -mindepth 1 -type d > "$WORK/dirs.txt" 2>/dev/null
while IFS= read -r d; do
    rel=${d#"$DEST"}
    case "$rel" in
        ""|/usr|/usr/bin|/usr/sbin|/usr/lib|/usr/lib64|/usr/share|/usr/share/doc) continue ;;
        /usr/share/fcitx5|/usr/share/fcitx5/addon|/usr/share/fcitx5/conf) continue ;;
        /usr/share/fcitx5/inputmethod|/usr/share/fonts|/usr/share/fonts/truetype) continue ;;
        /usr/share/libime|/etc|/etc/xdg|/etc/xdg/fcitx5|/etc/xdg/fcitx5/conf) continue ;;
        /usr/lib/*/fcitx5|/usr/lib64/fcitx5) continue ;;
    esac
    [ -z "$(ls -A "$d" 2>/dev/null)" ] && EMPTY_LEFT="$EMPTY_LEFT $rel"
done < "$WORK/dirs.txt"
if [ ! -s "$WORK/dirs.txt" ]; then
    bad "扫不出剩下来的目录（断言本身失效，不能算通过）"
elif [ -n "$EMPTY_LEFT" ]; then
    bad "停止表之外还有空目录残留:$EMPTY_LEFT"
else
    ok "停止表之外没有空目录残留（扫描 $(grep -c . "$WORK/dirs.txt") 个目录）"
fi
# 别人的文件必须还在（卸载只删自己清单里的，且不许删到停止表目录）
if [ -s "$DEST/usr/share/fcitx5/addon/zzz-other.conf" ]; then
    ok "卸载没删掉别的 addon 配置（usr/share/fcitx5/addon/zzz-other.conf）"
else
    bad "卸载把别人的 addon 配置删了"
fi
if [ -s "$DEST/etc/xdg/fcitx5/conf/other-app.conf" ]; then
    ok "卸载没删掉别人的 etc 配置（other-app.conf）"
else
    bad "卸载把别人的 etc 配置删了"
fi

# ---------- 4c. 上面那四条断言得证明自己有牙（负对照） ----------
# 「卸载后目录已删」这类断言最容易变成恒绿：路径写错、循环没跑，一样算通过。
# 这里把包内 uninstall.sh 的 rmdir 那一行改成 `if false`（等价于「不清理目录」），
# 重装重卸一遍，那四条必须**全部**报残留；只要有一条没红，就说明断言没真接上。
log "负对照：把目录清理关掉，目录断言必须变红"
NROOT="$WORK/nodir"
rm -rf "$NROOT"; mkdir -p "$NROOT/pkg"
cp -a "$TOPDIR/." "$NROOT/pkg/" 2>/dev/null
if sed -i 's@if rmdir "\$DEST\$d" 2>/dev/null; then rmoved@if false; then rmoved@' "$NROOT/pkg/uninstall.sh" \
   && grep -q 'if false; then rmoved' "$NROOT/pkg/uninstall.sh"; then
    NDEST="$WORK/nodir-root"
    rm -rf "$NDEST"; mkdir -p "$NDEST"
    DESTDIR="$NDEST" sh "$NROOT/pkg/install.sh" >"$WORK/nodir-install.log" 2>&1
    DESTDIR="$NDEST" sh "$NROOT/pkg/uninstall.sh" >"$WORK/nodir-uninstall.log" 2>&1
    NLEFT=0
    for rel in usr/share/pinyin-ime/scripts usr/share/pinyin-ime \
               usr/share/fonts/truetype/pinyin-ime usr/share/doc/pinyin-ime; do
        [ -d "$NDEST/$rel" ] && NLEFT=$((NLEFT+1))
    done
    if [ "$NLEFT" -eq 4 ]; then
        ok "负对照：关掉目录清理后 4/4 条目录断言都会报残留（断言有牙）"
    else
        bad "负对照只红了 $NLEFT/4 条——有断言其实没接上"
    fi
else
    bad "负对照准备失败：改不动包内 uninstall.sh"
fi

# ---------- 5. 用户的 /etc 配置不能被吃掉（v0.9.610） ----------
# 0.9.609 只修了 deb；tar 一直是「整树覆盖」——用户手写的 classicui.conf
# （字体/主题）会被静默换成随包版本，而 tar 恰恰是最容易没有包管理器兜底的通道。
log "已有用户配置时安装（必须保留用户内容、且卸载不能删它）"
KDEST="$WORK/keep-root"
KCONF="$KDEST/etc/xdg/fcitx5/conf/classicui.conf"
rm -rf "$KDEST"; mkdir -p "$(dirname "$KCONF")"
printf '[Appearance]\nFont="User Own Font 14"\nTheme=user-theme\n' > "$KCONF"
if DESTDIR="$KDEST" sh "$TOPDIR/install.sh" >"$WORK/keep-install.log" 2>&1; then
    ok "已有用户配置时安装成功（不因冲突失败）"
else
    bad "已有用户配置时安装失败"; tail -5 "$WORK/keep-install.log"
fi
if grep -q 'User Own Font 14' "$KCONF" 2>/dev/null; then
    ok "用户已有 classicui.conf 未被覆盖（字体仍是用户的）"
else
    bad "用户已有 classicui.conf 被随包版本覆盖了（tar 通道吃用户配置）"
fi
if grep -q '保留' "$WORK/keep-install.log" 2>/dev/null; then
    ok "安装日志说明了保留原因（用户看得见为什么没换）"
else
    bad "安装日志没有任何保留提示（静默跳过等于难以排查）"
fi
if grep -qxF '/etc/xdg/fcitx5/conf/classicui.conf' "$KDEST/usr/share/doc/pinyin-ime/installed-files.txt" 2>/dev/null; then
    bad "被保留的用户配置仍写进了安装清单（卸载会删掉用户的文件）"
else
    ok "被保留的用户配置未写进安装清单"
fi
if [ -s "$KDEST/usr/bin/pinyin_ime_cli" ]; then
    ok "保留用户配置不影响其余文件落地（CLI 已装）"
else
    bad "保留用户配置时其余文件没装上（早退？）"
fi
DESTDIR="$KDEST" sh "$TOPDIR/uninstall.sh" >"$WORK/keep-uninstall.log" 2>&1 || true
if grep -q 'User Own Font 14' "$KCONF" 2>/dev/null; then
    ok "卸载后用户的 classicui.conf 仍在"
else
    bad "卸载把用户的 classicui.conf 删了"
fi

# ---------- 6. 旧版安装清单（含 /etc 行）→ 新版覆盖安装（v0.9.612） ----------
# 0.9.609 及以前的 tar 包安装时会把 /etc/xdg/fcitx5/conf/classicui.conf 写进
# installed-files.txt（而且是整树覆盖）。用户升级到 0.9.610+ 时，机器上还留着
# 那份**旧清单**。如果新 install.sh 是「追加」而不是「重写」清单，旧行会活下来，
# 之后 uninstall 就会删掉用户的配置——第 5 段只测「一开始没有清单」的情况，测不到这条迁移路径。
log "旧清单（含 /etc 行）→ 新版覆盖安装（迁移路径）"
MDEST="$WORK/migrate-root"
MCONF="$MDEST/etc/xdg/fcitx5/conf/classicui.conf"
MLIST="$MDEST/usr/share/doc/pinyin-ime/installed-files.txt"
rm -rf "$MDEST"
mkdir -p "$(dirname "$MCONF")" "$(dirname "$MLIST")"
printf '[Appearance]\nFont="User Own Font 14"\nTheme=user-theme\n' > "$MCONF"
# 伪造 0.9.609 时代的清单：老包会把 etc 下这个文件登记进去
printf '%s\n%s\n' '/usr/bin/pinyin_ime_cli' '/etc/xdg/fcitx5/conf/classicui.conf' > "$MLIST"
if DESTDIR="$MDEST" sh "$TOPDIR/install.sh" >"$WORK/migrate-install.log" 2>&1; then
    ok "带旧清单覆盖安装成功"
else
    bad "带旧清单覆盖安装失败"; tail -5 "$WORK/migrate-install.log"
fi
if grep -q 'User Own Font 14' "$MCONF" 2>/dev/null; then
    ok "迁移安装保留用户内容"
else
    bad "迁移安装覆盖了用户配置"
fi
if grep -qxF '/etc/xdg/fcitx5/conf/classicui.conf' "$MLIST" 2>/dev/null; then
    bad "旧清单里的 /etc 行被继承下来了（新版卸载会删用户配置）"
else
    ok "旧清单被重写，/etc 行不再残留（卸载不会删用户配置）"
fi
if grep -qxF '/usr/bin/pinyin_ime_cli' "$MLIST" 2>/dev/null; then
    ok "重写后的清单仍登记包内文件（卸载能删干净）"
else
    bad "重写后的清单丢了包内文件登记（卸载会留残骸）"
fi
DESTDIR="$MDEST" sh "$TOPDIR/uninstall.sh" >"$WORK/migrate-uninstall.log" 2>&1 || true
if grep -q 'User Own Font 14' "$MCONF" 2>/dev/null; then
    ok "迁移安装后卸载，用户配置仍在"
else
    bad "迁移安装后卸载把用户配置删了"
fi

log "汇总：ok=$ok_n fail=$fail_n skip=$skip_n"
if [ "$fail_n" -ne 0 ]; then
    echo "TAR SMOKE | FAIL"
    exit 1
fi
echo "TAR SMOKE | OK（$TARBALL）"
exit 0
