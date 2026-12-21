#!/bin/bash
# test_path_consistency.sh — path_consistency_test.sh 的自测（不编译、不依赖真实 CLI）
#
# 用假 CLI 覆盖四种情况：
#   1. 两条路径输出一致      → 脚本 exit 0
#   2. 两条路径输出不一致    → 脚本 exit 1（这正是 0.9.547 漏掉的那类漏洞）
#   3. CLI 版本 != VERSION   → 脚本 exit 3
#   4. CLI 不存在            → 脚本 exit 2
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/path_consistency_test.sh"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
check() {
    local desc="$1"; shift
    if "$@"; then
        pass=$((pass + 1))
        echo "✅ $desc"
    else
        fail=$((fail + 1))
        echo "❌ $desc"
    fi
}

# ---- 假 CLI：batch 与 stdin 的输出前缀可控 ----
make_fake() {
    local path="$1" mode="$2" ver="${3:-$VERSION}"
    cat > "$path" <<EOF
#!/bin/bash
for a in "\$@"; do
    if [ "\$a" = "--version" ]; then echo "pinyin_ime_cli $ver"; exit 0; fi
done
batch_file=""
prev=""
for a in "\$@"; do
    if [ "\$prev" = "--batch" ]; then batch_file="\$a"; fi
    prev="\$a"
done
mode="$mode"
if [ -n "\$batch_file" ]; then
    while IFS= read -r line; do
        [ -z "\$line" ] && continue
        if [ "\$mode" = diff ]; then echo "B:\$line"; else echo "S:\$line"; fi
    done < "\$batch_file"
else
    while IFS= read -r line; do
        [ -z "\$line" ] && continue
        echo "S:\$line"
    done
fi
EOF
    chmod +x "$path"
}

make_fake "$TMP/cli_same" same
make_fake "$TMP/cli_diff" diff
make_fake "$TMP/cli_badver" same "0.0.1"

echo "--- 1. 一致 → exit 0 ---"
CLI="$TMP/cli_same" bash "$SCRIPT" >"$TMP/out1.txt" 2>&1
check "一致时退出码 0" test $? -eq 0
check "打印 PATH CONSISTENCY OK" grep -q 'PATH CONSISTENCY OK' "$TMP/out1.txt"

echo "--- 2. 不一致 → exit 1 ---"
CLI="$TMP/cli_diff" bash "$SCRIPT" >"$TMP/out2.txt" 2>&1
check "不一致时退出码 1" test $? -eq 1
check "打印 diff 行数" grep -q 'PATH CONSISTENCY | .*diff [1-9]' "$TMP/out2.txt"
check "点名具体输入" grep -q '^DIFF ' "$TMP/out2.txt"

echo "--- 3. 版本不符 → exit 3 ---"
CLI="$TMP/cli_badver" bash "$SCRIPT" >"$TMP/out3.txt" 2>&1
check "版本不符退出码 3" test $? -eq 3
check "提示先重建 CLI" grep -q 'rebuild_gate_cli.sh' "$TMP/out3.txt"

echo "--- 4. CLI 不存在 → exit 2 ---"
CLI="$TMP/nope" bash "$SCRIPT" >"$TMP/out4.txt" 2>&1
check "CLI 不存在退出码 2" test $? -eq 2

echo
echo "PATH_CONSISTENCY_TEST: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
