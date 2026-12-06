#!/bin/bash
# 自动同步 CI 的 perf-history artifact 到本地历史表。
# - 默认取当前分支最近一次 GitHub Actions run；
# - 下载 perf-history-<run>.tsv（zip）后调用 merge-history.sh；
# - 没有 artifact、artifact 已合并过都 exit 0；
# - --dry-run 只合并到临时副本，不改 bench/perf-history.tsv。
#
# 用法：
#   npm run history:sync
#   npm run history:sync -- --dry-run
#   scripts/history-sync.sh --run 47605751559
#   scripts/history-sync.sh --history /tmp/perf-history.tsv
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

REPO=""
RUN_ID=""
HISTORY="bench/perf-history.tsv"
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --run) RUN_ID="${2:-}"; shift 2 ;;
    --history) HISTORY="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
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
    exit 0
  fi
fi

artifacts_json="$TMP/artifacts.json"
api "https://api.github.com/repos/${REPO}/actions/runs/${RUN_ID}/artifacts?per_page=100" >"$artifacts_json"
read -r ART_ID ART_NAME ART_URL <<<"$(python3 - "$artifacts_json" "$RUN_ID" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
want = f"perf-history-{sys.argv[2]}"
for a in d.get("artifacts", []):
    name = a.get("name", "")
    if name in (want, want + ".tsv") and not a.get("expired"):
        print(a["id"], name, a["archive_download_url"])
        break
PY
)"
if [ -z "${ART_ID:-}" ]; then
  echo "HISTORY SYNC | run ${RUN_ID} | no artifact | rows +0 / dup 0"
  exit 0
fi

curl -fsSL -H "Authorization: token $TOKEN" "$ART_URL" -o "$TMP/artifact.zip"
mkdir -p "$TMP/artifact"
unzip -q "$TMP/artifact.zip" -d "$TMP/artifact"
ART_TSV="$(find "$TMP/artifact" -type f -name '*.tsv' | head -n 1)"
if [ -z "$ART_TSV" ]; then
  echo "HISTORY SYNC | run ${RUN_ID} | bad artifact | rows +0 / dup 0"
  exit 0
fi

WORK_HISTORY="$HISTORY"
if [ "$DRY_RUN" = "1" ]; then
  cp "$HISTORY" "$TMP/history.tsv"
  WORK_HISTORY="$TMP/history.tsv"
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
prefix="HISTORY SYNC"
[ "$DRY_RUN" = "1" ] && prefix="HISTORY SYNC DRY-RUN"
echo "${prefix} | run ${RUN_ID} | artifact ${ART_NAME} | rows +${ADDED} / dup ${DUP} | total ${TOTAL}"
