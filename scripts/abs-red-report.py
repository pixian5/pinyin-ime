#!/usr/bin/env python3
"""abs 口径红行报表（v0.9.502，只读）。

v0.9.527：`--latest --json` 输出一行 JSON（verdict/run/attempt/host/p95/thr/host_pctl/age_h/stale/superseded_n）。

为什么要它：0.9.501 起 CI 门禁一律按绝对阈值判定（`ci_mode: "abs"`，ci_abs_ms=4.0，cap 封顶），
原来那套拍板旋钮（cap 4.1 / refresh k / hostcombo）都是 ratio 语义，切 abs 后不再适用。
红跑之后最想知道的三件事——「红的是哪几台」「每台 p95 离阈值多远」「集中在哪几个 run」，
本脚本直接从 history 算出来，不重跑、不改判定、不写仓库。

列位沿用 gate-threshold 的读行口径（同一份 read_rows_with_stats）：
  0 timestamp / 1 version / 2 mode / 4 p95 / 7 env / 10 cpu_model / 11 cores / 12 host_name /
  13 host 指纹 / 15 gate / 18 run_id / 19 run_attempt
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
import perf_archive  # noqa: E402  （sidecar 归档清单，v0.9.512）
I_TS, I_P95, I_ENV, I_CPU, I_CORES, I_HOST_NAME = 0, 4, 7, 10, 11, 12
I_RUN, I_ATTEMPT = 18, 19


def cell(cols: list[str], idx: int) -> str:
    """按索引取列，越界返回空串（v0.9.526）。

    旧 history 行可能不足 20 列（run/attempt 是后加的），直接 r[18] 会抛 IndexError，
    把「最近一次红」整条报表打成 Traceback。所有可选列都走这里取值。
    """
    return cols[idx] if len(cols) > idx else ""


def run_of(cols: list[str]) -> str:
    """run 键：缺列或空值统一记 '-'，口径与历史一致。"""
    return cell(cols, I_RUN).strip() or "-"


def attempt_of(cols: list[str]) -> str:
    """attempt 键：缺列或空值统一记 '-'。"""
    return cell(cols, I_ATTEMPT).strip() or "-"


def _stale_hours() -> float:
    """陈旧阈值：默认 24h（与探针默认窗口一致）。环境变量写坏时退回 24 并提示，不抛栈。"""
    raw = os.environ.get("PINYIN_IME_RED_STALE_H", "24")
    try:
        val = float(raw)
    except ValueError:
        print(f"abs-red-report: PINYIN_IME_RED_STALE_H={raw!r} 不是数字，按 24h 处理", file=sys.stderr)
        return 24.0
    if val <= 0:
        print(f"abs-red-report: PINYIN_IME_RED_STALE_H={raw!r} 必须为正，按 24h 处理", file=sys.stderr)
        return 24.0
    return val


# 红行超过这个小时数算「陈旧」（PINYIN_IME_RED_STALE_H 可调）。
STALE_H = _stale_hours()


def _load_gate():
    """按路径加载 gate-threshold.py（文件名带连字符，不能直接 import）。"""
    spec = importlib.util.spec_from_file_location("gate_threshold", HERE / "gate-threshold.py")
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


gate = _load_gate()


def pick_thr(thr: float | None) -> tuple[float, str]:
    """阈值：显式 --thr 优先；否则配置 ci_abs_ms 再被 cap_ms 封顶（与门禁同口径）。"""
    cap = float(gate._CFG.get("cap_ms", 4.0))
    if thr is not None:
        return float(thr), "arg"
    return min(float(gate._CFG.get("ci_abs_ms", 4.0)), cap), "config"


def host_of(cols: list[str]) -> str:
    """宿主标签取 cpu_model / cores / host_name；指纹列为空时也不丢台数。"""
    cpu = cols[I_CPU] or "?"
    cores = cols[I_CORES] or "?"
    name = cols[I_HOST_NAME] or "-"
    return f"{cpu} / {cores}c / {name}"


def host_pools(rows: list[list[str]]) -> dict[str, list[float]]:
    """按宿主收集 p95 底池：分位是「同宿主历史」内的位置，不能跨机器混算。"""
    pool: dict[str, list[float]] = defaultdict(list)
    for r in rows:
        pool[host_of(r)].append(float(r[I_P95]))
    return pool


def tag_row(p95: float, thr: float, pool: list[float]) -> tuple[float, str]:
    """分位 + 分档。分位 = 池内不大于本值的比例（含自身），分母只有 1 条时恒 100。"""
    pctl = 100.0 * sum(1 for v in pool if v <= p95) / len(pool) if pool else 100.0
    if p95 <= thr:
        return pctl, "green"        # 未越阈值，只是顺带看分位
    if pctl <= 90.0:
        return pctl, "noise"        # 该宿主常规水平，多半是机器抖动
    if pctl >= 98.0:
        return pctl, "regression"   # 该宿主历史最慢档，倾向真回归
    return pctl, "boundary"         # 90~98 边界区，需人工看一眼


def verdict_of(tags: list[str]) -> str:
    """一次运行的结论：有 regression 就是 regression；全是 green/noise 才算 noise。"""
    if "regression" in tags:
        return "regression"
    if all(t in ("noise", "green") for t in tags):
        return "noise"
    return "boundary"


def parse_ts(ts: str) -> datetime | None:
    """容错解析时间戳；坏值返回 None（坏行另有 stats['bad'] 记，不在这里猜）。"""
    try:
        return datetime.fromisoformat((ts or "").replace("Z", "+00:00"))
    except ValueError:
        return None


def age_hours(ts: str) -> float | None:
    """距现在多少小时；时间戳缺失/坏返回 None，调用方必须按「未知」展示，不许当 0。"""
    dt = parse_ts(ts)
    if dt is None:
        return None
    return (datetime.now(dt.tzinfo) - dt).total_seconds() / 3600.0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--history", default="bench/perf-history.tsv")
    ap.add_argument("--env", default="ci")
    ap.add_argument("--thr", type=float, default=None)
    ap.add_argument("--top", type=int, default=0, help="只列前 N 台宿主（0=全部）")
    # v0.9.507：只关心「口径切换之后」的红时，旧行会把结论带偏（27 条老红全在 abs 之前）。
    # 这里按时间戳截断，仍只读、不改判定；被截掉的行数如实打在 summary 里，不静默。
    ap.add_argument("--since", default="", help="只看该时间点之后的行（ISO 时间戳，如 2026-12-21T00:00:00+08:00）")
    # v0.9.512：已复核归档的 run 默认不计入红（sidecar 清单，删文件即回滚；history 一行不删）。
    ap.add_argument("--archive", default=str(HERE.parent / "bench" / "perf-archive.tsv"),
                    help="归档清单 TSV（默认 bench/perf-archive.tsv）")
    ap.add_argument("--keep-archived", action="store_true", help="把已归档的 run 也算进红（审计用）")
    # v0.9.513：单 run 定位 + 该宿主历史分位。
    # 0.9.508 那次 CI 红（7763 p95 4.099，重跑 attempt 2 就绿）当时只能靠手动 rerun 才敢下结论；
    # 这里把「这条 p95 在同宿主历史里排第几」直接算出来，不用进平台点重跑。
    ap.add_argument("--run", default="", help="只看某个 run（50664492995 或 50664492995:1），并给出同宿主历史分位")
    # v0.9.514：开工快照只要一行「最近一次红」的结论，不想先查 run_id。
    ap.add_argument("--latest", action="store_true", help="只输出最近一次红的一行结论（run / 宿主 / 分位 / verdict）")
    # v0.9.515：run 不在 history 时先回捡再报——否则「红 run 一条命令出结论」永远差最后一步。
    ap.add_argument("--sync", action="store_true", help="run 不在 history 时先调 history-sync.sh 回捡（需要 token）")
    ap.add_argument("--json", action="store_true",
                    help="v0.9.527/0.9.529：与 --latest 或 --run 配合输出一行 JSON（字段见 docs）")
    args = ap.parse_args()
    # 只做结论型子命令（--latest / --run）的机器可读形态；整表报表还没有稳定字段契约，
    # 宁可明确拒绝也不要收下参数却偷偷忽略。
    if args.json and not (args.latest or args.run.strip()):
        print("ABS RED REPORT FAIL: --json 目前只支持配 --latest 或 --run（整表报表暂无字段契约）", file=sys.stderr)
        return 2

    thr, thr_src = pick_thr(args.thr)
    since = args.since.strip()
    since_dt = None
    if since:
        try:
            since_dt = datetime.fromisoformat(since.replace("Z", "+00:00"))
        except ValueError:
            print(f"ABS RED REPORT FAIL: --since 不是合法 ISO 时间戳: {since}", file=sys.stderr)
            return 2
    # v0.9.515：--sync 只在「这个 run 根本没进表」时才回捡，已在表里不碰网络（history-sync 本身幂等）。
    if args.run.strip() and args.sync:
        _rid = args.run.strip().partition(":")[0]
        _hist_path = Path(args.history)
        _has = _hist_path.exists() and (_rid in _hist_path.read_text(encoding="utf-8", errors="ignore"))
        if not _has:
            _sync = Path(os.environ.get("PINYIN_IME_HISTORY_SYNC", str(HERE / "history-sync.sh")))
            if _sync.exists():
                print(f"abs-red-report: run {_rid} 不在 history，先回捡（{_sync.name} --run {_rid}）", file=sys.stderr)
                subprocess.run([str(_sync), "--run", _rid], cwd=str(HERE.parent), check=False)
            else:
                print(f"abs-red-report: 找不到回捡脚本 {_sync}，只能报 not found", file=sys.stderr)

    # v0.9.518：history 不存在要明确报错退出，不能等回捡写完默认表后抛栈（--sync 也可能救不回自定义路径）。
    if not Path(args.history).exists():
        print(f"ABS RED REPORT FAIL: history 不存在: {args.history}"
              f"（--sync 只会写默认表，自定义路径请先自行生成）", file=sys.stderr)
        return 2

    rows, stats = gate.read_rows_with_stats(Path(args.history))
    archived = {} if args.keep_archived else perf_archive.load_archived(Path(args.archive))
    archived_hits = 0
    picked_all = []
    for r in rows:
        if r[I_ENV] != args.env:
            continue
        if archived and (run_of(r), attempt_of(r)) in archived:
            archived_hits += 1
            continue
        picked_all.append(r)
    red_all = [r for r in picked_all if float(r[I_P95]) > thr]
    if since_dt is None:
        picked, red = picked_all, red_all
    else:
        def _after(r):
            try:
                return datetime.fromisoformat((r[I_TS] or "").replace("Z", "+00:00")) >= since_dt
            except ValueError:
                return False  # 时间戳坏的行走 stats['bad']，这里不让它混进截断后的集合

        picked = [r for r in picked_all if _after(r)]
        red = [r for r in picked if float(r[I_P95]) > thr]

    by_host: dict[str, list[list[str]]] = defaultdict(list)
    for r in red:
        by_host[host_of(r)].append(r)

    since_txt = f" | since {since} | dropped rows {len(picked_all) - len(picked)} red {len(red_all) - len(red)}" if since_dt else ""
    archived_txt = f" | archived {archived_hits}" if archived_hits else ""
    # v0.9.535：--json 时 stdout 只留那一行 JSON，summary 也走 stderr。
    # 此前 stdout 是「summary + JSON」两行，消费方只能靠 `grep -m1 '^{'` 兜着——
    # 只要哪天有人把 summary 改成 JSON 风格或让它以 `{` 开头，就会静默抓到错误的那行。
    out = sys.stderr if args.json else sys.stdout
    print(f"ABS RED | summary | env {args.env} | thr {thr:.3f} ({thr_src}) | rows {len(picked)} | "
          f"red {len(red)} | hosts {len(by_host)} | bad {stats['bad']} | skip-mode {stats['skip_mode']}{archived_txt}{since_txt}",
          file=out)

    # v0.9.513：--run 单 run 定位。判定仍只看 abs 阈值（p95 > thr 才是红），
    # 分位只是「这次红在该宿主历史上算常态还是异常」的参考，不改判定、不写文件。
    if args.run.strip():
        want = args.run.strip()
        run_id, _, want_attempt = want.partition(":")
        # 分位底池：同一批行（env / 归档 过滤后），按宿主各自统计
        pool_by_host = host_pools(picked_all)
        # v0.9.524：--run 也遵守 --since（此前忽略时间窗）。单 run 场景下无害，
        # 但回捡大量历史后「按窗口看这条 run 那几行」是常用动作，窗口外的行不该混进来。
        in_scope = picked if since_dt is not None else picked_all
        hits = [r for r in in_scope
                if run_of(r) == run_id
                and (not want_attempt or attempt_of(r) == want_attempt)]
        if not hits:
            # 区分「表里根本没有」与「有但被 --since 过滤掉」——后者重跑时别再去回捡。
            all_hits = [r for r in picked_all
                        if run_of(r) == run_id
                        and (not want_attempt or attempt_of(r) == want_attempt)]
            if all_hits:
                print(f"ABS RED | run {want} | 表里有 {len(all_hits)} 行，但都在 --since {since} 之前"
                      f"（去掉 --since 再看，或放宽窗口）", file=sys.stderr)
                if args.json:
                    # 机器消费方靠 exit 3 + error 键区分「窗口外」与「没回捡」，不必去啃中英文提示。
                    print(json.dumps({"run": run_id, "attempt": want_attempt or None, "error": "out_of_window",
                                      "rows_in_table": len(all_hits), "since": since,
                                      "thr": round(thr, 3), "samples": len(picked_all)},
                                     ensure_ascii=False, sort_keys=True))
                return 3
            print(f"ABS RED | run {want} | not found in {args.history}（env {args.env}）"
                  f"；未回捡的 run 先跑 scripts/history-sync.sh --run {run_id}，或加 --sync", file=sys.stderr)
            if args.json:
                print(json.dumps({"run": run_id, "attempt": want_attempt or None, "error": "not_found",
                                  "history": args.history, "env": args.env,
                                  "thr": round(thr, 3), "samples": len(picked_all)},
                                 ensure_ascii=False, sort_keys=True))
            return 3
        tags = []
        row_dicts: list[dict] = []   # v0.9.529：--json 时逐行证据也带结构，贴工单/PR 不必截图
        for r in sorted(hits, key=lambda x: float(x[I_P95])):
            p95 = float(r[I_P95])
            pool = pool_by_host[host_of(r)]
            pctl, tag = tag_row(p95, thr, pool)
            tags.append(tag)
            if args.json:
                row_dicts.append({
                    "key": f"{run_of(r)}:{attempt_of(r)}", "host": host_of(r), "ts": r[I_TS],
                    "p95": round(p95, 3), "thr": round(thr, 3),
                    "margin_pct": round((p95 - thr) / thr * 100.0, 1),
                    "host_pctl": round(pctl, 1), "host_n": len(pool), "tag": tag,
                })
                continue
            print(f"ABS RED | row | {run_of(r)}:{attempt_of(r)} | {host_of(r)} | {r[I_TS]} | "
                  f"p95 {p95:.3f} | thr {thr:.3f} | {(p95 - thr) / thr * 100.0:+.1f}% | "
                  f"host pctl {pctl:.0f} (n {len(pool)}) | {tag}")
        red_rows = sum(1 for t in tags if t != "green")
        # v0.9.521：verdict 行补 attempts 列表——`--run <id>` 会把 a1 红行与 a2 绿行一起列出（逐行证据），
        # 但读者要自己数「这条 run 到底跑了几次」。attempt 按数字排序，'-'/空统一按 0 排在前面。
        def _att_key(s: str) -> int:
            try:
                return int(str(s).strip())
            except (TypeError, ValueError):
                return 0
        atts = sorted({attempt_of(r) for r in hits}, key=_att_key)
        if args.json:
            print(json.dumps({"run": run_id, "attempt": want_attempt or None,
                              "verdict": verdict_of(tags), "red_rows": red_rows, "rows_n": len(tags),
                              "attempts": atts, "thr": round(thr, 3),
                              # v0.9.537：与 --latest 同口径给出「这份证据基于多少行」；
                              # 0 表示表里没样本（not_found 多半是没回捡，而不是这个 run 不存在）。
                              "since": since or None, "samples": len(picked_all), "rows": row_dicts},
                             ensure_ascii=False, sort_keys=True))
            return 0
        print(f"ABS RED | verdict | {want} | {verdict_of(tags)} | red rows {red_rows} / rows {len(tags)} | "
              f"attempts {','.join(atts)}")
        return 0

    # v0.9.514：--latest 只压一行「最近一次红在哪台、多重、什么结论」。
    # 给 gate-status 开工快照用：红之后不用先知道 run_id，也不用回平台翻日志。
    if args.latest:
        def _none_payload(skipped_: list[str]) -> dict:
            """v0.9.534：无红分支也必须给全键。

            v0.9.527 承诺 `--latest --json` 键集固定，但两条「无红」出口只打了 3~5 个键
            （空表那条连 `superseded_n` 都没有），消费方按 key 取值会直接 KeyError，
            与「superseded_n 恒在」的契约冲突。这里统一构造：无红时位置类字段一律 null / 0，
            形状与有红时完全一致，消费方不用写两套解析。
            """
            return {
                "verdict": "none", "red": 0, "rows": 0,
                "run": None, "attempt": None, "key": None,
                "host": None, "ts": None, "p95": None, "thr": round(thr, 3),
                "host_pctl": None, "host_n": 0, "tag": None,
                "age_h": None, "stale": None,
                # v0.9.536：判定所依据的可用样本行数。0 表示「表里没样本」，
                # 与「窗口内确实没有红」必须能分开——两者的下一步动作完全不同。
                "samples": len(picked_all),
                "superseded_n": len(skipped_),
                "superseded": [{"key": x.split("→")[0], "green_attempt": x.split("→")[1]}
                               for x in skipped_],
            }

        if not red:
            if args.json:
                # 无红也要给完整结构，消费方不必先判断「这一行是不是 JSON」、也不必判键在不在。
                print(json.dumps(_none_payload([]), ensure_ascii=False, sort_keys=True))
                return 0
            print("ABS RED | latest | none | red 0")
            return 0
        # v0.9.520：同一 run 后续 attempt 已转绿的，不算「最近一次红」。
        # 真实案例：50680328971 a1 在 8370C 红 → rerun-failed-jobs 后 a2 六个 job 全绿、run success；
        # 而 a1 的红行仍留在 history 里，按时间取最新的红会一直把它当成「现在还有红」。
        # 口径：p95 > thr 即红（与门禁一致），不看 gate 列；某 attempt 在该 run 内还有更晚的
        # attempt 且其所有行都不红 → 这个红已被后续 attempt 覆盖，跳过并计数。
        def _att_num(s: str) -> int:
            """attempt 列可能是 '-' 或空，排序时统一按 0 处理，绝不因脏值抛栈。"""
            try:
                return int(str(s).strip())
            except (TypeError, ValueError):
                return 0

        seen: dict[str, dict[str, bool]] = {}
        for r in picked_all:
            run_ = run_of(r)
            att_ = attempt_of(r)
            is_red = float(r[I_P95]) > thr
            slot = seen.setdefault(run_, {})
            slot[att_] = slot.get(att_, False) or is_red

        def _retried_green(run_: str, att_: str) -> str | None:
            """返回覆盖它的更晚且全绿的 attempt 号；没有则 None。"""
            later = [a for a, is_red in seen.get(run_, {}).items()
                     if _att_num(a) > _att_num(att_) and not is_red]
            return max(later, key=_att_num) if later else None

        units: dict[str, list[list[str]]] = {}
        for r in red:
            units.setdefault(f"{run_of(r)}:{attempt_of(r)}", []).append(r)
        ordered = sorted(units.items(), key=lambda kv: max(x[I_TS] or "" for x in kv[1]), reverse=True)
        # v0.9.527 修 0.9.520 的漏判：原先 `key, unit = ordered[0]` 先兜底，再循环覆盖，
        # 于是「窗口内每一条红都被同 run 更晚的全绿 attempt 覆盖」时，第一轮就 continue、
        # 循环结束时 key 仍是那条被覆盖的红 —— 报出「最近一次红」而其实已经转绿。
        # 实测：`--since 2026-12-21T00:00:00+08:00 --latest` 输出了 50664492995:1 (a2 全绿) 且 verdict noise。
        # 现在改成「只有真正找到未被覆盖的红才算有红」，一条都没剩就落到下面的 none 分支。
        chosen: tuple[str, list[list[str]]] | None = None
        skipped: list[str] = []
        for k_, u_ in ordered:
            run_, _, att_ = k_.partition(":")
            cover = _retried_green(run_, att_)
            if cover:
                skipped.append(f"{k_}→{cover}")
                continue
            chosen = (k_, u_)
            break
        if chosen is None:
            # 全部红都被覆盖：结论是「现在没有红」，但「跳过了几条」这个事实仍要说出来。
            sup_n = len(skipped)
            if args.json:
                print(json.dumps(_none_payload(skipped), ensure_ascii=False, sort_keys=True))
                return 0
            sup_txt = f" | superseded {sup_n} ({skipped[0]} green) | superseded_n {sup_n}"
            print(f"ABS RED | latest | none | red 0{sup_txt}")
            return 0
        key, unit = chosen
        pool_by_host = host_pools(picked_all)
        worst = max(unit, key=lambda r: float(r[I_P95]))
        tags = [tag_row(float(r[I_P95]), thr, pool_by_host[host_of(r)])[1] for r in unit]
        pctl, tag = tag_row(float(worst[I_P95]), thr, pool_by_host[host_of(worst)])
        # v0.9.516：红可能是几天前的，「最近一次红」若不标年龄会被读成「刚刚又红了」。
        # 与 0.9.505 归因行同口径：age 未知就写 unknown，不写 0.0h 冒充刚刚。
        age = age_hours(worst[I_TS])
        age_txt = "unknown" if age is None else f"{age:.1f}h"
        stale_txt = "unknown" if age is None else ("y" if age > STALE_H else "n")
        # v0.9.520：被后续全绿 attempt 覆盖的红要显式报出来，否则「跳过了几条」这件事本身被藏住。
        # v0.9.525：人类可读文案之后再跟一个机器可读键，便于 GitHub Step Summary 直接取值；
        # 没有任何跳过的行，键也不打（0 由「键缺失」表达，避免读的人误会成「跳过了 0 条红」）。
        sup_txt = f" | superseded {len(skipped)} ({skipped[0]} green) | superseded_n {len(skipped)}" if skipped else ""
        # v0.9.527 --json：字段与上面那行人类可读文本一一对应，键名固定、便于脚本取值。
        # age_h 未知时给 null（不写 0，0 会被读成「刚刚红」）；superseded_n 恒在，0 表示没跳过。
        if args.json:
            run_, _, att_ = key.partition(":")
            print(json.dumps({
                "verdict": verdict_of(tags), "red": 1, "rows": len(unit),
                "run": run_, "attempt": att_, "key": key,
                "host": host_of(worst), "ts": worst[I_TS],
                "p95": round(float(worst[I_P95]), 3), "thr": round(thr, 3),
                "host_pctl": round(pctl, 1), "host_n": len(pool_by_host[host_of(worst)]),
                "tag": tag, "age_h": None if age is None else round(age, 1),
                "stale": None if age is None else (age > STALE_H),
                "samples": len(picked_all),
                "superseded_n": len(skipped),
                "superseded": [{"key": x.split("→")[0], "green_attempt": x.split("→")[1]} for x in skipped],
            }, ensure_ascii=False, sort_keys=True))
            return 0
        print(f"ABS RED | latest | {key} | {host_of(worst)} | {worst[I_TS]} | "
              f"p95 {float(worst[I_P95]):.3f} worst | thr {thr:.3f} | host pctl {pctl:.0f} "
              f"(n {len(pool_by_host[host_of(worst)])}) | {tag} | age {age_txt} | stale {stale_txt} | "
              f"rows {len(unit)} | verdict {verdict_of(tags)}{sup_txt}")
        return 0

    # v0.9.517：宿主行补 med / p90（该宿主全部样本，不只是红行）。
    # 「这台一台机器常年 4.1」这类结论此前只能靠翻 history 手算；abs 阈值下它是判断噪声的地基。
    pool_all = host_pools(picked)

    def _pct(vals: list[float], q: float) -> float:
        """最近秩分位：取排序后第 ceil(q*n) 个（q=0.5 即中位数），不插值，和门禁统一用实测值。"""
        vs = sorted(vals)
        k = max(1, min(len(vs), int(-(-len(vs) * q // 1))))  # ceil(n*q)，纯整数运算避免浮点误差
        return vs[k - 1]

    hosts = sorted(by_host.items(), key=lambda kv: (-len(kv[1]), kv[0]))
    for host, rs in (hosts[: args.top] if args.top else hosts):
        worst = max(float(r[I_P95]) for r in rs)
        over = (worst - thr) / thr * 100.0
        runs = Counter(f"{run_of(r)}:{attempt_of(r)}" for r in rs)
        run_txt = " · ".join(f"{k}({v})" for k, v in runs.most_common(3))
        vals = pool_all.get(host, [])
        spread = f" | med {_pct(vals, 0.5):.3f} p90 {_pct(vals, 0.9):.3f} n {len(vals)}" if vals else ""
        print(f"ABS RED | host | {host} | red {len(rs)} | worst {worst:.3f} | over-thr {over:.1f}%{spread} | "
              f"newest {max(r[I_TS] for r in rs)} | runs {run_txt}")

    if red:
        runs_all = Counter(f"{run_of(r)}:{attempt_of(r)}" for r in red)
        print("ABS RED | run | units " + str(len(runs_all)) + " | top " +
              " · ".join(f"{k}({v})" for k, v in runs_all.most_common(5)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
