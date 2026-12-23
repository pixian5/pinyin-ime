#!/usr/bin/env python3
"""v0.9.252 classicui 字体回归截图（单组合）。

在一个私有 Xvfb + fcitx5 + stalonetray + GTK3 Entry 里：
  1) 先截托盘图标和托盘菜单（避免输入焦点/候选窗干扰）；
  2) 再真按键输入 nihao，截候选窗（Fcitx5 Input Window）。
输出原图、裁剪图、窗口几何 JSON。

用法（必须在 dbus-run-session 内）：
  python3 scripts/font_regression_252.py --label 0.9.250 \
    --font 'Noto Sans CJK SC 10' --dpi 96 --theme light --out /tmp/font250/96-light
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
from eval_addon_batch import APP_CODE, find_display, read_line, wait_file  # noqa: E402
from xvfb_util import start_xvfb  # noqa: E402


def run(cmd, env, **kw):
    return subprocess.run(cmd, env=env, text=True, capture_output=True, **kw)


def windows(env):
    p = run(["xwininfo", "-root", "-tree"], env)
    return p.stdout.splitlines() if p.returncode == 0 else []


def geom_for(lines, title):
    for line in lines:
        if title in line:
            m = re.search(r"(\d+)x(\d+)\+(-?\d+)\+(-?\d+)", line)
            if m:
                return tuple(int(x) for x in m.groups())
    return None


def crop(src, dst, geom, screen):
    if not geom:
        return None
    w, h, x, y = geom
    subprocess.run(["convert", str(src), "-crop", f"{w}x{h}+{max(0,x)}+{max(0,y)}",
                    "+repage", str(dst)], check=False)
    return {"width": w, "height": h, "x": x, "y": y,
            "inside_screen": x >= 0 and y >= 0 and x + w <= screen[0] and y + h <= screen[1]}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--font", required=True)
    ap.add_argument("--dpi", type=int, default=96)
    ap.add_argument("--theme", choices=("light", "dark"), default="light")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--screen", default="1280x800")
    ap.add_argument("--type-delay", type=int, default=60)
    ap.add_argument("--no-tray", action="store_true")
    args = ap.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("缺少 DBUS_SESSION_BUS_ADDRESS", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool", "xwininfo", "import", "convert"):
        if not shutil.which(exe):
            print(f"缺少 {exe}", file=sys.stderr)
            return 2

    sw, sh = (int(x) for x in args.screen.split("x"))
    work = Path(tempfile.mkdtemp(prefix="font252."))
    home = work / "home"
    conf_dir = home / ".config" / "fcitx5" / "conf"
    conf_dir.mkdir(parents=True)
    (home / ".config" / "fcitx5" / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n\n"
        "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n\n[GroupOrder]\n0=Default\n",
        encoding="utf-8")
    (conf_dir / "pinyinime.conf").write_text(
        f"DataDir=/usr/share/libime\nUserDataDir={home}/.local/share/pinyin-ime\n",
        encoding="utf-8")
    theme_name = "default-dark" if args.theme == "dark" else "default"
    (conf_dir / "classicui.conf").write_text(
        f"Theme={theme_name}\nDarkTheme=default-dark\n"
        f"UseDarkTheme={'True' if args.theme == 'dark' else 'False'}\n"
        f'Font="{args.font}"\nMenuFont="{args.font}"\nTrayFont="{args.font}"\n'
        "Tray=True\n", encoding="utf-8")
    runtime = work / "runtime"
    runtime.mkdir()
    display_num = find_display()
    env = dict(os.environ)
    env.update({
        "DISPLAY": f":{display_num}", "HOME": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_RUNTIME_DIR": str(runtime),
        "GTK_IM_MODULE": "fcitx", "QT_IM_MODULE": "fcitx", "XMODIFIERS": "@im=fcitx",
        "NO_AT_BRIDGE": "1",
    })
    env.pop("PYTHONPATH", None)
    xvfb = tray = fcitx = app = None
    q: queue.Queue[str] = queue.Queue()
    result = {"label": args.label, "font": args.font, "dpi": args.dpi,
              "theme": args.theme, "screen": [sw, sh], "out": str(args.out)}
    try:
        # v0.9.631：统一走 xvfb_util.start_xvfb（-dpi 透传）
        xvfb, display_num = start_xvfb(env, work, screen=f"{args.screen}x24",
                                       extra=("-dpi", str(args.dpi)))
        # v0.9.631：chroot 里通常没装 stalonetray，以前直接 FileNotFoundError 崩掉，
        # 连字体断言都跑不到。缺就当作 --no-tray，并在结果里写明原因。
        no_tray = args.no_tray or shutil.which("stalonetray") is None
        if no_tray and not args.no_tray:
            result["tray_skipped"] = "stalonetray 未安装"
            print("FONT | stalonetray 未安装，跳过托盘段（等同 --no-tray）")
        tray = None if no_tray else subprocess.Popen(
            ["stalonetray", "--geometry", "3x1+0+0", "--icon-size", "24",
             "--background", "#202020", "--kludges", "force_icons_size"],
            stdout=(work / "tray.log").open("w"), stderr=subprocess.STDOUT, env=env)
        time.sleep(0.5)
        fcitx_log = work / "fcitx.log"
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

        # 先做托盘：等 tray icon 注册，再右键菜单。输入焦点会干扰 tray，故先截。
        if not no_tray:
            tray_geom = None
            for _ in range(30):
                tray_geom = geom_for(windows(env), "Fcitx5 Tray Window")
                if tray_geom:
                    break
                time.sleep(0.2)
            if not tray_geom:
                result["tray_error"] = "Fcitx5 Tray Window 未注册"
            else:
                tray_full = args.out / "tray-icon-full.png"
                subprocess.run(["import", "-window", "root", str(tray_full)], env=env, timeout=10)
                crop(tray_full, args.out / "tray-icon.png",
                     (tray_geom[0], tray_geom[1], 0, 0), (sw, sh))
                menu_full = args.out / "tray-menu-full.png"
                menu_geom = None
                for attempt in range(3):
                    subprocess.run(["xdotool", "mousemove", "12", "12", "click", "3"],
                                   env=env, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL)
                    time.sleep(0.8)
                    menu_geom = geom_for(windows(env), "Fcitx5 Menu Window")
                    if menu_geom:
                        break
                if menu_geom:
                    subprocess.run(["import", "-window", "root", str(menu_full)],
                                   env=env, timeout=10)
                    menu_crop = args.out / "tray-menu.png"
                    meta = crop(menu_full, menu_crop, menu_geom, (sw, sh))
                    result["tray_menu"] = {"full": str(menu_full), "crop": str(menu_crop), **meta}
                    result["tray_icon"] = str(args.out / "tray-icon.png")
                else:
                    result["tray_error"] = "托盘菜单没有出现"
                subprocess.run(["xdotool", "key", "Escape"], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                time.sleep(0.3)

        # 候选窗：输入 nihao，等待候选出来；最多重试 3 次。
        app = subprocess.Popen([sys.executable, "-c", APP_CODE], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=(work / "app.log").open("w"),
                               text=True, bufsize=1, env=env)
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
        cand_geom = None
        full = args.out / "candidate-full.png"
        for attempt in range(3):
            subprocess.run(["xdotool", "key", "Escape"], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay",
                            str(args.type_delay), "nihao"], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
            time.sleep(0.9)
            cand_geom = geom_for(windows(env), "Fcitx5 Input Window")
            if cand_geom and cand_geom[0] > 1 and cand_geom[1] > 1:
                break
            time.sleep(0.4)
        if not cand_geom:
            raise RuntimeError("候选窗没有出现")
        subprocess.run(["import", "-window", "root", str(full)], env=env, timeout=10)
        cand_crop = args.out / "candidate.png"
        cand_meta = crop(full, cand_crop, cand_geom, (sw, sh))
        result["candidate"] = {"full": str(full), "crop": str(cand_crop),
                               **cand_meta, "text": "nihao"}
        result["fcitx_log"] = str(fcitx_log)
        (args.out / "meta.json").write_text(
            json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0 if "tray_error" not in result else 3
    finally:
        for p in (app, fcitx, tray, xvfb):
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
