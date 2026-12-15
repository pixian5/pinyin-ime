#!/usr/bin/env python3
"""history_shape.py 的自测：坏行必须显形，干净 history 必须保持安静。

锁五件事：
  1. 四种跳过理由分别计数（short / p95 / nonpos / skip-mode），口径与 read_rows 同源；
  2. 「丢了一条 fail 行」单独计 fail-drop —— 红证据丢失不能混在「跳过几行」里；
  3. 干净 history 下 --only-bad 一行都不打（开工快照不许加噪音），--strict 也不报错；
  4. gate-status.sh 只在有坏行时打 HISTORY SHAPE；
  5. 拼错的自家 mode（decode-gat / decode_gate / 尾空格）单列 mode-typo，
     但 ipc/split/core 这类真别的 benchmark 不许被报成拼写错。
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("history_shape.py")
STATUS = Path(__file__).with_name("gate-status.sh")
EXPECTED_CHECKS = 21
HEADER = (
    "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\t"
    "thr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata"
)


def row(p95: str, *, mode: str = "decode-gate", gate: str = "ok", ts: str = "2026-12-15T01:00:00+08:00") -> str:
    return "\t".join([ts, "0.9.999", mode, "2.000", p95, "0.000", "0.000", "ci",
                      "4.000", "10.00", "Test CPU", "4", "host-x", "", "0.5", gate, "ratio", "host"])


def run(tmp: Path, rows: list[str], *extra: str) -> subprocess.CompletedProcess:
    history = tmp / "perf-history.tsv"
    history.write_text(HEADER + "\n" + "\n".join(rows) + "\n", encoding="utf-8")
    return subprocess.run([sys.executable, str(SCRIPT), "--history", str(history), *extra],
                          text=True, capture_output=True)


def main() -> int:
    checks = 0

    def expect(cond: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not cond:
            print(f"FAIL {message}")
            raise SystemExit(1)
        print(f"PASS {message}")

    clean = [row("2.100"), row("2.200"), row("2.300")]

    with tempfile.TemporaryDirectory() as name:
        tmp = Path(name)

        out_clean = run(tmp, clean)
        expect(out_clean.returncode == 0 and "used 3 | bad 0" in out_clean.stdout
               and "verdict ok" in out_clean.stdout,
               "干净 history：used 3 / bad 0 / verdict ok")
        out_quiet = run(tmp, clean, "--only-bad")
        expect(out_quiet.stdout.strip() == "", "干净 history：--only-bad 一行都不打（不加噪音）")
        expect(run(tmp, clean, "--strict").returncode == 0, "干净 history：--strict 不报错")

        out_short = run(tmp, clean + ["2026-12-15T02:00:00+08:00\t0.9.999\tdecode-gate"])
        expect("short 1 | p95 0 | nonpos 0" in out_short.stdout and " bad 1 " in out_short.stdout
               and "verdict bad" in out_short.stdout,
               "列数不足的行计 short 且算 bad（不许静默丢）")
        expect(run(tmp, clean + ["2026-12-15T02:00:00+08:00\t0.9.999\tdecode-gate"],
                   "--strict").returncode == 3,
               "--strict 下坏行 exit 3")

        out_p95 = run(tmp, clean + [row("abc")])
        expect("p95 1" in out_p95.stdout and "bad 1" in out_p95.stdout, "p95 非数字计 p95/bad")
        out_nonpos = run(tmp, clean + [row("0.000")])
        expect("nonpos 1" in out_nonpos.stdout, "p95<=0 计 nonpos")

        out_mode = run(tmp, clean + [row("2.500", mode="ipc", gate="fail")])
        expect("skip-mode 1" in out_mode.stdout and " bad 0 " in out_mode.stdout,
               "非门禁 mode 计 skip-mode，不算 bad（其它 benchmark 是合法行）")
        expect("fail-drop 1" in out_mode.stdout and "verdict fail-drop" in out_mode.stdout,
               "被跳过的 fail 行单独计 fail-drop（红证据丢失要显形）")
        expect(run(tmp, clean + [row("2.500", mode="ipc", gate="fail")], "--only-bad").stdout.strip() != "",
               "--only-bad 在 fail-drop 时仍然打印")

        payload = json.loads(run(tmp, clean + [row("2.500", mode="ipc", gate="fail")],
                                 "--json").stdout)
        expect(payload["used"] == 3 and payload["skip_mode"] == 1 and payload["fail_drop"] == 1,
               "--json 字段齐全（used/skip_mode/fail_drop）")

        # v0.9.474：skip-mode 里藏着的「自家 mode 拼错」要单独显形。
        # 动机：写 history 的脚本把 mode 写成 `decode-gat`，那行被当成「别的 benchmark」跳过，
        # 基线少一条样本而 skip-mode 4 看起来跟 ipc/split/core 一模一样。
        out_typo = run(tmp, clean + [row("2.500", mode="decode-gat")])
        expect("skip-mode 1" in out_typo.stdout and "mode-typo 1" in out_typo.stdout
               and "decode-gat→decode-gate" in out_typo.stdout,
               "拼错的 mode 计 mode-typo 并给出提示（decode-gat→decode-gate）")
        expect("bad 0" in out_typo.stdout and "verdict mode-typo" in out_typo.stdout,
               "拼写错不算坏行，但 verdict 要变（不许报 ok）")
        expect(run(tmp, clean + [row("2.500", mode="decode-gat")], "--strict").returncode == 0,
               "--strict 不因拼写错 exit 3（拦不拦 CI 属拍板项，只报不判）")
        expect(run(tmp, clean + [row("2.500", mode="decode_gate")], "--only-bad").stdout.strip() != "",
               "--only-bad 在只有拼写错时也打印（不然快照里看不见）")

        out_ws = run(tmp, clean + [row("2.500", mode="decode-gate ")])
        expect("mode-typo 1" in out_ws.stdout,
               "只多一个尾空格的 mode 也算拼写错（肉眼最看不见的一种）")

        out_family = run(tmp, clean + [row("2.500", mode="ipc"), row("2.600", mode="split"),
                                       row("2.700", mode="core")])
        expect("mode-typo 0" in out_family.stdout and "verdict ok" in out_family.stdout,
               "ipc/split/core 这类真别的 benchmark 不许报成拼写错（不喊狼来了）")

        payload_typo = json.loads(run(tmp, clean + [row("2.500", mode="decode-gat"),
                                                    row("2.600", mode="decode-gat"),
                                                    row("2.700", mode="decode_gate"),
                                                    row("2.800", mode="decode_gat"),
                                                    row("2.900", mode="decod-gate")],
                                      "--json").stdout)
        expect(payload_typo["mode_typo"] == 5 and len(payload_typo["mode_typo_names"]) == 3
               and payload_typo["mode_typo_names"][0] == "decode-gat→decode-gate",
               "拼写错例子去重且最多留 3 个（5 条错行只留 3 个例子）")

        # gate-status 集成：坏行必须出现在开工快照里，干净 history 不许出现。
        status_bad = subprocess.run(["bash", str(STATUS), "--env", "local"], text=True,
                                    capture_output=True,
                                    env={**__import__("os").environ,
                                         "HISTORY": str(tmp / "perf-history.tsv")})
        status_clean_dir = tmp / "clean"
        status_clean_dir.mkdir()
        (status_clean_dir / "perf-history.tsv").write_text(
            HEADER + "\n" + "\n".join(clean) + "\n", encoding="utf-8")
        status_clean = subprocess.run(["bash", str(STATUS), "--env", "local"], text=True,
                                      capture_output=True,
                                      env={**__import__("os").environ,
                                           "HISTORY": str(status_clean_dir / "perf-history.tsv")})
        expect("HISTORY SHAPE |" in status_bad.stdout, "gate-status 在有坏行时打 HISTORY SHAPE")
        expect("HISTORY SHAPE |" not in status_clean.stdout,
               "gate-status 在干净 history 时不打 HISTORY SHAPE")

        (tmp / "typo").mkdir()
        (tmp / "typo" / "perf-history.tsv").write_text(
            HEADER + "\n" + "\n".join(clean) + "\n" + row("2.500", mode="decode-gat") + "\n",
            encoding="utf-8")
        status_typo = subprocess.run(["bash", str(STATUS), "--env", "local"], text=True,
                                     capture_output=True,
                                     env={**__import__("os").environ,
                                          "HISTORY": str(tmp / "typo" / "perf-history.tsv")})
        expect("mode-typo 1" in status_typo.stdout,
               "gate-status 在只在拼写错时也打该行（--only-bad 放行）")

    if checks != EXPECTED_CHECKS:
        print(f"FAIL check 数量 {checks} != 预期 {EXPECTED_CHECKS}")
        return 1
    print(f"HISTORY SHAPE TEST {checks}/{EXPECTED_CHECKS} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
