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
LM="${LM:-/usr/share/libime/zh_CN.lm}"
DICT="${DICT:-/usr/share/libime/sc.dict}"
LEXICON="${CLI_EXTRA_TEST_LEXICON:-$ROOT/data/lexicon.txt}"

[ -x "$CLI" ] || { echo "!! 找不到可执行 CLI: $CLI"; exit 2; }
[ -f "$LM" ] || { echo "!! 找不到 LM: $LM"; exit 2; }
[ -f "$DICT" ] || { echo "!! 找不到 DICT: $DICT"; exit 2; }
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
    local json
    if ! json="$("$CLI" "${args[@]}" "$LM" "$DICT" 60 2>"$last_err")"; then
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
