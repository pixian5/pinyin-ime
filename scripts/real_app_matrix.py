#!/usr/bin/env python3
"""v0.9.240 真实应用矩阵：在 Xvfb + openbox + fcitx5 下逐客户端验收。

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
import urllib.request
from pathlib import Path

LAG = os.environ.get("PINYINIME_PROFILE_INPUT_LAG", "/tmp/real_app_lag.tsv")
DISPLAY = None
FCITX = None
ENV = dict(os.environ)
NEDIT_SHIM = Path("/tmp/neditshim.so")
ICON_THEME = Path("/usr/share/icons/hicolor")
ICON_CACHE = ICON_THEME / "icon-theme.cache"
# 故障注入只用于测试矩阵自身：window_not_found / workbench_not_ready。
# 不设该变量时行为与正常矩阵完全一致。
FAULT = os.environ.get("REAL_APP_FAULT", "").strip()
FAULT_STARTUP = float(os.environ.get("REAL_APP_FAULT_STARTUP", "2") or 2)
FAULT_READY_TIMEOUT = float(os.environ.get("REAL_APP_READY_TIMEOUT", "90") or 90)
# v0.9.240：VS Code 主路径改为 CDP DOM 就绪；像素启发式只作兜底。
VSCODE_CDP_PORT = int(os.environ.get("VSCODE_CDP_PORT", "0") or 0)
VSCODE_DATA_DIR = os.environ.get("VSCODE_DATA_DIR", "/tmp/vscode-data")
VSCODE_THEME = os.environ.get("VSCODE_THEME", "").strip()
VSCODE_SCALE = os.environ.get("VSCODE_SCALE", "").strip()
READY_ONLY = os.environ.get("REAL_APP_READY_ONLY", "") == "1"
# AT-SPI 只读探针；超时/失败回退像素，不把 pixel 冒充 at-spi。
AT_SPI_TIMEOUT = float(os.environ.get("AT_SPI_TIMEOUT", "5.0") or 5.0)


def prepare_icon_cache():
    """预生成 hicolor 图标缓存，避免 qterminal 首启扫描整套图标。

    只改测试机的系统缓存，不改输入法；命令缺失或失败时返回 ok=False，
    矩阵仍会继续，但会在结果里记录原因，避免把环境问题当成通过。
    """
    before = ICON_CACHE.stat().st_size if ICON_CACHE.exists() else 0
    # 宿主入口/CI 镜像已生成好缓存时直接复用；不要因为当前用户可写就重扫
    # 整套主题，否则矩阵每轮都多花一次全量扫描。
    if before > 0:
        return {"ok": True, "ms": 0.0, "cache_bytes_before": before,
                "cache_bytes_after": before,
                "note": "cache 已存在，跳过重生成"}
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
    ("electron-vscode", ["/usr/share/code/code", "--no-sandbox", "--disable-gpu",
                         "--gtk-im-module=fcitx",
                         "--disable-extensions", "--disable-dev-shm-usage",
                         f"--remote-debugging-port={VSCODE_CDP_PORT}",
                         "--remote-allow-origins=*",
                         f"--user-data-dir={VSCODE_DATA_DIR}",
                         "/tmp/vscode_commit.txt"],
     "Visual Studio Code", (600, 300), 60, "save_vscode",
     "/tmp/vscode_commit.txt"),
    ("qt5-textedit", ["python3", "/tmp/qt5_textedit.py"], "Qt5 Editor", (300, 200), 4,
     "clipboard", None),
    # qterminal 首次启动会扫描整套 hicolor 图标，Xvfb 下约 20-25s 才映射
    # 终端窗口；1x1 的 "qterminal" 是隐藏父窗口，真正可输入的是 "Shell No. 1"。
    ("gtk3-gedit", ["gedit"], "Untitled Document 1 - gedit", (300, 200), 8,
     "clipboard", None),
    ("gtk4-demo", ["gtk4-demo", "--run=textview"], "Multiple Views", (150, 150), 8,
     "clipboard", None),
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
]


def sh(args, timeout=15):
    try:
        return subprocess.run(args, env=ENV, capture_output=True, text=True,
                              timeout=timeout).stdout.strip()
    except Exception:
        return ""


def log(msg):
    print(msg, flush=True)


def mark_client_ready(result, method, ms, *, cdp_supported=False,
                      fallback=False, reason="", **extra):
    """记录每个客户端的就绪方式；回退必须显式打日志，禁止静默。

    原生 GTK/Qt/X11 客户端没有 CDP 端点，也要走这里记 pixel-fallback；
    这不是“失败”，而是把“为什么不用 CDP”落盘，便于矩阵汇总审计。
    """
    info = {"app": result.get("app"), "method": method,
            "ms": round(float(ms), 1), "cdp_supported": bool(cdp_supported),
            "fallback": bool(fallback), "reason": reason}
    info.update(extra)
    result["client_ready"] = info
    result["ready_method"] = method
    key = "client_ready_fallback" if fallback else "client_ready"
    log(json.dumps({key: info}, ensure_ascii=False))
    return info


def probe_atspi(pid, name=""):
    """调用只读 AT-SPI 探针；失败返回 ready=False，不抛异常拖垮矩阵。"""
    helper = Path(__file__).with_name("atspi_client_ready.py")
    if not helper.exists():
        return {"ready": False, "method": "at-spi",
                "error": "缺探针脚本: %s" % helper, "ms": 0.0}
    last = {"ready": False, "method": "at-spi",
            "error": "未执行探针", "ms": 0.0}
    attempts = 2 if name == "qt5-qterminal" else 1
    for _ in range(attempts):
        try:
            p = subprocess.run(
                [sys.executable, str(helper), "--pid", str(pid),
                 "--timeout", str(AT_SPI_TIMEOUT), "--name", name],
                env=ENV, capture_output=True, text=True,
                timeout=AT_SPI_TIMEOUT + 3.0)
            line = (p.stdout or "").strip().splitlines()
            if not line:
                last = {"ready": False, "method": "at-spi",
                        "error": "探针无输出: " + (p.stderr or "")[-300:],
                        "ms": 0.0}
            else:
                last = json.loads(line[-1])
        except Exception as exc:
            last = {"ready": False, "method": "at-spi",
                    "error": "探针异常: %s" % exc, "ms": 0.0}
        if last.get("ready"):
            return last
    return last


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



def xtest_last_key(ch):
    """用 XTest 直接注入最后一键，避免 xdotool 进程启动污染停手计时。

    xdotool key 从 fork 到 XSync 返回约 35-65ms，Electron 上会把真实
    刷新延迟掩盖成大幅负偏差；这里在同一进程内注入并立即打时间戳。
    """
    import ctypes
    import ctypes.util

    x11 = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
    xtst = ctypes.CDLL(ctypes.util.find_library("Xtst") or "libXtst.so.6")
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XStringToKeysym.restype = ctypes.c_ulong
    x11.XStringToKeysym.argtypes = [ctypes.c_char_p]
    x11.XKeysymToKeycode.restype = ctypes.c_uint
    x11.XKeysymToKeycode.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    xtst.XTestFakeKeyEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint,
                                       ctypes.c_int, ctypes.c_ulong]
    dpy = x11.XOpenDisplay(None)
    if not dpy:
        raise RuntimeError("XOpenDisplay failed")
    code = x11.XKeysymToKeycode(dpy, x11.XStringToKeysym(ch.encode()))
    if not code:
        raise RuntimeError(f"no keycode for {ch!r}")
    xtst.XTestFakeKeyEvent(dpy, code, 1, 0)
    xtst.XTestFakeKeyEvent(dpy, code, 0, 0)
    x11.XSync(dpy, 0)
    ts = time.time() * 1000.0
    # 不关闭 display：测试进程很快退出，关闭反而可能丢掉刚排队的按键。
    return ts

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
    if p.returncode != 0 or not p.stdout:
        return ""
    return hashlib.sha256(p.stdout).hexdigest()


def window_png_hash(wid, path):
    """用 import 截候选窗并算哈希；XWD 对 override-redirect 候选窗可能失败。"""
    try:
        Path(path).unlink()
    except FileNotFoundError:
        pass
    try:
        p = subprocess.run(["import", "-window", str(wid), path], env=ENV,
                           capture_output=True, timeout=4)
        if p.returncode != 0 or not Path(path).exists() or Path(path).stat().st_size == 0:
            return ""
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except Exception:
        return ""


def clipboard():
    a = sh(["xclip", "-selection", "clipboard", "-o"], 5)
    b = sh(["xclip", "-selection", "primary", "-o"], 5)
    return a if a else b


def read_commit(path):
    try:
        return Path(path).read_text(errors="ignore")
    except Exception:
        return ""


def wait_commit(path, needle="你好", seconds=5.0):
    """异步保存的客户端（VS Code）要轮询落盘，不能用固定 sleep 判定失败。"""
    deadline = time.time() + seconds
    last = ""
    while time.time() < deadline:
        last = read_commit(path)
        if needle in last:
            return last
        time.sleep(0.2)
    return last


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


def cdp_pages(port=VSCODE_CDP_PORT, timeout=0.8):
    """读取 Chromium CDP /json/list；端口 0 时从 user-data-dir 读实际端口。"""
    if not port:
        try:
            port = int((Path(VSCODE_DATA_DIR) / "DevToolsActivePort")
                       .read_text().splitlines()[0].strip())
        except Exception as exc:
            return [], f"DevToolsActivePort 未就绪: {type(exc).__name__}: {exc}"[-300:]
    try:
        url = f"http://127.0.0.1:{port}/json/list"
        with urllib.request.urlopen(url, timeout=timeout) as r:
            pages = json.loads(r.read().decode("utf-8", "replace"))
        if not isinstance(pages, list):
            return [], f"CDP /json/list 不是数组: {type(pages).__name__}"
        return pages, ""
    except Exception as exc:
        return [], f"{type(exc).__name__}: {exc}"[-300:]


def cdp_eval(ws_url, expression, timeout=1.5):
    """最小 CDP WebSocket 调用，只用于 Runtime.evaluate。"""
    try:
        import websocket  # python3-websocket；测试镜像需预装
    except Exception as exc:
        raise RuntimeError(f"缺 python3-websocket: {exc}")
    ws = websocket.create_connection(ws_url, timeout=timeout)
    try:
        ws.send(json.dumps({
            "id": 1, "method": "Runtime.evaluate",
            "params": {"expression": expression, "returnByValue": True,
                       "awaitPromise": True},
        }))
        deadline = time.time() + timeout
        while time.time() < deadline:
            msg = json.loads(ws.recv())
            if msg.get("id") != 1:
                continue
            if "error" in msg:
                raise RuntimeError(str(msg["error"])[-300:])
            res = msg.get("result", {})
            if res.get("exceptionDetails"):
                raise RuntimeError(str(res["exceptionDetails"])[-300:])
            return res.get("result", {}).get("value")
        raise TimeoutError("CDP Runtime.evaluate 超时")
    finally:
        try:
            ws.close()
        except Exception:
            pass


def wait_vscode_cdp(seconds=30):
    """CDP DOM 就绪：.monaco-workbench 已挂载且可见。

    返回 ready/method/ms/cdp；CDP 不可用时 ready=False，由调用方回退像素。
    """
    t0 = time.time()
    try:
        import websocket  # noqa: F401
    except Exception as exc:
        return {"ready": False, "method": "cdp",
                "ms": 0.0, "error": f"缺 python3-websocket: {exc}"}
    last_error = ""
    last_targets = []
    expression = """(() => {
      const w = document.querySelector('.monaco-workbench');
      const h = w ? Math.round(w.getBoundingClientRect().height) : 0;
      return {ready: document.readyState === 'complete' && !!w && h > 100,
              state: document.readyState, workbench: !!w, height: h};
    })()"""
    while time.time() - t0 < seconds:
        pages, err = cdp_pages()
        if err:
            last_error = err
        last_targets = [{"type": p.get("type"), "title": p.get("title"),
                         "url": p.get("url")}
                        for p in pages[:5]]
        for page in pages:
            ws_url = page.get("webSocketDebuggerUrl")
            if not ws_url or page.get("type") != "page":
                continue
            title = (page.get("title") or "").lower()
            url = (page.get("url") or "").lower()
            if "vscode" not in title and "vscode_commit" not in url:
                continue
            try:
                value = cdp_eval(ws_url, expression, timeout=1.2)
                if isinstance(value, dict) and value.get("ready"):
                    return {"ready": True, "method": "cdp",
                            "ms": round((time.time() - t0) * 1000.0, 1),
                            "cdp": value, "targets": last_targets}
                last_error = f"DOM 未就绪: {value}"
            except Exception as exc:
                last_error = f"{type(exc).__name__}: {exc}"[-300:]
        time.sleep(0.25)
    return {"ready": False, "method": "cdp",
            "ms": round((time.time() - t0) * 1000.0, 1),
            "error": last_error or "CDP 无 VS Code page target",
            "targets": last_targets}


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


# v0.9.624：上一次矩阵被 Ctrl-C / 超时打断时，客户端进程会留在死掉的 DISPLAY 上
# （典型是 qterminal 的 `sh -c 'tee ...; sleep 300'`）。它们不死，下一次运行就抢 CPU，
# 甚至在别人的测试窗口上抢焦点，把干净环境跑成假红——本轮手工实验踩过两次。
#
# 判据必须「只认自己生的孩子」，不能靠命令名做子串匹配：实测把命令行里出现 qterminal 字样的
# 外层 shell 也误杀了（它的 DISPLAY 也指向已消失的 socket）。所以：
#   1) 客户端启动时统一带 MARKER_ENV=PINYIN_IME_MATRIX=1；
#   2) 只清「带这个标记」且「DISPLAY 指向已不存在的 X socket」的进程；
#   3) 永不碰自己、父进程与 init。
MARKER_ENV = b"PINYIN_IME_MATRIX=1"
ORPHAN_NAMES = ("qterminal", "xterm", "nedit", "gedit", "gtk4-demo",
                "qt5_textedit.py", "vscode", "code", "sh", "sleep")


def reap_orphan_clients():
    me = os.getpid()
    protected = {me, os.getppid(), 1}
    reaped = []
    for proc in Path("/proc").iterdir():
        if not proc.name.isdigit():
            continue
        pid = int(proc.name)
        if pid in protected:
            continue
        try:
            env = (proc / "environ").read_bytes().split(b"\0")
        except (PermissionError, FileNotFoundError, ProcessLookupError, OSError):
            continue
        if MARKER_ENV not in env:
            continue
        disp = ""
        for kv in env:
            if kv.startswith(b"DISPLAY="):
                disp = kv.split(b"=", 1)[1].decode("utf-8", "ignore")
                break
        if not disp.startswith(":"):
            continue
        if Path("/tmp/.X11-unix/X" + disp[1:].split(".")[0]).exists():
            continue
        try:
            cmdline = (proc / "cmdline").read_bytes().replace(b"\0", b" ").decode(
                "utf-8", "ignore").strip()
        except (PermissionError, FileNotFoundError, ProcessLookupError, OSError):
            cmdline = ""
        try:
            os.kill(pid, 9)
        except OSError:
            continue
        reaped.append({"pid": pid, "display": disp, "cmd": cmdline[-60:]})
    return reaped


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
        shutil.rmtree(VSCODE_DATA_DIR, ignore_errors=True)
        user = Path(VSCODE_DATA_DIR) / "User"
        user.mkdir(parents=True, exist_ok=True)
        if VSCODE_THEME or VSCODE_SCALE:
            settings = {}
            if VSCODE_THEME:
                settings["workbench.colorTheme"] = VSCODE_THEME
            if VSCODE_SCALE:
                settings["window.zoomLevel"] = int(VSCODE_SCALE)
            (user / "settings.json").write_text(
                json.dumps(settings, ensure_ascii=False, indent=2))
        Path(commit_file).parent.mkdir(parents=True, exist_ok=True)
        Path(commit_file).write_text("")
    elif name == "x11-nedit":
        # NEdit 打开已存在文件时 Ctrl+S 才会直接保存；若文件不存在，
        # Ctrl+S 会弹 Save As 对话框，保存路径填错就会误判 commit 为空。
        Path(commit_file).write_text("")
    return argv


# v0.9.623：qterminal 冷启动要 ~38s，实测根因是它在 Xvfb 里扫整套图标主题
# （/usr/share/icons 下成千上万个文件，proot 逐文件 stat 极慢），与输入法无关。
# 对照实验：把 XDG_DATA_DIRS 里的 icons 去掉后，同环境启动 38.7s -> 3.2s。
# 矩阵要验的是输入路径，不是图标主题，所以只给 qterminal 一个「无 icons 的 XDG_DATA_DIRS」，
# 其余客户端环境完全不动（避免改动它们真正依赖的主题/资源）。
QTERM_DATA = "/tmp/ram_qterm_data"


def qterm_data_dirs():
    """生成一个不含 icons 的 /usr/share 视图（符号链接其余条目），幂等。"""
    root = Path(QTERM_DATA)
    try:
        root.mkdir(parents=True, exist_ok=True)
        share = Path("/usr/share")
        for entry in share.iterdir():
            if entry.name == "icons":
                continue
            link = root / entry.name
            if not link.exists():
                link.symlink_to(entry)
    except Exception:
        return None
    return f"{QTERM_DATA}:/usr/local/share"


def app_env(app):
    env = dict(ENV)
    # 让孤儿清理只认自己生的孩子（见 reap_orphan_clients）。
    env["PINYIN_IME_MATRIX"] = "1"
    # AT-SPI 探针需要客户端把可访问树注册到会话总线。
    if app[0].startswith("gtk3-"):
        env["GTK_MODULES"] = "gail:atk-bridge"
        env["GTK_A11Y"] = "atspi"
        env["NO_AT_BRIDGE"] = "0"
    elif app[0].startswith("gtk4-"):
        env["GTK_A11Y"] = "atspi"
        env["NO_AT_BRIDGE"] = "0"
    elif app[0].startswith("qt5-"):
        env["QT_ACCESSIBILITY"] = "1"
        env["QT_LINUX_ACCESSIBILITY_ALWAYS_ON"] = "1"
        env["NO_AT_BRIDGE"] = "0"
    if app[0] == "qt5-qterminal":
        dirs = qterm_data_dirs()
        if dirs:
            env["XDG_DATA_DIRS"] = dirs
    if app[0] == "electron-vscode" and FAULT != "workbench_not_ready":
        env["LD_LIBRARY_PATH"] = "/usr/share/code"
    if app[0] == "x11-nedit":
        # NEdit 5.7 的 lastActionHook 会对 self_insert 再调用一次
        # XmImMbLookupString，把 XIM commit 提前消费掉；跳过这个 hook 即可。
        if ensure_nedit_shim():
            env["LD_PRELOAD"] = str(NEDIT_SHIM)
            env["NEDIT_SHIM_SKIP"] = "1"
    return env


def seed_stale_commit(path):
    """故障注入时故意留下“已上屏”的旧文件，验证诊断码不靠它蒙混。"""
    if not path:
        return False
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text("你好")
    return True


def fault_argv(app, argv):
    """返回故障注入用的替身进程；只改测试进程，不碰输入法。"""
    if FAULT == "window_not_found":
        return ["sh", "-c", "sleep 30"]
    if FAULT == "workbench_not_ready" and app[0] == "electron-vscode":
        # 黑底黑字 xterm：窗口能映射，但客户区标准差接近 0，模拟
        # Chromium 工作台尚未绘制的状态。
        return ["xterm", "-T", "Visual Studio Code", "-bg", "black",
                "-fg", "black", "-b", "0", "-bw", "0", "-e", "sleep 30"]
    return argv


def run_app(app):
    name, argv, title, click, startup, kind, commit_file = app
    result = {"app": name, "pass": False, "checks": {}, "reasons": []}
    started = time.time()
    Path(LAG).write_text("")
    ensure_fcitx()
    argv = prep_app(app)
    if FAULT:
        result["fault"] = FAULT
        result["stale_commit_seeded"] = seed_stale_commit(commit_file)
        result["fault_argv"] = fault_argv(app, argv)
        argv = result["fault_argv"]
        startup = min(startup, FAULT_STARTUP)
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
        if name == "qt5-qterminal":
            # qterminal 的窗口标题会先于终端控件可输入出现（冷启动约 39s）；
            # 立即点击会把 preedit 丢掉。给终端一次明确的 settle，再开始输入。
            time.sleep(2.0)
        if name != "electron-vscode":
            # X11 原生客户端没有 AT-SPI 桥接，明确记录 pixel 原因；
            # GTK/Qt 先探 AT-SPI，成功记 at-spi，失败才回退 pixel。
            if name in ("x11-nedit", "x11-xterm"):
                mark_client_ready(
                    result, "pixel-fallback",
                    result["timings"]["window_ms"], cdp_supported=False,
                    fallback=True,
                    reason="X11 client has no AT-SPI bridge")
            else:
                atspi = probe_atspi(proc.pid, name)
                if atspi.get("ready"):
                    mark_client_ready(
                        result, "at-spi", atspi.get("ms", 0.0),
                        cdp_supported=False, fallback=False,
                        reason="AT-SPI application tree ready "
                               "(pid=%s, children=%s)"
                               % (atspi.get("pid"), atspi.get("children")),
                        atspi=atspi)
                else:
                    mark_client_ready(
                        result, "pixel-fallback",
                        result["timings"]["window_ms"], cdp_supported=False,
                        fallback=True,
                        reason="AT-SPI unavailable: "
                               + (atspi.get("error") or "probe failed"))
        if name == "electron-vscode":
            result["window_name_before_workbench"] = sh(
                ["xdotool", "getwindowname", w["id"]])
            # v0.9.240：CDP DOM 主路径；像素只作兜底。故障注入的
            # workbench_not_ready 用 xterm 替身，没有 CDP，直接走像素，
            # 保持 7s 级故障样本而不是多等 30s。
            if FAULT:
                ready = wait_vscode_workbench(
                    w["id"], seconds=FAULT_READY_TIMEOUT)
                ready["method"] = "pixel"
                ready["cdp_error"] = "fault_mode"
                mark_client_ready(
                    result, "pixel-fault", ready["ms"], cdp_supported=False,
                    fallback=True, reason="fault injection: " + FAULT)
            else:
                cdp = wait_vscode_cdp(seconds=20)
                result["vscode_cdp"] = cdp
                if cdp["ready"]:
                    ready = cdp
                    mark_client_ready(
                        result, "cdp", ready["ms"], cdp_supported=True,
                        fallback=False, reason="VS Code .monaco-workbench DOM ready",
                        cdp=ready.get("cdp"))
                else:
                    log(json.dumps({"vscode_cdp_fallback": cdp},
                                   ensure_ascii=False))
                    ready = wait_vscode_workbench(w["id"], seconds=90)
                    ready["method"] = "pixel-fallback"
                    ready["cdp_error"] = cdp.get("error", "")
                    ready["cdp"] = cdp
                    mark_client_ready(
                        result, "pixel-fallback", ready["ms"],
                        cdp_supported=True, fallback=True,
                        reason="CDP unavailable: " + (cdp.get("error", "") or "unknown"),
                        cdp_error=cdp.get("error", ""))
            result["timings"]["workbench_ms"] = ready["ms"]
            result["timings"]["since_launch_ms"] = round(
                (time.time() - started) * 1000.0, 1)
            result["vscode_workbench"] = ready
            result["window_name_after_workbench"] = sh(
                ["xdotool", "getwindowname", w["id"]])
            if READY_ONLY:
                result["checks"] = {"workbench": ready["ready"]}
                result["pass"] = bool(ready["ready"])
                if not ready["ready"]:
                    result["diagnosis"] = "vscode_workbench_not_ready"
                    result["reasons"].append(
                        "CDP/像素均未就绪: %s" % ready.get("error", ""))
                return result
            if not ready["ready"]:
                result["diagnosis"] = "vscode_workbench_not_ready"
                result["reasons"].append(
                    "VS Code 窗口已出现但工作台未就绪（method=%s，stddev=%s，cdp=%s）"
                    % (ready.get("method"), ready.get("stddev"),
                       ready.get("cdp_error", "")))
                return result
        # 1) 预编辑 + 光标跟随。Electron 首次聚焦偶尔会吃掉第一轮按键；
        # 允许一次干净重试，仍然没有 client_preedit 才判失败。
        pre = rect = pop = None
        for attempt in (1, 2):
            clicks(w["id"], *click)
            clear_text(kind)
            typ("nihao")
            time.sleep(0.9)
            pre = last_preedit()
            rect = last_rect()
            pop = popup()
            if pre and pre[0] > 0 and pop:
                break
            key("Escape")
            time.sleep(0.2)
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
            shot0 = window_png_hash(pop0["id"], "/tmp/page0.png")
        key("Page_Down")
        # Page_Down 后候选窗可能很快重绘；固定在 0.7s 再截会错过。
        # 用 xwd 哈希短轮询，抓到第一次变化即通过。
        for _ in range(20):
            time.sleep(0.05)
            pop1 = popup()
            if pop1:
                h = window_png_hash(pop1["id"], "/tmp/page1.png")
                if h and h != shot0:
                    shot1 = h
                    break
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
            # 页面测试里的 Escape/翻页可能改变焦点；VS Code 的保存又是异步的。
            # 允许一次干净重试，仍然失败才判 commit_missing（不伪造“你好”）。
            for attempt in (1, 2):
                clicks(w["id"], *click)
                clear_text(kind)
                typ("nihao")
                time.sleep(0.8)
                key("space")
                time.sleep(0.5)
                key("ctrl+s")
                commit = wait_commit(commit_file, "你好", 4.0)
                if "你好" in commit:
                    break
                key("Escape")
                time.sleep(0.2)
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
        hash_before = window_png_hash(pop_before["id"], "/tmp/idle0.png") if pop_before else None
        # 最后一键用进程内 XTest 注入；时间戳在 XSync 返回后立即取，
        # 不含 xdotool 启动/退出开销，测的才是客户端刷新延迟。
        try:
            last_key_ms = xtest_last_key(long_text[-1])
        except Exception as exc:
            print(json.dumps({"xtest_fallback": str(exc)}, ensure_ascii=False))
            last_key_ms = time.time() * 1000.0
            subprocess.run(["xdotool", "key", "--clearmodifiers", long_text[-1]],
                           env=ENV, timeout=10)
        polled_ms = None
        if hash_before:
            for _ in range(30):
                time.sleep(0.005)
                pop_now = popup()
                if pop_now:
                    h = window_png_hash(pop_now["id"], "/tmp/idle1.png")
                    if h and h != hash_before:
                        polled_ms = time.time() * 1000.0 - last_key_ms
                        break
        # v0.9.618：原来这里固定 `sleep(0.6)` 后只读一次时间线，于是「最后一键的 refreshUI
        # 还没落盘」会被判成 delta 为负（0.9.243 之后首次重跑矩阵时 gtk4-demo 就是这么红的：
        # 判 -260ms，单跑同一版本又是 +10ms）。改成最多等 1.2s，等到出现「不早于最后一键」的
        # 刷新就立刻判；真·不刷新（候选窗停在旧内容）依然等不到，仍然会红。
        deadline = time.time() + 1.2
        ats = []
        while True:
            ats = [float(p[1]) for p in lines("long_ui_at")]
            if not ats:
                # 终端类客户端没有 longMode，退回到每次 refreshUI 的墙钟。
                ats = [float(p[1]) for p in lines("ui_at")]
            if ats and max(ats) >= last_key_ms - 1.0:
                break
            if time.time() >= deadline:
                break
            time.sleep(0.05)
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
            checks["idle"] = -50.0 <= delta <= 50.0
            if not checks["idle"]:
                result["reasons"].append(f"停手刷新 {delta:.1f}ms 不在 ±50ms 内")
        elif polled_ms is not None:
            checks["idle"] = -50.0 <= polled_ms <= 50.0
            if not checks["idle"]:
                result["reasons"].append(f"停手刷新 {polled_ms:.1f}ms 不在 ±50ms 内")
        elif not ats:
            checks["idle"] = False
            result["reasons"].append("无 long_ui_at（未进入长句模式）")
        else:
            delta = max(ats) - last_key_ms
            result["idle"]["delta_ms"] = round(delta, 2)
            checks["idle"] = -50.0 <= delta <= 50.0
            if not checks["idle"]:
                result["reasons"].append(f"停手刷新 {delta:.1f}ms 不在 ±50ms 内")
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


def prepare_user_env():
    """给所有客户端准备一个**可写**的 HOME 与 XDG_RUNTIME_DIR。

    v0.9.618 实测（0.9.243 之后首次重跑矩阵）三个 X11 客户端集体「窗口未出现」，
    根因不在输入法，而在矩阵自己的运行环境：
      - proot 里 `HOME=/home/user` 属 root 且对当前 uid 不可写 -> NEdit 建 `~/.nedit` 失败直接不启动；
      - `XDG_RUNTIME_DIR=/run/user/1234` 不存在 -> qterminal 报 `error creating runtime directory`，
        且没有会话总线时它在启动阶段就退出；
      - GTK/Qt 客户端虽然能起，但缓存目录同样不可写，行为与真机不一致。
    这里统一改到 /tmp 下的可写目录，并把实际路径记进结果，避免「看起来是产品回归」的误判。
    """
    home = Path(os.environ.get("REAL_APP_HOME", "/tmp/ram_home"))
    # v0.9.619：上一次矩阵可能是别的身份跑的（sudo 跑门禁 vs 普通用户单跑），/tmp/ram_home
    # 属主一变就写不进去；本机 root 连「覆盖别人 644 的文件」都 Permission denied。
    # 这里先按需把属主改成自己，建目录失败时直接报出来（别再伪装成「窗口未出现」）。
    if home.exists() and not os.access(str(home), os.W_OK):
        try:
            os.chown(str(home), os.getuid(), os.getgid())
        except Exception as exc:  # noqa: BLE001 - 改不动就把原因带出去
            print(f"MATRIX ENV | {home} 不可写且改不了属主：{exc}", file=sys.stderr)
    for sub in (".config/fcitx5", ".cache", ".nedit", ".local/share", "run"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    run = home / "run"
    try:
        run.chmod(0o700)
    except Exception:
        pass
    ENV["HOME"] = str(home)
    ENV["XDG_RUNTIME_DIR"] = str(run)
    ENV.setdefault("XDG_CACHE_HOME", str(home / ".cache"))
    ENV.setdefault("XDG_CONFIG_HOME", str(home / ".config"))
    # NEdit 只在 HOME 可写时才会建 ~/.nedit；显式给一遍，失败也不阻塞（下面会看日志）。
    (home / ".nedit").mkdir(exist_ok=True)
    return {"home": str(home), "runtime_dir": str(run),
            "home_writable": os.access(str(home), os.W_OK)}


def main():
    matrix_started = time.time()
    user_env = prepare_user_env()
    log(json.dumps({"user_env": user_env}, ensure_ascii=False))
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
    reaped = reap_orphan_clients()
    log(json.dumps({"orphans_reaped": reaped}, ensure_ascii=False))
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
    def _rm(r):
        return (r.get("client_ready") or {}).get("method", "")
    cdp_clients = [r["app"] for r in rows if _rm(r) == "cdp"]
    atspi_clients = [r["app"] for r in rows if _rm(r) == "at-spi"]
    pixel_clients = [r["app"] for r in rows
                     if _rm(r) in ("pixel-fallback", "pixel-fault")]
    out = {"passed": passed, "total": len(rows),
           "duration_s": round(time.time() - matrix_started, 1),
           "icon_cache": icon_cache, "capabilities": caps,
           "ready_methods": {
               "cdp": len(cdp_clients),
               "at-spi": len(atspi_clients),
               "pixel": len(pixel_clients),
               "other": len(rows) - len(cdp_clients) - len(atspi_clients) - len(pixel_clients),
           },
           "cdp_clients": cdp_clients,
           "atspi_clients": atspi_clients,
           "pixel_clients": pixel_clients,
           "fallback_clients": pixel_clients,
           "rows": rows}
    print(json.dumps(out, ensure_ascii=False))
    Path("/tmp/real_app_matrix.json").write_text(
        json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
