#!/bin/bash
# path_consistency_test.sh — 批处理路径与 stdin 路径的 top1 一致性
#
# 背景（v0.9.548）：
#   `cpp/pinyin_ime_cli.cpp` 里 `if (!batchFile.empty())` 块与 `// ---- 行模式`（stdin）块
#   是两份重复的候选收集+boost 实现。0.9.547 的尾部预设词重排只加进了 batch 块，
#   结果 PEAK30（走 batch）30/30 全绿，而用户真正走的 stdin 路径完全没生效。
#   本脚本就是那次漏洞的守卫：同一批输入，两条路径的 top1 必须逐行相同。
#
# 口径：
#   - 二进制与 VERSION 一致（否则 exit 3，和 peak30 同款）；
#   - 数据：chroot 分支显式钉参考 libime；native 分支用 runner 自带数据，只标注 md5；
#   - 输入：bench/peak30/cases.tsv 全部 + 内置长句/预设/边界样本；
#   - 只比 top1（用户看到的第一个候选），不比完整候选列表——后者受 nbest 池大小影响；
#   - 退出码：0 一致；1 不一致；2 环境错误；3 版本不符。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES="${PATH_CONSISTENCY_CASES:-$ROOT/bench/peak30/cases.tsv}"
CLI_ENV="${CLI:-}"
CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"

[ -f "$CASES" ] || { echo "!! 缺用例文件 $CASES"; exit 2; }

# ---- 二进制解析（与 peak30.sh 同口径：优先可执行产物，其次 chroot /src347）----
CLI="$ROOT/cpp/build/pinyin_ime_cli"
MODE=local
if [ -n "$CLI_ENV" ]; then
    CLI="$CLI_ENV"
    if ! { [ -x "$CLI" ] && "$CLI" --version >/dev/null 2>&1; }; then
        echo "!! CLI=$CLI 不可执行（版本检查不过）"
        exit 2
    fi
elif [ -x "$CLI" ] && "$CLI" --version >/dev/null 2>&1; then
    MODE=local
elif [ -x "$CHROOT$CHROOT_CLI" ]; then
    MODE=chroot
else
    echo "!! 找不到可执行 CLI（先编译、传 CLI=，或 chroot $CHROOT$CHROOT_CLI）"
    exit 2
fi

want="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if [ "$MODE" = chroot ]; then
    ver="$(sudo -n chroot "$CHROOT" "$CHROOT_CLI" --version 2>/dev/null \
        | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)"
else
    ver="$("$CLI" --version 2>/dev/null \
        | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)"
fi
if [ "$ver" != "$want" ]; then
    echo "!! PATH CONSISTENCY FAIL | cli version ${ver:-未知} != VERSION $want"
    echo "!! 先跑 bash scripts/rebuild_gate_cli.sh，再重跑"
    exit 3
fi
echo "PATH CONSISTENCY CLI | mode $MODE | ver $ver"

# ---- 数据口径 ----
DATA_ARGS=()
if [ "$MODE" = chroot ]; then
    LM_IN="/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm"
    DICT_IN="/usr/share/libime/sc.dict"
    lm_md5="$(md5sum "$CHROOT$LM_IN" | cut -d' ' -f1)"
    dict_md5="$(md5sum "$CHROOT$DICT_IN" | cut -d' ' -f1)"
    DATA_ARGS=("$LM_IN" "$DICT_IN")
    echo "PATH CONSISTENCY DATA | lm ${lm_md5:0:8} | dict ${dict_md5:0:8} | chroot 参考数据"
else
    lm_md5="$(md5sum "${PATH_CONSISTENCY_LM:-/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm}" 2>/dev/null | cut -d' ' -f1)"
    dict_md5="$(md5sum "${PATH_CONSISTENCY_DICT:-/usr/share/libime/sc.dict}" 2>/dev/null | cut -d' ' -f1)"
    echo "PATH CONSISTENCY DATA | lm ${lm_md5:0:8} | dict ${dict_md5:0:8} | native 运行时数据"
fi

TMP="$(mktemp -d)"
CHROOT_TMP="/tmp/pathcons_$$"
cleanup() {
    rm -rf "$TMP"
    if [ "$MODE" = chroot ]; then
        sudo -n rm -rf "$CHROOT$CHROOT_TMP" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---- 输入：peak30 用例 + 内置样本 ----
# 内置样本覆盖：尾部预设词重排（编程/变成）、时间戳旧坑（xianzai）、高频预设（不客气/很饿）、
# 长句、单字、含数字、带空格分段。
python3 - "$CASES" "$TMP/inputs.txt" <<'PY'
import sys

extra = [
    "woxihuanbiancheng",
    "taxihuanbianchenglingyigeyangzi",
    "xianzai",
    "bukeqi",
    "hene",
    "he",
    "jintiantianqizenmeyang",
    "zhegeduoshaoqian",
    "wojuedezhegexitonghenwen",
    "xiangjiao",
    "nihao",
    "bjdx",
    "woaini",
    "woshiyigechengxuyuan",
    "nihao shijie",
    "woxiangmai3gepingguo",
]

inputs = []
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) > 1:
            inputs.append(parts[1])
inputs.extend(extra)
# 去重保序
seen = set()
uniq = []
for item in inputs:
    if item and item not in seen:
        seen.add(item)
        uniq.append(item)
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    handle.write("\n".join(uniq) + "\n")
print(len(uniq))
PY
total_inputs="$(wc -l < "$TMP/inputs.txt" | tr -d ' ')"
echo "PATH CONSISTENCY INPUT | $total_inputs 条（peak30 + 内置样本）"

# ---- 两条路径各跑一遍 ----
if [ "$MODE" = chroot ]; then
    sudo -n mkdir -p "$CHROOT$CHROOT_TMP"
    sudo -n cp "$TMP/inputs.txt" "$CHROOT$CHROOT_TMP/inputs.txt"
    IN="$CHROOT_TMP/inputs.txt"
    DATA_IN=""
    if [ "${#DATA_ARGS[@]}" -gt 0 ]; then
        DATA_IN="${DATA_ARGS[0]} ${DATA_ARGS[1]}"
    fi
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI $DATA_IN --batch $IN --top1 --quiet --user-data $CHROOT_TMP/ud_batch" \
        >"$TMP/out_batch.txt" 2>"$TMP/batch.err"
    rb=$?
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI $DATA_IN --top1 --quiet --user-data $CHROOT_TMP/ud_stdin < $IN" \
        >"$TMP/out_stdin.txt" 2>"$TMP/stdin.err"
    rs=$?
else
    "$CLI" "${DATA_ARGS[@]}" --batch "$TMP/inputs.txt" --top1 --quiet \
        --user-data "$TMP/ud_batch" >"$TMP/out_batch.txt" 2>"$TMP/batch.err"
    rb=$?
    "$CLI" "${DATA_ARGS[@]}" --top1 --quiet \
        --user-data "$TMP/ud_stdin" < "$TMP/inputs.txt" \
        >"$TMP/out_stdin.txt" 2>"$TMP/stdin.err"
    rs=$?
fi
if [ "$rb" -ne 0 ] || [ "$rs" -ne 0 ]; then
    echo "!! PATH CONSISTENCY FAIL | CLI 执行失败（batch exit $rb / stdin exit $rs）"
    tail -3 "$TMP/batch.err" "$TMP/stdin.err" 2>/dev/null
    exit 2
fi

# ---- 逐行比对 ----
if ! python3 - "$TMP/inputs.txt" "$TMP/out_batch.txt" "$TMP/out_stdin.txt" <<'PY'
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    inputs = [line.rstrip("\n") for line in handle]
with open(sys.argv[2], encoding="utf-8") as handle:
    a = [line.rstrip("\n") for line in handle]
with open(sys.argv[3], encoding="utf-8") as handle:
    b = [line.rstrip("\n") for line in handle]
if not (len(a) == len(b) == len(inputs)):
    print(f"!! 行数不一致：输入 {len(inputs)} / batch {len(a)} / stdin {len(b)}")
    sys.exit(1)
bad = 0
for inp, x, y in zip(inputs, a, b):
    if x != y:
        bad += 1
        print(f"DIFF {inp}\n  batch {x}\n  stdin {y}")
print(f"PATH CONSISTENCY | {len(inputs) - bad}/{len(inputs)} 一致 | diff {bad}")
sys.exit(1 if bad else 0)
PY
then
    echo "!! PATH CONSISTENCY FAIL：批处理路径与 stdin 路径 top1 不一致"
    exit 1
fi

echo "PATH CONSISTENCY OK"
