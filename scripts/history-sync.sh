#!/bin/bash
# 自动同步 CI 的 perf artifact 到本地表/取证目录：
# - perf-history-<run>.tsv → bench/perf-history.tsv（宿主历史；可含同 run 多条同宿行）
# - perf-trend-ci-<run>.tsv → bench/perf-trend-ci.tsv（CI 3 次 fast-pass 趋势）
# - perf-repeat-<run>-a<attempt>.tsv → bench/repeat/（0.9.425：逐次重复完整分布）
# 本机 10 次稳定趋势 bench/perf-trend.tsv 不接受 CI 行，避免混采样次数。
# - 默认取当前分支最近一次 GitHub Actions run；
# - 没有 artifact、artifact 已合并过都 exit 0；
# - --dry-run 只合并到临时副本，不改表/不落 sidecar。
#
# 用法：
#   npm run history:sync
#   npm run history:sync -- --dry-run
#   scripts/history-sync.sh --run 47605751559
#   scripts/history-sync.sh --history /tmp/perf-history.tsv --trend /tmp/perf-trend-ci.tsv
#   scripts/history-sync.sh --repeat-dir /tmp/repeat
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

REPO=""
RUN_ID=""
HISTORY="bench/perf-history.tsv"
TREND="bench/perf-trend-ci.tsv"
REPEAT_DIR="bench/repeat"
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --run) RUN_ID="${2:-}"; shift 2 ;;
    --history) HISTORY="${2:-}"; shift 2 ;;
    --trend) TREND="${2:-}"; shift 2 ;;
    --repeat-dir) REPEAT_DIR="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help)
      sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "history-sync: unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$REPEAT_DIR" ]; then
  echo "history-sync: --repeat-dir 不能为空" >&2
  exit 2
fi

if [ -z "$REPO" ]; then
  remote="${HISTORY_SYNC_REMOTE:-origin}"
  url="$(git remote get-url "$remote" 2>/dev/null || true)"
  case "$url" in
    https://github.com/*) REPO="${url#https://github.com/}"; REPO="${REPO%.git}" ;;
    git@github.com:*) REPO="${url#git@github.com:}"; REPO="${REPO%.git}" ;;
    *) echo "history-sync: cannot infer GitHub repo from remote '$remote': $url" >&2; exit 2 ;;
  esac
fi

TOKEN="${HISTORY_SYNC_TOKEN:-${GH_TOKEN:-}}"
if [ -z "$TOKEN" ]; then
  cred="$(printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null || true)"
  TOKEN="$(printf '%s\n' "$cred" | sed -n 's/^password=//p' | head -n 1)"
fi
if [ -z "$TOKEN" ]; then
  echo "history-sync: no GitHub token (set GH_TOKEN or configure git credential)" >&2
  exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
api() {
  curl -fsS -H "Authorization: token $TOKEN" \
    -H 'Accept: application/vnd.github+json' "$1"
}
branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"

if [ -z "$RUN_ID" ]; then
  runs_json="$TMP/runs.json"
  api "https://api.github.com/repos/${REPO}/actions/runs?branch=${branch}&per_page=1" >"$runs_json"
  RUN_ID="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print((d.get("workflow_runs") or [{}])[0].get("id",""))' "$runs_json")"
  if [ -z "$RUN_ID" ]; then
    echo "HISTORY SYNC | run none | no run | rows +0 / dup 0"
    echo "TREND SYNC | run none | no run | added 0"
    exit 0
  fi
fi

artifacts_json="$TMP/artifacts.json"
api "https://api.github.com/repos/${REPO}/actions/runs/${RUN_ID}/artifacts?per_page=100" >"$artifacts_json"

# 按 artifact 名前缀查询，返回 "<id> <name> <archive_download_url>"；没有则空。
find_artifact() {
  local want="$1"
  python3 - "$artifacts_json" "$want" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
want = sys.argv[2]
for a in d.get("artifacts", []):
    name = a.get("name", "")
    if name in (want, want + ".tsv") and not a.get("expired"):
        print(a["id"], name, a["archive_download_url"])
        break
PY
}

# 列出同一 run 的某个 artifact 基名：兼容旧单份 <base>.tsv 与新 <base>-a<attempt>.tsv。
list_attempt_artifacts() {
  local base="$1"
  python3 - "$artifacts_json" "$base" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
base = sys.argv[2]
rows = []
for a in d.get("artifacts", []):
    name = a.get("name", "")
    if a.get("expired"):
        continue
    ok = name in (base, base + ".tsv")
    if name.startswith(base + "-a") and name.endswith(".tsv"):
        tail = name[len(base + "-a"):-4]
        ok = tail.isdigit()
    if ok:
        rows.append((name, a["id"], a["archive_download_url"]))
for name, aid, url in sorted(rows):
    print(aid, name, url)
PY
}

list_history_artifacts() {
  list_attempt_artifacts "perf-history-$1"
}

list_trend_artifacts() {
  list_attempt_artifacts "perf-trend-ci-$1"
}

list_repeat_artifacts() {
  list_attempt_artifacts "perf-repeat-$1"
}

download_artifact() {
  local url="$1" zip="$2" dir="$3"
  curl -fsSL -H "Authorization: token $TOKEN" "$url" -o "$zip"
  mkdir -p "$dir"
  unzip -q "$zip" -d "$dir"
  find "$dir" -type f -name '*.tsv' | head -n 1
}

# ---- perf history ----
HISTORY_OK_ROWS=0
declare -A HISTORY_OK_BY_ATTEMPT=()
declare -A HISTORY_ROWS_BY_ATTEMPT=()
WORK_HISTORY="$HISTORY"
if [ "$DRY_RUN" = "1" ]; then
  cp "$HISTORY" "$TMP/history.tsv"
  WORK_HISTORY="$TMP/history.tsv"
fi
mapfile -t HIST_ARTS < <(list_history_artifacts "$RUN_ID")
if [ "${#HIST_ARTS[@]}" -eq 0 ]; then
  echo "HISTORY SYNC | run ${RUN_ID} | no artifact | rows +0 / dup 0"
else
  TOTAL_ADDED=0
  TOTAL_DUP=0
  TOTAL_ROWS=0
  LAST_TOTAL=""
  prefix="HISTORY SYNC"
  [ "$DRY_RUN" = "1" ] && prefix="HISTORY SYNC DRY-RUN"
  for art in "${HIST_ARTS[@]}"; do
    read -r ART_ID ART_NAME ART_URL <<<"$art"
    ART_TSV="$(download_artifact "$ART_URL" "$TMP/history-${ART_ID}.zip" "$TMP/history-${ART_ID}")"
    if [ -z "$ART_TSV" ]; then
      echo "${prefix} | run ${RUN_ID} | artifact ${ART_NAME} | bad artifact | rows +0 / dup 0"
      continue
    fi
    ART_OK="$(awk -F'\t' 'NR==1 {for (i=1;i<=NF;i++) if ($i=="gate") g=i; next} g && $g=="ok" {n++} END {print n+0}' "$ART_TSV")"
    HISTORY_OK_ROWS=$((HISTORY_OK_ROWS + ART_OK))
    ART_ATTEMPT="$(printf '%s' "$ART_NAME" | sed -nE 's/.*-a([0-9]+)[.]tsv$/\1/p')"
    if [ -n "$ART_ATTEMPT" ]; then
      HISTORY_OK_BY_ATTEMPT["$ART_ATTEMPT"]=$(( ${HISTORY_OK_BY_ATTEMPT["$ART_ATTEMPT"]:-0} + ART_OK ))
    fi
    MERGE_OUT="$(bash scripts/merge-history.sh "$ART_TSV" --history "$WORK_HISTORY")"
    ADDED="$(printf '%s\n' "$MERGE_OUT" | sed -n 's/.*| added \([0-9][0-9]*\) |.*/\1/p' | tail -n 1)"
    TOTAL="$(printf '%s\n' "$MERGE_OUT" | sed -n 's/.*| total \([0-9][0-9]*\) |.*/\1/p' | tail -n 1)"
    if [ -z "$ADDED" ] || [ -z "$TOTAL" ]; then
      echo "history-sync: cannot parse merge output: $MERGE_OUT" >&2
      exit 2
    fi
    ART_ROWS="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$ART_TSV")"
    if [ -n "$ART_ATTEMPT" ]; then
      HISTORY_ROWS_BY_ATTEMPT["$ART_ATTEMPT"]=$(( ${HISTORY_ROWS_BY_ATTEMPT["$ART_ATTEMPT"]:-0} + ART_ROWS ))
    fi
    DUP=$((ART_ROWS - ADDED))
    [ "$DUP" -lt 0 ] && DUP=0
    TOTAL_ADDED=$((TOTAL_ADDED + ADDED))
    TOTAL_DUP=$((TOTAL_DUP + DUP))
    TOTAL_ROWS=$((TOTAL_ROWS + ART_ROWS))
    LAST_TOTAL="$TOTAL"
    echo "${prefix} | run ${RUN_ID} | artifact ${ART_NAME} | rows +${ADDED} / dup ${DUP} | total ${TOTAL}"
  done
  if [ "${#HIST_ARTS[@]}" -gt 1 ]; then
    echo "${prefix} | run ${RUN_ID} | attempts ${#HIST_ARTS[@]} | rows +${TOTAL_ADDED} / dup ${TOTAL_DUP} | artifact-rows ${TOTAL_ROWS} | total ${LAST_TOTAL:-0}"
  fi
fi

# ---- repeat sidecar ----

# v0.9.430：已存在 sidecar 不盲跳，按生产端契约复验；坏文件删除后重拉。
repeat_sidecar_ok() {
  local file="$1" run="$2" attempt="$3" ver
  [ "$attempt" != "-" ] || return 1
  ver="$(awk -F'\t' 'NR==2 {print $2}' "$file" 2>/dev/null || true)"
  [ -n "$ver" ] || return 1
  python3 "$ROOT/scripts/check_repeat_sidecar.py" --file "$file" \
    --run "$run" --attempt "$attempt" --version "$ver" >/dev/null 2>&1
}

# 0.9.425：sidecar 必须在趋势守卫提前退之前落盘。全红 run 没有任何 gate=ok，
# 恰好是 sidecar 最有用的时候；若放在趋势段之后，history-sync 会提前 exit 0。
mapfile -t REPEAT_ARTS < <(list_repeat_artifacts "$RUN_ID")
if [ "${#REPEAT_ARTS[@]}" -eq 0 ]; then
  echo "REPEAT SYNC | run ${RUN_ID} | no artifact | files +0"
else
  REP_SAVED=0
  REP_SKIP=0
  REP_FAILED=0
  REP_ROWS_TOTAL=0
  REP_OK_TOTAL=0
  REP_FAIL_TOTAL=0
  prefix="REPEAT SYNC"
  [ "$DRY_RUN" = "1" ] && prefix="REPEAT SYNC DRY-RUN"
  for art in "${REPEAT_ARTS[@]}"; do
    read -r REP_ID REP_NAME REP_URL <<<"$art"
    REP_ATTEMPT="$(printf '%s' "$REP_NAME" | sed -nE 's/.*-a([0-9]+)[.]tsv$/\1/p')"
    [ -n "$REP_ATTEMPT" ] || REP_ATTEMPT="-"
    TARGET="$REPEAT_DIR/$REP_NAME"
    if [ -f "$TARGET" ]; then
      if repeat_sidecar_ok "$TARGET" "$RUN_ID" "$REP_ATTEMPT"; then
        echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | skip exists"
        REP_SKIP=$((REP_SKIP + 1))
        continue
      fi
      if [ "$DRY_RUN" = "1" ]; then
        echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | dry | replace bad exists"
        continue
      fi
      # v0.9.433：先不删除坏文件。下载/校验失败时它仍是唯一证据，成功落盘后
      # 才由下面的 cp+mv 原子覆盖；失败则原样保留，下一轮继续尝试替换。
      echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | replace bad exists"
    fi
    if [ "$DRY_RUN" = "1" ]; then
      echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | dry | 将下载"
      continue
    fi
    REP_TSV="$(download_artifact "$REP_URL" "$TMP/repeat-${REP_ID}.zip" "$TMP/repeat-${REP_ID}")"
    if [ -z "$REP_TSV" ]; then
      echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | bad artifact"
      REP_FAILED=$((REP_FAILED + 1))
      continue
    fi
    if ! python3 - "$REP_TSV" "$RUN_ID" "$REP_ATTEMPT" <<'PY'
import sys
from pathlib import Path
path, run_id, attempt = sys.argv[1], sys.argv[2], sys.argv[3]
lines = [ln.rstrip("\n") for ln in Path(path).read_text(encoding="utf-8").splitlines() if ln.strip()]
if len(lines) < 2:
    print("repeat sidecar 没有数据行", file=sys.stderr)
    raise SystemExit(1)
header = lines[0].split("\t")
hmap = {name: i for i, name in enumerate(header)}
need = {"p95_ms", "run_id", "run_attempt", "gate"}
if not need.issubset(hmap):
    print(f"repeat sidecar 缺列 {sorted(need - set(hmap))}", file=sys.stderr)
    raise SystemExit(1)
for i, line in enumerate(lines[1:], 2):
    row = line.split("\t")
    if len(row) != len(header):
        print(f"repeat sidecar 第 {i} 行宽度不一致", file=sys.stderr)
        raise SystemExit(1)
    if row[hmap["run_id"]] != run_id:
        print(f"repeat sidecar 第 {i} 行 run_id={row[hmap['run_id']]} 与 artifact {run_id} 不符", file=sys.stderr)
        raise SystemExit(1)
    if attempt != "-" and row[hmap["run_attempt"]] != attempt:
        print(f"repeat sidecar 第 {i} 行 run_attempt={row[hmap['run_attempt']]} 与 artifact a{attempt} 不符", file=sys.stderr)
        raise SystemExit(1)
PY
    then
      echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | bad schema"
      REP_FAILED=$((REP_FAILED + 1))
      continue
    fi
    REP_ROWS="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REP_TSV")"
    REP_OK="$(awk -F'\t' 'NR>1 && NF>=16 && tolower($16)=="ok" {n++} END{print n+0}' "$REP_TSV")"
    REP_FAIL="$(awk -F'\t' 'NR>1 && NF>=16 && tolower($16)=="fail" {n++} END{print n+0}' "$REP_TSV")"
    HIST_N="${HISTORY_ROWS_BY_ATTEMPT[$REP_ATTEMPT]:-0}"
    SHADOW=$((REP_ROWS - HIST_N))
    [ "$SHADOW" -lt 0 ] && SHADOW=0
    mkdir -p "$REPEAT_DIR"
    cp "$REP_TSV" "$TARGET.part"
    mv "$TARGET.part" "$TARGET"
    REP_SAVED=$((REP_SAVED + 1))
    REP_ROWS_TOTAL=$((REP_ROWS_TOTAL + REP_ROWS))
    REP_OK_TOTAL=$((REP_OK_TOTAL + REP_OK))
    REP_FAIL_TOTAL=$((REP_FAIL_TOTAL + REP_FAIL))
    echo "${prefix} | run ${RUN_ID} | artifact ${REP_NAME} | rows ${REP_ROWS} | ok ${REP_OK} | fail ${REP_FAIL} | history ${HIST_N} | shadow ${SHADOW} | saved"
  done
  if [ "${#REPEAT_ARTS[@]}" -gt 1 ]; then
    if [ "$DRY_RUN" = "1" ]; then
      echo "${prefix} | run ${RUN_ID} | attempts ${#REPEAT_ARTS[@]} | dry ${#REPEAT_ARTS[@]}"
    else
      echo "${prefix} | run ${RUN_ID} | attempts ${#REPEAT_ARTS[@]} | rows ${REP_ROWS_TOTAL} | ok ${REP_OK_TOTAL} | fail ${REP_FAIL_TOTAL} | saved ${REP_SAVED} | skip ${REP_SKIP} | failed ${REP_FAILED}"
    fi
  fi
fi

# ---- CI trend ----
# v0.9.423：失败 job 的绿色趋势不得回捡。0.9.421 已阻止 gate-repeat 再写趋势，
# 但历史失败 run 的 artifact 里仍可能留着一条 gate=ok 的绿色行；只按 artifact
# 名字合并会把旧污染重新灌进健康曲线。历史样本里没有任何 gate=ok 就不合并趋势。
if [ "$HISTORY_OK_ROWS" -eq 0 ]; then
  echo "TREND SYNC | run ${RUN_ID} | skip | 无 gate=ok 历史样本（失败 job 不写绿色趋势）"
  exit 0
fi
WORK_TREND="$TREND"
if [ "$DRY_RUN" = "1" ]; then
  : > "$TMP/trend.tsv"
  WORK_TREND="$TMP/trend.tsv"
fi
mapfile -t TREND_ARTS < <(list_trend_artifacts "$RUN_ID")
if [ "${#TREND_ARTS[@]}" -eq 0 ]; then
  echo "TREND SYNC | run ${RUN_ID} | no artifact | added 0"
else
  TOTAL_ADDED=0
  TOTAL_DUP=0
  TOTAL_ROWS=0
  LAST_TOTAL=""
  prefix="TREND SYNC"
  [ "$DRY_RUN" = "1" ] && prefix="TREND SYNC DRY-RUN"
  for art in "${TREND_ARTS[@]}"; do
    read -r TREND_ID TREND_NAME TREND_URL <<<"$art"
    TREND_ATTEMPT="$(printf '%s' "$TREND_NAME" | sed -nE 's/.*-a([0-9]+)[.]tsv$/\1/p')"
    if [ -n "$TREND_ATTEMPT" ] && [ "${HISTORY_OK_BY_ATTEMPT[$TREND_ATTEMPT]:-0}" -eq 0 ]; then
      echo "${prefix} | run ${RUN_ID} | artifact ${TREND_NAME} | skip | a${TREND_ATTEMPT} 无 gate=ok 历史样本（失败 job 不写绿色趋势）"
      continue
    fi
    TREND_TSV="$(download_artifact "$TREND_URL" "$TMP/trend-${TREND_ID}.zip" "$TMP/trend-${TREND_ID}")"
    if [ -z "$TREND_TSV" ]; then
      echo "${prefix} | run ${RUN_ID} | artifact ${TREND_NAME} | bad artifact | added 0"
      continue
    fi
    TREND_OUT="$(python3 scripts/perf_trend.py --trend "$WORK_TREND" --merge "$TREND_TSV")"
    TREND_ADDED="$(printf '%s\n' "$TREND_OUT" | sed -n 's/.*| added \([0-9][0-9]*\) | total .*/\1/p' | tail -n 1)"
    TREND_TOTAL="$(printf '%s\n' "$TREND_OUT" | sed -n 's/.*| added [0-9][0-9]* | total \([0-9][0-9]*\).*/\1/p' | tail -n 1)"
    if [ -z "$TREND_ADDED" ] || [ -z "$TREND_TOTAL" ]; then
      echo "history-sync: cannot parse trend output: $TREND_OUT" >&2
      exit 2
    fi
    TREND_ROWS="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$TREND_TSV")"
    TREND_DUP=$((TREND_ROWS - TREND_ADDED))
    [ "$TREND_DUP" -lt 0 ] && TREND_DUP=0
    TOTAL_ADDED=$((TOTAL_ADDED + TREND_ADDED))
    TOTAL_DUP=$((TOTAL_DUP + TREND_DUP))
    TOTAL_ROWS=$((TOTAL_ROWS + TREND_ROWS))
    LAST_TOTAL="$TREND_TOTAL"
    echo "${prefix} | run ${RUN_ID} | artifact ${TREND_NAME} | added ${TREND_ADDED} / dup ${TREND_DUP} | total ${TREND_TOTAL}"
  done
  if [ "${#TREND_ARTS[@]}" -gt 1 ]; then
    echo "${prefix} | run ${RUN_ID} | attempts ${#TREND_ARTS[@]} | added ${TOTAL_ADDED} / dup ${TOTAL_DUP} | artifact-rows ${TOTAL_ROWS} | total ${LAST_TOTAL:-0}"
  fi
fi
