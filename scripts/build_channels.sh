#!/usr/bin/env bash
# build_channels.sh —— 一次编译、三种封装：deb 编一次，rpm / 便携 tar 复用它的二进制
#
# 为什么（v0.9.644）：
#   以前三条通道是两套编译——deb 走 dpkg-buildpackage（hardening=+all：FORTIFY、stack-protector、
#   relro/now，并摘掉 -Bsymbolic-functions 让性能探针能抢占符号），rpm/tar 走裸 cmake。
#   于是同一版本三种包的二进制必然不同（0.9.643 实测 so 差 251KB、.text 差 61KB、.plt 差 2.6KB），
#   用户能感知两点：同版本混装 dpkg -V/rpm -V 互报 md5；从 tar/rpm 装的人拿不到 hardening。
#   修法不是给 rpm/tar 补一套同样的 flags（两份知识早晚漂移），而是**只编一次**：
#   deb 构建产出二进制 → rpm/tar 通过 PAYLOAD_FROM_DEB 直接取用。
#
# 顺序（不可颠倒）：
#   1) deb_build_smoke.sh         → $CHROOT/tmp/debbuild/*.deb（dpkg-buildpackage 真编）
#   2) 把两个 deb 拷到 chroot 内 /tmp/payload/
#   3) build_packages.sh rpm      → 用 PAYLOAD_FROM_DEB 取 deb 里的 so/cli/conf
#   4) build_packages.sh runtime  → 同上
#   5) channel_consistency_smoke  → 断言三条通道同源（不同即红）
#
# 用法（宿主，仓库根）：
#   bash scripts/build_channels.sh            # 全流程（deb 未构建时约 6-8 分钟）
#   SKIP_DEB=1 bash scripts/build_channels.sh # 复用 $CHROOT/tmp/debbuild 里已有 deb，只重打 rpm/tar
#
# 退出码：0 三通道同源；2 环境缺失；3 构建失败；4 一致性断言失败。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
CHROOT="${CHROOT:-/home/user/chroots/noble24}"
SRC_CHROOT="${SRC_CHROOT:-/src347}"
VER="$(tr -d '[:space:]' < VERSION)"
DEB_OUT="$CHROOT/tmp/debbuild"
PAYLOAD="$CHROOT/tmp/payload"

log() { printf '\n\033[36m[channels]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[channels] %s\033[0m\n' "$*" >&2; exit "${2:-3}"; }

[ -d "$CHROOT" ] || die "缺 chroot：$CHROOT" 2

# ---------- 1. deb（唯一一次编译） ----------
if [ "${SKIP_DEB:-0}" = 1 ]; then
    log "SKIP_DEB=1：复用 $DEB_OUT 里已有的 deb"
else
    log "1/5 构建 deb（dpkg-buildpackage，唯一一次编译；约 4-6 分钟）"
    bash packaging/deb_build_smoke.sh || die "deb 构建失败"
fi

DEB_MAIN="$DEB_OUT/pinyin-ime_${VER}-1_amd64.deb"
DEB_CLI="$DEB_OUT/pinyin-ime-cli_${VER}-1_amd64.deb"
[ -f "$DEB_MAIN" ] || die "缺 deb 主包：$DEB_MAIN（先跑 packaging/deb_build_smoke.sh）" 2
[ -f "$DEB_CLI" ] || die "缺 deb cli 包：$DEB_CLI" 2
log "deb 就绪：$(basename "$DEB_MAIN") $(stat -c%s "$DEB_MAIN")B / $(basename "$DEB_CLI") $(stat -c%s "$DEB_CLI")B"

# ---------- 2. 载荷进 chroot ----------
log "2/5 把两个 deb 拷进 chroot 的 $PAYLOAD"
sudo -n mkdir -p "$PAYLOAD" || die "建 $PAYLOAD 失败（需要 sudo -n）" 2
sudo -n cp -f "$DEB_MAIN" "$DEB_CLI" "$PAYLOAD/" || die "拷贝 deb 失败" 2
# 源码同步进 chroot（build_packages 要在最新脚本上跑）
sudo -n rsync -a --delete --exclude '.git' --exclude 'cpp/build' \
    --exclude 'fcitx5-addon/build' --exclude 'dist' --exclude 'release' \
    "$ROOT/" "$CHROOT$SRC_CHROOT/" || die "源码同步进 chroot 失败" 2

# ---------- 3/4. rpm 与 tar 复用 deb 载荷 ----------
# 注意 build_packages.sh 只认 $1 一个模式，多给会被静默忽略（历史坑），必须逐个调。
pfd="/tmp/payload/$(basename "$DEB_MAIN") /tmp/payload/$(basename "$DEB_CLI")"
for mode in rpm runtime; do
    log "$([ "$mode" = rpm ] && echo 3 || echo 4)/5 打 $mode（PAYLOAD_FROM_DEB 复用 deb 二进制）"
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "cd $SRC_CHROOT && PAYLOAD_FROM_DEB='$pfd' bash scripts/build_packages.sh $mode" \
        || die "$mode 构建失败"
done

# ---------- 5. 同源断言 ----------
log "5/5 断言三条通道同源"
# 产物要回到 chroot 的 release/<ver>，channel 夹具按 release 目录取包
sudo -n mkdir -p "$CHROOT$SRC_CHROOT/release/$VER"
for f in "$DEB_MAIN" "$DEB_CLI" \
         "$CHROOT$SRC_CHROOT/dist/pinyin-ime-${VER}-1.x86_64.rpm" \
         "$CHROOT$SRC_CHROOT/dist/pinyin-ime-runtime-${VER}-x86_64.tar.gz"; do
    [ -f "$f" ] && sudo -n cp -f "$f" "$CHROOT$SRC_CHROOT/release/$VER/"
done
# ---------- 5.1 记下「这套产物是用哪份源码编的」 ----------
# v0.9.645：把「产物是否是当前源码编的」变成可判定的事实，写进 dist/.channel_stamp。
# 以前 all_smoke 只在产物**缺失**时重建，产物**陈旧**却照用——全链绿着跑旧包，
# 二进制与 deb 不同源也发现不了。现在 all_smoke / channel_consistency 都读这枚指纹。
. "$ROOT/scripts/lib_channel_stamp.sh"
STAMP="$(channel_src_fingerprint "$ROOT")"
if [ -n "$STAMP" ]; then
    printf '%s\n' "$STAMP" | sudo -n tee "$CHROOT$SRC_CHROOT/dist/.channel_stamp" >/dev/null \
        || die "写 $CHROOT$SRC_CHROOT/dist/.channel_stamp 失败" 2
    log "源码指纹已记：$STAMP"
else
    die "算不出源码指纹（scripts/lib_channel_stamp.sh）" 2
fi

if sudo -n chroot "$CHROOT" /bin/bash -lc \
    "cd $SRC_CHROOT && bash packaging/channel_consistency_smoke.sh"; then
    log "完成：v$VER 三条通道同源，产物在 $CHROOT$SRC_CHROOT/dist/"
    exit 0
else
    die "一致性断言失败：三条通道仍不同源（见上面体积表）" 4
fi
