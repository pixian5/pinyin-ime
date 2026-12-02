#!/usr/bin/env python3
"""v0.9.238 真实应用矩阵：在 Xvfb + openbox + fcitx5 下逐客户端验收。

覆盖 7 个真实客户端：GTK3(gedit)、GTK4(gtk4-demo)、Qt5(PyQt5)、
Qt5 终端(qterminal)、X11 原生(nedit)、X11 原生(xterm)、Electron(VS Code)。
每项验证：预编辑/上屏、候选翻页、停手 50ms 内刷新、光标偏差 <=4px。

环境能力（/proc、/dev/pts、/dev/tty）缺失时先尝试挂载；仍缺失则明确
输出 SKIP 原因并以 2 退出，禁止静默跳过。推荐用
scripts/run_real_app_matrix_proot.sh 在宿主机上运行（proot 5.5 + script
提供 /proc、/dev/pts、/dev/tty）。
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

LAG = os.environ.get("PINYINIME_PROFILE_INPUT_LAG", "/tmp/real_app_lag.tsv")
DISPLAY = None
FCITX = None
ENV = dict(os.environ)
NEDIT_SHIM = Path("/tmp/neditshim.so")
ICON_THEME = Path("/usr/share/icons/hicolor")
ICON_CACHE = ICON_THEME / "icon-theme.cache"


def prepare_icon_cache():
    """预生成 hicolor 图标缓存，避免 qterminal 首启扫描整套图标。

    只改测试机的系统缓存，不改输入法；命令缺失或失败时返回 ok=False，
    矩阵仍会继续，但会在结果里记录原因，避免把环境问题当成通过。
    """
    before = ICON_CACHE.stat().st_size if ICON_CACHE.exists() else 0
    if not os.access(ICON_THEME, os.W_OK):
        if ICON_CACHE.exists():
            return {"ok": True, "ms": 0.0, "cache_bytes_before": before,
                    "cache_bytes_after": before,
                    "note": "cache 已存在；proot 只读，重生成由宿主入口完成"}
        return {"ok": False, "ms": 0.0, "cache_bytes_before": 0,
                "cache_bytes_after": 0,
                "error": "hicolor 只读且无 icon-theme.cache；请用宿主入口预生成"}
    t0 = time.time()
    try:
        p = subprocess.run(["gtk-update-icon-cache", "-f", "-t", str(ICON_THEME)],
                           capture_output=True, text=True, timeout=30)
        ok = p.returncode == 0
        err = (p.stderr or p.stdout).strip()[-300:]
    except Exception as exc:
        ok = False
        err = str(exc)[-300:]
    after = ICON_CACHE.stat().st_size if ICON_CACHE.exists() else 0
    return {"ok": ok, "ms": round((time.time() - t0) * 1000.0, 1),
            "cache_bytes_before": before, "cache_bytes_after": after,
            "error": "" if ok else err}


def ensure_nedit_shim():
    """编译 NEdit 5.7 lastActionHook 兼容 shim（见 nedit_xim_shim.c）。"""
    src = Path(__file__).with_name("nedit_xim_shim.c")
    if not src.exists():
        return False
    if NEDIT_SHIM.exists() and NEDIT_SHIM.stat().st_mtime >= src.stat().st_mtime:
        return True
    p = subprocess.run(["gcc", "-shared", "-fPIC", "-O2", "-o", str(NEDIT_SHIM),
                        str(src), "-ldl"], capture_output=True, text=True)
    if p.returncode != 0:
        log(json.dumps({"nedit_shim_build_error": p.stderr[-500:]}, ensure_ascii=False))
        return False
    return True

# name, argv, window title, click(x,y), startup seconds, commit kind, commit file
APPS = [
    ("gtk3-gedit", ["gedit"], "Untitled Document 1 - gedit", (300, 200), 8,
     "clipboard", None),
    ("gtk4-demo", ["gtk4-demo", "--run=textview"], "Multiple Views", (150, 150), 8,
     "clipboard", None),
    ("qt5-textedit", ["python3", "/tmp/qt5_textedit.py"], "Qt5 Editor", (300, 200), 4,
     "clipboard", None),
    # qterminal 首次启动会扫描整套 hicolor 图标，Xvfb 下约 20-25s 才映射
    # 终端窗口；1x1 的 "qterminal" 是隐藏父窗口，真正可输入的是 "Shell No. 1"。
    ("qt5-qterminal", ["qterminal", "-e",
                       "sh -c 'tee /tmp/qterminal_commit.txt; sleep 300'"],
     "Shell No. 1", (100, 50), 60, "terminal", "/tmp/qterminal_commit.txt"),
    ("x11-nedit", ["nedit", "/tmp/neditcommit"], "neditcommit", (300, 200), 6,
     "save_direct", "/tmp/neditcommit"),
    # cat 收到 EOF 后 sh 退出会连带销毁 xterm 窗口；后续长句测试就无窗可测。
    # 让 shell 在 cat 之后继续 sleep，窗口保持到测试结束。
    ("x11-xterm", ["xterm", "-T", "xterm", "-e", "sh", "-c",
                   "cat > /tmp/xterm_commit.txt; sleep 300"], "xterm", (100, 50), 5,
     "terminal", "/tmp/xterm_commit.txt"),
    ("electron-vscode", ["/usr/share/code/code", "--no-sandbox", "--disable-gpu",
                         "--gtk-im-module=fcitx",
                         "--disable-extensions", "--disable-dev-shm-usage",
                         "--user-data-dir=/tmp/vscode-data",
                         "/tmp/vscode_commit.txt"],
     "Visual Studio Code", (600, 300), 60, "save_vscode",
     "/tmp/vscode_commit.txt"),
]


def sh(args, timeout=15):
    try:
        return subprocess.run(args, env=ENV, capture_output=True, text=True,
                              timeout=timeout).stdout.strip()
    except Exception:
        return ""


def log(msg):
    print(msg, flush=True)


def has_proc():
    return Path("/proc/self/status").exists()


def has_pty():
    try:
        master, slave = os.openpty()
        os.close(master)
        os.close(slave)
        return True
    except Exception:
        return False


def has_tty():
    try:
        fd = os.open("/dev/tty", os.O_RDWR)
        os.close(fd)
        return True
    except Exception:
        return False


def try_mount(kind, target):
    if os.geteuid() != 0:
        return False
    os.makedirs(target, exist_ok=True)
    args = ["mount", "-t", "proc", "proc", target] if kind == "proc" else \
        ["mount", "-t", "devpts", "devpts", target]
    try:
        return subprocess.run(args, capture_output=True, timeout=5).returncode == 0
    except Exception:
        return False


def ensure_capabilities():
    """检查/尝试补齐 /proc、/dev/pts、/dev/tty；失败返回明确原因。"""
    if not has_proc():
        try_mount("proc", "/proc")
    if not has_pty():
        try_mount("devpts", "/dev/pts")
        try_mount("devpts", "/dev/pts")
    caps = {"proc": has_proc(), "pts": has_pty(), "tty": has_tty()}
    missing = [k for k, v in caps.items() if not v]
    if missing:
        print("SKIP: 缺少环境能力 %s（chroot 无 /proc、/dev/pts、/dev/tty 时请用 "
              "scripts/run_real_app_matrix_proot.sh 在宿主机运行，"
              "proot 5.5 会绑定这三项）" % ",".join(missing), flush=True)
    return caps


def find(name):
    ids = sh(["xdotool", "search", "--onlyvisible", "--name", name]).splitlines()
    best = None
    for wid in reversed(ids):
        geo = sh(["xdotool", "getwindowgeometry", "--shell", wid])
        vals = dict(x.split("=") for x in geo.split() if "=" in x)
        try:
            w, h = int(vals["WIDTH"]), int(vals["HEIGHT"])
        except Exception:
            continue
        if w <= 2 or h <= 2:
            continue
        cand = {"id": wid, "name": name, "x": int(vals["X"]),
                "y": int(vals["Y"]), "w": w, "h": h}
        if best is None or w * h > best["w"] * best["h"]:
            best = cand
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
    subprocess.run(["xdotool", "type", "--delay", str(delay), text],
                   env=ENV, timeout=30)


def lines(tag=None):
    if not Path(LAG).exists():
        return []
    out = []
    for ln in Path(LAG).read_text(errors="ignore").splitlines():
        p = ln.split("\t")
        if p and (tag is None or p[0] == tag):
            out.append(p)
    return out


def last_rect():
    r = lines("client_rect")
    if not r:
        return None
    p = r[-1]
    packed = int(p[3])
    return (int(p[1]), int(p[2]), packed >> 16, packed & 0xffff)


def last_preedit():
    r = lines("client_preedit")
    return tuple(map(int, r[-1][1:4])) if r else None


def screen_hash(wid):
    """对候选窗做 XWD 截屏哈希，用于不依赖 addon 的停手刷新测量。"""
    import hashlib
    p = subprocess.run(["xwd", "-id", str(wid), "-silent"], env=ENV,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3)
    return hashlib.sha256(p.stdout).hexdigest()


def clipboard():
    a = sh(["xclip", "-selection", "clipboard", "-o"], 5)
    b = sh(["xclip", "-selection", "primary", "-o"], 5)
    return a if a else b


def read_commit(path):
    try:
        return Path(path).read_text(errors="ignore")
    except Exception:
        return ""


def clear_text(kind):
    if kind == "terminal":
        key("ctrl+u")
    else:
        key("ctrl+a", "BackSpace")


def wait_window(name, seconds):
    for _ in range(int(seconds * 5)):
        w = find(name)
        if w:
            return w
        time.sleep(0.2)
    return None


def window_stddev(wid):
    """截取窗口并返回灰度标准差；全黑/未绘制窗口接近 0。"""
    shot = "/tmp/vscode_ready.png"
    try:
        p = subprocess.run(["import", "-window", str(wid), shot], env=ENV,
                           capture_output=True, timeout=4)
        if p.returncode != 0 or not Path(shot).exists():
            return None
        q = subprocess.run(["identify", "-format", "%[fx:standard_deviation]", shot],
                           env=ENV, capture_output=True, text=True, timeout=3)
        return float(q.stdout.strip()) if q.returncode == 0 else None
    except Exception:
        return None


def wait_vscode_workbench(wid, seconds=90):
    """轮询 VS Code 工作台绘制的可见信号，替代固定 45+12s 死等。

    以窗口灰度标准差作为“已绘制”信号：Chromium 首帧前是纯黑，标准差≈0；
    工作台出现后菜单/侧栏/编辑区带来明显方差。窗口存在但超时仍未绘制，
    与“窗口根本没出现”分开记录，避免把 addon 问题误判成启动问题。
    """
    t0 = time.time()
    samples = []
    for _ in range(int(seconds * 2)):
        sd = window_stddev(wid)
        if sd is not None:
            samples.append(round(sd, 4))
            if sd >= 0.015:
                return {"ready": True,
                        "ms": round((time.time() - t0) * 1000.0, 1),
                        "stddev": round(sd, 4), "samples": samples[-5:]}
        time.sleep(0.5)
    return {"ready": False, "ms": round((time.time() - t0) * 1000.0, 1),
            "stddev": samples[-1] if samples else None, "samples": samples[-5:]}


def save_nedit(path):
    """NEdit Save As 对话框：目录字段 + New File Name，回车保存。"""
    key("ctrl+s")
    d = wait_window("Save File As", 5)
    if not d:
        log(json.dumps({"save_nedit": "no dialog"}, ensure_ascii=False))
        return ""
    log(json.dumps({"save_dialog": d}, ensure_ascii=False))
    sh(["xdotool", "windowfocus", d["id"]])
    time.sleep(0.2)
    w, h = d["w"], d["h"]
    # 目录字段（Motif 文本框不支持 Ctrl+A 全选，用 Home/Shift+End）
    sh(["xdotool", "mousemove", "--window", d["id"],
        str(int(w * 0.6)), str(int(h * 0.09)), "click", "1"])
    time.sleep(0.2)
    key("Home", "shift+End")
    typ("/tmp")
    key("Return")
    time.sleep(0.8)
    # New File Name 字段
    sh(["xdotool", "mousemove", "--window", d["id"],
        str(int(w * 0.6)), str(int(h * 0.785)), "click", "1"])
    time.sleep(0.2)
    key("Home", "shift+End")
    typ(Path(path).name)
    # Motif 对话框：从文件名框 Tab 到 OK 再回车；直接回车在部分焦点状态下
    # 只会留在对话框里。
    key("Tab", "Return")
    time.sleep(1.2)
    if not Path(path).exists():
        # Motif 对话框的 OK 按钮是 227x27 行里的第一个 53x27 子窗口；
        # 某些焦点状态下回车不触发默认按钮，直接点它的屏幕坐标。
        tree = sh(["xwininfo", "-id", d["id"], "-tree"])
        log(json.dumps({"save_tree": tree[-800:]}, ensure_ascii=False))
        # 对话框截图高 482（含约 50px 标题栏），客户区高 432；
        # OK 在客户区约 (w*0.07, h*0.907)。
        x = int(w * 0.07)
        y = int(h * 0.907)
        log(json.dumps({"save_click_ok": [x, y]}, ensure_ascii=False))
        sh(["xdotool", "mousemove", "--window", d["id"], str(x), str(y), "click", "1"])
        time.sleep(1.2)
    subprocess.run(["import", "-window", d["id"], "/tmp/nedit_dialog_after.png"], env=ENV)
    # 若出现覆盖确认，默认 OK
    ow = find("Overwrite")
    if ow:
        key("Return")
        time.sleep(0.6)
    return read_commit(path)


def start_fcitx():
    global FCITX
    Path("/tmp/ram_fcitx.log").write_text("")
    ENV.setdefault("XDG_RUNTIME_DIR", "/tmp/ram_home/run")
    FCITX = subprocess.Popen(["fcitx5", "--verbose", "default=5"], env=ENV,
                             stdout=open("/tmp/ram_fcitx.log", "w"),
                             stderr=subprocess.STDOUT)
    for _ in range(100):
        try:
            if "Loaded addon pinyinime" in Path("/tmp/ram_fcitx.log").read_text(errors="ignore"):
                return
        except FileNotFoundError:
            pass
        time.sleep(0.2)


def ensure_fcitx():
    if FCITX is None or FCITX.poll() is not None:
        log(json.dumps({"fcitx": "restart"}, ensure_ascii=False))
        start_fcitx()


def start_session():
    global DISPLAY
    home = ENV.get("HOME", "/tmp/ram_home")
    cfg = Path(home) / ".config/fcitx5"
    cfg.mkdir(parents=True, exist_ok=True)
    (cfg / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n"
        "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n[GroupOrder]\n0=Default\n")
    xvfb = None
    for num in range(120, 160):
        if Path(f"/tmp/.X11-unix/X{num}").exists():
            continue
        p = subprocess.Popen(["Xvfb", f":{num}", "-screen", "0", "1280x800x24",
                              "-ac", "-nolisten", "tcp"], env=ENV,
                             stdout=open("/tmp/ram_xvfb.log", "w"),
                             stderr=subprocess.STDOUT)
        for _ in range(40):
            if Path(f"/tmp/.X11-unix/X{num}").exists():
                break
            if p.poll() is not None:
                break
            time.sleep(0.1)
        if Path(f"/tmp/.X11-unix/X{num}").exists():
            DISPLAY = f":{num}"
            xvfb = p
            break
        p.terminate()
    if not xvfb:
        raise RuntimeError("Xvfb 启动失败")
    ENV["DISPLAY"] = DISPLAY
    os.environ["DISPLAY"] = DISPLAY
    openbox = subprocess.Popen(["openbox"], env=ENV,
                               stdout=open("/tmp/ram_openbox.log", "w"),
                               stderr=subprocess.STDOUT)
    time.sleep(1)
    start_fcitx()
    log(json.dumps({"display": DISPLAY}, ensure_ascii=False))
    return xvfb, openbox


def prep_app(app):
    name, argv, title, click, startup, kind, commit_file = app
    if commit_file:
        try:
            Path(commit_file).unlink()
        except FileNotFoundError:
            pass
    if name == "electron-vscode":
        shutil.rmtree("/tmp/vscode-data", ignore_errors=True)
        Path(commit_file).parent.mkdir(parents=True, exist_ok=True)
        Path(commit_file).write_text("")
    elif name == "x11-nedit":
        # NEdit 打开已存在文件时 Ctrl+S 才会直接保存；若文件不存在，
        # Ctrl+S 会弹 Save As 对话框，保存路径填错就会误判 commit 为空。
        Path(commit_file).write_text("")
    return argv


def app_env(app):
    env = dict(ENV)
    if app[0] == "electron-vscode":
        env["LD_LIBRARY_PATH"] = "/usr/share/code"
    if app[0] == "x11-nedit":
        # NEdit 5.7 的 lastActionHook 会对 self_insert 再调用一次
        # XmImMbLookupString，把 XIM commit 提前消费掉；跳过这个 hook 即可。
        if ensure_nedit_shim():
            env["LD_PRELOAD"] = str(NEDIT_SHIM)
            env["NEDIT_SHIM_SKIP"] = "1"
    return env


def run_app(app):
    name, argv, title, click, startup, kind, commit_file = app
    result = {"app": name, "pass": False, "checks": {}, "reasons": []}
    started = time.time()
    Path(LAG).write_text("")
    ensure_fcitx()
    argv = prep_app(app)
    try:
        proc = subprocess.Popen(argv, env=app_env(app),
                                stdout=open(f"/tmp/{name}.log", "w"),
                                stderr=subprocess.STDOUT)
    except Exception as exc:
        result["diagnosis"] = "window_not_found"
        result["reasons"].append(f"进程启动失败: {exc}")
        return result
    try:
        w = wait_window(title, startup)
        result["timings"] = {"window_ms": round((time.time() - started) * 1000.0, 1)}
        if not w:
            result["diagnosis"] = "window_not_found"
            result["reasons"].append(f"窗口未出现: {title}")
            result["debug"] = {
                "display": ENV.get("DISPLAY"),
                "xwin": sh(["xdotool", "search", "--name", "."]).splitlines(),
                "log": Path(f"/tmp/{name}.log").read_text(errors="ignore")[-500:],
            }
            return result
        if name == "electron-vscode":
            ready = wait_vscode_workbench(w["id"])
            result["timings"]["workbench_ms"] = ready["ms"]
            result["vscode_workbench"] = ready
            if not ready["ready"]:
                result["diagnosis"] = "vscode_workbench_not_ready"
                result["reasons"].append(
                    "VS Code 窗口已出现但工作台未就绪（未绘制，stddev=%s）"
                    % ready.get("stddev"))
                return result
        clicks(w["id"], *click)
        clear_text(kind)

        # 1) 预编辑 + 光标跟随
        typ("nihao")
        time.sleep(0.7)
        pre = last_preedit()
        rect = last_rect()
        pop = popup()
        result.update({"preedit": pre, "rect": rect, "popup": pop})
        checks = {}
        checks["preedit"] = bool(pre and pre[0] > 0 and pop)
        if not checks["preedit"]:
            if name == "electron-vscode":
                result["diagnosis"] = "addon_client_preedit_missing"
                result["reasons"].append(
                    "addon 没收到 client_preedit（VS Code 工作台已就绪）")
            else:
                result["reasons"].append("预编辑/候选窗未出现")
        if rect and pop:
            dx = abs(pop["x"] - rect[0])
            dy = abs(pop["y"] - (rect[1] + rect[3]))
            result["cursor_dx"], result["cursor_dy"] = dx, dy
            checks["cursor"] = dx <= 4 and dy <= 4
            if not checks["cursor"]:
                result["reasons"].append(f"光标偏差 {dx}x{dy}px > 4px")
        else:
            checks["cursor"] = False
            result["reasons"].append("缺少光标矩形/候选窗")

        # 2) 翻页（shi -> Page_Down，候选窗截图哈希变化）
        key("Escape")
        clear_text(kind)
        typ("shi")
        time.sleep(0.7)
        pop0 = popup()
        shot0 = shot1 = ""
        if pop0:
            subprocess.run(["import", "-window", pop0["id"], "/tmp/page0.png"], env=ENV)
            shot0 = hashlib.sha256(Path("/tmp/page0.png").read_bytes()).hexdigest() \
                if Path("/tmp/page0.png").exists() else ""
        key("Page_Down")
        time.sleep(0.7)
        pop1 = popup()
        if pop1:
            subprocess.run(["import", "-window", pop1["id"], "/tmp/page1.png"], env=ENV)
            shot1 = hashlib.sha256(Path("/tmp/page1.png").read_bytes()).hexdigest() \
                if Path("/tmp/page1.png").exists() else ""
        checks["page"] = bool(shot0 and shot1 and shot0 != shot1)
        result["page"] = {"before": shot0[:12], "after": shot1[:12]}
        if not checks["page"]:
            result["reasons"].append("候选翻页未生效")
        key("Escape")
        clear_text(kind)

        # 3) 上屏（按客户端选择剪贴板/保存文件/终端 cat）
        commit = ""
        if kind == "clipboard":
            typ("nihao")
            key("space")
            time.sleep(0.4)
            key("ctrl+a", "ctrl+c")
            time.sleep(0.3)
            commit = clipboard()
        elif kind == "save_nedit":
            typ("nihao")
            key("space")
            time.sleep(0.4)
            commit = save_nedit(commit_file)
        elif kind == "save_direct":
            typ("nihao")
            key("space")
            time.sleep(0.6)
            key("ctrl+a", "ctrl+c")
            time.sleep(0.4)
            clip = clipboard()
            log(json.dumps({"nedit_clip": clip[-200:]}, ensure_ascii=False))
            commit = clip or read_commit(commit_file)
            key("ctrl+s")
            time.sleep(1.0)
            dlg = find("Save File As")
            log(json.dumps({"nedit_save_dialog": dlg}, ensure_ascii=False))
            if not commit:
                commit = read_commit(commit_file)
        elif kind == "save_vscode":
            typ("nihao")
            key("space")
            time.sleep(0.5)
            key("ctrl+s")
            time.sleep(1.0)
            commit = read_commit(commit_file)
        elif kind == "terminal":
            typ("nihao")
            key("space")
            time.sleep(0.4)
            key("Return")
            time.sleep(0.3)
            key("ctrl+d")
            time.sleep(0.6)
            commit = read_commit(commit_file)
        result["commit"] = commit[:120]
        checks["commit"] = "你好" in commit
        if not checks["commit"]:
            if name == "electron-vscode":
                result["diagnosis"] = result.get("diagnosis") or "vscode_commit_missing"
            result["reasons"].append("上屏文本不是 你好")
        clear_text(kind)

        # 4) 停手 50ms 内刷新（长句触发 shadow 模式；以最后一次按键为基准）
        long_text = "jintiantianqibucuowomenyiqichuquwanba"
        # 终端类 XIM 客户端对零延迟注入会丢键；按 20ms/键模拟正常打字，
        # 否则 ui_at 会停在中间某个键，误判为“候选窗不刷新”。
        subprocess.run(["xdotool", "type", "--delay", "20", long_text[:-1]],
                       env=ENV, timeout=20)
        pop_before = popup()
        hash_before = screen_hash(pop_before["id"]) if pop_before else None
        subprocess.run(["xdotool", "type", "--delay", "20", long_text[-1]],
                       env=ENV, timeout=10)
        # 以最后一键真正发送完毕为基准；xdotool 子进程启动开销不计入输入延迟。
        last_key_ms = time.time() * 1000.0
        polled_ms = None
        if hash_before:
            for _ in range(30):
                time.sleep(0.005)
                pop_now = popup()
                if pop_now and screen_hash(pop_now["id"]) != hash_before:
                    polled_ms = time.time() * 1000.0 - last_key_ms
                    break
        time.sleep(0.6)
        ats = [float(p[1]) for p in lines("long_ui_at")]
        if not ats:
            # 终端类客户端没有 longMode，退回到每次 refreshUI 的墙钟。
            ats = [float(p[1]) for p in lines("ui_at")]
        uis = [float(p[1]) for p in lines("long_ui")]
        result["idle"] = {"last_key_ms": round(last_key_ms, 1),
                          "last_at": round(max(ats), 1) if ats else None,
                          "polled_ms": round(polled_ms, 2) if polled_ms is not None else None,
                          "last_ui_ms": round(uis[-1], 2) if uis else None}
        # ui_at 是 addon 在 refreshUI 时打的墙钟，比截图哈希更直接。
        # 只有 ui_at 明显落后于最后一键（如 xterm）时才退回截图轮询。
        fresh_ui = bool(ats) and abs(max(ats) - last_key_ms) <= 1000.0
        if fresh_ui:
            delta = max(ats) - last_key_ms
            result["idle"]["delta_ms"] = round(delta, 2)
            checks["idle"] = -30.0 <= delta <= 50.0
            if not checks["idle"]:
                result["reasons"].append(f"停手刷新 {delta:.1f}ms 不在 50ms 内")
        elif polled_ms is not None:
            checks["idle"] = -30.0 <= polled_ms <= 50.0
            if not checks["idle"]:
                result["reasons"].append(f"停手刷新 {polled_ms:.1f}ms 不在 50ms 内")
        elif not ats:
            checks["idle"] = False
            result["reasons"].append("无 long_ui_at（未进入长句模式）")
        else:
            delta = max(ats) - last_key_ms
            result["idle"]["delta_ms"] = round(delta, 2)
            checks["idle"] = -30.0 <= delta <= 50.0
            if not checks["idle"]:
                result["reasons"].append(f"停手刷新 {delta:.1f}ms 不在 50ms 内")
        key("Escape")
        clear_text(kind)

        result["checks"] = checks
        result["pass"] = all(checks.values())
        return result
    finally:
        try:
            proc.terminate()
            proc.wait(timeout=3)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
        time.sleep(0.4)


def main():
    matrix_started = time.time()
    icon_cache = prepare_icon_cache()
    log(json.dumps({"icon_cache": icon_cache}, ensure_ascii=False))
    Path("/tmp/qt5_textedit.py").write_text(
        "from PyQt5.QtWidgets import QApplication,QTextEdit\n"
        "app=QApplication([]); w=QTextEdit(); w.setWindowTitle('Qt5 Editor'); "
        "w.resize(600,420); w.show(); app.exec_()\n")
    caps = ensure_capabilities()
    if not all(caps.values()):
        out = {"passed": 0, "total": len(APPS), "skipped": True,
               "duration_s": round(time.time() - matrix_started, 1),
               "icon_cache": icon_cache, "capabilities": caps,
               "reason": "missing " + ",".join(k for k, v in caps.items() if not v)}
        print(json.dumps(out, ensure_ascii=False))
        Path("/tmp/real_app_matrix.json").write_text(
            json.dumps(out, ensure_ascii=False, indent=2))
        return 2
    xvfb, openbox = start_session()
    rows = []
    only = os.environ.get("REAL_APP_FILTER", "")
    apps = [a for a in APPS if not only or a[0] in only.split(",")]
    try:
        for app in apps:
            rows.append(run_app(app))
            print(json.dumps(rows[-1], ensure_ascii=False))
    finally:
        if FCITX:
            try:
                FCITX.terminate()
            except Exception:
                pass
        for p in (openbox, xvfb):
            try:
                p.terminate()
            except Exception:
                pass
    passed = sum(1 for r in rows if r["pass"])
    out = {"passed": passed, "total": len(rows), "duration_s": round(time.time() - matrix_started, 1),
           "icon_cache": icon_cache, "capabilities": caps, "rows": rows}
    print(json.dumps(out, ensure_ascii=False))
    Path("/tmp/real_app_matrix.json").write_text(
        json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
