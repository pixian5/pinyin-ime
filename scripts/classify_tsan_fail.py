#!/usr/bin/env python3
"""只读判定 TSan 退出阶段失败是否属于已知栈。

判据（必须五处同时命中）：
  1) 日志包含 rc=66
  2) 日志包含 ~PinyinIMEEngine
  3) 日志包含 libIMECore
  4) 日志包含 ThreadSanitizer:DEADLYSIGNAL
  5) 日志包含 SEGV on unknown address 0x000000000018
后两项用于排除 allocator CHECK（sanitizer_allocator_primary64.h:744）等同析构点但非 SEGV 的失败。

兜底：日志出现非 0 的 rc，但三项命中全为否时，判 UNKNOWN；
输出 rc 与日志尾部 20 行，避免未知退出码被当成无需处理。

本脚本只打印结论，不改变 CI job 成败；KNOWN / UNKNOWN / UNKNOWN-FAILURE
都返回 0。

用法：
  python3 scripts/classify_tsan_fail.py <log-file>
  python3 scripts/classify_tsan_fail.py --json <log-file>
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

DOC_PATH = "docs/20261205-0705-TSan退出SEGV处置口径-豆包.md"


def main() -> int:
    args = [arg for arg in sys.argv[1:] if arg != "--json"]
    json_output = "--json" in sys.argv[1:]

    if len(args) != 1:
        print(
            "用法: python3 scripts/classify_tsan_fail.py [--json] <log-file>",
            file=sys.stderr,
        )

    log_path = args[0] if len(args) == 1 else ""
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

    rc_matches = re.findall(r"\brc\s*=\s*(-?\d+)\b", text, flags=re.IGNORECASE)
    rc = int(rc_matches[-1]) if rc_matches else None
    # v0.9.302：只有三处字符串命中还不够。分配器 CHECK（free array 上限）
    # 也会带 rc=66 / ~PinyinIMEEngine / libIMECore，但不是已知 SEGV 栈。
    segv_exact = (
        "ThreadSanitizer:DEADLYSIGNAL" in text
        and "ThreadSanitizer: SEGV on unknown address 0x000000000018" in text
    )
    known = all(hits.values()) and segv_exact
    unknown_code = rc is not None and rc != 0 and not any(hits.values())
    tail = text.splitlines()[-20:] if unknown_code else []

    if known:
        verdict = "KNOWN-TSAN-SEGV"
    elif unknown_code:
        verdict = "UNKNOWN"
    else:
        verdict = "UNKNOWN-FAILURE"

    if json_output:
        result = {
            "verdict": verdict,
            "hits": hits,
            "log": log_path,
        }
        if known:
            result["doc"] = DOC_PATH
        if unknown_code:
            result["rc"] = rc
            result["tail"] = tail
        print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    elif known:
        print("VERDICT: KNOWN-TSAN-SEGV")
        print(f"DOC: {DOC_PATH}")
    elif unknown_code:
        print("VERDICT: UNKNOWN")
        for name, matched in hits.items():
            print(f"HIT {name}: {'yes' if matched else 'no'}")
        print(f"RC: {rc}")
        print("TAIL:")
        for line in tail:
            print(line)
    else:
        print("VERDICT: UNKNOWN-FAILURE")
        for name, matched in hits.items():
            print(f"HIT {name}: {'yes' if matched else 'no'}")

    # 只判定、不掩盖：无论结论如何都不改变 job 的失败状态。
    return 0


if __name__ == "__main__":
    sys.exit(main())
