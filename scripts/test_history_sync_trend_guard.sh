#!/bin/bash
# v0.9.423：history-sync 的失败趋势守卫自测。
# 场景：历史 artifact 里没有 gate=ok，趋势 artifact 却仍有一条绿色行。
# 期望：history 照常合并（保留失败证据），趋势必须跳过，不得回灌健康曲线。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

REPO="$TMP/repo"
STUB="$TMP/stub"
mkdir -p "$REPO/scripts" "$STUB/bin" "$STUB/extract" "$REPO/bench/perf"
cp "$ROOT/scripts/history-sync.sh" "$ROOT/scripts/merge-history.sh" \
   "$ROOT/scripts/perf_trend.py" "$ROOT/scripts/perf_thresholds.py" \
   "$ROOT/scripts/check_repeat_sidecar.py" "$REPO/scripts/"
cp "$ROOT/bench/perf/thresholds.json" "$REPO/bench/perf/thresholds.json"

HEADER="$(head -n 1 "$ROOT/bench/perf-history.tsv")"
printf '%s\n' "$HEADER" > "$REPO/bench/perf-history.tsv"
head -n 1 "$ROOT/bench/perf-trend-ci.tsv" > "$REPO/bench/perf-trend-ci.tsv"

hist_row() {
  local ts="$1" gate="$2" attempt="$3"
  printf '%s\t0.9.423\tdecode-gate\t3.000\t3.010\t3.020\t3.000\tci\t4.000\t27.00\tAMD EPYC 9V74\t4\thost-a\thost-a|4|123 kB\t1.00\t%s\tratio\thost\t888\t%s\n' \
    "$ts" "$gate" "$attempt"
}
trend_row() {
  local ts="$1" attempt="$2"
  printf '0.9.423\t%s\tci\tAMD EPYC 9V74\t4\thost-a\t1.0\t4.000\t2.100\t2.900\t2.900\t2.950\t1.00\t27.50\t3\tci-run 888 a%s\t0\tratio\thost\n' \
    "$ts" "$attempt"
}
make_tables() {
  printf '%s\n' "$HEADER" > "$REPO/bench/perf-history.tsv"
  head -n 1 "$ROOT/bench/perf-trend-ci.tsv" > "$REPO/bench/perf-trend-ci.tsv"
}

cat > "$STUB/bin/curl" <<'CURL_STUB'
#!/bin/bash
url=""; out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -H) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  */artifacts*) cat "$STUB_DIR/artifacts.json" ;;
  *) base="$(basename "$url" .zip)"; cp "$STUB_DIR/$base.tsv" "$out"; printf '%s' "$base" > "$out.source" ;;
esac
CURL_STUB
cat > "$STUB/bin/unzip" <<'UNZIP_STUB'
#!/bin/bash
zip=""; dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) dest="$2"; shift 2 ;;
    -*) shift ;;
    *) zip="$1"; shift ;;
  esac
done
base="$(cat "$zip.source")"
mkdir -p "$dest"
cp "$STUB_DIR/$base.tsv" "$dest/$base.tsv"
UNZIP_STUB
chmod +x "$STUB/bin/curl" "$STUB/bin/unzip"

run_sync() {
  PATH="$STUB/bin:$PATH" STUB_DIR="$STUB" HISTORY_SYNC_TOKEN=stub \
    bash "$REPO/scripts/history-sync.sh" --repo example/repo --run 888 \
      --history "$REPO/bench/perf-history.tsv" --trend "$REPO/bench/perf-trend-ci.tsv" 2>&1
}

# 1) a1 只有失败样本，a2 有绿色样本：a1 趋势必须跳过，a2 趋势正常合并。
make_tables
{
  printf '%s\n' "$HEADER"
  hist_row "2026-12-13T00:00:10+00:00" fail 1
  hist_row "2026-12-13T00:00:20+00:00" fail 1
} > "$STUB/h1.tsv"
{
  printf '%s\n' "$HEADER"
  hist_row "2026-12-13T00:01:10+00:00" ok 2
  hist_row "2026-12-13T00:01:20+00:00" ok 2
} > "$STUB/h2.tsv"
{ head -n 1 "$ROOT/bench/perf-trend-ci.tsv"; trend_row "2026-12-13T00:00:30+00:00" 1; } > "$STUB/t1.tsv"
{ head -n 1 "$ROOT/bench/perf-trend-ci.tsv"; trend_row "2026-12-13T00:01:30+00:00" 2; } > "$STUB/t2.tsv"
cat > "$STUB/artifacts.json" <<'ART_JSON'
{"total_count":4,"artifacts":[
 {"id":11,"name":"perf-history-888-a1.tsv","archive_download_url":"https://example.com/h1.zip","expired":false},
 {"id":12,"name":"perf-history-888-a2.tsv","archive_download_url":"https://example.com/h2.zip","expired":false},
 {"id":21,"name":"perf-trend-ci-888-a1.tsv","archive_download_url":"https://example.com/t1.zip","expired":false},
 {"id":22,"name":"perf-trend-ci-888-a2.tsv","archive_download_url":"https://example.com/t2.zip","expired":false}
]}
ART_JSON
out="$(run_sync)"
printf '%s' "$out" | grep -q 'artifact perf-history-888-a1.tsv | rows +2' || { echo "FAIL: 失败样本 history 未合并：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-history-888-a2.tsv | rows +2' || { echo "FAIL: a2 history 未合并：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-trend-ci-888-a1.tsv | skip | a1 无 gate=ok' || { echo "FAIL: a1 趋势未跳过：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-trend-ci-888-a2.tsv | added 1' || { echo "FAIL: a2 合法趋势未合并：$out"; fail=1; }
trows="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/perf-trend-ci.tsv")"
[ "$trows" -eq 1 ] || { echo "FAIL: 趋势应只保留 a2 一行，实际 $trows"; fail=1; }

# 2) 完全无 history artifact、只剩趋势，也必须跳过。
make_tables
cat > "$STUB/artifacts.json" <<'ART_JSON2'
{"total_count":1,"artifacts":[
 {"id":21,"name":"perf-trend-ci-888-a1.tsv","archive_download_url":"https://example.com/t1.zip","expired":false}
]}
ART_JSON2
out="$(run_sync)"
printf '%s' "$out" | grep -q 'no artifact | rows +0 / dup 0' || { echo "FAIL: 无 history 未报空：$out"; fail=1; }
printf '%s' "$out" | grep -q 'skip | 无 gate=ok 历史样本' || { echo "FAIL: 无 history 时趋势未跳过：$out"; fail=1; }
trows="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/perf-trend-ci.tsv")"
[ "$trows" -eq 0 ] || { echo "FAIL: 无 history 时趋势写入了 $trows 行"; fail=1; }

# 3) 全红 run：history 只有 2 条 fail，repeat sidecar 有完整 4 行（2 绿 2 红）。
#    repeat 必须在趋势守卫提前退之前落盘，否则最需要它的时候反而拿不到。
make_tables
{
  printf '%s\n' "$HEADER"
  hist_row "2026-12-13T00:00:10+00:00" fail 1
  hist_row "2026-12-13T00:00:20+00:00" fail 1
} > "$STUB/h1red.tsv"
{
  printf '%s\n' "$HEADER"
  hist_row "2026-12-13T00:00:15+00:00" ok 1
  hist_row "2026-12-13T00:00:25+00:00" fail 1
  hist_row "2026-12-13T00:00:35+00:00" ok 1
  hist_row "2026-12-13T00:00:45+00:00" fail 1
} > "$STUB/r1.tsv"
{ head -n 1 "$ROOT/bench/perf-trend-ci.tsv"; trend_row "2026-12-13T00:00:30+00:00" 1; } > "$STUB/t1.tsv"
cat > "$STUB/artifacts.json" <<'ART_JSON3'
{"total_count":3,"artifacts":[
 {"id":11,"name":"perf-history-888-a1.tsv","archive_download_url":"https://example.com/h1red.zip","expired":false},
 {"id":21,"name":"perf-trend-ci-888-a1.tsv","archive_download_url":"https://example.com/t1.zip","expired":false},
 {"id":31,"name":"perf-repeat-888-a1.tsv","archive_download_url":"https://example.com/r1.zip","expired":false}
]}
ART_JSON3
out="$(run_sync)"
printf '%s' "$out" | grep -q 'artifact perf-history-888-a1.tsv | rows +2' || { echo "FAIL: 全红 history 未合并：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-repeat-888-a1.tsv | rows 4 | ok 2 | fail 2 | history 2 | shadow 2 | saved' || { echo "FAIL: 全红 repeat sidecar 未保留完整分布：$out"; fail=1; }
printf '%s' "$out" | grep -q 'skip | 无 gate=ok 历史样本' || { echo "FAIL: 全红趋势未跳过：$out"; fail=1; }
[ -s "$REPO/bench/repeat/perf-repeat-888-a1.tsv" ] || { echo "FAIL: 全红 repeat sidecar 未落盘"; fail=1; }

if [ "$fail" -ne 0 ]; then
  echo "HISTORY_SYNC_TREND_GUARD_TEST FAIL"
  exit 1
fi
echo "HISTORY_SYNC_TREND_GUARD_TEST OK (10/10)"
