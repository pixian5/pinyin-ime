#!/usr/bin/env python3
"""v0.9.235 真实应用矩阵：在已启动的 Xvfb+fcitx5 会话内逐客户端验收。

验收项：预编辑/上屏、候选翻页、停手 50ms 刷新、光标跟随（<=4px）。
只做黑盒观测，不改输入核心算法。
"""
import json, os, subprocess, sys, time, hashlib
from pathlib import Path

LAG = os.environ.get("PINYINIME_PROFILE_INPUT_LAG", "/tmp/real_app_lag.tsv")
DISPLAY = os.environ.get("DISPLAY", ":310")
ENV = dict(os.environ, DISPLAY=DISPLAY)

APPS = [
    # name, argv, window title, click(x,y), startup seconds, settle
    ("gtk3-gedit", ["gedit"], "Untitled Document 1 - gedit", (300, 200), 8),
    ("gtk4-demo", ["gtk4-demo", "--run=textview"], "Multiple Views", (150, 150), 8),
    ("qt5-textedit", ["python3", "/tmp/qt5_textedit.py"], "Qt5 Editor", (300, 200), 3),
    ("x11-nedit", ["nedit"], "Untitled", (300, 200), 5),
]

def sh(args, timeout=15):
    try:
        return subprocess.run(args, env=ENV, capture_output=True, text=True,
                              timeout=timeout).stdout.strip()
    except Exception:
        return ""

def windows():
    out = sh(["bash", "-lc", "for id in $(xdotool search --name '.' 2>/dev/null); do "
              "echo \"$id|$(xdotool getwindowname $id 2>/dev/null)|\""
              "$(xdotool getwindowgeometry --shell $id 2>/dev/null | tr '\\n' ' ')\"; done"])
    res = []
    for line in out.splitlines():
        p = line.split("|")
        if len(p) < 3: continue
        wid, name, geo = p[0], p[1], p[2]
        vals = dict(x.split("=") for x in geo.split() if "=" in x)
        try:
            w, h = int(vals["WIDTH"]), int(vals["HEIGHT"])
        except Exception:
            continue
        if w <= 2 or h <= 2: continue
        res.append({"id": wid, "name": name, "x": int(vals["X"]), "y": int(vals["Y"]), "w": w, "h": h})
    return res

def find(name):
    # 直接让 xdotool 按标题过滤，避免窗口名/几何解析差异。
    ids = sh(["xdotool", "search", "--onlyvisible", "--name", name]).splitlines()
    best = None
    for wid in reversed(ids):
        geo = sh(["xdotool", "getwindowgeometry", "--shell", wid])
        vals = dict(x.split("=") for x in geo.split() if "=" in x)
        try:
            w, h = int(vals["WIDTH"]), int(vals["HEIGHT"])
        except Exception:
            continue
        if w <= 2 or h <= 2: continue
        cand = {"id": wid, "name": name, "x": int(vals["X"]), "y": int(vals["Y"]), "w": w, "h": h}
        if best is None or w * h > best["w"] * best["h"]: best = cand
    return best

def popup():
    return find("Fcitx5 Input Window")

def clicks(wid, x, y):
    sh(["xdotool", "windowfocus", wid])
    time.sleep(0.3)
    sh(["xdotool", "mousemove", "--window", wid, str(x), str(y), "click", "1"])
    time.sleep(0.4)

def key(*keys):
    for k in keys:
        sh(["xdotool", "key", "--clearmodifiers", k])
        time.sleep(0.05)

def typ(text, delay=30):
    subprocess.run(["xdotool", "type", "--delay", str(delay), text], env=ENV, timeout=30)

def lines(tag=None):
    if not Path(LAG).exists(): return []
    out = []
    for ln in Path(LAG).read_text(errors="ignore").splitlines():
        p = ln.split("\t")
        if p and (tag is None or p[0] == tag): out.append(p)
    return out

def last_rect():
    r = lines("client_rect")
    if not r: return None
    p = r[-1]
    packed = int(p[3]); return (int(p[1]), int(p[2]), packed >> 16, packed & 0xffff)

def last_preedit():
    r = lines("client_preedit")
    return tuple(map(int, r[-1][1:4])) if r else None

def clipboard():
    return sh(["xclip", "-selection", "clipboard", "-o"], 5)

def run_app(name, argv, title, click, startup):
    result = {"app": name, "pass": False, "checks": {}, "reasons": []}
    Path(LAG).write_text("")
    proc = subprocess.Popen(argv, env=ENV, stdout=open(f"/tmp/{name}.log", "w"),
                            stderr=subprocess.STDOUT)
    try:
        w = None
        for _ in range(int(startup * 5)):
            w = find(title); time.sleep(0.2)
            if w: break
        if not w:
            result["reasons"].append(f"窗口未出现: {title}")
            result["debug"] = {"display": ENV.get("DISPLAY"), "xwin": sh(["xdotool","search","--name","."]).splitlines(), "xdpy": sh(["xdpyinfo"]).splitlines()[:1], "log": Path(f"/tmp/{name}.log").read_text(errors="ignore")[-300:]}
            return result
        clicks(w["id"], *click)
        key("ctrl+a", "BackSpace")
        typ("nihao")
        time.sleep(0.7)

        # 1) 预编辑 + 候选窗 + 光标跟随
        pre = last_preedit(); rect = last_rect(); pop = popup()
        result["preedit"] = pre
        result["rect"] = rect
        result["popup"] = pop
        if not pre or pre[0] <= 0:
            result["reasons"].append("预编辑未出现")
        if not pop:
            result["reasons"].append("候选窗未出现")
        dx = dy = None
        if rect and pop:
            dx = abs(pop["x"] - rect[0])
            dy = abs(pop["y"] - (rect[1] + rect[3]))
            result["cursor_dx"], result["cursor_dy"] = dx, dy
            if dx > 4 or dy > 4:
                result["reasons"].append(f"光标偏差 {dx}x{dy}px > 4px")
        else:
            result["reasons"].append("缺少光标矩形/候选窗")

        # 2) 上屏
        key("space"); time.sleep(0.3)
        key("ctrl+a", "ctrl+c"); time.sleep(0.3)
        clip = clipboard()
        result["commit"] = clip[:80]
        if "你好" not in clip:
            result["reasons"].append("上屏文本不是 你好")
        key("ctrl+a", "BackSpace"); time.sleep(0.2)

        # 3) 翻页（shi -> Page_Down，用候选窗截图哈希判定）
        typ("shi"); time.sleep(0.7)
        pop0 = popup()
        shot0 = shot1 = ""
        if pop0:
            subprocess.run(["import", "-window", pop0["id"], "/tmp/page0.png"], env=ENV)
            shot0 = hashlib.sha256(Path("/tmp/page0.png").read_bytes()).hexdigest() if Path("/tmp/page0.png").exists() else ""
        key("Page_Down"); time.sleep(0.7)
        pop1 = popup()
        if pop1:
            subprocess.run(["import", "-window", pop1["id"], "/tmp/page1.png"], env=ENV)
            shot1 = hashlib.sha256(Path("/tmp/page1.png").read_bytes()).hexdigest() if Path("/tmp/page1.png").exists() else ""
        result["page"] = {"before": shot0[:12], "after": shot1[:12], "preedit": [last_preedit()]}
        if not (shot0 and shot1 and shot0 != shot1):
            result["reasons"].append("候选翻页未生效")
        key("Escape"); time.sleep(0.2)
        key("ctrl+a", "BackSpace"); time.sleep(0.2)

        # 4) 停手 50ms 内刷新（30+ 字母触发 long mode）
        long_text = "jintiantianqibucuowomenyiqichuquwanba"
        last_key_ms = 0.0
        for ch in long_text:
            subprocess.run(["xdotool", "type", "--delay", "0", ch], env=ENV, timeout=10)
            last_key_ms = time.time() * 1000.0
        end_ms = last_key_ms
        time.sleep(0.6)
        ats = [float(p[1]) for p in lines("long_ui_at")]
        uis = [float(p[1]) for p in lines("long_ui")]
        result["idle"] = {"end_ms": round(end_ms, 1), "last_at": round(ats[-1], 1) if ats else None,
                          "last_ui_ms": round(uis[-1], 2) if uis else None}
        if not ats:
            result["reasons"].append("无 long_ui_at（未进入长句模式）")
        else:
            delta = ats[-1] - end_ms
            result["idle"]["delta_ms"] = round(delta, 2)
            if not (-30 <= delta <= 50):
                result["reasons"].append(f"停手刷新 {delta:.1f}ms 不在 50ms 内")
        key("Escape"); key("ctrl+a", "BackSpace")

        result["pass"] = not result["reasons"]
        return result
    finally:
        try: proc.terminate()
        except Exception: pass
        time.sleep(0.4)

def start_session():
    global DISPLAY
    home = ENV.get("HOME", "/tmp/ram_home")
    cfg = Path(home) / ".config/fcitx5"
    cfg.mkdir(parents=True, exist_ok=True)
    (cfg / "profile").write_text("[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n"
                                 "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n[GroupOrder]\n0=Default\n")
    r, w = os.pipe()
    xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(w), "-screen", "0", "1280x800x24",
                             "-ac", "-nolisten", "tcp"], env=ENV, pass_fds=(w,),
                            stdout=open("/tmp/ram_xvfb.log", "w"), stderr=subprocess.STDOUT)
    os.close(w)
    num = os.read(r, 16).decode().strip()
    os.close(r)
    if not num:
        raise RuntimeError("Xvfb 未返回 display")
    DISPLAY = f":{num}"
    ENV["DISPLAY"] = DISPLAY
    os.environ["DISPLAY"] = DISPLAY
    openbox = subprocess.Popen(["openbox"], env=ENV, stdout=open("/tmp/ram_openbox.log", "w"),
                               stderr=subprocess.STDOUT)
    time.sleep(1)
    subprocess.Popen(["fcitx5", "-D", "--verbose", "default=5"], env=ENV,
                     stdout=open("/tmp/ram_fcitx.log", "w"), stderr=subprocess.STDOUT)
    for _ in range(100):
        try:
            if "Loaded addon pinyinime" in Path("/tmp/ram_fcitx.log").read_text(errors="ignore"): break
        except FileNotFoundError: pass
        time.sleep(0.2)
    print(json.dumps({"display": DISPLAY}), flush=True)
    return xvfb, openbox

def main():
    Path("/tmp/qt5_textedit.py").write_text(
        "from PyQt5.QtWidgets import QApplication,QTextEdit\n"
        "app=QApplication([]); w=QTextEdit(); w.setWindowTitle('Qt5 Editor'); "
        "w.resize(600,420); w.show(); app.exec_()\n")
    xvfb, openbox = start_session()
    rows = []
    try:
        for name, argv, title, click, startup in APPS:
            rows.append(run_app(name, argv, title, click, startup))
            print(json.dumps(rows[-1], ensure_ascii=False))
    finally:
        for p in (openbox, xvfb):
            try: p.terminate()
            except Exception: pass
    passed = sum(1 for r in rows if r["pass"])
    out = {"passed": passed, "total": len(rows), "rows": rows}
    print(json.dumps(out, ensure_ascii=False))
    Path("/tmp/real_app_matrix.json").write_text(json.dumps(out, ensure_ascii=False, indent=2))
    return 0

if __name__ == "__main__":
    sys.exit(main())
