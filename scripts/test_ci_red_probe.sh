#!/usr/bin/env bash
# ci-red-probe.sh 的自测：红跑探针只能「多打信息」，绝不能改变 job 结论。
#
# 三个必须成立的契约：
#   1. 正常仓库 → 打出总表头 / 档位 / 尾扫切片，且宿主明细被过滤（否则日志被 40+ 行淹没）；
#   2. history 缺失或为空 → 打 skip 并以 0 退出（红在门禁之前时就是这个形态）；
#   3. 审计自身失败（坏 config）→ 打 warn 并以 0 退出（探针挂掉不许把红跑变成「因探针而红」）。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
SCRIPT="scripts/ci-red-probe.sh"
EXPECTED_CHECKS=47
checks=0
fails=0

expect() {
  local cond="$1" msg="$2"
  checks=$((checks + 1))
  if [ "$cond" = "1" ]; then
    echo "PASS $msg"
  else
    echo "FAIL $msg"
    fails=$((fails + 1))
  fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

HEADER='timestamp	version	mode	p50_ms	p95_ms	p99_ms	mean_ms	env	thr_ms	margin_pct	cpu_model	cpu_cores	host_name	host	load1	gate	judge	data'
hrow() { # p95 cpu cores host thr ts
  local p95="$1" cpu="$2" cores="$3" host="$4" thr="$5" ts="$6"
  local margin
  margin="$(awk -v t="$thr" -v p="$p95" 'BEGIN{printf "%.2f", (t-p)/t*100}')"
  printf '%s\t0.9.466\tdecode-ci\t2.000\t%s\t0.000\t0.000\tci\t%s\t%s\t%s\t%s\t%s\t\t0.5\tok\tunknown\thost\n' \
    "$ts" "$p95" "$thr" "$margin" "$cpu" "$cores" "$host"
}

# 双档宿主（1.99 一档、2.56 一档）+ 单档宿主，thr 顶 cap 造 CAP-BOUND。
HIST="$TMP/history.tsv"
{
  echo "$HEADER"
  hrow 1.99 "Probe CPU" 4 "host-band" 3.8 "2026-12-12T01:00:00+08:00"
  hrow 1.99 "Probe CPU" 4 "host-band" 3.8 "2026-12-12T01:01:00+08:00"
  hrow 2.00 "Probe CPU" 4 "host-band" 3.8 "2026-12-12T01:02:00+08:00"
  hrow 2.56 "Probe CPU" 4 "host-band" 3.8 "2026-12-12T02:00:00+08:00"
  hrow 2.57 "Probe CPU" 4 "host-band" 3.8 "2026-12-12T02:01:00+08:00"
  hrow 2.60 "Probe CPU" 4 "host-band" 3.8 "2026-12-12T02:02:00+08:00"
  hrow 2.00 "Probe CPU" 4 "host-single" 3.8 "2026-12-12T01:00:00+08:00"
  hrow 2.05 "Probe CPU" 4 "host-single" 3.8 "2026-12-12T01:01:00+08:00"
  hrow 2.08 "Probe CPU" 4 "host-single" 3.8 "2026-12-12T01:02:00+08:00"
} > "$HIST"
CFG="$TMP/thresholds.json"
printf '{"window": 10, "cap_ms": 4.0, "ratio_factor": 1.15}\n' > "$CFG"

out="$(HISTORY="$HIST" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"
rc=$?
expect "$([ "$rc" = "0" ] && echo 1 || echo 0)" "正常 history：探针以 0 退出"
expect "$(printf '%s' "$out" | grep -q 'CI RED PROBE | start' && echo 1 || echo 0)" "打 start 行"
expect "$(printf '%s' "$out" | grep -q 'CI RED PROBE | BASELINE AUDIT |' && echo 1 || echo 0)" "打总表头"
expect "$(printf '%s' "$out" | grep -q 'CI RED PROBE | BANDS | host host-band' && echo 1 || echo 0)" "打多档宿主的档位档案"
expect "$(printf '%s' "$out" | grep -q 'CI RED PROBE | TAIL SCAN |' && echo 1 || echo 0)" "打尾扫切片"
# 宿主明细每台一行（40+ 行）必须被过滤掉：输出只能由白名单前缀组成，
# 否则读红跑日志的人又要在一屏明细里找那三行关键信息。
bad_lines="$(printf '%s\n' "$out" | grep -vcE \
  'CI RED PROBE \| (start|done|BASELINE AUDIT \||BANDS \||TAIL SCAN \||  k |host \||streak \||self \||squash \||axes \|)' || true)"
expect "$([ "${bad_lines:-0}" = "0" ] && echo 1 || echo 0)" "输出只含白名单行（越界 ${bad_lines:-0} 行）"
lines="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
# v0.9.500：上限与脚本常量统一为 25（生产红跑实测 25 行，4/4 run），不再是写死的 24。
expect "$([ "$lines" -le 25 ] && echo 1 || echo 0)" "输出行数受控（实测 ${lines} 行 <= 25）"
expect "$(grep -Fq 'PROBE_MAX_LINES:-25' "$SCRIPT" && echo 1 || echo 0)" "默认预算常量为 25（与生产实测一致）"
expect "$(printf '%s' "$out" | grep -q '截断' && echo 0 || echo 1)" "25 行以内不触发截断"
# 截断兜底必须真的生效：把预算压到 8，输出正好 8 行且末行是截断说明（行内容不再按白名单校验）。
out_cut="$(HISTORY="$HIST" CONFIG="$CFG" PROBE_MAX_LINES=8 bash "$SCRIPT" 2>&1)"
cut_lines="$(printf '%s\n' "$out_cut" | wc -l | tr -d ' ')"
expect "$([ "$cut_lines" = "8" ] && printf '%s' "$out_cut" | tail -n 1 | grep -q '…(截断：探针共' && echo 1 || echo 0)" \
  "超预算截断到 8 行且末行说明总行数（实测 ${cut_lines} 行）"

# v0.9.519：越预算的第一手段是「压 k 切片」——宿主行一条不少，每组只留最宽 k，
# 并补一行 squash 说明；只有压完仍超预算才走截断。
# 这里把预算设成「满额行数 - 1」，保证必然越界但压完一定回得来，专门验压缩本身。
out_sq="$(HISTORY="$HIST" CONFIG="$CFG" PROBE_MAX_LINES=$((lines - 1)) bash "$SCRIPT" 2>&1)"
sq_scan="$(printf '%s\n' "$out_sq" | grep -c '| TAIL SCAN |')"
sq_k="$(printf '%s\n' "$out_sq" | grep -c '|   k ')"
full_scan="$(printf '%s\n' "$out" | grep -c '| TAIL SCAN |')"
expect "$(printf '%s' "$out_sq" | grep -q '| squash | k 切片压缩' && echo 1 || echo 0)" \
  "越预算时打 squash 压缩说明行"
expect "$([ "$sq_scan" = "$full_scan" ] && echo 1 || echo 0)" \
  "压缩后宿主尾扫段一条不少（${sq_scan}/${full_scan}）"
expect "$([ "$sq_k" = "$sq_scan" ] && echo 1 || echo 0)" \
  "压缩后每组只剩 1 条 k（k ${sq_k} 条 / 宿主 ${sq_scan} 台）"
expect "$(printf '%s' "$out_sq" | grep -Fq '|   k  5 |' && echo 1 || echo 0)" \
  "压缩保留的是最宽 k（k5 未丢）"

# v0.9.488：第 6 段 axes 摘要（cap / combo / host / rescue 各一行）。
# 夹具是 unknown 旧行，四件工具都会回「无 judge=ratio 家族样本」——只要摘要行本身在场即可。
expect "$(printf '%s' "$out" | grep -q 'axes | cap | CAP SCAN |' && echo 1 || echo 0)" "夹具 unknown 行也打 axes | cap 摘要行"
expect "$(printf '%s' "$out" | grep -q 'axes | combo | COMBO SCAN |' && echo 1 || echo 0)" "夹具 unknown 行也打 axes | combo 摘要行"
expect "$(printf '%s' "$out" | grep -q 'axes | eff | CAP SCAN | env ci | 无 judge=ratio' && echo 1 || echo 0)" "夹具 unknown 行也打 axes | eff 摘要行"
expect "$(printf '%s' "$out" | grep -q 'axes | host | HOST AXIS |' && echo 1 || echo 0)" "夹具 unknown 行也打 axes | host 摘要行"
expect "$(printf '%s' "$out" | grep -q 'axes | rescue | REFRESH RESCUE |' && echo 1 || echo 0)" "夹具 unknown 行也打 axes | rescue 摘要行"

# 有 ratio 样本时，axes 摘要必须来自 gate-backtest 的真实数字（不是占位符）。
AXES_HIST="$TMP/axes.tsv"
{
  printf '%s\trun_id\trun_attempt\n' "$HEADER"
  axes_row() { # p95 thr margin gate rid ts
    printf '%s\t0.9.487\tdecode-ci\t2.000\t%s\t0.000\t0.000\tci\t%s\t%s\tProbe CPU\t4\thost-x\tProbe CPU|4|16367500 kB\t0.5\t%s\tratio\thost\t%s\t1\n' \
      "$6" "$1" "$2" "$3" "$4" "$5"
  }
  axes_row 2.000 3.000 33.33 ok r1 "2026-12-12T01:00:00+08:00"
  axes_row 2.010 3.000 33.00 ok r1 "2026-12-12T01:01:00+08:00"
  axes_row 2.020 3.000 32.67 ok r2 "2026-12-12T02:00:00+08:00"
  axes_row 4.100 3.800 -7.89 fail r3 "2026-12-12T03:00:00+08:00"
  axes_row 4.200 3.800 -10.53 fail r4 "2026-12-12T04:00:00+08:00"
} > "$AXES_HIST"
out_axes="$(HISTORY="$AXES_HIST" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"; rc_axes=$?
expect "$([ "$rc_axes" = "0" ] && printf '%s' "$out_axes" | grep -q 'axes | cap | CAP SCAN | env ci | 样本 5 | 基准 cap 4 红 2 | cap 4.1 红 2' && echo 1 || echo 0)" \
  "axes | cap 给 CAP SCAN 真实首行（样本 5 / 基准 红 2）"
expect "$(printf '%s' "$out_axes" | grep -q 'axes | combo | COMBO SCAN | env ci | 样本 5 | 基准 green@4 红 2 | cap 4.1 + refresh k 4 红 2' && echo 1 || echo 0)" \
  "axes | combo 给 COMBO SCAN 真实首行"
expect "$(printf '%s' "$out_axes" | grep -q 'axes | host | HOST AXIS | env ci | cap 4.1 | 红 2 行（+0）| 硬红剩 2/2 | Probe CPU 2/2（+0）' && echo 1 || echo 0)" \
  "axes | host 给 host-axes 候选真实行（cap 4.1 逐宿主）"
host_axes_lines="$(printf '%s\n' "$out_axes" | grep -c 'axes | host | HOST AXIS |' || true)"
expect "$([ "${host_axes_lines:-0}" = "3" ] && ! printf '%s' "$out_axes" | grep -q 'axes | host | HOST AXIS | env ci | 样本' && echo 1 || echo 0)" \
  "axes | host 跳过基准行、只打候选 3 行（实测 ${host_axes_lines:-0} 行）"
expect "$(printf '%s' "$out_axes" | grep -q 'axes | eff | CAP SCAN | env ci | cap 4 未被 cap 削任何行（eff-factor 全为名义 1.150）' && echo 1 || echo 0)" \
  "axes | eff 给 cap eff 真实行（未被削文案）"
expect "$(printf '%s' "$out_axes" | grep -q 'axes | rescue | REFRESH RESCUE | env ci | k 4 | 红 2 次 run-unit' && echo 1 || echo 0)" \
  "axes | rescue 给 REFRESH RESCUE 真实首行"
axes_lines="$(printf '%s\n' "$out_axes" | wc -l | tr -d ' ')"
expect "$([ "$axes_lines" -le 25 ] && echo 1 || echo 0)" "axes 夹具输出行数受控（实测 ${axes_lines} 行 <= 25）"

# v0.9.470：本机连红必须出现在红跑日志里——「第几次红」决定该重跑还是该刷基线。
# 夹具的 cpu/host 必须是本机真值，否则 --streak-line 按 (cpu,host) 双键挑不到记录。
CPU_REAL="$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
HOST_REAL="$(hostname 2>/dev/null || true)"
if [ -n "${CPU_REAL:-}" ] && [ -n "${HOST_REAL:-}" ]; then
  STREAK_HIST="$TMP/streak.tsv"
  {
    printf '%s\trun_id\trun_attempt\n' "$HEADER"
    for spec in "2026-12-12T01:00:00+08:00 r1" "2026-12-12T03:00:00+08:00 r2"; do
      ts="${spec% *}"; rid="${spec#* }"
      printf '%s\t0.9.466\tdecode-ci\t2.000\t3.600\t0.000\t0.000\tci\t4.000\t10.00\t%s\t4\t%s\t\t0.5\tfail\tratio\thost\t%s\t1\n' \
        "$ts" "$CPU_REAL" "$HOST_REAL" "$rid"
    done
  } > "$STREAK_HIST"
  out_streak="$(HISTORY="$STREAK_HIST" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"; rc_streak=$?
  expect "$([ "$rc_streak" = "0" ] && printf '%s' "$out_streak" | grep -q 'streak | 本机历史连红 2 次' && echo 1 || echo 0)" \
    "本机 2 连红：探针报「本次为第 3 次红」"
  expect "$(printf '%s' "$out_streak" | grep -q '本次为第 3 次红' && echo 1 || echo 0)" "连红行给出本次序号（不是只报历史数字）"
  # v0.9.486：CI 当场 gate-stable 已把本 run 的 fail 行写进工作区 history，
  # 此时「当前连红」已含本次，本次序号就是当前连红，不能再 +1。
  out_ci_in="$(GITHUB_RUN_ID=r2 GITHUB_RUN_ATTEMPT=1 HISTORY="$STREAK_HIST" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"
  expect "$(printf '%s' "$out_ci_in" | grep -q 'history 已含本次' && echo 1 || echo 0)" \
    "CI 当场 history 已含本 run：明说「已含本次」"
  expect "$(printf '%s' "$out_ci_in" | grep -q '本次即第 2 次红' && echo 1 || echo 0)" \
    "CI 当场 history 已含本 run：本次即第 2 次红（不再 +1）"
  expect "$(if printf '%s' "$out_ci_in" | grep -q '第 3 次红'; then echo 0; else echo 1; fi)" \
    "CI 当场 history 已含本 run：不出现「第 3 次红」"
  # 同 run_id 但 attempt 不同 = 另一次重跑，history 里还没有本次的 fail 行 → 仍按未含本次 +1。
  out_ci_att="$(GITHUB_RUN_ID=r2 GITHUB_RUN_ATTEMPT=2 HISTORY="$STREAK_HIST" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"
  expect "$(printf '%s' "$out_ci_att" | grep -q 'history 未含本次，本次为第 3 次红' && echo 1 || echo 0)" \
    "run_id 相同但 attempt 不同：按未含本次，仍 +1"
else
  expect 0 "本机 cpu/host 不可读，连红用例无法构造"
  expect 0 "本机 cpu/host 不可读，连红用例无法构造"
  expect 0 "本机 cpu/host 不可读，连红用例无法构造"
  expect 0 "本机 cpu/host 不可读，连红用例无法构造"
  expect 0 "本机 cpu/host 不可读，连红用例无法构造"
  expect 0 "本机 cpu/host 不可读，连红用例无法构造"
fi
expect "$(printf '%s' "$out" | grep -q 'streak | 本机历史无连红记录' && echo 1 || echo 0)" \
  "夹具宿主与本机不符时，连红行只打「无连红记录」而不编数字"

# v0.9.475：本次红的宿主自己必须出现在日志里。0.9.474 真红的 9V45 是 ratio 红
# （cap 没钉住、窗口单档），而探针只打 cap-bound/多档宿主——红的是谁根本没出现。
if [ -n "${CPU_REAL:-}" ] && [ -n "${HOST_REAL:-}" ]; then
  SELF_HIST="$TMP/self.tsv"
  {
    echo "$HEADER"
    hrow 2.00 "$CPU_REAL" 4 "$HOST_REAL" 4.0 "2026-12-12T01:00:00+08:00"
    hrow 2.02 "$CPU_REAL" 4 "$HOST_REAL" 4.0 "2026-12-12T01:01:00+08:00"
    hrow 2.04 "$CPU_REAL" 4 "$HOST_REAL" 4.0 "2026-12-12T01:02:00+08:00"
  } > "$SELF_HIST"
  out_self="$(HISTORY="$SELF_HIST" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"
  expect "$(printf '%s' "$out_self" | grep -q "self | .*host ${HOST_REAL}" && echo 1 || echo 0)" \
    "本机样本存在时打出 self 行（红的是谁）"
  expect "$(printf '%s' "$out_self" | grep -q 'self | .*n 3 .*cap-binds n' && echo 1 || echo 0)" \
    "self 行不要求 CAP-BOUND（ratio 红也能被看见）"
else
  expect 0 "本机 cpu/host 不可读，self 用例无法构造"
  expect 0 "本机 cpu/host 不可读，self 用例无法构造"
fi
expect "$(printf '%s' "$out" | grep -q 'self | 本机 .*没有合规样本' && echo 1 || echo 0)" \
  "本机不在 history 时 self 行明说没有样本，不拿全表顶替"

# 空 history → skip
: > "$TMP/empty.tsv"
out_empty="$(HISTORY="$TMP/empty.tsv" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"; rc_empty=$?
expect "$([ "$rc_empty" = "0" ] && printf '%s' "$out_empty" | grep -q 'skip' && echo 1 || echo 0)" "空 history：skip 且退出码 0"

# 缺 history → skip
out_missing="$(HISTORY="$TMP/none.tsv" CONFIG="$CFG" bash "$SCRIPT" 2>&1)"; rc_missing=$?
expect "$([ "$rc_missing" = "0" ] && printf '%s' "$out_missing" | grep -q 'skip' && echo 1 || echo 0)" "缺 history：skip 且退出码 0"

# 坏 config → warn 且仍 0（探针不许把红跑变成「因探针而红」）
printf '{"window": 0, "cap_ms": -1, "ratio_factor": 1.15}\n' > "$TMP/bad.json"
out_bad="$(HISTORY="$HIST" CONFIG="$TMP/bad.json" bash "$SCRIPT" 2>&1)"; rc_bad=$?
expect "$([ "$rc_bad" = "0" ] && printf '%s' "$out_bad" | grep -q 'warn' && echo 1 || echo 0)" "坏 config：warn 且退出码 0"

# v0.9.504：abs 口径下不再打 ratio 旋钮的 axes 摘要（cap 4.1 / refresh k / combo 在 abs 下无意义），
# 改为「mode + 红宿主」四行，红跑日志直接指向要修的机器。
# 注意：夹具 CFG 只带 window/cap/ratio_factor、没有 schema，perf_thresholds 会判非法 → 口径回落 ratio，
# 所以 abs 夹具必须以仓库真配置为底再改 ci_mode，否则测到的是「配置坏了」而不是「abs 分支」。
CFG_ABS="$TMP/cfg_abs.json"
python3 - "$CFG_ABS" <<'PYJSON'
import json,sys
d=json.load(open("bench/perf/thresholds.json"))
d["ci_mode"]="abs"
json.dump(d,open(sys.argv[1],"w"),ensure_ascii=False)
PYJSON
out_abs="$(HISTORY="$HIST" CONFIG="$CFG_ABS" bash "$SCRIPT" 2>&1)"
expect "$(printf '%s' "$out_abs" | grep -q 'mode | abs |' && echo 1 || echo 0)" "abs 口径打 mode | abs 行"
expect "$(printf '%s' "$out_abs" | grep -q 'axes | cap |' && echo 0 || echo 1)" "abs 口径不再打 ratio 的 axes | cap"
expect "$(printf '%s' "$out_abs" | grep -q 'axes | rescue |' && echo 0 || echo 1)" "abs 口径不再打 ratio 的 axes | rescue"
abs_lines="$(printf '%s\n' "$out_abs" | wc -l | tr -d ' ')"
expect "$([ "$abs_lines" -le 25 ] && echo 1 || echo 0)" "abs 口径输出行数受控（实测 ${abs_lines} 行 <= 25）"
# v0.9.508：abs 分支默认只看最近 24h，被截掉的旧红数必须在 summary 里看得见（不许静默）。
expect "$(printf '%s' "$out_abs" | grep -q 'since .*| dropped rows [0-9]* red [0-9]*' && echo 1 || echo 0)" \
  "abs 分支按 24h 窗口截断且在 summary 打出 dropped 计数"
# v0.9.509：窗口内 0 红直接给结论，不额外加行（预算仍 25）。
expect "$(printf '%s' "$out_abs" | grep -q 'red 0（窗口内无红' && echo 1 || echo 0)" \
  "abs 分支 red 0 时 summary 直接写「窗口内无红」"

# v0.9.522：abs 分支宿主上限 3 → 5。压 k 切片后真实红跑只 21 行，预算还有余量；
# 整批换 runner 时「5 台全红」与「3 台全红」的结论完全不同，多看到两台很关键。
# 夹具：5 台合成宿主，各 8 条可用户样本（进宿主分组）+ 1 条 24h 内红行（进 abs 摘要）。
HIST5="$TMP/hist5.tsv"
python3 - "$HIST5" <<'PYFIVE'
import datetime, sys
hdr = open("bench/perf-history.tsv", encoding="utf-8").readline().rstrip("\n")
now = datetime.datetime.now(datetime.timezone.utc)
lines = [hdr]
for h in range(5):
    for i in range(8):
        p95, thr = 3.48 + 0.01 * i, 4.0
        ts = (now - datetime.timedelta(minutes=60 - i * 2)).isoformat(timespec="seconds")
        lines.append("\t".join([ts, "0.9.522", "decode-ci", "2.000", f"{p95:.3f}", "0.000", "0.000",
                               "ci", "4.000", f"{(thr - p95) / thr * 100:.2f}", f"FIX5-CPU-{h}", "4",
                               "host-band", "", "0.5", "ok", "abs", "host", f"95000{h}", "1"]))
    p95, thr = 4.2, 4.0
    ts = (now - datetime.timedelta(minutes=3 + h)).isoformat(timespec="seconds")
    lines.append("\t".join([ts, "0.9.522", "decode-ci", "2.000", f"{p95:.3f}", "0.000", "0.000",
                           "ci", "4.000", f"{(thr - p95) / thr * 100:.2f}", f"FIX5-CPU-{h}", "4",
                           "host-band", "", "0.5", "fail", "abs", "host", f"95000{h}", "1"]))
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(lines) + "\n")
PYFIVE
out_abs5="$(HISTORY="$HIST5" CONFIG="$CFG_ABS" bash "$SCRIPT" 2>&1)"
host5="$(printf '%s\n' "$out_abs5" | grep -c '| host | FIX5-CPU-' || true)"
abs5_lines="$(printf '%s\n' "$out_abs5" | wc -l | tr -d ' ')"
expect "$([ "${host5:-0}" = "5" ] && echo 1 || echo 0)" "abs 摘要打满 5 台红宿主（实测 ${host5:-0} 台）"
expect "$([ "$abs5_lines" -le 25 ] && echo 1 || echo 0)" "5 宿主场景压 k 切片后仍 <= 25 行（实测 ${abs5_lines} 行）"

if [ "$checks" != "$EXPECTED_CHECKS" ]; then
  echo "FAIL check 数量 $checks != 预期 $EXPECTED_CHECKS"
  exit 1
fi
if [ "$fails" != "0" ]; then
  echo "CI RED PROBE TEST FAIL $fails/$checks"
  exit 1
fi
echo "CI RED PROBE TEST $checks/$checks OK"
