"""起 Xvfb 的公共实现（v0.9.631）。

为什么要有这个模块：本仓库有 6 个脚本各自写了一遍「find_display() → Popen(Xvfb) → 等 socket」。
0.9.626 撞到一个很阴的失败：`find_display()` 只看 `/tmp/.X11-unix/X{n}` 在不在，而实际环境里
可能残留 **死 socket**（被打断的 Xvfb）、**`.X{n}-lock`**，甚至是宿主上泄漏的**抽象 socket**
`@/tmp/.X11-unix/X99`——此时 socket 文件与锁都不存在，Xvfb 却报 `server already running` 当场退出，
调用方只看到一句「Xvfb 启动超时」，完全无法归因。
做法：逐个号**真起一次**，起不来就换下一个号，并把 Xvfb 自己的最后一行日志带出来。
"""

from __future__ import annotations

import os
import subprocess
import time
from pathlib import Path

__all__ = ["wait_file", "find_display", "start_xvfb"]


def wait_file(path: str | Path, timeout: float) -> bool:
    end = time.time() + timeout
    p = Path(path)
    while time.time() < end:
        if p.exists():
            return True
        time.sleep(0.1)
    return False


def find_display(start: int = 90, stop: int = 130) -> int:
    """找第一个「既没有 socket 也没有锁」的显示号。

    注意：**抽象 socket 查不到**（`ss -xl` 才看得见 `@/tmp/.X11-unix/X99`），所以返回值只是
    一个候选，真正能不能用必须由 :func:`start_xvfb` 起一次才知道。
    """
    for n in range(start, stop):
        if Path(f"/tmp/.X11-unix/X{n}").exists():
            continue
        if Path(f"/tmp/.X{n}-lock").exists():
            continue
        return n
    raise RuntimeError(f"找不到空闲 X display（{start}-{stop - 1} 都被占用）")


def _sig(path: str) -> tuple[int, int] | None:
    """socket 的 (inode, mtime_ns)，用来判断「这个 socket 是不是我刚起的那个进程建的」。"""
    try:
        st = os.stat(path)
    except FileNotFoundError:
        return None
    return (st.st_ino, st.st_mtime_ns)


def start_xvfb(
    env: dict,
    work: str | Path,
    screen: str = "1024x768x24",
    extra: tuple[str, ...] = (),
    tries: int = 10,
    start_at: int | None = None,
) -> tuple[subprocess.Popen, int]:
    """起一个**确实能用**的 Xvfb，返回 (进程, 显示号)；同时把 ``env["DISPLAY"]`` 改成就绪的那个号。

    判定标准不能只是「socket 文件在」：号被别的 Xvfb 占着时 socket 本来就在，`Popen` 之后
    进程还没死透的那一瞬间 `poll()` 也是 None，只看这两条会把**别人的** display 当成自己的
    （v0.9.631 自测第一版就是这么误判的）。所以这里比对 socket 的 inode/mtime：必须**变过**
    才是我们建的；再等一下确认进程没马上挂。

    起不来时抛 RuntimeError，消息里带每个候选号与 Xvfb 自己的最后一行输出。
    """
    base = find_display() if start_at is None else start_at
    work = Path(work)
    fails: list[str] = []
    for cand in range(base, base + tries):
        log_path = work / f"xvfb-{cand}.log"
        sock = f"/tmp/.X11-unix/X{cand}"
        before = _sig(sock)
        cand_env = dict(env)
        cand_env["DISPLAY"] = f":{cand}"
        proc = subprocess.Popen(
            ["Xvfb", f":{cand}", "-screen", "0", screen, *extra],
            stdout=log_path.open("w"),
            stderr=subprocess.STDOUT,
            env=cand_env,
        )
        ok = False
        end = time.time() + 5
        while time.time() < end:
            if proc.poll() is not None:
                break
            now = _sig(sock)
            if now is not None and now != before:
                ok = True
                break
            time.sleep(0.05)
        if ok:
            time.sleep(0.2)  # 稳定一下，确认不是「刚建好 socket 就退出」
            ok = proc.poll() is None
        if ok:
            env["DISPLAY"] = f":{cand}"
            return proc, cand
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
        tail = []
        if log_path.exists():
            tail = log_path.read_text(errors="ignore").strip().splitlines()[-1:]
        fails.append(f":{cand} {tail[0] if tail else '(无输出)'}")
    raise RuntimeError(f"Xvfb 启动失败（试过 {tries} 个 display）：" + "；".join(fails))
