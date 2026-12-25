#!/usr/bin/env bash
# packaging/rpm_dir_claim_smoke.sh —— rpm 侧同一层保护：先装仓库 rpm、再覆盖装便携包、卸便携包（v0.9.639）
#
# 为什么需要（接 0.9.638 的 dir_claim）：
#   `uninstall.sh` 的「被系统包占用的文件/目录不动」是两条分支：先 `dpkg -S`，再 `rpm -qf`。
#   0.9.638 的夹具只验了 dpkg 那条；rpm 那条在 Fedora/openSUSE 用户那里才是主线
#   （他们先 `dnf install pinyin-ime`，再拿便携 tar 覆盖装一遍）。而现有 rpm 验证都碰不到它：
#   - `rpm_smoke` 用 `rpm --root` 隔离 + `--noscripts`，装进临时 root，跟真 `/` 无关；
#   - 发布页复验虽然真 `rpm -Uvh`，但前提是「目录无主」，验的是 rpm 自己的装卸。
#
# 本脚本在 chroot 里把 rpm 的前提真建起来（全程真 root）：
#   1) 记状态：dpkg 的 pinyin-ime / pinyin-ime-cli、rpm 的 pinyin-ime 装没装，退出时复原；
#   2) **先卸掉 dpkg 的两个包**——否则 `uninstall.sh` 会先命中 `dpkg -S` 那条分支，
#      rpm 分支永远轮不到（这正是「测了但没测到」的经典假绿）；
#   3) `rpm -Uvh --nodeps` 真装仓库 rpm（Ubuntu 的 rpmdb 没有 glibc Provide，故 --nodeps）；
#   4) 断言 rpm 认领的目录/文件（/usr/lib64/fcitx5、/usr/share/fcitx5/addon…）与
#      3 枚无主探针就位；
#   5) 便携包真装到 `/` → 跑 `uninstall.sh`；
#   6) 断言：卸载日志有「跳过 N 个由系统包管理的文件」（N>0，走的是 rpm 分支）、
#      rpm 认领的目录与「装后盘上实存文件」一个没少、3 枚无主探针还在。
#
# 与 dpkg 侧不同的两处（如实记，不粉饰）：
#   - 不在本侧断言 `--check-install` ok：rpm 的 addon 装在 /usr/lib64/fcitx5（Fedora 布局），
#     Ubuntu 上 fcitx5 不读那里，装上本来就不该「ok」，拿它当断言会变成环境判定。
#   - `rpm -e` 之后 rpmdb 里该包必须无记录（否则下一次夹具的起点是脏的）。
#
# 用法（须 root、须在 chroot 内）：
#   sudo chroot /home/user/chroots/noble24 bash -lc 'cd /src347 && bash packaging/rpm_dir_claim_smoke.sh'
#   VERSION_OVERRIDE=0.9.638 ...   # 拿历史版本的现成 rpm 先练夹具
#
# 退出码：0 全过；1 有断言失败；2 环境/产物缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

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
# v0.9.641：产物名从 packaging/release_artifacts.list 取，不再写死
. "$REPO_DIR/scripts/lib_release_artifacts.sh"
if [ "$(ra_names_kind deb | wc -l)" -ne 2 ] || [ "$(ra_names_kind rpm | wc -l)" -ne 1 ] \
   || [ "$(ra_names_kind tar | wc -l)" -ne 1 ]; then
    echo "!! 产物清单结构与本夹具假设不符（需要 2 个 deb + 1 个 rpm + 1 个 tar），先同步改 packaging/rpm_dir_claim_smoke.sh" >&2
    exit 2
fi
RPM_PKG="$(pick_artifact "$(ra_names_kind rpm)" || true)"
TARBALL="$(pick_artifact "$(ra_names_kind tar)" || true)"
DEB_MAIN="$(pick_artifact "$(ra_names_kind deb | sed -n 1p)" || true)"
DEB_CLI="$(pick_artifact "$(ra_names_kind deb | sed -n 2p)" || true)"
WORK=${RPM_DIR_CLAIM_WORK:-/tmp/rpm-dir-claim}
# 本夹具的断言与字体缓存无关，而 %post/%postrm 的 `fc-cache -f` 在本机单次 14s（见 lib 注释）。
source "$(dirname "${BASH_SOURCE[0]}")/lib_empty_fontconfig.sh"
pinyin_ime_speedup_fc_cache

ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n+1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
log() { printf '\n[RPM DIR CLAIM] %s\n' "$1"; }

[ "$(id -u)" = 0 ] || { echo "!! 需要 root（要真装到 / 并动 rpmdb）" >&2; exit 2; }
[ -n "$RPM_PKG" ] && [ -f "$RPM_PKG" ] || { echo "!! 缺 v$VERSION 的 rpm（先 scripts/build_packages.sh rpm）" >&2; exit 2; }
[ -n "$TARBALL" ] && [ -f "$TARBALL" ] || { echo "!! 缺 v$VERSION 的 runtime tar" >&2; exit 2; }
command -v rpm >/dev/null 2>&1 || { echo "!! chroot 里没有 rpm" >&2; exit 2; }

rm -rf "$WORK"; mkdir -p "$WORK"
tar xzf "$TARBALL" -C "$WORK" --strip-components=1 || { echo "!! 解包失败" >&2; exit 2; }

# ---------- 0. 记状态 + 登记复原 ----------
HAD_DEB_MAIN=0; HAD_DEB_CLI=0; HAD_RPM=0
dpkg -s pinyin-ime >/dev/null 2>&1 && HAD_DEB_MAIN=1
dpkg -s pinyin-ime-cli >/dev/null 2>&1 && HAD_DEB_CLI=1
rpm -q pinyin-ime >/dev/null 2>&1 && HAD_RPM=1
log "起始状态：dpkg 主包=$HAD_DEB_MAIN cli=$HAD_DEB_CLI rpm=$HAD_RPM"

THIRD_PARTY_FILES="/usr/share/libime/__rpm_claim_probe.dict /usr/share/fcitx5/addon/__rpm_claim_probe.conf /etc/xdg/fcitx5/conf/__rpm_claim_probe.conf"
cleanup_probes() { for f in $THIRD_PARTY_FILES; do rm -f "$f" 2>/dev/null || true; done; }
restore_state() {
    cleanup_probes
    rpm -e pinyin-ime >/dev/null 2>&1 || true
    dpkg -r pinyin-ime-cli >/dev/null 2>&1 || true
    dpkg -r pinyin-ime >/dev/null 2>&1 || true
    if [ "$HAD_DEB_MAIN" -eq 1 ] && [ -n "$DEB_MAIN" ]; then dpkg -i "$DEB_MAIN" >/dev/null 2>&1 || true; fi
    if [ "$HAD_DEB_CLI" -eq 1 ] && [ -n "$DEB_CLI" ]; then dpkg -i "$DEB_CLI" >/dev/null 2>&1 || true; fi
    if [ "$HAD_RPM" -eq 1 ]; then rpm -Uvh --nodeps --replacepkgs "$RPM_PKG" >/dev/null 2>&1 || true; fi
    return 0
}
trap restore_state EXIT

# ---------- 1. 清场：便携包残留 + rpm + dpkg ----------
log "清场（便携包残留 / rpmdb / dpkg 两个包全清，确保 rpm 分支能被走到）"
if [ -f /usr/share/doc/pinyin-ime/installed-files.txt ]; then
    ( cd "$WORK" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh uninstall.sh >"$WORK/pre-uninstall.log" 2>&1 ) || true
fi
rpm -e pinyin-ime >/dev/null 2>&1 || true
dpkg -r pinyin-ime-cli >/dev/null 2>&1 || true
dpkg -r pinyin-ime >/dev/null 2>&1 || true
# 清场后必须真的「谁都不认领」——否则下面测的就不是 rpm 分支
if dpkg -S /usr/share/fcitx5/addon >/dev/null 2>&1 && [ "$HAD_DEB_MAIN" -eq 0 ]; then
    printf '  ..   提示：dpkg 仍认领 /usr/share/fcitx5/addon（来自其它包，如 fcitx5-modules）\n'
fi

# ---------- 2. 真装 rpm ----------
log "rpm -Uvh --nodeps（真装到 /）"
if rpm -Uvh --nodeps "$RPM_PKG" >"$WORK/rpm-install.log" 2>&1; then
    ok "rpm 安装成功（$(rpm -q --qf '%{VERSION}-%{RELEASE}' pinyin-ime 2>/dev/null)）"
else
    bad "rpm 安装失败"; tail -5 "$WORK/rpm-install.log"
fi

# v0.9.639：目录口径必须按「rpm 真的认领了哪些目录」定。
# 第一版照搬 dpkg 侧的清单（/usr/lib64/fcitx5、/usr/share/fcitx5/addon、/usr/share/fonts/truetype/pinyin-ime），
# 实测 1/4 —— 这三条是**共享目录**，本包只往里放文件、没写 %dir，rpm -qf 自然认不出它。
# 这不是包坏了，而是 rpm 的事实：共享目录不该被某个包独占。所以：
#   - 目录级断言只核 rpm 自己拥有的目录（/usr/share/pinyin-ime{,/scripts}、/usr/share/doc/pinyin-ime）；
#   - 共享目录里的**文件**由下面的 22 条清单断言兜住（那些文件被杀才是真事故）。
CLAIMED_DIRS="/usr/share/pinyin-ime /usr/share/pinyin-ime/scripts /usr/share/doc/pinyin-ime"
CL_TOTAL=0; CL_OK=0
for d in $CLAIMED_DIRS; do
    CL_TOTAL=$((CL_TOTAL+1))
    if rpm -qf "$d" >/dev/null 2>&1; then CL_OK=$((CL_OK+1)); printf '  ..   %s ← %s\n' "$d" "$(rpm -qf "$d" 2>/dev/null | head -1)"; fi
done
if [ "$CL_OK" -ge 2 ]; then ok "$CL_OK/$CL_TOTAL 个 rpm 自有目录确认有归属（夹具前提成立）"; else bad "只有 $CL_OK/$CL_TOTAL 个目录有 rpm 归属，夹具前提不成立"; fi
# 共享目录如实打印「无主」——它们只能靠文件级断言保护，别让人误以为这里也有目录级保护
for d in /usr/lib64/fcitx5 /usr/share/fcitx5/addon /usr/share/fonts/truetype/pinyin-ime; do
    if rpm -qf "$d" >/dev/null 2>&1; then
        printf '  ..   %s ← %s（共享目录，本包也认领）\n' "$d" "$(rpm -qf "$d" 2>/dev/null | head -1)"
    else
        printf '  ..   %s 是共享目录，rpm 不认领（只靠文件级断言保护）\n' "$d"
    fi
done

rpm -ql pinyin-ime 2>/dev/null | grep -E '^/' | sort > "$WORK/rpm-files.txt"
RPM_N=$(grep -c . "$WORK/rpm-files.txt" || true)
: > "$WORK/present-before.txt"
ABSENT_N=0
while read -r f; do
    [ -n "$f" ] || continue
    if [ -e "$f" ]; then printf '%s\n' "$f" >> "$WORK/present-before.txt"; else ABSENT_N=$((ABSENT_N+1)); fi
done < "$WORK/rpm-files.txt"
PRESENT_N=$(grep -c . "$WORK/present-before.txt" || true)
if [ "$PRESENT_N" -gt 10 ]; then
    ok "rpm 清单 $RPM_N 条，盘上实有 $PRESENT_N 个（另 $ABSENT_N 个不存在，不计入）"
else
    bad "盘上实有文件只有 $PRESENT_N 个，快照不成立"
fi

# ---------- 3. 无主探针 ----------
log "放入 3 个无主的「别人的文件」作探针"
TP_OK=0
for f in $THIRD_PARTY_FILES; do printf 'probe\n' > "$f" 2>/dev/null && TP_OK=$((TP_OK+1)) || true; done
if [ "$TP_OK" -eq 3 ]; then ok "3/3 探针已放入"; else bad "只有 $TP_OK/3 个探针写进去了"; fi

# ---------- 4. 便携包覆盖装 + 卸 ----------
log "便携包真装到 /usr（覆盖 rpm 的文件）"
if ( cd "$WORK" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh install.sh >"$WORK/portable-install.log" 2>&1 ); then
    ok "便携包装上（真 root）"
else
    bad "便携包安装失败"; tail -5 "$WORK/portable-install.log"
fi

log "卸便携包（rpm 认领的目录与文件必须留下）"
if ( cd "$WORK" && env -u DISPLAY -u WAYLAND_DISPLAY timeout -k 10 300 sh uninstall.sh >"$WORK/portable-uninstall.log" 2>&1 ); then
    ok "便携包卸载成功"
else
    bad "便携包卸载失败"; tail -5 "$WORK/portable-uninstall.log"
fi

SKIP_N=$(sed -n 's/.*跳过 \([0-9][0-9]*\) 个由系统包管理的文件.*/\1/p' "$WORK/portable-uninstall.log" | head -1)
if [ -n "${SKIP_N:-}" ] && [ "$SKIP_N" -gt 0 ]; then
    ok "卸载日志报「跳过 $SKIP_N 个由系统包管理的文件」（rpm 分支真跑过）"
else
    bad "卸载日志没有「跳过 N 个由系统包管理的文件 / N>0」——rpm 分支没触发或没留痕"
fi

DIR_MISS=0
for d in $CLAIMED_DIRS; do
    [ -d "$d" ] || { DIR_MISS=$((DIR_MISS+1)); printf '  ..   被删了 %s\n' "$d"; }
done
if [ "$DIR_MISS" -eq 0 ]; then ok "rpm 认领的目录一个没少"; else bad "$DIR_MISS 个 rpm 认领的目录被删了"; fi

FILE_MISS=0; FILE_MISS_LIST=""
while read -r f; do
    [ -n "$f" ] || continue
    if [ ! -e "$f" ]; then FILE_MISS=$((FILE_MISS+1)); FILE_MISS_LIST="$FILE_MISS_LIST $f"; fi
done < "$WORK/present-before.txt"
if [ "$FILE_MISS" -eq 0 ]; then ok "rpm 原有 $PRESENT_N 个文件一个没少"; else bad "rpm 包被删了 $FILE_MISS 个文件:$FILE_MISS_LIST"; fi

TP_MISS=""
for f in $THIRD_PARTY_FILES; do [ -e "$f" ] || TP_MISS="$TP_MISS $f"; done
if [ -z "$TP_MISS" ]; then ok "3/3 个无主的「别人的文件」原样还在"; else bad "无主的「别人的文件」被删了:$TP_MISS"; fi

# ---------- 5. rpm -e 必须干净 ----------
log "rpm -e 清场（下一次夹具的起点必须干净）"
if rpm -e pinyin-ime >"$WORK/rpm-erase.log" 2>&1 && ! rpm -q pinyin-ime >/dev/null 2>&1; then
    ok "rpm -e 后 rpmdb 无记录"
else
    bad "rpm -e 失败或 rpmdb 仍有记录"; tail -3 "$WORK/rpm-erase.log"
fi

printf '\n[RPM DIR CLAIM] 汇总：ok=%d fail=%d\n' "$ok_n" "$fail_n"
if [ "$fail_n" -eq 0 ]; then echo "RPM DIR CLAIM | OK（v$VERSION）"; exit 0; fi
echo "RPM DIR CLAIM | FAIL"; exit 1
