#!/usr/bin/env python3
"""
gate-red-attrib.py — 最近一次红跑的一行归因（只读，输出是提示不是判定）。

动机：`GATE DIAG` 只给当次 p95/thr/ratio，`CALIB JOIN PAIR` 只给相邻两次的残差，
`GATE RUN AUDIT` 只给红/绿计数。红跑之后还要人肉翻三段日志才能回答
「这次是机器慢、路径抖、cap 墙，还是基线僵死」。本脚本把这几份数据合成一行。

分级规则（优先级从上到下，第一条命中即用）：
  1. cap 墙      thr 已被 cap 钉住（thr≈cap）且样本 p95 越 cap；
  2. 基线僵死    同宿主上一次 run 也是红（红灯进不了 green-only 基线，ratio 无法自愈）；
  3. 路径抖动    探针变快（<=-5%）但 p95 越高基线；
  4. 宿主变慢    探针变慢（>=+5%）；
  5. 疑似回归    探针没变慢但 p95 相对上次升高 >=12pp（残差）；
  6. 边界噪声    其余。
只读取 history / bench/calib / 阈值配置，不改阈值、判定、D。

v0.9.473：`--mix` 把「所有红跑各自归到哪一档」数成一行。
  单条归因回答「这次为什么红」，回答不了「我们的红里有多少是自伤」——
  而后者才是基线/cap 拍板要的数字。分档口径完全复用 classify()，不新增判定。
  没有标定对（calib pair）的红跑**不参与分档**，单列 `无标定 N`：
  硬把它塞进 boundary-noise 会把「缺数据」算成「边界噪声」，那是编数。

用法：
  python3 scripts/gate-red-attrib.py                 # 最近一次红 attempt
  python3 scripts/gate-red-attrib.py --mix           # 全部红跑的归因分布（一行）
  python3 scripts/gate-red-attrib.py --run 49249984112 --attempt 1
  python3 scripts/gate-red-attrib.py --json
退出码：0 正常（含 skipped）；2 输入/配置错误；3 指定 run 找不到。
"""
import argparse
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_HISTORY = REPO / "bench" / "perf-history.tsv"
DEFAULT_CALIB = REPO / "bench" / "calib"
DEFAULT_CONFIG = REPO / "bench" / "perf" / "thresholds.json"
DEFAULT_ARCHIVE = REPO / "bench" / "perf-archive.tsv"
sys.path.insert(0, str(Path(__file__).resolve().parent))
import perf_archive  # noqa: E402  （sidecar 归档清单，v0.9.512）


def classify(*, p95_med: float, thr: float, cap: float, factor: float,
             probe_ratio: float, residual_pp: float, prev_gate: str) -> str:
    """按上面的优先级给红跑归类；纯函数，便于单测。"""
    if thr >= cap - 1e-6 and p95_med > cap - 1e-6:
        return "cap-wall"
    if prev_gate == "fail":
        return "baseline-deadlock"
    ratio = (p95_med * factor / thr) if thr > 0 else 0.0
    if probe_ratio <= -5.0 and ratio > 1.0:
        return "path-jitter"
    if probe_ratio >= 5.0:
        return "host-slow"
    if residual_pp >= 12.0:
        return "suspected-regression"
    return "boundary-noise"


def classify_abs(*, p95_med: float, thr: float,
                 probe_ratio: float, residual_pp: float) -> str:
    """abs 口径专用的四档（v0.9.510）。

    ratio 的六档里 `cap-wall` / `baseline-deadlock` 讲的是「相对阈值被 cap 钉住、红样本进不了基线」，
    在 abs 下 `thr` 恒等于 cap（4.0），每条红都会被算成 cap-wall —— 这等于告诉人「去调 cap 旋钮」，
    而 abs 口径下根本没有那个旋钮。abs 只有一种病：p95 绝对值越限；要看的是「越限来自机器还是来自代码」。
    """
    if probe_ratio <= -5.0:
        return "abs-noise"
    if probe_ratio >= 5.0:
        return "abs-slow"
    if residual_pp >= 12.0:
        return "abs-regression"
    return "abs-boundary"


HINTS = {
    # abs 四档
    "abs-noise": "实例噪声：CPU 探针更快而 p95 仍越 4.0，多为邻居干扰，先重跑",
    "abs-slow": "机器变慢：探针同向变慢，属宿主侧，重跑前先看是不是换了一批实例",
    "abs-regression": "疑似回归：探针没变慢而 p95 较上次抬升 >=12pp",
    "abs-boundary": "贴线越限：p95 刚过 4.0 且探针平稳，看重复分布再决定重跑还是修",
    "cap-wall": "cap 墙：阈值被 cap 钉住，慢机没有相对余量",
    "baseline-deadlock": "基线僵死：红样本不进基线，同机连红无法自愈",
    "path-jitter": "路径抖动：CPU 更快但 p95 更高，疑似邻居干扰进程启动",
    "host-slow": "宿主变慢：探针同向变慢，属机器侧",
    "suspected-regression": "疑似回归：探针未变慢而 p95 明显升高",
    "boundary-noise": "边界噪声：各指标都在阈值附近，建议看重复分布",
}


def effective_policy(cfg: dict) -> str:
    """当前 CI 判定的实际口径：显式 PINYIN_IME_GATE_MODE > 配置 ci_mode > ratio。

    与 scripts/lib_gate_mode.sh（门禁侧）同一优先级；这里只用于给归因行标注口径。
    """
    env_mode = (os.environ.get("PINYIN_IME_GATE_MODE") or "").strip()
    if env_mode:
        return env_mode
    mode = str(cfg.get("ci_mode") or "").strip()
    return mode or "ratio"


def policy_thr(cfg: dict, policy: str) -> float:
    """当前口径下 CI 的判定阈值（abs 取 ci_abs_ms 再被 cap 封顶；其余仍看 cap）。"""
    cap = float(cfg.get("cap_ms", 4.0))
    if policy == "abs":
        return min(float(cfg.get("ci_abs_ms", 4.0)), cap)
    return cap


def red_age_hours(ts: str) -> float | None:
    """红跑时间戳到现在的年龄（小时，1 位小数）；解析失败返回 None，不编数字。"""
    if not ts or ts in ("-", ""):
        return None
    try:
        when = datetime.fromisoformat(ts.replace("Z", "+00:00"))
    except ValueError:
        return None
    if when.tzinfo is None:
        when = when.replace(tzinfo=timezone.utc)
    return (datetime.now(timezone.utc) - when).total_seconds() / 3600.0


def load_versions(history: Path) -> dict:
    """(run_id, attempt) -> (version, gate, ts)，用于给红跑补版本号。"""
    out = {}
    try:
        lines = history.read_text(encoding="utf-8").splitlines()
    except OSError:
        return out
    if not lines:
        return out
    head = lines[0].split("\t")
    idx = {name: i for i, name in enumerate(head)}
    for line in lines[1:]:
        cells = line.split("\t")
        if len(cells) < len(head):
            continue
        rid = cells[idx.get("run_id", -1)] if "run_id" in idx else ""
        att = cells[idx["run_attempt"]] if "run_attempt" in idx else "-"
        if not rid:
            continue
        out[(rid, att or "-")] = (
            cells[idx["version"]] if "version" in idx else "-",
            cells[idx["gate"]] if "gate" in idx else "-",
            cells[idx["timestamp"]] if "timestamp" in idx else "-",
        )
    return out


def join_data(history: Path, calib: Path, env: str) -> dict:
    proc = subprocess.run(
        [sys.executable, str(REPO / "scripts" / "gate-calib-join.py"),
         "--history", str(history), "--calib-dir", str(calib), "--env", env,
         "--ref-scope", "host", "--d-thr", "run", "--json"],
        text=True, capture_output=True,
    )
    if proc.returncode != 0:
        raise RuntimeError((proc.stderr or proc.stdout or "join 失败").strip().splitlines()[-1])
    return json.loads(proc.stdout)


def pick_target(runs: list, run_id: str, attempt: str):
    if run_id:
        for item in runs:
            if item["run"] == run_id and (not attempt or item["run_attempt"] == attempt):
                return item
        return None
    reds = [r for r in runs if r.get("gate") == "fail"]
    if not reds:
        return None
    return max(reds, key=lambda r: r.get("first_ts") or "")


def summary_line(run: dict, versions: dict, cap: float, factor: float, pairs: dict,
                 policy: str = "", policy_threshold: float | None = None) -> dict:
    rid = run["run"]
    att = run["run_attempt"]
    ver, gate, ts = versions.get((rid, att), ("-", run.get("gate", "-"), "-"))
    pair = pairs.get((rid, att), {})
    probe_ratio = float(pair.get("probe_ratio_pct", 0.0) or 0.0)
    p95_ratio = float(pair.get("p95_ratio_pct", 0.0) or 0.0)
    residual = float(pair.get("residual_pp", 0.0) or 0.0)
    prev = pair.get("prev", "-")
    prev_att = pair.get("prev_attempt", "-")
    prev_gate = versions.get((prev, prev_att), ("-", "-", "-"))[1]
    # abs 口径用专用四档（cap-wall/baseline-deadlock 在 abs 下恒成立，会误导去调 ratio 旋钮）。
    if (policy or "") == "abs":
        bucket = classify_abs(p95_med=run["p95_med"], thr=run["thr"],
                              probe_ratio=probe_ratio, residual_pp=residual)
    else:
        bucket = classify(p95_med=run["p95_med"], thr=run["thr"], cap=cap, factor=factor,
                          probe_ratio=probe_ratio, residual_pp=residual, prev_gate=prev_gate)
    return {
        "run": rid, "attempt": att, "version": ver, "host": run.get("host", "-"),
        "cpu": run.get("cpu", "-"), "p95_med": run["p95_med"], "p95_min": run["p95_min"],
        "p95_max": run["p95_max"], "thr": run["thr"],
        "ratio_base": (run["p95_med"] * factor / run["thr"]) if run["thr"] else 0.0,
        "cap": cap, "cap_bind": run["thr"] >= cap - 1e-6,
        "probe": run.get("probe", 0.0), "probe_ratio": probe_ratio, "p95_ratio": p95_ratio,
        "residual_pp": residual, "prev_run": prev, "prev_gate": prev_gate,
        "d_state": run.get("d_state", "-"), "d_margin": run.get("d_margin", 0.0),
        "bucket": bucket, "hint": HINTS[bucket],
        # v0.9.505：把「这条红是按哪个口径判出来的」和「它有多旧」一起印出来。
        # abs 切换后最近一次红往往是切换前的 ratio 行（thr 3.951 vs 4.000），
        # 不带这两项就会被读成「当前回归」，白查半天。
        "policy": policy or "",
        "policy_thr": policy_threshold,
        "age_h": red_age_hours(ts),
        "stale": (abs(run["thr"] - policy_threshold) > 1e-6) if policy_threshold is not None else False,
    }


def mix_tally(runs: list, pairs: dict, versions: dict, cap: float, factor: float,
              policy: str = ""):
    """把所有红 attempt 数进六档；没有标定对的单列 skipped（不硬分类，不编数）。"""
    tally = {key: 0 for key in HINTS}
    skipped = 0
    for run in runs:
        if run.get("gate") != "fail":
            continue
        if (run["run"], run["run_attempt"]) not in pairs:
            skipped += 1
            continue
        tally[summary_line(run, versions, cap, factor, pairs, policy=policy,
                           policy_threshold=None)["bucket"]] += 1
    return tally, skipped


def mix_text(env: str, policy: str, pt: float, runs: list, pairs: dict,
             versions: dict, cap: float, factor: float) -> str:
    """红分布一行（--mix 与 --both 共用，避免两处文案漂移）。"""
    reds = [r for r in runs if r.get("gate") == "fail"]
    tally, no_calib = mix_tally(runs, pairs, versions, cap, factor, policy=policy)
    banded = sum(tally.values())
    # v0.9.511：全表红数与「最近 24h 红数」一起给。历史红 27 条会让每天的 REDMIX 看着像天天在红，
    # 而实际最近 24h 往往是 0；只报总数或只报窗口数都会误导，两个数并排最省事。
    recent = 0
    for r in reds:
        ts = r.get("first_ts") or ""
        if not ts:
            continue
        try:
            when = datetime.fromisoformat(ts.replace("Z", "+00:00"))
        except ValueError:
            continue
        if when.tzinfo is None:
            when = when.replace(tzinfo=timezone.utc)
        if (datetime.now(timezone.utc) - when).total_seconds() <= 24 * 3600:
            recent += 1
    if policy == "abs":
        # abs 下没有 cap 墙/僵死这两个自伤档（thr 恒等 cap），「自伤嫌疑」是 ratio 专有指标，不硬算。
        parts = " | ".join(f"{k} {tally[k]}" for k in ("abs-noise", "abs-slow", "abs-regression", "abs-boundary"))
        return (
            f"RED MIX | env {env} | policy {policy} thr {pt:g} | 红 {len(reds)} 次（24h 内 {recent}）| "
            f"可分档 {banded} | 无标定 {no_calib} | {parts}"
        )
    self_harm = tally["cap-wall"] + tally["baseline-deadlock"]
    pct = (self_harm / banded * 100.0) if banded else 0.0
    return (
        f"RED MIX | env {env} | policy {policy} thr {pt:g} | 红 {len(reds)} 次（24h 内 {recent}）| "
        f"可分档 {banded} | 无标定 {no_calib} | 自伤嫌疑（cap 墙+僵死）{self_harm}/{banded} {pct:.0f}%"
    )


def main(argv=None):
    ap = argparse.ArgumentParser(description="最近一次红跑的一行归因（只读）")
    ap.add_argument("--history", default=str(DEFAULT_HISTORY))
    ap.add_argument("--calib-dir", default=str(DEFAULT_CALIB))
    ap.add_argument("--config", default=str(DEFAULT_CONFIG))
    ap.add_argument("--env", default="ci", choices=["ci", "local", "all"])
    ap.add_argument("--archive", default=str(DEFAULT_ARCHIVE),
                    help="归档清单 TSV（默认 bench/perf-archive.tsv；缺省视为空，零影响）")
    ap.add_argument("--keep-archived", action="store_true", help="把已归档的 run 也算进红（审计用）")
    ap.add_argument("--run", default="", help="指定 run id（默认取最近一次红跑）")
    ap.add_argument("--attempt", default="", help="配合 --run 指定 attempt")
    ap.add_argument("--mix", action="store_true",
                    help="全部红跑的归因分布（一行；没有标定对的红跑单列，不硬分类）")
    ap.add_argument("--both", action="store_true",
                    help="归因行 + 红分布行一起出（开工快照用；只算一次 calib join）")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    try:
        cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"GATE RED ATTRIB FAIL: 读配置失败 {args.config}: {exc}", file=sys.stderr)
        return 2
    cap = float(cfg.get("cap_ms", 4.0))
    factor = float(cfg.get("ratio_factor", 1.15))
    POLICY = effective_policy(cfg)
    PT = policy_thr(cfg, POLICY)

    history = Path(args.history)
    if not history.is_file():
        print(f"GATE RED ATTRIB | skipped | 无 history {history}")
        return 0
    try:
        payload = join_data(history, Path(args.calib_dir), args.env)
    except (RuntimeError, json.JSONDecodeError) as exc:
        print(f"GATE RED ATTRIB | skipped | {exc}")
        return 0
    runs = payload.get("runs") or []
    if not args.keep_archived:
        archived = perf_archive.load_archived(Path(args.archive))
        if archived:
            # 归因与 REDMIX 都是「还没复核的红」视角；已归档的 run 不参与，否则天天报同一批旧红。
            runs = [r for r in runs if (r.get("run"), r.get("run_attempt")) not in archived]
    if not runs:
        print("GATE RED ATTRIB | skipped | 无标定 run")
        return 0

    pairs = {(p.get("cur"), p.get("cur_attempt")): p for p in (payload.get("pairs") or [])}

    if args.mix or args.both:
        # 只数已经算得出来的归因：没有 calib pair 的红跑单列，不硬分类。
        versions = load_versions(history)
        if args.mix and not args.both:
            if args.json:
                reds = [r for r in runs if r.get("gate") == "fail"]
                tally, no_calib = mix_tally(runs, pairs, versions, cap, factor)
                banded = sum(tally.values())
                self_harm = tally["cap-wall"] + tally["baseline-deadlock"]
                pct = (self_harm / banded * 100.0) if banded else 0.0
                payload = {"env": args.env, "policy": POLICY, "thr": PT, "red": len(reds),
                           "banded": banded, "no_calib": no_calib, "tally": tally}
                if POLICY == "abs":
                    # abs 下没有 cap 墙/僵死，自伤嫌疑不适用：给 null 而不是编一个 0。
                    payload["self_harm"] = None
                    payload["self_harm_pct"] = None
                else:
                    payload["self_harm"] = self_harm
                    payload["self_harm_pct"] = round(pct, 1)
                print(json.dumps(payload, ensure_ascii=False))
                return 0
            print(mix_text(args.env, POLICY, PT, runs, pairs, versions, cap, factor))
            return 0

    target = pick_target(runs, args.run.strip(), args.attempt.strip())
    if target is None:
        if args.run:
            print(f"GATE RED ATTRIB FAIL: 找不到 run {args.run} a{args.attempt or '-'}", file=sys.stderr)
            return 3
        print("GATE RED ATTRIB | skipped | 无红跑")
        return 0

    info = summary_line(target, load_versions(history), cap, factor, pairs,
                        policy=POLICY, policy_threshold=PT)
    # 未指定 --run 时目标不是「本次」，而是「最近一次红跑」。必须在行里标出来：
    # 否则 CI 红跑日志 / 本地开工快照里这行会被读成「本次归因」（v0.9.459 修过同一误读的退化分支）。
    is_last = not args.run.strip()
    info["is_last"] = is_last
    if args.json:
        print(json.dumps(info, ensure_ascii=False))
        return 0

    age_txt = "-" if info["age_h"] is None else f"{info['age_h']:.1f}h"
    stale_txt = "y（该红在旧口径下判出，不代表当前回归）" if info["stale"] else "n"
    print(
        f"GATE RED ATTRIB | {'last | ' if is_last else ''}run {info['run']} a{info['attempt']} ver {info['version']} | "
        f"host {info['host']} | p95 {info['p95_med']:.3f} ({info['p95_min']:.3f}-{info['p95_max']:.3f}) "
        f"thr {info['thr']:.3f} ratio-base {info['ratio_base']:.3f} | "
        f"cap {info['cap']:g} bind {'y' if info['cap_bind'] else 'n'} | "
        f"probe {info['probe']:.3f} ({info['probe_ratio']:+.1f}%) p95 {info['p95_ratio']:+.1f}% "
        f"residual {info['residual_pp']:+.1f}pp prev {info['prev_run']} {info['prev_gate']} | "
        f"D {info['d_state']} {info['d_margin']:+.1f}% | hint {info['bucket']}（{info['hint']}） | "
        f"policy {info['policy']} thr {PT:g} | age {age_txt} | stale {stale_txt}"
    )
    if args.both:
        # 一条 calib join 出两行：单条归因回答「这次为什么红」，红分布回答「我们的红有多少是自伤」。
        print(mix_text(args.env, POLICY, PT, runs, pairs, load_versions(history), cap, factor))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())