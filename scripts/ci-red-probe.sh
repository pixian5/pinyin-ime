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
#
# v0.9.486：修 0.9.485 CI 暴露的「本次序号 +1」口径 bug。CI 当场 gate-stable.sh 失败时
# 已把本 run 的 fail 行追加进工作区 history（GATE HISTORY | fail row，只留痕不进基线），
# 所以探针读到 history 时「当前连红」往往已经把本次算进去了（0.9.485 run 49642056189：
# 探针打「历史连红 2 次 → 第 3 次红」，回捡后真实当前连红 2；0.9.483 那次第 4 同源）。
# 现在先按 (GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT) 查 history 里有没有本 run 的 fail 行：
# 有 → 本次序号就是 STREAK_CUR，不再 +1；没有（本机 / 行没落盘）→ 沿用旧口径 +1。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 0

HISTORY="${HISTORY:-bench/perf-history.tsv}"
KS="${TAIL_SCAN_KS:-3,4,5,10}"
# CONFIG 只给自测用：指向合成阈值文件，生产留空走仓库默认。
CONFIG="${CONFIG:-}"
PREFIX="CI RED PROBE"

# v0.9.500：行数预算常量化（C 方案，预算 25 行）。
# 依据：2026-12-20 拉 4 次判红 run 的 build-eval 日志（49736222036 / 49744794190 /
# 50176325578 / 50213532392），`start`→`done` 整块**全部恰好 25 行**；绿 run 50241694563
# 没有探针块（探针只在判红路径打印）。所以 25 是固定实际长度，预算就定 25：
# 多一行算越界（说明新加了打印却没算预算），少一行允许（依赖探针自身失败跳过）。
# 此前「预算 24」只活在注释里，没有任何兜底；现在统一出口做截断，越界时保留前 24 行 + 一行说明。
PROBE_MAX_LINES="${PROBE_MAX_LINES:-25}"

# 所有输出先攒进数组，由 emit 统一出口打印（trap EXIT 覆盖所有提前 return 的分支）。
PROBE_LINES=()
say() { PROBE_LINES+=("$(printf '%s | %s' "$PREFIX" "$*")"); }

# v0.9.519：超预算时先把「同一宿主的多条 k 切片」压成 1 条（保留最宽窗口）。
# 理由：k 切片是同一台机器、同一窗口的不同尾部宽度，越窄的 k 越容易被单点抖动带偏，
# 红跑当场最该看的是最宽窗口那条；宿主维度不能压（换机器才是真换环境），否则等于
# 用截断把「多宿主都越线」这件事藏掉。压缩只在越预算时发生，未越预算输出一字不变。
# 参数：无；副作用：就地改写 PROBE_LINES，并返回丢弃条数（0 表示没压）。
squash_k() {
  local line out=() dropped=0 pending=""
  for line in "${PROBE_LINES[@]}"; do
    case "$line" in
      # k 切片：先挂起，同组再来一条就覆盖（k 由小到大，覆盖后留下的就是最宽那条），
      # 被覆盖的计入丢弃数。等本组结束时才真正落盘，保证顺序不乱。
      *"|   k "*)
        if [ -n "$pending" ]; then dropped=$((dropped + 1)); fi
        pending="$line"
        ;;
      *)
        # 任何非 k 行都意味着「上一组已结束」，先落盘挂起的那条最宽 k。
        if [ -n "$pending" ]; then out+=("$pending"); pending=""; fi
        out+=("$line")
        ;;
    esac
  done
  if [ -n "$pending" ]; then out+=("$pending"); fi
  PROBE_LINES=("${out[@]}")
  # 丢弃发生在中间，不能只在末行说「截断」了事：补一行压缩说明，放在 done 之前。
  if [ "$dropped" -gt 0 ]; then
    local n2="${#PROBE_LINES[@]}"
    PROBE_LINES=("${PROBE_LINES[@]:0:$((n2 - 1))}" \
      "$(printf '%s | squash | k 切片压缩：丢弃 %d 条较窄 k，每宿主保留最宽一档' "$PREFIX" "$dropped")" \
      "${PROBE_LINES[$((n2 - 1))]}")
  fi
  printf '%s' "$dropped"
}

# 统一出口：未超预算原样打印；超预算先压 k 切片，仍超预算再保留前 MAX-1 行并说明。
# 不改变退出码——探针失败永远不拖红 job（同全脚本约定）。
emit() {
  local n="${#PROBE_LINES[@]}" body i
  if [ "$n" -eq 0 ]; then return 0; fi
  # 越预算的第一手段：压 k 切片（保宿主、保最宽 k），压完再判断一次。
  if [ "$n" -gt "$PROBE_MAX_LINES" ]; then
    squash_k >/dev/null
    n="${#PROBE_LINES[@]}"
  fi
  if [ "$n" -le "$PROBE_MAX_LINES" ]; then
    printf '%s\n' "${PROBE_LINES[@]}"
    return 0
  fi
  body=$((PROBE_MAX_LINES - 1))
  for ((i = 0; i < body; i++)); do
    printf '%s\n' "${PROBE_LINES[$i]}"
  done
  printf '%s | …(截断：探针共 %d 行，预算 %d，已保留前 %d 行)\n' \
    "$PREFIX" "$n" "$PROBE_MAX_LINES" "$body"
}
trap emit EXIT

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
  # v0.9.500：stderr 也走 say（只留前 3 行），否则它绕过预算直接打到 stdout。
  while IFS= read -r line; do
    say "stderr | ${line}"
  done <<< "$(printf '%s\n' "$out" | head -n 3)"
fi

# 只留三类行：总表头、档位档案、尾扫切片。
# 宿主机明细有 40+ 行（每台一行），全打会把红跑日志淹掉——那批数字本地随时能重算，
# 红跑当场真正缺的是「这台机器窗口里有几档」和「墙对窗口宽度有多敏感」。
# v0.9.500：这类行也走 say（此前直接 printf 到 stdout，既绕过预算也让 25 行的顺序错乱）。
while IFS= read -r line; do
  say "$line"
done <<< "$(printf '%s\n' "$out" | awk '
  /^BASELINE AUDIT \|/ { print; next }
  /^BANDS \|/         { print; next }
  /^TAIL SCAN \|/     { print; next }
  /^  k /             { print; next }
  # CAP-BOUND 是 cap 拍板的直接对象，明细行里只保留这一种。
  /CAP-BOUND/         { print "host | " $0; next }
')"
# 4) 本机连红（v0.9.470）。
# 红跑最需要的一句话是「这台机器已经是第几次红了」：第 2 次起多半不是又变慢，
# 而是基线还停在旧档（green-only 不自愈）——那就不该重跑，该刷新基线或换宿主。
# 用 --streak-min 1：本次红之前只要红过一次（历史连红 1）就值得说，默认门槛 2 会把它吞掉。
CPU_MODEL="$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
HOST_FULL="$(hostname 2>/dev/null || true)"
# v0.9.486：history 里是否已经有本 run 的 fail 行（gate-stable 当场落盘）。
# 列位：第 16 列 gate、第 19 列 run_id、第 20 列 run_attempt（0-based 15/18/19）。
# 没有 GITHUB_RUN_ID（本机运行）时保持 0，走旧的「未含本次 → +1」口径。
THIS_RUN_IN_HISTORY=0
RUN_ID="${GITHUB_RUN_ID:-}"
RUN_ATTEMPT="${GITHUB_RUN_ATTEMPT:-}"
if [ -n "$RUN_ID" ]; then
  if awk -F'\t' -v rid="$RUN_ID" -v att="$RUN_ATTEMPT" '
      $19 == rid && (att == "" || $20 == att) && $16 == "fail" { hit = 1 }
      END { exit !hit }' "$HISTORY" 2>/dev/null; then
    THIS_RUN_IN_HISTORY=1
  fi
fi
if [ -n "${CPU_MODEL:-}" ] && [ -n "${HOST_FULL:-}" ]; then
  STREAK_LINE="$(PYTHONPATH=scripts python3 scripts/gate-run-audit.py --env ci --history "$HISTORY" \
      --data host --streak-line --streak-min 1 \
      --cpu "$CPU_MODEL" --host "$HOST_FULL" 2>/dev/null || true)"
  if [ -n "$STREAK_LINE" ]; then
    # 当前连红 n / red-age Xh 从固定字段里取；取不到就给 -，绝不编数。
    STREAK_CUR="$(printf '%s' "$STREAK_LINE" | awk -F' \\| ' '{for(i=1;i<=NF;i++){if($i ~ /^当前连红 /){sub(/^当前连红 /,"",$i); print $i; exit}}}')"
    STREAK_AGE="$(printf '%s' "$STREAK_LINE" | awk -F' \\| ' '{for(i=1;i<=NF;i++){if($i ~ /^red-age /){sub(/^red-age /,"",$i); print $i; exit}}}')"
    if [ "$THIS_RUN_IN_HISTORY" = "1" ]; then
      # v0.9.486：history 已含本次（gate-stable 当场写了 fail 行），当前连红就是本次序号。
      say "streak | 本机历史连红 ${STREAK_CUR:--} 次（red-age ${STREAK_AGE:--}）| history 已含本次（gate-stable 当场落盘 fail 行），本次即第 ${STREAK_CUR:--} 次红 | 若为第 2 次起，优先查基线是否停在旧档，别急着重跑"
    else
      say "streak | 本机历史连红 ${STREAK_CUR:--} 次（red-age ${STREAK_AGE:--}）| history 未含本次，本次为第 $(( ${STREAK_CUR:-0} + 1 )) 次红 | 若为第 2 次起，优先查基线是否停在旧档，别急着重跑"
    fi
  else
    if [ "$THIS_RUN_IN_HISTORY" = "1" ]; then
      # 已含本次却拿不到连红行：多半是 (cpu,host) 双键没挑到唯一记录——如实说，不编序号。
      say "streak | 本机历史连红 - 次（history 已含本次，但 --streak-line 未给出唯一连红记录）"
    else
      say "streak | 本机历史无连红记录（history 未含本次）"
    fi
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

# v0.9.488：第 6 段「拍板旋钮摘要（axes）」。红跑当场只有本机 self 与全表 BANDS/TAIL；
# 待拍板的 cap 4.1 / refresh k4 / combo / 按宿主分布这些全表数字此前都得事后手敲
# gate-backtest.py。这里每件工具只取**首行总表**各打一行（4 行，行数预算 25 内）：
#   axes | cap | CAP SCAN 首行（基准 cap vs cap 4.1 各剩几次红）
#   axes | combo | COMBO SCAN 首行（cap 4.1 + refresh k 4）
#   axes | host | BY HOST 首行（红/硬红摊在几台 CPU）→ v0.9.489 起换成 --host-axes 候选逐宿主 3 行
#   axes | rescue | REFRESH RESCUE 首行（k 4 救回几条）
# 只读、失败只打一行、不改 job 结论（同全脚本约定）。
axis_line() { # 标签，行首正则，gate-backtest 参数…
  local tag="$1"; shift
  local pat="$1"; shift
  local line
  line="$(PYTHONPATH=scripts python3 scripts/gate-backtest.py --env ci --history "$HISTORY" "$@" 2>/dev/null | grep -m1 -E "$pat" || true)"
  if [ -n "$line" ]; then
    say "axes | ${tag} | ${line}"
  else
    say "axes | ${tag} | 取证失败，跳过（不影响 job 结论）"
  fi
}
# v0.9.489：第 6 段把 `axes | host` 从「BY HOST 首行」换成 `--host-axes` 的候选逐宿主并排
# （cap 4.1 / k 4 / cap 4.1 + k 4 各一行，跳过基准行——基准数字 cap/combo 行已有）。
# 回答红跑当场最想知道的：「这几套旋钮拍下去，每台宿主各剩几次红」。
# 只打候选行 3 行，探针实测 21→23 行（预算 25 内）。
axis_lines() { # 标签，行首正则，排除正则（空不过滤），gate-backtest 参数…
  local tag="$1"; shift
  local pat="$1"; shift
  local excl="$1"; shift
  local lines
  lines="$(PYTHONPATH=scripts python3 scripts/gate-backtest.py --env ci --history "$HISTORY" "$@" 2>/dev/null \
    | grep -E "$pat" | { if [ -n "$excl" ]; then grep -vE "$excl" || true; else cat; fi; } || true)"
  if [ -n "$lines" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && say "axes | ${tag} | ${line}"
    done <<< "$lines"
  else
    say "axes | ${tag} | 取证失败，跳过（不影响 job 结论）"
  fi
}
# v0.9.504：CI 已切 abs（0.9.501），ratio 旋钮（cap 4.1 / refresh k / combo）在 abs 口径下没有意义，
# 红跑日志还印这几行只会误导排查方向。这里先解析「本次 CI 到底按哪个口径判」，再分叉：
#   abs   → 只打「红的是哪几台」（复用 abs-red-report，最多 4 行）
#   ratio → 保留原 axes 六行摘要
# 口径解析顺序与门禁一致：显式 PINYIN_IME_GATE_MODE > 配置 ci_mode（自测用 --config 传合成文件）> ratio。
EFF_MODE="${PINYIN_IME_GATE_MODE:-}"
if [ -z "$EFF_MODE" ]; then
  MODE_SHELL="$(python3 scripts/perf_thresholds.py $([ -n "$CONFIG" ] && printf -- '--config %s' "$CONFIG") --shell 2>/dev/null || true)"
  EFF_MODE="$(printf '%s\n' "$MODE_SHELL" | sed -n 's/^CI_MODE=//p' | head -n 1)"
fi
[ -z "$EFF_MODE" ] && EFF_MODE="ratio"
if [ "$EFF_MODE" = "abs" ]; then
  # ratio 口径不额外打 mode 行（axes 六行已隐含 ratio，且预算卡 25 行不留余量）。
  say "mode | abs | CI 判定口径（ratio 旋钮不适用，红 = p95 > abs 4.0；下列红宿主只取最近 ${PROBE_SINCE_H:-24}h）"
  # abs：红 = p95 > ci_abs_ms。这里取 summary + 前 5 台宿主（v0.9.522：压 k 切片后真实红跑只 21 行，
  # 预算有余量；多宿主红跑——比如整批换 runner——多看到两台就能立刻分辨「单机」还是「整批」）。
  # 真超预算由 emit 先压 k 切片、再截断。
  # v0.9.508：默认只看最近 24h。全量会把口径切换前的旧红一起报（0.9.507 实测 33 条全在切换前），
  # 红跑日志里读到「red 33」会以为是本次崩了；窗口内 0 红时 summary 的 dropped 字段已如实写出被截掉的量。
  PROBE_SINCE_H="${PINYIN_IME_PROBE_SINCE_H:-24}"
  SINCE_TS="$(python3 - "$PROBE_SINCE_H" <<'PYTS'
import sys
from datetime import datetime, timedelta, timezone
print((datetime.now(timezone.utc) - timedelta(hours=float(sys.argv[1]))).isoformat(timespec="seconds"))
PYTS
)"
  ABS_LINES="$(PYTHONPATH=scripts python3 scripts/abs-red-report.py --history "$HISTORY" --env ci --top 5 --since "$SINCE_TS" 2>/dev/null || true)"
  if [ -n "$ABS_LINES" ]; then
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      # v0.9.509：窗口内 0 红是「好结论」，别让人再从 `red 0 | dropped rows … red 33` 里自己推。
      # 不改行数（预算卡 25 行），只在 summary 的 red 0 后面加一句结论。
      case "$line" in
        "ABS RED | summary | "*"| red 0 |"*)
          line="$(printf '%s' "$line" | sed 's/| red 0 |/| red 0（窗口内无红，被截掉的旧红见 dropped）|/')" ;;
      esac
      say "${line#ABS RED | }"
    done <<< "$ABS_LINES"
  else
    say "abs | 取证失败，跳过（不影响 job 结论）"
  fi
  say "done"
  exit 0
fi

# v0.9.490：补第 7 条 axes 摘要 `eff`——CAP SCAN 的「被 cap 削了多少行 / eff-factor」行。
# cap 4.0 红数与 cap 4.1 红数只说明差几个，eff 行回答「cap 把 1.15 的余量实际削到了多少」。
# 只取基准 cap 4 的 eff 行（被削 / 未被削两种文案都算命中）；探针实测 23→24 行（预算 25 内，超 25 由 emit 截断）。
axis_line eff '^CAP SCAN \| env ci \| (cap 4 (被|未被) cap 削|无 judge=ratio)' --cap-scan 4.0,4.1
axis_line cap '^CAP SCAN \|' --cap-scan 4.0,4.1
axis_line combo '^COMBO SCAN \|' --combo-scan 4.1:4
axis_lines host '^HOST AXIS \|' '基准 green@4' --host-axes cap:4.1,k:4,combo:4.1:4
axis_line rescue '^REFRESH RESCUE \|' --refresh-k 4 --refresh-rescue

say "done"
exit 0