#!/usr/bin/env python3
"""gate-threshold.py 的比例/宿主维度/legacy relative 自测。"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

CST = timezone(timedelta(hours=8))


def hours_ago(hours: float) -> str:
    """相对当前时间的样本时间戳（v0.9.453）。

    这条用例原本写死 `2026-12-09T20:00` 并断言 age < 5 天：日期一过就必然失败，
    属于「到点自爆」的测试。改成相对时间后，断言永远成立且仍能区分新旧样本。
    """
    return (datetime.now(CST) - timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:00+08:00")

SCRIPT = Path(__file__).with_name("gate-threshold.py")


def _load_module():
    import importlib.util

    spec = importlib.util.spec_from_file_location("gate_threshold_mod", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

# 用例总数写死并在结尾断言：加用例忘了改这里会直接失败，不会出现 "29/27" 这种没人看的告示。
EXPECTED_CHECKS = 58
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata"
)


def history_row(p95: float, host_name: str, *, key: str = "Test CPU", fp_key: str | None = None, env: str = "local", gate: str | None = None, judge: str | None = None, data: str | None = None, ts: str = "2026-12-07T20:00:00+08:00", p50: float = 2.5, thr: float = 4.0) -> str:
    fingerprint_key = fp_key if fp_key is not None else key
    # margin 必须与 thr 自洽，否则 sample_usable 会把这条当坏样本（usable 计数会少）。
    margin = (thr - p95) / thr * 100.0
    cols = [
        ts, "0.9.999", "decode-gate",
        f"{p50:.3f}", f"{p95:.3f}", "0.000", "0.000", env, f"{thr:.3f}", f"{margin:.2f}",
        key, "2", host_name, f"{fingerprint_key}|2|4129432 kB", "0.47",
    ]
    # gate=None 写出 15 列旧行（无 gate 列），否则追加第 16 列。
    if gate is not None:
        cols.append(gate)
    # 17 列 judge / 18 列 data（v0.9.390 的 seed 用例要能造「哪套数据的样本」）。
    if data is not None and judge is None:
        judge = "unknown"
    if judge is not None:
        cols.append(judge)
    if data is not None:
        cols.append(data)
    return "\t".join(cols)


def run_stdout(tmp: Path, rows: list[str], *, host: str = "host-a", cpu: str = "Test CPU",
               extra: list[str] | None = None, mode: str = "ratio") -> str:
    """原样返回 stdout（不按 tab 切）：给 `--bands-line` 这类「只打一行可读文本」的开关用。

    默认走 ratio：`--mode relative` 是 legacy 路径，`baseline_level` 恒为 none，
    档位行（只在 level=host 时打印）会直接消失——这里踩过一次，别改回去。
    """
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + ("\n" if rows else ""), encoding="utf-8")
    proc = subprocess.run(
        [sys.executable, str(SCRIPT), "--env", "local", "--history", str(history),
         "--cpu", cpu, "--cores", "2", "--host", host,
         "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0", "--factor", "1.25",
         "--min-samples", "3", "--mode", mode, *(extra or [])],
        text=True, capture_output=True,
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout


def run_case(
    tmp: Path,
    rows: list[str],
    *,
    host: str = "host-a",
    cpu: str = "Test CPU",
    env: str = "local",
    abs_ms: str = "3.3",
    guard_ms: str | None = None,
    extra: list[str] | None = None,
    mode: str = "relative",
) -> list[str]:
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + ("\n" if rows else ""), encoding="utf-8")
    proc = subprocess.run(
        [
            sys.executable, str(SCRIPT),
            "--env", env, "--history", str(history),
            "--cpu", cpu, "--cores", "2", "--host", host,
            "--abs", abs_ms, "--abs-ci", "4.0", "--cap", "4.0",
            "--factor", "1.25", "--min-samples", "3",
            # v0.9.501：默认配置已把 host/group_min_samples 收紧到 3（CI 侧还切了 abs）。
            # 本文件绝大多数用例验的是 ratio 判定/种子/新鲜度逻辑，需要 n=1 也能当基线，
            # 所以统一显式钉住 1；想验默认收紧的用例自己传 --host-min-samples 3。
            *([] if any(a.endswith("--host-min-samples") for a in (extra or [])) else ["--host-min-samples", "1"]),
            *([] if any(a.endswith("--group-min-samples") for a in (extra or [])) else ["--group-min-samples", "1"]),
            "--mode", mode,
            *(["--guard", guard_ms] if guard_ms is not None else []),
            *(extra or []),
        ],
        text=True, capture_output=True,
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.rstrip("\n").split("\t")


def run_sweep(tmp: Path, rows: list[str], *, host: str = "host-a", candidates: str | None = None,
              base: str = "3.000") -> subprocess.CompletedProcess:
    """跑 --budget-sweep：候选预算的结论在 stderr，stdout 仍然是那一条 tab 行。"""
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + ("\n" if rows else ""), encoding="utf-8")
    cmd = [
        sys.executable, str(SCRIPT), "--env", "local", "--history", str(history),
        "--cpu", "Test CPU", "--cores", "2", "--host", host,
        "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
        "--factor", "1.25", "--min-samples", "3", "--mode", "ratio",
        "--batch-p50", base, "--budget-sweep",
    ]
    if candidates:
        cmd += ["--budget-candidates", candidates]
    return subprocess.run(cmd, text=True, capture_output=True)


def sweep_lines(proc: subprocess.CompletedProcess) -> dict[str, list[str]]:
    """把 `GATE BUDGET SWEEP | <cand> | …` 拆成 {候选: 字段列表}，表头（带 env/n）跳过。"""
    out = {}
    for line in proc.stderr.splitlines():
        if not line.startswith("GATE BUDGET SWEEP | ") or " | over " not in line:
            continue
        parts = [part.strip() for part in line.split("|")]
        out[parts[1]] = parts[2:]
    return out


def main() -> int:
    checks = 0
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)

        # 同宿主满 3 条：relative 3.9ms。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)])
        assert fields[1] == "relative", fields
        assert fields[12] == "same", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        # 只有另一台宿主满 3 条：禁止跨宿主，回退 abs 3.3ms。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-b") for i in range(3)])
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # 当前宿主只有 2 条，另一台有 3 条：仍不得借另一台。
        rows = [history_row(3.0, "host-a") for _ in range(2)]
        rows += [history_row(3.0 + i / 10, "host-b") for i in range(3)]
        fields = run_case(tmp, rows)
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # v0.9.463：墙龄 = 「窗口最慢那条」距现在多少小时。直接单测函数，不走 history：
        # 合成 history 的宿主指纹里内存段是写死的，造不出 spread 分组，测不到这一段。
        # 让它指向 newest（1h）而不是 max（30h）就失去意义——wall 由 max 定义。
        mod = _load_module()
        age_now = datetime(2026, 12, 12, 12, 0, tzinfo=CST)
        age_pairs = [
            (age_now - timedelta(hours=30), 3.000),
            (age_now - timedelta(hours=20), 2.600),
            (age_now - timedelta(hours=1), 2.500),
        ]
        assert mod.max_age_field(age_pairs, now=age_now) == ["30.0"], mod.max_age_field(age_pairs, now=age_now)
        checks += 1

        # 无样本给 `-`（不是 0.0：0.0 会被读成「刚测过」，正好反了）。
        assert mod.max_age_field([], now=age_now) == ["-"], mod.max_age_field([], now=age_now)
        checks += 1

        # 宿主指纹 CPU 不匹配的行必须被过滤，剩余 3 条仍可算 relative。
        rows = [history_row(2.0, "host-b") for _ in range(3)]
        bad = history_row(3.0, "host-b").split("\t")
        bad[13] = "Other CPU|2|4129432 kB"
        rows.append("\t".join(bad))
        fields = run_case(tmp, rows, host="host-b")
        assert fields[12] == "same", fields
        assert float(fields[0]) == 2.5, fields
        checks += 1

        # v0.9.370：gate=fail 行即使 p95 很低也不得进基线（否则会拉低中位、
        # 把门槛放到看不见回归）。3 条 ok(3.0/3.1/3.2) + 3 条 fail(0.5) → med 仍 3.1。
        ok_rows = [history_row(3.0 + i / 10, "host-a", gate="ok") for i in range(3)]
        control = run_case(tmp, ok_rows)
        polluted = run_case(tmp, ok_rows + [history_row(0.5, "host-a", gate="fail") for _ in range(3)])
        assert polluted[0] == control[0], (polluted, control)
        assert polluted[12] == "same", polluted
        assert polluted[15:18] == control[15:18], (polluted, control)
        checks += 1

        # gate=unknown（旧行/旧快测行）仍按可用样本处理，不能被误杀。
        unknown = run_case(tmp, [history_row(3.0 + i / 10, "host-a", gate="unknown") for i in range(3)])
        assert unknown[0] == control[0], (unknown, control)
        assert unknown[12] == "same", unknown
        checks += 1

        # 同宿主 raw 4.25：默认软护栏 3.9，不允许顶到 4.0 cap。
        fields = run_case(tmp, [history_row(3.3 + i / 10, "host-a") for i in range(3)])
        assert fields[1] == "relative", fields
        assert fields[12] == "same", fields
        assert float(fields[0]) == 3.9, fields
        checks += 1

        # 自定义软护栏 3.7：同一组 raw 4.25 被压到 3.7。
        fields = run_case(
            tmp, [history_row(3.3 + i / 10, "host-a") for i in range(3)],
            guard_ms="3.7",
        )
        assert float(fields[0]) == 3.7, fields
        checks += 1

        # ratio：同宿主中位 3.1，thr=3.1*1.15=3.565，local_n=3，match=same。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)])
        # run_case 目前固定 relative；单独跑 ratio 入口。
        history = tmp / "perf-history.tsv"
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--ratio-factor", "1.15", "--mode", "ratio",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert fields[1] == "ratio", fields
        assert fields[12] == "same", fields
        assert int(fields[7]) == 3, fields
        assert fields[16] == "host", fields
        assert abs(float(fields[0]) - 3.565) < 0.0005, fields
        checks += 1

        # ratio + p75（v0.9.396）：3.0/3.1/3.4 的 p75=3.25（inclusive），thr=3.25×1.15=3.738。
        run_case(tmp, [history_row(v, "host-a") for v in (3.0, 3.1, 3.4)])
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(tmp / "perf-history.tsv"),
                "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--ratio-factor", "1.15", "--mode", "ratio", "--baseline-stat", "p75",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert fields[1] == "ratio", fields
        assert abs(float(fields[15]) - 3.250) < 0.0005, fields
        assert abs(float(fields[0]) - 3.737) < 0.0005, fields
        checks += 1

        # ratio：无同宿主，同 CPU+核数分组 2.0/2.1/2.2，baseline=2.1，level=cpu-group。
        fields = run_case(tmp, [history_row(2.0 + i / 10, "host-b") for i in range(3)])
        history = tmp / "perf-history.tsv"
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--ratio-factor", "1.15", "--mode", "ratio",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert fields[1] == "ratio", fields
        assert fields[12] == "none", fields
        assert int(fields[7]) == 0, fields
        assert fields[16] == "cpu-group", fields
        assert abs(float(fields[0]) - 2.415) < 0.0005, fields
        checks += 1

        # ratio：host_min_samples=3 时，单条宿主样本不足以当 baseline，回落 cpu-group。
        rows = [history_row(2.0, "host-a")]
        rows += [history_row(3.0 + i / 10, "host-b") for i in range(3)]
        history = tmp / "perf-history.tsv"
        history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--ratio-factor", "1.15", "--mode", "ratio", "--host-min-samples", "3",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert fields[16] == "cpu-group", fields
        checks += 1

        # ratio：CPU 也不同 → 默认不借全局中位，回落 abs；显式 --ratio-global 才恢复。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-b", key="Other CPU") for i in range(3)])
        history = tmp / "perf-history.tsv"
        base_args = [
            sys.executable, str(SCRIPT),
            "--env", "local", "--history", str(history),
            "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
            "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
            "--ratio-factor", "1.15", "--mode", "ratio",
        ]
        proc = subprocess.run(base_args, text=True, capture_output=True)
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert fields[1] == "abs", fields
        assert float(fields[0]) == 3.3, fields
        assert fields[16] == "global-skip", fields
        checks += 1

        proc = subprocess.run(base_args + ["--ratio-global"], text=True, capture_output=True)
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert fields[1] == "ratio", fields
        assert fields[16] == "global", fields
        assert float(fields[0]) == 3.565, fields
        checks += 1

        # ratio：4.0ms 硬 cap 封顶，不被 1.15 放大突破。
        fields = run_case(tmp, [history_row(3.9, "host-a") for _ in range(3)])
        history = tmp / "perf-history.tsv"
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--ratio-factor", "1.15", "--mode", "ratio",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 0, proc.stderr
        fields = proc.stdout.rstrip("\n").split("\t")
        assert float(fields[0]) == 4.0, fields
        checks += 1

        # 旧 history 的负 margin 坏行必须被阈值窗口过滤；否则 7 条坏行会把
        # 中位数抬到 3.9，剩下的 3 条好样本应只算出 2.7。
        good = [history_row(2.0 + i / 10, "host-a") for i in range(3)]
        bad = history_row(3.9, "host-a").split("\t")
        bad[8] = "3.600"
        bad[9] = "-8.33"
        fields = run_case(tmp, good + ["\t".join(bad) for _ in range(7)])
        assert fields[1] == "relative", fields
        assert float(fields[0]) == 2.7, fields
        checks += 1

        # 空 history：abs + none。
        fields = run_case(tmp, [])
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # 同 CPU、不同宿主：abs + none，不再 latest。
        fields = run_case(
            tmp,
            [history_row(3.0 + i / 10, "host-b") for i in range(3)],
            host="host-a", cpu="Other CPU",
        )
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 3.3, fields
        checks += 1

        # CI 新宿主：abs-ci 4.0 + none，不借其他 CI 宿主。
        fields = run_case(
            tmp,
            [history_row(2.8 + i / 10, "host-b", env="ci") for i in range(3)],
            host="host-a", cpu="Other CPU", env="ci", abs_ms="4.0",
        )
        assert fields[1] == "abs", fields
        assert fields[12] == "none", fields
        assert float(fields[0]) == 4.0, fields
        checks += 1

        # --spread 默认关闭：不传时仍是 18 字段，老消费方按列号取值不受影响。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)])
        assert len(fields) == 18, fields
        checks += 1

        # --cap 必须同时决定「谁算可用样本」（v0.9.455）。thr=4.1 的样本在默认 cap 4.0 下
        # 不合法、在 --cap 4.2 下就是合法基线；改之前 --cap 只进判定式，样本仍按 4.0 筛，
        # 所以「把 cap 提到 4.2 会怎样」的实验从一开始就少了一批样本。
        cap_rows = [history_row(3.0, "host-a", ts=hours_ago(20 + i), thr=4.1) for i in range(3)]
        fields = run_case(tmp, cap_rows, host="host-a", extra=["--cap", "4.2"], mode="ratio")
        assert fields[0] == "3.450", fields      # 3 条 3.0 进基线 → 3.0×1.15
        fields = run_case(tmp, cap_rows, host="host-a", mode="ratio")
        assert fields[0] == "3.300", fields      # 默认 cap 4.0 全被剔 → 落 abs
        checks += 1

        # --spread 打开：追加 n/min/p25/med/p75/max 六字段 + 新鲜度 since/until/age 三字段，
        # 再加 v0.9.463 的墙龄 1 字段（末位），且不改判定。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)],
                          extra=["--spread"], mode="ratio")
        assert len(fields) == 28, fields
        assert float(fields[0]) == 3.565, fields
        assert fields[12] == "same" and fields[16] == "host", fields
        assert fields[18:24] == ["3", "3.000", "3.050", "3.100", "3.150", "3.200"], fields
        # 新鲜度：三条同一时间戳 → since == until，age 只能是 `N.Nd` 形态（随当前时间漂移，不写死）。
        assert fields[24] == fields[25] == "2026-12-07T20:00", fields
        assert fields[26].endswith("d") and float(fields[26][:-1]) > 0, fields
        checks += 1

        # 样本新旧混排：since 取最老、until 取最新，age 按最新一条算，不能被最老那条带跑。
        old_ts = hours_ago(56)   # 约 2.3 天前，充当最老样本
        mid_ts = hours_ago(30)   # 约 1.3 天前
        new_ts = hours_ago(6)    # 6 小时前，充当最新样本
        fields = run_case(
            tmp,
            [history_row(3.0, "host-a", ts=old_ts),
             history_row(3.1, "host-a", ts=mid_ts),
             history_row(3.2, "host-a", ts=new_ts)],
            extra=["--spread"], mode="ratio",
        )
        assert fields[24] == old_ts[:16] and fields[25] == new_ts[:16], fields
        # age 按最新一条算：6 小时 → 0.2~0.3 天，与真实时钟无关。
        assert 0 < float(fields[26][:-1]) < 5, fields
        checks += 1

        # 单条陈旧样本（CI 坏宿主的真实形态）：n=1、since == until、age 很大——这就是
        # 「拿三天前/一个月前的单条样本判今天的机器」在快照上的样子。
        # 显式 --host-min-samples 1 保留旧行为，本用例只验新鲜度口径。
        fields = run_case(tmp, [history_row(3.1, "host-a", ts="2026-01-02T09:00:00+08:00")],
                          extra=["--spread", "--host-min-samples", "1"], mode="ratio")
        assert fields[16] == "host" and fields[18] == "1", fields
        assert fields[24] == fields[25] == "2026-01-02T09:00", fields
        assert float(fields[26][:-1]) > 30, fields
        checks += 1

        # v0.9.501：默认配置 host_min_samples 由 1 收紧到 3 —— 单条样本不再当宿主基线，
        # 直接 group-skip（不再拿一条三天前的样本判今天的机器）。这条守住「默认更保守」。
        fields = run_case(tmp, [history_row(3.1, "host-a", ts="2026-01-02T09:00:00+08:00")],
                          extra=["--spread", "--host-min-samples", "3", "--group-min-samples", "3"],
                          mode="ratio")
        assert fields[16] == "group-skip" and fields[18] == "0", fields
        checks += 1

        # 回退到 cpu-group 时，分散度统计的也是该分组样本，不是全部历史。
        fields = run_case(
            tmp, [history_row(3.0 + i / 10, "host-b") for i in range(3)],
            host="host-a", extra=["--spread"], mode="ratio",
        )
        assert fields[16] == "cpu-group", fields
        assert fields[18] == "3", fields
        assert fields[19] == "3.000" and fields[23] == "3.200", fields
        assert fields[24] == fields[25] == "2026-12-07T20:00", fields
        checks += 1

        # --risk 隐含 --spread：28 字段（含新鲜度与墙龄）后再追加 over/over_pct/worst_margin/state，
        # 墙龄始终在最后一位。
        # 样本 3.0/3.1/3.2，宿主中位 3.1 × 1.15 = 3.565，三条全在阈值内 → ok。
        fields = run_case(tmp, [history_row(3.0 + i / 10, "host-a") for i in range(3)],
                          extra=["--risk"], mode="ratio")
        assert len(fields) == 32, fields
        assert float(fields[0]) == 3.565, fields
        assert fields[27:31] == ["0", "0.0", "+11.4", "ok"], fields
        assert float(fields[31]) > 0, fields
        checks += 1

        # 尾部越过阈值：3.9 > 3.565，1/3 条自己就过不了，worst-margin 转负 → high。
        fields = run_case(tmp, [history_row(v, "host-a") for v in (3.0, 3.1, 3.9)],
                          extra=["--risk"], mode="ratio")
        assert fields[27:31] == ["1", "33.3", "-8.6", "high"], fields
        checks += 1

        # 只有偶发一条越界时给 warn（<=5%）：40 条里 1 条，thr = 3.0×1.15 = 3.450。
        fields = run_case(tmp, [history_row(3.0, "host-a")] * 39 + [history_row(3.9, "host-a")],
                          extra=["--risk"], mode="ratio")
        assert fields[27:31] == ["1", "2.5", "-11.5", "warn"], fields
        checks += 1

        # 没有任何可用样本时不允许伪造数字：4 个字段全是中性值。
        fields = run_case(tmp, [], host="host-a", extra=["--risk"], mode="ratio")
        assert fields[16] == "none", fields
        # 没有样本时不许编造时间：新鲜度三段全是 `-`，age 不能是 0.0d（那会被读成「刚采过」）。
        assert fields[24:27] == ["-", "-", "-"], fields
        assert fields[27:31] == ["0", "0.0", "+0.0", "none"], fields
        checks += 1

        history = tmp / "perf-history.tsv"
        history.write_text(HEADER + "\n", encoding="utf-8")
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--abs", "5.1", "--abs-ci", "4.0", "--cap", "4.0",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 2, proc
        assert "abs 必须在" in proc.stderr, proc.stderr
        checks += 1

        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--env", "local", "--history", str(history),
                "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
                "--guard", "4.1",
            ],
            text=True, capture_output=True,
        )
        assert proc.returncode == 2, proc
        assert "guard 必须在" in proc.stderr, proc.stderr
        checks += 1

        # v0.9.376：cpu-group 层的样本数门槛（A 方案）。分组只有 2 条，门槛 3 →
        # 不许拿分组中位当基线，掉到 abs，并把 level 标成 group-skip 让快照一眼可见。
        two = [history_row(3.40, "host-b", key="Test CPU", env="local"),
               history_row(3.45, "host-b", key="Test CPU", env="local")]
        fields = run_case(tmp, two, host="host-a", extra=["--group-min-samples", "3"], mode="ratio")
        assert fields[0] == "3.300", fields
        assert fields[1] == "abs", fields
        assert fields[16] == "group-skip", fields
        assert fields[17] == "2", fields
        checks += 1

        # 同一份数据门槛放宽到 2 → 分组基线成立。
        fields = run_case(tmp, two, host="host-a", extra=["--group-min-samples", "2"], mode="ratio")
        assert fields[1] == "ratio", fields
        assert fields[16] == "cpu-group", fields
        checks += 1

        # v0.9.390：pin 参考数据后的首跑不许自锁。chroot 桶一条都没有时，旧逻辑落
        # abs 3.3；而 chroot 实测 p95 3.31~3.44 本就高于它 → 首跑红 → fail 行不进
        # 基线 → 桶永远是空的。这里要求借 host 基线、仍走 ratio，并把 level 标 seed-*。
        host_only = [history_row(3.10, "host-a", gate="ok", data="host"),
                     history_row(3.12, "host-a", gate="ok", data="host")]
        fields = run_case(tmp, host_only, host="host-a", mode="ratio",
                          extra=["--data", "chroot"])
        assert fields[1] == "ratio", fields
        assert fields[16] == "seed-host", fields
        assert fields[15] == "3.110", fields
        assert fields[0] == "3.577", fields     # 3.110 × 1.15
        assert fields[7] == "0", fields         # 本口径仍然 0 条
        checks += 1

        # data_seed=off 回到 0.9.389 行为：abs 3.3 / level none，留一条可回滚的对照。
        fields = run_case(tmp, host_only, host="host-a", mode="ratio",
                          extra=["--data", "chroot", "--data-seed", "off"])
        assert fields[0] == "3.300" and fields[1] == "abs", fields
        assert fields[16] == "none", fields
        checks += 1

        # 方向只允许 chroot←host。host 桶为空、只剩 chroot 行时必须落 abs：
        # 拿更快的参考数据当宿主基线等于偷偷收紧阈值。
        chroot_only = [history_row(3.20, "host-a", gate="ok", data="chroot")]
        fields = run_case(tmp, chroot_only, host="host-a", mode="ratio",
                          extra=["--data", "host"])
        assert fields[0] == "3.300" and fields[1] == "abs", fields
        checks += 1

        # 自己的桶一旦有行就用自己，不许再借 host（否则 seed 变成永久放宽）。
        mixed = [history_row(3.20, "host-a", gate="ok", data="host"),
                 history_row(3.30, "host-a", gate="ok", data="chroot")]
        fields = run_case(tmp, mixed, host="host-a", mode="ratio",
                          extra=["--data", "chroot"])
        assert fields[16] == "host", fields
        assert fields[15] == "3.300", fields
        checks += 1

        # seed 的分散度/自伤率必须来自被借的那批 host 样本。报 n 0 等于把
        # 「这批借来的基线有多散」藏掉，而首跑恰恰最需要这个数。
        fields = run_case(tmp, host_only, host="host-a", mode="ratio",
                          extra=["--data", "chroot", "--spread"])
        assert fields[18] == "2", fields
        assert fields[19] == "3.100", fields
        checks += 1

        # seed 状态下 batch 预算也得有数：decode 那边照样卡 batch p50/p95，快照若
        # 报 src none，首跑最紧的约束就没有任何预警。
        fields = run_case(tmp, host_only, host="host-a", mode="ratio",
                          extra=["--data", "chroot", "--budget"])
        assert fields[18] == "seed-host", fields
        assert fields[19] == "2", fields
        checks += 1

        # 默认口径（--data host）不许被 seed 影响：混合表里 host 基线只取 host 行，
        # 不能被更快的 chroot 行把中位拉低（3.25 就是混了的下场）。
        fields = run_case(tmp, mixed, host="host-a", mode="ratio", extra=["--spread"])
        assert fields[16] == "host", fields
        assert fields[15] == "3.200", fields
        assert fields[18] == "1", fields
        checks += 1

        # 门槛不足但显式开了 --ratio-global：按旧链回退全局，而不是 abs。
        fields = run_case(
            tmp, two, host="host-a",
            extra=["--group-min-samples", "3", "--ratio-global"], mode="ratio",
        )
        assert fields[1] == "ratio", fields
        assert fields[16] == "global", fields
        checks += 1

        # v0.9.377：batch 绝对预算（p50 3.0 / p95 5.0）的余量必须能看见。
        # 同宿主 2 条 p50 2.5 / p95 3.4 → 两条预算都宽松，state ok。
        budget_rows = [history_row(3.40, "host-a", p50=2.500),
                       history_row(3.40, "host-a", p50=2.500)]
        fields = run_case(tmp, budget_rows, host="host-a", extra=["--budget"], mode="ratio")
        assert fields[18] == "host", fields
        assert fields[19] == "2", fields
        assert fields[20:23] == ["3.000", "2.500", "+20.0"], fields
        assert fields[23:26] == ["5.000", "3.400", "+47.1"], fields
        assert fields[26] == "ok", fields
        checks += 1

        # 慢实例：p50 3.15 > 预算 3.0（本机真 red 的成因）→ 余量为负，state over（必红）。
        slow_rows = [history_row(3.40, "host-slow", p50=3.150),
                     history_row(3.40, "host-slow", p50=3.150)]
        fields = run_case(tmp, slow_rows, host="host-slow", extra=["--budget"], mode="ratio")
        assert fields[20:23] == ["3.000", "3.150", "-4.8"], fields
        assert fields[26] == "over", fields
        checks += 1

        # 完全没有样本：不许编数字，src/n 明确 none/0，预算原样回显。
        fields = run_case(tmp, [], host="host-none", extra=["--budget"], mode="ratio")
        assert fields[18] == "none" and fields[19] == "0", fields
        assert fields[20] == "3.000" and fields[23] == "5.000", fields
        assert fields[26] == "none", fields
        checks += 1

        # v0.9.378：候选预算扫描。3.0 会把 p50 3.10 判红、3.3 不会——这就是拍板要的
        # 「放宽一档少几条红」，不需要先改配置再跑一遍门禁。
        proc = run_sweep(tmp, [history_row(3.40, "host-a", p50=2.500),
                              history_row(3.40, "host-a", p50=3.100)],
                         candidates="3.0,3.4")
        swept = sweep_lines(proc)
        assert swept["3.0"][0] == "over 1/2 (50.0%)", swept
        assert swept["3.4"][0] == "over 0/2 (0.0%)", swept
        assert swept["3.0"][1] == "worst 3.100 @ host-a (-3.2%)", swept
        checks += 1

        # 口径：gate=fail 的行也要算红线。它们不进基线，但「这条预算会不会判红」
        # 问的就是全部历史行；只数 usable 会把已经红过的行剔掉，结论恒偏小。
        proc = run_sweep(tmp, [history_row(3.90, "host-slow", p50=3.900, gate="fail")],
                         candidates="3.0")
        swept = sweep_lines(proc)
        assert swept["3.0"][0] == "over 1/1 (100.0%)", swept
        assert "usable 0" in proc.stderr, proc.stderr
        checks += 1

        # `thr*系数` 联动：以 base 为地板。thr 3.3 的行 3.3*0.85=2.805 低于地板，
        # 限值回到 3.000 → p50 3.05 判红、2.95 不判；快机器不会因此比现值更紧。
        proc = run_sweep(tmp, [history_row(2.80, "host-fast", p50=3.050, thr=3.300)],
                         candidates="thr*0.85")
        swept = sweep_lines(proc)
        assert swept["thr*0.85"][0] == "over 1/1 (100.0%)", swept
        proc = run_sweep(tmp, [history_row(2.80, "host-fast", p50=2.950, thr=3.300)],
                         candidates="thr*0.85")
        assert sweep_lines(proc)["thr*0.85"][0] == "over 0/1 (0.0%)", proc.stderr
        checks += 1

        # 候选写错要在判定前就失败，不能先吐半条 stdout。
        proc = run_sweep(tmp, [history_row(3.40, "host-a")], candidates="thr*0")
        assert proc.returncode == 2, proc
        assert "系数必须 >0" in proc.stderr, proc.stderr
        assert proc.stdout == "", proc.stdout
        checks += 1

        # v0.9.498：ratio 模式收到非默认 --window/--min-samples 时打 stderr NOTE，
        # 判定与 stdout 的 tab 字段逐字节不变；默认值（gate-status 传配置默认）不打扰。
        history = tmp / "perf-history.tsv"
        history.write_text(HEADER + "\n" + "\n".join(
            history_row(3.0 + i / 10, "host-a") for i in range(3)) + "\n", encoding="utf-8")
        ratio_base = [
            sys.executable, str(SCRIPT),
            "--env", "local", "--history", str(history),
            "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
            "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
            "--ratio-factor", "1.15", "--mode", "ratio",
        ]
        proc_default = subprocess.run(ratio_base, text=True, capture_output=True)
        assert proc_default.returncode == 0, proc_default.stderr
        assert "GATE THRESHOLD NOTE" not in proc_default.stderr, proc_default.stderr
        proc_ignored = subprocess.run(
            ratio_base + ["--window", "1", "--min-samples", "99"],
            text=True, capture_output=True,
        )
        assert proc_ignored.returncode == 0, proc_ignored.stderr
        assert proc_ignored.stdout == proc_default.stdout, (proc_default.stdout, proc_ignored.stdout)
        assert "GATE THRESHOLD NOTE" in proc_ignored.stderr, proc_ignored.stderr
        assert "忽略 window=1 min-samples=99" in proc_ignored.stderr, proc_ignored.stderr
        checks += 1

        # abs 模式同样惰性：非默认值给 NOTE、stdout 不变。
        abs_base = [
            sys.executable, str(SCRIPT),
            "--env", "local", "--history", str(history),
            "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
            "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0", "--mode", "abs",
        ]
        proc_abs = subprocess.run(abs_base, text=True, capture_output=True)
        assert proc_abs.returncode == 0, proc_abs.stderr
        proc_abs_note = subprocess.run(
            abs_base + ["--min-samples", "99"], text=True, capture_output=True,
        )
        assert proc_abs_note.returncode == 0, proc_abs_note.stderr
        assert proc_abs_note.stdout == proc_abs.stdout, (proc_abs.stdout, proc_abs_note.stdout)
        assert "mode=abs" in proc_abs_note.stderr and "GATE THRESHOLD NOTE" in proc_abs_note.stderr, proc_abs_note.stderr
        checks += 1

        # legacy relative 模式它们是真生效的参数：不打 NOTE，且 window 1 < min-samples 99 → abs。
        rel_base = [
            sys.executable, str(SCRIPT),
            "--env", "local", "--history", str(history),
            "--cpu", "Test CPU", "--cores", "2", "--host", "host-a",
            "--abs", "3.3", "--abs-ci", "4.0", "--cap", "4.0",
            "--factor", "1.25", "--mode", "relative",
        ]
        proc_rel = subprocess.run(
            rel_base + ["--window", "1", "--min-samples", "99"],
            text=True, capture_output=True,
        )
        assert proc_rel.returncode == 0, proc_rel.stderr
        assert "GATE THRESHOLD NOTE" not in proc_rel.stderr, proc_rel.stderr
        assert proc_rel.stdout.rstrip("\n").split("\t")[1] == "abs", proc_rel.stdout
        checks += 1

        # 非法窗口/最小样本数必须在跑判定前 exit 2（避免 window=0/-1 这类输入静默乱切）。
        proc_bad_w = subprocess.run(ratio_base + ["--window", "0"], text=True, capture_output=True)
        assert proc_bad_w.returncode == 2 and "window 必须 >=1" in proc_bad_w.stderr, proc_bad_w
        proc_bad_m = subprocess.run(ratio_base + ["--min-samples", "0"], text=True, capture_output=True)
        assert proc_bad_m.returncode == 2 and "min-samples 必须 >=1" in proc_bad_m.stderr, proc_bad_m
        checks += 1

    # v0.9.468：开工快照的档位行。口径必须与 baseline 同源（baseline_pairs），
    # 且只在 level=host 时打印——回退到 cpu-group/global 时那批样本混着别的实例，
    # 打成「本机有 N 档」是假话。
    with tempfile.TemporaryDirectory() as band_name:
        band_tmp = Path(band_name)
        band_hist = [history_row(v, "host-a") for v in (3.0, 3.0, 3.0, 3.4, 3.4, 3.4)]
        band_out = run_stdout(band_tmp, band_hist, extra=["--bands-line"])
        band_line = band_out.rstrip("\n")
        # 只许一行、且不许出现 tab：tab 是 THRESH_LINE 的字段分隔符，混进来就说明
        # 档位行被塞进了字段流，下游按位置读会全部错位。
        assert "\n" not in band_line and "\t" not in band_line, band_out
        assert band_line.startswith("GATE BANDS | level host | n 6 | 档位 2（0.3ms 间隔）|"), band_line
        assert "档位 3.0×3" in band_line and "档位 3.4×3" in band_line, band_line
        checks += 1

        single_out = run_stdout(band_tmp, [history_row(3.0, "host-a") for _ in range(4)],
                                extra=["--bands-line"])
        assert single_out == "", repr(single_out)
        checks += 1

        fallback_out = run_stdout(band_tmp, band_hist, host="host-other",
                                  extra=["--bands-line"])
        assert fallback_out == "", repr(fallback_out)
        checks += 1

    assert checks == EXPECTED_CHECKS, f"用例数 {checks} != EXPECTED_CHECKS {EXPECTED_CHECKS}"
    print(f"GATE_THRESHOLD_TEST OK ({checks}/{EXPECTED_CHECKS})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
