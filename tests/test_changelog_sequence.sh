#!/bin/bash
# tests/test_changelog_sequence.sh — check_changelog_sequence 的黑盒自测。
# 正例：连续版本；反例：重复、倒序、跳号。都通过临时副本跑，不碰真实 CHANGELOG。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATIC="$ROOT/scripts/ci_static.sh"
FLOOR="0.9.280"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

make_tree() {
    local dir="$1"
    mkdir -p "$dir/scripts"
    cp "$STATIC" "$dir/scripts/ci_static.sh"
}

write_changelog() {
    local dir="$1"; shift
    {
        printf '# 测试 CHANGELOG\n\n'
        local v
        for v in "$@"; do
            printf '## v%s（2026-12-05）\n\n- test\n\n' "$v"
        done
    } > "$dir/CHANGELOG.md"
}

run_only() {
    local dir="$1"
    CI_STATIC_CHANGELOG_SEQUENCE_ONLY=1 \
    CHANGELOG_SEQUENCE_FLOOR="$FLOOR" \
        bash "$dir/scripts/ci_static.sh" 2>&1
}

assert_ok() {
    local dir="$1" out rc
    out="$(run_only "$dir")" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] || ! grep -Fq "CHANGELOG_SEQUENCE OK" <<<"$out"; then
        printf 'FAIL normal: exit=%s\n%s\n' "$rc" "$out"
        return 1
    fi
    printf 'PASS normal: CHANGELOG_SEQUENCE OK\n'
}

assert_fail() {
    local label="$1" pattern="$2" dir="$3" out rc
    out="$(run_only "$dir")" && rc=0 || rc=$?
    if [ "$rc" -ne 1 ] || ! grep -Fq "$pattern" <<<"$out"; then
        printf 'FAIL %s: expected exit 1 and %s\n%s\n' "$label" "$pattern" "$out"
        return 1
    fi
    printf 'PASS %s: %s\n' "$label" "$pattern"
}

# 1) 正例：严格连续
make_tree "$TMP/normal"
write_changelog "$TMP/normal" 0.9.283 0.9.282 0.9.281 0.9.280
assert_ok "$TMP/normal"

# 2) 反例：重复
make_tree "$TMP/duplicate"
write_changelog "$TMP/duplicate" 0.9.283 0.9.282 0.9.282 0.9.280
assert_fail "duplicate" "duplicate v0.9.282" "$TMP/duplicate"

# 3) 反例：倒序
make_tree "$TMP/order"
write_changelog "$TMP/order" 0.9.283 0.9.281 0.9.282 0.9.280
assert_fail "order" "order v0.9.282 after v0.9.281" "$TMP/order"

# 4) 反例：跳号
make_tree "$TMP/gap"
write_changelog "$TMP/gap" 0.9.283 0.9.282 0.9.280
assert_fail "gap" "gap v0.9.282 -> v0.9.280" "$TMP/gap"

printf 'CHANGELOG_SEQUENCE_TEST OK (4/4)\n'
