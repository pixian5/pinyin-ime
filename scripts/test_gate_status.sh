#!/bin/bash
# test_gate_status.sh — gate-status.sh 自测（v0.9.363）
#
# 只锁「输出契约」，不锁具体数字：宿主机型、history 行数每轮都在变，
# 断言数字就会变成第二个易碎门禁。这里检查：语法、用法、必需行存在、
# 缺 history/非法参数报错、--strict 下 CLI 不匹配 exit 3。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

PASS=0
FAIL=0
SKIP=0

# 断言条数必须恒定（v0.9.461）。此前第 4 段的 READY 提示断言没有 else 分支：
# 本机有 CLI 时 PASS+1，CI 里没有 CLI 包装就整条静默消失——日志仍打 OK，
# 「本地 53/53、CI 52/52」差了整整一条没人发现。SKIP 让跳过显式化，总数恒定。
EXPECTED_CHECKS=62

ok() { echo "  ✅ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ❌ $1 ${2:+($2)}"; FAIL=$((FAIL + 1)); }
skip() { echo "  ⏭  $1"; SKIP=$((SKIP + 1)); }

echo "=== 1. 语法 ==="
if bash -n scripts/gate-status.sh 2>/dev/null; then ok "bash -n"; else bad "bash -n"; fi

echo "=== 2. --help ==="
OUT="$(bash scripts/gate-status.sh --help 2>&1)"
RC=$?
if [ "$RC" = "0" ] && grep -q "用法: bash scripts/gate-status.sh" <<< "$OUT"; then
    ok "--help exit 0 且含用法"
else
    bad "--help" "rc=$RC"
fi

echo "=== 3. 正常输出契约 ==="
OUT="$(bash scripts/gate-status.sh 2>&1)"
RC=$?
if [ "$RC" = "0" ]; then ok "exit 0"; else bad "exit 0" "rc=$RC"; fi
for key in "GATE STATUS |" "GATE STATUS HOST |" "GATE STATUS CLI |" "GATE STATUS HISTORY |" "GATE STATUS REPEAT |" \
           "GATE STATUS THR |" "GATE STATUS BASE |" "GATE STATUS SPREAD |" "GATE STATUS BUDGET |" \
           "GATE STATUS RUNS |" ; do
    if grep -qF "$key" <<< "$OUT"; then ok "含 $key"; else bad "含 $key"; fi
done
# 结论行二选一：有 CLI 才 READY，无 CLI 必须 NOT-READY（CI 里没有 CLI，不能要求 READY）。
if grep -qE "^GATE STATUS (READY|NOT-READY) \\|" <<< "$OUT"; then
    ok "含结论行"
else
    bad "含结论行"
fi
# 分散度行：字段齐全且 n 与 BASE 的 baseline-n 一致（两行同源，不许各算一套）。
# v0.9.373 起行尾追加新鲜度 since/until/age，age 用 N.Nd 表示，缺样本时三段都是 `-`。
if grep -qE "^GATE STATUS SPREAD \| level (host|cpu-group|global-skip|none) \| n [0-9]+ \| min [0-9.]+ \| p25 [0-9.]+ \| med [0-9.]+ \| p75 [0-9.]+ \| max [0-9.]+ \| range [0-9.]+% \| since ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}|-) \| until ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}|-) \| age ([0-9]+\.[0-9]+d|-)$" <<< "$OUT"; then
    ok "SPREAD 行格式（含新鲜度）"
else
    bad "SPREAD 行格式（含新鲜度）"
fi
# since/until 必须同源且有序：since <= until（ISO8601 可直接按字符串比）。
SP_SINCE="$(sed -n 's/^GATE STATUS SPREAD .*| since \([^ ]*\) | until.*/\1/p' <<< "$OUT")"
SP_UNTIL="$(sed -n 's/^GATE STATUS SPREAD .*| until \([^ ]*\) | age.*/\1/p' <<< "$OUT")"
if [ -n "$SP_SINCE" ] && [ "$SP_SINCE" != "-" ] && [ ! "$SP_SINCE" \> "$SP_UNTIL" ]; then
    ok "SPREAD since <= until ($SP_SINCE..$SP_UNTIL)"
else
    bad "SPREAD since <= until" "since=$SP_SINCE until=$SP_UNTIL"
fi
BASE_N="$(awk -F'baseline-n ' '/^GATE STATUS BASE \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
SP_N="$(awk -F'n ' '/^GATE STATUS SPREAD \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
if [ -n "$BASE_N" ] && [ "$BASE_N" = "$SP_N" ]; then
    ok "SPREAD n = BASE baseline-n ($BASE_N)"
else
    bad "SPREAD n = BASE baseline-n" "base=$BASE_N spread=$SP_N"
fi

# HISTORY 行：v0.9.371 起带 fail（原始失败行数）与 gate-drop（因 gate 列被剔的可用样本数）。
# 失败行落盘后 kept 会落后于 rows，这两个计数是唯一让人一眼看出「是失败还是机型不匹配」的字段。
# v0.9.374：行尾再追加 ratio N（kept 里 ratio 判定过的行数，ratio 门禁的证据量）。
if grep -qE "^GATE STATUS HISTORY \| file .+ \| lines [0-9]+ \| rows [0-9]+ \| kept [0-9-]+ \| fail [0-9]+ \| gate-drop [0-9]+ \| this-host [0-9]+ \| cpu-group [0-9]+ \| hosts [0-9]+ \| ratio ([0-9]+|-) \| data host ([0-9]+|-) chroot ([0-9]+|-) unknown ([0-9]+|-)$" <<< "$OUT"; then
    ok "HISTORY 行含 fail/gate-drop/ratio/data"
else
    bad "HISTORY 行含 fail/gate-drop/ratio/data"
fi
# fail 不能超过 rows，gate-drop 不能超过 fail（gate 列先判、一条 fail 行最多被计一次）。
H_FAIL="$(awk -F'fail ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
H_DROP="$(awk -F'gate-drop ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
H_DATA="$(awk -F'rows ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
if [ -n "$H_FAIL" ] && [ -n "$H_DROP" ] && [ -n "$H_DATA" ] \
   && [ "$H_FAIL" -le "$H_DATA" ] && [ "$H_DROP" -le "$H_FAIL" ]; then
    ok "fail<=rows 且 gate-drop<=fail ($H_FAIL/$H_DROP/$H_DATA)"
else
    bad "fail/gate-drop 自洽" "fail=$H_FAIL drop=$H_DROP rows=$H_DATA"
fi


# 趋势行：v0.9.381 起带末行年龄与 stale 判定（0.9.380 表停写 20 多个 run 却全绿）。
# 只锁格式与自洽，不锁具体年龄：表每轮都在长，锁数字等于造第二个易碎门禁。
if grep -qE "^GATE STATUS TREND \| local rows ([0-9]+|-) \| ver [0-9.-]+ \| judge (ratio|relative|abs|unknown|-) \| age ([0-9]+\.[0-9]+h|-) \| ci rows ([0-9]+|-) \| ver [0-9.-]+ \| judge (ratio|relative|abs|unknown|-) \| age ([0-9]+\.[0-9]+h|-) \| warn-after [0-9]+h \| state (ok|stale:local|stale:ci|stale:local,ci|unknown)$" <<< "$OUT"; then
    ok "TREND 行格式（含年龄与 stale）"
else
    bad "TREND 行格式（含年龄与 stale）"
fi
# state=unknown 只允许出现在空表时（有行却算不出年龄说明解析坏了）。
TR_STATE="$(sed -n 's/^GATE STATUS TREND .*| state \(.*\)$/\1/p' <<< "$OUT")"
TR_LOCAL_ROWS="$(sed -n 's/^GATE STATUS TREND | local rows \([^ ]*\) .*/\1/p' <<< "$OUT")"
if [ "$TR_STATE" != "unknown" ] || [ "$TR_LOCAL_ROWS" = "0" ] || [ "$TR_LOCAL_ROWS" = "-" ]; then
    ok "TREND state 与行数自洽 ($TR_STATE / local rows $TR_LOCAL_ROWS)"
else
    bad "TREND state 与行数自洽" "state=$TR_STATE local=$TR_LOCAL_ROWS"
fi

# repeat sidecar 行（v0.9.426）：sidecar 自动落盘后，开工快照必须直接给出文件/行数/
# ok/fail 与被 history 回滚隐藏的 shadow，而不是让人再去 ls 目录。
if grep -qE "^GATE STATUS REPEAT \| dir .+ \| files [0-9]+ \| bad [0-9]+ \| rows [0-9]+ \| ok [0-9]+ \| fail [0-9]+ \| shadow ([0-9]+|-) \| latest (run [0-9]+ a[0-9]+|-) \| state (ok|empty|bad|partial)$" <<< "$OUT"; then
    ok "REPEAT 行格式"
else
    bad "REPEAT 行格式" "$(grep '^GATE STATUS REPEAT' <<< "$OUT")"
fi
R_LINE="$(grep '^GATE STATUS REPEAT' <<< "$OUT")"
R_ROWS="$(sed -n 's/^GATE STATUS REPEAT .*| rows \([0-9]*\) |.*/\1/p' <<< "$R_LINE")"
R_OK="$(sed -n 's/^GATE STATUS REPEAT .*| ok \([0-9]*\) |.*/\1/p' <<< "$R_LINE")"
R_FAIL="$(sed -n 's/^GATE STATUS REPEAT .*| fail \([0-9]*\) |.*/\1/p' <<< "$R_LINE")"
if [ "${R_OK:-0}" -le "${R_ROWS:-0}" ] && [ "${R_FAIL:-0}" -le "${R_ROWS:-0}" ]; then
    ok "REPEAT ok/fail <= rows ($R_OK/$R_FAIL/$R_ROWS)"
else
    bad "REPEAT ok/fail 自洽" "ok=$R_OK fail=$R_FAIL rows=$R_ROWS"
fi

# 合成 sidecar：4 行（2 ok 2 fail），history 同 run/attempt 仅 2 条 fail，
# 必须得到 shadow 2；history 没回捡该 run 时状态为 partial（不能把缺 history 当 0）。
TMPR="$(mktemp -d)"
cp bench/perf-history.tsv "$TMPR/h.tsv"
mkdir -p "$TMPR/repeat"
python3 -S - "$TMPR/h.tsv" "$TMPR/repeat/perf-repeat-99999999-a1.tsv" <<'PYREP'
import sys
from pathlib import Path

hist_path, sidecar_path = Path(sys.argv[1]), Path(sys.argv[2])
lines = [ln.rstrip("\n") for ln in hist_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
header = lines[0].split("\t")
cols = {name: i for i, name in enumerate(header)}
assert all(k in cols for k in ("run_id", "run_attempt", "gate"))
# 取两条已有样本，只改 run/attempt/gate，保持 20 列。
# v0.9.441：两条样本可能跨版本（历史表持续增长），先把 version 统一成第一条，
# 避免合成 sidecar 自己触发「文件内 version 不一致」，掩盖 shadow 用例。
base = [line.split("\t") for line in lines[-2:]]
version = base[0][cols["version"]]
rows = []
for parts in base:
    parts[cols["version"]] = version
    parts[cols["run_id"]] = "99999999"
    parts[cols["run_attempt"]] = "1"
    parts[cols["gate"]] = "fail"
    rows.append(parts)
hist_path.write_text("\n".join([lines[0]] + [ln for ln in lines[1:]] + ["\t".join(r) for r in rows]) + "\n", encoding="utf-8")
body = []
for i in range(4):
    parts = rows[i % 2].copy()
    parts[cols["gate"]] = "ok" if i in (0, 1) else "fail"
    body.append("\t".join(parts))
sidecar_path.write_text("\n".join([lines[0]] + body) + "\n", encoding="utf-8")
PYREP
RP_OUT="$(HISTORY="$TMPR/h.tsv" PINYIN_IME_REPEAT_DIR="$TMPR/repeat" bash scripts/gate-status.sh 2>&1)"
RP_SHADOW="$(sed -n 's/^GATE STATUS REPEAT .*| shadow \([^ ]*\) |.*/\1/p' <<< "$RP_OUT")"
RP_STATE="$(sed -n 's/^GATE STATUS REPEAT .*| state \(.*\)$/\1/p' <<< "$RP_OUT")"
if [ "$RP_SHADOW" = "2" ] && [ "$RP_STATE" = "ok" ]; then
    ok "合成 sidecar shadow=2 state=ok"
else
    bad "合成 sidecar" "$(grep '^GATE STATUS REPEAT' <<< "$RP_OUT")"
fi
# v0.9.434：sidecar 内部合法但漏了 history 的时间戳，必须判 bad（取证缺块）。
python3 -S - "$TMPR/repeat/perf-repeat-99999999-a1.tsv" <<'PYMISS'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = [ln.rstrip("\n") for ln in p.read_text(encoding="utf-8").splitlines() if ln.strip()]
header = lines[0].split("\t")
idx = {name: i for i, name in enumerate(header)}
out = [lines[0]]
for n, line in enumerate(lines[1:]):
    parts = line.split("\t")
    if n in (0, 2):
        parts[idx["timestamp"]] = "2000-01-01T00:00:00+00:00"
    out.append("\t".join(parts))
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PYMISS
RM_OUT="$(HISTORY="$TMPR/h.tsv" PINYIN_IME_REPEAT_DIR="$TMPR/repeat" bash scripts/gate-status.sh 2>&1)"
RM_BAD="$(sed -n 's/^GATE STATUS REPEAT .*| bad \([0-9]*\) |.*/\1/p' <<< "$RM_OUT")"
RM_STATE="$(sed -n 's/^GATE STATUS REPEAT .*| state \(.*\)$/\1/p' <<< "$RM_OUT")"
if [ "$RM_BAD" = "1" ] && [ "$RM_STATE" = "bad" ]; then
    ok "漏 history 时间戳 sidecar bad=1 state=bad"
else
    bad "漏 history 时间戳 sidecar" "$(grep '^GATE STATUS REPEAT' <<< "$RM_OUT")"
fi

# 文件名 a1、行内 attempt=2：错标 sidecar 必须判 bad，不能把 shadow 算到别的 attempt。
python3 -S - "$TMPR/repeat/perf-repeat-99999999-a1.tsv" <<'PYBAD'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = [ln.rstrip("\n") for ln in p.read_text(encoding="utf-8").splitlines() if ln.strip()]
header = lines[0].split("\t")
idx = {name: i for i, name in enumerate(header)}
out = [lines[0]]
for line in lines[1:]:
    parts = line.split("\t")
    parts[idx["run_attempt"]] = "2"
    out.append("\t".join(parts))
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PYBAD
RB_OUT="$(HISTORY="$TMPR/h.tsv" PINYIN_IME_REPEAT_DIR="$TMPR/repeat" bash scripts/gate-status.sh 2>&1)"
RB_BAD="$(sed -n 's/^GATE STATUS REPEAT .*| bad \([0-9]*\) |.*/\1/p' <<< "$RB_OUT")"
RB_STATE="$(sed -n 's/^GATE STATUS REPEAT .*| state \(.*\)$/\1/p' <<< "$RB_OUT")"
if [ "$RB_BAD" = "1" ] && [ "$RB_STATE" = "bad" ]; then
    ok "错标 sidecar bad=1 state=bad"
else
    bad "错标 sidecar" "$(grep '^GATE STATUS REPEAT' <<< "$RB_OUT")"
fi
# v0.9.432：旧快照只查 4 列，坏 timestamp 仍会被算成合法文件；同源校验后必须判 bad。
python3 -S - "$TMPR/repeat/perf-repeat-99999999-a1.tsv" <<'PYVER'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = [ln.rstrip("\n") for ln in p.read_text(encoding="utf-8").splitlines() if ln.strip()]
header = lines[0].split("\t")
idx = {name: i for i, name in enumerate(header)}
out = [lines[0]]
for n, line in enumerate(lines[1:]):
    parts = line.split("\t")
    parts[idx["run_attempt"]] = "1"
    if n == 0:
        parts[idx["timestamp"]] = "not-a-time"
    out.append("\t".join(parts))
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PYVER
RV_OUT="$(HISTORY="$TMPR/h.tsv" PINYIN_IME_REPEAT_DIR="$TMPR/repeat" bash scripts/gate-status.sh 2>&1)"
RV_BAD="$(sed -n 's/^GATE STATUS REPEAT .*| bad \([0-9]*\) |.*/\1/p' <<< "$RV_OUT")"
RV_STATE="$(sed -n 's/^GATE STATUS REPEAT .*| state \(.*\)$/\1/p' <<< "$RV_OUT")"
if [ "$RV_BAD" = "1" ] && [ "$RV_STATE" = "bad" ]; then
    ok "坏 timestamp sidecar bad=1 state=bad"
else
    bad "坏 timestamp sidecar" "$(grep '^GATE STATUS REPEAT' <<< "$RV_OUT")"
fi
rm -rf "$TMPR"

# run 审计行（v0.9.419）：开工快照固定打 CI run 的 attempt/run 双口径。
# 不锁具体数字，只要求字段齐全、last/last-red 非空；audit 失败时允许明确写 unavailable。
if grep -qE "^GATE STATUS RUNS \| env ci \| data host \| attempts [0-9]+ \| attempt-red [0-9]+ \| runs [0-9]+ \| run-red [0-9]+ \| superseded [0-9]+ \| last .* ver [0-9.]+ age ([0-9.]+h|-) \| last-red .* ver [0-9.]+ age ([0-9.]+h|-)$" <<< "$OUT"; then
    ok "RUNS 行格式（attempt/run 双口径 + last 版本/年龄）"
else
    bad "RUNS 行格式" "$(grep '^GATE STATUS RUNS' <<< "$OUT")"
fi

# 漂移行（v0.9.385）：`--drift` 有了，但没人会在开工时手动敲——快照必须自己打印。
# 只锁格式与 state↔证据的自洽：up 必须带 delta/last，unknown 必须带 reason，
# 否则「不知道」和「没变慢」又会被同一行糊过去。
if grep -qE "^GATE STATUS DRIFT \| local n ([0-9]+|-) data (host|chroot|-) state (flat|up|down|unknown)( delta [-+][0-9.]+% last [0-9.]+| reason (empty|no-rows|no-judge|few|-)) \| ci n ([0-9]+|-) data (host|chroot|-) state (flat|up|down|unknown)( delta [-+][0-9.]+% last [0-9.]+| reason (empty|no-rows|no-judge|few|-)) \| tol [0-9.]+% \| window [0-9]+$" <<< "$OUT"; then
    ok "DRIFT 行格式"
else
    bad "DRIFT 行格式" "$(grep '^GATE STATUS DRIFT' <<< "$OUT")"
fi
DR_LOCAL_SEG="$(awk -F'|' '/^GATE STATUS DRIFT \|/{gsub(/^ +| +$/, "", $2); print $2}' <<< "$OUT")"
if [ -n "$DR_LOCAL_SEG" ] && { { grep -qE " state (flat|up|down) " <<< " $DR_LOCAL_SEG " && grep -q " delta " <<< " $DR_LOCAL_SEG "; } \
     || { grep -q " state unknown " <<< " $DR_LOCAL_SEG " && grep -q " reason " <<< " $DR_LOCAL_SEG "; }; }; then
    ok "DRIFT state 与证据自洽 ($DR_LOCAL_SEG)"
else
    bad "DRIFT state 与证据自洽" "$DR_LOCAL_SEG"
fi

# 自伤行：over 必落在 [0, n] 内，worst-margin 带正负号，state 只允许四值。
# 不锁具体数字：history 每轮都在长，锁数字等于造第二个易碎门禁。
if grep -qE "^GATE STATUS RISK \| level (host|cpu-group|global-skip|none) \| n [0-9]+ \| thr [0-9.]+ \| over-thr [0-9]+/[0-9]+ [0-9.]+% \| max [0-9.]+ \| worst-margin [-+][0-9.]+% \| state (ok|warn|high|none)$" <<< "$OUT"; then
    ok "RISK 行格式"
else
    bad "RISK 行格式"
fi
RK_N="$(awk -F'n ' '/^GATE STATUS RISK \|/{split($2,a," "); print a[1]}' <<< "$OUT")"
RK_OVER="$(awk -F'over-thr ' '/^GATE STATUS RISK \|/{split($2,a,"/"); print a[1]}' <<< "$OUT")"
if [ -n "$RK_N" ] && [ "$RK_N" = "$SP_N" ] && [ -n "$RK_OVER" ] && [ "$RK_OVER" -le "$RK_N" ]; then
    ok "RISK n = SPREAD n 且 over <= n ($RK_OVER/$RK_N)"
else
    bad "RISK n/over 自洽" "risk_n=$RK_N spread_n=$SP_N over=$RK_OVER"
fi

# CLI 缺失时必须是 NOT-READY，不能假装 READY。
if grep -qF "GATE STATUS CLI |" <<< "$OUT" && ! grep -qF "GATE STATUS CLI | path  | version" <<< "$OUT"; then
    ok "CLI 行有 path/version"
else
    bad "CLI 行有 path/version"
fi

echo "=== 3b. 合成 fail 行必须被计数 ==="
TMPD="$(mktemp -d)"
cp bench/perf-history.tsv "$TMPD/h.tsv"
# 真 history 里可能已经有真实 fail 行（0.9.376 起本机快测就落过一条），
# 所以先量基线计数，再断言「加一条 fail → 两个计数各 +1」，不写死 1。
B_OUT="$(HISTORY="$TMPD/h.tsv" bash scripts/gate-status.sh 2>&1)"
B_FAIL="$(awk -F'fail ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$B_OUT")"
B_DROP="$(awk -F'gate-drop ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$B_OUT")"
printf '2026-12-10T13:40:00+08:00\t0.9.371\tdecode-gate\t3.100\t3.400\t3.500\t0.000\tlocal\t2.000\t-41.20\tAMD EPYC 9Y24 96-Core Processor\t2\tvefaas-testfail-xyz\tsomehost|-|-\t-\tfail\tunknown\tunknown\t-\t-\n' >> "$TMPD/h.tsv"
S_OUT="$(HISTORY="$TMPD/h.tsv" bash scripts/gate-status.sh 2>&1)"
S_FAIL="$(awk -F'fail ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$S_OUT")"
S_DROP="$(awk -F'gate-drop ' '/^GATE STATUS HISTORY \|/{split($2,a," "); print a[1]}' <<< "$S_OUT")"
if [ "${S_FAIL:-0}" = "$(( ${B_FAIL:-0} + 1 ))" ] && [ "${S_DROP:-0}" = "$(( ${B_DROP:-0} + 1 ))" ]; then
    ok "合成 1 条 fail 行 → fail $B_FAIL→$S_FAIL / gate-drop $B_DROP→$S_DROP"
else
    bad "合成 fail 行计数" "fail=$B_FAIL→$S_FAIL drop=$B_DROP→$S_DROP"
fi
rm -rf "$TMPD"

# v0.9.377：batch 绝对预算（p50 3.0 / p95 5.0）是隐形硬门槛——它不进 ratio，
# 却能在 p95 还没超 thr 时把整次采样判红（真例：p95 3.961 < thr 4.000 仍 fail）。
# 快照必须把余量印出来，否则每次红都要翻两次日志才知道是比例还是预算。
if grep -qE "^GATE STATUS BUDGET \| src (host|group|none) \| n [0-9]+ \| p50 [0-9.]+/[0-9.]+ \([+-][0-9.]+%\) \| p95 [0-9.]+/[0-9.]+ \([+-][0-9.]+%\) \| state (ok|warn|near|over|none)$" <<< "$OUT"; then
    ok "BUDGET 行格式"
else
    bad "BUDGET 行格式" "$(grep '^GATE STATUS BUDGET' <<< "$OUT")"
fi
# BUDGET 的 p50 预算必须与配置同源，不许在 shell 里另写一个 3.0。
BUDGET_P50="$(sed -n 's/^GATE STATUS BUDGET .*| p50 [0-9.]*\/\([0-9.]*\) .*/\1/p' <<< "$OUT")"
if [ "$BUDGET_P50" = "3.000" ]; then
    ok "BUDGET p50 预算取自配置 ($BUDGET_P50)"
else
    bad "BUDGET p50 预算与配置不一致" "got=$BUDGET_P50"
fi

# v0.9.385：造一张「明确在变慢」的本机趋势表，DRIFT 行必须报 up 且给出 delta；
# 同时验证 PINYIN_IME_TREND_LOCAL 覆盖生效（否则自测只能读真表，没法造可控输入）。
TMPT="$(mktemp -d)"
python3 -S - "$TMPT/local.tsv" <<'PYTSV'
import sys
from pathlib import Path

cols = ["version", "timestamp", "env", "host_cpu", "cores", "host_name", "load1",
        "thr_ms", "p50_ms", "p95_min_ms", "p95_median_ms", "p95_max_ms", "cv_pct",
        "margin_pct", "runs", "source", "over_thr", "judge"]
rows = [("2026-12-11T10:00:00+08:00", 3.150, "10.0"),
        ("2026-12-11T11:00:00+08:00", 3.185, "9.0"),
        ("2026-12-11T12:00:00+08:00", 3.700, "-5.7")]
lines = ["\t".join(cols)]
for ts, p95, margin in rows:
    lines.append("\t".join(["0.9.999", ts, "local", "Test CPU", "2", "test-host", "0.10",
                            "3.500", "2.500", f"{p95 - 0.1:.3f}", f"{p95:.3f}",
                            f"{p95 + 0.1:.3f}", "2.0", margin, "10", "run drift-up",
                            "0", "ratio"]))
Path(sys.argv[1]).write_text("\n".join(lines) + "\n", encoding="utf-8")
PYTSV
D_OUT="$(PINYIN_IME_TREND_LOCAL="$TMPT/local.tsv" bash scripts/gate-status.sh 2>&1)"
if grep -qE "^GATE STATUS DRIFT \| local n 3 data host state up delta \+[0-9.]+% last [0-9.]+ \|" <<< "$D_OUT"; then
    ok "合成趋势表 → local state up"
else
    bad "合成趋势表应报 up" "$(grep '^GATE STATUS DRIFT' <<< "$D_OUT")"
fi
# 只有本机真能 READY 时才查提示（CI 里没有 CLI 包装，本来就不该 READY）。
if grep -qE "^GATE STATUS READY \|" <<< "$D_OUT"; then
    if grep -q "drift local up" <<< "$D_OUT"; then
        ok "READY 行带 drift local up 提示"
    else
        bad "READY 应提示 drift local up" "$(grep '^GATE STATUS READY' <<< "$D_OUT")"
    fi
else
    # CI 里没有 CLI 包装，本来就 NOT-READY，不是缺陷；但必须计入总数，不能静默消失。
    skip "READY 行带 drift local up 提示（本机非 READY，无 CLI）"
fi
rm -rf "$TMPT"

echo "=== 4. 缺 history 必须 exit 2 ==="
OUT="$(HISTORY=/tmp/definitely-missing-history.tsv bash scripts/gate-status.sh 2>&1)"
RC=$?
if [ "$RC" = "2" ] && grep -q "GATE STATUS FAIL: history 不存在" <<< "$OUT"; then
    ok "缺 history exit 2"
else
    bad "缺 history exit 2" "rc=$RC"
fi

echo "=== 5. 非法 --env 必须 exit 2 ==="
OUT="$(bash scripts/gate-status.sh --env bogus 2>&1)"
RC=$?
if [ "$RC" = "2" ] && grep -q "env 只能是 local 或 ci" <<< "$OUT"; then
    ok "非法 env exit 2"
else
    bad "非法 env exit 2" "rc=$RC"
fi

echo "=== 6. --strict 下 CLI 不匹配 exit 3 ==="
OUT="$(PINYIN_IME_CLI=/bin/true bash scripts/gate-status.sh --strict 2>&1)"
RC=$?
if [ "$RC" = "3" ] && grep -q "GATE STATUS NOT-READY" <<< "$OUT"; then
    ok "CLI unknown → exit 3"
else
    bad "CLI unknown → exit 3" "rc=$RC"
fi

echo "=== 7. ci_mode=abs 时快照要预演 CI 真口径 ==="
# v0.9.375：CI 口径改成配置驱动（ci_mode）。快照必须能回答「CI 那边真会用 abs 吗」，
# 否则切口径仍然只能靠跑一次 CI 才知道。
TMPC="$(mktemp -d)"
python3 -S - "$TMPC/thresholds.json" <<'PYJSON'
import json
import sys
from pathlib import Path

data = json.loads(Path("bench/perf/thresholds.json").read_text(encoding="utf-8"))
data["ci_mode"] = "abs"
Path(sys.argv[1]).write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
PYJSON
C_OUT="$(PINYIN_IME_THRESHOLD_CONFIG="$TMPC/thresholds.json" bash scripts/gate-status.sh --env ci 2>&1)"
if grep -qE "^GATE STATUS THR \| mode abs \|.*\| ci-mode abs$" <<< "$C_OUT"; then
    ok "CI 口径 mode abs / ci-mode abs"
else
    bad "CI 口径预演" "$(grep '^GATE STATUS THR' <<< "$C_OUT")"
fi
if grep -qE "^GATE STATUS BASE \| env ci \| mode abs \|" <<< "$C_OUT"; then
    ok "BASE 行按 abs 判定"
else
    bad "BASE 行 mode abs" "$(grep '^GATE STATUS BASE' <<< "$C_OUT")"
fi
# v0.9.506：红分布（自伤嫌疑占比）必须进快照——以前只能手动敲 --mix，开工时没人记得。
if grep -qE "^GATE STATUS REDMIX \| env ci \| policy abs thr 4 \| 红 [0-9]+ 次" <<< "$C_OUT"; then
    ok "CI 快照带红分布（REDMIX，policy abs）"
else
    bad "CI 快照 REDMIX 行" "$(grep '^GATE STATUS REDMIX' <<< "$C_OUT")"
fi
# v0.9.514：最近一次红的结论要进快照——行里必须带宿主分位与 verdict，否则又得先查 run_id 再敲报表。
if grep -qE "^GATE STATUS RED RUN \| .+ \| p95 [0-9.]+ worst \| thr [0-9.]+ \| host pctl [0-9]+ \(n [0-9]+\) \| (noise|boundary|regression|green) \| age ([0-9.]+h|unknown) \| stale (y|n|unknown) \| rows [0-9]+ \| verdict (noise|boundary|regression)( \\| superseded [0-9]+ \\([^)]+\\))?( \\| superseded_n [0-9]+)?$" <<< "$C_OUT"; then
    ok "CI 快照带最近一次红的结论（RED RUN，含分位与 verdict）"
else
    bad "CI 快照 RED RUN 行" "$(grep '^GATE STATUS RED RUN' <<< "$C_OUT")"
fi
if [ "$(grep -c '^GATE STATUS RED RUN' <<< "$C_OUT")" = "1" ]; then
    ok "RED RUN 只打一行（不刷屏）"
else
    bad "RED RUN 行数" "$(grep -c '^GATE STATUS RED RUN' <<< "$C_OUT")"
fi
OFF_OUT="$(PINYIN_IME_RED_RUN=0 PINYIN_IME_THRESHOLD_CONFIG="$TMPC/thresholds.json" bash scripts/gate-status.sh --env ci 2>&1)"
# v0.9.533：坏行要写出「这意味着什么」——坏行不进判定，等于可能漏掉一次红。
SHAPE_BAD="$TMPC/bad.tsv"
printf 'timestamp\tversion\tmode\tp50_ms\tp95_ms\n2026-12-21T09:00:00+00:00\t0.9.533\tdecode-ci\t2.000\t4.400\n2026-12-21T09:10:00+00:00\t0.9.533\tdecode-ci\t2.000\n' > "$SHAPE_BAD"
BAD_OUT="$(HISTORY="$SHAPE_BAD" PINYIN_IME_THRESHOLD_CONFIG="$TMPC/thresholds.json" bash scripts/gate-status.sh --env ci 2>&1)"
if grep -qE '^GATE STATUS SHAPE WARN \| bad 2 行不计入红统计与判定' <<< "$BAD_OUT"; then
    ok "坏行补一句影响面（bad 2 会漏红）"
else
    bad "坏行影响面提示" "$(grep 'SHAPE' <<< "$BAD_OUT")"
fi
if grep -q 'SHAPE WARN' <<< "$C_OUT"; then
    bad "真表无坏行时不打 WARN" "$(grep 'SHAPE WARN' <<< "$C_OUT")"
else
    ok "真表无坏行时不打 WARN（不加噪音）"
fi

if [ "$(grep -c '^GATE STATUS RED RUN' <<< "$OFF_OUT")" = "0" ]; then
    ok "PINYIN_IME_RED_RUN=0 可关掉 RED RUN 行"
else
    bad "RED RUN 关不掉" "$(grep '^GATE STATUS RED RUN' <<< "$OFF_OUT")"
fi

echo "=== 7b. v0.9.530：RED RUN / REDMIX 必须跟着 \$HISTORY 走 ==="
# 此前 RED RUN 与 REDMIX 调子脚本时忘了传 --history：用 HISTORY=夹具 跑快照，
# 其它行统计夹具、这两行却报全量表 —— 同一份快照自相矛盾，最容易把夹具里的假结论当真。
HIST_FIXTURE="$TMPC/h.tsv"
printf 'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id\trun_attempt\n2026-12-21T09:00:00+00:00\t0.9.530\tdecode-ci\t2.000\t4.400\t0.000\t0.000\tci\t4.000\t-10.00\tCPU-B\t4\th\t\t0.5\tfail\tabs\thost\t5090\t1\n2026-12-21T09:30:00+00:00\t0.9.530\tdecode-ci\t2.000\t3.100\t0.000\t0.000\tci\t4.000\t22.50\tCPU-B\t4\th\t\t0.5\tok\tabs\thost\t5090\t2\n' > "$HIST_FIXTURE"
FIX_OUT="$(HISTORY="$HIST_FIXTURE" PINYIN_IME_THRESHOLD_CONFIG="$TMPC/thresholds.json" bash scripts/gate-status.sh --env ci 2>&1)"
if grep -qE '^GATE STATUS RED RUN \| none \| 窗口内无红 \| superseded_n 1$' <<< "$FIX_OUT"; then
    ok "夹具里红全被覆盖 → RED RUN 明说「窗口内无红」"
else
    bad "夹具 RED RUN none 形态" "$(grep '^GATE STATUS RED RUN' <<< "$FIX_OUT")"
fi
if grep -q '49736222036' <<< "$FIX_OUT"; then
    bad "RED RUN 跟随 HISTORY" "仍报默认表里的 49736222036，说明 --history 没传下去"
else
    ok "RED RUN 跟随 HISTORY（不再报默认表的红）"
fi
if grep -q '红 27 次' <<< "$FIX_OUT"; then
    bad "REDMIX 跟随 HISTORY" "仍报默认表的「红 27 次」，说明 --history 没传下去"
else
    ok "REDMIX 跟随 HISTORY（不再报默认表的 27 次）"
fi
if grep -q 'attempts 156' <<< "$FIX_OUT"; then
    bad "RUNS 跟随 HISTORY" "仍报默认表的「attempts 156」，说明 --history 没传下去"
else
    ok "RUNS 跟随 HISTORY（不再报默认表的 attempts 156）"
fi
# v0.9.533：RUNS 行改读 --status --json 后，文本必须逐字复刻（字段顺序、`ver`/`age` 写法都不许漂）。
if grep -qE '^GATE STATUS RUNS \| env ci \| data host \| attempts 2 \| attempt-red 1 \| runs 1 \| run-red 0 \| superseded 1 \| last 5090 a2 ok ver 0\.9\.[0-9]+ age [0-9.]+h \| last-red - ver - age -$' <<< "$FIX_OUT"; then
    ok "RUNS 文本逐字复刻（last 带 ver/age，无红时 last-red 三个 -）"
else
    bad "RUNS 文本复刻" "$(grep '^GATE STATUS RUNS' <<< "$FIX_OUT")"
fi
if grep -qE '^GATE STATUS RUNS \| env ci \| data host \| attempts 2 \| attempt-red 1 \| runs 1 \| run-red 0 \| superseded 1 \|' <<< "$FIX_OUT"; then
    ok "RUNS 按夹具统计（a1 红被 a2 覆盖 → run-red 0 / superseded 1）"
else
    bad "RUNS 按夹具统计" "$(grep '^GATE STATUS RUNS' <<< "$FIX_OUT")"
fi

# 同一份配置在 local 下必须仍是 ratio：ci_mode 只影响 CI。
L_OUT="$(PINYIN_IME_THRESHOLD_CONFIG="$TMPC/thresholds.json" bash scripts/gate-status.sh --env local 2>&1)"
if grep -qE "^GATE STATUS THR \| mode ratio \|.*\| ci-mode abs$" <<< "$L_OUT"; then
    ok "local 仍 ratio（只报 ci-mode abs）"
else
    bad "local 不受 ci_mode 影响" "$(grep '^GATE STATUS THR' <<< "$L_OUT")"
fi
rm -rf "$TMPC"

echo "=== 8. group_min_samples 要能在快照里看见 ==="
# v0.9.376：分组层门槛也是配置开关，快照必须把它印出来，否则「A 方案到底有没有
# 生效」又只能靠翻配置。这里只验可见性；降级行为由 test_gate_threshold.py 用合成
# history 验（gate-status 读的是本机实时 CPU，造不出可控分组）。
TMPG="$(mktemp -d)"
python3 -S - "$TMPG/thresholds.json" <<'PYJSON'
import json
import sys
from pathlib import Path

data = json.loads(Path("bench/perf/thresholds.json").read_text(encoding="utf-8"))
data["group_min_samples"] = 10
Path(sys.argv[1]).write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
PYJSON
G_OUT="$(PINYIN_IME_THRESHOLD_CONFIG="$TMPG/thresholds.json" bash scripts/gate-status.sh --env local 2>&1)"
if grep -q "| group-min-samples 10 |" <<< "$G_OUT"; then
    ok "THR 行打印 group-min-samples 10"
else
    bad "THR 行缺 group-min-samples" "$(grep '^GATE STATUS THR' <<< "$G_OUT")"
fi
D_OUT="$(bash scripts/gate-status.sh --env local 2>&1)"
# v0.9.501：默认 host/group_min_samples 由 1 收紧到 3（B 方案配套），状态行要如实打印。
if grep -q "| host-min-samples 3 | group-min-samples 3 |" <<< "$D_OUT" && grep -qE "level (cpu-group|host|global-skip|seed-host|seed-cpu-group) \|" <<< "$D_OUT"; then
    ok "默认 host/group-min 3（v0.9.501 收紧）"
else
    bad "默认 group-min 应保持旧行为" "$(grep '^GATE STATUS THR' <<< "$D_OUT")"
fi
rm -rf "$TMPG"

echo "=== 9. batch 预算 over 时不许说可直接采样 ==="
# 把 batch_p50 压到 0.5（低于任何真实 p50），余量必为负 → state over；此时即便
# CLI/机型都正常，也必须输出 NOT-READY 而不是 READY。
# 注意：CI runner 的 CPU/宿主常常在 history 里一条样本都没有（本轮真踩：
# src none → state none，断言直接挂），所以这里用**当前机器自己的身份**造两条
# 合成样本，保证 src=host 与机器无关。
TMPB="$(mktemp -d)"
python3 -S - "$TMPB" <<'PYJSON'
import json
import re
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
data = json.loads(Path("bench/perf/thresholds.json").read_text(encoding="utf-8"))
data["batch_p50_ms"] = 0.5
(tmp / "thresholds.json").write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")

out = subprocess.run(["bash", "scripts/gate-status.sh", "--env", "local"],
                     text=True, capture_output=True).stdout
host_line = next(line for line in out.splitlines() if line.startswith("GATE STATUS HOST | "))
cpu = re.search(r"\| cpu (.*?) \| cores", host_line).group(1)
cores = re.search(r"\| cores (\d+) \|", host_line).group(1)
mem = re.search(r"\| mem (\d+ kB)", host_line).group(1)
host = re.search(r"\| host (.*?) \| cpu", host_line).group(1)
fp = f"{cpu}|{cores}|{mem}"
header = ("timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\t"
          "margin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata")
rows = []
for env in ("local", "ci"):  # 两个 env 都写：CI 里 gate-status 默认 env=ci
    for ts in ("2026-12-11T02:00:00+08:00", "2026-12-11T02:01:00+08:00"):
        rows.append("\t".join([ts, "0.9.999", "decode-gate", "1.000", "2.000", "0.000",
                               "0.000", env, "4.000", "50.00", cpu, cores, host, fp,
                               "0.47", "ok", "ratio", "host"]))
(tmp / "h.tsv").write_text(header + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
print("synthetic history ready")
PYJSON
B_OUT="$(HISTORY="$TMPB/h.tsv" PINYIN_IME_THRESHOLD_CONFIG="$TMPB/thresholds.json" bash scripts/gate-status.sh --env local 2>&1)"
if grep -qE "^GATE STATUS BUDGET \| src host \| n 2 \| p50 1.000/0.500 \(-50.0%\)" <<< "$B_OUT" && grep -q "| state over$" <<< "$B_OUT"; then
    ok "合成样本 + 压紧 batch_p50 → src host / state over"
else
    bad "压紧 batch_p50 应 state=over" "$(grep '^GATE STATUS BUDGET' <<< "$B_OUT")"
fi
if grep -qE "^GATE STATUS NOT-READY \|" <<< "$B_OUT" && ! grep -qE "^GATE STATUS READY \|" <<< "$B_OUT"; then
    ok "over 时输出 NOT-READY"
else
    bad "over 时不应 READY" "$(grep '^GATE STATUS' <<< "$B_OUT" | tail -2)"
fi
rm -rf "$TMPB"

echo "=== 9b. thr 顶到 cap 时必须报离墙余量（v0.9.458）==="
# 7763 的真实形态：中位 3.661 → thr-raw 4.210 被 cap 4.0 截断，而窗口 max 已到 3.933，
# 离墙只有 1.7%。这条余量必须出现在开工第一眼，否则「thr 4.000」看起来还很宽。
TMPW="$(mktemp -d)"
python3 -S - "$TMPW" <<'PYJSON'
import re
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
out = subprocess.run(["bash", "scripts/gate-status.sh", "--env", "local"],
                     text=True, capture_output=True).stdout
host_line = next(line for line in out.splitlines() if line.startswith("GATE STATUS HOST | "))
cpu = re.search(r"\| cpu (.*?) \| cores", host_line).group(1)
cores = re.search(r"\| cores (\d+) \|", host_line).group(1)
mem = re.search(r"\| mem (\d+ kB)", host_line).group(1)
host = re.search(r"\| host (.*?) \| cpu", host_line).group(1)
fp = f"{cpu}|{cores}|{mem}"
header = ("timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\t"
          "margin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata")
rows = []
for env in ("local", "ci"):
    for ts, p95 in (("2026-12-11T02:00:00+08:00", 3.500),
                    ("2026-12-11T02:01:00+08:00", 3.661),
                    ("2026-12-11T02:02:00+08:00", 3.933)):
        rows.append("\t".join([ts, "0.9.999", "decode-gate", "1.000", f"{p95:.3f}", "0.000",
                               "0.000", env, "4.000", f"{(4.0 - p95) / 4.0 * 100:.2f}", cpu, cores,
                               host, fp, "0.47", "ok", "ratio", "host"]))
(tmp / "h.tsv").write_text(header + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
PYJSON
W_OUT="$(HISTORY="$TMPW/h.tsv" bash scripts/gate-status.sh --env local 2>&1)"
if grep -qE "^GATE CAP WALL \| thr 4\.000 顶到 cap 4\.000 \| 窗口 max 3\.933 \| wall 1\.7%" <<< "$W_OUT"; then
    ok "thr 顶 cap 时报 wall 1.7%"
else
    bad "应报 cap 墙余量 1.7%" "$(grep -E '^GATE (CAP WALL|STATUS BASE)' <<< "$W_OUT" | head -2)"
fi
# v0.9.463：wall 由窗口 max 定义，而 max 可能是很久以前测的（7763 实测 21.6h）。
# 行尾必须自己带墙龄，否则开工第一眼分不清这堵墙是新的还是旧的。数值不锁（合成样本的
# ts 是固定的，真实 now 在漂），只锁「末尾有一个 N.Nh 的墙龄」。
if grep -qE '\| 墙龄 [0-9]+\.[0-9]h$' <<< "$W_OUT"; then
    ok "CAP WALL 行尾带墙龄"
else
    bad "CAP WALL 未带墙龄" "$(grep '^GATE CAP WALL' <<< "$W_OUT")"
fi
# 负例必须也走合成 history：v0.9.458 这里用了真实机器，本机 thr 3.585 不顶 cap 所以通过，
# CI 恰好分到 EPYC 7763（thr 顶 4.000）就反被判红——测试依赖运行机器是这类断言的通病。
python3 -S - "$TMPW" <<'PYJSON'
import re
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
out = subprocess.run(["bash", "scripts/gate-status.sh", "--env", "local"],
                     text=True, capture_output=True).stdout
host_line = next(line for line in out.splitlines() if line.startswith("GATE STATUS HOST | "))
cpu = re.search(r"\| cpu (.*?) \| cores", host_line).group(1)
cores = re.search(r"\| cores (\d+) \|", host_line).group(1)
mem = re.search(r"\| mem (\d+ kB)", host_line).group(1)
host = re.search(r"\| host (.*?) \| cpu", host_line).group(1)
fp = f"{cpu}|{cores}|{mem}"
header = ("timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\t"
          "margin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata")
rows = []
for env in ("local", "ci"):
    for ts, p95 in (("2026-12-11T02:00:00+08:00", 1.500),
                    ("2026-12-11T02:01:00+08:00", 1.600),
                    ("2026-12-11T02:02:00+08:00", 1.700)):
        rows.append("\t".join([ts, "0.9.999", "decode-gate", "1.000", f"{p95:.3f}", "0.000",
                               "0.000", env, "4.000", f"{(4.0 - p95) / 4.0 * 100:.2f}", cpu, cores,
                               host, fp, "0.47", "ok", "ratio", "host"]))
(tmp / "low.tsv").write_text(header + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
PYJSON
N_OUT="$(HISTORY="$TMPW/low.tsv" bash scripts/gate-status.sh --env local 2>&1)"
if grep -q '^GATE CAP WALL' <<< "$N_OUT"; then
    bad "未顶 cap 不应报墙" "$(grep '^GATE CAP WALL' <<< "$N_OUT")"
else
    ok "未顶 cap 时不报墙（合成低阈值样本，与运行机器无关）"
fi
rm -rf "$TMPW"

echo "=== 9c. 本机连红必须进开工快照（v0.9.469）==="
# 合成一份「本机 3 连红」的 history：cpu/host 必须取本机真值，否则 streak-line 按
# (cpu, host) 双键过滤，压根挑不到这条记录——第一版写死 host 就在这里空转。
TMPK="$(mktemp -d)"
python3 -S - "$TMPK" <<'PYJSON'
import re
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
out = subprocess.run(["bash", "scripts/gate-status.sh", "--env", "local"],
                     text=True, capture_output=True).stdout
host_line = next(line for line in out.splitlines() if line.startswith("GATE STATUS HOST | "))
cpu = re.search(r"\| cpu (.*?) \| cores", host_line).group(1)
cores = re.search(r"\| cores (\d+) \|", host_line).group(1)
mem = re.search(r"\| mem (\d+ kB)", host_line).group(1)
host = re.search(r"\| host (.*?) \| cpu", host_line).group(1)
fp = f"{cpu}|{cores}|{mem}"
header = ("timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\t"
          "margin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\t"
          "run_id\trun_attempt")
plan = [("2026-12-15T01:00:00+08:00", 2.100, "ok", "901"),
        ("2026-12-15T03:00:00+08:00", 3.400, "fail", "902"),
        ("2026-12-15T05:00:00+08:00", 3.500, "fail", "903"),
        ("2026-12-15T07:00:00+08:00", 3.600, "fail", "904")]
rows = []
for ts, p95, gate, rid in plan:
    rows.append("\t".join([ts, "0.9.999", "decode-gate", "1.000", f"{p95:.3f}", "0.000", "0.000",
                           "local", "4.000", f"{(4.0 - p95) / 4.0 * 100:.2f}", cpu, cores,
                           host, fp, "0.47", gate, "ratio", "host", rid, "1"]))
(tmp / "h.tsv").write_text(header + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
PYJSON
K_OUT="$(HISTORY="$TMPK/h.tsv" bash scripts/gate-status.sh --env local 2>&1)"
if grep -qE '^RUN AUDIT STREAK \| host .+ \| 当前连红 3 \|' <<< "$K_OUT" && [ "$(grep -c '^RUN AUDIT STREAK' <<< "$K_OUT")" = "1" ]; then
    ok "本机 3 连红打一行 RUN AUDIT STREAK（含 red-age）"
else
    bad "应打一行本机连红" "$(grep -E '^RUN AUDIT (STREAK|STATUS)' <<< "$K_OUT" | head -1)"
fi
K_CLOSED="$(GATE_STATUS_STREAK=0 HISTORY="$TMPK/h.tsv" bash scripts/gate-status.sh --env local 2>&1)"
if [ "$(grep -c '^RUN AUDIT STREAK' <<< "$K_CLOSED")" = "0" ]; then
    ok "GATE_STATUS_STREAK=0 可关掉连红行"
else
    bad "GATE_STATUS_STREAK=0 未生效" "$(grep '^RUN AUDIT STREAK' <<< "$K_CLOSED")"
fi
rm -rf "$TMPK"

echo "=== 10. chroot 口径快照（v0.9.390）==="
# pin 参考数据后，快照必须按 chroot 口径选基线并把 seed 状态打出来；同时锁住
# 「stderr 提示不许混进 tab 行」——这一条以前用 `2>&1` 收 stdout，seed 行一出现
# 整个 BASE/SPREAD/RISK 就没法解析了。
TMPC="$(mktemp -d)"
python3 -S - "$TMPC" <<'PYJSON'
import re
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
out = subprocess.run(["bash", "scripts/gate-status.sh"], text=True, capture_output=True).stdout
host_line = next(line for line in out.splitlines() if line.startswith("GATE STATUS HOST | "))
cpu = re.search(r"\| cpu (.*?) \| cores", host_line).group(1)
cores = re.search(r"\| cores (\d+) \|", host_line).group(1)
mem = re.search(r"\| mem (\d+ kB)", host_line).group(1)
host = re.search(r"\| host (.*?) \| cpu", host_line).group(1)
fp = f"{cpu}|{cores}|{mem}"
header = ("timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\t"
          "margin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata")
rows = []
# v0.9.501：默认 host_min_samples=3，两条样本已不够当宿主基线 → 补第三条。
for p95 in ("3.100", "3.120", "3.140"):
    margin = (4.0 - float(p95)) / 4.0 * 100.0
    rows.append("\t".join(["2026-12-11T22:00:00+08:00", "0.9.999", "decode-gate", "2.500",
                           p95, "0.000", "0.000", "local", "4.000", f"{margin:.2f}",
                           cpu, cores, host, fp, "0.47", "ok", "ratio", "host"]))
(tmp / "h.tsv").write_text(header + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
PYJSON
C_OUT="$(HISTORY="$TMPC/h.tsv" PINYIN_IME_GATE_DATA=chroot bash scripts/gate-status.sh --env local 2>/dev/null)"
C_BASE="$(grep '^GATE STATUS BASE |' <<< "$C_OUT")"
if grep -q '| data chroot | data-seed host |' <<< "$C_OUT" && grep -q 'level seed-host' <<< "$C_OUT"; then
    ok "chroot 快照按 seed-host 起步"
else
    bad "chroot 快照应按 seed-host 起步" "$C_BASE"
fi
C_THR="$(awk -F'thr ' '/^GATE STATUS BASE \|/{split($2,a," "); print a[1]}' <<< "$C_BASE")"
if [ -n "$C_THR" ] && grep -qE '^[0-9]+\.[0-9]{3}$' <<< "$C_THR"; then
    ok "stderr 提示未混进 tab 行（thr=$C_THR）"
else
    bad "stderr 混进了 tab 行" "$C_BASE"
fi
C_N="$(awk -F'baseline-n ' '/^GATE STATUS BASE \|/{split($2,a," "); print a[1]}' <<< "$C_BASE")"
C_SP="$(awk -F'n ' '/^GATE STATUS SPREAD \|/{split($2,a," "); print a[1]}' <<< "$C_OUT")"
if [ -n "$C_N" ] && [ "$C_N" = "$C_SP" ] && [ "$C_N" != "0" ]; then
    ok "seed 的 SPREAD 用被借样本（n=$C_N）"
else
    bad "seed 的 SPREAD 应报被借样本" "base=$C_N spread=$C_SP"
fi
rm -rf "$TMPC"

echo "=== 空表快照（v0.9.534）==="
# 只有表头的空表以前会让 gate-run-audit 报 FAIL、快照退化成 `ci audit unavailable`，
# 读的人会以为脚本挂了；现在必须给 0 值状态，且不许吐 None/nan 这类空值字面量。
TMPE="$(mktemp -d)"
head -1 bench/perf-history.tsv > "$TMPE/empty.tsv"
E_OUT="$(HISTORY="$TMPE/empty.tsv" bash scripts/gate-status.sh --env ci 2>&1)"
if grep -q '^GATE STATUS RUNS | env ci | data host | attempts 0 |' <<< "$E_OUT" \
   && ! grep -q 'audit unavailable' <<< "$E_OUT"; then
    ok "空表 RUNS 给 0 值状态（不退化成 unavailable）"
else
    bad "空表 RUNS 应给 0 值状态" "$(grep '^GATE STATUS RUNS' <<< "$E_OUT")"
fi
if grep -q '^GATE STATUS RED RUN | none |' <<< "$E_OUT" \
   && ! grep -qE '(^| )(None|nan|null)( |$)' <<< "$E_OUT"; then
    ok "空表不吐 None/nan/null 字面量"
else
    bad "空表吐了空值字面量" "$(grep -E 'None|nan|null' <<< "$E_OUT" | head -1)"
fi
# v0.9.536：空表要说「表内无样本」——「窗口内无红」会让人以为表里有样本、只是都不红。
if grep -q '^GATE STATUS RED RUN | none | 表内无样本$' <<< "$E_OUT" \
   && ! grep -q '窗口内无红' <<< "$E_OUT"; then
    ok "空表 RED RUN 说「表内无样本」而非「窗口内无红」"
else
    bad "空表 RED RUN 措辞" "$(grep '^GATE STATUS RED RUN' <<< "$E_OUT")"
fi
rm -rf "$TMPE"

echo "=== 数据停更提示（v0.9.538）==="
# 托管 CI 已移除（3581e28）：ci 样本不再增长。无 yml 时若最新样本超过阈值，快照必须明说
# 「没有新数据」而不是让人读成「一直很稳」；样本新鲜时不打（零噪音），也可整行关掉。
if [ -f .github/workflows/ci.yml ]; then
    skip "有托管 CI，数据停更提示不适用"
else
    S_FIRE="$(PINYIN_IME_DATASTOP_H=0.001 bash scripts/gate-status.sh --env ci 2>/dev/null \
        | grep -c '^GATE STATUS DATASTOP |')"
    if [ "$S_FIRE" = "1" ]; then
        ok "样本超阈值时打 DATASTOP（且只打一行）"
    else
        bad "样本超阈值应打 DATASTOP" "count=$S_FIRE"
    fi
    S_TEXT="$(PINYIN_IME_DATASTOP_H=0.001 bash scripts/gate-status.sh --env ci 2>/dev/null \
        | grep '^GATE STATUS DATASTOP |' | head -1)"
    if grep -q '样本不再增长' <<< "$S_TEXT" && grep -q '别把「没有新数据」读成「一直很稳」' <<< "$S_TEXT"; then
        ok "DATASTOP 说清后果（样本不再增长 / 不等于稳定）"
    else
        bad "DATASTOP 缺后果说明" "$S_TEXT"
    fi
    S_OFFC="$(PINYIN_IME_DATASTOP=0 PINYIN_IME_DATASTOP_H=0.001 bash scripts/gate-status.sh --env ci 2>/dev/null \
        | grep -c '^GATE STATUS DATASTOP |')"
    if [ "$S_OFFC" = "0" ]; then
        ok "PINYIN_IME_DATASTOP=0 可关掉该行"
    else
        bad "PINYIN_IME_DATASTOP=0 应关掉该行" "count=$S_OFFC"
    fi
    S_FRESH="$(PINYIN_IME_DATASTOP_H=100000 bash scripts/gate-status.sh --env ci 2>/dev/null \
        | grep -c '^GATE STATUS DATASTOP |')"
    if [ "$S_FRESH" = "0" ]; then
        ok "样本新鲜时不打 DATASTOP（零噪音）"
    else
        bad "样本新鲜时不该打 DATASTOP" "count=$S_FRESH"
    fi

    # v0.9.539：两源（ci / local）分别判定。两条链断的原因不同（ci 无托管 CI，local 没人跑
    # 性能门禁），说成同一条会把人往错误方向推。夹具里只让一源变老，看是否只提那一源。
    DSP="$TMPE/datastop"; mkdir -p "$DSP"
    python3 -S - "$DSP" <<'PY'
import datetime, pathlib, sys

d = pathlib.Path(sys.argv[1])
hdr = pathlib.Path("bench/perf-history.tsv").read_text(encoding="utf-8").splitlines()[0]
now = datetime.datetime.now().astimezone()
old = now - datetime.timedelta(hours=100)
new = now - datetime.timedelta(minutes=5)


def row(env, ts):
    cols = [ts.isoformat(timespec="seconds"), "0.9.539", "decode-gate", "2.000", "2.500",
            "0.000", "0.000", env, "3.300", "0.00", "fake-cpu", "4", "fake-host",
            "fake-cpu|4|fake-host", "0.10", "ok", "abs", "host", "-", "-"]
    return "\t".join(cols)


(d / "ci_old.tsv").write_text(hdr + "\n" + row("ci", old) + "\n" + row("local", new) + "\n",
                              encoding="utf-8")
(d / "local_old.tsv").write_text(hdr + "\n" + row("ci", new) + "\n" + row("local", old) + "\n",
                                 encoding="utf-8")
PY
    S_CI="$(HISTORY="$DSP/ci_old.tsv" PINYIN_IME_DATASTOP_H=24 bash scripts/gate-status.sh --env ci \
        2>/dev/null | grep '^GATE STATUS DATASTOP |')"
    if grep -q 'ci 停更' <<< "$S_CI" && ! grep -q 'local 停更' <<< "$S_CI"; then
        ok "只有 ci 老时只提 ci（不误报 local）"
    else
        bad "ci 老、local 新 时叙述不对" "$S_CI"
    fi
    S_LOC="$(HISTORY="$DSP/local_old.tsv" PINYIN_IME_DATASTOP_H=24 bash scripts/gate-status.sh --env ci \
        2>/dev/null | grep '^GATE STATUS DATASTOP |')"
    if grep -q 'local 停更' <<< "$S_LOC" && ! grep -q 'ci 停更' <<< "$S_LOC"; then
        ok "只有 local 老时只提 local（不误报 ci）"
    else
        bad "ci 新、local 老 时叙述不对" "$S_LOC"
    fi
    if grep -q 'gate-stable.sh' <<< "$S_LOC"; then
        ok "停更行给出可执行的补数命令"
    else
        bad "停更行应给出补数命令" "$S_LOC"
    fi

    # v0.9.539 回归：age 必须取「该 env 表内最新一行」。曾经用 gate-run-audit --status 的
    # last.age_h，审计按 run 聚合，把没有 run_id 的 legacy 老行并成一个伪 run——表里 0.0h 前
    # 刚写过 local 行，快照仍报「local 停更 232.9h」，与本行上方的 TREND age 0.0h 自相矛盾。
    python3 -S - "$DSP" <<'PY'
import datetime, pathlib, sys

d = pathlib.Path(sys.argv[1])
hdr = pathlib.Path("bench/perf-history.tsv").read_text(encoding="utf-8").splitlines()[0]
now = datetime.datetime.now().astimezone()


def row(env, ts, run_id, attempt):
    cols = [ts.isoformat(timespec="seconds"), "0.9.539", "decode-gate", "2.000", "2.500",
            "0.000", "0.000", env, "3.300", "0.00", "fake-cpu", "4", "fake-host",
            "fake-cpu|4|fake-host", "0.10", "ok", "abs", "chroot", run_id, attempt]
    return "\t".join(cols)


legacy = now - datetime.timedelta(hours=232)
fresh = now - datetime.timedelta(minutes=3)
(d / "legacy_plus_fresh.tsv").write_text(
    hdr + "\n" + row("ci", fresh, "50734106024", "1") + "\n" + row("local", legacy, "-", "-")
    + "\n" + row("local", fresh, "local-test", "1") + "\n", encoding="utf-8")
PY
    S_LEG="$(HISTORY="$DSP/legacy_plus_fresh.tsv" PINYIN_IME_DATASTOP_H=24 \
        bash scripts/gate-status.sh --env ci 2>/dev/null | grep '^GATE STATUS DATASTOP |')"
    if [ -z "$S_LEG" ]; then
        ok "legacy 老行不掩盖刚写的 local 行（age 取表内最新）"
    else
        bad "legacy 老行被当成最新样本" "$S_LEG"
    fi

    # v0.9.540：DATASTOP 默认阈值必须与 TREND 的 stale 线一致，否则落进 48~72h 的中间地带会
    # 出现「TREND 说 ok、DATASTOP 说停更」的同屏矛盾。夹具两源都 60h 前：默认 72h 都不该响。
    python3 -S - "$DSP" <<'PY'
import datetime, pathlib, sys

d = pathlib.Path(sys.argv[1])
hdr = pathlib.Path("bench/perf-history.tsv").read_text(encoding="utf-8").splitlines()[0]
ts = datetime.datetime.now().astimezone() - datetime.timedelta(hours=60)


def row(env):
    cols = [ts.isoformat(timespec="seconds"), "0.9.540", "decode-gate", "2.000", "2.500",
            "0.000", "0.000", env, "3.300", "0.00", "fake-cpu", "4", "fake-host",
            "fake-cpu|4|fake-host", "0.10", "ok", "abs", "chroot", "x", "1"]
    return "\t".join(cols)


(d / "age60.tsv").write_text(hdr + "\n" + row("ci") + "\n" + row("local") + "\n",
                             encoding="utf-8")
PY
    # TREND 读的是趋势表（PINYIN_IME_TREND_LOCAL），不是 history；两处都要造 60h 前的夹具。
    python3 -S - "$DSP" <<'PY'
import datetime, pathlib, sys

d = pathlib.Path(sys.argv[1])
# 复制真表最后一行再改时间戳：趋势行有严格自洽校验（margin/thr/p95 等），手搓字段
# 容易被 validate_row 拒掉，拒掉后快照只剩 `state unknown`，测试会误判成行为不对。
lines = pathlib.Path("bench/perf-trend.tsv").read_text(encoding="utf-8").splitlines()
cols = lines[-1].split("\t")
cols[1] = (datetime.datetime.now().astimezone()
           - datetime.timedelta(hours=60)).isoformat(timespec="seconds")
(d / "trend60.tsv").write_text(lines[0] + "\n" + "\t".join(cols) + "\n", encoding="utf-8")
PY
    S_60="$(HISTORY="$DSP/age60.tsv" PINYIN_IME_TREND_LOCAL="$DSP/trend60.tsv" \
        PINYIN_IME_TREND_CI="$DSP/trend60.tsv" bash scripts/gate-status.sh --env ci 2>/dev/null \
        | grep -E '^GATE STATUS (DATASTOP|TREND) \|')"
    if ! grep -q '^GATE STATUS DATASTOP |' <<< "$S_60" && grep -q 'state ok' <<< "$S_60"; then
        ok "60h 样本：TREND ok 时 DATASTOP 不喊停更（口径一致）"
    else
        bad "60h 样本上两道口径打架" "$S_60"
    fi
    S_TREND24="$(HISTORY="$DSP/age60.tsv" PINYIN_IME_TREND_LOCAL="$DSP/trend60.tsv" \
        PINYIN_IME_TREND_CI="$DSP/trend60.tsv" PINYIN_IME_TREND_STALE_H=24 \
        bash scripts/gate-status.sh --env ci 2>/dev/null \
        | grep -E '^GATE STATUS (DATASTOP|TREND) \|')"
    if grep -q '^GATE STATUS DATASTOP |' <<< "$S_TREND24" && grep -q 'stale' <<< "$S_TREND24"; then
        ok "TREND 阈值收紧到 24h 时 DATASTOP 跟随（不落后）"
    else
        bad "DATASTOP 未跟随 TREND 阈值" "$S_TREND24"
    fi
    S_OVR="$(HISTORY="$DSP/age60.tsv" PINYIN_IME_DATASTOP_H=100 PINYIN_IME_TREND_STALE_H=24 \
        bash scripts/gate-status.sh --env ci 2>/dev/null | grep -c '^GATE STATUS DATASTOP |')"
    if [ "$S_OVR" = "0" ]; then
        ok "显式 DATASTOP_H 优先于 TREND 阈值"
    else
        bad "显式 DATASTOP_H 未生效" "count=$S_OVR"
    fi
fi


echo "=== 10. v0.9.545：DATA 行必须标出复测口径 ==="
# wrapper 只有 GATE_DATA=chroot 才 pin chroot 数据；不标口径时，仓库里有 chroot 样本、
# 这行却报 mismatch，读者会以为数据坏了去折腾 libime。
S_MODE_H="$(bash scripts/gate-status.sh 2>/dev/null | grep '^GATE STATUS DATA |')"
if [ -n "$S_MODE_H" ]; then
    if grep -q 'mode host' <<< "$S_MODE_H"; then
        ok "DATA 行默认标 mode host"
    else
        bad "DATA 行默认未标 mode host" "$S_MODE_H"
    fi
else
    skip "DATA 行默认口径（无 CLI，本行不出现）"
fi
S_MODE_C="$(PINYIN_IME_GATE_DATA=chroot bash scripts/gate-status.sh 2>/dev/null | grep '^GATE STATUS DATA |')"
if [ -n "$S_MODE_C" ]; then
    # 两件事一起断：口径跟着变量走，且 chroot 数据在参考环境里确实是 ok。
    if grep -q 'mode chroot' <<< "$S_MODE_C" && grep -q 'state ok' <<< "$S_MODE_C"; then
        ok "chroot 口径下 DATA 行标 mode chroot 且 state ok"
    else
        bad "chroot 口径 DATA 行不符" "$S_MODE_C"
    fi
else
    skip "chroot 口径（无 CLI，本行不出现）"
fi

echo ""
TOTAL=$((PASS + FAIL + SKIP))
# 条数下限是护栏：新增断言不必改（只增不减），删断言/条件静默跳过会立刻红。
if [ "$TOTAL" -lt "$EXPECTED_CHECKS" ]; then
    echo "GATE_STATUS_TEST FAIL ($PASS pass / $FAIL fail / $SKIP skip / $TOTAL total | 低于下限 $EXPECTED_CHECKS，有断言被静默跳过)"
    exit 1
fi
if [ "$FAIL" = "0" ]; then
    if [ "$SKIP" = "0" ]; then
        echo "GATE_STATUS_TEST OK ($PASS/$TOTAL)"
    else
        echo "GATE_STATUS_TEST OK ($PASS pass / $SKIP skip / $TOTAL total)"
    fi
    exit 0
fi
echo "GATE_STATUS_TEST FAIL ($PASS pass / $FAIL fail / $SKIP skip / $TOTAL total)"
exit 1
