#!/bin/bash
# v0.9.379：pull-ci-history.sh 的离线自测。
# 真下载交给实跑；这里用假 history-sync.sh 验证「挑 run、逐个调用、退出码与计数」。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

# 假仓库：只放 pull-ci-history.sh + 一个可控行为的 history-sync.sh
setup_repo() {
  local dir="$1" mode="$2"
  mkdir -p "$dir/scripts"
  cp "$ROOT/scripts/pull-ci-history.sh" "$dir/scripts/"
  cat > "$dir/scripts/history-sync.sh" <<FAKE
#!/bin/bash
# 假 sync：记录参数、按 mode 返回不同结果
printf '%s\n' "\$*" >> "$dir/calls.log"
mode="$mode"
case "\$mode" in
  skip) echo "HISTORY SYNC | run x | skip no artifact"; exit 0 ;;
  partial) echo "HISTORY SYNC | run x | artifact h | rows +2 / dup 0 | total 1"; echo "TREND SYNC | run x | skip | a1 无 gate=ok 历史样本"; exit 0 ;;
  fail) echo "history-sync: no GitHub token" >&2; exit 2 ;;
  *)    echo "HISTORY SYNC | run x | added 4 / dup 0 | total 1"; exit 0 ;;
esac
FAKE
  chmod +x "$dir/scripts/history-sync.sh"
}

case_help() {
  local out rc
  set +e
  out="$(bash "$ROOT/scripts/pull-ci-history.sh" -h 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q -- '--runs'; then
    echo "FAIL: -h rc=$rc"; fail=1
  fi
}

case_bad_limit() {
  local out rc
  set +e
  out="$(bash "$ROOT/scripts/pull-ci-history.sh" --limit 0 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne 2 ] || ! printf '%s' "$out" | grep -q '在 1–100 之间'; then
    echo "FAIL: --limit 0 rc=$rc out=$out"; fail=1
  fi
}

case_no_token() {
  local repo="$TMP/notoken" out rc
  setup_repo "$repo" ok
  mkdir -p "$TMP/emptyhome"
  set +e
  out="$(cd "$repo" && HOME="$TMP/emptyhome" GITHUB_TOKEN= bash scripts/pull-ci-history.sh --limit 1 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne 2 ] || ! printf '%s' "$out" | grep -q '无 GitHub token'; then
    echo "FAIL: no-token rc=$rc out=$out"; fail=1
  fi
}

case_bad_run_id() {
  local repo="$TMP/badid" out rc
  setup_repo "$repo" ok
  set +e
  out="$(cd "$repo" && bash scripts/pull-ci-history.sh --runs "11,x9" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne 2 ] || ! printf '%s' "$out" | grep -q 'run id 非法'; then
    echo "FAIL: bad run id rc=$rc out=$out"; fail=1
  fi
}

case_two_runs() {
  local repo="$TMP/two" out calls
  setup_repo "$repo" ok
  out="$(cd "$repo" && bash scripts/pull-ci-history.sh --runs "11, 22" 2>/dev/null)"
  if ! printf '%s' "$out" | grep -q 'CI PULL | runs 2 | ok 2 | skip 0 | fail 0'; then
    echo "FAIL: 两 run 汇总不对：$out"; fail=1
  fi
  calls="$(cat "$repo/calls.log")"
  printf '%s' "$calls" | grep -q -- '--run 11' || { echo "FAIL: 未按 run 11 调用"; fail=1; }
  printf '%s' "$calls" | grep -q -- '--run 22' || { echo "FAIL: 未按 run 22 调用（含空格的 id 未裁剪）"; fail=1; }
}

case_partial_skip_is_ok() {
  local repo="$TMP/partial" out
  setup_repo "$repo" partial
  out="$(cd "$repo" && bash scripts/pull-ci-history.sh --runs "66" 2>/dev/null)"
  if ! printf '%s' "$out" | grep -q 'ok 1 | skip 0 | fail 0'; then
    echo "FAIL: 历史入库但趋势跳过被误算整 run skip：$out"; fail=1
  fi
}

case_skip_counted() {
  local repo="$TMP/skip" out
  setup_repo "$repo" skip
  out="$(cd "$repo" && bash scripts/pull-ci-history.sh --runs "33" 2>/dev/null)"
  if ! printf '%s' "$out" | grep -q 'ok 0 | skip 1 | fail 0'; then
    echo "FAIL: skip 计数不对：$out"; fail=1
  fi
}

case_all_failed() {
  local repo="$TMP/failed" out rc
  setup_repo "$repo" fail
  set +e
  out="$(cd "$repo" && bash scripts/pull-ci-history.sh --runs "44" 2>/dev/null)"
  rc=$?
  set -e
  if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q 'fail 1'; then
    echo "FAIL: 全失败 rc=$rc out=$out"; fail=1
  fi
}

case_passthrough() {
  local repo="$TMP/pass" calls
  setup_repo "$repo" ok
  ( cd "$repo" && bash scripts/pull-ci-history.sh --runs "55" --dry-run \
      --history /tmp/h.tsv --trend /tmp/t.tsv >/dev/null 2>&1 )
  calls="$(cat "$repo/calls.log")"
  for flag in '--dry-run' '--history /tmp/h.tsv' '--trend /tmp/t.tsv' '--repo pixian5/pinyin-ime'; do
    if ! printf '%s' "$calls" | grep -q -- "$flag"; then
      echo "FAIL: 未透传 $flag（calls: $calls）"; fail=1
    fi
  done
}

case_help
case_bad_limit
case_no_token
case_bad_run_id
case_two_runs
case_partial_skip_is_ok
case_skip_counted
case_all_failed
case_passthrough

if [ "$fail" -ne 0 ]; then
  echo "PULL_CI_HISTORY_TEST FAIL"
  exit 1
fi
echo "PULL_CI_HISTORY_TEST OK (9/9)"
