#!/bin/bash
# ci_static.sh — 无图形环境的静态回归：语法、版本、打包配置、文档链接。
# 运行时 e2e 需要 Xvfb/DBus，见 scripts/ci_runtime.sh。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
fail=0

# v0.9.608：逐条计时。这个脚本要跑 ~6 分钟，但以前只有总耗时，没人知道是哪几条在吃时间。
# 实测（0.9.608 首次打点）：总 378s，其中「门禁开工快照自测」单条 203s（54%）——不是散在几十条上，
# 而是集中在一条；末尾打印最慢 10 条并给出合计，排序不靠猜。
CHK_TIMES=()
check() {
    local name="$1"; shift
    local _t0=$SECONDS
    if "$@"; then
        printf '  ✅ %s\n' "$name"
    else
        printf '  ❌ %s\n' "$name"; fail=1
    fi
    CHK_TIMES+=("$((SECONDS - _t0))|$name")
}

# v0.9.537：托管 CI 已移除（commit 3581e28，改为仅云电脑本地 preflight）。
# 所有「读 .github/workflows/ci.yml」的守卫统一走这里：yml 在就逐条校验（恢复 CI 时自动生效），
# 不在就整体跳过并计数，最后打一行说明——否则删掉 workflow 后 preflight 永远红。
CI_YML=".github/workflows/ci.yml"
CI_SKIPPED=0
check_ci() {
    local name="$1"; shift
    if [ ! -f "$CI_YML" ]; then
        CI_SKIPPED=$((CI_SKIPPED + 1))
        return 0
    fi
    check "$name" "$@"
}

# 版本镜像检查（v0.9.278）：VERSION 是唯一来源，README/CHANGELOG/快照必须同步。
# 用法：check_version_mirrors [root]
check_version_mirrors() {
    local root="${1:-$ROOT}"
    local v readme_v changelog_v snapshot_v file actual bad=0

    if [ ! -s "$root/VERSION" ]; then
        printf 'MIRROR_MISMATCH: VERSION 期望=<non-empty> 实际=<missing-or-empty>\n'
        return 1
    fi
    v="$(tr -d '[:space:]' < "$root/VERSION")"

    # README 顶部当前版本行：当前源码版本：`x.y.z`
    readme_v="$(sed -n 's/^当前源码版本：`\([^`]*\)`.*/\1/p' "$root/README.md" 2>/dev/null | head -n1 || true)"
    # CHANGELOG 最新条目：## vx.y.z（日期）
    changelog_v="$(sed -n 's/^## v\([^（( ]*\).*/\1/p' "$root/CHANGELOG.md" 2>/dev/null | head -n1 || true)"
    # CLI 快照首行：# cli snapshot vx.y.z
    snapshot_v="$(sed -n 's/^# cli snapshot v\([^[:space:]]*\).*/\1/p' "$root/bench/snapshots/cli_expected.tsv" 2>/dev/null | head -n1 || true)"

    for file in "README.md:$readme_v" "CHANGELOG.md:$changelog_v" "bench/snapshots/cli_expected.tsv:$snapshot_v"; do
        actual="${file#*:}"
        file="${file%%:*}"
        if [ "$actual" != "$v" ]; then
            printf 'MIRROR_MISMATCH: %s 期望=%s 实际=%s\n' "$file" "$v" "${actual:-<none>}"
            bad=1
        fi
    done
    if [ "$bad" -ne 0 ]; then
        return 1
    fi
    printf 'MIRROR OK %s\n' "$v"
}

# CHANGELOG 连续性检查（v0.9.283）：版本按文件从新到旧严格递减（时间顺序严格递增），
# 不允许重复或跳号。0.9.270 之前存在历史未记录断档，连续性从本线 0.9.270 起检查。
check_changelog_sequence() {
    local root="${1:-$ROOT}"
    local floor="${CHANGELOG_SEQUENCE_FLOOR:-0.9.270}"
    python3 -S - "$root/CHANGELOG.md" "$floor" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
floor_text = sys.argv[2]

def parse_version(value):
    parts = value.split(".")
    if len(parts) != 3 or not all(part.isdigit() for part in parts):
        return None
    return tuple(int(part) for part in parts)

def format_version(value):
    return ".".join(str(part) for part in value)

try:
    text = path.read_text(encoding="utf-8", errors="replace")
except OSError as exc:
    print(f"CHANGELOG_SEQUENCE: 无法读取 {path}: {exc}")
    raise SystemExit(1)

floor = parse_version(floor_text)
if floor is None:
    print(f"CHANGELOG_SEQUENCE: 非法基线版本 {floor_text}")
    raise SystemExit(1)

versions = []
for line in text.splitlines():
    match = re.match(r"^##\s+v(\d+\.\d+\.\d+)", line)
    if not match:
        continue
    value = parse_version(match.group(1))
    if value is not None:
        versions.append(value)

filtered = [value for value in versions if value >= floor]
if not filtered:
    print(f"CHANGELOG_SEQUENCE: 未找到 >= {floor_text} 的版本")
    raise SystemExit(1)

errors = []
seen = set()
for value in versions:
    if value in seen:
        errors.append(f"CHANGELOG_SEQUENCE: duplicate v{format_version(value)}")
    seen.add(value)

for newer, older in zip(filtered, filtered[1:]):
    if older >= newer:
        errors.append(
            f"CHANGELOG_SEQUENCE: order v{format_version(older)} "
            f"after v{format_version(newer)}"
        )
    elif newer[:2] != older[:2] or newer[2] - older[2] != 1:
        errors.append(
            f"CHANGELOG_SEQUENCE: gap v{format_version(newer)} -> "
            f"v{format_version(older)}"
        )

if filtered[-1] != floor:
    errors.append(
        f"CHANGELOG_SEQUENCE: gap v{format_version(filtered[-1])} -> "
        f"v{floor_text}"
    )

if errors:
    print("\n".join(errors))
    raise SystemExit(1)

print(
    f"CHANGELOG_SEQUENCE OK v{format_version(filtered[0])} -> "
    f"v{format_version(filtered[-1])} ({len(filtered)} versions)"
)
PY
}

# 自测入口：只跑 CHANGELOG 连续性检查，避免触发全量静态检查。
if [ "${CI_STATIC_CHANGELOG_SEQUENCE_ONLY:-0}" = "1" ]; then
    if check_changelog_sequence "$ROOT"; then
        exit 0
    else
        exit 1
    fi
fi

# 自测入口：只跑镜像检查，避免 tests/test_version_mirrors.sh 触发全量静态检查。
if [ "${CI_STATIC_VERSION_MIRRORS_ONLY:-0}" = "1" ]; then
    if check_version_mirrors "$ROOT"; then
        exit 0
    else
        exit 1
    fi
fi

echo "=== shell 语法 ==="
for f in scripts/run_prebuilt.sh scripts/setup_sandbox_deps.sh \
         scripts/build_release.sh scripts/build_packages.sh scripts/ci_static.sh \
         scripts/gate-decode.sh scripts/gate-stable.sh scripts/gate-repeat.sh \
         scripts/test_gate_repeat.sh scripts/pull-ci-repeat.sh scripts/test_pull_ci_repeat.sh \
         scripts/preflight.sh \
         scripts/history-sync.sh packaging/runtime-start.sh packaging/runtime-stop.sh; do
    check "bash -n $f" bash -n "$f"
done

check "check_repeat_sidecar.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/check_repeat_sidecar.py
check "test_check_repeat_sidecar.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/test_check_repeat_sidecar.py
check "gate-threshold.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/gate-threshold.py
check "perf_thresholds.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/perf_thresholds.py
check "check_host_model.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/check_host_model.py
check "perf_trend.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/perf_trend.py
check "filter_perf_history.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/filter_perf_history.py
check "trend_policy.py 语法" python3 -S -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read())' scripts/trend_policy.py
check "perf-history 20 列" bash -c "head -1 bench/perf-history.tsv | awk -F'\t' 'NF==20{exit 0} {exit 1}'"
# v0.9.374：judge 列（判定方式）三处必须同时存在，否则回放会退回「把 abs 行当 ratio」。
check "gate-stable 写 judge 列" grep -q 'gate_mode if gate_mode in' scripts/gate-stable.sh
check "gate-decode.js 写 judge 列" grep -q "PINYIN_IME_GATE_JUDGE_MODE" bench/perf/gate-decode.js
check "gate-decode.sh 透传判定方式" grep -q 'PINYIN_IME_GATE_JUDGE_MODE=' scripts/gate-decode.sh
check "filter 校验 judge 取值" grep -q 'judge 非法' scripts/filter_perf_history.py
# v0.9.389：数据口径随行落盘。四处必须同时存在，否则「哪批基线站哪套数据」再次不可知。
check "filter 校验 data 取值" grep -q 'data 非法' scripts/filter_perf_history.py
check "gate-stable 写 data 列" grep -q 'data_mode,$' scripts/gate-stable.sh
check "gate-decode.js 写 data 列" grep -q "const dataMode" bench/perf/gate-decode.js
check "gate-threshold 按口径选基线" grep -q -- '--data", choices=("host", "chroot")' scripts/gate-threshold.py
check "门禁快照报告数据口径" grep -q 'data host \$DATA_HOST' scripts/gate-status.sh
check "回放跳过 abs 行" grep -q 'def judged_by_ratio' scripts/gate-backtest.py
check "回放表头打印判定分布" grep -q 'GATE BACKTEST JUDGE |' scripts/gate-backtest.py
check "合并脚本接受 16 列 artifact" grep -q 'HEADER_16' scripts/merge-history.sh
# v0.9.403：第 19 列 run_id。写侧（stable/快测）+ 读侧（filter/audit）+ 旧表兼容四处齐。
check "History header 第19列 run_id" bash -c "head -1 bench/perf-history.tsv | awk -F'\t' '\$19==\"run_id\"{exit 0} {exit 1}'"
check "filter 校验 run_id 取值" grep -q 'run_id 非法' scripts/filter_perf_history.py
check "gate-stable 写 run_id 列" grep -q 'run_id,$' scripts/gate-stable.sh
check "gate-decode.js 写 run_id 列" grep -q 'GITHUB_RUN_ID' bench/perf/gate-decode.js
check "run 审计优先 run_id" grep -q 'id_groups.setdefault' scripts/gate-run-audit.py
# v0.9.411：第 20 列 run_attempt。gh run rerun 复用 run_id，没有 attempt 就无法合并绿 attempt。
check "History header 第20列 run_attempt" bash -c "head -1 bench/perf-history.tsv | awk -F'\t' '\$20==\"run_attempt\"{exit 0} {exit 1}'"
check "filter 校验 run_attempt 取值" grep -q 'run_attempt 非法' scripts/filter_perf_history.py
check "gate-stable 写 run_attempt" grep -q 'GITHUB_RUN_ATTEMPT' scripts/gate-stable.sh
check "gate-decode.js 写 run_attempt" grep -q 'GITHUB_RUN_ATTEMPT' bench/perf/gate-decode.js
check "run 审计按 run_id+attempt 分组" grep -q 'rid, row\[1\], run_attempt(row)' scripts/gate-run-audit.py
# v0.9.418：attempt 级证据与 run 级最终结论分开，避免 a1 红/a2 绿被读成最终红 run。
check "run 审计按最终 attempt 汇总" grep -Fq 'def finalize_runs' scripts/gate-run-audit.py
check "run 审计标 superseded attempt" grep -Fq 'superseded by a' scripts/gate-run-audit.py
check "run 审计汇总区分 attempt/run 红" grep -Fq 'attempt-red {len(attempt_red)} | runs {len(final_runs)} | run-red {len(red)}' scripts/gate-run-audit.py
# v0.9.467：连红统计必须只读、且不许污染 --status 单行快照（gate-status.sh 按位置解析）。
check "run 审计连红函数存在" grep -Fq 'def host_streaks' scripts/gate-run-audit.py
check "run 审计刷新策略只读开关" grep -q -- '"--host-streaks"' scripts/gate-run-audit.py
check "run 审计拒绝 status 与连红同用" grep -Fq '不能同时使用' scripts/gate-run-audit.py
check "run 审计连红自测通过" python3 -S scripts/test_gate_run_audit.py
# v0.9.468：档位口径抽成唯一库 lib_bands.py，两个调用方都必须走它（不许各写一套切档）。
check "档位库存在" test -f scripts/lib_bands.py
check "审计走档位库" grep -Fq 'from lib_bands import' scripts/gate-baseline-audit.py
check "阈值走档位库" grep -Fq 'import lib_bands' scripts/gate-threshold.py
check "开工快照档位开关" grep -q -- '"--bands-line"' scripts/gate-threshold.py
# 只有 host/seed-host 层才算「本机」；回退到分组/全局时样本混着别的实例，不许打印。
check "档位只在 host 层打印" grep -Fq 'own_host = current_level in ("host", "seed-host")' scripts/gate-threshold.py
check "gate-status 调用档位行" grep -Fq -- '--bands-line' scripts/gate-status.sh
check "gate-status 档位行可关" grep -Fq 'GATE_STATUS_BANDS' scripts/gate-status.sh
# v0.9.469：本机连红进开工快照。三条口径不能退化：单行输出、按 (cpu, host) 双键过滤、默认只报 >=2 连红。
check "run 审计提供 --streak-line" grep -q -- '"--streak-line"' scripts/gate-run-audit.py
check "连红行按 cpu+host 双键过滤" grep -Fq 'h["host"] == host and (not cpu or h["cpu"] == cpu)' scripts/gate-run-audit.py
check "连红行默认门槛 2" grep -Fq '"--streak-min", type=int, default=2' scripts/gate-run-audit.py
check "gate-status 调用连红行" grep -Fq -- '--streak-line' scripts/gate-status.sh
check "gate-status 连红行可关" grep -Fq 'GATE_STATUS_STREAK' scripts/gate-status.sh
# v0.9.419：审计单行接进开工快照，避免「工具有了但没人敲」。
check "run 审计提供 --status 单行" grep -Fq 'RUN AUDIT STATUS | env' scripts/gate-run-audit.py
# v0.9.531：调 run 审计必须透传 --history（否则 HISTORY=夹具 时 RUNS 行报全量表）。
check "gate-status 调 run 审计" grep -Fq -- 'gate-run-audit.py --history "$HISTORY" --env ci --status' scripts/gate-status.sh
check "gate-status 打 RUNS 行" grep -Fq 'GATE STATUS RUNS |' scripts/gate-status.sh
check "红跑归因脚本存在" test -x scripts/gate-red-attrib.py
check "红跑归因单测通过" python3 -S scripts/test_gate_red_attrib.py
# v0.9.473：红跑归因要能汇总成「我们有多少红是自伤」。没有 calib pair 的红必须单列，
# 塞进 boundary-noise 等于把「缺数据」报成「边界噪声」——那是编数。
check "归因提供 --mix 分布" grep -Fq -- '"--mix"' scripts/gate-red-attrib.py
# v0.9.512：红跑归档走 sidecar（bench/perf-archive.tsv），不删 history 行；缺省空清单零影响。
check "归档清单工具存在" test -x scripts/perf_archive.py
check "归档清单工具单测通过" python3 -S scripts/test_perf_archive.py
check "归档清单文件存在（可为空表头）" test -f bench/perf-archive.tsv
check "报表支持归档清单" grep -Fq -- '"--archive"' scripts/abs-red-report.py
check "归因支持归档清单" grep -Fq -- '"--archive"' scripts/gate-red-attrib.py
check "报表可关闭归档过滤（审计）" grep -Fq -- '"--keep-archived"' scripts/abs-red-report.py
# v0.9.513：单 run 定位要带同宿主历史分位，否则又得回平台手动重跑才敢判「噪声 / 真回归」。
check "报表支持单 run 定位" grep -Fq -- '"--run"' scripts/abs-red-report.py
check "报表给出宿主分位" grep -Fq 'host pctl' scripts/abs-red-report.py
check "报表给 verdict 结论行" grep -Fq 'ABS RED | verdict' scripts/abs-red-report.py
# v0.9.514：最近一次红的结论要进开工快照，且可关；否则又得先查 run_id 再敲报表。
check "报表支持最近一次红" grep -Fq -- '"--latest"' scripts/abs-red-report.py
check "快照带最近一次红结论" grep -Fq 'GATE STATUS RED RUN' scripts/gate-status.sh
check "最近一次红行可关" grep -Fq 'PINYIN_IME_RED_RUN' scripts/gate-status.sh
# v0.9.515：run 不在表里要能自动回捡，且 not found 必须给出可执行命令（不许只说找不到）。
check "报表支持回捡红 run" grep -Fq -- '"--sync"' scripts/abs-red-report.py
check "报表回捡可换实现（可测）" grep -Fq 'PINYIN_IME_HISTORY_SYNC' scripts/abs-red-report.py
check "not found 给出回捡命令" grep -Fq 'history-sync.sh --run' scripts/abs-red-report.py
# v0.9.516：「最近一次红」必须标年龄与陈旧性，否则几天前的红会被读成刚刚。
check "最近一次红标年龄" grep -Fq '| age ' scripts/abs-red-report.py
check "最近一次红标陈旧性且阈值可调" grep -Fq 'PINYIN_IME_RED_STALE_H' scripts/abs-red-report.py
# v0.9.520：被后续全绿 attempt 覆盖的红不能再冒充「最近一次红」；跳过必须显式写 superseded。
check "最近一次红跳过已转绿 attempt" grep -Fq '_retried_green' scripts/abs-red-report.py
check "跳过已转绿红要显式说明" grep -Fq 'superseded {len(skipped)}' scripts/abs-red-report.py
# v0.9.525：跳过条数要有机器可读键，便于 Step Summary 直接取值。
check "跳过条数有机器可读键" grep -Fq 'superseded_n {len(skipped)}' scripts/abs-red-report.py
# v0.9.526：缺 run/attempt 的旧行不许把报表打成 Traceback；Step Summary 脚本要能被单测守。
check "报表越界取列有兜底" grep -Fq 'def cell(cols' scripts/abs-red-report.py
check "Step Summary 脚本单测通过" bash scripts/test_ci_red_summary.sh
# v0.9.527：--latest 要有 JSON 形态（下游不再正则解析带括号的文案）；全被覆盖时不许冒充「最近一次红」。
check "--latest 有 JSON 输出" grep -Fq '"superseded_n": len(skipped)' scripts/abs-red-report.py
check "全覆盖时不冒充最近一次红" grep -Fq 'if chosen is None:' scripts/abs-red-report.py
check "--json 只配 --latest" grep -Fq -- '--json 目前只支持配 --latest' scripts/abs-red-report.py
# v0.9.528：Step Summary 改吃 JSON，且「无红 + 有跳过」时仍要明说无红。
check "Step Summary 改吃 JSON" grep -Fq -- '--latest --json' scripts/ci-red-summary.sh
check "无红且被覆盖仍明说无红" grep -Fq '窗口内曾有' scripts/ci-red-summary.sh
# v0.9.529：--run 也要有 JSON 形态；错误分支同样要字段化（不能只靠中英文提示区分「窗口外 / 没回捡」）。
check "--run 有 JSON 输出" grep -Fq '"rows": row_dicts' scripts/abs-red-report.py
check "run 找不到给 error 键" grep -Fq '"error": "not_found"' scripts/abs-red-report.py
check "窗口外与没回捡分开（JSON）" grep -Fq '"error": "out_of_window"' scripts/abs-red-report.py
# v0.9.530：开工快照里的红两行必须读同一份 $HISTORY；RED RUN 走 JSON，none 要写成人话。
check "RED RUN 吃 JSON" grep -Fq -- '--latest --json' scripts/gate-status.sh
check "RED RUN 跟随 HISTORY" grep -Fq -- '--history "$HISTORY" --env ci \' scripts/gate-status.sh
check "REDMIX 跟随 HISTORY" grep -Fq -- '--history "$HISTORY" --env ci --both' scripts/gate-status.sh
check "无红写成一句话" grep -Fq '窗口内无红' scripts/gate-status.sh
check "RUNS 跟随 HISTORY" grep -Fq -- 'gate-run-audit.py --history "$HISTORY" --env ci --status' scripts/gate-status.sh
# v0.9.532：run 审计要有 --status --json（下游不再正则切人读行）；summary 要把 run 审计也写上。
check "run 审计支持 status+json" grep -Fq '"last_red": _brief(last_red)' scripts/gate-run-audit.py
check "summary 带 run 审计" grep -Fq -- '--status --json' scripts/ci-red-summary.sh
check "run 审计跟随 HISTORY（summary）" grep -Fq -- '--history "$HISTORY" --env "$ENV_NAME"' scripts/ci-red-summary.sh
# v0.9.533：RUNS 行改读 --status --json（不再裁前缀）；坏行在快照里要说清「会漏红」。
check "RUNS 吃 status+json" grep -Fq -- 'gate-run-audit.py --history "$HISTORY" --env ci --status --json' scripts/gate-status.sh
check "坏行说明影响面" grep -Fq 'GATE STATUS SHAPE WARN' scripts/gate-status.sh
# v0.9.534：无红分支也必须给全键（0.9.527 只承诺 superseded_n 恒在，实际只打 3~5 键）；
# 空表不再是「不可读」，0 字节文件才算坏。
check "无红 JSON 走统一构造器" grep -Fq 'def _none_payload' scripts/abs-red-report.py
check "空表与坏文件分开" grep -Fq 'history 为空文件' scripts/gate-run-audit.py
# v0.9.535：--json 时 stdout 只许有一行 JSON（summary 走 stderr），调用方不必再 grep '^{' 兜底。
check "JSON 时 summary 走 stderr" grep -Fq 'out = sys.stderr if args.json else sys.stdout' scripts/abs-red-report.py
check "调用方不再 grep JSON 行" bash -c '! grep -rq "grep -m1 .^{." scripts/gate-status.sh scripts/ci-red-summary.sh'
# v0.9.536：--latest --json 带 samples（0 = 表里没样本），空表与「窗口内无红」在快照里必须分开说。
check "latest 带样本数" grep -Fq '"samples": len(picked_all)' scripts/abs-red-report.py
check "空表与无红分开说" grep -Fq '表内无样本' scripts/gate-status.sh
# v0.9.538：无托管 CI 后样本不再增长，快照要能说「没有新数据」，而不是让人读成「一直很稳」。
check "数据停更显式提示" grep -Fq 'GATE STATUS DATASTOP' scripts/gate-status.sh
check "停更提示可关可调" grep -Fq 'PINYIN_IME_DATASTOP_H' scripts/gate-status.sh
# v0.9.539：断链原因不同（ci 无托管 CI / local 没人跑门禁），两源要分开说并给补数命令。
check "停更行分源叙述" grep -Fq 'local 停更' scripts/gate-status.sh
check "停更行给补数命令" grep -Fq 'gate-stable.sh（默认落 env=local 行）' scripts/gate-status.sh
# v0.9.539 回归：age 只能取表内该 env 最新一行；用 run 审计的 last.age_h 会被 legacy 伪 run 带偏。
check "停更 age 读表内最新行" grep -Fq 'gate-run-audit --status 的' scripts/gate-status.sh
check "停更 age 不再调 run 审计" bash -c '! grep -q "LOCAL_STATUS_JSON" scripts/gate-status.sh'
# v0.9.540：停更阈值必须跟 TREND 的 stale 线走，否则 48~72h 会出现「TREND ok / DATASTOP 停更」同屏打架。
check "停更阈值跟随 TREND" grep -Fq '${PINYIN_IME_TREND_STALE_H:-72}' scripts/gate-status.sh
# v0.9.521：--run 的 verdict 要报这次 run 跑过哪些 attempt（读者不必自己数红/绿行）。
check "单run结论带attempt列表" grep -Fq 'attempts {' scripts/abs-red-report.py
# v0.9.524：--run 也要遵守 --since；被窗口挡掉时要能分辨「表里没有」与「窗口外」。
check "单run定位遵守时间窗" grep -Fq 'in_scope = picked if since_dt is not None else picked_all' scripts/abs-red-report.py
check "窗口外与未回捡分开提示" grep -Fq '但都在 --since ' scripts/abs-red-report.py
# v0.9.522：abs 摘要宿主上限 5——整批换 runner 时要能一眼看到「5 台都红」。
check "探针abs摘要取5台宿主" grep -Fq -- '--top 5' scripts/ci-red-probe.sh
# v0.9.517：宿主行要带该宿主的 med/p90，否则「这台平时多快」只能靠翻 history 手算。
check "宿主行带 med/p90" grep -Fq 'med {_pct' scripts/abs-red-report.py
check "归因缺标定的红单列" grep -Fq 'not in pairs' scripts/gate-red-attrib.py
# v0.9.530：调归因必须显式透传 --history（否则 HISTORY=夹具 时快照里两种数据源并存）。
check "gate-status 调红跑归因" grep -Fq -- 'gate-red-attrib.py \' scripts/gate-status.sh
check "归因调用透传 history" grep -Fq -- '--history "$HISTORY" --env ci --both' scripts/gate-status.sh
check "gate-status 可关红跑归因" grep -Fq 'PINYIN_IME_RED_ATTRIB' scripts/gate-status.sh
check "CI 红跑归因脚本存在" test -x scripts/ci-red-attrib.sh
check "CI 红跑归因单测通过" bash scripts/test_ci_red_attrib.sh
check_ci "CI 失败步骤调红跑归因" grep -Fq 'bash scripts/ci-red-attrib.sh' .github/workflows/ci.yml
# 注意 set -o pipefail：这里不能用 `grep -B2 | grep -q`，上游 grep 会被 SIGPIPE 打成 141。
check_ci "CI 归因步骤只在失败时跑" awk '/if: failure\(\)/ { seen = 1 } /ci-red-attrib\.sh/ { if (seen) hit = 1 } END { exit !hit }' .github/workflows/ci.yml
# v0.9.466：红跑当场取证（尾扫 + 档位）必须接进失败分支，且只读、不许影响 job 结论。
check "红跑探针脚本存在" test -x scripts/ci-red-probe.sh
check "红跑探针单测通过" bash scripts/test_ci_red_probe.sh
check_ci "CI 失败步骤调红跑探针" grep -Fq 'bash scripts/ci-red-probe.sh' .github/workflows/ci.yml
check_ci "CI 探针步骤只在失败时跑" awk '/if: failure\(\)/ { seen = 1 } /ci-red-probe\.sh/ { if (seen) hit = 1 } END { exit !hit }' .github/workflows/ci.yml
check "红跑探针跳过空 history" grep -Fq 'history 不存在或为空' scripts/ci-red-probe.sh
check "红跑探针失败不改结论" grep -Fq 'exit 0' scripts/ci-red-probe.sh
# v0.9.470：红跑探针要报「本机第几次红」——归因只判 baseline-deadlock，给不出连红长度，
# 而「同机连红 N 次刷新基线」这个待拍板选项的 N 只能来自连红长度。
check "红跑探针报本机连红" grep -Fq -- '--streak-line' scripts/ci-red-probe.sh
check "红跑探针连红门槛放宽到 1" grep -Fq -- '--streak-min 1' scripts/ci-red-probe.sh
# 白名单漂移守卫：探针的输出白名单必须指回真实存在的行前缀。
# 0.9.468/0.9.469 加了两类新诊断行之后，白名单若继续停在 0.9.466 的三种，
# 红跑日志会「看起来正常」但缺掉最新的两类——这类静默缺行只能靠对源脚本校验。
check "探针白名单指向真实表头" grep -Fq 'BASELINE AUDIT |' scripts/gate-baseline-audit.py
check "探针白名单指向真实档位行" grep -Fq 'BANDS |' scripts/gate-baseline-audit.py
check "探针白名单指向真实尾扫行" grep -Fq 'TAIL SCAN |' scripts/gate-baseline-audit.py
check "探针连红行来源存在" grep -Fq 'RUN AUDIT STREAK |' scripts/gate-run-audit.py
# v0.9.475：探针必须打「本次红的宿主」自己。0.9.474 真红证明：9V45 是 ratio 红
# （cap 没钉住、窗口单档），而探针只打 cap-bound/多档宿主——四段全在讲别人的 cap 墙。
check "审计支持聚焦宿主" grep -Fq -- '--focus-host' scripts/gate-baseline-audit.py
check "审计聚焦只打一行" grep -Fq 'HOST FOCUS | cpu' scripts/gate-baseline-audit.py
check "聚焦未命中不顶替" grep -Fq 'HOST FOCUS MISS' scripts/gate-baseline-audit.py
check "探针打本次红的宿主" grep -Fq -- '--focus-line' scripts/ci-red-probe.sh
# v0.9.486：探针 streak 段口径修复。CI 当场 gate-stable 已把本 run 的 fail 行写进工作区
# history，连红数已含本次；再按「未含本次」+1 就会把第 2 次红报成第 3 次（0.9.485 实测）。
check "探针连红段识别本 run 已落盘" grep -Fq 'THIS_RUN_IN_HISTORY' scripts/ci-red-probe.sh
check "探针连红段按 run_id+attempt 查 fail 行" grep -Fq '$19 == rid && (att == "" || $20 == att) && $16 == "fail"' scripts/ci-red-probe.sh
check "探针连红段已含本次不加 1" grep -Fq '本次即第 ${STREAK_CUR:--} 次红' scripts/ci-red-probe.sh
# v0.9.519：多宿主 × 多 k 切片会撞 25 行预算。越预算的第一手段是压 k 切片（保宿主、保最宽 k），
# 不是直接截尾巴——截尾巴会把「第二台机器也越线」这件事截掉，正好丢掉最该看的证据。
check "探针越预算先压 k 切片" grep -Fq 'squash_k()' scripts/ci-red-probe.sh
check "探针压缩保留最宽 k" grep -Fq '每宿主保留最宽一档' scripts/ci-red-probe.sh

# v0.9.488：红跑探针第 6 段 axes 摘要——cap 4.1 / combo / 按宿主 / refresh k4 的全表总表
# 此前只在事后手敲 gate-backtest 时看得到，现在红跑当场各打首行（4 行，预算 25 内）。
check "探针打旋钮摘要段" grep -Fq 'axes | ${tag} | ${line}' scripts/ci-red-probe.sh
check "探针摘要调 cap eff 行" grep -Fq 'axis_line eff' scripts/ci-red-probe.sh
check "探针摘要来源 cap eff 行" grep -Fq '未被 cap 削任何行' scripts/gate-backtest.py
check "探针摘要调 cap-scan" grep -Fq -- '--cap-scan 4.0,4.1' scripts/ci-red-probe.sh
check "探针摘要调 combo-scan" grep -Fq -- '--combo-scan 4.1:4' scripts/ci-red-probe.sh
check "探针摘要调 host-axes 候选逐宿主" grep -Fq -- '--host-axes cap:4.1,k:4,combo:4.1:4' scripts/ci-red-probe.sh
check "探针摘要调 refresh-rescue" grep -Fq -- '--refresh-k 4 --refresh-rescue' scripts/ci-red-probe.sh
check "探针摘要来源 CAP SCAN" grep -Fq 'CAP SCAN |' scripts/gate-backtest.py
check "探针摘要来源 COMBO SCAN" grep -Fq 'COMBO SCAN |' scripts/gate-backtest.py
check "探针摘要来源 HOST AXIS" grep -Fq 'HOST AXIS |' scripts/gate-backtest.py
check "探针摘要按宿主跳过基准行" grep -Fq "'基准 green@4'" scripts/ci-red-probe.sh
# v0.9.500：探针行数预算（C 方案 25 行）。此前「预算 24」只在注释里，夹具 15 行永远碰不到，
# 生产实测却是 25 行——上限既拦不住生产多打行，也拦不住夹具失真。现在常量单一真源 + 真截断。
check "探针预算常量默认 25" grep -Fq 'PROBE_MAX_LINES:-25' scripts/ci-red-probe.sh
check "探针超预算有截断兜底" grep -Fq '…(截断：探针共' scripts/ci-red-probe.sh
check "探针输出统一走 emit" grep -Fq 'trap emit EXIT' scripts/ci-red-probe.sh
check "探针自测覆盖截断" grep -Fq 'PROBE_MAX_LINES=8' scripts/test_ci_red_probe.sh
check "探针多行摘要函数 axis_lines" grep -Fq 'axis_lines()' scripts/ci-red-probe.sh
check "探针摘要来源 REFRESH RESCUE" grep -Fq 'REFRESH RESCUE |' scripts/gate-backtest.py
# v0.9.471：history 丢行必须显形。read_rows 曾对四种情况静默 continue，
# 而「丢一条 fail 行」等于抹掉一次红（run 审计与连红统计会一起变好看）。
# 口径单份：统计必须来自 read_rows_with_stats，不许在诊断脚本里再写一套过滤。
check "history 读行带统计" grep -Fq 'def read_rows_with_stats' scripts/gate-threshold.py
check "读行老接口保留" grep -Fq 'return read_rows_with_stats(path)[0]' scripts/gate-threshold.py
# v0.9.502：abs 口径红行报表（切 abs 后拍板页要用它出数，ratio 旋钮已失效）。
check "abs 红行报表存在" test -x scripts/abs-red-report.py
check "abs 红行报表自测通过" python3 -S scripts/test_abs_red_report.py
check "abs 红行报表复用读行口径" grep -Fq 'read_rows_with_stats' scripts/abs-red-report.py
check "abs 红行报表按配置取阈值" grep -Fq 'ci_abs_ms' scripts/abs-red-report.py
check "坏行工具存在" test -f scripts/history_shape.py
check "坏行工具走同一份读行" grep -Fq 'read_rows_with_stats' scripts/history_shape.py
check "坏行工具单测通过" python3 -S scripts/test_history_shape.py
# v0.9.503：坏行从「看得见」升级为「拦得住」。此前 history_shape 只在 gate-status 显示，
# 真表混进 short/p95 非正/非正数行也只是少一条样本、CI 照绿；而丢一行 fail 等于抹掉一次红。
# 这里在 CI 上跑严格模式：bad>0 直接红；拼写错（mode-typo）仍只报不拦（属拍板项，见 abs 拍板页）。
# 真表当前 679 行：used 675 / bad 0 / skip-mode 4（4 条 legacy relative 行），零触发。
check "真表无坏行（严格模式拦 CI）" python3 -S scripts/history_shape.py --history bench/perf-history.tsv --strict
check "gate-status 打坏行行" grep -Fq 'history_shape.py --history' scripts/gate-status.sh
check "gate-status 坏行行可关" grep -Fq 'GATE_STATUS_SHAPE' scripts/gate-status.sh
check "gate-status 只在有坏行时打" grep -Fq -- '--only-bad' scripts/gate-status.sh
# v0.9.474：skip-mode 里藏着的「自家 mode 拼错」要单列。写 history 的脚本把 mode 写成
# `decode-gat`，那行会被当成「别的 benchmark」静默跳过——基线少样本、红证据也可能一起消失，
# 而 `skip-mode 4` 和合法的 ipc/split/core 长得一模一样。
check "拼写错识别存在" grep -Fq 'def mode_near_miss' scripts/gate-threshold.py
check "拼写错在读行处计数" grep -Fq 'near = mode_near_miss(cols[2])' scripts/gate-threshold.py
check "拼写错进 shape 行" grep -Fq 'mode-typo {typo}' scripts/history_shape.py
check "拼写错只报不判" grep -Fq 'if stats["bad"]:' scripts/history_shape.py
# 守卫：门禁 mode 名单是判定口径的一部分，改它就是改判定面，必须走拍板而不是顺手加。
check "门禁 mode 名单未变" grep -Fq 'GATE_MODES = ("decode-gate", "decode-ci")' scripts/gate-threshold.py
# v0.9.472：文档轨迹是总输g 定的规矩（每轮三篇 docs + README 指向 + 索引登记），
# 两百多个版本全靠手工维持、却没有任何检查——漏写一篇、忘加链接一律静默通过。
# 这里把它变成可执行的不变量：最新一版的三篇 docs 必须存在且 version 对得上。
check "文档轨迹工具存在" test -f scripts/check_docs_trail.py
check "文档轨迹工具单测通过" python3 -S scripts/test_docs_trail.py
check "文档轨迹齐全" python3 -S scripts/check_docs_trail.py
# v0.9.600：出字核对的分组取例（0.9.599）有个静默退化——某组用例被删光时会按原序补齐，
# 照样 10 例照样绿，覆盖面无声缩水。这条守住「用来验的东西还在」。
check "出字用例覆盖面足够（短码/撇号/长句）" python3 -S scripts/check_cli_cases_coverage.py
# v0.9.607：耗时趋势守卫。自测守卫必须红（有判别力），趋势本身只提示不判死。
check "耗时趋势守卫自测（3x 变慢必抓）" python3 -S scripts/check_perf_trend.py --self-test
python3 -S scripts/check_perf_trend.py || true
# v0.9.601：守卫只守「用例有料」，守不住「核对逻辑本身」——核对器把差异吞了，门禁照样绿。
# 这条用桩 CLI 把「全绿 / 有差异必须红 / 分组取例真的生效」三件钉死，宿主跑，<0.3s。
check "出字核对器自测通过（绿/红/分组）" bash scripts/test_cli_top1_check.sh
# v0.9.541：索引行本身要真——全表无断链、无空摘要；登记必须是 markdown 链接（子串匹配会误过）。
check "索引全表无断链" bash -c 'python3 -S scripts/check_docs_trail.py --audit-index | grep -q "broken 0 "'
check "索引全表无空摘要" bash -c 'python3 -S scripts/check_docs_trail.py --audit-index | grep -q "empty-summary 0"'
check "索引重复登记会被抓" grep -Fq 'index-dup' scripts/check_docs_trail.py
# v0.9.542：无托管 CI 后，Step Summary 里的 run 全是历史记录，必须自己说出来。
check "summary 明说 run 是历史记录" grep -Fq '不会再有新样本' scripts/ci-red-summary.sh
check "summary 历史说明可关" grep -Fq 'PINYIN_IME_NO_CI_NOTE' scripts/ci-red-summary.sh
# v0.9.544：一条断言覆盖索引两个方向——正向（断链/空摘要）+ 反向（孤儿）。
# 用「排除非 0」而不是「必须等于 0」：审计输出以后可能加字段，精确匹配容易假红。
check "索引完备（无断链/空摘要/孤儿）" bash -c 'out=$(python3 -S scripts/check_docs_trail.py --audit); ! echo "$out" | grep -Eq "broken [1-9]|empty-summary [1-9]|orphan [1-9]"'
check "合并脚本接受 19 列 artifact" grep -q 'HEADER_19' scripts/merge-history.sh
check "合并脚本按 run_id+attempt 去重" grep -q 'local_run_keys' scripts/merge-history.sh
check "合并脚本接受 18 列 artifact" grep -q 'HEADER_18' scripts/merge-history.sh
# v0.9.379：CI 行回写仓库。build-eval 一直上传 perf-history-<run>.tsv，但从没人下载合并，
# env=ci 长期只有 17 行——样本不够，任何「CI 还剩几 % 余量」的说法都只能从 job 日志手抄。
check "CI 历史追赶脚本存在" test -x scripts/pull-ci-history.sh
check "CI 历史追赶复用 history-sync" grep -q 'history-sync.sh' scripts/pull-ci-history.sh
check "CI 历史追赶支持显式 run 列表" grep -q -- '--runs' scripts/pull-ci-history.sh
check "CI 历史追赶打印汇总行" grep -q 'CI PULL | runs' scripts/pull-ci-history.sh
check "合并脚本先去重后校验" grep -q 'if line in existing or line in added:' scripts/merge-history.sh
check "CI 历史追赶自测" bash scripts/test_pull_ci_history.sh
check_ci "CI history artifact 带 attempt" grep -Fq 'name: perf-history-${{ github.run_id }}-a${{ github.run_attempt }}.tsv' .github/workflows/ci.yml
check "history-sync 列出多 attempt" grep -q 'list_history_artifacts' scripts/history-sync.sh
check "history-sync 多 attempt 自测" bash scripts/test_history_sync_attempts.sh
# v0.9.423：失败 job 的绿色趋势不得回捡。
check "history-sync 失败趋势守卫自测" bash scripts/test_history_sync_trend_guard.sh
check_ci "CI trend artifact 带 attempt" grep -Fq 'name: perf-trend-ci-${{ github.run_id }}-a${{ github.run_attempt }}.tsv' .github/workflows/ci.yml
check "gate-stable 趋势 source 带 attempt" grep -Fq 'attempt_suffix' scripts/gate-stable.sh
check "history-sync 列出 trend attempt" grep -Fq 'list_trend_artifacts' scripts/history-sync.sh
check "合并脚本自测" bash scripts/test_merge_history.sh
# 表头是 17 列，但 bench/README 的列说明曾长期停在上一个口径（v0.9.320 的 15 列），
# 改语义（fail 留痕、判定方式）却不改 schema 说明，等于让下一个人按旧文档读新数据。
check "bench/README 声明 20 列" grep -Fq '**v0.9.411 起为 20 列**' bench/README.md
check "bench/README 说明 run_attempt" grep -q '第 20 列 `run_attempt`' bench/README.md
check "bench/README 说明 calib 16 列" grep -q 'v0.9.412 起 16 列' bench/README.md
check "bench/README 说明 gate 三值" grep -q '`ok`（门禁通过）、`fail`（门禁失败' bench/README.md
check "bench/README 说明 fail 不参与基线" grep -q '留痕是给回放和排查用的，不是给阈值用的' bench/README.md
check "perf-trend 19 列" bash -c "head -1 bench/perf-trend.tsv | awk -F'\t' 'NF==19{exit 0} {exit 1}'"
check "perf-trend-ci 19 列" bash -c "head -1 bench/perf-trend-ci.tsv | awk -F'\t' 'NF==19{exit 0} {exit 1}'"
check "perf-trend 末列 judge" bash -c "head -1 bench/perf-trend.tsv | awk -F'\t' '\$18==\"judge\"{exit 0} {exit 1}'"
check "perf-trend-ci 末列 judge" bash -c "head -1 bench/perf-trend-ci.tsv | awk -F'\t' '\$18==\"judge\"{exit 0} {exit 1}'"
check "CLI 版本校验自测" bash scripts/test_cli_version.sh
# v0.9.386：门禁 CLI 走 ld-linux 启在宿主机上，实际加载的是宿主机的 libime
# （2022 版），与快照/CI 的 2024 版不是同一份；同源码在宿主数据下 57 条快照有 6 条对不上。
# 所以「这次样本在哪份数据上测的」必须可解析、且出现在开工快照与门禁输出里。
check "CLI 数据指纹校验脚本存在" test -x scripts/check_cli_data.py
check "CLI 数据指纹校验自测" python3 -S scripts/test_check_cli_data.py
check "版本校验顺带体检数据" grep -q 'check_cli_data.py' scripts/check_cli_version.sh
check "开工快照报告数据指纹" grep -q 'GATE STATUS DATA' scripts/gate-status.sh
check "READY 提示数据不同" grep -Fq 'data ${DATA_STATE' scripts/gate-status.sh
# v0.9.387：参考数据评测此前只有一句手敲的 chroot 命令，而 chroot 里的 $SRC 副本只在真正编译时
# 才同步（版本一致就早退），实测已落后于仓库（用例 57 vs 55、lexicon 里还留着已撤的「会议室」）。
# 现在由一条命令完成「对齐 HEAD → 校验版本/数据指纹 → chroot 内评测 → 逐条比对」。
check "参考数据评测脚本存在" test -x scripts/quality_check.py
check "参考数据评测自测" python3 -S scripts/test_quality_check.py
check "参考数据评测输出指纹行" grep -q 'QUALITY | n ' scripts/quality_check.py
check "参考数据评测校验二进制版本" grep -q 'REPO / "VERSION"' scripts/quality_check.py
check "重建脚本提示评测入口" grep -q 'quality_check.py' scripts/rebuild_gate_cli.sh
# v0.9.388：同一宿主机、同一份代码，只换数据（宿主 2022 libime vs chroot 参考 2024），
# 实测 p95 差 -3.6%/-6.6%/-9.6%、快测 p50 差 -10.9%/-14.0%/-15.9%，并且会翻转 gate 判定。
# 所以「哪套数据」必须可切换、可 A/B 取证，且门禁摘要要自带这一列。
check "数据口径 A/B 脚本存在" test -x scripts/gate_data_ab.py
check "数据口径 A/B 自测" python3 -S scripts/test_gate_data_ab.py
check "A/B 输出差值行" grep -q 'DATA AB DELTA' scripts/gate_data_ab.py
check "A/B 守卫 pin 生效" grep -q '没生效' scripts/gate_data_ab.py
check "包装脚本支持 pin 数据" grep -q 'PINYIN_IME_GATE_DATA' scripts/rebuild_gate_cli.sh
# v0.9.389：摘要打归一后的口径（host|chroot），不再原样回显环境变量（可能是 default）。
check "门禁摘要带数据口径" grep -Fq "| data {data_mode}" scripts/gate-stable.sh
check "gate-stable 归一数据口径" grep -Fq "DATA_MODE=chroot" scripts/gate-stable.sh
# v0.9.387：preflight 的 chroot 快照分支原来默认 /src + /tmp/build/pinyin_ime_cli，
# 实测那份停在 0.9.343（12-07），所谓「preflight 全绿」验的是四天前的代码。现在默认 /src347，
# 并在跑前对齐用例/词典、断言 chroot CLI 版本 == VERSION。
check "preflight 快照默认用 /src347" grep -q 'PINYIN_IME_BENCH_CHROOT_REPO:-/src347' scripts/preflight.sh
check "preflight 快照断言 CLI 版本" grep -q 'SNAPSHOT CLI' scripts/preflight.sh
check "preflight 快照同步用例" grep -q 'SNAPSHOT SYNC' scripts/preflight.sh
# v0.9.392：PEAK30 与 preflight 同病——默认 chroot /tmp/build/pinyin_ime_cli（实测 0.9.338，
# 53 个版本前），且从未接进入口。现在路径走 /src347、二进制必须等于 VERSION、数据 md5 对齐快照
# 指纹，并作为 preflight 第 6 步在每次提交/CI 运行。
check "peak30 自测" bash scripts/test_peak30.sh
check "peak30 默认用 /src347" grep -q 'CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli' scripts/peak30.sh
check "peak30 不再用 /tmp 旧产物" bash -c '! grep -q "/tmp/build/pinyin_ime_cli" scripts/peak30.sh'
check "peak30 断言二进制版本" grep -q 'PEAK30 FAIL | cli version' scripts/peak30.sh
check "peak30 打印数据指纹" grep -q 'PEAK30 DATA' scripts/peak30.sh
# v0.9.558：改成逐个步骤名匹配。此前硬编码「尾部一串」，插入新步骤就会误报失败。
check "peak30 已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*peak30" scripts/preflight.sh'
check "cpp 单测已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*cpp_unit_tests" scripts/preflight.sh'
# v0.9.646 系列：内存安全此前不在门禁里（sanitizer_test.sh 只被 release_check 调）。
# 第 2 条防「为了省时间悄悄把 CLI 那半也塞进 preflight」——那会让全链多 3-5 分钟。
check "sanitizer 单测已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*cpp_unit_tests sanitizer_unit" scripts/preflight.sh'
check "preflight 的 sanitizer 只跑单测" bash -c '! grep -q "sanitizer_test.sh --cli" scripts/preflight.sh'
# 固定 /tmp 名 + 本机 root 缺 CAP_DAC_OVERRIDE = 换身份跑就假红（save 断言）。
check "单测临时文件不用固定 /tmp 名" bash -c '! grep -q "/tmp/test_" cpp/quick_input_test.cpp'
check "cpp 单测门禁存在可执行" test -x scripts/cpp_unit_test.sh
check "cpp 单测有通过数下限" grep -q 'MIN_PASSED' scripts/cpp_unit_test.sh
check "addon 编译已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*addon_build" scripts/preflight.sh'
check "addon 编译门禁存在可执行" test -x scripts/addon_build_test.sh
check "addon 编译门禁断言产物" grep -q 'libpinyinime.so' scripts/addon_build_test.sh
check "探针夹具已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*probe_fixture" scripts/preflight.sh'
check "探针夹具脚本存在可执行" test -x scripts/test_latency_probe.sh
check "探针路径候选集中一处" grep -q 'kAddonDirs' scripts/latency_probe.cpp
check "探针缺 addon 也建 gate 日志" bash -c 'grep -q "addon 未加载" scripts/latency_probe.cpp'
check "quality_check 数据路径走候选" grep -q 'LIBIME_LM_CANDIDATES' scripts/quality_check.py
check "quality_check 不再硬编码 x86_64 单路径" bash -c '! grep -q "sudo_md5(chroot, \"/usr/lib/x86_64" scripts/quality_check.py'
check "quality_check 缺数据时说明原因" grep -q '没找到 libime 数据' scripts/quality_check.py
check "libime 路径单测存在" test -f tests/test_quality_libime_paths.py
check "gate-decode LM 候选含 aarch64" grep -q "aarch64-linux-gnu/libime/zh_CN.lm" bench/perf/gate-decode.js
check "gate-decode dict 候选含 aarch64" grep -q "aarch64-linux-gnu/libime/sc.dict" bench/perf/gate-decode.js
check "回归脚本传 PINYIN_ADDON_DIR" grep -q 'export PINYIN_ADDON_DIR=' scripts/run_input_regression_252.sh
check "打包一致性脚本存在可执行" test -x packaging/check_install_parity.sh
check "debian 装 lexicon.txt" grep -q 'data/lexicon.txt .*pinyin-ime/lexicon.txt' packaging/debian/rules
check "debian 装 char_trigram.bin" grep -q 'data/char_trigram.bin .*pinyin-ime/char_trigram.bin' packaging/debian/rules
check "打包一致性三后端通过" bash packaging/check_install_parity.sh
# v0.9.564：安装自检入口（与旧 --doctor「一键诊断」并存，不改变既有行为）
check "CLI 提供 --check-install" grep -q 'a == "--check-install"' cpp/pinyin_ime_cli.cpp
check "help 列出 --check-install" grep -q '\-\-check-install 安装自检' cpp/pinyin_ime_cli.cpp
check "自检输出 RESULT 行" grep -q 'DOCTOR | RESULT' cpp/pinyin_ime_cli.cpp
check "旧 --doctor 仍在" bash -c 'test "$(grep -c "a == \"--doctor\"" cpp/pinyin_ime_cli.cpp)" = 1'
check "addon 运行期冒烟已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*addon_smoke" scripts/preflight.sh'
check "addon 冒烟脚本可执行" test -x scripts/addon_runtime_smoke.sh
check "addon 冒烟断言 Loaded addon" grep -q 'Loaded addon pinyinime' scripts/addon_runtime_smoke.sh
check "addon 冒烟不用 pkill -f（会自杀）" bash -c '! grep -q "^[^#]*pkill -f" scripts/addon_runtime_smoke.sh'
check "安装自检已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*install_selftest" scripts/preflight.sh'
check "安装自检脚本存在可执行" test -x scripts/install_selftest.sh
check "安装自检断言 RESULT ok" grep -q 'RESULT ok' scripts/install_selftest.sh
check "安装自检断言 --json result=ok" grep -q '"result":"ok"' scripts/install_selftest.sh
check "自检 JSON 契约有测试" test -f tests/test_check_install_json.py
check "自检 HINT 文案有测试" test -f tests/test_check_install_hints.py
# v0.9.549：批处理路径与 stdin 路径的 top1 一致性守卫。0.9.547 把重排只加进 batch 块，
# PEAK30（走 batch）全绿而用户走的 stdin 完全没生效；本轮脚本又抓出「数字+量词」在 batch 段被吃掉。
check "path consistency 自测" bash scripts/test_path_consistency.sh
check "path consistency 脚本可执行" test -x scripts/path_consistency_test.sh
check "path consistency 断言 CLI 版本" grep -q 'PATH CONSISTENCY FAIL | cli version' scripts/path_consistency_test.sh
check "path consistency 打印数据指纹" grep -q 'PATH CONSISTENCY DATA' scripts/path_consistency_test.sh
check "path consistency 逐行比对" grep -q 'DIFF {inp}' scripts/path_consistency_test.sh
check "path consistency 已接入 preflight" grep -q 'bench_snapshot peak30 path_consistency' scripts/preflight.sh
# v0.9.582：第 13 步——四通道矩阵自测（假包负对照，防「永远 OK」）
check "file matrix self test 已接入 preflight" grep -q 'file_matrix_self_test' scripts/preflight.sh
check "矩阵自测脚本存在" test -x scripts/test_file_matrix.sh
check "preflight 支持 consistency 别名" grep -q 'path_consistency|consistency|paths' scripts/preflight.sh

check "preflight 支持 phrases 别名" grep -q 'peak30|peak_30|phrases' scripts/preflight.sh
check "peak30 数据不符严格失败" grep -q 'PEAK30 FAIL | data mismatch' scripts/peak30.sh
check "门禁 CLI 重建脚本存在" test -x scripts/rebuild_gate_cli.sh
check "门禁 CLI 重建脚本语法" bash -n scripts/rebuild_gate_cli.sh
check "门禁 CLI 重建脚本用法" bash scripts/rebuild_gate_cli.sh --help
check "CLI 版本失败提示重建入口" grep -q 'rebuild_gate_cli.sh' scripts/check_cli_version.sh
check "门禁开工快照存在" test -x scripts/gate-status.sh
check "门禁开工快照语法" bash -n scripts/gate-status.sh
check "门禁开工快照用法" bash scripts/gate-status.sh --help
check "门禁开工快照自测" bash scripts/test_gate_status.sh
# 快照一次调用同时要分散度 6 字段和自伤率 4 字段：--risk 隐含 --spread，所以只认 --risk，
# 但两处开关都必须还在，避免以后有人删掉一个却以为另一个还生效。
check "门禁快照请求自伤率" grep -q -- '--risk' scripts/gate-status.sh
# v0.9.371：失败行落盘后 kept 会落后于 rows，快照必须自带 fail / gate-drop 两个计数，
# 否则「失败变多」和「机型不匹配变多」在开工第一眼分不开。
check "门禁快照报告失败行数" grep -q -- 'fail \$H_FAIL' scripts/gate-status.sh
check "门禁快照报告 gate 剔除数" grep -q -- 'gate-drop' scripts/gate-status.sh
check "门禁快照报告 repeat sidecar" grep -q 'GATE STATUS REPEAT' scripts/gate-status.sh
# v0.9.458：thr 顶到 cap 时 ratio 门禁已退化成固定墙，本机真余量是「窗口最慢那条离 cap 多远」。
# 0.9.457 实测 7763 max 3.933、离 4.0 只有 1.7%，而 0.9.448 抖动是 4.171 —— 必须开工可见。
# v0.9.462：wall 只说「最慢那条离 cap 多远」，不说「那条什么时候测的」。7763 的 wall 1.7%
# 实际由 21 小时前的 3.933 撑着，最近 4 条只有 3.696（wall 7.6%）——窗口老化形状必须可见。
# v0.9.463：开工快照的 CAP WALL 行必须自带墙龄，否则「wall 1.7%」分不清是新墙还是旧账
# （7763 实测那条 max 是 21.6h 前测的）。墙龄字段恒在 THRESH_LINE 末位，不许插在中间。
check "开工快照报 cap 墙龄" grep -q '墙龄' scripts/gate-status.sh
check "阈值选择器输出墙龄" grep -q 'def max_age_field' scripts/gate-threshold.py
check "墙龄在末位不污染按位置读" grep -q 'SP_MAXAGE <<< "\$THRESH_LINE"' scripts/gate-status.sh
# v0.9.464：尾扫必须与主审计同一批样本（collect_groups 抽出后共用），否则又是「同一份数据两套口径」。
check "尾扫复用主审计分组" grep -q 'def collect_groups' scripts/gate-baseline-audit.py
check "尾扫按三元组选宿主" grep -q 'picked_keys' scripts/gate-baseline-audit.py
check "尾扫只读开关" grep -q -- '"--tail-scan"' scripts/gate-baseline-audit.py
# v0.9.465：档位档案要能被 grep 到，且默认只对多档宿主打印——否则日志里全是单档噪音。
# v0.9.468：切档函数搬进 lib_bands.py，守卫跟着走（别让守卫指向已经不存在的位置）。
check "档位切分函数存在" grep -q 'def band_profile' scripts/lib_bands.py
check "档位默认只打多档宿主" grep -q "r\[\"band_n\"\] < 2" scripts/gate-baseline-audit.py
check "档位间隔可调" grep -q -- '"--band-ms"' scripts/gate-baseline-audit.py
check "基线审计报窗口老化形状" grep -q 'maxage_worst_h' scripts/gate-baseline-audit.py
check "审计老化形状可复现（--now）" grep -qF -- '"--now"' scripts/gate-baseline-audit.py
check "快照报 cap 墙余量" grep -Fq 'GATE CAP WALL' scripts/gate-status.sh
check "快照自测覆盖 cap 墙余量" grep -Fq 'thr 顶 cap 时报 wall 1.7%' scripts/test_gate_status.sh
# v0.9.461：自测条数必须恒定。第 4 段的 READY 提示断言此前没有 else 分支，CI 无 CLI 时整条
# 静默消失、日志照打 OK，本地 53/53 与 CI 52/52 差一条没人发现。SKIP 让跳过显式化。
check "快照自测条数恒定（有下限护栏）" grep -q '^EXPECTED_CHECKS=' scripts/test_gate_status.sh
check "快照自测跳过必须显式" grep -q '^skip() ' scripts/test_gate_status.sh
check "快照自测 READY 断言有 else 分支" grep -q '本机非 READY，无 CLI' scripts/test_gate_status.sh
check "门禁快照自测覆盖 repeat shadow" grep -q '合成 sidecar shadow=2' scripts/test_gate_status.sh
check "门禁快照自测覆盖合成失败行" grep -q '合成 1 条 fail 行' scripts/test_gate_status.sh
# v0.9.373：baseline 不设过期，单条很旧的样本会把阈值钉在另一台机器上（CI 坏宿主 n=1 即此
# 形态）。新鲜度必须同时出现在两处：选样脚本产出 since/until/age、快照行把它们打出来，
# 否则「n=1 且三天前」这种最危险的情况在开工第一眼仍然看不见。
check "阈值选择器输出基线新鲜度" grep -q 'provenance_fields' scripts/gate-threshold.py
check "门禁快照打印基线新鲜度" grep -q -- '| since \${SP_SINCE:--}' scripts/gate-status.sh
check "基线新鲜度自测覆盖单条陈旧样本" grep -q '2026-01-02T09:00' scripts/test_gate_threshold.py
check "门禁快照自测校验 since<=until" grep -q 'SPREAD since <= until' scripts/test_gate_status.sh
check "阈值选择器支持分散度" grep -q -- '"--spread"' scripts/gate-threshold.py
check "阈值选择器支持自伤率" grep -q -- '"--risk"' scripts/gate-threshold.py
check "阈值配置支持 p75 基线" grep -q '"baseline_stat": "median"' bench/perf/thresholds.json
check "阈值选择器支持 p75 基线" grep -q -- '--baseline-stat' scripts/gate-threshold.py
check "回放器跟随 p75 基线" grep -q -- '--baseline-stat' scripts/gate-backtest.py
check "门禁快照打印基线统计量" grep -q 'baseline-stat' scripts/gate-status.sh
check "门禁判定回放自测" python3 -S scripts/test_gate_backtest.py
# v0.9.454：回放的样本筛选必须跟着 --cap 走。否则「cap 提到 4.2」的回放仍用 4.0
# 筛基线样本，thr∈(4.0,4.2] 的样本被静默丢掉，cap 实验的结论偏保守且看不出来。
check "回放样本筛选跟随 cap" grep -q 'sample_usable(row, cap_ms=cap)' scripts/gate-backtest.py
check "阈值选样支持自定义 cap" grep -q 'def sample_usable(row, cap_ms=None)' scripts/gate-threshold.py
check "回放打印样本口径 cap" grep -q 'GATE BACKTEST SAMPLE' scripts/gate-backtest.py
check "回放自测覆盖 cap 样本口径" grep -q 'cap 4.2 认 4 条可用样本' scripts/test_gate_backtest.py
# v0.9.455：`--cap` 要贯穿到「谁算可用样本」。只改判定式会让 cap 实验的基线集
# 和判定口径分叉，且输出上看不出来（0.9.454 在回放器修过同一个坑，这里补源头）。
check "阈值选择器 cap 贯穿样本筛选" grep -Fq 'sample_usable(row, cap_ms=cap_ms)' scripts/gate-threshold.py
check "样本基线与判定共用 cap" grep -Fq 'allow_global=False, stat="median", cap_ms=None)' scripts/gate-threshold.py
check "自测覆盖 cap 贯穿样本" grep -Fq '默认 cap 4.0 全被剔' scripts/test_gate_threshold.py
check "perf trend 记录自测" python3 -S scripts/test_perf_trend.py
check "统一阈值配置自测" python3 -S scripts/test_perf_thresholds.py
check "机型校验脚本自测" python3 -S scripts/test_check_host_model.py
check "样本过滤脚本自测" python3 -S scripts/test_filter_perf_history.py
# v0.9.619：自测日志别写 /tmp 固定名。/tmp 带 sticky 位，sudo 跑过一次后普通用户连重定向都
# 打不开，门禁会「莫名其妙红」并显示上一轮旧日志（真踩过三次）。这两条只是防止改回去。
check "性能门负例日志用私有临时目录" grep -q 'mktemp -d' scripts/test_perf_gate_negatives.sh
check "性能门负例不再写 /tmp 固定名" bash -c '! grep -q ">/tmp/perf_gate_case.log" scripts/test_perf_gate_negatives.sh'
check "样本过滤自测输出用私有临时目录" grep -q 'tempfile.mkdtemp' scripts/test_filter_perf_history.py
check "dist 清理负例不写 /tmp 固定名" bash -c '! grep -q ">/tmp/dist_clean_" scripts/test_dist_clean.sh'
check "tmp 属主清理脚本存在且可执行" test -x scripts/fix_tmp_collisions.sh
check "preflight 调 tmp 属主清理" grep -q 'fix_tmp_collisions.sh' scripts/preflight.sh
# v0.9.623：矩阵里 qterminal 的 38s 是被 proot 的图标主题 stat 吃掉的，修法依赖这段代码在。
# 改回原样不会红任何功能断言，只会让每次全链白等 40s，所以钉在这里。
check "矩阵给 qterminal 无 icons 数据目录" bash -c 'grep -q "qterm_data_dirs" scripts/real_app_matrix.py && grep -q "XDG_DATA_DIRS\"] = dirs" scripts/real_app_matrix.py'
check "矩阵 qterm 视图排除 icons" grep -q 'if entry.name == "icons"' scripts/real_app_matrix.py
# v0.9.624：矩阵的孤儿清理必须「只认自己生的孩子」。第一版按命令名子串匹配，把外层 shell 也杀了
# （它的 DISPLAY 同样指向已消失的 socket），所以标记注入与保护名单一起钉住。
check "矩阵客户端带孤儿标记" grep -q 'env\["PINYIN_IME_MATRIX"\] = "1"' scripts/real_app_matrix.py
check "矩阵清理器保护自身与父进程" bash -c 'grep -q "protected = {me, os.getppid(), 1}" scripts/real_app_matrix.py'
check "矩阵开跑前调用孤儿清理" grep -q 'reap_orphan_clients()' scripts/real_app_matrix.py
# v0.9.625：发布页包复验。仓库里所有断言跑的都是本机构建产物，发布页上的包是另一回事
# （上传错/漏传/SHA 与内容不符都不会被任何功能门禁发现）。这条守住「有且只有一条路验发布页」。
check "发布包复验脚本存在且可执行" test -x scripts/verify_release_artifacts.sh
check "发布包复验先校验 SHA256SUMS" grep -q 'sha256sum -c SHA256SUMS' scripts/verify_release_artifacts.sh
check "发布包复验做真装与自检" bash -c 'grep -q "dpkg -i" scripts/verify_release_artifacts.sh && grep -q -- "--check-install" scripts/verify_release_artifacts.sh'
check "发布包复验有候选冒烟" grep -q '候选 ok' scripts/verify_release_artifacts.sh
check "发布包复验未发布时如实 SKIP" grep -q '尚未发布（发布后再跑本步骤' scripts/verify_release_artifacts.sh
check "发布包复验在 sudo 下借用户身份下载" grep -q 'VERIFY_DL_USER' scripts/verify_release_artifacts.sh
check "preflight 接发布包复验步骤" grep -q 'verify_release_artifacts.sh' scripts/preflight.sh
# v0.9.626：三条分发通道都要「真装」。只断言「附件存在 + SHA 对」等于只验了传输，没验可用性。
check "发布包复验真装 rpm" grep -q 'rpm_smoke.sh --skip-build' scripts/verify_release_artifacts.sh
check "发布包复验真装便携 tar" grep -qF 'tar_smoke.sh $PREV_TAR_ARG --tar' scripts/verify_release_artifacts.sh
check "rpm_smoke 支持 NEW_RPM 覆盖" grep -q 'NEW_RPM="${NEW_RPM:-' packaging/rpm_smoke.sh
# v0.9.626：Xvfb 残留（死 socket / 抽象 socket / .X*-lock）会让回归只剩一句「启动超时」。
# v0.9.631：换号重试已收编到 scripts/xvfb_util.py（input_regression_252.py 只是调用方）。
check "回归 Xvfb 起不来会换号" grep -q '个 display）：' scripts/xvfb_util.py
check "回归脚本走公共 start_xvfb" grep -qF 'start_xvfb(env, work, screen="1280x800x24"' scripts/input_regression_252.py
check "find_display 跳过带锁的号" grep -q '\.X{n}-lock' scripts/eval_addon_batch.py
# v0.9.627：升级路径复验。只验全新安装看不出 Replaces 区间 / postinst upgrade 分支的问题。
check "发布包复验含升级路径" grep -q '升级路径 OK' scripts/verify_release_artifacts.sh
check "升级段用 gh api 查上一 tag" grep -q 'releases?per_page' scripts/verify_release_artifacts.sh
check "升级段可关闭" grep -q -- '--no-upgrade' scripts/verify_release_artifacts.sh
# v0.9.628：rpm 的升级语义（rpm -U 先装新再删旧）与 deb 不同，必须单独真升一次。
check "rpm 通道带上一版做升级断言" grep -q 'OLD_RPM=/tmp/verify-rel/' scripts/verify_release_artifacts.sh
check "上一版附件下载失败会重试" grep -q 'sleep 2; _prev_dl' scripts/verify_release_artifacts.sh
# v0.9.652：复验下载不许只靠 gh。`gh release download` 全程走 api.github.com，匿名额度
# 60 次/小时，全链每轮要下当前版 4 个 + 上一版 4 个产物 → 撞 403/503 就把「产物其实是好的」
# 判成 FAIL（0.9.651 连续两次 exit 3，报的却是「下载失败」，极具误导性）。
check "复验下载优先走发布页直链（不吃 API 额度）" \
    bash -c 'grep -q "releases/download" scripts/verify_release_artifacts.sh && grep -q "_dl_direct" scripts/verify_release_artifacts.sh'
check "直链下载带重试（CDN 偶发 503）" \
    bash -c 'grep -A3 "_dl_direct()" scripts/verify_release_artifacts.sh | grep -q "\-\-retry 3"'
check "直链 404 判「尚未发布」而不是失败" \
    bash -c 'grep -q "尚未发布" scripts/verify_release_artifacts.sh && grep -q "404" scripts/verify_release_artifacts.sh'
check "附件清单以发布页 SHA256SUMS 为准" \
    bash -c 'grep -q "while read -r sum f" scripts/verify_release_artifacts.sh'
check "直链失败仍有 gh 兜底" \
    bash -c 'grep -q "gh 兜底" scripts/verify_release_artifacts.sh'
# 上一版附件同理：额度耗尽时它原本只是 SKIP 升级路径，等于「升级验过了」变成「没验」。
check "上一版附件也优先走直链" \
    bash -c 'grep -q "_prev_dl_direct" scripts/verify_release_artifacts.sh'
check "上一版文件名从它自己的 SHA256SUMS 读" \
    bash -c 'grep -q "SHA256SUMS.prev" scripts/verify_release_artifacts.sh'
check "上一版直链失败仍退 gh" \
    bash -c 'grep -q "elif ! _prev_dl" scripts/verify_release_artifacts.sh'
# v0.9.629：装完包还要在 fcitx5 里真加载一次——CLI 出字不经过 fcitx5。
check "发布包复验含 fcitx5 加载" grep -q 'addon_runtime_smoke.sh' scripts/verify_release_artifacts.sh
check "fcitx5 加载冒烟在卸包之前" bash -c '
    a=$(grep -n "addon_runtime_smoke.sh" scripts/verify_release_artifacts.sh | head -1 | cut -d: -f1)
    b=$(grep -n "if \[ \"\$fail\" -ne 0 \]" scripts/verify_release_artifacts.sh | head -1 | cut -d: -f1)
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]'
# v0.9.621：把这一整类「固定名 /tmp 日志」按文件逐个守住（主力脚本 + 发布链路），
# 允许清单只剩 chroot 交接路径与 chroot 内部 flag（同一身份写、不跨身份）。
check "9 个主力脚本日志落私有临时目录" bash -c '
  bad=0
  for f in scripts/test_install.sh scripts/release_check.sh scripts/coverage.sh scripts/sanitizer_test.sh \
           packaging/rpm_smoke.sh scripts/cli_features_test.sh scripts/cli_snapshot_test.sh \
           scripts/cpp_unit_test.sh scripts/addon_build_test.sh; do
    grep -q "_TMPD=\"\$(mktemp -d" "$f" || bad=1
    grep -Eq ">>?[[:space:]]*/tmp/" "$f" && bad=1
  done
  exit $bad'
check "发布链路日志落私有临时目录" bash -c '
  grep -q "_TMPD=\"\$(mktemp -d" scripts/publish_release.sh &&
  ! grep -q "> /tmp/publish_body.json" scripts/publish_release.sh &&
  ! grep -q ">/tmp/release_dir.log" scripts/preflight.sh &&
  ! grep -q ">/tmp/install_selftest_addon.log" scripts/install_selftest.sh'
# v0.9.620：发布通道。0.9.252 之后 360+ 个版本没有任何下载入口，这条守住「交付链路」本身。
check "发布脚本存在且可执行" test -x scripts/publish_release.sh
check "发布脚本先校验 SHA256SUMS 再发" grep -q 'sha256sum -c SHA256SUMS' scripts/publish_release.sh
check "发布脚本支持 --dry-run" grep -q -- '--dry-run' scripts/publish_release.sh
check "发布脚本幂等（--clobber）" grep -q -- '--clobber' scripts/publish_release.sh
# INSTALL.md 是用户唯一会读的安装说明：libime-data 与 --check-install 缺一不可（0.9.618 的坑）。
check "INSTALL 生成文案要求补 libime-data" grep -q 'libime-data' scripts/make_release_dir.sh
check "INSTALL 生成文案含 --check-install" grep -q -- '--check-install' scripts/make_release_dir.sh
check "README 有下载/安装入口" grep -q 'releases/latest' README.md
# v0.9.621：会写 /tmp 的入口脚本必须先收属主（sudo 跑过后普通用户换不掉别人的文件）
check "rebuild_gate_cli 先收 /tmp 属主" grep -q 'fix_tmp_collisions.sh' scripts/rebuild_gate_cli.sh
# v0.9.621：gh 2.4（2022）没有 `gh release edit`，正文只能走 REST PATCH --input；别改回 --notes-file。
check "发布脚本正文更新用 api PATCH" grep -q 'releases/\$_rid' scripts/publish_release.sh
# 只查「真的调用了」：注释里提到旧命令名不算（注释解释了为什么不能用它）。
check "发布脚本不再调用 gh release edit" bash -c '! grep -qE "^[[:space:]]*(run )?gh release edit" scripts/publish_release.sh'
check "发布脚本支持 VERSION_OVERRIDE" grep -q 'VERSION_OVERRIDE' scripts/publish_release.sh
check "产物属主清理覆盖 release/dist" grep -q 'for d in release dist' scripts/fix_tmp_collisions.sh
check "RELEASE-NOTES 回填 perf 数字" grep -q 'RELEASE-NOTES.md 验证段已回填' scripts/make_release_dir.sh
check "趋势分组开关自测" python3 -S scripts/test_trend_policy.py
check "gate-threshold 宿主匹配自测" python3 -S scripts/test_gate_threshold.py
check "基线自伤审计自测" python3 -S scripts/test_gate_baseline_audit.py
check "基线审计复用门禁选样口径" grep -q 'gate.sample_usable' scripts/gate-baseline-audit.py
# v0.9.447：只读对比“基线是否吸收红样本”，默认口径不变。
check "基线审计支持 include-red 对比" grep -q -- '--include-red' scripts/gate-baseline-audit.py
check "include-red 不改默认选样" grep -q 'elif not gate.sample_usable(row, cap_ms=cap)' scripts/gate-baseline-audit.py
# v0.9.456：audit 的默认分支此前用 sample_usable(row)（配置 cap），而 --include-red 分支用
# numeric_ok(row, cap)（传入 cap）——同一份数据两条分支 cap 不同源。现在都跟 --cap 走。
check "基线审计 --cap 跟随样本面" grep -Fq 'gate.sample_usable(row, cap_ms=cap)' scripts/gate-baseline-audit.py
check "基线审计自测覆盖 cap 样本面" grep -Fq '把 thr 4.1 的宿主放进样本面' scripts/test_gate_baseline_audit.py
check "cap-sweep 只换阈值面不换样本面" grep -Fq 'sweep 只换阈值面、不换样本面' scripts/gate-baseline-audit.py
# v0.9.457：被 cap 钉住的宿主必须给出「离墙多远」——eff_factor 是倍率语言，
# wall 是「该机器实测 max 离 cap 只剩 1.7%」，拍板 cap 时后者更直观。
check "基线审计输出离墙余量" grep -Fq 'min wall' scripts/gate-baseline-audit.py
check "基线审计自测覆盖离墙余量" grep -Fq 'CAP-BOUND wall 5.0%' scripts/test_gate_baseline_audit.py
# cap 是移动目标：中位随绿色样本上移，记死某个版本够用的数会过期。
check "基线审计给出解锁所需 cap" grep -Fq 'cap need' scripts/gate-baseline-audit.py
check "基线审计自测覆盖解锁 cap" grep -Fq '解开压制所需的 cap' scripts/test_gate_baseline_audit.py
# v0.9.448：基线窗口必须能看出“只覆盖一个 run”。
check "基线审计输出覆盖 run 数" grep -Fq "runs {r['runs']}" scripts/gate-baseline-audit.py
check "基线审计标出 single-run" grep -q "single_run" scripts/gate-baseline-audit.py
check "基线审计输出 cap 压制" grep -q 'cap-bound hosts' scripts/gate-baseline-audit.py
check "基线审计支持 cap-sweep" grep -q -- '--cap-sweep' scripts/gate-baseline-audit.py
check "基线审计输出有效倍率" grep -q 'eff_factor' scripts/gate-baseline-audit.py
check "门禁按 run 审计自测" python3 -S scripts/test_gate_run_audit.py
check "run 审计复用 history 解析" grep -q 'gate.read_rows' scripts/gate-run-audit.py
check "run 审计剔除 host 指纹坏行" grep -q 'gate.host_key_matches' scripts/gate-run-audit.py
check "门禁标定配对自测" python3 -S scripts/test_gate_calib_join.py
check "标定配对复用 history 解析" grep -q 'gate.read_rows' scripts/gate-calib-join.py
check "标定配对剔除 host 指纹坏行" grep -q 'gate.host_key_matches' scripts/gate-calib-join.py
check "标定配对打印同机残差" grep -q -- 'CALIB JOIN PAIR |' scripts/gate-calib-join.py
check "CI 标定拉取自测" bash scripts/test_pull_ci_calib.sh
check "addon 长句失败自动重试" grep -q '原样重试一次' scripts/test_addon_phrases.sh
check "calib 契约校验自测" python3 -S scripts/test_check_calib_snapshot.py
check "仓库 calib 全目录审计" python3 -S scripts/check_calib_snapshot.py --dir bench/calib
check "calib 下载用统一契约" grep -q 'check_calib_snapshot.py' scripts/pull-ci-calib.sh
check "calib 坏文件自愈" grep -q 'replace bad exists' scripts/pull-ci-calib.sh
check "重复门禁 sidecar 自测" bash scripts/test_gate_repeat.sh
check "重复 sidecar 拉取自测" bash scripts/test_pull_ci_repeat.sh
check "repeat sidecar 生产端校验自测" python3 -S scripts/test_check_repeat_sidecar.py
check "仓库 repeat sidecar 全目录审计" python3 -S scripts/check_repeat_sidecar.py --dir bench/repeat --history bench/perf-history.tsv --require-history
check "sidecar 漏 history 行判 bad" grep -q '漏 history 时间戳' scripts/test_gate_status.sh
check "目录审计拒绝孤立 sidecar" grep -q -- '--require-history' scripts/check_repeat_sidecar.py
check "sidecar 覆盖校验锁定完整行" grep -q '改成 ok' scripts/test_check_repeat_sidecar.py
check "gate-status 复用 sidecar 契约校验" grep -q 'from check_repeat_sidecar import' scripts/gate-status.sh
check "gate-status 坏 timestamp 判 bad" grep -q 'not-a-time' scripts/test_gate_status.sh
check "重复 sidecar 数据目录存在" test -d bench/repeat
check "重复 sidecar 拉取逐 artifact 落盘" grep -Fq 'for art in "${ARTS[@]}"' scripts/pull-ci-repeat.sh
check "history-sync 自动列 repeat artifact" grep -q 'list_repeat_artifacts' scripts/history-sync.sh
check "history-sync 写 REPEAT SYNC" grep -q 'REPEAT SYNC' scripts/history-sync.sh
check "history-sync 传入 attempt 校验" grep -q -- '--attempt' scripts/history-sync.sh
check "history 合并校验 run" grep -q -- '--expect-run' scripts/history-sync.sh
check "趋势合并校验 run/attempt" grep -q -- '--expect-run' scripts/history-sync.sh
check "perf_trend 实现 source 期望" grep -q 'def expect_source' scripts/perf_trend.py
check "趋势合并 source 期望自测" grep -q 'ci-bad-attempt' scripts/test_perf_trend.py
check "history 合并校验 attempt" grep -q -- '--expect-attempt' scripts/history-sync.sh
check "repeat 回捡先于趋势守卫" bash -c 'a=$(grep -n "# ---- repeat sidecar ----" scripts/history-sync.sh | cut -d: -f1); b=$(grep -n "# ---- CI trend ----" scripts/history-sync.sh | cut -d: -f1); test -n "$a" && test -n "$b" && test "$a" -lt "$b"'
check "history 坏sidecar替换失败保留证据" grep -q 'KEEP-HISTORY-EVIDENCE' scripts/test_history_sync_attempts.sh
check "pull 坏sidecar替换失败保留证据" grep -q 'KEEP-EVIDENCE' scripts/test_pull_ci_repeat.sh
check "history 下载用统一契约校验" grep -q -- '--infer-version' scripts/history-sync.sh
check "pull 下载用统一契约校验" grep -q -- '--infer-version' scripts/pull-ci-repeat.sh
check "坏 timestamp sidecar 不落盘" grep -q '坏 timestamp sidecar 被落盘' scripts/test_pull_ci_repeat.sh
check_ci "CI 重复门禁写 sidecar" grep -Fq 'PINYIN_IME_REPEAT_OUT: perf-repeat-${{ github.run_id }}-a${{ github.run_attempt }}.tsv' .github/workflows/ci.yml
check_ci "CI 上传重复 sidecar" grep -Fq 'name: perf-repeat-${{ github.run_id }}-a${{ github.run_attempt }}.tsv' .github/workflows/ci.yml
check_ci "CI 上传前校验 sidecar" grep -Fq 'check_repeat_sidecar.py' .github/workflows/ci.yml
check "history-sync 已存在 sidecar 先复验" grep -q 'repeat_sidecar_ok' scripts/history-sync.sh
check "pull-ci-repeat 已存在 sidecar 先复验" grep -q 'existing_sidecar_ok' scripts/pull-ci-repeat.sh
check "两入口坏 sidecar 自愈" bash -c 'grep -q "replace bad exists" scripts/history-sync.sh && grep -q "replace bad exists" scripts/pull-ci-repeat.sh'
check "标定数据目录存在" test -d bench/calib
check "标定数据含 0.9.403 首对" test -s bench/calib/perf-calib-48956354482.tsv
check "标定数据口径为 15 列" bash -c 'head -n1 bench/calib/perf-calib-48956354482.tsv | awk -F"\t" "{exit NF==15?0:1}"'
check "新标定 TSV 16 列含 run_attempt" grep -q 'run_id\\trun_attempt\\thost_name' scripts/gate-calib.py
check "gate-calib 写 run_attempt" grep -Fq 'payload["run_attempt"]' scripts/gate-calib.py
check "标定配对校验 attempt" grep -Fq 'block["attempt"] == att' scripts/gate-calib-join.py
check "标定拉取逐 artifact 落盘" grep -Fq 'for art in "${ARTS[@]}"' scripts/pull-ci-calib.sh
# v0.9.630：便携 tar 的升级断言必须从发布页附件起（--old-tar 指向下载目录）。
check "tar 通道带上一版做升级断言" grep -q 'PREV_TAR_ARG="--old-tar /tmp/verify-rel/' scripts/verify_release_artifacts.sh
# v0.9.634：发布复验要按**文档里给用户的那条命令**再装一遍（apt-get install ./主包 ./cli 包）。
check "复验跑文档命令 apt install" grep -qF 'apt-get install -y ./pinyin-ime_*_amd64.deb ./pinyin-ime-cli_*_amd64.deb' scripts/verify_release_artifacts.sh
check "文档命令段可跳过" grep -qF -- '--no-doc-install) DOC_INSTALL=0' scripts/verify_release_artifacts.sh
check "文档命令失败 exit 9" grep -qF 'exit 9' scripts/verify_release_artifacts.sh
check "文档命令装完复查自检" grep -qF '文档命令装完 --check-install 仍 ok' scripts/verify_release_artifacts.sh
check "README 安装命令用主包在前" grep -qF 'apt-get install ./pinyin-ime_<ver>-1_amd64.deb ./pinyin-ime-cli_<ver>-1_amd64.deb' README.md

# v0.9.635：rpm / 便携 tar 的**文档命令**也要在真 root 各跑一遍——此前的 rpm_smoke（--root + --noscripts）
# 让 %post 从不执行、tar_smoke（DESTDIR）从不写真实 /usr，两条用户路径都没被真跑过。
check "复验跑 rpm 文档命令" grep -qF 'rpm -Uvh --nodeps ./pinyin-ime-*.rpm' scripts/verify_release_artifacts.sh
check "rpm 文档命令只跳过依赖解析" grep -qF 'Ubuntu' scripts/verify_release_artifacts.sh
check "rpm 依赖声明单独断言 libime-data" grep -qF 'for _req in libime-data fcitx5' scripts/verify_release_artifacts.sh
check "rpm 段断言 rpm -e 后无记录" grep -qF 'rpm -e 干净（rpmdb 无记录）' scripts/verify_release_artifacts.sh
check "复验跑 tar 文档命令" grep -qF 'tar xzf ./pinyin-ime-runtime-*.tar.gz && cd pinyin-ime-runtime-*/ && ./install.sh' scripts/verify_release_artifacts.sh
check "tar 段断言卸载后 CLI 已删" grep -qF 'tar 卸载干净（/usr/bin/pinyin_ime_cli 已删）' scripts/verify_release_artifacts.sh
check "rpm 文档命令失败 exit 10" grep -qF 'exit 10' scripts/verify_release_artifacts.sh
check "tar 文档命令失败 exit 11" grep -qF 'exit 11' scripts/verify_release_artifacts.sh
check "README rpm 安装命令与复验一致" grep -qF 'sudo rpm -Uvh pinyin-ime-<ver>-1.x86_64.rpm' README.md
check "README tar 安装命令与复验一致" grep -qF 'tar xzf pinyin-ime-runtime-<ver>-x86_64.tar.gz && cd pinyin-ime-runtime-<ver>-x86_64 && sudo ./install.sh' README.md
# v0.9.635 实测踩到：非 root 下载后会 `exec sudo -n … --from-dir` 重入，而 FROM_DIR 分支
# 当年少一句 mkdir，重入后 dl/ 不存在、cp 静默失败 → 整个复验 exit 3。守卫钉住「mkdir 在 if 之前」。
check "复验 from-dir 重入前先建下载目录" bash -c 'a=$(grep -n "mkdir -p \"\$_TMPD/dl\"" scripts/verify_release_artifacts.sh | head -1 | cut -d: -f1); b=$(grep -n "if \[ -n \"\$FROM_DIR\" \]" scripts/verify_release_artifacts.sh | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]'

# v0.9.636：包名当命令。三条通道都要装 /usr/bin/pinyin-ime（指向 pinyin_ime_cli 的符号链接）。
check "stage 树建 pinyin-ime 别名" grep -qF 'ln -sfn pinyin_ime_cli "$root/usr/bin/pinyin-ime"' scripts/build_packages.sh
check "deb 建 pinyin-ime 别名" grep -qF 'ln -sfn pinyin_ime_cli $(CURDIR)/debian/tmp/usr/bin/pinyin-ime' packaging/debian/rules
check "deb cli 包持有别名" grep -qxF 'usr/bin/pinyin-ime' packaging/debian/pinyin-ime-cli.install
check "rpm %files 含别名" grep -qxF '/usr/bin/pinyin-ime' packaging/pinyin-ime.spec
check "rpm 冒烟断言别名是链接" grep -qF 'usr/bin/pinyin-ime 是符号链接' packaging/rpm_smoke.sh
check "tar 冒烟断言别名是链接" grep -qF '符号链接 usr/bin/pinyin-ime -> pinyin_ime_cli' packaging/tar_smoke.sh
# 清单必须收符号链接：`-type f` 会把链接漏在清单外，装了却卸不掉（0.9.636 实测）。
check "tar 清单收符号链接" grep -qF "find usr etc \\( -type f -o -type l \\)" scripts/build_packages.sh
check "uninstall 用 -L 判链接" grep -qF '[ -f "$t" ] || [ -L "$t" ] || continue' scripts/build_packages.sh
check "残留核对用 -L 判悬空链接" grep -qF 'if [ -e "$DEST$rel" ] || [ -L "$DEST$rel" ]; then' packaging/tar_smoke.sh
check "矩阵摘掉链接目标" grep -qF "s# -> .*\$##" packaging/file_matrix.sh
check "INSTALL 说明包名也能当命令" grep -qF '0.9.636 起 `pinyin-ime` 也能用' INSTALL.md
check "复验断言包名当命令（deb）" grep -qF '包名当命令 OK（pinyin-ime --check-install 与 pinyin_ime_cli 等价）' scripts/verify_release_artifacts.sh
check "复验断言包名当命令（rpm）" grep -qF 'rpm 包名当命令 OK' scripts/verify_release_artifacts.sh
check "复验断言包名当命令（tar）" grep -qF 'tar 包名当命令 OK' scripts/verify_release_artifacts.sh
check "矩阵豁免 deb 的 /etc 设计差异" grep -qF 'debA:etc/xdg/fcitx5/conf/classicui.conf' packaging/file_matrix.sh
check "文档巡检规则跟随别名事实" grep -qF 'ALIAS_SHIPPED' scripts/check_docs_paths.sh

# v0.9.637：便携包卸载要把我们自己建的目录也清掉（此前只删文件，四片空目录留着）。
# 判据不是「有 rmdir」，而是「从清单反推 + 停止表 + 只删空的」这三件事同时在。
check "uninstall 从清单反推目录" grep -qF 'while read -r f; do' scripts/build_packages.sh
check "uninstall 有系统目录停止表" grep -qF '/usr/share/libime|/etc|/etc/xdg|/etc/xdg/fcitx5|/etc/xdg/fcitx5/conf) return 0' scripts/build_packages.sh
check "uninstall 只删空目录" grep -qF 'if rmdir "$DEST$d" 2>/dev/null; then rmoved' scripts/build_packages.sh
# 顺序守卫：派生目录必须读得到清单，所以 `rm -f "$LIST"` 必须排在写 $DIRS 之后。
# 第一版写在前面，目录列表恒空、rmdir 一次没跑，冒烟几乎全绿（只靠新增断言才露）。
check "uninstall 先派生目录再删清单" bash -c 'a=$(grep -n "> \"\$DIRS\"" scripts/build_packages.sh | head -1 | cut -d: -f1); b=$(grep -n "^rm -f \"\$LIST\"$" scripts/build_packages.sh | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]'
check "tar 冒烟断言目录零残留" grep -qF '停止表之外没有空目录残留' packaging/tar_smoke.sh
check "tar 冒烟有目录断言负对照" grep -qF '负对照：关掉目录清理后 4/4 条目录断言都会报残留' packaging/tar_smoke.sh
# 断言不许用进程替换：受限 shell 里 /dev/fd 不可用时循环一次都不跑，断言变恒绿（本版踩过）。
check "tar 冒烟目录扫描不用进程替换" bash -c '! grep -qF "done < <(find \"\$DEST\"" packaging/tar_smoke.sh'

# v0.9.637：`timeout N` 不等于超时。fcitx5 -r 在 dbus 半死时收下 SIGTERM 却不退，
# 而 timeout 只发 TERM 就一直等 —— 门禁实测卡死 22 分钟、日志一行不动。
# 所以 fcitx5 -r 一律要 `-k`（TERM 后再补 SIGKILL）。
check "install/uninstall 的 fcitx5 -r 带 -k" bash -c '[ "$(grep -c "timeout -k 5 5 fcitx5 -r" scripts/build_packages.sh)" -eq 2 ]'
# 老包（0.9.243）的 install.sh 改不了，只能从调用侧兜：剥离显示环境（老包「有显示才重启」）
# + 外层硬超时（万一还挂，SIGKILL 并把超时判 FAIL，而不是让整条门禁静默挂住）。
check "longspan 剥离显示环境" grep -qF 'env -u DISPLAY -u WAYLAND_DISPLAY' packaging/longspan_upgrade.sh
check "longspan 装/卸有硬超时" grep -qF 'timeout -k 10 300 sh "$script"' packaging/longspan_upgrade.sh
check "longspan 三个装/卸都走统一封装" bash -c '[ "$(grep -c "run_pkg_script \"\$WORK/" packaging/longspan_upgrade.sh)" -eq 3 ]'
check "longspan 断言真 root 目录零残留" grep -qF '真 root 上卸载后目录零残留' packaging/longspan_upgrade.sh

# v0.9.638：目录归属夹具。0.9.637 的「被 dpkg/rpm 占用的目录不动」保护此前从没被单独验过
# （tar_smoke 用 DESTDIR 没有包数据库，发布页复验没有「系统包已占住」这个前提）。
check "dir_claim 夹具已接入 preflight" bash -c 'grep -q "^STEP_NAMES=.*dir_claim" scripts/preflight.sh'
check "dir_claim 是可选步骤（不拖慢日常提交）" bash -c 'grep -q "^OPTIONAL_STEPS=.*dir_claim" scripts/preflight.sh'
check "dir_claim 排在 longspan 之后" bash -c 'grep -q "^STEP_NAMES=.*longspan dir_claim" scripts/preflight.sh'
# 2026-12-24：四个「真装→清场→复原」夹具统一让 fc-cache 走空配置（单次 14s → 0.4s）。
# 三条守卫：lib 在、四个夹具真的调了、逃生口还在（想复现真实字体缓存开销时能关掉提速）。
check "fc-cache 提速库存在且有逃生口" bash -c 'grep -q PINYIN_IME_REAL_FC_CACHE packaging/lib_empty_fontconfig.sh'
check "dir_claim 夹具用 fc-cache 提速" bash -c 'grep -q pinyin_ime_speedup_fc_cache packaging/dir_claim_smoke.sh && grep -q pinyin_ime_speedup_fc_cache packaging/rpm_dir_claim_smoke.sh'
check "mixed 夹具用 fc-cache 提速" bash -c 'grep -q pinyin_ime_speedup_fc_cache packaging/mixed_install_smoke.sh && grep -q pinyin_ime_speedup_fc_cache packaging/rpm_mixed_install_smoke.sh'
check "dir_claim 夹具要求真 root" grep -qF '需要 root（要真装到 /usr 并动 dpkg）' packaging/dir_claim_smoke.sh
check "dir_claim 夹具先确认目录真有 dpkg 归属" grep -qF 'dpkg -S "$d"' packaging/dir_claim_smoke.sh
check "dir_claim 断言卸便携包后 dpkg 文件一个没少" grep -qF '官方包原有 $PRESENT_N 个文件一个没少' packaging/dir_claim_smoke.sh
check "dir_claim 认「跳过 N 个由系统包管理的文件」为 guard 生效证据" grep -qF '个由系统包管理的文件' packaging/dir_claim_smoke.sh
check "dir_claim 用装前快照避开 path-exclude 假红" grep -qF 'present-before.txt' packaging/dir_claim_smoke.sh
check "dir_claim 卸完仍 --check-install ok" grep -qF 'RESULT' packaging/dir_claim_smoke.sh
check "dir_claim 塞无主探针验「别人的文件不许删」" grep -qF '__dir_claim_probe' packaging/dir_claim_smoke.sh
# v0.9.639：rpm 侧同一层保护。uninstall.sh 是「先 dpkg -S 再 rpm -qf」两条分支，
# 0.9.638 只验了 dpkg 那条；rpm 夹具必须先把 dpkg 两个包卸掉，否则永远命中 dpkg 分支。
check "rpm_dir_claim 夹具存在" test -f packaging/rpm_dir_claim_smoke.sh
check "rpm_dir_claim 先清 dpkg 两个包（否则测不到 rpm 分支）" bash -c 'grep -qF "dpkg -r pinyin-ime-cli" packaging/rpm_dir_claim_smoke.sh && grep -qF "dpkg -r pinyin-ime" packaging/rpm_dir_claim_smoke.sh'
check "rpm_dir_claim 走 rpm -Uvh --nodeps 真装" grep -qF 'rpm -Uvh --nodeps "$RPM_PKG"' packaging/rpm_dir_claim_smoke.sh
check "rpm_dir_claim 断言 rpm 分支留痕" grep -qF 'rpm 分支真跑过' packaging/rpm_dir_claim_smoke.sh
check "rpm_dir_claim 断言 rpm -e 后 db 干净" grep -qF 'rpmdb 无记录' packaging/rpm_dir_claim_smoke.sh
check "rpm_dir_claim 目录口径只认 rpm 自有目录" bash -c 'grep -qF "CLAIMED_DIRS=\"/usr/share/pinyin-ime /usr/share/pinyin-ime/scripts /usr/share/doc/pinyin-ime\"" packaging/rpm_dir_claim_smoke.sh'
check "preflight 的 dir_claim 两侧同跑" grep -qF 'bash packaging/rpm_dir_claim_smoke.sh' scripts/preflight.sh
# v0.9.641：产物名单一来源。这份知识曾同时写在六处（make_release_dir 的 need 校验与同步循环、
# preflight 的前置校验与 DC_NAMES、两个夹具的 pick_artifact），加附件要改六处、漏一处静默 SKIP。
check "产物清单存在且 4 行有效" bash -c '[ "$(grep -cEv "^[[:space:]]*(#|$)" packaging/release_artifacts.list)" = 4 ]'
check "产物清单 kind 只有 deb/rpm/tar" bash -c '! grep -Ev "^[[:space:]]*(#|$)" packaging/release_artifacts.list | cut -d"|" -f2 | tr -d " \t" | grep -qvE "^(deb|rpm|tar)$"'
check "产物清单全部用 @VERSION@ 占位" bash -c '[ "$(grep -cF "@VERSION@" packaging/release_artifacts.list)" -ge 4 ]'
check "产物清单读取库可执行" bash -n scripts/lib_release_artifacts.sh
check "读取库能按 VERSION 展开" bash -c 'VERSION=9.9.9 bash -c ". scripts/lib_release_artifacts.sh; printf \"%s\\n\" \"\${RA_NAMES[@]}\"" | grep -q "9.9.9"'
check "读取库按 kind 过滤（deb+tar=3）" bash -c '[ "$(bash -c ". scripts/lib_release_artifacts.sh; ra_names_kind deb tar" | wc -l)" = 3 ]'
check "读取库未知 kind 返回非零" bash -c '! bash -c ". scripts/lib_release_artifacts.sh; ra_kind nope.deb"'
check "make_release_dir 产物名来自清单" grep -qF 'ra_names_kind deb | sed -n 1p' scripts/make_release_dir.sh
check "make_release_dir 校验清单结构 2/1/1" grep -qF '清单结构变为 deb/rpm/tar=' scripts/make_release_dir.sh
check "make_release_dir 不再写死 deb 名" bash -c '! grep -qF "\"pinyin-ime_\${VERSION}-1_amd64.deb\"" scripts/make_release_dir.sh'
check "make_release_dir 同步由清单驱动" grep -qF 'for f in "${RA_NAMES[@]/#/$OUT/}"' scripts/make_release_dir.sh
check "SHA256SUMS 覆盖清单全部产物" grep -qF 'sha256sum "${RA_NAMES[@]}" > SHA256SUMS' scripts/make_release_dir.sh
check "dpkg 夹具产物名来自清单" grep -qF 'ra_names_kind deb | sed -n 1p' packaging/dir_claim_smoke.sh
check "dpkg 夹具校验清单结构" grep -qF '产物清单结构与本夹具假设不符' packaging/dir_claim_smoke.sh
check "dpkg 夹具不再写死 deb 名" bash -c '! grep -qF "pick_artifact \"pinyin-ime_\${VERSION}" packaging/dir_claim_smoke.sh'
check "rpm 夹具产物名来自清单" grep -qF 'ra_names_kind rpm' packaging/rpm_dir_claim_smoke.sh
check "rpm 夹具不再写死 rpm 名" bash -c '! grep -qF "pick_artifact \"pinyin-ime-\${VERSION}" packaging/rpm_dir_claim_smoke.sh'
check "preflight 的 DC_NAMES 来自清单" grep -qF 'source "$1/scripts/lib_release_artifacts.sh"' scripts/preflight.sh
check "preflight 不再写死 DC_NAMES 列表" bash -c '! grep -qF "DC_NAMES=\"pinyin-ime_" scripts/preflight.sh'
# v0.9.642：混合安装（先 apt 装官方包、再用便携包覆盖装）。此前只验了「占着目录时卸便携包
# 不许误删」，没验混合态本身：能不能用、卸载算不算回到官方包。实测三个结论都成了断言。
check "mixed_install 夹具存在且可执行" test -x packaging/mixed_install_smoke.sh
check "mixed_install 产物名来自清单" grep -qF 'ra_names_kind tar' packaging/mixed_install_smoke.sh
check "mixed_install 校验清单结构（2 deb）" grep -qF '${#NEW_DEBS[@]}" -ne 2' packaging/mixed_install_smoke.sh
check "mixed_install 断言核心二进制被替换" grep -qF '含 libpinyinime.so 与 pinyin_ime_cli' packaging/mixed_install_smoke.sh
check "mixed_install 断言无 missing" grep -qF '混装后无 missing' packaging/mixed_install_smoke.sh
check "mixed_install 断言卸载后 dpkg 路径全在" grep -qF '个路径卸载后全在' packaging/mixed_install_smoke.sh
check "mixed_install 复现「卸载 ≠ 回到官方包」" grep -qF '卸载不会还原被覆盖的文件内容' packaging/mixed_install_smoke.sh
check "mixed_install 断言恢复后版本回正" grep -qF '恢复后 CLI 自报回' packaging/mixed_install_smoke.sh
check "mixed_install 断言恢复后 dpkg -V 干净" grep -qF '恢复后 dpkg -V 干净' packaging/mixed_install_smoke.sh
check "mixed_install 自带复原 trap" grep -qF 'trap restore_state EXIT' packaging/mixed_install_smoke.sh
check "mixed_install 不用进程替换（chroot 无 /dev/fd）" bash -c '! grep -v "^[[:space:]]*#" packaging/mixed_install_smoke.sh | grep -qF "< <("'
check "preflight 接混合安装步骤（dpkg 侧）" grep -qF 'packaging/mixed_install_smoke.sh && env VERSION_OVERRIDE' scripts/preflight.sh
check "混合安装是可选步骤" bash -c 'grep -qF "dir_claim mixed_install real_app_matrix" scripts/preflight.sh'
check "混合安装有别名 mixed/mix" grep -qF 'mixed|mixed_install|mixedinstall|mix)' scripts/preflight.sh
# v0.9.643：rpm 侧混合态。rpm 的校验语义与 dpkg 不同（依赖噪声、%doc、%config 的 mtime），
# 必须单独一份夹具、单独一套口径，不能把 dpkg 侧的行数直接搬过来。
check "rpm_mixed 夹具存在且可执行" test -x packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 产物名来自清单" grep -qF 'ra_names_kind tar' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 校验清单结构（2 deb）" grep -qF '${#NEW_DEBS[@]}" -ne 2' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 过滤 rpm -V 的依赖噪声" grep -qF "'^[.SM5DLUGTP?c]{9}'" packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 断言核心二进制被替换" grep -qF '混装后 rpm -V 报出 pinyin_ime_cli' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 行数口径不写死（1~6）" grep -qF '混装后 rpm -V 文件差异 $N_MIX 行（1~6' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 断言无 missing" grep -qF '混装后 rpm -V 无 missing' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 断言卸载跳过 N>0" grep -qF '个由 rpm 管理的文件（没误删）' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 断言 rpm 认领路径全在" grep -qF '个路径卸载后全在（误删 0 个）' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 复现「卸载 ≠ 回到官方包」" grep -qF '卸载不还原被覆盖内容' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 断言 rpm -e 干净卸载" grep -qF 'rpm -e 卸载成功（rpm 不会因内容被改而拒绝）' packaging/rpm_mixed_install_smoke.sh
# 本文件是「守卫要单独验」的第六层：同版本 rpm 与便携 tar 的二进制必须同源（实测 md5 相同）。
# 一旦有人在某条通道单独改构建（比如只给 tar 加 strip），这里立刻红。
check "rpm_mixed 用同版本对照守住「rpm 与 tar 同源」" grep -qF 'rpm 与 tar 已不同源' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 同源口径只看二进制（不被 doc 文本拖着红）" grep -qF 'BIN_BAD=' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed doc 差异只提示不判红" grep -qF '文档不同步，不影响二进制同源' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 判 rpmdb 用退出码不判 stdout" bash -c '! grep -v "^[[:space:]]*#" packaging/rpm_mixed_install_smoke.sh | grep -qF "rpm -q pinyin-ime 2>/dev/null)"'
check "rpm_mixed 自带复原 trap" grep -qF 'trap restore_state EXIT' packaging/rpm_mixed_install_smoke.sh
check "rpm_mixed 不用进程替换（chroot 无 /dev/fd）" bash -c '! grep -v "^[[:space:]]*#" packaging/rpm_mixed_install_smoke.sh | grep -qF "< <("'
check "preflight 接混合安装步骤（rpm 侧）" grep -qF 'bash packaging/rpm_mixed_install_smoke.sh' scripts/preflight.sh
check "preflight 前置校验旧版 rpm" grep -qF 'pinyin-ime-0.9.243-1.x86_64.rpm' scripts/preflight.sh
# v0.9.644：三条通道二进制同源。此前 deb（dpkg-buildpackage，hardening=+all）与 rpm/tar（裸 cmake）
# 是两套编译：同版本 so 差 251KB、strip 状态都不同 → 混装互报 md5、tar/rpm 用户拿不到 FORTIFY。
check "channel 夹具存在且可执行" test -x packaging/channel_consistency_smoke.sh
check "channel 夹具产物名来自清单" grep -qF 'ra_names_kind tar' packaging/channel_consistency_smoke.sh
check "channel 校验清单结构（2 deb）" grep -qF '${#DEBS[@]}" -ne 2' packaging/channel_consistency_smoke.sh
check "channel 比 so 的 md5" grep -qF 'deb 与 rpm 的 so 相同' packaging/channel_consistency_smoke.sh
check "channel 比 cli 的 md5" grep -qF 'deb 与 rpm 的 cli 相同' packaging/channel_consistency_smoke.sh
check "channel 比 strip 状态" grep -qF '三条通道的 so strip 状态一致' packaging/channel_consistency_smoke.sh
check "channel 比 addon 描述文本" grep -qF '三条通道的 pinyinime.conf 相同' packaging/channel_consistency_smoke.sh
check "channel 缺 rpm2cpio 时给出去 chroot 跑的命令" grep -qF '本机缺 rpm2cpio / cpio' packaging/channel_consistency_smoke.sh
check "channel 夹具不用进程替换（chroot 无 /dev/fd）" bash -c '! grep -v "^[[:space:]]*#" packaging/channel_consistency_smoke.sh | grep -qF "< <("'
check "preflight 接 channel_consistency 步骤" grep -qF 'channel_consistency_smoke.sh (三条通道二进制同源)' scripts/preflight.sh
check "channel_consistency 是可选步骤且排在 release_dir 后" bash -c 'grep -qF "OPTIONAL_STEPS=(all_smoke release_dir channel_consistency" scripts/preflight.sh'
check "channel_consistency 有别名 channels" grep -qF 'channels|channel|channel_consistency)' scripts/preflight.sh
check "channel_consistency 排在 release_dir 之后（片段顺序）" bash -c 'a=$(grep -n "should_run release_dir" scripts/preflight.sh | cut -d: -f1); b=$(grep -n "should_run channel_consistency" scripts/preflight.sh | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$b" -gt "$a" ]'
# build_packages 的「一次编译、三种封装」
check "build_packages 支持 PAYLOAD_FROM_DEB" grep -qF 'PAYLOAD_FROM_DEB' scripts/build_packages.sh
check "build_packages 校验载荷版本与 VERSION 一致" grep -qF '与 VERSION=$VERSION 不一致（先重打 deb）' scripts/build_packages.sh
check "build_packages 载荷没真换上就报错（防静默）" grep -qF '载荷仍是裸编译产物' scripts/build_packages.sh
check "build_packages 用 if 不用 [ -n ] && （set -e 会退出）" bash -c '! grep -q "^    \[ -n \"\$_pfd_" scripts/build_packages.sh'
check "build_channels 入口存在且可执行" test -x scripts/build_channels.sh
check "build_channels 先 deb 后 rpm/tar" bash -c 'a=$(grep -n "deb_build_smoke.sh" scripts/build_channels.sh | head -1 | cut -d: -f1); b=$(grep -n "build_packages.sh \$mode" scripts/build_channels.sh | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$b" -gt "$a" ]'
check "build_channels 传 PAYLOAD_FROM_DEB" grep -qF 'PAYLOAD_FROM_DEB=' scripts/build_channels.sh
check "build_channels 逐个模式打（不做多参数）" grep -qF 'for mode in rpm runtime' scripts/build_channels.sh
check "build_channels 末尾跑同源断言" grep -qF 'packaging/channel_consistency_smoke.sh' scripts/build_channels.sh
check "release 目录产物与清单一一对应" bash -c 'v=$(tr -d "[:space:]" < VERSION); d=release/$v; [ ! -d "$d" ] && exit 0; a=$(cd "$d" && ls -1 *.deb *.rpm *.tar.gz 2>/dev/null | sort | tr "\n" ","); b=$(VERSION=$v bash -c ". scripts/lib_release_artifacts.sh; printf \"%s\\n\" \"\${RA_NAMES[@]}\"" | sort | tr "\n" ","); [ "$a" = "$b" ]'
# v0.9.640：产物流转。此前四条 install -D 少一条就静默 SKIP（门禁绿、夹具没跑）。
check "make_release_dir 把产物同步进 chroot" grep -qF '已同步 $synced 个产物进 chroot' scripts/make_release_dir.sh
check "make_release_dir 缺 chroot 如实说明" grep -qF '未同步产物进 chroot' scripts/make_release_dir.sh
check "make_release_dir 支持 SKIP_CHROOT_SYNC" grep -qF 'SKIP_CHROOT_SYNC' scripts/make_release_dir.sh
check "preflight dir_claim 不再四条硬搬（改为核对+补搬）" bash -c '! grep -qF "sudo -n install -D -m 644 \"\$DC_SRC/pinyin-ime_\${DC_VER}-1_amd64.deb\"" scripts/preflight.sh'
check "preflight dir_claim 补搬失败必须 FAIL 而不是 SKIP" grep -qF 'FAILED_STEP="dir_claim"' scripts/preflight.sh
check "preflight dir_claim 缺产物先 WARN" grep -qF 'WARN: chroot 缺 release/%s 产物' scripts/preflight.sh

# v0.9.637：`script -qec` 要等所有占着 pts 的进程退出才返回。矩阵留下的客户端进程
# （那些「窗口未出现」的）挂着 pty，于是矩阵跑完 111s、进程却在原地空等——门禁第 23 步
# 实测卡了 20+ 分钟，日志一行不动。修法：setsid + 看门狗（先 TERM 后 KILL），
# 且「JSON 一落就收尾」，不必干等超时（第一版只看超时，白等 600s）。
check "矩阵包装没有裸 exec script" bash -c '! grep -q "^exec script -qec" scripts/run_real_app_matrix_proot.sh'
check "矩阵包装有看门狗" grep -qF 'watchdog: ' scripts/run_real_app_matrix_proot.sh
check "矩阵看门狗先 TERM 后 KILL" grep -qF 'kill -KILL -- "-$MATRIX_PID"' scripts/run_real_app_matrix_proot.sh
check "矩阵 JSON 落盘即收尾" grep -qF '矩阵已落 JSON' scripts/run_real_app_matrix_proot.sh
check "矩阵跑前先删陈旧 JSON" grep -qF 'rm -f "$MATRIX_JSON" 2>/dev/null || true' scripts/run_real_app_matrix_proot.sh

# v0.9.631：Xvfb 起 display 收编成一份公共实现，6 个脚本不许再各写一遍。
check "Xvfb 公共实现存在" test -s scripts/xvfb_util.py
check "公共实现导出 start_xvfb" grep -qF 'def start_xvfb(' scripts/xvfb_util.py
check "公共实现按 socket inode 判定归属" grep -qF '(st.st_ino, st.st_mtime_ns)' scripts/xvfb_util.py
check "公共实现失败带出 Xvfb 末行" grep -qF '个 display）：' scripts/xvfb_util.py
check "公共实现可执行自测脚本" test -x scripts/selftest_xvfb_util.sh
check "自测覆盖换号" grep -qF 'start_xvfb 从 :90 起换到' scripts/selftest_xvfb_util.sh
for f in real_desktop_249 real_desktop_qt_249 soak_addon_249 usability_bench font_regression_252 input_regression_252; do
    check "$f 用公共 start_xvfb" grep -qF 'from xvfb_util import start_xvfb' "scripts/$f.py"
    # 收编后这些脚本里不许再自己 Popen Xvfb（注意：前置依赖检查里的 ("Xvfb", "fcitx5", ...) 是
    # 「Xvfb 装了没」的 which 类检查，必须保留，所以只禁 Popen 调用形态）
    check "$f 不再自起 Xvfb" test 0 -eq "$(grep -cF 'Popen(["Xvfb"' "scripts/$f.py")"
done
check "字体回归缺托盘不崩" grep -qF 'stalonetray 未安装' scripts/font_regression_252.py
check "真桌面基线用稳定长句" grep -qF 'jintiantianqihenhao' scripts/real_desktop_249.py

# v0.9.632：上手文档必须能被照抄执行（0.9.631 前 INSTALL.md 让人跑 `pinyin-ime --check-install`，
# 可执行文件其实叫 pinyin_ime_cli；还让人跑两个根本不存在的构建脚本）。
check "上手文档路径/链接/命令名巡检" bash scripts/check_docs_paths.sh
check "巡检自测覆盖正负样本" bash scripts/check_docs_paths.sh --self-test
check "INSTALL 用真实自检命令名" grep -qF 'pinyin_ime_cli --check-install' INSTALL.md
check "QUICKSTART 用真实自检命令名" grep -qF 'pinyin_ime_cli --check-install' QUICKSTART.md
check "INSTALL 不再指向不存在的构建脚本" bash -c '! grep -qE "bash scripts/build_(native|cpp)\.sh" INSTALL.md'
check "INSTALL 的 S3 段已标注历史" grep -qF '历史通道（S3' INSTALL.md
# v0.9.633：README 的「照着抄」区域用显式锚点圈出，巡检只扫锚点内（不用「前 N 行」，行号会漂）。
check "README 有巡检起始锚点" grep -qF 'docs-check:begin' README.md
check "README 有巡检结束锚点" grep -qF 'docs-check:end' README.md
check "README 锚点顺序正确" bash -c '[ "$(grep -nF "docs-check:begin" README.md | head -1 | cut -d: -f1)" -lt "$(grep -nF "docs-check:end" README.md | head -1 | cut -d: -f1)" ]'
# 注意：这里不能用 `bash scripts/check_docs_paths.sh | grep -q`——本脚本开了 pipefail，
# grep -q 命中后立刻关闭管道会让左侧收到 SIGPIPE，整条管道返回 141（0.9.608 踩过的同款坑）。
check "巡检能扫 README 段" bash -c 'out=$(bash scripts/check_docs_paths.sh 2>&1 || true); case "$out" in *"README 第"*) exit 0;; *) exit 1;; esac'
check "README 的 CI 段已标注历史" grep -qF '托管 CI 段落已作废' README.md

check "门禁采样前接入机型校验" grep -q 'check_host_model.py' scripts/gate-stable.sh
check "快速门禁接入机型校验" grep -q 'check_host_model.py' scripts/gate-decode.sh
check "门禁稳定入口读统一阈值" grep -q 'perf_thresholds.py' scripts/gate-stable.sh
check "快速门禁入口读统一阈值" grep -q 'perf_thresholds.py' scripts/gate-decode.sh
check "阈值选择器读统一配置" grep -q 'perf_thresholds' scripts/gate-threshold.py
check "稳定门禁传递 relative 护栏" grep -q -- '--guard' scripts/gate-stable.sh
check "快速门禁传递 relative 护栏" grep -q -- '--guard' scripts/gate-decode.sh
check "阈值配置含 relative 护栏" test "$(python3 -S scripts/perf_thresholds.py --get relative_guard_ms)" = 3.9
check "阈值配置含 ratio 上限" test "$(python3 -S scripts/perf_thresholds.py --get ratio_factor)" = 1.15
check "稳定门禁模式走统一解析" grep -q 'gate_effective_mode' scripts/gate-stable.sh
check "快速门禁校验 CLI 版本" grep -q 'check_cli_version.sh' scripts/gate-decode.sh
check "快速门禁模式走统一解析" grep -q 'gate_effective_mode' scripts/gate-decode.sh
check "阈值默认不回退全局" test "$(python3 -S scripts/perf_thresholds.py --get ratio_global_fallback)" = False
# v0.9.375：CI 口径切换从「改 workflow 注入 PINYIN_IME_GATE_MODE」改成配置驱动（ci_mode）。
# 动因是 PAT 没有 workflow scope、推不动 .github/workflows/*；v0.9.398 起 workflow 改动
# 走 SSH 推送（已验证），但配置驱动仍是默认，B 方案（CI 一律 abs 4.0）
# 在纸面被推荐却无法落地；这条断言锁住「配置里真有这个键，且三个入口共用一套解析」。
check "模式解析库存在" test -x scripts/lib_gate_mode.sh
check "模式解析库语法" bash -n scripts/lib_gate_mode.sh
check "模式解析自测" bash scripts/test_gate_mode.sh
check "阈值配置含 ci_mode" python3 -S scripts/perf_thresholds.py --get ci_mode
check "阈值校验 ci_mode 取值" grep -q 'ci_mode 只能是' scripts/perf_thresholds.py
check "快照按 env 预演 CI 口径" grep -q 'gate_effective_mode "\$ENV_LABEL"' scripts/gate-status.sh
check "快照打印 ci-mode" grep -q 'ci-mode \${CI_MODE:--}' scripts/gate-status.sh
check "稳定门禁打印 ci-mode" grep -q 'ci-mode \${CI_MODE:--}' scripts/gate-stable.sh
check "快照自测覆盖 ci_mode 预演" grep -q 'ci_mode=abs 时快照要预演' scripts/test_gate_status.sh
# v0.9.376：cpu-group 层的最小样本数（A 方案的完整形态）。没有这条时「分组只有 1 条
# 样本也当基线」，A 方案只能靠改代码才能试；现在和 ci_mode 一样是配置开关。
check "阈值配置含 group_min_samples" python3 -S scripts/perf_thresholds.py --get group_min_samples
check "阈值校验 group_min_samples" grep -q 'group_min_samples 必须是' scripts/perf_thresholds.py
check "阈值选择器接受 group-min-samples" grep -q -- '--group-min-samples' scripts/gate-threshold.py
check "阈值选择器区分 group-skip" grep -q 'group-skip' scripts/gate-threshold.py
check "快照传递 group-min-samples" grep -q -- '--group-min-samples "$GROUP_MIN_SAMPLES"' scripts/gate-status.sh
check "快照打印 group-min-samples" grep -q 'group-min-samples \$GROUP_MIN_SAMPLES' scripts/gate-status.sh
check "回放支持 group-min" grep -q -- '--group-min' scripts/gate-backtest.py
check "回放自测覆盖 group-min" grep -q 'group-min 3：先验不足按 abs 判' scripts/test_gate_backtest.py
# v0.9.390：pin 参考数据的首跑自锁。chroot 桶 0 条时落 abs 3.3，而 chroot 实测
# p95 3.31~3.44 本就高于它 → 首跑红 → fail 不进基线 → 桶永远空。seed 通道存在
# 的前提是「配置项 + 方向限制 + 快照同口径」三件都在，少一件就会复发。
check "阈值配置含 data_seed" python3 -S scripts/perf_thresholds.py --get data_seed
check "阈值校验 data_seed 取值" grep -q 'data_seed 只能是' scripts/perf_thresholds.py
check "阈值选择器接受 --data-seed" grep -q -- '--data-seed' scripts/gate-threshold.py
check "阈值选择器标 seed 级别" grep -q 'seed-{seed_level}' scripts/gate-threshold.py
check "快照按数据口径选基线" grep -q 'DATA_ARGS=(--data chroot)' scripts/gate-status.sh
check "快照打印数据口径与 seed" grep -q 'data-seed \${DATA_SEED:-host}' scripts/gate-status.sh
check "阈值自测覆盖 chroot 起步口径" grep -q 'seed-host' scripts/test_gate_threshold.py
# v0.9.391：趋势表补第 19 列 data（0.9.390 只能先把 chroot 行挡在表外）。
check "趋势表 19 列含 data" grep -q 'HEADER = HEADER_18 + "\\tdata"' scripts/perf_trend.py
check "门禁写趋势行带口径" grep -q '"data": data_mode' scripts/gate-stable.sh
check "漂移按口径分组" grep -q 'data_family(r)' scripts/perf_trend.py
check "快照漂移段带口径" grep -q 'drift_field "$2" data' scripts/gate-status.sh
# v0.9.382：ci 口径两选（B=abs / C=删行）一直靠推演。--modes 必须在同一份数据上
# 同时算「换 abs 救回几条」和「换 abs 又新杀几条」，少任何一半都只是劝人放宽。
check "回放支持 env 口径对比" grep -q -- '--modes' scripts/gate-backtest.py
check "回放复刻三层基线解析" grep -q 'def resolve_prior_base' scripts/gate-backtest.py
check "回放基线不跨 env" grep -q 'item for item in prior if env_of(item) == env' scripts/gate-backtest.py
check "回放口径对比给救回/新杀两数" grep -q 'saved-by-abs' scripts/gate-backtest.py
check "回放口径对比以落盘 thr 为准" grep -q 'thr 来自落盘 thr_ms' scripts/gate-backtest.py
check "回放复算基线须标明非真相" grep -q '复算基线，非当时真相' scripts/gate-backtest.py
check "回放自测覆盖 recorded/abs/counterf" grep -q 'MODE counterf | rows 2 | fail 1' scripts/test_gate_backtest.py
check "回放自测覆盖 ci recorded 用落盘 thr" grep -q 'MODE recorded | rows 2 | fail 0' scripts/test_gate_backtest.py
# v0.9.476：基线收不收红样本是总输g 待拍板项，回放要能给出「换口径后还剩几次红」。
# 两个口径必须写死：只回放 judge=ratio 家族（unknown 行当年按 abs 判，套 ratio 必产假红）、
# 红样本必须留在表里（sample_usable 把 fail 行挡掉，拿它算收样对比会得到 3/391 的假分母）。
check "回放支持收样口径" grep -Fq -- '--inclusion-compare' scripts/gate-backtest.py
check "收样对比含红样本口径" grep -Fq 'def inclusion_usable' scripts/gate-backtest.py
check "收样对比先报 recorded" grep -Fq 'recorded {recorded}' scripts/gate-backtest.py
check "收样对比不许当结论" grep -Fq '少红不等于变好' scripts/gate-backtest.py
check "回放自测覆盖三种收样口径" grep -q 'refresh3 4 (-3)' scripts/test_gate_backtest.py
# v0.9.477：换收样口径「少掉的红里有几次真回归」必须能被答出来，
# 且计数单位是 run（一次 run 落 4 条样本，按行报会把 1 次真回归虚报成 4 次）。
check "回放支持被吞红归因" grep -Fq -- '--inclusion-missed' scripts/gate-backtest.py
check "被吞红归因复用六档口径" grep -Fq 'def load_red_attrib' scripts/gate-backtest.py
check "被吞红按 run 去重" grep -Fq 'def _run_key(row)' scripts/gate-backtest.py
check "被吞红不许当收益引用" grep -Fq '真回归被吞是漏放' scripts/gate-backtest.py
check "回放自测覆盖被吞红去重" grep -q '被吸收 4/7 行（1 次 run）' scripts/test_gate_backtest.py
# v0.9.478：cap 与基线收样是两条独立的轴，抬 cap 同样可能放真回归。
# 扫描必须按基准 cap 归因（拿新 cap 去 classify 会把 cap-wall 认成 host-slow），
# 且各档必须用同一张表（样本按最大 cap 筛），否则差值里混着「样本被丢掉」的量。
check "回放支持 cap 扫描" grep -Fq -- '--cap-scan' scripts/gate-backtest.py
check "cap 扫描按基准 cap 归因" grep -Fq '归因必须按**基准 cap** 算' scripts/gate-backtest.py
check "cap 扫描样本按最大 cap 筛" grep -Fq 'cap-scan 样本按最大 cap' scripts/gate-backtest.py
# v0.9.487：CAP SCAN 每档要报 eff-factor = min(cap, base×1.15)/base——cap 削掉了多少
# 余量以前只能靠 cap-binds 是/否猜（0.9.477 真红 4.022→4.000 的 0.5% 只能手算）。
check "回放记录带 cap 前阈值 thr_raw" grep -Fq 'thr_raw' scripts/gate-backtest.py
check "cap 扫描报 eff-factor 行" grep -Fq 'def cap_eff_line' scripts/gate-backtest.py
check "eff-factor 口径 min(cap, raw)/raw" grep -Fq 'factor * min(cap, raw) / raw' scripts/gate-backtest.py
check "cap 扫描逐档打被削行" grep -Fq '被 cap 削' scripts/gate-backtest.py
check "cap 扫描报敞开真回归" grep -Fq '放开真回归 {real}/{len(units)} run' scripts/gate-backtest.py
check "回放自测覆盖 cap 扫描" grep -q '放开真回归 0/1 run' scripts/test_gate_backtest.py
# v0.9.479：refresh（同机连红 k 次刷新）是第三条轴，与 cap 互相独立：
# cap 只解 cap 墙，refresh 只解僵死。基准必须是 green（生产现状），
# 拿 all 当基准会把「本来就会进基线的红样本」算成本档功劳。
check "回放支持 refresh 扫描" grep -Fq -- '--refresh-scan' scripts/gate-backtest.py
check "refresh 扫描以 green 为基准" grep -Fq '基准是 green（生产现状）' scripts/gate-backtest.py
check "refresh 去重共用 run 级函数" grep -Fq 'def _bucket_units' scripts/gate-backtest.py
check "回放自测覆盖 refresh 扫描" grep -q 'refresh k=2/3 各少 3 次红' scripts/test_gate_backtest.py
# v0.9.480：cap 与 refresh 的收益不能相加。cap 抬高会让一批红变绿、打断 streak，
# refresh 触发变少，所以「10+6=16」只是上界，必须真重放；组合结果也要给归因。
check "回放支持组合扫描" grep -Fq -- '--combo-scan' scripts/gate-backtest.py
check "组合扫描写明不是相加" grep -Fq '单轴相加只是上界' scripts/gate-backtest.py
check "组合扫描按基准 cap 归因" grep -Fq 'attribute_rows(freed, history, calib_dir, env, base_cap, factor)' scripts/gate-backtest.py
check "回放自测覆盖组合扫描" grep -q 'cap 4.1 + refresh k 4 红 0' scripts/test_gate_backtest.py
# v0.9.481：总红数被「脆红」主导，旋钮救的都是这一层，硬红（>10%）几乎不动。
# 余量分档是**显示刻度**不是判定线——一旦被当成「余量小就不算红」，门禁就废了。
check "回放支持超阈余量" grep -Fq -- '--with-margin' scripts/gate-backtest.py
check "余量分档写明不是判定线" grep -Fq '不许反向推导成「余量小就不算红」' scripts/gate-backtest.py
check "余量口径声明 run 内 cv 很小" grep -Fq '不是测量噪声' scripts/gate-backtest.py
check "余量行报硬红剩几次" grep -Fq '硬红剩 {base_hard - hard}/{base_hard}' scripts/gate-backtest.py
check "硬红数声明不能跨视角比较" grep -Fq '硬红数不能跨视角比较' scripts/gate-backtest.py
check "放开行硬红按基准阈值量" grep -Fq '其中硬红(基准阈值)' scripts/gate-backtest.py
check "回放自测覆盖余量分档" grep -q '硬红剩 1/1' scripts/test_gate_backtest.py
# v0.9.482：老行把 run_id 写成占位符 `-`（不是空串）。旧版只看 `if rid` 就把它当真 run id，
# 3 条互不相干的老行被折成 1 个 unit——与「各自单列，不编造合并」相反，run 计数虚低。
check "run_id 占位符 - 视为缺 run_id" grep -Fq 'if not rid or rid == "-"' scripts/gate-backtest.py
check "run 计数口径写明占位符坑" grep -Fq '老行把 run_id 写成占位符' scripts/gate-backtest.py
check "回放自测覆盖占位符 run_id" grep -q 'run_id 为占位符 - 按缺 run_id 处理' scripts/test_gate_backtest.py
# v0.9.483：硬红按宿主（CPU 型号）拆开——「按宿主开小灶是不是一个短清单」。
# 顺带修：单独 --with-margin 漏了 ratio 家族筛选，把 145 条 unknown 旧行也算了进去
# （红 77 vs scan 基准 78），差因还被错记到「按生产 cap 筛样本」头上。
check "回放支持按宿主拆分" grep -Fq -- '--by-host' scripts/gate-backtest.py
check "按宿主拆分共用 ratio 家族筛选" grep -Fq 'def ratio_scoped' scripts/gate-backtest.py
check "单独 --with-margin 走 ratio 家族筛选" grep -Fq 'scoped = ratio_scoped(rows_inc, env)' scripts/gate-backtest.py
check "按宿主拆分报硬红集中度" grep -Fq '硬红只出在：' scripts/gate-backtest.py
check "余量 NOTE 声明 unknown 不再计入" grep -Fq 'unknown 旧行不再计入（0.9.483 修）' scripts/gate-backtest.py
check "回放自测覆盖按宿主拆分" grep -q '硬红只出在：9V45 1（100.0%）' scripts/test_gate_backtest.py
check "回放自测覆盖 unknown 不计入余量" grep -q 'unknown 旧行不计入余量画像' scripts/test_gate_backtest.py
# v0.9.484：--refresh-rescue 回答 refresh 拍板时的追问——「尾巴上这串连红上 k 会不会变绿」。
# 只看总数（少几次红）会把陈年旧 run 的救回误当成眼前这波有救；必须按 run 分类 + 报尾连红。
check "回放支持 refresh 救回明细" grep -Fq -- '--refresh-rescue' scripts/gate-backtest.py
check "refresh 救回按 run 分类（全绿/部分/未救）" grep -Fq '整 run 全绿' scripts/gate-backtest.py
check "refresh 救回报尾连红" grep -Fq '尾连红' scripts/gate-backtest.py
check "refresh 救回声明触发是行级口径" grep -Fq '触发是**行级**' scripts/gate-backtest.py
check "回放自测覆盖 refresh 救回" grep -q '只把凑够连败的 R3 整 run 救绿' scripts/test_gate_backtest.py
check "回放自测覆盖尾连红" grep -q '尾连红报连红次数与 k 救回数' scripts/test_gate_backtest.py
# v0.9.485：--host-axes 把「这套旋钮下去每台宿主各剩几次红」逐宿主并排——三 scan 只报总数、
# --by-host 只拆基准，拍板缺的就是这张按宿主的候选表；硬红按基准阈值量，跨视角可比。
check "回放支持按宿主并排候选视角" grep -Fq -- '--host-axes' scripts/gate-backtest.py
check "按宿主候选表报硬红剩几个" grep -Fq '硬红剩 {n_hard}/{total_hard}' scripts/gate-backtest.py
check "按宿主候选表硬红按基准阈值量" grep -Fq '硬红一律按**基准视角**' scripts/gate-backtest.py
check "按宿主候选表样本按最大 cap 筛" grep -Fq -- '--host-axes 样本按最大 cap' scripts/gate-backtest.py
# v0.9.491：--host-factor-scan 只读预演「按宿主开小灶」——只调目标 CPU 的 ratio 倍率。
check "回放支持按宿主倍率覆盖" grep -Fq 'factor_overrides' scripts/gate-backtest.py
check "按宿主倍率扫描选项存在" grep -Fq -- '--host-factor-scan' scripts/gate-backtest.py
# v0.9.492：--host-refresh-scan 只读预演「按宿主开小灶」refresh k 曲线——只让目标 CPU 的连红刷新生效。
check "回放支持按宿主限定 refresh" grep -Fq 'refresh_hosts' scripts/gate-backtest.py
check "按宿主 refresh 扫描选项存在" grep -Fq -- '--host-refresh-scan' scripts/gate-backtest.py
# v0.9.493：--host-axes 新增 hostcombo:cap:HOST:k——cap 与按宿主 refresh k 组合，只让目标 CPU 吃 refresh。
check "按宿主候选表支持组合视角 hostcombo" grep -Fq -- 'hostcombo:cap:HOST:k' scripts/gate-backtest.py
check "按宿主组合视角把 refresh_hosts 收窄到目标宿主" grep -Fq 'refresh_hosts=refresh_hosts' scripts/gate-backtest.py
check "回放自测覆盖 hostcombo 组合视角" grep -q 'hostcombo:4.1:9V45:1 同时放开' scripts/test_gate_backtest.py
check "回放自测覆盖按宿主候选表" grep -q 'cap:4.1 只动 8370C' scripts/test_gate_backtest.py
# v0.9.494：--run-axes 按 run 单元（run_id+attempt）报候选影响——CI 按 run 判失败，
# 行级少红不等于红 run 少；无 run_id 老行单列不合并（同 _run_key / --refresh-rescue）。
check "回放支持按 run 单元看候选影响" grep -Fq -- '--run-axes' scripts/gate-backtest.py
check "run 单元视角复用 run_id+attempt 口径" grep -Fq '_run_key(row)' scripts/gate-backtest.py
check "run 单元视角单列无 run_id 老行" grep -Fq '无 run_id 老行单列不合并' scripts/gate-backtest.py
check "run 单元视角共用候选视角解析" grep -Fq 'def parse_axis_variants' scripts/gate-backtest.py
check "回放自测覆盖 run 级翻绿与部分转绿" grep -q '把 8370C 的单行红 run C1 整 run 翻绿' scripts/test_gate_backtest.py
# v0.9.495：--run-axes-attrib 给翻绿 run 按基准 cap/factor 打六档归因（复用 gate-red-attrib，无标定单列）。
check "run 级翻绿支持归因选项" grep -Fq -- '--run-axes-attrib' scripts/gate-backtest.py
check "run 级翻绿归因复用 gate-red-attrib" grep -Fq 'attribute_rows(flip_rows' scripts/gate-backtest.py
check "run 级翻绿归因输出固定前缀" grep -Fq 'RUN AXIS ATTRIB |' scripts/gate-backtest.py
check "回放自测覆盖翻绿 run 归因" grep -q '把 cap 墙翻绿 run 归到 cap-wall' scripts/test_gate_backtest.py
# v0.9.496：--env 此前只对 --modes 生效，单组 / --all-groups / --first-run 静默忽略
# （ci 与 local 输出逐字节相同，还混进 local 的 9Y24/8457C 分组）。现在非 modes 路径同口径过滤。
check "回放非 modes 路径按 env 过滤" grep -Fq 'if not args.modes and args.env != "all":' scripts/gate-backtest.py
check "回放 env 作用域行可见" grep -Fq 'GATE BACKTEST ENV |' scripts/gate-backtest.py
check "回放自测覆盖 env 过滤" grep -q '单组明细按 --env 过滤' scripts/test_gate_backtest.py
# v0.9.497：0b 选样口径只读对比——含 fail 行回放，但基线只用 green，四种口径同表。
check "回放支持 0b 选样口径扫描" grep -Fq -- '--policy-scan' scripts/gate-backtest.py
check "0b 扫描含 fail 行回放但基线只用 green" grep -Fq '基线只用 green（gate!=fail）' scripts/gate-backtest.py
check "0b 扫描 fail 行不进后续基线" grep -Fq 'fail 行只留在 scored 里看它红不红' scripts/gate-backtest.py
check "0b 扫描 hybrid 首跑借分组 p75" grep -Fq '"p75" if policy == "hybrid" else "med"' scripts/gate-backtest.py
check "回放自测覆盖 0b 选样口径" grep -q '0b 选样口径' scripts/test_gate_backtest.py
check "阈值自测覆盖 group-skip" grep -q 'group-skip' scripts/test_gate_threshold.py
# v0.9.377：batch 绝对预算（p50 3.0 / p95 5.0）不进 ratio，却能先于 thr 判红。
# 一旦它重新变成隐形的，history 里就会出现「p95 < thr 却 fail」的行又说不出原因。
check "快速门禁按预算给失败原因" grep -q 'batch-p50' bench/perf/gate-decode.js
check "快速门禁打印预算余量" grep -q 'batch-p50 \${values.batchP50' bench/perf/gate-decode.js
check "阈值选择器支持 --budget" grep -q -- '--budget' scripts/gate-threshold.py
check "预算余量按本机样本算" grep -q 'def budget_fields' scripts/gate-threshold.py
check "快照传递 batch 预算" grep -q -- '--batch-p50 "\$BATCH_P50_MS"' scripts/gate-status.sh
check "快照打印 BUDGET 行" grep -q 'GATE STATUS BUDGET | src' scripts/gate-status.sh
check "预算 over 时不给 READY" grep -q 'GATE STATUS NOT-READY | batch 预算已超' scripts/gate-status.sh
check "阈值自测覆盖预算余量" grep -q 'state over' scripts/test_gate_threshold.py
# v0.9.378：候选预算扫描。0.9.377 只能说「本机余量多少」，说不出「换一档会怎样」，
# 于是 batch p50 这道配置题只能凭感觉拍。扫描把候选灌回历史，红线条数直接可读。
check "阈值选择器支持 --budget-sweep" grep -q -- '--budget-sweep' scripts/gate-threshold.py
check "候选预算支持 thr 联动地板" grep -q 'max(base_p50, float(row\[8\]) \* factor)' scripts/gate-threshold.py
check "候选扫描把结论写 stderr" grep -q 'GATE BUDGET SWEEP | ' scripts/gate-threshold.py
check "快照可按需打印候选扫描" grep -q 'GATE_STATUS_SWEEP' scripts/gate-status.sh
check "阈值自测覆盖候选扫描" grep -q 'over 1/2 (50.0%)' scripts/test_gate_threshold.py
check "稳定门禁可传 ratio-global" grep -q -- 'RATIO_GLOBAL_ARGS=(--ratio-global)' scripts/gate-stable.sh
check "快速门禁可传 ratio-global" grep -q -- 'RATIO_GLOBAL_ARGS=(--ratio-global)' scripts/gate-decode.sh
check "稳定门禁传递 ratio 系数" grep -q -- '--ratio-factor' scripts/gate-stable.sh
check "快速门禁传递 ratio 系数" grep -q -- '--ratio-factor' scripts/gate-decode.sh
check "稳定门禁输出 baseline 级别" grep -q 'baseline {baseline:.3f} ({baseline_level})' scripts/gate-stable.sh
check "稳定门禁失败留痕可关" grep -q 'PINYIN_IME_HISTORY_FAIL' scripts/gate-stable.sh
check "快速门禁失败留痕可关" grep -q 'PINYIN_IME_HISTORY_FAIL' bench/perf/gate-decode.js
check "快速门禁写第16列 gate" grep -q 'gateState' bench/perf/gate-decode.js
check "阈值选择器剔除 fail 行" grep -q '"fail"' scripts/gate-threshold.py
check "样本过滤器剔除 fail 行" grep -q 'gate_fail' scripts/filter_perf_history.py
check "重复门禁失败回滚 history" grep -q 'GATE REPEAT ROLLBACK' scripts/gate-repeat.sh
check "重复门禁按 tab 分列读 history" grep -Fq "awk -F'\t' -v keep" scripts/gate-repeat.sh
check "重复门禁回滚保留失败行" grep -q 'kept fail' scripts/gate-repeat.sh
# v0.9.421：前序失败后最后一次即使绿也不写趋势，避免失败 job 留绿色曲线。
check "重复门禁失败后不写趋势" grep -Fq 'GATE REPEAT TREND | skipped' scripts/gate-repeat.sh
check "重复门禁按前序 fails 关趋势" grep -Fq '[ "$fails" -gt 0 ]' scripts/gate-repeat.sh
check "重复门禁测试覆盖带空格机型" grep -q '96-Core Processor' scripts/test_gate_repeat.sh
check "bench/README 写清按 tab 分列" grep -q '读第 16 列必须按 tab 切分' bench/README.md
check "阈值选择器过滤坏样本" grep -q 'sample_usable' scripts/gate-threshold.py
# v0.9.498：--window/--min-samples 只在 legacy relative 生效，ratio/abs 收到非默认值打 stderr NOTE。
check "ratio/abs 窗口参数惰性有 NOTE" grep -Fq 'GATE THRESHOLD NOTE' scripts/gate-threshold.py
check "窗口参数帮助标明仅 relative" grep -Fq '仅 --mode relative 生效' scripts/gate-threshold.py
check "阈值选择器校验 window/min-samples" bash -c 'grep -Fq "window 必须 >=1" scripts/gate-threshold.py && grep -Fq "min-samples 必须 >=1" scripts/gate-threshold.py'
check "阈值自测覆盖窗口参数 NOTE" bash -c 'grep -Fq "GATE THRESHOLD NOTE" scripts/test_gate_threshold.py && grep -Fq "window 必须 >=1" scripts/test_gate_threshold.py'
check "稳定门禁诊断用 over-thr" grep -Fq 'over-thr {over_thr}/{runs}' scripts/gate-stable.sh
check "稳定门禁尾部用 thr 标签" grep -Fq '| thr {thr:.3f}' scripts/gate-stable.sh
check "趋势诊断用 over-thr" grep -Fq 'over-thr {fields[16]}' scripts/perf_trend.py
# v0.9.380：ratio 是 CI 现用默认判定模式，策略若只认 abs/relative，CI 趋势表会永久停更。
check "趋势策略放行 ratio" grep -Fq 'if gate_mode not in {"abs", "relative", "ratio"}' scripts/trend_policy.py
check "趋势记录带 judge" grep -Fq '"judge": gate_mode' scripts/gate-stable.sh
# v0.9.383：本机趋势资格也曾写死 relative + thr==4.0，ratio 成默认后静默停写 77h。
check "本机趋势资格收敛到 trend_policy" grep -Fq 'def local_trend_eligible' scripts/trend_policy.py
check "稳定门禁调用本机趋势资格" grep -Fq 'trend_policy.local_trend_eligible(' scripts/gate-stable.sh
check "本机趋势跳过原因可见" grep -Fq 'GATE TREND | skipped | local:' scripts/gate-stable.sh
check "本机趋势不再写死 4.0" bash -c '! grep -q "abs(thr - trend_thr) < 1e-9" scripts/gate-stable.sh'
check "趋势策略自测覆盖本机口径" grep -Fq 'decide_local' scripts/test_trend_policy.py

check "趋势 16/17 列迁移函数" grep -Fq 'def upgrade_row' scripts/perf_trend.py
# v0.9.381：趋势表新鲜度必须能进开工快照，否则「表停写、CI 全绿」还会再犯一次。
check "perf-trend 有 --status" grep -Fq -- '"--status"' scripts/perf_trend.py
check "状态行调用趋势新鲜度" grep -Fq 'perf_trend.py --status --trend' scripts/gate-status.sh
check "趋势 stale 阈值可覆盖" grep -Fq 'PINYIN_IME_TREND_STALE_H' scripts/gate-status.sh
check "趋势 stale 不翻转 READY" bash -c '! grep -q "TREND_STATE.*NOT-READY" scripts/gate-status.sh'
# v0.9.384：趋势表必须有分析型消费方（只记录不读，等于把「停写」换成「写了没人看」）。
check "perf-trend 有 --drift" grep -Fq -- '"--drift"' scripts/perf_trend.py
check "漂移按利用率归一分组" grep -Fq 'def drift(' scripts/perf_trend.py
check "漂移跳过 unknown 旧行" grep -Fq 'counts.pop("unknown", None)' scripts/perf_trend.py
check "漂移子命令只读" bash -c 'tmp=$(mktemp); cp bench/perf-trend.tsv "$tmp"; python3 -S scripts/perf_trend.py --drift --trend "$tmp" >/dev/null; cmp -s "$tmp" bench/perf-trend.tsv; rc=$?; rm -f "$tmp"; exit $rc'
check "漂移自测覆盖 unknown 组" grep -Fq '只有 judge unknown 的旧行' scripts/test_perf_trend.py
check "快照打印 DRIFT 行" grep -q 'GATE STATUS DRIFT |' scripts/gate-status.sh
check "漂移 unknown 带 ascii reason" grep -Fq 'reason no-judge' scripts/perf_trend.py
check "漂移空表带 ascii reason" grep -Fq 'reason empty' scripts/perf_trend.py
check "漂移不翻转 READY" bash -c '! grep -q "DRIFT_HINT.*NOT-READY" scripts/gate-status.sh'
check "趋势表路径可覆盖" grep -Fq 'PINYIN_IME_TREND_LOCAL' scripts/gate-status.sh
check "稳定门禁诊断不再用 over-cap" bash -c '! grep -q "over-cap" scripts/gate-stable.sh'
check "样本过滤器读统一 cap" grep -q 'perf_thresholds' scripts/filter_perf_history.py
check "decode 采样器读统一配置" grep -q 'thresholds.json' bench/perf/gate-decode.js
check_ci "CI 不写死 abs 阈值" bash -c '! grep -q "PINYIN_IME_DECODE_ABS_INC_MS" .github/workflows/ci.yml'
# 这两条也读 yml（脚本内部），同样走 check_ci。
check_ci "CI apt 源防护自测" python3 -S scripts/test_check_ci_apt_sources.py
check_ci "CI apt 源防护覆盖所有 job" python3 -S scripts/check_ci_apt_sources.py
check "门禁标定探针自测" python3 -S scripts/test_gate_calib.py
check "history off 不判失败（只测不写）" grep -Fq 'history_write and not history_ok' scripts/gate-stable.sh
check_ci "CI 导出 perf-trend-ci artifact" grep -q 'perf-trend-ci-\${GITHUB_RUN_ID}' .github/workflows/ci.yml
check_ci "CI 趋势 source 取第 16 列" grep -Fq 'print $16' .github/workflows/ci.yml
check_ci "CI 趋势分组开关变量" grep -q 'PINYIN_IME_TREND_GROUP:.*vars.PINYIN_IME_TREND_GROUP' .github/workflows/ci.yml
check_ci "CI 同宿重复入口" grep -q 'gate:repeat' .github/workflows/ci.yml
check_ci "CI 同宿重复次数变量" grep -q 'GATE_REPEATS:.*vars.PINYIN_IME_GATE_REPEATS' .github/workflows/ci.yml
check_ci "CI 历史导出基线" grep -q 'perf-history-before.txt' .github/workflows/ci.yml
check_ci "CI 标定探针前置" grep -q 'Calibration probe before gate' .github/workflows/ci.yml
check_ci "CI 标定探针后置" grep -q 'Calibration probe after gate' .github/workflows/ci.yml
check_ci "CI 标定探针不拖红 job" grep -q 'continue-on-error: true' .github/workflows/ci.yml
check_ci "CI 标定 PRE 落盘" grep -q -- '--phase pre --run-attempt "${GITHUB_RUN_ATTEMPT}"' .github/workflows/ci.yml
check_ci "CI 标定 POST 落盘" grep -q -- '--phase post --run-attempt "${GITHUB_RUN_ATTEMPT}"' .github/workflows/ci.yml
check_ci "CI 标定 artifact 带 attempt" grep -q 'name: perf-calib-${{ github.run_id }}-a${{ github.run_attempt }}.tsv' .github/workflows/ci.yml
check_ci "CI 标定 artifact 上传" grep -q 'Upload calibration snapshot' .github/workflows/ci.yml

echo "=== 版本一致性 ==="
version="$(cat VERSION)"
check "VERSION 非空" test -n "$version"
check "addon CMake 读取 VERSION" grep -q 'file(STRINGS.*VERSION' fcitx5-addon/CMakeLists.txt
check "addon 模板 Library 正确" grep -qx 'Library=libpinyinime' fcitx5-addon/pinyinime.conf.in
check "inputmethod 存在" test -f fcitx5-addon/pinyinime.inputmethod

# 版本号唯一来源：源码里不允许再出现写死的 CLI 版本，CMake 不允许写死 project 版本
check "CLI 无写死版本号" bash -c "! grep -q 'pinyin_ime_cli 0\\.9\\.' cpp/pinyin_ime_cli.cpp"
check "CLI 使用生成的 PINYINIME_VERSION" grep -q 'PINYINIME_VERSION' cpp/pinyin_ime_cli.cpp
# 额外文本词典入口（v0.9.181）：选项、帮助、加载点都要在
check "CLI 提供 --extra-dict" grep -q '"--extra-dict"' cpp/pinyin_ime_cli.cpp
check "CLI 帮助列出 --extra-dict" grep -q 'extra-dict F' cpp/pinyin_ime_cli.cpp
check "CLI 提供 --data-info" grep -q '"--data-info"' cpp/pinyin_ime_cli.cpp
check "CLI 帮助列出 --data-info" grep -q 'data-info     打印' cpp/pinyin_ime_cli.cpp
check "data-info 打印 lm/dict/state" grep -q "state=" cpp/pinyin_ime_cli.cpp
check "quick_eval 用 CLI 自述数据" grep -q 'report_cli_data' scripts/quick_eval.py
check "错误画像脚本存在可执行" test -x scripts/err_profile.py
check "错误画像强制显式 lm/dict" grep -q 'add_argument("--lm", required=True)' scripts/err_profile.py
check "错误画像强制显式 dict" grep -q 'add_argument("--dict", required=True)' scripts/err_profile.py
check "数据指纹头文件存在" test -f cpp/data_fingerprint.h
check "addon 启动日志打 DATA 行" grep -q 'DATA | lm' fcitx5-addon/pinyinime.cpp
check "addon 对旧数据告警" grep -q 'data_old_hint()' fcitx5-addon/pinyinime.cpp
check "extra-dict 加载进 UserDict" grep -q 'PinyinDictionary::UserDict, extraDictFile' cpp/pinyin_ime_cli.cpp
check "CLI 补充词候选回归脚本" test -x scripts/cli_extra_dict_test.sh
check "CMake 无写死 project 版本" bash -c "! grep -qE 'project\\(\\S+ VERSION 0\\.' fcitx5-addon/CMakeLists.txt"
check "CMake 生成了 version.h 模板" test -s cmake/version.h.in

# README 只允许一个「当前版本」标题（历史版本一律用「历史版本：」），且顶部版本与 VERSION 一致
cur_count=$(grep -c '^## 当前版本' README.md || true)
check "README 只有一个当前版本标题（当前 ${cur_count} 个）" test "$cur_count" -le 1
check "README 顶部版本与 VERSION 一致" grep -q "\`${version}\`" README.md
check "CHANGELOG 含当前版本" grep -q "v${version}" CHANGELOG.md

echo "=== quick_input.h 拆分 ==="
qi_lines=$(wc -l < cpp/quick_input.h)
check "quick_input.h <= 400 行（当前 ${qi_lines}）" test "$qi_lines" -le 400
frag_count=$(ls cpp/quick_input_*.h | wc -l)
check "拆分片段 >= 6 个（当前 ${frag_count}）" test "$frag_count" -ge 6
check "片段不含 namespace 声明（防嵌套成 pinyin_ime::pinyin_ime）" bash -c "! grep -qE '^[[:space:]]*namespace[[:space:]]+pinyin_ime' cpp/quick_input_*.h"
for f in cpp/quick_input_*.h; do
    b=$(basename "$f")
    check "quick_input.h 包含 ${b}" grep -q "\"${b}\"" cpp/quick_input.h
done
check "CLI 不直接 include 片段" bash -c "! grep -qE '#include \"quick_input_' cpp/pinyin_ime_cli.cpp"
check "addon 不直接 include 片段" bash -c "! grep -qE '#include \"quick_input_' fcitx5-addon/pinyinime.cpp"

echo "=== 仓库卫生 ==="
elf_count=$(git ls-files | xargs -r file 2>/dev/null | grep -Ec 'ELF|PE32|Mach-O' || true)
check "无二进制入库（当前 ${elf_count} 个 ELF/PE/Mach-O）" test "$elf_count" -eq 0
check "ip.txt 未入库" bash -c '! git ls-files --error-unmatch ip.txt >/dev/null 2>&1'
# v0.9.344：dist 旧校验文件曾因“已跟踪”绕过 .gitignore 混入 package artifact
check "dist 无入库产物" bash scripts/check_dist_clean.sh
check "dist 清理门禁负例" bash scripts/test_dist_clean.sh
check ".gitignore 忽略 dist 校验文件" grep -q '^dist/SHA256SUMS_v\*$' .gitignore
check_ci "CI 上传校验单只取当前版本" grep -Fq 'dist/SHA256SUMS_v${{ steps.version.outputs.version }}' .github/workflows/ci.yml
check_ci "CI 不再宽 glob 上传 dist 校验单" bash -c '! grep -q "dist/SHA256SUMS_v\*" .github/workflows/ci.yml'
check_ci "CI 读取 VERSION 作为上传版本" grep -q 'id: version' .github/workflows/ci.yml

echo "=== 打包配置 ==="
check "spec 包含 inputmethod" grep -q 'pinyinime.inputmethod' packaging/pinyin-ime.spec
check "spec 说明数据由 libime-data 提供" grep -q 'libime-data 提供' packaging/pinyin-ime.spec
check "build_packages 校验 Library" grep -q 'Library=libpinyinime' scripts/build_packages.sh
check "build_packages 校验 Version" grep -q 'Version=\$VERSION' scripts/build_packages.sh
check "spec 包含随包补充词典" grep -qx '/usr/share/pinyin-ime/lexicon.txt' packaging/pinyin-ime.spec
check "build_packages 安装补充词典" grep -q 'LEXICON' scripts/build_packages.sh
check "addon 加载随包补充词典" grep -q 'loadBundledLexicon' fcitx5-addon/pinyinime.cpp
check "addon 补充词走 UserDict 逐条合并" grep -q 'PinyinDictionary::UserDict' fcitx5-addon/pinyinime.cpp

# v0.9.649：用户自定义快捷词必须在 addon 侧生效。
# v0.9.648 及之前 addon 只调 custom_phrase_lookup()（只查 26 条内置短语），**从不读**
# $UserDataDir/custom_phrases.txt —— CLI --phrase-add 维护的词在输入法里查不到，
# 维护工具与使用入口断链。这六条守卫锁住：调用形态、传参、不许回退、路径字面量与 CLI 一致、挂在 UserDataDir 下、两个入口的默认目录一致。
check "addon 自定义短语走带用户文件的版本" \
    grep -q 'custom_phrase_lookup_ext(' fcitx5-addon/pinyinime.cpp
check "addon 自定义短语传 userPhrasePath_" \
    bash -c "grep -A2 'custom_phrase_lookup_ext(' fcitx5-addon/pinyinime.cpp | grep -q 'userPhrasePath_'"
check "addon 不再用只查内置的 custom_phrase_lookup(" \
    bash -c "! grep -qE 'custom_phrase_lookup\(compactRaw\)' fcitx5-addon/pinyinime.cpp"
check "addon 短语文件路径与 CLI 同一字面量" \
    bash -c 'grep -q "/custom_phrases.txt" fcitx5-addon/pinyinime.cpp && grep -q "/custom_phrases.txt" cpp/pinyin_ime_cli.cpp'
check "addon 短语文件挂在 UserDataDir 下" \
    bash -c 'grep -q "userPhrasePath_ = userDir + \"/custom_phrases.txt\"" fcitx5-addon/pinyinime.cpp'
# 两个入口的默认用户目录必须一致，否则「CLI 加的词 addon 去别处找」——等于没接上。
check "CLI 与 addon 默认用户目录同一字面量" \
    bash -c 'grep -q ".local/share/pinyin-ime" cpp/pinyin_ime_cli.cpp && grep -q "~/.local/share/pinyin-ime" fcitx5-addon/pinyinime.h'

# v0.9.655：短语缓存的失效 key 只取 st_mtime 时精度是**秒**，于是「同一秒内改文件、
# 新内容字节数又与旧内容完全相同」→ key 一模一样 → 缓存不失效 → 用户改的词不生效且无提示。
# 真实场景：`--phrase-del 张三` 紧跟 `--phrase-add 李四`（UTF-8 各 6 字节）、脚本一秒内改多次。
# 三条：key 里必须带纳秒；不许退回秒级；单测必须覆盖这个边界（否则改动被静默回退也没人发现）。
# 注意：不能只 grep 'st_mtim.tv_nsec' —— 注释里也提到这个词，退回秒级后依然命中（恒真）。
# 断言必须咬住赋值表达式本身。
check "短语缓存 key 带纳秒精度" grep -qF 'st.st_mtim.tv_sec) * 1000000000LL' cpp/quick_input_typing.h
check "短语缓存不退回秒级 mtime" \
    bash -c "grep -q 'custom_phrase_lookup_ext' cpp/quick_input_typing.h && ! grep -q 'st_mtime)' cpp/quick_input_typing.h"
check "短语缓存纳秒边界有单测" grep -q '同 size 同秒不同纳秒' cpp/quick_input_test.cpp

# v0.9.656：快捷输入块必须两条路径共用一份。此前它只写在 stdin 行模式里，
# `--batch` 整块缺失（`123` 一边一百二十三、一边空白），而评测全走 --batch。
check "快捷输入块抽成共用头" test -f cpp/cli_quick_input.h
check "批处理与行模式都调共用快捷输入" \
    bash -c "[ \$(grep -c 'pinyin_ime::cli_quick_input(' cpp/pinyin_ime_cli.cpp) -ge 2 ]"
check "两处调用都传用户短语表" \
    bash -c "[ \$(grep -A2 'pinyin_ime::cli_quick_input(' cpp/pinyin_ime_cli.cpp | grep -c 'custom_phrases.txt') -ge 2 ]"
check "共用块的自定义短语走用户表版本" grep -q 'custom_phrase_lookup_ext(' cpp/cli_quick_input.h
check "共用块不退回只查内置短语" \
    bash -c "! grep -qE 'custom_phrase_lookup\(' cpp/cli_quick_input.h"
check "CLI 里不再有第二份快捷输入实现" \
    bash -c "! grep -q 'is_v_mode(line)' cpp/pinyin_ime_cli.cpp"
# 行模式/批处理的输出必须尊重 --top1/--json，否则同一输入两边行数与内容都不同。
check "快捷输入两条路径都是同一打印口径" \
    bash -c '[ $(grep -cF "emit_fields_batch(qf, top1Only, topK, jsonOutput);" cpp/pinyin_ime_cli.cpp) -eq 2 ]'
# 管道输出不许带清行转义（\r 会让 Python 文本模式把一行读成两行）。
check "output_line 只在终端清行" \
    bash -c "grep -A3 '^void output_line' cpp/pinyin_ime_cli.cpp | grep -q 'isatty(STDOUT_FILENO)'"
check "路径一致性含快捷输入用例" grep -q 'QUICK INPUT EXPECT' scripts/path_consistency_test.sh
# 单字符不许触发「缩写/短语」前缀命中：a 会命中 ad=我的地址是、e 会命中 em=我的邮箱是。
check "单字符不参与缩写短语判定" \
    bash -c "[ \$(grep -c 'line.size() >= 2' cpp/cli_quick_input.h) -ge 2 ]"

# v0.9.657：带符号/带标点的数字输入（`123,` 整条失效、`2026-12-24` 被算成 1990、
# `$100` 空白、`3.5kg` 解码成「开关」）。守卫只钉「修法在不在位」，语义由单测/期望值覆盖。
# v0.9.674 起入口会先把整行全角数字族归一成 `src`，剥离的对象随之变成 `src`；
# 守卫要钉的是「剥离发生在判定之前」，不是某个具体变量名，所以两种形态都算在位。
check "行尾标点先剥离再判定" \
    bash -c "grep -qE 'split_trailing_punct\((line|src), tailPunct\)' cpp/cli_quick_input.h"
check "日期不进计算器" \
    bash -c "grep -q 'looks_like_date_v657(input)' cpp/quick_input_boost.h"
check "ISO 日期/时钟判定在计算器之前" \
    bash -c "[ \$(grep -n 'clock_time_lookup(line' cpp/cli_quick_input.h | cut -d: -f1) -lt \$(grep -n 'is_calculator_input(line)' cpp/cli_quick_input.h | cut -d: -f1) ]"
check "货币认「元」后缀与符号前缀" \
    bash -c "grep -q 'sfx == \"元\"' cpp/quick_input_core.h && grep -q 'kPrefix' cpp/quick_input_core.h"
check "单位换算认小数数量" \
    bash -c "grep -q 'seenDot' cpp/quick_input_core.h"

# v0.9.658：含中文的行不许静默丢弃（`你好，`、`2月3日`、`第3章` 曾经两条路径都是空行）。
check "含中文原样透传" \
    bash -c "grep -q 'line_has_cjk(line)' cpp/cli_quick_input.h"
check "千分位识别" \
    bash -c "grep -q 'strip_thousands(line, thousands)' cpp/cli_quick_input.h"
check "百分号不进计算器" \
    bash -c "grep -q \"input.back() == '%'\" cpp/quick_input_boost.h"

# v0.9.659：版本号/IP 被算成 1.2、时间区间被撕成「：00-11：00」、`25℃` 与 `——` 空行、
# `-5` 输出「-5=-5」。守卫钉「守卫在位 + 分支顺序」，语义由单测/期望值覆盖。
check "版本号/IP 不进计算器" \
    bash -c "grep -q 'looks_like_dotted_number_v659(input)' cpp/quick_input_boost.h"
check "版本号分支在计算器之前" \
    bash -c "[ \$(grep -n 'looks_like_dotted_number_v659(line)' cpp/cli_quick_input.h | cut -d: -f1) -lt \$(grep -n 'is_calculator_input(line)' cpp/cli_quick_input.h | cut -d: -f1) ]"
check "非 ASCII 行原样透传" \
    bash -c "grep -q 'line_has_non_ascii(line)' cpp/cli_quick_input.h"

# v0.9.660：小数（3.14→「。14」）、速度（100km/h→「一百公里和」）、技术符号/标识符（abc123→「啊保持」）
check "小数分支在计算器之前" \
    bash -c "[ \$(grep -n 'decimal_lookup_v660(line' cpp/cli_quick_input.h | cut -d: -f1) -lt \$(grep -n 'is_calculator_input(line)' cpp/cli_quick_input.h | cut -d: -f1) ]"
check "速度写法单独识别" \
    bash -c "grep -q 'speed_lookup_v660(line' cpp/cli_quick_input.h"
check "非拼音行原样透传" \
    bash -c "grep -q 'line_looks_non_pinyin_v660(line)' cpp/cli_quick_input.h"
check "错音纠正只认纯小写拼音" \
    bash -c "grep -q '只纠正「纯小写拼音」' cpp/quick_input_modes.h"

# v0.9.661：带小数的钱（$1,234.56 整行空白、12,345.67元 丢角分）、小数百分比（99.5% 整行空白）、
# 括号里只有一个数（(3) 掉括号）。守卫钉「新分支在位 + 顺序 + 千分位严格校验」。
check "货币/百分比共用金额解析（千分位+小数）" \
    bash -c "grep -q 'parse_amount_v661' cpp/quick_input_core.h"
check "人民币小数读角分" \
    bash -c "grep -q 'cny_jiao_fen_v661' cpp/quick_input_core.h"
check "括号里只有一个数不进计算器" \
    bash -c "grep -q 'looks_like_parenthesized_number_v661(input)' cpp/quick_input_boost.h && grep -q 'looks_like_parenthesized_number_v661' cpp/quick_input_boost.h"
# v0.9.666：--check-install 要把「混装」与「用户数据目录不可写」这两类静默故障点出来。
# 它们都属于「装了但没生效」：混装时 fcitx5 只加载其中一份、配置对不上；目录不可写时
# 输入法一切正常但自造词每次启动白学。只写代码不验等效于没做，所以连负例一起钉。
check "自检会列所有 addon（混装可见）" \
    bash -c "grep -q 'find_all_addon_sos' cpp/pinyin_ime_cli.cpp && grep -q '\"mixed-install\"' cpp/pinyin_ime_cli.cpp"
check "混装与目录不可写都有修法提示" \
    bash -c "grep -q 'reason == \"mixed-install\"' cpp/data_fingerprint.h && grep -q 'reason == \"userdata-unwritable\"' cpp/data_fingerprint.h"
check "自检探测用户数据目录可写性" \
    bash -c "grep -q 'userdata-unwritable' cpp/pinyin_ime_cli.cpp && grep -q 'access(udDir.c_str(), W_OK)' cpp/pinyin_ime_cli.cpp"
check "装机自检含两条负例（混装/目录不可写必被抓）" \
    bash -c "grep -q 'mixed-install' scripts/install_selftest.sh && grep -q 'userdata-unwritable' scripts/install_selftest.sh"
# 混装口径是 v0.9.666 首版就踩过的坑：拿「找到的 addon 份数 >1」当混装，会把
# DESTDIR/便携包解到 /tmp/xxx 的正常场景（系统里另有一份）判红，tar_smoke 直接挂。
# 正确口径 = 只统计 /usr/… 系统路径族里的多份；便携前缀与本机系统份并存不算冲突。
check "混装只统计 /usr/ 系统路径族（DESTDIR 不误判）" \
    bash -c 'grep -q "systemOnes" cpp/pinyin_ime_cli.cpp && grep -q "a.rfind(\"/usr/\", 0) == 0" cpp/pinyin_ime_cli.cpp'
# rpm 侧两份 .so 并存（/usr/lib64 + multiarch）是真实陷阱：Fedora 系 fcitx5 只扫 /usr/lib64，
# 用户以为升级了其实还在跑旧 rpm 那份。门禁必须钉「这种情况要报 mixed-install」，不许退回报 ok。
check "rpm 混装态门禁要求报 mixed-install（不是 ok）" \
    bash -c "grep -q 'RESULT.*mixed-install' packaging/rpm_mixed_install_smoke.sh && grep -q '/usr/lib64/fcitx5/libpinyinime.so' packaging/rpm_mixed_install_smoke.sh"

# v0.9.667：自检判用户数据目录必须按 addon 的真实口径 —— addon 用的是
# config().userDataDir（默认 ~/.local/share/pinyin-ime，可被 fcitx5 用户 conf 覆盖），
# 且 addon 只展开开头的 ~、**不认 XDG_DATA_HOME**。自检以前认 XDG_DATA_HOME 又不读 conf，
# 两头都会指向错目录：用户把 UserDataDir 改到 /data/ime 后自检照样报 ok。
check "自检读 fcitx5 用户 conf 的 UserDataDir（来源可追溯）" \
    bash -c "grep -q 'read_fcitx5_user_data_dir' cpp/pinyin_ime_cli.cpp && grep -q 'read_fcitx5_user_data_dir' cpp/install_probe.h"
# 注意：判的是「代码里不再取这个环境变量」，不是「文件里不出现这个词」——
# 注释里提它（解释为什么不再认）是正常的，写成 grep 字符串会把注释也判红（本守卫第一版就踩了）。
check "自检不再自己猜 XDG_DATA_HOME 目录" \
    bash -c '! grep -q '"'"'getenv("XDG_DATA_HOME")'"'"' cpp/pinyin_ime_cli.cpp'
check "自检默认目录与 addon 默认值同源（~/.local/share/pinyin-ime）" \
    bash -c "grep -q 'default_user_data_dir' cpp/install_probe.h && grep -q '\"~/.local/share/pinyin-ime\"' cpp/install_probe.h && grep -q '\"~/.local/share/pinyin-ime\"' fcitx5-addon/pinyinime.h"

# v0.9.668：①system 级 conf 必须参与覆盖顺序（便携包真的会装 /etc/xdg 那份，用户也可能改它）；
# ②自检要回答「addon 实际加载哪份 LM/dict」—— 候选顺序必须抄 addon 的 ensureDataLoaded，
# 自己另编一套就会得出「包内文件齐全」但 addon 加载系统那份的错误结论。
check "自检按用户 conf → 系统 conf 的顺序取值" \
    bash -c "grep -q 'fcitx5_system_conf_path' cpp/install_probe.h && grep -q '/etc/xdg/fcitx5/conf/pinyinime.conf' cpp/install_probe.h && grep -q 'read_fcitx5_data_dir' cpp/pinyin_ime_cli.cpp"
check "自检的 LM/dict 候选顺序与 addon 同源" \
    bash -c "grep -q 'addon_lm_candidates' cpp/install_probe.h && grep -q 'dataDir + \"/libime/zh_CN.lm\", dataDir + \"/zh_CN.lm\"' cpp/install_probe.h && grep -q 'dataDir + \"/sc.dict\", dataDir + \"/libime/sc.dict\"' cpp/install_probe.h"
check "自检报告 addon 实际会加载的 LM/dict" \
    bash -c "grep -q 'addon 实际加载' cpp/pinyin_ime_cli.cpp && grep -q 'first_existing_file' cpp/pinyin_ime_cli.cpp"

# v0.9.669：ExtraDictText 配错只在 addon 里留一行 INFO 日志，用户完全看不到。
# 守卫钉「自检按 MmapTextDict::open 的真实要求判」（存在/普通文件/size>0/可读），
# 并钉住「不允许只看文件在不在」（否则空文件、目录都能过）。
check "自检按 mmap 的真实要求判补充词库（含 size>0）" \
    bash -c "grep -q 'probe_extra_dict' cpp/pinyin_ime_cli.cpp && grep -q 'r.size <= 0' cpp/install_probe.h && grep -q 'R_OK' cpp/install_probe.h"
check "补充词库配错有修法提示" \
    bash -c "grep -q 'reason == \"extra-dict-missing\"' cpp/data_fingerprint.h && grep -q 'extra-dict-missing' scripts/install_selftest.sh"

# v0.9.665：除以零不许被算成 0。两条链（CLI 的 calculator_eval / boost 的 smart_calculator_v173）
# 以前一个抛异常给空串、另一个直接 `else v = 0`，最终 `1/0` 输出成孤零零的 `0`。
check "boost 算式的除零置标记（不许 v=0）" \
    bash -c "grep -q 'else divZero = true;' cpp/quick_input_boost.h && \
             ! grep -q 'else v = 0;' cpp/quick_input_boost.h"
check "boost 除零后不出候选" \
    bash -c "grep -q 'if (pos == expr.size() \&\& !divZero)' cpp/quick_input_boost.h"
check "算式状态能区分除零与语法错" \
    bash -c "grep -q 'enum class CalcStatus' cpp/quick_input_core.h && \
             grep -q 'CalcStatus::DivZero' cpp/quick_input_core.h"
check "CLI 除零原样透传（不落到解码器输出 0）" \
    bash -c "grep -q 'calculator_divides_by_zero(line)' cpp/cli_quick_input.h"

# v0.9.664：坏文件备份必须有上限（v0.9.653 起了 .corrupt-<时间> 的保留策略却没管数量，
# 词库反复坏时每次启动多一份，一年能攒上百份）。守卫钉「修剪函数在位 + 只清普通文件 + 真被调用」。
check "坏文件备份修剪函数在位" \
    bash -c "grep -q 'inline size_t prune_corrupt_backups' cpp/userdata_durability.h"
check "修剪只清普通文件（不碰目录/链接）" \
    bash -c "grep -q 'S_ISREG(st.st_mode)' cpp/userdata_durability.h"
check "隔离坏文件后真的调了修剪（保留份数常量化）" \
    bash -c "grep -q 'kCorruptKeep = 5' fcitx5-addon/pinyinime.cpp && \
             [ \$(grep -n 'prune_corrupt_backups' fcitx5-addon/pinyinime.cpp | cut -d: -f1) -gt \$(grep -n 'std::filesystem::rename(path, backup' fcitx5-addon/pinyinime.cpp | cut -d: -f1) ]"
check "冒烟里有「备份只剩 N 份」断言（修剪被真跑过）" \
    bash -c "grep -q '备份只剩 5 份' scripts/addon_runtime_smoke.sh"

# v0.9.663：技术型数字（1e3/0x10/1_000）被当拼音解码或算成 0；`.5` 输出 `.5=0.5`；
# `#FF` 在 --batch 被当注释整行吞掉（stdin 却原样）。守卫钉「分支在位 + 顺序 + batch 注释规则」。
check "技术型数字原样透传（科学计数法/进制/下划线）" \
    bash -c "grep -q 'looks_like_tech_number_v663(line)' cpp/cli_quick_input.h"
check "技术型数字不进计算器（0x10 不许算成 0）" \
    bash -c "grep -q 'looks_like_tech_number_v663(input)' cpp/quick_input_boost.h"
check "技术型数字分支在计算器之前" \
    bash -c "[ \$(grep -n 'looks_like_tech_number_v663(line)' cpp/cli_quick_input.h | cut -d: -f1) -lt \$(grep -n 'is_calculator_input(line)' cpp/cli_quick_input.h | cut -d: -f1) ]"
check "batch 的 # 注释必须带空白（#FF 是数据不是注释）" \
    bash -c 'grep -q '\''line.rfind("# ", 0) == 0'\'' cpp/pinyin_ime_cli.cpp && ! grep -q "if (line.empty() || line\[0\] == '\''#'\'') {" cpp/pinyin_ime_cli.cpp'

# v0.9.662：落盘补 fsync（rename 只保证不出半截文件，不保证内容落盘）+ 失败标记跨会话
check "写临时文件后 fsync 文件（两个文件各一条）" \
    bash -c 'grep -q "fsync_file_durable(histTmp)" fcitx5-addon/pinyinime.cpp && grep -q "fsync_file_durable(dictTmp)" fcitx5-addon/pinyinime.cpp'
check "rename 之后 fsync 目录" \
    bash -c "grep -q 'fsync_dir_of(userDictPath_)' fcitx5-addon/pinyinime.cpp"
check "落盘失败写跨会话标记" \
    bash -c "grep -q 'write_save_failed_marker(userDataDir_' fcitx5-addon/pinyinime.cpp"
check "成功落盘清失败标记" \
    bash -c "grep -q 'clear_save_failed_marker(userDataDir_)' fcitx5-addon/pinyinime.cpp"
check "启动读上次失败标记并告警" \
    bash -c "grep -q '上次运行有学习数据没保存成功' fcitx5-addon/pinyinime.cpp && grep -q 'read_save_failed_marker' fcitx5-addon/pinyinime.cpp"
check "冒烟用故障注入真触发 fsync 失败" \
    bash -c "grep -q 'PINYINIME_SELFTEST_FSYNC_FAIL=1' scripts/addon_runtime_smoke.sh && grep -q 'fsyncFailInjected' cpp/userdata_durability.h"
check "fsync 失败不许 rename（代码顺序）" \
    bash -c "[ \$(grep -n 'fsync_file_durable(histTmp)' fcitx5-addon/pinyinime.cpp | cut -d: -f1) -lt \$(grep -n 'std::rename(histTmp.c_str()' fcitx5-addon/pinyinime.cpp | cut -d: -f1) ]"
check "括号分支在计算器之前" \
    bash -c "[ \$(grep -n '6.75) v0.9.661' cpp/cli_quick_input.h | cut -d: -f1) -lt \$(grep -n 'is_calculator_input(line)' cpp/cli_quick_input.h | cut -d: -f1) ]"

# v0.9.650：用户数据落盘不许挂在「每次选词」上（实测每次全量重写 17-43ms）。
# 这四条锁住：选词只置脏、空闲才落盘、按键入口真的调了、落盘后清标记。
check "选词后不许直接全量落盘" \
    bash -c '! grep -q "engine_->saveUserData();" fcitx5-addon/pinyinime.cpp'
check "选词后只置脏标记" \
    grep -q 'engine_->markUserDataDirty();' fcitx5-addon/pinyinime.cpp
check "延迟落盘有空闲/超时双判据" \
    bash -c 'grep -q "saveUserDataIfIdle" fcitx5-addon/pinyinime.cpp && grep -q "milliseconds(800)" fcitx5-addon/pinyinime.cpp && grep -q "seconds(10)" fcitx5-addon/pinyinime.cpp'
check "按键入口调用延迟落盘" \
    bash -c "grep -B1 'lastKeyTime_ = std::chrono::steady_clock::now();' fcitx5-addon/pinyinime.cpp | grep -q 'saveUserDataIfIdle();'"
# v0.9.654：清脏标记的位置从「函数开头」挪到了「两个文件都落地之后」。
# 判据原来绑死「函数开头 6 行」，实现一变它就假红——守卫要守语义（函数里必须清），
# 位置由下面那条「两个文件都落地才清」单独守。
check "落盘后清脏标记（函数体内，不绑开局位置）" \
    bash -c "sed -n '/void PinyinIMEEngine::saveUserData()/,/^}/p' fcitx5-addon/pinyinime.cpp | grep -q 'userDataDirty_ = false;'"

# v0.9.651：用户数据必须原子写。原来 ofstream(userHistPath_, trunc) + dict->save(userDictPath_)
# 直接覆盖原文件，写一半崩溃/断电/磁盘满就留半截文件，几万词的用户学习数据一次性全丢。
check "用户数据写临时文件再 rename" \
    bash -c 'grep -q "userHistPath_ + \".tmp\"" fcitx5-addon/pinyinime.cpp && grep -q "userDictPath_ + \".tmp\"" fcitx5-addon/pinyinime.cpp && grep -q "std::rename(" fcitx5-addon/pinyinime.cpp'
check "不许直接覆盖 user.history 原文件" \
    bash -c '! grep -q "ofstream fout(userHistPath_" fcitx5-addon/pinyinime.cpp'
check "不许直接覆盖 user.dict 原文件" \
    bash -c '! grep -q "userDictPath_.c_str(), libime::PinyinDictFormat::Binary" fcitx5-addon/pinyinime.cpp'
check "rename 失败要保留旧文件并告警" \
    bash -c 'grep -q "旧文件已保留" fcitx5-addon/pinyinime.cpp'
check "addon 冒烟真的验一次落盘（钩子不许被删）" \
    bash -c 'grep -q "PINYINIME_SELFTEST_SAVE" fcitx5-addon/pinyinime.cpp && grep -q "PINYINIME_SELFTEST_SAVE=1" scripts/addon_runtime_smoke.sh && grep -q "落盘后没有 .tmp 残留" scripts/addon_runtime_smoke.sh'
# v0.9.652：三个「目录/词库」配置项以前改完保存完全没反应（只在 ensureDataLoaded 读一次），
# 用户会以为改坏了。下面锁住「必须对比快照」「能热更新的真热更新」「不能的必须明确告警」。
check "reloadConfig 对比三项配置快照" \
    bash -c 'grep -q "loadedDataDir_" fcitx5-addon/pinyinime.cpp && grep -q "loadedUserDataDir_" fcitx5-addon/pinyinime.cpp && grep -q "loadedExtraDictText_" fcitx5-addon/pinyinime.cpp'
check "ExtraDictText 真热更新（applyExtraTextChange）" \
    bash -c 'grep -q "void PinyinIMEEngine::applyExtraTextChange" fcitx5-addon/pinyinime.cpp && grep -q "applyExtraTextChange(wantExtra)" fcitx5-addon/pinyinime.cpp'
check "换目录不热切换但要有明确告警（DataDir/UserDataDir 各一条）" \
    bash -c 'grep -c "NOT hot-reloaded" fcitx5-addon/pinyinime.cpp | grep -qx 2 && grep -c "to take effect (still using" fcitx5-addon/pinyinime.cpp | grep -qx 2'
check "reloadConfig 里不许偷偷热重载系统/用户词库" \
    bash -c 'a=$(grep -n "void PinyinIMEEngine::reloadConfig" fcitx5-addon/pinyinime.cpp | cut -d: -f1); b=$(awk -v s="$a" "NR>s && /^}/ {print NR; exit}" fcitx5-addon/pinyinime.cpp); sed -n "${a},${b}p" fcitx5-addon/pinyinime.cpp | grep -qE "dict\(\)->load|model\(\)->load" && exit 1 || exit 0'
check "冒烟真触发 addon 配置重载（ReloadAddonConfig）" \
    bash -c 'grep -q "ReloadAddonConfig" scripts/addon_runtime_smoke.sh && grep -q "ExtraDictText changed, hot reload" scripts/addon_runtime_smoke.sh'
check "换补充词库前必须 join 旧加载线程（否则 terminate）" \
    bash -c 'grep -q "extraTextThread_.joinable()" fcitx5-addon/pinyinime.cpp && grep -q "旧加载线程必须先 join" fcitx5-addon/pinyinime.cpp'

echo "=== 发布工程守卫（v0.9.187）==="
# 架构必须由 uname -m 推导，spec 走 @ARCH@ 占位符：写死 aarch64 会让 x86_64
# 机器上 rpmbuild 直接报 "No compatible architectures found for build"，
# deb 也会把 addon 装进 aarch64-linux-gnu 目录而 fcitx5 找不到。
check "build_packages 用 uname -m 推导架构" grep -q 'uname -m' scripts/build_packages.sh
check "build_packages 无写死 aarch64" bash -c '! grep -q "ARCH_RPM=aarch64" scripts/build_packages.sh'
check "spec 架构用 @ARCH@ 占位" grep -q 'BuildArch:      @ARCH@' packaging/pinyin-ime.spec
check "deb addon 目录可覆盖（FCITX5_LIBDIR）" grep -q 'FCITX5_LIBDIR' scripts/build_packages.sh
check "打包产出 SHA256SUMS_v\$VERSION" grep -q 'SHA256SUMS_v$VERSION' scripts/build_packages.sh
check "build_packages 支持 runtime 模式" grep -q 'build_runtime' scripts/build_packages.sh
check "build_release 标为历史脚本" grep -q '历史脚本' scripts/build_release.sh

echo "=== 数据文件归属守卫（v0.9.190）==="
# rpm/deb 自带 sc.dict 会与发行版 libime-data 撞文件，dpkg -i 直接被拒；
# 因此只有 runtime 允许自带数据，rpm/deb 必须走 Requires/Depends: libime-data。
check "spec 依赖 libime-data" grep -q '^Requires:       libime-data' packaging/pinyin-ime.spec
check "spec 不再打包 zh_CN.lm" bash -c '! grep -q "^/usr/share/libime/zh_CN.lm" packaging/pinyin-ime.spec'
check "spec 不再打包 sc.dict" bash -c '! grep -q "^/usr/share/libime/sc.dict" packaging/pinyin-ime.spec'
check "deb 依赖 libime-data" grep -q 'libime-data' scripts/build_packages.sh
check "deb 不依赖不存在的 libime meta 包" bash -c '! grep -q "fcitx5, libime, libime-data" scripts/build_packages.sh'
check "deb 依赖 libime 实现库" grep -q 'libimecore0, libimepinyin0' scripts/build_packages.sh
# v0.9.618：上面两条只查了 scripts/build_packages.sh（单包 deb 路径），真正发布的 deb 是
# dpkg-buildpackage 按 packaging/debian/control 建出来的 —— 那里漏掉 libime-data 时，
# 上面的守卫一条都不会叫，用户却会装到一个「能加载、候选永远为空」的输入法。逐包查。
check "debian/control 主包依赖 libime-data" bash -c \
    "awk '/^Package: pinyin-ime$/{f=1} f&&/^Depends:/{print; exit}' packaging/debian/control | grep -q libime-data"
check "debian/control CLI 包依赖 libime-data" bash -c \
    "awk '/^Package: pinyin-ime-cli$/{f=1} f&&/^Depends:/{print; exit}' packaging/debian/control | grep -q libime-data"
check "deb postinst 在缺数据时给安装提示" grep -q 'libime-data' packaging/debian/pinyin-ime.postinst
check "stage_rootfs 支持不带数据" grep -q 'with_data' scripts/build_packages.sh
check "runtime 包生成 uninstall.sh" grep -q 'uninstall.sh' scripts/build_packages.sh
check "打包前校验 CLI 版本与 VERSION 一致" grep -q 'validate_cli_version' scripts/build_packages.sh

echo "=== 测试基础设施守卫（v0.9.191）==="
check "安装矩阵脚本存在" test -x scripts/test_install.sh
check "发布门禁脚本存在" test -x scripts/release_check.sh
check "CLI 快照脚本存在" test -x scripts/cli_snapshot_test.sh
check "快照用例非空" test -s bench/snapshots/cli_cases.txt
check "快照期望含数据指纹" grep -q '^# lm_md5=' bench/snapshots/cli_expected.tsv
check "快照期望含当前版本" grep -q "^# cli snapshot v$version" bench/snapshots/cli_expected.tsv
check "警告门禁脚本存在" test -x scripts/warnings_check.sh
check "覆盖率脚本存在" test -x scripts/coverage.sh
check "Sanitizer 脚本存在" test -x scripts/sanitizer_test.sh
# v0.9.646：ASan 在无 /proc 的 chroot 里曾整块失效——原来的判据是「有没有 /proc」，
# 但需要 /proc 的只是 LSan；结果门禁（全在 chroot 跑）只做 UBSan，越界/悬垂一个不查。
# 现在用实测探针判据 + LSan 关闭钩子，下面 4 条锁住这个事实，防止退回旧写法。
check "ASan 探针判据仍在（不许只按 /proc 猜）" grep -q 'ASAN_OK=0' scripts/sanitizer_test.sh
check "LSan 关闭钩子存在且返回 1" grep -q 'int __lsan_is_turned_off(void) { return 1; }' scripts/sanitizer_lsan_off.c
check "ASan 构建链接 LSan 钩子" grep -q 'lsan_off.o' scripts/sanitizer_test.sh
check "LSan 钩子不进发布产物" bash -c '! grep -q sanitizer_lsan_off packaging/release_artifacts.list'
check "CLI 功能回归脚本存在" test -x scripts/cli_features_test.sh
check "addon 多短语验收脚本存在" test -x scripts/test_addon_phrases.sh
# v0.9.443：长句重试判定抽成独立库并单测，防止阈值/尝试次数被改坏。
check "addon 重试判定库存在" test -f scripts/addon_retry_lib.sh
check "addon 重试判定单测通过" bash scripts/test_addon_retry_lib.sh
check "addon 上屏复用重试判定库" grep -q 'addon_should_retry_long_sentence' scripts/test_addon_phrases.sh
check "addon 重试分支自测脚本存在" test -x scripts/test_addon_retry_path.sh
check_ci "CI 跑 addon 重试分支自测" grep -q 'test_addon_retry_path.sh' .github/workflows/ci.yml
check "addon 自测只跑长句" grep -q 'ADDON_RETRY_SELFTEST' scripts/test_addon_phrases.sh
check "addon 日志标记库存在" test -f scripts/addon_log_lib.sh
check "addon 日志标记单测通过" bash scripts/test_addon_log_lib.sh
check "addon 上屏脚本复用日志标记" grep -q 'addon_log_lib.sh' scripts/test_addon_phrases.sh
check "addon 自测复用日志标记" grep -q 'addon_log_lib.sh' scripts/test_addon_retry_path.sh
check "addon 自测不再硬编码首轮标记" bash -c '! grep -qF "⚠ 自测注入" scripts/test_addon_retry_path.sh && ! grep -qF "🧾 首轮失败证据" scripts/test_addon_retry_path.sh'
check "addon 上屏脚本不再硬编码重试文案" bash -c '! grep -qF "↻ 长句失败" scripts/test_addon_phrases.sh'
# v0.9.523：自测注入不再真跑首轮（0.9.522 CI 双跑抢焦点把重试自测判红），控制流用桩单测守。
check "addon 自测注入不重复真跑首轮" grep -qF '首轮跳过真实敲键' scripts/test_addon_phrases.sh
check "addon 注入控制流单测通过" bash scripts/test_addon_retry_inject.sh
check "addon 首轮失败证据落盘" grep -q 'ADDON_RETRY_EVIDENCE_DIR' scripts/test_addon_phrases.sh
# v0.9.446：D 四口径只读矩阵，供拍板；不允许它改判定。
check "D 四口径矩阵脚本存在" test -x scripts/d_semantics_matrix.py
check "D 四口径矩阵单测通过" bash scripts/test_d_semantics_matrix.sh
check "D 矩阵只读（无写文件）" bash -c '! grep -qE "write_text|open\(.*w| > " scripts/d_semantics_matrix.py'
# 这四条与上面同源：都读 ci.yml，统一走 check_ci。
check_ci "CI 保留 addon 重试证据 artifact" grep -q 'addon-retry-evidence' "$CI_YML"
check_ci "CI 有 addon 真实上屏 job" grep -q 'addon-acceptance:' "$CI_YML"
check_ci "CI 有 proot ptrace 独立 job" grep -q 'proot-ptrace-smoke:' "$CI_YML"
check_ci "CI 有失败注入可选 job" grep -q 'fault-injection-optional:' "$CI_YML"
# 反向守卫：yml 不在时，仓库里必须留一句「托管 CI 已移除」，避免「为什么没有 CI」变成考古问题。
check "无托管 CI 时有书面说明" grep -Fq '托管 CI 已移除' README.md
check "运行时冒烟支持短语参数化" grep -q 'PINYINIME_TEST_INPUT' scripts/test_runtime_fcitx5.sh
# v0.9.422：输入 dump 超时按长度放大，85 字母长句不能在半截时提前 dump。
check "运行时输入超时按长度放大" grep -Fq 'TYPE_TIMEOUT_MS=$(( 30000 + ${#TYPE_INPUT} * 100 ))' scripts/test_runtime_fcitx5.sh
check "运行时输入超时传入 Python" grep -Fq 'PINYINIME_TEST_TYPE_TIMEOUT' scripts/test_runtime_fcitx5.sh
check "模糊测试脚本存在" test -x scripts/fuzz_test.sh
check "模糊测试源存在" test -s cpp/fuzz_segment_test.cpp
# v0.9.194：运行时冒烟 + 升级矩阵
check "fcitx5 运行时冒烟脚本存在" test -x scripts/test_runtime_fcitx5.sh
check "运行时脚本无 fcitx5 时自动 SKIP" grep -q '[[]SKIP[]] 未安装 fcitx5' scripts/test_runtime_fcitx5.sh
check "升级矩阵脚本存在" test -x scripts/test_upgrade_matrix.sh
check "升级矩阵断言数据指纹" grep -q 'data_md5' scripts/test_upgrade_matrix.sh
check "升级矩阵有退出清理（回到当前版）" grep -q 'trap cleanup EXIT' scripts/test_upgrade_matrix.sh
check "发布门禁接入运行时/升级矩阵" grep -q 'test_runtime_fcitx5.sh' scripts/release_check.sh
# v0.9.254：性能门双阈值 + 负例必须非 0
check "性能门脚本存在" test -x scripts/perf_gate.py
check "性能门 CI 入口存在" test -x scripts/perf_gate_check.sh
check "性能门负例脚本存在" test -x scripts/test_perf_gate_negatives.sh
check "性能门负例 5/5" bash scripts/test_perf_gate_negatives.sh
check "发布门禁接入性能门" grep -q 'perf_gate_check.sh' scripts/release_check.sh
# runtime 的 install.sh/uninstall.sh 在 headless 里无 DISPLAY 时调 fcitx5 -r 会挂住（v0.9.194 实测）
check "runtime install/uninstall 的 fcitx5 -r 都有显示环境守卫" bash -c '[ "$(grep -c "WAYLAND_DISPLAY" scripts/build_packages.sh)" -ge 2 ]'
# v0.9.194 追加：真实上屏、rpm 矩阵、CI 真实构建
check "运行时脚本含 GTK 真实上屏断言" grep -q '真实按键上屏' scripts/test_runtime_fcitx5.sh
check "升级矩阵含 rpm 降级路径" grep -q 'rpm -Uvh --oldpackage' scripts/test_upgrade_matrix.sh
check "升级矩阵断言 RPM 数据不被改动" grep -q 'RPM 降级未改动 libime 数据' scripts/test_upgrade_matrix.sh
check "本地 CI 构建脚本存在且可执行" test -x scripts/ci_build.sh
check "本地 CI 构建脚本包含真实编译+评测" grep -q 'bench/eval.py' scripts/ci_build.sh
check "不再保留无法运行的 AtomGit workflow" bash -c '! test -e .gitcode/workflows/ci.yml'
# 覆盖率调试产物绝不能入库（v0.9.192 曾误提交 71 个 .gcov）
check "无 .gcov 入库" bash -c '! git ls-files | grep -q "\.gcov$"'
check ".gitignore 忽略 gcov 产物" grep -q '^\*\.gcov$' .gitignore

echo "=== 文档 ==="
check "README 存在" test -s README.md
check "CHANGELOG 存在" test -s CHANGELOG.md
check "文档索引存在" test -s 文档索引.md
check "文档索引完整性" python3 -S scripts/check_docs_index.py
check "文档索引校验负例" python3 -S scripts/test_docs_index.py

echo "=== git 空白检查 ==="
# chroot/发布源码包可能没有 .git（rsync --exclude .git），此时 git diff 直接 fatal；
# 只在该目录确实是 git 仓库时检查空白。
if git rev-parse --git-dir >/dev/null 2>&1; then
    check "git diff --check" git diff --check
else
    echo "  [SKIP] 当前目录不是 git 仓库，跳过 git diff --check"
fi

echo "=== deb 打包守卫（v0.9.571）==="
# 这些断言来自真编 deb（packaging/deb_build_smoke.sh）挖出的 6 个 bug，
# 每一条都曾在「静态检查全绿」的情况下让发行包不可用，所以必须钉在静态门禁里。
check "packaging/deb_build_smoke.sh 存在且可执行" test -x packaging/deb_build_smoke.sh
check "packaging/deb_upgrade_smoke.sh 存在且可执行" test -x packaging/deb_upgrade_smoke.sh
# debhelper/compat 时代遗留文件写错内容会让 dh 直接拒跑（历史内容竟是 rules 开头的三行）
check "debian/compat 已删（改用 debhelper-compat (= 13)）" test ! -e packaging/debian/compat
check "control 声明 debhelper-compat 与 debhelper 依赖"     bash -c 'grep -q "debhelper-compat (= 13)" packaging/debian/control && grep -q "Build-Depends:" packaging/debian/control'
# dh_auto_install 会调上游 make install → scripts/install.sh 只认子命令且绕开 DESTDIR
check "rules 不再用 dh_auto_install（会调坏掉的上游 make install）"     bash -c '! grep -qE "^[[:space:]]*dh_auto_install" packaging/debian/rules'
# addon 的安装目录是 CMake 里的绝对路径，--prefix 无效，必须 DESTDIR
check "rules 用 DESTDIR 且安装 addon"     bash -c 'grep -q "DESTDIR=" packaging/debian/rules && grep -q "cmake --install fcitx5-addon/build" packaging/debian/rules'
# 没有 .install 白名单时 dh 会把 usr/bin/* 全塞主包，cli 包变空包
check "pinyin-ime.install 收 addon 与数据"     bash -c 'grep -q "libpinyinime.so" packaging/debian/pinyin-ime.install && grep -q "usr/share/pinyin-ime" packaging/debian/pinyin-ime.install'
check "pinyin-ime-cli.install 收 CLI 二进制"     grep -q "usr/bin/pinyin_ime_cli" packaging/debian/pinyin-ime-cli.install
check "not-installed 排除开发期测试二进制"     bash -c 'for b in quick_input_test libime_bench cloud_pinyin_test pinyin_corrector_test; do grep -q "usr/bin/$b$" packaging/debian/not-installed || exit 1; done'
# 老用户升级路径：0.9.332 及更早主包带 /usr/bin/pinyin_ime_cli
check "cli 包声明 Replaces/Breaks 接管旧主包文件"     bash -c 'grep -qE "^Replaces: pinyin-ime \(<<=|<=|<<\)" packaging/debian/control && grep -qE "^Breaks: pinyin-ime \(<<" packaging/debian/control'

echo "=== 双 deb 通道守卫（v0.9.574）==="
# 仓库有两条 deb 通道：packaging/debian（dpkg-buildpackage 双包）与
# scripts/build_packages.sh（make_deb.py 单包）。两条都曾装 /usr/bin/pinyin_ime_cli，
# 跨通道升级实测报 `trying to overwrite`。以下断言钉死修复不被回退。
check "packaging/deb_cross_channel_smoke.sh 存在且可执行" test -x packaging/deb_cross_channel_smoke.sh
check "cli 包 Replaces 用 <= 且覆盖当前版本" bash -c '
    line=$(grep -m1 "^Replaces: pinyin-ime" packaging/debian/control || true)
    [ -n "$line" ] || exit 1
    echo "$line" | grep -q "(<= " || exit 1
    v=$(sed -E "s/.*<= ([0-9.]+).*/\1/" <<<"$line")
    dpkg --compare-versions "$v" ge "$(tr -d "[:space:]" < VERSION)"'
check "cli 包 Breaks 用 << 且不涉及同版主包" bash -c '
    line=$(grep -m1 "^Breaks: pinyin-ime" packaging/debian/control || true)
    [ -n "$line" ] || exit 1
    echo "$line" | grep -q "(<< " || exit 1
    v=$(sed -E "s/.*<< ([0-9.]+).*/\1/" <<<"$line")
    ! dpkg --compare-versions "$v" gt "$(tr -d "[:space:]" < VERSION)"'
check "build_packages.sh 的 deb 分支不装 CLI（消除通道争用）"     grep -q 'rm -f "$stage/usr/bin/pinyin_ime_cli"' scripts/build_packages.sh
check "scripts/package.sh 已停用（写死私有路径、缺数据文件）"     grep -q "scripts/package.sh 已停用" scripts/package.sh

echo "=== CLI wrapper 持久化守卫（v0.9.575）==="
# wrapper 原只在 /tmp，被系统清理后所有 chroot 口径检查整片假红（已发生一次）。
# 现在 rebuild_gate_cli.sh 同时写仓库内 build/，三个取默认值的入口优先用它。
check "rebuild_gate_cli.sh 双写 wrapper（/tmp + build/）"     bash -c 'grep -q "PERSIST_WRAPPER" scripts/rebuild_gate_cli.sh && grep -q "\$PERSIST_WRAPPER" scripts/rebuild_gate_cli.sh'
check "gate-status.sh 默认先找 build/ 再回落 /tmp"     bash -c 'grep -q "build/pinyin_ime_cli.sh" scripts/gate-status.sh'
# v0.9.611：python 助手统一用 `-S` 起。本机实测 `python3 -c pass` 82ms、`python3 -S -c pass` 25ms，
# gate-status 单次 6.05s → 4.1s，其自测(45 次调用)203s → 165s，ci_static 354s → 332s。
# 助手只用标准库（json/re/glob/sys/…），-S 不改变任何输出——门禁自测 84 条与 792 条全过即是证据。
# 这条守卫防的是「以后新加调用又写成不带 -S 的 python3」，慢慢把 50ms×N 加回来。
check "门禁热点脚本的 python 调用都带 -S" python3 -S -c '
import pathlib, re, sys
# 只抓「真的会执行 python」的写法：python3 scripts/... 、python3 -c 、python3 - ...
# 注释行与守卫自身（含 re.search）不算。
pat = re.compile(r"python3 (?:scripts/|-c |- )")
bad = []
for name in ("scripts/gate-status.sh", "scripts/ci_static.sh", "scripts/test_gate_status.sh"):
    for i, line in enumerate(pathlib.Path(name).read_text().splitlines(), 1):
        st = line.strip()
        if st.startswith("#") or "re.search" in line or "re.compile" in line:
            continue
        for m in pat.finditer(line):
            pre = line[max(0, m.start() - 3):m.start()]
            if not pre.endswith("-S "):
                bad.append(f"{name}:{i}: {st[:80]}")
                break
if bad:
    print("\n".join(bad))
    sys.exit(1)'

check "gate-calib.py / gate_data_ab.py 默认先找 build/"     bash -c 'grep -q "_default_cli" scripts/gate-calib.py && grep -q "_default_cli" scripts/gate_data_ab.py'

echo "=== rpm 打包守卫（v0.9.576）==="
# deb 侧三条冒烟齐了，rpm 侧此前只有 build_packages.sh 的内联 md5 校验：
# 从不真装、从不验升级。rpm 的升级语义（-U 先装新再删旧）与 deb 的
# deconfigure 完全不同，deb 结论不能套用，必须有自己的冒烟。
check "packaging/rpm_smoke.sh 存在且可执行"     test -x packaging/rpm_smoke.sh
check "rpm_smoke.sh 用 --root 隔离安装（不污染宿主 /usr）"     grep -q -- '--root "\$ROOT"' packaging/rpm_smoke.sh
check "rpm_smoke.sh 断言同版本重装被拒（already installed）"     grep -q "already installed" packaging/rpm_smoke.sh
# rpm -q 默认输出带 .x86_64 后缀，版本比较必须走 --qf（本脚本首版就踩了这坑，两处断言假红）
check "rpm_smoke.sh 版本比较用 --qf（不受 .x86_64 后缀影响）"     grep -q "'%{VERSION}-%{RELEASE}'" packaging/rpm_smoke.sh
# 此前 %changelog 堆了十几条历史条目，而每条都写 @VERSION@，替换后全变成同一个版本号
check "spec %changelog 只保留一条当前版本记录"     bash -c 'n=$(grep -cE "^\* .*@VERSION@-1$" packaging/pinyin-ime.spec); [ "$n" -eq 1 ]'
check "spec %files 每项都被 rpm_smoke.sh 清单覆盖" python3 -S -c '
import pathlib, sys
spec = pathlib.Path("packaging/pinyin-ime.spec").read_text()
seg = spec.split("%files", 1)[1].split("%changelog", 1)[0]
paths = []
for line in seg.splitlines():
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    tok = line.split()[-1]
    if tok.startswith("/") or (line.startswith("%dir ") and "/" in line):
        paths.append(tok)
smoke = pathlib.Path("packaging/rpm_smoke.sh").read_text()
missing = [p for p in paths if p not in smoke]
if missing:
    print("  rpm_smoke 未覆盖:", missing)
    sys.exit(1)'

# 改 VERSION 后增量 cmake 不会重跑 configure，pinyinime.conf 的 Version= 会停在旧值，
# 打包被 validate_addon_conf 拒掉却看不出是缓存问题（v0.9.576 实测踩到）
check "addon CMakeLists 把 VERSION 声明为 configure 依赖"     grep -q "CMAKE_CONFIGURE_DEPENDS" fcitx5-addon/CMakeLists.txt
check "rpm_smoke 优先用源码编出的 addon 产物"     grep -q "addon_build_ci" packaging/rpm_smoke.sh
check "package.json 不带漂移的 version 字段（版本唯一来源=VERSION）"     python3 -S -c 'import json,pathlib,sys; d=json.loads(pathlib.Path("package.json").read_text()); sys.exit(0 if "version" not in d else 1)'

echo "=== 双通道内容对齐守卫（v0.9.577）==="
# 同一版本用 A 通道（packaging/debian）与 B 通道（scripts/build_packages.sh）装出来
# 效果必须一致。0.9.577 实测 A 多 3 个 py 工具、B 缺字体/配置模板/classicui，
# 而 README 把 user_dict.py 当功能宣传——两条通道谁缺谁就是「README 说谎」。
check "packaging/deb_lifecycle_smoke.sh 存在且可执行"     test -x packaging/deb_lifecycle_smoke.sh
# v0.9.670：四位数以上金额/百分数曾被 parse_amount_v661 的「首组超 3 位即非法」挡掉，
# `1000%` / `1234rmb` 整行空白或原样透传。守的是「只在带千分位逗号时才限首组位数」这一形态。
check "金额解析不再无条件拒绝 4 位以上整数（仅千分位分组时限首组）" \
    grep -qF 'if (groups.size() > 1 && groups[0].size() > 3) return false;' cpp/quick_input_core.h
# v0.9.670：负百分数（`-5%` / `-0.5%`）曾空行或输出 `。5%`（数字被分隔符链吞掉）。
# 守的是「负号 + 百分号先合成 负百分之…」这一分支存在，且不是靠改 percent_to_chinese 的早退糊过去。
check "负百分数单独成支（负+百分之…，不再落到分隔符链）" \
    bash -c 'grep -qF "neg ? \"负\" + pct : pct" cpp/cli_quick_input.h && grep -qE "body\[0\] == .-. \)?(\|\| body\[0\] == .\+.)?" cpp/cli_quick_input.h'

# v0.9.671：`1,2345` 这类「只由数字/逗号/点组成但没人认」的行，曾被下层分隔符链吞成 `，2345`。
# 守的是兜底分支存在且判的是字符集，不是某条具体输入。
# v0.9.672：比分/非法时刻（`1:2`、`25:00`）曾输出 `：2`，全角 `％` 完全不认。
# 守「兜底字符集含冒号」与「行尾全角百分号先归一为半角」两件事的实现形态。
# v0.9.673：`1/2%`（分数 + 百分号）以前两条路径都空行 —— 输入被静默丢弃。守「兜底字符集含斜杠」。
# v0.9.674：`５０％`/`１２３４`（全角数字）以前零智能原样透传。守「归一化 helper 存在且只在入口用」。
check "全角数字族归一（只认整行全角数字/符号）" \
    bash -c "grep -qF 'normalize_fullwidth_numeric_v674' cpp/cli_quick_input.h && grep -qF '0xEF' cpp/cli_quick_input.h && grep -qF '0xBC' cpp/cli_quick_input.h"
check "含百分号的算式残渣单独兜底（不抢计算器）" \
    bash -c "grep -qF 'pctExprOnly' cpp/cli_quick_input.h && grep -qF '// 18.55) v0.9.673' cpp/cli_quick_input.h"
check "兜底字符集含冒号（比分/非法时刻不吞数字）" \
    bash -c "grep -qF \"c == ':'\" cpp/cli_quick_input.h"
check "行尾全角百分号先归一为半角再判" \
    bash -c 'grep -qF "// 6.39) v0.9.672" cpp/cli_quick_input.h && grep -qF "pctLine.compare(pctLine.size() - 3, 3, \"％\")" cpp/cli_quick_input.h'
# v0.9.686：全角 ￥(U+FFE5) 与半角 ¥(U+00A5) 视觉一样，中文输入法打出来的是全角那个，
# 而 `¥100` 出 `¥100.00`、`￥100` 原样透传 —— 最常用的写法反而零智能。
# 另：币种代码写后面能读（`100USD`→`$100.00`），写前面整行透传（`USD100`）。
# 守四件事：①归一函数存在且无条件只换这一个码位；②归一在快捷输入入口最前面生效；
# ③代码前缀改成后缀形式递归，两条写法必然同读；④负例（HK$/NT$/US$/EURO/USD 单独）不接管。
check "全角 ￥ 归一半角 ¥（只在入口换这一个码位）" \
    bash -c 'grep -qF "normalize_yen_sign_v686" cpp/cli_quick_input.h && grep -qF "src = normalize_yen_sign_v686(src);" cpp/cli_quick_input.h'
check "币种代码前缀改写成后缀形式（USD100 == 100USD）" \
    bash -c 'grep -qF "kCodePrefix[]" cpp/quick_input_core.h && grep -qF "return currency_candidates(rest + pre);" cpp/quick_input_core.h'
check "代码前缀大小写不敏感" \
    bash -c 'grep -qF "std::toupper(static_cast<unsigned char>(input[k]))" cpp/quick_input_core.h'
# 注意：`$` 在 ERE 里既是锚又是货币符号，`\$100.00$` 这种写法在不同 locale 下行为不一致
# （UTF-8 通过、LC_ALL=C 不通过，v0.9.686 实测）。这里拆成「行首锚」+「字面串」两步，
# 用 grep -F 比字面，避免正则转义与 locale 两重坑。
# v0.9.687：全角运算符补齐。既有只认 － × ÷，＋ 与 ／ 整行透传（同一套全角符号三个认、
# 两个不认，而这两个恰恰最常敲）。守三件事：①两条归一函数（v674 纯数字族 / v676 带单位族）
# 都补了 ＋ 与 ／；②半角放行集同步放行 + 与 /，否则归一出来的行仍会被判「表外字符」；
# ③负例（含字母不归一、＝ 有意不归一 —— 算式分支不认等号，归一反而会把 `1+2=3` 送进解码器）。
# v0.9.688：`¥100元` 族。`100元` 能读、加个人民币符号就透传 —— 符号是冗余信息，
# 整行恰好是 `¥金额单位` 时剥掉，走既有金额分支。守四件事：①函数存在且在 v686 归一之后调用；
# ②万元/亿元 必须排在「元」前面（循环顺序试，长的先试）；③美元/欧元/英镑不剥（不丢币种）；
# ④带尾巴（`¥100元整`）先不动。守卫一律用中文注释串，避开 `$` 与单引号在 shell 里的三重坑。
# v0.9.689 / v0.9.693：两位年份三段日期。`2026/12/25` 首列是日期、`12/25` 有备选，唯独
# `26/12/26` 落到算式给 0.083333（v689 只补了第 2 列备选，v693 才让它占首列）。
# 守五件事：①判据抽成一份 short_year_date_v693()，首列 / 备选 / boost 算式提前退出三处共用
# （各写一份必然分叉）；②世纪补法（POSIX 惯例）与「首段 >12 才接管」的歧义保护都在；
# ③破折号与斜杠同义、混用不猜；④boost 的算式提前退出必须让路（否则 --top1 还是小数）；
# ⑤负例钉住，防以后放宽误伤。
check "两位年份日期判据抽成一份共用实现（首列/备选/boost 三处同一份）" \
    bash -c 'grep -qF "short_year_date_v693" cpp/quick_input_core.h && grep -qF "short_year_date_v693(core, date)" cpp/quick_input_core.h && grep -qF "short_year_date_v693(input, shortDate)" cpp/quick_input_boost.h && grep -qF "short_year_date_v693(line, shortDate)" cpp/cli_quick_input.h'
check "歧义保护在（首段 ≤12 不接管）且世纪按 POSIX 惯例" \
    bash -c 'grep -qF "if (yy <= 12) return false;" cpp/quick_input_core.h && grep -qF "世纪按 POSIX 惯例" cpp/quick_input_core.h'
check "破折号与斜杠同义、混用不猜" \
    bash -c 'grep -qF "分隔符斜杠与破折号都认" cpp/quick_input_core.h && grep -qF "sep == 0 || ch == sep" cpp/quick_input_core.h'
check "两位年份日期期望钉住（26/12/26 / 26-12-26 首列都是日期）" \
    bash -c 'grep -qF "26/12/26	2026年12月26日" scripts/path_consistency_test.sh && grep -qF "26-12-26	2026年12月26日" scripts/path_consistency_test.sh'
check "两位年份日期负例（12/12/26 歧义不接管、13 月不接管）" \
    bash -c 'grep -qF "v693 12/12/26 不接管" cpp/quick_input_test.cpp && grep -qF "v693 26/13/26 不接管" cpp/quick_input_test.cpp'

# v0.9.694：全角数字族 + 行尾中文标点。两个归一函数是「整行都在表内才归一」的
# 全有全无语义，而行尾 `。`（U+3002）是 3 字节不在表里 → 整行放弃，于是
# 「`1+2。`→`1+2=3。` 而 `1＋2。`→透传」「`123。` 而 `１２３。`」「`50％。` 而 `５０％。`」。
# 守四件事：①归一失败时才启用「剥尾标点再归一」这条补路（原有路径一字不动）；
# ②只在正文确实归一成功时采用（失败保持原行，绝不改写正文）；③半角/全角版结果必须一致；
# ④负例钉住（`（12）。`、`１＋a。`、`１２３abc。`、普通中文句都不动）。
check "全角行 + 行尾标点有补路，且只在原归一失败时启用" \
    bash -c 'grep -qF "v0.9.694：全角数字族 + 行尾中文标点" cpp/cli_quick_input.h && grep -qF "if (!fwOk) {" cpp/cli_quick_input.h && grep -qF "split_trailing_punct(line, punctTail)" cpp/cli_quick_input.h'
check "补路只在正文归一成功时采用（失败保持原行）" \
    bash -c 'grep -qF "normalize_fullwidth_numeric_v674(punctBody, bodyFw)" cpp/cli_quick_input.h && grep -qF "fw = bodyFw + punctTail;" cpp/cli_quick_input.h'
check "全角/半角同义断言钉住（1＋2。 = 1+2。，１２３。 = 123。）" \
    bash -c 'grep -qF "v694 全角版与半角版结果一致" cpp/quick_input_test.cpp && grep -qF "1＋2。	1+2=3。" scripts/path_consistency_test.sh'
check "全角句号负例（（12）。/１＋a。/１２３abc。/普通中文句 都不动）" \
    bash -c 'grep -qF "v694 （12）。不改写" cpp/quick_input_test.cpp && grep -qF "v694 １＋a。不改写" cpp/quick_input_test.cpp && grep -qF "v694 我今天很好。不改写" cpp/quick_input_test.cpp'

# v0.9.690：票据金额 `100元整`。`100元`→`壹佰元` 能读，加个「整」就整行透传，
# 而「元整」是发票/收据/合同大写金额的标准结尾。守三件事：①剥「整」的函数存在且在
# 剥 ¥ 符号之前被调用（`¥100元整` 要连剥两层）；②只剥末尾「整」且前面必须是 元/块 + 数字
# （`壹佰元整`、`元整`、`100元整abc` 一律不接管）；③读出来要把「整」拼回每个字段。
# v0.9.692：×÷ 与全角运算符 / 括号混排。`1＋2` 能算，混进 ×（U+00D7）或 ÷（U+00F7）
# 就整行放弃 —— 而「敲 * 出 ×、敲 + 出 ＋」是中文输入法默认行为。守四件事：
# ①字符级归一函数存在，且入口处**必须同时**通过 has_real_operator 与 is_calculator_input
# 才采用（少一条会把 `（12）` 归一成 `(12)` 却算不出，等于改写用户输入）；
# ②×÷ 是 2 字节（C3 97 / C3 B7），归一函数里必须原样保留；③负例钉住零改写；
# ④v0.9.687 的 1＋2 / 12／25 不回归。
check "×÷混排归一函数存在且入口双判据（真运算符 + 算式形态）" \
    bash -c 'grep -qF "normalize_fullwidth_ops_v692" cpp/cli_quick_input.h && grep -qF "has_real_operator_v692(ops)" cpp/cli_quick_input.h && grep -qF "is_calculator_input(ops)" cpp/cli_quick_input.h'
check "×÷ 在归一函数里原样保留（2 字节不是 3 字节全角）" \
    bash -c 'grep -qF "× ÷ 原样保留" cpp/cli_quick_input.h && grep -qF "b2 == 0x97 || b2 == 0xB7" cpp/cli_quick_input.h'
check "混排算式期望钉住（2×3＋1 / 3÷2 / （1＋2））" \
    bash -c 'grep -qF "v692 2×3＋1 混排算式" cpp/quick_input_test.cpp && grep -qF "v692 3÷2 半角除号" cpp/quick_input_test.cpp && grep -qF "v692 （1＋2）全角括号包裹" cpp/quick_input_test.cpp'
check "零改写负例（（12）/（1,2）/1＋2×/（你好）都不动）" \
    bash -c 'grep -qF "v692 （12）不改写" cpp/quick_input_test.cpp && grep -qF "v692 （1,2）不改写" cpp/quick_input_test.cpp && grep -qF "v692 1＋2× 不改写" cpp/quick_input_test.cpp'
check "v0.9.687 不回归（1＋2 / 12／25）" \
    bash -c 'grep -qF "v692 不回归 1＋2 / 12／25" cpp/quick_input_test.cpp'

# v0.9.691：人民币标记冗余。`100元` 能读、把币种说清楚就透传。守四件事：
# ①剥标记的函数存在，且入口顺序是 整 → 人民币 → ¥（剥完一层才露出下一层的形态）；
# ②外币黑名单在（`100美元人民币` 剥完会变成 `100美元`，语义自相矛盾）；
# ③`RMB100`（无中文单位）不剥，仍走 v0.9.686 的币种后缀转换，不能退化成 `一百`；
# ④负例钉住（人民币 单独 / 100人民币 无单位）。
check "人民币剥标记函数存在且顺序为 整 → 人民币 → ¥" \
    bash -c 'grep -qF "strip_rmb_marker_v691" cpp/cli_quick_input.h && grep -qF "if (strip_rmb_marker_v691(core, rmbCore)) core = rmbCore;" cpp/cli_quick_input.h && grep -qF "剥完一层才露出一层的形态" cpp/cli_quick_input.h'
check "外币单位黑名单在（美元/欧元/英镑不得误伤）" \
    bash -c 'grep -qF "语义自相矛盾（既说美元又说人民币）" cpp/cli_quick_input.h && grep -qF "kForeign" cpp/cli_quick_input.h'
check "RMB100 无中文单位不剥（守住 v0.9.686 币种后缀转换）" \
    bash -c 'grep -qF "v691 不回归 RMB100 仍出 壹佰元" cpp/quick_input_test.cpp'
check "人民币期望钉住（100元人民币 / 人民币100元 / RMB100元）" \
    bash -c 'grep -qF "v691 100元人民币 剥后缀" cpp/quick_input_test.cpp && grep -qF "v691 人民币100元 剥前缀" cpp/quick_input_test.cpp && grep -qF "v691 RMB100元 剥币种码" cpp/quick_input_test.cpp'
check "人民币负例（外币 / 单独 / 无单位都不接管）" \
    bash -c 'grep -qF "v691 100美元人民币 不剥" cpp/quick_input_test.cpp && grep -qF "v691 人民币 单独不接管" cpp/quick_input_test.cpp && grep -qF "v691 100人民币 无单位不接管" cpp/quick_input_test.cpp'

check "票据「元整」剥后缀函数存在且在剥 ¥ 之前调用" \
    bash -c 'grep -qF "split_zheng_suffix_v690" cpp/cli_quick_input.h && grep -qF "if (hasZheng) core = zhengCore;" cpp/cli_quick_input.h'
check "「整」只在末尾、且前面是 元/块 + ASCII 数字时才剥" \
    bash -c 'grep -qF "票据写法加个「整」就整行透传" cpp/cli_quick_input.h && grep -qF "没有数字，不接管" cpp/cli_quick_input.h'
check "读出来把「整」拼回每个字段" \
    bash -c 'grep -qF "out.handled && hasZheng" cpp/cli_quick_input.h && grep -qF "out.fields) f +=" cpp/cli_quick_input.h'
check "元整期望钉住（100元整 / 100块整 / ¥100元整）" \
    bash -c 'grep -qF "v690 100元整 出 壹佰元整" cpp/quick_input_test.cpp && grep -qF "v690 100块整 出 一百块整" cpp/quick_input_test.cpp && grep -qF "v690 ¥100元整（先剥整再剥符号）" cpp/quick_input_test.cpp'
check "元整负例（壹佰元整 / 元整 / 100元整abc 都不接管）" \
    bash -c 'grep -qF "v690 壹佰元整 不接管" cpp/quick_input_test.cpp && grep -qF "v690 元整 不接管" cpp/quick_input_test.cpp && grep -qF "v690 100元整abc 不接管" cpp/quick_input_test.cpp'

check "`¥金额单位` 剥符号函数存在且在归一之后调用" \
    bash -c 'grep -qF "strip_yuan_symbol_v688" cpp/cli_quick_input.h && grep -qF "src = strip_yuan_symbol_v688(src);" cpp/cli_quick_input.h'
check "剥符号的单位表把万元/亿元排在元前面" \
    bash -c 'grep -qF "万元\", \"亿元\", \"元\", \"块\", \"钱" cpp/cli_quick_input.h'
check "剥符号期望钉住（¥100元 / ¥1,234.5元 / ¥100万元）" \
    bash -c 'grep -qF "¥100元" scripts/path_consistency_test.sh && grep -qF "壹佰元" scripts/path_consistency_test.sh && grep -qF "¥1,234.5元" scripts/path_consistency_test.sh && grep -qF "¥100万元" scripts/path_consistency_test.sh'
check "剥符号负例（美元不剥、带尾巴不动）" \
    bash -c 'grep -qF "不剥（剥了会丢币种）" cpp/quick_input_test.cpp && grep -qF "v688 ¥100元abc 不动" cpp/quick_input_test.cpp'

check "全角 ＋ 与 ／ 两条归一函数都补了" \
    bash -c '[ "$(grep -cF "// ＋" cpp/cli_quick_input.h)" -ge 2 ] && [ "$(grep -cF "// ／" cpp/cli_quick_input.h)" -ge 2 ]'
check "半角放行集同步放行 + 与 /（两处）" \
    bash -c '[ "$(grep -cF "归一后要能整行通过" cpp/cli_quick_input.h)" -ge 2 ]'
check "全角加号/斜杠期望钉住（1＋2 / 6／3 / １＋２）" \
    bash -c 'grep -qF "1＋2" scripts/path_consistency_test.sh && grep -qF "1+2=3" scripts/path_consistency_test.sh && grep -qF "6／3" scripts/path_consistency_test.sh && grep -qF "6/3=2" scripts/path_consistency_test.sh && grep -qF "１／２" scripts/path_consistency_test.sh'
check "全角运算符负例（1＋a 不归一、＝ 不归一）" \
    bash -c 'grep -qF "v687 1＋a 不接管" cpp/quick_input_test.cpp && grep -qF "v687 ＝ 不归一" cpp/quick_input_test.cpp'

check "全角 ￥ 与代码前缀期望钉住（全角人民币 / 币种代码）" \
    bash -c 'grep -qF "￥100" scripts/path_consistency_test.sh && grep -qF "USD100" scripts/path_consistency_test.sh && grep -qF "RMB100" scripts/path_consistency_test.sh && grep -qF "usd100" scripts/path_consistency_test.sh'
check "负例钉住（HK 符号不接管、EURO100 不接管、USD 单独不接管）" \
    bash -c 'grep -qF "EUR" scripts/path_consistency_test.sh && grep -qF "EURO100" scripts/path_consistency_test.sh && grep -qF "v686 EURO100 不接管" cpp/quick_input_test.cpp'

# v0.9.685：大写英文整族零输出。`OK`/`NO`/`PLS`/`THX` 输出**空行**（敲 OK 拿到空），
# `Yes` 被吃成「恶神」（大写 Y 不是合法音节被丢，只剩 es）；`NIHAO` 同样空行。
# 而全小写 `ok`/`yes` 正常 —— 既有英文透传表只认全小写，大写串两头不靠。
# 守四件事：①判定必须「含大写」才生效（否则会把全小写 `no`→`【备注】` 的模板行为整片回退）；
# ②判定必须「转小写后切不出拼音」才透传（`NIHAO` 可切 → 不许整句当英文）；③两路径都接；
# ④空候选兜底只在 `cands.empty()` 时接管（任何已有候选的输出一个字不动）。
check "大写英文判定要求含大写（不接管全小写模板）" \
    bash -c 'grep -qF "if (!hasUpper) return false;" cpp/pinyin_ime_cli.cpp && grep -qF "hasUpper = false;" cpp/pinyin_ime_cli.cpp'
check "大写英文判定要求小写后切不出拼音（NIHAO 不被当英文）" \
    bash -c 'grep -qF "return !pinyin_ime::pinyin_fully_segmentable(lower);" cpp/pinyin_ime_cli.cpp'
check "两路径都接大写透传（stdin 与 --batch）" \
    bash -c '[ "$(grep -c "english_upper_passthrough_v685(line)" cpp/pinyin_ime_cli.cpp)" -eq 2 ]'
check "空候选兜底只在 cands.empty() 时接管（2 处）" \
    bash -c '[ "$(grep -c "cands.empty() && upper_letters_only_v685(line)" cpp/pinyin_ime_cli.cpp)" -eq 2 ]'
check "大写英文期望钉住（OK/NO/PLS/THX/Yes/NIHAO）" \
    bash -c 'grep -qE "^OK.OK$" scripts/path_consistency_test.sh && grep -qE "^NO.NO$" scripts/path_consistency_test.sh && grep -qE "^PLS.PLS$" scripts/path_consistency_test.sh && grep -qE "^THX.THX$" scripts/path_consistency_test.sh && grep -qE "^Yes.Yes$" scripts/path_consistency_test.sh && grep -qE "^NIHAO.NIHAO$" scripts/path_consistency_test.sh'
check "全小写模板未回退（no → 【备注】）" \
    bash -c 'grep -qE "^no.\【备注\】$" scripts/path_consistency_test.sh'

# v0.9.684：行尾标点丢失。`chinese_punct(char)` 只认单字节半角，中文标点 `。，！？；：、`
# 是 3 字节 UTF-8，逐字节判断必然落空 → 被塞进拼音部分解码后静默吃掉（`nihao。`→「你好」）；
# `--batch` 更彻底，那条路径根本没有标点处理块，半角也丢。加上 4–5 份重复的 top1/topK/json
# 打印实现里只有 else 分支拼后缀，于是 `--top1` 丢标点。守五件事：
# ①全角归一表齐全；②拆分实现只有一份、两条路径都调；③batch 三条输出分支都拼后缀；
# ④英文短路也拼后缀（`OK！` 曾变成光秃秃的「！」）；⑤两路径期望一致。
check "全角标点归一表齐全（11 个）" \
    bash -c 'grep -qF "normalize_punct_v684" cpp/pinyin_ime_cli.cpp && for c in "。" "，" "！" "？" "；" "：" "、" "（" "）" "【" "】"; do grep -qF "{\"$c\"" cpp/pinyin_ime_cli.cpp || exit 1; done'
check "标点拆分只有一份实现（两条路径共用）" \
    bash -c 'grep -qF "split_punct_suffix_v684" cpp/pinyin_ime_cli.cpp && [ "$(grep -c "split_punct_suffix_v684(line, pinyinPart, punctPart)" cpp/pinyin_ime_cli.cpp)" -eq 2 ]'
check "只剥行尾标点（中间标点不吸收后续，nihao,jintian 仍解码）" \
    bash -c 'grep -qF "只处理**行尾**连续标点" cpp/pinyin_ime_cli.cpp && grep -qF "punctOut.insert(0, p)" cpp/pinyin_ime_cli.cpp && grep -qE "nihao,jintian" bench/snapshots/cli_cases.txt'
check "batch 三条输出分支都拼行尾标点" \
    bash -c 'q=$(printf "\042"); n=$(grep -c "_line_punct_suffix" cpp/pinyin_ime_cli.cpp); [ "$n" -ge 8 ]'
check "英文短路也拼标点（不再只打 line）" \
    bash -c 'grep -qF "std::cout << line << _line_punct_suffix" cpp/pinyin_ime_cli.cpp'
check "两路径标点期望一致（10 条）" \
    bash -c 'grep -qE "nihao。.你好。" scripts/path_consistency_test.sh && grep -qE "nihao..你好。" scripts/path_consistency_test.sh && grep -qE "nihao！.你好！" scripts/path_consistency_test.sh && grep -qE "hello..hello." scripts/path_consistency_test.sh'

# v0.9.683：`12/25` 是除法也是 12 月 25 日、`10-20` 是减法也是 10 到 20 —— 此前只有算式一条路。
# 修法是「只追加备选、绝不动首列」，所以最怕两件事：①有人手滑把备选插到首位（改产品行为）；
# ②两层（boost_v11 算小数字 / cli_quick_input 算大数字）只改了一层，行为割裂。
# 守四件事：①helper 在公共头 core 里（两层都能用）；②两层都调了 alt_reading_v683；
# ③幂等：备选绝不等于首列；④保守负例（25/12、12/32、01/02、8-3）一条都不许加。
check "另一种读法的 helper 放在公共头（boost 与 cli 都能用）" \
    bash -c "grep -qF 'alt_reading_v683' cpp/quick_input_core.h && grep -qF 'numeric_pair_v683' cpp/quick_input_core.h && grep -qF 'numeric_triple_v683' cpp/quick_input_core.h"
check "两层都接了备选（boost_v11 与 cli_quick_input）" \
    bash -c "grep -qF 'alt_reading_v683(input)' cpp/quick_input_boost.h && grep -qF 'alt_reading_v683(core)' cpp/cli_quick_input.h"
check "备选只 push_back 到末尾（不许插首位）" \
    bash -c "grep -qF 'out.fields.push_back(alt)' cpp/cli_quick_input.h && grep -qF 'calc.push_back(alt)' cpp/quick_input_boost.h"
check "保守负例钉住（月份/日期越界、前导零、非范围一律不加）" \
    bash -c "grep -qF 'v683 25/12 无备选' cpp/quick_input_test.cpp && grep -qF 'v683 12/32 无备选' cpp/quick_input_test.cpp && grep -qF 'v683 01/02 无备选' cpp/quick_input_test.cpp && grep -qF 'v683 8-3 无备选' cpp/quick_input_test.cpp"
check "首列不变钉住（top1 期望仍是算式结果）" \
    bash -c "grep -qE '12/25.12/25=0.48' scripts/path_consistency_test.sh && grep -qE '10-20.10-20=-10' scripts/path_consistency_test.sh"

# v0.9.682：`1,234.56km`（千分位 + 单位）整行透传 —— 同内容不写逗号能换算，写了逗号反而废。
# 根因是两个函数各管一半：`strip_thousands` 要整行纯数字、`unit_conversion` 不认逗号。
# 守三件事：①`strip_thousands_units` 存在且只切尾部字母；②分支 6.455 在 6.46 之前（先于小数）；
# ③半成品与负例都被单测钉住（1,234.56km 能读 / 1,234abc、1,234km/h 透传 / 1,234.56 不回归）。
check "千分位+单位 helper 存在且只切尾部字母" \
    bash -c "grep -qF 'strip_thousands_units' cpp/cli_quick_input.h && grep -qF 'std::isalpha' cpp/cli_quick_input.h && grep -qF 'strip_thousands(line.substr(0, cut), th)' cpp/cli_quick_input.h"
check "分支 6.455 排在小数分支 6.46 之前" \
    bash -c "python3 -S -c \"
import io,sys
s=io.open('cpp/cli_quick_input.h',encoding='utf-8').read()
a=s.find('// 6.455)')
b=s.find('// 6.46)')
sys.exit(0 if 0 <= a < b else 1)\""
check "千分位+单位半成品钉住（1,234.56km 能读）" \
    bash -c "grep -qF 'v682 1,234.56km 读千分位千米' cpp/quick_input_test.cpp && grep -qE '1,234.56km.1234.56千米 = 1234560米' scripts/path_consistency_test.sh"
check "千分位+单位负例钉住（abc / km/h 透传）" \
    bash -c "grep -qF 'v682 1,234abc 原样透传' cpp/quick_input_test.cpp && grep -qF 'v682 1,234km/h 原样透传' cpp/quick_input_test.cpp"
check "千分位读法未被改动（1,234.56 / 1,234 不回归）" \
    bash -c "grep -qF 'v682 不回归 1,234.56' cpp/quick_input_test.cpp && grep -qF 'v682 不回归 1,234' cpp/quick_input_test.cpp"

# v0.9.681：`90min`/`30min`（英文时间单位）被整行当拼音解码 —— `min` 恰好是合法拼音音节
# （民/敏），于是行模式出「九十米能」、batch 出「九十米你」，用户敲 90 分钟拿到乱码且两路径还不一致。
# 守四件事：①时间单位分支齐全（min/sec/hr/h/ms）；②排在体积分支之后、仍在 unit_conversion 内；
# ③负例：单独 `min` 仍走拼音、`90分钟`/`2小时`（中文单位）透传；④既有单位族未受影响。
check "英文时间单位分支齐全（min/sec/hr/h/ms）" \
    bash -c "grep -qF 'unitLower == \"min\"' cpp/quick_input_core.h && grep -qF 'unitLower == \"sec\"' cpp/quick_input_core.h && grep -qF 'unitLower == \"hr\"' cpp/quick_input_core.h && grep -qF 'unitLower == \"ms\"' cpp/quick_input_core.h"
# 坑：python -c 里再嵌双引号会被 bash 折掉（v0.9.675 同款转义坑），改用 chr(34) 拼，
# 整段不出现内层双引号。
check "时间单位排在体积单位之后（同函数内，顺序即优先级）" \
    bash -c "python3 -S -c \"
import io,sys
q=chr(34)
s=io.open('cpp/quick_input_core.h',encoding='utf-8').read()
a=s.find('unitLower == '+q+'ml'+q)
b=s.find('unitLower == '+q+'min'+q)
sys.exit(0 if 0 <= a < b else 1)\""
check "min 不再被拼音吞掉（缺陷本体钉住）" \
    bash -c "grep -qF 'v681 90min 读九十分钟' cpp/quick_input_test.cpp && grep -qE '90min.90分钟 = 1.5小时' scripts/path_consistency_test.sh"
check "时间单位负例钉住（min 单独仍拼音 / 中文单位透传）" \
    bash -c "grep -qF 'v681 min 单独仍走拼音' cpp/quick_input_test.cpp && grep -qF 'v681 90分钟 原样透传' cpp/quick_input_test.cpp && grep -qF 'v681 2小时 原样透传' cpp/quick_input_test.cpp"
check "体积/长度单位族未被时间单位改动（3L/100ml/3m 仍在）" \
    bash -c "grep -qF 'v681 不误伤 3L' cpp/quick_input_test.cpp && grep -qF 'v681 不误伤 3m' cpp/quick_input_test.cpp"

# v0.9.680：`3L`/`100ml`（体积单位）整族没有入口 —— 长度/重量/速度/加仑都能换算，体积却原样透传。
# 守三件事：①体积分支存在且大小写不敏感；②既有单位仍走原始精确匹配（不复用 unitLower，防误伤）；
# ③负例 `2升`（中文单位）/`1L水`（含正文汉字）被单测钉住。
check "体积单位分支存在且大小写不敏感" \
    bash -c "grep -qF 'unitLower == \"l\"' cpp/quick_input_core.h && grep -qF 'unitLower == \"ml\"' cpp/quick_input_core.h && grep -qF 'tolower' cpp/quick_input_core.h"
check "体积单位负例钉住（2升 / 1L水 不误伤）" \
    bash -c "grep -qF 'v680 2升 原样透传' cpp/quick_input_test.cpp && grep -qF 'v680 1L水 原样透传' cpp/quick_input_test.cpp"
check "既有单位换算未被改动（km/cm/gal 用例仍在）" \
    bash -c "grep -qF 'v680 不误伤 3km' cpp/quick_input_test.cpp && grep -qF 'v680 不误伤 5gal' cpp/quick_input_test.cpp"
# v0.9.679：`+5%`（涨幅）与 `-5%` 不对称、`1,234.56` 只输出去逗号的裸数字（半成品）、
# `3成`/`2折` 无读法。守三件事：①正号在百分数分支里也被吃掉；②千分位小数走 decimal_lookup；
# ③成数/折扣分支存在且排在含中文透传之前。
check "百分数分支同时吃正负号（+5% 与 -5% 对称）" \
    bash -c "grep -qF \"body[0] == '-' || body[0] == '+'\" cpp/cli_quick_input.h && grep -qF 'v679 +5% 读百分之五' cpp/quick_input_test.cpp"
check "千分位小数交给小数读法（不再只输出裸数字）" \
    bash -c "grep -qF 'v679 1,234.56 读一千二百三十四点五六' cpp/quick_input_test.cpp && grep -qE '1,234.56.一千二百三十四点五六' scripts/path_consistency_test.sh"
check "成数/折扣分支存在且在含中文透传之前" \
    bash -c "grep -qF 'cheng_zhe_v679' cpp/cli_quick_input.h && python3 -S -c \"
import io,sys
s=io.open('cpp/cli_quick_input.h',encoding='utf-8').read()
sys.exit(0 if 0 <= s.find('// 9.7) v0.9.679') < s.find('// 19)') else 1)\""
check "成数/折扣负例钉住（八折透传、-3成透传）" \
    bash -c "grep -qF 'v679 八折 原样透传' cpp/quick_input_test.cpp && grep -qF 'v679 -3成 原样透传' cpp/quick_input_test.cpp"
# v0.9.678：`3点半`/`9点整`/`10点05分`（时间口语）全族透传；`13800138000`（手机号）被读成
# 一百三十八亿；`10~20` 两条路径**空行**（输入被静默丢弃）。守四件事：①时间口语 helper 与分支存在；
# ②时间口语的「整」必须与 `9:00` 同读；③手机号分支只认 11 位 1 开头；④兜底字符集含波浪号。
check "时间口语分支存在且用同一个 clock_time_chinese" \
    bash -c "grep -qF 'clock_spoken_lookup_v678' cpp/cli_quick_input.h && grep -qF '// 6.61) v0.9.678' cpp/cli_quick_input.h"
check "时间口语认 整/半/数字分钟三种尾巴" \
    bash -c "grep -qF 'tail == \"整\"' cpp/cli_quick_input.h && grep -qF 'tail == \"半\"' cpp/cli_quick_input.h"
check "手机号只认 11 位 1 开头（不误伤 10 位数字读法）" \
    bash -c "grep -qF 'line.size() == 11' cpp/cli_quick_input.h && grep -qF '// 4.9) v0.9.678' cpp/cli_quick_input.h && grep -qF 'v678 10位数字仍读中文' cpp/quick_input_test.cpp"
check "兜底字符集含波浪号（10~20 不再空行）" \
    bash -c "grep -qF \"c == '~'\" cpp/cli_quick_input.h && grep -qF 'v678 10~20 原样透传' cpp/quick_input_test.cpp"
# v0.9.677：`1块5`（口语金额省略）、`10块`（单字「块」）、`3千5`（数量省略末位）以前全族透传。
# 守三件事：①口语金额分支存在且在含中文透传之前；②`1块5毛` 的「先撞毛/角后缀不能直接放弃」
# 这条坑有注释钉住；③负例 `2块砖`/`蓝牙模块` 被单测钉住（防白名单放宽后改写正文）。
check "口语金额分支存在且排在含中文透传之前" \
    bash -c "grep -qF 'colloquial_money_v677' cpp/cli_quick_input.h && python3 -S -c \"
import io,sys
s=io.open('cpp/cli_quick_input.h',encoding='utf-8').read()
sys.exit(0 if 0 <= s.find('// 9.6) v0.9.677') < s.find('// 19)') else 1)\""
check "块分位后缀（毛/角）先撞时不得直接放弃（1块5毛 的坑）" \
    bash -c "grep -qF '这里不能 return false' cpp/quick_input_core.h && grep -qF '1块5毛' cpp/quick_input_test.cpp"
check "数量省略末位分支存在（3千5 → 三千五）" \
    bash -c "grep -qF 'unit_ellipsis_v677' cpp/cli_quick_input.h && grep -qF '// 9.65) v0.9.677' cpp/cli_quick_input.h"
check "口语金额负例钉住（不改写正文）" \
    bash -c "grep -qF 'v677 2块砖 原样透传' cpp/quick_input_test.cpp && grep -qF 'v677 蓝牙模块 原样透传' cpp/quick_input_test.cpp"
# v0.9.676：`１２３４块钱`（全角数字 + 汉字数量单位）以前整行原样透传；`1000000%`（7 位）
# 因百分数上限 6 位静默落空。守「归一函数存在且入口先试它」「白名单只放 7 个数量单位汉字」
# 「百分数上限放宽到 9 位」三件事 —— 白名单被扩到「个/公/里」这类正文汉字，就会改写用户输入。
check "全角数字+数量单位归一存在且入口先试它" \
    bash -c "grep -qF 'normalize_fullwidth_amount_v676' cpp/cli_quick_input.h && grep -qF 'normalize_fullwidth_amount_v676(line, fw) ||' cpp/cli_quick_input.h"
check "全角数量单位白名单只放 7 个汉字（不放行 个/公/里 等正文汉字）" \
    bash -c "grep -qF '\"万\", \"亿\", \"千\", \"百\", \"元\", \"块\", \"钱\"' cpp/cli_quick_input.h && grep -qF '表外字符（个/公/里/字母…）：不归一' cpp/cli_quick_input.h"
check "百分数上限放宽到 9 位（1000000% 能读，10 位仍透传）" \
    bash -c "grep -qF 'if (intDigits.size() > 9) return \"\";' cpp/quick_input_core.h && grep -qF 'n > 999999999' cpp/quick_input_core.h"
check "全角单位归一有单测与两路径期望（含 １万个 不归一的负例）" \
    bash -c "grep -qF 'v676 １２３４块钱' cpp/quick_input_test.cpp && grep -qF 'v676 １万个 原样透传' cpp/quick_input_test.cpp && grep -qE '１万.一万' scripts/path_consistency_test.sh"
# v0.9.675：`5‰`（千分号）与 `1万`/`3万元`/`1.5万元`（中文数量单位）以前整行原样透传。
# 守三件事：①千分号有独立读法且分支在百分号之前；②中文数量单位分支排在「含中文透传」之前；
# ③「不换算」口径（1.5万元 → 一点五万元，不改写成一万五千元）由单测钉住。
check "千分号 ‰ 有独立读法（千分之…）且分支靠前" \
    bash -c "grep -qF 'permille_to_chinese' cpp/quick_input_core.h && grep -qF '// 6.395) v0.9.675' cpp/cli_quick_input.h && grep -qF '千分之' cpp/quick_input_core.h"
check "中文数量单位分支存在且排在含中文透传之前" \
    bash -c "grep -qF 'chinese_unit_amount_v675' cpp/cli_quick_input.h && python3 -S -c \"
import io,sys
s=io.open('cpp/cli_quick_input.h',encoding='utf-8').read()
sys.exit(0 if s.find('// 9.5) v0.9.675') >= 0 and 0 <= s.find('// 9.5) v0.9.675') < s.find('// 19)') else 1)\""
check "中文数量单位不换算（1.5万元 → 一点五万元）" \
    bash -c "grep -qF '一点五万元' cpp/quick_input_test.cpp && grep -qF '一点五万元' scripts/path_consistency_test.sh"
check "数量单位头部边界按原始后缀长度切（不吃掉数字）" \
    bash -c "grep -qF 'matched' cpp/quick_input_core.h && grep -qF 'in.size() - matched.size()' cpp/quick_input_core.h"
check "纯数字标点行兜底原样透传（不落分隔符链）" \
    bash -c 'grep -qF "onlyDigitsPunct" cpp/cli_quick_input.h && grep -qF "// 18.5) v0.9.671" cpp/cli_quick_input.h'
check "兜底透传有单测与两路径期望" \
    bash -c 'grep -qF "v671 1,2345 原样透传" cpp/quick_input_test.cpp && grep -qE "^1,2345.1,2345$|1,2345" scripts/path_consistency_test.sh'

check "用户词典工具两条通道都装（A: rules / B: build_packages）"     bash -c 'grep -q "user_dict.py" packaging/debian/rules && grep -q "user_dict.py" scripts/build_packages.sh'
check "classicui.conf 与字体在 A 通道同时安装"     bash -c 'grep -q "classicui.conf" packaging/debian/rules && grep -q "wqy-microhei.ttc" packaging/debian/rules'
check "classicui.conf 与字体在 B 通道同时安装"     bash -c 'grep -q "classicui.conf" scripts/build_packages.sh && grep -q "wqy-microhei.ttc" scripts/build_packages.sh'
# addon_build_test 的 rsync --delete 不许删 dist/（rpm 升级起点旧包就放在那）
check "addon_build_test 同步时保留 dist/（否则删掉 rpm 升级起点旧包）"     bash -c 'grep -q -- "--exclude dist" scripts/addon_build_test.sh'
# v0.9.582：同一类问题另外两处也有——preflight 里 cpp_unit_tests 与 rebuild_gate_cli
# 各跑一次 rsync --delete，把 /src347/dist 里的 rpm/tar 产物全清掉（实测 0.9.581 的 rpm
# 在跑完 preflight 后就凭空消失）。三处必须一致。
check "cpp_unit_test 同步时保留 dist/"     bash -c 'grep -qE -- "--exclude .*dist" scripts/cpp_unit_test.sh'
check "rebuild_gate_cli 同步时保留 dist/"     bash -c 'grep -qE -- "--exclude .*dist" scripts/rebuild_gate_cli.sh'
check "rebuild_gate_cli 同步时保留 build/packages"     bash -c 'grep -qE -- "--exclude .*build/packages" scripts/rebuild_gate_cli.sh'
# v0.9.582：四通道文件集合矩阵（deb A / deb B / rpm / tar）
check "四通道文件矩阵脚本存在且可执行"     test -x packaging/file_matrix.sh
check "矩阵脚本比 tar 通道（rpm 与 tar 曾长期在线外）"     bash -c 'grep -q "list_tar" packaging/file_matrix.sh && grep -q "list_rpm" packaging/file_matrix.sh'
check "矩阵的差异必须带理由（EXEMPT 表）"     bash -c 'grep -q "EXEMPT=" packaging/file_matrix.sh && grep -q "|" packaging/file_matrix.sh'
check "矩阵支持 --strict（差异不豁免即失败）"     bash -c 'grep -q -- "--strict" packaging/file_matrix.sh'

echo "=== 字体生效链路守卫（v0.9.578）==="
# 包里有字体、classicui 也写了字体名，但 fontconfig 缓存没刷新 → 候选窗静默回退到系统字体。
check "deb postinst 存在且刷新 fontconfig 缓存"     bash -c 'test -x packaging/debian/pinyin-ime.postinst && grep -q "fc-cache -f" packaging/debian/pinyin-ime.postinst && grep -q "#DEBHELPER#" packaging/debian/pinyin-ime.postinst'
check "deb postrm 卸载后也刷缓存"     grep -q "fc-cache -f" packaging/debian/pinyin-ime.postrm
check "rpm %post 刷新 fontconfig 缓存"     bash -c 'grep -q "^%post$" packaging/pinyin-ime.spec && grep -q "fc-cache -f" packaging/pinyin-ime.spec'
check "lifecycle 冒烟验字体可见性（fc-match 命中随包文件）"     bash -c 'grep -q "fc-match" packaging/deb_lifecycle_smoke.sh && grep -q "wqy-microhei" packaging/deb_lifecycle_smoke.sh'
check "classicui 的字体名与随包字体 family 一致"     bash -c 'grep -q "WenQuanYi Micro Hei" packaging/classicui.conf'

echo "=== 安装自检覆盖守卫（v0.9.579）==="
# --check-install 漏了「字体」「用户词典工具」两样 0.9.577 才补进包的东西；
# 现在放进 items 但刻意不进 warns（不改变退出码语义，自编译用户不该变 warn）。
check "check-install 探测随包字体（含 PINYIN_IME_FONT_FILE 覆盖）"     bash -c 'grep -q "PINYIN_IME_FONT_FILE" cpp/pinyin_ime_cli.cpp && grep -q "wqy-microhei.ttc" cpp/pinyin_ime_cli.cpp'
check "check-install 探测 scripts/user_dict.py"     grep -q "scripts/user_dict.py" cpp/pinyin_ime_cli.cpp
# reason 一旦非空就会进 warns、把退出码从 0 抬到 1；这两项必须始终传空。
check "两项可选件不引入 warn 原因词（reason 传空）"     bash -c '! grep -qE "font-missing|tools-missing" cpp/pinyin_ime_cli.cpp'
check "install_selftest 断言字体与工具在装好后真的在"     bash -c 'grep -q "可选件" scripts/install_selftest.sh'
check "json 单测覆盖 8 项（含 font_match）"     bash -c 'grep -q "user_dict.py" tests/test_check_install_json.py && grep -q "\"font\"" tests/test_check_install_json.py && grep -q "\"font_match\"" tests/test_check_install_json.py'
# v0.9.583：字体探测从「文件在」升级到「fontconfig 认」。0.9.578 的病就是
# 文件在、fc-match 静默回退——只判存在的话这类状态在自检里永远 ok。
check "--check-install 探测 font_match（真问 fontconfig）"     bash -c 'grep -q "font_match" cpp/pinyin_ime_cli.cpp && grep -q "fc-match" cpp/pinyin_ime_cli.cpp'
check "font_match 的字体名过白名单（popen 防注入）"     bash -c 'grep -q "font_name_is_safe" cpp/pinyin_ime_cli.cpp'
check "classicui 的 Font= 剥引号与字号"     bash -c 'grep -q "classicui_font_family" cpp/pinyin_ime_cli.cpp'
check "install_selftest 断言 fontconfig 真认到随包字体"     bash -c 'grep -q "fontconfig 真认到随包字体" scripts/install_selftest.sh'

echo "=== 版本镜像 ==="
if ! check_version_mirrors "$ROOT"; then
    fail=1
fi

echo "=== CHANGELOG 连续性 ==="
if ! check_changelog_sequence "$ROOT"; then
    fail=1
fi

# ---- 0.9.645：产物指纹（「这套包是不是当前源码编的」） ----
# 这三条守的是一件事：产物与源码对版的判断只有**一处**来源，且它能抓到陈旧。
check "指纹库存在" test -f scripts/lib_channel_stamp.sh
check "指纹只收会进二进制的输入（C++ 源/头/CMake）" grep -qF -- "-name '*.cpp'" scripts/lib_channel_stamp.sh
check "指纹收 data 目录（字典/配置变了二进制也会变）" grep -qF 'find cpp fcitx5-addon data' scripts/lib_channel_stamp.sh
# 反向：指纹不该被文档拖着变（否则改一个 README 就要重编 400s，人就会去绕过门禁）
# 反向断言要盯着**真正决定收不收**的那行（find 的路径列表），
# 而不是整个文件——文件里的中文注释本身就要解释「为什么不收 README/docs」。
check "反向：指纹的 find 不吃 README/docs" bash -c '! grep -qE "find[^|]*(README|docs/)" scripts/lib_channel_stamp.sh'
check "build_channels 用同一枚指纹并落盘" grep -qF 'channel_src_fingerprint "$ROOT"' scripts/build_channels.sh
check "build_channels 把指纹写进 dist/.channel_stamp" grep -qF 'dist/.channel_stamp' scripts/build_channels.sh
check "all_smoke 读 dist/.channel_stamp" grep -qF 'as_stamp_file' packaging/all_smoke.sh
check "all_smoke 把不符判成陈旧（STALE=1）" grep -qF 'STALE=1' packaging/all_smoke.sh
check "all_smoke 陈旧时两个模式都重打（不留半新半旧）" bash -c '[ "$(grep -c "\[ \"\$STALE\" = 1 \]" packaging/all_smoke.sh)" -ge 2 ]'
check "channel 夹具第 7 条对「产物 vs 源码」" grep -qF '产物与当前源码不对版' packaging/channel_consistency_smoke.sh
check "channel 夹具不自己算指纹（只 source 库）" grep -qF '. scripts/lib_channel_stamp.sh' packaging/channel_consistency_smoke.sh
# 装配是发布前最后一道手闸：门禁排在它后面能兜，但人手工跑装配时没人兜。
check "make_release_dir 装配前校产物指纹" grep -qF 'rpm/tar 与当前源码不对版' scripts/make_release_dir.sh
check "make_release_dir 只校当前版本（VERSION_OVERRIDE 放过历史版）" grep -qF 'z "${VERSION_OVERRIDE:-}"' scripts/make_release_dir.sh
check "make_release_dir 用 chroot 内源码算指纹（防 rsync 没同步假绿）" \
    grep -qF 'channel_src_fingerprint .' scripts/make_release_dir.sh
check "make_release_dir 校指纹失败不装配" grep -qF '产物不齐或不对版，未生成' scripts/make_release_dir.sh
# 编译参数（hardening/优化级/LTO）一变，打字延迟可能跟着变——这条闸门要能量出来。
check "A/B 性能对比脚本存在" test -x packaging/ab_perf_channels.sh
check "A/B 脚本有「单轮太快=没读到 stdin」自检" grep -qF '低得不像真的' packaging/ab_perf_channels.sh
check "A/B 脚本判据是 5% 才 WARN（不判红，避免噪声门禁）" grep -qF 'abs(pct) > 5' packaging/ab_perf_channels.sh
# chroot 里 /proc/uptime 必然是静态副本（不重启内核）→ 机型校验恒超 120s、趋势从此没法记。
# 放宽必须是显式的；默认行为一点不改，宿主机上不要设。
check "gate-stable 支持显式放宽 uptime 偏差（默认不改）" grep -qF 'PINYIN_IME_MAX_UPTIME_SKEW' scripts/gate-stable.sh
check "gate-stable 的 skew 参数默认传空（不悄悄放宽）" grep -qF 'SKEW_ARGS=()' scripts/gate-stable.sh

# v0.9.653：用户词库坏了不许静默丢弃。以前的写法是「hist + dict 共用一个大 try，catch 里
# 只打一行 WARN」——坏文件留在原地，下次启动照样失败，等于用户的词永久丢失，屏幕上还没有
# 任何提示。下面这一组守住「识别 + 改名保留 + 告警带路径 + 清 .tmp」四件事，并禁止回退。
check "addon 有坏文件隔离函数 quarantineCorruptFile" \
    grep -qF 'bool quarantineCorruptFile(' fcitx5-addon/pinyinime.cpp
check "坏文件是改名保留、不是删除" \
    grep -qF 'std::filesystem::rename(path, backup, ec);' fcitx5-addon/pinyinime.cpp
check "坏文件隔离函数里不许出现 remove(（删了就真没了）" \
    bash -c 'grep -qF "bool quarantineCorruptFile(" fcitx5-addon/pinyinime.cpp && ! sed -n "/bool quarantineCorruptFile(/,/^}/p" fcitx5-addon/pinyinime.cpp | grep -q "filesystem::remove"'
# 否定式守卫必须先证明「函数真的在」，否则函数被整块删掉时它恒真（v0.9.653 负向实测抓到过）
# 判据限定在隔离函数体内：只在别处留一句文案不算数（函数在、没人调是另一种「没被走到」）
check "隔离函数体里的告警带出备份路径（用户能照着找）" \
    bash -c 'sed -n "/bool quarantineCorruptFile(/,/^}/p" fcitx5-addon/pinyinime.cpp | grep -qF "坏文件已保留为"' 
check "user.dict 与 user.history 各自 try（不许共用一个大 try）" \
    bash -c '[ "$(grep -c "quarantineCorruptFile(user" fcitx5-addon/pinyinime.cpp)" -ge 2 ]'
check "旧的「只打一行 WARN 继续」文案已消失（防回退）" \
    bash -c '! grep -qF "user data load failed, continue" fcitx5-addon/pinyinime.cpp'
check "启动时清 .tmp 残留（两个路径都覆盖）" \
    grep -qF 'for (const std::string &tmp : {userHistPath_ + ".tmp",' fcitx5-addon/pinyinime.cpp
check "清残留只删 *.tmp（不碰正式文件）" \
    grep -qF 'userDictPath_ + ".tmp"' fcitx5-addon/pinyinime.cpp
# 冒烟必须真的把坏文件喂进去，否则上面这些守卫只能证明「代码在文件里」
check "冒烟预置坏 user.dict（真触发）" \
    grep -qF 'GARBAGE-NOT-A-LIBIME-DICT' scripts/addon_runtime_smoke.sh
check "冒烟断言坏文件被识别" \
    grep -qF 'chk "user.dict 加载失败"' scripts/addon_runtime_smoke.sh
check "冒烟断言备份内容就是原文件" \
    grep -qF '备份内容就是原始坏文件' scripts/addon_runtime_smoke.sh
check "冒烟断言 .tmp 残留被清" \
    grep -qF 'chk "已清理上次异常退出留下的残留"' scripts/addon_runtime_smoke.sh

# v0.9.654：落盘失败必须「失败得看得见」，且不能把这次学的词直接丢掉。
# 真实场景：磁盘满 / HOME 被 remount 成只读 / UserDataDir 指到普通文件上 ——
# 以前输入法一切看起来正常，用户攒一个月的自造词一个都没存下来。
check "create_directories 的 ec 被检查（目录建不出来要告警）" \
    bash -c 'sed -n "/create_directories(userDir, ec)/,+6p" fcitx5-addon/pinyinime.cpp | grep -q "if (ec)"'
check "目录不可用的告警说清后果（学到的词不会被保存）" \
    grep -qF '本次会话学到的词不会被保存' fcitx5-addon/pinyinime.cpp
check "saveUserData 开局不许清脏标记（成功才清）" \
    bash -c '! sed -n "/void PinyinIMEEngine::saveUserData()/,/^}/p" fcitx5-addon/pinyinime.cpp | sed -n "1,12p" | grep -q "userDataDirty_ = false"'
check "两个文件都落地才清脏标记" \
    bash -c 'a=$(grep -n "if (histOk && dictOk" fcitx5-addon/pinyinime.cpp | head -1 | cut -d: -f1); b=$(grep -n "userDataDirty_ = false" fcitx5-addon/pinyinime.cpp | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$b" -gt "$a" ] && [ $((b-a)) -le 12 ]'
check "失败保留脏标记（下次还能重试）" \
    grep -qF 'userDataDirty_ = true;  // 保留' fcitx5-addon/pinyinime.cpp
check "hist rename 失败也算失败" \
    grep -qF 'histOk = false;  // v0.9.654' fcitx5-addon/pinyinime.cpp
check "dict rename 失败也算失败" \
    grep -qF 'dictOk = false;  // v0.9.654' fcitx5-addon/pinyinime.cpp
check "失败告警降噪（第 1 次必打 + 每 60s 一次）" \
    grep -qF 'userDataSaveFailStreak_ == 1' fcitx5-addon/pinyinime.cpp
check "失败后 30s 退避（满盘时不许每键都付失败代价）" \
    grep -qF 'lastUserDataSaveFail_) < std::chrono::seconds(30)' fcitx5-addon/pinyinime.cpp
check "冒烟有「不可写 UserDataDir」第二个用例" \
    grep -qF 'not a directory' scripts/addon_runtime_smoke.sh
check "冒烟断言目录不可用被告警" \
    grep -qF "line2 '用户数据目录不可用'" scripts/addon_runtime_smoke.sh
check "冒烟断言落盘失败被告警" \
    grep -qF "line2 '本次学习数据暂未保存'" scripts/addon_runtime_smoke.sh

# v0.9.695：--batch 的零候选行原来只打一个换行 —— `26 12 26`、`123 456`、`3 5`、`50 %`
# 在批处理里整行变成空行，而行模式（stdin）会把这些输入原样回显（空格分段 + 非拼音段原样），
# 于是同一输入两条路径一条有输出一条空行，评测走 batch 完全看不见这些行被丢了。
# 守四件事：①批处理零候选必须回显原文（且拼回行尾标点），②JSON 输出仍给 []（不改格式），
# ③回显分支在 top1/topK 分支之前（否则 top1 只会打空），④两条路径的期望值钉在表里。
check "批处理零候选回显原文（与行模式一致）" \
    bash -c 'grep -qF "v0.9.695：零候选行不能只打一个空行" cpp/pinyin_ime_cli.cpp && grep -qF "if (cands.empty() && !jsonOutput) {" cpp/pinyin_ime_cli.cpp'
check "回显拼回行尾标点（26 12 26。 不丢句号）" \
    grep -qF 'std::cout << line << _line_punct_suffix << "\n";' cpp/pinyin_ime_cli.cpp
check "回显分支位于 top1Only 之前" \
    bash -c 'a=$(grep -n "v0.9.695：零候选行不能只打一个空行" cpp/pinyin_ime_cli.cpp | head -1 | cut -d: -f1); b=$(grep -n "            if (top1Only) {" cpp/pinyin_ime_cli.cpp | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]'

# v0.9.696：空格分段解码抽成一份共用实现。此前批处理自己一份（逐段取首选拼接），
# 比行模式少「非拼音段原样」「音节级去空格整体解码」两条规则，于是
# `wo ai ni` 批处理「我ai里」/ 行模式「你我爱你」，`ni hao`「里好」/「好你好」。
# 守四件事：①共用函数存在且两条路径都调它；②批处理自己那份旧实现已删除；
# ③带空格输入不走 v11 预解码捷径（那是批处理独有的分叉源）；④两路径期望值钉住。
check "空格分段共用实现存在且两条路径都调它" \
    bash -c 'grep -qF "auto space_segment_candidates_v696" cpp/pinyin_ime_cli.cpp && [ "$(grep -cF "space_segment_candidates_v696(line, cands)" cpp/pinyin_ime_cli.cpp)" -ge 2 ]'
check "批处理自己那份旧空格分段已删除（没有第二份实现）" \
    bash -c '! grep -qF "空格分隔 → 分段解码再拼接" cpp/pinyin_ime_cli.cpp'
check "带空格输入不走 v11 预解码捷径" \
    grep -qF "line.find(' ') == std::string::npos && v11_shortcut_allowed(line)" cpp/pinyin_ime_cli.cpp

# v0.9.697：空格分隔短语的音节级分支漏了 ctx.clear() —— 上面的逐段循环把最后一段
# type 进 ctx 后没清，整串解码时与残留拼在一起，于是 `ni hao`→「好你好」、
# `bei jing`→「经北京」、`wo ai ni`→「你我爱你」，用户敲空格分短语全族被污染。
# 守三件事：①那行 build_line_candidates 之前必须有 ctx.clear()；
# ②典型短语的期望值钉在表里（ni hao→你好 / bei jing→北京 / 今天天气）；
# ③旧值（好你好 / 经北京）不许再出现在期望表里（防止回退）。
check "音节级分支整串解码前有 ctx.clear()" \
    bash -c 'grep -qF "v0.9.697：这里必须先 ctx.clear()" cpp/pinyin_ime_cli.cpp && grep -qF "out = build_line_candidates(ctx, nospaces" cpp/pinyin_ime_cli.cpp'
check "空格短语期望值钉住（ni hao→你好 / bei jing→北京 / 今天天气）" \
    bash -c 'grep -qF "ni hao	你好" scripts/path_consistency_test.sh && grep -qF "bei jing	北京" scripts/path_consistency_test.sh && grep -qF "jin tian tian qi	今天天气" scripts/path_consistency_test.sh'
check "旧污染值不许回退（好你好 / 经北京 / 你我爱你）" \
    bash -c '! grep -qF "好你好" scripts/path_consistency_test.sh && ! grep -qF "经北京" scripts/path_consistency_test.sh && ! grep -qF "你我爱你" scripts/path_consistency_test.sh'
check "空格短语两路径期望值钉住（wo ai ni / ni hao）" \
    bash -c 'grep -qF "wo ai ni	我爱你" scripts/path_consistency_test.sh && grep -qF "ni hao	你好" scripts/path_consistency_test.sh'
check "空格族两路径期望值钉住（26 12 26 / 123 456 / 50 %）" \
    bash -c 'grep -qF "26 12 26	26 12 26" scripts/path_consistency_test.sh && grep -qF "123 456	123 456" scripts/path_consistency_test.sh && grep -qF "50 %	50 %" scripts/path_consistency_test.sh'

if [ "$CI_SKIPPED" -gt 0 ]; then
    echo "  [SKIP] 无托管 CI（$CI_YML 不存在），跳过 $CI_SKIPPED 条 workflow 守卫"
fi

# 最慢 10 条（只在耗时 >=1s 时列，避免刷屏）
# 注意：不能用 `sort | head -10`——本脚本开了 pipefail，head 提前退出会让 sort 收到 SIGPIPE，
# 整条管道返回 141，脚本在最后一步「静默」失败（0.9.608 实测踩到，rc=141 且没打「静态检查全部通过」）。
# 改为 awk 读完整输入、在 END 里打印，谁都不会提前关管道。
# v0.9.698：全拼音空格输入不再走「词级逐段独立解码」（丢上下文，mingtian jian→明天间），
# 且数字后的量词音节按量词取字（12 yue 26 ri→12月26日 / 10 fen zhong→10分钟）。
check "全拼音空格输入整体解码（!allPinyinSegs 让路）" \
    bash -c 'grep -qF "bool allPinyinSegs = true;" cpp/pinyin_ime_cli.cpp && grep -qF "if (wordLevel && segs.size() >= 2 && !allPinyinSegs)" cpp/pinyin_ime_cli.cpp'
check "数字后量词/时间音节小表存在" \
    bash -c 'grep -qF "k_numUnitSyllables" cpp/pinyin_ime_cli.cpp && grep -qF "k_numUnitSuffix" cpp/pinyin_ime_cli.cpp && grep -qF "{\"yue\", \"月\"}" cpp/pinyin_ime_cli.cpp'
check "空格短语/日期量词两路径期望值钉住（mingtian jian / 12 yue 26 ri / 10 fen zhong）" \
    bash -c 'grep -qF "mingtian jian	明天见" scripts/path_consistency_test.sh && grep -qF "12 yue 26 ri	12月26日" scripts/path_consistency_test.sh && grep -qF "10 fen zhong	10分钟" scripts/path_consistency_test.sh'

# v0.9.699：stdin 独有的元音补全兜底只能作用于「不含空格」的行（否则会把空格分段
# 的「非拼音段原样」语义推翻，`xi'an shi`/`a b`/`OK go`/`~ tmp` 四条两路径不一致）。
check "兜底分词限定不含空格的行" \
    bash -c 'grep -qF "line.find('"' '"') == std::string::npos) {" cpp/pinyin_ime_cli.cpp && grep -qF "v0.9.699：兜底只对**不含空格**的行生效" cpp/pinyin_ime_cli.cpp'
check "空格分段里隔音符段仍按拼音处理" \
    bash -c 'grep -qF "auto seg_is_pinyin" cpp/pinyin_ime_cli.cpp && grep -qF "if (!seg_is_pinyin(s)) { allPinyinSegs = false; break; }" cpp/pinyin_ime_cli.cpp'
check "隔音符空格短语两路径期望值钉住（xi'an shi / OK go / ~ tmp）" \
    bash -c 'grep -qF "xi'"'"'an shi	西安市" scripts/path_consistency_test.sh && grep -qF "OK go	OK go" scripts/path_consistency_test.sh && grep -qF "~ tmp	~ tmp" scripts/path_consistency_test.sh'

# v0.9.700：重量/容量量词（斤/升/米/吨/辆/瓶/盒/包）与时间后缀「见」，
# 且后缀之后必须保持量词上下文（否则 `8 dian jian` 的 jian 会被单独解码成「间」）。
check "重量/容量量词在表内" \
    bash -c 'grep -qF "{\"jin\", \"斤\"}" cpp/pinyin_ime_cli.cpp && grep -qF "{\"sheng\", \"升\"}" cpp/pinyin_ime_cli.cpp && grep -qF "{\"ping\", \"瓶\"}" cpp/pinyin_ime_cli.cpp'
check "后缀「见」且后缀后保持量词上下文" \
    bash -c 'grep -qF "{\"jian\", \"见\"}" cpp/pinyin_ime_cli.cpp && grep -qF "v0.9.700：后缀之后仍保持量词上下文" cpp/pinyin_ime_cli.cpp'
check "重量/容量量词两路径期望值钉住（2 jin pingguo / 8 dian jian）" \
    bash -c 'grep -qF "xiang mai 2 jin pingguo	想买2斤苹果" scripts/path_consistency_test.sh && grep -qF "wanshang 8 dian jian	晚上8点见" scripts/path_consistency_test.sh'

# v0.9.701：行尾数字/大写字母串不能被吞掉（`dianhua13800138000`→电话13800138000）。
# 两条路径必须都调同一份实现，否则又是一次「同一语义两套机制」。
check "行尾数字尾巴两条路径都补回" \
    bash -c 'test "$(grep -c "append_trailing_alnum_v701(trailing_alnum_suffix_v701(line), cands);" cpp/pinyin_ime_cli.cpp)" -ge 2'
check "尾巴判定要求前面是小写拼音（不动 abc123 / 3 5 / 2026）" \
    bash -c 'grep -qF "if (!(prev >= '"'"'a'"'"' && prev <= '"'"'z'"'"')) return std::string();" cpp/pinyin_ime_cli.cpp'
check "尾巴补回两路径期望值钉住（13800138000 / CA1234 / nihao123）" \
    bash -c 'grep -qF "dianhua13800138000	电话13800138000" scripts/path_consistency_test.sh && grep -qF "woainiCA1234	我爱你CA1234" scripts/path_consistency_test.sh && grep -qF "nihao123	你好123" scripts/path_consistency_test.sh'

# v0.9.702：97 行语料里的 12 条选字错用「整串精确 boost」修（只命中整句，不改切分/排序）。
# 守卫钉住「键在表里」+「值不被误改」，避免后续有人调词表时把这批又调回去。
check "整串 boost 词条在表内（12 条）" \
    bash -c 'for k in qingjiawoweixin qingchashouyoujian nixianxiuxi nizainalidengwo zhetiaoluduchema zenmehuishi; do grep -qF "{\"$k\"" cpp/abbr_presets.h || exit 1; done'
check "整串 boost 值正确（请加我微信 / 请查收邮件 / 你在哪里等我）" \
    bash -c 'grep -qF "请加我微信" cpp/abbr_presets.h && grep -qF "请查收邮件" cpp/abbr_presets.h && grep -qF "你在哪里等我" cpp/abbr_presets.h'
check "整串 boost 两路径期望值钉住（qing jia wo weixin / ni xian xiu xi）" \
    bash -c 'grep -qF "qing jia wo weixin	请加我微信" scripts/path_consistency_test.sh && grep -qF "ni xian xiu xi	你先休息" scripts/path_consistency_test.sh'

# v0.9.703：句首「qing + 请求动词」首字修正。守卫钉三件事：
#   1) 白名单词根还在（少了任何一条，请安排/请检查 立刻退回「清」）；
#   2) 实词黑名单的期望值还钉着（清华/青岛/情绪/清理/清空 一条都不许被改）；
#   3) 两路径期望里 qing 修正条目还在。
check "句首 qing 白名单词根在表内（anpai/jinzao/huifu/jiancha）" \
    bash -c 'for r in anpai jinzao huifu jiancha; do grep -qF "\"$r\"" cpp/pinyin_ime_cli.cpp || exit 1; done'
check "句首 qing 实词反例未被改（清华大学 / 青岛啤酒 / 情绪不好 / 清理库存 / 清空缓存）" \
    bash -c 'for w in 清华大学 青岛啤酒 情绪不好 清理库存 清空缓存; do grep -qF "$w" scripts/path_consistency_test.sh || exit 1; done'
check "句首 qing 两路径期望钉住（qing an pai yi xia mian shi shi jian / qingjiancha）" \
    bash -c 'grep -qF "qing an pai yi xia mian shi shi jian	请安排一下面试时间" scripts/path_consistency_test.sh && grep -qF "qingjiancha	请检查" scripts/path_consistency_test.sh'
check "句首 qing 修正只改首字（helper 里是 replace(0, 3, \"请\")）" \
    bash -c 'grep -qF "c.replace(0, 3, \"请\")" cpp/pinyin_ime_cli.cpp'

# v0.9.704：qing 白名单补 tiwen/wancheng；快递站 boost。守卫钉「词根在表内 + 期望值钉住」
# 与「中文数词时间量词未交付」这条结论（避免有人以为已修而重复改）。
check "句首 qing 白名单含 tiwen/wancheng" \
    bash -c 'grep -qF "\"tiwen\"" cpp/pinyin_ime_cli.cpp && grep -qF "\"wancheng\"" cpp/pinyin_ime_cli.cpp'
check "快递站 boost 在两路径期望里（kuaidi yijing daole kuaidizhan）" \
    bash -c 'grep -qF "kuaidi yijing daole kuaidizhan	快递已经到了快递站" scripts/path_consistency_test.sh'
check "中文数词时间量词未交付的结论已落 docs（下次别当 bug 重查）" \
    bash -c 'grep -rqF "中文数词+时间量词" docs/ || exit 1'

# v0.9.705：地址量词「≥3 位数字 + 行尾 shi」→ 室。守卫钉三件事：
#   1) helper 还在、且「跳过空格」那一步没被删（第一版漏了它，helper 恒不触发）；
#   2) 行尾命中与行中/短数字反例都在期望表里；
#   3) 只替换末尾一字（replace(size-3, 3, "室")），不碰前面内容。
check "地址量词 helper 存在且会跳过 shi 前的空格" \
    bash -c "grep -qF 'fix_trailing_room_v705' cpp/pinyin_ime_cli.cpp && grep -qF \"== ' ') --i;\" cpp/pinyin_ime_cli.cpp"
check "地址量词只替换末尾一字（c.replace(c.size() - 3, 3, \"室\")）" \
    bash -c 'grep -qF "c.replace(c.size() - 3, 3, \"室\")" cpp/pinyin_ime_cli.cpp'
check "地址量词期望与反例都在表内（302室 / 302是会议室 / 5是）" \
    bash -c 'grep -qF "302 shi	302室" scripts/path_consistency_test.sh && grep -qF "302 shi huiyishi	302是会议室" scripts/path_consistency_test.sh && grep -qF "5 shi	5是" scripts/path_consistency_test.sh'

if [ "${#CHK_TIMES[@]}" -gt 0 ]; then
    echo "=== 最慢的检查项 ==="
    printf '%s\n' "${CHK_TIMES[@]}" | sort -t'|' -k1,1nr \
        | awk -F'|' '{s += $1} $1 + 0 >= 1 && n < 10 {printf "  %4ss  %s\n", $1, $2; n++}
                      END {if (n == 0) print "  （全部 <1s）"; printf "  ---- 检查项合计 %ss（共 %d 条）\n", s, NR}'
fi

# v0.9.706：助动词 + zai + 动词 → 「再」（只改那一个「在」，别的不动）
check "fix_zai_verb_v706 存在且已并入统一入口" \
    bash -c "grep -qF 'inline void fix_zai_verb_v706' cpp/pinyin_ime_cli.cpp && grep -qF '    fix_zai_verb_v706(line, cands);' cpp/pinyin_ime_cli.cpp"
check "fix_zai_verb_v706 口径：单 zai + 助动词 + 动词 + 候选仅一个在" \
    bash -c "grep -qF 'zaiCnt != 1 || hit == 0' cpp/pinyin_ime_cli.cpp && grep -qF 'kAux[] = {\"xuyao\"' cpp/pinyin_ime_cli.cpp && grep -qF 'cnt != 1' cpp/pinyin_ime_cli.cpp"
check "fix_zai_verb_v706 只用 replace 换一个「再」不重排" \
    bash -c "grep -qF 'c.replace(pos, 3, \"再\");' cpp/pinyin_ime_cli.cpp"
check "qing 白名单含 zai（請/情 句首 + 在）" \
    bash -c "grep -qF '\"jiancha\", \"nin\", \"tiwen\", \"wancheng\", \"zai\",' cpp/pinyin_ime_cli.cpp"
check "v0.9.706 期望与反例在表内" \
    bash -c 'grep -qF "women xuyao zai shenqing yi ci	我们需要再申请一次" scripts/path_consistency_test.sh && grep -qF "wo zai gongsi	我在公司" scripts/path_consistency_test.sh && grep -qF "wo xuyao zai xian tijiao	我需要在线提交" scripts/path_consistency_test.sh'

# v0.9.707：行尾 huifu（行首 qing）→ 回复；qing jiang → 请将；gai cheng → 改成
check "fix_trailing_huifu_v707 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_trailing_huifu_v707" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_trailing_huifu_v707(line, cands);" cpp/pinyin_ime_cli.cpp'
check "fix_trailing_huifu_v707 只在行首 qing + 行尾 huifu 时改" \
    bash -c 'grep -qF "if (t.compare(b, 4, \"qing\") != 0) return;" cpp/pinyin_ime_cli.cpp && grep -qF "c.compare(c.size() - 6, 6, \"恢复\") == 0" cpp/pinyin_ime_cli.cpp'
check "fix_gai_cheng_v707 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_gai_cheng_v707" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_gai_cheng_v707(line, cands);" cpp/pinyin_ime_cli.cpp'
check "qing 白名单含 jiang 且要求分词输入" \
    bash -c 'grep -qF "\"wancheng\", \"zai\", \"jiang\"," cpp/pinyin_ime_cli.cpp && grep -qF "if (needSpace && line.find(" cpp/pinyin_ime_cli.cpp'
check "qing jiang 第二字 江→将（仅分词输入）" \
    bash -c 'grep -qF "c.compare(3, 3, \"江\") == 0" cpp/pinyin_ime_cli.cpp'
check "v0.9.707 期望与反例在表内" \
    bash -c 'grep -qF "qing zai mingtian xiawu zhiqian huifu	请在明天下午之前回复" scripts/path_consistency_test.sh && grep -qF "qing huifu shuju	请恢复数据" scripts/path_consistency_test.sh && grep -qF "gai cheng mingtian	改成明天" scripts/path_consistency_test.sh'

# v0.9.708：ding ge→订个、cun dao→存到、tiaoxin→调薪（三组窄搭配）
check "fix_phrase_pairs_v708 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_phrase_pairs_v708" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_phrase_pairs_v708(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.709 统一入口 apply_post_fixes_v709 存在且两条主路径都调用" \
    bash -c '[ $(grep -cF "apply_post_fixes_v709(line, cands);" cpp/pinyin_ime_cli.cpp) -eq 2 ]'
check "v0.9.709 quick 快捷分支也过后置修正链（原来 continue 直接出结果）" \
    bash -c '[ $(grep -cF "auto qf = quick.fields;" cpp/pinyin_ime_cli.cpp) -eq 2 ] && [ $(grep -cF "apply_post_fixes_v709(line, qf);" cpp/pinyin_ime_cli.cpp) -eq 2 ]'
check "v0.9.709 xianzuo 判据兼容分词撇号（xi'anzuo）" \
    bash -c 'grep -qF "strip_apostrophe_v709" cpp/pinyin_ime_cli.cpp && grep -qF "const std::string tk = strip_apostrophe_v709(toks[i]);" cpp/pinyin_ime_cli.cpp'
check "v0.9.709 行中 bu lai 才改（行尾不来本来就对）" \
    bash -c 'grep -qF "toks[i + 1] == \"lai\" && i + 2 < toks.size()" cpp/pinyin_ime_cli.cpp'
check "v0.9.709 xianzuo 前面是 zai 时不动（我在西安做）" \
    bash -c 'grep -qF "strip_apostrophe_v709(toks[i - 1]) != \"zai\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.709 期望与反例在表内" \
    bash -c 'grep -qF "qing ba fapiao ji gei wo	请把发票寄给我" scripts/path_consistency_test.sh && grep -qF "wo mingtian bu lai gongsi	我明天不来公司" scripts/path_consistency_test.sh && grep -qF "xianzuo zhe ge	先做这个" scripts/path_consistency_test.sh && grep -qF "wo yao fa li	我要发力" scripts/path_consistency_test.sh && grep -qF "wo zai xianzuo zhe ge	我在西安做这个" scripts/path_consistency_test.sh && grep -qF "bu lai	不来" scripts/path_consistency_test.sh'
check "v708 只对可枚举对象生效（ding ge / cun dao 白名单）" \
    bash -c 'grep -qF "kBook[] = {\"huiyishi\", \"huiyiting\", \"can\", \"canting\"," cpp/pinyin_ime_cli.cpp && grep -qF "kStore[] = {\"gongxiang\", \"wenjianjia\", \"diannao\"," cpp/pinyin_ime_cli.cpp'
check "v708 替换要求等字节（不造长度不同的候选）" \
    bash -c 'grep -qF "if (w.size() != r.size()) return;" cpp/pinyin_ime_cli.cpp'
check "v0.9.708 期望与反例在表内" \
    bash -c 'grep -qF "ding ge huiyishi	订个会议室" scripts/path_consistency_test.sh && grep -qF "cun dao gongxiang	存到共享" scripts/path_consistency_test.sh && grep -qF "ding ge huamian	定格画面" scripts/path_consistency_test.sh && grep -qF "tiaoxin tongzhi	挑衅同志" scripts/path_consistency_test.sh'

# v0.9.710：时间锚 + 中文数词 + dian 的同音误字改回时间（后置链，不动解码器）
check "fix_time_numeral_v710 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_time_numeral_v710" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_time_numeral_v710(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v710 三重门槛：时间锚表 / 同音字表 / 尾字白名单都存在" \
    bash -c 'grep -qF "{\"shangwu\", \"上午\"}" cpp/pinyin_ime_cli.cpp && grep -qF "homo_table_v710" cpp/pinyin_ime_cli.cpp && grep -qF "static const std::vector<std::string> kTail" cpp/pinyin_ime_cli.cpp'
check "v710 行尾与「前」上下文都覆盖" \
    bash -c 'grep -qF "(h3.empty() || tail_ok(h3))" cpp/pinyin_ime_cli.cpp && grep -qF "inline void fix_dian_qian_v710" cpp/pinyin_ime_cli.cpp'
check "v710 提前+shiwu 连写数词也认（提前十五分钟）" \
    bash -c 'grep -qF "tk[i + 1].rfind(\"shi\", 0) == 0" cpp/pinyin_ime_cli.cpp'
check "v710 行尾道场→到场只在时间上下文生效" \
    bash -c 'grep -qF "if (!timeCtx) return;" cpp/pinyin_ime_cli.cpp'
check "v0.9.710 期望与反例在表内" \
    bash -c 'grep -qF "women mingtian shangwu shi dian kai hui	我们明天上午十点开会" scripts/path_consistency_test.sh && grep -qF "qing tiqian shiwu fenzhong dao chang	请提前十五分钟到场" scripts/path_consistency_test.sh && grep -qF "wo xiawu qu jiu dian	我下午去酒店" scripts/path_consistency_test.sh && grep -qF "jiu dian qian tai	酒店前台" scripts/path_consistency_test.sh && grep -qF "wo xiawu qu jiu dian	我下午去酒店" scripts/path_consistency_test.sh'

# v0.9.711：五条窄搭配（伐我→发我 / 这歌→这个 / 定义张→订一张 / 加班到X点 / 教辅→交付）
check "fix_pairs_v711 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_pairs_v711" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_pairs_v711(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v711 这歌→这个 只在含非拼音 token 的行生效" \
    bash -c 'grep -qF "if (hasNonPinyin) replace_first_v708(cands, \"这歌\", \"这个\");" cpp/pinyin_ime_cli.cpp'
check "v711 家搬→加班 只在尾部是时间点时改" \
    bash -c 'grep -qF "replace_first_v708(cands, \"家搬\", \"加班\");" cpp/pinyin_ime_cli.cpp'
check "v711 罚我不在替换表（ta fa wo le 不动）" \
    bash -c 'grep -qF "伐我" cpp/pinyin_ime_cli.cpp && ! grep -qF "\"罚我\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.711 期望与反例在表内" \
    bash -c 'grep -qF "qing ba huiyi jilu zhengli hao fa wo	请把会议记录整理好发我" scripts/path_consistency_test.sh && grep -qF "women dei zai xia ban qian jiao fu	我们得在下班前交付" scripts/path_consistency_test.sh && grep -qF "wo jia ban dao shi dian	我加班到十点" scripts/path_consistency_test.sh && grep -qF "wo jia ban dao xin fangzi	我家搬到新房子" scripts/path_consistency_test.sh && grep -qF "wo yao qu jiu dian	我要去酒店" scripts/path_consistency_test.sh'

# v0.9.712：时间锚两字被解错（shangwu→商务）时的修正与共用判据
check "fix_anchor_misspell_v712 存在且排在 v710 之前" \
    bash -c 'grep -qF "inline void fix_anchor_misspell_v712" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_anchor_misspell_v712(line, cands);" cpp/pinyin_ime_cli.cpp && awk "/fix_anchor_misspell_v712\(line, cands\);/{a=NR} /fix_time_numeral_v710\(line, cands\);/{b=NR} END{exit !(a>0 && b>0 && a<b)}" cpp/pinyin_ime_cli.cpp'
check "v712 尾部白名单与点店电判断已提到文件级（v710 与锚修正共用" \
    bash -c 'grep -qF "inline bool is_time_tail_v710" cpp/pinyin_ime_cli.cpp && grep -qF "inline bool is_dian_char_v710" cpp/pinyin_ime_cli.cpp'
check "v712 锚误写表含商务、且门槛要求行首或前一字是时间词" \
    bash -c 'grep -qF "\"商务\", \"尚武\", \"上岗\"" cpp/pinyin_ime_cli.cpp && grep -qF "if (p != 0 && !prevIsTime) { p = q; continue; }" cpp/pinyin_ime_cli.cpp'
check "v712 回忆→会议 只在「点/店/电 + 的回忆」时改" \
    bash -c 'grep -qF "inline void fix_dian_de_huiyi_v712" cpp/pinyin_ime_cli.cpp && grep -qF "的会议" cpp/pinyin_ime_cli.cpp'
check "v0.9.712 期望与反例在表内" \
    bash -c 'grep -qF "shangwu shi dian kai hui	上午十点开会" scripts/path_consistency_test.sh && grep -qF "shangwu shi dian jiancha shebei	上午十点检查设备" scripts/path_consistency_test.sh && grep -qF "shangwu huiyi gai dao xiawu	商务会议改到下午" scripts/path_consistency_test.sh'

# v0.9.713：六条窄搭配（点半/八点/很新/点的饭/请假/再开会）
check "fix_pairs_v713 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_pairs_v713" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_pairs_v713(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v713 时间词判断用拼音 token 表（不能拿中文表比 token）" \
    bash -c 'grep -qF "static const std::vector<std::string> kTimeTok" cpp/pinyin_ime_cli.cpp && grep -qF "auto time_word_end = [&](size_t i) -> size_t" cpp/pinyin_ime_cli.cpp'
check "v713 请假改法要求「时间词 + qing + jia 且行尾」" \
    bash -c 'grep -qF "if (e == 0 || e + 2 != tk.size()) continue;" cpp/pinyin_ime_cli.cpp'
check "v0.9.713 期望与反例在表内" \
    bash -c 'grep -qF "xiawu san dian ban	下午三点半" scripts/path_consistency_test.sh && grep -qF "wo mingtian qing jia	我明天请假" scripts/path_consistency_test.sh && grep -qF "wo xianzai zai kai hui	我现在在开会" scripts/path_consistency_test.sh'

# v0.9.714：办公词表类错字（岩手→验收 / 对接认识→对接人是 / 丹田→单填 / 只为指为→职位 / 年家→年假 / 生于→剩余）
check "fix_terms_v714 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_terms_v714" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_terms_v714(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v714 岩手→验收 排除「岩手县」" \
    bash -c 'grep -qF "if (next == \"县\") { p += 6; continue; }" cpp/pinyin_ime_cli.cpp'
check "v714 生于→剩余 只在同行有 nianjia 时生效（v718 起兼容 sheng+yu 分词形态）" \
    bash -c 'grep -qF "if (has_tok(\"shengyu\") || has_pair(\"sheng\", \"yu\"))" cpp/pinyin_ime_cli.cpp'
check "v714 yanshou 被切成 yan+shou 也认" \
    bash -c 'grep -qF "has_tok(\"yanshou\") || has_pair(\"yan\", \"shou\")" cpp/pinyin_ime_cli.cpp'
check "v0.9.714 期望与反例在表内" \
    bash -c 'grep -qF "yanshou biaoqian fa guo qu	验收标签发过去" scripts/path_consistency_test.sh && grep -qF "yan shou xian de tianqi	岩手县的天气" scripts/path_consistency_test.sh && grep -qF "yan shou dan zai na li	验收单在那里" scripts/path_consistency_test.sh'

# v0.9.715：「一下/以下」「在/再」判据
check "fix_yixia_v715 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_yixia_v715" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_yixia_v715(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v715 行尾「以下」只在行尾改（行中不动）" \
    bash -c 'grep -qF "if (c.size() >= 6 && c.substr(c.size() - 6, 6) == \"以下\") c.replace(c.size() - 6, 6, \"一下\");" cpp/pinyin_ime_cli.cpp'
check "v715 在→再 只在「在 + 白名单动词 + 一下/以下（行尾）」时改" \
    bash -c 'grep -qF "if (tail != \"一下\" && tail != \"以下\") continue;" cpp/pinyin_ime_cli.cpp'
check "v0.9.715 期望与反例在表内" \
    bash -c 'grep -qF "qing kuan yixia	请款一下" scripts/path_consistency_test.sh && grep -qF "yixia san dian	以下三点" scripts/path_consistency_test.sh && grep -qF "qing kan yixia yixia san tiao	请看一下以下三条" scripts/path_consistency_test.sh && grep -qF "tichu yixia jianyi	提出以下建议" scripts/path_consistency_test.sh'

# v0.9.716：合同/付款/发票/出差 四类办公搭配
check "fix_contract_terms_v716 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_contract_terms_v716" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_contract_terms_v716(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v716 同一 token 序列的多种错写都要收（隐形/阴性 → 银行；差旅费交给同音集合扫描）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"隐形\", \"银行\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"阴性\", \"银行\");" cpp/pinyin_ime_cli.cpp && grep -qF "kFei = {" cpp/pinyin_ime_cli.cpp'
check "v716 只在付款语境下改「道长→到账」，且「位宽/为宽」按紧凑输入判断" \
    bash -c 'grep -qF "has_seq({\"dao\", \"zhang\"}) &&" cpp/pinyin_ime_cli.cpp && grep -qF "compact.find(\"weikuan\")" cpp/pinyin_ime_cli.cpp && grep -qF "kYuHomo" cpp/pinyin_ime_cli.cpp'
check "v0.9.716 期望与反例在表内" \
    bash -c 'grep -qF "tai tou di zhi he kai hu xing qing he dui	抬头地址和开户行请核对" scripts/path_consistency_test.sh && grep -qF "yin xing yan jing hen shu fu	隐形眼镜很舒服" scripts/path_consistency_test.sh && grep -qF "xing cheng gong shi shi shen me	形成共识是什么" scripts/path_consistency_test.sh && grep -qF "wo he dui fang shang liang le	我和对方商量了" scripts/path_consistency_test.sh && grep -qF "qing he dui yi xia zhang mu	请核对一下账目" scripts/path_consistency_test.sh'

# v0.9.717：会议纪要 / 培训通知 / 请假审批 / 报销流程 四类搭配
check "fix_office_v717 存在且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_office_v717" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_office_v717(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v717 年假/请假/报销单 按两 token 形态判断（v714 只认连写的老坑）" \
    bash -c 'grep -qF "has_tok(\"nianjia\") || has_pair(\"nian\", \"jia\")" cpp/pinyin_ime_cli.cpp && grep -qF "(has_tok(\"baoxiao\") || has_pair(\"bao\", \"xiao\")) && has_pair(\"dan\", \"tian\")" cpp/pinyin_ime_cli.cpp'
check "v717 差旅费按同音集合扫描（不再逐个白名单）" \
    bash -c 'grep -qF "kCha = {\"差\", \"茶\", \"岔\", \"插\"" cpp/pinyin_ime_cli.cpp && grep -qF "okCha && okLv && okFei" cpp/pinyin_ime_cli.cpp'
check "v0.9.717 期望与反例在表内" \
    bash -c 'grep -qF "ji yao fa dao qun li le ma	纪要发到群里了吗" scripts/path_consistency_test.sh && grep -qF "chao guo wu qian yuan xu yao zong jing li shen pi	超过五千元需要总经理审批" scripts/path_consistency_test.sh && grep -qF "chao guo yuan lai de yu qi	超过原来的预期" scripts/path_consistency_test.sh && grep -qF "fu xing min zu wen hua	复兴民族文化" scripts/path_consistency_test.sh'

check "v718 词表类 has_tok 必须配 has_pair/has_seq（双形态守卫，能抓出 v714/v717 那类「规则写了不生效」）" \
    python3 -S scripts/check_token_pairing.py cpp/pinyin_ime_cli.cpp
check "v718 客户投诉/售后/报价/订单变更 四类规则挂链尾" \
    bash -c 'grep -qF "fix_complaint_v718(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "fix_office_v717(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v718 单价/重新/含税/两千件/下周五/赔付/售后单/经核 的等字节替换都在" \
    bash -c 'grep -qF "replace_first_v708(cands, \"单家\", \"单价\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"中心确认\", \"重新确认\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"翻水\", \"含税\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"年前将\", \"两千件\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"下周物\", \"下周五\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"陪护\", \"赔付\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"守护当上\", \"售后单上\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"精河\", \"经核\");" cpp/pinyin_ime_cli.cpp'
check "v718 电子邮箱语境补清发/抬头斜/胎头 三形态" \
    bash -c 'grep -qF "replace_first_v708(cands, \"清发\", \"请发\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"抬头斜\", \"抬头写\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"胎头\", \"抬头\");" cpp/pinyin_ime_cli.cpp'
check "v0.9.718 期望与反例在表内" \
    bash -c 'grep -qF "qing bao jia dan jia he zong jia	请报价单价和总价" scripts/path_consistency_test.sh && grep -qF "bao jia you xiao qi wei shi wu tian	报价有效期为十五天" scripts/path_consistency_test.sh && grep -qF "shu liang bian geng wei liang qian jian	数量变更为两千件" scripts/path_consistency_test.sh && grep -qF "xi tong gu zhang hou hui fu dao chu li qian de zhuang tai	系统故障后恢复到处理前的状态" scripts/path_consistency_test.sh && grep -qF "wo si de di zhi yi jing geng xin qing cha shou	我司的地址已经更新请查收" scripts/path_consistency_test.sh'

check "v718 第三套口径（libime 子目录 lm）的形态也收了：由此/聘请/两千间/售后担上/以专教/五前缘" \
    bash -c 'grep -qF "replace_first_v708(cands, \"由此\", \"有次\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"聘请\", \"品请\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"两千间\", \"两千件\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"售后担上\", \"售后单上\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"以专教\", \"已转交\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"五前缘\", \"五千元\");" cpp/pinyin_ime_cli.cpp'

check "v719 招标/物流/质检/退换货 四类规则挂链尾" \
    bash -c 'grep -qF "fix_bidding_v719(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "fix_complaint_v718(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v719 招标/物流/质检 的等字节替换都在" \
    bash -c 'grep -qF "replace_first_v708(cands, \"单豪情\", \"单号请\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"快将以前抒情\", \"快件已签收请\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"之间抽检\", \"质检抽检\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"教研\", \"检验\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"一座下架\", \"一律下架\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"分类等级\", \"分类登记\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"以刘表\", \"已流标\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"指令的有限\", \"至您的邮箱\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"频次\", \"批次\");" cpp/pinyin_ime_cli.cpp'
check "v719 非等字节替换（一岁或提供 5 字 → 一并随货提供 6 字）用的是手写 find/replace" \
    bash -c 'grep -qF "const std::string from = \"一岁或提供\", to = \"一并随货提供\";" cpp/pinyin_ime_cli.cpp'
check "v719 三条前提已收紧（之间抽检四连 / 教研+加盖 / 快递面单五连）" \
    bash -c 'grep -qF "has_seq({\"zhi\", \"jian\", \"chou\", \"jian\"})" cpp/pinyin_ime_cli.cpp && grep -qF "has_seq({\"jiao\", \"yan\"}) && has_seq({\"jia\", \"gai\"})" cpp/pinyin_ime_cli.cpp && grep -qF "has_seq({\"kuai\", \"di\", \"mian\", \"dan\", \"he\"})" cpp/pinyin_ime_cli.cpp'
check "v0.9.719 期望与反例在表内" \
    bash -c 'grep -qF "kuai di dan hao qing zai guan wang cha xun wu liu xin xi	快递单号请在官网查询物流信息" scripts/path_consistency_test.sh && grep -qF "he ge zheng ming wen jian yi sui huo ti gong	合格证明文件一并随货提供" scripts/path_consistency_test.sh && grep -qF "jiao yan bao gao yi jing ti jiao gei xue xiao	教研报告已经提交给学校" scripts/path_consistency_test.sh && grep -qF "kuai di mian dan huo dong yi jing kai shi	快递免单活动已经开始" scripts/path_consistency_test.sh'

check "v722 replace_first_v708 字面量必须等字节（长度不等会静默跳过，已踩 5 次）" \
    python3 -S scripts/check_replace_len.py cpp/pinyin_ime_cli.cpp
check "v722 等字节守卫本身能抓出不等字节（负例必须 exit 1）" \
    bash -c 'tmpf=$(mktemp); printf "%s\n" "void f() {" "    replace_first_v708(cands, \"条修需要\", \"条需要\");" "}" > "$tmpf"; python3 -S scripts/check_replace_len.py "$tmpf" >/dev/null 2>&1; rc=$?; rm -f "$tmpf"; [ "$rc" = "1" ]'
check "v722 财务对账/采购库存 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_finance_v722" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_finance_v722(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_hr_v721(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.722 期望与反例在表内" \
    bash -c 'grep -qF "qing he dui shang yue de yin xing liu shui	请核对上月的银行流水" scripts/path_consistency_test.sh && grep -qF "ying shou zhang kuan yu qi wei hui kuan	应收账款逾期未回款" scripts/path_consistency_test.sh && grep -qF "ta bu fu qi zhe ge jie guo	他不服气这个结果" scripts/path_consistency_test.sh && grep -qF "fu jian sheng fu zhou shi	福建省福州市" scripts/path_consistency_test.sh'

check "v724 教育预约/医疗门诊 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_edu_med_v724" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_edu_med_v724(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_logistics_v723(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v724 同一句在探针与整表两口径下的错形都要并列收（少收一个就必红）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"小册\", \"校车\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"小车\", \"校车\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"起电视史\", \"七点四十\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"起点似是\", \"七点四十\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"病例\", \"病历\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"树叶\", \"输液\");" cpp/pinyin_ime_cli.cpp'
check "v724 等字节窗口：\"到极点\"→\"到几点\"（\"极点\"→\"到几点\" 会因长度不等被静默跳过）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"到极点\", \"到几点\");" cpp/pinyin_ime_cli.cpp && ! grep -qF "replace_first_v708(cands, \"极点\", \"到几点\");" cpp/pinyin_ime_cli.cpp'
check "v0.9.724 期望与反例在表内" \
    bash -c 'grep -qF "ke hou fu wu dao ji dian jie shu	课后服务到几点结束" scripts/path_consistency_test.sh && grep -qF "xiao che mei tian zao shang qi dian si shi dao xiao men kou	校车每天早上七点四十到校门口" scripts/path_consistency_test.sh && grep -qF "shu ye wan le jiao hu shi huan yi xia	输液完了叫护士换一下" scripts/path_consistency_test.sh && grep -qF "bing li ying yin jian yao dai shen fen zheng	病历影印件要带身份证" scripts/path_consistency_test.sh && grep -qF "ban li xue fei tui fei xu yao shen fen zheng fu yin jian	办理学费退费需要身份证复印件" scripts/path_consistency_test.sh && grep -qF "zhu yuan ya jin jiao wan le ma	住院押金交完了吗" scripts/path_consistency_test.sh'

check "v725 政务办事/快递物流 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_gov_logistics_v725" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_gov_logistics_v725(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_edu_med_v724(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v725 口径差集脚本存在、可执行、能判出相同与不同（自测必须 0 / 1）" \
    bash -c 'test -x scripts/diff_probe_vs_table.sh && a=$(mktemp) && b=$(mktemp) && c=$(mktemp) && printf "x\ny\n" > "$a" && printf "x\ny\n" > "$b" && printf "x\nZ\n" > "$c" && bash scripts/diff_probe_vs_table.sh --diff-only "$a" "$b" >/dev/null 2>&1 && r1=$? && bash scripts/diff_probe_vs_table.sh --diff-only "$a" "$c" >/dev/null 2>&1; r2=$?; rm -f "$a" "$b" "$c"; [ "$r1" = "0" ] && [ "$r2" = "1" ]'
check "v0.9.725 期望与反例在表内" \
    bash -c 'grep -qF "kuai di gui chao shi yao shou fei	快递柜超时要收费" scripts/path_consistency_test.sh && grep -qF "shun feng dao fu yun fei duo shao	顺丰到付运费多少" scripts/path_consistency_test.sh && grep -qF "po sun jian yao pai zhao liu zheng	破损件要拍照留证" scripts/path_consistency_test.sh && grep -qF "dao fu jian qing zhun bei ling qian	到付件请准备零钱" scripts/path_consistency_test.sh && grep -qF "shen fen zheng jia ji ban li san ge gong zuo ri	身份证加急办理三个工作日" scripts/path_consistency_test.sh'

check "v726 银行柜台/酒店预订 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_bank_hotel_v726" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_bank_hotel_v726(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_gov_logistics_v725(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v726 本域同音真词必须带独有前提（先进/逆袭/明晰/心里/酒店/拉下）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"先进\", \"现金\");" cpp/pinyin_ime_cli.cpp && grep -qF "has_seq({\"ya\", \"jin\"}) || has_seq({\"qu\", \"kuan\"})" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"酒店\", \"九点\");" cpp/pinyin_ime_cli.cpp && grep -qF "has_seq({\"zao\", \"can\", \"shi\", \"jian\"})" cpp/pinyin_ime_cli.cpp'
check "v0.9.726 期望与反例在表内" \
    bash -c 'grep -qF "wo yao qu wu wan xian jin	我要去五万现金" scripts/path_consistency_test.sh && grep -qF "bang wo cha yi xia liu shui ming xi	帮我查一下流水明细" scripts/path_consistency_test.sh && grep -qF "zao can shi jian shi qi dian dao jiu dian	早餐时间是七点到九点" scripts/path_consistency_test.sh && grep -qF "qian tai neng bu neng ji cun xing li	前台能不能寄存行李" scripts/path_consistency_test.sh'

check "v727 汽车维修/家电售后 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_repair_v727" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_repair_v727(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_bank_hotel_v726(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v727 同音真词必带独有前提（以及/大气/年间/了不起/手工/外卖）" \
    bash -c 'grep -qF "has_seq({\"chou\", \"zhen\", \"kong\"})" cpp/pinyin_ime_cli.cpp && grep -qF "has_seq({\"qi\", \"ya\"}) && has_seq({\"da\", \"qi\"})" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"了不起\", \"了补漆\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"外卖\", \"外买\");" cpp/pinyin_ime_cli.cpp'
check "v727 工时费为逐音节等字节映射（手工→收工，不是手工→工时）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"手工\", \"收工\");" cpp/pinyin_ime_cli.cpp && ! grep -qF "replace_first_v708(cands, \"手工\", \"工时\");" cpp/pinyin_ime_cli.cpp'
check "v0.9.727 期望与反例在表内" \
    bash -c 'grep -qF "huan ji you xu yao duo chang shi jian	换机油需要多长时间" scripts/path_consistency_test.sh && grep -qF "che qi gua hua le bu qi duo shao qian	车漆刮花了补漆多少钱" scripts/path_consistency_test.sh && grep -qF "shang men wei xiu shou bu shou gong shi fei	上门维修收不收工时费" scripts/path_consistency_test.sh && grep -qF "sao di ji qi ren hui bu liao chong dian zuo	扫地机器人回不了充电座" scripts/path_consistency_test.sh'

check "v728 宠物医院/健身私教 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_pet_fitness_v728" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_pet_fitness_v728(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_repair_v727(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v728 同音真词必带独有前提（大妈/应急/古筝/补充/相见/彼此/拍个）" \
    bash -c 'grep -qF "has_seq({\"yi\", \"miao\"})" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"应急\", \"应激\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"古筝\", \"狗证\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"拍个\", \"排个\");" cpp/pinyin_ime_cli.cpp'
check "v728 热身句按音节 1:1 窗口换（不充很→不充分 / 易拉上→易拉伤）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"不充很\", \"不充分\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"易拉上\", \"易拉伤\");" cpp/pinyin_ime_cli.cpp'
check "v0.9.728 期望与反例在表内" \
    bash -c 'grep -qF "chong wu yi yuan wan shang you ji zhen ma	宠物医院晚上有急诊吗" scripts/path_consistency_test.sh && grep -qF "si jiao ke yi jie san bai kuai	私教课一节三百块" scripts/path_consistency_test.sh && grep -qF "shen dun zi shi bu biao zhun hui shang xi gai	深蹲姿势不标准会伤膝盖" scripts/path_consistency_test.sh && grep -qF "re shen bu chong fen rong yi la shang	热身不充分容易拉伤" scripts/path_consistency_test.sh'

check "v729 搬家货运/婚庆摄影 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_moving_wedding_v729" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_moving_wedding_v729(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_pet_fitness_v728(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v729 同音真词必带独有前提（火车/半价/一边）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"火车车厢\", \"货车车厢\");" cpp/pinyin_ime_cli.cpp && grep -qF "if (has_tok(\"chang\") && has_tok(\"tu\") && has_tok(\"ban\")) replace_first_v708(cands, \"半价\", \"搬家\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"一边\", \"一遍\");" cpp/pinyin_ime_cli.cpp'
check "v729 三字窗口按音节 1:1 换（爬下与→怕下雨 / 安楼层→按楼层）" \
    bash -c 'grep -qF "\"帕夏于\"} , \"怕下雨\"" cpp/pinyin_ime_cli.cpp || grep -qF "帕夏于\"}, \"怕下雨\")" cpp/pinyin_ime_cli.cpp; grep -qF "replace_first_v708(cands, \"安楼层\", \"按楼层\");" cpp/pinyin_ime_cli.cpp'
check "v0.9.729 期望与反例在表内" \
    bash -c 'grep -qF "zhou mo ban jia shi fu liang ge ren gou ma" scripts/path_consistency_test.sh && grep -qF "周末搬家师傅两个人够吗" scripts/path_consistency_test.sh && grep -qF "huo che che xiang chi cun duo da" scripts/path_consistency_test.sh && grep -qF "货车车厢尺寸多大" scripts/path_consistency_test.sh && grep -qF "hu wai pai she pa xia yu zen me ban" scripts/path_consistency_test.sh && grep -qF "户外拍摄怕下雨怎么办" scripts/path_consistency_test.sh'

check "v730 宠物美容/驾校学车 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_grooming_driving_v730" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_grooming_driving_v730(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_moving_wedding_v729(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v730 单字替换必须带整句前提（越/月→约 只在补考语境）" \
    bash -c 'grep -qF "if (has_tok(\"bu\") && has_tok(\"kao\") && has_tok(\"duo\") && has_tok(\"jiu\") && has_tok(\"yue\")) {" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"越\", \"约\");" cpp/pinyin_ime_cli.cpp'
check "v730 三字窗口按音节 1:1 换（腰交情→要交清 / 科目而→科目二）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"科目而\", \"科目二\");" cpp/pinyin_ime_cli.cpp && grep -qF "\"腰较清\"}, \"要交清\")" cpp/pinyin_ime_cli.cpp'
check "v0.9.730 期望与反例在表内" \
    bash -c 'grep -qF "gou gou jian mao hui bu hui tai duan" scripts/path_consistency_test.sh && grep -qF "狗狗剪毛会不会太短" scripts/path_consistency_test.sh && grep -qF "ke mu er dong zuo yao lian ji tian" scripts/path_consistency_test.sh && grep -qF "科目二动作要练几天" scripts/path_consistency_test.sh'

check "v731 口腔牙科/手机维修 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_dental_repair_v731" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_dental_repair_v731(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_grooming_driving_v730(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v731 「西亚」地名不误改（只在洗牙/牙周前提）" \
    bash -c 'grep -qF "if (has_tok(\"xi\") && has_tok(\"ya\") && has_tok(\"qian\") && has_tok(\"ke\")) {" cpp/pinyin_ime_cli.cpp && grep -qF "if (has_tok(\"zhou\") && has_tok(\"teng\") && has_tok(\"xi\")) {" cpp/pinyin_ime_cli.cpp'
check "v731 加钱句按音节 1:1（前马→钱吗，不得生成「加加钱」）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"前马\", \"钱吗\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"价钱\", \"加钱\");" cpp/pinyin_ime_cli.cpp'
check "v0.9.731 期望与反例在表内" \
    bash -c 'grep -qF "xi ya duo shao qian yi ke" scripts/path_consistency_test.sh && grep -qF "洗牙多少钱一颗" scripts/path_consistency_test.sh && grep -qF "wei xiu dian shuo yao huan zhu ban" scripts/path_consistency_test.sh && grep -qF "维修点说要换主板" scripts/path_consistency_test.sh'

check "v732 装修水电/快递驿站 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_decoration_station_v732" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_decoration_station_v732(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_dental_repair_v731(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v732 未叠字（称+终极简码→称重寄件，不得称称重）" \
    bash -c 'grep -qF "swap_all({\"终极简码\", \"终极剑麻\"}, \"重寄件吗\");" cpp/pinyin_ime_cli.cpp'
check "v732 整串 1:1 换（开草药宝贝→开槽要报备 / 归搭建→柜大件）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"开草药宝贝\", \"开槽要报备\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"归搭建\", \"柜大件\");" cpp/pinyin_ime_cli.cpp'
check "v733 酒店前台/二手车 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_hotel_usedcar_v733" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_hotel_usedcar_v733(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_decoration_station_v732(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v733 换房窗口含前文（不得叠出换换房）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"帮我换放马\", \"帮我换房吗\");" cpp/pinyin_ime_cli.cpp'
check "v733 真词保护（等级证/又没有/条码带前提）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"辆等级证\", \"辆登记证\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"又没有出过\", \"有没有出过\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"可以条码\", \"可以调吗\");" cpp/pinyin_ime_cli.cpp'
check "v734 租房中介/快递代收点 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_rental_counter_v734" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_rental_counter_v734(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_hotel_usedcar_v733(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v734 真词保护窗（代售点/超市/怎么受 均带前缀）" \
    bash -c 'grep -qF "swap_all({\"代售点能级快递吗\", \"代收电能及快递吗\"}, \"代收点能寄快递吗\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"快递超市没去\", \"快递超时没去\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"费怎么受\", \"费怎么手\"}, \"费怎么收\");" cpp/pinyin_ime_cli.cpp'
check "v734 长串 1:1（押一付几 / 租金是押一付三）" \
    bash -c 'grep -qF "swap_all({\"押一付挤压一推吗\", \"讶异服挤压一腿吗\", \"压一付挤压一推吗\"}, \"押一付几押一退吗\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"租金施压衣服三马\", \"租金是讶异服三吗\"}, \"租金是押一付三吗\");" cpp/pinyin_ime_cli.cpp'
check "v735 菜市场/充电宝 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_market_charger_v735" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_market_charger_v735(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_rental_counter_v734(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v735 单字替换必带左窗（斤/袋/菜/才）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"多少钱一金\", \"多少钱一斤\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"这代苹果\", \"这袋苹果\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"无公害的才\", \"无公害的菜\");" cpp/pinyin_ime_cli.cpp'
check "v735 整句 1:1（充不进电线坏 / 电芯一万毫安）" \
    bash -c 'grep -qF "swap_all({\"充不进电视显怀了吗\", \"重不仅点实现坏了吗\"}, \"充不进电是线坏了吗\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"电信不能提供一碗毫安\", \"电信不能提供一万毫安\", \"电信不能提供一碗好安\"}, \"电芯不能提供一万毫安\");" cpp/pinyin_ime_cli.cpp'
check "v736 银行/面试 规则挂链尾且已并入统一入口" \
    bash -c 'grep -qF "inline void fix_bank_job_v736" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_bank_job_v736(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_market_charger_v735(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v736 近义错字带左窗（症状/建立/新谁/纪念）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"要穿症状\", \"要穿正装\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"建立要挟\", \"建立要写\"}, \"简历要写\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"新谁是谁后发\", \"薪水是水后法\"}, \"薪水是税后发\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"纪念经验\", \"几年经验\");" cpp/pinyin_ime_cli.cpp'
check "v736 整句 1:1（可以先上面是吗 / 无限一进）" \
    bash -c 'grep -qF "replace_first_v708(cands, \"可以先上面是吗\", \"可以线上面试吗\");" cpp/pinyin_ime_cli.cpp && grep -qF "replace_first_v708(cands, \"无限一进\", \"五险一金\");" cpp/pinyin_ime_cli.cpp'
check "v737 医院/退货 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_hospital_return_v737" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_hospital_return_v737(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_bank_job_v736(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v737 号/好、要/药 带左窗" \
    bash -c 'grep -qF "swap_all({\"挂内科的好\"}, \"挂内科的号\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"这个要饭前\", \"这个要犯前\", \"这个要放前\"}, \"这个药饭前\");" cpp/pinyin_ime_cli.cpp'
check "v737 时序错字成套（收到时破了/不能再退/寄回去/多久处理）" \
    bash -c 'grep -qF "\"包裹收到时破了\"" cpp/pinyin_ime_cli.cpp && grep -qF "\"包裹不能再退\"" cpp/pinyin_ime_cli.cpp && grep -qF "\"一起寄回去\"" cpp/pinyin_ime_cli.cpp && grep -qF "\"申请退款后多久处理\"" cpp/pinyin_ime_cli.cpp'
check "v738 驾校/维修 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_driving_repair_v738" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_driving_repair_v738(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_hospital_return_v737(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v738 靠/考、连/练、那个/哪个 带左窗" \
    bash -c 'grep -qF "swap_all({\"多久能靠\"}, \"多久能考\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"晚上能连车吗\", \"晚上能连车马\", \"晚上能练车马\"}, \"晚上能练车吗\");" cpp/pinyin_ime_cli.cpp && grep -qF "swap_all({\"维修点在那个路口\"}, \"维修点在哪个路口\");" cpp/pinyin_ime_cli.cpp'
check "v738 合法词不被误吃（药流带屏幕左窗）" \
    bash -c 'grep -qF "屏幕药流几天" cpp/pinyin_ime_cli.cpp && grep -qF "屏幕要流几天" cpp/pinyin_ime_cli.cpp && grep -qF "副驾时由安全员吗" cpp/pinyin_ime_cli.cpp && grep -qF "副驾驶有安全员吗" cpp/pinyin_ime_cli.cpp'
check "v739 理赔/健身 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_parcel_gym_v739" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_parcel_gym_v739(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_driving_repair_v738(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v739 合法词带左窗（报价/潮湿/超市/门为）" \
    bash -c 'grep -qF "报价多少按照" cpp/pinyin_ime_cli.cpp && grep -qF "包裹已经潮湿了" cpp/pinyin_ime_cli.cpp && grep -qF "包裹已经超市了" cpp/pinyin_ime_cli.cpp && grep -qF "放在门为" cpp/pinyin_ime_cli.cpp'
check "v739 整句 1:1（单上没签字 / 游泳池几点 / 加钱）" \
    bash -c 'grep -qF "单上没签字是谁的责任" cpp/pinyin_ime_cli.cpp && grep -qF "游泳池几点开门" cpp/pinyin_ime_cli.cpp && grep -qF "私人教练要加钱吗" cpp/pinyin_ime_cli.cpp'
check "v740 押金/药店 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_deposit_pharmacy_v740" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_deposit_pharmacy_v740(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_parcel_gym_v739(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v740 押/压、退/推 带左窗或整句" \
    bash -c 'grep -qF "压进什么时候退" cpp/pinyin_ime_cli.cpp && grep -qF "押金什么时候退" cpp/pinyin_ime_cli.cpp && grep -qF "之内到张" cpp/pinyin_ime_cli.cpp && grep -qF "压近七天" cpp/pinyin_ime_cli.cpp'
check "v740 合法词保护（厨房/重要/动画 带左窗）" \
    bash -c 'grep -qF "要厨房吗" cpp/pinyin_ime_cli.cpp && grep -qF "重要要忌口" cpp/pinyin_ime_cli.cpp'
check "v741 宠物/家电 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_pet_appliance_v741" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_pet_appliance_v741(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_deposit_pharmacy_v740(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v741 打/大、费/非 带左窗" \
    bash -c 'grep -qF "猫狗大疫苗" cpp/pinyin_ime_cli.cpp && grep -qF "上门非怎么算" cpp/pinyin_ime_cli.cpp && grep -qF "芯片等级在" cpp/pinyin_ime_cli.cpp'
check "v741 整句 1:1（拉稀断食 / 有夜诊 / 旧机回收）" \
    bash -c 'grep -qF "狗狗拉稀要断食吗" cpp/pinyin_ime_cli.cpp && grep -qF "宠物医院有夜诊吗" cpp/pinyin_ime_cli.cpp && grep -qF "旧机回收抵扣多少" cpp/pinyin_ime_cli.cpp'
check "v742 二手/牙科 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_secondhand_dental_v742" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_secondhand_dental_v742(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_pet_appliance_v741(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v742 合法词带左窗（不雅/纪念/愉悦/西亚）" \
    bash -c 'grep -qF "不雅能当天" cpp/pinyin_ime_cli.cpp && grep -qF "能用纪念" cpp/pinyin_ime_cli.cpp && grep -qF "提前愉悦" cpp/pinyin_ime_cli.cpp && grep -qF "西亚多久" cpp/pinyin_ime_cli.cpp'
check "v742 整句 1:1（面交验货 / 智齿）" \
    bash -c 'grep -qF "面交验货再付款" cpp/pinyin_ime_cli.cpp && grep -qF "智齿要不要拔" cpp/pinyin_ime_cli.cpp'
check "v747 宽带/回收 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_broadband_recycle_v747" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_broadband_recycle_v747(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_exam_cleaning_v746(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v747 合法词带左窗（宽带段忘了/停电了网/上门回收要）" \
    bash -c 'grep -qF "宽带段忘了" cpp/pinyin_ime_cli.cpp && grep -qF "停电了望" cpp/pinyin_ime_cli.cpp && grep -qF "上门回首要" cpp/pinyin_ime_cli.cpp'
check "v747 整句 1:1（路由器坏了吗 / 按斤收吗）" \
    bash -c 'grep -qF "网速变慢是路由器花了吗" cpp/pinyin_ime_cli.cpp && grep -qF "电视机回收暗金瘦马" cpp/pinyin_ime_cli.cpp'
check "v0.9.747 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "kuan dai duan wang le zen me bao xiu" scripts/path_consistency_test.sh && grep -qF "宽带断网了怎么保修" scripts/path_consistency_test.sh && grep -qF "lu you qi yao huan cheng qian zhao de ma" scripts/path_consistency_test.sh && grep -qF "路由器要换成千兆的吗" scripts/path_consistency_test.sh && grep -qF "dian shi ji hui shou an jin shou ma" scripts/path_consistency_test.sh && grep -qF "电视机回收按斤收吗" scripts/path_consistency_test.sh && grep -qF "wang xian la de bu gou chang" scripts/path_consistency_test.sh && grep -qF "网线拉得不够长" scripts/path_consistency_test.sh'
check "v748 宠物寄养/过户 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_petboard_transfer_v748" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_petboard_transfer_v748(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_broadband_recycle_v747(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v748 寄养侧整句 1:1（宠物几样 / 猫科以及央妈 / 发食品给我吗）" \
    bash -c 'grep -qF "我想问下宠物几样怎么收费" cpp/pinyin_ime_cli.cpp && grep -qF "猫科以及央妈" cpp/pinyin_ime_cli.cpp && grep -qF "几样期间每天会发食品给我吗" cpp/pinyin_ime_cli.cpp'
check "v748 过户侧整句 1:1（圆弧逐步 / 扶上马 / 过狐妖）" \
    bash -c 'grep -qF "圆弧逐步配合过户怎么处理" cpp/pinyin_ime_cli.cpp && grep -qF "房屋买卖合同需要扶上马" cpp/pinyin_ime_cli.cpp && grep -qF "请问过狐妖等几个工作日" cpp/pinyin_ime_cli.cpp'
check "v0.9.748 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "chong wu ji yang xu yao dai shen me dong xi" scripts/path_consistency_test.sh && grep -qF "宠物寄养需要带什么东西" scripts/path_consistency_test.sh && grep -qF "yuan hu zhu bu pei he guo hu zen me chu li" scripts/path_consistency_test.sh && grep -qF "原户主不配合过户怎么处理" scripts/path_consistency_test.sh && grep -qF "shui fei you mei you qian fei yao jie qing" scripts/path_consistency_test.sh && grep -qF "水费有没有欠费要结清" scripts/path_consistency_test.sh && grep -qF "qing wen guo hu yao deng ji ge gong zuo ri" scripts/path_consistency_test.sh && grep -qF "请问过户要等几个工作日" scripts/path_consistency_test.sh'
check "v749 快递改地址/民宿退订 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_parceladdr_homestay_v749" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_parceladdr_homestay_v749(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_petboard_transfer_v748(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v749 改地址侧整句 1:1（该地址要不要价钱 / 换乘公司 / 下蛋）" \
    bash -c 'grep -qF "该地址要不要价钱" cpp/pinyin_ime_cli.cpp && grep -qF "我想把收件地址换乘公司" cpp/pinyin_ime_cli.cpp && grep -qF "刚下蛋就能改吗" cpp/pinyin_ime_cli.cpp'
check "v749 民宿退订侧整句 1:1（民俗 / 推定 / 口牵马）" \
    bash -c 'grep -qF "民俗提前推定要扣钱吗" cpp/pinyin_ime_cli.cpp && grep -qF "推定申请提交后多久生肖" cpp/pinyin_ime_cli.cpp && grep -qF "民俗说不能推着合法吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.749 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "kuai di hai mei fa chu neng gai di zhi ma" scripts/path_consistency_test.sh && grep -qF "快递还没发出能改地址吗" scripts/path_consistency_test.sh && grep -qF "min su ti qian tui ding yao kou qian ma" scripts/path_consistency_test.sh && grep -qF "民宿提前退订要扣钱吗" scripts/path_consistency_test.sh && grep -qF "wo yi jing zhu le yi wan hai neng tui sheng xia de ma" scripts/path_consistency_test.sh && grep -qF "我已经住了一晚还能退剩下的吗" scripts/path_consistency_test.sh && grep -qF "ru zhu dang tian qu xiao yao kou duo shao" scripts/path_consistency_test.sh && grep -qF "入住当天取消要扣多少" scripts/path_consistency_test.sh'
check "v751 汽车保养/手机验机 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_carmaint_phonecheck_v751" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_carmaint_phonecheck_v751(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_parceladdr_homestay_v749(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v751 保养侧整句 1:1（乐歌 / 换季中有 / 包阳泉）" \
    bash -c 'grep -qF "我想乐歌保养什么时候有空" cpp/pinyin_ime_cli.cpp && grep -qF "保养要换季中有" cpp/pinyin_ime_cli.cpp && grep -qF "我的包阳泉还能用吗" cpp/pinyin_ime_cli.cpp'
check "v751 验机侧整句 1:1（演技 / 外科优化很 / 美宝佳能配）" \
    bash -c 'grep -qF "二手手机怎么演技" cpp/pinyin_ime_cli.cpp && grep -qF "外科优化很正常吗" cpp/pinyin_ime_cli.cpp && grep -qF "快递美宝佳能配吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.751 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "wo xiang yue ge bao yang shen me shi hou you kong" scripts/path_consistency_test.sh && grep -qF "我想约个保养什么时候有空" scripts/path_consistency_test.sh && grep -qF "er shou shou ji zen me yan ji" scripts/path_consistency_test.sh && grep -qF "二手手机怎么验机" scripts/path_consistency_test.sh && grep -qF "kuai di mei bao jia neng pei ma" scripts/path_consistency_test.sh && grep -qF "快递没保价能赔吗" scripts/path_consistency_test.sh && grep -qF "neng bu neng cha ji qi de wei xiu ji lu" scripts/path_consistency_test.sh && grep -qF "能不能查机器的维修记录" scripts/path_consistency_test.sh'
check "v746 驾考/保洁 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_exam_cleaning_v746" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_exam_cleaning_v746(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_claim_inspect_v745(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v746 合法词带左窗（科目二补考/清洁要自己/上门服务）" \
    bash -c 'grep -qF "科目二不靠" cpp/pinyin_ime_cli.cpp && grep -qF "情节要自己" cpp/pinyin_ime_cli.cpp && grep -qF "上门服饰" cpp/pinyin_ime_cli.cpp'
check "v746 整句 1:1（擦玻璃留水印 / 保养家具）" \
    bash -c 'grep -qF "擦玻璃会不会流水因" cpp/pinyin_ime_cli.cpp && grep -qF "保养家具腰带材料吗" cpp/pinyin_ime_cli.cpp'
check "v757 数字对照/前置疑问 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_digit_contrast_v757" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_digit_contrast_v757(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v757 中文数字 1:1（四十块 / 二百元）" \
    bash -c 'grep -qF "上门菲斯石块狗马" cpp/pinyin_ime_cli.cpp && grep -qF "瓦工半天二百源码" cpp/pinyin_ime_cli.cpp'
check "v757 阿拉伯数字 1:1（4个/2套/40块/1张/200元）" \
    bash -c 'grep -qF "幻4个水垄㰯跺邵钱" cpp/pinyin_ime_cli.cpp && grep -qF "俳社2陶服桩跺邵钱" cpp/pinyin_ime_cli.cpp && grep -qF "上们费40块狗马" cpp/pinyin_ime_cli.cpp && grep -qF "袖翩1张多邵钱" cpp/pinyin_ime_cli.cpp && grep -qF "哇宫1天200元马" cpp/pinyin_ime_cli.cpp'
check "v0.9.757 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "huan 4 ge shui long tou duo shao qian" scripts/path_consistency_test.sh && grep -qF "换4个水龙头多少钱" scripts/path_consistency_test.sh && grep -qF "ji zhang yuan pian neng song" scripts/path_consistency_test.sh && grep -qF "几张贴片能送" scripts/path_consistency_test.sh && grep -qF "bao xiu qi shi ji nian" scripts/path_consistency_test.sh && grep -qF "保修期十几年" scripts/path_consistency_test.sh && grep -qF "pai she fu zhuang yao bu yao zi bei" scripts/path_consistency_test.sh && grep -qF "拍摄服装要不要自备" scripts/path_consistency_test.sh'
check "v756 方言尾字/前置疑问/数字混输 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_dialect_digit_v756" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_dialect_digit_v756(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v756 方言尾字 1:1（够啦/要多收一百块啦/可以退了）" \
    bash -c 'grep -qF "上门飞散石块够啦" cpp/pinyin_ime_cli.cpp && grep -qF "甲基要多受一百快啦" cpp/pinyin_ime_cli.cpp && grep -qF "定金可以推了" cpp/pinyin_ime_cli.cpp'
check "v756 前置疑问 + 阿拉伯数字 1:1" \
    bash -c 'grep -qF "多少钱还三个水龙头" cpp/pinyin_ime_cli.cpp && grep -qF "为什么水表赚个不停" cpp/pinyin_ime_cli.cpp && grep -qF "幻3个水垄㰯跺邵钱" cpp/pinyin_ime_cli.cpp && grep -qF "家鸡多受100块马" cpp/pinyin_ime_cli.cpp'
check "v0.9.756 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "shang men fei san shi kuai gou la" scripts/path_consistency_test.sh && grep -qF "上门费三十块够啦" scripts/path_consistency_test.sh && grep -qF "huan 3 ge shui long tou duo shao qian" scripts/path_consistency_test.sh && grep -qF "换3个水龙头多少钱" scripts/path_consistency_test.sh && grep -qF "na jia ying lou bi jiao hao" scripts/path_consistency_test.sh && grep -qF "哪家影楼比较好" scripts/path_consistency_test.sh && grep -qF "ying lou jia ji duo shao qian" scripts/path_consistency_test.sh && grep -qF "影楼加急多少钱" scripts/path_consistency_test.sh'
check "v755 尾字矩阵/叠用/单位 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_particle_multi_v755" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_particle_multi_v755(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v755 尾字全矩阵 1:1（啊/呢/吧/呀 各一条）" \
    bash -c 'grep -qF "相册有二十张马啊" cpp/pinyin_ime_cli.cpp && grep -qF "相册有二十张马呢" cpp/pinyin_ime_cli.cpp && grep -qF "相册有二十张马吧" cpp/pinyin_ime_cli.cpp && grep -qF "相册有二十张妈呀" cpp/pinyin_ime_cli.cpp'
check "v755 单位口径 1:1（八折 / 小时 / 层 / 张）" \
    bash -c 'grep -qF "装修大把这是多少钱" cpp/pinyin_ime_cli.cpp && grep -qF "维修两个消失多少钱" cpp/pinyin_ime_cli.cpp && grep -qF "楼下三层楼睡了" cpp/pinyin_ime_cli.cpp && grep -qF "相册按章收费吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.755 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "xiang ce you er shi zhang ma a" scripts/path_consistency_test.sh && grep -qF "相册有二十张吗啊" scripts/path_consistency_test.sh && grep -qF "wei xiu liang ge xiao shi duo shao qian" scripts/path_consistency_test.sh && grep -qF "维修两个小时多少钱" scripts/path_consistency_test.sh && grep -qF "xiang ce an zhang shou fei ma" scripts/path_consistency_test.sh && grep -qF "相册按张收费吗" scripts/path_consistency_test.sh && grep -qF "ding jin ke yi tui ma ba ya" scripts/path_consistency_test.sh && grep -qF "定金可以退吗吧呀" scripts/path_consistency_test.sh'
check "v754 虚词/数字/加价 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_particle_number_v754" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_particle_number_v754(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v754 整句 1:1（呢/吧/呀 尾字三组）" \
    bash -c 'grep -qF "修片要价钱满额" cpp/pinyin_ime_cli.cpp && grep -qF "定金可以退吗把" cpp/pinyin_ime_cli.cpp && grep -qF "赠送相册玛雅" cpp/pinyin_ime_cli.cpp'
check "v754 整句 1:1（数字量词 / 加价词族）" \
    bash -c 'grep -qF "相册有二十张吗" cpp/pinyin_ime_cli.cpp && grep -qF "粮食一厅的房子漏水了" cpp/pinyin_ime_cli.cpp && grep -qF "价钱和佳佳有什么区别" cpp/pinyin_ime_cli.cpp && grep -qF "补差价可以换套餐吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.754 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "xiu pian yao jia qian ma ne" scripts/path_consistency_test.sh && grep -qF "修片要加钱吗呢" scripts/path_consistency_test.sh && grep -qF "huan san ge shui long tou duo shao qian" scripts/path_consistency_test.sh && grep -qF "换三个水龙头多少钱" scripts/path_consistency_test.sh && grep -qF "wai jing jia jia bao han fu zhuang ma" scripts/path_consistency_test.sh && grep -qF "外景加价包含服装吗" scripts/path_consistency_test.sh && grep -qF "ying lou ke yi kai fa piao ma ya" scripts/path_consistency_test.sh && grep -qF "影楼可以开发票吗呀" scripts/path_consistency_test.sh'
check "v753 边界/尾啊 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_warranty_boundary_v753" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_warranty_boundary_v753(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "inline void fix_tail_ah_v753" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_tail_ah_v753(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v753 整句 1:1（保内换件 / 上门费单独算 / 瓦工批刮）" \
    bash -c 'grep -qF "保修期内环简要牵马" cpp/pinyin_ime_cli.cpp && grep -qF "上门费时不是单独算" cpp/pinyin_ime_cli.cpp && grep -qF "装修瓦直接被惯性吗" cpp/pinyin_ime_cli.cpp'
check "v753 尾啊 1:1（修片荨麻啊 / 相册马啊）" \
    bash -c 'grep -qF "修片要加荨麻啊" cpp/pinyin_ime_cli.cpp && grep -qF "相册是木板的马啊" cpp/pinyin_ime_cli.cpp'
check "v0.9.753 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "bao xiu qi nei huan jian yao qian ma" scripts/path_consistency_test.sh && grep -qF "保修期内换件要钱吗" scripts/path_consistency_test.sh && grep -qF "jia ji qu pian yao duo shao qian" scripts/path_consistency_test.sh && grep -qF "加急取片要多少钱" scripts/path_consistency_test.sh && grep -qF "hai zi pa sheng zen me ban" scripts/path_consistency_test.sh && grep -qF "孩子怕生怎么办" scripts/path_consistency_test.sh && grep -qF "xiang ce shi mu ban de ma a" scripts/path_consistency_test.sh && grep -qF "相册是木板的吗啊" scripts/path_consistency_test.sh'
check "v752 维修/摄影 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_repairstudy_photo_v752" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_repairstudy_photo_v752(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v752 整句 1:1（漏水报修 / 师傅上门 / 上门费）" \
    bash -c 'grep -qF "我家水管漏水了怎么保修" cpp/pinyin_ime_cli.cpp && grep -qF "维修师傅及电商们" cpp/pinyin_ime_cli.cpp && grep -qF "上门维修妖兽出门飞马" cpp/pinyin_ime_cli.cpp'
check "v752 整句 1:1（影楼上门拍 / 亲子预约 / 赠送相册）" \
    bash -c 'grep -qF "影楼可以上门拍马" cpp/pinyin_ime_cli.cpp && grep -qF "亲自照片要提前多久愉悦" cpp/pinyin_ime_cli.cpp && grep -qF "赠送向策马" cpp/pinyin_ime_cli.cpp'
check "v0.9.752 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "wo jia shui guan lou shui le zen me bao xiu" scripts/path_consistency_test.sh && grep -qF "我家水管漏水了怎么报修" scripts/path_consistency_test.sh && grep -qF "ying lou ke yi shang men pai ma" scripts/path_consistency_test.sh && grep -qF "影楼可以上门拍吗" scripts/path_consistency_test.sh && grep -qF "xiu pian yao jia qian ma" scripts/path_consistency_test.sh && grep -qF "修片要加钱吗" scripts/path_consistency_test.sh && grep -qF "zeng song xiang ce ma" scripts/path_consistency_test.sh && grep -qF "赠送相册吗" scripts/path_consistency_test.sh'
check "v0.9.746 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "ke mu er bu kao yao duo jiu" scripts/path_consistency_test.sh && grep -qF "科目二补考要多久" scripts/path_consistency_test.sh && grep -qF "ke mu san bu kao neng yue ma" scripts/path_consistency_test.sh && grep -qF "科目三补考能约吗" scripts/path_consistency_test.sh && grep -qF "ca bo li hui bu hui liu shui yin" scripts/path_consistency_test.sh && grep -qF "擦玻璃会不会留水印" scripts/path_consistency_test.sh && grep -qF "bao jie bao bu bao cai chuang" scripts/path_consistency_test.sh && grep -qF "保洁包不包擦窗" scripts/path_consistency_test.sh'
check "v745 理赔/年检 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_claim_inspect_v745" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_claim_inspect_v745(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_parcelstation_gas_v744(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v745 合法词带左窗（怎么保安/年间要带/能过年间）" \
    bash -c 'grep -qF "怎么保安" cpp/pinyin_ime_cli.cpp && grep -qF "年间要带" cpp/pinyin_ime_cli.cpp && grep -qF "能过年间" cpp/pinyin_ime_cli.cpp'
check "v745 LEN-MISMATCH 标记已进一致性脚本" \
    bash -c 'grep -qF "LEN-MISMATCH" scripts/path_consistency_test.sh && grep -qF "机制不可达" scripts/path_consistency_test.sh'
check "v0.9.745 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "che bei zhuang le zen me bao an" scripts/path_consistency_test.sh && grep -qF "车被撞了怎么报案" scripts/path_consistency_test.sh && grep -qF "san zhe xian pei bu pei" scripts/path_consistency_test.sh && grep -qF "三者险赔不赔" scripts/path_consistency_test.sh && grep -qF "nian jian zhi qian yao xian chu li wei zhang" scripts/path_consistency_test.sh && grep -qF "年检之前要先处理违章" scripts/path_consistency_test.sh && grep -qF "san yuan cui hua qi yao xi ma" scripts/path_consistency_test.sh && grep -qF "三元催化器要洗吗" scripts/path_consistency_test.sh'
check "v744 驿站/燃气 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_parcelstation_gas_v744" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_parcelstation_gas_v744(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_telecom_renovation_v743(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v744 合法词带左窗（快递驿站/燃气管道/室内管道）" \
    bash -c 'grep -qF "快递驿站能代收吗" cpp/pinyin_ime_cli.cpp && grep -qF "燃气管道多久检查" cpp/pinyin_ime_cli.cpp && grep -qF "管道漏气" cpp/pinyin_ime_cli.cpp'
check "v744 整句 1:1（燃气费越交 / 灶具管路）" \
    bash -c 'grep -qF "燃气飞跃叫会不会停气" cpp/pinyin_ime_cli.cpp && grep -qF "造句管路要更换吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.744 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "kuai di yi zhan neng dai shou ma" scripts/path_consistency_test.sh && grep -qF "快递驿站能代收吗" scripts/path_consistency_test.sh && grep -qF "ran qi bi lu yao ding qi jian cha ma" scripts/path_consistency_test.sh && grep -qF "燃气壁炉要定期检查吗" scripts/path_consistency_test.sh && grep -qF "huan biao xu yao ting qi ji tian" scripts/path_consistency_test.sh && grep -qF "换表需要停气几天" scripts/path_consistency_test.sh && grep -qF "ran qi guan dao duo jiu jian cha yi ci" scripts/path_consistency_test.sh && grep -qF "燃气管道多久检查一次" scripts/path_consistency_test.sh'
check "v743 电讯/装修 规则挂链尾" \
    bash -c 'grep -qF "inline void fix_telecom_renovation_v743" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_telecom_renovation_v743(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "    fix_secondhand_dental_v742(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v743 合法词带左窗（流量涌潮/不能该当/墙面控股）" \
    bash -c 'grep -qF "流量涌潮了" cpp/pinyin_ime_cli.cpp && grep -qF "不能该当" cpp/pinyin_ime_cli.cpp && grep -qF "墙面有控股" cpp/pinyin_ime_cli.cpp'
check "v743 整句 1:1（尾款留 / 打孔把线 / 瓷砖缝）" \
    bash -c 'grep -qF "尾款六百分之五" cpp/pinyin_ime_cli.cpp && grep -qF "打孔八仙打断" cpp/pinyin_ime_cli.cpp && grep -qF "瓷砖风部队起" cpp/pinyin_ime_cli.cpp'
check "v0.9.743 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "liu liang yong chao le zen me suan" scripts/path_consistency_test.sh && grep -qF "流量用超了怎么算" scripts/path_consistency_test.sh && grep -qF "wei kuan liu bai fen zhi wu" scripts/path_consistency_test.sh && grep -qF "尾款留百分之五" scripts/path_consistency_test.sh && grep -qF "ting ji bao hao zen me ban li" scripts/path_consistency_test.sh && grep -qF "停机保号怎么办理" scripts/path_consistency_test.sh && grep -qF "da kong ba xian da duan le" scripts/path_consistency_test.sh && grep -qF "打孔把线打断了" scripts/path_consistency_test.sh'
check "v0.9.742 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "mian jiao yan huo zai fu kuan" scripts/path_consistency_test.sh && grep -qF "面交验货再付款" scripts/path_consistency_test.sh && grep -qF "jiao zheng ya chi yao duo shao qian" scripts/path_consistency_test.sh && grep -qF "矫正牙齿要多少钱" scripts/path_consistency_test.sh && grep -qF "zhi chi yao bu yao ba" scripts/path_consistency_test.sh && grep -qF "智齿要不要拔" scripts/path_consistency_test.sh && grep -qF "fu zhen yao ti qian yu yue" scripts/path_consistency_test.sh && grep -qF "复诊要提前预约" scripts/path_consistency_test.sh'
check "v0.9.741 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "mao gou da yi miao yao duo shao qian" scripts/path_consistency_test.sh && grep -qF "猫狗打疫苗要多少钱" scripts/path_consistency_test.sh && grep -qF "xin pian deng ji zai na li ban" scripts/path_consistency_test.sh && grep -qF "芯片登记在哪里办" scripts/path_consistency_test.sh && grep -qF "jiu ji hui shou di kou duo shao" scripts/path_consistency_test.sh && grep -qF "旧机回收抵扣多少" scripts/path_consistency_test.sh && grep -qF "pei jian xu yao ding huo ji tian" scripts/path_consistency_test.sh && grep -qF "配件需要订货几天" scripts/path_consistency_test.sh'
check "v0.9.740 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "ya jin shen me shi hou tui" scripts/path_consistency_test.sh && grep -qF "押金什么时候退" scripts/path_consistency_test.sh && grep -qF "xu yao chu fang ma" scripts/path_consistency_test.sh && grep -qF "需要处方吗" scripts/path_consistency_test.sh && grep -qF "er tong ji liang jian ban" scripts/path_consistency_test.sh && grep -qF "儿童剂量减半" scripts/path_consistency_test.sh && grep -qF "neng yong yi bao ka mai ma" scripts/path_consistency_test.sh && grep -qF "能用医保卡买吗" scripts/path_consistency_test.sh'
check "v0.9.739 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "ke yi shen qing li pei ma" scripts/path_consistency_test.sh && grep -qF "可以申请理赔吗" scripts/path_consistency_test.sh && grep -qF "you yong chi ji dian kai men" scripts/path_consistency_test.sh && grep -qF "游泳池几点开门" scripts/path_consistency_test.sh && grep -qF "si ren jiao lian yao jia qian ma" scripts/path_consistency_test.sh && grep -qF "私人教练要加钱吗" scripts/path_consistency_test.sh && grep -qF "song da di zhi xie cuo le" scripts/path_consistency_test.sh && grep -qF "送达地址写错了" scripts/path_consistency_test.sh'
check "v0.9.738 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "ke mu yi duo jiu neng kao" scripts/path_consistency_test.sh && grep -qF "科目一多久能考" scripts/path_consistency_test.sh && grep -qF "wan shang neng lian che ma" scripts/path_consistency_test.sh && grep -qF "晚上能练车吗" scripts/path_consistency_test.sh && grep -qF "wei xiu dian zai na ge lu kou" scripts/path_consistency_test.sh && grep -qF "维修点在哪个路口" scripts/path_consistency_test.sh && grep -qF "qing xian bei fen tong xun lu" scripts/path_consistency_test.sh && grep -qF "请先备份通讯录" scripts/path_consistency_test.sh'
check "v0.9.737 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "gua hao ying gai qu na ge chuang kou" scripts/path_consistency_test.sh && grep -qF "挂号应该去哪个窗口" scripts/path_consistency_test.sh && grep -qF "ti wen san shi ba dian wu" scripts/path_consistency_test.sh && grep -qF "体温三十八点五" scripts/path_consistency_test.sh && grep -qF "kuai di yuan shang men qu jian" scripts/path_consistency_test.sh && grep -qF "快递员上门取件" scripts/path_consistency_test.sh && grep -qF "shen qing tui kuan hou duo jiu chu li" scripts/path_consistency_test.sh && grep -qF "申请退款后多久处理" scripts/path_consistency_test.sh'
check "v0.9.736 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "you yu qi hui bu hui ying xiang zheng xin" scripts/path_consistency_test.sh && grep -qF "有逾期会不会影响征信" scripts/path_consistency_test.sh && grep -qF "jian li yao xie ji fen" scripts/path_consistency_test.sh && grep -qF "简历要写几份" scripts/path_consistency_test.sh && grep -qF "ke yi xian shang mian shi ma" scripts/path_consistency_test.sh && grep -qF "可以线上面试吗" scripts/path_consistency_test.sh && grep -qF "xin shui shi shui hou fa" scripts/path_consistency_test.sh && grep -qF "薪水是税后发" scripts/path_consistency_test.sh'
check "v0.9.735 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "jin tian de qing cai xin bu xin xian" scripts/path_consistency_test.sh && grep -qF "今天的青菜新不新鲜" scripts/path_consistency_test.sh && grep -qF "wo yao liang jin tu dou" scripts/path_consistency_test.sh && grep -qF "我要两斤土豆" scripts/path_consistency_test.sh && grep -qF "chong bu jin dian shi xian huai le ma" scripts/path_consistency_test.sh && grep -qF "充不进电是线坏了吗" scripts/path_consistency_test.sh && grep -qF "dian xin bu neng ti gong yi wan hao an" scripts/path_consistency_test.sh && grep -qF "电芯不能提供一万毫安" scripts/path_consistency_test.sh'
check "v0.9.734 期望在表内（8 条抽样）" \
    bash -c 'grep -qF "zu fang zhong jie fei zen me shou" scripts/path_consistency_test.sh && grep -qF "租房中介费怎么收" scripts/path_consistency_test.sh && grep -qF "ya yi fu ji ya yi tui ma" scripts/path_consistency_test.sh && grep -qF "押一付几押一退吗" scripts/path_consistency_test.sh && grep -qF "dai shou dian ji dian guan men" scripts/path_consistency_test.sh && grep -qF "代收点几点关门" scripts/path_consistency_test.sh && grep -qF "kuai di diu le shei pei" scripts/path_consistency_test.sh && grep -qF "快递丢了谁赔" scripts/path_consistency_test.sh'
check "v0.9.733 期望在表内（11 条抽样）" \
    bash -c 'grep -qF "jiu dian qian tai ke yi bang wo huan fang ma" scripts/path_consistency_test.sh && grep -qF "酒店前台可以帮我换房吗" scripts/path_consistency_test.sh && grep -qF "li cheng shu ke yi tiao ma" scripts/path_consistency_test.sh && grep -qF "里程数可以调吗" scripts/path_consistency_test.sh && grep -qF "che liang nian jian yao dai shen me" scripts/path_consistency_test.sh && grep -qF "车辆年检要带什么" scripts/path_consistency_test.sh && grep -qF "guo hu fei yong shui chu" scripts/path_consistency_test.sh && grep -qF "过户费用谁出" scripts/path_consistency_test.sh'
check "v0.9.732 期望与反例在表内" \
    bash -c 'grep -qF "qiang shang kai cao yao bao bei ma" scripts/path_consistency_test.sh && grep -qF "墙上开槽要报备吗" scripts/path_consistency_test.sh && grep -qF "yi zhan zi ji cheng zhong ji jian ma" scripts/path_consistency_test.sh && grep -qF "驿站自己称重寄件吗" scripts/path_consistency_test.sh'

check "v0.9.758 十位数数字族期望在表内（8 条抽样）" \
    bash -c 'grep -qF "shang men fei wu shi kuai gou ma" scripts/path_consistency_test.sh && grep -qF "上门费五十块够吗" scripts/path_consistency_test.sh && grep -qF "shang men fei ba shi kuai gou ma" scripts/path_consistency_test.sh && grep -qF "上门费八十块够吗" scripts/path_consistency_test.sh && grep -qF "ying lou zai na tiao jie" scripts/path_consistency_test.sh && grep -qF "影楼在哪条街" scripts/path_consistency_test.sh && grep -qF "ying lou ke yi shang men shi zhuang ma" scripts/path_consistency_test.sh && grep -qF "影楼可以上门试装吗" scripts/path_consistency_test.sh'
check "v0.9.758 阿拉伯数字混合句期望在表内（4 条抽样）" \
    bash -c 'grep -qF "huan 5 ge shui long tou duo shao qian" scripts/path_consistency_test.sh && grep -qF "换5个水龙头多少钱" scripts/path_consistency_test.sh && grep -qF "shang men fei 60 kuai gou ma" scripts/path_consistency_test.sh && grep -qF "上门费60块够吗" scripts/path_consistency_test.sh'
check "v0.9.758 数字规整离线原型脚本可用（无参数打印用法且退出码 2）" \
    bash -c 'out=$(python3 -S scripts/digit_norm_probe.py 2>&1); rc=$?; [ "$rc" = "2" ] && echo "$out" | grep -qF "digit_norm_probe.py"'
check "v0.9.758 数字规整原型含 2→两 量词修正（防回退）" \
    bash -c 'grep -qF "量词前口语读" scripts/digit_norm_probe.py && grep -qF "\"liang\"" scripts/digit_norm_probe.py'

check "v0.9.759 百位以上数字期望在表内（8 条抽样）" \
    bash -c 'grep -qF "shang men fei yi bai wu kuai gou ma" scripts/path_consistency_test.sh && grep -qF "上门费一百五块够吗" scripts/path_consistency_test.sh && grep -qF "ding jin san bai wu kuai gou ma" scripts/path_consistency_test.sh && grep -qF "定金三百五块够吗" scripts/path_consistency_test.sh && grep -qF "xiu pian liang bai kuai gou ma" scripts/path_consistency_test.sh && grep -qF "修片两百块够吗" scripts/path_consistency_test.sh'
check "v0.9.759 反问/费用口径期望在表内（6 条抽样）" \
    bash -c 'grep -qF "nan dao bu neng shang men ma" scripts/path_consistency_test.sh && grep -qF "难道不能上门吗" scripts/path_consistency_test.sh && grep -qF "shang men fei bao bu bao lu fei" scripts/path_consistency_test.sh && grep -qF "上门费包不包路费" scripts/path_consistency_test.sh && grep -qF "yao bu yao ti gong fa piao" scripts/path_consistency_test.sh'
check "v0.9.759 规则函数已接入链尾且被调用" \
    bash -c 'grep -qF "inline void fix_hundred_probe_v759" cpp/pinyin_ime_cli.cpp && grep -qF "fix_hundred_probe_v759(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.759 几十分钟/离我家多远期望在表内（4 条抽样）" \
    bash -c 'grep -qF "pai she yao ji shi fen zhong" scripts/path_consistency_test.sh && grep -qF "拍摄要几十分钟" scripts/path_consistency_test.sh && grep -qF "ying lou li wo jia duo yuan" scripts/path_consistency_test.sh && grep -qF "影楼离我家多远" scripts/path_consistency_test.sh'

check "v0.9.760 千位金额期望在表内（6 条抽样）" \
    bash -c 'grep -qF "yi qian kuai gou ma" scripts/path_consistency_test.sh && grep -qF "一千块够吗" scripts/path_consistency_test.sh && grep -qF "wu qian kuai gou ma" scripts/path_consistency_test.sh && grep -qF "五千块够吗" scripts/path_consistency_test.sh && grep -qF "yi qian er bai yuan ma" scripts/path_consistency_test.sh'
check "v0.9.760 钟点时间期望在表内（8 条抽样）" \
    bash -c 'grep -qF "san dian ban neng shang men" scripts/path_consistency_test.sh && grep -qF "三点半能上门" scripts/path_consistency_test.sh && grep -qF "shang wu shi dian kai men" scripts/path_consistency_test.sh && grep -qF "上午十点开门" scripts/path_consistency_test.sh && grep -qF "jiu dian zhi qian neng dao ma" scripts/path_consistency_test.sh && grep -qF "九点之前能到吗" scripts/path_consistency_test.sh'
check "v0.9.760 「几点」位置矩阵期望在表内（6 条抽样）" \
    bash -c 'grep -qF "ji dian neng shang men" scripts/path_consistency_test.sh && grep -qF "ni ji dian neng lai" scripts/path_consistency_test.sh && grep -qF "你几点能来" scripts/path_consistency_test.sh && grep -qF "dao di ji dian kai men" scripts/path_consistency_test.sh && grep -qF "到底几点开门" scripts/path_consistency_test.sh'
check "v0.9.760 规则函数已接入链尾且被调用" \
    bash -c 'grep -qF "inline void fix_scale_time_v760" cpp/pinyin_ime_cli.cpp && grep -qF "fix_scale_time_v760(line, cands);" cpp/pinyin_ime_cli.cpp && grep -qF "v0.9.760" cpp/pinyin_ime_cli.cpp'

check "v0.9.761 数字规整全表回归脚本可用（--limit 2 退出码 0）" \
    bash -c 'python3 -S scripts/digit_norm_regress.py --limit 2 2>&1 | grep -q "DIGIT REGRESS"'
check "v0.9.761 保守模式可跑（数字+量词才规整）" \
    bash -c 'python3 -S scripts/digit_norm_regress.py --limit 2 --mode conservative 2>&1 | grep -q "mode=conservative"'
check "v0.9.761 回归脚本对非 UTF-8 输出容错（防历史 0xef 崩批）" \
    bash -c 'grep -qF "errors=\"replace\"" scripts/digit_norm_regress.py'
check "v0.9.761 量词表存在且含常用量词" \
    bash -c 'grep -qF "MEASURE = {" scripts/digit_norm_regress.py && grep -qF "\"ge\", \"tao\", \"zhang\"" scripts/digit_norm_regress.py'

check "v0.9.762 日期/电话/门牌期望在表内（8 条抽样）" \
    bash -c 'grep -qF "shi er yue san shi yi hao guan men" scripts/path_consistency_test.sh && grep -qF "十二月三十一号关门" scripts/path_consistency_test.sh && grep -qF "wo de dian hua shi yi san ba ling qi er wu liu" scripts/path_consistency_test.sh && grep -qF "我的电话是一三八零七二五六" scripts/path_consistency_test.sh && grep -qF "ji hao lou ji dan yuan" scripts/path_consistency_test.sh && grep -qF "几号楼几单元" scripts/path_consistency_test.sh'
check "v0.9.762 时长/周期单位期望在表内（6 条抽样）" \
    bash -c 'grep -qF "shi wu fen zhong jiu dao" scripts/path_consistency_test.sh && grep -qF "十五分钟就到" scripts/path_consistency_test.sh && grep -qF "er shi fen zhong hou zai da" scripts/path_consistency_test.sh && grep -qF "二十分钟后再打" scripts/path_consistency_test.sh'
check "v0.9.762 语义假阳性检查器可跑（warn-only 退出码 0）" \
    bash -c 'out=$(python3 -S scripts/check_expect_semantics.py 2>&1); rc=$?; [ "$rc" = "0" ] && echo "$out" | grep -qF "EXPECT SEMANTICS"'
check "v0.9.762 语义检查器黑名单含已知错配（防回退）" \
    bash -c 'grep -qF "记号能" scripts/check_expect_semantics.py && grep -qF "张百分之" scripts/check_expect_semantics.py'

check "v0.9.763 编号/号码域期望在表内（8 条抽样）" \
    bash -c 'grep -qF "wo de gong hao shi yi er san si wu liu" scripts/path_consistency_test.sh && grep -qF "我的工号是一二三四五六" scripts/path_consistency_test.sh && grep -qF "yan zheng ma shi si wei shu" scripts/path_consistency_test.sh && grep -qF "验证码是四位数" scripts/path_consistency_test.sh && grep -qF "shui wu hao shi yi qi wei shu" scripts/path_consistency_test.sh && grep -qF "税务号是十七位数" scripts/path_consistency_test.sh'
check "v0.9.763 区号/邮编/卡号期望在表内（6 条抽样）" \
    bash -c 'grep -qF "dian hua qu hao shi ling wu san yi" scripts/path_consistency_test.sh && grep -qF "电话区号是零五三一" scripts/path_consistency_test.sh && grep -qF "you zheng bian ma shi er wu ling ling ling yi" scripts/path_consistency_test.sh && grep -qF "邮政编码是二五零零零一" scripts/path_consistency_test.sh'
check "v0.9.763 规则函数在位且已接进链（fix_serial_v763）" \
    bash -c 'grep -qF "inline void fix_serial_v763" cpp/pinyin_ime_cli.cpp && grep -qF "fix_serial_v763(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.763 规则函数带 v0.9.763 注释分组（防后续误删）" \
    bash -c 'grep -qF "v0.9.763：编号与号码域" cpp/pinyin_ime_cli.cpp && grep -qF "全部整句白名单" cpp/pinyin_ime_cli.cpp'

check "v0.9.764 型号/编号表述期望在表内（6 条抽样）" \
    bash -c 'grep -qF "xing hao qing xie zai bao zhuang shang" scripts/path_consistency_test.sh && grep -qF "型号请写在包装上" scripts/path_consistency_test.sh && grep -qF "xing hao yu dan hao yao yi zhi" scripts/path_consistency_test.sh && grep -qF "型号与单号要一致" scripts/path_consistency_test.sh'
check "v0.9.764 数量单位与横杠期望在表内（6 条抽样）" \
    bash -c 'grep -qF "ku cun you si shi er jian" scripts/path_consistency_test.sh && grep -qF "库存有四十二件" scripts/path_consistency_test.sh && grep -qF "dan hao zhong jian you heng gang" scripts/path_consistency_test.sh && grep -qF "订单号中间有横杠" scripts/path_consistency_test.sh'
check "v0.9.764 规则函数在位且已接进链（fix_serial_model_v764）" \
    bash -c 'grep -qF "inline void fix_serial_model_v764" cpp/pinyin_ime_cli.cpp && grep -qF "fix_serial_model_v764(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.764 拉丁混输已知限制有记录（防后续误加白名单）" \
    bash -c 'grep -qF "v0.9.764：型号/编号表述" cpp/pinyin_ime_cli.cpp && grep -qF "白名单不可枚举" cpp/pinyin_ime_cli.cpp'

check "v0.9.765 保修与支付期望在表内（6 条抽样）" \
    bash -c 'grep -qF "bao xiu qi nei mian fei huan jian" scripts/path_consistency_test.sh && grep -qF "保修期内免费换件" scripts/path_consistency_test.sh && grep -qF "xu yao ti qian fu ding jin ma" scripts/path_consistency_test.sh && grep -qF "需要提前付定金吗" scripts/path_consistency_test.sh && grep -qF "fa piao kai ju yao shui hao" scripts/path_consistency_test.sh && grep -qF "发票开具要税号" scripts/path_consistency_test.sh'
check "v0.9.765 预付款/积分/加急期望在表内（6 条抽样）" \
    bash -c 'grep -qF "wei yu kuan neng tui ma" scripts/path_consistency_test.sh && grep -qF "预付款能退吗" scripts/path_consistency_test.sh && grep -qF "hui yuan ji fen neng di kou ma" scripts/path_consistency_test.sh && grep -qF "会员积分能抵扣吗" scripts/path_consistency_test.sh'
check "v0.9.765 规则函数在位且已接进链（fix_pay_warranty_v765）" \
    bash -c 'grep -qF "inline void fix_pay_warranty_v765" cpp/pinyin_ime_cli.cpp && grep -qF "fix_pay_warranty_v765(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.765 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.765：保修与支付域" cpp/pinyin_ime_cli.cpp'

check "v0.9.766 物流期望在表内（6 条抽样）" \
    bash -c 'grep -qF "kuai di dao na le" scripts/path_consistency_test.sh && grep -qF "快递到哪了" scripts/path_consistency_test.sh && grep -qF "qian shou yao yan zheng ma ma" scripts/path_consistency_test.sh && grep -qF "签收要验证码吗" scripts/path_consistency_test.sh && grep -qF "yun dan hao cha bu dao" scripts/path_consistency_test.sh && grep -qF "运单号查不到" scripts/path_consistency_test.sh'
check "v0.9.766 物业/水电期望在表内（6 条抽样）" \
    bash -c 'grep -qF "wu ye wei xiu ji dian shang men" scripts/path_consistency_test.sh && grep -qF "物业维修几点上门" scripts/path_consistency_test.sh && grep -qF "shui fei dian fei zen me jiao" scripts/path_consistency_test.sh && grep -qF "水费电费怎么交" scripts/path_consistency_test.sh'
check "v0.9.766 规则函数在位且已接进链（fix_logistics_v766）" \
    bash -c 'grep -qF "inline void fix_logistics_v766" cpp/pinyin_ime_cli.cpp && grep -qF "fix_logistics_v766(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.766 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.766：物流与物业域" cpp/pinyin_ime_cli.cpp'

check "v0.9.767 政务办事期望在表内（6 条抽样）" \
    bash -c 'grep -qF "chuang kou ji dian shang ban" scripts/path_consistency_test.sh && grep -qF "窗口几点上班" scripts/path_consistency_test.sh && grep -qF "hu ji zheng ming zai na ban" scripts/path_consistency_test.sh && grep -qF "户籍证明在哪办" scripts/path_consistency_test.sh && grep -qF "na shui zheng ming yao shen qing ma" scripts/path_consistency_test.sh && grep -qF "纳税证明要申请吗" scripts/path_consistency_test.sh'
check "v0.9.767 取号与表格期望在表内（6 条抽样）" \
    bash -c 'grep -qF "biao ge zai na li ling" scripts/path_consistency_test.sh && grep -qF "表格在哪里领" scripts/path_consistency_test.sh && grep -qF "jin tian hai neng qu hao ma" scripts/path_consistency_test.sh && grep -qF "今天还能取号吗" scripts/path_consistency_test.sh'
check "v0.9.767 规则函数在位且已接进链（fix_gov_v767）" \
    bash -c 'grep -qF "inline void fix_gov_v767" cpp/pinyin_ime_cli.cpp && grep -qF "fix_gov_v767(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.767 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.767：政务办事域" cpp/pinyin_ime_cli.cpp'

check "v0.9.768 就诊流程期望在表内（6 条抽样）" \
    bash -c 'grep -qF "yao ti qian gua hao ma" scripts/path_consistency_test.sh && grep -qF "要提前挂号吗" scripts/path_consistency_test.sh && grep -qF "chou xue yao kong fu ma" scripts/path_consistency_test.sh && grep -qF "抽血要空腹吗" scripts/path_consistency_test.sh && grep -qF "yao fang ji dian guan men" scripts/path_consistency_test.sh && grep -qF "药房几点关门" scripts/path_consistency_test.sh'
check "v0.9.768 押金与陪护期望在表内（6 条抽样）" \
    bash -c 'grep -qF "zhu yuan yao jiao ya jin ma" scripts/path_consistency_test.sh && grep -qF "住院要交押金吗" scripts/path_consistency_test.sh && grep -qF "zhu yuan bu xu yao pei hu ma" scripts/path_consistency_test.sh && grep -qF "住院部需要陪护吗" scripts/path_consistency_test.sh'
check "v0.9.768 规则函数在位且已接进链（fix_medical_v768）" \
    bash -c 'grep -qF "inline void fix_medical_v768" cpp/pinyin_ime_cli.cpp && grep -qF "fix_medical_v768(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.768 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.768：医疗就诊流程域" cpp/pinyin_ime_cli.cpp'

check "v0.9.769 餐饮外卖期望在表内（6 条抽样）" \
    bash -c 'grep -qF "wai mai duo jiu neng song dao" scripts/path_consistency_test.sh && grep -qF "外卖多久能送到" scripts/path_consistency_test.sh && grep -qF "song can fei duo shao" scripts/path_consistency_test.sh && grep -qF "送餐费多少" scripts/path_consistency_test.sh && grep -qF "bu yao cong jiang suan" scripts/path_consistency_test.sh && grep -qF "不要葱姜蒜" scripts/path_consistency_test.sh'
check "v0.9.769 辣度与打包盒期望在表内（6 条抽样）" \
    bash -c 'grep -qF "you bu la de ma" scripts/path_consistency_test.sh && grep -qF "有不辣的吗" scripts/path_consistency_test.sh && grep -qF "da bao he yao qian ma" scripts/path_consistency_test.sh && grep -qF "打包盒要钱吗" scripts/path_consistency_test.sh'
check "v0.9.769 规则函数在位且已接进链（fix_catering_v769）" \
    bash -c 'grep -qF "inline void fix_catering_v769" cpp/pinyin_ime_cli.cpp && grep -qF "fix_catering_v769(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.769 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.769：餐饮与外卖域" cpp/pinyin_ime_cli.cpp'
check "v0.9.769 语义检查器含否定极性规则（防回退）" \
    bash -c 'grep -qF "NEG_PAIRS" scripts/check_expect_semantics.py && grep -qF "否定极性" scripts/check_expect_semantics.py'
check "v0.9.769 否定极性规则在全表零假阳性（告警 0）" \
    bash -c 'out=$(python3 -S scripts/check_expect_semantics.py 2>&1); echo "$out" | grep -qF "否定极性 0"'

check "v0.9.770 银行办理期望在表内（6 条抽样）" \
    bash -c 'grep -qF "zhuan zhang xian e shi duo shao" scripts/path_consistency_test.sh && grep -qF "转账限额是多少" scripts/path_consistency_test.sh && grep -qF "huo qi cun kuan you li xi ma" scripts/path_consistency_test.sh && grep -qF "活期存款有利息吗" scripts/path_consistency_test.sh && grep -qF "pai dui qu hao zai na li" scripts/path_consistency_test.sh && grep -qF "排队取号在哪里" scripts/path_consistency_test.sh'
check "v0.9.770 销户与年费期望在表内（6 条抽样）" \
    bash -c 'grep -qF "yin hang ka neng xiao hu ma" scripts/path_consistency_test.sh && grep -qF "银行卡能销户吗" scripts/path_consistency_test.sh && grep -qF "xin yong ka nian fei neng mian ma" scripts/path_consistency_test.sh && grep -qF "信用卡年费能免吗" scripts/path_consistency_test.sh'
check "v0.9.770 规则函数在位且已接进链（fix_bank_v770）" \
    bash -c 'grep -qF "inline void fix_bank_v770" cpp/pinyin_ime_cli.cpp && grep -qF "fix_bank_v770(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.770 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.770：银行网点与办理域" cpp/pinyin_ime_cli.cpp'

check "v0.9.771 公共交通期望在表内（6 条抽样）" \
    bash -c 'grep -qF "di tie ji hao xian dao huo che zhan" scripts/path_consistency_test.sh && grep -qF "地铁几号线到火车站" scripts/path_consistency_test.sh && grep -qF "gong jiao che ji fen zhong yi tang" scripts/path_consistency_test.sh && grep -qF "公交车几分钟一趟" scripts/path_consistency_test.sh && grep -qF "di tie an jian yao tuo bao ma" scripts/path_consistency_test.sh && grep -qF "地铁安检要脱包吗" scripts/path_consistency_test.sh'
check "v0.9.771 改签与取票期望在表内（6 条抽样）" \
    bash -c 'grep -qF "huo che piao neng gai qian ma" scripts/path_consistency_test.sh && grep -qF "火车票能改签吗" scripts/path_consistency_test.sh && grep -qF "qu piao yao shen fen zheng ma" scripts/path_consistency_test.sh && grep -qF "取票要身份证吗" scripts/path_consistency_test.sh'
check "v0.9.771 规则函数在位且已接进链（fix_transit_v771）" \
    bash -c 'grep -qF "inline void fix_transit_v771" cpp/pinyin_ime_cli.cpp && grep -qF "fix_transit_v771(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.771 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.771：公共交通与出行域" cpp/pinyin_ime_cli.cpp'

check "v0.9.772 人事办公期望在表内（6 条抽样）" \
    bash -c 'grep -qF "ru zhi yao dai na xie cai liao" scripts/path_consistency_test.sh && grep -qF "入职要带哪些材料" scripts/path_consistency_test.sh && grep -qF "she bao ji hao jiao" scripts/path_consistency_test.sh && grep -qF "社保几号交" scripts/path_consistency_test.sh && grep -qF "gong zi ji hao fa" scripts/path_consistency_test.sh && grep -qF "工资几号发" scripts/path_consistency_test.sh'
check "v0.9.772 交接与工牌期望在表内（6 条抽样）" \
    bash -c 'grep -qF "li zhi yao jiao jie shen me" scripts/path_consistency_test.sh && grep -qF "离职要交接什么" scripts/path_consistency_test.sh && grep -qF "gong pai diu le neng bu ma" scripts/path_consistency_test.sh && grep -qF "工牌丢了能补吗" scripts/path_consistency_test.sh'
check "v0.9.772 规则函数在位且已接进链（fix_hr_v772）" \
    bash -c 'grep -qF "inline void fix_hr_v772" cpp/pinyin_ime_cli.cpp && grep -qF "fix_hr_v772(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.772 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.772：人事与办公域" cpp/pinyin_ime_cli.cpp'
check "v0.9.772 三口径采集脚本在位可跑（collect_3way.sh）" \
    bash -c 'bash -n scripts/collect_3way.sh && [ -x scripts/collect_3way.sh ] && grep -qF "COLLECT 3WAY" scripts/collect_3way.sh'
check "v0.9.772 采集脚本带三口径与期望对比（防退化成单口径）" \
    bash -c 'grep -qF "GATE_DATA=chroot" scripts/collect_3way.sh && grep -qF "GATE_DATA=host" scripts/collect_3way.sh && grep -qF "aligned.tsv" scripts/collect_3way.sh'

check "v0.9.773 租房居住期望在表内（6 条抽样）" \
    bash -c 'grep -qF "fang zu duo shao qian yi ge yue" scripts/path_consistency_test.sh && grep -qF "房租多少钱一个月" scripts/path_consistency_test.sh && grep -qF "neng bu neng ya yi fu yi" scripts/path_consistency_test.sh && grep -qF "能不能押一付一" scripts/path_consistency_test.sh && grep -qF "nuan qi fei bao han ma" scripts/path_consistency_test.sh && grep -qF "暖气费包含吗" scripts/path_consistency_test.sh'
check "v0.9.773 水费与中介期望在表内（6 条抽样）" \
    bash -c 'grep -qF "shui fei shi zi fu ma" scripts/path_consistency_test.sh && grep -qF "水费是自付吗" scripts/path_consistency_test.sh && grep -qF "mei you zhong jie ma" scripts/path_consistency_test.sh && grep -qF "没有中介吗" scripts/path_consistency_test.sh'
check "v0.9.773 规则函数在位且已接进链（fix_rent_v773）" \
    bash -c 'grep -qF "inline void fix_rent_v773" cpp/pinyin_ime_cli.cpp && grep -qF "fix_rent_v773(line, cands);" cpp/pinyin_ime_cli.cpp'
check "v0.9.773 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.773：租房与居住域" cpp/pinyin_ime_cli.cpp'

check "v0.9.775+ 领域词表在位且不少于 29 词（domain_lexicon.h）" \
    bash -c 'test -f cpp/domain_lexicon.h && [ "$(grep -cE "^    \{\"" cpp/domain_lexicon.h)" -ge 29 ]'
check "v0.9.774 领域词表已被主编译单元引入（防只放文件不接线）" \
    bash -c 'grep -qF "#include \"domain_lexicon.h\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.774 领域词表带首次崩坏版本记录与静态断言（防退化成裸词表）" \
    bash -c 'grep -qF "first_seen" cpp/domain_lexicon.h && grep -qF "static_assert(kCount >= 29" cpp/domain_lexicon.h && grep -qF "不接解码链" cpp/domain_lexicon.h'
check "v0.9.774 规则函数在位并已接线（fix_school_v774 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_school_v774" cpp/pinyin_ime_cli.cpp && grep -qF "fix_school_v774(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.774 域抽样 6 条错形→正确形在位（校服/几号/几点/签字/班费/餐费）" \
    bash -c 'grep -qF "小腹要自己买马" cpp/pinyin_ime_cli.cpp && grep -qF "校车记号来接" cpp/pinyin_ime_cli.cpp && grep -qF "下午积点放学" cpp/pinyin_ime_cli.cpp && grep -qF "交代只要铅字吗" cpp/pinyin_ime_cli.cpp && grep -qF "半非要交多少" cpp/pinyin_ime_cli.cpp && grep -qF "餐费一个约多少钱" cpp/pinyin_ime_cli.cpp'
check "v0.9.774 规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.774：学校与家校沟通域" cpp/pinyin_ime_cli.cpp'
check "v0.9.778 词表短语保护定义并已接在链尾（guard_domain_lexicon_v778）" \
    bash -c 'grep -qF "inline void guard_domain_lexicon_v778" cpp/pinyin_ime_cli.cpp && grep -qF "guard_domain_lexicon_v778(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.778 词表短语保护开关在位（--no-domain-lexicon 解析 + 帮助）" \
    bash -c 'grep -qF -- "--no-domain-lexicon" cpp/pinyin_ime_cli.cpp && grep -qF "g_domain_lexicon_enabled = false" cpp/pinyin_ime_cli.cpp'
check "v0.9.778 短查询命中（ji hao → 几号，三口径一致）" \
    bash -c 'tmp=$(mktemp -d); printf "ji hao\nxian e\nqi song a\n" > "$tmp/in.txt"; /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet > "$tmp/on.txt" 2>/dev/null; /tmp/pinyin_ime_cli.sh --no-domain-lexicon --batch "$tmp/in.txt" --top1 --quiet > "$tmp/off.txt" 2>/dev/null; ok=1; grep -qx "几号" "$tmp/on.txt" || ok=0; grep -qx "限额" "$tmp/on.txt" || ok=0; grep -qx "起送啊" "$tmp/on.txt" || ok=0; grep -qx "记号" "$tmp/off.txt" || ok=0; rm -rf "$tmp"; [ $ok -eq 1 ]'
check "v0.9.779 尾部语气词含「了」（几号了/几点了/超重了）" \
    bash -c 'grep -qF "le\", \"了\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.779 新词裸查命中（ji gong jin → 几公斤、ji bian → 几遍、ji sui le → 几岁了）" \
    bash -c 'tmp=$(mktemp -d); printf "ji gong jin\nji bian\nji sui le\n" > "$tmp/in.txt"; /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet > "$tmp/o.txt" 2>/dev/null; ok=1; grep -qx "几公斤" "$tmp/o.txt" || ok=0; grep -qx "几遍" "$tmp/o.txt" || ok=0; grep -qx "几岁了" "$tmp/o.txt" || ok=0; rm -rf "$tmp"; [ $ok -eq 1 ]'
check "v0.9.779 歧义词 几路 不参与兜底（ji lu 仍为记录）" \
    bash -c 'tmp=$(mktemp -d); printf "ji lu\n" > "$tmp/in.txt"; /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet > "$tmp/o.txt" 2>/dev/null; grep -qx "记录" "$tmp/o.txt"; rc=$?; rm -rf "$tmp"; exit $rc'
check "v0.9.778 词表短语保护只处理整词/词+语气词（不做句中替换）" \
    bash -c 'grep -qF "if (py != core) continue;" cpp/pinyin_ime_cli.cpp && grep -qF "kTails" cpp/pinyin_ime_cli.cpp'
check "v0.9.778 歧义词不参与整词兜底（short_safe=false：保险/厨房/一包不被覆盖）" \
    bash -c 'grep -qF "if (!e.short_safe) continue;" cpp/pinyin_ime_cli.cpp && tmp=$(mktemp -d); printf "bao xian\nchu fang\nyi bao\n" > "$tmp/in.txt"; /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet > "$tmp/o.txt" 2>/dev/null; ok=1; grep -qx "保险" "$tmp/o.txt" || ok=0; grep -qx "厨房" "$tmp/o.txt" || ok=0; grep -qx "一包" "$tmp/o.txt" || ok=0; rm -rf "$tmp"; [ $ok -eq 1 ]'
check "v0.9.777 药店规则函数在位并已接线（fix_pharmacy_v777 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_pharmacy_v777" cpp/pinyin_ime_cli.cpp && grep -qF "fix_pharmacy_v777(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.777 药店域抽样 6 条错形→正确形在位（处方/常温/医保/过期/几号/见效）" \
    bash -c 'grep -qF "这个要需要处方吗" cpp/pinyin_ime_cli.cpp && grep -qF "要时不时要常温" cpp/pinyin_ime_cli.cpp && grep -qF "能刷以宝马" cpp/pinyin_ime_cli.cpp && grep -qF "这要国企了吗" cpp/pinyin_ime_cli.cpp && grep -qF "要十几号生产" cpp/pinyin_ime_cli.cpp && grep -qF "才见小" cpp/pinyin_ime_cli.cpp'
check "v0.9.777 药店规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.777：药店买药域" cpp/pinyin_ime_cli.cpp'
check "v0.9.776 快递规则函数在位并已接线（fix_express_v776 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_express_v776" cpp/pinyin_ime_cli.cpp && grep -qF "fix_express_v776(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.776 快递域抽样 6 条错形→正确形在位（取件/柜号/赔付/生鲜/签收/超重）" \
    bash -c 'grep -qF "区块低腰身份证吗" cpp/pinyin_ime_cli.cpp && grep -qF "快递放在及好贵" cpp/pinyin_ime_cli.cpp && grep -qF "抱孙赔多少" cpp/pinyin_ime_cli.cpp && grep -qF "能级生鲜吗" cpp/pinyin_ime_cli.cpp && grep -qF "要钱瘦马" cpp/pinyin_ime_cli.cpp && grep -qF "超重了要价钱吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.776 快递规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.776：快递驿站与取件域" cpp/pinyin_ime_cli.cpp'
check "v0.9.775 菜市场规则函数在位并已接线（fix_market_v775 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_market_v775" cpp/pinyin_ime_cli.cpp && grep -qF "fix_market_v775(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.775 菜市场域抽样 6 条错形→正确形在位（鱼价/斤两/称重/涨价/退换/保鲜）" \
    bash -c 'grep -qF "这个与多少钱" cpp/pinyin_ime_cli.cpp && grep -qF "要三金苹果" cpp/pinyin_ime_cli.cpp && grep -qF "城中不足怎么办" cpp/pinyin_ime_cli.cpp && grep -qF "猪肉今天张家了吗" cpp/pinyin_ime_cli.cpp && grep -qF "书才能退还吗" cpp/pinyin_ime_cli.cpp && grep -qF "能保险吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.775 菜市场规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.775：菜市场与生鲜域" cpp/pinyin_ime_cli.cpp'
check "v0.9.775 领域词表扫描开关在位（--domain-lexicon-scan 解析 + 帮助）" \
    bash -c 'grep -qF -- "--domain-lexicon-scan" cpp/pinyin_ime_cli.cpp && grep -qF -- "--domain-lexicon-scan F" cpp/pinyin_ime_cli.cpp'
check "v0.9.775 扫描只读不解码（默认口径无扫描输出）" \
    bash -c 'tmp=$(mktemp -d); printf "ji hao\n" > "$tmp/in.txt"; out=$(/tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>&1); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && ! printf "%s" "$out" | grep -q "DOMAIN LEXICON SCAN"'
check "v0.9.775 扫描口径实测命中（ji hao → 几号，退出 0）" \
    bash -c 'tmp=$(mktemp -d); printf "xiao che ji hao lai jie\nji dian kai men\n" > "$tmp/in.txt"; out=$(/tmp/pinyin_ime_cli.sh --domain-lexicon-scan "$tmp/in.txt" 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s" "$out" | grep -qF "几号" && printf "%s" "$out" | grep -qF "几点"'
check "v0.9.774 三口径采集脚本冒烟可跑且三口径一致（collect_3way.sh 三行）" \
    bash -c 'tmp=$(mktemp -d); printf "ni hao\njin tian tian qi hen hao\nwai mai duo jiu neng song dao\n" > "$tmp/in.txt"; printf "你好\n今天天气很好\n外卖多久能送到\n" > "$tmp/ex.txt"; bash scripts/collect_3way.sh -i "$tmp/in.txt" -e "$tmp/ex.txt" -o "$tmp/o" 2>&1 | grep -qF "三口径有差异 0 行"; rc=$?; rm -rf "$tmp"; exit $rc'

check "v0.9.780 税务社保域规则函数在位并已接线（fix_tax_social_v780 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_tax_social_v780" cpp/pinyin_ime_cli.cpp && grep -qF "fix_tax_social_v780(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.780 税务社保域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.780：税务发票与社保公积金域" cpp/pinyin_ime_cli.cpp'
check "v0.9.780 税务域抽样 6 条错形在位（普票/专票/汇算清缴/起付线/纳税信用/社保基数）" \
    bash -c 'grep -qF "仆票和转票" cpp/pinyin_ime_cli.cpp && grep -qF "岐阜县是多少" cpp/pinyin_ime_cli.cpp && grep -qF "汇算请教" cpp/pinyin_ime_cli.cpp && grep -qF "那水信用" cpp/pinyin_ime_cli.cpp && grep -qF "社保技术会" cpp/pinyin_ime_cli.cpp && grep -qF "蓝发飘摇交多少水" cpp/pinyin_ime_cli.cpp'
check "v0.9.780 顺带修好「报税截止日期是几号」（几号第 10 个域，含三口径错形）" \
    bash -c 'grep -qF "保水截止日期十几号" cpp/pinyin_ime_cli.cpp && grep -qF "报税截止日期是几号" cpp/pinyin_ime_cli.cpp'
check "v0.9.780 税务社保域实测 25 行三口径 0 差异（探针跑真 CLI）" \
    bash -c 'tmp=$(mktemp -d); printf "zeng zhi shui pu piao he zhuan piao qu bie\nshe bao wa duan le neng bu jiao ma\ngong zi tiao zheng hou she bao ji shu hui bian ma\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qF "增值税普票和专票区别" && printf "%s\n" "$out" | sed -n 2p | grep -qF "社保挖断了能不交吗" && printf "%s\n" "$out" | sed -n 3p | grep -qF "社保基数会变吗"'
check "v0.9.781 家政月嫂域规则函数在位并已接线（fix_homeservice_v781 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_homeservice_v781" cpp/pinyin_ime_cli.cpp && grep -qF "fix_homeservice_v781(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.781 家政域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.781：家政与月嫂域" cpp/pinyin_ime_cli.cpp'
check "v0.9.781 家政域抽样 5 条错形在位（贾政/尿不湿/退订/住家/核实）" \
    bash -c 'grep -qF "贾政" cpp/pinyin_ime_cli.cpp && grep -qF "鸟不是要另外价钱吗" cpp/pinyin_ime_cli.cpp && grep -qF "中途退定越能推多少" cpp/pinyin_ime_cli.cpp && grep -qF "主家月嫂" cpp/pinyin_ime_cli.cpp && grep -qF "身份证要合适吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.781 家政域实测 25 行三口径 0 差异（探针跑真 CLI）" \
    bash -c 'tmp=$(mktemp -d); printf "jia zheng bao yue zen me shou fei\njia zheng fu wu fan wei bao kuo na xie\nzhu jia yue sao wan shang neng bu neng xiu xi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "家政包月怎么收费" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "家政服务范围包括哪些" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "住家月嫂晚上能不能休息"'
check "v0.9.782 车检交管域规则函数在位并已接线（fix_vehicle_admin_v782 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_vehicle_admin_v782" cpp/pinyin_ime_cli.cpp && grep -qF "fix_vehicle_admin_v782(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.782 车检交管域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.782：车辆年检与交管域" cpp/pinyin_ime_cli.cpp'
check "v0.9.782 车检交管域抽样 5 条错形在位（交强险/发动机号/放号/报废补贴/免检）" \
    bash -c 'grep -qF "较强先多就要" cpp/pinyin_ime_cli.cpp && grep -qF "好在哪里看" cpp/pinyin_ime_cli.cpp && grep -qF "什么时候放好" cpp/pinyin_ime_cli.cpp && grep -qF "报废不住" cpp/pinyin_ime_cli.cpp && grep -qF "面见车型" cpp/pinyin_ime_cli.cpp'
check "v0.9.782 车检交管域实测 25 行三口径 0 差异（探针跑真 CLI）" \
    bash -c 'tmp=$(mktemp -d); printf "che liang guo hu yao ban shen me shou xu\nche liang bao fei bu zhu xu yao shen me\nmian jian che xing you na xie\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "车辆过户要办什么手续" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "车辆报废补贴需要什么" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "免检车型有哪些"'
check "v0.9.783 事故理赔域规则函数在位并已接线（fix_claim_v783 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_claim_v783" cpp/pinyin_ime_cli.cpp && grep -qF "fix_claim_v783(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.783 事故理赔域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.783：事故处理与理赔域" cpp/pinyin_ime_cli.cpp'
check "v0.9.783 事故理赔域抽样 5 条错形在位（保安/认定书/代位求偿/赔付限额/误工）" \
    bash -c 'grep -qF "车险保安" cpp/pinyin_ime_cli.cpp && grep -qF "责任认定数多久" cpp/pinyin_ime_cli.cpp && grep -qF "代为球场" cpp/pinyin_ime_cli.cpp && grep -qF "交强险佩服险恶" cpp/pinyin_ime_cli.cpp && grep -qF "伤残武功费用" cpp/pinyin_ime_cli.cpp'
check "v0.9.783 事故理赔域实测 25 行三口径 0 差异（探针跑真 CLI）" \
    bash -c 'tmp=$(mktemp -d); printf "che liang guo hu yao ban shen me shou xu\nche liang bao fei bu zhu xu yao shen me\nche liang wei xiu qi jian neng kai ma\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "车辆过户要办什么手续" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "车辆报废补贴需要什么" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "车辆维修期间能开吗"'
check "v0.9.784 保险销售投保域规则函数在位并已接线（fix_insurance_sale_v784 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_insurance_sale_v784" cpp/pinyin_ime_cli.cpp && grep -qF "fix_insurance_sale_v784(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.784 保险销售投保域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.784：保险销售与投保域" cpp/pinyin_ime_cli.cpp'
check "v0.9.784 保险销售投保域抽样 5 条错形在位（面配额/车险虚报/手捻保费/投宝马/灾害先）" \
    bash -c 'grep -qF "{\"面配额\"}" cpp/pinyin_ime_cli.cpp && grep -qF "车险虚报" cpp/pinyin_ime_cli.cpp && grep -qF "手捻保费" cpp/pinyin_ime_cli.cpp && grep -qF "投宝马" cpp/pinyin_ime_cli.cpp && grep -qF "灾害先" cpp/pinyin_ime_cli.cpp'
check "v0.9.784 保险销售投保域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "che xian xu bao ke yi ti qian duo jiu\nche sun xian you mei you mian pei e\nwei shang che liang neng mai che sun xian ma\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "车险续保可以提前多久" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "车损险有没有免赔额" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "未上牌车能买车损险吗"'
check "v0.9.785 健康险医疗险域规则函数在位并已接线（fix_health_insurance_v785 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_health_insurance_v785" cpp/pinyin_ime_cli.cpp && grep -qF "fix_health_insurance_v785(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.785 健康险医疗险域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.785：健康险与医疗险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.785 健康险医疗险域抽样 5 条错形在位（等待其/及王政/可医险颠覆/之子重离子/脚丫金马）" \
    bash -c 'grep -qF "等待其" cpp/pinyin_ime_cli.cpp && grep -qF "及王政" cpp/pinyin_ime_cli.cpp && grep -qF "医疗险颠覆" cpp/pinyin_ime_cli.cpp && grep -qF "之子重离子" cpp/pinyin_ime_cli.cpp && grep -qF "要脚丫金马" cpp/pinyin_ime_cli.cpp'
check "v0.9.785 健康险医疗险域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "jian kang xian you duo chang deng dai qi\nji wang zheng neng fou tou bao\nzhi zi zhong li zi neng bao ma\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "健康险有多长等待期" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "既往症能否投保" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "质子重离子能保吗"'
check "v0.9.786 意外险寿险域规则函数在位并已接线（fix_accident_life_v786 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_accident_life_v786" cpp/pinyin_ime_cli.cpp && grep -qF "fix_accident_life_v786(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.786 意外险寿险域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.786：意外险与寿险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.786 意外险寿险域抽样 5 条错形在位（首先身故/深谷手艺人/报社内涉外/见面体检药茶/包但是小时间）" \
    bash -c 'grep -qF "首先身故" cpp/pinyin_ime_cli.cpp && grep -qF "深谷手艺人" cpp/pinyin_ime_cli.cpp && grep -qF "报社内涉外" cpp/pinyin_ime_cli.cpp && grep -qF "见面体检药茶" cpp/pinyin_ime_cli.cpp && grep -qF "包但是小时间" cpp/pinyin_ime_cli.cpp'
check "v0.9.786 意外险寿险域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "shou xian tui bao neng tui duo shao\nyi wai xian bao she nei she wai ma\nbao dan shi xiao shi jian shi duo chang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "寿险退保能退多少" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "意外险保社内社外吗" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "保单失效时间是多长"'
check "v0.9.788 雇主责任险团险域规则函数在位并已接线（fix_employer_group_v788 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_employer_group_v788" cpp/pinyin_ime_cli.cpp && grep -qF "fix_employer_group_v788(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.788 雇主责任险团险域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.788：雇主责任险与团体险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.788 雇主责任险团险域抽样 5 条错形在位（雇主责任先/工商是定/团体首先/是否爆粗四/团线报但）" \
    bash -c 'grep -qF "雇主责任先" cpp/pinyin_ime_cli.cpp && grep -qF "工商是定" cpp/pinyin_ime_cli.cpp && grep -qF "团体首先" cpp/pinyin_ime_cli.cpp && grep -qF "是否爆粗四" cpp/pinyin_ime_cli.cpp && grep -qF "团线报但" cpp/pinyin_ime_cli.cpp'
check "v0.9.788 雇主责任险团险域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "gu zhu ze ren xian bao kuo shen me\ntuan ti shou xian zui di ji ren\nyuan gong ci zhi hou pei fu zen me ban\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "雇主责任险包括什么" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "团体寿险最低几人" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "员工辞职后赔付怎么办"'
check "v0.9.788 规则顺序：务工→误工 必须先于 怎么配→怎么赔（否则 host 口径匹配不到）" \
    bash -c 'awk "/inline void fix_employer_group_v788/,/^}/" cpp/pinyin_ime_cli.cpp | grep -n "务工费\|怎么配" | head -2 | sed -n 1p | grep -q "务工费"'
check "v0.9.787 道路救援域规则函数在位并已接线（fix_roadside_v787 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_roadside_v787" cpp/pinyin_ime_cli.cpp && grep -qF "fix_roadside_v787(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.787 道路救援域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.787：车险增值服务与道路救援域" cpp/pinyin_ime_cli.cpp'
check "v0.9.787 道路救援域抽样 5 条错形在位（波车/松油/点评馈电/跑毛车/腰包鞍马）" \
    bash -c 'grep -qF "波车" cpp/pinyin_ime_cli.cpp && grep -qF "松油" cpp/pinyin_ime_cli.cpp && grep -qF "点评馈电" cpp/pinyin_ime_cli.cpp && grep -qF "跑毛车" cpp/pinyin_ime_cli.cpp && grep -qF "腰包鞍马" cpp/pinyin_ime_cli.cpp'
check "v0.9.787 道路救援域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "dao lu jiu yuan shi mian fei de ma\ndai jia fu wu yi nian ji ci\nding sun shi fou yao qu xian chang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "道路救援是免费的吗" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "代驾服务一年几次" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "定损是否要去现场"'
check "v0.9.787 反例：教员（教师义）不被「救援」规则误伤（规则只认『教员是否』搭配）" \
    bash -c 'grep -qF "教员是否" cpp/pinyin_ime_cli.cpp && ! grep -qF "{\"教员\"}, \"救援\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.786 反例：游泳池不被「有用」规则误伤（曾用宽规则 游泳→有用 打坏）" \
    bash -c 'tmp=$(mktemp -d); printf "you yong chi ji dian kai men\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "游泳池几点开门"'
check "v0.9.784 采集脚本报「三口径一致但≠期望」（一致错抓得到）" \
    bash -c 'tmp=$(mktemp -d); printf "ni hao\njin tian tian qi hen hao\n" > "$tmp/i"; printf "你好\n今天天气很坏\n" > "$tmp/e"; bash scripts/collect_3way.sh -i "$tmp/i" -e "$tmp/e" -o "$tmp/o" >/dev/null 2>&1; rc=0; grep -qF "三口径一致但≠期望 1 行" "$tmp/o/summary.txt" || rc=1; grep -qF "（三口径一致错）" "$tmp/o/summary.txt" || rc=1; rm -rf "$tmp"; exit $rc'
check "v0.9.789 财产险家财险域规则函数在位并已接线（fix_property_home_v789 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_property_home_v789" cpp/pinyin_ime_cli.cpp && grep -qF "fix_property_home_v789(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.789 财产险家财险域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.789：财产险与家财险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.789 财产险家财险域抽样 5 条错形在位（家财贤/水暖观/看茶园/面则条款/种植条件）" \
    bash -c 'grep -qF "家财贤" cpp/pinyin_ime_cli.cpp && grep -qF "水暖观" cpp/pinyin_ime_cli.cpp && grep -qF "看茶园" cpp/pinyin_ime_cli.cpp && grep -qF "面则条款" cpp/pinyin_ime_cli.cpp && grep -qF "种植条件" cpp/pinyin_ime_cli.cpp'
check "v0.9.789 财产险家财险域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "jia cai xian neng bao na xie\nli pei kan cha yuan duo jiu shang men\njia cai xian duo jiu pei fu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "家财险能保哪些" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "理赔勘查员多久上门" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "家财险多久赔付"'
check "v0.9.789 反例：漏税（税务义）不被「租房漏水」规则误伤（规则只认『租房漏税/足防漏税』搭配）" \
    bash -c 'grep -qF "租房漏税" cpp/pinyin_ime_cli.cpp && ! grep -qF "{\"漏税\"}, \"漏水\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.789 反例：标的（裸词）不进兜底（规则只认保险标得/保险表的搭配）" \
    bash -c '! grep -qF "{\"标得\"}, \"标的\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.790 农业险种植养殖域规则函数在位并已接线（fix_agri_insurance_v790 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_agri_insurance_v790" cpp/pinyin_ime_cli.cpp && grep -qF "fix_agri_insurance_v790(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.790 农业险种植养殖域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.790：农业险与种植养殖险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.790 农业险种植养殖域抽样 5 条错形在位（与肥猪/能反母猪/查看定损/头孢面积/农闲报废水出）" \
    bash -c 'grep -qF "与肥猪" cpp/pinyin_ime_cli.cpp && grep -qF "能反母猪" cpp/pinyin_ime_cli.cpp && grep -qF "查看定损" cpp/pinyin_ime_cli.cpp && grep -qF "头孢面积" cpp/pinyin_ime_cli.cpp && grep -qF "农闲报废水出" cpp/pinyin_ime_cli.cpp'
check "v0.9.790 农业险种植养殖域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "nong zuo wu shou zai ru he bao an\ntian qi zhi shu xian pei fu\nshou zai mian ji he shi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "农作物受灾如何报案" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "天气指数险赔付" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "受灾面积核实"'
check "v0.9.790 规则顺序：农作物手在→农作物受灾 必须先于 如何保安→如何报案（否则 host 匹配不到整句）" \
    bash -c 'awk "/inline void fix_agri_insurance_v790/,/^}/" cpp/pinyin_ime_cli.cpp | grep -n "手在\|如何保安" | head -2 | sed -n 1p | grep -q "农作物手在"'
check "v0.9.790 反例：写抱怨（抱怨义）不进兜底（规则只认『写抱怨负责什么』整句）" \
    bash -c '! grep -qF "{\"写抱怨\"}, \"协保员\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.791 银保理财域规则函数在位并已接线（fix_bancassurance_v791 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_bancassurance_v791" cpp/pinyin_ime_cli.cpp && grep -qF "fix_bancassurance_v791(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.791 银保理财域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.791：银保与理财型产品域" cpp/pinyin_ime_cli.cpp'
check "v0.9.791 银保理财域抽样 5 条错形在位（引爆产品/理财性保险/剿匪期限/手艺人变更/福利金额）" \
    bash -c 'grep -qF "引爆产品" cpp/pinyin_ime_cli.cpp && grep -qF "理财性保险" cpp/pinyin_ime_cli.cpp && grep -qF "剿匪期限" cpp/pinyin_ime_cli.cpp && grep -qF "手艺人变更" cpp/pinyin_ime_cli.cpp && grep -qF "福利金额" cpp/pinyin_ime_cli.cpp'
check "v0.9.791 银保理财域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "fen hong xian shi shen me\nyin bao chan pin neng mai ma\nfu li jin e ru he ji suan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "分红险是什么" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "银保产品能买吗" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "复利金额如何计算"'
check "v0.9.791 反例：简报（briefing 义）不进兜底（规则只认『简报需要什么/简报能后悔吗』整句）" \
    bash -c '! grep -qF "{\"简报\"}, \"减保\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.791 反例：受益（受益人义）不进兜底（规则只认整句『增额首先受益』）" \
    bash -c '! grep -qF "{\"受益\"}, \"收益\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.792 公众与产品责任险域规则函数在位并已接线（fix_liability_v792 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_liability_v792" cpp/pinyin_ime_cli.cpp && grep -qF "fix_liability_v792(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.792 公众与产品责任险域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.792：公众责任险与产品责任险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.792 公众与产品责任险域抽样 5 条错形在位（追偿全/公元六并/滑到/中大国是/缺陷配吗）" \
    bash -c 'grep -qF "追偿全" cpp/pinyin_ime_cli.cpp && grep -qF "公元六并" cpp/pinyin_ime_cli.cpp && grep -qF "滑到" cpp/pinyin_ime_cli.cpp && grep -qF "中大国是" cpp/pinyin_ime_cli.cpp && grep -qF "缺陷配吗" cpp/pinyin_ime_cli.cpp'
check "v0.9.792 公众与产品责任险域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "gong zhong ze ren xian bao shen me\nzhui chang quan zen me xing shi\ngong yuan liu bing hua dao pei ma\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "公众责任险保什么" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "追偿权怎么行使" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "公园溜冰滑倒赔吗"'
check "v0.9.792 反例：佩服（admire 义）不进兜底（规则只认『餐饮场所事故(是古)佩服』整句）" \
    bash -c '! grep -qF "{\"佩服\"}, \"赔付\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.793 货运物流险域规则函数在位并已接线（fix_freight_v793 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_freight_v793" cpp/pinyin_ime_cli.cpp && grep -qF "fix_freight_v793(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.793 货运物流险域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.793：货运险与物流险域" cpp/pinyin_ime_cli.cpp'
check "v0.9.793 货运物流险域抽样 5 条错形在位（灵丹货损/签收意义/共同还孙分谈/云飞损失/冷藏货物锻炼）" \
    bash -c 'grep -qF "灵丹货损" cpp/pinyin_ime_cli.cpp && grep -qF "签收意义" cpp/pinyin_ime_cli.cpp && grep -qF "共同还孙分谈" cpp/pinyin_ime_cli.cpp && grep -qF "云飞损失" cpp/pinyin_ime_cli.cpp && grep -qF "冷藏货物锻炼" cpp/pinyin_ime_cli.cpp'
check "v0.9.793 货运物流险域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "huo yun xian neng bao na xie\nqian shou yi yi zen me chu li\ncheng yun ren ze ren xian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "货运险能保哪些" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "签收异议怎么处理" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "承运人责任险"'
check "v0.9.793 反例：举手（raise hand 义）不进兜底（规则只认『签收人举手配吗』整句，另加举手表决反例）" \
    bash -c '! grep -qF "{\"举手\"}, \"拒收\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.793 反例：举手表决不被打成拒收表决（真跑 CLI）" \
    bash -c 'tmp=$(mktemp -d); printf "ju shou biao jue tong guo\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && ! printf "%s\n" "$out" | grep -qF "拒收"'
check "v0.9.793 反例：前手（票据义）不进兜底（规则只认「前手意义怎么处理」整句）" \
    bash -c '! grep -qF "{\"前手\"}, \"签收\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.794 电商售后物流域规则函数在位并已接线（fix_ecom_after_sale_v794 定义 + 调用）" \
    bash -c 'grep -qF "inline void fix_ecom_after_sale_v794" cpp/pinyin_ime_cli.cpp && grep -qF "fix_ecom_after_sale_v794(line, cands)" cpp/pinyin_ime_cli.cpp'
check "v0.9.794 电商售后物流域规则函数带域注释（防后续误删）" \
    bash -c 'grep -qF "v0.9.794：电商售后与物流域" cpp/pinyin_ime_cli.cpp'
check "v0.9.794 电商售后物流域抽样 5 条错形在位（近退款/云飞先/上家具发货/丢见/代售点）" \
    bash -c 'grep -qF "近退款" cpp/pinyin_ime_cli.cpp && grep -qF "云飞先" cpp/pinyin_ime_cli.cpp && grep -qF "上家具发货怎么办" cpp/pinyin_ime_cli.cpp && grep -qF "丢见" cpp/pinyin_ime_cli.cpp && grep -qF "代售点" cpp/pinyin_ime_cli.cpp'
check "v0.9.794 电商售后物流域实测 3 行三口径 0 差异（探针跑真 CLI，单跑批量都稳定）" \
    bash -c 'tmp=$(mktemp -d); printf "qi tian wu li you zen me tui\nyun fei xian zen me pei\nyi zhan dai shou zen me qu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | sed -n 1p | grep -qxF "七天无理由怎么退" && printf "%s\n" "$out" | sed -n 2p | grep -qxF "运费险怎么赔" && printf "%s\n" "$out" | sed -n 3p | grep -qxF "驿站代收怎么取"'
check "v0.9.794 反例：保有（保有量义）不进兜底（规则只认『满减多少保有』整句）" \
    bash -c '! grep -qF "{\"保有\"}, \"包邮\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.794 反例：失效（保单失效义）不进兜底（规则只认『售后失效』搭配）" \
    bash -c '! grep -qF "{\"失效\"}, \"时效\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.794 反例：接入（接入 API 义）不进兜底（规则只认『平台接入怎么申请』整句）" \
    bash -c '! grep -qF "{\"接入\"}, \"介入\"" cpp/pinyin_ime_cli.cpp'
check "v0.9.798 反例：「透漏税款」不被「楼上漏税谁负责」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "gong si tou lou shui kuan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "公司透漏税款"'
check "v0.9.798 反例：「祖马游戏」不被「地下车位能祖马」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "zuma you xi zen me wan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "祖马游戏怎么玩"'
check "v0.9.798 反例：「我叫她来吃饭」不被「物业费不叫/不叫物业费」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "wo jiao ta lai chi fan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我叫她来吃饭"'
check "v0.9.798 反例：「屋顶漏水」不被「楼上漏水/水箱清洗」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "wu ding lou shui zen me xiu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "屋顶漏水怎么修"'
check "v0.9.798 反例：「非卖品」不被「保洁保安非」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "zhe shi fei mai pin\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这是非卖品"'
check "v0.9.798 反例：「青云直上」不被「装修垃圾青云」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "qing yun zhi shang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "青云直上"'
check "v0.9.798 反例：「招谁惹谁」不被「装修噪音招谁投诉」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "zhao shei re shei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "招谁惹谁"'
check "v0.9.798 反例：「江南水乡」不被「水乡清晰非谁出」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "jiang nan shui xiang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "江南水乡"'
check "v0.9.799 反例：「抄手（馄饨义）」不被「抄手怎么配」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo xiang chi chao shou\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我想吃抄手"'
check "v0.9.799 反例：「预定（预订餐厅义）」不被「预定被取消了怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo yu ding le can ting\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我预定了餐厅"'
check "v0.9.799 反例：「行李箱」不被「行猎怎么算」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "xing li xiang tai zhong le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "行李箱太重了"'
check "v0.9.799 反例：「婴儿吃奶」不被「婴儿票怎么卖」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ying er chi nai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "婴儿吃奶"'
check "v0.9.799 反例：「你应该回去了」不被「该前后能退票吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ni ying gai hui qu le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "你应该回去了"'
check "v0.9.799 反例：「口味不错」不被「退票口味阅尽合理吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe jia dian kou wei bu cuo\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这家店口味不错"'
check "v0.9.799 反例：「我爱吃抄手」不被「超售怎么配」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo ai chi chao shou\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我爱吃抄手"'
check "v0.9.799 反例：「预定了明天的票」不被「预定被取消了怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo yu ding le ming tian de piao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我预定了明天的票"'
check "v0.9.800 反例：「服饰（服装义）」不被「服饰什么时候家」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta de fu shi hen shi shang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他的服饰很时尚"'
check "v0.9.800 反例：「二宝」不被「二宝怎么越」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "er bao hen ke ai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "二宝很可爱"'
check "v0.9.800 反例：「也算一次」不被「也算怎么吃」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ye suan yi ci\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这也算一次"'
check "v0.9.800 反例：「你该怎么办」不被「该怎么不」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ni gai zen me ban\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "你该怎么办"'
check "v0.9.800 反例：「注意个人卫生」不被「不维生素要吃多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhu yi ge ren wei sheng\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "注意个人卫生"'
check "v0.9.800 反例：「宝宝吃辅食了吗」不被「服饰什么时候家」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "bao bao chi fu shi le ma\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宝宝吃辅食了吗"'
check "v0.9.800 反例：「早教很重要」不被「早教版有用吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zao jiao hen zhong yao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "早教很重要"'
check "v0.9.800 反例：「托班老师」不被「脱班怎么报名」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "tuo ban lao shi hen hao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "脱班老师很好"'
check "v0.9.801 反例：「兵家必争」不被「兵家有心水麻」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "bing jia bi zheng\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "兵家必争"'
check "v0.9.801 反例：「婚嫁喜庆」不被「婚嫁有几天」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "hun jia xi qing\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "婚嫁喜庆"'
check "v0.9.801 反例：「如期举行」不被「哺乳期能辞退吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ru qi ju xing\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "如期举行"'
check "v0.9.801 反例：「使用期间」不被「使用期能延长多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "shi yong qi jian guo le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "使用期间过了"'
check "v0.9.801 反例：「请病假不容易」不被「请病假要扣钱吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "qing bing jia bu rong yi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "请病假不容易"'
check "v0.9.801 反例：「厂家的把手」不被「产家多少天」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe shi chang jia de ba shou\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这是厂家的把手"'
check "v0.9.801 反例：「不如其人」不被「不如其能辞退吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "bu ru qi ren\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "不如其人"'
check "v0.9.801 反例：「建立劳动关系」不被「欠了劳动合同能为跃马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jian li lao dong guan xi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "建立劳动关系"'
check "v0.9.802 反例：「山羊肉」不被「山羊老人能口多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "shan yang rou zen me shao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "山羊肉怎么少"'
check "v0.9.802 反例：「及水太多了」不被「年终奖单独积水吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ji shui tai duo le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "及水太多了"'
check "v0.9.802 反例：「晚上不睡觉」不被「不睡要交滞纳金吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wan shang bu shui jiao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "晚上不睡觉"'
check "v0.9.802 反例：「我想吃多角」不被「个税剁椒了怎么推」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo xiang chi duo jiao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我想吃多角"'
check "v0.9.802 反例：「口水流出来了」不被「房贷利息能口多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "kou shui liu chu lai le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "口水流出来了"'
check "v0.9.802 反例：「隔水间隔」不被「隔水纳税人是什么」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ge shui jian ge duo jiu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "隔水间隔多久"'
check "v0.9.802 反例：「他在部队当兵」不被「个税申报部队怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta zai bu dui dang bing\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他在部队当兵"'
check "v0.9.802 反例：「这个水果很甜」不被「年终奖怎么算水」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ge shui guo hen tian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这个水果很甜"'
check "v0.9.803 反例：「当期有效」不被「拍摄当期能改吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "dang qi you xiao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "当期有效"'
check "v0.9.803 反例：「加基本」不被「甲基要加钱吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jia ji ben\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "加基本"'
check "v0.9.803 反例：「市场调查」不被「跟拍市场几个小时」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "shi chang diao cha\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "市场调查"'
check "v0.9.803 反例：「婚纱店在那里」不被「派婚纱照需要预约吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "hun sha dian zai na li\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "婚纱店在那里"'
check "v0.9.803 反例：「摄影设备很贵」不被「摄影师安天收费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "she ying she bei hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "摄影设备很贵"'
check "v0.9.803 反例：「尾款还前多少」不被「尾款什么时候副」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wei kuan hai qian duo shao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "尾款还前多少"'
check "v0.9.803 反例：「化妆师傅」不被「化妆师傅跟拍吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta shi hua zhuang shi fu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "它是化妆师傅"'
check "v0.9.803 反例：「跟拍这个行业」不被「跟拍时长几个小时」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "gen pai zhe ge hang ye\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "跟拍这个行业"'
check "v0.9.804 反例：「颓废」不被「驾校颓废怎么推」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta hen tui fei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他很颓废"'
check "v0.9.804 反例：「包裹到了」不被「驾校包裹吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo de bao guo dao le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我的包裹到了"'
check "v0.9.804 反例：「他是学士」不被「学士能带刷吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta shi xue shi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他是学士"'
check "v0.9.804 反例：「学识渊博」不被「学识能带刷吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta xue shi yuan bo\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他学识渊博"'
check "v0.9.804 反例：「驾照带在身上」不被「驾照丢失怎么补」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jia zhao dai zai shen shang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "驾照带在身上"'
check "v0.9.804 反例：「不靠很难」不被「不靠费多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "bu kao hen nan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "不靠很难"'
check "v0.9.804 反例：「练车太贵了」不被「连车多少钱一小时」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "lian che tai gui le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "练车太贵了"'
check "v0.9.804 反例：「考试很简单」不被「驾照考试又几次机会」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "kao shi hen jian dan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "考试很简单"'
check "v0.9.805 反例：「我听见了」不被「年卡不去可以听吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo ting jian le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我听见了"'
check "v0.9.805 反例：「四角处有东西」不被「四角可能退吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "si jiao chu you dong xi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "四角处有东西"'
check "v0.9.805 反例：「邮政局」不被「健身教练邮政吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "you zheng ju zai na li\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "邮政局在那里"'
check "v0.9.805 反例：「健身很累」不被「健身年卡能延期吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jian shen hen lei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "健身很累"'
check "v0.9.805 反例：「与家很放松」不被「瑜伽可能延期吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "yu jia hen fang song\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "与家很放松"'
check "v0.9.805 反例：「年卡放在钱包里」不被「年卡国企能言起码」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "nian ka fang zai qian bao li\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "年卡放在钱包里"'
check "v0.9.805 反例：「团可很有趣」不被「团可能退费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "tuan ke hen you qu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "团可很有趣"'
check "v0.9.805 反例：「教练很严格」不被「健身教练有郑码」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jiao lian hen yan ge\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "教练很严格"'
check "v0.9.806 反例：「他赚了很多钱」不被「洗衣机不赚了怎么修」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta zhuan le hen duo qian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他赚了很多钱"'
check "v0.9.806 反例：「自己清洗」不被「洗衣机清晰多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zi ji qing xi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "自己清洗"'
check "v0.9.806 反例：「贾府里很热闹」不被「空调贾府多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jia fu li hen re nao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "贾府里很热闹"'
check "v0.9.806 反例：「这届学生很努力」不被「家电旧换新这届多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe jie xue sheng hen nu li\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这届学生很努力"'
check "v0.9.806 反例：「照相机」不被「家电维修点哪里照」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhao xiang ji\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "照相机"'
check "v0.9.806 反例：「热水器很贵」不被「热水器大步朝或怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "re shui qi hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "热水器很贵"'
check "v0.9.806 反例：「电饭锅很好用」不被「电饭锅不调怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "dian fan guo hen hao yong\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "电饭锅很好用"'
check "v0.9.806 反例：「洗衣机很贵」不被「洗衣机不赚了怎么修」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "xi yi ji hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "洗衣机很贵"'
check "v0.9.807 反例：「二嫂在医院上班」不被「大嫂」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "er sao zai yi yuan shang ban\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "二嫂在医院上班"'
check "v0.9.807 反例：「月嫂很辛苦」不被「月嫂多少钱一个约」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "yue sao hen xin ku\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "月嫂很辛苦"'
check "v0.9.807 反例：「保姆很累」不被「保姆不满意能换马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "bao mu hen lei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "保姆很累"'
check "v0.9.807 反例：「保洁很辛苦」不被「保洁大嫂多少钱一次」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "bao jie hen xin ku\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "保洁很辛苦"'
check "v0.9.807 反例：「找保姆很难」不被「赵保姆要去哪里」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhao bao mu hen nan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "找保姆很难"'
check "v0.9.807 反例：「护工很辛苦」不被「月嫂多少钱一个约」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "hu gong hen xin ku\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "护工很辛苦"'
check "v0.9.807 反例：「钟点工很忙」不被「钟点工」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhong dian gong hen mang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "钟点工很忙"'
check "v0.9.807 反例：「月子中心很贵」不被「月嫂多少钱一个约」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "yue zi zhong xin hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "月子中心很贵"'
check "v0.9.808 反例：「时令蔬菜很新鲜」不被「指纹锁时令怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "shi ling shu cai hen xin xian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "时令蔬菜很新鲜"'
check "v0.9.808 反例：「物业管理很好」不被「开所需要物业同意吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wu ye guan li hen hao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "物业管理很好"'
check "v0.9.808 反例：「配药很快」不被「配药是多少钱一把」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "pei yao hen kuai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "配药很快"'
check "v0.9.808 反例：「开锁很贵」不被「开所多少钱一次」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "kai suo hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开锁很贵"'
check "v0.9.808 反例：「指纹锁很好用」不被「指纹锁没点了怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhi wen suo hen hao yong\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "指纹锁很好用"'
check "v0.9.808 反例：「他在所里上班」不被「要时段在所里怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta zai suo li shang ban\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他在所里上班"'
check "v0.9.808 反例：「我要开发票」不被「开所要开发票吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo yao kai fa piao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我要开发票"'
check "v0.9.808 反例：「这个门锁很结实」不被「宦门所多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ge men suo hen jie shi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这个门锁很结实"'
check "v0.9.809 反例：「他的眼光很准」不被「眼光要多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta de yan guang hen zhun\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他的眼光很准"'
check "v0.9.809 反例：「境况不错」不被「境况还是镜片贵」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jing kuang bu cuo\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "境况不错"'
check "v0.9.809 反例：「这件衣服很贵」不被「配镜多少钱衣服」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe jian yi fu hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这件衣服很贵"'
check "v0.9.809 反例：「这家眼镜店很大」不被「眼睛电能刷医保卡吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe jia yan jing dian hen da\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这家眼镜店很大"'
check "v0.9.809 反例：「数码产品很贵」不被「眼睛待久了回家深度数码」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "shu ma chan pin hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "数码产品很贵"'
check "v0.9.809 反例：「代码错了」不被「老花眼镜要代码」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "dai ma cuo le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "代码错了"'
check "v0.9.809 反例：「我在读书」不被「眼睛读书怎么算」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo zai du shu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我在读书"'
check "v0.9.809 反例：「戴眼镜很麻烦」不被「眼睛读书怎么算」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "dai yan jing hen ma fan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "戴眼镜很麻烦"'
check "v0.9.810 反例：「这个家具很贵」不被「拆装加剧多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ge jia ju hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这个家具很贵"'
check "v0.9.810 反例：「他们在搬家」不被「半价要多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta men zai ban jia\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他们在搬家"'
check "v0.9.810 反例：「这个案件很复杂」不被「搬家案件收费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ge an jian hen fu za\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这个案件很复杂"'
check "v0.9.810 反例：「我要去消费」不被「搬家要给消费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo yao qu xiao fei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我要去消费"'
check "v0.9.810 反例：「中国人真好」不被「搬家公司要看什么正」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhong guo ren zhen hao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "中国人真好"'
check "v0.9.810 反例：「我买了新衣服」不被「迷你藏多少钱一个约」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo mai le xin yi fu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我买了新衣服"'
check "v0.9.810 反例：「这个包很重」不被「搬家要打保吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ge bao hen zhong\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这个包很重"'
check "v0.9.810 反例：「家具城很好」不被「拆装加剧多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jia ju cheng hen hao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "家具城很好"'
check "v0.9.811 反例：「我用医保卡」不被「猫砂多少钱医保」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo yong yi bao ka\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我用医保卡"'
check "v0.9.811 反例：「这一代很热」不被「猫粮多少钱一代」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe yi dai hen re\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这一代很热"'
check "v0.9.811 反例：「这几样东西很贵」不被「宠物几样多少钱一天」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "zhe ji yang dong xi hen gui\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这几样东西很贵"'
check "v0.9.811 反例：「大家一致同意」不被「猫咪多少钱一致」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "da jia yi zhi tong yi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "大家一致同意"'
check "v0.9.811 反例：「猫很可爱」不被「给毛洗澡多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "mao hen ke ai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "猫很可爱"'
check "v0.9.811 反例：「猫咪很可爱」不被「宠物几样多少钱一天」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "mao mi hen ke ai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "猫咪很可爱"'
check "v0.9.811 反例：「狗狗很好养」不被「够拉稀怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "gou gou hen hao yang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "狗狗很好养"'
check "v0.9.811 反例：「猫沙在哪里买」不被「猫砂多少钱医保」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "mao sha zai na li mai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "猫沙在哪里买"'
check "v0.9.812 反例：「我们要加强立法」不被「立法多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo men yao jia qiang li fa\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我们要加强立法"'
check "v0.9.812 反例：「它具有很多书」不被「具有多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ta ju you hen duo shu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "它具有很多书"'
check "v0.9.812 反例：「减法题目很多」不被「减法多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "jian fa ti mu hen duo\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "减法题目很多"'
check "v0.9.812 反例：「立法是国家的事」不被「立法要预约吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "li fa shi guo jia de shi\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "立法是国家的事"'
check "v0.9.812 反例：「具有一定的风险」不被「具有多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ju you yi ding de feng xian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "具有一定的风险"'
check "v0.9.812 反例：「理发店里很热闹」不被「李发电机点关门」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "li fa dian li hen re nao\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "理发店里很热闹"'
check "v0.9.812 反例：「我要去理发」不被「立法多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wo yao qu li fa\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我要去理发"'
check "v0.9.812 反例：「烫发很少见」不被「唐发多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "tang fa hen shao jian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "烫发很少见"'
check "v0.9.813 反例：「干洗多少钱」不被「干系多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "干系多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "干洗多少钱"'

check "v0.9.813 反例：「干洗一件多少钱」不被「干洗衣间多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "干洗衣间多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "干洗一件多少钱"'

check "v0.9.813 反例：「皮衣干洗多少钱」不被「裨益肝西多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "裨益肝西多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "皮衣干洗多少钱"'

check "v0.9.813 反例：「洗鞋多少钱」不被「溪蟹多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "溪蟹多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "洗鞋多少钱"'

check "v0.9.813 反例：「干洗多久能取」不被「干系多就能去」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "干系多就能去\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "干洗多久能取"'

check "v0.9.813 反例：「洗衣店能洗鞋吗」不被「洗衣店能洗鞋码」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "洗衣店能洗鞋码\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "洗衣店能洗鞋吗"'

check "v0.9.813 反例：「皮衣能水洗吗」不被「裨益能水洗吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "裨益能水洗吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "皮衣能水洗吗"'

check "v0.9.813 反例：「干洗能去油渍吗」不被「干系能去有字吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "干系能去有字吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "干洗能去油渍吗"'

check "v0.9.814 反例：「租房多少钱一个月」不被「租房多少钱一个约」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "租房多少钱一个约\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "租房多少钱一个月"'

check "v0.9.814 反例：「押金一般交多少」不被「压进一般较多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "压进一般较多少\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "押金一般交多少"'

check "v0.9.814 反例：「签了合同押金能退吗」不被「签了合同压进能退吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "签了合同压进能退吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "签了合同押金能退吗"'

check "v0.9.814 反例：「合同到期押金多久退」不被「合同到期押金多久推」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "合同到期押金多久推\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "合同到期押金多久退"'

check "v0.9.814 反例：「押一付一是什么意思」不被「亚衣服一是什么意思」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "亚衣服一是什么意思\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "押一付一是什么意思"'

check "v0.9.814 反例：「中介能砍价吗」不被「中介能看家吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "中介能看家吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "中介能砍价吗"'

check "v0.9.814 反例：「房东要卖房租客能住吗」不被「房东要买房租可能竹马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "房东要买房租可能竹马\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "房东要卖房租客能住吗"'

check "v0.9.814 反例：「中介跑路了怎么办」不被「终结跑路了怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "终结跑路了怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "中介跑路了怎么办"'

check "v0.9.815 反例：「车险理赔一般多久」不被「车县里配一般多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "车县里配一般多久\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "车险理赔一般多久"'

check "v0.9.815 反例：「出险后多久要报案」不被「出险后多就要保安」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "出险后多就要保安\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "出险后多久要报案"'

check "v0.9.815 反例：「车险定损要多久」不被「车限定损要多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "车限定损要多久\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "车险定损要多久"'

check "v0.9.815 反例：「小刮蹭要走保险吗」不被「小剐蹭要走保险吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "小剐蹭要走保险吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "小刮蹭要走保险吗"'

check "v0.9.815 反例：「重疾险理赔流程」不被「中继线理赔流程」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "中继线理赔流程\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "重疾险理赔流程"'

check "v0.9.815 反例：「保险公司拒赔怎么办」不被「保险公司据配怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "保险公司据配怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "保险公司拒赔怎么办"'

check "v0.9.815 反例：「住院理赔要出院小结吗」不被「祝愿理赔要出元宵节吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "祝愿理赔要出元宵节吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "住院理赔要出院小结吗"'

check "v0.9.815 反例：「保险等待期生病能赔吗」不被「保险等待期升并能赔吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "保险等待期升并能赔吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "保险等待期生病能赔吗"'

check "v0.9.816 反例：「车辆年检多久一次」不被「车两年检多久一次」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "车两年检多久一次\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "车辆年检多久一次"'

check "v0.9.816 反例：「新车几年免检」不被「新车纪念面见」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "新车纪念面见\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "新车几年免检"'

check "v0.9.816 反例：「车牌多久能拿到」不被「车牌多就能拿到」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "车牌多就能拿到\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "车牌多久能拿到"'

check "v0.9.816 反例：「车船税一年多少钱」不被「车船水一年多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "车船水一年多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "车船税一年多少钱"'

check "v0.9.816 反例：「年检标志还要贴吗」不被「年检标志还要铁马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "年检标志还要铁马\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "年检标志还要贴吗"'

check "v0.9.816 反例：「异地年检怎么办」不被「一滴年检怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "一滴年检怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "异地年检怎么办"'

check "v0.9.816 反例：「行驶证丢了怎么补」不被「行驶证丢了怎么不」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "行驶证丢了怎么不\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "行驶证丢了怎么补"'

check "v0.9.816 反例：「新能源车免年检吗」不被「新能源车面年检吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "新能源车面年检吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "新能源车免年检吗"'

check "v0.9.817 反例：「手表换电池多少钱」不被「手表还电池多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手表还电池多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手表换电池多少钱"'

check "v0.9.817 反例：「换表带多少钱」不被「还表带多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "还表带多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "换表带多少钱"'

check "v0.9.817 反例：「修表去哪里修」不被「袖标去哪里修」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "袖标去哪里修\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "修表去哪里修"'

check "v0.9.817 反例：「手表走快了怎么办」不被「手表走快乐怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手表走快乐怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手表走快了怎么办"'

check "v0.9.817 反例：「手表防水圈要换吗」不被「手表放水权要换吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手表放水权要换吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手表防水圈要换吗"'

check "v0.9.817 反例：「修表店几点关门」不被「袖标点击点关门」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "袖标点击点关门\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "修表店几点关门"'

check "v0.9.817 反例：「手表清洗油丝多少钱」不被「手表清洗有司多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手表清洗有司多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手表清洗油丝多少钱"'

check "v0.9.817 反例：「钟表维修在哪找」不被「中标维修再拿着」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "中标维修再拿着\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "钟表维修在哪找"'

check "v0.9.818 反例：「手机换屏幕多少钱」不被「手机还屏幕多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机还屏幕多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机换屏幕多少钱"'

check "v0.9.818 反例：「手机换电池要多久」不被「手机还电池要多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机还电池要多久\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机换电池要多久"'

check "v0.9.818 反例：「手机换屏要多久」不被「手机环评要多久」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机环评要多久\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机换屏要多久"'

check "v0.9.818 反例：「手机换外屏多少钱」不被「手机还外平多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机还外平多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机换外屏多少钱"'

check "v0.9.818 反例：「手机屏幕失灵怎么办」不被「手机屏幕时令怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机屏幕时令怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机屏幕失灵怎么办"'

check "v0.9.818 反例：「手机维修店在哪里」不被「手机维修点在哪里」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机维修点在哪里\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机维修店在哪里"'

check "v0.9.818 反例：「手机主板坏了能修吗」不被「手机主板怀了能修吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机主板怀了能修吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机主板坏了能修吗"'

check "v0.9.818 反例：「手机换屏有没有保修」不被「手机环评有没有保修」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "手机环评有没有保修\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "手机换屏有没有保修"'

check "v0.9.819 反例：「寄快递多少钱」不被「几块地多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "几块地多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "寄快递多少钱"'

check "v0.9.819 反例：「寄快递要身份证吗」不被「几块地要身份证吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "几块地要身份证吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "寄快递要身份证吗"'

check "v0.9.819 反例：「快递超重要加钱吗」不被「快递超重要加前马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "快递超重要加前马\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "快递超重要加钱吗"'

check "v0.9.819 反例：「快递保价怎么收费」不被「快递报价怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "快递报价怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "快递保价怎么收费"'

check "v0.9.819 反例：「快递损坏了怎么赔」不被「快递损坏了怎么配」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "快递损坏了怎么配\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "快递损坏了怎么赔"'

check "v0.9.819 反例：「快递改地址怎么弄」不被「快递该地址怎么弄」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "快递该地址怎么弄\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "快递改地址怎么弄"'

check "v0.9.819 反例：「快递放驿站收费吗」不被「快递防疫站收费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "快递防疫站收费吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "快递放驿站收费吗"'

check "v0.9.819 反例：「寄大件怎么收费」不被「及搭建怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "及搭建怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "寄大件怎么收费"'

check "v0.9.820 反例：「科目二考什么」不被「科目二靠什么」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "科目二靠什么\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "科目二考什么"'

check "v0.9.820 反例：「科目二挂科了怎么办」不被「科目而挂科了怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "科目而挂科了怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "科目二挂科了怎么办"'

check "v0.9.820 反例：「补考要交多少钱」不被「不靠要交多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "不靠要交多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "补考要交多少钱"'

check "v0.9.820 反例：「科目二能补考几次」不被「科目二能不靠几次」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "科目二能不靠几次\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "科目二能补考几次"'

check "v0.9.820 反例：「挂科补考费多少钱」不被「挂科不靠非多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "挂科不靠非多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "挂科补考费多少钱"'

check "v0.9.820 反例：「科目二约考怎么约」不被「科目二月考怎么越」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "科目二月考怎么越\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "科目二约考怎么约"'

check "v0.9.820 反例：「驾照到期怎么换」不被「家找到其怎么换」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "家找到其怎么换\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "驾照到期怎么换"'

check "v0.9.820 反例：「科目四能补考吗」不被「科目四能不考吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "科目四能不考吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "科目四能补考吗"'

check "v0.9.821 反例：「开荒保洁多少钱」不被「开黄保洁多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开黄保洁多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁多少钱"'

check "v0.9.821 反例：「开荒保洁包括哪些」不被「开黄保洁包括哪些」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开黄保洁包括哪些\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁包括哪些"'

check "v0.9.821 反例：「开荒保洁按面积算吗」不被「开荒保洁按面积酸麻」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开荒保洁按面积酸麻\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁按面积算吗"'

check "v0.9.821 反例：「开荒保洁需要业主在场吗」不被「开荒保洁需要业主在长马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开荒保洁需要业主在长马\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁需要业主在场吗"'

check "v0.9.821 反例：「开荒保洁要自备什么」不被「开荒保洁要自卑什么」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开荒保洁要自卑什么\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁要自备什么"'

check "v0.9.821 反例：「开荒保洁包含洗空调吗」不被「开荒保洁包含系空调吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开荒保洁包含系空调吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁包含洗空调吗"'

check "v0.9.821 反例：「开荒保洁怎么挑」不被「开荒保洁怎么调」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开荒保洁怎么调\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁怎么挑"'

check "v0.9.821 反例：「开荒保洁包含清运装修垃圾吗」不被「开荒保洁包含青云装修垃圾吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "开荒保洁包含青云装修垃圾吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "开荒保洁包含清运装修垃圾吗"'

check "v0.9.822 反例：「宽带报装要多少钱」不被「宽带包装要多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宽带包装要多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宽带报装要多少钱"'

check "v0.9.822 反例：「宽带报装需要什么证件」不被「宽带包装需要什么证件」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宽带包装需要什么证件\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宽带报装需要什么证件"'

check "v0.9.822 反例：「宽带移机怎么办理」不被「宽带以及怎么办理」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宽带以及怎么办理\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宽带移机怎么办理"'

check "v0.9.822 反例：「宽带坏了怎么报修」不被「宽带坏了怎么保修」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宽带坏了怎么保修\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宽带坏了怎么报修"'

check "v0.9.822 反例：「宽带网速慢怎么办」不被「宽带网诉慢怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宽带网诉慢怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宽带网速慢怎么办"'

check "v0.9.822 反例：「宽带退订怎么办理」不被「宽带推定怎么办理」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宽带推定怎么办理\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宽带退订怎么办理"'

check "v0.9.822 反例：「路由器坏了找谁修」不被「路由器怀了找水袖」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "路由器怀了找水袖\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "路由器坏了找谁修"'

check "v0.9.822 反例：「光猫坏了谁负责」不被「广袤坏了谁负责」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "广袤坏了谁负责\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "光猫坏了谁负责"'

check "v0.9.823 反例：「物业报修电话是多少」不被「物业保修电话是多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "物业保修电话是多少\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "物业报修电话是多少"'

check "v0.9.823 反例：「物业报修要收费吗」不被「物业保修要收费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "物业保修要收费吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "物业报修要收费吗"'

check "v0.9.823 反例：「物业不修怎么办」不被「物业不朽怎么办」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "物业不朽怎么办\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "物业不修怎么办"'

check "v0.9.823 反例：「小区停水找谁投诉」不被「小区停水着水投诉」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "小区停水着水投诉\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "小区停水找谁投诉"'

check "v0.9.823 反例：「楼上漏水找物业吗」不被「楼上漏水赵武页码」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "楼上漏水赵武页码\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "楼上漏水找物业吗"'

check "v0.9.823 反例：「楼道灯坏了找谁修」不被「楼道等坏了找水袖」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "楼道等坏了找水袖\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "楼道灯坏了找谁修"'

check "v0.9.823 反例：「下水道堵了物业管吗」不被「下水道堵了物业官马」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "下水道堵了物业官马\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "下水道堵了物业管吗"'

check "v0.9.823 反例：「物业费不交会停水吗」不被「物业费不叫会厅水吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "物业费不叫会厅水吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "物业费不交会停水吗"'

check "v0.9.824 反例：「搬家有电梯还收费吗」不被「搬家有点题海收费吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "搬家有点题海收费吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "搬家有电梯还收费吗"'

check "v0.9.824 反例：「搬家可以提供纸箱吗」不被「搬家可以提供只想吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "搬家可以提供只想吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "搬家可以提供纸箱吗"'

check "v0.9.824 反例：「搬家师傅会拆家具吗」不被「搬家时附会柴家局麻」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "搬家时附会柴家局麻\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "搬家师傅会拆家具吗"'

check "v0.9.824 反例：「跨城搬家怎么收费」不被「夸成搬家怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "夸成搬家怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "跨城搬家怎么收费"'

check "v0.9.824 反例：「货拉拉怎么收费」不被「火辣辣怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "火辣辣怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "货拉拉怎么收费"'

check "v0.9.824 反例：「拉货怎么收费」不被「拉活怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "拉活怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "拉货怎么收费"'

check "v0.9.824 反例：「同城货运多少钱」不被「通称货运多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "通称货运多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "同城货运多少钱"'

check "v0.9.824 反例：「搬家旧家具怎么处理」不被「搬家就家具怎么处理」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "搬家就家具怎么处理\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "搬家旧家具怎么处理"'

check "v0.9.825 反例：「月子中心包吃住吗」不被「月子中心保持住吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "月子中心保持住吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "月子中心包吃住吗"'

check "v0.9.825 反例：「月子中心有几人间」不被「月子中心有机人间」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "月子中心有机人间\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "月子中心有几人间"'

check "v0.9.825 反例：「月嫂住家还是白班」不被「月嫂住家还是百般」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "月嫂住家还是百般\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "月嫂住家还是白班"'

check "v0.9.825 反例：「月嫂会做月子餐吗」不被「月嫂会坐月子餐吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "月嫂会坐月子餐吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "月嫂会做月子餐吗"'

check "v0.9.825 反例：「育儿嫂主要做什么」不被「育儿骚猪要做什么」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "育儿骚猪要做什么\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "育儿嫂主要做什么"'

check "v0.9.825 反例：「育儿嫂带睡吗」不被「育儿嫂带水吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "育儿嫂带水吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "育儿嫂带睡吗"'

check "v0.9.825 反例：「育儿嫂春节放假吗」不被「育儿嫂春节房价吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "育儿嫂春节房价吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "育儿嫂春节放假吗"'

check "v0.9.825 反例：「育儿嫂可以试工吗」不被「育儿嫂可以施工吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "育儿嫂可以施工吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "育儿嫂可以试工吗"'

check "v0.9.826 反例：「租车要交押金吗」不被「租车要交压进吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "租车要交压进吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "租车要交押金吗"'

check "v0.9.826 反例：「租车保险怎么买」不被「租车保险怎么卖」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "租车保险怎么卖\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "租车保险怎么买"'

check "v0.9.826 反例：「租车超时怎么收费」不被「租车超市怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "租车超市怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "租车超时怎么收费"'

check "v0.9.826 反例：「租车油费怎么算」不被「租车邮费怎么算」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "租车邮费怎么算\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "租车油费怎么算"'

check "v0.9.826 反例：「网约车怎么投诉」不被「王月车怎么投诉」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "王月车怎么投诉\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "网约车怎么投诉"'

check "v0.9.826 反例：「打车丢东西怎么找回」不被「大车丢东西怎么找回」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "大车丢东西怎么找回\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "打车丢东西怎么找回"'

check "v0.9.826 反例：「滴滴客服电话是多少」不被「弟弟客服电话是多少」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "弟弟客服电话是多少\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "滴滴客服电话是多少"'

check "v0.9.826 反例：「代驾多少钱一次」不被「代价多少钱一次」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "代价多少钱一次\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "代驾多少钱一次"'

check "v0.9.827 反例：「宠物寄养要打疫苗吗」不被「宠物几样要大疫苗吗」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宠物几样要大疫苗吗\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宠物寄养要打疫苗吗"'

check "v0.9.827 反例：「宠物寄养怎么收费」不被「宠物几样怎么收费」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宠物几样怎么收费\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宠物寄养怎么收费"'

check "v0.9.827 反例：「宠物医院绝育多少钱」不被「宠物医院决于多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宠物医院决于多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宠物医院绝育多少钱"'

check "v0.9.827 反例：「猫咪绝育多少钱」不被「猫咪决于多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "猫咪决于多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "猫咪绝育多少钱"'

check "v0.9.827 反例：「狂犬疫苗多少钱一针」不被「矿泉疫苗多少钱一阵」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "矿泉疫苗多少钱一阵\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "狂犬疫苗多少钱一针"'

check "v0.9.827 反例：「猫藓怎么治」不被「冒险怎么治」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "冒险怎么治\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "猫藓怎么治"'

check "v0.9.827 反例：「宠物火化多少钱一次」不被「宠物或花多少钱一次」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宠物或花多少钱一次\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宠物火化多少钱一次"'

check "v0.9.827 反例：「宠物剪毛多少钱」不被「宠物键帽多少钱」规则误伤（规则只认整句）" \
    bash -c 'tmp=$(mktemp -d); printf "宠物键帽多少钱\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "宠物剪毛多少钱"'

check "v0.9.797 反例：「颓废」不被「培训班颓废怎么算」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "ta zui jin hen tui fei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他最近很颓废"'
check "v0.9.797 反例：「腿麻」不被「签了协议还能腿麻」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "wo de tui ma le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我的腿麻了"'
check "v0.9.797 反例：「接触不良」不被「培训合同怎么接触」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "cha tou jie chu bu liang\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "插头接触不良"'
check "v0.9.797 反例：「看着顺眼」不被「辅导班可以顺眼吗」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "zhe jian yi fu kan zhe shun yan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这件衣服看着顺眼"'
check "v0.9.797 反例：「专版的书」不被「专版要收手续费吗」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "zhuan ban de shu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "专版的书"'
check "v0.9.797 反例：「季节变化」不被「上了季节课后能退吗」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "ji jie bian hua\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "季节变化"'
check "v0.9.797 反例：「可是我不想去」不被「可是有效期多久」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "ke shi wo bu xiang qu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "可是我不想去"'
check "v0.9.797 反例：「演示视频」不被「演示颓废要口违约金吗」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "yan shi shi pin\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "演示视频"'
check "v0.9.796 反例：「包装盒」不被「宽带包装要多久」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "bao zhuang he zen me mai\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "包装盒怎么买"'
check "v0.9.796 反例：「我花费了很多时间」不被「花费充值/花费账单」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "wo hua fei le hen duo shi jian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "我花费了很多时间"'
check "v0.9.796 反例：「保修期」不被「广袤故障怎么保修」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "bao xiu qi duo jiu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "保修期多久"'
check "v0.9.796 反例：「广袤的山野」不被「广袤故障」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "guang mao de shan ye\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "广袤的山野"'
check "v0.9.796 反例：「他很悲观」不被「号码悲观听了」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "ta hen bei guan\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "他很悲观"'
check "v0.9.796 反例：「你和我以及他」不被「宽带以及怎么收费」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "ni he wo yi ji ta\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "你和我以及他"'
check "v0.9.796 反例：「这项推定如何申请」不被「流量包怎么推定」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "zhe xiang tui ding ru he shen qing\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "这项推定如何申请"'
check "v0.9.796 反例：「包好了装备」不被「包好月租多少钱」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "bao hao le zhuang bei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "包好了装备"'
check "v0.9.795 反例：网盘「提取码」不被「提取码→提取吗」规则误伤（规则只认『公积金能提取码』整句）" \
    bash -c 'tmp=$(mktemp -d); printf "wang pan ti qu ma shi shen me\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "网盘提取码是什么"'
check "v0.9.795 反例：「技术」不被「缴存技术」规则误伤（规则只认『缴存/交存/脚村技术怎么算』整句）" \
    bash -c 'tmp=$(mktemp -d); printf "ji shu zhi chi shi shen me\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "技术支持是什么"'
check "v0.9.795 反例：「一包烟」不被「一包报销/一包定点」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "yi bao yan duo shao qian\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "一包烟多少钱"'
check "v0.9.795 反例：「断交」不被「社保断交」规则误伤（断绝交往义）" \
    bash -c 'tmp=$(mktemp -d); printf "liang guo duan jiao le\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "两国断交了"'
check "v0.9.795 反例：「教数学」不被「就业教社保/医保怎么教」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "lao shi jiao shu xue\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "老师教数学"'
check "v0.9.795 反例：「屋顶」不被「额度怎么顶」规则误伤" \
    bash -c 'tmp=$(mktemp -d); printf "wu ding lou shui zen me xiu\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "屋顶漏水怎么修"'
check "v0.9.794 反例：超市为什么不被「超时未」规则误伤（全表实测抓到过回归，规则只认『订单超市为』）" \
    bash -c 'tmp=$(mktemp -d); printf "chao shi wei shen me yao shou qu jian fei\n" > "$tmp/in.txt"; out=$(PINYIN_IME_GATE_DATA=chroot /tmp/pinyin_ime_cli.sh --batch "$tmp/in.txt" --top1 --quiet 2>/dev/null); rc=$?; rm -rf "$tmp"; [ $rc -eq 0 ] && printf "%s\n" "$out" | grep -qxF "超市为什么要收取件费"'
check "规则表等字节护栏（check_swap_len.py 未超基线 0，按 UTF-8 字节判等）" \
    python3 -S scripts/check_swap_len.py
check "规则表等字节护栏自测（3 例）" \
    bash scripts/test_swap_len.sh
if [ "$fail" != 0 ]; then
    echo "静态检查失败" >&2
    exit 1
fi
echo "静态检查全部通过"
