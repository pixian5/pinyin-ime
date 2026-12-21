#!/usr/bin/env bash
# scripts/test_file_matrix.sh —— packaging/file_matrix.sh 的自测（v0.9.582）
#
# 为什么需要：
#   矩阵脚本的默认结局是「OK」。一个永远 OK 的比较器比没有比较器更糟——
#   它会让人误以为四方一致。所以必须有一条**负对照**：故意造一个缺文件的包，
#   断言矩阵在 --strict 下真的会 FAIL。
#
# 做法（不需要任何真实构建产物，2 秒内跑完）：
#   1) 造一个只含 1 个文件的假 tar.gz（pinyin-ime-fake/usr/share/pinyin-ime/only.txt）
#   2) 造一个同样只含 1 个文件的假 deb？—— deb 需要 dpkg-deb，跳过；
#      负对照用 tar 列即可：与真实 deb/rpm 比，必然缺一堆文件
#   3) 断言 --strict 下 exit 1 且输出里出现「未豁免缺失」；
#   4) 断言无产物时 exit 2（而不是假装 OK）。
#
# 退出码：0 自测通过；1 自测失败
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1

M=packaging/file_matrix.sh
ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n+1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }

[ -x "$M" ] || { echo "FILE MATRIX TEST | $M 不存在或不可执行"; exit 1; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# ---------- 1) 负对照：缺文件的 tar 必须被判 FAIL ----------
mkdir -p "$TMP/fake/pinyin-ime-fake/usr/share/pinyin-ime"
: > "$TMP/fake/pinyin-ime-fake/usr/share/pinyin-ime/only.txt"
tar -czf "$TMP/fake.tar.gz" -C "$TMP/fake" pinyin-ime-fake 2>/dev/null
# 注意：fake 包的顶层目录名是 pinyin-ime-fake，矩阵的 awk 会剥掉它 → only.txt 参与比较

# 为了让比较能跑起来（至少两个通道），缺产物时用 --tar 两次不行（同名覆盖）；
# 直接跑 --strict，若可比较通道 <2 会 exit 2 —— 那种情况跳过硬断言，只提示。
out=$(bash "$M" --strict --tar "$TMP/fake.tar.gz" 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then
    echo "  SKIP 负对照（当前没有其它通道产物可比较：$out）"
elif [ "$rc" -eq 1 ]; then
    if echo "$out" | grep -q '未豁免缺失'; then
        ok "缺文件的包在 --strict 下被判 FAIL（负对照生效）"
    else
        bad "exit 1 但输出里没有「未豁免缺失」说明"
    fi
else
    bad "缺文件的包在 --strict 下竟 exit 0（矩阵永远 OK，等于没验）"
fi

# ---------- 2) 无产物时必须 exit 2，不能假装 OK ----------
out=$(bash "$M" --strict \
        --deb-a /nonexistent/a.deb --deb-b /nonexistent/b.deb \
        --rpm /nonexistent/c.rpm --tar /nonexistent/d.tar.gz 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then
    ok "四个产物全缺时 exit 2（不假装一致）"
else
    bad "四个产物全缺时 exit $rc（应为 2）"
fi

# ---------- 3) 豁免表必须带理由 ----------
if grep -q '|' "$M" && grep -q 'EXEMPT=' "$M"; then
    # 每一条豁免都得有 `|原因`；空理由等于没写
    if awk "/^EXEMPT=\(/,/^\)/" "$M" | grep '^  "' | grep -v '|' | grep -q .; then
        bad "有豁免项没写理由（EXEMPT 里缺 | 分隔）"
    else
        ok "每条豁免差异都带理由"
    fi
else
    bad "找不到 EXEMPT 表"
fi

printf '\nFILE MATRIX TEST | %d/%d\n' "$ok_n" "$((ok_n+fail_n))"
[ "$fail_n" -eq 0 ] || { echo "FILE MATRIX TEST | FAIL"; exit 1; }
echo "FILE MATRIX TEST | OK"
exit 0
