#!/usr/bin/env python3
"""v0.9.247 长稳：30 分钟空闲/连续输入交替，供宿主按 5 分钟采 fcitx5 RSS。

必须由 dbus-run-session 包一层；chroot 无 /proc，RSS 由宿主读 /proc/<pid>/status。
"""
from __future__ import annotations
import argparse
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
from eval_addon_batch import APP_CODE, find_display, read_line, wait_file  # noqa: E402

SENTENCES = [
    "jintiantianqibucuowomenyiqichuquwanba",
    "mingtianzaijian",
    "nihao,shijie",
    "zhongguorenminyongyuanfenfa",
    "wobuzhidaogainezenmeshuo",
    "qingwenzhegelilvshiduoshao",
    "mingtian2026nian",
    "womenyiqiqukankandahaiba",
]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--minutes", type=int, default=30)
    ap.add_argument("--out", type=Path, default=Path("/tmp/soak"))
    args = ap.parse_args()
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("缺少 DBUS_SESSION_BUS_ADDRESS；用 dbus-run-session 启动", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool"):
        if not shutil.which(exe):
            print(f"缺少 {exe}", file=sys.stderr)
            return 2

    args.out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="pinyin-soak."))
    home = work / "home"
    xdg = home / ".config" / "fcitx5"
    xdg.mkdir(parents=True)
    (xdg / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n\n"
        "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n\n[GroupOrder]\n0=Default\n",
        encoding="utf-8")
    runtime = work / "runtime"
    runtime.mkdir()
    app_path = work / "app.py"
    app_path.write_text(APP_CODE, encoding="utf-8")
    display_num = find_display()
    env = dict(os.environ)
    env.update({
        "DISPLAY": f":{display_num}", "HOME": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_RUNTIME_DIR": str(runtime),
        "GTK_IM_MODULE": "fcitx", "QT_IM_MODULE": "fcitx", "XMODIFIERS": "@im=fcitx",
        "NO_AT_BRIDGE": "1",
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
        fcitx = subprocess.Popen(["fcitx5", "-D", "--verbose", "default=4"],
                                 stdout=fcitx_log.open("w"), stderr=subprocess.STDOUT, env=env)
        end = time.time() + 15
        while time.time() < end:
            if fcitx_log.exists() and "Loaded addon pinyinime" in fcitx_log.read_text(errors="ignore"):
                break
            if fcitx.poll() is not None:
                raise RuntimeError("fcitx5 提前退出")
            time.sleep(0.1)
        else:
            raise RuntimeError("fcitx5 未加载 pinyinime")
        (args.out / "fcitx.pid").write_text(str(fcitx.pid) + "\n")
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
        start = time.time()
        total = args.minutes * 60
        log = (args.out / "soak.log").open("w")
        log.write(f"start={start:.3f} fcitx_pid={fcitx.pid} display=:{display_num}\n")
        log.flush()
        seq = 0
        while time.time() - start < total:
            elapsed = time.time() - start
            phase = int(elapsed // 300)
            mode = "idle" if phase % 2 == 0 else "input"
            if mode == "input":
                py = SENTENCES[seq % len(SENTENCES)]
                seq += 1
                subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay", "5", py],
                               env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
                subprocess.run(["xdotool", "key", "space"], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                time.sleep(0.15)
                app.stdin.write(f"CLEAR {seq}\n")
                app.stdin.flush()
            else:
                time.sleep(0.5)
            if int(elapsed) % 60 == 0:
                log.write(f"{time.time():.3f}\t{elapsed:.0f}s\t{mode}\tseq={seq}\n")
                log.flush()
        log.write(f"done={time.time():.3f} alive={fcitx.poll() is None}\n")
        log.flush()
        print(f"soak done, fcitx alive={fcitx.poll() is None}, log={args.out/'soak.log'}")
        return 0
    finally:
        for p in (app, fcitx, xvfb):
            if p and p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    p.kill()


if __name__ == "__main__":
    raise SystemExit(main())
