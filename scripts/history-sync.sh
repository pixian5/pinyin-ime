#!/bin/bash
# 自动同步 CI 的 perf artifact 到本地两张表：
# - perf-history-<run>.tsv → bench/perf-history.tsv（宿主历史；可含同 run 多条同宿行）
# - perf-trend-ci-<run>.tsv → bench/perf-trend-ci.tsv（CI 3 次 fast-pass 趋势）
# 本机 10 次稳定趋势 bench/perf-trend.tsv 不接受 CI 行，避免混采样次数。
# - 默认取当前分支最近一次 GitHub Actions run；
# - 没有 artifact、artifact 已合并过都 exit 0；
# - --dry-run 只合并到临时副本，不改两张表。
#
# 用法：
#   npm run history:sync
#   npm run history:sync -- --dry-run
#   scripts/history-sync.sh --run 47605751559
#   scripts/history-sync.sh --history /tmp/perf-history.tsv --trend /tmp/perf-trend-ci.tsv
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

REPO=""
RUN_ID=""
HISTORY="bench/perf-history.tsv"
TREND="bench/perf-trend-ci.tsv"
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --run) RUN_ID="${2:-}"; shift 2 ;;
    --history) HISTORY="${2:-}"; shift 2 ;;
    --trend) TREND="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help)
      sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "history-sync: unknown arg: $1" >&2; exit 2 ;;
  esac
done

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
