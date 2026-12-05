#!/bin/bash
# preflight.sh — 本地提交前的统一入口：静态检查 + 三组 CI 自测 + bench 快照。
# 任一失败立即退出，并打印失败步骤名与退出码；全过打印 PREFLIGHT OK 与总耗时。
# 用法: bash scripts/preflight.sh [--skip-bench]
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SKIP_BENCH=0
for arg in "$@"; do
    case "$arg" in
        --skip-bench)
            SKIP_BENCH=1
            ;;
        -h|--help)
            printf '用法: bash scripts/preflight.sh [--skip-bench]\n'
            printf '  --skip-bench  跳过 [5/5] bench snapshot（CLI 未构建或只需快速检查时）\n'
            exit 0
            ;;
        *)
            printf '未知参数: %s\n' "$arg" >&2
            printf '用法: bash scripts/preflight.sh [--skip-bench]\n' >&2
            exit 2
            ;;
    esac
done

TOTAL=5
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

if [ "$SKIP_BENCH" -eq 1 ]; then
    step=$((step + 1))
    printf '\n=== [%d/%d] bench snapshot ===\n' "$step" "$TOTAL"
    printf 'SKIP: --skip-bench\n'
    printf '=== [%d/%d] bench snapshot SKIP (--skip-bench, 0s) ===\n' "$step" "$TOTAL"
else
    if [ ! -x "${CLI:-$ROOT/cpp/build/pinyin_ime_cli}" ]; then
        printf '!! bench snapshot 需要已构建 CLI（%s），先构建或加 --skip-bench\n' \
            "${CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
    fi
    run_step "bench snapshot" bash scripts/cli_snapshot_test.sh
fi

printf '\nPREFLIGHT OK (%ds)\n' "$((SECONDS - started))"
