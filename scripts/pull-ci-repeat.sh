#!/bin/bash
# v0.9.424：把 CI 的 perf-repeat-<run>-a<attempt>.tsv 重复门禁 sidecar 拉进 bench/repeat/。
#
# 背景：gate-repeat 在失败 job 里会回滚本次新增的绿行，history artifact 只剩
# gate=fail 的几条，审计看不到「4 次重复、2 绿 2 红」的完整分布。0.9.424 起
# gate-repeat 把逐次行抄进 perf-repeat-<run>-a<attempt>.tsv，CI 作为独立 artifact
# 上传；本脚本是取数入口，幂等、只落盘 sidecar，不改 history/趋势/阈值。
#
# 用法：
#   scripts/pull-ci-repeat.sh --runs 49080947219
#   scripts/pull-ci-repeat.sh --limit 5
#   scripts/pull-ci-repeat.sh --limit 5 --dry-run
# 退出码：0 正常（含全部跳过）；2 参数/令牌错误；3 有 run 下载或解包失败。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="pixian5/pinyin-ime"
DEST="$ROOT/bench/repeat"
LIMIT=5
RUNS=""
DRY=0

usage() {
  cat <<'TXT'
用法：scripts/pull-ci-repeat.sh [选项]

选项：
  --repo owner/name   仓库（默认 pixian5/pinyin-ime，仅在列 run 时用到）
  --limit N           最近 N 次已完成的 run（默认 5，1–100）
  --runs LIST         显式 run id 列表（逗号分隔），跳过列 run 的网络请求
  --dest DIR          sidecar TSV 落盘目录（默认 bench/repeat）
  --dry-run           只打印将要做什么，不下载
  -h, --help          显示本帮助

输出：
  REPEAT PULL | run <id> | ok | <file> | <N> 行
  REPEAT PULL | run <id> | skip exists / skip no artifact / skip empty
  REPEAT PULL | done <ok> | skip <n> | fail <n> | dest <dir>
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
    *) echo "REPEAT PULL FAIL: 未知参数 $1" >&2; exit 2 ;;
  esac
done

case "$LIMIT" in
  ''|*[!0-9]*) echo "REPEAT PULL FAIL: --limit 必须是整数（得到 $LIMIT）" >&2; exit 2 ;;
esac
if [ "$LIMIT" -lt 1 ] || [ "$LIMIT" -gt 100 ]; then
  echo "REPEAT PULL FAIL: --limit 必须在 1–100 之间（得到 $LIMIT）" >&2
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
  echo "REPEAT PULL FAIL: 无 GitHub token（设 GITHUB_TOKEN，或在 ~/.git-credentials 配 x-access-token）" >&2
  exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if [ "$DRY" != 1 ]; then
  mkdir -p "$DEST"
fi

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
    print(f"REPEAT PULL FAIL: runs.json 不是合法 JSON（{exc}）", file=sys.stderr)
    raise SystemExit(2)
if "workflow_runs" not in js:
    print(f"REPEAT PULL FAIL: GitHub 返回错误：{js.get('message', '未知')}", file=sys.stderr)
    raise SystemExit(2)
print(",".join(str(run["id"]) for run in js["workflow_runs"][:limit]))
PY
)"; then
    exit 2
  fi
  if [ -z "$RUNS" ]; then
    echo "REPEAT PULL FAIL: 没有可处理的 run" >&2
    exit 2
  fi
fi

ok=0
skip=0
failn=0

download_artifact() {
  # $1=run id  $2=archive url  $3=目标文件
  local id="$1" url="$2" target="$3"
  local key attempt
  key="$(basename "$target" .tsv)"
  attempt="$(printf '%s' "$(basename "$target")" | sed -nE 's/.*-a([0-9]+)[.]tsv$/\1/p')"
  if [ -z "$attempt" ]; then
    echo "REPEAT PULL | run $id | fail layout（文件名无 a<attempt>：$(basename "$target")）" >&2
    return 1
  fi
  local zip="$TMP/$key.zip" out="$TMP/$key.out"
  rm -rf "$out"
  mkdir -p "$out"
  curl -sS -L -H "Authorization: Bearer $TOKEN" "$url" -o "$zip"
  if ! python3 - "$zip" "$out" <<'ZIP'
import sys
import zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    if not any(name.endswith(".tsv") for name in zf.namelist()):
        raise SystemExit(1)
    zf.extractall(sys.argv[2])
ZIP
  then
    echo "REPEAT PULL | run $id | fail unzip" >&2
    return 1
  fi
  local tsv
  tsv="$(find "$out" -name 'perf-repeat-*.tsv' | head -n 1)"
  if [ -z "$tsv" ]; then
    echo "REPEAT PULL | run $id | fail layout（解包里没有 perf-repeat-*.tsv）" >&2
    return 1
  fi
  # schema：20 列 history 行；至少要有 p95_ms/run_id/run_attempt/gate，且每行宽度一致；
  # 行内 run_id/run_attempt 还必须与文件名一致，避免手工补拉把错标 sidecar 落盘。
  if ! python3 - "$tsv" "$id" "$attempt" <<'VALID'
import sys
from pathlib import Path
path, run_id, attempt = sys.argv[1], sys.argv[2], sys.argv[3]
lines = [ln.rstrip("\n") for ln in Path(path).read_text(encoding="utf-8").splitlines() if ln.strip()]
if len(lines) < 2:
    print("REPEAT PULL | fail schema（sidecar 没有数据行）", file=sys.stderr)
    raise SystemExit(1)
header = lines[0].split("\t")
hmap = {name: i for i, name in enumerate(header)}
need = {"p95_ms", "run_id", "run_attempt", "gate"}
if not need.issubset(hmap):
    print(f"REPEAT PULL | fail schema（缺列 {sorted(need - set(hmap))}）", file=sys.stderr)
    raise SystemExit(1)
for i, line in enumerate(lines[1:], 2):
    row = line.split("\t")
    if len(row) != len(header):
        print(f"REPEAT PULL | fail schema（第 {i} 行宽度不一致）", file=sys.stderr)
        raise SystemExit(1)
    if row[hmap["run_id"]] != run_id:
        print(f"REPEAT PULL | fail schema（第 {i} 行 run_id={row[hmap['run_id']]} 与 artifact {run_id} 不符）", file=sys.stderr)
        raise SystemExit(1)
    if row[hmap["run_attempt"]] != attempt:
        print(f"REPEAT PULL | fail schema（第 {i} 行 run_attempt={row[hmap['run_attempt']]} 与 artifact a{attempt} 不符）", file=sys.stderr)
        raise SystemExit(1)
VALID
  then
    return 1
  fi
  cp "$tsv" "$target.part"
  mv "$target.part" "$target"
  local rows
  rows="$(($(wc -l < "$tsv") - 1))"
  echo "REPEAT PULL | run $id | ok | $(basename "$target") | $rows 行"
}


# v0.9.430：已存在文件不盲跳。先用生产端同一契约复验，坏文件删掉重拉；
# 历史 sidecar 版本可能不是当前 VERSION，按文件首条数据行的 version 校验。
existing_sidecar_ok() {
  local file="$1" run="$2" attempt="$3" ver
  [ -n "$attempt" ] || return 1
  ver="$(awk -F'\t' 'NR==2 {print $2}' "$file" 2>/dev/null || true)"
  [ -n "$ver" ] || return 1
  python3 "$ROOT/scripts/check_repeat_sidecar.py" --file "$file" \
    --run "$run" --attempt "$attempt" --version "$ver" >/dev/null 2>&1
}

IFS=',' read -r -a RUN_IDS <<< "$RUNS"
for raw in "${RUN_IDS[@]}"; do
  id="$(printf '%s' "$raw" | tr -d '[:space:]')"
  if [ -z "$id" ]; then
    continue
  fi
  case "$id" in
    *[!0-9]*) echo "REPEAT PULL FAIL: run id 非法：'$id'" >&2; exit 2 ;;
  esac
  curl -sS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$REPO/actions/runs/$id/artifacts?per_page=100" > "$TMP/$id.artifacts.json"
  mapfile -t ARTS < <(python3 - "$TMP/$id.artifacts.json" "$id" <<'PY'
import json
import sys
from pathlib import Path
try:
    js = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace"))
except Exception:  # noqa: BLE001
    raise SystemExit(0)
run_id = sys.argv[2]
prefix = f"perf-repeat-{run_id}-a"
for art in js.get("artifacts", []):
    name = art.get("name", "")
    url = art.get("archive_download_url", "")
    if art.get("expired"):
        continue
    if name.startswith(prefix) and name.endswith(".tsv") and url:
        print(name + "\t" + url)
PY
)
  if [ "${#ARTS[@]}" -eq 0 ]; then
    echo "REPEAT PULL | run $id | skip no artifact"
    skip=$((skip + 1))
    continue
  fi
  for art in "${ARTS[@]}"; do
    name="${art%%$'\t'*}"
    url="${art#*$'\t'}"
    target="$DEST/$name"
    attempt="$(printf '%s' "$name" | sed -nE 's/.*-a([0-9]+)[.]tsv$/\1/p')"
    if [ -f "$target" ]; then
      if existing_sidecar_ok "$target" "$id" "$attempt"; then
        echo "REPEAT PULL | run $id | skip exists | $name"
        skip=$((skip + 1))
        continue
      fi
      if [ "$DRY" = 1 ]; then
        echo "REPEAT PULL | run $id | dry | replace bad exists | $name"
        ok=$((ok + 1))
        continue
      fi
      # v0.9.433：下载校验成功后才由 download_artifact 的 .part+mv 覆盖。
      # 远端失败/坏包时保留原坏文件，避免取证证据先被删掉。
      echo "REPEAT PULL | run $id | replace bad exists | $name"
    fi
    if [ "$DRY" = 1 ]; then
      echo "REPEAT PULL | run $id | dry | 将下载 $name 到 $target"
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

echo "REPEAT PULL | done $ok | skip $skip | fail $failn | dest $DEST"
if [ "$failn" != 0 ]; then
  exit 3
fi
