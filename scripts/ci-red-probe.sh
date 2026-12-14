#!/usr/bin/env bash
# v0.9.466：红跑当场取证。
#
# 动机：0.9.462~0.9.465 把「墙是旧账」「机器有两档」做成了只读参数，但每次红跑之后，
# 还是得人工去拉日志、找 host、手敲 --tail-scan / --bands 才看得见答案。
# 取证链路最后一公里在这里补上：build-eval 红时自动跑一次，把结论直接落在 run 日志里。
#
# 只读：不改阈值、不改判定、不写仓库；脚本自身任何失败都只打一行、以 0 退出，
# 绝不影响 job 结论（红跑归因 ci-red-attrib.sh 同款约定）。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 0

HISTORY="${HISTORY:-bench/perf-history.tsv}"
KS="${TAIL_SCAN_KS:-3,4,5,10}"
# CONFIG 只给自测用：指向合成阈值文件，生产留空走仓库默认。
CONFIG="${CONFIG:-}"
PREFIX="CI RED PROBE"

say() { printf '%s | %s\n' "$PREFIX" "$*"; }

say "start | history ${HISTORY} | tail-scan ${KS}"

if [ ! -s "$HISTORY" ]; then
  say "skip | history 不存在或为空（可能红在门禁之前，本 run 没有门禁行）"
  exit 0
fi

ARGS=(--env ci --history "$HISTORY" --tail-scan "$KS")
[ -n "$CONFIG" ] && ARGS+=(--config "$CONFIG")
out="$(PYTHONPATH=scripts python3 scripts/gate-baseline-audit.py "${ARGS[@]}" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ]; then
  say "warn | 审计退出码 ${rc}，跳过（不影响 job 结论）"
  printf '%s\n' "$out" | sed "s/^/${PREFIX} | stderr | /"
  exit 0
fi

# 只留三类行：总表头、档位档案、尾扫切片。
# 宿主机明细有 40+ 行（每台一行），全打会把红跑日志淹掉——那批数字本地随时能重算，
# 红跑当场真正缺的是「这台机器窗口里有几档」和「墙对窗口宽度有多敏感」。
printf '%s\n' "$out" | awk -v p="$PREFIX" '
  /^BASELINE AUDIT \|/ { print p " | " $0; next }
  /^BANDS \|/         { print p " | " $0; next }
  /^TAIL SCAN \|/     { print p " | " $0; next }
  /^  k /             { print p " | " $0; next }
  # CAP-BOUND 是 cap 拍板的直接对象，明细行里只保留这一种。
  /CAP-BOUND/         { print p " | host | " $0; next }
'
say "done"
exit 0