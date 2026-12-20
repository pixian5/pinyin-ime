#!/usr/bin/env python3
"""红跑归档清单（sidecar，只读 history、不删行）。

为什么是 sidecar 而不是 history 加列（v0.9.512）：
- history 主表有 30+ 消费者（merge / trend / gate / 报表 / 探针），加列要同时改所有读行口径，风险大且不可逆；
- 归档只需要「哪些 run 已复核、不再计入红统计」这一份键集合：写成独立 TSV，删掉即完全回滚；
- 归档**不删数据**：history 原行照旧留着，任何审计都能回查。

清单格式（首行表头）：
    run_id	attempt	reason	date
    49736222036	1	abs 切换前 ratio 判出的历史红	2026-12-22

用法：
    python3 scripts/perf_archive.py --list
    python3 scripts/perf_archive.py --add 49736222036:1 --reason "abs 前历史红"
    python3 scripts/perf_archive.py --remove 49736222036:1
    python3 scripts/perf_archive.py --json
退出码：0 正常；2 参数/文件错误；3 --remove 找不到条目。
"""
from __future__ import annotations

import argparse
import json
import sys
from datetime import date
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_ARCHIVE = REPO / "bench" / "perf-archive.tsv"
HEADER = ["run_id", "attempt", "reason", "date"]


def load_archived(path: Path) -> dict[tuple[str, str], dict]:
    """返回 {(run_id, attempt): {reason, date}}；文件不存在当作空清单（默认零影响）。"""
    if not path.is_file():
        return {}
    out: dict[tuple[str, str], dict] = {}
    for idx, line in enumerate(path.read_text(encoding="utf-8").splitlines()):
        if not line.strip() or idx == 0 and line.split("\t")[0] == "run_id":
            continue
        cells = line.split("\t")
        if len(cells) < 2 or not cells[0]:
            continue
        out[(cells[0], cells[1] or "-")] = {
            "reason": cells[2] if len(cells) > 2 else "",
            "date": cells[3] if len(cells) > 3 else "",
        }
    return out


def write_archived(path: Path, entries: dict[tuple[str, str], dict]) -> None:
    lines = ["\t".join(HEADER)]
    for (rid, att), meta in sorted(entries.items()):
        lines.append("\t".join([rid, att, meta.get("reason", ""), meta.get("date", "")]))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def split_key(raw: str) -> tuple[str, str]:
    """`run:attempt` → (run, attempt)；没写 attempt 时用 '-'（与 history 里缺省一致）。"""
    rid, _, att = raw.partition(":")
    return rid.strip(), (att.strip() or "-")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="红跑归档清单（sidecar，不删 history）")
    ap.add_argument("--archive", default=str(DEFAULT_ARCHIVE))
    ap.add_argument("--list", action="store_true", help="列出已归档的 run")
    ap.add_argument("--add", default="", help="归档一个 run：<run_id>[:attempt]")
    ap.add_argument("--remove", default="", help="取消归档：<run_id>[:attempt]")
    ap.add_argument("--reason", default="", help="配合 --add 写原因")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    path = Path(args.archive)
    entries = load_archived(path)

    if args.add:
        rid, att = split_key(args.add)
        if not rid:
            print("PERF ARCHIVE FAIL: --add 需要 run_id", file=sys.stderr)
            return 2
        entries[(rid, att)] = {"reason": args.reason or "未注明", "date": date.today().isoformat()}
        write_archived(path, entries)
        print(f"PERF ARCHIVE | added | run {rid} a{att} | reason {args.reason or '未注明'} | total {len(entries)}")
        return 0

    if args.remove:
        rid, att = split_key(args.remove)
        if (rid, att) not in entries:
            print(f"PERF ARCHIVE FAIL: 清单里没有 run {rid} a{att}", file=sys.stderr)
            return 3
        del entries[(rid, att)]
        write_archived(path, entries)
        print(f"PERF ARCHIVE | removed | run {rid} a{att} | total {len(entries)}")
        return 0

    if args.json:
        print(json.dumps({"archive": str(path), "entries": [
            {"run": rid, "attempt": att, **meta} for (rid, att), meta in sorted(entries.items())
        ]}, ensure_ascii=False))
        return 0

    print(f"PERF ARCHIVE | file {path} | entries {len(entries)} | {'exists' if path.is_file() else 'missing(视为空)'}")
    for (rid, att), meta in sorted(entries.items()):
        print(f"PERF ARCHIVE | run {rid} a{att} | {meta.get('date', '-')} | {meta.get('reason', '-')}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
