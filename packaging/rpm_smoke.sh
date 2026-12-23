#!/usr/bin/env bash
# rpm_smoke.sh — RPM 产物清单核对 + 跨版本升级真验（v0.9.576）
#
# 背景：deb 侧已有三条冒烟（构建 / 升级 / 跨通道），rpm 侧此前只有
# build_packages.sh 里的内联 md5 校验，从不真装、从不验升级路径。
# RPM 与 DEB 的升级语义不同（rpm -U 自带「先装新再删旧」，没有 Debian 的
# deconfigure 过程），所以 deb 的结论不能直接套用，必须单独跑一遍。
#
# 用法（必须在装有 rpm/rpmbuild 的环境里跑；本机在 chroot 内）：
#   bash packaging/rpm_smoke.sh                 # 构建 + 真装 + 升级
#   bash packaging/rpm_smoke.sh --skip-build    # 复用 dist/ 里已有产物
#   OLD_RPM=/path/old.rpm bash packaging/rpm_smoke.sh   # 指定旧版本包
#
# 退出码：0 全通过；非 0 有断言失败。
set -uo pipefail
# v0.9.621：本脚本原先那批固定名 /tmp 日志改成本次运行私有目录。/tmp 带 sticky 位，且本机 root 缺
# CAP_DAC_OVERRIDE——sudo 跑过门禁后普通用户写不进（反向亦然），重定向失败会被记成断言失败，
# 还会 tail 出上一轮旧日志（0.9.619 就因此出现过假的性能回归）。
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/rpm-smoke.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

VERSION="$(tr -d '[:space:]' < VERSION)"
ARCH_RPM="${ARCH_RPM:-x86_64}"
ROOT="${RPM_SMOKE_ROOT:-$_TMPD/rpm-root}"
DO_BUILD=1
[ "${1:-}" = "--skip-build" ] && DO_BUILD=0

# 打包用的 addon 产物：优先「当前源码刚编出来的」（addon_build_test.sh 的输出），
# 再回落 chroot 里已装的那份。回落时必须校验版本，否则会把旧版本的 so/conf
# 打进新版本的包（validate_addon_conf 会拦，但报错看不出是「没重编 addon」）。
pick_addon() {
    local what="$1" built
    if [ -n "${ADDON_BUILD_DIR:-}" ]; then
        built="${ADDON_BUILD_DIR}/$([ "$what" = so ] && echo libpinyinime.so || echo pinyinime.conf)"
    else
        built="/tmp/addon_build_ci/$([ "$what" = so ] && echo libpinyinime.so || echo pinyinime.conf)"
    fi
    if [ -s "$built" ]; then
        printf '%s\n' "$built"
    elif [ "$what" = so ]; then
        printf '%s\n' /usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so
    else
        printf '%s\n' /usr/share/fcitx5/addon/pinyinime.conf
    fi
}

ok_n=0
fail_n=0
ok()   { ok_n=$((ok_n + 1));   printf '  ok   %s\n' "$1"; }
bad()  { fail_n=$((fail_n + 1)); printf '  FAIL %s\n' "$1"; }
log()  { printf '\n[RPM SMOKE] %s\n' "$1"; }

# ---------- 0. 环境 ----------
log "环境检查"
command -v rpm >/dev/null || { echo "!! 找不到 rpm，请在装有 rpm 的环境（chroot）里跑"; exit 2; }
if [ "$DO_BUILD" = 1 ]; then
    command -v rpmbuild >/dev/null || { echo "!! 找不到 rpmbuild，请先装 rpm 包或 --skip-build"; exit 2; }
fi
echo "  version=$VERSION arch=$ARCH_RPM repo=$REPO_DIR"

# 产物名：pinyin-ime-<ver>-1.<arch>.rpm
# v0.9.626：允许直接指定被测包（发布页复验要把「下载下来的那个 rpm」装一遍，而不是 dist 里的）
NEW_RPM="${NEW_RPM:-$REPO_DIR/dist/pinyin-ime-${VERSION}-1.${ARCH_RPM}.rpm}"

# ---------- 1. 构建 ----------
if [ "$DO_BUILD" = 1 ]; then
    # v0.9.644：三条通道必须同源。本脚本默认会「重建 rpm」，若照旧用裸 ADDON_SO/CLI，
    # 就会把 build_channels.sh 刚打好的统一产物**覆盖回**裸编译版——实测就是这里把
    # dist 里 0.9.644 的 rpm 换成了 0.9.643 那套 1468296B 的 so，导致下游 channel_consistency 红。
    # 所以：只要同版本 deb 在，就让它当载荷源；没有才退回裸编译（并明确说出来）。
    PFD=""
    _deb_dir="${DEB_DIR:-/tmp/debbuild}"
    _d1="$_deb_dir/pinyin-ime_${VERSION}-1_amd64.deb"
    _d2="$_deb_dir/pinyin-ime-cli_${VERSION}-1_amd64.deb"
    if [ -f "$_d1" ] && [ -f "$_d2" ]; then
        PFD="$_d1 $_d2"
        log "载荷源：deb（$VERSION）——rpm 复用 deb 的二进制，保证三通道同源"
    else
        log "未找到 $VERSION 的 deb，rpm 将用裸编译产物（与 deb 通道可能不同源）"
    fi
    log "构建 RPM（scripts/build_packages.sh rpm）"
    PAYLOAD_FROM_DEB="$PFD" \
    ADDON_SO="${ADDON_SO:-$(pick_addon so)}" \
    ADDON_CONF="${ADDON_CONF:-$(pick_addon conf)}" \
    CLI="${CLI:-$REPO_DIR/cpp/build/pinyin_ime_cli}" \
    ARCH_RPM="$ARCH_RPM" \
    bash scripts/build_packages.sh rpm || { echo "!! 构建失败"; exit 1; }
fi

# 构建前先确认 addon 产物是当前源码编的（否则包里的 so/conf 会是旧版本）
log "addon 产物版本核对"
_conf="$(pick_addon conf)"
if grep -qx "Version=${VERSION}" "$_conf" 2>/dev/null; then
    ok "addon conf 来自当前源码（$_conf，Version=$VERSION）"
else
    bad "addon conf 版本不是 $VERSION（$_conf）——先在 chroot 内跑 scripts/addon_build_test.sh 重编 addon"
    echo "     提示：改 VERSION 后增量 cmake 不会自动重跑 configure（v0.9.576 已让 VERSION 成为 configure 依赖）"
fi

[ -f "$NEW_RPM" ] && ok "产物存在 $(basename "$NEW_RPM")" || { bad "缺产物 $NEW_RPM"; exit 1; }

# ---------- 2. 清单核对 ----------
log "清单核对（rpm -qlp）"
LIST="$(rpm -qlp "$NEW_RPM" 2>/dev/null)"
[ -n "$LIST" ] && ok "rpm -qlp 可读" || bad "rpm -qlp 读不出清单"

# 与 packaging/pinyin-ime.spec 的 %files 保持一致
REQUIRED_FILES=(
    /usr/bin/pinyin_ime_cli
    # v0.9.636：包名当命令（指向 pinyin_ime_cli 的符号链接）
    /usr/bin/pinyin-ime
    /usr/lib64/fcitx5/libpinyinime.so
    /usr/share/fcitx5/addon/pinyinime.conf
    /usr/share/fcitx5/conf/pinyinime.conf
    /usr/share/fcitx5/inputmethod/pinyinime.inputmethod
    /usr/share/pinyin-ime/char_trigram.bin
    /usr/share/pinyin-ime/lexicon.txt
    /usr/share/pinyin-ime/scripts/user_dict.py
    /usr/share/pinyin-ime/scripts/user_dict_import.py
    /usr/share/pinyin-ime/scripts/benchmark.py
    /usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc
    /usr/share/doc/pinyin-ime/README.md
    /usr/share/doc/pinyin-ime/copyright
    /usr/share/doc/pinyin-ime/LICENSE
    /usr/share/doc/pinyin-ime/LICENSE-wqy-microhei.txt
    /usr/share/doc/pinyin-ime/COPYRIGHT-wqy-microhei.txt
    /etc/xdg/fcitx5/conf/classicui.conf
    /usr/share/pinyin-ime/classicui.conf
)
for f in "${REQUIRED_FILES[@]}"; do
    if printf '%s\n' "$LIST" | grep -qx "$f"; then ok "含 $f"; else bad "缺 $f"; fi
done

# 不应出现的开发期产物（与 deb 主包白名单同一思路）
for f in quick_input_test libime_bench cloud_pinyin_test pinyin_corrector_test; do
    if printf '%s\n' "$LIST" | grep -q "/usr/bin/$f"; then bad "混入开发期二进制 $f"; else ok "不含 $f"; fi
done

# %post 必须刷新 fontconfig 缓存（与 deb postinst 对齐）
SCRIPTS="$(rpm -qp --scripts "$NEW_RPM" 2>/dev/null)"
if printf '%s' "$SCRIPTS" | grep -q "fc-cache"; then
    ok "%post/%postun 含 fc-cache（字体装完立即生效）"
else
    bad "%post 缺 fc-cache（随包字体可能被 fontconfig 静默回退）"
fi

# 包元数据版本
PKG_VER="$(rpm -qp --qf '%{VERSION}-%{RELEASE}\n' "$NEW_RPM" 2>/dev/null)"
[ "$PKG_VER" = "${VERSION}-1" ] && ok "包元数据版本 $PKG_VER" || bad "包元数据版本 $PKG_VER != ${VERSION}-1"

# addon conf 里的 Version 必须与 VERSION 一致
CONF_VER="$(rpm2cpio "$NEW_RPM" 2>/dev/null | cpio -i --to-stdout './usr/share/fcitx5/addon/pinyinime.conf' 2>/dev/null \
            | grep -m1 '^Version=' | cut -d= -f2- | tr -d '[:space:]')"
[ "$CONF_VER" = "$VERSION" ] && ok "addon conf 版本 $CONF_VER" || bad "addon conf 版本 '$CONF_VER' != $VERSION"

# ---------- 3. 找旧包（升级起点） ----------
log "选择升级起点（旧版本包）"
OLD_RPM="${OLD_RPM:-}"
if [ -z "$OLD_RPM" ]; then
    OLD_RPM="$(ls -1 "$REPO_DIR"/dist/pinyin-ime-*.rpm 2>/dev/null \
        | grep -v -- "-${VERSION}-1\." | sort | tail -1)"
fi
if [ -n "$OLD_RPM" ] && [ -f "$OLD_RPM" ]; then
    OLD_VER="$(rpm -qp --qf '%{VERSION}' "$OLD_RPM" 2>/dev/null)"
    ok "旧包 $(basename "$OLD_RPM")（$OLD_VER）"
else
    OLD_RPM=""
    OLD_VER=""
    echo "  SKIP 没有可用的旧版本包（dist/ 里只有当前版本），本次只验证首装"
fi

# ---------- 4. 隔离 root 真装 ----------
# 用 --root 装到临时目录：既不污染 chroot 的 /usr，也能验证符号链接/权限。
# 必须加 --noscripts：隔离 root 里没有 /bin/sh，%post/%postun 必然
#   `failed to exec scriptlet interpreter ... exit status 127`
# 刷出来的红字会被误当成打包故障。脚本内容本身由「%post 含 fc-cache」那条静态断言覆盖。
# --nodeps：隔离 root 里没有 fcitx5/libime 依赖，依赖断言交给 spec 的 Requires。
log "隔离 root 首装（rpm --root $ROOT）"
rm -rf "$ROOT"
mkdir -p "$ROOT"
rpm --root "$ROOT" --initdb || { echo "!! rpm --initdb 失败"; exit 1; }

if [ -n "$OLD_RPM" ]; then
    if rpm -ivh --nodeps --noscripts --root "$ROOT" "$OLD_RPM" >$_TMPD/old.log 2>&1; then
        ok "旧包 $OLD_VER 首装成功"
    else
        bad "旧包 $OLD_VER 首装失败（$_TMPD/old.log）"
    fi
    # 注意：rpm -q 默认输出带 .x86_64 后缀，版本比较必须用 --qf，否则永远不等
    GOT="$(rpm -q --root "$ROOT" --qf '%{VERSION}-%{RELEASE}' pinyin-ime 2>/dev/null)"
    [ "$GOT" = "$OLD_VER-1" ] && ok "rpmdb 版本 $GOT" || bad "rpmdb 版本 '$GOT' != $OLD_VER-1"

    log "升级到 $VERSION（rpm -Uvh）"
    if rpm -Uvh --nodeps --noscripts --root "$ROOT" "$NEW_RPM" >$_TMPD/upgrade.log 2>&1; then
        ok "rpm -Uvh 升级成功"
    else
        bad "rpm -Uvh 升级失败（$_TMPD/upgrade.log）"
        tail -5 $_TMPD/upgrade.log
    fi
else
    log "首装当前版本"
    if rpm -ivh --nodeps --noscripts --root "$ROOT" "$NEW_RPM" >$_TMPD/new.log 2>&1; then
        ok "首装成功"
    else
        bad "首装失败（$_TMPD/new.log）"
    fi
fi

GOT="$(rpm -q --root "$ROOT" --qf '%{VERSION}-%{RELEASE}' pinyin-ime 2>/dev/null)"
[ "$GOT" = "${VERSION}-1" ] && ok "升级后 rpmdb 版本 $GOT" || bad "升级后 rpmdb 版本 '$GOT' != ${VERSION}-1"

# 旧版本记录不能残留（-U 应已清掉）
if [ -n "${OLD_VER:-}" ]; then
    if rpm -qa --root "$ROOT" 2>/dev/null | grep -q "pinyin-ime-${OLD_VER}-"; then
        bad "旧版本 ${OLD_VER} 的 rpmdb 记录残留"
    else
        ok "旧版本 ${OLD_VER} 的 rpmdb 记录已清除"
    fi
fi

# ---------- 5. 落地文件核对 ----------
log "落地文件核对"
for f in "${REQUIRED_FILES[@]}"; do
    if [ -e "$ROOT$f" ]; then ok "落地 $f"; else bad "缺文件 $f"; fi
done
# 关键文件非空（防止 0 字节占位）
# v0.9.636：/usr/bin/pinyin-ime 必须是**符号链接**（不是拷贝），否则升级后两份二进制会各老各的。
if [ -L "$ROOT/usr/bin/pinyin-ime" ]; then
    ok "usr/bin/pinyin-ime 是符号链接 -> $(readlink "$ROOT/usr/bin/pinyin-ime")"
else
    bad "usr/bin/pinyin-ime 不是符号链接（包名当命令那条路会随升级变旧二进制）"
fi
for f in /usr/bin/pinyin_ime_cli /usr/lib64/fcitx5/libpinyinime.so /usr/share/pinyin-ime/char_trigram.bin; do
    if [ -s "$ROOT$f" ]; then ok "非空 $f（$(stat -c%s "$ROOT$f") 字节）"; else bad "空文件 $f"; fi
done
# 升级后 addon conf 必须是新版本
GOTV="$(grep -m1 '^Version=' "$ROOT/usr/share/fcitx5/addon/pinyinime.conf" 2>/dev/null | cut -d= -f2)"
[ "$GOTV" = "$VERSION" ] && ok "落地 addon conf 版本 $GOTV" || bad "落地 addon conf 版本 '$GOTV' != $VERSION"

# ---------- 5a. 装出来的 CLI 出字核对（v0.9.594） ----------
# 与 tar 通道同一套 helper：上面的落地核对只看「文件在不在」，打进一个错的二进制照样全绿。
# 注意：rpm 包不自带 lm/dict（Requires libime-data），所以数据取 chroot 里的 /usr/share/libime；
# 隔离 root 只影响文件位置，二进制运行时用的仍是 chroot 的 /lib，可直接执行。
log "装出来的 CLI 出字核对（10 例）"
source "$REPO_DIR/packaging/lib/cli_top1_check.sh"
# v0.9.599：分组取例（长句 / 撇号多音 / 短码），见 packaging/lib/cli_top1_check.sh 头注
if CLI_TOP1_GROUPS=1 cli_top1_check "$ROOT/usr/bin/pinyin_ime_cli" \
        /usr/share/libime/zh_CN.lm /usr/share/libime/sc.dict \
        10 "$REPO_DIR/bench/snapshots/cli_expected.tsv"; then
    ok "rpm 装出来的 CLI 出字正确（${CLI_TOP1_GOOD}/${CLI_TOP1_N} 例 top1 一致）"
elif [ "$CLI_TOP1_N" -eq 0 ]; then
    bad "rpm 出字核对没跑起来（缺 CLI 或期望文件）"
else
    bad "rpm 装出来的 CLI 出字不符（${CLI_TOP1_GOOD}/${CLI_TOP1_N}）—— 包里那个二进制可能是错的"
fi

# ---------- 5b. conffile 语义（%config(noreplace)） ----------
log "conffile 语义（%config noreplace）"
FFLAGS="$(rpm -qp --qf '[%{FILENAMES} %{FILEFLAGS:fflags}\n]' "$NEW_RPM" 2>/dev/null \
          | awk '$1=="/etc/xdg/fcitx5/conf/classicui.conf"{print $2}')"
case "$FFLAGS" in
    *c*) ok "classicui.conf 带 config 标记（fflags=$FFLAGS）" ;;
    *)   bad "classicui.conf 不是 config 文件（fflags='${FFLAGS:-空}'）——升级会覆盖用户修改" ;;
esac
case "$FFLAGS" in
    *n*) ok "classicui.conf 带 noreplace 标记（已被用户改过也不覆盖）" ;;
    *)   bad "classicui.conf 缺 noreplace 标记（fflags=$FFLAGS）：升级会把用户改的字体覆盖掉" ;;
esac
# 真跑一遍：改过 conffile 再重装同包，用户改动必须留着
CONF_FILE="$ROOT/etc/xdg/fcitx5/conf/classicui.conf"
if [ -f "$CONF_FILE" ]; then
    printf '# smoke-user-edit\n' >> "$CONF_FILE"
    if rpm -Uvh --nodeps --noscripts --replacepkgs --root "$ROOT" "$NEW_RPM" >$_TMPD/conf.log 2>&1; then
        if grep -q '# smoke-user-edit' "$CONF_FILE" 2>/dev/null; then
            ok "重装后用户对 conffile 的修改仍在（noreplace 生效）"
        else
            bad "重装后用户修改被覆盖（noreplace 未生效）"
        fi
    else
        bad "带 --replacepkgs 的重装失败（$_TMPD/conf.log）"
        tail -3 $_TMPD/conf.log
    fi
else
    bad "隔离 root 里没有 $CONF_FILE（上面的落地核对应已报过）"
fi

# ---------- 5c. 跨版本升级时用户 conffile 必须留下（v0.9.612） ----------
# 5b 只测了「同版本 --replacepkgs」，而真实用户走的是「旧版 → 新版 rpm -U」。
# rpm 的 %config(noreplace) 在跨版本升级时的行为与重装不完全一样（会生成 .rpmnew），
# 需要单独钉住：用户改过的内容必须在原位、不能被换掉。
if [ -n "${OLD_RPM:-}" ]; then
    log "跨版本升级时用户 conffile 保留（$OLD_VER → $VERSION）"
    UROOT="$ROOT-upconf"
    rm -rf "$UROOT"; mkdir -p "$UROOT"
    rpm --root "$UROOT" --initdb >/dev/null 2>&1
    UCONF="$UROOT/etc/xdg/fcitx5/conf/classicui.conf"
    if rpm -ivh --nodeps --noscripts --root "$UROOT" "$OLD_RPM" >$_TMPD/upc_old.log 2>&1; then
        ok "旧包 $OLD_VER 装入隔离 root"
        if [ -f "$UCONF" ]; then
            printf 'Font="User Own Font 14"\n' >> "$UCONF"
            if rpm -Uvh --nodeps --noscripts --root "$UROOT" "$NEW_RPM" >$_TMPD/upc_new.log 2>&1; then
                ok "跨版本升级成功"
            else
                bad "跨版本升级失败（$_TMPD/upc_new.log）"; tail -3 $_TMPD/upc_new.log
            fi
            if grep -q 'User Own Font 14' "$UCONF" 2>/dev/null; then
                ok "升级后用户改过的 classicui.conf 仍在原位（noreplace 跨版本生效）"
            else
                bad "升级把用户改过的 classicui.conf 换掉了"
            fi
            if ls "$UCONF".rpm* >/dev/null 2>&1; then
                bad "升级产生了 .rpmnew/.rpmsave 旁支（用户会看到两份配置，得手工合并）"
            else
                ok "升级未产生 .rpmnew/.rpmsave 旁支"
            fi
        else
            # v0.9.632：0.9.610 起 classicui.conf 不再由包投放（改成模板 + postinst 按需创建），
            # 所以「旧包落地里有 /etc/.../classicui.conf」只对 < 0.9.610 的旧包成立。
            # 对更新的旧包，这里自己造一个「用户已有配置」（等价于 postinst 建过 + 用户改过），
            # 再验跨版本升级不会把它换掉——语义与上面那条完全一致，只是文件来源不同。
            case "$OLD_VER" in
                0.9.[0-9]|0.9.[1-5][0-9]|0.9.60[0-9])
                    bad "旧包落地里没有 $UCONF（< 0.9.610 的旧包应当自带全局配置）"
                    ;;
                *)
                    mkdir -p "$(dirname "$UCONF")"
                    printf 'Font="User Own Font 14"\n' > "$UCONF"
                    if rpm -Uvh --nodeps --noscripts --root "$UROOT" "$NEW_RPM" >$_TMPD/upc_new.log 2>&1; then
                        ok "旧包 $OLD_VER 不带全局配置（0.9.610+ 布局），自造用户配置后跨版本升级成功"
                    else
                        bad "跨版本升级失败（$_TMPD/upc_new.log）"; tail -3 $_TMPD/upc_new.log
                    fi
                    if grep -q 'User Own Font 14' "$UCONF" 2>/dev/null; then
                        ok "升级后用户配置仍在原位（0.9.610+ 布局）"
                    else
                        bad "升级把用户配置换掉了（0.9.610+ 布局）"
                    fi
                    ;;
            esac
        fi
    else
        bad "旧包 $OLD_VER 装不进隔离 root（$_TMPD/upc_old.log）"
    fi
else
    echo "  SKIP 跨版本升级 conffile 保留（dist/ 里没有旧版本 rpm）"
fi

# ---------- 6. 幂等性 ----------
log "同版本重装（应被 rpm 拒绝）"
if rpm -ivh --nodeps --noscripts --root "$ROOT" "$NEW_RPM" >$_TMPD/dup.log 2>&1; then
    bad "同版本重装竟成功（rpm 应拒绝 already installed）"
else
    if grep -qi 'already installed' $_TMPD/dup.log; then
        ok "同版本重装被拒绝（already installed）"
    else
        bad "同版本重装失败但原因不是 already installed"
        tail -3 $_TMPD/dup.log
    fi
fi

# ---------- 7. 卸载残留（rpm -e） ----------
# 装 → 改 conffile → 卸 → 逐项核对包内路径。用独立 root，别把上面的验证现场拆了。
log "卸载（rpm -e）残留"
EROOT="$ROOT-erase"
rm -rf "$EROOT"; mkdir -p "$EROOT"
rpm --root "$EROOT" --initdb >/dev/null 2>&1
ECONF="$EROOT/etc/xdg/fcitx5/conf/classicui.conf"
if rpm -ivh --nodeps --noscripts --root "$EROOT" "$NEW_RPM" >$_TMPD/erase_inst.log 2>&1; then
    # 模拟用户改过 conffile：noreplace 语义下卸载会保留成 .rpmsave
    [ -f "$ECONF" ] && printf '# user-edit\n' >> "$ECONF"
    rpm -ql --root "$EROOT" pinyin-ime >$_TMPD/ql.txt 2>/dev/null
    if rpm -e --noscripts --root "$EROOT" pinyin-ime >$_TMPD/erase.log 2>&1; then
        ok "rpm -e 成功"
    else
        bad "rpm -e 失败（$_TMPD/erase.log）"; tail -3 $_TMPD/erase.log
    fi
    if rpm -q --root "$EROOT" pinyin-ime >/dev/null 2>&1; then
        bad "卸载后 rpmdb 里仍有 pinyin-ime 记录"
    else
        ok "卸载后 rpmdb 无记录"
    fi
    # 逐项核对包内文件：除 conffile 外全应消失（目录残留是正常，只查文件）
    LEFT=0; LEFT_LIST=""
    while read -r f; do
        [ -z "$f" ] && continue
        case "$f" in
            /etc/xdg/fcitx5/conf/classicui.conf) continue ;;  # conffile 单独判
        esac
        if [ -f "$EROOT$f" ]; then LEFT=$((LEFT+1)); LEFT_LIST="$LEFT_LIST $f"; fi
    done <$_TMPD/ql.txt
    NCHECK=$(grep -c . $_TMPD/ql.txt 2>/dev/null || echo 0)
    if [ "$LEFT" -eq 0 ]; then
        ok "卸载后包内文件零残留（$NCHECK 个路径逐项核对，conffile 另判）"
    else
        bad "卸载后残留 $LEFT 个文件:$LEFT_LIST"
    fi
    # conffile：被改过 → rpm 应改名 .rpmsave 保留用户版；已删除也算合规（不同 rpm 版本行为不同）
    if [ -e "$ECONF.rpmsave" ]; then
        if grep -q '# user-edit' "$ECONF.rpmsave" 2>/dev/null; then
            ok "被改过的 conffile 留成 .rpmsave 且内容为用户版"
        else
            bad ".rpmsave 里不是用户修改后的内容（用户改动被丢了）"
        fi
        [ -e "$ECONF" ] && bad "卸载后原路径 conffile 仍在（应只剩 .rpmsave）"
    elif [ -e "$ECONF" ]; then
        bad "卸载后被改过的 conffile 原路径仍在且无 .rpmsave"
    else
        ok "被改过的 conffile 已随卸载删除（未留 .rpmsave，合规）"
    fi
else
    bad "卸载测试用的隔离 root 装包失败（$_TMPD/erase_inst.log）"
    tail -3 $_TMPD/erase_inst.log
fi
rm -rf "$EROOT"

# ---------- 8. 完整性校验 rpm -V（v0.9.613） ----------
# 现在「包有没有装坏」只靠「卸载后逐项查残留」，这查不出「文件在但内容坏了」
# （二进制被截断、conf 被写坏）。rpm -V 本可以做，但隔离 root 里没有依赖，
# 直接跑会因 Unsatisfied dependencies 返回 51、把文件校验结果淹没。
# 实测：加 `--nodeps` 后 rc=0 表示全部文件与 rpmdb 记录一致，rc=1 且逐行列出被改的文件。
log "完整性校验（rpm -V --nodeps）"
VROOT="$ROOT-verify"
rm -rf "$VROOT"; mkdir -p "$VROOT"
rpm --root "$VROOT" --initdb >/dev/null 2>&1
if rpm -ivh --nodeps --noscripts --root "$VROOT" "$NEW_RPM" >$_TMPD/verify_inst.log 2>&1; then
    VOUT="$(rpm -V --nodeps --root "$VROOT" pinyin-ime 2>&1)"; VRC=$?
    if [ "$VRC" -eq 0 ] && [ -z "$VOUT" ]; then
        ok "新装后 rpm -V 全干净（rc=0，无输出）"
    else
        bad "新装后 rpm -V 有差异（rc=$VRC）：$(printf '%s' "$VOUT" | head -5 | tr '\n' ' ')"
    fi
    # 负对照：改坏一个文件必须被抓到，否则「干净」毫无意义
    VTAMPER="$VROOT/usr/share/fcitx5/addon/pinyinime.conf"
    if [ -f "$VTAMPER" ]; then
        printf '# smoke-tamper\n' >> "$VTAMPER"
        VOUT2="$(rpm -V --nodeps --root "$VROOT" pinyin-ime 2>&1)"; VRC2=$?
        if [ "$VRC2" -ne 0 ] && printf '%s' "$VOUT2" | grep -q 'addon/pinyinime.conf'; then
            ok "负对照：改坏 addon conf 被 rpm -V 抓到"
        else
            bad "负对照失效：改坏文件后 rpm -V 仍报干净（rc=$VRC2）"
        fi
    else
        bad "隔离 root 里没有 $VTAMPER（上面的落地核对应已报过）"
    fi
else
    bad "rpm -V 用隔离 root 装包失败（$_TMPD/verify_inst.log）"
    tail -3 $_TMPD/verify_inst.log
fi
rm -rf "$VROOT"

# ---------- 汇总 ----------
log "汇总：ok=$ok_n fail=$fail_n"
if [ "$fail_n" -ne 0 ]; then

    echo "RPM SMOKE | FAIL"
    exit 1
fi
echo "RPM SMOKE | OK（$NEW_RPM）"
exit 0
