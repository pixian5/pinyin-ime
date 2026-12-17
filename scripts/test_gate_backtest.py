#!/usr/bin/env python3
"""gate-backtest.py 的判定回放自测（合成 history，不依赖真实样本）。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-backtest.py")
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1"
)
CPU = "Test CPU"


def history_row(ts: str, p95: float, host: str, *, mode: str = "decode-gate",
                margin: float | None = None, cpu: str = CPU,
                judge: str | None = None, env: str = "local",
                thr: float = 4.0, gate: str = "ok") -> str:
    # thr 是落盘的第 9 列（当次真实阈值）；--modes 的 recorded 行直接拿它判，
    # 不用复算基线——这正是它比回放可信的原因。
    real_margin = (thr - p95) / thr * 100.0 if margin is None else margin
    fields = [
        ts, "0.9.999", mode, "2.500", f"{p95:.3f}", "0.000", "0.000", env,
        f"{thr:.3f}", f"{real_margin:.2f}", cpu, "2", host,
        f"{cpu}|2|4129432 kB", "0.47",
    ]
    # v0.9.374：judge 非空时写 17 列（gate=ok + 判定方式），用于验证 abs 行不被回放。
    if judge is not None:
        fields += [gate, judge]
    return "\t".join(fields)


def run_history(rows: list[str], extra: list[str] | None = None) -> tuple[int, str]:
    with tempfile.TemporaryDirectory() as tmp:
        history = Path(tmp) / "perf-history.tsv"
        history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--history", str(history),
             "--factor", "1.15", "--cap", "4.0", "--host-min", "1", *(extra or [])],
            capture_output=True, text=True,
        )
    return proc.returncode, proc.stdout + proc.stderr


def policy_counts(text: str) -> dict[str, dict[str, int]]:
    """把 POLICY 表解析成 {policy: {scored, fail, false, first}}。"""
    counts: dict[str, dict[str, int]] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 5 and parts[0] in ("host-first", "hybrid", "group-med", "group-p75", "group-max"):
            counts[parts[0]] = dict(zip(("scored", "fail", "false", "first"),
                                        (int(value) for value in parts[1:])))
    return counts


def main() -> int:
    checks: list[tuple[str, bool, str]] = []

    def check(name: str, ok: bool, detail: str = "") -> None:
        checks.append((name, ok, detail))

    # host-a 四条自身有抖动（med 3.1 / p75 3.25），host-b 首跑 3.6：
    # 分组中位口径 thr 3.565 会误判，p75/max 口径不会。
    base_rows = [
        history_row("2026-12-10T09:00:00+08:00", 2.800, "host-a"),
        history_row("2026-12-10T09:01:00+08:00", 3.000, "host-a"),
        history_row("2026-12-10T09:02:00+08:00", 3.200, "host-a"),
        history_row("2026-12-10T09:03:00+08:00", 3.400, "host-a"),
        history_row("2026-12-10T09:04:00+08:00", 3.600, "host-b"),
    ]
    code, text = run_history(base_rows)
    check("退出码 0", code == 0, f"exit {code}")
    check("分组可用样本 5 条", "usable 5" in text, text.splitlines()[0] if text else "")
    check("实例数 2", "instances 2" in text)
    counts = policy_counts(text)
    check("五种口径都输出", len(counts) == 5, str(sorted(counts)))
    check("group-med 判 1 条 fail", counts.get("group-med", {}).get("fail") == 1,
          str(counts.get("group-med")))
    check("group-p75 全过（3.6 < p75 口径 thr）", counts.get("group-p75", {}).get("fail") == 0,
          str(counts.get("group-p75")))
    check("group-max 全过", counts.get("group-max", {}).get("fail") == 0)
    check("hybrid 首跑放宽后全过", counts.get("hybrid", {}).get("fail") == 0,
          str(counts.get("hybrid")))
    med, p75, mx = (counts.get(key, {}).get("fail", -1) for key in ("group-med", "group-p75", "group-max"))
    check("fail 数随口径放宽单调不增", med >= p75 >= mx, f"{med}/{p75}/{mx}")
    check("first 计数=实例数", counts.get("host-first", {}).get("first") == 2)

    check("口径边界有明示（只量误判）", "只能量误判" in text)

    # 全平的样本不应产生任何 fail。
    flat_rows = [history_row(f"2026-12-10T09:0{i}:00+08:00", 3.000, f"host-{i % 2}")
                 for i in range(4)]
    _, flat_text = run_history(flat_rows)
    flat = policy_counts(flat_text)
    check("全平样本零 fail", all(values["fail"] == 0 for values in flat.values()), str(flat))

    # 不用口径的样本（mode=core）与负 margin 行必须被排除。
    noisy_rows = base_rows + [
        history_row("2026-12-10T09:05:00+08:00", 2.000, "host-a", mode="core"),
        history_row("2026-12-10T09:06:00+08:00", 3.900, "host-c", margin=-5.0),
    ]
    _, noisy_text = run_history(noisy_rows)
    check("mode/margin 坏样本被排除", "usable 5" in noisy_text and "instances 2" in noisy_text,
          noisy_text.splitlines()[0] if noisy_text else "")

    # v0.9.366：--cpu 允许直接粘贴机型全名（含 (R)/(TM)/CPU 后缀）。
    code_api, text_api = run_history(base_rows, ["--cpu", "Test (R) CPU", "--cores", "2"])
    check("--cpu 带 (R) 后缀可命中分组", code_api == 0 and "usable 5" in text_api,
          (text_api.strip().splitlines() or [""])[0])

    # 多机型：--all-groups 逐组一行，且默认跳过样本不足 2 的分组。
    multi_rows = base_rows + [
        history_row("2026-12-10T09:07:00+08:00", 2.900, "host-c", cpu="Other CPU"),
        history_row("2026-12-10T09:08:00+08:00", 3.100, "host-c", cpu="Other CPU"),
        history_row("2026-12-10T09:09:00+08:00", 3.000, "host-d", cpu="Thin CPU"),
    ]
    code_all, text_all = run_history(multi_rows, ["--all-groups"])
    check("--all-groups 退出码 0", code_all == 0, text_all.strip()[:80])
    check("--all-groups 输出分组表头", "GATE BACKTEST GROUPS" in text_all and "det-med" in text_all)
    check("--all-groups 含两个达标分组", "Test CPU|2" in text_all and "Other CPU|2" in text_all,
          text_all)
    check("--all-groups 默认跳过单样本分组", "Thin CPU|2" not in text_all)
    code_thin, text_thin = run_history(multi_rows, ["--all-groups", "--min-group-samples", "1"])
    check("--min-group-samples 1 纳入单样本分组", "Thin CPU|2" in text_thin, text_thin)

    # 稳态 med 口径 thr 顶到 cap 时 cap 列应为 yes（此时各口径判定等价）。
    capped_rows = [history_row(f"2026-12-10T09:1{i}:00+08:00", 3.600, f"host-{i % 2}")
                   for i in range(4)]
    _, text_cap = run_history(capped_rows, ["--all-groups"])
    check("cap 列标记顶到 cap 的分组", "yes" in text_cap, text_cap)

    # v0.9.368：--all-groups 增加 ov-med / ov-p75 自伤率两列。
    # 表头必须同时有这两列，否则「哪一组在自伤」又要退回去单组跑 --risk。
    check("--all-groups 输出自伤率两列", "ov-med" in text_all and "ov-p75" in text_all, text_all)

    # 尾部一条慢样本：med 口径（2.8/3.0/3.2/3.4/3.9 → med 3.2、thr 3.68）会数到 1 条越界，
    # p75 口径（inclusive p75=3.4、thr 3.91）归零 —— 这正是 med/p75 拍板的代价曲线。
    tail_rows = [
        history_row("2026-12-10T09:20:00+08:00", 2.800, "host-a"),
        history_row("2026-12-10T09:21:00+08:00", 3.000, "host-a"),
        history_row("2026-12-10T09:22:00+08:00", 3.200, "host-a"),
        history_row("2026-12-10T09:23:00+08:00", 3.400, "host-b"),
        history_row("2026-12-10T09:24:00+08:00", 3.900, "host-b"),
    ]
    _, text_tail = run_history(tail_rows, ["--all-groups"])
    tail_line = next((line for line in text_tail.splitlines() if line.startswith("Test CPU|2")), "")
    tail_parts = tail_line.split()
    check("ov-med 数到慢尾 1/5", tail_parts[-2:] == ["1/5", "0/5"], tail_line or text_tail)
    check("自伤率两列给出分母说明", "越界条数" in text_tail, text_tail)

    # v0.9.369：--first-run 首跑预演（宿主样本不足 host-min 时借分组基线的那些行）。
    # 先验 3.0/3.0/3.0/3.6：med 口径 thr 3.45、p75（inclusive 3.15）口径 thr 3.62；
    # host-b 首跑 3.5 → med 判 fail、p75 通过，即 hybrid 的首跑分支能救回 1 条。
    fr_rows = [
        history_row("2026-12-10T09:30:00+08:00", 3.000, "host-a"),
        history_row("2026-12-10T09:31:00+08:00", 3.000, "host-a"),
        history_row("2026-12-10T09:32:00+08:00", 3.000, "host-a"),
        history_row("2026-12-10T09:33:00+08:00", 3.600, "host-a"),
        history_row("2026-12-10T09:34:00+08:00", 3.500, "host-b"),
    ]
    code_fr, text_fr = run_history(fr_rows, ["--first-run"])
    check("--first-run 退出码 0", code_fr == 0, text_fr.strip()[:80])
    check("--first-run 输出 SUMMARY", "SUMMARY" in text_fr and "saved 1" in text_fr, text_fr)
    check("--first-run 标出 med fail / p75 ok", "fail" in text_fr and "ok" in text_fr, text_fr)

    # host-min 3 会把「冷启动窗口」从 1 条扩到 3 条：host-a 的 prior1/prior2
    # 加上 host-b 的 prior0（基线取全组先验，非空即计入）= 3 条。
    _, text_h3 = run_history(fr_rows, ["--first-run", "--host-min", "3"])
    cold_line = next((line for line in text_h3.splitlines() if line.startswith("GATE BACKTEST FIRST RUN")), "")
    check("--first-run 尊重 --host-min", "cold 3" in cold_line, cold_line or text_h3)

    _, text_frg = run_history(fr_rows, ["--all-groups", "--first-run"])
    check("--all-groups --first-run 输出分组冷启动表", "FIRST RUN GROUPS" in text_frg and "saved" in text_frg, text_frg)

    # v0.9.496：--env 以前只对 --modes 生效，单组 / --all-groups / --first-run 静默忽略。
    # 混合 local/CI 样本：CI 组 CI CPU 三条（首跑 1 条），local 组 Test CPU 两条。
    env_mix = [
        history_row("2026-12-10T09:35:00+08:00", 2.000, "host-local", env="local"),
        history_row("2026-12-10T09:36:00+08:00", 2.100, "host-local", env="local"),
        history_row("2026-12-10T09:37:00+08:00", 2.000, "host-ci-a", env="ci", cpu="CI CPU"),
        history_row("2026-12-10T09:38:00+08:00", 2.100, "host-ci-b", env="ci", cpu="CI CPU"),
        history_row("2026-12-10T09:39:00+08:00", 2.200, "host-ci-b", env="ci", cpu="CI CPU"),
    ]
    code_ec, text_ec = run_history(env_mix, ["--all-groups", "--env", "ci"])
    check("--all-groups 按 --env ci 过滤",
          code_ec == 0 and "CI CPU|2" in text_ec and "Test CPU|2" not in text_ec,
          text_ec)
    check("非 modes 路径打印 ENV 作用域",
          "GATE BACKTEST ENV | ci | 只回放 env=ci 的样本" in text_ec, text_ec)
    _, text_el = run_history(env_mix, ["--all-groups", "--env", "local"])
    check("--all-groups 按 --env local 过滤",
          "Test CPU|2" in text_el and "CI CPU|2" not in text_el, text_el)
    _, text_ea = run_history(env_mix, ["--all-groups"])
    check("--env 默认 all 不过滤且不打 ENV 行",
          "Test CPU|2" in text_ea and "CI CPU|2" in text_ea
          and "GATE BACKTEST ENV |" not in text_ea, text_ea)
    code_es1, text_es1 = run_history(env_mix, ["--cpu", "Test CPU", "--cores", "2", "--env", "ci"])
    check("单组明细按 --env 过滤（local-only 分组报无样本）",
          code_es1 == 1 and "no usable samples" in text_es1, text_es1)
    code_es2, text_es2 = run_history(env_mix, ["--cpu", "CI CPU", "--cores", "2", "--env", "ci"])
    check("单组明细按 --env 保留目标 env 样本",
          code_es2 == 0 and "usable 3" in text_es2 and "GATE BACKTEST ENV | ci |" in text_es2,
          text_es2)
    _, text_efr = run_history(env_mix, ["--first-run", "--cpu", "CI CPU", "--cores", "2", "--env", "ci"])
    check("--first-run 按 --env 过滤并保留目标组首跑",
          "cold 1" in text_efr and "Test CPU|2" not in text_efr, text_efr)

    # v0.9.374：judge=abs 的行不进 ratio 判定统计（只当基线样本）。
    # 前四条建立 host-a 基线（med 3.0 → thr 3.45）；第 5 条 3.900 若按 ratio 会 fail，
    # 但它当时是 abs 4.0 判的，属于「假 fail」，必须被跳过。
    abs_rows = [
        history_row("2026-12-10T09:40:00+08:00", 2.800, "host-a", judge="ratio"),
        history_row("2026-12-10T09:41:00+08:00", 3.000, "host-a", judge="ratio"),
        history_row("2026-12-10T09:42:00+08:00", 3.200, "host-a", judge="ratio"),
        history_row("2026-12-10T09:43:00+08:00", 3.900, "host-a", judge="abs"),
        history_row("2026-12-10T09:44:00+08:00", 3.000, "host-a", judge="ratio"),
    ]
    _, text_abs = run_history(abs_rows)
    abs_counts = policy_counts(text_abs)
    check("abs 行不产生假 fail", all(v["fail"] == 0 for v in abs_counts.values()), text_abs)
    check("judge 分布表头可见", "GATE BACKTEST JUDGE | usable 5 | ratio 4" in text_abs
          and "skip-abs 1" in text_abs, text_abs.splitlines()[0] if text_abs else "")
    check("abs 行跳过有明示", "不参与 ratio 判定统计" in text_abs)
    # 对照组：同一条 3.900 若标 ratio，就必须被判 fail —— 证明上面的 0 不是别的原因。
    ratio_rows = list(abs_rows)
    ratio_rows[3] = history_row("2026-12-10T09:43:00+08:00", 3.900, "host-a", judge="ratio")
    _, text_ratio = run_history(ratio_rows)
    check("同一行标 ratio 则判 fail（对照）",
          policy_counts(text_ratio).get("host-first", {}).get("fail") == 1,
          str(policy_counts(text_ratio).get("host-first")))

    # 两个模式互斥，避免参数歧义。
    code_bad, text_bad = run_history(base_rows, ["--all-groups", "--cpu", "Test CPU"])
    check("--all-groups 与 --cpu 互斥", code_bad == 2 and "不能同时使用" in text_bad,
          f"exit {code_bad}")

    # 显式指定不存在的分组要报错而不是沉默输出。
    _, empty_text = run_history(base_rows, ["--cpu", "No Such CPU", "--cores", "8"])
    check("不存在的分组给出提示", "no usable samples" in empty_text, empty_text.strip()[:60])

    proc = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True, text=True)
    check("--help 可用", proc.returncode == 0 and "--host-min" in proc.stdout
          and "--group-min" in proc.stdout)

    # v0.9.376：group-min 模拟 A 方案。两组对照——分组先验样本不足 3 条时，
    # 真实门禁不拿分组中位，而按该 env 的 abs；3.50 高于 local abs 3.3 就该判 fail，
    # 证明回放确实换成了 abs 而不是「什么都不判」。
    cold = [
        history_row("2026-12-10T09:00:00+08:00", 3.500, "host-a", judge="ratio"),
        history_row("2026-12-10T09:01:00+08:00", 3.520, "host-b", judge="ratio"),
        history_row("2026-12-10T09:02:00+08:00", 3.540, "host-c", judge="ratio"),
    ]
    _, text_old = run_history(cold, ["--group-min", "1"])
    check("group-min 1：分组首条即当基线，不判 fail",
          policy_counts(text_old).get("host-first", {}).get("fail") == 0,
          str(policy_counts(text_old).get("host-first")))
    _, text_new = run_history(cold, ["--group-min", "3"])
    counts = policy_counts(text_new)
    # 三条都是「先验不足 3」的冷启动行，全部改判 abs；3.50/3.52/3.54 都高于本地
    # abs 3.3，所以三条全 fail —— 这正是 A 方案在本地会制造冷启动假红的地方。
    check("group-min 3：先验不足按 abs 判，三条冷启动行全 fail",
          counts.get("host-first", {}).get("fail") == 3, str(counts.get("host-first")))
    check("group-min 生效时打出 NOTE 提示",
          "模拟 A 方案" in text_new, text_new.strip()[:80])

    # v0.9.382：--modes 三种读法并排。recorded 直接用落盘 thr_ms（当次真实阈值），
    # abs 是「换 B 方案」的反事实，counterf 是复算基线的回放（只做对照，不当事实）。
    ci_rows = [
        history_row("2026-12-11T02:00:00+00:00", 2.233, "runnervmdxvd2",
                    judge="ratio", env="ci", thr=2.267),
        history_row("2026-12-11T02:01:00+00:00", 3.900, "runnervmdxvd2",
                    judge="ratio", env="ci", thr=4.0),
    ]
    code_m, text_m = run_history(ci_rows, ["--modes", "--env", "ci"])
    check("--modes 退出码 0", code_m == 0, text_m.strip()[:80])
    check("--modes 打出三种读法",
          "MODE recorded" in text_m and "MODE    abs" in text_m and "MODE counterf" in text_m,
          text_m)
    check("--modes recorded 用落盘 thr（2.233 < 2.267 通过）",
          "MODE recorded | rows 2 | fail 0" in text_m, text_m)
    check("--modes abs 全过（3.9 < 4.0）", "MODE    abs    | rows 2 | fail 0" in text_m, text_m)
    check("--modes counterf 复算基线判红 1 条（2.6×1.15=2.99 < 3.9）",
          "MODE counterf | rows 2 | fail 1" in text_m, text_m)
    check("--modes 明示 counterf 非真相", "复算基线，非当时真相" in text_m, text_m)
    # local 侧：本机 abs 3.3 会误杀 ratio 放行的行 —— 这是「B 只能用于 ci」的证据。
    local_rows = [
        history_row("2026-12-11T03:00:00+08:00", 3.200, "host-a", judge="ratio"),
        history_row("2026-12-11T03:01:00+08:00", 3.500, "host-a", judge="ratio"),
        history_row("2026-12-11T03:02:00+08:00", 3.500, "host-a", judge="ratio"),
        history_row("2026-12-11T03:03:00+08:00", 3.900, "host-a", judge="ratio"),
    ]
    _, text_lm = run_history(local_rows, ["--modes", "--env", "local"])
    check("--modes local 上 abs 3.3 误杀 3 条",
          "MODE    abs    | rows 4 | fail 3" in text_lm, text_lm)
    check("--modes local 的 recorded 全过（落盘 thr 4.0）",
          "MODE recorded | rows 4 | fail 0" in text_lm, text_lm)
    # 基线不跨 env 借样本：只放一条 ci，不允许拿前面三条 local 3.5 当宿主基线。
    cross_rows = local_rows + [
        history_row("2026-12-11T02:02:00+00:00", 3.900, "host-a", judge="ratio", env="ci"),
    ]
    _, text_cs = run_history(cross_rows, ["--modes", "--env", "ci"])
    check("--modes 基线不跨 env 借样本",
          "level host 0 group 0 abs 1" in text_cs, text_cs)
    # v0.9.454：样本筛选必须跟着 --cap 走。thr=4.100 的样本在 cap 4.0 下不合法
    # （被 sample_usable 剔除），在 cap 4.2 下就是正常基线；同一份 history 两种 cap
    # 应给出不同的可用条数与判定，否则 cap 实验的样本集与判定口径就是分叉的。
    cap_rows = [
        history_row("2026-12-11T06:00:00+08:00", 3.000, "host-a", thr=4.1, env="ci"),
        history_row("2026-12-11T06:01:00+08:00", 3.000, "host-a", thr=4.1, env="ci"),
        history_row("2026-12-11T06:02:00+08:00", 3.000, "host-a", thr=4.1, env="ci"),
        history_row("2026-12-11T06:03:00+08:00", 3.600, "host-a", thr=4.0, env="ci"),
    ]
    _, text_cap40 = run_history(cap_rows, ["--env", "ci"])
    _, text_cap42 = run_history(cap_rows, ["--env", "ci", "--cap", "4.2"])
    check("cap 4.0 只认 1 条可用样本（thr 4.1 被剔）",
          "usable 1 |" in text_cap40, text_cap40)
    check("cap 4.2 认 4 条可用样本（thr 4.1 纳入）",
          "usable 4 |" in text_cap42, text_cap42)
    check("cap 4.2 用 4.1 样本当基线后 3.6 判红",
          policy_counts(text_cap42).get("host-first", {}).get("fail") == 1, text_cap42)
    check("cap 4.0 无基线落 ci abs 4.0，3.6 判绿",
          policy_counts(text_cap40).get("host-first", {}).get("fail") == 0, text_cap40)
    check("回放打印样本口径 cap", "GATE BACKTEST SAMPLE | cap 4.200" in text_cap42, text_cap42)

    # v0.9.476：基线收不收红样本（green / all / 连红 k 次刷新）——拍板需要的分母。
    # 夹具：3 条 2.0 绿 → 5 条 2.5 红 → 2 条 2.5 绿（机器漂了，基线没漂）。
    drift_rows = ([history_row(f"2026-12-10T08:0{i}:00+08:00", 2.0, "host-drift",
                               env="ci", judge="ratio") for i in range(3)]
                  + [history_row(f"2026-12-10T09:0{i}:00+08:00", 2.5, "host-drift",
                                 env="ci", judge="ratio", gate="fail", thr=2.3)
                     for i in range(5)]
                  + [history_row(f"2026-12-10T10:0{i}:00+08:00", 2.5, "host-drift",
                                 env="ci", judge="ratio", thr=2.9) for i in range(2)])
    code_inc, text_inc = run_history(drift_rows, ["--modes", "--env", "ci",
                                                  "--inclusion-compare"])
    check("收样对比退出码 0 且有 INCLUSION 行",
          code_inc == 0 and "INCLUSION | env ci |" in text_inc, text_inc.strip()[:200])
    check("收样对比只回放 judge=ratio 家族（样本 10）", "样本 10（judge=ratio 家族）" in text_inc,
          text_inc)
    # 手算依据（median 的偶数取中间两值均值，最容易算错的一步）：
    #   红样本 <2 条时 prior=[2,2,2] → med 2.0 → thr 2.3，仍红；
    #   红样本满 3 条 prior=[2,2,2,2.5,2.5,2.5] → med 2.25 → thr 2.5875，2.5 过。
    check("green 口径与 recorded 同量级（7 vs 5，差 +2）",
          "green 7（recorded 5，差 +2）" in text_inc, text_inc)
    check("all 口径少 4 次红（红样本进基线，中位被抬到 2.25）", "all 3 (-4)" in text_inc, text_inc)
    check("refresh3 少 3 次红（比 all 多红 1 次：连红被绿行打断后基线又掉回去）",
          "refresh3 4 (-3)" in text_inc, text_inc)
    check("行尾写明「少红不等于变好」", "少红不等于变好" in text_inc, text_inc)
    code_rk, text_rk = run_history(drift_rows, ["--modes", "--refresh-k", "0"])
    check("--refresh-k 0 被拒（连红 0 次就收红样本等于不要门禁）",
          code_rk == 2 and "refresh-k" in text_rk, f"exit {code_rk}")

    # v0.9.477：--inclusion-missed 必须回答「吞掉的几次红是哪档」，且计数单位是 run。
    code_ms, text_ms = run_history(drift_rows, ["--modes", "--env", "ci",
                                               "--inclusion-missed"])
    check("收样被吞退出码 0 且有 INCLUSION MISSED 行",
          code_ms == 0 and "INCLUSION MISSED | env ci |" in text_ms, text_ms.strip()[:200])
    check("被吞行数与 green-all 差值一致（4/7 行）", "被吸收 4/7 行" in text_ms, text_ms)
    # 夹具行没有 run_id 列：不能去重就各自单列「无标定」，绝不硬分类。
    check("无 run_id 时不编造归因（无标定 4）",
          "无标定 4" in text_ms and "吸收掉的真回归 0/4 run" in text_ms, text_ms)
    # 同一 run 的多条样本只能算一次：按行数报会把「1 次真回归」虚报成 4 次。
    # v0.9.484 顺手修夹具列位：真实 history 是 20 列，run_id 在第 19 列（data 列之后），
    # 直接接 "\tR1\t1" 会把 run_id 写进 data 列、attempt 写进 run_id 列（旧夹具靠
    # 「所有行都撞上同一串错位值」碰巧折成一个 unit，没暴露出来）。
    same_run = [row + "\t-\tR1\t1" if i >= 3 else row
                for i, row in enumerate(drift_rows)]
    code_sr, text_sr = run_history(same_run, ["--modes", "--env", "ci",
                                              "--inclusion-missed"])
    check("同 run 多行去重成一个 run（4 行 1 次 run）",
          "被吸收 4/7 行（1 次 run）" in text_sr, text_sr)

    # v0.9.482：老行把 run_id 写成占位符 `-`（不是空串）。旧版只看 `if rid` 就把它
    # 当成一个真 run id，3 条互不相干的老行被折成 1 个 unit——与「各自单列，不编造合并」
    # 相反。修法：`-` 与空串一样视为缺 run_id。
    legacy_rows = [row + "\t-\t-" for row in drift_rows]
    code_lg, text_lg = run_history(legacy_rows, ["--modes", "--env", "ci",
                                                "--inclusion-missed"])
    check("run_id 为占位符 - 按缺 run_id 处理（无标定 4，不折成 1）",
          "无标定 4" in text_lg and "被吸收 4/7 行（4 次 run）" in text_lg, text_lg)
    check("占位符 - 不会被当成 run（例子不带 -:a-）", "-:a-" not in text_lg, text_lg)

    # v0.9.478：cap 是另一条待拍板的轴——抬 cap 能放开「被 cap 削掉余量」的自伤，
    # 但也会放真回归，所以必须报「新放开的那几次是哪档」。
    cap_rows = [history_row(f"2026-12-10T08:0{i}:00+08:00", 3.5, "host-cap",
                            env="ci", judge="ratio", thr=4.0) for i in range(3)]
    cap_rows.append(history_row("2026-12-10T09:00:00+08:00", 4.02, "host-cap",
                                env="ci", judge="ratio", thr=4.0))
    code_cs, text_cs = run_history(cap_rows, ["--modes", "--env", "ci",
                                             "--cap-scan", "4.0,4.1"])
    check("cap 扫描退出码 0 且有 CAP SCAN 行",
          code_cs == 0 and "CAP SCAN | env ci |" in text_cs, text_cs.strip()[:200])
    # 3.5 × 1.15 = 4.025：cap 4.0 时 thr 被钉在 4.0，4.02 红；cap 4.1 时 thr=4.025 放行。
    check("抬 cap 放开 1 行（cap 墙），真回归 0",
          "cap 4.1 红 0（-1，-100.0%）" in text_cs
          and "新放开 1 行（1 次 run）" in text_cs
          and "放开真回归 0/1 run" in text_cs, text_cs)
    check("cap 扫描声明样本按最大 cap 筛", "cap-scan 样本按最大 cap 4.1 筛" in text_cs, text_cs)
    # v0.9.487：CAP SCAN 每档报 eff-factor = min(cap, base×1.15)/base。
    # 夹具：3 条 3.5 → base 3.5、thr_raw 4.025；cap 4.0 把后 3 行的阈值削成 4.000
    # （eff = 4.0/3.5 = 1.143，名义 1.150），4.02 那行因此红；cap 4.1 时 4.025 不再被削。
    check("cap 扫描报基准 cap 被削行数与 eff-factor",
          "CAP SCAN | env ci | cap 4 被 cap 削 3 行（1 台，其中红 1 行）" in text_cs
          and "eff-factor 最小 1.143 中位 1.143（名义 1.150）" in text_cs, text_cs)
    check("cap 扫描按宿主列出被削行",
          "按宿主：Test CPU 3 行（eff 最小 1.143）" in text_cs, text_cs)
    check("cap 扫描抬 cap 后未被削的行明说未削",
          "CAP SCAN | env ci | cap 4.1 未被 cap 削任何行（eff-factor 全为名义 1.150）" in text_cs,
          text_cs)
    pos_eff41 = text_cs.find("cap 4.1 未被 cap 削任何行")
    pos_free41 = text_cs.find("cap 4.1 新放开")
    check("eff-factor 行排在放开明细之前（先削多少、再放开谁）",
          pos_eff41 >= 0 and pos_free41 > pos_eff41, text_cs)
    code_c1, text_c1 = run_history(cap_rows, ["--modes", "--cap-scan", "4.1"])
    check("--cap-scan 少于两档被拒", code_c1 == 2 and "至少给两个" in text_c1, f"exit {code_c1}")
    code_c2, text_c2 = run_history(cap_rows, ["--modes", "--cap-scan", "4.1,4.0"])
    check("--cap-scan 降序被拒", code_c2 == 2 and "升序" in text_c2, f"exit {code_c2}")

    # v0.9.479：第三条轴——同机连红 k 次后刷新基线。k 越小开的口子越大，
    # 所以既要报「少几次红」，也要报「放开的是哪几档」。
    code_rs, text_rs = run_history(drift_rows, ["--modes", "--env", "ci",
                                              "--refresh-scan", "2,3,4"])
    check("refresh 扫描退出码 0 且有 REFRESH SCAN 行",
          code_rs == 0 and "REFRESH SCAN | env ci |" in text_rs, text_rs.strip()[:200])
    # 漂移夹具：3 条绿 2.0 + 5 条红 2.5。k=3 时第 4 条红起基线中位变 2.25 → thr 2.5875 放行，
    # 故 k=2/3 都少 3 次红；k=4 要到第 5 条才凑够 streak，少 2 次。
    check("refresh k=2/3 各少 3 次红、k=4 少 2 次",
          "基准 green 红 7" in text_rs and "k 2 红 4（-3，-42.9%）" in text_rs
          and "k 3 红 4（-3，-42.9%）" in text_rs and "k 4 红 5（-2，-28.6%）" in text_rs,
          text_rs)
    check("refresh 明细报放开档位", "僵死放开是收益" in text_rs, text_rs)
    code_r0, text_r0 = run_history(drift_rows, ["--modes", "--refresh-scan", "0"])
    check("--refresh-scan k=0 被拒", code_r0 == 2 and "必须 >= 1" in text_r0, f"exit {code_r0}")
    code_rc, text_rc = run_history(drift_rows, ["--modes", "--refresh-scan", "2",
                                                "--cap-scan", "4.0,4.1"])
    check("--refresh-scan 与 --cap-scan 互斥",
          code_rc == 2 and "不能同时用" in text_rc, f"exit {code_rc}")

    # v0.9.480：组合轴。单轴相加只是上界，必须真重放——cap 抬高后红变绿会打断 streak，
    # refresh 的触发次数会跟着变，两者不是简单相加。
    code_cb, text_cb = run_history(cap_rows, ["--modes", "--env", "ci",
                                             "--combo-scan", "4.1:4,4.0:4"])
    check("组合扫描退出码 0 且有 COMBO SCAN 行",
          code_cb == 0 and "COMBO SCAN | env ci |" in text_cb, text_cb.strip()[:200])
    # 同一张夹具：cap 4.0 时 thr 被钉在 4.0，4.02 红；cap 4.1 放行。
    # refresh k=4 对这条（单次红、无 streak）不起作用，所以两格差值全部来自 cap。
    check("组合里 cap 抬到 4.1 放行、cap 4.0 不动",
          "cap 4.1 + refresh k 4 红 0（-1，-100.0%）" in text_cb
          and "cap 4 + refresh k 4 红 1（+0，+0.0%）" in text_cb, text_cb)
    check("组合明细声明单轴相加只是上界", "单轴相加只是上界" in text_cb, text_cb)
    code_cb2, text_cb2 = run_history(cap_rows, ["--modes", "--combo-scan", "4.1"])
    check("--combo-scan 缺 k 被拒", code_cb2 == 2 and "cap:k" in text_cb2, f"exit {code_cb2}")
    code_cb3, text_cb3 = run_history(cap_rows, ["--modes", "--combo-scan", "4.1:4",
                                                "--refresh-scan", "4"])
    check("--combo-scan 与 --refresh-scan 互斥",
          code_cb3 == 2 and "不能同时用" in text_cb3, f"exit {code_cb3}")

    # v0.9.481：超阈余量。总红数被「脆红」主导——任何微调都能刷低，
    # 真正该看的是「硬红（>10%）还剩几次」。夹具刻意放一条 12.5% 的硬红，验证它不被旋钮动到。
    margin_rows = (
        [history_row(f"2026-12-10T08:0{i}:00+08:00", 3.5, "host-margin",
                     judge="ratio", env="ci", thr=4.0) for i in range(3)]
        + [history_row("2026-12-10T08:10:00+08:00", 4.02, "host-margin",
                       judge="ratio", env="ci", thr=4.0, gate="fail")]
        + [history_row("2026-12-10T08:11:00+08:00", 4.50, "host-margin",
                       judge="ratio", env="ci", thr=4.0, gate="fail")]
    )
    code_mg, text_mg = run_history(margin_rows, ["--env", "ci", "--with-margin"])
    check("余量画像退出码 0 且有 MARGIN 行",
          code_mg == 0 and "MARGIN | env ci | green@4 | 红 2" in text_mg, text_mg.strip()[:240])
    # 4.02/4.00-1=0.5% 落 <=1%，4.50/4.00-1=12.5% 落 >10% 且算硬红。
    check("余量分档 <=1% 与 >10% 各 1 条、硬红 1",
          "<=1% 1" in text_mg and ">10% 1" in text_mg and "硬红(本视角阈值 >10%) 1" in text_mg, text_mg)
    check("单独用与 scan 基准同口径（judge=ratio 家族）",
          "judge=ratio 家族 5 行" in text_mg, text_mg)
    check("单独用声明 unknown 旧行不再计入", "unknown 旧行不再计入（0.9.483 修）" in text_mg, text_mg)
    # 硬红是**显示刻度**不是判定线：4.50 仍是红，阈值不许因为余量大小而放宽。
    check("硬红仍计入红数（余量不是判定线）", "红 2" in text_mg, text_mg)

    # v0.9.483：unknown 旧行（15 列，无 judge 列）不算进 --with-margin。
    # 旧版直接拿整张 env 表回放，unknown 行被 judged_by_ratio 当 True 计入（77 vs 78）。
    unknown_row = history_row("2026-12-10T08:12:00+08:00", 4.50, "host-margin",
                              env="ci", thr=4.0, gate="fail")
    _, text_um = run_history(margin_rows + [unknown_row], ["--env", "ci", "--with-margin"])
    check("unknown 旧行不计入余量画像（红仍 2，不因多一行变 3）",
          "红 2 |" in text_um and "judge=ratio 家族 5 行" in text_um, text_um)
    # 对照：同一行标上 judge=ratio 就必须被算进来（红 3）。
    _, text_um2 = run_history(
        margin_rows + [history_row("2026-12-10T08:12:00+08:00", 4.50, "host-margin",
                                   judge="ratio", env="ci", thr=4.0, gate="fail")],
        ["--env", "ci", "--with-margin"])
    check("同一条标 judge=ratio 则计入（对照：红 3）", "红 3 |" in text_um2, text_um2)

    # v0.9.483：--by-host 把硬红按宿主（CPU 型号）拆开——「按宿主开小灶是不是短清单」。
    # 夹具：两台 CPU 各 3 条绿 3.5 + 1 条红；9V45 红 4.50（余量 12.5% 硬红）、
    # 8370C 红 4.02（余量 0.5% 脆红），第三台 CPU 全绿（验证「无红 CPU」那行）。
    cpu_a = "AMD EPYC 9V45 96-Core Processor"
    cpu_b = "Intel(R) Xeon(R) Platinum 8370C CPU @ 2.80GHz"
    bh_rows = (
        [history_row(f"2026-12-10T08:0{i}:00+08:00", 3.5, "host-h1", cpu=cpu_a,
                     judge="ratio", env="ci", thr=4.0) for i in range(3)]
        + [history_row("2026-12-10T08:10:00+08:00", 4.50, "host-h1", cpu=cpu_a,
                       judge="ratio", env="ci", thr=4.0, gate="fail")]
        + [history_row(f"2026-12-10T08:2{i}:00+08:00", 3.5, "host-h2", cpu=cpu_b,
                       judge="ratio", env="ci", thr=4.0) for i in range(3)]
        + [history_row("2026-12-10T08:30:00+08:00", 4.02, "host-h2", cpu=cpu_b,
                       judge="ratio", env="ci", thr=4.0, gate="fail")]
        + [history_row(f"2026-12-10T08:4{i}:00+08:00", 3.5, "host-h3", cpu="Other CPU",
                       judge="ratio", env="ci", thr=4.0) for i in range(2)]
    )
    code_bh, text_bh = run_history(bh_rows, ["--env", "ci", "--by-host"])
    check("--by-host 退出码 0 且有 BY HOST 摘要行",
          code_bh == 0 and "BY HOST | env ci | 基准 green@4 | 红 2 行（2/3 台 CPU）| 硬红(本视角阈值 >10%) 1 行（1/3 台）" in text_bh,
          text_bh)
    check("硬红只出在 9V45 1（100.0%）",
          "硬红只出在：9V45 1（100.0%）" in text_bh, text_bh)
    check("9V45 行：红 1 行、硬红 1 行、余量 12.5%、归因无标定",
          "BY HOST | env ci | 9V45 | 红 1 行（1 次 run）| 硬红 1 行（1 次 run）| 硬红余量中位 12.5% 最大 12.5% | 硬红归因 无标定 1"
          in text_bh, text_bh)
    check("8370C 行：硬红 0 行退回按全部红行归因、短名取 8370C",
          "BY HOST | env ci | 8370C | 红 1 行（1 次 run）| 硬红 0 行 | 红归因 无标定 1" in text_bh,
          text_bh)
    check("无红 CPU 单列一行", "无红 CPU 1/3 台：Other CPU" in text_bh, text_bh)
    code_bh2, text_bh2 = run_history(bh_rows, ["--env", "ci", "--by-host", "--with-margin"])
    check("--by-host 与 --with-margin 互斥", code_bh2 == 2 and "不能与 --with-margin" in text_bh2,
          f"exit {code_bh2} {text_bh2[-120:]}")
    code_bh3, text_bh3 = run_history(bh_rows, ["--env", "ci", "--by-host",
                                                "--cap-scan", "4.0,4.1"])
    check("--by-host 与 --cap-scan 互斥", code_bh3 == 2 and "--by-host 不能与" in text_bh3,
          f"exit {code_bh3} {text_bh3[-120:]}")

    # v0.9.484：--refresh-rescue——refresh k 到底救回了哪些红 run，尾连红救不救得回。
    # 夹具（同一宿主 9V45）：3 条绿 2.0 → 3 个红 run 各 2 行 2.5（R1/R2/R3）→ 1 个绿 run 2.0
    # → 2 个红 run（R4/R5 各 1 行）。k=4 时连败行数在 R3 首行前刚好凑到 4，R3 整 run 转绿；
    # R1/R2 判在凑够之前 → 未救；绿 run 把 streak 清零，R4/R5 又从头累 → 未救且构成尾连红。
    def rescue_run(rid: str, hour: int, minute: int, n: int) -> list[str]:
        # 真实 history 是 20 列：第 18 列 data、第 19 列 run_id、第 20 列 run_attempt
        return [history_row(f"2026-12-10T{hour:02d}:{minute:02d}:00+08:00", 2.5, "host-r",
                            cpu=cpu_a, judge="ratio", env="ci", gate="fail", thr=2.3)
                + f"\t-\t{rid}\t1" for minute in range(minute, minute + n)]

    rescue_rows = (
        [history_row(f"2026-12-10T08:0{i}:00+08:00", 2.0, "host-r", cpu=cpu_a,
                     judge="ratio", env="ci") for i in range(3)]
        + rescue_run("R1", 9, 0, 2) + rescue_run("R2", 9, 2, 2) + rescue_run("R3", 9, 4, 2)
        + [history_row(f"2026-12-10T10:0{i}:00+08:00", 2.0, "host-r", cpu=cpu_a,
                       judge="ratio", env="ci") for i in range(2)]
        + rescue_run("R4", 11, 0, 1) + rescue_run("R5", 11, 1, 1)
    )
    code_rr, text_rr = run_history(rescue_rows, ["--env", "ci", "--refresh-k", "4",
                                                "--refresh-rescue"])
    check("--refresh-rescue 退出码 0 且有 REFRESH RESCUE 摘要行",
          code_rr == 0 and "REFRESH RESCUE | env ci | k 4 | 红 5 次 run-unit" in text_rr,
          text_rr)
    check("k=4 只把凑够连败的 R3 整 run 救绿（1 全绿 · 0 部分 · 4 未救）",
          "整 run 全绿 1 · 部分转绿 0 · 未救 4" in text_rr
          and "被 k 捞回 2 行（1 次 run）" in text_rr and "全绿 run：R3:a1" in text_rr,
          text_rr)
    check("尾连红报连红次数与 k 救回数",
          "REFRESH RESCUE | env ci | 尾连红 9V45 | 连红 2 次（R4:a1 → R5:a1）| k 4 救回 0/2"
          in text_rr, text_rr)
    code_rr3, text_rr3 = run_history(rescue_rows, ["--env", "ci", "--refresh-k", "3",
                                                  "--refresh-rescue"])
    check("k=3 把 R2 部分转绿（仍算红 run）",
          "整 run 全绿 1 · 部分转绿 1 · 未救 3" in text_rr3
          and "部分转绿 run：R2:a1" in text_rr3, text_rr3)
    # 老行没有 run_id：各自单列成 unit，不编造合并（同 _bucket_units）。
    rescue_legacy = [row.rsplit("\t-\t", 1)[0] for row in rescue_rows]
    _, text_rl = run_history(rescue_legacy, ["--env", "ci", "--refresh-k", "4",
                                             "--refresh-rescue"])
    check("无 run_id 老行各自单列 (红 8 次 run-unit，全绿 2)",
          "红 8 次 run-unit（含无 run_id 老行 8）" in text_rl
          and "整 run 全绿 2 · 部分转绿 0 · 未救 6" in text_rl
          and "全绿 run：老行@2026-12-10、老行@2026-12-10" in text_rl, text_rl)
    code_rr2, text_rr2 = run_history(rescue_rows, ["--env", "ci", "--refresh-rescue",
                                                   "--with-margin"])
    check("--refresh-rescue 与 --with-margin 互斥",
          code_rr2 == 2 and "不能与" in text_rr2, f"exit {code_rr2} {text_rr2[-120:]}")
    code_rr4, text_rr4 = run_history(rescue_rows, ["--env", "ci", "--refresh-rescue",
                                                   "--refresh-scan", "3"])
    check("--refresh-rescue 与 --refresh-scan 互斥",
          code_rr4 == 2 and "不能与" in text_rr4, f"exit {code_rr4} {text_rr4[-120:]}")

    # v0.9.485：--host-axes 逐宿主并排基准与候选——「这套旋钮下去，每台宿主各剩几次红」。
    # 夹具：9V45 3 绿 2.0（thr 2.3）+ 4 红 2.5（k=1 到第 4 行时红样本凑够 3 条把中位抬到 2.25
    # → thr 2.5875 转绿 1 行）；8370C 3 绿 3.5（thr 被 cap 4.0 钉死）+ 1 红 4.01（cap 4.1 放开）；
    # 9V74 3 绿 2.0 + 1 红 4.5（硬红，任何候选都救不回）。
    cpu_c = "AMD EPYC 9V74 80-Core Processor"
    host_axes_rows = (
        [history_row(f"2026-12-10T08:0{i}:00+08:00", 2.0, "host-x", cpu=cpu_a,
                     judge="ratio", env="ci", thr=2.3) for i in range(3)]
        + [history_row(f"2026-12-10T08:1{i}:00+08:00", 2.5, "host-x", cpu=cpu_a,
                       judge="ratio", env="ci", thr=2.3, gate="fail") for i in range(4)]
        + [history_row(f"2026-12-10T08:2{i}:00+08:00", 3.5, "host-y", cpu=cpu_b,
                       judge="ratio", env="ci", thr=4.0) for i in range(3)]
        + [history_row("2026-12-10T08:30:00+08:00", 4.01, "host-y", cpu=cpu_b,
                       judge="ratio", env="ci", thr=4.0, gate="fail")]
        + [history_row(f"2026-12-10T08:4{i}:00+08:00", 2.0, "host-z", cpu=cpu_c,
                       judge="ratio", env="ci", thr=2.3) for i in range(3)]
        + [history_row("2026-12-10T08:50:00+08:00", 4.5, "host-z", cpu=cpu_c,
                       judge="ratio", env="ci", thr=2.3, gate="fail")]
    )
    code_ha, text_ha = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "cap:4.1,k:1,combo:4.1:1"])
    check("--host-axes 退出码 0 且基准行逐宿主报 红/硬红",
          code_ha == 0 and "HOST AXIS | env ci | 样本 15 | 基准 green@4 | 红 6 行 | 基准硬红 1 行"
          " | 9V45 4/0 · 8370C 1/0 · 9V74 1/1" in text_ha, text_ha)
    check("cap:4.1 只动 8370C（-1），硬红剩 1/1",
          "HOST AXIS | env ci | cap 4.1 | 红 5 行（-1）| 硬红剩 1/1"
          " | 9V45 4/0（+0） · 8370C 0/0（-1） · 9V74 1/1（+0）" in text_ha, text_ha)
    check("k:1 只动 9V45（-1）",
          "HOST AXIS | env ci | k 1 | 红 5 行（-1）| 硬红剩 1/1"
          " | 9V45 3/0（-1） · 8370C 1/0（+0） · 9V74 1/1（+0）" in text_ha, text_ha)
    check("combo:4.1:1 两台的收益相加（-2）",
          "HOST AXIS | env ci | cap 4.1 + k 1 | 红 4 行（-2）| 硬红剩 1/1"
          " | 9V45 3/0（-1） · 8370C 0/0（-1） · 9V74 1/1（+0）" in text_ha, text_ha)
    code_ha1, text_ha1 = run_history(host_axes_rows,
                                     ["--env", "ci", "--host-axes", "cap:4.1", "--by-host"])
    check("--host-axes 与 --by-host 互斥",
          code_ha1 == 2 and "--host-axes 不能与" in text_ha1,
          f"exit {code_ha1} {text_ha1[-120:]}")
    code_ha2, text_ha2 = run_history(host_axes_rows, ["--env", "ci", "--host-axes", "foo:1"])
    check("--host-axes 认不出的 token 报错",
          code_ha2 == 2 and "认不出" in text_ha2, f"exit {code_ha2} {text_ha2[-120:]}")
    code_ha3, text_ha3 = run_history(host_axes_rows, ["--env", "ci", "--host-axes", "k:0"])
    check("--host-axes 的 k 必须 >=1",
          code_ha3 == 2 and "k 必须 >= 1" in text_ha3, f"exit {code_ha3} {text_ha3[-120:]}")

    # v0.9.493：--host-axes 新增 hostcombo:cap:HOST:k——cap 与「按宿主 refresh k」组合，
    # 只让目标 CPU 型号的连红刷新生效，其余宿主保持 green（硬红仍按基准视角量）。
    code_hc, text_hc = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "hostcombo:4.1:9V45:1"])
    check("hostcombo:4.1:9V45:1 同时放开 8370C(cap) 与 9V45(按宿主 k)",
          code_hc == 0 and "HOST AXIS | env ci | cap 4.1 + 9V45 k 1 | 红 4 行（-2）| "
          "硬红剩 1/1 | 9V45 3/0（-1） · 8370C 0/0（-1） · 9V74 1/1（+0）" in text_hc, text_hc)
    code_hc1, text_hc1 = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "hostcombo:4.1:9V74:1"])
    check("hostcombo:4.1:9V74:1 只放 cap，不误放开 9V45（同 cap:4.1）",
          code_hc1 == 0 and "HOST AXIS | env ci | cap 4.1 + 9V74 k 1 | 红 5 行（-1）| "
          "硬红剩 1/1 | 9V45 4/0（+0） · 8370C 0/0（-1） · 9V74 1/1（+0）" in text_hc1, text_hc1)
    code_hc2, text_hc2 = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "hostcombo:4.1:9V99:1"])
    check("hostcombo 认不出的宿主报可选清单且不拖垮其它输出",
          code_hc2 == 0 and "HOST AXIS | env ci | 样本 15 |" in text_hc2
          and "HOST AXIS | env ci | cap 4.1 + 9V99 k 1 | 宿主 9V99 不在样本里"
              "（可选：9V45、9V74、8370C）" in text_hc2, text_hc2)
    code_hc3, text_hc3 = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "hostcombo:4.1:9V45"])
    check("hostcombo 缺 k 被拒（要写成 hostcombo:cap:HOST:k）",
          code_hc3 == 2 and "hostcombo:cap:HOST:k" in text_hc3, f"exit {code_hc3} {text_hc3[-120:]}")
    code_hc4, text_hc4 = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "hostcombo:4.1:9V45:0"])
    check("hostcombo 的 k 必须 >=1",
          code_hc4 == 2 and "k 必须 >= 1" in text_hc4, f"exit {code_hc4} {text_hc4[-120:]}")
    code_hc5, text_hc5 = run_history(
        host_axes_rows, ["--env", "ci", "--host-axes", "hostcombo:4.1::1"])
    check("hostcombo 缺宿主名被拒",
          code_hc5 == 2 and "hostcombo:cap:HOST:k" in text_hc5, f"exit {code_hc5} {text_hc5[-120:]}")

    # v0.9.494：--run-axes 按 run 单元看候选影响——「行级少红几次」不等于「几个 CI run 变绿」。
    # 夹具：9V45 3 绿 + R1 一个红 run 4 行 2.5（k1 只能部分转绿 4→3）；8370C 3 绿（cap 钉死）
    # + C1 一个红 run 1 行 4.01（cap4.1 整 run 翻绿）；9V74 3 绿 + H1 红 run 1 行 4.5（硬红）；
    # 另加一条无 run_id 老红行（单列不合并）。
    def mark_run(row: str, rid: str, att: str = "1") -> str:
        return row + f"\t-\t{rid}\t{att}"

    run_axes_rows = (
        [mark_run(history_row(f"2026-12-10T08:0{i}:00+08:00", 2.0, "host-x", cpu=cpu_a,
                              judge="ratio", env="ci", thr=2.3), "G1") for i in range(3)]
        + [mark_run(history_row(f"2026-12-10T08:1{i}:00+08:00", 2.5, "host-x", cpu=cpu_a,
                                judge="ratio", env="ci", thr=2.3, gate="fail"), "R1")
           for i in range(4)]
        + [mark_run(history_row(f"2026-12-10T08:2{i}:00+08:00", 3.5, "host-y", cpu=cpu_b,
                                judge="ratio", env="ci", thr=4.0), "G2") for i in range(3)]
        + [mark_run(history_row("2026-12-10T08:30:00+08:00", 4.01, "host-y", cpu=cpu_b,
                                judge="ratio", env="ci", thr=4.0, gate="fail"), "C1")]
        + [mark_run(history_row(f"2026-12-10T08:4{i}:00+08:00", 2.0, "host-z", cpu=cpu_c,
                                judge="ratio", env="ci", thr=2.3), "G3") for i in range(3)]
        + [mark_run(history_row("2026-12-10T08:50:00+08:00", 4.5, "host-z", cpu=cpu_c,
                                judge="ratio", env="ci", thr=2.3, gate="fail"), "H1")]
        + [history_row("2026-12-10T08:55:00+08:00", 4.5, "host-z", cpu=cpu_c,
                       judge="ratio", env="ci", thr=2.3, gate="fail")]
    )
    code_ra, text_ra = run_history(
        run_axes_rows, ["--env", "ci", "--run-axes", "cap:4.1,k:1,combo:4.1:1"])
    check("--run-axes 退出码 0 且基准行报红 run 单元/无 run_id 单列",
          code_ra == 0 and "RUN AXIS | env ci | 样本 16 | 基准 green@4 | 红 7 行 | "
          "红 run 单元 3/6（无 run_id 红行 1）| 硬红 2 行"
          "（含硬红 run 单元 1 + 无 run_id 1 行）" in text_ra, text_ra)
    check("cap:4.1 把 8370C 的单行红 run C1 整 run 翻绿（少 1 个红 run 单元）",
          "RUN AXIS | env ci | cap 4.1 | 红 6 行（-1）| 硬红剩 2/2 | "
          "红 run 单元 2/6（-1）| 翻绿 1（8370C 1）· 新红 0 · 部分转绿 0 | "
          "无 run_id 红行 1（+0） | 翻绿 run：C1:1" in text_ra, text_ra)
    check("k:1 只把 R1 部分转绿（行 -1，红 run 单元不变）",
          "RUN AXIS | env ci | k 1 | 红 6 行（-1）| 硬红剩 2/2 | "
          "红 run 单元 3/6（+0）| 翻绿 0（无）· 新红 0 · 部分转绿 1 | "
          "无 run_id 红行 1（+0）" in text_ra and "翻绿 run：" not in
          next(line for line in text_ra.splitlines() if "| k 1 |" in line), text_ra)
    check("combo:4.1:1 同时拿到翻绿 1 + 部分转绿 1",
          "RUN AXIS | env ci | cap 4.1 + k 1 | 红 5 行（-2）| 硬红剩 2/2 | "
          "红 run 单元 2/6（-1）| 翻绿 1（8370C 1）· 新红 0 · 部分转绿 1 | "
          "无 run_id 红行 1（+0）" in text_ra, text_ra)
    code_ra1, text_ra1 = run_history(
        run_axes_rows, ["--env", "ci", "--run-axes", "cap:4.1", "--host-axes", "cap:4.1"])
    check("--run-axes 与 --host-axes 互斥",
          code_ra1 == 2 and "--run-axes 不能与" in text_ra1, f"exit {code_ra1} {text_ra1[-120:]}")
    code_ra2, text_ra2 = run_history(
        run_axes_rows, ["--env", "ci", "--run-axes", "hostcombo:4.1:9V99:1"])
    check("--run-axes 认不出的宿主报可选清单",
          code_ra2 == 0 and "RUN AXIS | env ci | cap 4.1 + 9V99 k 1 | 宿主 9V99 不在样本里"
          "（可选：9V45、9V74、8370C）" in text_ra2, text_ra2)
    # v0.9.495：--run-axes-attrib 给翻绿 run 按基准 cap/factor 打六档归因（无标定单列）。
    code_ra3, text_ra3 = run_history(
        run_axes_rows, ["--env", "ci", "--run-axes", "cap:4.1,cap:4.2",
                        "--run-axes-attrib"])
    check("--run-axes-attrib 打印翻绿 run 归因且无标定时不硬分类",
          code_ra3 == 0 and "NOTE         --run-axes-attrib 按基准 cap/factor 归因翻绿 run 的基准红行"
          in text_ra3
          and "RUN AXIS ATTRIB | env ci | cap 4.1 | 翻绿 1 次 run 归因：无标定 1 | "
              "真回归 0/0 有标定 · 自伤 0/0 | 无标定 1 | 明细：C1:1(无标定)" in text_ra3,
          text_ra3)
    code_ra4, text_ra4 = run_history(
        run_axes_rows, ["--env", "ci", "--run-axes-attrib"])
    check("--run-axes-attrib 必须配合 --run-axes",
          code_ra4 == 2 and "--run-axes-attrib 必须与 --run-axes 同时使用" in text_ra4,
          f"exit {code_ra4} {text_ra4[-120:]}")
    # 有标定对时归因走 gate-red-attrib：cap 墙行的 thr 被 cap 钉死且 p95 越 cap → cap-wall。
    cpu_w = "AMD EPYC 7763 64-Core Processor"
    def mark_host_run(row: str, rid: str) -> str:
        return row + f"\thost\t{rid}\t1"
    attr_rows = [
        mark_host_run(history_row("2026-12-10T08:00:00+08:00", 3.5, "host-w",
                                  cpu=cpu_w, judge="ratio", env="ci", thr=4.0), "G1"),
        mark_host_run(history_row("2026-12-10T08:10:00+08:00", 4.01, "host-w",
                                  cpu=cpu_w, judge="ratio", env="ci", thr=4.0,
                                  gate="fail"), "C1"),
    ]
    calib_header = "\t".join([
        "timestamp", "cli_version", "phase", "run_id", "run_attempt", "host_name",
        "cpu_model", "cores", "reps", "loop", "total_med_ms", "total_min_ms",
        "total_max_ms", "cv_pct", "type_med_ms", "cand_med_ms",
    ])
    def calib_row(ts: str, phase: str, rid: str) -> str:
        return "\t".join([ts, "0.9.995", phase, rid, "1", "host-w", cpu_w, "4",
                          "3", "100", "20.000", "20.000", "20.000", "1.0",
                          "20.000", "0.100"])
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        hist = tmp_path / "perf-history.tsv"
        hist.write_text(HEADER + "\n" + "\n".join(attr_rows) + "\n", encoding="utf-8")
        cal = tmp_path / "calib"
        cal.mkdir()
        for rid, pre_ts, post_ts in (
                ("G1", "2026-12-10T07:59:00+08:00", "2026-12-10T08:01:00+08:00"),
                ("C1", "2026-12-10T08:09:00+08:00", "2026-12-10T08:11:00+08:00")):
            (cal / f"perf-calib-{rid}-a1.tsv").write_text(
                calib_header + "\n" + calib_row(pre_ts, "pre", rid) + "\n"
                + calib_row(post_ts, "post", rid) + "\n", encoding="utf-8")
        proc_attr = subprocess.run(
            [sys.executable, str(SCRIPT), "--history", str(hist), "--factor", "1.15",
             "--cap", "4.0", "--host-min", "1", "--calib-dir", str(cal),
             "--env", "ci", "--run-axes", "cap:4.1", "--run-axes-attrib"],
            capture_output=True, text=True)
    text_attr = proc_attr.stdout + proc_attr.stderr
    check("--run-axes-attrib 有标定对时把 cap 墙翻绿 run 归到 cap-wall",
          proc_attr.returncode == 0
          and "RUN AXIS ATTRIB | env ci | cap 4.1 | 翻绿 1 次 run 归因：cap-wall 1 | "
              "真回归 0/1 有标定 · 自伤 1/1 | 无标定 0 | 明细：C1:1(cap-wall)" in text_attr,
          text_attr)

    # v0.9.491：--host-factor-scan 只读预演「按宿主开小灶」——只调目标 CPU 的倍率。
    code_hf, text_hf = run_history(host_axes_rows,
                                   ["--env", "ci", "--host-factor-scan", "9V45:1.2,1.25"])
    check("--host-factor-scan 退出码 0 且基准行逐宿主报 红/硬红",
          code_hf == 0 and "HOST FACTOR SCAN | env ci | 样本 15 | 基准 factor 1.150 green@4 | "
          "红 6 行 | 基准硬红 1 行 | 9V45 4/0 · 8370C 1/0 · 9V74 1/1" in text_hf, text_hf)
    check("倍率 1.2 不够放开 9V45（2.5 > 2.4）",
          "HOST FACTOR SCAN | env ci | 9V45 factor 1.200 | 红 6 行（+0）| 硬红剩 1/1 | "
          "9V45 4/0（+0）| 新放开 0 行（0 次 run）" in text_hf, text_hf)
    check("倍率 1.25 放开 9V45 4 行且不动 8370C/9V74",
          "HOST FACTOR SCAN | env ci | 9V45 factor 1.250 | 红 2 行（-4）| 硬红剩 1/1 | "
          "9V45 0/0（-4）| 新放开 4 行（4 次 run）| host-slow 0 | suspected-regression 0 | "
          "cap-wall 0 | baseline-deadlock 0 | path-jitter 0 | boundary-noise 0 | 无标定 4 | "
          "放开真回归 0/4 run" in text_hf, text_hf)
    code_hf1, text_hf1 = run_history(host_axes_rows,
                                     ["--env", "ci", "--host-factor-scan", "9V45"])
    check("--host-factor-scan 缺倍率被拒",
          code_hf1 == 2 and "HOST:f1,f2" in text_hf1, f"exit {code_hf1}")
    code_hf2, text_hf2 = run_history(host_axes_rows,
                                     ["--env", "ci", "--host-factor-scan", "9V45:0"])
    check("--host-factor-scan 倍率必须 >0",
          code_hf2 == 2 and "必须 > 0" in text_hf2, f"exit {code_hf2}")
    code_hf3, text_hf3 = run_history(host_axes_rows,
                                     ["--env", "ci", "--host-factor-scan", "9V99:1.2"])
    check("--host-factor-scan 认不出的宿主报可选清单",
          code_hf3 == 0 and "宿主 9V99 不在样本里" in text_hf3
          and "9V45、9V74、8370C" in text_hf3, text_hf3)
    code_hf4, text_hf4 = run_history(host_axes_rows,
                                     ["--env", "ci", "--host-factor-scan", "9V45:1.2",
                                      "--host-axes", "cap:4.1"])
    check("--host-factor-scan 与 --host-axes 互斥",
          code_hf4 == 2 and "不能与" in text_hf4, f"exit {code_hf4}")

    # v0.9.492：--host-refresh-scan 只读预演「按宿主开小灶」——只让目标 CPU 的连红刷新生效，
    # 其余宿主保持 green（避免全局 k2 把 9V74 真回归放掉）。
    code_hr, text_hr = run_history(host_axes_rows,
                                   ["--env", "ci", "--host-refresh-scan", "9V45:1,2"])
    check("--host-refresh-scan 退出码 0 且基准行逐宿主报 红/硬红",
          code_hr == 0 and "HOST REFRESH SCAN | env ci | 样本 15 | 基准 green@4 | "
          "红 6 行 | 基准硬红 1 行 | 9V45 4/0 · 8370C 1/0 · 9V74 1/1" in text_hr, text_hr)
    check("9V45 k 1 放开 1 行且 8370C/9V74 不动",
          "HOST REFRESH SCAN | env ci | 9V45 k 1 | 红 5 行（-1）| 硬红剩 1/1 | "
          "9V45 3/0（-1）| 新放开 1 行（1 次 run）| host-slow 0 | suspected-regression 0 | "
          "cap-wall 0 | baseline-deadlock 0 | path-jitter 0 | boundary-noise 0 | 无标定 1 | "
          "放开真回归 0/1 run" in text_hr, text_hr)
    check("9V45 k 2 与 k 1 同数（4 连红第 4 条被拉起）",
          "HOST REFRESH SCAN | env ci | 9V45 k 2 | 红 5 行（-1）| 硬红剩 1/1 | "
          "9V45 3/0（-1）| 新放开 1 行（1 次 run）|" in text_hr, text_hr)
    code_hr1, text_hr1 = run_history(host_axes_rows,
                                      ["--env", "ci", "--host-refresh-scan", "9V74:1"])
    check("9V74 单条红行不触发 refresh（红 6 +0）",
          code_hr1 == 0 and "HOST REFRESH SCAN | env ci | 9V74 k 1 | 红 6 行（+0）| "
          "硬红剩 1/1 | 9V74 1/1（+0）| 新放开 0 行（0 次 run）|" in text_hr1, text_hr1)
    code_hr2, text_hr2 = run_history(host_axes_rows,
                                      ["--env", "ci", "--host-refresh-scan", "9V45"])
    check("--host-refresh-scan 缺 k 被拒",
          code_hr2 == 2 and "HOST:k1,k2" in text_hr2, f"exit {code_hr2}")
    code_hr3, text_hr3 = run_history(host_axes_rows,
                                      ["--env", "ci", "--host-refresh-scan", "9V45:0"])
    check("--host-refresh-scan k 必须 >=1",
          code_hr3 == 2 and "必须 >= 1" in text_hr3, f"exit {code_hr3}")
    code_hr4, text_hr4 = run_history(host_axes_rows,
                                      ["--env", "ci", "--host-refresh-scan", "9V99:1"])
    check("--host-refresh-scan 认不出的宿主报可选清单",
          code_hr4 == 0 and "宿主 9V99 不在样本里" in text_hr4
          and "9V45、9V74、8370C" in text_hr4, text_hr4)
    code_hr5, text_hr5 = run_history(host_axes_rows,
                                      ["--env", "ci", "--host-refresh-scan", "9V45:1",
                                       "--host-factor-scan", "9V45:1.2"])
    check("--host-refresh-scan 与 --host-factor-scan 互斥",
          code_hr5 == 2 and "不能与" in text_hr5, f"exit {code_hr5}")

    code_mc, text_mc = run_history(margin_rows, ["--env", "ci",
                                                "--cap-scan", "4.0,4.1", "--with-margin"])
    # cap 4.1 放开 4.02（余量 0.5%），4.50 的 12.5% 硬红一个都不动 → 硬红剩 1/1。
    check("cap 扫描补充量：放开脆红、硬红剩 1/1",
          "MARGIN | env ci | cap 4.1 | 放开 1 行" in text_mc
          and "余量中位 0.5%" in text_mc and "其中硬红(基准阈值) 0" in text_mc and "硬红剩 1/1" in text_mc, text_mc)
    check("基准余量行注明硬红刻度", "硬红(本视角阈值 >10%) 1" in text_mc, text_mc)

    code_mx, text_mx = run_history(ci_rows, ["--modes", "--all-groups"])
    check("--modes 与 --all-groups 互斥", code_mx == 2 and "不能与" in text_mx,
          f"exit {code_mx}")

    # v0.9.497：--policy-scan 对比 0b 选样口径——含 fail 行回放，但基线只用 green。
    # host-a 四条都过关（med 3.0、p75 3.1）；host-b 首跑 3.5：
    # host-first/group-med 的 thr 3.45 判红，hybrid/group-p75 的 thr 3.565 放过。
    policy_rows = [
        history_row("2026-12-10T10:00:00+08:00", 2.800, "host-a", env="ci", judge="ratio"),
        history_row("2026-12-10T10:01:00+08:00", 3.000, "host-a", env="ci", judge="ratio"),
        history_row("2026-12-10T10:02:00+08:00", 3.000, "host-a", env="ci", judge="ratio"),
        history_row("2026-12-10T10:03:00+08:00", 3.400, "host-a", env="ci", judge="ratio"),
        history_row("2026-12-10T10:04:00+08:00", 3.500, "host-b", env="ci",
                    judge="ratio", thr=3.45, gate="fail"),
    ]
    code_ps, text_ps = run_history(policy_rows, ["--env", "ci", "--policy-scan"])
    check("--policy-scan 退出码 0 且打印样本含 fail 计数",
          code_ps == 0 and "POLICY SCAN | env ci | 样本 5（judge=ratio 家族，含 fail 1）" in text_ps,
          text_ps)
    check("--policy-scan host-first 判 1 条红",
          "POLICY SCAN | host-first | 红 1 | 硬红(基准视角) 0/0 | "
          "翻绿 0 行（0 次 run）| 新红 0 行" in text_ps, text_ps)
    check("--policy-scan hybrid 首跑借 p75 翻绿 1 行",
          "POLICY SCAN | hybrid | 红 0 | 硬红(基准视角) 0/0 | "
          "翻绿 1 行（1 次 run）| 新红 0 行" in text_ps, text_ps)
    check("--policy-scan group-med 与 host-first 同数",
          "POLICY SCAN | group-med | 红 1 | 硬红(基准视角) 0/0 |" in text_ps, text_ps)
    check("--policy-scan group-p75 翻绿 1 行且不产新红",
          "POLICY SCAN | group-p75 | 红 0 | 硬红(基准视角) 0/0 | "
          "翻绿 1 行（1 次 run）| 新红 0 行" in text_ps, text_ps)

    # fail 行必须被挡在基线外：host-a 3.0（green）+ 4.0（fail）之后，3.6 只能拿
    # 3.0 当基线（thr 3.45 → 红）；若 fail 4.0 混进基线，med 3.5*1.15 顶 cap 4.0 → 绿。
    policy_fail_rows = [
        history_row("2026-12-10T10:10:00+08:00", 3.000, "host-a", env="ci", judge="ratio"),
        history_row("2026-12-10T10:11:00+08:00", 4.000, "host-a", env="ci",
                    judge="ratio", thr=3.45, gate="fail"),
        history_row("2026-12-10T10:12:00+08:00", 3.600, "host-a", env="ci", judge="ratio"),
    ]
    code_pf, text_pf = run_history(policy_fail_rows, ["--env", "ci", "--policy-scan"])
    check("--policy-scan 基线只用 green（fail 行不抬高基线）",
          code_pf == 0 and "POLICY SCAN | host-first | 红 2 |" in text_pf, text_pf)
    code_px, text_px = run_history(policy_rows,
                                   ["--env", "ci", "--policy-scan", "--host-axes", "cap:4.1"])
    check("--policy-scan 与其它扫描互斥",
          code_px == 2 and "不能与" in text_px, f"exit {code_px}")

    passed = sum(1 for _, ok, _ in checks if ok)
    for name, ok, detail in checks:
        print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else f'  <- {detail}'}")
    print(f"GATE_BACKTEST_TEST {'OK' if passed == len(checks) else 'FAIL'} "
          f"({passed}/{len(checks)})")
    return 0 if passed == len(checks) else 1


if __name__ == "__main__":
    sys.exit(main())
