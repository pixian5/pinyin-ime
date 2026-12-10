#!/bin/bash
# 默认走稳定门禁（预热 1 + 10 次 + 中位数）；--fast 保留单次自查。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

case "${1:-}" in
  --fast)
    ENV_LABEL="${PINYIN_IME_GATE_ENV:-local}"
    if [ -z "${PINYIN_IME_GATE_ENV:-}" ] && [ "${CI:-}" = "true" ]; then ENV_LABEL=ci; fi
    THRESHOLD_CONFIG="${PINYIN_IME_THRESHOLD_CONFIG:-$ROOT/bench/perf/thresholds.json}"
    export PINYIN_IME_THRESHOLD_CONFIG="$THRESHOLD_CONFIG"
    if ! THRESHOLD_SHELL="$(python3 "$ROOT/scripts/perf_thresholds.py" --config "$THRESHOLD_CONFIG" --shell 2>&1)"; then
      echo "GATE DECODE FAIL: 阈值配置不可用 | $THRESHOLD_SHELL" >&2
      exit 2
    fi
    eval "$THRESHOLD_SHELL"
    # v0.9.375：与 gate-stable 共用同一套模式解析，避免 CI 侧两入口口径不一致。
    # shellcheck source=scripts/lib_gate_mode.sh
    . "$ROOT/scripts/lib_gate_mode.sh"
    RATIO_GLOBAL="${PINYIN_IME_GATE_RATIO_GLOBAL:-$RATIO_GLOBAL_FALLBACK}"
    RATIO_GLOBAL_ARGS=()
    if [ "$RATIO_GLOBAL" = "1" ]; then RATIO_GLOBAL_ARGS=(--ratio-global); fi
    if ! MODEL_LINE="$(python3 "$ROOT/scripts/check_host_model.py" 2>&1)"; then
      echo "GATE DECODE FAIL: 机型校验未通过 | $MODEL_LINE" >&2
      exit 3
    fi
    echo "GATE MODEL | $MODEL_LINE" >&2
    # CLI 版本校验：与 gate-stable 共用同一脚本，避免快测样本记错版本。
    if ! "$ROOT/scripts/check_cli_version.sh"; then
      echo "GATE DECODE FAIL: CLI 版本与 VERSION 不一致，拒绝采样" >&2
      exit 3
    fi
    THRESH_LINE="$(python3 scripts/gate-threshold.py \
      --env "$ENV_LABEL" --history "$ROOT/bench/perf-history.tsv" \
      --abs "${PINYIN_IME_DECODE_ABS_INC_MS:-$LOCAL_ABS_MS}" \
      --abs-ci "${PINYIN_IME_GATE_CI_ABS_MS:-$CI_ABS_MS}" \
      --factor "${PINYIN_IME_GATE_REL_FACTOR:-$RELATIVE_FACTOR}" \
      --cap "${PINYIN_IME_GATE_ABS_CAP_MS:-$CAP_MS}" \
      --guard "${PINYIN_IME_GATE_GUARD_MS:-$RELATIVE_GUARD_MS}" \
      --ratio-factor "${PINYIN_IME_GATE_RATIO_FACTOR:-$RATIO_FACTOR}" \
      "${RATIO_GLOBAL_ARGS[@]}" \
      --mode "$(gate_effective_mode "$ENV_LABEL")")"
    # v0.9.374：第 2 字段是判定方式（ratio/relative/abs），透传给 JS 写进
    # history 第 17 列。快测的 thr 有时就是 ratio 算出来的，若不记下来，
    # 回放脚本会把这些行当 abs 判定，或反过来把 abs 行套 ratio 阈值。
    IFS=$'\t' read -r THR JUDGE_MODE _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ <<< "$THRESH_LINE"
    export PINYIN_IME_GATE_JUDGE_MODE="${JUDGE_MODE:-abs}"
    PINYIN_IME_DECODE_ABS_INC_MS="$THR" exec node bench/perf/gate-decode.js
    ;;
  "")
    exec bash scripts/gate-stable.sh
    ;;
  *)
    echo "用法: npm run gate:decode [-- --fast]" >&2
    exit 2
    ;;
esac
