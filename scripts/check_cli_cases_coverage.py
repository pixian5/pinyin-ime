#!/usr/bin/env python3
"""
check_cli_cases_coverage.py — 出字核对用例集的「覆盖面守卫」（只读）。

动机（v0.9.600）：
  0.9.599 把三通道的安装后出字核对从「取期望文件开头 10 条」改成「长句 / 撇号多音 / 短码」
  分组轮流取。但分组有个静默退化：某组用例被删光时，取例逻辑会**按原序补齐**，照样 10 例、
  照样全绿——覆盖面缩水这件事没有任何信号。

  这里把「用例集本身有没有料」变成门禁项：短码 / 撇号 / 长句各要有最小条数。
  它不验出字对不对（那是 cli_top1_check 的事），只验「用来验的东西还在」。

用法：
  python3 scripts/check_cli_cases_coverage.py                 # 一行结论；不足 exit 3
  python3 scripts/check_cli_cases_coverage.py --cases X.tsv   # 指定用例文件（自测用）
  python3 scripts/check_cli_cases_coverage.py --json
退出码：0 覆盖足够；2 用例文件读不到；3 某组条数不足。
"""
import argparse
import json
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_CASES = REPO / "bench" / "snapshots" / "cli_expected.tsv"

# 各组最小条数：够 10 例里每组都能占到名额，又不至于把用例集体积顶大
MIN_SHORT = 3
MIN_APOSTROPHE = 2
MIN_LONG = 3


def read_pins(path: Path) -> list[str]:
    """用例文件 → 拼音列表（跳过注释与空行，只看第一列）。"""
    pins = []
    with path.open(encoding="utf-8") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            pins.append(line.split("\t")[0])
    return pins


def classify(pins: list[str]) -> dict[str, int]:
    """按客观特征分组（与 packaging/lib/cli_top1_check.sh 的口径保持一致）。"""
    return {
        "short": sum(1 for p in pins if len(p) <= 3),
        "apostrophe": sum(1 for p in pins if "'" in p),
        "long": sum(1 for p in pins if len(p) >= 12),
    }


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="出字核对用例集覆盖面守卫")
    ap.add_argument("--cases", default=str(DEFAULT_CASES), help="用例文件（默认 bench/snapshots/cli_expected.tsv）")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    path = Path(args.cases)
    if not path.is_file():
        print(f"CLI CASES | 用例文件不存在：{path}", file=sys.stderr)
        return 2
    pins = read_pins(path)
    counts = classify(pins)
    mins = {"short": MIN_SHORT, "apostrophe": MIN_APOSTROPHE, "long": MIN_LONG}
    short_by = {name: counts[name] < mins[name] for name in mins}

    if args.json:
        print(json.dumps({"ok": not any(short_by.values()), "total": len(pins),
                          "counts": counts, "mins": mins}, ensure_ascii=False,
                         separators=(",", ":")))
    else:
        print(f"CLI CASES | 共 {len(pins)} 例 | 短码 {counts['short']}（>= {MIN_SHORT}）"
              f" 撇号 {counts['apostrophe']}（>= {MIN_APOSTROPHE}）"
              f" 长句 {counts['long']}（>= {MIN_LONG}）")
    bad = [name for name, short in short_by.items() if short]
    if bad:
        print(f"CLI CASES | 覆盖面不足：{','.join(bad)} —— 分组取例会静默退化为按序补齐，"
              f"这些路径将不再被装出来的二进制验证", file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
