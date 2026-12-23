#!/bin/bash
# sanitizer_test.sh — ASan/UBSan 检查（v0.9.192）
#
# 项目此前从未跑过内存/未定义行为检查：长句、异常输入、超大输入下的越界
# 只能靠运气。这里用 ASan+UBSan 编译单测并运行；--cli 额外跑 CLI 批处理。
#
# 注意: libime 是第三方动态库，leak 检测会报它的长期缓存，故 detect_leaks=0，
#       只关注越界/悬垂指针（ASan）与 UB（UBSan）。
#
# 用法:
#   bash scripts/sanitizer_test.sh          # 单测
#   bash scripts/sanitizer_test.sh --cli    # 单测 + CLI（需 libime）
set -uo pipefail
# v0.9.621：本脚本原先那批固定名 /tmp 日志改成本次运行私有目录。/tmp 带 sticky 位，且本机 root 缺
# CAP_DAC_OVERRIDE——sudo 跑过门禁后普通用户写不进（反向亦然），重定向失败会被记成断言失败，
# 还会 tail 出上一轮旧日志（0.9.619 就因此出现过假的性能回归）。
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/sanitizer.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
CXX="${CXX:-g++}"
# 环境能力探测（v0.9.646 修正）：判据从「有没有 /proc」改成「ASan 能不能真的抓到越界」。
#
# 原来的判据是错的：需要 /proc 的只是 **LeakSanitizer**，而 leak 检测本来就因 libime 长期缓存
# 关掉了（见文件头 + 下面的 detect_leaks=0）。用 /proc 当判据的后果是——**所有在 chroot 里跑的
# 门禁都白丢 ASan**（越界/悬垂指针一个都不查），只剩 UBSan。而本项目的门禁全在 chroot 里跑。
#
# 实测：chroot（无 /proc）里 ASan 只打一行 "reading executable name failed" 的 WARNING，
# 照样能抓 stack-buffer-overflow。所以改成真实探针：编一个必然越界的程序，期望它报 ASan。
ASAN_OK=0
printf 'int main(void){ int a[2]; a[3] = 7; return a[3]; }\n' > "$_TMPD/asan_probe.c"
if $CXX -fsanitize=address -g -O0 "$_TMPD/asan_probe.c" -o "$_TMPD/asan_probe" >/dev/null 2>&1; then
    if ASAN_OPTIONS=detect_leaks=0 "$_TMPD/asan_probe" >"$_TMPD/asan_probe.log" 2>&1; then
        :   # 探针没崩 = 检测没生效，不能算可用
    elif grep -q "AddressSanitizer" "$_TMPD/asan_probe.log"; then
        ASAN_OK=1
    fi
fi
# ASan 捆绑的 LSan 在无 /proc 的 chroot 里一 fork/起线程就 fatal，连带 ASan 本身的越界检测
# 一起用不成（容器内无 CAP_SYS_ADMIN，挂不了 procfs；也无 docker 可换环境）。用 ASan 官方弱
# 符号钩子 __lsan_is_turned_off 整体关掉 LSan：越界/悬垂照查，只丢泄漏检测（本来就没查）。
LSAN_STUB=""
if [ "$ASAN_OK" = 1 ] && gcc -c -x c scripts/sanitizer_lsan_off.c -o "$_TMPD/lsan_off.o" >/dev/null 2>&1; then
    LSAN_STUB="$_TMPD/lsan_off.o"
fi
if [ "$ASAN_OK" = 1 ] && [ -z "$LSAN_STUB" ]; then
    ASAN_OK=0
    echo "⚠ LSan 关闭钩子编译失败，本环境只能用 UBSan"
fi
if [ "$ASAN_OK" = 1 ]; then
    SAN="-fsanitize=address,undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined $LSAN_STUB"
    SAN_LABEL="ASan + UBSan（LSan 已由钩子关闭）"
else
    SAN="-fsanitize=undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined"
    SAN_LABEL="UBSan-only（ASan 探针未生效，已降级）"
    echo "⚠ ASan 探针未能捕获越界，降级为 UBSan-only（原因见 $_TMPD/asan_probe.log）"
fi
export ASAN_OPTIONS="detect_leaks=0:abort_on_error=0"
export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"
FAIL=0

# 真正的内存/UB 报告长这样；LSan 在无 /proc 的沙箱里初始化失败是「环境不支持」而非缺陷。
REAL_ERR_RE='ERROR: AddressSanitizer|runtime error:'
# 单测跑一次：$1=SAN 标志 $2=标签；返回 0=通过，1=有真实报错，2=构建失败，3=仅 LSan 环境性 fatal
run_unit() {
    local san="$1" tag="$2"
    if ! $CXX -std=c++20 -O1 -g $san -Icpp cpp/quick_input_test.cpp -o "$_TMPD/qt_$tag" >"$_TMPD/build_$tag.log" 2>&1; then
        return 2
    fi
    if "$_TMPD/qt_$tag" >"$_TMPD/run_$tag.log" 2>&1; then
        return 0
    fi
    grep -qE "$REAL_ERR_RE" "$_TMPD/run_$tag.log" && return 1
    grep -q "LeakSanitizer has encountered a fatal error" "$_TMPD/run_$tag.log" && return 3
    return 1
}

echo "=== 单测（$SAN_LABEL）==="
LOG_USED=run_main.log
run_unit "$SAN" main; rc=$?
if [ "$rc" = 3 ] && [ "$ASAN_OK" = 1 ]; then
    # 无 /proc 的沙箱里，多线程程序一启动 LSan 就 fatal（它要读 /proc/self/task 做 StopTheWorld）。
    # 这是环境属性，不是被测代码的问题 → 用 UBSan-only 重编重跑，并在输出里说清丢了哪一半。
    echo "  ⚠ 本环境 LSan 无法初始化（无 /proc），单测回退 UBSan-only（ASan 越界检测本次不可用）"
    run_unit "-fsanitize=undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined" fb; rc=$?
    LOG_USED=run_fb.log
    SAN_LABEL="UBSan-only（LSan 在无 /proc 环境不可初始化）"
fi
case "$rc" in
    0) echo "  ✅ $(grep -E "passed|Results" "$_TMPD/$LOG_USED" | tail -1)" ;;
    2) echo "  ❌ 构建失败"; tail -5 "$_TMPD/build_main.log"; FAIL=1 ;;
    *) echo "  ❌ 运行期报错"; tail -12 "$_TMPD/$LOG_USED"; FAIL=1 ;;
esac

if [ "${1:-}" = "--cli" ]; then
    echo "=== CLI 批处理（$SAN_LABEL）==="
    LIBIME_INC=""
    for d in /usr/include/LibIME /usr/local/include/LibIME; do [ -d "$d" ] && { LIBIME_INC="$d"; break; }; done
    if [ -z "$LIBIME_INC" ]; then
        echo "  ⚠ 缺 libime 头文件，跳过 CLI"; exit "$FAIL"
    fi
    work=$_TMPD/cli
    # LSan 钩子是 .o，C++ 的 -l 传不进去，走链接器旗标
    CLI_LINK_FLAG=""
    [ -n "$LSAN_STUB" ] && CLI_LINK_FLAG="-DCMAKE_EXE_LINKER_FLAGS=$LSAN_STUB"
    cmake -S cpp -B "$work" -DCMAKE_BUILD_TYPE=Debug \
        -DCMAKE_CXX_FLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined -O1 -g" \
        ${CLI_LINK_FLAG:+"$CLI_LINK_FLAG"} \
        >$_TMPD/cli_cfg.log 2>&1 || { echo "  ⚠ 构建配置失败，跳过"; exit "$FAIL"; }
    cmake --build "$work" -j"$(nproc)" --target pinyin_ime_cli >$_TMPD/cli_build.log 2>&1 \
        || { echo "  ❌ CLI 构建失败"; tail -5 $_TMPD/cli_build.log; FAIL=1; exit "$FAIL"; }
    : > $_TMPD/inputs.txt
    for f in bench/holdout/*.tsv; do cut -f1 "$f" | head -60 >> $_TMPD/inputs.txt; done
    cat bench/snapshots/cli_cases.txt >> $_TMPD/inputs.txt
    local_args=(--batch $_TMPD/inputs.txt --top1 --quiet --user-data $_TMPD/ud)
    [ -n "${LM:-}" ] && local_args+=("$LM")
    [ -n "${DICT:-}" ] && local_args+=("$DICT")
    if "$work/pinyin_ime_cli" "${local_args[@]}" >/dev/null 2>$_TMPD/cli_run.log; then
        echo "  ✅ CLI 批处理无 ASan/UBSan 报错"
    elif grep -qE "$REAL_ERR_RE" "$_TMPD/cli_run.log"; then
        echo "  ❌ CLI 运行报错"; tail -15 $_TMPD/cli_run.log; FAIL=1
    elif grep -q "LeakSanitizer has encountered a fatal error" "$_TMPD/cli_run.log" && [ "$ASAN_OK" = 1 ]; then
        # CLI 会 fork 子进程做批量任务，LSan 的 fork 处理要读父进程 /proc/<pid>/task；
        # 无 /proc 的沙箱里这一步必挂。与单测同因，用 UBSan-only 重建 CLI 再跑。
        echo "  ⚠ LSan 无法初始化（无 /proc，CLI 有 fork），CLI 回退 UBSan-only 重建"
        work=$_TMPD/cli_ub
        cmake -S cpp -B "$work" -DCMAKE_BUILD_TYPE=Debug \
            -DCMAKE_CXX_FLAGS="-fsanitize=undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined -O1 -g" \
            >$_TMPD/cli_cfg2.log 2>&1 && \
        cmake --build "$work" -j"$(nproc)" --target pinyin_ime_cli >$_TMPD/cli_build2.log 2>&1
        if "$work/pinyin_ime_cli" "${local_args[@]}" >/dev/null 2>$_TMPD/cli_run2.log; then
            echo "  ✅ CLI 批处理无 UBSan 报错（ASan 本次不可用）"
        else
            echo "  ❌ CLI 运行报错"; tail -15 $_TMPD/cli_run2.log; FAIL=1
        fi
    else
        echo "  ❌ CLI 运行报错"; tail -15 $_TMPD/cli_run.log; FAIL=1
    fi
fi

[ "$FAIL" -eq 0 ] && echo "sanitizer 检查通过 ✅" || echo "sanitizer 检查失败 ❌"
exit "$FAIL"
