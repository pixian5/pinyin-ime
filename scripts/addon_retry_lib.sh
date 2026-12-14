#!/bin/bash
# addon 长句重试判定（v0.9.443）
#
# 把这套判定从真实上屏脚本里抽出来，便于毫秒级单测：
# 只有「长句(默认 >=54 字母) + 第一次尝试」才允许原样重试一次；
# 短句、第二次及以后的尝试都不再重试，避免把真实回归吞掉。
ADDON_LONG_SENTENCE_MIN="${ADDON_LONG_SENTENCE_MIN:-54}"

# 用法：addon_should_retry_long_sentence <字母数> <第几次尝试>
# 返回 0 表示应当原样重试，1 表示不重试。
addon_should_retry_long_sentence() {
    local len="${1:-0}" attempt="${2:-0}"
    case "$len" in ''|*[!0-9]*) return 1 ;; esac
    case "$attempt" in ''|*[!0-9]*) return 1 ;; esac
    [ "$len" -ge "$ADDON_LONG_SENTENCE_MIN" ] && [ "$attempt" -eq 1 ]
}
