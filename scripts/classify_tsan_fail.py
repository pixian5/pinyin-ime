#!/usr/bin/env python3
"""只读判定 TSan 退出阶段失败是否属于已知栈。

判据（必须三处同时命中）：
  1) 日志包含 rc=66
  2) 日志包含 ~PinyinIMEEngine
  3) 日志包含 libIMECore

本脚本只打印结论，不改变 CI job 成败；KNOWN 与 UNKNOWN 都返回 0。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

DOC_PATH = "docs/20261205-0705-TSan退出SEGV处置口径-豆包.md"


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: python3 scripts/classify_tsan_fail.py <log-file>", file=sys.stderr)

    log_path = sys.argv[1] if len(sys.argv) == 2 else ""
    text = ""
    if log_path:
        try:
            text = Path(log_path).read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            print(f"WARN: 无法读取日志 {log_path}: {exc}", file=sys.stderr)
    else:
        print("WARN: 未提供日志文件，按 UNKNOWN-FAILURE 处理", file=sys.stderr)

    hits = {
        "rc=66": bool(re.search(r"\brc\s*=\s*66\b", text)),
        "~PinyinIMEEngine": "~PinyinIMEEngine" in text,
        "libIMECore": "libIMECore" in text,
    }

    if all(hits.values()):
        print("VERDICT: KNOWN-TSAN-SEGV")
        print(f"DOC: {DOC_PATH}")
    else:
        print("VERDICT: UNKNOWN-FAILURE")
        for name, matched in hits.items():
            print(f"HIT {name}: {'yes' if matched else 'no'}")

    # 只判定、不掩盖：无论结论如何都不改变 job 的失败状态。
    return 0


if __name__ == "__main__":
    sys.exit(main())
