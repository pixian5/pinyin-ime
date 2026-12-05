#!/bin/bash
# preflight.sh — 本地提交前的统一入口：静态检查 + 三组 CI 自测。
# 任一失败立即退出，并打印失败步骤名与退出码；全过打印 PREFLIGHT OK 与总耗时。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TOTAL=4
started=$SECONDS
step=0

run_step() {
    local name="$1"; shift
    local step_started=$SECONDS rc=0

    step=$((step + 1))
    printf '\n=== [%d/%d] %s ===\n' "$step" "$TOTAL" "$name"
    "$@" || rc=$?

    if [ "$rc" -ne 0 ]; then
        printf '\nPREFLIGHT FAIL: %s (exit %d, %ds)\n' \
            "$name" "$rc" "$((SECONDS - step_started))" >&2
        exit "$rc"
    fi
    printf '=== [%d/%d] %s OK (%ds) ===\n' \
        "$step" "$TOTAL" "$name" "$((SECONDS - step_started))"
}

run_step "ci_static.sh" bash scripts/ci_static.sh
run_step "test_changelog_sequence.sh" bash tests/test_changelog_sequence.sh
run_step "test_version_mirrors.sh" bash tests/test_version_mirrors.sh
run_step "classifier unit tests" \
    python3 -m unittest discover -s tests -p 'test_*.py' -v

printf '\nPREFLIGHT OK (%ds)\n' "$((SECONDS - started))"
