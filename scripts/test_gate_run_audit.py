#!/usr/bin/env python3
"""gate-run-audit.py 的自测：按 run 聚合、gap 切分、hidden-median、env/data/since 过滤。"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-run-audit.py")
EXPECTED_CHECKS = 40
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata"
)


def row(p95: float, *, version: str, ts: str, thr: float = 3.0, gate: str = "ok",
        env: str = "ci", data: str = "host", host: str = "host-a",
        cpu: str = "Test CPU", host_fp: str = "",
        run_id: str | None = None, run_attempt: str | None = None) -> str:
    margin = (thr - p95) / thr * 100.0
    cols = [
        ts, version, "decode-gate", "2.000", f"{p95:.3f}", "0.000", "0.000",
        env, f"{thr:.3f}", f"{margin:.2f}", cpu, "4", host, host_fp, "0.5", gate, "ratio", data,
    ]
    if run_id is not None:
        cols.append(run_id)
        if run_attempt is not None:
            cols.append(run_attempt)
    return "\t".join(cols)


def run(tmp: Path, rows: list[str], *extra: str,
        header: str = HEADER) -> subprocess.CompletedProcess:
    history = tmp / "perf-history.tsv"
    history.write_text(header + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--history", str(history), *extra],
        text=True, capture_output=True,
    )


def main() -> int:
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    with tempfile.TemporaryDirectory() as name:
        tmp = Path(name)
        rows = [
            # run A：4 条全红，spread 23.1%
            row(2.819, version="0.9.393", ts="2026-12-11T19:18:16+00:00", thr=2.295, gate="fail"),
            row(2.952, version="0.9.393", ts="2026-12-11T19:19:02+00:00", thr=2.295, gate="fail"),
            row(2.734, version="0.9.393", ts="2026-12-11T19:19:45+00:00", thr=2.295, gate="fail"),
            row(2.311, version="0.9.393", ts="2026-12-11T19:20:26+00:00", thr=2.295, gate="fail"),
            # run B：同版本、早 11 分钟，gap 600 应切开
            row(3.229, version="0.9.393", ts="2026-12-11T19:05:10+00:00", thr=3.619),
            row(3.283, version="0.9.393", ts="2026-12-11T19:06:01+00:00", thr=3.624),
            row(3.304, version="0.9.393", ts="2026-12-11T19:06:54+00:00", thr=3.622),
            row(3.229, version="0.9.393", ts="2026-12-11T19:07:46+00:00", thr=3.624),
            # run E：中位 2.45 低于 thr 2.5，但 2.60 越线 → hidden-median
            row(2.40, version="0.9.392", ts="2026-12-09T10:00:00+00:00", thr=2.5),
            row(2.60, version="0.9.392", ts="2026-12-09T10:01:00+00:00", thr=2.5),
            row(2.45, version="0.9.392", ts="2026-12-09T10:02:00+00:00", thr=2.5),
            # run D：更早，供 --since 过滤
            row(3.00, version="0.9.379", ts="2026-12-10T10:00:00+00:00", thr=3.5),
            # chroot 行：默认 data host 不参与
            row(3.40, version="0.9.380", ts="2026-12-11T10:00:00+00:00", thr=3.6, data="chroot"),
        ]

        proc = run(tmp, rows)
        expect(proc.returncode == 0, "audit 正常退出")
        expect("attempts 4 | samples 12 | attempt-red 2 | runs 4 | run-red 2 | "
               "superseded 0 | mixed 1 | hidden-median 1" in proc.stdout,
               "run 聚合：4 attempt / 12 样本 / 2 红 attempt / 2 红 run / 1 mixed / 1 hidden")
        expect("[OK]" not in proc.stdout, "默认只列红 run，不打印绿 run")
        expect("n 4 over 4 fail 4" in proc.stdout and "spread 23.1%" in proc.stdout,
               "94d7662 形态聚成单 run：4/4 红、spread 23.1%")
        expect("[MIXED]" in proc.stdout and "hidden-median yes" in proc.stdout,
               "部分越线 run 标 mixed，并识别 hidden-median")

        proc_all = run(tmp, rows, "--all")
        expect("[OK]" in proc_all.stdout and "2026-12-11T19:05:10" in proc_all.stdout,
               "--all 列出绿 run")

        proc_gap = run(tmp, rows, "--gap", "700")
        expect("attempts 3 | samples 12 | attempt-red 2 | runs 3" in proc_gap.stdout
               and "n 8 over 4 fail 4" in proc_gap.stdout,
               "--gap 700 把相隔 630s 的两次 run 合并为 n 8 / over 4")

        proc_chroot = run(tmp, rows, "--data", "chroot", "--all")
        expect("attempts 1 | samples 1 | attempt-red 0 | runs 1 | run-red 0" in proc_chroot.stdout,
               "--data chroot 只选 chroot 行")
        proc_since = run(tmp, rows, "--since", "2026-12-11")
        expect("attempts 2 | samples 8 | attempt-red 1 | runs 2 | run-red 1" in proc_since.stdout,
               "--since 按行内日期过滤")

        payload = json.loads(run(tmp, rows, "--json").stdout)
        expect(payload["attempts"] == 4 and payload["runs"] == 4
               and payload["attempt_red"] == 2 and payload["red"] == 2
               and payload["hidden_median"] == 1 and len(payload["groups"]) == 2,
               "json 汇总区分 attempts/runs 并与文本口径一致")

        # v0.9.535：--status --json 的 stdout 必须只有那一行 JSON（人读行不进 stdout）。
        proc_sjson = run(tmp, rows, "--status", "--json")
        s_lines = [ln for ln in proc_sjson.stdout.splitlines() if ln.strip()]
        expect(proc_sjson.returncode == 0 and len(s_lines) == 1 and s_lines[0].startswith("{")
               and "RUN AUDIT STATUS |" not in proc_sjson.stdout,
               "--status --json 的 stdout 只有一行 JSON（消费方不必再 grep 兜着）")

        empty = tmp / "empty.tsv"
        empty.write_text(HEADER + "\n", encoding="utf-8")
        proc_empty = subprocess.run(
            [sys.executable, str(SCRIPT), "--history", str(empty)],
            text=True, capture_output=True,
        )
        # v0.9.534：只有表头的空表不再算坏文件（下方 0.9.534 一组有专门断言）；
        # 0 字节文件仍必须报错——被截断的表不能冒充「还没样本」。
        expect(proc_empty.returncode == 0 and "attempts 0" in proc_empty.stdout,
               "只有表头的空 history 给 0 值状态，不报错")
        blank = tmp / "blank.tsv"
        blank.write_text("", encoding="utf-8")
        proc_blank = subprocess.run(
            [sys.executable, str(SCRIPT), "--history", str(blank)],
            text=True, capture_output=True,
        )
        expect(proc_blank.returncode == 2 and "history 为空文件" in proc_blank.stderr,
               "0 字节 history 仍退出 2（截断文件不能当空表）")

        # v0.9.403：有 run_id 时按 id 精确聚 run，gap 不再切分；不同 id 即使相邻也分开。
        run_id_rows = [
            row(2.0, version="0.9.403", ts="2026-12-12T20:00:00+00:00", run_id="100", run_attempt="1"),
            row(2.1, version="0.9.403", ts="2026-12-12T20:20:00+00:00", run_id="100", run_attempt="1"),
            row(2.2, version="0.9.403", ts="2026-12-12T20:21:00+00:00", run_id="101", run_attempt="1"),
            row(2.3, version="0.9.403", ts="2026-12-12T20:22:00+00:00", run_id="101", run_attempt="1"),
        ]
        proc_rid = run(tmp, run_id_rows, "--all", header=HEADER + "\trun_id\trun_attempt")
        expect(proc_rid.returncode == 0
               and "attempts 2 | samples 4 | attempt-red 0 | runs 2 | run-red 0" in proc_rid.stdout
               and "run 100 a1" in proc_rid.stdout and "n 2 " in proc_rid.stdout,
               "run_id 精确聚 run：跨 20 分钟同 id 不拆，相邻不同 id 必拆")
        proc_rid_gap = run(tmp, run_id_rows, "--all", "--gap", "9999",
                            header=HEADER + "\trun_id\trun_attempt")
        expect("attempts 2 | samples 4 | attempt-red 0 | runs 2" in proc_rid_gap.stdout,
               "run_id 不受 --gap 影响：大 gap 也不会把不同 run 并成一坨")

        # v0.9.411：gh run rerun 复用 run_id，attempt 1/2 必须拆开保留证据；
        # v0.9.418：最终结论按最高 attempt 算，a1 红 + a2 绿 = run 最终绿（superseded）。
        attempt_rows = [
            row(3.60, version="0.9.410", ts="2026-12-13T00:10:00+00:00", thr=3.202,
                gate="fail", run_id="200", run_attempt="1"),
            row(3.61, version="0.9.410", ts="2026-12-13T00:11:00+00:00", thr=3.202,
                gate="fail", run_id="200", run_attempt="1"),
            row(3.10, version="0.9.410", ts="2026-12-13T00:40:00+00:00", thr=3.202,
                gate="ok", run_id="200", run_attempt="2"),
            row(3.11, version="0.9.410", ts="2026-12-13T00:41:00+00:00", thr=3.202,
                gate="ok", run_id="200", run_attempt="2"),
            row(3.50, version="0.9.410", ts="2026-12-13T01:05:00+00:00", thr=3.202,
                gate="fail", run_id="201", run_attempt="1"),
            row(3.51, version="0.9.410", ts="2026-12-13T01:06:00+00:00", thr=3.202,
                gate="fail", run_id="201", run_attempt="1"),
            row(3.55, version="0.9.410", ts="2026-12-13T01:35:00+00:00", thr=3.202,
                gate="fail", run_id="201", run_attempt="2"),
            row(3.56, version="0.9.410", ts="2026-12-13T01:36:00+00:00", thr=3.202,
                gate="fail", run_id="201", run_attempt="2"),
        ]
        proc_attempt = run(tmp, attempt_rows, "--all", header=HEADER + "\trun_id\trun_attempt")
        expect(proc_attempt.returncode == 0
               and "attempts 4 | samples 8 | attempt-red 3 | runs 2 | run-red 1 | superseded 1"
               in proc_attempt.stdout
               and "run 200 a1" in proc_attempt.stdout and "run 200 a2" in proc_attempt.stdout,
               "attempt 保留逐次证据：a1 红+a2 绿算 run 绿，a2 仍红才算 run 红")
        line200 = next((line for line in proc_attempt.stdout.splitlines() if "run 200 a1" in line), "")
        line201 = next((line for line in proc_attempt.stdout.splitlines() if "run 201 a1" in line), "")
        expect("superseded by a2 (run final ok)" in line200,
               "被 a2 覆盖的 a1 红 attempt 标注 superseded，不冒充最终红 run")
        expect("superseded" not in line201,
               "最终仍红的 run，其早期红 attempt 不标 superseded")

        payload_attempt = json.loads(run(tmp, attempt_rows, "--json",
                                         header=HEADER + "\trun_id\trun_attempt").stdout)
        expect(payload_attempt["attempts"] == 4 and payload_attempt["runs"] == 2
               and payload_attempt["attempt_red"] == 3 and payload_attempt["red"] == 1
               and payload_attempt["superseded"] == 1 and len(payload_attempt["groups"]) == 3,
               "json 区分红 attempt 与最终红 run，并给出 superseded 计数")

        proc_status = run(tmp, attempt_rows, "--status",
                          header=HEADER + "\trun_id\trun_attempt")
        expect("attempts 4 | attempt-red 3 | runs 2 | run-red 1 | superseded 1" in proc_status.stdout
               and "last 201 a2 red ver 0.9.410 age " in proc_status.stdout
               and "| last-red 201 a2 red ver 0.9.410 age " in proc_status.stdout,
               "--status 单行汇总：最终 run 红、attempt 红分开，last/last-red 带版本与年龄")
        proc_status_ok = run(tmp, run_id_rows, "--status",
                             header=HEADER + "\trun_id\trun_attempt")
        expect("attempts 2 | attempt-red 0 | runs 2 | run-red 0 | superseded 0" in proc_status_ok.stdout
               and "last 101 a1 ok ver 0.9.403 age " in proc_status_ok.stdout
               and "| last-red - ver - age -" in proc_status_ok.stdout,
               "--status 全绿时 last 取最新 run 带 ver/age，last-red 全为 -")

        # v0.9.532：--status 也要有 JSON 形态（此前与 --json 互斥），字段与人读行一一对应。
        proc_status_json = run(tmp, attempt_rows, "--status", "--json",
                               header=HEADER + "\trun_id\trun_attempt")
        payload_status = json.loads(proc_status_json.stdout.strip().splitlines()[-1])
        expect(payload_status["attempts"] == 4 and payload_status["attempt_red"] == 3
               and payload_status["runs"] == 2 and payload_status["run_red"] == 1
               and payload_status["superseded"] == 1,
               "--status --json 给 attempts/attempt-red/runs/run-red/superseded")
        expect(payload_status["last"]["run_id"] == "201" and payload_status["last"]["attempt"] == "2"
               and payload_status["last"]["verdict"] == "red"
               and isinstance(payload_status["last"]["age_h"], float),
               "--status --json 的 last 带 run_id/attempt/verdict/age_h（数值不是字符串）")

        proc_status_json_ok = run(tmp, run_id_rows, "--status", "--json",
                                  header=HEADER + "\trun_id\trun_attempt")
        payload_ok = json.loads(proc_status_json_ok.stdout.strip().splitlines()[-1])
        expect(payload_ok["last_red"] is None and payload_ok["run_red"] == 0,
               "--status --json 全绿时 last_red 为 null（人读行仍写 -）")

        # 人读行不许因为加了 JSON 形态而变化
        expect("RUN AUDIT STATUS | env ci" in proc_status.stdout
               and proc_status.stdout.strip().count("\n") == 0,
               "--status 人读行仍是单行、格式不变")

        # v0.9.467：连红统计。host-s 时间线上是 R G R R R —— 最长连红 3、当前连红 3、重复红 2；
        # 注意「绿」必须 p95 < thr（2.50 < 3.0）：verdict 是按 over 算的，不是按 gate 列算的，
        # 第一版把绿跑写成 3.10 > thr 3.0，整条时间线变成 5 连红，断言直接红在这。
        # host-t 全绿，不该出现在连红表里也要能被 n 表忽略。
        streak_rows = []
        plan = [("301", "2026-12-13T01:00:00+00:00", 3.40, "fail"),
                ("302", "2026-12-13T03:00:00+00:00", 2.50, "ok"),
                ("303", "2026-12-13T05:00:00+00:00", 3.60, "fail"),
                ("304", "2026-12-13T07:00:00+00:00", 3.70, "fail"),
                ("305", "2026-12-13T09:00:00+00:00", 3.80, "fail")]
        for run_id, ts, p95, gate in plan:
            base = datetime.fromisoformat(ts)
            for offset in (0, 1):
                streak_rows.append(row(p95, version="0.9.466", host="host-s", thr=3.0, gate=gate,
                                       ts=(base + timedelta(minutes=offset)).isoformat(),
                                       run_id=run_id, run_attempt="1"))
        streak_rows.append(row(2.00, version="0.9.466", host="host-t", thr=3.0,
                               ts="2026-12-13T02:00:00+00:00", run_id="401", run_attempt="1"))
        proc_streak = run(tmp, streak_rows, "--host-streaks", "--all",
                          header=HEADER + "\trun_id\trun_attempt")
        line_s = next((ln for ln in proc_streak.stdout.splitlines()
                       if ln.startswith("HOST STREAK | host host-s")), "")
        expect("runs 5 | red 4 | 最长连红 3 | 当前连红 3 | 重复红 2" in line_s,
               "按宿主算最长/当前连红与重复红（R G R R R → 3/3/2）")
        expect("RED REPEAT | 红 4 次中 2 次是连红尾巴" in proc_streak.stdout,
               "汇总行点明重复红（连红尾巴不是新回归）")
        saved_line = next((ln for ln in proc_streak.stdout.splitlines()
                           if ln.startswith("RED STREAK SAVED")), "")
        expect("n 2 -> 少红 1 次（1 台受影响）" in saved_line
               and "n 3 -> 少红 0 次" in saved_line,
               "N 表：连红 3 条在 N=2 时少红 1 次、N=3 时少红 0 次")
        payload_streak = json.loads(run(tmp, streak_rows, "--host-streaks", "--json",
                                        header=HEADER + "\trun_id\trun_attempt").stdout)
        host_s = next(h for h in payload_streak["host_streaks"] if h["host"] == "host-s")
        expect(host_s["longest"] == 3 and host_s["current"] == 3 and host_s["repeat"] == 2
               and payload_streak["refresh_saved"][0]["n"] == 2,
               "json 的 host_streaks / refresh_saved 可用")
        proc_conflict = run(tmp, streak_rows, "--status", "--host-streaks",
                            header=HEADER + "\trun_id\trun_attempt")
        expect(proc_conflict.returncode == 2 and "不能同时使用" in proc_conflict.stderr,
               "--status 与 --host-streaks 互斥（单行快照不许被多行污染）")
        proc_bad_n = run(tmp, streak_rows, "--host-streaks", "--streak-n", "1",
                         header=HEADER + "\trun_id\trun_attempt")
        expect(proc_bad_n.returncode == 2 and "--streak-n 必须 >= 2" in proc_bad_n.stderr,
               "N=1 被拒（一红就刷新等于把抖动写进基线）")

        # v0.9.469：本机连红一行（gate-status.sh 消费）。host-s 当前 3 连红。
        hdr_streak = HEADER + "\trun_id\trun_attempt"
        proc_line = run(tmp, streak_rows, "--streak-line", "--cpu", "Test CPU", "--host", "host-s",
                        header=hdr_streak)
        line_out = proc_line.stdout.strip()
        expect(proc_line.returncode == 0 and line_out.startswith("RUN AUDIT STREAK | host host-s")
               and "runs 5 | red 4 | 当前连红 3 | 最长 3 | 重复红 2" in line_out
               and "red-age " in line_out and "\n" not in line_out,
               "连红一行：本机 3 连红只打一行，含 runs/red/当前/最长/重复红/red-age")
        proc_green = run(tmp, streak_rows, "--streak-line", "--host", "host-t", header=hdr_streak)
        expect(proc_green.returncode == 0 and proc_green.stdout.strip() == "",
               "当前连红 0（末次绿）不打行——单次红/无连红是常态，不占开工快照")
        proc_cpu = run(tmp, streak_rows, "--streak-line", "--cpu", "Other CPU", "--host", "host-s",
                       header=hdr_streak)
        expect(proc_cpu.returncode == 0 and proc_cpu.stdout.strip() == "",
               "CPU 不匹配不打行（同名宿主对应过 4 种 CPU，不能串台）")
        # 同名宿主、两个 CPU 各 2 个 run：没给 --cpu 时无法判断是哪台 → 宁可不打印。
        ambig = []
        # run_id 必须全局唯一：两台机器共用 501/502 会被聚成同一 run（第一次写就踩了）。
        for cpu_name, base_ts, ids in (("CPU-A", "2026-12-14T01:00:00+00:00", ("501", "502")),
                                      ("CPU-B", "2026-12-14T05:00:00+00:00", ("503", "504"))):
            for offset, run_id in ((0, ids[0]), (120, ids[1])):
                ts = (datetime.fromisoformat(base_ts) + timedelta(minutes=offset)).isoformat()
                ambig.append(row(3.5, version="0.9.469", host="host-w", cpu=cpu_name,
                                 thr=3.0, gate="fail", ts=ts, run_id=run_id, run_attempt="1"))
        proc_ambig = run(tmp, ambig, "--streak-line", "--host", "host-w", header=hdr_streak)
        expect(proc_ambig.returncode == 0 and proc_ambig.stdout.strip() == ""
               and "无唯一连红记录" in proc_ambig.stderr,
               "同名宿主混多 CPU 时拒打（不把别台连红算到本机）")
        proc_conflict_line = run(tmp, streak_rows, "--streak-line", "--status", "--host", "host-s",
                                 header=hdr_streak)
        expect(proc_conflict_line.returncode == 2 and "--streak-line 不能与" in proc_conflict_line.stderr,
               "--streak-line 与 --status/--host-streaks/--json 互斥")
        proc_no_host = run(tmp, streak_rows, "--streak-line", header=hdr_streak)
        expect(proc_no_host.returncode == 2 and "必须给 --host" in proc_no_host.stderr,
               "--streak-line 缺 --host 被拒")

        # v0.9.499：host 指纹与 CPU/核数列矛盾的行按坏样本剔除（与生产基线同口径），
        # 否则一条伪造/损坏的 fail 行就能污染 attempts/samples 与红 run 计数。
        bad_fp_rows = [
            row(2.0, version="0.9.499", ts="2026-12-16T10:00:00+00:00",
                run_id="900", run_attempt="1"),
            row(2.1, version="0.9.499", ts="2026-12-16T10:01:00+00:00",
                run_id="900", run_attempt="1"),
            row(4.0, version="0.9.499", ts="2026-12-16T12:00:00+00:00", thr=3.0, gate="fail",
                run_id="901", run_attempt="1", host_fp="Other CPU|4|1 kB"),
        ]
        proc_bad_fp = run(tmp, bad_fp_rows)
        expect(proc_bad_fp.returncode == 0
               and "attempts 1 | samples 2 | attempt-red 0 | runs 1 | run-red 0" in proc_bad_fp.stdout
               and "901" not in proc_bad_fp.stdout,
               "host 指纹矛盾行被剔除，不污染 run 计数/红统计")

        # v0.9.534：0 行 ≠ 文件坏了。空表（只有表头）以前直接 RUN AUDIT FAIL rc=2，
        # gate-status 只好退化成 `ci audit unavailable`，读的人会以为脚本挂了；
        # 现在照常给 attempts 0 / runs 0，只把「没有可用样本」这件事写在 stderr 备注里。
        empty_hist = tmp / "empty.tsv"
        empty_hist.write_text(HEADER + "\n", encoding="utf-8")
        proc_empty = subprocess.run([sys.executable, str(SCRIPT), "--history", str(empty_hist),
                                     "--env", "ci", "--status"],
                                    text=True, capture_output=True)
        expect(proc_empty.returncode == 0
               and "attempts 0 | attempt-red 0 | runs 0 | run-red 0 | superseded 0" in proc_empty.stdout
               and "last - ver - age -" in proc_empty.stdout
               and "可用样本 0 行" in proc_empty.stderr,
               "空表给 0 值状态 rc=0，并在 stderr 说明可用样本 0 行")
        proc_gone = subprocess.run([sys.executable, str(SCRIPT), "--history", str(tmp / "nope.tsv"),
                                    "--env", "ci", "--status"],
                                   text=True, capture_output=True)
        expect(proc_gone.returncode == 2 and "history 不存在" in proc_gone.stderr
               and "Traceback" not in proc_gone.stderr,
               "文件不存在仍 exit 2（空表与坏文件不混为一谈）")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"GATE RUN AUDIT TEST {checks}/{EXPECTED_CHECKS} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
