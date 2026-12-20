#!/usr/bin/env bash
# 把「最近一次红」的结论写进 GitHub Step Summary（v0.9.526）
#
# 只读报表：不参与 READY / 判定 / 阈值，任何失败都退化成一行「无结论」，绝不拖红 job。
# 用法（CI）：
#   bash scripts/ci-red-summary.sh >> "$GITHUB_STEP_SUMMARY"
# 本机自测：
#   HISTORY=/tmp/fixture.tsv bash scripts/ci-red-summary.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

HISTORY="${HISTORY:-bench/perf-history.tsv}"
ENV_NAME="${PINYIN_IME_SUMMARY_ENV:-ci}"

echo "### 最近一次红（abs 口径）"
echo ""

if [ ! -s "$HISTORY" ]; then
  echo "- 取证跳过：history 为空或不存在（\`$HISTORY\`）"
  exit 0
fi

LINE="$(PYTHONPATH=scripts python3 scripts/abs-red-report.py --history "$HISTORY" --env "$ENV_NAME" --latest 2>/dev/null \
  | grep -m1 '^ABS RED | latest |' || true)"

if [ -z "$LINE" ]; then
  echo "- 取证失败：报表未给出结论（不影响 job 判定）"
  exit 0
fi

# 机器可读键单独取一份：`superseded_n N` 只在真发生跳过时出现。
SUP_N="$(printf '%s' "$LINE" | sed -n 's/.*| superseded_n \([0-9][0-9]*\).*/\1/p')"
if [ "$LINE" = "ABS RED | latest | none | red 0" ]; then
  echo "- 无红：history 里没有任何 p95 > 阈值的行"
else
  echo "- \`${LINE#ABS RED | latest | }\`"
fi
if [ -n "${SUP_N:-}" ]; then
  echo "- 已跳过 $SUP_N 条被后续全绿 attempt 覆盖的红（\`superseded_n\`）"
fi
echo ""
echo "<sub>数据源 \`$HISTORY\`；只读报表，不参与门禁判定。命令：\`scripts/abs-red-report.py --latest\`</sub>"
