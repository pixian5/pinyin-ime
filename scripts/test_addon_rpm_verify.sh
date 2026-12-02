#!/bin/bash
# v0.9.240：RPM 侧 addon 包完整性与归属（与 deb 的 dpkg -V 分开统计）。
#
# 只做包验证，不启动 fcitx5；RPM 的运行时布局（/usr/lib64/fcitx5）与 deb
# 不同，完整上屏仍由 deb 环境的 test_fcitx5_addon.sh 覆盖。
# 要求 pinyin-ime RPM 已安装；未安装时明确 SKIP（退出 2），不算通过。
set -uo pipefail

PKG=pinyin-ime
RPM_V_LOG=/tmp/fcitx5_addon_rpmV.log
PASS=0; FAIL=0
check() { if [ "$1" = "0" ]; then echo "  ✓ $2"; PASS=$((PASS+1)); else echo "  ✗ $2"; FAIL=$((FAIL+1)); fi; }

echo "=== RPM addon 包验证 ==="
if ! command -v rpm >/dev/null 2>&1; then
    echo "SKIP: 缺 rpm 命令" >&2; exit 2
fi
if ! rpm -q "$PKG" >/dev/null 2>&1; then
    echo "SKIP: $PKG RPM 未安装（先 rpm -i dist/pinyin-ime-*.rpm）" >&2; exit 2
fi
echo "  rpm: $(rpm -q "$PKG")"

echo "[1] rpm -V 完整性"
rpm -V --nodeps "$PKG" >"$RPM_V_LOG" 2>&1 || true
# 部分测试镜像会裁掉 /usr/share/doc；和 deb 一样只忽略文档路径。
RPM_V_BAD=$(grep -vE '^missing[[:space:]]+/usr/share/doc/' "$RPM_V_LOG" || true)
if [ -z "$RPM_V_BAD" ]; then
    check 0 "rpm -V --nodeps $PKG 无差异（忽略 /usr/share/doc 裁切）"
else
    echo "  rpm -V 输出: $(tail -5 "$RPM_V_LOG" | tr '\n' ' ')"
    check 1 "rpm -V --nodeps $PKG 无差异（忽略 /usr/share/doc 裁切）"
fi

echo "[2] RPM 文件归属"
# 只检查 RPM 自己拥有的文件；LM/sc.dict 由 libime-data 提供，不在本包。
FILES=$(rpm -ql "$PKG" 2>/dev/null | grep -E \
    '/(pinyin_ime_cli|libpinyinime\.so|pinyinime\.conf|char_trigram\.bin)$' || true)
OWN_BAD=""
for f in $FILES; do
    [ -e "$f" ] || { OWN_BAD="$OWN_BAD $f(missing)"; continue; }
    [ "$(stat -c '%u:%g' "$f" 2>/dev/null)" = "0:0" ] || OWN_BAD="$OWN_BAD $f(owner)"
    [ -L "$f" ] && OWN_BAD="$OWN_BAD $f(symlink)"
done
if [ -n "$FILES" ] && [ -z "$OWN_BAD" ]; then
    check 0 "RPM 自有文件均为 root:root 且非符号链接（$(echo "$FILES" | wc -l) 个）"
else
    echo "  文件: ${FILES:-<空>}；异常:${OWN_BAD:-<none>}"
    check 1 "RPM 自有文件均为 root:root 且非符号链接"
fi

echo ""
echo "=== RPM 包验证结果：通过 $PASS / 失败 $FAIL ==="
[ "$FAIL" -eq 0 ]
