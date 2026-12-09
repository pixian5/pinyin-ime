#!/bin/bash
# check_cli_version.sh 自测：一致通过 / 不一致拒绝 / 显式放行 / 取不到版本放行。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHK="$ROOT/scripts/check_cli_version.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
V="$(tr -d '[:space:]' < "$ROOT/VERSION")"

printf '#!/bin/bash\necho "pinyin_ime_cli %s"\n' "$V" > "$TMP/ok.sh"
printf '#!/bin/bash\necho "pinyin_ime_cli 0.0.1"\n' > "$TMP/bad.sh"
printf '#!/bin/bash\necho "not a version"\n' > "$TMP/noversion.sh"
chmod +x "$TMP"/*.sh

PINYIN_IME_CLI="$TMP/ok.sh" bash "$CHK" >/dev/null 2>&1 || { echo "FAIL: 一致应通过"; exit 1; }
PINYIN_IME_CLI="$TMP/noversion.sh" bash "$CHK" >/dev/null 2>&1 || { echo "FAIL: 取不到版本应放行"; exit 1; }
if PINYIN_IME_CLI="$TMP/bad.sh" bash "$CHK" >/dev/null 2>&1; then echo "FAIL: 不一致应拒绝"; exit 1; fi
rc=0; PINYIN_IME_CLI="$TMP/bad.sh" bash "$CHK" >/dev/null 2>&1 || rc=$?
[ "$rc" = "3" ] || { echo "FAIL: 退出码应为 3，实际 $rc"; exit 1; }
PINYIN_IME_ALLOW_CLI_VERSION_MISMATCH=1 PINYIN_IME_CLI="$TMP/bad.sh" bash "$CHK" >/dev/null 2>&1 || { echo "FAIL: 显式放行应通过"; exit 1; }
echo "CLI_VERSION_TEST OK (4/4)"
