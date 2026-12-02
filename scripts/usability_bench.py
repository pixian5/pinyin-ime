#!/usr/bin/env python3
"""日常输入可用性测量（v0.9.232）。

只测量、不改算法：
  - 按键 → 候选刷新：addon 内 key_to_cand（短输入）/ ui_lag（长句 shadow）
  - 选词键 → commitString：addon 内 select_to_commit
  - 冷启动到可输入、常驻 VmRSS

必须由 scripts/usability_bench.sh 包 dbus-run-session。
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_addon_batch import (  # noqa: E402
    APP_CODE, find_display, read_line, read_until, wait_file,
)


def percentile(values, p):
    if not values:
        return 0.0
    vals = sorted(values)
    idx = min(len(vals) - 1, max(0, int(round((p / 100.0) * (len(vals) - 1)))))
    return round(vals[idx], 2)


def read_new(path: Path, offset: int):
    if not path.exists():
        return [], offset
    data = path.read_text(errors="ignore")
    if len(data) <= offset:
        return [], offset
    chunk = data[offset:]
    offset = len(data)
    return [ln for ln in chunk.splitlines() if ln.strip()], offset


def parse_rows(lines):
    rows = []
    for ln in lines:
        parts = ln.split("\t")
        if len(parts) < 2:
            continue
        try:
            rows.append((parts[0], float(parts[1]), int(parts[2])))
        except ValueError:
            continue
    return rows


def load_long(repo: Path, limit: int):
    rows = []
    for tsv in sorted((repo / "bench" / "holdout").glob("*.tsv")):
        for line in tsv.read_text(encoding="utf-8").splitlines():
            if not line.strip() or line.startswith("#"):
                continue
            py = line.split("\t")[0]
            if 54 <= len(py) <= 80:
                rows.append(py)
    return rows[:limit]


SINGLE = ["ni", "hao", "shi", "wo", "de", "zhong", "guo", "ren", "zai", "you",
          "le", "ta", "men", "shuo", "yao", "hui", "dao", "nian", "yue", "ri"]
MIXED = [("wo", "python", "hao"), ("jin", "linux", "tian"),
         ("zuo", "docker", "wan"), ("xie", "rust", "ma"),
         ("kan", "github", "dai"), ("yong", "vim", "shi"),
         ("kai", "cmake", "ji"), ("ce", "gtk", "shi")]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--single", type=int, default=50)
    ap.add_argument("--long", type=int, default=0)
    ap.add_argument("--mixed", type=int, default=0)
    ap.add_argument("--type-delay", type=int, default=5)
    ap.add_argument("--settle-ms", type=int, default=80)
    ap.add_argument("--commit-timeout-ms", type=int, default=1500)
    ap.add_argument("--cold-starts", type=int, default=3)
    ap.add_argument("--cold-only", action="store_true", help="只测冷启动，便于修正/复测")
    ap.add_argument("--idle-check", action="store_true",
                    help="v0.9.234 回归：停手后 50ms 内候选窗必须刷新（不按任何键）")
    ap.add_argument("--out", type=Path, default=None)
    args = ap.parse_args()

    repo = Path(__file__).resolve().parent.parent
    out = args.out or repo / "bench" / "results" / "usability232"
    out.mkdir(parents=True, exist_ok=True)
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        print("❌ 缺少 DBUS_SESSION_BUS_ADDRESS；用 scripts/usability_bench.sh 启动", file=sys.stderr)
        return 2
    for exe in ("Xvfb", "fcitx5", "xdotool"):
        if not shutil.which(exe):
            print(f"❌ 缺少 {exe}", file=sys.stderr)
            return 2

    work = Path(tempfile.mkdtemp(prefix="pinyin-usability."))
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
    lag_path = work / "input_lag.tsv"
    ui_path = work / "ui_lag.tsv"
    fcitx_log = work / "fcitx5.log"

    display_num = find_display()
    env = dict(os.environ)
    env.update({
        "DISPLAY": f":{display_num}", "HOME": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_RUNTIME_DIR": str(runtime),
        "GTK_IM_MODULE": "fcitx", "QT_IM_MODULE": "fcitx", "XMODIFIERS": "@im=fcitx",
        "NO_AT_BRIDGE": "1",
        "PINYINIME_PROFILE_INPUT_LAG": str(lag_path),
        "PINYINIME_PROFILE_UI_LAG": str(ui_path),
    })
    if args.idle_check:
        # 产品阈值 30 字母；回归用例按需求用 10 字母，测试钩子把阈值降到 10。
        env["PINYINIME_SHADOW_MIN"] = "10"
    env.pop("PYTHONPATH", None)
    # 长句 shadow 需要 CharLM；缺它时 addon 静默退回主 context，ui_lag 会全空。
    char_lm = repo / "data" / "char_trigram.bin"
    if char_lm.exists():
        env["PINYINIME_CHAR_LM"] = str(char_lm)

    xvfb = fcitx = app = None
    app_q: queue.Queue[str] = queue.Queue()
    offset = [0, 0]
    scen = {"single_short": [], "mixed_short": [], "long_ui": [], "commit": []}
    current_short = [scen["single_short"]]
    failures = []

    def cmd(text):
        app.stdin.write(text + "\n")
        app.stdin.flush()

    def start_fcitx():
        # 每次清空日志：否则第 2/3 次会读到上一次的 Loaded addon，冷启动被记成个位数 ms。
        p = subprocess.Popen(["fcitx5", "-D", "--verbose", "default=4"],
                             stdout=fcitx_log.open("w"), stderr=subprocess.STDOUT, env=env)
        end = time.time() + 15
        while time.time() < end:
            if fcitx_log.exists() and "Loaded addon pinyinime" in fcitx_log.read_text(errors="ignore"):
                return p
            if p.poll() is not None:
                raise RuntimeError("fcitx5 提前退出")
            time.sleep(0.05)
        raise RuntimeError("fcitx5 加载 addon 超时")

    def drain():
        lines, offset[0] = read_new(lag_path, offset[0])
        for tag, ms, a in parse_rows(lines):
            if tag == "key_to_cand":
                current_short[0].append(ms)
            elif tag == "select_to_commit":
                scen["commit"].append(ms)
        lines, offset[1] = read_new(ui_path, offset[1])
        for tag, ms, a in parse_rows(lines):
            if tag == "ui_lag":
                scen["long_ui"].append(ms)

    try:
        xvfb = subprocess.Popen(["Xvfb", f":{display_num}", "-screen", "0", "1024x768x24"],
                                stdout=(work / "xvfb.log").open("w"),
                                stderr=subprocess.STDOUT, env=env)
        if not wait_file(Path(f"/tmp/.X11-unix/X{display_num}"), 5):
            raise RuntimeError("Xvfb 启动超时")

        cold = []
        for _ in range(max(1, args.cold_starts)):
            t0 = time.time()
            fcitx = start_fcitx()
            cold.append((time.time() - t0) * 1000)
            if _ < args.cold_starts - 1:
                fcitx.terminate(); fcitx.wait(timeout=5); fcitx = None
        if args.cold_only:
            res = {"cold_start_all_ms": [round(x, 1) for x in cold],
                   "cold_start_ms": round(sorted(cold)[len(cold) // 2], 1)}
            (out / "cold_start.json").write_text(json.dumps(res, ensure_ascii=False, indent=2) + "\n",
                                                 encoding="utf-8")
            print(f"cold start = {res['cold_start_ms']} ms (all {res['cold_start_all_ms']})")
            return 0
        t_final_start = time.time() - cold[-1] / 1000.0

        app = subprocess.Popen([sys.executable, str(app_path)], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=(work / "app.log").open("w"),
                               text=True, bufsize=1, env=env)
        def read_app():
            for line in app.stdout:
                app_q.put(line.rstrip("\n"))
        threading.Thread(target=read_app, daemon=True).start()
        wid = ""
        for attempt in range(10):
            line = read_line(app_q, 20 if attempt == 0 else 5)
            if line.startswith("WID="):
                wid = line.split("=", 1)[1]; break
        if not wid:
            raise RuntimeError("GTK 未返回窗口 ID")
        subprocess.run(["xdotool", "windowfocus", wid], env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        time.sleep(0.8)

        def typ(text, delay=None):
            subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay",
                            str(delay if delay is not None else args.type_delay), text],
                           env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)

        def key(k):
            subprocess.run(["xdotool", "key", k], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)

        seq = [0]
        def clear():
            seq[0] += 1
            cmd(f"CLEAR {seq[0]}")
            read_until(app_q, f"OK\t{seq[0]}", 5)

        def commit_wait(timeout_ms):
            deadline = time.time() + timeout_ms / 1000.0
            text = ""
            while True:
                time.sleep(0.02)
                seq[0] += 1
                cmd(f"DUMP {seq[0]}")
                text = read_until(app_q, f"TEXT\t{seq[0]}\t", 3).split("\t", 2)[2]
                if text or time.time() >= deadline:
                    return text

        # 首次可输入：启动 → 首键真正上屏
        first_input_ms = None
        clear(); typ("ni"); time.sleep(args.settle_ms / 1000.0); key("space")
        if commit_wait(args.commit_timeout_ms):
            first_input_ms = (time.time() - t_final_start) * 1000
        else:
            failures.append("warmup")

        idle_refresh_ms = None
        if args.idle_check:
            def idle_once():
                nonlocal idle_refresh_ms
                clear()
                idle_text = "jintiantia"  # 10 个字母，正好命中测试阈值
                typ(idle_text, delay=5)
                t_last = time.time() * 1000.0
                time.sleep(0.05)  # 停手，不再按任何键
                nonlocal_offset = offset[0]
                lines, offset[0] = read_new(lag_path, nonlocal_offset)
                dbg = []
                for ln in lines:
                    parts = ln.split("\t")
                    if len(parts) >= 3 and parts[0] == "long_ui_at":
                        try:
                            at = float(parts[1])
                        except ValueError:
                            continue
                        delta = at - t_last
                        key_len = int(parts[3]) if len(parts) > 3 else -1
                        dbg.append((round(delta, 2), parts[2], key_len))
                        # 最终快照的 key 必须是完整 10 字母；允许它在最后一个
                        # 按键处理期间就已刷新（delta<0），此时停手时已是最终候选。
                        if -50 <= delta <= 50 and int(parts[2]) > 0 and key_len == len(idle_text):
                            idle_refresh_ms = round(max(0.0, delta), 2)
                            break
                key("space")
                commit_wait(args.commit_timeout_ms)
                if idle_refresh_ms is None:
                    print(f"idle debug (delta_ms, cands, key_len): {dbg[-8:]}", file=sys.stderr)
                    failures.append("idle_refresh")
                else:
                    print(f"idle refresh = {idle_refresh_ms} ms (10 letters, no key)")

            # 先打 32 个字母预热 shadow（冷启动词典/解码不计入 50ms 断言）。
            clear()
            typ("jintiantianqihenhaowomenyiqiqugongyuan"[:32])
            time.sleep(0.5)
            key("space")
            commit_wait(args.commit_timeout_ms)
            idle_once()

        def run_key_sequence(seq_fn, n, name):
            ok = 0
            for i in range(n):
                clear()
                try:
                    seq_fn(i)
                    ok += 1
                except Exception as e:  # noqa: BLE001
                    failures.append(f"{name}:{i}:{e}")
                drain()
            return ok

        def single_one(i):
            typ(SINGLE[i % len(SINGLE)])
            time.sleep(args.settle_ms / 1000.0)
            key("space")
            if not commit_wait(args.commit_timeout_ms):
                raise RuntimeError("empty")

        run_key_sequence(single_one, args.single, "single")
        current_short[0] = scen["mixed_short"]

        long_rows = load_long(repo, args.long) if args.long else []
        def long_one(i):
            typ(long_rows[i])
            time.sleep(0.25)
            key("space")
            text = commit_wait(args.commit_timeout_ms)
            if os.environ.get("PINYINIME_DEBUG_TEXT"):
                print(f"LONG[{i}] {text[:30]!r}", file=sys.stderr)
            if not text:
                raise RuntimeError("empty")
        if long_rows:
            run_key_sequence(long_one, len(long_rows), "long")

        def mixed_one(i):
            py, en, py2 = MIXED[i % len(MIXED)]
            typ(py); time.sleep(args.settle_ms / 1000.0); key("space")
            if not commit_wait(args.commit_timeout_ms):
                raise RuntimeError("cn1 empty")
            key("Tab"); typ(en); key("Return")
            if not commit_wait(args.commit_timeout_ms):
                raise RuntimeError("en empty")
            key("Tab"); typ(py2); time.sleep(args.settle_ms / 1000.0); key("space")
            if not commit_wait(args.commit_timeout_ms):
                raise RuntimeError("cn2 empty")
        run_key_sequence(mixed_one, args.mixed, "mixed")

        drain()
        # 场景内短输入延迟按采样段落切分：single 在前 mixed 在后，这里只报合计，
        # 分段用每个采样开始/结束时的 offset 记录。
        rss = 0
        # fcitx5 -D 会 fork 成守护进程，Popen 的 pid 已退出；按 /proc/*/comm 找。
        try:
            for comm in Path("/proc").glob("[0-9]*/comm"):
                if comm.read_text(errors="ignore").strip() == "fcitx5":
                    for line in (comm.parent / "status").read_text().splitlines():
                        if line.startswith("VmRSS:"):
                            rss = max(rss, int(line.split()[1]))
        except OSError:
            rss = 0
        # chroot 内没有 /proc 时，由外部轮询脚本写入峰值（PIYINIME_RSS_FILE）。
        if not rss:
            try:
                rss = int(Path(os.environ.get("PINYINIME_RSS_FILE", "")).read_text().strip())
            except (OSError, ValueError):
                rss = 0

        # v0.9.233：warn 门禁（只告警不阻断）。阈值来自 v0.9.232 基线 + 余量。
        limits = {"single_p95_ms": 5.0, "long_p95_ms": 400.0, "rss_mb": 120.0}
        gate = {
            "single_p95_ms": {"value": percentile(scen["single_short"], 95),
                              "limit": limits["single_p95_ms"]},
            "long_p95_ms": {"value": percentile(scen["long_ui"], 95),
                            "limit": limits["long_p95_ms"]},
            "rss_mb": {"value": round(rss / 1024.0, 1) if rss else None,
                       "limit": limits["rss_mb"]},
        }
        for k, g in gate.items():
            # 读不到 RSS（如 chroot 无 /proc）时记 unknown，不误报通过/超限。
            g["ok"] = None if g["value"] is None else (g["value"] <= g["limit"])
            if g["ok"] is False:
                print(f"::warning::usability {k}={g['value']} 超过 warn 阈值 {g['limit']}")

        summary = {
            "gate_warn": gate,
            "version": (repo / "VERSION").read_text().strip(),
            "generated_at": datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds"),
            "samples": {
                "single": args.single, "long": len(long_rows), "mixed": args.mixed,
                "single_key_events": len(scen["single_short"]),
                "mixed_key_events": len(scen["mixed_short"]),
                "long_ui_events": len(scen["long_ui"]),
                "commit_events": len(scen["commit"]),
            },
            "failures": failures[:20],
            "observed": {
                "single": {k: percentile(scen["single_short"], p) for k, p in
                           (("p50", 50), ("p95", 95), ("p99", 99))},
                "mixed": {k: percentile(scen["mixed_short"], p) for k, p in
                          (("p50", 50), ("p95", 95), ("p99", 99))},
                "long": {k: percentile(scen["long_ui"], p) for k, p in
                         (("p50", 50), ("p95", 95), ("p99", 99))},
                "commit": {k: percentile(scen["commit"], p) for k, p in
                           (("p50", 50), ("p95", 95), ("p99", 99))},
                "cold_start_ms": round(sorted(cold)[len(cold) // 2], 1),
                "cold_start_all_ms": [round(x, 1) for x in cold],
                "first_input_ms": round(first_input_ms, 1) if first_input_ms else None,
                "rss_kb": rss,
                "idle_refresh_ms": idle_refresh_ms,
            },
            "note": "阈值只记录不设门禁；single/mixed 用 key_to_cand，long 用 ui_lag；"
                    "commit 为选词键→commitString，不含应用侧绘制",
        }
        (out / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n",
                                          encoding="utf-8")
        o = summary["observed"]
        print(f"single P50/P95/P99 = {o['single']['p50']}/{o['single']['p95']}/{o['single']['p99']} ms")
        print(f"mixed  P50/P95/P99 = {o['mixed']['p50']}/{o['mixed']['p95']}/{o['mixed']['p99']} ms")
        print(f"long   P50/P95/P99 = {o['long']['p50']}/{o['long']['p95']}/{o['long']['p99']} ms")
        print(f"commit P50/P95/P99 = {o['commit']['p50']}/{o['commit']['p95']}/{o['commit']['p99']} ms")
        print(f"cold start median = {o['cold_start_ms']} ms, first input = {o['first_input_ms']} ms")
        print(f"RSS = {rss} kB, failures = {len(failures)}")
        return 0
    finally:
        for p in (app, fcitx, xvfb):
            if p is not None:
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
    sys.exit(main())
