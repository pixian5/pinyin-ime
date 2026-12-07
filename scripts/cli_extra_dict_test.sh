#!/bin/bash
# cli_extra_dict_test.sh — CLI 补充词典数据层回归（v0.9.332）
#
# 为什么单独测：--extra-dict 是否真的把词条带进候选，不能只看 top1。
# libime 的系统词频随发行版版本变化，bingmeishi 在部分环境 top1 是
# “并没是”而不是“冰美式”；但“冰美式”必须出现在候选池里，否则说明
# data/lexicon.txt 的解析或 --extra-dict 加载链路断了。
#
# 覆盖：
#   1) data/lexicon.txt 的 bingmeishi -> 候选含“冰美式”；
#   2) 临时词典里的生僻词“你好龘” -> 候选含“你好龘”；
#   3) 不传 --extra-dict 时同一生僻词不应出现，证明不是系统词典自带。
#
# 用法:
#   bash scripts/cli_extra_dict_test.sh
#   CLI=/path/pinyin_ime_cli LM=... DICT=... bash scripts/cli_extra_dict_test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="${CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
LEXICON="${CLI_EXTRA_TEST_LEXICON:-$ROOT/data/lexicon.txt}"

# LM/DICT 位置随发行版不同：Debian/Ubuntu 的 libime-data-language-model 装在
# /usr/lib/<triplet>/libime/，部分环境又在 /usr/share/libime/。显式传入的路径
# 优先；找不到时不必硬失败，CLI 自己会按系统默认搜索，和快照脚本保持一致。
LM="${LM:-}"
DICT="${DICT:-}"
if [ -z "$LM" ] || [ ! -f "$LM" ]; then
    LM=""
    for p in /usr/share/libime/zh_CN.lm /usr/lib/*/libime/zh_CN.lm /usr/lib64/libime/zh_CN.lm; do
        [ -f "$p" ] && LM="$p" && break
    done
fi
if [ -z "$DICT" ] || [ ! -f "$DICT" ]; then
    DICT=""
    for p in /usr/share/libime/sc.dict /usr/lib/*/libime/sc.dict /usr/lib64/libime/sc.dict /usr/lib/libime/sc.dict; do
        [ -f "$p" ] && DICT="$p" && break
    done
fi
# 只找到一半时不要把单边路径传给 CLI，否则位置参数会错位；交给 CLI 默认搜索。
if [ -z "$LM" ] || [ -z "$DICT" ]; then
    LM=""
    DICT=""
fi

[ -x "$CLI" ] || { echo "!! 找不到可执行 CLI: $CLI"; exit 2; }
[ -f "$LEXICON" ] || { echo "!! 找不到补充词典: $LEXICON"; exit 2; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

pass=0
fail=0
last_err="$tmp_dir/stderr.log"

contains_candidate() {
    local json="$1" expected="$2"
    printf '%s' "$json" | python3 -c '
import json, sys
try:
    arr = json.load(sys.stdin)
except Exception:
    raise SystemExit(2)
raise SystemExit(0 if sys.argv[1] in arr else 1)
' "$expected"
}

run_case() {
    local label="$1" input="$2" expected="$3" want="$4" extra="$5"
    local case_file="$tmp_dir/case.txt"
    local user_dir="$tmp_dir/user-$pass-$fail"
    printf '%s\n' "$input" >"$case_file"
    mkdir -p "$user_dir"

    local args=(--batch "$case_file" --json --user-data "$user_dir")
    [ -n "$extra" ] && args+=(--extra-dict "$extra")
    local data_args=()
    local extra_args=()
    if [ -n "$LM" ] && [ -n "$DICT" ]; then
        data_args=("$LM" "$DICT")
        extra_args=(60)
    fi
    # 没有可传的数据路径时不要传单独的 60：CLI 会把第一个位置参数当 LM 路径。
    local json
    if ! json="$("$CLI" "${args[@]}" "${data_args[@]}" "${extra_args[@]}" 2>"$last_err")"; then
        echo "  ❌ $label: CLI 执行失败"
        tail -5 "$last_err" | sed 's/^/     /'
        fail=$((fail + 1))
        return
    fi

    local got=0
    if contains_candidate "$json" "$expected"; then
        got=1
    fi
    local word="不含"
    [ "$want" -eq 1 ] && word="含"
    local got_word="不含"
    [ "$got" -eq 1 ] && got_word="含"
    if [ "$got" -eq "$want" ]; then
        echo "  ✅ $label: 候选$word $expected"
        pass=$((pass + 1))
    else
        echo "  ❌ $label: 期望候选$word $expected，实际候选$got_word"
        printf '%s' "$json" | python3 -c '
import json, sys
try:
    arr = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
print("     前 8 个候选: " + " / ".join(arr[:8]))
' 2>/dev/null || true
        fail=$((fail + 1))
    fi
}

echo "== CLI 补充词典数据层回归 =="
run_case "bingmeishi 读 data/lexicon.txt" "bingmeishi" "冰美式" 1 "$LEXICON"

printf "你好龘 ni'hao'da -1\n" >"$tmp_dir/rare_lexicon.txt"
run_case "临时词典生僻词 你好龘" "nihaoda" "你好龘" 1 "$tmp_dir/rare_lexicon.txt"
run_case "不传 --extra-dict 时无 你好龘" "nihaoda" "你好龘" 0 ""

echo "CLI 补充词典回归：$pass 通过，$fail 失败"
[ "$fail" -eq 0 ]
