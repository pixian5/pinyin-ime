#!/usr/bin/env bash
# scripts/test_share_dir_probe.sh —— share dir 三级解析（env → lm 路径反推 → 默认）的语义核对（v0.9.591）
#
# 为什么：0.9.590 让 `--check-install` 在没设 env 时从 lm 路径反推 share dir。
# 这段逻辑此前**只被 tar_smoke 间接覆盖**（必须先真打一个 tar 才有产物），
# 而它恰恰是「多套安装并存时判定落到谁身上」的关键，值得用假前缀直接钉住。
#
# 四条断言：
#   1) env 指定 → 用 env（行为不变）
#   2) 不设 env，lm 在 <prefix>/share/libime/ 下且 <prefix>/share/pinyin-ime 有数据 → 用反推的
#   3) 不设 env，但反推出的目录**没有数据文件** → 回落默认，且不能报成 ok
#      （空目录被当成「就是这里」= 把「什么都没装」变成看着正常）
#   4) 不设 env，lm 在不是 share/libime 的深层路径 → 反推不出，回落默认（不猜）
#
# 用法（须在 chroot 内跑；退出码 0 全绿 / 1 有失败 / 2 环境缺失）
#   sudo chroot /home/user/chroots/noble24 bash -lc 'cd /src347 && bash scripts/test_share_dir_probe.sh'
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1

CLI=${CLI:-$ROOT/cpp/build/pinyin_ime_cli}
MULTIARCH=${MULTIARCH:-x86_64-linux-gnu}
SYS_LM=/usr/lib/$MULTIARCH/libime/zh_CN.lm
SYS_DICT=/usr/share/libime/sc.dict
BASE=/tmp/share_dir_probe
DEFAULT_SHARE=/usr/share/pinyin-ime

ok=0; fail=0
pass() { ok=$((ok + 1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }

[ -x "$CLI" ] || { printf 'SHARE DIR PROBE | 缺可执行 CLI %s\n' "$CLI" >&2; exit 2; }
[ -f "$SYS_LM" ] || { printf 'SHARE DIR PROBE | 缺 LM %s\n' "$SYS_LM" >&2; exit 2; }
[ -f "$SYS_DICT" ] || { printf 'SHARE DIR PROBE | 缺词典 %s\n' "$SYS_DICT" >&2; exit 2; }
# 断言 3/4 依赖「默认目录确实有数据」，否则回落目标本身为空、判定无意义。
if [ ! -f "$DEFAULT_SHARE/lexicon.txt" ] && [ ! -f "$DEFAULT_SHARE/char_trigram.bin" ]; then
    printf 'SHARE DIR PROBE | 默认目录 %s 既无 lexicon.txt 也无 char_trigram.bin，无法验证回落\n' "$DEFAULT_SHARE" >&2
    exit 2
fi

rm -rf "$BASE"
mkdir -p "$BASE/withdata/share/libime" "$BASE/withdata/share/pinyin-ime"
mkdir -p "$BASE/nodata/share/libime"   "$BASE/nodata/share/pinyin-ime"
mkdir -p "$BASE/deep/share/libime/x"   "$BASE/deep/share/pinyin-ime/scripts"

# 假 lm 只需存在（--check-install 只 describe 文件，不解析内容）；
# 但 AGE 判定读 mtime，用今天的 mtime 避免触发 data-old。
for p in "$BASE/withdata/share/libime" "$BASE/nodata/share/libime" "$BASE/deep/share/libime/x"; do
    : > "$p/zh_CN.lm"
done
# 只有 withdata 的 share dir 有数据文件
: > "$BASE/withdata/share/pinyin-ime/lexicon.txt"

# 取 --check-install --json 里 lexicon.txt 项的 path（这一项的 path 就代表 share dir 判到了哪）
lexicon_path() {
    local share=$1 lm=$2
    if [ -n "$share" ]; then
        PINYIN_IME_SHARE_DIR="$share" "$CLI" "$lm" "$SYS_DICT" --check-install --json 2>/dev/null
    else
        env -u PINYIN_IME_SHARE_DIR "$CLI" "$lm" "$SYS_DICT" --check-install --json 2>/dev/null
    fi | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    print("JSON-PARSE-ERROR")
    raise SystemExit(0)
for it in data.get("items", []):
    if it.get("item") == "lexicon.txt":
        print(it.get("path") or "EMPTY-PATH")
        raise SystemExit(0)
print("NO-LEXICON-ITEM")
'
}

printf '[SHARE DIR PROBE] 语义核对\n'

# 1) env 最高优先：即使 lm 在 withdata 下，也按 env 给的（给一个无数据的目录，看它是否照用）
got=$(lexicon_path "$BASE/deep/share/pinyin-ime" "$BASE/withdata/share/libime/zh_CN.lm")
if [ "$got" = "$BASE/deep/share/pinyin-ime/lexicon.txt" ]; then
    pass "env 指定优先（即使那个目录没有数据文件，也按 env 判，不偷偷换成别处）"
else
    bad "env 指定未生效，实际：$got"
fi

# 2) 不设 env → 反推 withdata
got=$(lexicon_path "" "$BASE/withdata/share/libime/zh_CN.lm")
if [ "$got" = "$BASE/withdata/share/pinyin-ime/lexicon.txt" ]; then
    pass "不设 env → 从 lm 路径反推到 <prefix>/share/pinyin-ime"
else
    bad "不设 env 时应反推到 withdata，实际：$got"
fi

# 3) 反推出的目录没数据 → 必须回落默认（不能把空目录当 ok）
got=$(lexicon_path "" "$BASE/nodata/share/libime/zh_CN.lm")
if [ "$got" = "$DEFAULT_SHARE/lexicon.txt" ]; then
    pass "反推目录无数据 → 回落默认 $DEFAULT_SHARE（不把空目录当「就是这里」）"
else
    bad "反推目录无数据时应回落默认，实际：$got"
fi

# 4) lm 不在 share/libime 布局下 → 反推不出，回落默认（不瞎猜）
got=$(lexicon_path "" "$BASE/deep/share/libime/x/zh_CN.lm")
if [ "$got" = "$DEFAULT_SHARE/lexicon.txt" ]; then
    pass "lm 路径形状不符（多一层）→ 回落默认，不做多层猜测"
else
    bad "lm 形状不符时应回落默认，实际：$got"
fi

rm -rf "$BASE"

printf '[SHARE DIR PROBE] 汇总：ok=%d fail=%d\n' "$ok" "$fail"
if [ "$fail" -ne 0 ]; then
    printf 'SHARE DIR PROBE | FAIL\n'
    exit 1
fi
printf 'SHARE DIR PROBE | OK\n'
