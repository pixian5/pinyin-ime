#!/bin/bash
# addon 验收日志标记契约（v0.9.450）
#
# 背景：0.9.444 的校验脚本把「首轮失败」写死成「⚠ 自测注入」，0.9.445 生产端改走
# 「🧾 首轮失败证据」后校验端没跟上，0.9.448 真实抖动时整 job 被判红。
# 这里把「生产端打印的标记」和「校验端断言的标记」收敛成同一份常量：
#   - test_addon_phrases.sh 只引用常量打印，不再写字面量；
#   - test_addon_retry_path.sh 只引用常量/判定函数，不再写字面量。
# 以后改文案只改本文件，且 ci_static 会禁止两个脚本再出现硬编码标记。

# 首轮成功但自测人为注入失败（ADDON_RETRY_SELFTEST=1 且首轮真的通过）。
ADDON_LOG_INJECT="⚠ 自测注入"
# 首轮真实失败，完整日志已复制到证据目录（0.9.445 起）。
ADDON_LOG_EVIDENCE="🧾 首轮失败证据"
# 证据复制失败，但重试照常进行（不改变判定）。
ADDON_LOG_EVIDENCE_FAIL="⚠ 首轮失败证据落盘失败"
# 进入原样重试；生产端会在后面追加原因说明。
ADDON_LOG_RETRY="↻ 长句失败，原样重试一次"
# 单条用例通过 / 全量收尾。
ADDON_LOG_PASS="✅ "
ADDON_LOG_ALL_PASS="全部通过 ✅"
# 汇总行前缀，后接「N 通过，N 失败，N 跳过」。
ADDON_LOG_SUMMARY="addon 多短语验收："

# 汇总行：addon_log_summary_line <通过> <失败> <跳过>
addon_log_summary_line() {
    printf '%s%s 通过，%s 失败，%s 跳过\n' "$ADDON_LOG_SUMMARY" "$1" "$2" "$3"
}

# 判定这一次自测的首轮失败属于哪种形态（只读）：
#   inject   —— 人为注入（首轮其实通过了）
#   evidence —— 首轮真实抖动失败，证据已落盘
#   none     —— 没看到任何首轮失败标记
# 两者都出现时按 inject 返回（注入模式优先，说明自测开关生效）。
addon_log_first_fail_kind() { # 日志文件
    local file="$1"
    [ -f "$file" ] || { echo none; return 0; }
    if grep -Fq "$ADDON_LOG_INJECT" "$file"; then
        echo inject
    elif grep -Fq "$ADDON_LOG_EVIDENCE" "$file"; then
        echo evidence
    else
        echo none
    fi
}