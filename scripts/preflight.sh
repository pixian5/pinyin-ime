#!/bin/bash
# preflight.sh — 本地提交前的统一入口：静态检查 + 三组 CI 自测 + bench 快照。
# 任一失败立即退出，并打印失败步骤名与退出码；全过打印 PREFLIGHT OK 与总耗时。
# 用法: bash scripts/preflight.sh [--json] [--skip-bench]
#   --json        stdout 只输出 JSON；人类日志全部走 stderr
#   --skip-bench  跳过 [5/5] bench snapshot（CLI 未构建或只需快速检查时）
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

JSON_MODE=0
SKIP_BENCH=0
for arg in "$@"; do
    case "$arg" in
        --json)
            JSON_MODE=1
            ;;
        --skip-bench)
            SKIP_BENCH=1
            ;;
        -h|--help)
            printf '用法: bash scripts/preflight.sh [--json] [--skip-bench]\n'
            printf '  --json        stdout 只输出 JSON；人类日志全部走 stderr\n'
            printf '  --skip-bench  跳过 [5/5] bench snapshot（CLI 未构建或只需快速检查时）\n'
            exit 0
            ;;
        *)
            printf '未知参数: %s\n' "$arg" >&2
            printf '用法: bash scripts/preflight.sh [--json] [--skip-bench]\n' >&2
            exit 2
            ;;
    esac
done

TOTAL=5
started=$SECONDS
step=0
RESULTS_FILE="$(mktemp)"
FAILED_TAIL_FILE="$(mktemp)"
trap 'rm -f "$RESULTS_FILE" "$FAILED_TAIL_FILE"' EXIT
FAILED_STEP=""
FAILED_RC=0

# 人类日志：JSON 模式写 stderr，默认写 stdout。
logf() {
    if [ "$JSON_MODE" -eq 1 ]; then
        printf "$@" >&2
    else
        printf "$@"
    fi
}

# 记录步骤结果：name, ok(0/1), seconds, skipped(0/1)。
record_step() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-0}" >> "$RESULTS_FILE"
}

write_json() {
    local total="$1"
    python3 - "$RESULTS_FILE" "$total" "$FAILED_STEP" "$FAILED_TAIL_FILE" <<'PY'
import json
import sys

steps = []
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        raw = raw.rstrip("\n")
        if not raw:
            continue
        name, ok, seconds, skipped = raw.split("\t")
        item = {"name": name, "ok": ok == "1", "seconds": int(seconds)}
        if skipped == "1":
            item["skipped"] = True
        steps.append(item)

failed = sys.argv[3]
data = {"ok": not failed, "steps": steps}
if failed:
    data["failed_step"] = failed
    try:
        with open(sys.argv[4], encoding="utf-8") as handle:
            tail = [line.rstrip("\n") for line in handle]
    except FileNotFoundError:
        tail = []
    if tail:
        data["failed_step_tail"] = tail[-20:]
data["total_seconds"] = int(sys.argv[2])
print(json.dumps(data, ensure_ascii=False, separators=(",", ":")))
PY
}

finish() {
    local total=$((SECONDS - started))
    if [ "$JSON_MODE" -eq 1 ]; then
        write_json "$total"
    fi
    if [ -n "$FAILED_STEP" ]; then
        exit "$FAILED_RC"
    fi
    logf '\nPREFLIGHT OK (%ds)\n' "$total"
}

run_step() {
    local name="$1" json_name="$2"; shift 2
    local step_started=$SECONDS rc=0 elapsed step_log=""

    step=$((step + 1))
    logf '\n=== [%d/%d] %s ===\n' "$step" "$TOTAL" "$name"
    if [ "$JSON_MODE" -eq 1 ]; then
        # JSON 模式：先落盘再回放，失败时取末尾 20 行塞进 JSON。
        step_log="$(mktemp)"
        "$@" >"$step_log" 2>&1 || rc=$?
        cat "$step_log" >&2
    else
        "$@" || rc=$?
    fi
    elapsed=$((SECONDS - step_started))

    if [ "$rc" -ne 0 ]; then
        if [ -n "$step_log" ]; then
            tail -n 20 "$step_log" > "$FAILED_TAIL_FILE"
            rm -f "$step_log"
        fi
        record_step "$json_name" 0 "$elapsed" 0
        FAILED_STEP="$json_name"
        FAILED_RC="$rc"
        printf '\nPREFLIGHT FAIL: %s (exit %d, %ds)\n' \
            "$name" "$rc" "$elapsed" >&2
        finish
    fi
    [ -z "$step_log" ] || rm -f "$step_log"
    record_step "$json_name" 1 "$elapsed" 0
    logf '=== [%d/%d] %s OK (%ds) ===\n' \
        "$step" "$TOTAL" "$name" "$elapsed"
}

run_step "ci_static.sh" "ci_static" bash scripts/ci_static.sh
run_step "test_changelog_sequence.sh" "test_changelog_sequence" \
    bash tests/test_changelog_sequence.sh
run_step "test_version_mirrors.sh" "test_version_mirrors" \
    bash tests/test_version_mirrors.sh
run_step "classifier unit tests" "classifier_unit_tests" \
    python3 -m unittest discover -s tests -p 'test_*.py' -v

if [ "$SKIP_BENCH" -eq 1 ]; then
    step=$((step + 1))
    logf '\n=== [%d/%d] bench snapshot ===\n' "$step" "$TOTAL"
    logf 'SKIP: --skip-bench\n'
    record_step "bench_snapshot" 1 0 1
    logf '=== [%d/%d] bench snapshot SKIP (--skip-bench, 0s) ===\n' "$step" "$TOTAL"
else
    if [ ! -x "${CLI:-$ROOT/cpp/build/pinyin_ime_cli}" ]; then
        logf '!! bench snapshot 需要已构建 CLI（%s），先构建或加 --skip-bench\n' \
            "${CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
    fi
    run_step "bench snapshot" "bench_snapshot" bash scripts/cli_snapshot_test.sh
fi

finish
