#!/bin/bash
# preflight.sh — 本地提交前的统一入口：静态检查 + 三组 CI 自测 + bench 快照。
# 任一失败立即退出，并打印失败步骤名与退出码；全过打印 PREFLIGHT OK 与总耗时。
# 用法: bash scripts/preflight.sh [--json] [--skip-bench] [--only <step>[,<step>...]] [--from <step>]
#   --json        stdout 只输出 JSON；人类日志全部走 stderr
#   --skip-bench  跳过 bench_snapshot（CLI 未构建或只需快速检查时）
#   --only        只跑指定步骤，逗号分隔可多个；按固定顺序执行
#   --from        从指定步骤跑到尾
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

STEP_NAMES=(ci_static test_changelog_sequence test_version_mirrors classifier_unit_tests bench_snapshot)

usage() {
    printf '用法: bash scripts/preflight.sh [--json] [--skip-bench] [--only <step>[,<step>...]] [--from <step>]\n'
    printf '  --json        stdout 只输出 JSON；人类日志全部走 stderr\n'
    printf '  --skip-bench  跳过 bench_snapshot（CLI 未构建或只需快速检查时）\n'
    printf '  --only        只跑指定步骤，逗号分隔可多个；按固定顺序执行\n'
    printf '  --from        从指定步骤跑到尾\n'
    printf '步骤: %s\n' "${STEP_NAMES[*]}"
    printf '别名: version_mirrors -> test_version_mirrors, bench -> bench_snapshot\n'
}

normalize_step() {
    case "$1" in
        ci_static|ci_static.sh)
            printf '%s\n' ci_static
            ;;
        test_changelog_sequence|changelog_sequence|changelog)
            printf '%s\n' test_changelog_sequence
            ;;
        test_version_mirrors|version_mirrors|mirrors)
            printf '%s\n' test_version_mirrors
            ;;
        classifier_unit_tests|classifier)
            printf '%s\n' classifier_unit_tests
            ;;
        bench_snapshot|bench)
            printf '%s\n' bench_snapshot
            ;;
        *)
            return 1
            ;;
    esac
}

show_steps() {
    printf '可用步骤: %s\n' "${STEP_NAMES[*]}" >&2
    printf '别名: version_mirrors -> test_version_mirrors, bench -> bench_snapshot\n' >&2
}

unknown_step() {
    printf 'PREFLIGHT FAIL: unknown step %s\n' "$1" >&2
    show_steps
    exit 2
}

trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

JSON_MODE=0
SKIP_BENCH=0
ONLY_SPEC=""
FROM_SPEC=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --json)
            JSON_MODE=1
            shift
            ;;
        --skip-bench)
            SKIP_BENCH=1
            shift
            ;;
        --only)
            if [ "$#" -lt 2 ]; then
                printf 'PREFLIGHT FAIL: --only 缺少步骤名\n' >&2
                usage >&2
                exit 2
            fi
            if [ -n "$ONLY_SPEC" ]; then
                ONLY_SPEC="$ONLY_SPEC,$2"
            else
                ONLY_SPEC="$2"
            fi
            shift 2
            ;;
        --from)
            if [ "$#" -lt 2 ]; then
                printf 'PREFLIGHT FAIL: --from 缺少步骤名\n' >&2
                usage >&2
                exit 2
            fi
            FROM_SPEC="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf '未知参数: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [ -n "$ONLY_SPEC" ] && [ -n "$FROM_SPEC" ]; then
    printf 'PREFLIGHT FAIL: --only 与 --from 不能同时使用\n' >&2
    usage >&2
    exit 2
fi

SELECTED_STEPS=()
if [ -n "$ONLY_SPEC" ]; then
    IFS=',' read -r -a requested <<< "$ONLY_SPEC"
    for raw in "${requested[@]}"; do
        raw="$(trim "$raw")"
        if ! canonical="$(normalize_step "$raw")"; then
            unknown_step "$raw"
        fi
        duplicate=0
        for existing in "${SELECTED_STEPS[@]}"; do
            if [ "$existing" = "$canonical" ]; then
                duplicate=1
            fi
        done
        if [ "$duplicate" -eq 0 ]; then
            SELECTED_STEPS+=("$canonical")
        fi
    done
    if [ "${#SELECTED_STEPS[@]}" -eq 0 ]; then
        unknown_step "$ONLY_SPEC"
    fi

    # 固定按 STEP_NAMES 的定义顺序执行，避免参数顺序影响结果。
    ordered=()
    for name in "${STEP_NAMES[@]}"; do
        for selected in "${SELECTED_STEPS[@]}"; do
            if [ "$name" = "$selected" ]; then
                ordered+=("$name")
            fi
        done
    done
    SELECTED_STEPS=("${ordered[@]}")
elif [ -n "$FROM_SPEC" ]; then
    from_raw="$(trim "$FROM_SPEC")"
    if ! from_name="$(normalize_step "$from_raw")"; then
        unknown_step "$from_raw"
    fi
    from_index=-1
    for i in "${!STEP_NAMES[@]}"; do
        if [ "${STEP_NAMES[$i]}" = "$from_name" ]; then
            from_index="$i"
        fi
    done
    if [ "$from_index" -lt 0 ]; then
        unknown_step "$from_raw"
    fi
    SELECTED_STEPS=("${STEP_NAMES[@]:$from_index}")
else
    SELECTED_STEPS=("${STEP_NAMES[@]}")
fi

TOTAL="${#SELECTED_STEPS[@]}"
started=$SECONDS
step=0
RESULTS_FILE="$(mktemp)"
FAILED_TAIL_FILE="$(mktemp)"
SELECTED_FILE="$(mktemp)"
trap 'rm -f "$RESULTS_FILE" "$FAILED_TAIL_FILE" "$SELECTED_FILE"' EXIT
printf '%s\n' "${SELECTED_STEPS[@]}" > "$SELECTED_FILE"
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
    python3 - "$RESULTS_FILE" "$total" "$FAILED_STEP" "$FAILED_TAIL_FILE" "$SELECTED_FILE" <<'PY'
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

with open(sys.argv[5], encoding="utf-8") as handle:
    selected = [line.rstrip("\n") for line in handle if line.rstrip("\n")]

failed = sys.argv[3]
data = {"ok": not failed, "selected": selected, "steps": steps}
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

should_run() {
    local name="$1" candidate
    for candidate in "${SELECTED_STEPS[@]}"; do
        if [ "$candidate" = "$name" ]; then
            return 0
        fi
    done
    return 1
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

if should_run ci_static; then
    run_step "ci_static.sh" "ci_static" bash scripts/ci_static.sh
fi
if should_run test_changelog_sequence; then
    run_step "test_changelog_sequence.sh" "test_changelog_sequence" \
        bash tests/test_changelog_sequence.sh
fi
if should_run test_version_mirrors; then
    run_step "test_version_mirrors.sh" "test_version_mirrors" \
        bash tests/test_version_mirrors.sh
fi
if should_run classifier_unit_tests; then
    run_step "classifier unit tests" "classifier_unit_tests" \
        python3 -m unittest discover -s tests -p 'test_*.py' -v
fi

if should_run bench_snapshot; then
    if [ "$SKIP_BENCH" -eq 1 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] bench snapshot ===\n' "$step" "$TOTAL"
        logf 'SKIP: --skip-bench\n'
        record_step "bench_snapshot" 1 0 1
        logf '=== [%d/%d] bench snapshot SKIP (--skip-bench, 0s) ===\n' "$step" "$TOTAL"
    else
        # v0.9.321：宿主 2.35 无法执行 chroot(2.38) 构建的 CLI；优先用可执行产物，
        # 否则在 chroot 内跑快照，直接使用真实构建产物和 /src 下的 cases。
        BENCH_CLI="${PINYIN_IME_BENCH_CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
        BENCH_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
        BENCH_CHROOT_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src}"
        BENCH_CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/tmp/build/pinyin_ime_cli}"
        BENCH_CMD=()
        BENCH_SKIP=0
        CI_NO_CHROOT=0
        if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ]; then
            CI_NO_CHROOT=1
        fi
        if [ -x "$BENCH_CLI" ] && "$BENCH_CLI" --version >/dev/null 2>&1; then
            BENCH_CMD=(env CLI="$BENCH_CLI" bash scripts/cli_snapshot_test.sh)
        elif [ "$CI_NO_CHROOT" -eq 1 ]; then
            step=$((step + 1))
            logf '\n=== [%d/%d] bench snapshot ===\n' "$step" "$TOTAL"
            logf 'SKIP: CI 无可用原生 CLI，跳过快照（不尝试 chroot）\n'
            record_step "bench_snapshot" 1 0 1
            BENCH_SKIP=1
            logf '=== [%d/%d] bench snapshot SKIP (CI no native CLI, 0s) ===\n' "$step" "$TOTAL"
        elif [ -x "$BENCH_CHROOT$BENCH_CHROOT_CLI" ]; then
            logf 'INFO: 宿主 CLI 不可执行，改用 chroot 真实产物 %s:%s\n' \
                "$BENCH_CHROOT" "$BENCH_CHROOT_CLI"
            BENCH_CMD=(sudo -n chroot "$BENCH_CHROOT" /bin/bash -lc \
                "cd $BENCH_CHROOT_REPO && exec env CLI=$BENCH_CHROOT_CLI bash scripts/cli_snapshot_test.sh")
        else
            logf '!! bench snapshot 需要可执行的 CLI（%s），先构建或加 --skip-bench\n' \
                "$BENCH_CLI"
            BENCH_CMD=(env CLI="$BENCH_CLI" bash scripts/cli_snapshot_test.sh)
        fi
        if [ "$BENCH_SKIP" -eq 0 ]; then
            run_step "bench snapshot" "bench_snapshot" "${BENCH_CMD[@]}"
        fi
    fi
fi

finish
