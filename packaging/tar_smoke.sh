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
while [ $# -gt 0 ]; do
    case "$1" in
        --tar) TARBALL="$2"; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done
[ -n "$TARBALL" ] || TARBALL="$DIST/pinyin-ime-runtime-$VER-$ARCH.tar.gz"
[ -f "$TARBALL" ] || { echo "!! 缺 runtime 包 $TARBALL（先跑 scripts/build_packages.sh runtime）" >&2; exit 2; }

WORK=${WORK:-/tmp/tar-smoke}
rm -rf "$WORK"
mkdir -p "$WORK/pkg" "$WORK/root"

ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n+1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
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
cp "$DEST/usr/share/doc/pinyin-ime/installed-files.txt" "$WORK/installed-files.copy" 2>/dev/null || true
INSTALLED_N=$(grep -c . "$WORK/installed-files.copy" 2>/dev/null || echo 0)
[ "$INSTALLED_N" -gt 10 ] && ok "安装清单记录了 $INSTALLED_N 个文件" \
                         || bad "安装清单只有 $INSTALLED_N 条（install.sh 没记全？）"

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
        if [ -e "$DEST$rel" ]; then LEFT=$((LEFT+1)); LEFT_LIST="$LEFT_LIST $rel"; fi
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
if [ -e "$DEST/usr/share/doc/pinyin-ime/installed-files.txt" ]; then
    bad "卸载后安装清单仍在"
else
    ok "卸载后安装清单已删"
fi

log "汇总：ok=$ok_n fail=$fail_n"
if [ "$fail_n" -ne 0 ]; then
    echo "TAR SMOKE | FAIL"
    exit 1
fi
echo "TAR SMOKE | OK（$TARBALL）"
exit 0
