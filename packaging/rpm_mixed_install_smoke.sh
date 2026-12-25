#!/usr/bin/env bash
# rpm_mixed_install_smoke.sh —— rpm 侧混合安装（dnf/rpm 装过官方包，再用便携包覆盖到 /usr）
#
# 为什么需要（v0.9.643）：
#   v0.9.642 只验了 dpkg 侧的混合态。rpm 用户（Fedora/openSUSE/dnf）走的是同一条路——
#   先 `dnf install pinyin-ime`，后来想试新版直接下 runtime tar 覆盖——但 rpm 的校验/卸载语义
#   与 dpkg 并不相同，实测差异必须先钉住：
#     1) `rpm -V` 在**非 Fedora** 环境里会喷一屏「依赖未满足」（rpmdb 里没有 glibc/fcitx5 的
#        Provide，它们由 dpkg 装的），基线就 48 行——不过滤根本没法断言；
#     2) rpm 把「文件属性行」与「依赖行」混在 stdout，过滤口径是行首 9 个属性字符
#        （`S.5......` / `.......T.` 这类），`missing` 则是另一形状；
#     3) rpm 会额外报 `%doc` 文件（`d` 标记）与 `%config` 文件的 mtime（`c` 标记），
#        而 dpkg -V 只按 md5 报；
#     4) **同版本** rpm 包与便携 tar 里的二进制字节相同（实测 md5 一致），所以同版本混装
#        `rpm -V` 只报一个 `.......T.  c /etc/xdg/fcitx5/conf/classicui.conf`（mtime）；
#        而 deb 与 tar 的二进制**不同源**（见 docs，strip 之外还差构建链），同版本混装会报 2 个。
#   「3) 的不同」意味着：**rpm 侧不能用 dpkg 侧的行数口径**，否则一定假红。
#
# 前提：在 chroot 里以 root 跑（Ubuntu chroot 也有 rpm 命令，够用）；会真装/真卸 /usr，
# 末尾 trap 复原成 dpkg 态（deb 两件）。
#
# 用法（chroot 内，仓库根）：
#   bash packaging/rpm_mixed_install_smoke.sh
#   OLD_RPM=/path/to/pinyin-ime-0.9.243-1.x86_64.rpm   # 指定官方旧版 rpm
#   RPM_MIXED_WORK=/tmp/rpm-mixed-install               # 工作目录
#
# 退出码：0 全过；1 有断言失败；2 环境/产物缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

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

WORK=${RPM_MIXED_WORK:-/tmp/rpm-mixed-install}
# 本夹具的断言与字体缓存无关，而 %post/%postrm 的 `fc-cache -f` 在本机单次 14s（见 lib 注释）。
source "$(dirname "${BASH_SOURCE[0]}")/lib_empty_fontconfig.sh"
pinyin_ime_speedup_fc_cache
ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n + 1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n + 1)); printf '  FAIL %s\n' "$1"; }
log() { printf '\n[RPM MIXED] %s\n' "$1"; }

[ "$(id -u)" = 0 ] || { echo "!! 需要 root（要真装到 /usr 并动 rpmdb）" >&2; exit 2; }
command -v rpm >/dev/null 2>&1 || { echo "!! 没有 rpm" >&2; exit 2; }

NEW_TAR="$(pick_artifact "$(ra_names_kind tar)")" || true
NEW_RPM="$(pick_artifact "$(ra_names_kind rpm)")" || true
NEW_DEBS=()
for _n in $(ra_names_kind deb); do
    _p="$(pick_artifact "$_n" || true)"
    [ -n "$_p" ] && NEW_DEBS+=("$_p")
done
if [ -z "${NEW_TAR:-}" ] || [ -z "${NEW_RPM:-}" ] || [ "${#NEW_DEBS[@]}" -ne 2 ]; then
    echo "!! 缺 v$VERSION 的产物（runtime tar / rpm / 两个 deb），先跑 release_dir" >&2
    exit 2
fi

OLD_RPM="${OLD_RPM:-$REPO_DIR/release/0.9.243/pinyin-ime-0.9.243-1.x86_64.rpm}"
[ -f "$OLD_RPM" ] || { echo "!! 缺官方旧版 rpm：$OLD_RPM（用 OLD_RPM=… 指定）" >&2; exit 2; }
OLD_VER="$(printf '%s' "$(basename "$OLD_RPM")" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
[ -n "$OLD_VER" ] || { echo "!! 从文件名解析不出旧版版本号：$OLD_RPM" >&2; exit 2; }

rm -rf "$WORK"; mkdir -p "$WORK"
export HOME="${HOME:-/root}"

# rpm -V 的「文件属性行」过滤器。依赖噪声（`xxx is needed by`）一律不要，
# 它们在非 Fedora 环境里恒存在，且与本次要验的东西无关。
rpmv()    { rpm -V pinyin-ime 2>&1 | grep -E '^[.SM5DLUGTP?c]{9}' || true; }
rpmv_missing() { rpm -V pinyin-ime 2>&1 | grep -E '^missing' || true; }
rpm_n()   { rpmv | grep -c . || true; }

restore_state() {
    [ "${KEEP_STATE:-0}" = 1 ] && { log "KEEP_STATE=1：不复原"; return 0; }
    rpm -e pinyin-ime >/dev/null 2>&1 || true
    # 复原成 dpkg 态（其余步骤都按 deb 装完为前提）
    dpkg -i "${NEW_DEBS[0]}" "${NEW_DEBS[1]}" >/dev/null 2>&1 || true
    return 0
}
trap restore_state EXIT

cli_version() { /usr/bin/pinyin_ime_cli --version 2>&1 | head -1 || true; }
top1() { printf 'nihao\n' | /usr/bin/pinyin_ime_cli --top1 2>/dev/null | head -1 || true; }

log "清场（卸 dpkg 两包 + rpm 包；末尾复原成 deb 态）"
dpkg -r pinyin-ime-cli pinyin-ime >/dev/null 2>&1 || true
rpm -e pinyin-ime >/dev/null 2>&1 || true

# ---------- 1. 官方旧版 rpm ----------
log "1) 装官方旧版 rpm $OLD_VER"
if rpm -Uvh --nodeps "$OLD_RPM" >"$WORK/old.log" 2>&1; then ok "旧版 rpm 安装成功"; else
    bad "旧版 rpm 安装失败"; tail -5 "$WORK/old.log"
fi
RPMQ="$(rpm -q pinyin-ime 2>/dev/null || echo '(未装)')"
case "$RPMQ" in *"$OLD_VER"*) ok "rpm -q 报 $OLD_VER（$RPMQ）" ;; *) bad "rpm -q 不对：$RPMQ" ;; esac
V="$(cli_version)"
case "$V" in *"$OLD_VER"*) ok "旧版 CLI 自报 $OLD_VER" ;; *) bad "旧版 CLI 自报 $V" ;; esac
[ "$(top1)" = "你好" ] && ok "旧版能出字" || bad "旧版出字异常：'$(top1)'"
[ "$(rpm_n)" -eq 0 ] && ok "旧版 rpm -V 文件差异 0 行（基线干净；依赖噪声已过滤）" \
    || { bad "旧版 rpm -V 就有文件差异：$(rpmv | head -3 | tr '\n' ' ')"; }
QL="$WORK/ql.txt"
rpm -ql pinyin-ime 2>/dev/null | sort > "$QL"
QL_N="$(grep -c . "$QL" || true)"
log "旧版 rpm 认领 $QL_N 个路径"

# ---------- 2. 便携包覆盖 ----------
log "2) 便携包 $VERSION 覆盖装到 /"
mkdir -p "$WORK/p"
tar xzf "$NEW_TAR" -C "$WORK/p" || { bad "便携包解不开"; exit 1; }
PORT_DIR="$(printf '%s\n' "$WORK"/p/pinyin-ime-runtime-*/ | head -1)"
if ( cd "$PORT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh install.sh >"$WORK/pi.log" 2>&1 ); then
    ok "便携包覆盖装成功"
else
    bad "便携包覆盖装失败"; tail -8 "$WORK/pi.log"
fi

# ---------- 3. 混合态 ----------
log "3) 混合态：能用吗？rpm 怎么看？"
[ -x /usr/bin/pinyin-ime ] && ok "新版命令 /usr/bin/pinyin-ime 已就位" || bad "缺 /usr/bin/pinyin-ime"
V="$(cli_version)"; case "$V" in *"$VERSION"*) ok "混装后 CLI 自报 $VERSION" ;; *) bad "混装后 CLI 自报 $V" ;; esac
[ "$(top1)" = "你好" ] && ok "混装后能出字" || bad "混装后出字异常：'$(top1)'"
# v0.9.666 起：rpm 侧的「混合态」必须被自检**抓出来**，而不是报 ok。
# 原因（这是真实陷阱，不是误报）：rpm 把 addon 装在 /usr/lib64/fcitx5/，便携包按 multiarch
# 装在 /usr/lib/x86_64-linux-gnu/fcitx5/ —— 两份不同版本的 .so 同时存在。Fedora 系 fcitx5
# 扫的是 /usr/lib64，用户以为升级了，实际加载的还是旧 rpm 那份（0.9.243），改配置「没反应」。
# 所以这里断言：warn mixed-install，且两条路径都列出来（用户照着删才知道删哪个）。
if OUT="$(/usr/bin/pinyin-ime --check-install 2>&1)"; then
    bad "混装后 --check-install 退出码 0（应报 mixed-install）：$(printf '%s' "$OUT" | tail -1)"
elif printf '%s' "$OUT" | grep -q 'RESULT.*mixed-install' \
     && printf '%s' "$OUT" | grep -q '/usr/lib64/fcitx5/libpinyinime.so' \
     && printf '%s' "$OUT" | grep -q 'x86_64-linux-gnu/fcitx5/libpinyinime.so'; then
    ok "混装后 --check-install 报 mixed-install 且两份路径都在（rpm 侧两份 .so 并存=真陷阱）"
else
    bad "混装后 --check-install 没按 mixed-install 报出来：$(printf '%s' "$OUT" | grep -E 'addon_all|RESULT' | tr '\n' ' ')"
fi
rpmv | sed 's/^/    /'
N_MIX="$(rpm_n)"
if printf '%s' "$(rpmv)" | grep -q 'pinyin_ime_cli'; then
    ok "混装后 rpm -V 报出 pinyin_ime_cli（核心二进制被替换）"
else
    bad "混装后 rpm -V 没报 pinyin_ime_cli：$(rpmv | tr '\n' ' ')"
fi
# 跨版本实测 4 个（cli / doc README / addon conf / conf conf），不写死：口径为 1~6
if [ "$N_MIX" -ge 1 ] && [ "$N_MIX" -le 6 ]; then
    ok "混装后 rpm -V 文件差异 $N_MIX 行（1~6，随两版差异变化）"
else
    bad "混装后 rpm -V 文件差异 $N_MIX 行（预期 1~6）"
fi
[ -z "$(rpmv_missing)" ] && ok "混装后 rpm -V 无 missing（没删 rpm 认领的文件）" \
    || bad "混装后 rpm -V 出现 missing：$(rpmv_missing | head -3 | tr '\n' ' ')"

# ---------- 4. 卸便携包 ----------
log "4) 卸掉便携包"
if ( cd "$PORT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh uninstall.sh >"$WORK/pu.log" 2>&1 ); then
    ok "便携包卸载成功"
else
    bad "便携包卸载失败"; tail -8 "$WORK/pu.log"
fi
SKIP_N="$(grep -oE '跳过 [0-9]+ 个由系统包管理的文件' "$WORK/pu.log" | grep -oE '[0-9]+' | head -1)"
if [ -n "${SKIP_N:-}" ] && [ "$SKIP_N" -gt 0 ]; then
    ok "卸载时跳过 $SKIP_N 个由 rpm 管理的文件（没误删）"
else
    bad "卸载日志里没有「跳过 N 个由系统包管理的文件」（N>0）"
fi
GONE="$WORK/gone.txt"; : > "$GONE"
while read -r f; do
    [ -e "$f" ] || [ -L "$f" ] || printf '%s\n' "$f" >> "$GONE"
done < "$QL"
[ ! -s "$GONE" ] && ok "rpm 认领的 $QL_N 个路径卸载后全在（误删 0 个）" \
    || bad "卸载后少了 $(grep -c . "$GONE") 个 rpm 路径：$(head -3 "$GONE" | tr '\n' ' ')"

# ---------- 5. 卸载 ≠ 回到官方包 ----------
log "5) 卸载之后，回到官方版了吗？"
RPMQ="$(rpm -q pinyin-ime 2>/dev/null || echo '(未装)')"
V="$(cli_version)"
case "$V" in
    *"$VERSION"*) ok "已知事实：rpm 记录 $RPMQ，二进制自报仍是 $VERSION（卸载不还原被覆盖内容）" ;;
    *) bad "预期二进制仍报 $VERSION，实际 $V（若变了说明卸载逻辑被改过）" ;;
esac
[ "$(rpm_n)" -gt 0 ] && ok "事实：rpm -V 仍报文件差异（正是需要文档讲清的地方）" \
    || bad "预期 rpm -V 仍报差异，实际已干净（说明有环节被改了）"

# ---------- 6. rpm -e 在文件被覆盖后能否干净卸载 ----------
log "6) rpm -e（文件内容被覆盖之后）"
if rpm -e pinyin-ime >"$WORK/e.log" 2>&1; then ok "rpm -e 卸载成功（rpm 不会因内容被改而拒绝）"; else
    bad "rpm -e 失败"; tail -5 "$WORK/e.log"
fi
# 注意：`rpm -q` 在「未安装」时把 "package … is not installed" 打到 **stdout**，
# 用 `$(rpm -q … 2>/dev/null)` 判空会假红（v0.9.643 实测踩到）。只认退出码。
if rpm -q pinyin-ime >/dev/null 2>&1; then
    bad "rpmdb 仍有记录：$(rpm -q pinyin-ime 2>&1)"
else
    ok "rpmdb 无记录（rpm -q 退出码非 0）"
fi
[ ! -e /usr/bin/pinyin_ime_cli ] && ok "rpm 按记录删掉了自己的 pinyin_ime_cli（无残留）" \
    || bad "/usr/bin/pinyin_ime_cli 残留"

# ---------- 7. 同版本对照：rpm 与 tar 的二进制同源 ----------
log "7) 同版本对照（$VERSION rpm + $VERSION 便携）"
rpm -Uvh --nodeps "$NEW_RPM" >"$WORK/new.log" 2>&1 || bad "新版 rpm 安装失败"
N_BEFORE="$(rpm_n)"
[ "$N_BEFORE" -eq 0 ] && ok "同版本 rpm 单装时 rpm -V 干净" || bad "同版本 rpm 单装就报 $N_BEFORE 行差异"
( cd "$PORT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY sh install.sh >/dev/null 2>&1 )
SAME_LINES="$(rpmv)"
N_SAME="$(printf '%s' "$SAME_LINES" | grep -c . || true)"
# 实测只有 1 行：`.......T.  c /etc/xdg/fcitx5/conf/classicui.conf`（只有 mtime 变）
# 这正是「rpm 包与便携 tar 的二进制字节相同」的证据——若哪天变成 S.5 之类的 size/md5 差异，
# 说明两条通道的构建又分叉了，必须当场红。
# v0.9.644：口径收窄到**二进制**。这条要守的是「rpm 与 tar 里的 so/CLI 是不是同一份字节」，
# 不该被 %doc 文本（README.md）拖着红——文档每次改版都会让 tar 与 rpm 的 doc 不同步，
# 那是内容同步问题，不是「二进制分叉」。doc 差异如实打印，但不判红。
BIN_BAD="$(printf '%s\n' "$SAME_LINES" | awk '/\.so$/ || /\/bin\/pinyin/ { a=substr($0,1,9); if (a ~ /S/ || a ~ /5/) print }')"
DOC_DIFF="$(printf '%s\n' "$SAME_LINES" | awk '/\/share\/doc\// { print }')"
if [ -n "$BIN_BAD" ]; then
    bad "同版本混装的二进制出现 size/md5 差异（rpm 与 tar 已不同源）：$(printf '%s' "$BIN_BAD" | tr '\n' ' ')"
else
    ok "同版本混装的 so/CLI 无 size/md5 差异（rpm 与 tar 的二进制同源）"
fi
if [ -n "$DOC_DIFF" ]; then
    printf '   注意：%s 行 %s 差异（文档不同步，不影响二进制同源）\n' \
        "$(printf '%s' "$DOC_DIFF" | grep -c .)" "doc"
fi
( cd "$PORT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY sh uninstall.sh >/dev/null 2>&1 )
rpm -e pinyin-ime >/dev/null 2>&1 || true

# ---------- 8. 恢复成 deb 态并确认干净 ----------
log "8) 复原成 dpkg 态（deb 两件）"
if dpkg -i "${NEW_DEBS[0]}" "${NEW_DEBS[1]}" >"$WORK/restore.log" 2>&1; then ok "复原安装成功"; else
    bad "复原安装失败"; tail -5 "$WORK/restore.log"
fi
DPKG_V="$(dpkg -V pinyin-ime pinyin-ime-cli 2>&1 | grep -v '/usr/share/doc/' | grep -c . || true)"
[ "$DPKG_V" -eq 0 ] && ok "复原后 dpkg -V 干净" || bad "复原后 dpkg -V 有 $DPKG_V 行"
[ "$(top1)" = "你好" ] && ok "复原后能出字" || bad "复原后出字异常：'$(top1)'"
if OUT="$(/usr/bin/pinyin-ime --check-install 2>&1)" && printf '%s' "$OUT" | grep -q 'RESULT.*ok'; then
    ok "复原后 --check-install ok"
else
    bad "复原后 --check-install 不 ok"
fi

echo
if [ "$fail_n" -eq 0 ]; then
    printf '[RPM MIXED] 全部 %d 条断言通过（旧版 %s → 便携 %s 覆盖 → 卸载 → rpm -e → 同版本对照 → 复原）\n' \
        "$ok_n" "$OLD_VER" "$VERSION"
    exit 0
else
    printf '[RPM MIXED] %d 条通过 / %d 条失败\n' "$ok_n" "$fail_n" >&2
    exit 1
fi
