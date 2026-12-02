#!/usr/bin/env python3
"""v0.9.243 矩阵例外校验：只允许显式声明的白名单例外。

规则：
  - 7/7：无例外，直接通过；
  - 6/7：必须且只能有一个失败客户端，且该客户端在 --exception 中声明，
    同时 --reason-file 非空、明确写出该工具名；
  - 其余情况一律失败，禁止静默忽略或把 6/7 伪造成 7/7。

输出 JSON 供 CANDIDATE.json 引用：
  {"passed":6,"total":7,"exceptions":[{tool,reason,classification,...}]}
"""
import argparse
import json
import sys
from pathlib import Path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("matrix_json")
    ap.add_argument("--exception", action="append", default=[],
                    help="允许的客户端名，可重复")
    ap.add_argument("--reason-file", required=True)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    data = json.loads(Path(args.matrix_json).read_text())
    rows = data.get("rows") or []
    failed = [r for r in rows if not r.get("pass")]
    passed = sum(1 for r in rows if r.get("pass"))
    total = len(rows)

    if total != 7:
        raise SystemExit(f"矩阵 rows={total}，期望 7")
    if not failed:
        result = {"passed": passed, "total": total, "exceptions": []}
        Path(args.out).write_text(json.dumps(result, ensure_ascii=False, indent=2))
        print(json.dumps(result, ensure_ascii=False))
        return 0

    reason_path = Path(args.reason_file)
    if not reason_path.is_file():
        raise SystemExit(f"例外原因文件不存在: {reason_path}")
    reason = reason_path.read_text(errors="ignore").strip()
    if not reason:
        raise SystemExit(f"例外原因文件为空: {reason_path}")

    declared = [x.strip() for x in args.exception if x.strip()]
    if not declared:
        raise SystemExit("矩阵未通过且未声明 --matrix-exception")

    # 用户要求的是 6/7 白名单例外；5/7 或以下不允许用例外蒙混。
    if passed != 6 or len(failed) != 1:
        raise SystemExit(
            "矩阵失败数超过白名单例外能力: passed=%d/7, failed=%s"
            % (passed, ",".join(r.get("app", "?") for r in failed)))
    tool = failed[0].get("app", "")
    if tool not in declared:
        raise SystemExit(f"失败客户端未在例外白名单: {tool}")
    if tool not in reason:
        raise SystemExit(f"原因文件未明确写出工具名 {tool}")

    row = failed[0]
    idle = row.get("idle") or {}
    result = {
        "passed": passed,
        "total": total,
        "exceptions": [{
            "tool": tool,
            "ready_method": row.get("ready_method", ""),
            "failed_checks": [k for k, v in (row.get("checks") or {}).items()
                              if not v],
            "reasons": row.get("reasons") or [],
            "idle": {
                "last_key_ms": idle.get("last_key_ms"),
                "last_at": idle.get("last_at"),
                "delta_ms": idle.get("delta_ms"),
                "attempts": idle.get("attempts"),
            },
            "classification": "test-injection-limitation",
            "reason": reason,
        }],
    }
    Path(args.out).write_text(json.dumps(result, ensure_ascii=False, indent=2))
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
