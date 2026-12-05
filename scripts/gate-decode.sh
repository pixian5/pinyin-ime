#!/bin/bash
# 默认走稳定门禁（预热 1 + 10 次 + 中位数）；--fast 保留单次自查。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

case "${1:-}" in
  --fast)
    exec node bench/perf/gate-decode.js
    ;;
  "")
    exec bash scripts/gate-stable.sh
    ;;
  *)
    echo "用法: npm run gate:decode [-- --fast]" >&2
    exit 2
    ;;
esac
