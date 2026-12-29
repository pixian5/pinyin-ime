#!/usr/bin/env bash
# check_swap_len.py 自测：等长通过 / 超基线失败 / 未超基线通过 / 字数相等但字节不等须判红（四例）
set -u
cd "$(dirname "$0")/.." || exit 1
PY=${PYTHON:-python3}
TMP=$(mktemp -d /tmp/swap_len_selftest.XXXXXX) || exit 1
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ck() { # $1=描述 $2=期望退出码 $3=实际退出码
    if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ✅ $1"
    else fail=$((fail+1)); echo "  ❌ $1（期望 $2 实际 $3）"; fi
}

mk() { # $1=目录名 $2=源码内容
    mkdir -p "$TMP/$1/cpp"
    printf '%s\n' "$2" > "$TMP/$1/cpp/pinyin_ime_cli.cpp"
}

# 1) 全部等长 → 0
mk ok 'swap_all({"几样一天"}, "寄养一天");'
"$PY" scripts/check_swap_len.py --repo "$TMP/ok" >"$TMP/o1.txt" 2>&1; ck "等长全部通过" 0 $?
grep -q "SWAP LEN | OK" "$TMP/o1.txt" || { fail=$((fail+1)); echo "  ❌ 缺少 OK 文案"; }

# 2) 15 条不等长（超基线 14）→ 1
body=""
for i in $(seq 1 15); do body+="swap_all({\"错形${i}号\"}, \"对\");"$'\n'; done
mk over "$body"
"$PY" scripts/check_swap_len.py --repo "$TMP/over" >"$TMP/o2.txt" 2>&1; ck "超基线判失败" 1 $?
grep -q "超过基线" "$TMP/o2.txt" || { fail=$((fail+1)); echo "  ❌ 缺少超基线提示"; }

# 3) 3 条不等长（未超基线）→ 0
mk few 'swap_all({"错形甲", "错形乙", "错源丙"}, "对");'
"$PY" scripts/check_swap_len.py --repo "$TMP/few" --max 3 >"$TMP/o3.txt" 2>&1; ck "显式放宽基线后通过" 0 $?
"$PY" scripts/check_swap_len.py --repo "$TMP/few" >"$TMP/o3b.txt" 2>&1; ck "默认基线 0 判失败" 1 $?

# 4) v0.9.758 口径：字符数相等但 UTF-8 字节数不等（半角数字 vs 汉字）必须判红
mk bytelen 'swap_all({"换5个水龙"}, "换五个水龙");'
"$PY" scripts/check_swap_len.py --repo "$TMP/bytelen" >"$TMP/o4.txt" 2>&1; ck "字数相等字节不等判失败" 1 $?
grep -q "字节" "$TMP/o4.txt" || { fail=$((fail+1)); echo "  ❌ 缺少字节数报告"; }

echo "SWAP_LEN_TEST: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
