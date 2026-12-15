#!/usr/bin/env python3
"""
history_shape.py — history 的「读进去多少、丢了多少」单行显形（只读）。

动机（v0.9.471）：
  `gate-threshold.read_rows` 对四种情况直接 `continue`：列数不足、mode 不是门禁口径、
  p95 不是数字、p95<=0。四种全都无声。丢一行的后果是不对称的——
  坏行只是少一条样本，而**丢一条 gate=fail 的行等于抹掉一次红**：
  run 审计的 run-red、连红统计的「最长/当前/重复红」会一起变好看，
  但没人会知道那是数据丢了还是机器真的变快了。

  这个仓库已经为「静默跳过」付过两次学费：0.9.380 趋势表停写 20 多个 run 没人发现，
  0.9.461 测试条数漂移（`GATE_STATUS_TEST` 一直打 OK，实际少跑一条）。
  所以这里把「丢了几行、为什么丢、里面有没有红」压成一行，挂在开工快照里。

口径（与 read_rows 同一份实现，不另写一套）：
  lines      非空且非表头的行数
  used       真正进门禁口径的行数
  bad        short + p95 + nonpos（数据损坏，应当被看见）
  skip-mode  mode 不是 decode-gate/decode-ci（其它 benchmark；也可能是拼写错）
  fail-drop  被跳过的行里 gate=fail 的条数（红证据丢失，单独计数）

用法：
  python3 scripts/history_shape.py                      # 一行，永远打印
  python3 scripts/history_shape.py --only-bad           # 只有 bad>0 或 fail-drop>0 才打印（供快照用）
  python3 scripts/history_shape.py --strict             # bad>0 时 exit 3
  python3 scripts/history_shape.py --json
退出码：0 正常；2 参数/history 不可读；3 --strict 且有坏行。
"""
import argparse
import importlib.util
import json
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_HISTORY = REPO / "bench" / "perf-history.tsv"


def load_gate_module():
    """复用 gate-threshold.py 的读行口径——绝不在诊断脚本里再实现一遍过滤。"""
    path = REPO / "scripts" / "gate-threshold.py"
    spec = importlib.util.spec_from_file_location("_gate_threshold", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def verdict(stats: dict) -> str:
    """坏行 → bad；只有红证据被跳过 → fail-drop；其余 ok。"""
    if stats["bad"]:
        return "bad"
    if stats["fail_drop"]:
        return "fail-drop"
    return "ok"


def shape_line(path: Path, stats: dict) -> str:
    return (
        f"HISTORY SHAPE | file {path} | lines {stats['lines']} | used {stats['used']} | "
        f"bad {stats['bad']} | skip-mode {stats['skip_mode']} | fail-drop {stats['fail_drop']} | "
        f"short {stats['short']} | p95 {stats['p95']} | nonpos {stats['nonpos']} | "
        f"verdict {verdict(stats)}"
    )


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="history 丢行显形（只读）")
    ap.add_argument("--history", default=str(DEFAULT_HISTORY))
    ap.add_argument("--only-bad", action="store_true",
                    help="只有 bad>0 或 fail-drop>0 才打印（开工快照用，避免每次多一行噪音）")
    ap.add_argument("--strict", action="store_true", help="bad>0 时 exit 3")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    path = Path(args.history)
    if not path.exists():
        print(f"HISTORY SHAPE FAIL: 文件不存在 {path}", file=sys.stderr)
        return 2

    gate = load_gate_module()
    _rows, stats = gate.read_rows_with_stats(path)

    if args.json:
        print(json.dumps({"file": str(path), **stats, "verdict": verdict(stats)},
                         ensure_ascii=False))
    else:
        noisy = stats["bad"] > 0 or stats["fail_drop"] > 0
        if not (args.only_bad and not noisy):
            print(shape_line(path, stats))

    if args.strict and stats["bad"] > 0:
        return 3
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
