#!/bin/bash
# gate-status.sh — 门禁开工快照（v0.9.373：SPREAD 行补 baseline 新鲜度 since/until/age）
#
# 为什么需要：每轮自巡检开工都要手敲 hostname / VERSION / 历史行数 /
# CLI 版本 / 阈值 / baseline 级别，口径容易漂（有人看行数含表头、有人看过滤后）。
# 这里把「我是谁 + 用哪份 baseline + 阈值多少 + 数据多少」压成固定几行，
# 不采样、不编译、不写盘，秒级返回，交接文档的验证步骤也直接引用它。
#
# 用法:
#   bash scripts/gate-status.sh              # 默认 local 口径
#   bash scripts/gate-status.sh --env ci     # 按 CI 口径算 baseline
#   bash scripts/gate-status.sh --strict     # CLI 版本不一致/机型校验失败时 exit 3
#
# 环境变量:
#   HISTORY            历史文件（默认 bench/perf-history.tsv）
#   PINYIN_IME_CLI     CLI 路径（默认 /tmp/pinyin_ime_cli.sh）
#   PINYIN_IME_THRESHOLD_CONFIG  阈值配置（默认 bench/perf/thresholds.json）
#   PINYIN_IME_REPEAT_DIR  repeat sidecar 目录（默认 bench/repeat）
#
# 退出码: 0=正常输出；2=历史/配置不可用；3=--strict 下 CLI 版本或机型校验失败
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

ENV_LABEL="local"
STRICT=0
while [ $# -gt 0 ]; do
    case "$1" in
        --env) ENV_LABEL="${2:-}"; shift 2 ;;
        --env=*) ENV_LABEL="${1#*=}"; shift ;;
        --strict) STRICT=1; shift ;;
        -h|--help)
            echo "用法: bash scripts/gate-status.sh [--env local|ci] [--strict]"
            echo "输出门禁开工快照：宿主/机型、CLI 版本、history 行数与过滤、repeat sidecar、趋势行数、阈值、baseline 判定与分散度。"
            echo "不采样、不编译、不写盘；--strict 时 CLI 版本或机型不符 exit 3。"
            echo "GATE_STATUS_SWEEP=1 时额外在 stderr 打印 batch p50 候选预算的红线条数（只读，供拍板）。"
            echo "GATE_STATUS_BANDS=0 / GATE_STATUS_STREAK=0 / GATE_STATUS_SHAPE=0 可关掉档位行、本机连红行与 history 坏行行；PINYIN_IME_STREAK_MIN 改连红显示门槛（默认 2）。"
            exit 0 ;;
        *) echo "GATE STATUS FAIL: 未知参数 $1" >&2; exit 2 ;;
    esac
done
case "$ENV_LABEL" in local|ci) ;; *) echo "GATE STATUS FAIL: --env 只能是 local 或 ci" >&2; exit 2 ;; esac

HISTORY="${HISTORY:-$ROOT/bench/perf-history.tsv}"
# v0.9.426：repeat sidecar 目录也做成可覆盖，自测才能指向临时夹具。
REPEAT_DIR="${PINYIN_IME_REPEAT_DIR:-$ROOT/bench/repeat}"
# v0.9.385：两张趋势表的路径做成可覆盖，自测才能造一张「明确在变慢」的表来验 DRIFT 行。
TREND_LOCAL_PATH="${PINYIN_IME_TREND_LOCAL:-$ROOT/bench/perf-trend.tsv}"
TREND_CI_PATH="${PINYIN_IME_TREND_CI:-$ROOT/bench/perf-trend-ci.tsv}"
# v0.9.575：默认路径先看仓库内 build/（rebuild_gate_cli.sh 持久写一份），再回落 /tmp。
# /tmp 被系统清理过一次，整片 chroot 口径检查假红，排查成本很高。
CLI_PATH="${PINYIN_IME_CLI:-}"
if [ -z "$CLI_PATH" ]; then
    if [ -x "$ROOT/build/pinyin_ime_cli.sh" ]; then CLI_PATH="$ROOT/build/pinyin_ime_cli.sh"; else CLI_PATH=/tmp/pinyin_ime_cli.sh; fi
fi
CFG="${PINYIN_IME_THRESHOLD_CONFIG:-$ROOT/bench/perf/thresholds.json}"

[ -s "$CFG" ] || { echo "GATE STATUS FAIL: 阈值配置不存在 $CFG" >&2; exit 2; }
[ -s "$HISTORY" ] || { echo "GATE STATUS FAIL: history 不存在 $HISTORY" >&2; exit 2; }

VERSION="$(cat VERSION 2>/dev/null || echo unknown)"
HEAD_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
DIRTY="$(git status --short 2>/dev/null | wc -l | tr -d ' ')"

HOST_FULL="$(hostname 2>/dev/null || echo unknown)"
CPU_MODEL="$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
CORES="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)"
MEMTOTAL="$(awk -F': ' '/^MemTotal:/{v=$2; sub(/^[ \t]+/, "", v); print v; exit}' /proc/meminfo 2>/dev/null)"
HOST_FP="${CPU_MODEL:-unknown}|${CORES}|${MEMTOTAL:-unknown}"

echo "GATE STATUS | repo $ROOT | version $VERSION | head $HEAD_SHA | dirty $DIRTY"
echo "GATE STATUS HOST | host $HOST_FULL | cpu ${CPU_MODEL:-unknown} | cores $CORES | mem ${MEMTOTAL:-unknown} | host-fp $HOST_FP"

# CLI 版本：只读 --version，不触发任何构建；缺 CLI 只告警。
CLI_STATE="missing"
CLI_VER="-"
if [ -x "$CLI_PATH" ]; then
    CLI_VER="$(timeout 20 "$CLI_PATH" --version 2>/dev/null | awk 'NR==1{print $2}')"
    if [ -z "$CLI_VER" ]; then
        CLI_STATE="unknown"
    elif [ "$CLI_VER" = "$VERSION" ]; then
        CLI_STATE="ok"
    else
        CLI_STATE="mismatch"
    fi
fi
echo "GATE STATUS CLI | path $CLI_PATH | version $CLI_VER | expect $VERSION | $CLI_STATE"

# v0.9.386：CLI 实际加载的 libime 数据指纹（宿主机 2022 版 vs 参考环境 2024 版）。
# 只报不判：数据不同不阻塞开工，但「这次数字跟快照/CI 能不能直接比」要一眼可见。
#
# v0.9.545：本行复测的是「按当前 shell 的 PINYIN_IME_GATE_DATA（默认 host）启动 CLI 会加载哪份数据」。
# wrapper 只有 GATE_DATA=chroot 时才把 chroot 的 lm/dict 当位置参数 pin 进去，默认走宿主旧数据。
# 不标口径时，history 里明明有 chroot 样本、这里却报 mismatch，读者会误以为数据坏了。
DATA_MODE="${PINYIN_IME_GATE_DATA:-host}"
DATA_LINE="$(python3 -S scripts/check_cli_data.py --cli "$CLI_PATH" 2>/dev/null || true)"
echo "GATE STATUS DATA | ${DATA_LINE#CLI DATA | } | mode $DATA_MODE"

# 机型校验：/proc 是否为静态副本、CPU/内存是否与当前机器一致。
MODEL_STATE="skip"
if [ -n "${CPU_MODEL:-}" ]; then
    if MODEL_LINE="$(python3 -S scripts/check_host_model.py --cpu "$CPU_MODEL" --cores "$CORES" \
        --mem "${MEMTOTAL:-}" --host-fp "$HOST_FP" 2>&1)"; then
        MODEL_STATE="ok"
    else
        MODEL_STATE="fail"
    fi
    echo "GATE STATUS MODEL | $MODEL_STATE | $MODEL_LINE"
fi

# history / trend 行数：同时给出含表头与纯数据口径，避免交接文档再算错。
# v0.9.371：顺带数第 16 列 gate=fail 的行数——失败行自 0.9.370 起会落盘，
# 但被基线剔除，所以「rows 涨了而 kept 没涨」必须是可见的，不能靠人肉跑 filter 才发现。
read -r H_ROWS H_DATA H_THIS H_GROUP H_HOSTS H_FAIL < <(awk -F'\t' -v cpu="${CPU_MODEL:-}" -v cores="$CORES" -v host="$HOST_FULL" '
    NR==1 && $1=="timestamp" { next }
    NF<13 { next }
    { data++; if ($13!="") { seen[$13]=1 } }
    NF>=16 && tolower($16)=="fail" { fail++ }
    $11==cpu && $12==cores { group++ }
    $11==cpu && $12==cores && $13==host { mine++ }
    END { print NR, data+0, mine+0, group+0, length(seen), fail+0 }
' "$HISTORY")

# v0.9.381：趋势表新鲜度。0.9.380 的教训——表停写 20 多个 run、CI 却全绿，
# 只数「表里有几行」根本看不出来；这里把末行年龄一起打出来并判 stale。
# 阈值只认 PINYIN_IME_TREND_STALE_H（默认 72h），不改 thresholds.json：
# 趋势表是遥测不是门禁，静默停写要能被看见，但不该因为它把 READY 变 NOT-READY。
TREND_STALE_H="${PINYIN_IME_TREND_STALE_H:-72}"
# 从 `TREND STATUS | ... | key value | ...` 里取一个字段；取不到给 -。
trend_field() { # $1=status 行 $2=键
    awk -F'|' -v k="$2" '{for(i=2;i<=NF;i++){split($i,p," "); if(p[1]==k){print p[2]; exit}}}' <<< "$1"
}
# 年龄（小时）→ stale yes/no/-；空表和缺文件都按 - 处理，绝不阻塞开工。
trend_stale() { # $1=age_h
    awk -v a="$1" -v lim="$TREND_STALE_H" 'BEGIN{ if(a==""||a=="-"){print "-"; exit} print (a+0>lim)?"yes":"no" }'
}
TREND_LOCAL_STATUS="$(python3 -S scripts/perf_trend.py --status --trend "$TREND_LOCAL_PATH" 2>/dev/null)"
TREND_CI_STATUS="$(python3 -S scripts/perf_trend.py --status --trend "$TREND_CI_PATH" 2>/dev/null)"
T_LOCAL="$(trend_field "$TREND_LOCAL_STATUS" rows)"; T_LOCAL="${T_LOCAL:--}"
T_CI="$(trend_field "$TREND_CI_STATUS" rows)"; T_CI="${T_CI:--}"
TL_VER="$(trend_field "$TREND_LOCAL_STATUS" version)"; TL_VER="${TL_VER:--}"
TL_JUDGE="$(trend_field "$TREND_LOCAL_STATUS" judge)"; TL_JUDGE="${TL_JUDGE:--}"
TL_AGE="$(trend_field "$TREND_LOCAL_STATUS" age_h)"; TL_AGE="${TL_AGE:--}"
TC_VER="$(trend_field "$TREND_CI_STATUS" version)"; TC_VER="${TC_VER:--}"
TC_JUDGE="$(trend_field "$TREND_CI_STATUS" judge)"; TC_JUDGE="${TC_JUDGE:--}"
TC_AGE="$(trend_field "$TREND_CI_STATUS" age_h)"; TC_AGE="${TC_AGE:--}"
TL_STALE="$(trend_stale "$TL_AGE")"
TC_STALE="$(trend_stale "$TC_AGE")"
if [ "$TL_STALE" = "yes" ] && [ "$TC_STALE" = "yes" ]; then
    TREND_STATE="stale:local,ci"
elif [ "$TL_STALE" = "yes" ]; then
    TREND_STATE="stale:local"
elif [ "$TC_STALE" = "yes" ]; then
    TREND_STATE="stale:ci"
elif [ "$TL_STALE" = "-" ] || [ "$TC_STALE" = "-" ]; then
    TREND_STATE="unknown"
else
    TREND_STATE="ok"
fi
# filter 脚本把明细打 stdout、汇总行打 stderr，这里合并后取 kept 与 gate_fail 剔除数。
# 只跑一次：明细有上百行，跑两次会拖慢开工快照，也不保证两次看到同一份文件。
FILTER_OUT="$(python3 -S scripts/filter_perf_history.py --history "$HISTORY" 2>&1)"
KEPT="$(awk -F'|' '/PERF_FILTER OK/{n=$3; gsub(/[^0-9]/,"",n); print n; exit}' <<< "$FILTER_OUT")"
KEPT="${KEPT:--}"
GATE_DROP="$(awk '/PERF_FILTER DROP \| gate_fail/{print $NF; exit}' <<< "$FILTER_OUT")"
GATE_DROP="${GATE_DROP:-0}"
# v0.9.374：kept 里 ratio-judged 的行数。这是「ratio 门禁真被验证过几次」的证据量：
# abs 判定的行不能拿来验 ratio 口径，回放也只认这几行。
RATIO_JUDGED="$(awk '/PERF_FILTER OK/{for(i=1;i<=NF;i++) if($i=="ratio"){print $(i+1); exit}}' <<< "$FILTER_OUT")"
RATIO_JUDGED="${RATIO_JUDGED:--}"
# v0.9.389：kept 里各数据口径的行数。0.9.388 实测两套数据 p95 差 3.6~9.6%、
# 能把 ratio 1.153/1.174 的红翻成 1.077/1.061 的绿，所以「这批基线站哪套数据」
# 必须开工第一眼就能看见；chroot 不为 0 就说明基线里混了 pin 过的样本。
DATA_HOST="$(awk '/PERF_FILTER OK/{for(i=1;i<=NF;i++) if($i=="data"){print $(i+2); exit}}' <<< "$FILTER_OUT")"
DATA_CHROOT="$(awk '/PERF_FILTER OK/{for(i=1;i<=NF;i++) if($i=="data"){print $(i+4); exit}}' <<< "$FILTER_OUT")"
DATA_UNKNOWN="$(awk '/PERF_FILTER OK/{for(i=1;i<=NF;i++) if($i=="data"){print $(i+6); exit}}' <<< "$FILTER_OUT")"
DATA_HOST="${DATA_HOST:--}"; DATA_CHROOT="${DATA_CHROOT:--}"; DATA_UNKNOWN="${DATA_UNKNOWN:--}"
echo "GATE STATUS HISTORY | file $HISTORY | lines $H_ROWS | rows $H_DATA | kept $KEPT | fail $H_FAIL | gate-drop $GATE_DROP | this-host $H_THIS | cpu-group $H_GROUP | hosts $H_HOSTS | ratio $RATIO_JUDGED | data host $DATA_HOST chroot $DATA_CHROOT unknown $DATA_UNKNOWN"
# history 丢行显形（v0.9.471）：read_rows 对四种情况静默 continue，其中「丢一条 fail 行」
# 等于抹掉一次红——run 审计与连红统计会一起变好看，而没人知道是丢了还是真变快。
# 与 CAP WALL / BANDS 同一口径：默认只在有坏行或红证据被跳过时才打这一行（--only-bad）。
# 只报不判：坏行不拦 READY（拦不拦是总输g 的拍板项），但必须在开工第一眼可见。
if [ "${GATE_STATUS_SHAPE:-1}" = "1" ] && [ -f scripts/history_shape.py ]; then
    SHAPE_LINE="$(python3 -S scripts/history_shape.py --history "$HISTORY" --only-bad 2>/dev/null || true)"
    [ -n "$SHAPE_LINE" ] && echo "$SHAPE_LINE"
    # v0.9.533：坏行会静默丢一次红（gate=fail 的行读不出来就等于那次红不存在）。
    # 0.9.503 起 CI 里 bad>0 会直接红，但快照只报计数、没说「这意味着什么」；这里补一句影响面。
    _bad="$(printf '%s' "$SHAPE_LINE" | sed -n 's/.*| bad \([0-9][0-9]*\) |.*/\1/p')"
    if [ -n "${_bad:-}" ] && [ "${_bad:-0}" != "0" ]; then
        echo "GATE STATUS SHAPE WARN | bad ${_bad} 行不计入红统计与判定（可能漏掉红），先修表再解读红数"
    fi
fi

# v0.9.426：repeat sidecar 已自动落盘，但开工快照看不到——证据在目录里，人还得手敲 ls。
# 这里只做只读汇总：文件/行数/ok/fail/被 history 回滚隐藏的 shadow 行；不参与 READY 判定。
REPEAT_STATUS="$(python3 -S - "$REPEAT_DIR" "$HISTORY" <<'PYSTATS'
import glob
import os
import re
import sys
from collections import Counter
from pathlib import Path

# v0.9.432：sidecar 是否合法只认生产端同一份契约校验器，禁止在快照里再维护一套
# 弱化版（旧逻辑只看 4 列，bad version / bad timestamp / 坏 p95 会被误报成 ok）。
sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
from check_repeat_sidecar import ContractError, validate_file

repeat_dir, history_path = sys.argv[1], sys.argv[2]


def read_rows(path):
    try:
        lines = [ln.rstrip("\n") for ln in open(path, encoding="utf-8") if ln.strip()]
    except OSError:
        return None
    return [ln.split("\t") for ln in lines]


# history 按 (run_id, run_attempt) 计数，用来解释 sidecar 里被回滚隐藏的绿行；
# 同时收集完整行，用于要求 sidecar 原样覆盖全部 history 行（v0.9.435）。
hist_counts = {}
hist_lines = {}
hist_rows = read_rows(history_path)
if hist_rows:
    hmap = {name: i for i, name in enumerate(hist_rows[0])}
    if "run_id" in hmap:
        for row in hist_rows[1:]:
            if len(row) != len(hist_rows[0]):
                continue
            rid = row[hmap["run_id"]]
            attempt = row[hmap["run_attempt"]] if "run_attempt" in hmap else "-"
            hist_counts[(rid, attempt)] = hist_counts.get((rid, attempt), 0) + 1
            hist_lines.setdefault((rid, attempt), Counter())["\t".join(row)] += 1

files = bad = rows = ok = fail = shadow = 0
latest = None
shadow_unknown = False
for path in sorted(glob.glob(os.path.join(repeat_dir, "*.tsv"))):
    # 与 check_repeat_sidecar.py --dir 同一套校验：文件名、20 列、每行宽度、
    # gate 取值、run/attempt、文件内 version、p95、timestamp 任一不符即 bad。
    try:
        body_rows, body_ok, body_fail, _version = validate_file(
            Path(path), history_by_key=hist_lines
        )
    except ContractError:
        bad += 1
        continue
    m = re.match(r"perf-repeat-(\d+)-a(\d+)\.tsv$", os.path.basename(path))
    if not m:
        bad += 1
        continue
    files += 1
    rows += body_rows
    ok += body_ok
    fail += body_fail
    key = (m.group(1), m.group(2))
    if hist_counts.get(key, 0) == 0:
        shadow_unknown = True
    else:
        shadow += max(0, body_rows - hist_counts[key])
    cand = (int(m.group(1)), int(m.group(2)))
    if latest is None or cand > latest:
        latest = cand

if bad:
    state = "bad"
elif files == 0:
    state = "empty"
elif shadow_unknown:
    state = "partial"
else:
    state = "ok"
print(
    f"files {files} | bad {bad} | rows {rows} | ok {ok} | fail {fail} | "
    f"shadow {shadow if files and not shadow_unknown else '-'} | "
    f"latest {f'run {latest[0]} a{latest[1]}' if latest else '-'} | state {state}"
)
PYSTATS
)"
echo "GATE STATUS REPEAT | dir $REPEAT_DIR | $REPEAT_STATUS"
echo "GATE STATUS TREND | local rows $T_LOCAL | ver $TL_VER | judge $TL_JUDGE | age ${TL_AGE}h | ci rows $T_CI | ver $TC_VER | judge $TC_JUDGE | age ${TC_AGE}h | warn-after ${TREND_STALE_H}h | state $TREND_STATE"
# v0.9.419：CI run 的最终结论也进开工快照。0.9.418 已把 attempt-red 与 run-red 拆开，
# 但没人会每天手敲 gate-run-audit；这里固定打一行 ci 口径，a1 红/a2 绿只在 attempt 侧留证据，
# run-red 不会多算。它是遥测，不参与 READY 判定。
# v0.9.531：与红两行同一处漏洞——这里也没传 $HISTORY，HISTORY=夹具 时 RUNS 行会报全量表
# （attempts 156 / last 50664492995 …），与同一份快照的其它行对不上。
# v0.9.533：改读 --status --json（0.9.532 起可用），不再靠 `RUN AUDIT STATUS | ` 前缀裁剪。
# 前缀裁剪在「加字段 / 改分隔符 / 多打一行」时会静默截错；这里逐字复刻人读行，快照对外不变。
# v0.9.535：--json 时 stdout 只有那一行 JSON（summary 已改走 stderr），这里不必再 grep 兜着。
RUN_STATUS_JSON="$(python3 -S scripts/gate-run-audit.py --history "$HISTORY" --env ci --status --json \
    2>/dev/null || true)"
RUN_STATUS_LINE="$(printf '%s' "$RUN_STATUS_JSON" | python3 -S -c '
import json, sys

try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)


def side(name, obj):
    """复刻人读行：`<tag> ver <version> age <X.Xh>`；没有 run 时写 `- ver - age -`。"""
    if not obj:
        return "%s - ver - age -" % name
    age = obj.get("age_h")
    return "%s %s ver %s age %s" % (name, obj.get("tag") or "-", obj.get("version") or "-",
                                    "-" if age is None else "%.1fh" % age)


print("env %s | data %s | attempts %d | attempt-red %d | runs %d | run-red %d | superseded %d | %s | %s" % (
    d["env"], d["data"], d["attempts"], d["attempt_red"], d["runs"], d["run_red"], d["superseded"],
    side("last", d.get("last")), side("last-red", d.get("last_red"))))
' || true)"
if [ -n "$RUN_STATUS_LINE" ]; then
    echo "GATE STATUS RUNS | $RUN_STATUS_LINE"
else
    echo "GATE STATUS RUNS | ci audit unavailable"
fi

# v0.9.539：两个数据源都看。
# ci 源随托管 CI 移除（3581e28）冻结，local 源则是「本地没人跑性能门禁」——两条链断的原因
# 完全不同，说错会让人往错误方向修。这里把两源 age 并列，并给出唯一可执行的补数命令。
# 只在任一源超阈值（默认 48h，PINYIN_IME_DATASTOP_H 可调）或该源无样本时打一行；
# 全都新鲜时零噪音。只读提示，不改判定；PINYIN_IME_DATASTOP=0 关闭。
#
# v0.9.539 修：age 直接取「该 env 在表里的最新一行」，不能用 gate-run-audit --status 的
# last.age_h——审计按 run 聚合，local 里没有 run_id 的 legacy 行会并成一个伪 run，
# 取到的 age 是那批老行的时间（实测 bot：表里 0.0h 前刚写过 local 行，审计仍报 232.9h）。
if [ "${PINYIN_IME_DATASTOP:-1}" = "1" ]; then
    # v0.9.540：默认阈值跟随 TREND 的 stale 线（同一 PINYIN_IME_TREND_STALE_H，默认 72h）。
    # 此前写死 48h，会落在 48~72h 的中间地带：TREND 说 `state ok`（未到 72h），DATASTOP 说
    # 「停更，别读成一直很稳」——同一屏两种口径，读者不知道该信哪句。显式给 DATASTOP_H 仍可覆盖。
    STOP_H="${PINYIN_IME_DATASTOP_H:-${PINYIN_IME_TREND_STALE_H:-72}}"
    HAS_YML=1; [ -f .github/workflows/ci.yml ] || HAS_YML=0
    STOP_LINE="$(python3 -S - "$HISTORY" "$STOP_H" "$HAS_YML" <<'PY'
import datetime
import pathlib
import sys

path, thr_s, has_yml = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
try:
    thr = float(thr_s)
except ValueError:
    thr = 48.0

now = datetime.datetime.now().astimezone()
best = {}
try:
    lines = path.read_text(encoding="utf-8").splitlines()[1:]
except OSError:
    lines = []
for line in lines:
    cols = line.split("\t")
    if len(cols) < 8:
        continue
    env = cols[7].strip()
    if env not in ("ci", "local"):
        continue
    try:
        ts = datetime.datetime.fromisoformat(cols[0].strip())
    except ValueError:
        continue
    if ts.tzinfo is None:
        ts = ts.astimezone()
    if env not in best or ts > best[env]:
        best[env] = ts

parts = []
for env in ("ci", "local"):
    if env not in best:
        parts.append("%s 无样本" % env)
        continue
    age_h = (now - best[env]).total_seconds() / 3600.0
    if age_h <= thr:
        continue
    if env == "ci":
        why = "无托管 CI，不再增长" if has_yml == "0" else "有 CI 但久未产出"
        parts.append("ci 停更 %.1fh（%s）" % (age_h, why))
    else:
        parts.append("local 停更 %.1fh" % age_h)

if not parts:
    raise SystemExit(0)
print(" | ".join(parts) + " | 补数 bash scripts/gate-stable.sh（默认落 env=local 行）"
      " | 判定口径不变（abs 4.0）；样本不再增长，别把「没有新数据」读成「一直很稳」")
PY
)"
    if [ -n "$STOP_LINE" ]; then
        echo "GATE STATUS DATASTOP | $STOP_LINE"
    fi
fi

# v0.9.452：红跑归因接进开工快照。红之后要翻 GATE DIAG / CALIB JOIN PAIR / RUNS 三段
# 日志才能判断是机器慢、路径抖、cap 墙还是基线僵死；这里压成一行提示。
# 只读，不参与 READY/阈值/判定/D；可用 PINYIN_IME_RED_ATTRIB=0 关掉。
# v0.9.506：同一份 calib join 出两行——单条归因（这次为什么红）+ 红分布（自伤嫌疑占比）。
# 后者以前只能手动敲 `--mix`，开工时没人会记得；两行都只读，不参与 READY/阈值/判定。
if [ "${PINYIN_IME_RED_ATTRIB:-1}" = "1" ] && [ -f scripts/gate-red-attrib.py ]; then
    # v0.9.530：同样要把 $HISTORY 传下去——否则 HISTORY=夹具 时 REDMIX/ATTRIB 仍报全量表，
    # 与同一份快照里其它行（按 $HISTORY 统计）自相矛盾。
    RED_ATTRIB_OUT="$(PYTHONPATH="$ROOT/scripts:${PYTHONPATH:-}" python3 -S scripts/gate-red-attrib.py \
        --history "$HISTORY" --env ci --both 2>/dev/null || true)"
    if [ -n "$RED_ATTRIB_OUT" ]; then
        while IFS= read -r _line; do
            case "$_line" in
                "GATE RED ATTRIB"*) echo "$_line" ;;
                "RED MIX |"*) echo "GATE STATUS REDMIX | ${_line#RED MIX | }" ;;
            esac
        done <<< "$RED_ATTRIB_OUT"
    fi
fi

# v0.9.514：最近一次红的「结论」也进开工快照。REDMIX 报分布、ATTRIB 报单条原因，
# 但「最近这次红在哪台、多重、是不是该机器常规水平」仍需先知道 run_id 再敲报表；
# 这里用 abs-red-report --latest 压成一行（pctl + noise/boundary/regression）。
# 只读遥测，不参与 READY/阈值/判定；PINYIN_IME_RED_RUN=0 可关。
if [ "${PINYIN_IME_RED_RUN:-1}" = "1" ] && [ -f scripts/abs-red-report.py ]; then
    # v0.9.530：改读 --latest --json。此前是 grep 文本行再裁前缀，两个毛病：
    #   ① 忘记把 $HISTORY 传下去 —— 用 HISTORY=… 跑快照时，其余行统计的是夹具，RED RUN 却读默认表；
    #   ② 判 none 的形态（`none | red 0 | superseded …`）裁成前缀后读起来像「红着」，语义不清。
    RED_RUN_JSON="$(PYTHONPATH=scripts python3 -S scripts/abs-red-report.py --history "$HISTORY" --env ci \
        --latest --json 2>/dev/null || true)"
    RED_RUN_TEXT="$(printf '%s' "$RED_RUN_JSON" | python3 -S -c '
import json, sys

try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)


def supers(items):
    """复刻 0.9.520 的人读片段：`key→attempt green`，只取第一条做摘要（与 --latest 文本行一致）。"""
    return "、".join("%s→%s green" % (i["key"], i["green_attempt"]) for i in items)


sup = d.get("superseded") or []
sup_txt = " | superseded %d (%s) | superseded_n %d" % (len(sup), supers(sup), len(sup)) if sup else ""
if d.get("verdict") == "none":
    # 「无红」要写成一句话，而不是把 none 塞进 RED RUN 行里让人猜。
    # v0.9.536：空表（samples 0）与「窗口内确实没有红」必须分开说——
    # 前者的下一步是去回捡/查表，后者什么都不用做。
    head = "表内无样本" if d.get("samples") == 0 else "窗口内无红"
    print("none | " + head + (" | superseded_n %d" % len(sup) if sup else ""))
else:
    age = d.get("age_h")
    stale = d.get("stale")
    print("%s | %s | %s | p95 %.3f worst | thr %.3f | host pctl %.0f (n %d) | %s | age %s | stale %s | rows %d | verdict %s%s" % (
        d["key"], d["host"], d["ts"], d["p95"], d["thr"], d["host_pctl"], d["host_n"], d["tag"],
        "unknown" if age is None else "%.1fh" % age,
        "unknown" if stale is None else ("y" if stale else "n"),
        d["rows"], d["verdict"], sup_txt))
' || true)"
    if [ -n "$RED_RUN_TEXT" ]; then
        echo "GATE STATUS RED RUN | $RED_RUN_TEXT"
    else
        echo "GATE STATUS RED RUN | latest unavailable"
    fi
fi

# v0.9.385：漂移视图接进开工快照。0.9.384 的 `--drift` 和第 0.9.380 轮之前的
# `--status` 是同一个病：命令写好了、README 也写了，但没人会在开工时记得手动敲。
# 快照里没有这一行，「最近的样本是不是比之前慢」就仍然要翻文档才知道。
# 只报 local/ci 两侧的 state（flat/up/down/unknown）与末行利用率，不做判定、不拦开工：
# 漂移是遥测，READY 只在 local 变慢时加一句提示，避免把实例漂移当回归。
DRIFT_WINDOW="${PINYIN_IME_DRIFT_WINDOW:-5}"
DRIFT_TOL="${PINYIN_IME_DRIFT_TOL:-3.0}"
# v0.9.391：漂移只看「你实际在跑的那条路径」的口径——默认 host，pin 了就看 chroot。
# 否则 chroot 行一旦成为末行，默认视图会被它 hijack，host 的漂移反而看不见。
case "${PINYIN_IME_GATE_DATA:-host}" in
    chroot) DRIFT_LOCAL_DATA="chroot" ;;
    *) DRIFT_LOCAL_DATA="host" ;;
esac
DRIFT_LOCAL_OUT="$(python3 -S scripts/perf_trend.py --drift --trend "$TREND_LOCAL_PATH" \
    --window "$DRIFT_WINDOW" --drift-tol "$DRIFT_TOL" --data-family "$DRIFT_LOCAL_DATA" 2>/dev/null || true)"
DRIFT_CI_OUT="$(python3 -S scripts/perf_trend.py --drift --trend "$TREND_CI_PATH" \
    --window "$DRIFT_WINDOW" --drift-tol "$DRIFT_TOL" 2>/dev/null || true)"
drift_field() { # $1=drift 行 $2=键；与 trend_field 同构，取不到给 -
    awk -F'|' -v k="$2" '{for(i=2;i<=NF;i++){split($i,p," "); if(p[1]==k){print p[2]; exit}}}' <<< "$1"
}
drift_seg() { # $1=标签 $2=drift 输出 → 一段紧凑描述
    local st rs nn dl ls dt
    st="$(drift_field "$2" state)"; st="${st:--}"
    rs="$(drift_field "$2" reason)"; rs="${rs:--}"
    nn="$(drift_field "$2" n)"; nn="${nn:--}"
    # v0.9.391：带上这段漂移属于哪套数据。chroot 行进表后，末行可能来自 chroot
    # 口径，不写明就会把「换数据」的差当成同一批数字在看。
    dt="$(drift_field "$2" data)"; dt="${dt:--}"
    if [ "$st" = "flat" ] || [ "$st" = "up" ] || [ "$st" = "down" ]; then
        dl="$(drift_field "$2" delta)"; ls="$(drift_field "$2" last)"
        printf '%s n %s data %s state %s delta %s last %s' "$1" "$nn" "$dt" "$st" "${dl:--}" "${ls:--}"
    else
        printf '%s n %s data %s state %s reason %s' "$1" "$nn" "$dt" "$st" "$rs"
    fi
}
DRIFT_SEG_LOCAL="$(drift_seg local "$DRIFT_LOCAL_OUT")"
DRIFT_SEG_CI="$(drift_seg ci "$DRIFT_CI_OUT")"
echo "GATE STATUS DRIFT | $DRIFT_SEG_LOCAL | $DRIFT_SEG_CI | tol ${DRIFT_TOL}% | window $DRIFT_WINDOW"

# 阈值：统一从 perf_thresholds.py 导出，禁止在脚本里再写一份默认值。
if ! THRESHOLD_SHELL="$(python3 -S scripts/perf_thresholds.py --config "$CFG" --shell 2>&1)"; then
    echo "GATE STATUS FAIL: 阈值配置不可用 | $THRESHOLD_SHELL" >&2
    exit 2
fi
eval "$THRESHOLD_SHELL"
# v0.9.375：有效模式同样走 lib_gate_mode.sh，快照才敢叫「CI 真会用的口径」。
# shellcheck source=scripts/lib_gate_mode.sh
. "$ROOT/scripts/lib_gate_mode.sh"
# --shell 不导出 host_min_samples（只有 gate-threshold 用），单独取一次。
HOST_MIN_SAMPLES="$(python3 -S scripts/perf_thresholds.py --config "$CFG" --get host_min_samples 2>/dev/null)"
HOST_MIN_SAMPLES="${HOST_MIN_SAMPLES:-1}"
# v0.9.376：group_min_samples 走 --shell（GROUP_MIN_SAMPLES），空配置时兜底 1。
GROUP_MIN_SAMPLES="${GROUP_MIN_SAMPLES:-1}"
echo "GATE STATUS THR | mode $(gate_effective_mode "$ENV_LABEL") | local-abs $LOCAL_ABS_MS | ci-abs $CI_ABS_MS | cap $CAP_MS | factor $RELATIVE_FACTOR | ratio-factor $RATIO_FACTOR | baseline-stat ${BASELINE_STAT:-median} | ratio-global $RATIO_GLOBAL_FALLBACK | host-min-samples $HOST_MIN_SAMPLES | group-min-samples $GROUP_MIN_SAMPLES | data ${PINYIN_IME_GATE_DATA:-host} | data-seed ${DATA_SEED:-host} | window $WINDOW | min-samples $MIN_SAMPLES | ci-mode ${CI_MODE:--}"

# baseline 判定直接复用 gate-threshold.py，禁止这里再实现一遍回退链。
RATIO_GLOBAL_ARGS=()
case "$RATIO_GLOBAL_FALLBACK" in 1|true|yes) RATIO_GLOBAL_ARGS=(--ratio-global) ;; esac
# v0.9.390：快照必须跟门禁用同一套数据口径。PINYIN_IME_GATE_DATA=chroot 时若这里
# 仍按 host 选基线，就会报出一个「数字很好看但不是实际会用的阈值」——快照失真比
# 没有快照更糟。同一口径下 seed 状态（seed-host/cpu-group）也会原样打出来。
DATA_ARGS=()
case "${PINYIN_IME_GATE_DATA:-host}" in
    chroot) DATA_ARGS=(--data chroot) ;;
esac
THRESH_ERR="$(mktemp)"
if ! THRESH_LINE="$(python3 -S scripts/gate-threshold.py \
        --env "$ENV_LABEL" --history "$HISTORY" \
        --cpu "${CPU_MODEL:-}" --cores "${CORES:-0}" --host "$HOST_FULL" \
        --abs "$LOCAL_ABS_MS" --abs-ci "$CI_ABS_MS" --cap "$CAP_MS" \
        --guard "$RELATIVE_GUARD_MS" --factor "$RELATIVE_FACTOR" \
        --ratio-factor "$RATIO_FACTOR" --window "$WINDOW" --min-samples "$MIN_SAMPLES" \
        --host-min-samples "$HOST_MIN_SAMPLES" --group-min-samples "$GROUP_MIN_SAMPLES" \
        --mode "$(gate_effective_mode "$ENV_LABEL")" \
        --batch-p50 "$BATCH_P50_MS" --batch-p95 "$BATCH_P95_MS" \
        --risk --budget "${RATIO_GLOBAL_ARGS[@]}" "${DATA_ARGS[@]}" 2>"$THRESH_ERR")"; then
    echo "GATE STATUS FAIL: baseline 判定失败 | $(cat "$THRESH_ERR")" >&2
    rm -f "$THRESH_ERR"
    exit 2
fi
# stdout 是 tab 分隔的定序字段（随 --spread/--risk/--budget 增减，墙龄恒在末位），
# stderr 是给人看的提示（GUARD / DATA SEED）。
# 以前这里用 `2>&1` 一起收，只要有任意一条提示，整行就被塞进字段里错位——
# v0.9.390 的 seed 行第一次真跑就撞上了。提示照常转给终端，绝不混进 THRESH_LINE。
if [ -s "$THRESH_ERR" ]; then cat "$THRESH_ERR" >&2; fi
rm -f "$THRESH_ERR"
IFS=$'\t' read -r THR MODE KEY_OK L_THR C_THR L_P95 C_P95 L_N C_N S_CPU S_CORES S_HOST MATCH L_P50 C_P50 BASELINE LEVEL BASELINE_N SP_N SP_MIN SP_P25 SP_MED SP_P75 SP_MAX SP_SINCE SP_UNTIL SP_AGE RK_OVER RK_PCT RK_WORST RK_STATE BD_SRC BD_N BD_B50 BD_P50 BD_HR50 BD_B95 BD_P95 BD_HR95 BD_STATE SP_MAXAGE <<< "$THRESH_LINE"
echo "GATE STATUS BASE | env $ENV_LABEL | mode $MODE | level $LEVEL | match $MATCH | baseline $BASELINE | baseline-n $BASELINE_N | local-n $L_N | ci-n $C_N | thr $THR | local-p50 $L_P50 | ci-p50 $C_P50 | host-key $KEY_OK"

# 分散度：这批 baseline 样本本身横跨多宽。ratio 容差是 15%，范围若接近或超过它，
# 说明同组不同实例的系统性偏移就能吃掉容差，fail 未必是回归。
SPREAD_RANGE="$(awk -v a="${SP_MIN:-0}" -v b="${SP_MAX:-0}" -v m="${SP_MED:-0}" \
    'BEGIN { if (m > 0 && b >= a) printf "%.1f", (b - a) / m * 100; else printf "0.0" }')"
# 新鲜度（v0.9.373）：baseline 不设过期，单条/很旧的样本会把阈值钉在另一台机器上。
# 例如 CI 坏宿主 n=1、样本三天前、还是全表最快的一条，ratio 就恒在 1.35 以上。
echo "GATE STATUS SPREAD | level $LEVEL | n ${SP_N:-0} | min ${SP_MIN:-0.000} | p25 ${SP_P25:-0.000} | med ${SP_MED:-0.000} | p75 ${SP_P75:-0.000} | max ${SP_MAX:-0.000} | range ${SPREAD_RANGE}% | since ${SP_SINCE:--} | until ${SP_UNTIL:--} | age ${SP_AGE:--}"

# 自伤率：把这批 baseline 样本套回本 env 的 thr，有几条自己就过不了。新宿主在
# history 里 0 条样本，首跑只能借这批分布，所以 over/n 就是首跑被判 fail 的经验概率；
# worst-margin = thr/max-1，负数表示历史最慢那条本就会被判 fail（尾部误判）。
echo "GATE STATUS RISK | level $LEVEL | n ${SP_N:-0} | thr $THR | over-thr ${RK_OVER:-0}/${SP_N:-0} ${RK_PCT:-0.0}% | max ${SP_MAX:-0.000} | worst-margin ${RK_WORST:-+0.0}% | state ${RK_STATE:-none}"

# cap 墙余量（v0.9.458）：thr 顶到 cap 时，ratio 门禁已退化成「固定 4.0 墙」，本机真余量
# 是「窗口最慢那条离 cap 还有多少」。0.9.457 实测 EPYC 7763 的 max 已到 3.933、离 4.0 只剩
# 1.7%，而 0.9.448 那次抖动是 4.171（越墙 4.3%）——这个数字必须出现在开工第一眼。
# 墙龄（v0.9.463）：wall 由窗口 max 定义，而 max 可能是一天前测的。0.9.462 实测 EPYC 7763
# 的 wall 1.7% 由 21.6 小时前的 3.933 撑着，最近 4 条只有 3.538~3.696（wall 7.6%）——
# 不标墙龄，开工第一眼就是为旧账加保险。字段来自 gate-threshold.py 的最后一个 tab 字段。
CAP_WALL_LINE="$(awk -v thr="${THR:-0}" -v cap="${CAP_MS:-0}" -v mx="${SP_MAX:-0}" -v ma="${SP_MAXAGE:-}" 'BEGIN{
  if (cap <= 0 || mx <= 0) exit 0;
  if (thr < cap - 0.0005) exit 0;
  w = (cap - mx) / cap * 100.0;
  age = (ma != "" && ma != "-") ? sprintf(" | 墙龄 %.1fh", ma + 0) : "";
  if (w >= 0) printf "GATE CAP WALL | thr %.3f 顶到 cap %.3f | 窗口 max %.3f | wall %.1f%%（再慢 %.1f%% 必红）%s", thr, cap, mx, w, w, age;
  else printf "GATE CAP WALL | thr %.3f 顶到 cap %.3f | 窗口 max %.3f | wall %.1f%%（已越墙 %.1f%%）%s", thr, cap, mx, w, -w, age;
}')"
[ -n "$CAP_WALL_LINE" ] && echo "$CAP_WALL_LINE"

# 档位（v0.9.468）：本机窗口里有几档。双峰机器（EPYC 9V45）在 green-only 基线下必红，
# 而在此之前「几档」只有红跑（ci-red-probe.sh）里看得见，开工第一眼看不到。
# 单独一次调用、只打一行，且**不能并进上面那条**（tab 行会被 stderr/多行污染）；
# 单档不打印——那等于什么都没多说，只给每次开工加一行噪音。
if [ "${GATE_STATUS_BANDS:-1}" = "1" ]; then
    BANDS_LINE="$(python3 -S scripts/gate-threshold.py --env "$ENV_LABEL" --history "$HISTORY" \
        --cpu "${CPU_MODEL:-}" --cores "${CORES:-0}" --host "$HOST_FULL" \
        --abs "$LOCAL_ABS_MS" --abs-ci "$CI_ABS_MS" --cap "$CAP_MS" \
        --ratio-factor "$RATIO_FACTOR" --mode "$(gate_effective_mode "$ENV_LABEL")" \
        --batch-p50 "$BATCH_P50_MS" --batch-p95 "$BATCH_P95_MS" \
        --risk "${RATIO_GLOBAL_ARGS[@]}" "${DATA_ARGS[@]}" --bands-line 2>/dev/null || true)"
    [ -n "$BANDS_LINE" ] && echo "$BANDS_LINE"
fi

# 连红（v0.9.469）：开工快照看得到 p95/thr，看不到「这台机器已经连续红了几次」。
# 9V45 曾 3 连红：同机第 2 次起的红不是「又变慢了」，而是基线还停在旧档（green-only 下不自愈），
# 重跑只会再红一次——这个事实必须在开工第一眼，否则「再跑一遍看看」就是白烧一次 CI。
# 与 BANDS 同一套路：单独一次调用、只收一行；默认只在当前连红 >=2 时打印
# （单次红是常态，占一行纯噪音）。PINYIN_IME_STREAK_MIN=1 可强制显示（排查用）。
# 过滤按 (cpu, host) 双键：history 里同名宿主 runnervmdxvd2 对应过 4 种 CPU，
# 只按 hostname 过滤会把别的机器的连红算到本机头上。
if [ "${GATE_STATUS_STREAK:-1}" = "1" ]; then
    STREAK_LINE="$(python3 -S scripts/gate-run-audit.py --env "$ENV_LABEL" --history "$HISTORY" \
        --data "${PINYIN_IME_GATE_DATA:-host}" --streak-line \
        --streak-min "${PINYIN_IME_STREAK_MIN:-2}" \
        --cpu "${CPU_MODEL:-}" --host "$HOST_FULL" 2>/dev/null || true)"
    [ -n "$STREAK_LINE" ] && echo "$STREAK_LINE"
fi

# batch 预算（v0.9.377）：gate-decode 除本 env abs 外还隐含卡 batch p50<=3.0、p95<=5.0，
# 这两条与 baseline 无关、不进 ratio，慢机器上会比 thr 更早判红（本机曾有
# p95 3.961<thr 4.000 却 gate=fail，真因 batch p50 3.156>3.0）。余量按本机 usable
# 样本中位算，本机没样本时退同 CPU/核数分组中位（src=group），首跑前也能预判。
echo "GATE STATUS BUDGET | src ${BD_SRC:-none} | n ${BD_N:-0} | p50 ${BD_P50:-0.000}/${BD_B50:-0.000} (${BD_HR50:-+0.0}%) | p95 ${BD_P95:-0.000}/${BD_B95:-0.000} (${BD_HR95:-+0.0}%) | state ${BD_STATE:-none}"

# 候选预算扫描（v0.9.378，可选）：单独一次调用，**不能并进上面那条 2>&1**——
# 那条命令的 stderr 会和 tab 行拼在一起被 read 吃掉。只在显式 GATE_STATUS_SWEEP=1 时跑，
# 因为它是「改配置前先看后果」的动作，不是每次开工都要看的常态。
if [ "${GATE_STATUS_SWEEP:-0}" = "1" ]; then
    python3 -S scripts/gate-threshold.py --env "$ENV_LABEL" --history "$HISTORY" \
        --cpu "${CPU_MODEL:-}" --cores "${CORES:-0}" --host "$HOST_FULL" \
        --abs "$LOCAL_ABS_MS" --abs-ci "$CI_ABS_MS" --cap "$CAP_MS" \
        --ratio-factor "$RATIO_FACTOR" --mode "$(gate_effective_mode "$ENV_LABEL")" \
        --batch-p50 "$BATCH_P50_MS" --budget-sweep >/dev/null || \
        echo "GATE STATUS SWEEP FAIL | 候选预算扫描失败" >&2
fi

# 结论行：一眼看出这轮能不能直接开跑。
if [ "${BD_STATE:-ok}" = "over" ]; then
    echo "GATE STATUS NOT-READY | batch 预算已超（state over）| 先查 p50/p95 是否被慢实例或配置顶住 | CLI $CLI_VER | baseline $LEVEL"
elif [ "$CLI_STATE" = "ok" ] && [ "$MODEL_STATE" != "fail" ]; then
    # v0.9.381：趋势停写不拦开工（它是遥测不是门禁），但必须在结论行末尾说出来，
    # 否则「READY 可直接采样」会把「趋势已经几天没长」盖掉——0.9.380 就是这么漏的。
    TREND_HINT=""
    [ "$TREND_STATE" != "ok" ] && TREND_HINT=" | trend $TREND_STATE（趋势表 stale，先查 run 是否没写盘）"
    # v0.9.385：本机漂移 up 只加提示，不翻 READY——变慢可能是实例漂移，不是回归，
    # 该由人决定要不要重跑，而不是让一句遥测把门禁关掉。
    case "$DRIFT_SEG_LOCAL" in
        *" state up "*) DRIFT_HINT=" | drift local up（同口径末行变慢，先看是不是换了实例）" ;;
        *) DRIFT_HINT="" ;;
    esac
    # v0.9.386：数据不同不拦开工（换发行版/自带 libime 都合法），但结论里说清楚，
    # 免得「READY 可直接采样」被读成「这次数字能和 CI/快照直接比」。
    DATA_HINT=""
    DATA_STATE="$(printf '%s' "$DATA_LINE" | sed -n 's/.*| state \([a-z]*\) .*/\1/p')"
    # v0.9.545：口径不同不是数据坏了。给出「要同源就设 chroot」这一条可执行出路，
    # 否则读到 mismatch 的人只会以为本机数据有问题，然后去折腾 libime 版本。
    [ "${DATA_STATE:-unknown}" != "ok" ] && DATA_HINT=" | data ${DATA_STATE:-unknown} mode $DATA_MODE（CLI 加载的 libime 与参考环境不同，性能不可直接对比；与 ci 样本同源采样设 PINYIN_IME_GATE_DATA=chroot；质量评测用 bash scripts/quality_check.py）"
    echo "GATE STATUS READY | CLI $CLI_VER = VERSION | baseline $LEVEL | 可直接采样$TREND_HINT$DRIFT_HINT$DATA_HINT"
else
    echo "GATE STATUS NOT-READY | cli $CLI_STATE | model $MODEL_STATE | 先跑 bash scripts/rebuild_gate_cli.sh"
fi

if [ "$STRICT" = "1" ] && { [ "$CLI_STATE" != "ok" ] || [ "$MODEL_STATE" = "fail" ]; }; then
    exit 3
fi
exit 0
