#!/bin/bash
# peak30.sh — PEAK30 高频短语 top1 回归（30 条）
#
# 用法:
#   npm run bench:peak30
#   CLI=/path/pinyin_ime_cli npm run bench:peak30
#   PEAK30_DATA=strict|reference|any npm run bench:peak30
#
# 口径（v0.9.392）:
#   - 二进制必须与 VERSION 一致（exit 3 并提示 rebuild_gate_cli.sh）。
#     0.9.387 修掉了 preflight「测四天前代码」，本脚本当时还留着 chroot 的 /tmp/build
#     旧产物（实测停在 0.9.338，53 个版本前）；现在与
#     preflight 同口径走 /src347，并显式断言版本。
#   - 数据固定过参考 libime：显式位置参数 [lm][dict] 传入，并与
#     bench/snapshots/cli_expected.tsv 头部 lm_md5/dict_md5 比对。
#     0.9.386 已证明宿主 2022 词典会把 5 条正确读音判成 miss（25/30），
#     那是数据不同源，不是产品回归。PEAK30_DATA=strict 时不一致直接 exit 2；
#     reference（默认）只标 `data mismatch` 不改退出码；any 走旧行为不校验。
#   - 30 条日常/办公/网络高频短语，逐条取 top1；
#   - 每次新建 user-data，按 data/preset_learning.txt 的 warmup 口径预热：
#     普通条目 3x、CRITICAL 条目 10x；
#   - #24 曾标 known_issue=1；0.9.326 起默认自动纠错修复（j/q/x+ui→ue），
#     现为普通用例，仍逐条取 top1；
#   - 只报 hit/30 与 known-issue。
#   - 退出码：0 全中；1 有 unexpected miss；2 环境/数据错误；3 二进制版本不符。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES="${PEAK30_CASES:-$ROOT/bench/peak30/cases.tsv}"
PRESET="${PEAK30_PRESET:-$ROOT/data/preset_learning.txt}"
CLI_ENV="${CLI:-}"
CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"
DATA_MODE="${PEAK30_DATA:-reference}"

[ -f "$CASES" ] || { echo "!! 缺用例文件 $CASES"; exit 2; }
[ -f "$PRESET" ] || { echo "!! 缺预热数据 $PRESET"; exit 2; }

case "$DATA_MODE" in
    strict|reference|any) ;;
    *) echo "!! PEAK30_DATA 只接受 strict|reference|any（当前 $DATA_MODE）"; exit 2 ;;
esac

# ---- 二进制解析：优先宿主可执行产物，其次 chroot /src347（不用 /tmp/build）----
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
    echo "!! PEAK30 FAIL | cli version ${ver:-未知} != VERSION $want"
    echo "!! 先跑 bash scripts/rebuild_gate_cli.sh，再重跑 peak30"
    exit 3
fi
if [ "$MODE" = chroot ]; then
    echo "PEAK30 CLI | mode chroot | $CHROOT:$CHROOT_CLI | ver $ver"
else
    echo "PEAK30 CLI | mode local | $CLI | ver $ver"
fi

# ---- 数据口径：钉参考 libime，md5 对齐快照指纹 ----
DATA_ARGS=()
STATE=skipped
if [ "$DATA_MODE" != "any" ]; then
    if [ "$MODE" = chroot ]; then
        LM_IN="/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm"
        DICT_IN="/usr/share/libime/sc.dict"
        LM_HOST="$CHROOT$LM_IN"
        DICT_HOST="$CHROOT$DICT_IN"
    else
        LM_IN="${PEAK30_LM:-/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm}"
        DICT_IN="${PEAK30_DICT:-/usr/share/libime/sc.dict}"
        LM_HOST="$LM_IN"
        DICT_HOST="$DICT_IN"
    fi
    [ -f "$LM_HOST" ] || { echo "!! 缺参考语言模型 $LM_HOST"; exit 2; }
    [ -f "$DICT_HOST" ] || { echo "!! 缺参考词典 $DICT_HOST"; exit 2; }
    lm_md5="$(md5sum "$LM_HOST" | cut -d' ' -f1)"
    dict_md5="$(md5sum "$DICT_HOST" | cut -d' ' -f1)"
    expect_lm="$(sed -n 's/.*lm_md5=\([0-9a-f]\{32\}\).*/\1/p' \
        "$ROOT/bench/snapshots/cli_expected.tsv" | head -1)"
    expect_dict="$(sed -n 's/.*dict_md5=\([0-9a-f]\{32\}\).*/\1/p' \
        "$ROOT/bench/snapshots/cli_expected.tsv" | head -1)"
    if [ -z "$expect_lm" ] || [ -z "$expect_dict" ]; then
        STATE=unknown
    elif [ "$lm_md5" = "$expect_lm" ] && [ "$dict_md5" = "$expect_dict" ]; then
        STATE=ok
    else
        STATE=mismatch
    fi
    echo "PEAK30 DATA | lm $LM_IN ${lm_md5:0:8} | dict $DICT_IN ${dict_md5:0:8} | expect ${expect_lm:0:8}/${expect_dict:0:8} | state $STATE"
    if [ "$STATE" = "mismatch" ]; then
        if [ "$DATA_MODE" = "strict" ]; then
            echo "!! PEAK30 FAIL | data mismatch：这份词库不是参考数据，结果不能当产品回归"
            exit 2
        fi
        echo "!! PEAK30 WARN | data mismatch：结果只作参考，别据此判回归（PEAK30_DATA=strict 可直接失败）"
    fi
    DATA_ARGS=("$LM_IN" "$DICT_IN")
fi

TMP="$(mktemp -d)"
CHROOT_TMP="/tmp/peak30_$$"
cleanup() {
    rm -rf "$TMP"
    if [ "$MODE" = chroot ]; then
        sudo -n rm -rf "$CHROOT$CHROOT_TMP" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# 按 warmup.sh 的口径生成预热文件：普通 3x、CRITICAL 10x。
python3 - "$PRESET" "$TMP/learn.tsv" <<'PY'
import re
import sys

critical = re.compile(
    r"shanghaishi|nanjingshi|chengdushi|nanjingshiliuchaogudu|"
    r"woxiangdingyigefangjian|nihaoshijie|xuexishiwokuaile"
)
rows = []
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        key = line.split("\t", 1)[0]
        rows.extend([line] * (10 if critical.search(key) else 3))
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    handle.write("\n".join(rows) + "\n")
PY

# CLI --batch 按行读取，不能带表头/期望列；只抽 input 列生成纯输入文件。
python3 - "$CASES" "$TMP/inputs.txt" <<'PY'
import sys

inputs = []
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        inputs.append(line.split("\t", 2)[1])
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    handle.write("\n".join(inputs) + "\n")
PY

if [ "$MODE" = chroot ]; then
    sudo -n mkdir -p "$CHROOT$CHROOT_TMP"
    sudo -n cp "$TMP/inputs.txt" "$CHROOT$CHROOT_TMP/inputs.txt"
    sudo -n cp "$TMP/learn.tsv" "$CHROOT$CHROOT_TMP/learn.tsv"
    UD="$CHROOT_TMP/userdata"
    DATA_IN=""
    if [ "${#DATA_ARGS[@]}" -gt 0 ]; then
        DATA_IN="${DATA_ARGS[0]} ${DATA_ARGS[1]}"
    fi
    echo dummy | sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI $DATA_IN --quiet --learn-file $CHROOT_TMP/learn.tsv --user-data $UD" \
        >"$TMP/seed.log" 2>&1 || {
        echo "!! 预热失败"; tail -5 "$TMP/seed.log"; exit 2;
    }
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI $DATA_IN --batch $CHROOT_TMP/inputs.txt --top1 --quiet --user-data $UD" \
        >"$TMP/out.tsv" 2>"$TMP/run.err"
else
    echo dummy | "$CLI" "${DATA_ARGS[@]}" --quiet --learn-file "$TMP/learn.tsv" --user-data "$TMP/userdata" \
        >"$TMP/seed.log" 2>&1 || {
        echo "!! 预热失败"; tail -5 "$TMP/seed.log"; exit 2;
    }
    "$CLI" "${DATA_ARGS[@]}" --batch "$TMP/inputs.txt" --top1 --quiet --user-data "$TMP/userdata" \
        >"$TMP/out.tsv" 2>"$TMP/run.err"
fi
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "!! CLI 执行失败（exit $rc）"; tail -5 "$TMP/run.err"; exit 2
fi

python3 - "$CASES" "$TMP/out.tsv" "$STATE" <<'PY'
import sys

cases = []
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t", 4)
        if len(parts) < 4:
            print(f"!! 用例格式错误: {line!r}")
            sys.exit(2)
        cases.append({
            "id": parts[0],
            "input": parts[1],
            "expected": parts[2],
            "known": parts[3] == "1",
            "note": parts[4] if len(parts) > 4 else "",
        })

with open(sys.argv[2], encoding="utf-8") as handle:
    got = [line.rstrip("\n") for line in handle]
if len(got) != len(cases):
    print(f"!! 输出行数 {len(got)} 与用例数 {len(cases)} 不一致")
    sys.exit(2)

hit = 0
known = []
unexpected = []
known_fixed = []
for case, actual in zip(cases, got):
    if actual == case["expected"]:
        hit += 1
        if case["known"]:
            known_fixed.append((case, actual))
    elif case["known"]:
        known.append((case, actual))
    else:
        unexpected.append((case, actual))

suffix = ""
if sys.argv[3] == "mismatch":
    suffix = " | data mismatch"
print(f"PEAK30 | hit {hit}/{len(cases)} | known-issue {len(known)} | unexpected {len(unexpected)}{suffix}")
for case, actual in known:
    print(f"  KNOWN #{case['id']} {case['input']}: 期望「{case['expected']}」实际「{actual}」")
    if case["note"]:
        print(f"        根因: {case['note']}")
for case, actual in known_fixed:
    print(f"  KNOWN-FIXED #{case['id']} {case['input']}: 已命中「{actual}」，请更新 cases.tsv 的 known_issue")
for case, actual in unexpected:
    print(f"  MISS #{case['id']} {case['input']}: 期望「{case['expected']}」实际「{actual}」")

sys.exit(1 if unexpected else 0)
PY
