#!/bin/bash
# test_dist_clean.sh — check_dist_clean.sh 的离线负例/正例（v0.9.344）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/check_dist_clean.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

git -C "$TMP" init -q
git -C "$TMP" config user.email test@example.invalid
git -C "$TMP" config user.name test

mkdir -p "$TMP/dist"
echo 'fake package' > "$TMP/dist/old.rpm"
git -C "$TMP" add -f dist/old.rpm

if "$SCRIPT" "$TMP" >/tmp/dist_clean_negative.log 2>&1; then
    echo "DIST_CLEAN_TEST FAIL: 已跟踪 dist 产物时未失败" >&2
    cat /tmp/dist_clean_negative.log >&2
    exit 1
fi

git -C "$TMP" rm --cached -q dist/old.rpm
if ! "$SCRIPT" "$TMP" >/tmp/dist_clean_positive.log 2>&1; then
    echo "DIST_CLEAN_TEST FAIL: 未跟踪 dist 产物时误报" >&2
    cat /tmp/dist_clean_positive.log >&2
    exit 1
fi

echo "DIST_CLEAN_TEST OK (2/2)"
