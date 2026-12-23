#!/usr/bin/env bash
# longspan_upgrade.sh —— 长跨度升级实测：老便携包（几天前的 0.9.2xx）→ 当前版本（v0.9.595）
#
# 为什么需要：tar/rpm 的升级冒烟一直用「上一版」当起点（dist 只留两版）。而 0.9.592 修的那个
# 真 bug（升级后「旧版独有文件」永不删除），恰恰要跨很多版本才暴露得明显——上一版与当前版
# 几乎同构，几乎测不出残留。release/ 里存着 0.9.243 的真包，这里拿它当起点做实测。
#
# 为什么必须在 chroot 里跑：0.9.243 的 install.sh 还不支持 DESTDIR（只有 `tar cf - usr | tar xf - -C /`），
# 只能真装到 /usr；在宿主真装会污染云电脑环境。所以本脚本默认在 chroot 内运行。
#
# 用法：
#   sudo chroot /home/user/chroots/noble24 bash -lc 'cd /src347 && bash packaging/longspan_upgrade.sh'
#   OLD_TGZ=release/0.9.243/pinyin-ime-runtime-0.9.243-x86_64.tar.gz bash packaging/longspan_upgrade.sh
#
# 流程：清理 dpkg 包 → 装老包 → 断言老版本在位 + 至少 1 个「老有今无」文件在位（前提成立）
#       → 装新包（覆盖）→ 断言新版本、老独有文件被清、共享数据未误删、必需文件在位
#       → 新包 uninstall.sh → 零残留 → 复原 dpkg 包（把环境恢复到跑之前的样子）
#
# 退出码：0 全通过；1 有断言失败；2 环境缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

VERSION="$(tr -d '[:space:]' < VERSION)"
OLD_TGZ="${OLD_TGZ:-release/0.9.243/pinyin-ime-runtime-0.9.243-x86_64.tar.gz}"
NEW_TGZ="${NEW_TGZ:-dist/pinyin-ime-runtime-${VERSION}-x86_64.tar.gz}"
WORK="${LONGSPAN_WORK:-/tmp/longspan-upgrade}"

ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n+1));   printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
log() { printf '\n[LONGSPAN] %s\n' "$1"; }

# v0.9.637：装/卸脚本一律「不给显示环境 + 外层硬超时」地跑。
# 两版 install.sh 结尾都会 `timeout 5 fcitx5 -r`（重启输入法）；fcitx5 在 dbus 半死时
# 收下 SIGTERM 却不退，而 `timeout 5` 只发 TERM 就一直等——门禁里实测卡死 22 分钟，
# 日志停在「装老包」一行，整个 preflight 无声挂住。老包改不了，就从调用侧兜：
#   1) env -u DISPLAY -u WAYLAND_DISPLAY：老包的守卫是「有显示才重启」，没有就不调；
#   2) timeout -k 10 300：万一还挂，SIGKILL 兜底，并把「超时」判成 FAIL 而不是静默。
run_pkg_script() {   # $1=目录 $2=脚本 $3=日志 $4=人话
    local dir="$1" script="$2" logfile="$3" what="$4" rc=0
    ( cd "$dir" && env -u DISPLAY -u WAYLAND_DISPLAY \
        timeout -k 10 300 sh "$script" >"$logfile" 2>&1 ) || rc=$?
    if [ "$rc" -eq 0 ]; then
        return 0
    fi
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        bad "$what 超时（>300s，疑似 fcitx5 -r 挂住；日志 $logfile）"
    fi
    return "$rc"
}

[ -f "$OLD_TGZ" ] || { echo "!! 缺老包 $OLD_TGZ" >&2; exit 2; }
[ -f "$NEW_TGZ" ] || { echo "!! 缺新包 $NEW_TGZ（先 bash scripts/build_packages.sh）" >&2; exit 2; }
OLD_VER="$(printf '%s' "$OLD_TGZ" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
[ -n "$OLD_VER" ] || { echo "!! 从文件名解析不出老版本号：$OLD_TGZ" >&2; exit 2; }

rm -rf "$WORK"; mkdir -p "$WORK/old" "$WORK/new"
tar xzf "$OLD_TGZ" -C "$WORK/old" --strip-components=1 || { echo "!! 解老包失败"; exit 2; }
tar xzf "$NEW_TGZ" -C "$WORK/new" --strip-components=1 || { echo "!! 解新包失败"; exit 2; }

# 两版各自的文件集合（相对 /，不含目录）
list_files() { ( cd "$1" && find usr etc -type f 2>/dev/null | sed 's#^#/#' | sort ); }
list_files "$WORK/old" > "$WORK/old.list"
list_files "$WORK/new" > "$WORK/new.list"
comm -23 "$WORK/old.list" "$WORK/new.list" > "$WORK/old_only.list"
OLD_ONLY_N=$(grep -c . "$WORK/old_only.list" || true)
NEW_N=$(grep -c . "$WORK/new.list" || true)
log "老版 $OLD_VER：$(grep -c . "$WORK/old.list") 个文件；新版 $VERSION：$NEW_N 个文件；老有今无：$OLD_ONLY_N 个"
# 0.9.243 的文件集是当前版的子集（老包没有 font/lexicon/scripts 那些），所以「老有今无」天然为 0，
# 清理逻辑测不到。这里在装老包之后**合成**一个遗留文件并写进老清单，让这条断言保持有内容；
# 合成这件事本身在下面标成「合成」，不与真包混淆。
SYNTH_LEGACY=/usr/share/pinyin-ime/legacy-0.9.243-only.txt

# ---------- 0. 清场：卸掉 dpkg 装的同 bin 包 ----------
# 否则 uninstall.sh 见「文件被 dpkg 认领」会全部跳过，测出来的零残留是假的。
# 记下来，末尾复原。
log "清场（临时 purge dpkg 包，末尾复原）"
DPKG_HAD=0
if dpkg -s pinyin-ime >/dev/null 2>&1 || dpkg -s pinyin-ime-cli >/dev/null 2>&1; then
    DPKG_HAD=1
    dpkg --purge pinyin-ime-cli pinyin-ime >/dev/null 2>&1 || true
fi
rm -f /usr/bin/pinyin_ime_cli

restore_dpkg() {
    [ "$DPKG_HAD" -eq 1 ] || return 0
    local main cli pkgs=() d
    # v0.9.613：此前只在 dist/ 找 deb。但 deb 通道的产物是 dpkg-buildpackage 生成在
    # /tmp/debbuild 的（dist/ 只放 tar/rpm），于是「复原」一直静默失败、末尾断言假红。
    # 现在按常见产物位置逐个找，也允许用 MAIN_DEB/CLI_DEB 显式指定。
    if [ -n "${MAIN_DEB:-}" ] && [ -f "$MAIN_DEB" ]; then
        main="$MAIN_DEB"
    else
        main=""
        for d in dist /tmp/debbuild /tmp/deb-out; do
            main="$(ls "$d"/pinyin-ime_"$VERSION"*_amd64.deb 2>/dev/null | head -1)"
            [ -n "$main" ] && break
        done
    fi
    if [ -n "${CLI_DEB:-}" ] && [ -f "$CLI_DEB" ]; then
        cli="$CLI_DEB"
    else
        cli=""
        for d in dist /tmp/debbuild /tmp/deb-out; do
            cli="$(ls "$d"/pinyin-ime-cli_"$VERSION"*_amd64.deb 2>/dev/null | head -1)"
            [ -n "$cli" ] && break
        done
    fi
    # 主包必须恢复；cli 包是可选通道（0.9.574 起 deb 分支默认不再打 cli 包），有就一起装上。
    [ -n "$main" ] && pkgs+=("$main")
    [ -n "$cli" ] && pkgs+=("$cli")
    if [ "${#pkgs[@]}" -gt 0 ]; then
        dpkg -i --auto-deconfigure --force-confold "${pkgs[@]}" >/dev/null 2>&1 && return 0
    fi
    echo "  ..   警告：末尾未能复原 dpkg 包（main='${main:-无}' cli='${cli:-无}'）—— 先跑 packaging/deb_build_smoke.sh 或设 MAIN_DEB=<deb 路径>" >&2
    return 0
}
trap restore_dpkg EXIT

# ---------- 1. 装老包（真装到 /usr） ----------
log "装老包 $OLD_VER 到 /usr（0.9.243 时代的 install.sh 只支持真装）"
if run_pkg_script "$WORK/old" install.sh "$WORK/old_install.log" "老包安装"; then
    ok "老包安装成功"
else
    bad "老包安装失败（$WORK/old_install.log）"; tail -5 "$WORK/old_install.log"
fi
GOT="$(/usr/bin/pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')"
[ "$GOT" = "$OLD_VER" ] && ok "老包 CLI 自报 $GOT" || bad "老包 CLI 自报 '$GOT' != $OLD_VER"

# 合成遗留文件（见上）：让「升级清掉老版独有文件」这条断言真的有东西可清
if [ "$OLD_ONLY_N" -eq 0 ]; then
    printf 'synthetic legacy file from %s\n' "$OLD_VER" > "$SYNTH_LEGACY" 2>/dev/null || true
    if [ -f "$SYNTH_LEGACY" ]; then
        grep -qx "$SYNTH_LEGACY" /usr/share/doc/pinyin-ime/installed-files.txt 2>/dev/null \
            || printf '%s\n' "$SYNTH_LEGACY" >> /usr/share/doc/pinyin-ime/installed-files.txt
        printf '%s\n' "$SYNTH_LEGACY" > "$WORK/old_only.list"
        OLD_ONLY_N=1
        ok "老包文件集是新版子集，已合成 1 个遗留文件（$SYNTH_LEGACY）用于验证清理"
    else
        bad "合成遗留文件失败（$SYNTH_LEGACY），清理断言将无内容"
    fi
fi

if [ "$OLD_ONLY_N" -gt 0 ]; then
    present=0
    while read -r f; do [ -e "$f" ] && present=$((present+1)); done < "$WORK/old_only.list"
    if [ "$present" -gt 0 ]; then
        ok "「老有今无」文件确实在位 $present/$OLD_ONLY_N（前提成立，否则后面的清理断言是空转）"
    else
        bad "「老有今无」文件一个都不在位——老包没真装上，后续断言无意义"
    fi
fi

# ---------- 2. 新包覆盖装 ----------
log "装新包 $VERSION（覆盖老包）"
if run_pkg_script "$WORK/new" install.sh "$WORK/new_install.log" "新包覆盖安装"; then
    ok "新包覆盖安装成功"
else
    bad "新包覆盖安装失败（$WORK/new_install.log）"; tail -5 "$WORK/new_install.log"
fi
GOT="$(/usr/bin/pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')"
[ "$GOT" = "$VERSION" ] && ok "覆盖后 CLI 已是 $GOT" || bad "覆盖后 CLI '$GOT' != $VERSION"

# 老有今无的文件必须被清掉（白名单：libime 共享数据、/etc 用户可改配置）
left=0
while read -r f; do
    case "$f" in
        /usr/share/libime/*|/etc/*) continue ;;
    esac
    [ -e "$f" ] && { left=$((left+1)); printf '  ..   残留 %s\n' "$f"; }
done < "$WORK/old_only.list"
if [ "$OLD_ONLY_N" -gt 0 ]; then
    [ "$left" -eq 0 ] && ok "升级后「老有今无」文件已清掉（$OLD_ONLY_N 个，白名单外 0 残留）" \
        || bad "升级后仍有 $left 个老版独有文件残留"
fi
# 共享数据不能被误删（0.9.197 的既定行为）
LM_OK=1
for f in /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict; do
    [ -e "$f" ] || LM_OK=0
done
[ "$LM_OK" -eq 1 ] && ok "libime 共享数据未被误删" || bad "libime 共享数据被删了（升级不该动它）"

# 新版必需文件在位
miss=0
while read -r f; do [ -e "$f" ] || { miss=$((miss+1)); printf '  ..   缺 %s\n' "$f"; }; done < "$WORK/new.list"
[ "$miss" -eq 0 ] && ok "新版 $NEW_N 个文件全部在位" || bad "新版有 $miss 个文件缺失"

# ---------- 3. 卸载（按升级后的新清单） ----------
log "卸载（uninstall.sh，按升级后的清单）"
if run_pkg_script "$WORK/new" uninstall.sh "$WORK/uninstall.log" "新版卸载"; then
    ok "uninstall.sh 成功"
else
    bad "uninstall.sh 失败（$WORK/uninstall.log）"; tail -5 "$WORK/uninstall.log"
fi
left=0
while read -r f; do
    case "$f" in
        /usr/share/libime/*) continue ;;
    esac
    [ -e "$f" ] && { left=$((left+1)); printf '  ..   残留 %s\n' "$f"; }
done < "$WORK/new.list"
[ "$left" -eq 0 ] && ok "卸载后包内文件零残留（$NEW_N 条清单逐项核对）" || bad "卸载后残留 $left 个文件"
[ -f /usr/share/doc/pinyin-ime/installed-files.txt ] && bad "安装清单未删除" || ok "安装清单已删除"

# v0.9.637：目录残留，且这次是在真 `/` 上。
# tar_smoke 只在 DESTDIR 前缀里查目录，那里没有 dpkg/rpm 数据库，
# 「目录被系统包占用就不许删」这条判断只有真 root 才走到。
dir_left=0
for rel in /usr/share/pinyin-ime/scripts /usr/share/pinyin-ime \
           /usr/share/fonts/truetype/pinyin-ime /usr/share/doc/pinyin-ime; do
    if [ -d "$rel" ]; then dir_left=$((dir_left+1)); printf '  ..   留着目录 %s\n' "$rel"; fi
done
[ "$dir_left" -eq 0 ] && ok "真 root 上卸载后目录零残留" || bad "真 root 上留下 $dir_left 个空目录"

# ---------- 4. 复原 ----------
log "复原 dpkg 包"
restore_dpkg
trap - EXIT
if [ "$DPKG_HAD" -eq 1 ]; then
    # v0.9.596：deb 主包自 0.9.574 起不再带 /usr/bin/pinyin_ime_cli（拆成可选 cli 包），
    # 原先拿 CLI --version 判断「复原成功」，在这条通道永远是空字符串 → 假 FAIL。
    # 改为看 dpkg 数据库状态；CLI 恰好在就顺带报版本。
    if dpkg -s pinyin-ime >/dev/null 2>&1; then
        GOT="$(/usr/bin/pinyin_ime_cli --version 2>/dev/null | awk '{print $2}')"
        ok "dpkg 包已复原（pinyin-ime 状态 ok${GOT:+，CLI $GOT}）"
    else
        bad "dpkg 包复原失败（pinyin-ime 未回到已安装状态）"
    fi
fi

printf '\n[LONGSPAN] 汇总：ok=%d fail=%d\n' "$ok_n" "$fail_n"
if [ "$fail_n" -eq 0 ]; then echo "LONGSPAN | OK（$OLD_VER → $VERSION）"; exit 0; fi
echo "LONGSPAN | FAIL"; exit 1
