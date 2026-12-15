#!/usr/bin/env python3
"""
gate-baseline-audit.py — 按宿主审计 ratio 基线的「自伤率」，并对比 median / p75 两种取法。

背景（0.9.395）：
  9V45 那台 CI 机器的 host 窗口 n=9、med 1.996、p75 2.233、max 2.497，
  而当前 thr = 1.996 × 1.15 = 2.295——**基线自己那批样本里就有 2/9 超过自己的阈值**。
  也就是说，不管你代码多稳，只要这次落到慢一点的那台同标签机器，按 median 判就必然红。
  这不是「机器今天慢」一句话能解释的，是 median ×1.15 比窗口自身的 p75 还窄。

0.9.451：新增 cap 压制只读核算。thr = min(cap, 宿主中位×factor)，所以当宿主自身
  基线 ×factor 超过 cap 时，ratio 门禁实际变成固定 cap 墙，有效倍率 eff_factor
  = cap/中位 < factor——**宿主越慢，允许的相对涨幅越小**。输出 cap-bound 宿主数/
  样本数/最小 eff_factor，并支持 --cap-sweep 对比多档 cap 各会压住多少宿主。

0.9.447：新增 --include-red 只读对比。默认仍只收 gate=ok（现行门禁口径）；
加该开关后把数值合法的 gate=fail 行也算进窗口，用来量化“基线吸收红样本”会让
自伤率/阈值变成什么，不改变任何 gate 行为。
  - 默认选样与门禁一致：只取同 env、host 指纹合法、sample_usable（gate=fail 不进基线）；
    --include-red 只放宽 gate/margin 检查，仍要求 p95/thr 数值合法；
  - 每个宿主只取最近 --window 条（默认 10）；
  - 对每个宿主同时算 median×factor 与 p75×factor 两档 thr（都受 cap 封顶），
    并数「窗口内有多少条样本会超过自己的 thr」；
  - 输出的自伤率是**静态上界**，不代表首跑必红（慢样本自己会托高后续 baseline）；
    它回答的是「这批样本的分布与当前阈值是否自洽」。

用法：
  python3 scripts/gate-baseline-audit.py                 # env ci，只看 >=3 条的宿主
  python3 scripts/gate-baseline-audit.py --env all --min-n 2
  python3 scripts/gate-baseline-audit.py --cap-sweep 4.0,4.2,4.5
  python3 scripts/gate-baseline-audit.py --json
退出码：0 正常；2 参数/输入错误。
"""
import argparse
import importlib.util
import json
import statistics
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lib_bands import band_profile, format_age, render_bands  # noqa: E402  （唯一档位口径，v0.9.468）

REPO = Path(__file__).resolve().parent.parent
DEFAULT_HISTORY = REPO / "bench" / "perf-history.tsv"
DEFAULT_CONFIG = REPO / "bench" / "perf" / "thresholds.json"


def load_gate_module():
    """复用 gate-threshold.py 的选样口径，避免第二份 sample_usable 定义漂移。"""
    path = REPO / "scripts" / "gate-threshold.py"
    spec = importlib.util.spec_from_file_location("_gate_threshold", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def parse_ts(text):
    """解析 history 的 timestamp 列。无时区按 +08:00（仓库历史数据都在这个时区）。"""
    raw = (text or "").strip()
    if not raw:
        return None
    try:
        dt = datetime.fromisoformat(raw)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone(timedelta(hours=8)))
    return dt


def p75(values):
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    _, _, q75 = statistics.quantiles(ordered, n=4, method="inclusive")
    return q75


def numeric_ok(row, cap):
    """只校验数值字段，不看 gate/margin；用于 --include-red。"""
    try:
        p95 = float(row[4])
        thr = float(row[8])
    except (IndexError, ValueError):
        return False
    return p95 > 0 and 0 < thr <= cap


def collect_groups(rows, env, cap, include_red=False):
    """按 (cpu, cores, host) 分组，口径与 audit 完全同一份（v0.9.464 抽出）。

    抽出来的原因：尾扫（tail scan）必须和主审计用同一批样本，否则又是「同一份数据两套口径」——
    这个坑 0.9.454~0.9.456 已经花三个版本收口过。
    """
    gate = load_gate_module()
    groups = {}
    for row in rows:
        if env != "all" and row[7] != env:
            continue
        if not gate.host_key_matches(row):
            continue
        if include_red:
            if not numeric_ok(row, cap):
                continue
        elif not gate.sample_usable(row, cap_ms=cap):
            # v0.9.456：样本筛选必须跟 `--cap` 走，否则 `--cap 4.2` 仍按 4.0 筛样本，
            # 而 --include-red 分支用的是 numeric_ok(row, cap)——两条分支 cap 不同源。
            continue
        key = (row[10].strip() or "-", row[11].strip() or "-", row[12].strip() or "-")
        groups.setdefault(key, []).append(row)
    return groups


def tail_scan(groups, ks, window, cap, factor, now, stale_after=24.0):
    """按窗口尾部 k 条重算 med/max/thr-raw/wall，回答「这堵墙对窗口宽度有多敏感」。

    动机（v0.9.464）：0.9.462 发现 EPYC 7763 的 wall 1.7% 由 21.6 小时前的样本撑着，
    尾 4 条只有 7.6%。那次是手算的——手算不能复现、不能进 CI、也没法给别的宿主算。
    cap 拍板需要一条曲线而不是一个点，所以做成只读参数。
    """
    out = []
    for (cpu, cores, host), group_rows in groups.items():
        win = group_rows[-window:]
        if not win:
            continue
        stamps = [(parse_ts(r[0]), float(r[4])) for r in win]
        keep = [(t, v) for t, v in stamps if t is not None]
        newest_h = ((now - max(t for t, _ in keep)).total_seconds() / 3600.0) if keep else 0.0
        slices = []
        for k in ks:
            if k < 1 or k > len(win):
                continue
            tail = win[-k:]
            vals = [float(r[4]) for r in tail]
            med = statistics.median(vals)
            mx = max(vals)
            thr_raw = med * factor
            wall = ((cap - mx) / cap * 100.0) if cap > 0 else 0.0
            stamps_k = [(parse_ts(r[0]), float(r[4])) for r in tail]
            keep_k = [(t, v) for t, v in stamps_k if t is not None]
            oldest = min((t for t, _ in keep_k), default=None)
            slices.append({
                "k": k,
                "n": len(vals),
                "median": med,
                "max": mx,
                "thr_raw": thr_raw,
                "wall": wall,
                "cap_binds": thr_raw > cap + 1e-9,
                "oldest": oldest.strftime("%Y-%m-%dT%H:%M") if oldest else "-",
            })
        out.append({"cpu": cpu, "cores": cores, "host": host, "n": len(win),
                    "newest_h": newest_h, "slices": slices})
    return out


def audit(rows, env, window, cap, factor, min_n, include_red=False, now=None, stale_after=24.0,
          band_ms=0.3):
    """按宿主审计基线自伤率。now/stale_after 只影响 age 形状字段，不影响任何判定。"""
    if now is None:
        now = datetime.now(timezone.utc)
    groups = collect_groups(rows, env, cap, include_red)

    out = []
    for key, group_rows in groups.items():
        cpu, cores, host = key
        rows_window = group_rows[-window:]
        vals = [float(r[4]) for r in rows_window]
        if len(vals) < min_n:
            continue
        # v0.9.448：基线窗口覆盖了几个 run；只有一个 run 时阈值等于用同一轮自证。
        run_keys = set()
        for r in rows_window:
            rid = r[18].strip() if len(r) > 18 else ""
            run_keys.add(rid if rid and rid != "-" else "ts:" + r[0])
        runs = len(run_keys)
        med = statistics.median(vals)
        q75 = p75(vals)
        # v0.9.451：cap 是绝对上限，会吃掉部分相对余量。
        # thr_raw 是本宿主按 median×factor 应有的阈值；thr_median 是 cap 截断后的实际阈值。
        # cap_binds 为真时，这台机器的 ratio 门禁已退化成「固定 cap 墙」，
        # 有效倍率 eff_factor = cap/median < factor —— 宿主越慢，允许的相对涨幅越小。
        thr_raw = med * factor
        thr_median = min(cap, thr_raw)
        row = {
            "cpu": cpu,
            "cores": cores,
            "host": host,
            "n": len(vals),
            "runs": runs,
            "single_run": runs == 1 and len(vals) > 1,
            "min": min(vals),
            "median": med,
            "p75": q75,
            "max": max(vals),
            "thr_raw": thr_raw,
            "thr_median": thr_median,
            "cap_binds": thr_raw > cap + 1e-9,
            # v0.9.457：CAP-BOUND 的宿主被钉在 cap 上，窗口最慢一条离墙还有多少是拍板 cap 时
            # 最直观的数字——eff_factor 说「只允许涨 9.3%」，wall 说「该机器实测 max 离 4.0 只剩 1.7%」。
            "cap_margin": ((cap - max(vals)) / cap * 100.0) if cap > 0 else 0.0,
            "eff_factor": (thr_median / med) if med > 0 else 0.0,
            "over_median": sum(1 for v in vals if v > thr_median + 1e-9),
            "thr_p75": min(cap, q75 * factor),
            "over_p75": sum(1 for v in vals if v > min(cap, q75 * factor) + 1e-9),
        }
        # v0.9.462：窗口的时间形状。`wall`/`max` 只说明「最慢那条离 cap 多远」，
        # 不说明「那条是什么时候测的」——10 条样本里混着三天前的老值，wall 1.7% 就是旧账。
        # 这里给出 span（窗口跨度）/ newest（最新一条多久前）/ maxage（max 那条多久前）/ stale（超过阈值的条数）。
        stamps = [(parse_ts(r[0]), float(r[4])) for r in rows_window]
        stamps = [(t, v) for t, v in stamps if t is not None]
        span_h = newest_h = maxage_h = 0.0
        stale = 0
        if stamps:
            newest_ts = max(t for t, _ in stamps)
            oldest_ts = min(t for t, _ in stamps)
            span_h = (newest_ts - oldest_ts).total_seconds() / 3600.0
            newest_h = (now - newest_ts).total_seconds() / 3600.0
            max_v = max(vals)
            max_ts = next(t for t, v in stamps if abs(v - max_v) < 1e-9)
            maxage_h = (now - max_ts).total_seconds() / 3600.0
            stale = sum(1 for t, _ in stamps if (now - t).total_seconds() / 3600.0 > stale_after)
        row["span_h"] = span_h
        row["newest_h"] = newest_h
        row["maxage_h"] = maxage_h
        row["stale"] = stale
        row["stale_after"] = stale_after
        # v0.9.465：档位档案。单档宿主的 bands 只有一条，等于什么都没多说；
        # 双峰宿主才是拍板材料，所以默认只打印多档宿主（见 main 里的 band_n >= 2）。
        row["bands"] = band_profile([(float(r[4]), parse_ts(r[0])) for r in rows_window],
                                    now, band_ms)
        row["band_n"] = len(row["bands"])
        row["band_ms"] = band_ms
        out.append(row)
    out.sort(key=lambda r: (-(r["over_median"] / r["n"]), -r["n"], r["cpu"], r["host"]))
    return out


def pct(over, n):
    return (over / n * 100.0) if n else 0.0


def main(argv=None):
    ap = argparse.ArgumentParser(description="按宿主审计 ratio 基线的自伤率（median vs p75，只读）")
    ap.add_argument("--history", default=str(DEFAULT_HISTORY))
    ap.add_argument("--config", default=str(DEFAULT_CONFIG))
    ap.add_argument("--env", default="ci", choices=["ci", "local", "all"])
    ap.add_argument("--window", type=int, default=None, help="每个宿主取最近 N 条（默认读配置 window=10）")
    ap.add_argument("--cap", type=float, default=None)
    ap.add_argument("--factor", type=float, default=None)
    ap.add_argument("--min-n", type=int, default=3, help="只审计窗口 >= N 条的宿主（默认 3）")
    ap.add_argument("--include-red", action="store_true",
                    help="只读对比：把数值合法的 gate=fail 行也算进窗口（默认不收）")
    ap.add_argument("--cap-sweep", default="", metavar="4.0,4.2,4.5",
                    help="只读：对这几档 cap 分别统计有多少宿主会被 cap 压制")
    ap.add_argument("--now", default="",
                    help="只读：age 形状的「现在」（ISO8601，默认取系统时间；回放旧数据时指定可复现）")
    ap.add_argument("--stale-after", type=float, default=24.0,
                    help="只读：窗口样本超过多少小时算 stale（默认 24）")
    ap.add_argument("--tail-scan", default="", metavar="3,4,5,8,10",
                    help="只读：按窗口尾部 k 条重算 med/max/thr-raw/wall（看墙对窗口宽度的敏感度）")
    ap.add_argument("--tail-scan-host", default="",
                    help="只读：只扫这台 host（默认取 CAP-BOUND 宿主，没有则取最慢一台）")
    ap.add_argument("--bands", action="store_true",
                    help="只读：给所有宿主打印档位档案（默认只打多档宿主）")
    ap.add_argument("--band-ms", type=float, default=0.3,
                    help="只读：档位切分间隔（毫秒，默认 0.3）")
    ap.add_argument("--focus-host", default="", metavar="HOST",
                    help="只读：把审计面收窄到这台 host（红跑探针用，配合 --focus-cpu）")
    ap.add_argument("--focus-cpu", default="",
                    help="只读：同名 host 对应过多种 CPU，这里再按 cpu_model 收窄")
    ap.add_argument("--focus-line", action="store_true",
                    help="只读：只打一行 HOST FOCUS（本次红的宿主窗口长什么样）")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    try:
        cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"BASELINE AUDIT FAIL: 读配置失败 {args.config}: {exc}", file=sys.stderr)
        return 2
    window = args.window if args.window is not None else int(cfg.get("window", 10))
    cap = args.cap if args.cap is not None else float(cfg.get("cap_ms", 4.0))
    factor = args.factor if args.factor is not None else float(cfg.get("ratio_factor", 1.15))
    if window < 1 or cap <= 0 or factor <= 1.0:
        print(f"BASELINE AUDIT FAIL: 非法参数 window={window} cap={cap} factor={factor}", file=sys.stderr)
        return 2

    gate = load_gate_module()
    rows = gate.read_rows(Path(args.history))
    if not rows:
        print(f"BASELINE AUDIT FAIL: history 为空或不可读 {args.history}", file=sys.stderr)
        return 2

    sweep_caps = []
    for item in [x.strip() for x in args.cap_sweep.split(",") if x.strip()]:
        try:
            value = float(item)
        except ValueError:
            print(f"BASELINE AUDIT FAIL: 非法 --cap-sweep 取值 {item}", file=sys.stderr)
            return 2
        if value <= 0:
            print(f"BASELINE AUDIT FAIL: --cap-sweep 必须为正数 {item}", file=sys.stderr)
            return 2
        sweep_caps.append(value)

    now = None
    if args.now.strip():
        now = parse_ts(args.now)
        if now is None:
            print(f"BASELINE AUDIT FAIL: 非法 --now {args.now}", file=sys.stderr)
            return 2
    if args.stale_after <= 0:
        print(f"BASELINE AUDIT FAIL: 非法 --stale-after {args.stale_after}", file=sys.stderr)
        return 2
    if args.band_ms <= 0:
        print(f"BASELINE AUDIT FAIL: 非法 --band-ms {args.band_ms:g}", file=sys.stderr)
        return 2
    # v0.9.475：`--focus-host/--focus-cpu` 把审计面收窄到「本次红的这台」。
    # 动机是 0.9.474 那次真红：探针只打 cap-bound 宿主与多档宿主，而失败的 9V45
    # 是 ratio 红（cap 没钉住、窗口单档），四段输出全在讲别人的 cap 墙——
    # 取证链在「红的是谁」这一步是断的。收窄只在展示层，判定口径一位不动。
    focus_host = args.focus_host.strip()
    focus_cpu = args.focus_cpu.strip()
    focus_miss = False
    if focus_host:
        def _same_host(row):
            if row["host"].strip() != focus_host:
                return False
            if not focus_cpu:
                return True
            want = " ".join(focus_cpu.split()).lower()
            got = " ".join(row["cpu"].split()).lower()
            return got == want
        # min_n 在聚焦时要放宽到 1：一台只留下 2 条样本的宿主恰恰最该被看见，
        # 而 --min-n 的默认 3 是为了避免全表被单条宿主噪音撑大。
        result_all = audit(rows, args.env, window, cap, factor, 1 if focus_host else args.min_n,
                           args.include_red, now=now, stale_after=args.stale_after,
                           band_ms=args.band_ms)
        picked = [r for r in result_all if _same_host(r)]
        if picked:
            result = picked
        else:
            result = result_all
            focus_miss = True
    else:
        result = audit(rows, args.env, window, cap, factor, args.min_n, args.include_red,
                       now=now, stale_after=args.stale_after, band_ms=args.band_ms)
    if args.focus_line:
        # 一行说清「本次红的宿主，它的基线窗口长什么样」。字段全部取自 audit 的同一份
        # 计算结果，探针不再自己拼数字；未命中就明说未命中，不许拿全表顶替。
        if not focus_host:
            print("FOCUS LINE FAIL: 需要 --focus-host", file=sys.stderr)
            return 2
        if focus_miss or not result:
            print(f"HOST FOCUS MISS | host {focus_host} | cpu {focus_cpu or '-'} | "
                  f"history 里没有该 (cpu, host) 的合规样本")
            return 0
        r = result[0]
        print(f"HOST FOCUS | cpu {r['cpu']} | cores {r['cores']} | host {r['host']} | "
              f"n {r['n']} | runs {r['runs']} | med {r['median']:.3f} | max {r['max']:.3f} | "
              f"thr-raw {r['thr_raw']:.3f} | cap-binds {'y' if r['cap_binds'] else 'n'} | "
              f"bands {r['band_n']} | newest {format_age(r['newest_h'])} | "
              f"stale {r['stale']}/{r['n']}")
        return 0

    scan_ks = []
    for item in [x.strip() for x in args.tail_scan.split(",") if x.strip()]:
        try:
            value = int(item)
        except ValueError:
            print(f"BASELINE AUDIT FAIL: 非法 --tail-scan 取值 {item}", file=sys.stderr)
            return 2
        if value < 1:
            print(f"BASELINE AUDIT FAIL: --tail-scan 必须为正整数 {item}", file=sys.stderr)
            return 2
        scan_ks.append(value)
    scan_now = now if now is not None else datetime.now(timezone.utc)
    scan_rows = []
    if scan_ks:
        # 选中粒度必须是 (cpu, cores, host) 三元组，不能只用 host 名：
        # 同一个 runner 名（runnervmdxvd2）在 history 里对应 EPYC 7763 / 9V45 / Xeon 6973P-C
        # 多种 CPU，只按名字选会把无关机器一起扫出来，读数的人第一眼就分不清哪行是自己要的。
        if focus_host and not focus_miss:
            # 聚焦时只扫这一台：红跑最需要的就是「它自己的窗口对宽度有多敏感」。
            picked_keys = [(r["cpu"], r["cores"], r["host"]) for r in result]
        elif args.tail_scan_host.strip():
            wanted = args.tail_scan_host.strip()
            picked_keys = [k for k in [tuple(x) for x in
                                       [(r["cpu"], r["cores"], r["host"]) for r in result]]
                           if k[2] == wanted]
        else:
            bound = [(r["cpu"], r["cores"], r["host"]) for r in result if r["cap_binds"]]
            picked_keys = bound or [(r["cpu"], r["cores"], r["host"]) for r in result[:1]]
        picked_keys = picked_keys[:3]
        all_groups = collect_groups(rows, args.env, cap, args.include_red)
        for key_i, _group in all_groups.items():
            if key_i not in picked_keys:
                continue
            single = {key_i: _group}
            scan_rows.extend(tail_scan(single, scan_ks, window, cap, factor, scan_now,
                                       stale_after=args.stale_after))
    total = sum(r["n"] for r in result)
    over_med = sum(r["over_median"] for r in result)
    over_p75 = sum(r["over_p75"] for r in result)
    bound_hosts = [r for r in result if r["cap_binds"]]
    bound_n = sum(r["n"] for r in bound_hosts)
    min_eff = min((r["eff_factor"] for r in result), default=0.0)
    # 只有被 cap 钉住的宿主才有「墙」；对没钉住的宿主，真约束是 raw 阈值而不是 cap。
    min_wall = min((r["cap_margin"] for r in bound_hosts), default=0.0)
    # 解开全部压制所需的 cap：cap 是移动目标（绿色样本滚动会让宿主中位缓慢上移），
    # 0.9.451 时 4.2 就够，现在 4.210 才够 —— 拍板时看这一格而不是记死某个数。
    cap_need = max((r["thr_raw"] for r in bound_hosts), default=0.0)
    # 窗口时间形状的最差值：最老的 max 样本有多老、哪个窗口 stale 最多。
    maxage_worst = max((r["maxage_h"] for r in result), default=0.0)
    stale_worst = max(((r["stale"], r["n"]) for r in result), default=(0, 0))
    # 只换 cap、不换窗口：同一批宿主中位数上，cap 提到多少才能恢复完整的 factor 余量。
    sweep = []
    # sweep 只换阈值面、不换样本面（v0.9.456 明确）：历史行的落盘 thr 是按当时的 cap
    # 算出来的，拿更小的候选 cap 重筛会把所有样本判成「不合法」；而拿更大的候选 cap
    # 重筛，新增的正是主口径 `--cap` 已经纳入的那批。所以「样本面固定为主 cap、
    # 只重算 thr_median/cap_binds」才是这批数据唯一能回答的问题。
    for value in sweep_caps:
        hosts_hit = [r for r in result if r["thr_raw"] > value + 1e-9]
        sweep.append({
            "cap": value,
            "hosts": len(hosts_hit),
            "samples": sum(r["n"] for r in hosts_hit),
            "eff_min": min((min(value, r["thr_raw"]) / r["median"] for r in hosts_hit), default=0.0),
        })
    if args.json:
        print(json.dumps({"env": args.env, "window": window, "cap": cap, "factor": factor,
                          "policy": "all" if args.include_red else "green",
                          "hosts": result, "total": total, "over_median": over_med,
                          "over_p75": over_p75, "cap_bound_hosts": len(bound_hosts),
                          "cap_bound_samples": bound_n, "min_eff_factor": min_eff,
                          "min_cap_margin": min_wall, "cap_need": cap_need,
                          "maxage_worst_h": maxage_worst, "stale_worst": stale_worst[0],
                          "stale_after_h": args.stale_after,
                          "tail_scan": scan_rows,
                          "cap_sweep": sweep}, ensure_ascii=False))
        return 0

    focus_note = ""
    if focus_host:
        focus_note = (f" | focus {focus_host}" + (f"/{focus_cpu}" if focus_cpu else "")
                      + (" MISS" if focus_miss else ""))
    print(f"BASELINE AUDIT | env {args.env} | window {window} | cap {cap:g} | factor {factor:g} | "
          f"policy {'all' if args.include_red else 'green'} | "
          f"hosts {len(result)} | samples {total} | self-over median {over_med}/{total} "
          f"({pct(over_med, total):.1f}%) | p75 {over_p75}/{total} ({pct(over_p75, total):.1f}%) | "
          f"cap-bound hosts {len(bound_hosts)}/{len(result)} | samples {bound_n}/{total} | "
          f"min eff-factor {min_eff:.3f}"
          + (f" | min wall {min_wall:.1f}% | cap need {cap_need:.3f}" if bound_hosts else "")
          + f" | maxage {format_age(maxage_worst)} | stale {stale_worst[0]}/{stale_worst[1]}"
          + f"(>{args.stale_after:g}h)"
          + f" | 多档宿主 {sum(1 for r in result if r['band_n'] >= 2)}/{len(result)}"
          + focus_note)
    for r in result:
        print(f"  {r['cpu']} | cores {r['cores']} | host {r['host']} | n {r['n']} | runs {r['runs']} | "
              f"{'single-run | ' if r['single_run'] else ''}"
              f"min {r['min']:.3f} | med {r['median']:.3f} | p75 {r['p75']:.3f} | max {r['max']:.3f} | "
              f"thr-med {r['thr_median']:.3f} over {r['over_median']}/{r['n']} "
              f"({pct(r['over_median'], r['n']):.1f}%) | "
              f"thr-p75 {r['thr_p75']:.3f} over {r['over_p75']}/{r['n']} "
              f"({pct(r['over_p75'], r['n']):.1f}%) | thr-raw {r['thr_raw']:.3f} "
              f"eff {r['eff_factor']:.3f}{' CAP-BOUND' if r['cap_binds'] else ''}"
              + (f" wall {r['cap_margin']:.1f}%" if r["cap_binds"] else "")
              + f" | span {format_age(r['span_h'])} newest {format_age(r['newest_h'])}"
              f" maxage {format_age(r['maxage_h'])} stale {r['stale']}/{r['n']}")
    # v0.9.465：多档宿主默认就把档案打出来。双峰机器用 green-only 基线必然死锁，
    # 这是「基线该不该吸收红样本」的核心证据，不能要求读日志的人先记得加参数才看得见。
    for r in result:
        if not (args.bands or focus_host) and r["band_n"] < 2:
            continue
        print(f"BANDS | host {r['host']} | cpu {r['cpu']} | n {r['n']} | "
              + render_bands(r["bands"], args.band_ms))
    for entry in scan_rows:
        print(f"TAIL SCAN | host {entry['host']} | cpu {entry['cpu']} | window {entry['n']} | "
              f"newest {format_age(entry['newest_h'])}")
        for sl in entry["slices"]:
            tag = " CAP-BOUND" if sl["cap_binds"] else ""
            print(f"  k {sl['k']:2d} | n {sl['n']} | med {sl['median']:.3f} | max {sl['max']:.3f} | "
                  f"thr-raw {sl['thr_raw']:.3f}{tag} | wall {sl['wall']:.1f}% | since {sl['oldest']}")
    if sweep:
        parts = [f"cap {s['cap']:g} -> hosts {s['hosts']}/{len(result)} "
                 f"samples {s['samples']}/{total}" for s in sweep]
        print("CAP SWEEP | " + " | ".join(parts))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
