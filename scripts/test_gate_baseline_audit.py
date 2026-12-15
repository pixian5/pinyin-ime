#!/usr/bin/env python3
"""gate-baseline-audit.py 的自测：选样口径、median/p75 两档自伤率、min-n 与 env 过滤。"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("gate-baseline-audit.py")
EXPECTED_CHECKS = 34
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata"
)


def row(p95: float, host: str, *, env: str = "ci", gate: str = "ok",
        cpu: str = "Test CPU", cores: str = "4", thr: float = 3.0,
        ts: str = "2026-12-12T03:00:00+08:00") -> str:
    # margin 必须与 thr 自洽，否则 sample_usable 会当坏样本丢掉。
    margin = (thr - p95) / thr * 100.0
    return "\t".join([
        ts, "0.9.999", "decode-ci", "2.000", f"{p95:.3f}", "0.000", "0.000",
        env, f"{thr:.3f}", f"{margin:.2f}", cpu, cores, host, "", "0.5", gate, "unknown", "host",
    ])


def run(tmp: Path, rows: list[str], *extra: str) -> subprocess.CompletedProcess:
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
    config = tmp / "thresholds.json"
    config.write_text(json.dumps({"window": 10, "cap_ms": 4.0, "ratio_factor": 1.15}), encoding="utf-8")
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--history", str(history), "--config", str(config), *extra],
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
            row(2.0, "host-a", ts="2026-12-12T01:00:00+08:00"),
            row(2.0, "host-a", ts="2026-12-12T02:00:00+08:00"),
            row(2.4, "host-a", ts="2026-12-12T03:00:00+08:00"),
            row(2.0, "host-a", gate="fail", ts="2026-12-12T04:00:00+08:00"),
            row(2.0, "host-b", ts="2026-12-12T01:00:00+08:00"),
            row(2.0, "host-b", ts="2026-12-12T02:00:00+08:00"),
            row(2.0, "host-c", env="local", ts="2026-12-12T03:00:00+08:00"),
        ]
        proc = run(tmp, rows)
        expect(proc.returncode == 0, "audit 正常退出")
        # fail 行不进基线（host-a 仍是 3 条），host-b 2 条被 min-n 挡掉，local 行被 env 挡掉。
        expect("hosts 1 | samples 3" in proc.stdout, "选样：fail/min-n/env 三重过滤生效")
        expect("self-over median 1/3 (33.3%)" in proc.stdout, "median 档自伤 1/3")
        expect("thr-med 2.300 over 1/3 (33.3%)" in proc.stdout, "median thr=2.000×1.15 命中 2.400")
        expect("thr-p75 2.530 over 0/3 (0.0%)" in proc.stdout, "p75 thr=2.200×1.15 放过 2.400")
        # 0.9.448：没有 run_id 时按时间戳区分 run；host-a 三条为 3 个 run。
        expect("n 3 | runs 3 |" in proc.stdout, "基线窗口标出覆盖 run 数")

        # --json 与文本口径一致
        proc_json = run(tmp, rows, "--json")
        payload = json.loads(proc_json.stdout)
        expect(payload["over_median"] == 1 and payload["over_p75"] == 0, "json 汇总与文本一致")

        # 0.9.447：--include-red 把 gate=fail 行算进窗口，但阈值随分布变化。
        proc_red = run(tmp, rows, "--include-red")
        expect(proc_red.returncode == 0 and "policy all | hosts 1 | samples 4" in proc_red.stdout,
               "include-red：fail 行进入窗口")
        payload_red = json.loads(run(tmp, rows, "--include-red", "--json").stdout)
        expect(payload_red["policy"] == "all" and payload_red["total"] == 4,
               "include-red：json policy/total 一致")
        expect(payload["hosts"][0]["runs"] == 3 and payload["hosts"][0]["single_run"] is False,
               "json 标出 runs 与 single_run")

        # 0.9.451：cap 压制核算。host-a 中位 2.000 → raw 2.300 < cap 4.0，未被压制。
        expect("cap-bound hosts 0/1" in proc.stdout and "min eff-factor 1.150" in proc.stdout,
               "默认 cap 未压制，有效倍率等于 factor")
        expect("thr-raw 2.300 eff 1.150" in proc.stdout, "每宿主输出 raw 阈值与有效倍率")
        proc_sweep = run(tmp, rows, "--cap-sweep", "2.0,2.4")
        expect("cap 2 -> hosts 1/1 samples 3/3" in proc_sweep.stdout
               and "cap 2.4 -> hosts 0/1 samples 0/3" in proc_sweep.stdout,
               "cap-sweep 标出各档 cap 压制多少宿主/样本")
        payload_sweep = json.loads(run(tmp, rows, "--cap-sweep", "2.0", "--json").stdout)
        expect(payload_sweep["hosts"][0]["cap_binds"] is False
               and payload_sweep["cap_bound_hosts"] == 0
               and payload_sweep["cap_sweep"][0]["hosts"] == 1,
               "json 带 cap_binds/cap_bound_hosts/cap_sweep")

        # v0.9.456：主口径的 --cap 必须同时决定样本面。thr=4.1 的行在默认 cap 4.0 下
        # 不合法、--cap 4.2 下才进窗口；改之前 --cap 只影响 thr_median/cap_binds，
        # 样本永远按配置 4.0 筛，且 --include-red 分支用的却是传入 cap（两条分支不同源）。
        cap_rows = rows + [
            row(3.0, "host-c", thr=4.1, ts="2026-12-12T05:00:00+08:00"),
            row(3.0, "host-c", thr=4.1, ts="2026-12-12T06:00:00+08:00"),
            row(3.0, "host-c", thr=4.1, ts="2026-12-12T07:00:00+08:00"),
        ]
        base = json.loads(run(tmp, cap_rows, "--json").stdout)
        high = json.loads(run(tmp, cap_rows, "--json", "--cap", "4.2").stdout)
        expect("host-c" not in [h["host"] for h in base["hosts"]]
               and "host-c" in [h["host"] for h in high["hosts"]],
               "--cap 4.2 把 thr 4.1 的宿主放进样本面")

        # v0.9.457：CAP-BOUND 的宿主必须给出「离墙多远」。eff_factor 只说允许涨 9.3%，
        # wall 说该机器实测 max 离 cap 只剩 1.7%——拍板 cap 时后者更直观。
        wall_rows = [
            row(1.75, "host-d", thr=2.0, ts="2026-12-12T05:00:00+08:00"),
            row(1.80, "host-d", thr=2.0, ts="2026-12-12T06:00:00+08:00"),
            row(1.90, "host-d", thr=2.0, ts="2026-12-12T07:00:00+08:00"),
        ]
        payload_wall = json.loads(run(tmp, wall_rows, "--json", "--cap", "2.0").stdout)
        host_d = [h for h in payload_wall["hosts"] if h["host"] == "host-d"][0]
        expect(host_d["cap_binds"] is True and abs(host_d["cap_margin"] - 5.0) < 0.01
               and abs(payload_wall["min_cap_margin"] - 5.0) < 0.01,
               "json 给出 CAP-BOUND 宿主的离墙余量 5.0%")
        text_wall = run(tmp, wall_rows, "--cap", "2.0").stdout
        expect("CAP-BOUND wall 5.0%" in text_wall and "min wall 5.0%" in text_wall,
               "明细行与表头都打印离墙余量")

        # cap 是移动目标：绿色样本滚动会让宿主中位缓慢上移，所以必须报「解开全部压制
        # 需要多少 cap」，而不是让别人记死某个版本里刚好够的那个数。
        expect(abs(payload_wall["cap_need"] - 2.07) < 0.01
               and "cap need 2.070" in text_wall,
               "表头与 json 给出解开压制所需的 cap 2.070")

        # v0.9.462：窗口的时间形状。wall/max 只说「最慢那条离 cap 多远」，不说「那条什么时候测的」。
        # 构造：两条老样本（其中一条是最慢的）+ 一条新样本，now 固定在 2026-12-12T12:00+08:00。
        age_rows = [
            row(1.90, "host-e", thr=2.0, ts="2026-12-11T00:00:00+08:00"),
            row(1.95, "host-e", thr=2.0, ts="2026-12-11T06:00:00+08:00"),
            row(1.60, "host-e", thr=2.0, ts="2026-12-12T11:00:00+08:00"),
        ]
        AGE_NOW = "2026-12-12T12:00:00+08:00"
        payload_age = json.loads(run(tmp, age_rows, "--json", "--cap", "2.0",
                                     "--now", AGE_NOW, "--stale-after", "24").stdout)
        host_e = [h for h in payload_age["hosts"] if h["host"] == "host-e"][0]
        expect(age_rows and abs(host_e["span_h"] - 35.0) < 0.01
               and abs(host_e["newest_h"] - 1.0) < 0.01,
               "span/newest 按窗口首尾与 --now 计算（35h / 1h）")
        # max 1.95 那条是 06:00，距 now 30h —— 决定 wall 的样本可能很老，必须单独报。
        expect(abs(host_e["maxage_h"] - 30.0) < 0.01 and host_e["stale"] == 2,
               "maxage 指向最慢样本（30h）且 stale 计数 2/3")
        text_age = run(tmp, age_rows, "--cap", "2.0", "--now", AGE_NOW).stdout
        expect("maxage 30.0h" in text_age and "stale 2/3" in text_age
               and "| maxage 30.0h | stale" in text_age.split("\n")[0],
               "明细行与表头都打印窗口老化形状")

        # v0.9.464：尾扫。构造「老样本慢、新样本快」——k 小只看新样本时余量宽，
        # k 大到把老样本吃进来时余量立刻塌。这正是 7763 的真实形状（尾 4 条 7.6%、全窗口 1.7%）。
        scan_rows = [
            row(1.90, "host-f", thr=2.0, ts="2026-12-11T00:00:00+08:00"),
            row(1.95, "host-f", thr=2.0, ts="2026-12-11T01:00:00+08:00"),
            row(1.98, "host-f", thr=2.0, ts="2026-12-11T02:00:00+08:00"),
            row(1.60, "host-f", thr=2.0, ts="2026-12-12T10:00:00+08:00"),
            row(1.60, "host-f", thr=2.0, ts="2026-12-12T10:01:00+08:00"),
            row(1.65, "host-f", thr=2.0, ts="2026-12-12T10:02:00+08:00"),
        ]
        text_scan = run(tmp, scan_rows, "--cap", "2.0", "--tail-scan", "3,6").stdout
        expect("TAIL SCAN | host host-f" in text_scan and text_scan.count("  k ") == 2,
               "尾扫输出该宿主两档切片")
        k3 = next(ln for ln in text_scan.splitlines() if ln.strip().startswith("k  3"))
        k6 = next(ln for ln in text_scan.splitlines() if ln.strip().startswith("k  6"))
        expect("wall 17.5%" in k3 and "CAP-BOUND" not in k3,
               "k=3 只看新样本：wall 17.5%、未顶 cap")
        expect("CAP-BOUND" in k6 and "wall 1.0%" in k6,
               "k=6 吃进老样本：顶到 cap、wall 1.0%")
        payload_scan = json.loads(run(tmp, scan_rows, "--cap", "2.0", "--tail-scan", "3,6",
                                     "--json").stdout)
        expect(payload_scan["tail_scan"][0]["host"] == "host-f"
               and [x["k"] for x in payload_scan["tail_scan"][0]["slices"]] == [3, 6],
               "json 的 tail_scan 结构可用")

        # v0.9.465：档位档案。构造「同一窗口里两档」——低档 4 条 1.99、高档 4 条 2.56，
        # 间距 0.57ms 远超 0.3ms 一档。单档宿主 host-h 不该抢镜。
        band_rows = [
            row(1.99, "host-g", thr=3.8, ts="2026-12-12T01:00:00+08:00"),
            row(1.99, "host-g", thr=3.8, ts="2026-12-12T01:01:00+08:00"),
            row(2.00, "host-g", thr=3.8, ts="2026-12-12T01:02:00+08:00"),
            row(2.01, "host-g", thr=3.8, ts="2026-12-12T01:03:00+08:00"),
            row(2.56, "host-g", thr=3.8, ts="2026-12-12T02:00:00+08:00"),
            row(2.57, "host-g", thr=3.8, ts="2026-12-12T02:01:00+08:00"),
            row(2.60, "host-g", thr=3.8, ts="2026-12-12T02:02:00+08:00"),
            row(2.62, "host-g", thr=3.8, ts="2026-12-12T02:03:00+08:00"),
            row(2.00, "host-h", thr=3.8, ts="2026-12-12T01:00:00+08:00"),
            row(2.05, "host-h", thr=3.8, ts="2026-12-12T01:01:00+08:00"),
            row(2.08, "host-h", thr=3.8, ts="2026-12-12T01:02:00+08:00"),
        ]
        BAND_NOW = "2026-12-12T04:00:00+08:00"
        text_band = run(tmp, band_rows, "--cap", "4.0", "--now", BAND_NOW).stdout
        band_line = next((ln for ln in text_band.splitlines()
                          if ln.startswith("BANDS | host host-g")), "")
        expect("档位 2（0.3ms 间隔）" in band_line and "BANDS | host host-h" not in text_band,
               "多档宿主默认打印、单档宿主不打印")
        expect("档位 2.0×4" in band_line and "档位 2.6×4" in band_line,
               "两档各 4 条且中位 2.0 / 2.6")
        expect("新 1.9h" in band_line and "新 3.0h" in band_line,
               "档位自带该档最新样本年龄（1.9h / 3.0h）")
        text_band_all = run(tmp, band_rows, "--cap", "4.0", "--now", BAND_NOW, "--bands").stdout
        expect("BANDS | host host-h" in text_band_all and "档位 1（0.3ms 间隔）" in text_band_all,
               "--bands 时单档宿主也打印，档位 1")
        payload_band = json.loads(run(tmp, band_rows, "--cap", "4.0", "--now", BAND_NOW,
                                      "--json").stdout)
        by_host = {r["host"]: r for r in payload_band["hosts"]}
        expect(len(by_host["host-g"]["bands"]) == 2
               and by_host["host-g"]["band_n"] == 2
               and by_host["host-g"]["bands"][0]["n"] == 4,
               "json 的 bands/band_n 与条数可用")

        # v0.9.475：--focus-line 给红跑探针打「本次红的这一台」。
        # 动机：0.9.474 真红的 9V45 是 ratio 红（cap 没钉住、窗口单档），
        # 而探针原来只打 cap-bound/多档宿主——红的是谁根本没出现在日志里。
        focus_rows = [
            row(2.0, "host-f", cpu="Focus CPU", ts="2026-12-12T01:00:00+08:00"),
            row(2.1, "host-f", cpu="Focus CPU", ts="2026-12-12T02:00:00+08:00"),
            row(2.2, "host-f", cpu="Focus CPU", ts="2026-12-12T03:00:00+08:00"),
            row(3.0, "host-other", cpu="Other CPU", ts="2026-12-12T03:30:00+08:00"),
        ]
        focus = run(tmp, focus_rows, "--focus-host", "host-f", "--focus-cpu", "Focus CPU",
                    "--focus-line")
        expect(focus.returncode == 0 and len(focus.stdout.strip().splitlines()) == 1,
               "--focus-line 只打一行（不再把全表倒出来）")
        expect("| host host-f | n 3 |" in focus.stdout and "cap-binds n" in focus.stdout,
               "聚焦行给出该宿主的 n 与 cap-binds（ratio 红也能看见）")
        miss = run(tmp, focus_rows, "--focus-host", "host-f", "--focus-cpu", "Wrong CPU",
                   "--focus-line")
        expect("HOST FOCUS MISS" in miss.stdout and miss.returncode == 0,
               "cpu 对不上时打 FOCUS MISS 且退出 0，不拿别的宿主顶替")
        narrowed = run(tmp, focus_rows, "--focus-host", "host-f", "--focus-cpu", "Focus CPU")
        expect("hosts 1 | samples 3" in narrowed.stdout and "host-other" not in narrowed.stdout,
               "--focus-host 把审计面收窄到一台（判定的别家宿主不出现）")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"BASELINE AUDIT TEST {checks}/{EXPECTED_CHECKS} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
