#!/usr/bin/env bash
# packaging/deb_cross_channel_smoke.sh —— 两条 deb 通道的跨通道升级真验（v0.9.574）
#
# 背景：仓库有两条 deb 通道，都曾装 /usr/bin/pinyin_ime_cli：
#   A. packaging/debian + dpkg-buildpackage → 主包 pinyin-ime + 独立包 pinyin-ime-cli
#   B. scripts/build_packages.sh → make_deb.py（纯 Python 单包，build_release.sh 走这条）
#
# 0.9.574 实测过的真实故障：
#   装 B 通道的 pinyin-ime 0.9.573 单包后，再装 A 通道的 pinyin-ime-cli →
#   `trying to overwrite '/usr/bin/pinyin_ime_cli', which is also in package pinyin-ime 0.9.573`
#   （cli 包当时只写 Replaces: pinyin-ime (<< 0.9.570)，没覆盖 0.9.570~0.9.573 的单包）
#
# 本脚本断言三件事：
#   1. B 通道历史单包（含 CLI，版本号高于旧限界）能被 A 的 cli 包接管 —— 升级不再报覆盖；
#   2. A 的 cli 包 Replaces/Breaks 的版本限界 >= 当前 VERSION 之前的全部历史单包；
#   3. 新的 B 通道 deb 不再包含 /usr/bin/pinyin_ime_cli（从源头消除争用；rpm 不受影响）。
#
# 用法（先跑 deb_build_smoke.sh 产出当前版本 A 通道双包）：
#   bash packaging/deb_cross_channel_smoke.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT=${CHROOT:-/home/user/chroots/noble24}
OUT=${OUT:-/tmp/debbuild}
# chroot 内的仓库副本（rebuild_gate_cli.sh / deb_build_smoke.sh 都会 rsync 到这里）
CHROOT_REPO=${CHROOT_REPO:-/src347}
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

VER=$(tr -d '[:space:]' < "$ROOT/VERSION")
ARCH=$($SUDO chroot "$CHROOT" dpkg --print-architecture)
MAIN_DEB="$OUT/pinyin-ime_${VER}-1_${ARCH}.deb"
CLI_DEB="$OUT/pinyin-ime-cli_${VER}-1_${ARCH}.deb"
for d in "$MAIN_DEB" "$CLI_DEB"; do
    [ -f "$CHROOT$d" ] || { echo "CROSS SMOKE | 缺 $d，先跑 packaging/deb_build_smoke.sh --install" >&2; exit 2; }
done

ch() { $SUDO chroot "$CHROOT" bash -lc "$1"; }
fail=0

echo "CROSS SMOKE | 版本 $VER | chroot $CHROOT"

# --- 断言 1：Replaces/Breaks 限界必须覆盖「含 CLI 的历史单包」 ---
REP_LINE=$($SUDO grep -m1 '^Replaces: pinyin-ime' "$ROOT/packaging/debian/control")
BRK_LINE=$($SUDO grep -m1 '^Breaks: pinyin-ime' "$ROOT/packaging/debian/control")
if [ -z "$REP_LINE" ] || [ -z "$BRK_LINE" ]; then
    echo "  FAIL control 里缺 Replaces/Breaks: pinyin-ime" >&2; fail=1
else
    REP_OP=$(echo "$REP_LINE" | sed -E 's/.*\((<<|<=|<<=) ?([0-9.]+)\).*/\1/')
    REP_VER=$(echo "$REP_LINE" | sed -E 's/.*\((<<|<=|<<=) ?([0-9.]+)\).*/\2/')
    BRK_VER=$(echo "$BRK_LINE" | sed -E 's/.*\((<<|<=|<<=) ?([0-9.]+)\).*/\2/')
    # 覆盖范围必须包含「当前版本的单包」（B 通道历史/同版包都可能装 CLI）
    ok_rep=0
    case "$REP_OP" in
        "<=") dpkg --compare-versions "$REP_VER" ge "$VER" && ok_rep=1 ;;
        "<<") dpkg --compare-versions "$REP_VER" gt "$VER" && ok_rep=1 ;;
    esac
    if [ "$ok_rep" = 1 ]; then
        echo "  ok   Replaces 限界 $REP_OP $REP_VER 覆盖当前版本单包（$VER）"
    else
        echo "  FAIL Replaces 限界 $REP_OP $REP_VER 不覆盖当前版本 $VER 的单包（会撞 trying to overwrite）" >&2
        fail=1
    fi
    # Breaks 必须严格小于当前版本（同版主包不能与 cli 包互斥）
    if dpkg --compare-versions "$BRK_VER" le "$VER"; then
        echo "  ok   Breaks 限界 << $BRK_VER 不与同版主包（$VER）互斥"
    else
        echo "  FAIL Breaks 限界 $BRK_VER 大于当前版本，会与同版主包互斥" >&2
        fail=1
    fi
fi

# --- 断言 2：造一个「含 CLI 的历史单包」，装它，再装 A 的 cli 包必须成功 ---
echo "== 造历史单包 pinyin-ime ${VER}（含 CLI，模拟 build_packages.sh 0.9.574 之前的产物）=="
ch "set -e
  rm -rf /tmp/rfs_old /tmp/old_single.deb; mkdir -p /tmp/rfs_old/usr/bin /tmp/rfs_old/usr/share/fcitx5/addon /tmp/rfs_old/usr/share/pinyin-ime
  printf '#!/bin/sh\necho old-single\n' > /tmp/rfs_old/usr/bin/pinyin_ime_cli; chmod 755 /tmp/rfs_old/usr/bin/pinyin_ime_cli
  printf 'placeholder\n' > /tmp/rfs_old/usr/share/fcitx5/addon/pinyinime.conf
  printf 'x\n' > /tmp/rfs_old/usr/share/pinyin-ime/lexicon.txt
  cd $CHROOT_REPO
  python3 scripts/make_deb.py --rootfs /tmp/rfs_old --output /tmp/old_single.deb \
    --name pinyin-ime --version $VER --arch $ARCH \
    --depends 'fcitx5' --maintainer 'smoke <s@s>' \
    --short-desc 'cross channel old single' --long-desc 'cross channel old single' >/tmp/cross_mk.log 2>&1" \
  || { echo "  FAIL make_deb.py 造包失败，见 chroot:/tmp/cross_mk.log" >&2; exit 3; }
echo "  ok   已造出含 CLI 的单包"

ch 'dpkg --purge --force-all pinyin-ime-cli pinyin-ime >/dev/null 2>&1
    rm -rf /usr/share/pinyin-ime /usr/lib/*/fcitx5/libpinyinime.so /usr/share/fcitx5/addon/pinyinime.conf /usr/share/fcitx5/inputmethod/pinyinime.inputmethod' >/dev/null 2>&1
if ch "dpkg -i /tmp/old_single.deb >/tmp/cross_old.log 2>&1"; then
    echo "  ok   历史单包安装成功（CLI 归 pinyin-ime）"
else
    echo "  FAIL 历史单包装不上" >&2; fail=1
fi
if ch "dpkg -i --auto-deconfigure $CLI_DEB >/tmp/cross_cli.log 2>&1"; then
    echo "  ok   装 A 的 cli 包成功（不再报 trying to overwrite）"
    ch 'dpkg -S /usr/bin/pinyin_ime_cli 2>/dev/null' | sed 's/^/        /'
else
    echo "  FAIL 装 A 的 cli 包失败：" >&2
    ch 'tail -4 /tmp/cross_cli.log' >&2
    fail=1
fi
if ch "dpkg -i --auto-deconfigure $MAIN_DEB >/tmp/cross_main.log 2>&1"; then
    echo "  ok   再装主包成功"
else
    echo "  FAIL 主包装不上" >&2; fail=1
fi
CHK=$(ch "/usr/bin/pinyin_ime_cli --check-install 2>&1 | grep '^DOCTOR | RESULT' | tail -1")
case "$CHK" in
    *"RESULT ok"*) echo "  ok   跨通道升级后自检：$CHK" ;;
    *) echo "  FAIL 跨通道升级后自检 '${CHK:-无输出}'" >&2; fail=1 ;;
esac

# --- 断言 3：新的 B 通道 deb 不含 CLI ---
echo "== 断言 B 通道 deb 不再装 CLI =="
B_DEB="$CHROOT_REPO/dist/pinyin-ime_${VER}_${ARCH}.deb"
# B 通道（build_packages.sh deb）常在 chroot 里跑，产物落在 <chroot>/<repo>/dist/
if [ ! -f "$B_DEB" ] && [ -f "$CHROOT$B_DEB" ]; then
    B_LIST_SRC=1
fi
if [ -f "$B_DEB" ] || [ "${B_LIST_SRC:-0}" -eq 1 ]; then
    if [ "${B_LIST_SRC:-0}" -eq 1 ]; then
        $SUDO chroot "$CHROOT" dpkg-deb -c "$B_DEB" > "$CHROOT/tmp/b_deb.list" 2>/dev/null
        $SUDO cp "$CHROOT/tmp/b_deb.list" /tmp/b_deb.list 2>/dev/null
    fi
    if $SUDO chroot "$CHROOT" dpkg-deb -c "$B_DEB" 2>/dev/null > "$CHROOT/tmp/b_deb.list"; then :; fi
    $SUDO cp "$CHROOT/tmp/b_deb.list" /tmp/b_deb.list 2>/dev/null || $SUDO dpkg-deb -c "$B_DEB" > /tmp/b_deb.list 2>/dev/null
    if grep -q "./usr/bin/pinyin_ime_cli$" /tmp/b_deb.list; then
        echo "  FAIL B 通道 deb 仍含 usr/bin/pinyin_ime_cli（应与 A 通道争用已消除）" >&2
        fail=1
    else
        echo "  ok   B 通道 deb 不含 usr/bin/pinyin_ime_cli"
    fi
else
    echo "  skip 未找到 B 通道产物 $B_DEB（先 bash scripts/build_packages.sh deb）"
fi

# 收尾：恢复 A 通道双包
ch 'dpkg --purge --force-all pinyin-ime-cli pinyin-ime >/dev/null 2>&1' >/dev/null 2>&1
if ch "dpkg -i --auto-deconfigure $CLI_DEB $MAIN_DEB >/tmp/cross_final.log 2>&1"; then
    echo "  ok   收尾恢复 $VER 双包"
else
    echo "  WARN 收尾恢复失败，见 chroot:/tmp/cross_final.log" >&2
fi

[ "$fail" -eq 0 ] || { echo "CROSS SMOKE | FAIL" >&2; exit 3; }
echo "CROSS SMOKE | OK（历史单包被 cli 包接管 / 自检 ok / 新 B 包不含 CLI）"
exit 0
