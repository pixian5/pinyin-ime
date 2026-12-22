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
# 环境能力探测：ASan 的 LeakSanitizer 在「无 /proc 或进程被 ptrace」的沙箱里
# 会直接 fatal（chroot 就是这种环境），此时降级为 UBSan-only，并在输出里标明。
HAS_PROC=0
[ -r /proc/self/status ] && HAS_PROC=1
if [ "$HAS_PROC" = 1 ]; then
    SAN="-fsanitize=address,undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined"
else
    SAN="-fsanitize=undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined"
    echo "⚠ 当前环境无可用 /proc（LeakSanitizer 不可用），降级为 UBSan-only"
fi
export ASAN_OPTIONS="detect_leaks=0:abort_on_error=0"
export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"
FAIL=0

echo "=== 单测（ASan + UBSan）==="
if $CXX -std=c++20 -O1 -g $SAN -Icpp cpp/quick_input_test.cpp -o $_TMPD/qt >$_TMPD/build.log 2>&1; then
    if $_TMPD/qt >$_TMPD/run.log 2>&1; then
        echo "  ✅ $(tail -1 $_TMPD/run.log)"
    else
        echo "  ❌ 运行期报错"; tail -12 $_TMPD/run.log; FAIL=1
    fi
else
    echo "  ❌ 构建失败"; tail -5 $_TMPD/build.log; FAIL=1
fi

if [ "${1:-}" = "--cli" ]; then
    echo "=== CLI 批处理（ASan + UBSan）==="
    LIBIME_INC=""
    for d in /usr/include/LibIME /usr/local/include/LibIME; do [ -d "$d" ] && { LIBIME_INC="$d"; break; }; done
    if [ -z "$LIBIME_INC" ]; then
        echo "  ⚠ 缺 libime 头文件，跳过 CLI"; exit "$FAIL"
    fi
    work=$_TMPD/cli
    cmake -S cpp -B "$work" -DCMAKE_BUILD_TYPE=Debug \
        -DCMAKE_CXX_FLAGS="$SAN -O1 -g" \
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
    else
        echo "  ❌ CLI 运行报错"; tail -15 $_TMPD/cli_run.log; FAIL=1
    fi
fi

[ "$FAIL" -eq 0 ] && echo "sanitizer 检查通过 ✅" || echo "sanitizer 检查失败 ❌"
exit "$FAIL"
