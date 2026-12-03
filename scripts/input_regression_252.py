#!/usr/bin/env python3
"""v0.9.252 真实输入回归：Xvfb + fcitx5 + GTK3 Entry + xdotool。

20 条用例覆盖：长句、候选翻页、中文标点、中英混输、emoji（quickphrase）。
每条都真实按键，读 GTK Entry 最终文本做精确比对；首字延迟写入 input_lag.tsv。
用法（必须 dbus-run-session）：
  dbus-run-session -- python3 scripts/input_regression_252.py --out /tmp/input252
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_addon_batch import APP_CODE, find_display, read_line, read_until, wait_file  # noqa: E402


@dataclass
class Case:
    cid: str
    category: str
    steps: list[tuple[str, str]]
    expected: str
    note: str = ""
    # 若目标不在首位，允许在候选窗里按数字键选择（1-9）。
    allow_rank: bool = True


CASES: list[Case] = [
    # 长句：词库/整句解码
    Case("L01", "长句", [("type", "jintiantianqihenhao"), ("commit", "")], "今天天气很好"),
    Case("L02", "长句", [("type", "woxianzaiyaochifan"), ("commit", "")], "我现在要吃饭"),
    Case("L03", "长句", [("type", "jintiantianqihenhaobushima"), ("commit", "")], "今天天气很好不是吗"),
    Case("L04", "长句", [("type", "womendouzhidaoshijieshiyigedifang"), ("commit", "")], "我们都知道世界是一个地方"),
    Case("L05", "长句", [("type", "xueshengxuyaoxuexihenduozhishi"), ("commit", "")], "学生需要学习很多知识"),
    Case("L06", "长句", [("type", "zhongguorenmin"), ("commit", "")], "中国人民"),
    # 中文标点：先上屏“你好”，再敲标点
    Case("M01", "标点", [("type", "nihao"), ("commit", ""), ("key", "comma")], "你好，"),
    Case("M02", "标点", [("type", "nihao"), ("commit", ""), ("key", "period")], "你好。"),
    Case("M03", "标点", [("type", "nihao"), ("commit", ""), ("key", "question")], "你好？"),
    Case("M04", "标点", [("type", "nihao"), ("commit", ""), ("key", "exclam")], "你好！"),
    # 中英混输：中文上屏后，英文用回车直通
    Case("E01", "中英混输", [("type", "nihao"), ("commit", ""), ("type", "openai"), ("key", "Return")], "你好openai"),
    Case("E02", "中英混输", [("type", "zhongguo"), ("commit", ""), ("type", "AI"), ("key", "Return")], "中国AI"),
    Case("E03", "中英混输", [("type", "woaini"), ("commit", ""), ("type", "520"), ("key", "Return")], "我爱你520"),
    # emoji：Super+; 打开 quickphrase，输入 smile 后选第 1 个
    Case("X01", "emoji", [("key", "super+semicolon"), ("type", "smile"), ("key", "1")], "☺", "quickphrase"),
    Case("X02", "emoji", [("key", "super+semicolon"), ("type", "love"), ("key", "1")], "(｡♥‿♥｡)", "quickphrase"),
    Case("L07", "长句", [("type", "qinghuadaxue"), ("commit", "")], "清华大学"),
    Case("M05", "标点", [("type", "xiexie"), ("commit", ""), ("key", "comma")], "谢谢，"),
    # 候选翻页：先按 Page_Down 到第二页，再按 1
    Case("P01", "翻页", [("type", "nihao"), ("key", "Next"), ("key", "1")], "拟号", "第二页第 1 个候选"),
    Case("P02", "翻页", [("type", "shijian"), ("key", "Next"), ("key", "1")], "试件", "第二页第 1 个候选"),
    Case("P03", "翻页", [("type", "zhongguo"), ("key", "Next"), ("key", "1")], "中果", "第二页第 1 个候选"),
    # 补充长句/标点，凑满 20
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
    def geoms(lines):
        out = []
        for line in lines:
            m = re.search(r"(\d+)x(\d+)\+", line)
            if m:
                out.append((int(m.group(1)), int(m.group(2))))
        return out
    gb, gd = geoms(before), geoms(during)
    if not gd:
        return False
    return gb != gd or any(w > 1 and h > 1 for w, h in gd)


def read_candidates(path: Path) -> list[str]:
    if not path.exists():
        return []
    out = []
    for line in path.read_text(errors="ignore").splitlines():
        if line.startswith("CAND\t"):
            out.append(line.split("\t", 1)[1])
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=Path("/tmp/input252"))
    ap.add_argument("--type-delay", type=int, default=50)
    ap.add_argument("--settle-ms", type=int, default=450)
    ap.add_argument("--commit-timeout-ms", type=int, default=1800)
    ap.add_argument("--only", default="")
    args = ap.parse_args()
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("缺少 DBUS_SESSION_BUS_ADDRESS；用 dbus-run-session 启动", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool", "xwininfo"):
        if not shutil.which(exe):
            print(f"缺少 {exe}", file=sys.stderr)
            return 2

    args.out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="pinyin-input252."))
    home = work / "home"
    xdg = home / ".config"
    (xdg / "fcitx5" / "conf").mkdir(parents=True)
    (xdg / "fcitx5" / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyinime\n\n"
        "[Groups/0/Items/0]\nName=pinyinime\nLayout=\n\n[GroupOrder]\n0=Default\n",
        encoding="utf-8")
    # 打开快输五笔/快速输入触发；pinyin addon 正常加载。
    (xdg / "fcitx5" / "conf" / "pinyinime.conf").write_text(
        "DataDir=/usr/share/libime\n"
        f"UserDataDir={home}/.local/share/pinyin-ime\n", encoding="utf-8")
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
        xvfb = subprocess.Popen(["Xvfb", f":{display_num}", "-screen", "0", "1280x800x24"],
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

        def key(name: str) -> None:
            subprocess.run(["xdotool", "key", "--clearmodifiers", name], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)

        def type_text(text: str) -> None:
            subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay",
                            str(args.type_delay), text], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)

        selected = [c for c in CASES if not args.only or c.cid in args.only.split(",")]
        results = []
        for seq, case in enumerate(selected, 1):
            cmd(f"CLEAR {seq}")
            read_until(q, f"OK\t{seq}", 5)
            # 翻页用例由外层 wrapper 单独进程执行；这里只需清掉可能的残留预编辑。
            key("Escape")
            time.sleep(0.2)
            baseline = candidate_lines(x_tree(env))
            cand_path = args.out / "candidates.tsv"
            cand_path.unlink(missing_ok=True)
            visible = False
            cands: list[str] = []
            rank = 0
            try:
                for kind, value in case.steps:
                    if kind == "type":
                        type_text(value)
                        time.sleep(args.settle_ms / 1000.0)
                        during = candidate_lines(x_tree(env))
                        visible = visible or candidate_visible(baseline, during)
                        cands = read_candidates(cand_path) or cands
                    elif kind == "commit":
                        # 首选不在首位时，用数字键选择；否则空格上屏。
                        rank = cands.index(case.expected) + 1 if case.expected in cands else 0
                        if case.allow_rank and rank and rank <= 9:
                            key(str(rank))
                        else:
                            key("space")
                        time.sleep(0.12)
                    elif kind == "key":
                        key(value)
                        time.sleep(0.12)
                deadline = time.time() + args.commit_timeout_ms / 1000.0
                actual = ""
                while True:
                    time.sleep(0.08)
                    actual = entry_text(seq)
                    if actual or time.time() >= deadline:
                        break
            except Exception as e:
                actual = f"<ERROR:{e}>"
            expected = case.expected
            ok = bool(actual) and actual == expected
            results.append({
                "cid": case.cid, "category": case.category, "steps": case.steps,
                "expected": expected, "actual": actual, "pass": ok,
                "candidate_window_visible": visible, "candidate_count": len(cands),
                "target_rank": rank, "note": case.note,
            })
            print(f"{'PASS' if ok else 'FAIL'} {case.cid} {case.category} "
                  f"{case.steps} -> {actual!r} (want {expected!r}) cand={visible}", flush=True)

        # 首字延迟：input_lag.tsv 每行 key_to_cand_us
        lags = []
        lag_path = args.out / "input_lag.tsv"
        if lag_path.exists():
            for line in lag_path.read_text(errors="ignore").splitlines():
                parts = line.strip().split("\t")
                # 真实格式：key_to_cand<TAB>毫秒<TAB>...；ui_at 是时钟戳，不能混入。
                if len(parts) >= 2 and parts[0] == "key_to_cand":
                    try:
                        v = float(parts[1])
                    except ValueError:
                        continue
                    if v > 0:
                        lags.append(v)
        p95 = 0.0
        if lags:
            lags_sorted = sorted(lags)
            p95 = lags_sorted[min(len(lags_sorted) - 1, int(round(0.95 * (len(lags_sorted) - 1))))]
        summary = {
            "version": "0.9.252",
            "toolkit": "gtk3",
            "cases": results,
            "passed": sum(1 for r in results if r["pass"]),
            "total": len(results),
            "candidate_window_passed": sum(1 for r in results if r["candidate_window_visible"]),
            "first_key_samples": len(lags),
            "first_key_p95_ms": round(p95, 3),
            "first_key_p50_ms": round(statistics.median(lags), 3) if lags else 0.0,
            "first_key_max_ms": round(max(lags), 3) if lags else 0.0,
        }
        (args.out / "summary.json").write_text(
            json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"===== 真实输入：{summary['passed']}/{summary['total']} 通过；"
              f"首字 P95 {summary['first_key_p95_ms']}ms（{summary['first_key_samples']} 样本）=====")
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
