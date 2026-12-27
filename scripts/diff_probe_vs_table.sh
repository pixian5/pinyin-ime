#!/bin/bash
# diff_probe_vs_table.sh — 「独立探针口径」与「期望表整表口径」的形态差集
#
# 背景（v0.9.720–v0.9.724 连续踩到）：
#   同一句拼音，在**单文件 --batch**（探针）与**把 600+ 行拼在一起 --batch**（期望表）下，
#   解码器 top1 会给出**不同的错字**。每版 5–7 组，靠手工逐条比对非常慢。
#   本脚本把这件事自动化：同一批输入跑两遍，直接吐出「哪几行不一样、各是什么」。
#
# 用法：
#   scripts/diff_probe_vs_table.sh --probe /tmp/m150.txt      # 需要能跑 CLI（chroot 或 native）
#   sudo -n env PINYIN_IME_BENCH_CHROOT=... PINYIN_IME_BENCH_CHROOT_CLI=... \
#       bash scripts/diff_probe_vs_table.sh --probe /tmp/m150.txt
#   scripts/diff_probe_vs_table.sh --diff-only A.txt B.txt    # 只比两个已有输出文件（自测用）
#
# 退出码：0 无差异；1 有差异（打印差集）；2 环境/参数错误；3 版本不符。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"

# ---- --diff-only：只比两个文件（不依赖 CLI，供自测）----
if [ "${1:-}" = "--diff-only" ]; then
    A="${2:-}"; B="${3:-}"
    [ -f "$A" ] && [ -f "$B" ] || { echo "!! --diff-only 需要两个存在的文件"; exit 2; }
    if ! diff -q "$A" "$B" >/dev/null 2>&1; then
        echo "PROBE TABLE DIFF | 两口径有差异："
        diff -u "$A" "$B" | sed -n '3,200p'
        exit 1
    fi
    echo "PROBE TABLE DIFF | 两口径完全一致（$(wc -l < "$A") 行）"
    exit 0
fi

PROBE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --probe) PROBE="${2:-}"; shift 2 ;;
        *) echo "!! 未知参数 $1"; exit 2 ;;
    esac
done
[ -f "$PROBE" ] || { echo "!! 缺 --probe 文件"; exit 2; }

# ---- CLI 解析（与 path_consistency_test.sh 同口径）----
CLI="$ROOT/cpp/build/pinyin_ime_cli"; MODE=local
if [ -x "$CLI" ] && "$CLI" --version >/dev/null 2>&1; then
    MODE=local
elif [ -x "$CHROOT$CHROOT_CLI" ]; then
    MODE=chroot
else
    echo "!! 找不到可执行 CLI"; exit 2
fi
want="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if [ "$MODE" = chroot ]; then
    ver="$(sudo -n chroot "$CHROOT" "$CHROOT_CLI" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)"
    LM="/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm"; DICT="/usr/share/libime/sc.dict"
else
    ver="$("$CLI" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)"
    LM="${PATH_CONSISTENCY_LM:-/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm}"
    DICT="${PATH_CONSISTENCY_DICT:-/usr/share/libime/sc.dict}"
fi
if [ "$ver" != "$want" ]; then
    echo "!! PROBE TABLE DIFF FAIL | cli ${ver:-未知} != VERSION $want（先 rebuild）"; exit 3
fi

TMP="$(mktemp -d)"; CT="/tmp/probediff_$$"
trap 'rm -rf "$TMP"; [ "$MODE" = chroot ] && sudo -n rm -rf "$CHROOT$CT" 2>/dev/null; true' EXIT

# ---- 期望表输入（从 path_consistency_test.sh 的 TSV heredoc 抽第一列）----
awk "/<<'TSV'/{f=1;next} /^TSV\$/{f=0} f{print}" "$ROOT/scripts/path_consistency_test.sh" | cut -f1 > "$TMP/table.txt"
[ -s "$TMP/table.txt" ] || { echo "!! 期望表抽取为空（heredoc 标记变了？）"; exit 2; }

cp "$PROBE" "$TMP/probe.txt"
cat "$TMP/table.txt" "$TMP/probe.txt" > "$TMP/merged.txt"
N="$(wc -l < "$TMP/probe.txt")"; T="$(wc -l < "$TMP/table.txt")"

run() { # $1=输入文件 → stdout 输出文件
    if [ "$MODE" = chroot ]; then
        sudo -n mkdir -p "$CHROOT$CT/ud"
        sudo -n cp "$1" "$CHROOT$CT/in.txt"
        sudo -n chroot "$CHROOT" /bin/bash -c \
            "cd /src347 && $CHROOT_CLI -f $LM $DICT --batch $CT/in.txt --top1 --quiet --user-data $CT/ud" 2>/dev/null
    else
        "$CLI" -f "$LM" "$DICT" --batch "$1" --top1 --quiet --user-data "$TMP/ud" 2>/dev/null
    fi
}

run "$TMP/probe.txt" > "$TMP/a.txt"
run "$TMP/merged.txt" | tail -n "$N" > "$TMP/b.txt"

echo "PROBE TABLE DIFF | probe $N 行 | table $T 行 | mode $MODE | ver $ver"
if diff -q "$TMP/a.txt" "$TMP/b.txt" >/dev/null; then
    echo "PROBE TABLE DIFF | 两口径完全一致"
    exit 0
fi
echo "PROBE TABLE DIFF | 发现口径漂移（探针 <-> 整表）："
paste -d'\t' <(nl -ba "$TMP/probe.txt") <(nl -ba "$TMP/a.txt" | cut -f2) <(nl -ba "$TMP/b.txt" | cut -f2) \
 | awk -F'\t' '$4!=$6{printf "  [%s] %s\n      探针: %s\n      整表: %s\n",$1,$2,$4,$6}'
exit 1
