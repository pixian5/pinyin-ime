#!/usr/bin/env python3
"""采样指定 PID 的 VmRSS；用于 chroot 内跑 soak、宿主 /proc 采样。

用法：
  python3 scripts/sample_process_rss.py --pidfile /path/fcitx.pid \
      --out /path/rss.tsv --interval 300 --duration 1800
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path


def read_rss(pid: int) -> int:
    try:
        for line in Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except OSError:
        return 0
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--pidfile", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--interval", type=int, default=300)
    ap.add_argument("--duration", type=int, default=1800)
    args = ap.parse_args()
    start = time.time()
    rows: list[tuple[float, int]] = []
    args.out.parent.mkdir(parents=True, exist_ok=True)
    while time.time() - start < args.duration:
        try:
            pid = int(args.pidfile.read_text().strip())
        except (OSError, ValueError):
            time.sleep(1.0)
            continue
        elapsed = time.time() - start
        kb = read_rss(pid)
        if kb:
            rows.append((elapsed, kb))
        time.sleep(max(1.0, args.interval - (time.time() - start - elapsed)))
    with args.out.open("w") as f:
        f.write("elapsed_s\trss_kb\n")
        for elapsed, kb in rows:
            f.write(f"{elapsed:.3f}\t{kb}\n")
    print(f"rss samples={len(rows)} out={args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
