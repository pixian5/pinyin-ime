#!/bin/bash
# v0.9.413：history-sync 的多 attempt artifact 自测。
# 用假 curl/unzip 喂两份 perf-history-<run>-a1/a2.tsv，验证：
# - 两份都被列出并合并，不因同名/同 run 只取第一份；
# - 合并后 run_attempt=1/2 的 8 行都在；重复执行幂等。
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

row() {
  local ts="$1" attempt="$2" p95="$3"
  printf '%s\t%s\tdecode-gate\t%s\t%s\t0.000\t0.000\tci\t4.000\t27.00\tAMD EPYC 9V74 96-Core Processor\t4\thost-a\thost-a|4|123456 kB\t1.00\tok\tratio\thost\t777\t%s\n' \
    "$ts" "0.9.413" "$p95" "$p95" "$attempt"
}
{
  printf '%s\n' "$HEADER"
  row "2026-12-13T00:00:10+00:00" 1 2.910
  row "2026-12-13T00:00:20+00:00" 1 2.920
  row "2026-12-13T00:00:30+00:00" 1 2.930
  row "2026-12-13T00:00:40+00:00" 1 2.940
} > "$STUB/a1.tsv"
{
  printf '%s\n' "$HEADER"
  row "2026-12-13T00:01:10+00:00" 2 3.110
  row "2026-12-13T00:01:20+00:00" 2 3.120
  row "2026-12-13T00:01:30+00:00" 2 3.130
  row "2026-12-13T00:01:40+00:00" 2 3.140
} > "$STUB/a2.tsv"
{
  printf '%s\n' "$HEADER"
  row "2026-12-13T00:00:15+00:00" 1 2.915
  row "2026-12-13T00:00:25+00:00" 1 2.925
  row "2026-12-13T00:00:35+00:00" 1 2.935
  row "2026-12-13T00:00:45+00:00" 1 2.945
} > "$STUB/r1.tsv"
{
  printf '%s\n' "$HEADER"
  row "2026-12-13T00:01:15+00:00" 2 3.115
  row "2026-12-13T00:01:25+00:00" 2 3.125
  row "2026-12-13T00:01:35+00:00" 2 3.135
  row "2026-12-13T00:01:45+00:00" 2 3.145
} > "$STUB/r2.tsv"
{
  printf '%s\n' "$HEADER"
  # 文件名 a3，但行内 run_attempt=2：必须判 bad schema，不能把错标 sidecar 落盘。
  row "2026-12-13T00:02:15+00:00" 2 3.215
  row "2026-12-13T00:02:25+00:00" 2 3.225
  row "2026-12-13T00:02:35+00:00" 2 3.235
  row "2026-12-13T00:02:45+00:00" 2 3.245
} > "$STUB/r3.tsv"
{
  printf '%s\n' "$HEADER"
  # 文件名 a4，行内 attempt=4，但 timestamp 不是 ISO 8601：统一契约必须拒绝。
  row "not-a-time" 4 3.315
} > "$STUB/r4.tsv"

# 趋势行：19 列，source 带 a1/a2，供 history-sync 的两份趋势 artifact 合并。
trend_row() {
  local attempt="$1"
  printf '0.9.416\t2026-12-13T00:%s:00+00:00\tci\tAMD EPYC\t4\thost-a\t1.0\t4.000\t2.100\t2.900\t2.900\t2.950\t1.00\t27.50\t3\tci-run 777 a%s\t0\tratio\thost\n' \
    "$attempt" "$attempt"
}
{
  head -n 1 "$ROOT/bench/perf-trend-ci.tsv"
  trend_row 1
} > "$STUB/t1.tsv"
{
  head -n 1 "$ROOT/bench/perf-trend-ci.tsv"
  trend_row 2
} > "$STUB/t2.tsv"

cat > "$STUB/artifacts.json" <<'JSON'
{"total_count":7,"artifacts":[
 {"id":11,"name":"perf-history-777-a1.tsv","archive_download_url":"https://example.com/a1.zip","expired":false},
 {"id":12,"name":"perf-history-777-a2.tsv","archive_download_url":"https://example.com/a2.zip","expired":false},
 {"id":21,"name":"perf-trend-ci-777-a1.tsv","archive_download_url":"https://example.com/t1.zip","expired":false},
 {"id":22,"name":"perf-trend-ci-777-a2.tsv","archive_download_url":"https://example.com/t2.zip","expired":false},
 {"id":31,"name":"perf-repeat-777-a1.tsv","archive_download_url":"https://example.com/r1.zip","expired":false},
 {"id":32,"name":"perf-repeat-777-a2.tsv","archive_download_url":"https://example.com/r2.zip","expired":false},
 {"id":33,"name":"perf-repeat-777-a3.tsv","archive_download_url":"https://example.com/r3.zip","expired":false},
 {"id":34,"name":"perf-repeat-777-a4.tsv","archive_download_url":"https://example.com/r4.zip","expired":false}
]}
JSON

cat > "$STUB/bin/curl" <<'SH'
#!/bin/bash
url=""
out=""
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
SH
cat > "$STUB/bin/unzip" <<'SH'
#!/bin/bash
zip=""
dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) dest="$2"; shift 2 ;;
    -*) shift ;;
    *) zip="$1"; shift ;;
  esac
done
base="$(cat "$zip.source")"
mkdir -p "$dest"
if [ "${STUB_FAIL_REPEAT:-}" = "1" ] && [ "$base" = "r1" ]; then
  # 模拟重复 sidecar 远端下载失败：不产出 tsv，让调用方走 bad artifact。
  exit 0
fi
cp "$STUB_DIR/$base.tsv" "$dest/$base.tsv"
SH
chmod +x "$STUB/bin/curl" "$STUB/bin/unzip"

run_once() {
  PATH="$STUB/bin:$PATH" STUB_DIR="$STUB" HISTORY_SYNC_TOKEN=stub \
    STUB_FAIL_REPEAT="${STUB_FAIL_REPEAT:-}" \
    bash "$REPO/scripts/history-sync.sh" --repo example/repo --run 777 \
      --history "$REPO/bench/perf-history.tsv" \
      --trend "$REPO/bench/perf-trend-ci.tsv" 2>&1
}

out="$(run_once)"
printf '%s' "$out" | grep -q 'artifact perf-history-777-a1.tsv' || { echo "FAIL: 缺 a1 输出：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-history-777-a2.tsv' || { echo "FAIL: 缺 a2 输出：$out"; fail=1; }
printf '%s' "$out" | grep -q 'attempts 2 | rows +8' || { echo "FAIL: 两份未合计 +8：$out"; fail=1; }
rows="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/perf-history.tsv")"
[ "$rows" -eq 8 ] || { echo "FAIL: 合并后行数 $rows != 8"; fail=1; }
cut -f20 "$REPO/bench/perf-history.tsv" | tail -n +2 | sort -u | grep -qx 1 || { echo "FAIL: 缺 attempt 1"; fail=1; }
cut -f20 "$REPO/bench/perf-history.tsv" | tail -n +2 | sort -u | grep -qx 2 || { echo "FAIL: 缺 attempt 2"; fail=1; }

out2="$(run_once)"
printf '%s' "$out2" | grep -q 'attempts 2 | rows +0' || { echo "FAIL: 重跑非幂等：$out2"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-trend-ci-777-a1.tsv | added 1' || { echo "FAIL: 缺趋势 a1：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-trend-ci-777-a2.tsv | added 1' || { echo "FAIL: 缺趋势 a2：$out"; fail=1; }
printf '%s' "$out" | grep -q 'attempts 2 | added 2' || { echo "FAIL: 趋势两份未合计 +2：$out"; fail=1; }
trows="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/perf-trend-ci.tsv")"
[ "$trows" -eq 2 ] || { echo "FAIL: 趋势合并后行数 $trows != 2"; fail=1; }
cut -f16 "$REPO/bench/perf-trend-ci.tsv" | tail -n +2 | grep -q 'a1' || { echo "FAIL: 趋势缺 a1 source"; fail=1; }
cut -f16 "$REPO/bench/perf-trend-ci.tsv" | tail -n +2 | grep -q 'a2' || { echo "FAIL: 趋势缺 a2 source"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-repeat-777-a1.tsv | rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved' || { echo "FAIL: 缺 repeat a1 完整分布：$out"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-repeat-777-a2.tsv | rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved' || { echo "FAIL: 缺 repeat a2 完整分布：$out"; fail=1; }
for attempt in 1 2; do
  side="$REPO/bench/repeat/perf-repeat-777-a${attempt}.tsv"
  [ -s "$side" ] || { echo "FAIL: 缺 repeat a${attempt} sidecar"; fail=1; }
done
[ "$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/repeat/perf-repeat-777-a1.tsv")" -eq 4 ] || { echo "FAIL: repeat a1 行数不是 4"; fail=1; }
printf '%s' "$out2" | grep -q 'artifact perf-repeat-777-a1.tsv | skip exists' || { echo "FAIL: repeat a1 重跑非幂等：$out2"; fail=1; }
printf '%s' "$out" | grep -q 'artifact perf-repeat-777-a3.tsv | bad schema' || { echo "FAIL: 错标 sidecar 未判 bad schema：$out"; fail=1; }
[ ! -e "$REPO/bench/repeat/perf-repeat-777-a3.tsv" ] || { echo "FAIL: 错标 sidecar 被落盘"; fail=1; }
# 坏 timestamp：列名/宽度都对，旧弱校验会放过，统一契约必须拒绝。
printf '%s' "$out" | grep -q 'artifact perf-repeat-777-a4.tsv | bad schema' || { echo "FAIL: 坏 timestamp 未判 bad schema：$out"; fail=1; }
[ ! -e "$REPO/bench/repeat/perf-repeat-777-a4.tsv" ] || { echo "FAIL: 坏 timestamp sidecar 被落盘"; fail=1; }
# 已落盘的坏 sidecar 不能盲跳，必须删除并重拉为完整 4 行。
printf 'broken\n' > "$REPO/bench/repeat/perf-repeat-777-a1.tsv"
out3="$(run_once)"
printf '%s' "$out3" | grep -q 'artifact perf-repeat-777-a1.tsv | replace bad exists' || { echo "FAIL: 坏 sidecar 未触发替换：$out3"; fail=1; }
[ "$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/repeat/perf-repeat-777-a1.tsv")" -eq 4 ] || { echo "FAIL: 坏 sidecar 未重拉为 4 行"; fail=1; }
printf '%s' "$out3" | grep -q 'artifact perf-repeat-777-a1.tsv | rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved' || { echo "FAIL: 坏 sidecar 重拉日志不完整：$out3"; fail=1; }
# v0.9.433：坏 sidecar 替换失败时，原坏文件必须保留，不能先删证据。
printf 'KEEP-HISTORY-EVIDENCE\n' > "$REPO/bench/repeat/perf-repeat-777-a1.tsv"
STUB_FAIL_REPEAT=1 out4="$(run_once)"
printf '%s' "$out4" | grep -q 'artifact perf-repeat-777-a1.tsv | bad artifact' || { echo "FAIL: 远端失败未报 bad artifact：$out4"; fail=1; }
[ "$(cat "$REPO/bench/repeat/perf-repeat-777-a1.tsv")" = "KEEP-HISTORY-EVIDENCE" ] || { echo "FAIL: 远端失败时原坏 sidecar 被删"; fail=1; }
rows2="$(awk 'NR>1 && NF>0 {n++} END{print n+0}' "$REPO/bench/perf-history.tsv")"
[ "$rows2" -eq 8 ] || { echo "FAIL: 重跑后行数 $rows2 != 8"; fail=1; }

if [ "$fail" -ne 0 ]; then
  echo "HISTORY_SYNC_ATTEMPTS_TEST FAIL"
  exit 1
fi
echo "HISTORY_SYNC_ATTEMPTS_TEST OK (20/20)"
