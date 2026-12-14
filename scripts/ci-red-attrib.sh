#!/bin/bash
# CI 红跑归因（v0.9.453）
#
# build-eval 失败时在 CI 日志里直接打一行归因，省掉「拉日志 → 翻 GATE DIAG →
# 翻 CALIB JOIN PAIR → 猜是机器慢还是回归」。
#
# 本 run 的标定文件写在仓库根目录（perf-calib-<run>-a<attempt>.tsv），
# 不在 bench/calib 里；这里把它和已回捡的标定合并到临时目录再喂给归因脚本。
# 找不到本 run 标定时退化为「最近一次红跑」，任何情况下都不改变 job 结论。
#
# 用法：bash scripts/ci-red-attrib.sh [run] [attempt]
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RUN="${1:-${GITHUB_RUN_ID:-}}"
ATT="${2:-${GITHUB_RUN_ATTEMPT:-1}}"

WORK="$(mktemp -d /tmp/pinyin-red-attrib.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
if [ -d bench/calib ]; then
    cp bench/calib/*.tsv "$WORK"/ 2>/dev/null || true
fi
if [ -n "$RUN" ] && [ -f "perf-calib-${RUN}-a${ATT}.tsv" ]; then
    cp "perf-calib-${RUN}-a${ATT}.tsv" "$WORK"/
    echo "CI RED ATTRIB | 本 run 标定已并入 | perf-calib-${RUN}-a${ATT}.tsv"
else
    echo "CI RED ATTRIB | 本 run 标定缺失 | 退化为最近一次红跑"
fi

export PYTHONPATH="$ROOT/scripts:${PYTHONPATH:-}"
if [ -n "$RUN" ] && python3 scripts/gate-red-attrib.py --calib-dir "$WORK" --run "$RUN" --attempt "$ATT" 2>/dev/null; then
    exit 0
fi
python3 scripts/gate-red-attrib.py --calib-dir "$WORK" || echo "CI RED ATTRIB | skipped | 无法生成归因"
exit 0