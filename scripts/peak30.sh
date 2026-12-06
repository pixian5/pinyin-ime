#!/bin/bash
# peak30.sh — PEAK30 高频短语 top1 回归（30 条）
#
# 用法:
#   npm run bench:peak30
#   CLI=/path/pinyin_ime_cli npm run bench:peak30
#
# 口径:
#   - 30 条日常/办公/网络高频短语，逐条取 top1；
#   - 每次新建 user-data，按 data/preset_learning.txt 的 warmup 口径预热：
#     普通条目 3x、CRITICAL 条目 10x；
#   - #24 在 cases.tsv 标 known_issue=1：输入串 juile 应为 juele，
#     当前切分 ju+i+le，属已知输入/切分问题，不计为 unexpected；
#   - 只报 hit/30 与 known-issue，不改算法、不改候选。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES="${PEAK30_CASES:-$ROOT/bench/peak30/cases.tsv}"
PRESET="${PEAK30_PRESET:-$ROOT/data/preset_learning.txt}"
CLI="${CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/tmp/build/pinyin_ime_cli}"

[ -f "$CASES" ] || { echo "!! 缺用例文件 $CASES"; exit 2; }
[ -f "$PRESET" ] || { echo "!! 缺预热数据 $PRESET"; exit 2; }

MODE=local
if ! { [ -x "$CLI" ] && "$CLI" --version >/dev/null 2>&1; }; then
    if [ -x "$CHROOT$CHROOT_CLI" ]; then
        MODE=chroot
    else
        echo "!! 找不到可执行 CLI: $CLI（先编译或传 CLI=；本机可走 chroot $CHROOT$CHROOT_CLI）"
        exit 2
    fi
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
    echo dummy | sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI --quiet --learn-file $CHROOT_TMP/learn.tsv --user-data $UD" \
        >"$TMP/seed.log" 2>&1 || {
        echo "!! 预热失败"; tail -5 "$TMP/seed.log"; exit 2;
    }
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI --batch $CHROOT_TMP/inputs.txt --top1 --quiet --user-data $UD" \
        >"$TMP/out.tsv" 2>"$TMP/run.err"
else
    echo dummy | "$CLI" --quiet --learn-file "$TMP/learn.tsv" --user-data "$TMP/userdata" \
        >"$TMP/seed.log" 2>&1 || {
        echo "!! 预热失败"; tail -5 "$TMP/seed.log"; exit 2;
    }
    "$CLI" --batch "$TMP/inputs.txt" --top1 --quiet --user-data "$TMP/userdata" \
        >"$TMP/out.tsv" 2>"$TMP/run.err"
fi
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "!! CLI 执行失败（exit $rc）"; tail -5 "$TMP/run.err"; exit 2
fi

python3 - "$CASES" "$TMP/out.tsv" <<'PY'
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

print(f"PEAK30 | hit {hit}/{len(cases)} | known-issue {len(known)} | unexpected {len(unexpected)}")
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
