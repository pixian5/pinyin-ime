#!/usr/bin/env bash
# mixed_install_smoke.sh —— 混合安装（先 apt 装官方 deb，再用便携包覆盖装到 /）的真实后果
#
# 为什么需要（v0.9.642）：
#   这是社区里最常见的一条路径——先 `apt install ./pinyin-ime_x.deb`，后来想试新版又懒得配源，
#   直接下 runtime tar 跑 `./install.sh` 覆盖到 /usr。两条链都写「装到同一批路径」，
#   于是盘上出现「dpkg 记录的是 A 版、文件内容是 B 版」的混合态。
#
#   0.9.638-0.9.641 的门禁验了「卸载便携包不许误删别人的文件」（dir_claim_smoke），
#   但**没验过混合态本身**：混装后还能不能用？卸掉便携包之后算不算回到官方包？
#   本轮实测的答案（见 docs/20261223-2115-混合安装实测与守卫-豆包.md）：
#     - 混装态可用：check-install ok、能出字；
#     - dpkg -V 报 2 个文件内容不符（addon .so 与 pinyin_ime_cli），无 missing；
#     - **卸掉便携包 ≠ 回到官方包**：那两个文件仍是便携版内容，
#       于是 `dpkg -l` 说 0.9.243、`pinyin_ime_cli --version` 说 0.9.641 —— 版本静默不一致；
#     - 恢复只需重装一次官方包（dpkg -i / apt --reinstall），之后 dpkg -V 干净、版本回正。
#   本夹具就是把上面四件事钉成断言，防止将来「卸载逻辑」被改坏成「混装后连用都不能用」，
#   也防止有人以为「卸载就等于回到官方包」而在文档里写错话。
#
# 前提：在 chroot（Debian/Ubuntu）里以 root 跑，会真装/真卸 /usr 下的文件，末尾自己复原。
#
# 用法（chroot 内，仓库根）：
#   bash packaging/mixed_install_smoke.sh
#   OLD_DEB=/path/to/pinyin-ime_0.9.243_amd64.deb   # 指定「官方旧版」（默认取 release/0.9.243）
#   MIXED_WORK=/tmp/mixed-install                    # 工作目录
#   KEEP_STATE=1                                     # 跑完不复原（排障用）
#
# 退出码：0 全过；1 有断言失败；2 环境/产物缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

# 版本与产物名一律来自清单（v0.9.641 起的规矩）
VERSION="${VERSION_OVERRIDE:-$(tr -d '[:space:]' < VERSION)}"
# shellcheck source=/dev/null
. "$REPO_DIR/scripts/lib_release_artifacts.sh"

pick_artifact() {
    local d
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

WORK=${MIXED_WORK:-/tmp/mixed-install}
# 本夹具的断言与字体缓存无关，而 %post/%postrm 的 `fc-cache -f` 在本机单次 14s（见 lib 注释）。
source "$(dirname "${BASH_SOURCE[0]}")/lib_empty_fontconfig.sh"
pinyin_ime_speedup_fc_cache
ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n + 1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n + 1)); printf '  FAIL %s\n' "$1"; }
log() { printf '\n[MIXED INSTALL] %s\n' "$1"; }

[ "$(id -u)" = 0 ] || { echo "!! 需要 root（要真装到 /usr 并动 dpkg）" >&2; exit 2; }
command -v dpkg >/dev/null 2>&1 || { echo "!! 没有 dpkg" >&2; exit 2; }

# 新版：便携 tar（覆盖装用）+ 当前版官方 deb（末尾复原用）
NEW_TAR="$(pick_artifact "$(ra_names_kind tar)")" || true
NEW_DEBS=()
# 注意：chroot 的 /dev 里可能没有 fd（本机 noble24 就没有），进程替换 `< <(…)` 会报
# `/dev/fd/63: No such file or directory`。产物名不含空格，用命令替换 + for 最稳。
for _n in $(ra_names_kind deb); do
    p="$(pick_artifact "$_n" || true)"
    [ -n "$p" ] && NEW_DEBS+=("$p")
done
if [ -z "${NEW_TAR:-}" ] || [ "${#NEW_DEBS[@]}" -ne 2 ]; then
    echo "!! 缺 v$VERSION 的产物（便携 tar 与两个官方 deb），先跑 release_dir" >&2
    exit 2
fi

# 旧版：默认 release/0.9.243（那时还是单包、命令只有 pinyin_ime_cli）
OLD_DEB="${OLD_DEB:-$REPO_DIR/release/0.9.243/pinyin-ime_0.9.243_amd64.deb}"
[ -f "$OLD_DEB" ] || { echo "!! 缺官方旧版包：$OLD_DEB（用 OLD_DEB=… 指定）" >&2; exit 2; }
OLD_VER="$(printf '%s' "$(basename "$OLD_DEB")" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
[ -n "$OLD_VER" ] || { echo "!! 从文件名解析不出旧版版本号：$OLD_DEB" >&2; exit 2; }

rm -rf "$WORK"; mkdir -p "$WORK"
export DEBIAN_FRONTEND=noninteractive
export HOME="${HOME:-/root}"

# 跑前状态，末尾复原（0.9.6xx 起包拆成主包 + cli 包）
had_pkg() { dpkg -s "$1" >/dev/null 2>&1 && echo 1 || echo 0; }
HAD_MAIN="$(had_pkg pinyin-ime)"
HAD_CLI="$(had_pkg pinyin-ime-cli)"
restore_state() {
    [ "${KEEP_STATE:-0}" = 1 ] && { log "KEEP_STATE=1：不复原已装状态"; return 0; }
    dpkg -r pinyin-ime-cli pinyin-ime >/dev/null 2>&1 || true
    [ "$HAD_MAIN" = 1 ] && dpkg -i "$REPO_DIR/release/$VERSION/$(ra_names_kind deb | sed -n 1p)" >/dev/null 2>&1
    [ "$HAD_CLI" = 1 ]  && dpkg -i "$REPO_DIR/release/$VERSION/$(ra_names_kind deb | sed -n 2p)" >/dev/null 2>&1
    return 0
}
trap restore_state EXIT

# CLI 名在两代之间变了：0.9.243 只有 pinyin_ime_cli，0.9.636 起才有 pinyin-ime 别名。
# 断言统一走「现存的那个」，避免把「旧版没有别名」误判成失败。
cli_bin() {
    if [ -x /usr/bin/pinyin-ime ]; then printf '%s\n' /usr/bin/pinyin-ime
    elif [ -x /usr/bin/pinyin_ime_cli ]; then printf '%s\n' /usr/bin/pinyin_ime_cli
    else return 1; fi
}
cli_version() { local b; b="$(cli_bin)" || { printf '(无 CLI)\n'; return 0; }; "$b" --version 2>&1 | head -1; }
has_top1() { local b; b="$(cli_bin)" || return 1; printf 'nihao\n' | "$b" --top1 2>/dev/null | head -1; }
# dpkg -V 只关心 pinyin-ime；/usr/share/doc 被 Ubuntu 的 path-exclude 排掉，不算差异（0.9.638 踩过）
dpkg_verify() { dpkg -V pinyin-ime 2>&1 | grep -v '/usr/share/doc/' || true; }

log "清场（临时卸掉 pinyin-ime 两包，末尾复原）"
dpkg -r pinyin-ime-cli pinyin-ime >/dev/null 2>&1 || true

# ---------- 1. 官方旧版 ----------
log "1) 装官方旧版 $OLD_VER（$OLD_DEB）"
if dpkg -i "$OLD_DEB" >"$WORK/old-deb.log" 2>&1; then ok "旧版 deb 安装成功"; else
    bad "旧版 deb 安装失败"; tail -5 "$WORK/old-deb.log"
fi
V="$(cli_version)"
case "$V" in *"$OLD_VER"*) ok "旧版自报版本含 $OLD_VER（$V）" ;; *) bad "旧版自报版本不含 $OLD_VER：$V" ;; esac
[ -z "$(dpkg_verify)" ] && ok "旧版 dpkg -V 干净" || { bad "旧版 dpkg -V 不干净"; dpkg_verify | head -3; }
[ "$(has_top1)" = "你好" ] && ok "旧版能出字（nihao → 你好）" || bad "旧版出字异常：'$(has_top1)'"

OLD_FILES="$WORK/old-files.txt"
dpkg -L pinyin-ime 2>/dev/null | grep '^/usr' | sort > "$OLD_FILES"
OLD_EXIST="$(while read -r f; do [ -e "$f" ] || [ -L "$f" ] && echo x; done < "$OLD_FILES" | wc -l)"
log "官方旧版认领 $OLD_EXIST 个 /usr 路径"

# ---------- 2. 便携包覆盖装 ----------
log "2) 便携包 $VERSION 覆盖装到 /（模拟用户「apt 装过 + 下 tar 覆盖」）"
mkdir -p "$WORK/portable"
tar xzf "$NEW_TAR" -C "$WORK/portable" || { bad "便携包解不开：$NEW_TAR"; exit 1; }
PORT_DIR="$(printf '%s\n' "$WORK"/portable/pinyin-ime-runtime-*/ | head -1)"
if ( cd "$PORT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh install.sh >"$WORK/portable-install.log" 2>&1 ); then
    ok "便携包覆盖装成功"
else
    bad "便携包覆盖装失败"; tail -8 "$WORK/portable-install.log"
fi

# ---------- 3. 混合态 ----------
log "3) 混合态：能用吗？dpkg 怎么看？"
[ -x /usr/bin/pinyin-ime ] && ok "新版命令 /usr/bin/pinyin-ime 已就位（便携包提供）" || bad "缺 /usr/bin/pinyin-ime"
V="$(cli_version)"
case "$V" in *"$VERSION"*) ok "混装后 CLI 自报 $VERSION（文件已被便携包替换）" ;; *) bad "混装后 CLI 自报 $V：$V" ;; esac
[ "$(has_top1)" = "你好" ] && ok "混装后能出字" || bad "混装后出字异常：'$(has_top1)'"
if OUT="$(/usr/bin/pinyin-ime --check-install 2>&1)" && printf '%s' "$OUT" | grep -q 'RESULT.*ok'; then
    ok "混装后 --check-install 仍 ok（混合态是可用的，不是坏装）"
else
    bad "混装后 --check-install 不 ok：$(printf '%s' "$OUT" | tail -1)"
fi
MIX_V="$(dpkg_verify)"
MIX_N="$(printf '%s' "$MIX_V" | grep -c . || true)"
# 「几个文件内容不符」随两版差异而变，不写死：0.9.641 覆盖 0.9.641 是 2 个（只有两个二进制），
# 覆盖 0.9.243 是 4 个（连 /usr/share/fcitx5/{addon,conf}/pinyinime.conf 的默认配置也变了）。
# 所以只钉「本质」：核心二进制必在其中、每一行都对应盘上真文件、且没有 missing。
#
# 0.9.243 → 0.9.641 实测清单（写进日志便于回归时对照）：
#   /usr/bin/pinyin_ime_cli
#   /usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so
#   /usr/share/fcitx5/addon/pinyinime.conf
#   /usr/share/fcitx5/conf/pinyinime.conf
printf '%s\n' "$MIX_V" | sed 's/^/    /' | sed '/^    *$/d'
if printf '%s' "$MIX_V" | grep -q 'libpinyinime\.so' \
   && printf '%s' "$MIX_V" | grep -q 'pinyin_ime_cli'; then
    ok "混装后 dpkg -V 含 libpinyinime.so 与 pinyin_ime_cli（核心二进制已被便携包替换）"
else
    bad "混装后 dpkg -V 未同时报出两个核心二进制：$(printf '%s' "$MIX_V" | tr '\n' ' ')"
fi
if [ "$MIX_N" -ge 2 ] && [ "$MIX_N" -le 6 ]; then
    ok "混装后 dpkg -V 报 $MIX_N 个文件内容不符（随两版差异变化，量级合理）"
else
    bad "混装后 dpkg -V 报 $MIX_N 个文件内容不符（预期 2~6，量级异常，先查便携包是否多写了文件）"
fi
printf '%s' "$MIX_V" | grep -q '^missing' && bad "混装后 dpkg -V 出现 missing（便携包删了官方文件）" || ok "混装后无 missing（没删官方文件）"
# 每一行报出的路径都必须真实存在（防「报了个不存在的文件」这种脏状态）
# 不用进程替换 `< <(…)`：chroot 的 /dev 里没有 fd（noble24 实测），会报 /dev/fd/63 不存在。
stale=0
printf '%s\n' "$MIX_V" | awk '{print $NF}' > "$WORK/mix-verify-paths.txt"
while read -r _p; do
    [ -n "$_p" ] || continue
    [ -e "$_p" ] || [ -L "$_p" ] || stale=$((stale + 1))
done < "$WORK/mix-verify-paths.txt"
[ "$stale" -eq 0 ] && ok "dpkg -V 报出的路径都真实存在（无悬空记录）" || bad "dpkg -V 有 $stale 个路径在盘上不存在"

# ---------- 4. 卸掉便携包 ----------
log "4) 卸掉便携包（uninstall.sh）"
if ( cd "$PORT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh uninstall.sh >"$WORK/portable-uninstall.log" 2>&1 ); then
    ok "便携包卸载成功"
else
    bad "便携包卸载失败"; tail -8 "$WORK/portable-uninstall.log"
fi
SKIP_N="$(grep -oE '跳过 [0-9]+ 个由系统包管理的文件' "$WORK/portable-uninstall.log" | grep -oE '[0-9]+' | head -1)"
if [ -n "${SKIP_N:-}" ] && [ "$SKIP_N" -gt 0 ]; then
    ok "卸载时跳过 $SKIP_N 个由 dpkg 管理的文件（没误删）"
else
    bad "卸载日志里没有「跳过 N 个由系统包管理的文件」（N>0）"
fi
# 口径：**每一个** dpkg 认领的路径在卸载后都必须还在（防误删）。
# 不用「数量相等」——数量只会因为便携包顺带建了同名的 doc/配置目录而增加（0.9.243 → 0.9.641 实测 19 → 20），
# 那是加法不是误删；用数量相等会把加法误判成失败。
GONE="$WORK/gone.txt"; : > "$GONE"
while read -r f; do
    [ -e "$f" ] || [ -L "$f" ] || printf '%s\n' "$f" >> "$GONE"
done < "$OLD_FILES"
if [ ! -s "$GONE" ]; then
    ok "dpkg 认领的 $OLD_EXIST 个路径卸载后全在（误删 0 个）"
else
    bad "卸载后少了 $(grep -c . "$GONE") 个 dpkg 认领的路径：$(head -3 "$GONE" | tr '\n' ' ')"
fi

# ---------- 5. 核心：卸载 ≠ 回到官方包 ----------
log "5) 卸载之后，到底回到官方版了吗？"
PKG_V="$(dpkg -l pinyin-ime 2>/dev/null | awk '/^ii/{print $3}')"
BIN_V="$(cli_version)"
case "$BIN_V" in
    *"$VERSION"*)
        ok "已知事实：dpkg 记录 $PKG_V，二进制自报仍是 $VERSION（卸载不会还原被覆盖的文件内容）"
        ;;
    *)
        bad "预期二进制自报仍为 $VERSION（混装遗留），实际：$BIN_V —— 若这里变了，说明卸载逻辑被改过，先复核语义"
        ;;
esac
dpkg_verify | grep -q . && ok "事实：dpkg -V 仍报内容不符（这正是需要文档讲清的地方）" \
    || bad "预期 dpkg -V 仍报内容不符，实际已干净 —— 说明有环节被改了，先复核"

# ---------- 6. 恢复路径 ----------
log "6) 恢复：重装官方包一次（dpkg -i）"
if dpkg -i "$OLD_DEB" >"$WORK/recover.log" 2>&1; then ok "重装官方包成功"; else
    bad "重装官方包失败"; tail -5 "$WORK/recover.log"
fi
V="$(cli_version)"
case "$V" in *"$OLD_VER"*) ok "恢复后 CLI 自报回 $OLD_VER（$V）" ;; *) bad "恢复后 CLI 仍报 $V（期望 $OLD_VER）" ;; esac
[ -z "$(dpkg_verify)" ] && ok "恢复后 dpkg -V 干净" || { bad "恢复后 dpkg -V 仍不干净"; dpkg_verify | head -3; }
[ "$(has_top1)" = "你好" ] && ok "恢复后能出字" || bad "恢复后出字异常：'$(has_top1)'"

echo
if [ "$fail_n" -eq 0 ]; then
    printf '[MIXED INSTALL] 全部 %d 条断言通过（旧版 %s → 便携 %s 覆盖 → 卸载 → 重装恢复）\n' "$ok_n" "$OLD_VER" "$VERSION"
    exit 0
else
    printf '[MIXED INSTALL] %d 条通过 / %d 条失败\n' "$ok_n" "$fail_n" >&2
    exit 1
fi
