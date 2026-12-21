#!/usr/bin/env python3
"""abs-red-report.py 自测（v0.9.502）。

契约三条：
  1. 阈值只按 abs 口径：p95 > thr 才算红，等于阈值不算（与门禁 `>` 一致）；
  2. 红行按宿主聚合，worst 取该宿主最大 p95，over-thr 是「离阈值多远」；
  3. 坏行/非门禁 mode 不参与统计，且 summary 里如实报 bad / skip-mode（不许静默）。
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "abs-red-report.py"
HEADER = ("timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\t"
          "cpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id\trun_attempt")


def row(p95: float, cpu: str, run: str = "1", mode: str = "decode-gate", env: str = "ci",
        attempt: str = "1") -> str:
    return "\t".join(["2026-12-20T00:00:00+00:00", "0.9.999", mode, "2.0", f"{p95}", "0.0", "0.0",
                      env, "4.0", "0.0", cpu, "4", "host-x", "fp", "0.5", "ok", "ratio", "host",
                      run, attempt])


def run_case(tmp: Path, rows: list[str], extra: list[str] | None = None) -> str:
    hist = tmp / "h.tsv"
    hist.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
    proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist), *([] if extra is None else extra)],
                          text=True, capture_output=True, check=True)
    return proc.stdout


def main() -> int:
    checks = fails = 0
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        def expect(cond: bool, msg: str) -> None:
            nonlocal checks, fails
            checks += 1
            if not cond:
                fails += 1
                print(f"FAIL {msg}")
            else:
                print(f"PASS {msg}")

        # 1) 阈值边界：4.0 不算红、4.001 才算；local 行不进 ci 统计；mode 拼错行只计 skip-mode。
        out = run_case(tmp, [
            row(4.0, "CPU-A"), row(4.001, "CPU-A"), row(4.5, "CPU-B"),
            row(9.9, "CPU-A", mode="decode_ci"), row(9.9, "CPU-A", env="local"),
        ], ["--thr", "4.0"])
        expect("rows 3" in out, "只统计 env=ci 且 mode 合规的行（rows 3）")
        expect("red 2" in out, "4.0 不算红、4.001 与 4.5 算红（red 2）")
        expect("skip-mode 1" in out and "bad 0" in out, "拼错 mode 记为 skip-mode 而非 bad")

        # 2) 宿主聚合：CPU-A 1 条 worst 4.001，CPU-B 1 条 worst 4.500；over-thr 百分比按阈值算。
        expect("CPU-A" in out and "red 1" in out, "按宿主聚合")
        expect("worst 4.001" in out and "worst 4.500" in out, "worst 取该宿主最大 p95")
        expect("over-thr 0.0%" in out, "over-thr 计算 = (worst-thr)/thr")

        # 3) 全绿：没有 host/run 明细行，只留 summary。
        out = run_case(tmp, [row(3.0, "CPU-A")], ["--thr", "4.0"])
        expect("red 0" in out and "ABS RED | host |" not in out, "无红行时不打宿主明细")
        expect("ABS RED | run |" not in out, "无红行时不打 run 汇总")

        # 4) --top 限制宿主行数。
        out = run_case(tmp, [row(4.1, "CPU-A"), row(4.2, "CPU-B"), row(4.3, "CPU-C")], ["--thr", "4.0", "--top", "2"])
        expect(out.count("ABS RED | host |") == 2, "--top 2 只列两台宿主")

        # 6) v0.9.512：sidecar 归档——被归档的 run 默认不计红，summary 打 archived N；
        #    --keep-archived 审计时能还原全量。history 一行都没删。
        arc = tmp / "archive.tsv"
        arc.write_text("run_id\tattempt\treason\tdate\n9\t1\t历史红\t2026-12-22\n", encoding="utf-8")
        arows = [row(4.4, "CPU-A", run="9"), row(4.5, "CPU-B", run="10")]
        out = run_case(tmp, arows, ["--thr", "4.0", "--archive", str(arc)])
        expect("red 1" in out and "archived 1" in out, "归档的 run 默认不计红且打 archived 1")
        expect("CPU-A" not in out, "归档宿主不进明细")
        out_keep = run_case(tmp, arows, ["--thr", "4.0", "--archive", str(arc), "--keep-archived"])
        expect("red 2" in out_keep and "archived" not in out_keep, "--keep-archived 还原全量且不报 archived")
        out_none = run_case(tmp, arows, ["--thr", "4.0", "--archive", str(tmp / "missing.tsv")])
        expect("red 2" in out_none and "archived" not in out_none, "清单不存在时等价于未归档（零影响）")

        # 5) v0.9.507：--since 只留口径切换后的行，被截掉的条数必须如实打出来（不许静默）。
        from datetime import datetime, timedelta
        now = datetime.now().astimezone()
        fresh = (now - timedelta(hours=1)).isoformat()
        old = (now - timedelta(days=3)).isoformat()
        srows = [row(4.4, "CPU-OLD"), row(4.5, "CPU-NEW")]
        # row() 的 timestamp 固定，这里直接替换成可控时间戳。
        srows = ["\t".join([ts] + r.split("\t")[1:]) for ts, r in zip([old, fresh], srows)]
        out = run_case(tmp, srows, ["--thr", "4.0", "--since", (now - timedelta(hours=6)).isoformat()])
        expect("rows 1" in out and "red 1" in out, "--since 只统计时间点之后的行")
        expect("dropped rows 1 red 1" in out, "--since 被截掉的行数如实打出来")
        expect("CPU-OLD" not in out, "--since 不把旧红宿主混进明细")
        bad = subprocess.run([sys.executable, str(SCRIPT), "--history", str(tmp / "h.tsv"), "--since", "不是时间"],
                             text=True, capture_output=True)
        expect(bad.returncode == 2 and "不是合法 ISO" in bad.stderr, "--since 非法时间戳 exit 2")

        # 7) v0.9.513：--run 单 run 定位 + 同宿主历史分位（判噪声还是真回归，不用去平台手动重跑）。
        #    CPU-N 是一台长期偏慢的机器（10 条 4.40~4.49 全红），run 20 的 4.05 在它历史里排最低档 → noise；
        #    CPU-R 平常规矩（3.0~3.2），run 21 的 4.50 是该宿主最高值 → regression。
        nrows = [row(4.40 + i / 100.0, "CPU-N", run=f"30{i}") for i in range(10)]
        nrows += [row(4.05, "CPU-N", run="20", attempt="1"), row(3.5, "CPU-N", run="20", attempt="2")]
        rrows = [row(3.0, "CPU-R", run="31"), row(3.1, "CPU-R", run="32"), row(3.2, "CPU-R", run="33"),
                 row(4.5, "CPU-R", run="21", attempt="1")]
        hist_rows = nrows + rrows

        out = run_case(tmp, hist_rows, ["--thr", "4.0", "--run", "20"])
        expect(out.count("ABS RED | row |") == 2, "--run 20 一次列出该 run 全部 attempt（2 行）")
        expect("20:1" in out and "20:2" in out, "--run 不带 attempt 时各 attempt 都匹配")
        expect("| noise" in out, "pctl 9% 的红判 noise（该宿主常规水平）")

        out = run_case(tmp, hist_rows, ["--thr", "4.0", "--run", "21:1"])
        expect("host pctl 100" in out and "| regression" in out, "该宿主历史最高档判 regression")
        expect("ABS RED | verdict | 21:1 | regression" in out, "verdict 行给出最终结论")
        expect("| attempts 1" in out, "verdict 行列出该 run 跑过哪些 attempt")
        expect("CPU-N" not in out, "--run 只列目标 run，不混别的宿主")

        out = run_case(tmp, hist_rows, ["--thr", "4.0", "--run", "20:2"])
        expect("| green" in out, "不红的行为 green，仍给分位")
        expect("ABS RED | verdict | 20:2 | noise" in out, "全绿 run 的 verdict 不冒充 regression")

        # v0.9.524：--run 也要遵守 --since（回捡大量历史后按窗口看某条 run 是常用动作）。
        out_since = subprocess.run([sys.executable, str(SCRIPT), "--history", str(tmp / "h.tsv"),
                                    "--thr", "4.0", "--run", "20", "--since", "2099-01-01T00:00:00+00:00"],
                                   text=True, capture_output=True)
        expect(out_since.returncode == 3 and "--since" in out_since.stderr,
               "行都在窗口外时 exit 3 且明说被 --since 挡掉（不误导去回捡）")
        out_ok = subprocess.run([sys.executable, str(SCRIPT), "--history", str(tmp / "h.tsv"),
                                 "--thr", "4.0", "--run", "20", "--since", "2000-01-01T00:00:00+00:00"],
                                text=True, capture_output=True, check=True).stdout
        expect("ABS RED | verdict | 20 |" in out_ok, "窗口含该 run 时照常出结论")

        miss = subprocess.run([sys.executable, str(SCRIPT), "--history", str(tmp / "h.tsv"), "--run", "999"],
                              text=True, capture_output=True)
        expect(miss.returncode == 3 and "not found" in miss.stderr, "--run 找不到时 exit 3 并明说 not found")

        # 8) v0.9.514：--latest 压一行「最近一次红」给开工快照用：按时间取最新的红，绿行不算。
        newest = "2026-12-21T09:00:00+00:00"
        older = "2026-12-20T09:00:00+00:00"
        lrows = ["\t".join([older] + row(4.60, "CPU-L", run="40").split("\t")[1:]),
                 "\t".join([newest] + row(4.10, "CPU-L", run="41").split("\t")[1:]),
                 "\t".join(["2026-12-21T10:00:00+00:00"] + row(3.20, "CPU-L", run="42").split("\t")[1:])]
        hist_l = tmp / "latest.tsv"
        hist_l.write_text(HEADER + "\n" + "\n".join(lrows) + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_l), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True).stdout
        expect("ABS RED | latest | 41:1" in out, "--latest 取最新时间的红（不是最慢的那条）")
        expect("host pctl" in out and "verdict " in out, "--latest 带宿主分位与 verdict")
        expect(out.count("ABS RED | latest |") == 1 and out.rstrip().splitlines()[-1].startswith("ABS RED | latest |"),
               "--latest 只输出一行（且是末行）")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_l), "--thr", "4.0",
                              "--latest", "--since", "2099-01-01T00:00:00+00:00"],
                             text=True, capture_output=True, check=True).stdout
        expect("ABS RED | latest | none" in out,
               "--latest 与 --run 同口径遵守 --since（窗口内无红就 none）")
        allgreen = tmp / "green.tsv"
        allgreen.write_text(HEADER + "\n" + row(3.0, "CPU-A") + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(allgreen), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True).stdout
        expect("ABS RED | latest | none" in out, "无红时 --latest 明说 none（不编一行假结论）")

        # 8b) v0.9.520：被后续全绿 attempt 覆盖的红不算「最近一次红」。
        # 真实形态：5070:1 红 → rerun 后 5070:2 全绿，但 5070:1 的红行永远留在表里；
        # 若按时间取最新红就会一直报「5070 还红着」。这里造 5070:1 红 + 5070:2 绿 + 更早的 5069:1 红。
        sup_rows = [
            "\t".join(["2026-12-21T08:00:00+00:00"] + row(4.60, "CPU-L", run="5069", attempt="1").split("\t")[1:]),
            "\t".join(["2026-12-21T09:00:00+00:00"] + row(4.40, "CPU-L", run="5070", attempt="1").split("\t")[1:]),
            "\t".join(["2026-12-21T09:30:00+00:00"] + row(3.10, "CPU-L", run="5070", attempt="2").split("\t")[1:]),
        ]
        hist_sup = tmp / "latest-superseded.tsv"
        hist_sup.write_text(HEADER + "\n" + "\n".join(sup_rows) + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_sup), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True).stdout
        expect("ABS RED | latest | 5069:1" in out, "被 a2 转绿的红被跳过，改报仍站得住的红")
        expect("superseded 1 (5070:1→2 green)" in out, "跳过事件必须显式写出（不静默丢红）")
        expect("superseded_n 1" in out, "跳过条数有机器可读键 superseded_n")

        # 8c) 反过来：同一 run 的 a2 仍然红，就不能跳过——那是真站不住的红。
        still_rows = [
            "\t".join(["2026-12-21T09:00:00+00:00"] + row(4.40, "CPU-L", run="5071", attempt="1").split("\t")[1:]),
            "\t".join(["2026-12-21T09:40:00+00:00"] + row(4.20, "CPU-L", run="5071", attempt="2").split("\t")[1:]),
        ]
        hist_still = tmp / "latest-still-red.tsv"
        hist_still.write_text(HEADER + "\n" + "\n".join(still_rows) + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_still), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True).stdout
        expect("ABS RED | latest | 5071:2" in out and "superseded" not in out,
               "a2 仍红时不跳过（且不打 superseded）")

        # 8d) v0.9.526：旧行可能不足 20 列（run/attempt 是后加的），不许把报表打成 Traceback。
        short_tsv = tmp / "short.tsv"
        short_tsv.write_text(HEADER + "\n" + "\t".join([
            "2026-12-21T00:00:00+00:00", "0.9.526", "decode-ci", "2.000", "4.300", "0.000", "0.000",
            "ci", "4.000", "-7.50", "CPU-A", "4", "h", "", "0.5", "fail", "abs", "host"]) + "\n",
            encoding="utf-8")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(short_tsv), "--env", "ci", "--latest"],
                              text=True, capture_output=True)
        expect(proc.returncode == 0 and "ABS RED | latest | -:-" in proc.stdout,
               "缺 run/attempt 列的旧行不抛 IndexError（按 -:- 处理）")

        # 9) v0.9.515：--sync 只在 run 根本没进表时回捡，已在表里不碰网络。
        hist_s = tmp / "sync.tsv"
        hist_s.write_text(HEADER + "\n", encoding="utf-8")
        marker = tmp / "synced.txt"
        fake = tmp / "fake-sync.sh"
        fake.write_text("#!/bin/bash\nprintf '%s\\n' '--run '$2 >> " + str(marker) + "\n"
                        "printf '%s\\n' \"$FAKE_ROW\" >> \"$FAKE_HIST\"\n", encoding="utf-8")
        fake.chmod(0o755)
        fake_row = row(4.5, "CPU-S", run="77")
        env_s = dict(__import__("os").environ, PINYIN_IME_HISTORY_SYNC=str(fake),
                     FAKE_HIST=str(hist_s), FAKE_ROW=fake_row)
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_s), "--thr", "4.0",
                               "--run", "77", "--sync"], text=True, capture_output=True, env=env_s)
        expect(proc.returncode == 0 and "77:1" in proc.stdout, "--sync 回捡后同一命令给出结论")
        expect(marker.exists() and "--run 77" in marker.read_text(encoding="utf-8"), "--sync 用 run_id 调回捡脚本")
        marker.unlink()
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_s), "--thr", "4.0",
                               "--run", "77", "--sync"], text=True, capture_output=True, env=env_s)
        expect(proc.returncode == 0 and not marker.exists(), "run 已在表里时 --sync 不再回捡（零网络）")
        miss = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_s), "--thr", "4.0", "--run", "999"],
                              text=True, capture_output=True)
        expect("history-sync.sh --run 999" in miss.stderr, "not found 时直接给出回捡命令（不用查文档）")

        # 10) v0.9.516：--latest 必须标出红行的年龄与陈旧性——几天前的红不能被读成「刚刚又红了」。
        oldts = "2026-12-01T00:00:00+00:00"
        arows = ["\t".join([oldts] + row(4.30, "CPU-A", run="50").split("\t")[1:])]
        hist_a = tmp / "age.tsv"
        hist_a.write_text(HEADER + "\n" + "\n".join(arows) + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_a), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True).stdout
        expect("age " in out and "h |" in out, "--latest 带 age（小时）")
        expect("stale y" in out, "超过 24h 的红标 stale y")
        env_old = dict(__import__("os").environ, PINYIN_IME_RED_STALE_H="1000")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_a), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True, env=env_old).stdout
        expect("stale n" in out, "PINYIN_IME_RED_STALE_H 可调陈旧阈值")

        # 11) v0.9.517：宿主行补 med / p90（该宿主全部样本），abs 下判噪声要看到「这台平时多快」。
        vals_rows = [row(3.0, "CPU-M"), row(4.0, "CPU-M"), row(4.001, "CPU-M")]
        out = run_case(tmp, vals_rows, ["--thr", "4.0"])
        expect("med 4.000 p90 4.001 n 3" in out, "宿主行给 med/p90 与样本数（最近秩，不插值）")
        out = run_case(tmp, [row(4.5, "CPU-Z")], ["--thr", "4.0"])
        expect("med 4.500 p90 4.500 n 1" in out, "单样本宿主 med=p90=该值（不编分布）")

        # 12) v0.9.518：环境变量写坏不许抛栈；history 不存在要明确 exit 2（含 --sync 也救不回自定义路径）。
        env_bad = dict(__import__("os").environ, PINYIN_IME_RED_STALE_H="abc")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_a), "--thr", "4.0", "--latest"],
                              text=True, capture_output=True, env=env_bad)
        expect(proc.returncode == 0 and "不是数字，按 24h 处理" in proc.stderr, "坏 STALE_H 退回 24h 并提示，不抛栈")
        env_zero = dict(__import__("os").environ, PINYIN_IME_RED_STALE_H="0")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_a), "--thr", "4.0", "--latest"],
                              text=True, capture_output=True, env=env_zero)
        expect(proc.returncode == 0 and "必须为正" in proc.stderr, "STALE_H<=0 也退回 24h")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(tmp / "nope.tsv"), "--latest"],
                              text=True, capture_output=True)
        expect(proc.returncode == 2 and "history 不存在" in proc.stderr and "Traceback" not in proc.stderr,
               "history 不存在 exit 2 且不打栈")

        # 13) v0.9.527：窗口内每一条红都被同 run 更晚的全绿 attempt 覆盖 → 结论必须是 none
        #（0.9.520 的漏判：兜底 `key = ordered[0]` 让被覆盖的那条仍被当成「最近一次红」，
        #  --since 到当天只剩它时就会误报 noise 红）。skipped 仍要显式报出来。
        only_cov = [
            "\t".join(["2026-12-21T09:00:00+00:00"] + row(4.40, "CPU-L", run="5080", attempt="1").split("\t")[1:]),
            "\t".join(["2026-12-21T09:30:00+00:00"] + row(3.10, "CPU-L", run="5080", attempt="2").split("\t")[1:]),
        ]
        hist_cov = tmp / "latest-all-superseded.tsv"
        hist_cov.write_text(HEADER + "\n" + "\n".join(only_cov) + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_cov), "--thr", "4.0", "--latest"],
                             text=True, capture_output=True, check=True).stdout
        expect("ABS RED | latest | none | red 0" in out, "全部被覆盖时 --latest 判 none（不再自报被覆盖的红）")
        expect("superseded 1 (5080:1→2 green)" in out and "superseded_n 1" in out,
               "判 none 也要说清跳过了几条")

        # 14) v0.9.527：--latest --json 输出单行 JSON，字段与人类可读行一一对应；age 未知给 null。
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_sup), "--thr", "4.0",
                              "--latest", "--json"], text=True, capture_output=True, check=True).stdout
        payload = json.loads([ln for ln in out.splitlines() if ln.startswith("{")][-1])
        expect(payload["key"] == "5069:1" and payload["attempt"] == "1" and payload["verdict"] in
               ("noise", "boundary", "regression"), "--json 给 key/attempt/verdict")
        expect(payload["superseded_n"] == 1 and payload["superseded"][0]["green_attempt"] == "2",
               "--json 的 superseded 带被覆盖键与覆盖它的 attempt")

        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_cov), "--thr", "4.0",
                              "--latest", "--json"], text=True, capture_output=True, check=True).stdout
        payload = json.loads([ln for ln in out.splitlines() if ln.startswith("{")][-1])
        expect(payload["verdict"] == "none" and payload["red"] == 0 and payload["superseded_n"] == 1,
               "--json 全被覆盖时 verdict none 且 red 0（结构不缺席）")

        # 14b) v0.9.534：键集必须恒定。0.9.527 只承诺「superseded_n 恒在」，可两条无红出口
        # 实际只打 3~5 个键（空表那条连 superseded_n 都没有），消费方按 key 取值会 KeyError。
        # 三个出口（有红 / 全部被覆盖 / 空表）必须给出同一套键。
        LATEST_KEYS = {"verdict", "red", "rows", "run", "attempt", "key", "host", "ts", "p95",
                       "thr", "host_pctl", "host_n", "tag", "age_h", "stale",
                       "superseded_n", "superseded", "samples"}
        empty_hist = tmp / "latest-empty.tsv"
        empty_hist.write_text(HEADER + "\n", encoding="utf-8")
        for label, hist in (("有红", hist_sup), ("全被覆盖", hist_cov), ("空表", empty_hist)):
            out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist), "--thr", "4.0",
                                  "--latest", "--json"], text=True, capture_output=True, check=True).stdout
            payload = json.loads([ln for ln in out.splitlines() if ln.startswith("{")][-1])
            missing, extra = LATEST_KEYS - set(payload), set(payload) - LATEST_KEYS
            expect(not missing and not extra,
                   f"{label}分支键集恒定（缺 {sorted(missing)} 多 {sorted(extra)}）")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(empty_hist), "--thr", "4.0",
                              "--latest", "--json"], text=True, capture_output=True, check=True).stdout
        payload = json.loads([ln for ln in out.splitlines() if ln.startswith("{")][-1])
        expect(payload["verdict"] == "none" and payload["superseded_n"] == 0 and payload["run"] is None
               and payload["samples"] == 0,
               "空表给 none + superseded_n 0 + run null + samples 0（不冒充有样本）")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_sup), "--thr", "4.0",
                               "--latest", "--json"], text=True, capture_output=True, check=True)
        payload = json.loads([ln for ln in proc.stdout.splitlines() if ln.startswith("{")][-1])
        expect(payload["samples"] > 0, "有样本时 samples > 0（消费方可据 0 判空表）")

        # 14c) v0.9.535：--json 时 stdout 必须只有那一行 JSON，summary 走 stderr。
        # 此前 stdout 是「summary + JSON」两行，消费方只能靠 `grep -m1 '^{'` 兜着，属于隐患。
        for label, extra in (("--latest", ["--latest", "--json"]), ("--run", ["--run", "5069:1", "--json"])):
            proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_sup), "--thr", "4.0", *extra],
                                  text=True, capture_output=True, check=True)
            lines = [ln for ln in proc.stdout.splitlines() if ln.strip()]
            expect(len(lines) == 1 and lines[0].startswith("{") and "ABS RED | summary" not in proc.stdout,
                   f"{label} --json 的 stdout 只有一行 JSON（summary 不混进 stdout）")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_sup), "--thr", "4.0",
                               "--latest", "--json"], text=True, capture_output=True, check=True)
        expect("ABS RED | summary" in proc.stderr, "--json 的 summary 改走 stderr（人读信息不丢）")

        # 15) --json 目前只配 --latest；其它模式必须明确拒绝，不许静默忽略。
        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_sup), "--json"],
                              text=True, capture_output=True)
        expect(proc.returncode == 2 and "--json 目前只支持配 --latest 或 --run" in proc.stderr
               and "Traceback" not in proc.stderr, "--json 单用 exit 2 并提示，不抛栈")

        # 16) v0.9.529：--run --json 给整份证据结构（逐行 + 汇总），贴工单/PR 不必截图；
        # 找不到时给 error 键 + exit 3，「窗口外」与「没回捡」用 error 值区分，不靠中英文提示。
        hist_run = tmp / "run-json.tsv"
        hist_run.write_text(HEADER + "\n" + "\n".join([
            row(4.40, "CPU-R", run="5090", attempt="1"),
            row(3.90, "CPU-R", run="5090", attempt="1"),
        ]) + "\n", encoding="utf-8")
        out = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_run), "--thr", "4.0",
                              "--run", "5090", "--json"], text=True, capture_output=True, check=True).stdout
        payload = json.loads([ln for ln in out.splitlines() if ln.startswith("{")][-1])
        expect(payload["run"] == "5090" and payload["rows_n"] == 2 and payload["red_rows"] == 1,
               "--run --json 给 run/rows_n/red_rows")
        expect(len(payload["rows"]) == 2 and payload["rows"][-1]["key"] == "5090:1"
               and payload["rows"][-1]["p95"] == 4.4, "--run --json 逐行证据按 p95 升序且带 key")
        # 池只有这两行，4.40 是该宿主最高档 → regression（与 --run 文本行同一套 tag_row）
        expect(payload["attempts"] == ["1"] and payload["verdict"] == "regression",
               "--run --json 带 attempts 与 verdict")
        # v0.9.537：与 --latest 同口径给出 samples，读者不用另跑一次就知道证据基于多少行。
        expect(payload["samples"] == 2, "--run --json 带 samples（与 --latest 同口径）")
        proc_empty_run = subprocess.run([sys.executable, str(SCRIPT), "--history", str(empty_hist), "--thr", "4.0",
                                         "--run", "5090", "--json"], text=True, capture_output=True)
        payload = json.loads([ln for ln in proc_empty_run.stdout.splitlines() if ln.startswith("{")][-1])
        expect(proc_empty_run.returncode == 3 and payload["error"] == "not_found" and payload["samples"] == 0,
               "空表查 run 给 samples 0（能分清「表空」与「这条 run 没回捡」）")

        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_run), "--thr", "4.0",
                               "--run", "9999", "--json"], text=True, capture_output=True)
        payload = json.loads([ln for ln in proc.stdout.splitlines() if ln.startswith("{")][-1])
        expect(proc.returncode == 3 and payload["error"] == "not_found" and payload["attempt"] is None,
               "找不到 run 时 --json 给 error not_found 且 exit 3（attempt 空值是 null 不是空串）")

        proc = subprocess.run([sys.executable, str(SCRIPT), "--history", str(hist_run), "--thr", "4.0",
                               "--run", "5090", "--since", "2099-01-01T00:00:00+00:00", "--json"],
                              text=True, capture_output=True)
        payload = json.loads([ln for ln in proc.stdout.splitlines() if ln.startswith("{")][-1])
        expect(proc.returncode == 3 and payload["error"] == "out_of_window" and payload["rows_in_table"] == 2,
               "窗口外时 --json 给 error out_of_window（与没回捡分开）")

    print(f"ABS_RED_REPORT_TEST {'OK' if fails == 0 else 'FAIL'} ({checks - fails}/{checks})")
    return 0 if fails == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
