#!/usr/bin/env python3
"""v0.9.248：评估 --extra-dict-text 的完整/前缀/简拼命中率。

命中口径：CLI --json 输出的候选池包含目标词（不要求首位）。
"""
from __future__ import annotations
import argparse, json, subprocess, sys
from pathlib import Path

def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", default="pinyin_ime_cli")
    ap.add_argument("--text-dict", required=True)
    ap.add_argument("--lm", required=True)
    ap.add_argument("--system-dict", required=True)
    ap.add_argument("--cases", type=Path,
                    default=Path(__file__).resolve().parent.parent / "bench" / "extra_dict_text_cases.tsv")
    args = ap.parse_args()
    rows = []
    for line in args.cases.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) >= 3:
            rows.append(parts[:3])
    if not rows:
        print("no cases", file=sys.stderr)
        return 2
    inp = "\n".join(r[0] for r in rows) + "\n"
    cmd = [args.cli, "--quiet", "--json", "--extra-dict-text", args.text_dict,
           args.lm, args.system_dict]
    p = subprocess.run(cmd, input=inp, text=True, capture_output=True)
    if p.returncode != 0:
        print(p.stderr, file=sys.stderr)
        return p.returncode
    lines = [l for l in p.stdout.splitlines() if l.strip()]
    if len(lines) != len(rows):
        print(f"输出行数 {len(lines)} != 用例 {len(rows)}", file=sys.stderr)
        return 2
    hits = 0
    for (py, target, kind), line in zip(rows, lines):
        try:
            cands = json.loads(line)
        except json.JSONDecodeError as e:
            print(f"JSON 解析失败 {py}: {e}: {line}", file=sys.stderr)
            return 2
        ok = target in cands
        hits += int(ok)
        rank = cands.index(target) + 1 if ok else 0
        print(f"{kind}\t{py}\t{target}\t{'HIT' if ok else 'MISS'}\trank={rank}\tpool={len(cands)}")
    print(f"HIT_RATE {hits}/{len(rows)} = {hits * 100.0 / len(rows):.1f}%")
    return 0 if hits == len(rows) else 1

if __name__ == "__main__":
    raise SystemExit(main())
