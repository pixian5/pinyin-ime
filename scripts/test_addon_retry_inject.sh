#!/usr/bin/env bash
# 自测注入分支的离线单测（v0.9.523）
#
# 0.9.522 CI（run 50689368980）里 addon-acceptance 的 retry 自测判红：首轮真实跑通后
# 立刻再跑第二遍，第二遍只捕获到尾部「owgngaidongzuojichu」——双跑抢焦点抖动，
# 把「重试分支自测」本身测红了。0.9.523 起改成「首轮不真实敲键，直接宣告注入失败」。
#
# 这个单测不需要 fcitx5/GTK：把 scripts 复制到临时目录，用桩替换 test_runtime_fcitx5.sh，
# 只校验「注入标记 + 重试标记 + 通过标记 + 汇总 1/0/0」这条控制流。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cp -r "$ROOT/scripts" "$TMP/scripts"
cat > "$TMP/scripts/test_runtime_fcitx5.sh" <<'STUB'
#!/bin/bash
# 桩：只打真实脚本成功时的同一行汇总，证明控制流走通即可
echo "运行时冒烟：6 通过，0 失败，0 跳过"
STUB

checks=0
fails=0
expect() {
    checks=$((checks + 1))
    if [ "$1" = "1" ]; then echo "PASS $2"; else echo "FAIL $2"; fails=$((fails + 1)); fi
}

OUT="$(cd "$TMP" && ADDON_RETRY_SELFTEST=1 bash scripts/test_addon_phrases.sh 2>&1)"
expect "$(printf '%s' "$OUT" | grep -Fq '首轮跳过真实敲键' && echo 1 || echo 0)" "注入模式跳过首轮真实敲键"
expect "$(printf '%s' "$OUT" | grep -Fq '原样重试一次' && echo 1 || echo 0)" "打印重试标记"
expect "$(printf '%s' "$OUT" | grep -Fq '1 通过，0 失败，0 跳过' && echo 1 || echo 0)" "注入后只真跑一次并汇总 1/0/0"

OUT2="$(cd "$TMP" && bash scripts/test_addon_retry_path.sh 2>&1)"
expect "$(printf '%s' "$OUT2" | grep -Fq '首轮失败形态：inject' && echo 1 || echo 0)" "校验脚本识别 inject 形态"
expect "$(printf '%s' "$OUT2" | grep -Fq 'ADDON_RETRY_PATH_TEST 4/4' && echo 1 || echo 0)" "重试路径自测 4/4"

# 非自测模式不能被注入逻辑影响：桩环境下应把全部用例各跑一次并全绿。
OUT3="$(cd "$TMP" && bash scripts/test_addon_phrases.sh 2>&1)"
expect "$(printf '%s' "$OUT3" | grep -Fq '首轮跳过真实敲键' && echo 0 || echo 1)" "非自测模式不出现注入文案"

if [ "$fails" -ne 0 ]; then
    echo "ADDON_RETRY_INJECT_TEST FAIL $fails/$checks"
    exit 1
fi
echo "ADDON_RETRY_INJECT_TEST $checks/$checks OK"
