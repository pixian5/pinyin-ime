#!/bin/bash
# preflight.sh — 本地提交前的统一入口：静态检查 + 三组 CI 自测 + bench 快照。
# 任一失败立即退出，并打印失败步骤名与退出码；全过打印 PREFLIGHT OK 与总耗时。
# 用法: bash scripts/preflight.sh [--json] [--skip-bench] [--with-packages] [--only <step>[,<step>...]] [--from <step>]
#   --json        stdout 只输出 JSON；人类日志全部走 stderr
#   --skip-bench  跳过 bench_snapshot / peak30 / path_consistency（CLI 未构建或只需快速检查时）
#   --only        只跑指定步骤，逗号分隔可多个；按固定顺序执行
#   --from        从指定步骤跑到尾
#   --with-packages  追加四条可选步骤：all_smoke（三通道冒烟）、release_dir（装配发布目录并校验 SHA256SUMS）、
#                    deb_perf（装出来的 addon 跑 20 条真实输入，断言探针有样本）、longspan（0.9.243→当前版长跨度升级）。
#                    默认关闭：两条加起来 5–10 分钟，且 longspan 会临时 purge/重装 chroot 里的 dpkg 包，
#                    不适合每次提交都跑。改打包脚本（build_packages/install.sh/清单）时必须开。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

STEP_NAMES=(ci_static docs_paths test_changelog_sequence test_version_mirrors classifier_unit_tests cpp_unit_tests sanitizer_unit addon_build addon_smoke install_selftest probe_fixture bench_snapshot peak30 path_consistency file_matrix_self_test addon_prefix share_dir tar_smoke all_smoke release_dir channel_consistency deb_perf longspan dir_claim mixed_install real_app_matrix release_artifacts)
# v0.9.596：可选步骤（--with-packages 才跑，或 --only 显式点名）。
OPTIONAL_STEPS=(all_smoke release_dir channel_consistency deb_perf longspan dir_claim mixed_install real_app_matrix release_artifacts)

usage() {
    printf '用法: bash scripts/preflight.sh [--json] [--skip-bench] [--only <step>[,<step>...]] [--from <step>]\n'
    printf '  --json        stdout 只输出 JSON；人类日志全部走 stderr\n'
    printf '  --skip-bench  跳过 bench_snapshot / peak30 / path_consistency（CLI 未构建或只需快速检查时）\n'
    printf '  --only        只跑指定步骤，逗号分隔可多个；按固定顺序执行\n'
    printf '  --from        从指定步骤跑到尾\n'
    printf '  --with-packages  追加 all_smoke（tar/rpm/deb）、release_dir（装配 release/<ver>）、deb_perf（装出来的 addon 跑真实输入）、longspan（0.9.243→当前版升级）、channel_consistency（三条通道的二进制必须同源）、dir_claim（系统包占着目录时卸便携包不许误删）、mixed_install（先系统包装再便携覆盖装的混合态，dpkg 与 rpm 两侧各验一遍）、real_app_matrix（7 个真实客户端矩阵），默认关闭\n'
    printf '步骤: %s\n' "${STEP_NAMES[*]}"
    printf '可选步骤: %s（仅 --with-packages 或 --only 时运行）\n' "${OPTIONAL_STEPS[*]}"
    printf '别名: docs -> docs_paths, allsmoke -> all_smoke, longspan_upgrade -> longspan, version_mirrors -> test_version_mirrors, bench -> bench_snapshot, phrases -> peak30, consistency -> path_consistency, addon_prefix -> addonprefix, share_dir -> sharedir, tar -> tar_smoke, mixed/mix -> mixed_install\n'
}

normalize_step() {
    case "$1" in
        ci_static|ci_static.sh)
            printf '%s\n' ci_static
            ;;
        docs_paths|docs|docspaths)
            printf '%s\n' docs_paths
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
        cpp_unit_tests|cpp_unit|cppunit)
            printf '%s\n' cpp_unit_tests
            ;;
        sanitizer_unit|sanitizer|asan)
            printf '%s\n' sanitizer_unit
            ;;
        addon_build|addon|addon_build_test)
            printf '%s\n' addon_build
            ;;
        probe_fixture|probe|latency_probe)
            printf '%s\n' probe_fixture
            ;;
        addon_smoke|smoke|addon_runtime)
            printf '%s\n' addon_smoke
            ;;
        install_selftest|selftest|check_install)
            printf '%s\n' install_selftest
            ;;
        bench_snapshot|bench)
            printf '%s\n' bench_snapshot
            ;;
        peak30|peak_30|phrases)
            printf '%s\n' peak30
            ;;
        path_consistency|consistency|paths)
            printf '%s\n' path_consistency
            ;;
        file_matrix_self_test|file_matrix|matrix)
            printf '%s\n' file_matrix_self_test
            ;;
        addon_prefix|addonprefix|addon_probe)
            printf '%s\n' addon_prefix
            ;;
        share_dir|sharedir|share_probe)
            printf '%s\n' share_dir
            ;;
        tar_smoke|tar|portable)
            printf '%s\n' tar_smoke
            ;;
        all_smoke|allsmoke|packages|smoke_all)
            printf '%s\n' all_smoke
            ;;
        release_dir|releasedir|release-dir|rel)
            printf '%s\n' release_dir
            ;;
        deb_perf|debperf|deb-perf)
            printf '%s\n' deb_perf
            ;;
        real_app_matrix|realapps|real-apps|apps)
            printf '%s\n' real_app_matrix
            ;;
        release_artifacts|relverify|rel-verify|verify-release)
            printf '%s\n' release_artifacts
            ;;
        longspan|longspan_upgrade|upgrade_long)
            printf '%s\n' longspan
            ;;
        channels|channel|channel_consistency)
            printf '%s\n' channel_consistency
            ;;
        mixed|mixed_install|mixedinstall|mix)
            printf '%s\n' mixed_install
            ;;
        dir_claim|dirclaim|claim)
            printf '%s\n' dir_claim
            ;;
        *)
            return 1
            ;;
    esac
}

show_steps() {
    printf '可用步骤: %s\n' "${STEP_NAMES[*]}" >&2
    printf '别名: docs -> docs_paths, version_mirrors -> test_version_mirrors, bench -> bench_snapshot, phrases -> peak30, consistency -> path_consistency, addon_prefix -> addonprefix, share_dir -> sharedir, tar -> tar_smoke, mixed/mix -> mixed_install\n' >&2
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
WITH_PACKAGES=0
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
        --with-packages)
            WITH_PACKAGES=1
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
    # v0.9.596：--from 也不默认带上可选步骤（否则「从某步跑到尾」会突然多跑 10 分钟）；
    # 需要时用 --with-packages 或 --only 显式点名。
    SELECTED_STEPS=()
    for name in "${STEP_NAMES[@]:$from_index}"; do
        keep=1
        for opt in "${OPTIONAL_STEPS[@]}"; do
            [ "$name" = "$opt" ] && keep=$WITH_PACKAGES
        done
        [ "$keep" -eq 1 ] && SELECTED_STEPS+=("$name")
    done
else
    # 默认只跑常规 16 步；可选步骤要 --with-packages 或 --only 点名。
    SELECTED_STEPS=()
    for name in "${STEP_NAMES[@]}"; do
        keep=1
        for opt in "${OPTIONAL_STEPS[@]}"; do
            [ "$name" = "$opt" ] && keep=$WITH_PACKAGES
        done
        [ "$keep" -eq 1 ] && SELECTED_STEPS+=("$name")
    done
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

# v0.9.587：产物陈旧必须显式说出来。
# v0.9.588：把口径从「只看 runtime tar」推广到 deb / rpm —— 三条产物都会过期，
# 而对应验证（tar_smoke、deb_build_smoke）都在 SKIP 谱系里：没产物就跳过，
# 跳过时日志只有一行，看着还挺正常。
#
# tar_smoke 在「chroot 里没有本版 runtime tar」时是 SKIP 而非 FAIL——这是刻意的
# （打包属另一条线，不该染红门禁），但要让人看得见「dist 落后了」。
warn_stale_packages() {
    local chroot="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    local repo="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    [ -d "$chroot" ] || return 0
    local want stale=0
    want=$(tr -d '[:space:]' < "$ROOT/VERSION")
    # 一次 chroot 调用拿三族产物各自的最新版本；没有该族就输出空。
    local listing
    listing=$(sudo -n chroot "$chroot" /bin/sh -c "
        cd $repo/dist 2>/dev/null || exit 0
        for f in tar deb rpm; do
            case \$f in
                tar) pat='pinyin-ime-runtime-*.tar.gz' ;;
                deb) pat='pinyin-ime_*_amd64.deb' ;;
                rpm) pat='pinyin-ime-*-1.*.rpm' ;;
            esac
            v=\$(ls \$pat 2>/dev/null | sed -e 's/^pinyin-ime-runtime-//' -e 's/^pinyin-ime_//' -e 's/^pinyin-ime-//' | sed -e 's/-.*//' -e 's/_.*//' | sort -V | tail -1)
            echo \$f \$v
        done" 2>/dev/null) || return 0
    local fam ver
    while read -r fam ver; do
        [ -n "$fam" ] || continue
        [ -n "$ver" ] || continue
        if [ "$ver" != "$want" ]; then
            stale=1
            logf 'WARN: dist 里最新 %s 产物是 %s，VERSION 是 %s\n' "$fam" "$ver" "$want"
            case "$fam" in
                tar) [ "$ver" != "$want" ] && logf 'WARN: tar_smoke 会 SKIP；重打：bash scripts/build_packages.sh runtime\n' ;;
                *) logf 'WARN: 对应打包/冒烟步骤会用到旧包；重打：bash scripts/build_packages.sh %s\n' "$fam" ;;
            esac
        fi
    done <<< "$listing"
    [ "$stale" -eq 1 ] || return 0
}
warn_stale_packages

# 记录步骤结果：name, ok(0/1), seconds, skipped(0/1)。
record_step() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-0}" >> "$RESULTS_FILE"
}

write_json() {
    local total="$1"
    # v0.9.597：把「可选步骤」名单一起传给 JSON，外部工具才能区分
    # 「常规 16 步」与「重型 18 步」，否则两边的步数/耗时统计永远对不齐。
    local optional_join
    optional_join=$(IFS=,; echo "${OPTIONAL_STEPS[*]}")
    python3 - "$RESULTS_FILE" "$total" "$FAILED_STEP" "$FAILED_TAIL_FILE" "$SELECTED_FILE" "$optional_join" <<'PY'
import json
import sys

optional = {name for name in sys.argv[6].split(",") if name}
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
        if name in optional:
            item["optional"] = True
        steps.append(item)

with open(sys.argv[5], encoding="utf-8") as handle:
    selected = [line.rstrip("\n") for line in handle if line.rstrip("\n")]

failed = sys.argv[3]
# v0.9.598：顶层再给一个 mode 汇总。`optional` 标记解决「单步是不是可选」，
# 但外部要判断「这次是不是重型跑」仍得自己遍历 steps；直接给结论，免得各写一套。
mode = "heavy" if any(name in optional for name in selected) else "normal"
data = {"ok": not failed, "mode": mode, "selected": selected, "steps": steps}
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

# v0.9.619：先擦一次「sudo 留下的 /tmp 固定名日志」。
# 本机跑全量必须 root（要进 chroot），跑完 /tmp 里那些 /tmp/rc_out.log、/tmp/perf_gate_case.log
# 就归 root；接着以普通用户跑 ci_static 时 `>/tmp/...` 直接 Permission denied，断言被记成红，
# 还会 tail 出上一轮的旧日志（真踩过三次，其中一次疑似「热路径 P95 8.001 超限」，实际根本没跑）。
# 这一步只把属主交还给 SUDO_UID，不删文件、不改内容，失败也不阻断。
bash scripts/fix_tmp_collisions.sh 2>&1 | sed 's/^/  /' >&2 || true

# v0.9.622：把「升版本后必须先重编门禁 CLI」这条隐藏前置自动化。
# 踩过两次：VERSION 一改，`bench snapshot` / `build_packages.sh` 立刻报
# 「CLI 0.9.x != VERSION 0.9.y」或「版本不一致（先重编 CLI）」，而两处报错都说不出该跑哪条命令。
# 这里在开跑前自查一次：版本不一致且 chroot 与重建脚本都在，就当场重建（明确打印，不静默）。
# 重建要写 chroot 里的二进制和仓库 build/ 的包装，root 跑完必须把 build/ 交还给 SUDO_UID。
preflight_ensure_gate_cli() {
    local want cli out cur
    want=$(tr -d '[:space:]' < VERSION)
    for cli in build/pinyin_ime_cli.sh /tmp/pinyin_ime_cli.sh; do
        [ -f "$cli" ] || continue
        out=$("$cli" --version 2>/dev/null | head -1) || continue
        cur=$(printf '%s\n' "$out" | awk '{print $NF}')
        [ "$cur" = "$want" ] && return 0
        break
    done
    if [ ! -x scripts/rebuild_gate_cli.sh ]; then
        return 0
    fi
    if [ ! -d "${CHROOT:-/home/user/chroots/noble24}/src347" ]; then
        logf '  %s\n' "门禁 CLI 版本落后于 VERSION，但未找到 chroot，跳过自动重建（bench/打包步骤会自行报错）"
        return 0
    fi
    logf '  %s\n' "门禁 CLI 版本落后于 VERSION=$want，自动重建：bash scripts/rebuild_gate_cli.sh"
    bash scripts/rebuild_gate_cli.sh 2>&1 | sed 's/^/  /' >&2 || {
        logf '  %s\n' "自动重建失败，后续步骤会如实报错（可手工跑 bash scripts/rebuild_gate_cli.sh 查看）"
        return 0
    }
    if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_UID:-}" ]; then
        chown -R "${SUDO_UID}:${SUDO_GID:-$SUDO_UID}" build 2>/dev/null || true
    fi
    return 0
}
preflight_ensure_gate_cli

if should_run ci_static; then
    run_step "ci_static.sh" "ci_static" bash scripts/ci_static.sh
fi
if should_run docs_paths; then
    # v0.9.632：上手文档必须能被照抄执行（路径/链接/命令名）。1s 级，独立成步而不是塞进
    # ci_static，是为了坏文档时一眼看出「是文档错了」而不是「代码守卫挂了一堆」。
    run_step "check_docs_paths.sh" "docs_paths" bash scripts/check_docs_paths.sh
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

# v0.9.558：C++ 单测此前不在门禁里（第 4 步只跑 Python unittest），
# 改 cpp/ 后「PREFLIGHT OK」可能一条 C++ 断言都没跑过。补一步：chroot 内编译+运行 quick_input_test。
if should_run cpp_unit_tests; then
    run_step "cpp_unit_test.sh (quick_input_test)" "cpp_unit_tests" \
        bash scripts/cpp_unit_test.sh
fi

# v0.9.646 系列：内存安全此前不在门禁里——sanitizer_test.sh 只被 release_check.sh 调，
# 日常 preflight 从不跑；而这个脚本在无 /proc 的 chroot 里曾经把 ASan 整块丢掉（已修）。
# 只接「单测」那一半：CLI 那半要 cmake 重编 CLI，约 3-5 分钟，留在 release_check。
if should_run sanitizer_unit; then
    run_step "sanitizer_test.sh (ASan/UBSan 单测)" "sanitizer_unit" \
        bash scripts/sanitizer_test.sh
fi

# v0.9.559：addon 编译此前不在门禁内（宿主无 fcitx5 头，改 addon 只能靠 grep 守卫）。
if should_run addon_build; then
    run_step "addon_build_test.sh (fcitx5 addon)" "addon_build" \
        bash scripts/addon_build_test.sh
fi

# v0.9.565：chroot 内跑 --check-install，断言「装齐」（数据/词典/addon/补充词库/重排模型）。
# v0.9.568：addon_build 只证明「编得出」，这里真的把 fcitx5 起起来验「加载得上」。
# 依赖 addon_build 刚产出的 /tmp/addon_build_ci/libpinyinime.so，所以排在它后面。
if should_run addon_smoke; then
    run_step "addon_runtime_smoke.sh (fcitx5 loads addon)" "addon_smoke" \
        bash scripts/addon_runtime_smoke.sh
fi

if should_run install_selftest; then
    run_step "install_selftest.sh (--check-install)" "install_selftest" \
        bash scripts/install_selftest.sh
fi

# v0.9.560：探针夹具（C 方案）。符号名/路径/dlopn 任一环错了，探针只会「静默不写 gate」，
# 以前门禁看到的是「无数据」，分不清是谁坏。
if should_run probe_fixture; then
    run_step "test_latency_probe.sh (probe fixture)" "probe_fixture" \
        bash scripts/test_latency_probe.sh
fi

# v0.9.387：chroot 快照分支此前默认用 /src + /tmp/build/pinyin_ime_cli，那份实测停在 0.9.343（12-07），
# 「preflight 全绿」验的是四天前的代码与旧用例。现在默认用 rebuild_gate_cli.sh 维护的 /src347，
# 跑前先把用例/期望/补充词典按 md5 对齐仓库，并断言 chroot 内 CLI 版本等于 VERSION（不等就报错，不静默测旧代码）。
bench_snapshot_chroot() {
    local chroot="$1" chroot_repo="$2" chroot_cli="$3"
    local -a states=()
    local f host_md5 ch_md5 ver want
    for f in bench/snapshots/cli_cases.txt bench/snapshots/cli_expected.tsv data/lexicon.txt; do
        [ -f "$ROOT/$f" ] || { logf '!! 缺仓库文件 %s\n' "$f"; return 2; }
        host_md5=$(md5sum "$ROOT/$f" | cut -d' ' -f1)
        ch_md5=$(sudo -n chroot "$chroot" md5sum "$chroot_repo/$f" 2>/dev/null | cut -d' ' -f1)
        if [ "$host_md5" = "$ch_md5" ]; then
            states+=("$(basename "$f") same")
        else
            if ! sudo -n install -m 644 "$ROOT/$f" "$chroot/$chroot_repo/$f"; then
                logf '!! 无法把 %s 同步进 chroot\n' "$f"
                return 2
            fi
            states+=("$(basename "$f") updated")
        fi
    done
    logf 'SNAPSHOT SYNC | %s\n' "${states[*]}"

    want=$(tr -d '[:space:]' < "$ROOT/VERSION")
    ver=$(sudo -n chroot "$chroot" "$chroot_cli" --version 2>/dev/null \
        | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)
    if [ "$ver" != "$want" ]; then
        logf '!! chroot 快照会测旧代码：CLI %s != VERSION %s\n' "${ver:-未知}" "$want"
        logf '!! 先跑 bash scripts/rebuild_gate_cli.sh，再重跑 preflight\n'
        return 2
    fi
    logf 'SNAPSHOT CLI | %s = VERSION | %s:%s\n' "$ver" "$chroot" "$chroot_cli"

    sudo -n chroot "$chroot" /bin/bash -lc \
        "cd $chroot_repo && exec env CLI=$chroot_cli bash scripts/cli_snapshot_test.sh"
}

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
        BENCH_CHROOT_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
        BENCH_CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"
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
            BENCH_CMD=(bench_snapshot_chroot "$BENCH_CHROOT" "$BENCH_CHROOT_REPO" "$BENCH_CHROOT_CLI")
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

# v0.9.392：PEAK30 接进 preflight 第 6 步。此前它默认 chroot /tmp/build/pinyin_ime_cli（实测 0.9.338，
# 53 个版本前），且没人跑——和 0.9.387 修掉的「preflight 测四天前代码」是同一个病。现在二进制必须
# 等于 VERSION、数据 md5 必须等于快照指纹（chroot 分支用 strict），30 条高频短语每次提交都验。
if should_run peak30; then
    if [ "$SKIP_BENCH" -eq 1 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] peak30 ===\n' "$step" "$TOTAL"
        logf 'SKIP: --skip-bench\n'
        record_step "peak30" 1 0 1
        logf '=== [%d/%d] peak30 SKIP (--skip-bench, 0s) ===\n' "$step" "$TOTAL"
    else
        PEAK_NATIVE="${PINYIN_IME_BENCH_CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
        PEAK_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
        PEAK_CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"
        CI_NO_CHROOT=0
        if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ]; then
            CI_NO_CHROOT=1
        fi
        PEAK_CMD=()
        PEAK_SKIP=0
        if [ -x "$PEAK_NATIVE" ] && "$PEAK_NATIVE" --version >/dev/null 2>&1; then
            # CI/本机原生 CLI：数据由 runner 的 libime 提供，只做指纹标注（不一致会打 data mismatch）。
            PEAK_CMD=(env CLI="$PEAK_NATIVE" PEAK30_DATA=reference bash scripts/peak30.sh)
        elif [ "$CI_NO_CHROOT" -eq 1 ]; then
            step=$((step + 1))
            logf '\n=== [%d/%d] peak30 ===\n' "$step" "$TOTAL"
            logf 'SKIP: CI 无可用原生 CLI，跳过 peak30（不尝试 chroot）\n'
            record_step "peak30" 1 0 1
            PEAK_SKIP=1
            logf '=== [%d/%d] peak30 SKIP (CI no native CLI, 0s) ===\n' "$step" "$TOTAL"
        elif [ -x "$PEAK_CHROOT$PEAK_CHROOT_CLI" ]; then
            logf 'INFO: 宿主 CLI 不可执行，peak30 走 chroot 真实产物 %s:%s\n' \
                "$PEAK_CHROOT" "$PEAK_CHROOT_CLI"
            # strict：数据由我们自己显式钉进 chroot 参考 libime，指纹不符就是环境坏了。
            PEAK_CMD=(env PINYIN_IME_BENCH_CHROOT="$PEAK_CHROOT" \
                PINYIN_IME_BENCH_CHROOT_CLI="$PEAK_CHROOT_CLI" PEAK30_DATA=strict \
                bash scripts/peak30.sh)
        else
            logf '!! peak30 需要可执行的 CLI（%s），先构建或加 --skip-bench\n' "$PEAK_NATIVE"
            PEAK_CMD=(env CLI="$PEAK_NATIVE" bash scripts/peak30.sh)
        fi
        if [ "$PEAK_SKIP" -eq 0 ]; then
            run_step "peak30" "peak30" "${PEAK_CMD[@]}"
        fi
    fi
fi

# v0.9.549：第 7 步——批处理路径与 stdin 路径 top1 一致性。
# 0.9.547 把重排只加进 batch 块，PEAK30（走 batch）全绿而用户走的 stdin 完全没生效；
# 本轮脚本又抓出「数字+量词」在 batch 段被吃掉。这条守卫就是防同类漏洞。
if should_run path_consistency; then
    if [ "$SKIP_BENCH" -eq 1 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] path consistency ===\n' "$step" "$TOTAL"
        logf 'SKIP: --skip-bench\n'
        record_step "path_consistency" 1 0 1
        logf '=== [%d/%d] path consistency SKIP (--skip-bench, 0s) ===\n' "$step" "$TOTAL"
    else
        PC_NATIVE="${PINYIN_IME_BENCH_CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
        PC_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
        PC_CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"
        PC_CMD=()
        PC_SKIP=0
        if [ -x "$PC_NATIVE" ] && "$PC_NATIVE" --version >/dev/null 2>&1; then
            PC_CMD=(env CLI="$PC_NATIVE" bash scripts/path_consistency_test.sh)
        elif [ -x "$PC_CHROOT$PC_CHROOT_CLI" ]; then
            logf 'INFO: 宿主 CLI 不可执行，path consistency 走 chroot 真实产物 %s:%s\n' \
                "$PC_CHROOT" "$PC_CHROOT_CLI"
            PC_CMD=(env PINYIN_IME_BENCH_CHROOT="$PC_CHROOT" \
                PINYIN_IME_BENCH_CHROOT_CLI="$PC_CHROOT_CLI" \
                bash scripts/path_consistency_test.sh)
        else
            logf '!! path consistency 需要可执行的 CLI（%s），先构建或加 --skip-bench\n' "$PC_NATIVE"
            PC_SKIP=1
            record_step "path_consistency" 1 0 1
        fi
        if [ "$PC_SKIP" -eq 0 ]; then
            run_step "path consistency" "path_consistency" "${PC_CMD[@]}"
        fi
    fi
fi

# v0.9.582：第 13 步——四通道文件集合矩阵的**自测**（不依赖真实产物）。
# 矩阵脚本的默认结局是 OK，一个永远 OK 的比较器比没有更糟；
# 这一步用假包做负对照，确保它在真缺文件时确实会 FAIL。
if should_run file_matrix_self_test; then
    run_step "file matrix self test" "file_matrix_self_test" bash scripts/test_file_matrix.sh
fi

# v0.9.585：第 16 步——便携 runtime tar 的「解 → 装 → 能用 → 卸」闭环。
# 四通道里 tar 以前只被矩阵核了文件清单；install.sh 写错、装完 --check-install 报红、
# uninstall.sh 误删 libime 共享数据，这三种都测不出来。产物不存在就 SKIP（不是 FAIL）：
# 打包本身是另一条线（build_packages.sh runtime），不该让「没打包」把门禁染红。
if should_run tar_smoke; then
    TAR_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    TAR_CHROOT_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    TAR_VER=$(tr -d '[:space:]' < "$ROOT/VERSION")
    TAR_HAVE=""
    if [ -f "$TAR_CHROOT$TAR_CHROOT_REPO/VERSION" ] \
        && sudo -n chroot "$TAR_CHROOT" test -f "$TAR_CHROOT_REPO/dist/pinyin-ime-runtime-$TAR_VER-x86_64.tar.gz" 2>/dev/null; then
        TAR_HAVE="$TAR_CHROOT:$TAR_CHROOT_REPO/dist/pinyin-ime-runtime-$TAR_VER-x86_64.tar.gz"
    fi
    if [ -z "$TAR_HAVE" ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] tar smoke ===\n' "$step" "$TOTAL"
        logf 'SKIP: chroot 内没有 %s 版 runtime tar（先 bash scripts/build_packages.sh runtime）\n' "$TAR_VER"
        record_step "tar_smoke" 1 0 1
        logf '=== [%d/%d] tar smoke SKIP (no artifact, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "tar_smoke.sh (便携包 解->装->能用->卸)" "tar_smoke" \
            sudo -n chroot "$TAR_CHROOT" /bin/bash -lc "cd $TAR_CHROOT_REPO && exec bash packaging/tar_smoke.sh"
    fi
fi

# v0.9.591：第 15 步——share dir 三级解析（env → lm 路径反推 → 默认）的语义核对。
# 0.9.590 引入的反推逻辑此前只被 tar_smoke 间接覆盖（要先真打一个 tar），
# 而它决定「多套安装并存时判定落到谁身上」，值得用假前缀直测四条。
if should_run share_dir; then
    SD_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    SD_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    SD_OK=0
    [ -x "$SD_CHROOT$SD_REPO/cpp/build/pinyin_ime_cli" ] && SD_OK=1
    if [ "$SD_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] share dir probe ===\n' "$step" "$TOTAL"
        logf 'SKIP: chroot 内没有可执行 CLI（先 bash scripts/rebuild_gate_cli.sh）\n'
        record_step "share_dir" 1 0 1
        logf '=== [%d/%d] share dir probe SKIP (no CLI, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "test_share_dir_probe.sh (share dir 三级解析)" "share_dir" \
            sudo -n chroot "$SD_CHROOT" /bin/bash -lc "cd $SD_REPO && exec bash scripts/test_share_dir_probe.sh"
    fi
fi

# v0.9.587：第 14 步——addon 探测「先认自己这一套，再认系统」的语义核对。
# 0.9.585 修的是真 bug（非默认前缀时拿系统那份冒充自己、给出假 ok），
# 但那段逻辑此前只被 tar_smoke 间接覆盖（必须先真打一个 tar）。这里用假前缀直接钉住。
if should_run addon_prefix; then
    AP_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    AP_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    AP_OK=0
    [ -x "$AP_CHROOT$AP_REPO/cpp/build/pinyin_ime_cli" ] && AP_OK=1
    if [ "$AP_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] addon prefix probe ===\n' "$step" "$TOTAL"
        logf 'SKIP: chroot 内没有可执行 CLI（先 bash scripts/rebuild_gate_cli.sh）\n'
        record_step "addon_prefix" 1 0 1
        logf '=== [%d/%d] addon prefix probe SKIP (no CLI, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "test_addon_prefix_probe.sh (addon 探测语义 + 负对照)" "addon_prefix" \
            sudo -n chroot "$AP_CHROOT" /bin/bash -lc "cd $AP_REPO && exec bash scripts/test_addon_prefix_probe.sh --selftest"
    fi
fi

# v0.9.596：可选步骤——三通道冒烟。默认不跑（5–10 分钟，且要动 chroot 里的 dpkg 包）。
# 触发方式：--with-packages，或 --only all_smoke。
# 为什么值得接进门禁：0.9.595 的两个真 bug（默认装到 / 失败、清单漏收 etc）都是靠这类
# 「真装真卸」的脚本才暴露的，而它们此前游离在门禁之外，只能靠人记得手跑。
if should_run all_smoke; then
    AS_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    if [ ! -d "$AS_CHROOT" ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] all smoke ===\n' "$step" "$TOTAL"
        logf 'SKIP: 缺 chroot %s\n' "$AS_CHROOT"
        record_step "all_smoke" 1 0 1
        logf '=== [%d/%d] all smoke SKIP (no chroot, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "all_smoke.sh (tar/rpm/deb 三通道)" "all_smoke" \
            env CHROOT="$AS_CHROOT" bash packaging/all_smoke.sh
        # v0.9.617：all_smoke 的 deb 通道现在自己就会「全新首装 + 用这份包跑 20 条真实输入」
        # （--clean --reuse --perf）。它跑绿了，下面 deb_perf 就没必要再装一次同样的包、
        # 再跑一遍同样的回归（约 105s）。记下结果，供后面决定是否跳过。
        # run_step 失败会直接 finish 退出，能走到这里就是成功。
        AS_OK=1
    fi
fi

# v0.9.614：可选步骤——装配发布目录。放在 all_smoke 之后：deb 通道刚把当前版本的 deb 建好
# （在 chroot /tmp/debbuild），rpm/runtime 也已在 dist，正好一起装进 release/<ver>/。
# 为什么值得进门禁：release/ 曾从 0.9.252 一路断更 361 个版本——门禁天天绿，可用户没有可下载的新包。
# 本步骤只做「搬 + 核对 + 生成 SHA256SUMS」，约 5s；产物缺失时 make_release_dir.sh 会以退出码 2 说明缺哪枚。
if should_run release_dir; then
    run_step "make_release_dir.sh (release/<ver> + sha256sum -c)" "release_dir" \
        bash -c 'set -e; _RL=$(mktemp "${TMPDIR:-/tmp}/release-dir.XXXXXX"); bash scripts/make_release_dir.sh >"$_RL" 2>&1 || { tail -20 "$_RL"; rm -f "$_RL"; exit 2; }; rm -f "$_RL"; v=$(tr -d "[:space:]" < VERSION); cd "release/$v"; sha256sum -c SHA256SUMS'
fi

# v0.9.644：可选步骤——三条通道的二进制必须同源。
# 此前 deb 与 rpm/tar 是两套编译（hardening=+all vs 裸 cmake），同一版本 so 差 251KB、strip 状态都不同：
# 用户混装时包管理器互报 md5 不符，从 tar/rpm 装的人也拿不到 FORTIFY / stack-protector。
# 这条断言把「同源」钉成门槛，守的是 build_packages.sh 的 PAYLOAD_FROM_DEB。
# 排在 release_dir 之后：那时 release/<ver> 四件产物齐全；两个 deb 在 chroot 的 /tmp/debbuild。
if should_run channel_consistency; then
    CC_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    CC_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    CC_VER="$(tr -d '[:space:]' < VERSION)"
    CC_OK=1; CC_WHY=""
    if [ ! -d "$CC_CHROOT" ]; then
        CC_OK=0; CC_WHY="缺 chroot $CC_CHROOT"
    elif ! command -v dpkg-deb >/dev/null 2>&1; then
        CC_OK=0; CC_WHY="本机缺 dpkg-deb"
    else
        sudo -n mkdir -p "$CC_CHROOT$CC_REPO/release/$CC_VER" >/dev/null 2>&1 || true
        for _f in "$CC_CHROOT/tmp/debbuild/pinyin-ime_${CC_VER}-1_amd64.deb" \
                  "$CC_CHROOT/tmp/debbuild/pinyin-ime-cli_${CC_VER}-1_amd64.deb" \
                  "$CC_CHROOT$CC_REPO/dist/pinyin-ime-${CC_VER}-1.x86_64.rpm" \
                  "$CC_CHROOT$CC_REPO/dist/pinyin-ime-runtime-${CC_VER}-x86_64.tar.gz"; do
            if [ ! -f "$_f" ]; then
                CC_OK=0; CC_WHY="缺产物 $(basename "$_f")（先跑 scripts/build_channels.sh）"; break
            fi
            sudo -n cp -f "$_f" "$CC_CHROOT$CC_REPO/release/$CC_VER/" >/dev/null 2>&1 || true
        done
    fi
    if [ "$CC_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] channel consistency ===\n' "$step" "$TOTAL"
        logf 'SKIP: %s\n' "$CC_WHY"
        record_step "channel_consistency" 1 0 1
        logf '=== [%d/%d] channel consistency SKIP (no artifacts, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "channel_consistency_smoke.sh (三条通道二进制同源)" "channel_consistency" \
            sudo -n chroot "$CC_CHROOT" /bin/bash -lc \
            "cd $CC_REPO && env VERSION_OVERRIDE=$CC_VER bash packaging/channel_consistency_smoke.sh"
    fi
fi

# v0.9.616：可选步骤——「装出来的 addon」也要能测到性能。
# 0.9.615 踩过的坑：打包默认链接选项 -Wl,-Bsymbolic-functions 打死 LD_PRELOAD 探针，
# 现象是「功能 20/20 全对、延迟永远 0 样本」，所有功能型冒烟都绿着，只有性能门是空的。
# 本步骤真装两枚 deb → 用装出来的 .so 跑 20 条真实输入 → 断言 gate 样本 > 0 且 perf_gate 通过。
# 必须排在 all_smoke 之后（deb 要现建）、longspan 之前（longspan 会 purge/重装 dpkg 包）。
if should_run deb_perf; then
    DP_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    if [ ! -d "$DP_CHROOT" ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] deb perf smoke ===\n' "$step" "$TOTAL"
        logf 'SKIP: 缺 chroot %s\n' "$DP_CHROOT"
        record_step "deb_perf" 1 0 1
        logf '=== [%d/%d] deb perf smoke SKIP (no chroot, 0s) ===\n' "$step" "$TOTAL"
    elif [ "${AS_OK:-0}" = 1 ]; then
        # 同一轮里 all_smoke 已经把「装出来的 addon」跑过 20 条真实输入并通过（断言完全相同：
        # gate 样本 > 0、功能 20/20、perf_gate、addon 来自 /usr/lib）。重复装包只是多烧时间，
        # 不是多一层证据 —— 所以这里如实记 skip 并说明被谁覆盖，而不是假装又跑了一遍。
        step=$((step + 1))
        logf '\n=== [%d/%d] deb perf smoke ===\n' "$step" "$TOTAL"
        logf 'SKIP: 已由本轮 all_smoke 的 deb 通道覆盖（--clean --reuse --perf，同一份包同一套断言）\n'
        record_step "deb_perf" 1 0 1
        logf '=== [%d/%d] deb perf smoke SKIP (covered by all_smoke, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "deb_perf_smoke.sh (装出来的 addon 跑 20 条真实输入)" "deb_perf" \
            env CHROOT="$DP_CHROOT" bash packaging/deb_perf_smoke.sh
    fi
fi

# v0.9.596：可选步骤——长跨度升级（release/0.9.243 → 当前版，chroot 内真装到 /usr）。
# 它会临时 purge/重装 chroot 里的 dpkg 包，因此必须排在 all_smoke 之后（deb 步骤先跑完），
# 且默认关闭。脚本内部用 trap 复原 dpkg 包。
if should_run longspan; then
    LS_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    LS_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    LS_OK=1
    [ -f "$LS_CHROOT$LS_REPO/packaging/longspan_upgrade.sh" ] || LS_OK=0
    [ -f "$LS_CHROOT$LS_REPO/release/0.9.243/pinyin-ime-runtime-0.9.243-x86_64.tar.gz" ] || LS_OK=0
    if [ "$LS_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] longspan upgrade ===\n' "$step" "$TOTAL"
        logf 'SKIP: chroot 内缺 longspan 脚本或 release/0.9.243 老包（先同步源码与老包）\n'
        record_step "longspan" 1 0 1
        logf '=== [%d/%d] longspan upgrade SKIP (no seed, 0s) ===\n' "$step" "$TOTAL"
    else
        # 先把当前源码同步进去（longspan 要用最新的 install.sh / 清单逻辑）
        sudo -n rsync -a --delete --exclude '.git' --exclude 'cpp/build' \
            --exclude 'fcitx5-addon/build' --exclude 'dist' --exclude 'release' \
            "$ROOT/" "$LS_CHROOT$LS_REPO/" >/dev/null 2>&1 || true
        run_step "longspan_upgrade.sh (0.9.243 -> 当前版)" "longspan" \
            sudo -n chroot "$LS_CHROOT" /bin/bash -lc \
            "cd $LS_REPO && exec bash packaging/longspan_upgrade.sh"
    fi
fi


# v0.9.638：可选步骤——目录归属（系统包已占着目录时，卸便携包不许误删别人的目录与文件）。
# 0.9.637 给 uninstall.sh 加的「真装到 / 时 dpkg/rpm 占用的目录不动」保护一直没被单独验过：
# tar_smoke 用 DESTDIR 装到临时前缀，那里没有包数据库，整段 guard 被跳过；发布页复验验的是
# 官方包自己的装卸，没有「系统包已占用」这个前提。现实里这个前提很常见（先装仓库 deb、
# 再用便携包覆盖装一遍），一旦误删 /usr/share/libime 这类别人的目录就是把系统搞坏。
# 必须排在 longspan 之后：两者都真装到 chroot /usr，脚本自带 dpkg 复原。
if should_run dir_claim; then
    DC_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    DC_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    DC_VER="$(tr -d '[:space:]' < VERSION)"
    DC_SRC="$ROOT/release/$DC_VER"
    DC_OK=1; DC_WHY=""
    # v0.9.641：产物名从 packaging/release_artifacts.list 取。此前这里与 DC_NAMES、
    # make_release_dir 的同步循环、两个夹具各写一份，加附件要改六处、漏一处就静默 SKIP。
    DC_NAMES=()
    while IFS= read -r _dcn; do
        [ -n "$_dcn" ] && DC_NAMES+=("$_dcn")
    done < <(VERSION="$DC_VER" bash -c 'source "$1/scripts/lib_release_artifacts.sh"; printf "%s\n" "${RA_NAMES[@]}"' _ "$ROOT" 2>/dev/null)
    if [ "${#DC_NAMES[@]}" -eq 0 ]; then
        DC_OK=0; DC_WHY="读不到产物清单（packaging/release_artifacts.list 为空或不可读）"
    elif [ ! -d "$DC_CHROOT" ]; then
        DC_OK=0; DC_WHY="缺 chroot $DC_CHROOT"
    else
        for _dcn in "${DC_NAMES[@]}"; do
            [ -f "$DC_SRC/$_dcn" ] || { DC_OK=0; DC_WHY="缺 release/$DC_VER 的 $_dcn（先跑 release_dir 步骤）"; break; }
        done
    fi
    if [ "$DC_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] dir claim smoke ===\n' "$step" "$TOTAL"
        logf 'SKIP: %s\n' "$DC_WHY"
        record_step "dir_claim" 1 0 1
        logf '=== [%d/%d] dir claim smoke SKIP (no seed, 0s) ===\n' "$step" "$TOTAL"
    else
        # v0.9.640：产物同步点收进 make_release_dir.sh（装配成功即写进 chroot 的 release/<ver>/）。
        # 这里不再四条 install -D 硬搬，而是「先核对、缺了才补搬、补完仍缺就 FAIL」：
        # 四条硬搬的毛病不是多几行，而是**少一条就静默 SKIP**——门禁绿着、夹具其实没跑，
        # 0.9.638 首次接入时就是这样。现在缺产物会明确打 WARN + 补搬，补不上就报红。
        dc_missing=""
        for n in "${DC_NAMES[@]}"; do
            sudo -n test -f "$DC_CHROOT$DC_REPO/release/$DC_VER/$n" || dc_missing="$dc_missing $n"
        done
        if [ -n "$dc_missing" ]; then
            logf 'WARN: chroot 缺 release/%s 产物:%s（release_dir 应已同步，说明同步没生效）→ 从本机 release 补搬\n' "$DC_VER" "$dc_missing"
            for n in $dc_missing; do
                sudo -n install -D -m 644 "$DC_SRC/$n" "$DC_CHROOT$DC_REPO/release/$DC_VER/$n" >/dev/null 2>&1 || true
            done
            dc_still=""
            for n in $dc_missing; do
                sudo -n test -f "$DC_CHROOT$DC_REPO/release/$DC_VER/$n" || dc_still="$dc_still $n"
            done
            if [ -n "$dc_still" ]; then
                # 与前段「缺产物」不同：这里是 --with-packages 全链里 release_dir 之后的硬失败，
                # 不该再 SKIP（那正是 0.9.638 静默不跑的老毛病）。按 run_step 的失败口径收尾。
                step=$((step + 1))
                logf '\n=== [%d/%d] dir claim smoke ===\n' "$step" "$TOTAL"
                logf 'FAIL: chroot 内仍缺产物:%s（无法建立夹具前提）\n' "$dc_still"
                record_step "dir_claim" 0 0 0
                FAILED_STEP="dir_claim"
                FAILED_RC=2
                printf '\nPREFLIGHT FAIL: dir claim smoke (chroot 缺产物, exit 2, 0s)\n' >&2
                finish
            fi
        fi
        if [ "$DC_OK" -eq 1 ]; then
            # 先同步当前源码（要用最新的 install.sh / uninstall.sh 逻辑）
            sudo -n rsync -a --delete --exclude '.git' --exclude 'cpp/build' \
                --exclude 'fcitx5-addon/build' --exclude 'dist' --exclude 'release' \
                "$ROOT/" "$DC_CHROOT$DC_REPO/" >/dev/null 2>&1 || true
            # v0.9.639：两侧都跑。dpkg 侧与 rpm 侧的分支在 uninstall.sh 里是「先 dpkg -S 再 rpm -qf」，
            # 所以 rpm 侧夹具必须先把 dpkg 两个包卸掉，否则永远命中 dpkg 分支——测了但没测到。
            run_step "dir_claim_smoke.sh + rpm_dir_claim_smoke.sh (系统包占目录时卸便携包)" "dir_claim" \
                sudo -n chroot "$DC_CHROOT" /bin/bash -lc \
                "cd $DC_REPO && env VERSION_OVERRIDE=$DC_VER bash packaging/dir_claim_smoke.sh && \
                 env VERSION_OVERRIDE=$DC_VER bash packaging/rpm_dir_claim_smoke.sh"
        fi
    fi
fi


# v0.9.642：可选步骤——混合安装（先 apt 装官方包，再用便携包覆盖装到 /）。
# 为什么必须单独验：这是最常见的用户路径之一（apt 装过、后来直接下 tar 覆盖），
# 而 0.9.638-0.9.641 只验了「占着目录时卸便携包不许误删」，没验过混合态本身：
# 混装后还能不能用、卸掉便携包算不算回到官方包。实测结论（见 mixed_install_smoke.sh 头注释）：
# 混装可用；dpkg -V 报内容不符但无 missing；**卸载 ≠ 回到官方包**（二进制仍是便携版内容，
# dpkg -l 与 --version 会打架）；重装一次官方包即恢复。
# 必须排在 dir_claim 之后：两者都真装 /usr，本步骤自带清场与复原（trap EXIT）。
if should_run mixed_install; then
    MI_CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
    MI_REPO="${PINYIN_IME_BENCH_CHROOT_REPO:-/src347}"
    MI_VER="$(tr -d '[:space:]' < VERSION)"
    MI_SRC="$ROOT/release/$MI_VER"
    MI_OK=1; MI_WHY=""
    MI_NAMES=()
    while IFS= read -r _min; do [ -n "$_min" ] && MI_NAMES+=("$_min"); done < <(VERSION="$MI_VER" bash -c 'source "$1/scripts/lib_release_artifacts.sh"; printf "%s\n" "${RA_NAMES[@]}"' _ "$ROOT" 2>/dev/null)
    if [ "${#MI_NAMES[@]}" -eq 0 ]; then
        MI_OK=0; MI_WHY="读不到产物清单（packaging/release_artifacts.list）"
    elif [ ! -d "$MI_CHROOT" ]; then
        MI_OK=0; MI_WHY="缺 chroot $MI_CHROOT"
    elif [ ! -f "$ROOT/release/0.9.243/pinyin-ime_0.9.243_amd64.deb" ]; then
        MI_OK=0; MI_WHY="缺官方旧版包 release/0.9.243/pinyin-ime_0.9.243_amd64.deb"
    elif [ ! -f "$ROOT/release/0.9.243/pinyin-ime-0.9.243-1.x86_64.rpm" ]; then
        MI_OK=0; MI_WHY="缺官方旧版 rpm release/0.9.243/pinyin-ime-0.9.243-1.x86_64.rpm"
    else
        for _min in "${MI_NAMES[@]}"; do
            [ -f "$MI_SRC/$_min" ] || { MI_OK=0; MI_WHY="缺 release/$MI_VER 的 $_min（先跑 release_dir 步骤）"; break; }
        done
    fi
    if [ "$MI_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] mixed install smoke ===\n' "$step" "$TOTAL"
        logf 'SKIP: %s\n' "$MI_WHY"
        record_step "mixed_install" 1 0 1
        logf '=== [%d/%d] mixed install smoke SKIP (no seed, 0s) ===\n' "$step" "$TOTAL"
    else
        # 把当前源码与 release 产物同步进 chroot（夹具要用最新的 install.sh/uninstall.sh 与三件产物）
        sudo -n rsync -a --delete --exclude '.git' --exclude 'cpp/build' \
            --exclude 'fcitx5-addon/build' --exclude 'dist' --exclude 'release' \
            "$ROOT/" "$MI_CHROOT$MI_REPO/" >/dev/null 2>&1 || true
        sudo -n mkdir -p "$MI_CHROOT$MI_REPO/release/$MI_VER" >/dev/null 2>&1 || true
        sudo -n mkdir -p "$MI_CHROOT$MI_REPO/release/0.9.243" >/dev/null 2>&1 || true
        sudo -n cp -f "$ROOT/release/0.9.243/pinyin-ime_0.9.243_amd64.deb" \
            "$MI_CHROOT$MI_REPO/release/0.9.243/" >/dev/null 2>&1 || true
        sudo -n cp -f "$ROOT/release/0.9.243/pinyin-ime-0.9.243-1.x86_64.rpm" \
            "$MI_CHROOT$MI_REPO/release/0.9.243/" >/dev/null 2>&1 || true
        for _min in "${MI_NAMES[@]}"; do
            sudo -n test -f "$MI_CHROOT$MI_REPO/release/$MI_VER/$_min" && continue
            sudo -n install -D -m 644 "$MI_SRC/$_min" "$MI_CHROOT$MI_REPO/release/$MI_VER/$_min" >/dev/null 2>&1 || true
        done
        # 两侧都跑：dpkg 通道（apt 装过再便携覆盖）与 rpm 通道（rpm 装过再便携覆盖）。
        # 两者校验语义不同（rpm -V 会混进依赖噪声、会报 %doc/%config），口径各自独立，
        # 详见两个夹具脚本的头注释。任一失败即本步骤失败。
        run_step "mixed_install_smoke.sh + rpm_mixed_install_smoke.sh (dpkg/rpm 两侧混合态)" "mixed_install" \
            sudo -n chroot "$MI_CHROOT" /bin/bash -lc \
            "cd $MI_REPO && env VERSION_OVERRIDE=$MI_VER bash packaging/mixed_install_smoke.sh && env VERSION_OVERRIDE=$MI_VER bash packaging/rpm_mixed_install_smoke.sh"
    fi
fi


# v0.9.618：可选步骤——7 客户端真实应用矩阵。
# 为什么必须进门禁：这份矩阵从 0.9.243 起就一直「游离在门禁之外」，于是四个版本号过去没人重跑，
# 而它覆盖的正是「输入法在终端/浏览器/Electron 里到底能不能打中文」这件用户最关心的事。
# 本轮首次重跑发现三条环境问题（HOME 不可写、XDG_RUNTIME_DIR 不存在、idle 判定竞态），都已修；
# 只有让它默认跟着 --with-packages 跑，才不会又静默漂走。
# v0.9.625：用发布页上的包（不是本机构建产物）走一遍用户路径。
# 这是唯一能暴露「上传错包 / 漏传附件 / SHA 与内容不符」的步骤：下载 → sha256 → dpkg 真装 →
# --check-install → 3 条拼音上屏。代价是一次下载 + 一次真装，故放在可选步骤里。
if should_run release_artifacts; then
    run_step "verify_release_artifacts.sh (发布页包可用性)" "release_artifacts" \
        sudo -n env VERIFY_DL_USER="${SUDO_USER:-}" \
        bash scripts/verify_release_artifacts.sh
fi


if should_run real_app_matrix; then
    RAM_ROOT="${REAL_APP_ROOT:-${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}}"
    RAM_PROOT="${PROOT_BIN:-}"
    if [ -z "$RAM_PROOT" ]; then
        for c in proot55 /tmp/proot55 proot; do
            if command -v "$c" >/dev/null 2>&1; then RAM_PROOT=$(command -v "$c"); break; fi
        done
    fi
    # v0.9.619：这段原来的判定写错了——`[ "$RAM_OK" -eq 1 ] && RAM_WHY="缺 chroot"` 会无条件
    # 把 RAM_WHY 写成「缺 chroot」，且「缺 proot」时 RAM_OK 仍是 1，于是照样去跑脚本、拿到
    # exit 2 被记成 PREFLIGHT FAIL。矩阵缺的是**外部二进制**（1.8MB 的 proot 5.5），
    # 不是产品坏了，必须如实 SKIP 并给出可复制的修法。
    RAM_OK=1
    RAM_WHY=""
    if [ ! -d "$RAM_ROOT" ]; then
        RAM_OK=0
        RAM_WHY="缺 chroot $RAM_ROOT"
    elif [ -z "$RAM_PROOT" ]; then
        RAM_OK=0
        RAM_WHY="缺 proot 5.5（Electron 需要 clone3）：curl -L -o /tmp/proot55 https://github.com/proot-me/proot/releases/download/v5.5.0/proot && chmod +x /tmp/proot55"
    elif ! "$RAM_PROOT" --version 2>&1 | grep -q 'v5\.5'; then
        RAM_OK=0
        RAM_WHY="$(basename "$RAM_PROOT") 不是 proot 5.5（Electron 需要 clone3）"
    fi
    if [ "$RAM_OK" -eq 0 ]; then
        step=$((step + 1))
        logf '\n=== [%d/%d] real app matrix ===\n' "$step" "$TOTAL"
        logf 'SKIP: %s\n' "${RAM_WHY:-环境不齐}"
        record_step "real_app_matrix" 1 0 1
        logf '=== [%d/%d] real app matrix SKIP (env, 0s) ===\n' "$step" "$TOTAL"
    else
        run_step "run_real_app_matrix_proot.sh (7 客户端真实输入矩阵)" "real_app_matrix" \
            sudo -n env REAL_APP_ROOT="$RAM_ROOT" PROOT_BIN="$RAM_PROOT" \
            bash scripts/run_real_app_matrix_proot.sh
    fi
fi

finish
