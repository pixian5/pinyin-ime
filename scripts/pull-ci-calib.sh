#!/bin/bash
# v0.9.404：把 CI 的 perf-calib-<run>.tsv 标定 artifact 拉进 bench/calib/（取数入口）。
#
# 背景：0.9.402 起 ci.yml 每次 run 都在 Decode gate 前后跑固定微基准，并上传
# `perf-calib-${GITHUB_RUN_ID}.tsv`；0.9.403 又给 history 补了第 19 列 run_id，
# 让「同 run 的 4 条 gate p95」和「这次 run 的探针值」可以精确配对。
# 但探针值此前只停在 Actions 页面——想用就得手工点网页下载，等于没人消费。
# 本脚本是这条链的取数入口：按 run id 或最近 N 个已完成 run 下载并解出 TSV，
# 幂等（目标文件已存在即跳过），不写 history、不动趋势表。
# v0.9.412 起 artifact 名为 perf-calib-<run>-a<attempt>.tsv；同一 run 重跑的两份
# 会逐一落盘，不再「只取第一份」导致 a2 覆盖/丢失。
# v0.9.438：下载后统一走 check_calib_snapshot.py 契约校验；已存在文件先复验，
# 坏文件走 replace bad exists（下载失败时原文件保留）。
#
# 用法：
#   scripts/pull-ci-calib.sh --runs 48956354482,48963535483
#   scripts/pull-ci-calib.sh --limit 5
#   scripts/pull-ci-calib.sh --limit 5 --dry-run
# 退出码：0 正常（含全部跳过）；2 参数/令牌错误；3 有 run 下载或解包失败。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="pixian5/pinyin-ime"
DEST="$ROOT/bench/calib"
CHECKER="$ROOT/scripts/check_calib_snapshot.py"
LIMIT=5
RUNS=""
DRY=0

usage() {
  cat <<'TXT'
用法：scripts/pull-ci-calib.sh [选项]

选项：
  --repo owner/name   仓库（默认 pixian5/pinyin-ime，仅在列 run 时用到）
  --limit N           最近 N 次已完成的 run（默认 5，1–100）
  --runs LIST         显式 run id 列表（逗号分隔），跳过列 run 的网络请求
  --dest DIR          标定 TSV 落盘目录（默认 bench/calib）
  --dry-run           只打印将要做什么，不下载
  -h, --help          显示本帮助

输出：
  CALIB PULL | run <id> | ok | <file> | <N> 行
  CALIB PULL | run <id> | skip exists / skip no artifact
  CALIB PULL | done <ok> | skip <n> | fail <n> | dest <dir>
TXT
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:?--repo 需要值}"; shift 2 ;;
    --limit) LIMIT="${2:?--limit 需要值}"; shift 2 ;;
    --runs) RUNS="${2:?--runs 需要值}"; shift 2 ;;
    --dest) DEST="${2:?--dest 需要值}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "CALIB PULL FAIL: 未知参数 $1" >&2; exit 2 ;;
  esac
done

case "$LIMIT" in
  ''|*[!0-9]*) echo "CALIB PULL FAIL: --limit 必须是整数（得到 $LIMIT）" >&2; exit 2 ;;
esac
if [ "$LIMIT" -lt 1 ] || [ "$LIMIT" -gt 100 ]; then
  echo "CALIB PULL FAIL: --limit 必须在 1–100 之间（得到 $LIMIT）" >&2
  exit 2
fi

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
  echo "CALIB PULL FAIL: 无 GitHub token（设 GITHUB_TOKEN，或在 ~/.git-credentials 配 x-access-token）" >&2
  exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$DEST"

if [ -z "$RUNS" ]; then
  curl -sS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$REPO/actions/runs?status=completed&per_page=$LIMIT" > "$TMP/runs.json"
  if ! RUNS="$(python3 - "$TMP/runs.json" "$LIMIT" <<'PY'
import json
import sys
from pathlib import Path
p = Path(sys.argv[1])
limit = int(sys.argv[2])
try:
    js = json.loads(p.read_text(encoding="utf-8", errors="replace"))
except Exception as exc:  # noqa: BLE001
    print(f"CALIB PULL FAIL: runs.json 不是合法 JSON（{exc}）", file=sys.stderr)
    raise SystemExit(2)
if "workflow_runs" not in js:
    print(f"CALIB PULL FAIL: GitHub 返回错误：{js.get('message', '未知')}", file=sys.stderr)
    raise SystemExit(2)
print(",".join(str(run["id"]) for run in js["workflow_runs"][:limit]))
PY
)"; then
    exit 2
  fi
  if [ -z "$RUNS" ]; then
    echo "CALIB PULL FAIL: 没有可处理的 run" >&2
    exit 2
  fi
fi

ok=0
skip=0
failn=0

download_artifact() {
  # $1=run id  $2=archive url  $3=目标文件
  local id="$1" url="$2" target="$3"
  local key
  key="$(basename "$target" .tsv)"
  local zip="$TMP/$key.zip" out="$TMP/$key.out"
  rm -rf "$out"
  mkdir -p "$out"
  curl -sS -L -H "Authorization: Bearer $TOKEN" "$url" -o "$zip"
  # 不依赖 unzip 命令（GitHub runner 上不一定装）；python3 是本脚本的既有依赖。
  if ! python3 - "$zip" "$out" <<'ZIP'
import sys
import zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    if not any(name.endswith(".tsv") for name in zf.namelist()):
        raise SystemExit(1)
    zf.extractall(sys.argv[2])
ZIP
  then
    echo "CALIB PULL | run $id | fail unzip" >&2
    return 1
  fi
  local tsv
  tsv="$(find "$out" -name 'perf-calib-*.tsv' | head -n 1)"
  if [ -z "$tsv" ]; then
    echo "CALIB PULL | run $id | fail layout（解包里没有 perf-calib-*.tsv）" >&2
    return 1
  fi
  local validate="$TMP/validate-$name"
  cp "$tsv" "$validate"
  local attempt
  attempt="$(printf '%s' "$name" | sed -n 's/.*-a\([0-9][0-9]*\)\.tsv$/\1/p')"
  local -a check_args=(--file "$validate" --run "$id" --infer-version)
  if [ -n "$attempt" ]; then
    check_args+=(--attempt "$attempt" --require-attempt)
  fi
  if ! python3 "$CHECKER" "${check_args[@]}" >/dev/null; then
    echo "CALIB PULL | run $id | fail schema（统一契约校验失败）" >&2
    return 1
  fi
  cp "$tsv" "$target.part"
  mv "$target.part" "$target"
  local lines
  lines="$(($(wc -l < "$tsv")))"
  echo "CALIB PULL | run $id | ok | $(basename "$target") | $lines 行"
}

IFS=',' read -r -a RUN_IDS <<< "$RUNS"
for raw in "${RUN_IDS[@]}"; do
  id="$(printf '%s' "$raw" | tr -d '[:space:]')"
  if [ -z "$id" ]; then
    continue
  fi
  case "$id" in
    *[!0-9]*) echo "CALIB PULL FAIL: run id 非法：'$id'" >&2; exit 2 ;;
  esac
  curl -sS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$REPO/actions/runs/$id/artifacts?per_page=100" > "$TMP/$id.artifacts.json"
  # v0.9.412：artifact 名带 -a<attempt>。一个 run 重跑后可能有 a1/a2 两份，
  # 必须逐份落盘，不能只取第一份覆盖。
  mapfile -t ARTS < <(python3 - "$TMP/$id.artifacts.json" <<'PY'
import json
import sys
from pathlib import Path
try:
    js = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace"))
except Exception:  # noqa: BLE001
    raise SystemExit(0)
for art in js.get("artifacts", []):
    name = art.get("name", "")
    url = art.get("archive_download_url", "")
    if name.startswith("perf-calib-") and name.endswith(".tsv") and url:
        print(name + "\t" + url)
PY
)
  if [ "${#ARTS[@]}" -eq 0 ]; then
    echo "CALIB PULL | run $id | skip no artifact"
    skip=$((skip + 1))
    continue
  fi
  for art in "${ARTS[@]}"; do
    name="${art%%$'\t'*}"
    url="${art#*$'\t'}"
    target="$DEST/$name"
    if [ -f "$target" ]; then
      if python3 "$CHECKER" --file "$target" --infer-version >/dev/null 2>&1; then
        echo "CALIB PULL | run $id | skip exists | $name"
        skip=$((skip + 1))
        continue
      fi
      echo "CALIB PULL | run $id | replace bad exists | $name"
    fi
    if [ "$DRY" = 1 ]; then
      echo "CALIB PULL | run $id | dry | 将下载 $name 到 $target"
      ok=$((ok + 1))
      continue
    fi
    if download_artifact "$id" "$url" "$target"; then
      ok=$((ok + 1))
    else
      failn=$((failn + 1))
    fi
  done
done

echo "CALIB PULL | done $ok | skip $skip | fail $failn | dest $DEST"
if [ "$failn" != 0 ]; then
  exit 3
fi
