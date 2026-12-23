#!/usr/bin/env bash
# scripts/addon_build_test.sh —— fcitx5 addon 编译门禁（v0.9.559）
#
# 为什么需要：
#   preflight 的 8 步都不编 addon。addon 改动（例如 0.9.557 加的数据指纹日志）
#   以前只能靠 ci_static 的 grep 守卫「假装验证」——守卫能确认字面量在，
#   确认不了能不能编过。宿主又没有 fcitx5 开发头，只能在 chroot 里编。
#
# 做什么：
#   1) 把仓库源码 rsync 进 chroot（与 rebuild_gate_cli.sh 同参数）；
#   2) chroot 内对 fcitx5-addon 做 out-of-tree cmake + make（build 目录固定在
#      chroot 内 /tmp/addon_build_ci，保留增量缓存）；
#   3) 断言产物 libpinyinime.so 存在且非空。
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、IN_SRC（默认 /src347）、
#       BUILD_DIR（默认 /tmp/addon_build_ci）。
# 退出码：0 编译通过；2 环境/同步失败；3 cmake 或 make 失败 / 产物缺失。
set -uo pipefail
# v0.9.621：本脚本原先那批固定名 /tmp 日志改成本次运行私有目录（/tmp 带 sticky 位且本机 root
# 缺 CAP_DAC_OVERRIDE，换身份跑门禁会 Permission denied，被记成断言失败并 tail 出旧日志）。
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/addon-build.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHROOT=${CHROOT:-/home/user/chroots/noble24}
IN_SRC=${IN_SRC:-/src347}
BUILD_DIR=${BUILD_DIR:-/tmp/addon_build_ci}

if [ ! -d "$CHROOT" ]; then
    echo "ADDON BUILD | 缺 chroot $CHROOT" >&2
    exit 2
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo -n"
fi

if ! $SUDO rsync -a --delete \
    --exclude .git --exclude bench/results --exclude bench/perf-runs \
    --exclude cpp/build --exclude __pycache__ \
    --exclude dist --exclude build/packages \
    "$ROOT/" "$CHROOT$IN_SRC/" >/dev/null 2>&1; then
    echo "ADDON BUILD | 同步源码进 chroot 失败" >&2
    exit 2
fi

# cmake 首次配置，之后 make 走增量（addon 只有 5 个翻译单元，通常 <20s）
if ! $SUDO chroot "$CHROOT" /bin/bash -c \
    "mkdir -p $BUILD_DIR && cd $BUILD_DIR && \
     cmake $IN_SRC/fcitx5-addon -DCMAKE_BUILD_TYPE=Release && make -j4" \
    >$_TMPD/addon_build_ci.log 2>&1; then
    echo "ADDON BUILD | cmake/make 失败，末尾：" >&2
    tail -n 20 $_TMPD/addon_build_ci.log >&2
    exit 3
fi

SO=$(find "$CHROOT$BUILD_DIR" -name 'libpinyinime.so' -type f 2>/dev/null | head -1)
if [ -z "$SO" ] || [ ! -s "$SO" ]; then
    echo "ADDON BUILD | 没找到 libpinyinime.so 产物" >&2
    exit 3
fi
SIZE=$(stat -c %s "$SO" 2>/dev/null || echo 0)
# v0.9.649：产物级守卫——用户自定义快捷词那条链路必须真的编进 addon。
# 「custom_phrases.txt」是 addon 自己拼路径的字面量；「|missing」只出现在
# quick_input_typing.h 的 custom_phrase_lookup_ext 里（缓存 key 的缺失分支），
# 它出现在 .so 里就证明那个 inline 函数确实被 addon 内联进来了。
# 这两条能抓住「源码改了但编出来的 so 还是旧路径/旧函数」这类假绿。
MISSING_STR=$(strings "$SO" 2>/dev/null | grep -c '^|missing$' || true)
PHRASE_STR=$(strings "$SO" 2>/dev/null | grep -c 'custom_phrases.txt' || true)
if [ "${PHRASE_STR:-0}" -lt 1 ] || [ "${MISSING_STR:-0}" -lt 1 ]; then
    echo "ADDON BUILD | 产物缺用户短语链路：custom_phrases.txt=${PHRASE_STR:-0} |missing=${MISSING_STR:-0}" >&2
    echo "  （期望都 >=1：说明 addon 没调 custom_phrase_lookup_ext，或 so 是旧的）" >&2
    exit 3
fi
echo "ADDON BUILD | OK libpinyinime.so size=$SIZE（短语链路 custom_phrases.txt=${PHRASE_STR} |missing=${MISSING_STR}）"
exit 0
