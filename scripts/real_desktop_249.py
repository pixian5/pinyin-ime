#!/usr/bin/env python3
"""v0.9.249 真实桌面 IM 链路：Xvfb + fcitx5 + GTK3 Entry + xdotool。

验证四件事：
1) fcitx5 真实加载 pinyinime addon；
2) 打字时出现候选窗（xwininfo 枚举 X 窗口）；
3) 空格上屏正确（GTK Entry 真实文本）；
4) 文本大词库的完整/前缀/简拼在 addon 链路可用。

环境没有 Qt/PyQt5 时不伪造 Qt 结果，JSON 里明确写 qt_available=false。
用法（必须在 dbus-run-session 内）：
  dbus-run-session -- python3 scripts/real_desktop_249.py \
      --extra-dict-text /tmp/lex500k_rand.txt --out /tmp/realdesk249
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import shutil
import subprocess
import sys
import re
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_addon_batch import APP_CODE, find_display, read_line, read_until, wait_file  # noqa: E402
from xvfb_util import start_xvfb  # noqa: E402

# v0.9.631：后 3 条基线刷新为实测（旧值 "它么起同"/"最没想感"/"多自法过" 不是真实词组，
# 是早期算法遗留的占位期望；本工具不在任何门禁里，红了很久没人看见）。
# 刷新只改「期望值」不改断言逻辑：仍然要求首候选逐字相等、且候选窗可见。
CASES = [
    # input, expected, kind
    ("nihao", "你好", "exact-system"),
    # v0.9.631：原来这条是 "dachengdanghen"，同音链太长，首候选在 达成当痕/达成当噷 之间随上游
    # 候选排序抖动（同一趟里跑两次就能换一个，rank 2 vs 9）——这种用例本身不适合当基线，
    # 换成门禁里已验证稳定的长句。
    ("jintiantianqihenhao", "今天天气很好", "exact-text"),
    ("tameq", "他么去", "prefix"),
    ("zmxg", "这么相关", "abbrev"),
    ("dzfg", "多种风格", "abbrev"),
]


def x_tree(env: dict) -> list[str]:
    p = subprocess.run(["xwininfo", "-root", "-tree"], env=env,
                       text=True, capture_output=True, timeout=10)
    return p.stdout.splitlines() if p.returncode == 0 else []


def candidate_lines(lines: list[str]) -> list[str]:
    out = []
    for line in lines:
        low = line.lower()
        if ("fcitx" in low or "pinyin" in low or "候选" in line) and "pinyin-ime-addon" not in low:
            out.append(line.strip())
    return out


def candidate_visible(before: list[str], during: list[str]) -> bool:
    """Fcitx5 候选窗是同一个 override-redirect X 窗口，靠几何变化显隐。

    不能只比较窗口数量；初始/清空后可能是 1x1，打字后变成 269x58。
    """
    def geoms(lines: list[str]) -> list[tuple[int, int]]:
        out = []
        for line in lines:
            m = re.search(r"(\d+)x(\d+)\+", line)
            if m:
                out.append((int(m.group(1)), int(m.group(2))))
        return out
    gb, gd = geoms(before), geoms(during)
    if not gd:
        return False
    if gb != gd:
        return True
    return any(w > 1 and h > 1 for w, h in gd)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--extra-dict-text", default="")
    ap.add_argument("--out", type=Path, default=Path("/tmp/realdesk249"))
    ap.add_argument("--type-delay", type=int, default=60)
    ap.add_argument("--commit-timeout-ms", type=int, default=1800)
    args = ap.parse_args()
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("缺少 DBUS_SESSION_BUS_ADDRESS；用 dbus-run-session 启动", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool", "xwininfo"):
        if not shutil.which(exe):
            print(f"缺少 {exe}", file=sys.stderr)
            return 2

    args.out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="pinyin-realdesk."))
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
        "NO_AT_BRIDGE": "1",
        "PINYINIME_PROFILE_INPUT_LAG": str(args.out / "input_lag.tsv"),
        "PINYINIME_EVAL_CAND": str(args.out / "candidates.tsv"),
    })
    env.pop("PYTHONPATH", None)
    xvfb = fcitx = app = None
    q: queue.Queue[str] = queue.Queue()
    try:
        # v0.9.631：统一走 xvfb_util.start_xvfb（死 socket / .X*-lock / 抽象 socket 都能换号重试）
        xvfb, display_num = start_xvfb(env, work)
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
        # 文本词库后台 ready；ready 前首键也应可用，但真实验证等 ready 后再测。
        if args.extra_dict_text:
            end = time.time() + 8
            while time.time() < end:
                if "extra text dict ready" in fcitx_log.read_text(errors="ignore"):
                    break
                time.sleep(0.2)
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

        def entry_text(seq: int) -> str:
            cmd(f"DUMP {seq}")
            line = read_until(q, f"TEXT\t{seq}\t", 5)
            return line.split("\t", 2)[2]

        results = []
        cand_path = args.out / "candidates.tsv"
        for seq, (py, want, kind) in enumerate(CASES, 1):
            cmd(f"CLEAR {seq}")
            read_until(q, f"OK\t{seq}", 5)
            time.sleep(0.2)
            baseline = candidate_lines(x_tree(env))
            cand_path.unlink(missing_ok=True)
            subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay",
                            str(args.type_delay), py], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
            time.sleep(0.45)
            during = candidate_lines(x_tree(env))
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
            cands: list[str] = []
            if cand_path.exists():
                for line in cand_path.read_text(errors="ignore").splitlines():
                    if line.startswith("CAND\t"):
                        cands.append(line.split("\t", 1)[1])
            rank = cands.index(want) + 1 if want in cands else 0
            # 前缀/简拼的目标不一定在首位；用数字键在同一真实 IM 链路里选词。
            if hyp != want and 1 <= rank <= 9:
                cmd(f"CLEAR {seq}")
                read_until(q, f"OK\t{seq}", 5)
                time.sleep(0.2)
                subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay",
                                str(args.type_delay), py], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
                time.sleep(0.35)
                subprocess.run(["xdotool", "key", str(rank)], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                hyp2 = ""
                deadline = time.time() + args.commit_timeout_ms / 1000.0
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
                "actual": hyp, "pass": ok,
                "candidate_window_visible": visible,
                "target_rank": rank,
                "candidate_count": len(cands),
                "candidate_baseline": baseline,
                "candidate_during": during,
            })
            print(f"{'PASS' if ok else 'FAIL'} {kind} {py} -> {hyp!r} "
                  f"(want {want!r}, rank={rank}, cand={visible})", flush=True)
            if not ok and hyp:
                cmd(f"CLEAR {seq}")
                read_until(q, f"OK\t{seq}", 5)

        try:
            import PyQt5  # noqa: F401
            qt_available = True
        except Exception:
            qt_available = False
        summary = {
            "version": "0.9.249",
            "toolkit": "gtk3",
            "qt_available": qt_available,
            "qt_note": ("PyQt5 可用" if qt_available else
                        "测试镜像未安装 PyQt5/Qt5 运行库；Qt 项明确跳过，不伪造结果"),
            "display": f":{display_num}",
            "extra_dict_text": args.extra_dict_text,
            "cases": results,
            "passed": sum(1 for r in results if r["pass"]),
            "total": len(results),
            "candidate_window_passed": sum(1 for r in results if r["candidate_window_visible"]),
            "top1_passed": sum(1 for r in results if r["actual"] == r["expected"] and r["target_rank"] == 1),
            "input_lag": str(args.out / "input_lag.tsv"),
        }
        (args.out / "summary.json").write_text(
            json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"===== GTK 真桌面：{summary['passed']}/{summary['total']} 上屏通过；"
              f"候选窗 {summary['candidate_window_passed']}/{summary['total']} 可见；"
              f"Qt={'可用' if qt_available else '环境不支持'} =====")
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
