#!/usr/bin/env python3
"""v0.9.249 addon 30 分钟长稳：连续真实按键 + 首字延迟 + RSS 采样。

设计：
- Xvfb + fcitx5 + GTK Entry，xdotool 真敲，走 addon 的 keyEvent 路径；
- 每句记录第一个按键的 `key_to_cand`（从 PINYINIME_PROFILE_INPUT_LAG 增量读）；
- 每 5 分钟采一次 fcitx5 VmRSS（有 /proc 时脚本内采；chroot 无 /proc 时写
  `rss_unavailable`，由宿主 sample_process_rss.py 采，绝不填假数）；
- 输出 first_key.tsv、rss.tsv（若有）、summary.json。

用法（dbus-run-session 内）：
  dbus-run-session -- python3 scripts/soak_addon_249.py \
      --minutes 30 --extra-dict-text /tmp/lex500k_rand.txt --out /tmp/soak249
"""
from __future__ import annotations

import argparse
import json
import math
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_addon_batch import APP_CODE, find_display, read_line, read_until, wait_file  # noqa: E402

SENTENCES = [
    "nihao", "zhongguo", "dachengdanghen", "tameq",
    "zmxg", "dzfg", "woshiyige", "mingtian",
]


def pct(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    vals = sorted(values)
    idx = max(0, min(len(vals) - 1, math.ceil(p / 100.0 * len(vals)) - 1))
    return round(vals[idx], 3)


def read_rss(pid: int) -> int:
    try:
        text = Path(f"/proc/{pid}/status").read_text()
    except OSError:
        return 0
    for line in text.splitlines():
        if line.startswith("VmRSS:"):
            return int(line.split()[1])
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--minutes", type=int, default=30)
    ap.add_argument("--extra-dict-text", default="")
    ap.add_argument(
        "--no-classicui",
        action="store_true",
        help="关闭 fcitx classicui，隔离候选窗 CJK 字体缓存，仅测 addon 本体 RSS",
    )
    ap.add_argument("--out", type=Path, default=Path("/tmp/soak249"))
    ap.add_argument("--rss-interval", type=int, default=300)
    ap.add_argument("--type-delay", type=int, default=5)
    args = ap.parse_args()
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("缺少 DBUS_SESSION_BUS_ADDRESS；用 dbus-run-session 启动", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool"):
        if not shutil.which(exe):
            print(f"缺少 {exe}", file=sys.stderr)
            return 2

    args.out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="pinyin-soak249."))
    home = work / "home"
    xdg = home / ".config"
    (xdg / "fcitx5" / "conf").mkdir(parents=True)
    (xdg / "fcitx5" / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n\n"
        "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n\n[GroupOrder]\n0=Default\n",
        encoding="utf-8")
    conf = ["DataDir=/usr/share/libime", f"UserDataDir={home}/.local/share/pinyin-ime"]
    if args.extra_dict_text:
        conf.append(f"ExtraDictText={args.extra_dict_text}")
    (xdg / "fcitx5" / "conf" / "pinyinime.conf").write_text(
        "\n".join(conf) + "\n", encoding="utf-8")
    runtime = work / "runtime"
    runtime.mkdir()
    display_num = find_display()
    lag_path = args.out / "input_lag.tsv"
    lag_path.write_text("", encoding="utf-8")
    env = dict(os.environ)
    env.update({
        "DISPLAY": f":{display_num}", "HOME": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_RUNTIME_DIR": str(runtime),
        "GTK_IM_MODULE": "fcitx", "QT_IM_MODULE": "fcitx", "XMODIFIERS": "@im=fcitx",
        "NO_AT_BRIDGE": "1", "PINYINIME_PROFILE_INPUT_LAG": str(lag_path),
    })
    env.pop("PYTHONPATH", None)
    xvfb = fcitx = app = None
    q: queue.Queue[str] = queue.Queue()
    try:
        xvfb = subprocess.Popen(["Xvfb", f":{display_num}", "-screen", "0", "1024x768x24"],
                                stdout=(work / "xvfb.log").open("w"),
                                stderr=subprocess.STDOUT, env=env)
        if not wait_file(Path(f"/tmp/.X11-unix/X{display_num}"), 5):
            raise RuntimeError("Xvfb 启动超时")
        fcitx_log = work / "fcitx5.log"
        fcitx_args = ["fcitx5", "-D"]
        if args.no_classicui:
            fcitx_args.append("--disable=classicui")
        fcitx_args += ["--verbose", "default=4"]
        fcitx = subprocess.Popen(fcitx_args,
                                 stdout=fcitx_log.open("w"), stderr=subprocess.STDOUT, env=env)
        end = time.time() + 15
        while time.time() < end:
            text = fcitx_log.read_text(errors="ignore") if fcitx_log.exists() else ""
            if "Loaded addon pinyinime" in text:
                break
            if fcitx.poll() is not None:
                raise RuntimeError("fcitx5 提前退出")
            time.sleep(0.1)
        else:
            raise RuntimeError("fcitx5 未加载 pinyinime")
        if args.extra_dict_text:
            end = time.time() + 8
            while time.time() < end:
                if "extra text dict ready" in fcitx_log.read_text(errors="ignore"):
                    break
                time.sleep(0.2)
        (args.out / "fcitx.pid").write_text(str(fcitx.pid) + "\n", encoding="ascii")
        app_path = work / "app.py"
        app_path.write_text(APP_CODE, encoding="utf-8")
        app = subprocess.Popen([sys.executable, str(app_path)], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=(work / "app.log").open("w"),
                               text=True, bufsize=1, env=env)
        assert app.stdin and app.stdout

        def reader():
            for line in app.stdout:
                q.put(line.rstrip("\n"))
        threading.Thread(target=reader, daemon=True).start()
        wid = ""
        for attempt in range(10):
            line = read_line(q, 20 if attempt == 0 else 5)
            if line.startswith("WID="):
                wid = line.split("=", 1)[1]
                break
        if not wid:
            raise RuntimeError("GTK 未返回 WID")
        subprocess.run(["xdotool", "windowfocus", wid], env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        time.sleep(0.8)

        def cmd(text: str) -> None:
            app.stdin.write(text + "\n")
            app.stdin.flush()

        duration = args.minutes * 60
        start = time.time()
        first_keys: list[dict] = []
        rss_rows: list[dict] = []
        rss_supported = Path("/proc/self/status").exists()
        log_path = args.out / "soak.log"
        with log_path.open("w") as log:
            log.write(f"start={start:.3f} fcitx_pid={fcitx.pid} display=:{display_num}\n")
            log.flush()
            seq = 0
            next_rss = start
            while time.time() - start < duration:
                elapsed = time.time() - start
                py = SENTENCES[seq % len(SENTENCES)]
                seq += 1
                cmd(f"CLEAR {seq}")
                read_until(q, f"OK\t{seq}", 5)
                offset = lag_path.stat().st_size if lag_path.exists() else 0
                subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay",
                                str(args.type_delay), py], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
                time.sleep(0.12)
                subprocess.run(["xdotool", "key", "space"], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                time.sleep(0.08)
                if lag_path.exists():
                    with lag_path.open("rb") as f:
                        f.seek(offset)
                        new = f.read().decode("utf-8", "ignore")
                    for line in new.splitlines():
                        parts = line.split("\t")
                        if parts and parts[0] == "key_to_cand" and len(parts) >= 2:
                            try:
                                ms = float(parts[1])
                            except ValueError:
                                continue
                            first_keys.append({"elapsed_s": round(elapsed, 3),
                                               "seq": seq, "input": py, "ms": ms})
                            break
                if rss_supported and time.time() >= next_rss:
                    kb = read_rss(fcitx.pid)
                    rss_rows.append({"elapsed_s": round(elapsed, 3), "rss_kb": kb})
                    log.write(f"RSS\t{elapsed:.0f}s\t{kb}kB\n")
                    next_rss = time.time() + args.rss_interval
                if seq % 20 == 0:
                    log.write(f"{time.time():.3f}\t{elapsed:.0f}s\tseq={seq}\n")
                    log.flush()

        if not rss_supported:
            (args.out / "rss_unavailable").write_text(
                "chroot 未挂载 /proc；由宿主 scripts/sample_process_rss.py 采样\n",
                encoding="utf-8")
        windows = {}
        for row in first_keys:
            bucket = int(row["elapsed_s"] // args.rss_interval) * args.rss_interval
            windows.setdefault(bucket, []).append(row["ms"])
        window_p95 = {str(k): pct(v, 95) for k, v in sorted(windows.items())}
        values = [r["ms"] for r in first_keys]
        rss_values = [r["rss_kb"] for r in rss_rows]
        summary = {
            "version": Path(__file__).resolve().parent.parent.joinpath("VERSION").read_text().strip(),
            "minutes": args.minutes,
            "samples": len(first_keys),
            "first_key_p50_ms": pct(values, 50),
            "first_key_p95_ms": pct(values, 95),
            "first_key_p99_ms": pct(values, 99),
            "first_key_max_ms": round(max(values), 3) if values else 0,
            "window_p95_ms": window_p95,
            "window_max_p95_ms": max(window_p95.values()) if window_p95 else 0,
            "rss_supported_in_process": rss_supported,
            "rss_samples": rss_rows,
            "rss_peak_kb": max(rss_values) if rss_values else 0,
            "rss_slope_kb_per_min": (
                round((rss_values[-1] - rss_values[0]) /
                      max(1.0, (rss_rows[-1]["elapsed_s"] - rss_rows[0]["elapsed_s"]) / 60.0), 2)
                if len(rss_values) >= 2 else 0.0),
            "fcitx_pid": fcitx.pid,
            "input_lag": str(lag_path),
            "soak_log": str(log_path),
        }
        (args.out / "first_key.tsv").write_text(
            "elapsed_s\tseq\tinput\tms\n" +
            "\n".join(f"{r['elapsed_s']:.3f}\t{r['seq']}\t{r['input']}\t{r['ms']:.3f}"
                      for r in first_keys) + "\n", encoding="utf-8")
        if rss_rows:
            (args.out / "rss.tsv").write_text(
                "elapsed_s\trss_kb\n" +
                "\n".join(f"{r['elapsed_s']:.3f}\t{r['rss_kb']}" for r in rss_rows) + "\n",
                encoding="utf-8")
        (args.out / "summary.json").write_text(
            json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        return 0
    finally:
        for p in (app, fcitx, xvfb):
            if p and p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    p.kill()
        if os.environ.get("PINYINIME_EVAL_KEEP"):
            print(f"work kept: {work}", file=sys.stderr)
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
