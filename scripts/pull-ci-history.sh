#!/bin/bash
# v0.9.379：补齐 CI 历史的「追赶」入口。
#
# 背景：`scripts/history-sync.sh`（`npm run history:sync`）一次只同步**最近一次** run，
# 于是断了几轮以后没人会去逐个 `--run` 补，仓库里 `env=ci` 长期停在 17 行，
# `--budget-sweep --env ci` 因此没有解释力。本脚本只做「挑 run id + 循环调用」，
# 下载/合并/去重全部复用 history-sync.sh，不复制第二份合并逻辑。
#
# 用法：
#   scripts/pull-ci-history.sh                  # 最近 5 次已完成的 run
#   scripts/pull-ci-history.sh --limit 10       # 最近 10 次
#   scripts/pull-ci-history.sh --limit 20 --dry-run
#   scripts/pull-ci-history.sh --runs 48642444152,48620253557
#   scripts/pull-ci-history.sh --limit 3 --history /tmp/h.tsv --trend /tmp/t.tsv
#
# 汇总行（stdout）：CI PULL | runs N | ok K | skip S | fail F
# 逐 run 明细与 history-sync 的输出都走 stderr。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

REPO="pixian5/pinyin-ime"
LIMIT=5
RUNS=""
HISTORY=""
TREND=""
DRY=0

usage() {
  echo "用法："
  echo "  scripts/pull-ci-history.sh [--repo owner/name] [--limit N] [--dry-run] [--history PATH] [--trend PATH]"
  echo "  scripts/pull-ci-history.sh --runs id1,id2[,...] [--dry-run] [--history PATH] [--trend PATH]"
  cat <<'TXT'

选项：
  --repo owner/name   仓库（默认 pixian5/pinyin-ime，仅在列 run 时用到）
  --limit N           最近 N 次已完成的 run（默认 5，1–100）
  --runs LIST         显式 run id 列表（逗号分隔），跳过列 run 的网络请求
  --history PATH      透传给 history-sync.sh
  --trend PATH        透传给 history-sync.sh
  --dry-run           透传 --dry-run：只合并到临时副本，不改两张表
  -h, --help          显示本帮助
TXT
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:?--repo 需要值}"; shift 2 ;;
    --limit) LIMIT="${2:?--limit 需要值}"; shift 2 ;;
    --runs) RUNS="${2:?--runs 需要值}"; shift 2 ;;
    --history) HISTORY="${2:?--history 需要值}"; shift 2 ;;
    --trend) TREND="${2:?--trend 需要值}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "CI PULL FAIL: 未知参数 $1" >&2; exit 2 ;;
  esac
done

case "$LIMIT" in
  ''|*[!0-9]*) echo "CI PULL FAIL: --limit 必须是整数（得到 $LIMIT）" >&2; exit 2 ;;
esac
if [ "$LIMIT" -lt 1 ] || [ "$LIMIT" -gt 100 ]; then
  echo "CI PULL FAIL: --limit 必须在 1–100 之间（得到 $LIMIT）" >&2
  exit 2
fi
if [ ! -f "$ROOT/scripts/history-sync.sh" ]; then
  echo "CI PULL FAIL: 缺少 scripts/history-sync.sh" >&2
  exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ -z "$RUNS" ]; then
  TOKEN="${GITHUB_TOKEN:-}"
  if [ -z "$TOKEN" ]; then
    TOKEN="$(python3 - "$HOME/.git-credentials" <<'PY'
import re
import sys
from pathlib import Path
p = Path(sys.argv[1])
if not p.exists():
    raise SystemExit(0)
s = p.read_text(encoding="utf-8", errors="replace")
m = re.search(r"https://x-access-token:([^@]+)@github\.com", s) or re.search(
    r"https://[^:/@]+:([^@]+)@github\.com", s
)
print(m.group(1) if m else "")
PY
)"
  fi
  if [ -z "$TOKEN" ]; then
    echo "CI PULL FAIL: 无 GitHub token（设 GITHUB_TOKEN，或在 ~/.git-credentials 配 x-access-token）" >&2
    exit 2
  fi
  curl -sS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$REPO/actions/runs?status=completed&per_page=$LIMIT" > "$TMP/runs.json"
  python3 - "$TMP/runs.json" "$LIMIT" > "$TMP/runs.txt" <<'PY'
import json
import sys
from pathlib import Path
p = Path(sys.argv[1])
limit = int(sys.argv[2])
try:
    js = json.loads(p.read_text(encoding="utf-8", errors="replace"))
except Exception as exc:  # noqa: BLE001
    print(f"CI PULL FAIL: runs.json 不是合法 JSON（{exc}）", file=sys.stderr)
    raise SystemExit(2)
if "workflow_runs" not in js:
    print(f"CI PULL FAIL: GitHub 返回错误：{js.get('message', '未知')}", file=sys.stderr)
    raise SystemExit(2)
for run in js["workflow_runs"][:limit]:
    print(run["id"])
PY
  mapfile -t RUN_IDS < "$TMP/runs.txt"
else
  IFS=',' read -r -a RUN_IDS <<< "$RUNS"
fi

if [ "${#RUN_IDS[@]}" -eq 0 ]; then
  echo "CI PULL FAIL: 没有可处理的 run" >&2
  exit 2
fi
for id in "${RUN_IDS[@]}"; do
  id="$(printf '%s' "$id" | tr -d '[:space:]')"
  case "$id" in
    ''|*[!0-9]*) echo "CI PULL FAIL: run id 非法：'$id'" >&2; exit 2 ;;
  esac
done

OK=0
SKIP=0
FAILED=0
for id in "${RUN_IDS[@]}"; do
  id="$(printf '%s' "$id" | tr -d '[:space:]')"
  extra=()
  [ "$DRY" -eq 1 ] && extra+=(--dry-run)
  [ -n "$HISTORY" ] && extra+=(--history "$HISTORY")
  [ -n "$TREND" ] && extra+=(--trend "$TREND")
  rc=0
  out="$(bash scripts/history-sync.sh --repo "$REPO" --run "$id" ${extra[@]+"${extra[@]}"} 2>&1)" || rc=$?
  printf '%s\n' "$out" >&2
  if [ "$rc" -eq 0 ]; then
    # v0.9.423：趋势被守卫跳过不代表历史没入库。先看实际 added 数，
    # 只有 history 与 trend 都是 +0 才记 skip，避免「rows +2」被算成整 run 跳过。
    if printf '%s' "$out" | grep -qE 'rows \+[1-9]|added [1-9]'; then
      OK=$((OK + 1))
      echo "CI PULL | run $id | ok" >&2
    elif printf '%s' "$out" | grep -q 'skip'; then
      SKIP=$((SKIP + 1))
      echo "CI PULL | run $id | skip" >&2
    else
      OK=$((OK + 1))
      echo "CI PULL | run $id | ok" >&2
    fi
  else
    FAILED=$((FAILED + 1))
    echo "CI PULL | run $id | fail rc=$rc" >&2
  fi
done

echo "CI PULL | runs ${#RUN_IDS[@]} | ok $OK | skip $SKIP | fail $FAILED"
if [ "$OK" -eq 0 ] && [ "$FAILED" -gt 0 ]; then
  exit 1
fi
