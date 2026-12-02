#!/bin/bash
# 日常输入可用性测量：必须包 dbus-run-session，GTK im module 与 fcitx5 才同 bus。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec dbus-run-session -- python3 "$ROOT/scripts/usability_bench.py" "$@"
