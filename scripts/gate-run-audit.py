#!/usr/bin/env python3
"""
gate-run-audit.py — 把 history 里连续的样本还原成「一次 run」，按 run 给结论（只读）。

背景（0.9.396 收尾）：
  回捡 94d7662 时，把日志里一条 `median 2.311` 当成了整次 run 的结论，得出
  「p75 可放过 94d7662」；实际同 run 还有 2.734/2.819/2.952 三条，p75 只过 1/4。
  根因是 history 一行一个样本，没有 run_id：单看一行，永远不知道同一 run 还有没有别的
  样本、有没有 fail。本工具按时间间隔 + 版本把行聚成 run，并明确回答：
    - 这次 run 一共几条样本、几条超阈值、几条 gate=fail；
    - p95 的 min/median/p75/max 与 run 内 spread（跨样本漂移）；
    - 「只看 run 中位」会不会漏掉这次红（hidden-median）。

  这是审计视图，不参与门禁判定，也不改 history。默认只打印红 run；
  `--all` 才列出全部；`--json` 给机器读。

分组口径：
  - 有 run_id（CI 行）时优先按 run_id 精确聚 run，忽略时间间隔；
  - 没有 run_id（本机/旧 CI 行）时，退回「同 env、同 data、版本不变、相邻样本间隔 ≤ --gap」；
  - 版本变化必切分（同一版本可能隔十几分钟又跑一次，靠 gap 切）；
  - gap 调小会把一次长 run 切碎，调大会把两次近邻 run 合并，按需覆盖。

v0.9.418：run 级最终结论与 attempt 级证据分开计数。
  gh run rerun 后 a1 红、a2 绿时，旧汇总把 a1 算进 `red`，读起来像「这个 run 还是红的」。
  现在 `attempt-red` 保留逐次失败证据，`run-red` 只数最终 attempt 仍红的 run，
  `superseded` 数「早期红、重跑后最终绿」的 run；默认仍列出红 attempt，并在行尾
  标 `superseded by aN (run final ok)`，既不丢证据，也不冒充最终红 run。

v0.9.420：`--status` 的 `last` / `last-red` 追加 `ver` 与 `age`。
  history 只在手动回捡后更新，`last` 是「最后回捡到的 run」，不是「远端最新 run」；
  版本和年龄摆在同一行，0.9.420 开工时能直接看出 last 还停在 0.9.418、已经多少小时。

v0.9.469：`--streak-line` 给「本机」打一行连红快照，供 gate-status.sh 消费。
  0.9.467 的 `--host-streaks` 要人记得手敲、还要自己在一屏宿主里找到本机；开工时不会敲。
  现在压成一行，且只在「当前连红 >= 2」时打印——单次红是常态，占一行就是噪音。
  过滤按 (cpu, host) 双键：同名宿主在 history 里对应过 4 种 CPU（runnervmdxvd2 就有 7763/9V45/9V74/6973P-C），
  只按 hostname 过滤会把别的机器的连红算到本机头上。

用法：
  python3 scripts/gate-run-audit.py                 # env ci、data host，只列红 run
  python3 scripts/gate-run-audit.py --all
  python3 scripts/gate-run-audit.py --env all --data all --since 2026-12-10
  python3 scripts/gate-run-audit.py --json
  python3 scripts/gate-run-audit.py --status      # 单行，供 gate-status.sh 开工快照消费
  python3 scripts/gate-run-audit.py --streak-line --cpu "$CPU" --host "$(hostname)"   # 本机连红一行
退出码：0 正常（有红 run 也算正常）；2 参数/输入错误。
"""
import argparse
import importlib.util
import json
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_HISTORY = REPO / "bench" / "perf-history.tsv"


def load_gate_module():
    """复用 gate-threshold.py 的 read_rows，避免第二份解析口径。"""
    path = REPO / "scripts" / "gate-threshold.py"
    spec = importlib.util.spec_from_file_location("_gate_threshold", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def p75(values):
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    _, _, q75 = statistics.quantiles(ordered, n=4, method="inclusive")
    return q75


def data_family(row):
    """history 第 18 列：host/chroot/unknown；空与 unknown 都归 host。"""
    value = row[17].strip().lower() if len(row) > 17 else ""
    return "chroot" if value == "chroot" else "host"


def gate_value(row):
    return row[15].strip().lower() if len(row) > 15 else "unknown"


def run_id(row):
    """history 第 19 列：CI 纯数字 run id；本机/旧行 `-`。"""
    return row[18].strip() if len(row) > 18 and row[18].strip() else "-"


def run_attempt(row):
    """history 第 20 列：gh run rerun 的 attempt；本机/旧行 `-`。"""
    value = row[19].strip() if len(row) > 19 and row[19].strip() else "-"
    return value


def attempt_number(value: str) -> int:
    """attempt 文本转数字；`-` 或非法值按 0，供最终 attempt 排序。"""
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


def parse_time(row):
    try:
        return datetime.fromisoformat(row[0].strip())
    except ValueError:
        return None


def collect(rows, env, data, since):
    """按 env/data/since 过滤，并按时间排序。"""
    out = []
    for row in rows:
        if env != "all" and row[7] != env:
            continue
        if data != "all" and data_family(row) != data:
            continue
        ts = parse_time(row)
        if ts is None:
            continue
        if since is not None and ts.date() < since:
            continue
        out.append((ts, row))
    out.sort(key=lambda item: item[0])
    return out


def group_runs(items, gap_sec):
    """优先按 (run_id, run_attempt) 精确聚 run；没有 run_id 时退回版本 + 时间间隔启发式。"""
    id_groups: dict[tuple[str, str, str], list] = {}
    dash_items = []
    for ts, row in items:
        rid = run_id(row)
        if rid != "-":
            # run_id + attempt 是 CI 的唯一真相：同一次 run 的 4 条样本必须聚在一起，
            # 但 gh run rerun 会复用 run_id，attempt 1/2 是两套独立判定，不能混。
            id_groups.setdefault((rid, row[1], run_attempt(row)), []).append((ts, row))
        else:
            dash_items.append((ts, row))

    groups = list(id_groups.values())
    current = []
    last_ts = None
    for ts, row in dash_items:
        if current:
            same_version = row[1] == current[-1][1][1]
            close = last_ts is not None and (ts - last_ts).total_seconds() <= gap_sec
            if not same_version or not close:
                groups.append(current)
                current = []
        current.append((ts, row))
        last_ts = ts
    if current:
        groups.append(current)
    groups.sort(key=lambda group: group[0][0])
    return groups


def summarize(group):
    """把一组行汇总成 run 视图。"""
    rows = [row for _, row in group]
    p95s = [float(row[4]) for row in rows]
    thrs = [float(row[8]) for row in rows]
    over = sum(1 for row in rows if float(row[4]) > float(row[8]) + 1e-9)
    fails = sum(1 for row in rows if gate_value(row) == "fail")
    unknown = sum(1 for row in rows if gate_value(row) == "unknown")
    med_p95 = statistics.median(p95s)
    med_thr = statistics.median(thrs)
    spread = ((max(p95s) - min(p95s)) / med_p95 * 100.0) if med_p95 > 0 else 0.0
    start, end = group[0][0], group[-1][0]
    verdict = "red" if over > 0 or fails > 0 else "ok"
    if over == 0:
        state = "ok"
    elif over == len(rows):
        state = "fail"
    else:
        state = "mixed"
    # 「只看 run 中位」会不会漏红：中位 p95 <= 中位 thr，但 run 内仍有样本超阈值。
    hidden_median = verdict == "red" and med_p95 <= med_thr + 1e-9
    return {
        "start": start.isoformat(timespec="seconds"),
        "end": end.isoformat(timespec="seconds"),
        "duration_s": int((end - start).total_seconds()),
        "version": rows[0][1].strip() or "-",
        "run_id": run_id(rows[0]),
        "run_attempt": run_attempt(rows[0]),
        "env": rows[0][7].strip() or "-",
        "data": data_family(rows[0]),
        "host": rows[0][12].strip() or "-",
        "cpu": rows[0][10].strip() or "-",
        "n": len(rows),
        "over": over,
        "fail": fails,
        "unknown": unknown,
        "p95_min": min(p95s),
        "p95_median": med_p95,
        "p95_p75": p75(p95s),
        "p95_max": max(p95s),
        "spread_pct": spread,
        "thr_min": min(thrs),
        "thr_max": max(thrs),
        "verdict": verdict,
        "state": state,
        "hidden_median": hidden_median,
    }


def finalize_runs(attempts: list[dict]) -> tuple[list[dict], int]:
    """把同一 run_id 的 attempt 汇总成最终 run，回答「重跑后这次 run 到底红没红」。

    v0.9.418：attempt 1 红、attempt 2 绿时，旧视图把 a1 也计入 `red`，
    对外读成「红 run 数」；但该 run 的最终状态已经是绿。attempt 仍是独立证据，
    不能丢，所以保留每 attempt 一条，同时给每个 attempt 标注所属 run 的
    attempt 总数、最终 attempt 和最终结论；只有最终 attempt 仍红的 run 才算 run-red。
    旧行没有 run_id 时，每个时间聚合组各自视为一个 run。
    """
    by_run: dict[tuple[str, object], list[dict]] = {}
    for index, run in enumerate(attempts):
        key = ("ci", run["run_id"]) if run["run_id"] != "-" else ("legacy", index)
        by_run.setdefault(key, []).append(run)

    finals = []
    superseded = 0
    for group in by_run.values():
        group.sort(key=lambda r: (
            attempt_number(r["run_attempt"]), r["start"], r["end"]
        ))
        final = group[-1]
        for run in group:
            run["attempts_in_run"] = len(group)
            run["final_attempt"] = final["run_attempt"]
            run["final_verdict"] = final["verdict"]
            run["run_final"] = run is final
            run["superseded_by"] = ""
        # 最终 attempt 绿、之前有红 attempt：这是「重跑后恢复」，不是最终红 run。
        if final["verdict"] == "ok" and any(run["verdict"] == "red" for run in group[:-1]):
            superseded += 1
            for run in group[:-1]:
                if run["verdict"] == "red":
                    run["superseded_by"] = final["run_attempt"]
        finals.append(final)
    return finals, superseded


def host_streaks(final_runs, min_runs=2):
    """按宿主排时间线，算「连红有多长」——回答「同机连红 N 次刷新基线」这个选项值不值得选。

    v0.9.467：基线该不该吸收红样本还在拍板，第三个候选是「同机连续 N 次红后刷新基线」。
    要拍这个板，先得知道本仓库宿主上连红到底多长：如果连红普遍只有 1 次，刷新策略没有收益；
    如果存在 3~4 连红（9V45 就是），那就是现行 green-only 基线僵死的直接证据。

    只读：不改判定、不改阈值，只读 history 里已经落盘的 verdict。
    """
    by_host = {}
    for run in final_runs:
        key = (run["cpu"], run["host"])
        by_host.setdefault(key, []).append(run)
    out = []
    for (cpu, host), runs in sorted(by_host.items()):
        ordered = sorted(runs, key=lambda r: r["end"])
        if len(ordered) < min_runs:
            continue
        seq = [r["verdict"] for r in ordered]
        reds = seq.count("red")
        longest = current = 0
        streaks = []
        for verdict in seq:
            if verdict == "red":
                current += 1
                longest = max(longest, current)
            else:
                if current:
                    streaks.append(current)
                current = 0
        if current:
            streaks.append(current)
        out.append({
            "cpu": cpu,
            "host": host,
            "runs": len(seq),
            "red": reds,
            "longest": longest,
            "current": current,
            # 末尾那次红之后的连续绿已被上面循环吃掉，current 只表示「至今仍在连续红」。
            "streaks": streaks,
            # 重复红 = 连红尾巴。一条长度 L 的连红里，第 2..L 次不是「又变慢了」，
            # 而是「基线还停在旧档、机器没变」——这就是 baseline-deadlock 的直接计数。
            "repeat": sum(max(0, length - 1) for length in streaks),
            "first": ordered[0]["end"],
            "last": ordered[-1]["end"],
        })
    out.sort(key=lambda h: (-h["longest"], -h["red"], h["cpu"], h["host"]))
    return out


def refresh_saved(streaks, ns):
    """若采用「同机连红 N 次后刷新基线」，能救回多少次红。

    口径：一条长度 L 的连续红，第 N 次触发刷新，其后 L-N 次本来可以不红。
    前 N-1 次仍然算红——它们就该红（基线还停在旧档），这个策略不掩盖首次回归。
    """
    rows = []
    all_red = sum(h["red"] for h in streaks)
    for n in ns:
        saved = sum(max(0, length - n) for h in streaks for length in h["streaks"]) \
            if any(h["streaks"] for h in streaks) else 0
        hosts = sum(1 for h in streaks if any(length > n for length in h["streaks"]))
        rows.append({"n": n, "saved": saved, "red": all_red, "hosts": hosts})
    return rows


def status_tag(run: dict | None) -> str:
    """单行快照里的 run 标签：CI 用 run_id+aN，旧行用 legacy+起始时间。"""
    if run is None:
        return "-"
    if run["run_id"] != "-":
        attempt = run.get("run_attempt", "-")
        label = f" a{attempt}" if attempt not in ("", "-") else ""
        return f"{run['run_id']}{label} {run['verdict']}"
    return f"legacy {run['start'][:19]} {run['verdict']}"


def age_hours(iso: str) -> str:
    """某个 ISO 时间距现在多少小时（一位小数）；解析不了给 -，不抛异常。"""
    try:
        end = datetime.fromisoformat(iso.replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return "-"
    if end.tzinfo is None:
        end = end.replace(tzinfo=timezone.utc)
    seconds = (datetime.now(timezone.utc) - end.astimezone(timezone.utc)).total_seconds()
    return f"{max(seconds, 0.0) / 3600:.1f}h"


def status_age(run: dict | None) -> str:
    """距该 run 结束多少小时；让 `last` 不再被读成「远端最新 run」。"""
    if run is None:
        return "-"
    return age_hours(run["end"])


def pick_streak(streaks, cpu: str, host: str):
    """按 (cpu, host) 双键挑出本机那条连红记录。

    只按 hostname 挑是错的：history 里 runnervmdxvd2 这一台名字对应过 4 种 CPU
    （7763 / 9V45 / 9V74 / 6973P-C），挑错就把别的机器的连红算到本机头上。
    cpu 为空时退回只看 host，但若命中多台不同 CPU 就返回 None —— 宁可不打印，
    也不能在开工快照里报一个不属于本机的连红数字。
    """
    matched = [h for h in streaks if h["host"] == host and (not cpu or h["cpu"] == cpu)]
    if len(matched) == 1:
        return matched[0]
    if len(matched) > 1:
        # 多于一条说明只给了 host、且同名宿主混着多个 CPU：交给调用方决定能否打印。
        return None
    return None


def render_streak_line(entry: dict) -> str:
    """一行连红快照。字段固定，供 gate-status.sh 原样输出（不按位置解析）。"""
    return (
        f"RUN AUDIT STREAK | host {entry['host']} | cpu {entry['cpu']} | "
        f"runs {entry['runs']} | red {entry['red']} | 当前连红 {entry['current']} | "
        f"最长 {entry['longest']} | 重复红 {entry['repeat']} | red-age {age_hours(entry['last'])} | "
        f"基线未刷新，重跑同样会红"
    )


def fmt_thr(run):
    if abs(run["thr_min"] - run["thr_max"]) < 1e-9:
        return f"{run['thr_min']:.3f}"
    return f"{run['thr_min']:.3f}..{run['thr_max']:.3f}"


def render(run):
    hidden = " | hidden-median yes" if run["hidden_median"] else ""
    attempt = run.get("run_attempt", "-")
    attempt_label = f" a{attempt}" if attempt not in ("", "-") else ""
    run_label = f"run {run['run_id']}{attempt_label} | " if run["run_id"] != "-" else ""
    superseded = run.get("superseded_by") or ""
    superseded_label = (
        f" | superseded by a{superseded} (run final ok)" if superseded else ""
    )
    return (
        f"  [{run['state'].upper()}] {run['start']}..{run['end'][11:]} | "
        f"{run_label}ver {run['version']} | {run['env']}/{run['data']} | {run['host']} | "
        f"n {run['n']} over {run['over']} fail {run['fail']} | "
        f"p95 {run['p95_min']:.3f}/{run['p95_median']:.3f}/{run['p95_p75']:.3f}/{run['p95_max']:.3f} "
        f"(min/med/p75/max) | spread {run['spread_pct']:.1f}% | thr {fmt_thr(run)} | "
        f"verdict {run['verdict']}{hidden}{superseded_label}"
    )


def main(argv=None):
    ap = argparse.ArgumentParser(description="把 history 样本按 run 聚合审计（只读）")
    ap.add_argument("--history", default=str(DEFAULT_HISTORY))
    ap.add_argument("--env", default="ci", choices=["ci", "local", "all"])
    ap.add_argument("--data", default="host", choices=["host", "chroot", "all"])
    ap.add_argument("--gap", type=int, default=600, help="同一 run 的最大样本间隔秒数（默认 600）")
    ap.add_argument("--since", default=None, help="只审计该日期及之后的行（YYYY-MM-DD，按行内时区）")
    ap.add_argument("--all", action="store_true", help="列出全部 run（默认只列红 run）")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--status", action="store_true", help="输出单行汇总，供 gate-status.sh 消费")
    ap.add_argument("--host-streaks", action="store_true",
                    help="只读：按宿主统计连红长度，并算「同机连红 N 次刷新基线」能救回几次红")
    ap.add_argument("--streak-n", default="2,3,4,5", metavar="2,3,4",
                    help="只读：刷新策略的候选 N（默认 2,3,4,5）")
    ap.add_argument("--streak-line", action="store_true",
                    help="只读：给 --cpu/--host 指定的本机打一行连红快照（供 gate-status.sh 消费）")
    ap.add_argument("--cpu", default="", help="--streak-line 时的 CPU 型号（与 history 第 11 列精确匹配）")
    ap.add_argument("--host", default="", help="--streak-line 时的宿主名（与 history 第 13 列精确匹配）")
    ap.add_argument("--streak-min", type=int, default=2,
                    help="当前连红达到几次才打印（默认 2；单次红是常态，不该占开工快照一行）")
    args = ap.parse_args(argv)

    if args.status and args.host_streaks:
        # --status 是给 gate-status.sh 按位置解析的单行；多打一行会把下游读串。
        print("RUN AUDIT FAIL: --status 与 --host-streaks 不能同时使用", file=sys.stderr)
        return 2
    if args.streak_line and (args.status or args.host_streaks or args.json):
        # 同理：--streak-line 只会是「一行或零行」，混进多行输出就没法当快照行用。
        print("RUN AUDIT FAIL: --streak-line 不能与 --status/--host-streaks/--json 同时使用",
              file=sys.stderr)
        return 2
    if args.streak_line and not args.host:
        print("RUN AUDIT FAIL: --streak-line 必须给 --host（否则不知道该报哪台机器）", file=sys.stderr)
        return 2
    if args.streak_min < 1:
        print(f"RUN AUDIT FAIL: 非法 --streak-min={args.streak_min}", file=sys.stderr)
        return 2

    if args.gap < 1:
        print(f"RUN AUDIT FAIL: 非法 gap={args.gap}", file=sys.stderr)
        return 2
    since = None
    if args.since:
        try:
            since = datetime.fromisoformat(args.since).date()
        except ValueError:
            print(f"RUN AUDIT FAIL: 非法日期 {args.since}", file=sys.stderr)
            return 2

    gate = load_gate_module()
    # v0.9.499：与生产基线同口径跳过 host 指纹矛盾行（filter_perf_history 判 host_key_mismatch/
    # invalid）；此前这里漏筛，会把基线丢弃的坏样本算进 attempts/samples 与红 run 统计。
    path = Path(args.history)
    if not path.is_file():
        print(f"RUN AUDIT FAIL: history 不存在 {args.history}", file=sys.stderr)
        return 2
    if path.stat().st_size == 0:
        # 0 字节多半是被截断/写坏的表，不能当「还没有样本」放过去。
        print(f"RUN AUDIT FAIL: history 为空文件 {args.history}", file=sys.stderr)
        return 2
    try:
        raw_rows = gate.read_rows(path)
    except (OSError, ValueError) as exc:
        print(f"RUN AUDIT FAIL: history 不可读 {args.history} ({exc})", file=sys.stderr)
        return 2
    rows = [row for row in raw_rows if gate.host_key_matches(row)]
    # v0.9.534：0 行不等于「文件坏了」。空表（只有表头）或整表被 host 指纹过滤掉时，
    # 真实含义是「这批数据还没有可用样本」，应照常输出 attempts 0 / runs 0，
    # 而不是让 gate-status 退化成 `ci audit unavailable`（读的人会以为脚本挂了）。
    if not rows:
        print(f"RUN AUDIT NOTE: 可用样本 0 行（表内 {len(raw_rows)} 行，host 指纹过滤后为 0）"
              f" {args.history}", file=sys.stderr)

    items = collect(rows, args.env, args.data, since)
    groups = group_runs(items, args.gap)
    attempts = [summarize(group) for group in groups]
    final_runs, superseded = finalize_runs(attempts)
    attempt_red = [run for run in attempts if run["verdict"] == "red"]
    red = [run for run in final_runs if run["verdict"] == "red"]
    mixed = [run for run in red if run["state"] == "mixed"]
    hidden = [run for run in red if run["hidden_median"]]
    max_spread = max((run["spread_pct"] for run in attempts), default=0.0)
    # 默认仍列「红 attempt」：重跑前的失败证据不能消失；若该 run 最终已绿，
    # render 会在行尾标 `superseded by aN`，避免把 a1 红读成这个 run 仍红。
    shown = attempts if args.all else attempt_red

    # v0.9.467：连红统计只在显式开启时算，默认输出一字不变。
    streak_rows = saved_rows = []
    if args.host_streaks or args.streak_line:
        ns = []
        for item in [x.strip() for x in args.streak_n.split(",") if x.strip()]:
            try:
                value = int(item)
            except ValueError:
                print(f"RUN AUDIT FAIL: 非法 --streak-n 取值 {item}", file=sys.stderr)
                return 2
            if value < 2:
                # N=1 等于「一红就刷新」，那不是「连红 N 次」，且会把单次抖动直接写进基线。
                print(f"RUN AUDIT FAIL: --streak-n 必须 >= 2（给的是 {value}）", file=sys.stderr)
                return 2
            ns.append(value)
        if not ns:
            print("RUN AUDIT FAIL: --streak-n 为空", file=sys.stderr)
            return 2
        streak_rows = host_streaks(final_runs)
        saved_rows = refresh_saved(streak_rows, ns)

    if args.streak_line:
        # 只打一行或零行：零行 = 本机没有连红（或 history 里根本没有这台机器）。
        entry = pick_streak(streak_rows, args.cpu, args.host)
        if entry is None:
            print("RUN AUDIT SKIP: 本机无唯一连红记录（cpu/host 不匹配或同名宿主混多 CPU）",
                  file=sys.stderr)
            return 0
        if entry["current"] < args.streak_min:
            return 0
        print(render_streak_line(entry))
        return 0

    if args.status:
        last = max(final_runs, key=lambda run: run["end"], default=None)
        last_red = max((run for run in red), key=lambda run: run["end"], default=None)
        # v0.9.532：--status 也给 JSON。此前 --json 与 --status 互斥，于是 Step Summary / 工单
        # 想拿「attempts 156 / run-red 27 / last 谁」只能正则切那行文本，字段一挪就静默取错。
        # 人读行（下面那个 print）逐字不变，JSON 只是多一种形态。
        if args.json:
            def _brief(run: dict | None) -> dict | None:
                """与 status_tag()/status_age() 同口径，但保留可判定的原始字段。"""
                if run is None:
                    return None
                return {
                    "tag": status_tag(run),
                    "run_id": run["run_id"],
                    "attempt": run.get("run_attempt", "-") or "-",
                    "verdict": run["verdict"],
                    "version": run["version"],
                    "end": run["end"],
                    "age_h": None if status_age(run) == "-" else round(float(status_age(run)[:-1]), 1),
                }

            print(json.dumps({
                "env": args.env, "data": args.data, "gap": args.gap, "since": args.since,
                "attempts": len(attempts), "attempt_red": len(attempt_red),
                "runs": len(final_runs), "run_red": len(red), "superseded": superseded,
                "last": _brief(last), "last_red": _brief(last_red),
            }, ensure_ascii=False, sort_keys=True))
            return 0
        print(
            f"RUN AUDIT STATUS | env {args.env} | data {args.data} | "
            f"attempts {len(attempts)} | attempt-red {len(attempt_red)} | "
            f"runs {len(final_runs)} | run-red {len(red)} | superseded {superseded} | "
            f"last {status_tag(last)} ver {last['version'] if last else '-'} age {status_age(last)} | "
            f"last-red {status_tag(last_red)} ver {last_red['version'] if last_red else '-'} age {status_age(last_red)}"
        )
        return 0

    if args.json:
        print(json.dumps({
            "env": args.env, "data": args.data, "gap": args.gap, "since": args.since,
            "attempts": len(attempts), "runs": len(final_runs),
            "samples": sum(run["n"] for run in attempts),
            "attempt_red": len(attempt_red), "red": len(red),
            "superseded": superseded, "mixed": len(mixed),
            "hidden_median": len(hidden), "max_spread_pct": max_spread,
            "groups": shown,
            "host_streaks": streak_rows,
            "refresh_saved": saved_rows,
        }, ensure_ascii=False))
        return 0

    print(
        f"RUN AUDIT | env {args.env} | data {args.data} | gap {args.gap}s | "
        f"attempts {len(attempts)} | samples {sum(run['n'] for run in attempts)} | "
        f"attempt-red {len(attempt_red)} | runs {len(final_runs)} | run-red {len(red)} | "
        f"superseded {superseded} | mixed {len(mixed)} | hidden-median {len(hidden)} | "
        f"max-spread {max_spread:.1f}% | shown {len(shown)}/{len(attempts)}"
    )
    if not shown:
        print("  (no red runs)")
    for run in shown:
        print(render(run))
    if args.host_streaks:
        if not streak_rows:
            print("HOST STREAK | (没有 >=2 个 run 的宿主)")
        for host in streak_rows:
            print(
                f"HOST STREAK | host {host['host']} | cpu {host['cpu']} | runs {host['runs']} | "
                f"red {host['red']} | 最长连红 {host['longest']} | 当前连红 {host['current']} | "
                f"重复红 {host['repeat']}"
            )
        if saved_rows:
            total_red = sum(h["red"] for h in streak_rows)
            total_repeat = sum(h["repeat"] for h in streak_rows)
            print(
                f"RED REPEAT | 红 {total_red} 次中 {total_repeat} 次是连红尾巴"
                f"（同一台机器在旧基线下重复判红，不是新回归）"
            )
            parts = [f"n {row['n']} -> 少红 {row['saved']} 次（{row['hosts']} 台受影响）"
                     for row in saved_rows]
            print("RED STREAK SAVED | 若同机连红 N 次后刷新基线 | " + " | ".join(parts))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
