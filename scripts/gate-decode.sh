#!/bin/bash
# 默认走稳定门禁（预热 1 + 10 次 + 中位数）；--fast 保留单次自查。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

case "${1:-}" in
  --fast)
    ENV_LABEL="${PINYIN_IME_GATE_ENV:-local}"
    if [ -z "${PINYIN_IME_GATE_ENV:-}" ] && [ "${CI:-}" = "true" ]; then ENV_LABEL=ci; fi
    if ! MODEL_LINE="$(python3 "$ROOT/scripts/check_host_model.py" 2>&1)"; then
      echo "GATE DECODE FAIL: 机型校验未通过 | $MODEL_LINE" >&2
      exit 3
    fi
    echo "GATE MODEL | $MODEL_LINE" >&2
    THRESH_LINE="$(python3 scripts/gate-threshold.py \
      --env "$ENV_LABEL" --history "$ROOT/bench/perf-history.tsv" \
      --abs "${PINYIN_IME_DECODE_ABS_INC_MS:-3.3}" \
      --abs-ci "${PINYIN_IME_GATE_CI_ABS_MS:-5.1}" \
      --factor "${PINYIN_IME_GATE_REL_FACTOR:-1.25}" \
      --cap "${PINYIN_IME_GATE_ABS_CAP_MS:-4.0}" \
      --mode "${PINYIN_IME_GATE_MODE:-relative}")"
    IFS=$'\t' read -r THR _ _ _ _ _ _ _ _ _ _ _ _ <<< "$THRESH_LINE"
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
