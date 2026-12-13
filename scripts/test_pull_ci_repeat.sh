#!/bin/bash
# v0.9.424：pull-ci-repeat.sh 的离线自测（假 curl，不联网）。
# 覆盖：帮助、--limit 校验、无令牌、已存在跳过、无 artifact、成功下载、
# 坏 schema（缺 run_attempt）、空 sidecar、非法 run id、a1/a2 两份并存、dry-run。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
pass=0

ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=1; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
url=""
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -H|--header) shift 2 ;;
    -s|-S|-sS|-L) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  *"/artifacts"*)
    if [ -n "$out" ]; then printf '%s' "${REPEAT_STUB_JSON:-{\}}" > "$out"
    else printf '%s' "${REPEAT_STUB_JSON:-{\}}"; fi ;;
  *.zip)
    src="${REPEAT_STUB_ZIP:?}"
    case "$url" in
      *a1.zip) [ -n "${REPEAT_STUB_ZIP_A1:-}" ] && src="$REPEAT_STUB_ZIP_A1" ;;
      *a2.zip) [ -n "${REPEAT_STUB_ZIP_A2:-}" ] && src="$REPEAT_STUB_ZIP_A2" ;;
    esac
    cp "$src" "$out" ;;
  *) : ;;
esac
STUB
chmod +x "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"
export GITHUB_TOKEN=stub-token

python3 - "$TMP" <<'PY'
import sys
import zipfile
from pathlib import Path
tmp = Path(sys.argv[1])
header = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\t"
    "cpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id\trun_attempt\n"
)
rows = [
    "2026-12-13T08:00:00+00:00\t0.9.424\tdecode-gate\t2.0\t3.0\t0.0\t0.0\tci\t3.5\t1.0\t"
    "fake\t4\tfake-host\tfake|4\t0.1\tok\tratio\thost\t123\t1",
    "2026-12-13T08:00:01+00:00\t0.9.424\tdecode-gate\t2.0\t3.6\t0.0\t0.0\tci\t3.5\t-2.9\t"
    "fake\t4\tfake-host\tfake|4\t0.1\tfail\tratio\thost\t123\t1",
    "2026-12-13T08:00:02+00:00\t0.9.424\tdecode-gate\t2.0\t3.1\t0.0\t0.0\tci\t3.5\t1.0\t"
    "fake\t4\tfake-host\tfake|4\t0.1\tok\tratio\thost\t123\t1",
    "2026-12-13T08:00:03+00:00\t0.9.424\tdecode-gate\t2.0\t3.5\t0.0\t0.0\tci\t3.5\t1.0\t"
    "fake\t4\tfake-host\tfake|4\t0.1\tok\tratio\thost\t123\t1",
]
for attempt in ("1", "2"):
    # 行内 run_attempt 必须跟文件名一致；a2 不能复用 a1 的样本。
    rows_attempt = [r.rsplit("\t", 1)[0] + "\t" + attempt for r in rows]
    tsv = tmp / f"repeat-a{attempt}.tsv"
    tsv.write_text(header + "\n".join(rows_attempt) + "\n", encoding="utf-8")
    with zipfile.ZipFile(tmp / f"a{attempt}.zip", "w") as zf:
        zf.write(tsv, f"perf-repeat-123-a{attempt}.tsv")

good = tmp / "good.tsv"
good.write_text(header + "\n".join(rows) + "\n", encoding="utf-8")
with zipfile.ZipFile(tmp / "good.zip", "w") as zf:
    zf.write(good, "perf-repeat-123-a1.tsv")

badtime = [r for r in rows]
badtime[0] = "not-a-time\t" + badtime[0].split("\t", 1)[1]
bt = tmp / "badtime.tsv"
bt.write_text(header + "\n".join(badtime) + "\n", encoding="utf-8")
with zipfile.ZipFile(tmp / "badtime.zip", "w") as zf:
    zf.write(bt, "perf-repeat-123-a1.tsv")
with zipfile.ZipFile(tmp / "bad.zip", "w") as zf:
    zf.writestr("perf-repeat-123-a1.tsv", "timestamp\tp95_ms\tgate\n2026-12-13\t3.0\tok\n")
with zipfile.ZipFile(tmp / "empty.zip", "w") as zf:
    zf.writestr("perf-repeat-123-a1.tsv", header)
# 错标：文件名 a2，行内 run_attempt=1。
wrong = tmp / "wrong.tsv"
wrong.write_text(header + "\n".join(rows) + "\n", encoding="utf-8")
with zipfile.ZipFile(tmp / "wrong.zip", "w") as zf:
    zf.write(wrong, "perf-repeat-123-a2.tsv")
PY

run_case() {
  local want_rc="$1" want="$2"
  shift 2
  local out rc
  set +e
  out="$(GITHUB_TOKEN=stub-token bash "$ROOT/scripts/pull-ci-repeat.sh" "$@" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne "$want_rc" ]; then bad "rc=$rc want=$want_rc out=$out"; return; fi
  if ! printf '%s' "$out" | grep -q -- "$want"; then bad "缺 '$want' out=$out"; return; fi
  ok
}

# 1 帮助
out="$(bash "$ROOT/scripts/pull-ci-repeat.sh" -h 2>&1)"
printf '%s' "$out" | grep -q -- '--runs' && ok || bad "-h 缺 --runs"

# 2 --limit 0
set +e
out="$(bash "$ROOT/scripts/pull-ci-repeat.sh" --limit 0 2>&1)"; rc=$?
set -e
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q '在 1–100 之间' && ok || bad "--limit 0 rc=$rc out=$out"

# 3 无令牌
mkdir -p "$TMP/emptyhome"
set +e
out="$(HOME="$TMP/emptyhome" GITHUB_TOKEN= bash "$ROOT/scripts/pull-ci-repeat.sh" --runs 123 2>&1)"; rc=$?
set -e
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q '无 GitHub token' && ok || bad "无令牌 rc=$rc out=$out"

# 4 已存在跳过
DEST="$TMP/dest"
mkdir -p "$DEST"
cp "$TMP/good.tsv" "$DEST/perf-repeat-123-a1.tsv"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
  run_case 0 "skip exists" --runs 123 --dest "$DEST"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
  run_case 0 "done 0 | skip 1 | fail 0" --runs 123 --dest "$DEST"

# 4b 已存在坏文件：不能盲跳，必须替换成远端好文件
mkdir -p "$TMP/dest_bad"
printf 'broken\n' > "$TMP/dest_bad/perf-repeat-123-a1.tsv"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/good.zip" \
  run_case 0 "replace bad exists" --runs 123 --dest "$TMP/dest_bad"
if [ "$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$TMP/dest_bad/perf-repeat-123-a1.tsv")" -eq 4 ]; then
  ok
else
  bad "坏文件未被替换"
fi

# 4c 已存在坏文件 + 远端坏包：替换失败必须保留原坏文件，不能先删证据
mkdir -p "$TMP/dest_bad_keep"
printf 'KEEP-EVIDENCE\n' > "$TMP/dest_bad_keep/perf-repeat-123-a1.tsv"
printf 'not a zip\n' > "$TMP/broken.zip"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/broken.zip" \
  run_case 3 "fail unzip" --runs 123 --dest "$TMP/dest_bad_keep"
if [ "$(cat "$TMP/dest_bad_keep/perf-repeat-123-a1.tsv")" = "KEEP-EVIDENCE" ]; then
  ok
else
  bad "远端失败时原坏文件被删"
fi

# 5 无 artifact
mkdir -p "$TMP/dest2"
REPEAT_STUB_JSON='{"total_count":0,"artifacts":[]}' \
  run_case 0 "skip no artifact" --runs 123 --dest "$TMP/dest2"
REPEAT_STUB_JSON='{"total_count":0,"artifacts":[]}' \
  run_case 0 "done 0 | skip 1 | fail 0" --runs 123 --dest "$TMP/dest2"

# 6 成功下载
mkdir -p "$TMP/dest3"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/good.zip" \
  run_case 0 "ok | perf-repeat-123-a1.tsv | 4 行" --runs 123 --dest "$TMP/dest3"
if [ -s "$TMP/dest3/perf-repeat-123-a1.tsv" ] && head -n 1 "$TMP/dest3/perf-repeat-123-a1.tsv" | grep -q run_attempt; then
  ok
else
  bad "下载后文件缺失或头不对"
fi

# 7 坏 schema（缺 run_attempt）
mkdir -p "$TMP/dest4"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/bad.zip" \
  run_case 3 "fail schema" --runs 123 --dest "$TMP/dest4"

# 7b 坏 timestamp：内容/列宽都对，但 ISO 时间戳非法；统一契约必须拒绝且不落盘
mkdir -p "$TMP/dest_badtime"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/badtime.zip" \
  run_case 3 "fail schema" --runs 123 --dest "$TMP/dest_badtime"
[ ! -s "$TMP/dest_badtime/perf-repeat-123-a1.tsv" ] && ok || bad "坏 timestamp sidecar 被落盘"

# 8 空 sidecar（只有表头）
mkdir -p "$TMP/dest7"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/empty.zip" \
  run_case 3 "fail schema" --runs 123 --dest "$TMP/dest7"

# 9 非法 run id
set +e
out="$(GITHUB_TOKEN=stub-token bash "$ROOT/scripts/pull-ci-repeat.sh" --runs abc 2>&1)"; rc=$?
set -e
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "run id 非法" && ok || bad "非法 id rc=$rc out=$out"

# 10 重跑两份 artifact：a1/a2 都要落盘，不能后一份覆盖前一份
mkdir -p "$TMP/dest6"
REPEAT_STUB_JSON='{"total_count":2,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/a1.zip"},{"name":"perf-repeat-123-a2.tsv","archive_download_url":"https://example.com/a2.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/good.zip" REPEAT_STUB_ZIP_A1="$TMP/a1.zip" REPEAT_STUB_ZIP_A2="$TMP/a2.zip" \
  run_case 0 "done 2 | skip 0 | fail 0" --runs 123 --dest "$TMP/dest6"
[ -s "$TMP/dest6/perf-repeat-123-a1.tsv" ] && [ -s "$TMP/dest6/perf-repeat-123-a2.tsv" ] && ok || bad "a1/a2 未全部落盘"

# 11 dry-run 不落盘
mkdir -p "$TMP/dest5"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a1.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
  run_case 0 "dry" --runs 123 --dest "$TMP/dest5" --dry-run
[ ! -s "$TMP/dest5/perf-repeat-123-a1.tsv" ] && ok || bad "dry-run 竟然落盘了"

# 12 错标 sidecar：文件名 a2、行内 attempt=1，必须拒绝且不落盘
mkdir -p "$TMP/dest8"
REPEAT_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-repeat-123-a2.tsv","archive_download_url":"https://example.com/wrong.zip"}]}' \
REPEAT_STUB_ZIP="$TMP/wrong.zip" \
  run_case 3 "fail schema" --runs 123 --dest "$TMP/dest8"
[ ! -s "$TMP/dest8/perf-repeat-123-a2.tsv" ] && ok || bad "错标 sidecar 被落盘"

echo "PULL_CI_REPEAT_TEST $pass/$((pass + fail))"
[ "$fail" = 0 ]
