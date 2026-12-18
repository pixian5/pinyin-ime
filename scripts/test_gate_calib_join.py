#!/usr/bin/env python3
"""v0.9.404：gate-calib-join.py 的离线自测。

用合成 history + calib TSV 覆盖：
  - 按 run_id 精确配对（即使时间在窗口外）；
  - 无 run_id 时按 host+cpu+时间窗配对；
  - 同机相邻 run 的探针残差（same-speed）；
  - D 判定翻转（红→绿、绿→红）；
  - 无标定块、probe=pre 与 mean 的差异、--json 键。
"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "gate-calib-join.py"
HEADER = "\t".join([
    "timestamp", "version", "mode", "p50_ms", "p95_ms", "p99_ms", "mean_ms", "env",
    "thr_ms", "margin_pct", "cpu_model", "cpu_cores", "host_name", "host", "load1",
    "gate", "judge", "data", "run_id", "run_attempt",
])
CALIB_HEADER = "\t".join([
    "timestamp", "cli_version", "phase", "run_id", "run_attempt", "host_name",
    "cpu_model", "cores", "reps", "loop", "total_med_ms", "total_min_ms", "total_max_ms",
    "cv_pct", "type_med_ms", "cand_med_ms",
])

passed = 0
failed = 0


def check(name, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print(f"FAIL: {name} {detail}")


def hrow(ts, p95, gate="ok", run="-", cpu="EPYC 7763", cores="4",
         host="runnervmdxvd2", env="ci", data="host", thr="4.000", attempt="-",
         host_fp=None):
    # v0.9.499：夹具的 host 指纹必须与 CPU/核数一致（空只留给旧行），否则按坏样本被剔除。
    fingerprint = f"{cpu}|{cores}|1 kB" if host_fp is None else host_fp
    return "\t".join([
        ts, "0.9.403", "decode-gate", "2.900", f"{p95:.3f}", "0", "0", env, thr, "0.0",
        cpu, cores, host, fingerprint, "1.2", gate, "ratio", data, run, attempt,
    ])


def calib(rows):
    return "\n".join([CALIB_HEADER] + rows) + "\n"


def crow(ts, phase, run, ms, host="runnervmdxvd2", cpu="EPYC 7763", attempt="-"):
    return "\t".join([
        ts, "0.9.403", phase, run, attempt, host, cpu, "4", "3", "100",
        f"{ms:.3f}", f"{ms:.3f}", f"{ms:.3f}", "1.0", f"{ms:.3f}", "0.100",
    ])


def run_tool(history_rows, calib_rows, extra=None):
    tmp = Path(tempfile.mkdtemp())
    (tmp / "history.tsv").write_text(HEADER + "\n" + "\n".join(history_rows) + "\n", encoding="utf-8")
    (tmp / "calib").mkdir()
    groups = {}
    for row in calib_rows:
        run, attempt = row.split("\t")[3], row.split("\t")[4]
        groups.setdefault((run, attempt), []).append(row)
    for (run, attempt), rows in groups.items():
        suffix = "" if attempt == "-" else f"-a{attempt}"
        (tmp / "calib" / f"perf-calib-{run}{suffix}.tsv").write_text(calib(rows), encoding="utf-8")
    cmd = [sys.executable, str(SCRIPT), "--history", str(tmp / "history.tsv"),
           "--calib-dir", str(tmp / "calib")] + (extra or [])
    proc = subprocess.run(cmd, capture_output=True, text=True)
    return proc, tmp


def case_basic():
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.0, run="111"),
        hrow("2026-12-12T10:00:40+00:00", 3.2, run="111"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
    ]
    proc, tmp = run_tool(rows, calib_rows)
    check("basic rc", proc.returncode == 0, proc.stderr)
    check("basic matched 2", "matched 2" in proc.stdout, proc.stdout)
    check("basic coef", "coef 0.1550" in proc.stdout, proc.stdout)
    check("basic D pass", "D pass" in proc.stdout, proc.stdout)
    check("basic flip -", "| flip -" in proc.stdout, proc.stdout)
    check("basic no-probe 0", "no-probe 0" in proc.stdout, proc.stdout)
    check("basic spread scope global", "(global)" in proc.stdout, proc.stdout)


def case_runid_outside_window():
    rows = [hrow("2026-12-12T12:00:00+00:00", 3.0, run="111")]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("runid outside window matched", "matched 1" in proc.stdout, proc.stdout)


def case_time_window():
    rows = [hrow("2026-12-12T10:00:15+00:00", 3.0, run="-")]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "999", 20.0),
        crow("2026-12-12T10:00:30+00:00", "post", "999", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("time window matched", "matched 1" in proc.stdout, proc.stdout)


def case_time_window_miss():
    rows = [hrow("2026-12-12T10:10:00+00:00", 3.0, run="-")]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "999", 20.0),
        crow("2026-12-12T10:00:30+00:00", "post", "999", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows, ["--slack-sec", "60"])
    check("time window miss no-probe", "matched 0" in proc.stdout and "no-probe 1" in proc.stdout, proc.stdout)


def case_flip_green():
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 4.1, gate="fail", run="111", thr="4.000"),
        hrow("2026-12-12T10:02:20+00:00", 3.5, gate="ok", run="222", thr="4.000"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 26.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 26.0),
        crow("2026-12-12T10:02:00+00:00", "pre", "222", 21.0),
        crow("2026-12-12T10:03:00+00:00", "post", "222", 21.0),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("flip green", "flip green" in proc.stdout, proc.stdout)
    check("flip green summary", "flips green 1 red 0" in proc.stdout, proc.stdout)


def case_flip_red():
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.5, gate="ok", run="111", thr="4.000"),
        hrow("2026-12-12T10:02:20+00:00", 4.1, gate="ok", run="222", thr="4.000"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
        crow("2026-12-12T10:02:00+00:00", "pre", "222", 13.0),
        crow("2026-12-12T10:03:00+00:00", "post", "222", 13.0),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("flip red", "flip red" in proc.stdout, proc.stdout)
    check("flip red summary", "flips green 0 red 1" in proc.stdout, proc.stdout)


def case_no_calib():
    rows = [hrow("2026-12-12T10:00:20+00:00", 3.0, run="111")]
    proc, _ = run_tool(rows, [])
    check("no calib rc", proc.returncode == 0, proc.stderr)
    check("no calib blocks 0", "blocks 0" in proc.stdout, proc.stdout)


def case_probe_pre_vs_mean():
    rows = [hrow("2026-12-12T10:00:20+00:00", 3.0, run="111")]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 24.0),
    ]
    proc_mean, _ = run_tool(rows, calib_rows)
    proc_pre, _ = run_tool(rows, calib_rows, ["--probe", "pre"])
    check("probe mean 22", "probe 22.000" in proc_mean.stdout, proc_mean.stdout)
    check("probe pre 20", "probe 20.000" in proc_pre.stdout, proc_pre.stdout)


def case_pair_same_speed():
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.0, run="111"),
        hrow("2026-12-12T10:10:20+00:00", 3.48, run="222"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
        crow("2026-12-12T10:10:00+00:00", "pre", "222", 23.2),
        crow("2026-12-12T10:11:00+00:00", "post", "222", 23.2),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("pair line", "CALIB JOIN PAIR | host runnervmdxvd2" in proc.stdout, proc.stdout)
    check("pair same-speed", "same-speed yes" in proc.stdout, proc.stdout)


def case_json():
    rows = [hrow("2026-12-12T10:00:20+00:00", 3.0, run="111")]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows, ["--json"])
    check("json rc", proc.returncode == 0, proc.stderr)
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        check("json parse", False, str(exc))
        return
    check("json keys", set(data) == {"runs", "pairs", "summary"}, str(data.keys()))
    check("json summary coef", abs(data["summary"]["coef_med"] - 0.15) < 1e-9, data["summary"])
    check("json run n", data["runs"][0]["n"] == 1, data["runs"])


def case_d_thr_run():
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.0, gate="ok", run="111", thr="2.500"),
        hrow("2026-12-12T10:10:20+00:00", 3.0, gate="ok", run="222", thr="4.000"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
        crow("2026-12-12T10:10:00+00:00", "pre", "222", 20.0),
        crow("2026-12-12T10:11:00+00:00", "post", "222", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows, ["--d-thr", "run"])
    check("d-thr run label", "d-thr run" in proc.stdout, proc.stdout)
    check("d-thr run red flip", "flips green 0 red 1" in proc.stdout, proc.stdout)
    check("d-thr run per-run threshold", "D fail @ 2.500" in proc.stdout, proc.stdout)


def case_ref_scope_host():
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 4.0, gate="fail", run="111", host="hostA"),
        hrow("2026-12-12T10:10:20+00:00", 3.5, gate="ok", run="222", host="hostA"),
        hrow("2026-12-12T10:20:20+00:00", 2.0, gate="ok", run="333", host="hostB", cpu="EPYC 9V45"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 25.0, host="hostA"),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 25.0, host="hostA"),
        crow("2026-12-12T10:10:00+00:00", "pre", "222", 22.0, host="hostA"),
        crow("2026-12-12T10:11:00+00:00", "post", "222", 22.0, host="hostA"),
        crow("2026-12-12T10:20:00+00:00", "pre", "333", 13.0, host="hostB", cpu="EPYC 9V45"),
        crow("2026-12-12T10:21:00+00:00", "post", "333", 13.0, host="hostB", cpu="EPYC 9V45"),
    ]
    proc, _ = run_tool(rows, calib_rows, ["--ref-scope", "host", "--d-thr", "run"])
    check("ref host label", "ref-scope host" in proc.stdout, proc.stdout)
    check("ref host group median", "ref 23.500 host" in proc.stdout, proc.stdout)
    check("ref host slow-machine flip", "flips green 1 red 0" in proc.stdout, proc.stdout)
    check("ref host lone-run self median", "ref 13.000 host" in proc.stdout, proc.stdout)
    check("ref host spread stays in group", "(within-host)" in proc.stdout, proc.stdout)


def case_multi_attempt_legacy_no_mix():
    # v0.9.412：旧 15 列 calib 没有 attempt，即使 history 只有 a1 行也不能猜成 a1；
    # 同一 run 有 a1/a2 时继续跳过，不把一份探针折进两套 p95。
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.60, gate="fail", run="111", attempt="1"),
        hrow("2026-12-12T10:40:20+00:00", 3.50, gate="ok", run="111", attempt="2"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 21.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("legacy multi-attempt rc", proc.returncode == 0, proc.stderr)
    check("legacy multi-attempt no mixing",
          "matched 0" in proc.stdout and "no-probe 2" in proc.stdout, proc.stdout)


def case_multi_attempt_paired():
    # v0.9.412：calib 文件名/内容带 attempt 后，同一 run 的 a1/a2 各自独立配对。
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.60, gate="fail", run="111", attempt="1"),
        hrow("2026-12-12T10:40:20+00:00", 3.50, gate="ok", run="111", attempt="2"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 21.0, attempt="1"),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0, attempt="1"),
        crow("2026-12-12T10:40:00+00:00", "pre", "111", 20.0, attempt="2"),
        crow("2026-12-12T10:41:00+00:00", "post", "111", 20.0, attempt="2"),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("attempt paired rc", proc.returncode == 0, proc.stderr)
    check("attempt paired both", "matched 2" in proc.stdout and "blocks 2" in proc.stdout,
          proc.stdout)
    check("attempt labels", "run 111 a1" in proc.stdout and "run 111 a2" in proc.stdout,
          proc.stdout)
    check("attempt no-probe 0", "no-probe 0" in proc.stdout, proc.stdout)


def case_host_key_mismatch():
    # v0.9.499：host 指纹与 CPU/核数列矛盾的行是坏样本（filter_perf_history 判 invalid），
    # 与 gate-threshold 基线同口径剔除，不进 matched / blocks / D 矩阵。
    rows = [
        hrow("2026-12-12T10:00:20+00:00", 3.0, run="111"),
        hrow("2026-12-12T10:10:20+00:00", 3.5, gate="fail", run="222", thr="4.000",
             host_fp="Other CPU|4|1 kB"),
    ]
    calib_rows = [
        crow("2026-12-12T10:00:00+00:00", "pre", "111", 20.0),
        crow("2026-12-12T10:01:00+00:00", "post", "111", 20.0),
        crow("2026-12-12T10:10:00+00:00", "pre", "222", 20.0),
        crow("2026-12-12T10:11:00+00:00", "post", "222", 20.0),
    ]
    proc, _ = run_tool(rows, calib_rows)
    check("host_key mismatch rc", proc.returncode == 0, proc.stderr)
    check("host_key mismatch dropped before match",
          "blocks 1" in proc.stdout and "rows 1" in proc.stdout and "matched 1" in proc.stdout,
          proc.stdout)
    check("host_key mismatch run absent",
          "run 111 a-" in proc.stdout and "run 222" not in proc.stdout, proc.stdout)


def main():
    for case in (case_basic, case_runid_outside_window, case_time_window,
                 case_time_window_miss, case_flip_green, case_flip_red,
                 case_no_calib, case_probe_pre_vs_mean, case_pair_same_speed,
                 case_d_thr_run, case_ref_scope_host, case_json,
                 case_multi_attempt_legacy_no_mix, case_multi_attempt_paired,
                 case_host_key_mismatch):
        case()
    total = passed + failed
    print(f"GATE_CALIB_JOIN_TEST {passed}/{total}")
    if failed:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
