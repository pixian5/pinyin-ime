#!/usr/bin/env python3
"""gate-red-attrib.py 的自测：六档归因优先级、汇总行字段、真实数据冒烟。"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = Path(__file__).with_name("gate-red-attrib.py")
EXPECTED_CHECKS = 27


def load_module():
    spec = importlib.util.spec_from_file_location("_gate_red_attrib", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main() -> int:
    mod = load_module()
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    base = dict(cap=4.0, factor=1.15, prev_gate="ok")

    # 1. cap 钉住 + 越 cap：优先于其他口径（0.9.448 现场）。
    expect(mod.classify(p95_med=4.188, thr=4.0, probe_ratio=3.3, residual_pp=0.9, **base) == "cap-wall",
           "cap 钉住且越 cap → cap-wall")
    # 2. 同机上一次也红：0.9.451 现场，红灯进不了 green-only 基线。
    expect(mod.classify(p95_med=2.434, thr=2.362, probe_ratio=-11.3, residual_pp=-2.5,
                        cap=4.0, factor=1.15, prev_gate="fail") == "baseline-deadlock",
           "同机连红 → baseline-deadlock")
    # 3. 探针更快但 p95 越高基线。
    expect(mod.classify(p95_med=2.500, thr=2.362, probe_ratio=-11.0, residual_pp=-2.0, **base) == "path-jitter",
           "探针更快 + p95 超基线 → path-jitter")
    # 4. 探针同向变慢（0.9.446 现场：probe +32%、p95 +41%、残差 +8.8pp）。
    expect(mod.classify(p95_med=2.804, thr=2.345, probe_ratio=32.2, residual_pp=8.8, **base) == "host-slow",
           "探针变慢 → host-slow")
    # 5. 探针没变慢而 p95 明显抬高。
    expect(mod.classify(p95_med=2.800, thr=2.362, probe_ratio=1.0, residual_pp=15.0, **base) == "suspected-regression",
           "探针不变 + 残差 >=12pp → suspected-regression")
    # 6. 全部贴着阈值。
    expect(mod.classify(p95_med=2.380, thr=2.362, probe_ratio=1.0, residual_pp=2.0, **base) == "boundary-noise",
           "各指标贴边 → boundary-noise")

    # 7. 汇总行字段：ratio-base = p95 × factor / thr，cap_bind 按 thr≈cap 判定。
    run = {"run": "1", "run_attempt": "1", "host": "h", "cpu": "c", "p95_med": 2.434,
           "p95_min": 2.383, "p95_max": 2.486, "thr": 2.362, "probe": 14.25,
           "gate": "fail", "d_state": "fail", "d_margin": -6.1}
    pair = {"probe_ratio_pct": -11.3, "p95_ratio_pct": -13.7, "residual_pp": -2.5,
            "prev": "0", "prev_attempt": "1"}
    info = mod.summary_line(run, {("1", "1"): ("0.9.999", "fail", "-"),
                                  ("0", "1"): ("0.9.998", "fail", "-")},
                            4.0, 1.15, {("1", "1"): pair})
    expect(abs(info["ratio_base"] - 1.185) < 0.002 and info["bucket"] == "baseline-deadlock"
           and info["cap_bind"] is False,
           "汇总行：ratio-base/bucket/cap_bind 一致")

    # 8. 真实数据冒烟：仓库内直接跑，必须一行输出且退出 0。
    # v0.9.473：--mix 只数「已经算得出来的归因」，缺标定对的单列、不硬分类。
    def run_row(rid, gate, p95, thr, attempt="1"):
        return {"run": rid, "run_attempt": attempt, "gate": gate, "p95_med": p95,
                "p95_min": p95, "p95_max": p95, "thr": thr, "host": "h", "cpu": "c"}

    def pair(rid, probe_ratio=0.0, residual=0.0, prev="-", prev_attempt="-"):
        return {"cur": rid, "cur_attempt": "1", "probe_ratio_pct": probe_ratio,
                "p95_ratio_pct": 0.0, "residual_pp": residual,
                "prev": prev, "prev_attempt": prev_attempt}

    mix_runs = [
        run_row("r1", "fail", 4.2, 4.0),     # cap 钉住且越 cap → cap-wall
        run_row("r2", "fail", 2.6, 2.3),     # 上一台也是 fail → baseline-deadlock
        run_row("r3", "fail", 3.2, 2.9),     # 探针 +6% → host-slow
        run_row("r4", "fail", 3.0, 2.9),     # 无标定对 → 单列
        run_row("r5", "ok", 2.0, 2.9),       # 绿跑不参与
    ]
    # pairs 的键是 (run, attempt) 元组——main 里就是这么建的，自测必须同构。
    mix_pairs = {("r1", "1"): pair("r1"), ("r2", "1"): pair("r2", prev="r0", prev_attempt="1"),
                 ("r3", "1"): pair("r3", probe_ratio=6.0)}
    mix_versions = {("r0", "1"): ("0.9.0", "fail", "2026-12-15T00:00:00")}
    tally, skipped = mod.mix_tally(mix_runs, mix_pairs, mix_versions, 4.0, 1.15)
    expect(tally["cap-wall"] == 1 and tally["baseline-deadlock"] == 1 and tally["host-slow"] == 1
           and sum(tally.values()) == 3 and skipped == 1,
           "mix_tally：三档各 1、缺标定的红单列 skipped=1、绿跑不计")
    expect(tally["boundary-noise"] == 0, "mix_tally：缺标定的红不许被算成 boundary-noise（那是编数）")

    proc = subprocess.run([sys.executable, str(SCRIPT)], text=True, capture_output=True)
    expect(proc.returncode == 0 and proc.stdout.startswith("GATE RED ATTRIB |")
           and "hint " in proc.stdout,
           "真实数据冒烟：一行输出且退出 0")

    # 9. 不带 --run 时目标是「最近一次红跑」，必须在行首标 last，否则会被读成本次归因。
    expect(proc.stdout.startswith("GATE RED ATTRIB | last | run "),
           "无 --run 时标 last（不是本次）")

    proc_mix = subprocess.run([sys.executable, str(SCRIPT), "--mix"], text=True, capture_output=True)
    # v0.9.510：仓库配置已是 abs，--mix 必须按 abs 四档输出，不许再算 ratio 的「自伤嫌疑」。
    expect(proc_mix.returncode == 0 and proc_mix.stdout.startswith("RED MIX |")
           and "abs-noise" in proc_mix.stdout and "自伤嫌疑" not in proc_mix.stdout,
           "真实 history：abs 下 --mix 走四档、不出现自伤嫌疑")
    payload_mix = json.loads(subprocess.run([sys.executable, str(SCRIPT), "--mix", "--json"],
                                            text=True, capture_output=True).stdout)
    expect(payload_mix["banded"] + payload_mix["no_calib"] == payload_mix["red"]
           and payload_mix["policy"] == "abs" and payload_mix["self_harm"] is None
           and "abs-noise" in payload_mix["tally"],
           "--mix --json：可分档 + 无标定 == 红总数；abs 下 self_harm 为 null、tally 走 abs 四档")


    # 10. v0.9.505：归因行要带「按哪个口径判」+「这条红有多旧」，否则 abs 切换前的旧红会被读成当前回归。
    expect(mod.effective_policy({"ci_mode": "abs"}) == "abs", "effective_policy：配置 ci_mode=abs 生效")
    expect(mod.effective_policy({}) == "ratio", "effective_policy：未配 ci_mode 回落 ratio")
    expect(abs(mod.policy_thr({"ci_mode": "abs", "ci_abs_ms": 4.5, "cap_ms": 4.0}, "abs") - 4.0) < 1e-9,
           "policy_thr：abs 阈值被 cap 封顶（4.5 → 4.0）")
    info_stale = mod.summary_line(
        run, {("1", "1"): ("0.9.999", "fail", "2026-12-21T01:00:00+08:00")},
        4.0, 1.15, {("1", "1"): {"probe_ratio_pct": 0.0, "p95_ratio_pct": 0.0,
                                   "residual_pp": 0.0, "prev": "0", "prev_attempt": "1"}},
        policy="abs", policy_threshold=4.0)
    expect(info_stale["stale"] is True and info_stale["policy"] == "abs" and info_stale["age_h"] is not None,
           "汇总行：thr 3.951 行在 abs(4.0) 口径下标 stale、带 age")


    # 11. v0.9.506：--both 一次 calib join 出两行（归因 + 红分布），开工快照用它省一次 join。
    proc_both = subprocess.run([sys.executable, str(SCRIPT), "--both"], text=True, capture_output=True)
    both_lines = [ln for ln in proc_both.stdout.splitlines() if ln]
    expect(proc_both.returncode == 0 and len(both_lines) == 2
           and both_lines[0].startswith("GATE RED ATTRIB |")
           and both_lines[1].startswith("RED MIX | env ci | policy "),
           "--both：一行归因 + 一行红分布，且都带口径")


    # 12. v0.9.510：abs 专用四档——ratio 的 cap-wall 在 abs 下恒成立，会误导去调不存在旋钮。
    expect(mod.classify_abs(p95_med=4.106, thr=4.0, probe_ratio=-8.6, residual_pp=2.3) == "abs-noise",
           "classify_abs：探针更快仍越限 → abs-noise")
    expect(mod.classify_abs(p95_med=4.106, thr=4.0, probe_ratio=8.0, residual_pp=1.0) == "abs-slow",
           "classify_abs：探针变慢 → abs-slow")
    expect(mod.classify_abs(p95_med=4.106, thr=4.0, probe_ratio=1.0, residual_pp=15.0) == "abs-regression",
           "classify_abs：残差 >=12pp → abs-regression")
    expect(mod.classify_abs(p95_med=4.01, thr=4.0, probe_ratio=0.0, residual_pp=0.0) == "abs-boundary",
           "classify_abs：贴线越限 → abs-boundary")
    # ratio 口径必须仍走原六档（不能被 abs 分支污染）
    info_ratio = mod.summary_line(run, {("1", "1"): ("0.9.999", "fail", "-")},
                                  4.0, 1.15, {("1", "1"): {"probe_ratio_pct": 0.0, "p95_ratio_pct": 0.0,
                                                          "residual_pp": 0.0, "prev": "0", "prev_attempt": "1"}},
                                  policy="ratio", policy_threshold=4.0)
    expect(info_ratio["bucket"] in mod.HINTS and not info_ratio["bucket"].startswith("abs-"),
           "ratio 口径仍用六档（不出现 abs-* 档）")


    # 13. v0.9.511：全表红数与 24h 内红数并排给，避免每天看 REDMIX 以为天天在红。
    expect("24h 内 0" in proc_mix.stdout or "24h 内 " in proc_mix.stdout,
           "RED MIX 同时报「24h 内」红数")
    # 用合成 runs 验计数：一条 1 小时前、一条 3 天前。
    from datetime import datetime, timedelta, timezone
    now = datetime.now(timezone.utc)
    fake_runs = [
        {"run": "n1", "run_attempt": "1", "gate": "fail", "p95_med": 4.2, "p95_min": 4.2,
         "p95_max": 4.2, "thr": 4.0, "host": "h", "cpu": "c",
         "first_ts": (now - timedelta(hours=1)).isoformat()},
        {"run": "n0", "run_attempt": "1", "gate": "fail", "p95_med": 4.2, "p95_min": 4.2,
         "p95_max": 4.2, "thr": 4.0, "host": "h", "cpu": "c",
         "first_ts": (now - timedelta(days=3)).isoformat()},
    ]
    fake_pairs = {("n1", "1"): {"probe_ratio_pct": 0.0, "p95_ratio_pct": 0.0, "residual_pp": 0.0,
                                "prev": "-", "prev_attempt": "-"}}
    txt = mod.mix_text("ci", "abs", 4.0, fake_runs, fake_pairs, {}, 4.0, 1.15)
    expect("红 2 次（24h 内 1）" in txt, "mix_text：24h 内计数只数窗口内的红")


    # 14. v0.9.512：sidecar 归档把已复核的 run 从归因/REDMIX 里排除，不动 history。
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        arc = Path(td) / "archive.tsv"
        arc.write_text("run_id\tattempt\treason\tdate\n50213532392\t1\t历史红\t2026-12-22\n", encoding="utf-8")
        out_arc = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(arc), "--mix"],
                                 text=True, capture_output=True).stdout
        expect("红 26 次" in out_arc, "归因 --mix 排除已归档 run（27 → 26）")
        out_keep = subprocess.run([sys.executable, str(SCRIPT), "--archive", str(arc), "--keep-archived", "--mix"],
                                  text=True, capture_output=True).stdout
        expect("红 27 次" in out_keep, "--keep-archived 审计时仍看全量（27）")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"GATE_RED_ATTRIB_TEST {checks}/{EXPECTED_CHECKS}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())