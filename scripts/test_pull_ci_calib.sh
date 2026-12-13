#!/bin/bash
# v0.9.404：pull-ci-calib.sh 的离线自测（假 curl，不联网）。
# 覆盖：帮助、--limit 校验、无令牌、已存在跳过、无 artifact、成功下载、坏 schema、非法 run id。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
pass=0

ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=1; }

# 假 curl：按 URL 返回 artifacts JSON 或拷贝预置 zip，支持 -o 与 shell 重定向两种调用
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
    if [ -n "$out" ]; then printf '%s' "${CALIB_STUB_JSON:-{\}}" > "$out"
    else printf '%s' "${CALIB_STUB_JSON:-{\}}"; fi ;;
  *.zip)
    src="${CALIB_STUB_ZIP:?}"
    case "$url" in
      *a1.zip) [ -n "${CALIB_STUB_ZIP_A1:-}" ] && src="$CALIB_STUB_ZIP_A1" ;;
      *a2.zip) [ -n "${CALIB_STUB_ZIP_A2:-}" ] && src="$CALIB_STUB_ZIP_A2" ;;
    esac
    cp "$src" "$out" ;;
  *) : ;;
esac
STUB
chmod +x "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"
# CI 上没有 ~/.git-credentials；除「无令牌」用例外，统一给假令牌。
export GITHUB_TOKEN=stub-token

# 预置两个 zip：一个好 TSV，一个坏 schema
python3 - "$TMP" <<'PY'
import sys
import zipfile
from pathlib import Path
tmp = Path(sys.argv[1])
good = tmp / "good.tsv"
good.write_text(
    "timestamp\tcli_version\tphase\trun_id\thost_name\tcpu_model\tcores\treps\tloop\t"
    "total_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\ttype_med_ms\tcand_med_ms\n"
    "2026-12-12T10:00:00+00:00\t0.9.403\tpre\t123\th\tc\t4\t3\t100\t20.0\t20.0\t20.0\t1.0\t20.0\t0.1\n",
    encoding="utf-8",
)
for attempt in ("1", "2"):
    tsv = tmp / f"calib-a{attempt}.tsv"
    tsv.write_text(
        "timestamp\tcli_version\tphase\trun_id\trun_attempt\thost_name\tcpu_model\tcores\t"
        "reps\tloop\ttotal_med_ms\ttotal_min_ms\ttotal_max_ms\tcv_pct\ttype_med_ms\tcand_med_ms\n"
        f"2026-12-12T10:0{attempt}:00+00:00\t0.9.403\tpre\t123\t{attempt}\th\tc\t4\t3\t100\t"
        "20.0\t20.0\t20.0\t1.0\t20.0\t0.1\n",
        encoding="utf-8",
    )
    with zipfile.ZipFile(tmp / f"a{attempt}.zip", "w") as zf:
        zf.write(tsv, f"perf-calib-123-a{attempt}.tsv")

for name, src in (("good.zip", good), ("bad.zip", good)):
    with zipfile.ZipFile(tmp / name, "w") as zf:
        if name == "bad.zip":
            zf.writestr("perf-calib-123.tsv", "timestamp\trun_id\n2026-12-12\t123\n")
        else:
            zf.write(src, "perf-calib-123.tsv")
PY

run_case() {
  # $1=期望 rc  $2=期望子串  $3...=参数；环境用 CALIB_STUB_* 设
  local want_rc="$1" want="$2"
  shift 2
  local out rc
  set +e
  # CI 无 ~/.git-credentials，固定注入假令牌；本用例里的 curl 也是假的，不会联网。
  out="$(GITHUB_TOKEN=stub-token bash "$ROOT/scripts/pull-ci-calib.sh" "$@" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne "$want_rc" ]; then bad "rc=$rc want=$want_rc out=$out"; return; fi
  if ! printf '%s' "$out" | grep -q -- "$want"; then bad "缺 '$want' out=$out"; return; fi
  ok
}

# 1 帮助
out="$(bash "$ROOT/scripts/pull-ci-calib.sh" -h 2>&1)"
printf '%s' "$out" | grep -q -- '--runs' && ok || bad "-h 缺 --runs"

# 2 --limit 0
set +e
out="$(bash "$ROOT/scripts/pull-ci-calib.sh" --limit 0 2>&1)"; rc=$?
set -e
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q '在 1–100 之间' && ok || bad "--limit 0 rc=$rc out=$out"

# 3 无令牌（HOME 指向空目录，GITHUB_TOKEN 置空）
mkdir -p "$TMP/emptyhome"
set +e
out="$(HOME="$TMP/emptyhome" GITHUB_TOKEN= bash "$ROOT/scripts/pull-ci-calib.sh" --runs 123 2>&1)"; rc=$?
set -e
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q '无 GitHub token' && ok || bad "无令牌 rc=$rc out=$out"

# 4 已存在跳过
DEST="$TMP/dest"
mkdir -p "$DEST"
cp "$TMP/good.tsv" "$DEST/perf-calib-123.tsv"
CALIB_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-calib-123.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
  run_case 0 "skip exists" --runs 123 --dest "$DEST"
CALIB_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-calib-123.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
  run_case 0 "done 0 | skip 1 | fail 0" --runs 123 --dest "$DEST"

# 4b 坏文件自愈（保留旧文件直到下载校验成功）
mkdir -p "$TMP/dest_bad"
printf 'exists\n' > "$TMP/dest_bad/perf-calib-123.tsv"
CALIB_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-calib-123.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
CALIB_STUB_ZIP="$TMP/good.zip" \
  run_case 0 "replace bad exists" --runs 123 --dest "$TMP/dest_bad"

# 5 无 artifact
mkdir -p "$TMP/dest2"
CALIB_STUB_JSON='{"total_count":0,"artifacts":[]}' \
  run_case 0 "skip no artifact" --runs 123 --dest "$TMP/dest2"
CALIB_STUB_JSON='{"total_count":0,"artifacts":[]}' \
  run_case 0 "done 0 | skip 1 | fail 0" --runs 123 --dest "$TMP/dest2"

# 6 成功下载
mkdir -p "$TMP/dest3"
CALIB_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-calib-123.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
CALIB_STUB_ZIP="$TMP/good.zip" \
  run_case 0 "ok | perf-calib-123.tsv | 2 行" --runs 123 --dest "$TMP/dest3"
if [ -s "$TMP/dest3/perf-calib-123.tsv" ] && head -n 1 "$TMP/dest3/perf-calib-123.tsv" | grep -q total_med_ms; then
  ok
else
  bad "下载后文件缺失或头不对"
fi

# 7 坏 schema
mkdir -p "$TMP/dest4"
CALIB_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-calib-123.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
CALIB_STUB_ZIP="$TMP/bad.zip" \
  run_case 3 "fail schema" --runs 123 --dest "$TMP/dest4"

# 8 非法 run id
set +e
out="$(GITHUB_TOKEN=stub-token bash "$ROOT/scripts/pull-ci-calib.sh" --runs abc 2>&1)"; rc=$?
set -e
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "run id 非法" && ok || bad "非法 id rc=$rc out=$out"

# 9 重跑两份 artifact：a1/a2 都要落盘，且内容不能被后一份覆盖
mkdir -p "$TMP/dest6"
CALIB_STUB_JSON='{"total_count":2,"artifacts":[{"name":"perf-calib-123-a1.tsv","archive_download_url":"https://example.com/a1.zip"},{"name":"perf-calib-123-a2.tsv","archive_download_url":"https://example.com/a2.zip"}]}' \
CALIB_STUB_ZIP="$TMP/good.zip" CALIB_STUB_ZIP_A1="$TMP/a1.zip" CALIB_STUB_ZIP_A2="$TMP/a2.zip" \
  run_case 0 "done 2 | skip 0 | fail 0" --runs 123 --dest "$TMP/dest6"
[ -s "$TMP/dest6/perf-calib-123-a1.tsv" ] && [ -s "$TMP/dest6/perf-calib-123-a2.tsv" ] && ok || bad "两份 attempt artifact 未全部落盘"
[ "$(sed -n '2p' "$TMP/dest6/perf-calib-123-a1.tsv" | cut -f5)" = "1" ] || bad "a1 被 a2 内容覆盖"
[ "$(sed -n '2p' "$TMP/dest6/perf-calib-123-a2.tsv" | cut -f5)" = "2" ] || bad "a2 内容不对"

# 10 dry-run 不落盘
mkdir -p "$TMP/dest5"
CALIB_STUB_JSON='{"total_count":1,"artifacts":[{"name":"perf-calib-123.tsv","archive_download_url":"https://example.com/art.zip"}]}' \
  run_case 0 "dry" --runs 123 --dest "$TMP/dest5" --dry-run
[ ! -s "$TMP/dest5/perf-calib-123.tsv" ] && ok || bad "dry-run 竟然落盘了"

echo "PULL_CI_CALIB_TEST $pass/$((pass + fail))"
[ "$fail" = 0 ]
