#!/bin/bash
# 校验门禁实际使用的 CLI 版本与仓库 VERSION 一致。
# 背景：history 的 version 列取自 VERSION 文件；若调用的是旧二进制（例如 chroot
# 里未重建的 0.9.356），样本会被记到新版本名下，污染趋势与 ratio 基线。
# 取不到版本（--version 失败/旧构建不支持）时只告警，不阻断；
# PINYIN_IME_ALLOW_CLI_VERSION_MISMATCH=1 可显式放行版本不一致（仅调试用）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI_BIN="${PINYIN_IME_CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
VERSION_FILE="$(tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null || true)"
# v0.9.386：顺带体检 CLI 实际加载的 libime 数据。门禁 CLI 走 ld-linux 启在宿主机上，
# 解析到的是宿主机的 sc.dict/zh_CN.lm（2022 版），与快照/CI 的 2024 版不是同一份；
# 只报警、不阻断（换发行版、自带 libime 都是合法场景），但不该看不见。
if [ -x "$ROOT/scripts/check_cli_data.py" ]; then
  python3 "$ROOT/scripts/check_cli_data.py" --cli "$CLI_BIN" >&2 || true
fi
CLI_VERSION=""
if [ -e "$CLI_BIN" ] || command -v "$CLI_BIN" >/dev/null 2>&1; then
  CLI_VERSION="$("$CLI_BIN" --version 2>/dev/null \
    | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' \
    | head -1 || true)"
fi
if [ -z "$CLI_VERSION" ]; then
  echo "CLI VERSION | unknown（取不到 --version，跳过校验）| VERSION ${VERSION_FILE:-unknown}" >&2
  exit 0
fi
if [ "$CLI_VERSION" = "$VERSION_FILE" ]; then
  echo "CLI VERSION | $CLI_VERSION | ok" >&2
  exit 0
fi
if [ "${PINYIN_IME_ALLOW_CLI_VERSION_MISMATCH:-0}" = "1" ]; then
  echo "CLI VERSION | warn cli $CLI_VERSION != VERSION $VERSION_FILE（已显式放行）" >&2
  exit 0
fi
echo "CLI VERSION | fail cli $CLI_VERSION != VERSION $VERSION_FILE，拒绝把样本记到错误版本（先跑 bash scripts/rebuild_gate_cli.sh 重建；PINYIN_IME_ALLOW_CLI_VERSION_MISMATCH=1 可放行）" >&2
exit 3
