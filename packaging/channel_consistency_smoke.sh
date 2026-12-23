#!/usr/bin/env bash
# channel_consistency_smoke.sh —— 同一版本，deb / rpm / 便携 tar 三条通道的二进制必须同源
#
# 为什么需要（v0.9.644）：
#   用户下载的是同一版本，三种包里的执行文件却是**两套编译**产出的：
#     - deb 由 dpkg-buildpackage 构建，debian/rules 里 hardening=+all → 带 -D_FORTIFY_SOURCE、
#       -fstack-protector-strong、-Wl,-z,relro/now，并摘掉 -Wl,-Bsymbolic-functions（为了性能探针能抢占符号）；
#     - rpm / 便携 tar 走裸 `cmake -DCMAKE_BUILD_TYPE=Release` → 以上全无，且未 strip。
#   实测 0.9.643：libpinyinime.so 在 deb 里 1216768B（stripped）、在 rpm/tar 里 1468296B（not stripped），
#   .text 差 61KB、.plt 差 2.6KB。strip 抹不平——这是编译参数不同。
#   用户能感知的后果：① 同版本混装 `dpkg -V`/`rpm -V` 报 md5 不符；② 从 tar/rpm 装的人**拿不到
#   FORTIFY / stack-protector**，安全基线比 deb 用户低。
#
#   本夹具只做一件事：把三条通道的 so 与 cli 各取出来比 md5。不一致就直接红，并打印体积表，
#   让「哪条通道偏了」一眼可见。它守的是 build_packages.sh 的 `PAYLOAD_FROM_DEB`
#   （rpm/tar 复用 deb 的二进制，即「一次编译、三种封装」）。
#
# 用法（宿主，仓库根）：
#   bash packaging/channel_consistency_smoke.sh                 # 用 release/<VERSION> 的产物
#   VERSION_OVERRIDE=0.9.643 bash packaging/channel_consistency_smoke.sh
#   ARTIFACT_DIR=/path bash packaging/channel_consistency_smoke.sh   # 指定产物目录
#
# 退出码：0 一致；1 有断言失败（不一致）；2 环境/产物缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

VERSION="${VERSION_OVERRIDE:-$(tr -d '[:space:]' < VERSION)}"
# shellcheck source=/dev/null
. "$REPO_DIR/scripts/lib_release_artifacts.sh"

pick_artifact() {
    local d
    for d in "${ARTIFACT_DIR:-}" "$REPO_DIR/release/$VERSION" "$REPO_DIR/dist"; do
        [ -n "$d" ] || continue
        if [ -f "$d/$1" ]; then printf '%s\n' "$d/$1"; return 0; fi
    done
    return 1
}

ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n + 1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n + 1)); printf '  FAIL %s\n' "$1"; }
log() { printf '\n[CHANNEL] %s\n' "$1"; }

DEBS=()
for _n in $(ra_names_kind deb); do
    _p="$(pick_artifact "$_n" || true)"
    [ -n "$_p" ] && DEBS+=("$_p")
done
RPM="$(pick_artifact "$(ra_names_kind rpm)" || true)"
TAR="$(pick_artifact "$(ra_names_kind tar)" || true)"

if [ "${#DEBS[@]}" -ne 2 ] || [ -z "${RPM:-}" ] || [ -z "${TAR:-}" ]; then
    echo "!! 缺 v$VERSION 的产物（要 2 个 deb + 1 个 rpm + 1 个 tar）；先跑一次完整构建" >&2
    echo "   现有：deb=${#DEBS[@]} rpm=${RPM:-无} tar=${TAR:-无}" >&2
    exit 2
fi
command -v dpkg-deb >/dev/null 2>&1 || { echo "!! 缺 dpkg-deb" >&2; exit 2; }
# 宿主（云电脑）没装 rpm2cpio/cpio，只有 chroot 里有——如实说清楚该去哪跑，不要让人对着
# 「解不开 rpm」猜是包坏了。
if ! command -v rpm2cpio >/dev/null 2>&1 || ! command -v cpio >/dev/null 2>&1; then
    echo "!! 本机缺 rpm2cpio / cpio（解 rpm 用），请进 chroot 跑：" >&2
    echo "   sudo -n chroot /home/user/chroots/noble24 /bin/bash -lc 'cd /src347 && bash packaging/channel_consistency_smoke.sh'" >&2
    exit 2
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 全部解包到同一棵树：deb 主包给 so 与 conf，cli 包给 cli，rpm 与 tar 各解到自己的目录。
mkdir -p "$WORK/deb" "$WORK/rpm" "$WORK/tar"
for _d in "${DEBS[@]}"; do
    dpkg-deb -x "$_d" "$WORK/deb" || { echo "!! 解不开 $_d" >&2; exit 2; }
done
( cd "$WORK/rpm" && (rpm2cpio "$RPM" 2>/dev/null | cpio -idm --quiet 2>/dev/null) ) \
    || { echo "!! 解不开 rpm（需要 rpm2cpio + cpio）：$RPM" >&2; exit 2; }
tar xzf "$TAR" -C "$WORK/tar" || { echo "!! 解不开 tar：$TAR" >&2; exit 2; }

find1() { find "$1" -name "$2" -print -quit 2>/dev/null; }

log "取三条通道的 libpinyinime.so 与 pinyin_ime_cli"
D_SO="$(find1 "$WORK/deb" libpinyinime.so)"
R_SO="$(find1 "$WORK/rpm" libpinyinime.so)"
T_SO="$(find1 "$WORK/tar" libpinyinime.so)"
D_CLI="$(find1 "$WORK/deb" pinyin_ime_cli)"
R_CLI="$(find1 "$WORK/rpm" pinyin_ime_cli)"
T_CLI="$(find1 "$WORK/tar" pinyin_ime_cli)"

for v in D_SO R_SO T_SO D_CLI R_CLI T_CLI; do
    eval "_path=\$$v"
    if [ -z "${_path:-}" ] || [ ! -f "$_path" ]; then bad "$v 没找到（包内缺文件？）"; fi
done
if [ "$fail_n" -gt 0 ]; then
    echo; echo "[CHANNEL] 有包缺文件，无法比较（$ok_n 通过 / $fail_n 失败）" >&2; exit 1
fi

sz()  { stat -c%s "$1" 2>/dev/null; }
md5() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
typ() { file -b "$1" 2>/dev/null | grep -o 'stripped\|not stripped' || echo '?'; }

log "体积与类型（这条表就是「用户拿到的三种包到底差多少」）"
printf '  %-6s %-10s %-13s %s\n' 通道 体积 strip md5
printf '  %-6s %-10s %-13s %s\n' deb "$(sz "$D_SO")" "$(typ "$D_SO")" "$(md5 "$D_SO")"
printf '  %-6s %-10s %-13s %s\n' rpm "$(sz "$R_SO")" "$(typ "$R_SO")" "$(md5 "$R_SO")"
printf '  %-6s %-10s %-13s %s\n' tar "$(sz "$T_SO")" "$(typ "$T_SO")" "$(md5 "$T_SO")"

log "条库一致性：libpinyinime.so"
MD_D_SO="$(md5 "$D_SO")"; MD_R_SO="$(md5 "$R_SO")"; MD_T_SO="$(md5 "$T_SO")"
if [ "$MD_D_SO" = "$MD_R_SO" ]; then ok "deb 与 rpm 的 so 相同（$MD_D_SO）"; else
    bad "deb 与 rpm 的 so 不同：deb $(sz "$D_SO")B/$MD_D_SO vs rpm $(sz "$R_SO")B/$MD_R_SO"
fi
if [ "$MD_D_SO" = "$MD_T_SO" ]; then ok "deb 与 tar 的 so 相同"; else
    bad "deb 与 tar 的 so 不同：deb $(sz "$D_SO")B/$MD_D_SO vs tar $(sz "$T_SO")B/$MD_T_SO"
fi

log "二进制一致性：pinyin_ime_cli"
MD_D_CLI="$(md5 "$D_CLI")"; MD_R_CLI="$(md5 "$R_CLI")"; MD_T_CLI="$(md5 "$T_CLI")"
if [ "$MD_D_CLI" = "$MD_R_CLI" ]; then ok "deb 与 rpm 的 cli 相同（$MD_D_CLI）"; else
    bad "deb 与 rpm 的 cli 不同：deb $(sz "$D_CLI")B vs rpm $(sz "$R_CLI")B"
fi
if [ "$MD_D_CLI" = "$MD_T_CLI" ]; then ok "deb 与 tar 的 cli 相同"; else
    bad "deb 与 tar 的 cli 不同：deb $(sz "$D_CLI")B vs tar $(sz "$T_CLI")B"
fi

log "strip 状态必须一致（混装时 dpkg -V / rpm -V 才不会互相报 md5）"
if [ "$(typ "$D_SO")" = "$(typ "$R_SO")" ] && [ "$(typ "$D_SO")" = "$(typ "$T_SO")" ]; then
    ok "三条通道的 so strip 状态一致（$(typ "$D_SO")）"
else
    bad "strip 状态不一致：deb $(typ "$D_SO") / rpm $(typ "$R_SO") / tar $(typ "$T_SO")"
fi

log "addon 描述文本也一并比（Version 字段写错会直接加载失败）"
D_CONF="$(find "$WORK/deb" -path '*/fcitx5/addon/pinyinime.conf' -print -quit 2>/dev/null)"
R_CONF="$(find "$WORK/rpm" -path '*/fcitx5/addon/pinyinime.conf' -print -quit 2>/dev/null)"
T_CONF="$(find "$WORK/tar" -path '*/fcitx5/addon/pinyinime.conf' -print -quit 2>/dev/null)"
if [ -n "$D_CONF" ] && [ -n "$R_CONF" ] && [ -n "$T_CONF" ]; then
    if [ "$(md5 "$D_CONF")" = "$(md5 "$R_CONF")" ] && [ "$(md5 "$D_CONF")" = "$(md5 "$T_CONF")" ]; then
        ok "三条通道的 pinyinime.conf 相同"
    else
        bad "pinyinime.conf 三通道不一致（deb $(md5 "$D_CONF") / rpm $(md5 "$R_CONF") / tar $(md5 "$T_CONF")）"
    fi
else
    bad "有一条通道缺 pinyinime.conf"
fi

# v0.9.645：第 7 条——这堆产物到底是不是「当前这份源码」编出来的。
# 上面六条只能证明三条通道**彼此**一致；三条通道都拿旧源码编、照样会全绿。
# 所以还要一条独立的「产物 vs 源码」对了。指纹来源只有一处：scripts/lib_channel_stamp.sh。
log "产物与源码对不对版（三条都一致 ≠ 对得上现在的源码）"
STAMP_FILE="${DIST:-dist}/.channel_stamp"
if [ ! -f "$STAMP_FILE" ]; then
    bad "dist/ 没有 .channel_stamp——无法证明这套产物是当前源码编的（先跑 scripts/build_channels.sh）"
else
    RECORDED="$(head -1 "$STAMP_FILE" | tr -d '[:space:]')"
    if [ -f scripts/lib_channel_stamp.sh ]; then
        # shellcheck disable=SC1091
        . scripts/lib_channel_stamp.sh
        CURRENT="$(channel_src_fingerprint .)"
    else
        CURRENT=""
    fi
    if [ -z "$CURRENT" ]; then
        bad "算不出当前源码指纹（scripts/lib_channel_stamp.sh 缺失或失败）"
    elif [ "$RECORDED" = "$CURRENT" ]; then
        ok "产物对版当前源码（指纹 ${CURRENT:0:8}…）"
    else
        bad "产物与当前源码不对版：dist 记 ${RECORDED:0:8}… vs 当前源码 ${CURRENT:0:8}…（源码改过但没重打包）"
    fi
fi

echo
if [ "$fail_n" -eq 0 ]; then
    printf '[CHANNEL] 全部 %d 条断言通过（v%s：三条通道的二进制与 addon 描述同源）\n' "$ok_n" "$VERSION"
    exit 0
else
    printf '[CHANNEL] %d 条通过 / %d 条失败（v%s：三条通道不同源）\n' "$ok_n" "$fail_n" "$VERSION" >&2
    echo "  修法：重打 rpm/tar 时传 PAYLOAD_FROM_DEB=\"<主包deb> <cli包deb>\"，即复用 deb 构建出的二进制。" >&2
    exit 1
fi
