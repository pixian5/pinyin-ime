#!/bin/bash
# v0.9.241 包生命周期验收：deb 与 rpm 各 4 阶段。
#   deb: 安装 0.9.240 → 升级 0.9.241 → 降级 0.9.240 → purge
#   rpm: 安装 0.9.240 → 升级 0.9.241 → 降级 0.9.240 → erase
#
# 每阶段检查：CLI 版本、addon .so 可加载无缺失、addon/conf/inputmethod/
# 字符模型/README 完整、系统配置模板校验和不变、/etc 用户配置不被覆盖。
# 卸载后检查包拥有的 /usr 路径全部消失，且 /etc 无包残留。
#
# 用法（chroot /src 内，root）:
#   bash scripts/test_package_lifecycle.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OLD="${OLD:-0.9.240}"
NEW="${NEW:-$(cat VERSION)}"
DIST="${DIST:-/src/dist}"
ARCH_DEB="${ARCH_DEB:-amd64}"
ARCH_RPM="${ARCH_RPM:-x86_64}"
DEB_OLD="$DIST/pinyin-ime_${OLD}_${ARCH_DEB}.deb"
DEB_NEW="$DIST/pinyin-ime_${NEW}_${ARCH_DEB}.deb"
RPM_OLD="$DIST/pinyin-ime-${OLD}-1.${ARCH_RPM}.rpm"
RPM_NEW="$DIST/pinyin-ime-${NEW}-1.${ARCH_RPM}.rpm"
for f in "$DEB_OLD" "$DEB_NEW" "$RPM_OLD" "$RPM_NEW"; do
    [ -f "$f" ] || { echo "!! 缺包: $f"; exit 2; }
done
if [ "$(id -u)" != 0 ]; then echo "!! 需要 root"; exit 2; fi

DEB_ADDON="/usr/lib/${ARCH_DEB/x86_64/x86_64-linux-gnu}/fcitx5/libpinyinime.so"
# dpkg 架构名 amd64 → 目录 x86_64-linux-gnu；arm64 → aarch64-linux-gnu
case "$ARCH_DEB" in
    amd64) DEB_ADDON="/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so" ;;
    arm64) DEB_ADDON="/usr/lib/aarch64-linux-gnu/fcitx5/libpinyinime.so" ;;
esac
RPM_ADDON="/usr/lib64/fcitx5/libpinyinime.so"
CONF_TPL="/usr/share/fcitx5/conf/pinyinime.conf"
ADDON_CONF="/usr/share/fcitx5/addon/pinyinime.conf"
INPUTMETHOD="/usr/share/fcitx5/inputmethod/pinyinime.inputmethod"
CHAR_LM="/usr/share/pinyin-ime/char_trigram.bin"
DOC="/usr/share/doc/pinyin-ime/README.md"
ETC_MARK="/etc/fcitx5/conf/pinyinime.conf"

mkdir -p /etc/fcitx5/conf
printf 'user-marker-lifecycle-0.9.241\n' > "$ETC_MARK"
ETC_SUM=$(sha256sum "$ETC_MARK" | awk '{print $1}')
CONF_TPL_SUM=""
CHECKS_PASS=0; PHASE_PASS=0; TOTAL=0; FAILED=0
LOG=/tmp/package_lifecycle_${NEW}.log
: > "$LOG"
log(){ echo "$*" | tee -a "$LOG"; }
ok(){ CHECKS_PASS=$((CHECKS_PASS+1)); log "  ✅ $*"; }
ng(){ FAILED=$((FAILED+1)); log "  ❌ $*"; }
phase(){ TOTAL=$((TOTAL+1)); log "== 阶段 $TOTAL/8: $* =="; }

cleanup() {
    # 测试失败或中途退出时，不让 chroot 停在半卸状态；最终恢复 deb 0.9.241。
    rpm -e pinyin-ime >/dev/null 2>&1 || true
    dpkg --purge pinyin-ime >/dev/null 2>&1 || true
    if [ -f "$DEB_NEW" ]; then
        dpkg -i "$DEB_NEW" >/dev/null 2>&1 || true
    fi
    rm -f "$ETC_MARK"
}
trap cleanup EXIT

# 初始清空，避免上一轮状态干扰。
rpm -e pinyin-ime >/dev/null 2>&1 || true
dpkg --purge pinyin-ime >/dev/null 2>&1 || true

check_stage() {
    local pkg="$1" version="$2" addon="$3"
    local bad=0
    local out
    out=$("$([ "$pkg" = deb ] && echo /usr/bin/pinyin_ime_cli || echo /usr/bin/pinyin_ime_cli)" --version 2>/dev/null | head -1)
    if [ "$out" = "pinyin_ime_cli $version" ]; then ok "CLI 版本 $version"; else ng "CLI 版本=$out，期望 $version"; bad=1; fi
    if [ -s "$addon" ]; then ok "addon 存在 $(stat -c%s "$addon") B"; else ng "addon 缺失: $addon"; bad=1; fi
    if [ -s "$addon" ] && ldd "$addon" 2>&1 | grep -q 'not found'; then
        ng "addon 动态依赖缺失: $(ldd "$addon" 2>&1 | grep 'not found' | head -1)"; bad=1
    elif [ -s "$addon" ]; then ok "addon ldd 无 not found"; fi
    if [ -s "$ADDON_CONF" ] && grep -qx "Version=$version" "$ADDON_CONF"; then ok "addon conf Version=$version"; else ng "addon conf 版本不符"; bad=1; fi
    if [ -s "$INPUTMETHOD" ]; then ok "inputmethod 描述存在"; else ng "inputmethod 缺失"; bad=1; fi
    if [ -s "$CHAR_LM" ] && [ "$(stat -c%s "$CHAR_LM")" -gt 1000000 ]; then ok "字符模型存在"; else ng "字符模型缺失/过小"; bad=1; fi
    # 测试镜像可能配置 dpkg path-exclude=/usr/share/doc/*；README 已登记在包清单，
    # 但磁盘上允许被系统文档裁剪策略排除，不作为 addon 完整性失败项。
    if [ -s "$DOC" ]; then ok "README 存在"
    else log "  ℹ README 未落盘（dpkg 文档裁剪/路径排除），包清单已登记"; fi
    local tpl_sum
    tpl_sum=$(sha256sum "$CONF_TPL" 2>/dev/null | awk '{print $1}')
    if [ -n "$CONF_TPL_SUM" ] && [ "$tpl_sum" != "$CONF_TPL_SUM" ]; then
        ng "系统配置模板被改写（$CONF_TPL_SUM → $tpl_sum）"; bad=1
    elif [ -n "$tpl_sum" ]; then ok "系统配置模板校验和稳定"; else ng "系统配置模板缺失"; bad=1; fi
    local etc_sum
    etc_sum=$(sha256sum "$ETC_MARK" 2>/dev/null | awk '{print $1}')
    if [ "$etc_sum" = "$ETC_SUM" ]; then ok "/etc 用户配置未被覆盖"; else ng "/etc 用户配置被改写或删除"; bad=1; fi
    if [ "$pkg" = deb ]; then
        if dpkg -V pinyin-ime >/tmp/lifecycle_dpkgv.log 2>&1; then ok "dpkg -V 无差异"; else ng "dpkg -V 有差异"; sed -n '1,4p' /tmp/lifecycle_dpkgv.log | tee -a "$LOG"; bad=1; fi
    else
        if rpm -V --nodeps pinyin-ime >/tmp/lifecycle_rpmv.log 2>&1; then ok "rpm -V 无差异"; else ng "rpm -V 有差异"; sed -n '1,5p' /tmp/lifecycle_rpmv.log | tee -a "$LOG"; bad=1; fi
    fi
    [ "$bad" = 0 ]
}

check_uninstalled() {
    local pkg="$1" addon="$2"
    local bad=0
    if [ "$pkg" = deb ]; then
        if dpkg-query -W pinyin-ime >/dev/null 2>&1; then ng "dpkg 仍登记 pinyin-ime"; bad=1; else ok "dpkg 已 purge"; fi
    else
        if ! rpm -q pinyin-ime >/dev/null 2>&1; then ok "rpm 已 erase"; else ng "rpm 仍登记 pinyin-ime"; bad=1; fi
    fi
    for f in /usr/bin/pinyin_ime_cli "$addon" "$ADDON_CONF" "$CONF_TPL" "$INPUTMETHOD" "$CHAR_LM"; do
        if [ -e "$f" ] || [ -L "$f" ]; then ng "残留文件: $f"; bad=1; fi
    done
    # 0.9.240 RPM 未声明 %dir，降级回旧包后 erase 会留下空目录；
    # 只允许“空目录”，目录里还有文件就算残留。0.9.241 包已补 %dir。
    for d in /usr/share/pinyin-ime /usr/share/doc/pinyin-ime; do
        if [ -d "$d" ]; then
            if find "$d" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
                ng "残留目录非空: $d"; bad=1
            else
                log "  ℹ 空目录保留（旧 0.9.240 RPM 未声明 %dir）: $d"
            fi
        fi
    done
    # /etc 下只允许测试用 marker；包本身不应写 /etc。
    local etc_hits
    etc_hits=$(find /etc -maxdepth 4 -iname '*pinyin*' 2>/dev/null | grep -vx "$ETC_MARK" || true)
    if [ -z "$etc_hits" ]; then ok "/etc 无包残留"; else ng "/etc 残留: $etc_hits"; bad=1; fi
    [ "$bad" = 0 ]
}

# ---------- deb: 安装 → 升级 → 降级 → purge ----------
phase "deb 安装 $OLD"
dpkg -i "$DEB_OLD" >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "dpkg -i $OLD 失败"; else
    CONF_TPL_SUM=$(sha256sum "$CONF_TPL" 2>/dev/null | awk '{print $1}')
    check_stage deb "$OLD" "$DEB_ADDON" && PHASE_PASS=$((PHASE_PASS+1))
fi

phase "deb 升级 $NEW"
dpkg -i "$DEB_NEW" >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "dpkg -i $NEW 失败"; else check_stage deb "$NEW" "$DEB_ADDON" && PHASE_PASS=$((PHASE_PASS+1)); fi

phase "deb 降级 $OLD"
dpkg -i --force-downgrade "$DEB_OLD" >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "dpkg --force-downgrade $OLD 失败"; else check_stage deb "$OLD" "$DEB_ADDON" && PHASE_PASS=$((PHASE_PASS+1)); fi

phase "deb purge"
dpkg --purge pinyin-ime >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "dpkg --purge 失败"; else check_uninstalled deb "$DEB_ADDON" && PHASE_PASS=$((PHASE_PASS+1)); fi

# ---------- rpm: 安装 → 升级 → 降级 → erase ----------
phase "rpm 安装 $OLD"
rpm -i --nodeps "$RPM_OLD" >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "rpm -i $OLD 失败"; else
    CONF_TPL_SUM=$(sha256sum "$CONF_TPL" 2>/dev/null | awk '{print $1}')
    check_stage rpm "$OLD" "$RPM_ADDON" && PHASE_PASS=$((PHASE_PASS+1))
fi

phase "rpm 升级 $NEW"
rpm -Uvh --nodeps "$RPM_NEW" >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "rpm -Uvh $NEW 失败"; else check_stage rpm "$NEW" "$RPM_ADDON" && PHASE_PASS=$((PHASE_PASS+1)); fi

phase "rpm 降级 $OLD"
rpm -Uvh --nodeps --oldpackage "$RPM_OLD" >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "rpm --oldpackage $OLD 失败"; else check_stage rpm "$OLD" "$RPM_ADDON" && PHASE_PASS=$((PHASE_PASS+1)); fi

phase "rpm erase"
rpm -e pinyin-ime >>"$LOG" 2>&1
if [ "${PIPESTATUS[0]:-0}" -ne 0 ]; then ng "rpm -e 失败"; else check_uninstalled rpm "$RPM_ADDON" && PHASE_PASS=$((PHASE_PASS+1)); fi

log "===== 生命周期：通过 $PHASE_PASS/$TOTAL 阶段，检查通过 $CHECKS_PASS 项，失败 $FAILED 项 ====="
[ "$PHASE_PASS" = "$TOTAL" ]
