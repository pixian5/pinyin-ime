#!/bin/bash
# tests/test_version_mirrors.sh — check_version_mirrors 的黑盒自测。
# 用临时副本分别改错 README/CHANGELOG/快照，断言 MIRROR_MISMATCH 命中且 exit 1；
# 正常副本断言 MIRROR OK 且 exit 0。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATIC="$ROOT/scripts/ci_static.sh"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
BAD="0.9.999"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

make_tree() {
    local dir="$1"
    mkdir -p "$dir/scripts" "$dir/bench/snapshots"
    cp "$STATIC" "$dir/scripts/ci_static.sh"
    cp "$ROOT/VERSION" "$dir/VERSION"
    cp "$ROOT/README.md" "$dir/README.md"
    cp "$ROOT/CHANGELOG.md" "$dir/CHANGELOG.md"
    cp "$ROOT/bench/snapshots/cli_expected.tsv" "$dir/bench/snapshots/cli_expected.tsv"
}

run_only() {
    local dir="$1"
    CI_STATIC_VERSION_MIRRORS_ONLY=1 bash "$dir/scripts/ci_static.sh" 2>&1
}

assert_ok() {
    local dir="$1" out rc
    out="$(run_only "$dir")" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'FAIL normal: exit=%s\n%s\n' "$rc" "$out"
        return 1
    fi
    if ! grep -Fq "MIRROR OK $VERSION" <<<"$out"; then
        printf 'FAIL normal: missing MIRROR OK\n%s\n' "$out"
        return 1
    fi
    printf 'PASS normal: MIRROR OK %s\n' "$VERSION"
}

assert_mismatch() {
    local label="$1" file="$2" dir="$3" out rc
    out="$(run_only "$dir")" && rc=0 || rc=$?
    if [ "$rc" -ne 1 ]; then
        printf 'FAIL %s: expected exit 1, got %s\n%s\n' "$label" "$rc" "$out"
        return 1
    fi
    if ! grep -Fq "MIRROR_MISMATCH: $file 期望=$VERSION 实际=$BAD" <<<"$out"; then
        printf 'FAIL %s: missing mismatch line\n%s\n' "$label" "$out"
        return 1
    fi
    printf 'PASS %s: %s mismatch\n' "$label" "$file"
}

# 1) 正常树
make_tree "$TMP/normal"
assert_ok "$TMP/normal"

# 2) README 顶部版本错
make_tree "$TMP/readme"
sed -i "s/\`${VERSION}\`/\`${BAD}\`/" "$TMP/readme/README.md"
assert_mismatch "README" "README.md" "$TMP/readme"

# 3) CHANGELOG 最新条目错
make_tree "$TMP/changelog"
sed -i "s/^## v${VERSION}/## v${BAD}/" "$TMP/changelog/CHANGELOG.md"
assert_mismatch "CHANGELOG" "CHANGELOG.md" "$TMP/changelog"

# 4) 快照版本字段错
make_tree "$TMP/snapshot"
sed -i "s/^# cli snapshot v${VERSION}/# cli snapshot v${BAD}/" "$TMP/snapshot/bench/snapshots/cli_expected.tsv"
assert_mismatch "snapshot" "bench/snapshots/cli_expected.tsv" "$TMP/snapshot"

printf 'VERSION_MIRRORS_TEST OK (4/4)\n'
