#!/bin/bash
# v0.9.254：编译性能门外部计时探针（不进入发布包）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/scripts/build/liblatency_probe.so}"
mkdir -p "$(dirname "$OUT")"
g++ -std=c++17 -shared -fPIC -O2 -Wall -Wextra \
    -o "$OUT" "$ROOT/scripts/latency_probe.cpp" -ldl
echo "built $OUT"
