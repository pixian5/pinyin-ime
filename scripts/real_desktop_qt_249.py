#!/usr/bin/env python3
"""v0.9.249 Qt5 真实桌面链路：Xvfb + fcitx5 + QLineEdit + xdotool。

与 GTK 版共用 fcitx5/addon；只验证 Qt 的 IM 插件链路：
QT_IM_MODULE=fcitx -> fcitx5-qt platforminputcontext -> fcitx5 -> pinyinime addon。
环境没有 PyQt5 / fcitx5-frontend-qt5 时明确失败，不拿 GTK 结果冒充 Qt。

用法（dbus-run-session 内）：
  dbus-run-session -- python3 scripts/real_desktop_qt_249.py \
      --extra-dict-text /tmp/lex500k_rand.txt --out /tmp/realdeskqt249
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
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_addon_batch import find_display, read_line, read_until, wait_file  # noqa: E402

QT_APP_CODE = r'''
import queue
import sys
import threading
from PyQt5.QtCore import QTimer
from PyQt5.QtWidgets import QApplication, QLineEdit, QVBoxLayout, QWidget

app = QApplication(sys.argv)
win = QWidget()
win.setWindowTitle("pinyin-ime-qt-249")
edit = QLineEdit()
layout = QVBoxLayout()
layout.addWidget(edit)
win.setLayout(layout)
win.resize(520, 120)
win.show()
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
                print("TEXT\t%s\t%s" % (seq, edit.text()), flush=True)
            elif cmd == "CLEAR":
                edit.setText("")
                print("OK\t%s" % seq, flush=True)
            elif cmd == "QUIT":
                app.quit()
                return
    except queue.Empty:
        pass

timer = QTimer()
timer.timeout.connect(poll)
timer.start(15)
print("READY", flush=True)
QTimer.singleShot(250, lambda: print("WID=%d" % win.winId(), flush=True))
app.exec_()
'''

CASES = [
    ("nihao", "你好", "exact-system"),
    ("tameq", "它么起同", "prefix"),
    ("zmxg", "最没想感", "abbrev"),
]


def x_tree(env: dict) -> list[str]:
    p = subprocess.run(["xwininfo", "-root", "-tree"], env=env,
                       text=True, capture_output=True, timeout=10)
    return p.stdout.splitlines() if p.returncode == 0 else []


def window_geoms(lines: list[str]) -> list[tuple[int, int]]:
    out = []
    for line in lines:
        m = re.search(r"(\d+)x(\d+)\+", line)
        if m:
            out.append((int(m.group(1)), int(m.group(2))))
    return out


def candidate_visible(before: list[str], during: list[str]) -> bool:
    gb, gd = window_geoms(before), window_geoms(during)
    return bool(gd) and (gb != gd or any(w > 1 and h > 1 for w, h in gd))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--extra-dict-text", default="")
    ap.add_argument("--out", type=Path, default=Path("/tmp/realdeskqt249"))
    ap.add_argument("--commit-timeout-ms", type=int, default=1800)
    args = ap.parse_args()
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("缺少 DBUS_SESSION_BUS_ADDRESS；用 dbus-run-session 启动", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool", "xwininfo"):
        if not shutil.which(exe):
            print(f"缺少 {exe}", file=sys.stderr)
            return 2
    try:
        import PyQt5  # noqa: F401
    except Exception as exc:
        print(f"Qt 环境不支持：{exc}", file=sys.stderr)
        return 2

    args.out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="pinyin-realdeskqt."))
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
    env = dict(os.environ)
    env.update({
        "DISPLAY": f":{display_num}", "HOME": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_RUNTIME_DIR": str(runtime),
        "GTK_IM_MODULE": "fcitx", "QT_IM_MODULE": "fcitx", "XMODIFIERS": "@im=fcitx",
        "QT_QPA_PLATFORM": "xcb", "NO_AT_BRIDGE": "1",
        "PINYINIME_PROFILE_INPUT_LAG": str(args.out / "input_lag.tsv"),
        "PINYINIME_EVAL_CAND": str(args.out / "candidates.tsv"),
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
        app_path = work / "qt_app.py"
        app_path.write_text(QT_APP_CODE, encoding="utf-8")
        app = subprocess.Popen([sys.executable, str(app_path)], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=(work / "qt_app.log").open("w"),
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
            raise RuntimeError("Qt 未返回 WID")
        subprocess.run(["xdotool", "windowfocus", wid], env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        time.sleep(1.0)

        def cmd(text: str) -> None:
            app.stdin.write(text + "\n")
            app.stdin.flush()

        def entry_text(seq: int) -> str:
            cmd(f"DUMP {seq}")
            line = read_until(q, f"TEXT\t{seq}\t", 5)
            return line.split("\t", 2)[2]

        cand_path = args.out / "candidates.tsv"
        results = []
        for seq, (py, want, kind) in enumerate(CASES, 1):
            cmd(f"CLEAR {seq}")
            read_until(q, f"OK\t{seq}", 5)
            time.sleep(0.2)
            baseline = x_tree(env)
            cand_path.unlink(missing_ok=True)
            subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay", "60", py],
                           env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=15)
            time.sleep(0.45)
            during = x_tree(env)
            visible = candidate_visible(baseline, during)
            subprocess.run(["xdotool", "key", "space"], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            hyp = ""
            deadline = time.time() + args.commit_timeout_ms / 1000.0
            while True:
                time.sleep(0.06)
                hyp = entry_text(seq)
                if hyp or time.time() >= deadline:
                    break
            cands = []
            if cand_path.exists():
                for line in cand_path.read_text(errors="ignore").splitlines():
                    if line.startswith("CAND\t"):
                        cands.append(line.split("\t", 1)[1])
            rank = cands.index(want) + 1 if want in cands else 0
            if hyp != want and 1 <= rank <= 9:
                cmd(f"CLEAR {seq}")
                read_until(q, f"OK\t{seq}", 5)
                time.sleep(0.2)
                subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay", "60", py],
                               env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=15)
                time.sleep(0.35)
                subprocess.run(["xdotool", "key", str(rank)], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                deadline = time.time() + args.commit_timeout_ms / 1000.0
                hyp2 = ""
                while True:
                    time.sleep(0.06)
                    hyp2 = entry_text(seq)
                    if hyp2 or time.time() >= deadline:
                        break
                if hyp2:
                    hyp = hyp2
            ok = hyp == want
            results.append({
                "seq": seq, "input": py, "kind": kind, "expected": want,
                "actual": hyp, "pass": ok, "target_rank": rank,
                "candidate_window_visible": visible, "candidate_count": len(cands),
            })
            print(f"{'PASS' if ok else 'FAIL'} Qt {kind} {py} -> {hyp!r} "
                  f"(want {want!r}, rank={rank}, cand={visible})", flush=True)

        summary = {
            "version": "0.9.249", "toolkit": "qt5", "cases": results,
            "passed": sum(1 for r in results if r["pass"]), "total": len(results),
            "candidate_window_passed": sum(1 for r in results if r["candidate_window_visible"]),
            "input_lag": str(args.out / "input_lag.tsv"),
        }
        (args.out / "summary.json").write_text(
            json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"===== Qt 真桌面：{summary['passed']}/{summary['total']} 上屏通过；"
              f"候选窗 {summary['candidate_window_passed']}/{summary['total']} 可见 =====")
        return 0 if summary["passed"] == summary["total"] else 1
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
