#!/usr/bin/env bash
# 把「最近一次红」的结论写进 GitHub Step Summary（v0.9.526 / 0.9.528 改吃 JSON）
#
# 只读报表：不参与 READY / 判定 / 阈值，任何失败都退化成一行「取证失败」，绝不拖红 job。
# 用法（CI）：
#   bash scripts/ci-red-summary.sh >> "$GITHUB_STEP_SUMMARY"
# 本机自测：
#   HISTORY=/tmp/fixture.tsv bash scripts/ci-red-summary.sh
#
# v0.9.528：不再对文本行做 sed 解析（`host pctl 100 (n 72)`、`superseded 1 (…→2 green)`
# 这类带括号/空格的字段一旦顺序变动就会静默取错值），改成读 `abs-red-report.py --latest --json`。
# 顺带修掉一个真实退化：`--latest` 判 none 但仍带 superseded 时，旧脚本的
# `[ "$LINE" = "ABS RED | latest | none | red 0" ]` 精确比对失效，于是「无红」这句话消失。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

HISTORY="${HISTORY:-bench/perf-history.tsv}"
ENV_NAME="${PINYIN_IME_SUMMARY_ENV:-ci}"

echo "### 最近一次红（abs 口径）"
echo ""

if [ ! -s "$HISTORY" ]; then
  echo "- 取证跳过：history 为空或不存在（`$HISTORY`）"
  exit 0
fi

# --json 输出严格是一行，取第一条 `{` 开头的即可（前面的 summary 行给人看）。
JSON="$(PYTHONPATH=scripts python3 scripts/abs-red-report.py --history "$HISTORY" --env "$ENV_NAME" \
  --latest --json 2>/dev/null | grep -m1 '^{' || true)"

if [ -z "$JSON" ]; then
  echo "- 取证失败：报表未给出结论（不影响 job 判定）"
  exit 0
fi

# 渲染失败也不能拖红 job：python 侧任何异常都落成一行「取证失败」，再用 || 兜一层。
printf '%s' "$JSON" | python3 -c '
import json, sys

try:
    d = json.load(sys.stdin)
except Exception:
    print("- 取证失败：JSON 解析失败（不影响 job 判定）")
    raise SystemExit(0)


def supers(items):
    """被后续全绿 attempt 覆盖的红：一看就知道「今天曾红过、重跑救回了」。"""
    return "、".join("%s→a%s 绿" % (i["key"], i["green_attempt"]) for i in items)


def human_age(v):
    """age 未知写 unknown，不写 0.0h —— 0 会被读成「刚刚又红了」。"""
    return "unknown" if v is None else "%.1fh" % v


n = d.get("verdict")
sup = d.get("superseded") or []
if n == "none":
    print("- 无红：history 里没有任何 p95 > 阈值的行")
    if sup:
        print("- 窗口内曾有 %d 次红被同 run 更晚的全绿 attempt 覆盖：`%s`" % (len(sup), supers(sup)))
else:
    stale = d.get("stale")
    stale_txt = "unknown" if stale is None else ("y" if stale else "n")
    print("- `%s | %s | p95 %.3f | thr %.3f | pctl %.0f (n %d) | %s | age %s | stale %s | rows %d | verdict %s`" % (
        d["key"], d["host"], d["p95"], d["thr"], d["host_pctl"], d["host_n"],
        d["tag"], human_age(d.get("age_h")), stale_txt, d["rows"], d["verdict"]))
    if sup:
        print("- 已跳过 %d 条被后续全绿 attempt 覆盖的红：`%s`" % (len(sup), supers(sup)))
' || echo "- 取证失败：结论渲染失败（不影响 job 判定）"

# v0.9.532：run 审计（attempts / run-red / superseded / 最近 run）也进 summary。
# 只读；拿不到就整行不打，绝不影响退出码。
RUN_JSON="$(PYTHONPATH=scripts python3 scripts/gate-run-audit.py --history "$HISTORY" --env "$ENV_NAME" \
  --status --json 2>/dev/null | grep -m1 '^{' || true)"
if [ -n "$RUN_JSON" ]; then
  printf '%s' "$RUN_JSON" | python3 -c '
import json, sys

try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)


def brief(tag, obj):
    """`50664492995 a2 ok` + 年龄；缺就用 tag 占位，不编造。"""
    if not obj:
        return "%s -" % tag
    age = obj.get("age_h")
    return "%s `%s`（%s）" % (tag, obj.get("tag") or "-", "未知" if age is None else "%.1fh 前" % age)


print("- run 审计：`attempts %d / attempt-red %d / runs %d / run-red %d / superseded %d`；%s，%s" % (
    d["attempts"], d["attempt_red"], d["runs"], d["run_red"], d["superseded"],
    brief("最近 run", d.get("last")), brief("最近红", d.get("last_red"))))
' || true
fi

echo ""
echo "<sub>数据源 `$HISTORY`；只读报表，不参与门禁判定。命令：`scripts/abs-red-report.py --latest --json`、`scripts/gate-run-audit.py --status --json`</sub>"
