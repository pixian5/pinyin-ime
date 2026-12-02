#!/bin/bash
# v0.9.240：addon 包验证汇总（deb 18 项 + RPM 2 项 = 20 项）。
#
# 16 项基础 addon 验收只跑一次；deb 侧另加 dpkg -V/归属 2 项，RPM 侧另加
# rpm -V/归属 2 项。两种包不能同时占同一路径，所以本脚本负责安全切换并恢复 deb。
# 仅用于 chroot/测试机，不要在用户桌面直接跑。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
VERSION=$(cat VERSION)
DEB="$ROOT/dist/pinyin-ime_${VERSION}_amd64.deb"
RPM="$ROOT/dist/pinyin-ime-${VERSION}-1.$(uname -m).rpm"
[ -f "$DEB" ] && [ -f "$RPM" ] || { echo "SKIP: 缺 $VERSION deb/rpm 包" >&2; exit 2; }
command -v dpkg >/dev/null && command -v rpm >/dev/null || { echo "SKIP: 缺 dpkg/rpm" >&2; exit 2; }

restore_deb() {
    rpm -e --nodeps pinyin-ime >/dev/null 2>&1 || true
    dpkg -i "$DEB" >/tmp/addon_pkg_restore.log 2>&1 || true
}
trap restore_deb EXIT

echo "=== deb 侧：16 基础 + 2 包检查 ==="
bash scripts/test_fcitx5_addon.sh 2>&1 | tee /tmp/addon_deb_pkg240.log
DEB_PASS=$(grep -oE '通过[:： ]+[0-9]+' /tmp/addon_deb_pkg240.log | tail -1 | grep -oE '[0-9]+$')
DEB_PASS=${DEB_PASS:-0}
if [ "$DEB_PASS" -lt 18 ]; then
    echo "FAIL: deb 侧仅 $DEB_PASS/18" >&2
    exit 1
fi

echo ""
echo "=== rpm 侧：2 包检查 ==="
dpkg -r pinyin-ime >/tmp/addon_pkg_rmdeb.log 2>&1 || true
dpkg --purge --force-all pinyin-ime >>/tmp/addon_pkg_rmdeb.log 2>&1 || true
if ! rpm -i --nodeps --replacefiles "$RPM" >/tmp/addon_pkg_rpmi.log 2>&1; then
    echo "FAIL: rpm -i 失败"; tail -5 /tmp/addon_pkg_rpmi.log; exit 1
fi
bash scripts/test_addon_rpm_verify.sh 2>&1 | tee /tmp/addon_rpm_pkg240.log
RPM_PASS=$(grep -oE '通过[:： ]+[0-9]+' /tmp/addon_rpm_pkg240.log | tail -1 | grep -oE '[0-9]+$')
RPM_PASS=${RPM_PASS:-0}
if [ "$RPM_PASS" -lt 2 ]; then
    echo "FAIL: RPM 侧仅 $RPM_PASS/2" >&2
    exit 1
fi

TOTAL=$((16 + (DEB_PASS - 16) + RPM_PASS))
echo ""
echo "=== addon 包验证汇总 ==="
echo "  deb: 16 基础 + $((DEB_PASS - 16)) 包检查 = $DEB_PASS"
echo "  rpm: $RPM_PASS 包检查"
echo "  总计: $TOTAL/20"
[ "$TOTAL" -eq 20 ]
