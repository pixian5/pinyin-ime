#!/bin/bash
# test_peak30.sh — peak30 的版本闸/数据闸负例（v0.9.392）
#
# 全部用桩 CLI，不碰 chroot：验证
#   1) 正常路径 hit n/n；
#   2) 二进制版本 != VERSION → exit 3；
#   3) PEAK30_DATA=strict 且词库 md5 不等于快照指纹 → exit 2；
#   4) reference 模式只标 `data mismatch` 不改退出码；
#   5) 有 unexpected miss → exit 1。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_V="$(tr -d '[:space:]' < "$ROOT/VERSION")"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

# ---- 桩 CLI：--version 报 FAKE_VERSION；--batch 逐行回显（FAKE_MISS=1 时全错）----
cat > "$TMP/fake_cli" <<'STUB'
#!/bin/bash
for a in "$@"; do
    if [ "$a" = "--version" ]; then
        echo "pinyin_ime_cli ${FAKE_VERSION:-0.0.0}"
        exit 0
    fi
done
batch=""
learn=""
next_is=""
for a in "$@"; do
    case "$next_is" in
        batch) batch="$a"; next_is=""; continue ;;
        learn) learn="$a"; next_is=""; continue ;;
    esac
    case "$a" in
        --batch) next_is=batch ;;
        --learn-file) next_is=learn ;;
    esac
done
if [ -n "$learn" ]; then
    cat >/dev/null
    exit 0
fi
if [ -n "$batch" ]; then
    while IFS= read -r line; do
        if [ "${FAKE_MISS:-0}" = "1" ]; then
            echo "WRONG"
        else
            echo "$line"
        fi
    done < "$batch"
    exit 0
fi
exit 0
STUB
chmod +x "$TMP/fake_cli"

# 两条用例：期望等于输入，桩 CLI 回显即命中。
printf '# id\tinput\texpected\tknown_issue\tnote\n1\tnihao\tnihao\t0\t\n2\tshijie\tshijie\t0\t\n' > "$TMP/cases.tsv"

run_case() {
    local name="$1" want_rc="$2" expect_text="$3"
    shift 3
    local out rc=0
    out=$(env CLI="$TMP/fake_cli" FAKE_VERSION="$VERSION_V" PEAK30_CASES="$TMP/cases.tsv" "$@" \
        bash "$ROOT/scripts/peak30.sh" 2>&1) || rc=$?
    if [ "$rc" -ne "$want_rc" ]; then
        bad "$name（exit $rc，期望 $want_rc）"
        printf '%s\n' "$out" | tail -4 | sed 's/^/     /'
        return 1
    fi
    if ! printf '%s\n' "$out" | grep -qF "$expect_text"; then
        bad "$name（缺输出「$expect_text」）"
        printf '%s\n' "$out" | tail -4 | sed 's/^/     /'
        return 1
    fi
    ok "$name"
}

run_case "正常路径 hit 2/2" 0 "PEAK30 | hit 2/2 | known-issue 0 | unexpected 0" \
    PEAK30_DATA=any

run_case "版本不符 fail closed" 3 "PEAK30 FAIL | cli version 0.0.0 != VERSION $VERSION_V" \
    PEAK30_DATA=any FAKE_VERSION=0.0.0

printf 'not-the-reference-lm' > "$TMP/lm.bin"
printf 'not-the-reference-dict' > "$TMP/dict.bin"
run_case "strict 数据不符 exit 2" 2 "PEAK30 FAIL | data mismatch" \
    PEAK30_DATA=strict PEAK30_LM="$TMP/lm.bin" PEAK30_DICT="$TMP/dict.bin"
run_case "reference 数据不符只标注" 0 "data mismatch" \
    PEAK30_DATA=reference PEAK30_LM="$TMP/lm.bin" PEAK30_DICT="$TMP/dict.bin"

run_case "unexpected miss exit 1" 1 "MISS #1" \
    PEAK30_DATA=any FAKE_MISS=1

printf 'PEAK30_TEST %d/%d\n' "$PASS" "$((PASS + FAIL))"
[ "$FAIL" -eq 0 ]
