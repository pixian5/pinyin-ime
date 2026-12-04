#!/usr/bin/env python3
"""单进程 fcitx5 + GTK Entry 冷启动测量，供 compare_version.sh 调用。

每调用一次就是一个独立的 Xvfb + fcitx5 + GTK 进程；只敲一个 z，
从 addon 的 PINYINIME_GATE_TRACE 取首键处理区间（ctx.type + refreshUI，
与 0.9.255/0.9.256 历史 4.479/5.021ms 同口径），同时解析
fcitx5 日志里的 first log / loaded lm / startup warmup 时间点。

这个文件刻意不 import 仓库内其它脚本：它会被复制进 chroot 的临时目录，
在最小环境里独立运行。
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

APP_CODE = r'''
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, GLib
import queue
import sys
import threading

entry = None
win = None
commands = queue.Queue()

def read_stdin():
    for line in sys.stdin:
        commands.put(line.rstrip("\n"))
    commands.put("QUIT")

threading.Thread(target=read_stdin, daemon=True).start()

def poll():
    try:
        while True:
            cmd = commands.get_nowait()
            seq = ""
            if " " in cmd:
                cmd, seq = cmd.split(" ", 1)
            if cmd == "DUMP":
                print("TEXT\t%s\t%s" % (seq, entry.get_text()), flush=True)
            elif cmd == "CLEAR":
                entry.set_text("")
                print("OK\t%s" % seq, flush=True)
            elif cmd == "QUIT":
                Gtk.main_quit()
                return False
    except queue.Empty:
        pass
    return True

def on_map(_win):
    print("WID=%d" % win.get_window().get_xid(), flush=True)
    entry.grab_focus()

win = Gtk.Window(title="pinyin-ime-compare-one")
entry = Gtk.Entry()
win.add(entry)
win.connect("map", on_map)
win.connect("destroy", Gtk.main_quit)
win.show_all()
win.present()
print("READY", flush=True)
GLib.timeout_add(15, poll)
Gtk.main()
'''

LOG_RE = re.compile(
    r"^[\[\(]?([IWE])[\]\)]?\s*(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)")
LOADED_LM_RE = re.compile(r"pinyinime: loaded lm=")
ADDON_LOADED_RE = re.compile(r"Loaded addon pinyinime")
WARMUP_RE = re.compile(r"pinyinime: startup warmup type\(z\)\s+([0-9.]+)ms")


def find_display() -> int:
    for n in range(90, 130):
        if not Path(f"/tmp/.X11-unix/X{n}").exists():
            return n
    raise RuntimeError("找不到空闲 X display（90-129 都被占用）")


def wait_file(path: Path, timeout: float) -> bool:
    end = time.time() + timeout
    while time.time() < end:
        if path.exists():
            return True
        time.sleep(0.05)
    return False


def wait_line(q: queue.Queue, prefix: str, timeout: float) -> str:
    end = time.time() + timeout
    while time.time() < end:
        try:
            line = q.get(timeout=max(0.05, end - time.time()))
        except queue.Empty:
            break
        if line.startswith(prefix):
            return line
    raise RuntimeError(f"等待 {prefix!r} 超时（{timeout}s）")


def _ts_ms(raw: str) -> float:
    dt = datetime.strptime(raw, "%Y-%m-%d %H:%M:%S.%f").replace(
        tzinfo=timezone.utc)
    return dt.timestamp() * 1000.0


def parse_log(path: Path) -> dict:
    """按 fcitx5 日志时间戳提取启动阶段。

    pinyinime 口径统一取 `Loaded addon pinyinime` 这一行：
    - first log→pinyinime：daemon 首次日志到 addon 加载完成；
    - loaded lm→pinyinime：addon 数据加载完成到 addon 加载完成。
    warmup 单独取 startup warmup 行里的自报毫秒数。
    """
    records: list[tuple[float, str]] = []
    if path.exists():
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            m = LOG_RE.search(line)
            if m:
                records.append((_ts_ms(m.group(2)), line))
    if not records:
        return {"ok": False, "error": "no fcitx log timestamps"}

    first_ts = records[0][0]
    loaded_ts = None
    addon_ts = None
    warmup_ts = None
    warmup_ms = None
    for ts, line in records:
        if loaded_ts is None and LOADED_LM_RE.search(line):
            loaded_ts = ts
        if addon_ts is None and ADDON_LOADED_RE.search(line):
            addon_ts = ts
        if warmup_ts is None:
            wm = WARMUP_RE.search(line)
            if wm:
                warmup_ts = ts
                warmup_ms = float(wm.group(1))

    # 没看到 Loaded addon 时退回 warmup 行，至少保留同口径的相对时间。
    ready_ts = addon_ts if addon_ts is not None else warmup_ts
    out = {
        "ok": loaded_ts is not None and ready_ts is not None,
        "first_log": records[0][1][:160],
        "first_log_to_loaded_lm_ms": None,
        "first_log_to_pinyin_ms": None,
        "loaded_lm_to_pinyin_ms": None,
        "warmup_ms": warmup_ms,
    }
    if loaded_ts is not None:
        out["first_log_to_loaded_lm_ms"] = round(loaded_ts - first_ts, 3)
    if ready_ts is not None:
        out["first_log_to_pinyin_ms"] = round(ready_ts - first_ts, 3)
        if loaded_ts is not None and ready_ts >= loaded_ts:
            out["loaded_lm_to_pinyin_ms"] = round(ready_ts - loaded_ts, 3)
    return out


def parse_trace(path: Path) -> dict:
    """取 trace.tsv 第一条 type 行；格式：type\tstart_ns\tend_ns\tduration_ns。"""
    if not path.exists():
        return {"ok": False, "error": "trace.tsv missing"}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = line.split("\t")
        if len(parts) >= 4 and parts[0] == "type":
            try:
                return {
                    "ok": True,
                    "start_ns": int(parts[1]),
                    "end_ns": int(parts[2]),
                    "duration_ns": int(parts[3]),
                    "duration_ms": round(int(parts[3]) / 1e6, 6),
                }
            except ValueError:
                continue
    return {"ok": False, "error": "trace.tsv has no type row"}


def read_result(path: Path) -> dict:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001 - 单次失败要写进结果，不能中断整轮
        return {"ok": False, "error": f"{path}: {exc}"}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--type-delay", type=int, default=30)
    ap.add_argument("--settle-ms", type=int, default=550)
    ap.add_argument("--startup-timeout", type=float, default=20.0)
    args = ap.parse_args()

    out = args.out.resolve()
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    work = Path(tempfile.mkdtemp(prefix="pinyin-ime-one-"))
    home = work / "home"
    config = work / "config"
    data = work / "data"
    cache = work / "cache"
    runtime = work / "run"
    for d in (home, config, data, cache, runtime, config / "fcitx5" / "conf"):
        d.mkdir(parents=True, exist_ok=True)
    (config / "fcitx5" / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n\n"
        "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n\n"
        "[GroupOrder]\n0=Default\n",
        encoding="utf-8",
    )
    (config / "fcitx5" / "conf" / "pinyinime.conf").write_text(
        "[PinyinIME]\n"
        "DataDir=/usr/share/libime\n"
        f"UserDataDir={data / 'pinyinime'}\n",
        encoding="utf-8",
    )

    trace = out / "trace.tsv"
    startup_log = out / "startup.log"
    display = find_display()

    env = os.environ.copy()
    env.update({
        "HOME": str(home),
        "XDG_CONFIG_HOME": str(config),
        "XDG_DATA_HOME": str(data),
        "XDG_CACHE_HOME": str(cache),
        "XDG_RUNTIME_DIR": str(runtime),
        "DISPLAY": f":{display}",
        "GDK_BACKEND": "x11",
        "GTK_IM_MODULE": "fcitx",
        "QT_IM_MODULE": "fcitx",
        "XMODIFIERS": "@im=fcitx",
        "FCITX_LOG_RULES": "default=info",
        "PINYINIME_GATE_TRACE": str(trace),
    })
    env.pop("LD_PRELOAD", None)

    xvfb = fcitx = app = None
    stderr_lines: list[str] = []
    try:
        xvfb = subprocess.Popen(
            ["Xvfb", f":{display}", "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        sock = Path(f"/tmp/.X11-unix/X{display}")
        if not wait_file(sock, 8.0):
            raise RuntimeError(f"Xvfb 未就绪: {sock}")

        with open(startup_log, "wb") as log_fh:
            fcitx = subprocess.Popen(
                ["fcitx5", "-D", "--verbose", "default=4"],
                env=env,
                stdout=log_fh,
                stderr=subprocess.STDOUT,
            )
            time.sleep(1.2)

            app = subprocess.Popen(
                [sys.executable, "-c", APP_CODE],
                env=env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
            )

            q: queue.Queue[str] = queue.Queue()

            def pump() -> None:
                assert app.stdout is not None
                for line in app.stdout:
                    q.put(line.rstrip("\n"))

            threading.Thread(target=pump, daemon=True).start()
            wid_line = wait_line(q, "WID=", args.startup_timeout)
            wid = wid_line.split("=", 1)[1]
            subprocess.run(
                ["xdotool", "windowfocus", "--sync", wid],
                env=env, check=True, timeout=5,
            )
            time.sleep(0.9)
            subprocess.run(
                ["xdotool", "type", "--clearmodifiers",
                 "--delay", str(args.type_delay), "z"],
                env=env, check=True, timeout=5,
            )
            time.sleep(max(0.0, args.settle_ms / 1000.0))

            if fcitx.poll() is not None:
                raise RuntimeError(f"fcitx5 提前退出 rc={fcitx.returncode}")
            if app.poll() is not None:
                raise RuntimeError(f"GTK app 提前退出 rc={app.returncode}")

        log_info = parse_log(startup_log)
        trace_info = parse_trace(trace)
        ok = bool(log_info.get("ok") and trace_info.get("ok"))
        result = {
            "ok": ok,
            "display": display,
            "timestamp": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "ctx_type_ms": trace_info.get("duration_ms"),
            "trace": trace_info,
            "startup": log_info,
            "stderr_tail": stderr_lines[-5:],
        }
        if not ok:
            result["error"] = "; ".join(
                str(x) for x in (log_info.get("error"), trace_info.get("error"))
                if x
            ) or "measurement failed"
        (out / "result.json").write_text(
            json.dumps(result, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        return 0 if ok else 1
    except Exception as exc:  # noqa: BLE001
        result = {
            "ok": False,
            "error": f"{type(exc).__name__}: {exc}",
            "display": display,
            "stderr_tail": stderr_lines[-5:],
        }
        (out / "result.json").write_text(
            json.dumps(result, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        return 1
    finally:
        for proc in (app, fcitx, xvfb):
            if proc is None:
                continue
            try:
                proc.terminate()
                proc.wait(timeout=2)
            except Exception:  # noqa: BLE001
                try:
                    proc.kill()
                except Exception:  # noqa: BLE001
                    pass
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
