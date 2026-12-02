#!/usr/bin/env python3
"""AT-SPI 客户端就绪探针（v0.9.242）。

只做“客户端是否把应用树暴露到 AT-SPI”的只读观察，不注入按键、不改客户端。
按进程 PID 匹配应用根节点，避免只按名字匹配到 fcitx5 或其他同名进程。

用法:
  python3 scripts/atspi_client_ready.py --pid 1234 --timeout 2.0
输出一行 JSON:
  {"ready": true, "method": "at-spi", "pid": 1234, "name": "...",
   "role": "...", "children": 3, "ms": 123.4}
失败:
  {"ready": false, "method": "at-spi", "pid": 1234, "error": "..."}

依赖: python3-gi + gir1.2-atspi-2.0（测试镜像已装）。没有 GI 时由调用方
回退 pixel，并把错误原因写进矩阵日志，不能静默。
"""
import argparse
import json
import sys
import time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--timeout", type=float, default=2.0)
    ap.add_argument("--name", default="", help="可选的应用名提示，仅用于输出")
    args = ap.parse_args()
    started = time.time()
    try:
        import gi
        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi
    except Exception as exc:
        print(json.dumps({
            "ready": False, "method": "at-spi", "pid": args.pid,
            "error": "python3-gi/Atspi unavailable: %s" % exc,
            "ms": round((time.time() - started) * 1000.0, 1),
        }, ensure_ascii=False))
        return 1

    last_error = ""
    deadline = started + max(0.2, args.timeout)
    while time.time() < deadline:
        try:
            desktop = Atspi.get_desktop(0)
            count = desktop.get_child_count()
            for i in range(count):
                try:
                    app = desktop.get_child_at_index(i)
                    pid = app.get_process_id()
                except Exception as exc:
                    last_error = "child %d: %s" % (i, exc)
                    continue
                if pid != args.pid:
                    continue
                try:
                    name = app.get_name()
                except Exception:
                    name = args.name
                try:
                    role = app.get_role_name()
                except Exception:
                    role = ""
                try:
                    children = app.get_child_count()
                except Exception:
                    children = -1
                print(json.dumps({
                    "ready": True, "method": "at-spi", "pid": pid,
                    "name": name, "role": role, "children": children,
                    "ms": round((time.time() - started) * 1000.0, 1),
                }, ensure_ascii=False))
                return 0
            last_error = "PID %d 不在 AT-SPI 桌面树（当前 %d 个应用）" % (
                args.pid, count)
        except Exception as exc:
            last_error = "AT-SPI 桌面树不可用: %s" % exc
        time.sleep(0.15)

    print(json.dumps({
        "ready": False, "method": "at-spi", "pid": args.pid,
        "error": last_error or "AT-SPI 就绪超时",
        "ms": round((time.time() - started) * 1000.0, 1),
    }, ensure_ascii=False))
    return 1


if __name__ == "__main__":
    sys.exit(main())
