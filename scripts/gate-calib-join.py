#!/usr/bin/env python3
"""
gate-calib-join.py — 把 history 的 gate 行和 bench/calib 的标定探针按 run 配对，
折算成「统一探针基准下的 p95」，回答 D 方案值不值得接入（只读）。

背景（0.9.404）：
  0.9.399 造探针、0.9.400 接进 CI、0.9.402 存 artifact、0.9.403 给 history 补
  run_id——四轮下来，「探针值和这次 run 的 gate p95 到底能不能对上」没有任何
  消费方。历史结论一直停在「两小时 p95 漂 12.4%，探针也漂 16.6%，看起来同向」。
  本工具把两侧按 run 精确配对，直接算：
    - 系数 coef = p95中位 / 探针值（同一份代码、同一台机器，探针快 p95 也快）；
    - 折算值 adjusted = p95 × (参考探针 / 本次探针)，把所有 run 拉到同一基准；
    - 按 --d-thr 判 D 口径下的门禁结论，给出与真实判定的差异（flip green/red）。
  典型用法是「先 pull-ci-calib.sh 取数，再这里回放」；不写 history、不改阈值。

配对口径：
  - 行有 run_id（第 19 列，CI 行）→ 按 (run_id, run_attempt) 精确配对
    （第 20 列；calib 第 5 列/文件名 -a<N> 同 attempt 才算）；
  - 行没有 run_id（本机/旧 CI 行）→ 同 host_name + 同 cpu_model，且时间落在
    该 run 的 PRE/POST 区间（前后各放宽 --slack-sec 秒）；此时只接受 attempt=- 的旧块；
  - 探针取 --probe mean|pre|post，默认 mean（PRE 与 POST 的算术均值）。
  - 参考探针默认取所有配对 run 探针的中位，可用 --ref-probe 覆盖；
  - --ref-scope host|cpu 时，每条 run 用同 host（含 CPU/核数）或同 CPU 组所有 run
    的探针中位作参考，避免拿全局基准去折算天生快/慢的机器。

用法：
  python3 scripts/gate-calib-join.py
  python3 scripts/gate-calib-join.py --calib-dir bench/calib --d-thr 4.0
  python3 scripts/gate-calib-join.py --ref-scope host --d-thr run
  python3 scripts/gate-calib-join.py --env all --data host --json
退出码：0 正常（没有可配对的块也正常）；2 参数或输入错误。
"""
import argparse
import csv
import importlib.util
import json
import re
import statistics
import sys
from datetime import datetime, timedelta
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_HISTORY = REPO / "bench" / "perf-history.tsv"
DEFAULT_CALIB = REPO / "bench" / "calib"
ATTEMPT_FILE_RE = re.compile(r"-a([0-9]+)\.tsv$")


def load_module(name, filename):
    """复用 gate-threshold.py 的行解析与 gate-run-audit.py 的口径函数。"""
    path = REPO / "scripts" / filename
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def pad(row, width=20):
    return row + [""] * (width - len(row)) if len(row) < width else row


def row_data(row):
    value = row[17].strip().lower() if len(row) > 17 else ""
    return "chroot" if value == "chroot" else "host"


def row_run_id(row):
    return row[18].strip() if len(row) > 18 and row[18].strip() else "-"


def row_run_attempt(row):
    return row[19].strip() if len(row) > 19 and row[19].strip() else "-"


def parse_ts(text):
    try:
        return datetime.fromisoformat(text.strip())
    except ValueError:
        return None


def attempt_from_file(path):
    """新 artifact 名自带 -a<N>，供 15 列旧表或表头缺 attempt 时兜底。"""
    match = ATTEMPT_FILE_RE.search(path.name)
    return match.group(1) if match else "-"


def load_blocks(calib_dir):
    blocks = []
    if not calib_dir.is_dir():
        return blocks
    by_key = {}
    for path in sorted(calib_dir.glob("perf-calib-*.tsv")):
        with path.open(encoding="utf-8", errors="replace") as handle:
            rows = list(csv.DictReader(handle, delimiter="\t"))
        if not rows:
            continue
        attempt = (rows[0].get("run_attempt") or "").strip() or attempt_from_file(path)
        block = {
            "file": path.name,
            "run": (rows[0].get("run_id") or "-").strip() or "-",
            "attempt": attempt or "-",
            "host": (rows[0].get("host_name") or "").strip(),
            "cpu": (rows[0].get("cpu_model") or "").strip(),
            "cores": (rows[0].get("cores") or "").strip(),
            "phases": {},
        }
        for row in rows:
            phase = (row.get("phase") or "").strip().lower()
            ts = parse_ts(row.get("timestamp") or "")
            try:
                ms = float(row.get("total_med_ms") or "")
            except ValueError:
                continue
            if ts is None or ms <= 0 or phase not in ("pre", "post", "single"):
                continue
            block["phases"][phase] = (ts, ms)
        if not block["phases"]:
            continue
        # 同一个 (run_id, attempt) 若有多份文件（旧名+新名或重复下载），后读到的覆盖同名 phase，
        # 避免同一套 gate 行被两个块重复配对。
        key = (block["run"], block["attempt"])
        if key in by_key:
            by_key[key]["phases"].update(block["phases"])
        else:
            by_key[key] = block
            blocks.append(block)
    blocks.sort(key=lambda b: min(v[0] for v in b["phases"].values()))
    return blocks


def block_probe(block, probe):
    phases = block["phases"]
    if probe == "pre":
        return phases.get("pre") or phases.get("post") or phases.get("single")
    if probe == "post":
        return phases.get("post") or phases.get("pre") or phases.get("single")
    values = [phases[key][1] for key in ("pre", "post", "single") if key in phases]
    first_ts = min(phases[key][0] for key in phases)
    return first_ts, sum(values) / len(values)


def block_window(block, slack):
    times = [value[0] for value in block["phases"].values()]
    return min(times) - timedelta(seconds=slack), max(times) + timedelta(seconds=slack)


def match_block(row, ts, blocks, slack):
    """run_id 优先且 attempt 必须相同；没有 run_id 时按 host+cpu+时间窗，
    但只接受没有 attempt 的旧块，避免把重跑探针配到不可追溯的旧行。"""
    rid = row_run_id(row)
    att = row_run_attempt(row)
    for block in blocks:
        if rid != "-" and block["run"] == rid and block["attempt"] == att:
            return block
    if rid != "-" or att != "-":
        return None
    best = None
    best_gap = None
    for block in blocks:
        if block["attempt"] != "-":
            continue
        if block["host"] != row[12].strip() or block["cpu"] != row[10].strip():
            continue
        start, end = block_window(block, slack)
        if ts < start or ts > end:
            continue
        mid = start + (end - start) / 2
        gap = abs((ts - mid).total_seconds())
        if best_gap is None or gap < best_gap:
            best, best_gap = block, gap
    return best


def pct(values):
    if len(values) < 2:
        return 0.0
    med = statistics.median(values)
    if med <= 0:
        return 0.0
    return (max(values) - min(values)) / med * 100.0


def fmt(value, digits=3):
    return f"{value:.{digits}f}"


def main(argv=None):
    ap = argparse.ArgumentParser(description="把 history 门禁行与标定探针按 run 配对折算（只读）")
    ap.add_argument("--history", default=str(DEFAULT_HISTORY), help="history 表路径")
    ap.add_argument("--calib-dir", default=str(DEFAULT_CALIB), help="标定 TSV 目录")
    ap.add_argument("--env", default="ci", choices=["ci", "local", "all"], help="只看某个 env")
    ap.add_argument("--data", default="host", choices=["host", "chroot", "all"], help="数据口径")
    ap.add_argument("--probe", default="mean", choices=["mean", "pre", "post"], help="探针取值")
    ap.add_argument("--ref-probe", type=float, default=None, help="参考探针（覆盖所有 run）")
    ap.add_argument("--ref-scope", default="global", choices=["global", "host", "cpu"],
                    help="参考探针口径：global 全局中位；host/cpu 用同组所有 run 的中位")
    ap.add_argument("--d-thr", default="4.0",
                    help="D 口径的折算 p95 阈值（ms）；run = 每条 run 用自身 gate thr")
    ap.add_argument("--slack-sec", type=int, default=180, help="时间窗前后放宽秒数")
    ap.add_argument("--pair-tol", type=float, default=3.0, help="同机相邻 run 的残差容忍（百分点）")
    ap.add_argument("--json", action="store_true", help="输出 JSON")
    args = ap.parse_args(argv)

    history = Path(args.history)
    if not history.exists():
        print(f"CALIB JOIN FAIL: history 不存在：{history}", file=sys.stderr)
        return 2
    if args.slack_sec < 0:
        print("CALIB JOIN FAIL: --slack-sec 不能为负", file=sys.stderr)
        return 2
    d_thr_run = args.d_thr.strip().lower() == "run"
    fixed_d_thr = 4.0
    if not d_thr_run:
        try:
            fixed_d_thr = float(args.d_thr)
        except ValueError:
            print(f"CALIB JOIN FAIL: --d-thr 必须是正数或 run（得到 {args.d_thr}）", file=sys.stderr)
            return 2
        if fixed_d_thr <= 0:
            print("CALIB JOIN FAIL: --d-thr 必须为正", file=sys.stderr)
            return 2
    if args.ref_probe is not None and args.ref_probe <= 0:
        print("CALIB JOIN FAIL: --ref-probe 必须为正", file=sys.stderr)
        return 2

    gate = load_module("_gate_threshold", "gate-threshold.py")
    # v0.9.499：与生产基线同口径剔除 host 指纹与 CPU/核数不一致的坏行——
    # gate-threshold / gate-baseline-audit / gate-backtest / filter_perf_history 都已拒绝这类行，
    # 此前 calib join 漏了这一步，会让 D 矩阵把基线根本不承认的坏样本算成一次 run。
    rows = [pad(r) for r in gate.read_rows(history)]
    rows = [
        r for r in rows
        if gate.host_key_matches(r)
        and (args.env == "all" or r[7].strip() == args.env)
        and (args.data == "all" or row_data(r) == args.data)
    ]
    blocks = load_blocks(Path(args.calib_dir))

    # v0.9.412：calib 也带 attempt 后，按 (run_id, attempt) 配对；同一 run 的 a1/a2
    # 各自独立成块，不再整 run 跳过。旧 15 列块 attempt=-，只与旧 history 行配对。
    matched = {}
    no_probe = 0
    for row in rows:
        ts = parse_ts(row[0])
        if ts is None:
            no_probe += 1
            continue
        block = match_block(row, ts, blocks, args.slack_sec)
        if block is None:
            no_probe += 1
            continue
        matched.setdefault(id(block), []).append((ts, row))

    if not matched:
        if args.json:
            print(json.dumps({"blocks": 0, "rows": len(rows), "matched": 0}, ensure_ascii=False))
        else:
            print(
                f"CALIB JOIN | history {history} | calib {Path(args.calib_dir)} | env {args.env}"
                f" | data {args.data} | blocks 0 | rows {len(rows)} | matched 0"
                f" | no-probe {len(rows)} | note 没有可配对的标定块"
            )
        return 0

    entries = []
    for block in blocks:
        group = matched.get(id(block))
        if not group:
            continue
        group.sort(key=lambda item: item[0])
        probe_ts, probe_ms = block_probe(block, args.probe)
        p95s = [float(row[4]) for _, row in group]
        thrs = [float(row[8]) for _, row in group if row[8].strip()]
        gates = [row[15].strip().lower() for _, row in group]
        verdict = "fail" if any(value == "fail" for value in gates) else "ok"
        entries.append({
            "run": block["run"],
            "run_attempt": block["attempt"],
            "file": block["file"],
            "host": block["host"],
            "cpu": block["cpu"],
            "cores": block["cores"],
            "n": len(group),
            "p95_med": statistics.median(p95s),
            "p95_min": min(p95s),
            "p95_max": max(p95s),
            "thr": statistics.median(thrs) if thrs else 0.0,
            "gate": verdict,
            "probe": probe_ms,
            "first_ts": group[0][0].isoformat(),
        })

    global_ref = args.ref_probe
    if global_ref is None:
        global_ref = statistics.median(e["probe"] for e in entries)
    # D 的参考基准可以按「全局」或「同机/同 CPU」取。逐 run 阈值场景下，机器速度
    # 要与同组自己的历史比；全局中位会把 9V45 这类天生快的机器折算成慢机器。
    scope_groups = {}
    for entry in entries:
        if args.ref_scope == "host":
            key = (entry["host"], entry["cpu"], entry["cores"])
        else:
            key = (entry["cpu"], entry["cores"])
        scope_groups.setdefault(key, []).append(entry)
    for entry in entries:
        entry["coef"] = entry["p95_med"] / entry["probe"] if entry["probe"] else 0.0
        if args.ref_probe is not None:
            entry["ref_probe"], entry["ref_source"] = global_ref, "fixed"
        elif args.ref_scope == "global":
            entry["ref_probe"], entry["ref_source"] = global_ref, "global"
        else:
            key = ((entry["host"], entry["cpu"], entry["cores"])
                   if args.ref_scope == "host" else (entry["cpu"], entry["cores"]))
            probes = [e["probe"] for e in scope_groups[key] if e["probe"] > 0]
            if probes:
                entry["ref_probe"], entry["ref_source"] = statistics.median(probes), args.ref_scope
            else:
                entry["ref_probe"], entry["ref_source"] = global_ref, "global"
        entry["adjusted"] = (entry["p95_med"] * entry["ref_probe"] / entry["probe"]
                             if entry["probe"] else 0.0)
        # --d-thr run：用当前 run 自己的 gate thr 判折算 p95，回答「只做校准、不换阈值会不会翻」。
        if d_thr_run and entry["thr"] > 0:
            entry["d_thr"] = entry["thr"]
            entry["d_thr_source"] = "run"
        else:
            entry["d_thr"] = fixed_d_thr
            entry["d_thr_source"] = "fixed"
        entry["d_state"] = "pass" if entry["adjusted"] <= entry["d_thr"] else "fail"
        entry["d_margin"] = (entry["d_thr"] - entry["adjusted"]) / entry["d_thr"] * 100.0
        if entry["gate"] == "fail" and entry["d_state"] == "pass":
            entry["flip"] = "green"
        elif entry["gate"] == "ok" and entry["d_state"] == "fail":
            entry["flip"] = "red"
        else:
            entry["flip"] = "-"

    entries.sort(key=lambda e: e["first_ts"])
    pairs = []
    by_host = {}
    for entry in entries:
        by_host.setdefault((entry["host"], entry["cpu"], entry["cores"]), []).append(entry)
    for _, group in sorted(by_host.items()):
        group.sort(key=lambda e: e["first_ts"])
        for prev, cur in zip(group, group[1:]):
            p95_ratio = (cur["p95_med"] / prev["p95_med"] - 1.0) * 100.0 if prev["p95_med"] else 0.0
            probe_ratio = (cur["probe"] / prev["probe"] - 1.0) * 100.0 if prev["probe"] else 0.0
            residual = p95_ratio - probe_ratio
            pairs.append({
                "host": cur["host"],
                "cpu": cur["cpu"],
                "prev": prev["run"],
                "prev_attempt": prev["run_attempt"],
                "cur": cur["run"],
                "cur_attempt": cur["run_attempt"],
                "p95_prev": prev["p95_med"],
                "p95_cur": cur["p95_med"],
                "p95_ratio_pct": p95_ratio,
                "probe_prev": prev["probe"],
                "probe_cur": cur["probe"],
                "probe_ratio_pct": probe_ratio,
                "residual_pp": residual,
                "same_speed": abs(residual) <= args.pair_tol,
            })
    coefs = [e["coef"] for e in entries]
    adjusted = [e["adjusted"] for e in entries]
    raw = [e["p95_med"] for e in entries]
    # host/cpu 口径下每条 run 的参考不同，跨组 adjusted 不可直接比。
    # 汇总只报「组内最大极差」，否则会把 9V45 的自身基准和 9V74 的组中位混成 54%。
    if args.ref_scope in ("host", "cpu") and args.ref_probe is None:
        adj_spread = max((pct([e["adjusted"] for e in group]) for group in scope_groups.values()),
                         default=0.0)
        adj_spread_scope = f"within-{args.ref_scope}"
    else:
        adj_spread = pct(adjusted)
        adj_spread_scope = "global"
    flips_green = sum(1 for e in entries if e["flip"] == "green")
    flips_red = sum(1 for e in entries if e["flip"] == "red")
    summary = {
        "blocks": len(entries),
        "rows": len(rows),
        "matched": sum(e["n"] for e in entries),
        "no_probe": no_probe,
        "ref_probe": global_ref,
        "ref_scope": "fixed" if args.ref_probe is not None else args.ref_scope,
        "d_thr": "run" if d_thr_run else fixed_d_thr,
        "coef_min": min(coefs),
        "coef_med": statistics.median(coefs),
        "coef_max": max(coefs),
        "coef_spread_pct": pct(coefs),
        "raw_spread_pct": pct(raw),
        "adj_min": min(adjusted),
        "adj_med": statistics.median(adjusted),
        "adj_max": max(adjusted),
        "adj_spread_pct": adj_spread,
        "adj_spread_scope": adj_spread_scope,
        "d_margin_min_pct": min(e["d_margin"] for e in entries),
        "flips_green": flips_green,
        "flips_red": flips_red,
        "pairs": pairs,
    }

    if args.json:
        print(json.dumps({"runs": entries, "pairs": pairs, "summary": summary}, ensure_ascii=False, indent=1))
        return 0

    print(
        f"CALIB JOIN | history {history} | calib {Path(args.calib_dir)} | env {args.env}"
        f" | data {args.data} | probe {args.probe} | blocks {summary['blocks']}"
        f" | rows {summary['rows']} | matched {summary['matched']} | no-probe {summary['no_probe']}"
        f" | ref-probe {fmt(global_ref)} | ref-scope {summary['ref_scope']} | d-thr {'run' if d_thr_run else fmt(fixed_d_thr)}"
    )
    for entry in entries:
        print(
            f"CALIB JOIN RUN | run {entry['run']} a{entry['run_attempt']}"
            f" | cpu {entry['cpu']} | cores {entry['cores']}"
            f" | n {entry['n']} | p95-med {fmt(entry['p95_med'])}"
            f" | p95-range {fmt(entry['p95_min'])}-{fmt(entry['p95_max'])}"
            f" | thr {fmt(entry['thr'])} | gate {entry['gate']}"
            f" | probe {fmt(entry['probe'])} | coef {fmt(entry['coef'], 4)}"
            f" | adjusted {fmt(entry['adjusted'])} | ref {fmt(entry['ref_probe'])} {entry['ref_source']}"
            f" | D {entry['d_state']} @ {fmt(entry['d_thr'])}"
            f" | d-margin {entry['d_margin']:+.1f}% | flip {entry['flip']}"
        )
    print(
        f"CALIB JOIN SUMMARY | coef min {fmt(summary['coef_min'], 4)} med {fmt(summary['coef_med'], 4)}"
        f" max {fmt(summary['coef_max'], 4)} spread {summary['coef_spread_pct']:.1f}%"
        f" | adjusted min {fmt(summary['adj_min'])} med {fmt(summary['adj_med'])}"
        f" max {fmt(summary['adj_max'])} spread {summary['adj_spread_pct']:.1f}% ({summary['adj_spread_scope']})"
        f" | raw-p95 spread {summary['raw_spread_pct']:.1f}%"
        f" | d-margin-min {summary['d_margin_min_pct']:+.1f}%"
        f" | flips green {summary['flips_green']} red {summary['flips_red']}"
    )
    for pair in pairs:
        print(
            f"CALIB JOIN PAIR | host {pair['host']} | cpu {pair['cpu']}"
            f" | prev {pair['prev']} a{pair['prev_attempt']} -> cur {pair['cur']} a{pair['cur_attempt']}"
            f" | p95 {fmt(pair['p95_prev'])}->{fmt(pair['p95_cur'])} ({pair['p95_ratio_pct']:+.1f}%)"
            f" | probe {fmt(pair['probe_prev'])}->{fmt(pair['probe_cur'])} ({pair['probe_ratio_pct']:+.1f}%)"
            f" | residual {pair['residual_pp']:+.1f}pp"
            f" | same-speed {'yes' if pair['same_speed'] else 'no'}"
        )
    if no_probe:
        print(f"CALIB JOIN NOTE | no-probe {no_probe} 行（旧行没有探针或不在 PRE/POST 窗口，不参与折算）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
