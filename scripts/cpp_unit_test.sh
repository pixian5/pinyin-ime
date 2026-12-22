#!/usr/bin/env bash
# scripts/cpp_unit_test.sh —— C++ 单测门禁（v0.9.558）
#
# 为什么单独做这个脚本：
#   0.9.557 之前 preflight 第 4 步只跑 Python unittest（tests/test_*.py），
#   cpp/quick_input_test.cpp 那 750+ 条 C++ 断言根本不在门禁里 ——
#   改 C++ 后「PREFLIGHT OK」也可能一条 C++ 断言都没跑过。
#   0.9.557 的 6 条新断言就是靠手工 chroot 编译才发现的。
#
# 做什么：
#   1) 把仓库源码 rsync 进 chroot（不同步就会测到 chroot 内旧副本，踩过）；
#   2) chroot 内增量编译 quick_input_test；
#   3) 运行，要求 "N passed, M failed" 里失败为 0，且通过数不低于下限
#      （防止用例被误删后仍然「0 failed」）。
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、IN_SRC（默认 /src347）、
#       MIN_PASSED（默认 750）。
# 退出码：0 通过；2 环境/编译失败；3 断言失败或通过数不足。
set -uo pipefail
# v0.9.621：本脚本原先那批固定名 /tmp 日志改成本次运行私有目录（/tmp 带 sticky 位且本机 root
# 缺 CAP_DAC_OVERRIDE，换身份跑门禁会 Permission denied，被记成断言失败并 tail 出旧日志）。
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/cpp-unit.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHROOT=${CHROOT:-/home/user/chroots/noble24}
IN_SRC=${IN_SRC:-/src347}
MIN_PASSED=${MIN_PASSED:-750}

if [ ! -d "$CHROOT" ]; then
    echo "CPP UNIT | 缺 chroot $CHROOT" >&2
    exit 2
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo -n"
fi

# 1) 同步源码（保留 cpp/build 增量缓存）
if ! $SUDO rsync -a --delete \
    --exclude .git --exclude bench/results --exclude bench/perf-runs \
    --exclude cpp/build --exclude __pycache__ \
    --exclude dist --exclude build/packages \
    "$ROOT/" "$CHROOT$IN_SRC/" >/dev/null 2>&1; then
    echo "CPP UNIT | 同步源码进 chroot 失败" >&2
    exit 2
fi

# 2) 增量编译
if ! $SUDO chroot "$CHROOT" /bin/bash -c \
    "cd $IN_SRC/cpp/build && cmake .. >/dev/null 2>&1; make quick_input_test" \
    >$_TMPD/cpp_unit_build.log 2>&1; then
    echo "CPP UNIT | 编译 quick_input_test 失败，末尾：" >&2
    tail -n 15 $_TMPD/cpp_unit_build.log >&2
    exit 2
fi

# 3) 运行
OUT=$($SUDO chroot "$CHROOT" "$IN_SRC/cpp/build/quick_input_test" 2>&1)
RC=$?
SUMMARY=$(printf '%s\n' "$OUT" | grep -E "Results: [0-9]+ passed" | tail -1)
if [ -z "$SUMMARY" ]; then
    echo "CPP UNIT | 没拿到结果汇总行（rc=$RC），末尾输出：" >&2
    printf '%s\n' "$OUT" | tail -n 10 >&2
    exit 3
fi
echo "CPP UNIT | $SUMMARY"

PASSED=$(printf '%s' "$SUMMARY" | sed -n 's/.*Results: \([0-9]*\) passed.*/\1/p')
FAILED=$(printf '%s' "$SUMMARY" | sed -n 's/.* \([0-9]*\) failed.*/\1/p')
FAILED=${FAILED:-0}

if [ "${FAILED:-1}" -ne 0 ]; then
    echo "CPP UNIT | 有失败断言：" >&2
    printf '%s\n' "$OUT" | grep -F "❌" | head -n 20 >&2
    exit 3
fi
if [ "${PASSED:-0}" -lt "$MIN_PASSED" ]; then
    echo "CPP UNIT | 通过数 $PASSED 低于下限 $MIN_PASSED（用例可能被误删）" >&2
    exit 3
fi
echo "CPP UNIT | OK ($PASSED passed, 下限 $MIN_PASSED)"
exit 0
