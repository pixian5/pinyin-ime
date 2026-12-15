#!/usr/bin/env bash
# v0.9.466：红跑当场取证。
#
# 动机：0.9.462~0.9.465 把「墙是旧账」「机器有两档」做成了只读参数，但每次红跑之后，
# 还是得人工去拉日志、找 host、手敲 --tail-scan / --bands 才看得见答案。
# 取证链路最后一公里在这里补上：build-eval 红时自动跑一次，把结论直接落在 run 日志里。
#
# 只读：不改阈值、不改判定、不写仓库；脚本自身任何失败都只打一行、以 0 退出，
# 绝不影响 job 结论（红跑归因 ci-red-attrib.sh 同款约定）。
#
# v0.9.470：补「这是本机第几次红」。归因只能判「同机上一条也是 fail」（baseline-deadlock），
# 给不出连红长度；而待拍板的「同机连红 N 次刷新基线」里，N 的依据正是连红长度。
# 注意 history 尚未含本次（回捡才写入），所以打印的是「历史连红 n 次 → 本次为第 n+1 次」。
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
# 4) 本机连红（v0.9.470）。
# 红跑最需要的一句话是「这台机器已经是第几次红了」：第 2 次起多半不是又变慢，
# 而是基线还停在旧档（green-only 不自愈）——那就不该重跑，该刷新基线或换宿主。
# 用 --streak-min 1：本次红之前只要红过一次（历史连红 1）就值得说，默认门槛 2 会把它吞掉。
CPU_MODEL="$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
HOST_FULL="$(hostname 2>/dev/null || true)"
if [ -n "${CPU_MODEL:-}" ] && [ -n "${HOST_FULL:-}" ]; then
  STREAK_LINE="$(PYTHONPATH=scripts python3 scripts/gate-run-audit.py --env ci --history "$HISTORY" \
      --data host --streak-line --streak-min 1 \
      --cpu "$CPU_MODEL" --host "$HOST_FULL" 2>/dev/null || true)"
  if [ -n "$STREAK_LINE" ]; then
    # 当前连红 n / red-age Xh 从固定字段里取；取不到就给 -，绝不编数。
    STREAK_CUR="$(printf '%s' "$STREAK_LINE" | awk -F' \\| ' '{for(i=1;i<=NF;i++){if($i ~ /^当前连红 /){sub(/^当前连红 /,"",$i); print $i; exit}}}')"
    STREAK_AGE="$(printf '%s' "$STREAK_LINE" | awk -F' \\| ' '{for(i=1;i<=NF;i++){if($i ~ /^red-age /){sub(/^red-age /,"",$i); print $i; exit}}}')"
    say "streak | 本机历史连红 ${STREAK_CUR:--} 次（red-age ${STREAK_AGE:--}）| history 未含本次，本次为第 $(( ${STREAK_CUR:-0} + 1 )) 次红 | 若为第 2 次起，优先查基线是否停在旧档，别急着重跑"
  else
    say "streak | 本机历史无连红记录（history 未含本次）"
  fi
fi

# 5) 本次红的宿主自己（v0.9.475）。
# 0.9.474 那次真红证明前面四段会「跑偏」：探针打的全是 cap-bound 宿主与多档宿主，
# 而失败的 9V45 是 ratio 红（cap 没钉住、窗口单档）——**红的是谁，日志里一个字都没有**，
# 四段全在讲 7763/8370C 的 cap 墙。这里按 (cpu, host) 双键把本机单独打一行，
# 字段全部取自 gate-baseline-audit 的同一份计算（不在这里另拼数字）。
if [ -n "${CPU_MODEL:-}" ] && [ -n "${HOST_FULL:-}" ]; then
  SELF_ARGS=(--env ci --history "$HISTORY" --focus-host "$HOST_FULL" --focus-cpu "$CPU_MODEL" --focus-line)
  [ -n "$CONFIG" ] && SELF_ARGS+=(--config "$CONFIG")
  SELF_LINE="$(PYTHONPATH=scripts python3 scripts/gate-baseline-audit.py "${SELF_ARGS[@]}" 2>/dev/null || true)"
  case "$SELF_LINE" in
    "HOST FOCUS | "*)
      say "self | ${SELF_LINE#HOST FOCUS | }" ;;
    "HOST FOCUS MISS"*)
      say "self | 本机 ${HOST_FULL} / ${CPU_MODEL} 在 history 里没有合规样本（首次分到这台，或被 cap 筛掉）" ;;
    *)
      say "self | 取证失败，跳过（不影响 job 结论）" ;;
  esac
else
  say "self | 本机 cpu/host 不可读，跳过"
fi

say "done"
exit 0