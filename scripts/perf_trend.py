#!/usr/bin/env python3
"""把一次稳定门禁的结果追加到趋势 TSV，或合并 CI artifact。

本机表 bench/perf-trend.tsv 只收 10 次以上采样、thr=trend_thr_ms（默认 4.0）的稳定中位行；
CI 表 bench/perf-trend-ci.tsv 收 env=ci、runs>=3 的行（--min-runs 3），
不同 thr_ms 的行都保留；比较/汇总时按 thr_ms 分组，不能跨组算均值。
gate-stable.sh 在对应分支自动调用。也可以用 --json 从 stdin 读字段，
用 --merge 把 perf-trend-ci-<run>.tsv 合并进目标表，或做 dry-run/补记。
v0.9.380 起表为 18 列，末列 judge 记录该行是被 ratio/relative/abs 哪条规则判的
（ratio 成为默认后，thr_ms 相同已不足以区分判定语义）；16/17 列旧行读入补 unknown。
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from datetime import datetime
from pathlib import Path

import perf_thresholds

_CFG = perf_thresholds.load()

HEADER = (
    "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\t"
    "thr_ms\tp50_ms\tp95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\t"
    "margin_pct\truns\tsource\tover_thr\tjudge"
)
# v0.9.380：第 18 列 judge（ratio/relative/abs/unknown），与 history 第 17 列同义，
# 因为 ratio 模式成为默认后「thr_ms 相等」已不足以说明这行是被哪条规则判的。
HEADER_17 = HEADER.rsplit("\t", 1)[0]
LEGACY_HEADER = HEADER_17.rsplit("\t", 1)[0]
# 旧 17 列表头：最后一列历史名为 over_cap，读入时自动迁移为 over_thr。
OLD_HEADER = LEGACY_HEADER + "\tover_cap"
COLUMNS = HEADER.split("\t")
JUDGES = {"ratio", "relative", "abs", "unknown"}
# 趋势表允许同一 env 下存在多个 thr_ms；任何汇总都必须先按 thr_ms 分组。


def fail(message: str) -> "None":
    print(f"TREND FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def text(value, name: str) -> str:
    result = str(value).strip()
    if not result or "\t" in result or "\n" in result or "\r" in result:
        fail(f"{name} 为空或含非法制表/换行符")
    return result


def number(value, name: str, *, minimum: float | None = None) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError):
        fail(f"{name} 不是数字: {value!r}")
    if not math.isfinite(result):
        fail(f"{name} 不是有限数字: {value!r}")
    if minimum is not None and result < minimum:
        fail(f"{name} 小于 {minimum}: {result}")
    return result


def integer(value, name: str, *, minimum: int) -> int:
    try:
        result = int(str(value))
    except (TypeError, ValueError):
        fail(f"{name} 不是整数: {value!r}")
    if result < minimum:
        fail(f"{name} 小于 {minimum}: {result}")
    return result


def build_row(payload: dict, *, min_runs: int = 10) -> str:
    version = text(payload.get("version", ""), "version")
    timestamp = text(payload.get("timestamp", ""), "timestamp")
    env = text(payload.get("env", ""), "env")
    if env not in {"local", "ci"}:
        fail(f"env 必须是 local/ci: {env}")
    host_cpu = text(payload.get("host_cpu", ""), "host_cpu")
    cores = integer(payload.get("cores", ""), "cores", minimum=1)
    host_name = text(payload.get("host_name", ""), "host_name")
    load1 = text(payload.get("load1", ""), "load1")
    thr = number(payload.get("thr_ms", ""), "thr_ms", minimum=0.001)
    p50 = number(payload.get("p50_ms", ""), "p50_ms", minimum=0.0)
    p95_min = number(payload.get("p95_min_ms", ""), "p95_min_ms", minimum=0.0)
    p95_median = number(
        payload.get("p95_median_ms", ""), "p95_median_ms", minimum=0.0
    )
    p95_max = number(payload.get("p95_max_ms", ""), "p95_max_ms", minimum=0.0)
    cv = number(payload.get("cv_pct", ""), "cv_pct", minimum=0.0)
    margin = number(payload.get("margin_pct", ""), "margin_pct")
    runs = integer(payload.get("runs", ""), "runs", minimum=min_runs)
    source = text(payload.get("source", ""), "source")
    # 新键 over_thr；兼容旧生产者仍在发的 over_cap。
    raw_over = payload.get("over_thr", payload.get("over_cap", "-"))
    raw_over = str(raw_over).strip()
    if raw_over == "-":
        over_thr = "-"
    else:
        over_thr_value = integer(raw_over, "over_thr", minimum=0)
        if over_thr_value > runs:
            fail(f"over_thr {over_thr_value} 大于 runs {runs}")
        over_thr = str(over_thr_value)

    if not (p95_min <= p95_median <= p95_max):
        fail(
            "p95 范围不单调: "
            f"{p95_min} <= {p95_median} <= {p95_max} 不成立"
        )
    if abs((thr - p95_median) / thr * 100.0 - margin) > 0.03:
        fail(
            f"margin 与 thr/p95 不一致: thr={thr} p95={p95_median} "
            f"margin={margin}"
        )

    # 缺省 unknown：兼容只发 16/17 列字段的旧生产者。
    judge = str(payload.get("judge", "") or "").strip().lower() or "unknown"
    if judge not in JUDGES:
        fail(f"judge 必须是 {'/'.join(sorted(JUDGES))}: {judge}")

    fields = [
        version,
        timestamp,
        env,
        host_cpu,
        str(cores),
        host_name,
        load1,
        f"{thr:.3f}",
        f"{p50:.3f}",
        f"{p95_min:.3f}",
        f"{p95_median:.3f}",
        f"{p95_max:.3f}",
        f"{cv:.2f}",
        f"{margin:.2f}",
        str(runs),
        source,
        over_thr,
        judge,
    ]
    if len(fields) != len(COLUMNS):
        fail(f"列数错误: {len(fields)} != {len(COLUMNS)}")
    return "\t".join(fields)


def validate_row(line: str, where: str) -> None:
    fields = line.split("\t")
    if len(fields) != len(COLUMNS):
        fail(f"{where}: 列数不是 {len(COLUMNS)}")
    payload = dict(zip(COLUMNS, fields))
    build_row(payload, min_runs=1)


def upgrade_row(line: str, header: str) -> str:
    """把 16/17 列旧行补齐到当前 18 列（judge=unknown），不改列含义。"""
    if header == HEADER:
        return line
    if header == LEGACY_HEADER:
        return line + "\t-\tunknown"   # 无 over_thr 列：补 `-`，再补 judge
    if header in (OLD_HEADER, HEADER_17):
        return line + "\tunknown"
    fail(f"表头不匹配: {header!r}")
    return line


def existing_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        return []
    header = lines[0].lstrip("\ufeff")
    if header != HEADER:
        if header not in (OLD_HEADER, HEADER_17, LEGACY_HEADER):
            fail(f"{path} 表头不匹配")
        note = (
            "over_cap -> over_thr, +judge"
            if header == OLD_HEADER
            else ("+judge" if header == HEADER_17 else "- -> over_thr, +judge")
        )
        lines = [HEADER] + [upgrade_row(line, header) for line in lines[1:]]
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"TREND MIGRATE | {path} | {note} | rows {len(lines) - 1}")
    for lineno, line in enumerate(lines[1:], start=2):
        if not line:
            continue
        validate_row(line, f"{path} 第 {lineno} 行")
    return lines


def status(path: Path) -> int:
    """打印趋势表新鲜度：行数、末行版本/判定/来源/时间戳、距今小时数。

    v0.9.381：0.9.380 修好的那次停更，CI 每个 run 都 success，只是趋势行在写入前
    被准入门槛拒掉，表连续 20 多个 run 没长一行而没人发现。开工快照只数行数看不出
    「表不动了」，所以把末行年龄做成可解析字段，交给 gate-status 判 stale。

    输出单行、空格分隔、`|` 分段；source 里的空格替换成 `_`，方便按空格取字段。
    空表/文件不存在也返回 0，三项给 `-`，绝不阻塞开工。
    """
    rows: list[str] = []
    if path.exists():
        lines = existing_lines(path)       # 顺带把 16/17 列旧表头迁到 18 列
        rows = [line for line in lines[1:] if line]
    if not rows:
        print(
            f"TREND STATUS | file {path} | rows 0 | last - | "
            "version - | judge - | source - | age_h -"
        )
        return 0
    payload = dict(zip(COLUMNS, rows[-1].split("\t")))
    ts = payload["timestamp"]
    try:
        stamp = datetime.fromisoformat(ts)
    except ValueError:
        fail(f"{path} 末行时间戳无法解析: {ts!r}")
    if stamp.tzinfo is None:
        fail(f"{path} 末行时间戳缺少时区: {ts!r}")
    age_h = (datetime.now(stamp.tzinfo) - stamp).total_seconds() / 3600.0
    source = payload["source"].replace(" ", "_")
    print(
        f"TREND STATUS | file {path} | rows {len(rows)} | last {ts} | "
        f"version {payload['version']} | judge {payload['judge']} | "
        f"source {source} | age_h {age_h:.1f}"
    )
    return 0


def record(path: Path, row: str, *, dry_run: bool) -> int:
    lines = existing_lines(path)
    if row in lines:
        print(f"TREND SKIP | duplicate | {path}")
        return 0
    if dry_run:
        print(f"TREND DRY-RUN | {path} | {row}")
        return 0
    path.parent.mkdir(parents=True, exist_ok=True)
    new_file = not path.exists() or path.stat().st_size == 0
    with path.open("a", encoding="utf-8") as handle:
        if new_file:
            handle.write(HEADER + "\n")
        handle.write(row + "\n")
    fields = row.split("\t")
    print(
        f"TREND RECORDED | file {path} | version {fields[0]} | "
        f"p95 {fields[10]}ms | margin {fields[13]}% | runs {fields[14]} | "
        f"over-thr {fields[16]} | judge {fields[17]}"
    )
    return 0


def export_legacy(source: Path, out: Path | None) -> int:
    """导出旧表头（末列 over_cap）的副本，供尚未迁移的外部消费方继续读取。

    只换表头名与输出位置，行内容与列序不变（judge 列丢弃）；16 列旧 artifact 自动补 `-`。
    """
    if not source.exists():
        fail(f"{source} 不存在")
    lines = source.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        fail(f"{source} 为空")
    header = lines[0].lstrip("\ufeff")
    if header not in (HEADER, OLD_HEADER, HEADER_17, LEGACY_HEADER):
        fail(f"{source} 表头不匹配")
    rows: list[str] = []
    for lineno, line in enumerate(lines[1:], start=2):
        if not line:
            continue
        upgraded = upgrade_row(line, header)
        validate_row(upgraded, f"{source} 第 {lineno} 行")
        rows.append("\t".join(upgraded.split("\t")[:17]))  # 砍掉 judge
    payload = "\n".join([OLD_HEADER, *rows]) + "\n"
    if out is None:
        sys.stdout.write(payload)
        print(
            f"TREND EXPORT LEGACY | {source} | rows {len(rows)} | stdout",
            file=sys.stderr,
        )
    else:
        out.write_text(payload, encoding="utf-8")
        print(f"TREND EXPORT LEGACY | {source} | rows {len(rows)} | {out}")
    return 0


def merge_trend(path: Path, artifact: Path, *, dry_run: bool) -> int:
    lines = existing_lines(path)
    artifact_lines = artifact.read_text(encoding="utf-8", errors="replace").splitlines()
    if not artifact_lines:
        fail(f"{artifact} 为空")
    artifact_header = artifact_lines[0].lstrip("\ufeff")
    if artifact_header not in (HEADER, HEADER_17, LEGACY_HEADER, OLD_HEADER):
        fail(f"{artifact} 表头不匹配")
    added: list[str] = []
    existing = set(lines)
    for lineno, line in enumerate(artifact_lines[1:], start=2):
        if not line:
            continue
        line = upgrade_row(line, artifact_header)
        validate_row(line, f"{artifact} 第 {lineno} 行")
        if line in existing or line in added:
            continue
        added.append(line)
    existing_rows = len([line for line in lines[1:] if line])
    total = existing_rows + len(added)
    if dry_run:
        print(f"MERGE TREND DRY-RUN | source {artifact} | added {len(added)} | total {total}")
        return 0
    if not added:
        print(f"MERGE TREND | source {artifact} | added 0 | total {total}")
        return 0
    path.parent.mkdir(parents=True, exist_ok=True)
    new_file = not path.exists() or path.stat().st_size == 0
    with path.open("a", encoding="utf-8") as handle:
        if new_file:
            handle.write(HEADER + "\n")
        handle.write("\n".join(added) + "\n")
    print(f"MERGE TREND | source {artifact} | added {len(added)} | total {total}")
    return 0


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="追加稳定门禁趋势行")
    p.add_argument("--trend", default="bench/perf-trend.tsv", help="趋势 TSV 路径")
    p.add_argument("--json", action="store_true", help="从 stdin 读 JSON 字段")
    p.add_argument("--dry-run", action="store_true", help="只打印，不写文件")
    p.add_argument("--merge", metavar="TSV", help="合并另一个趋势 TSV（CI artifact）")
    p.add_argument("--status", action="store_true", help="只打印趋势表新鲜度（行数/末行年龄），不写盘")
    p.add_argument("--export-legacy", action="store_true", help="导出旧表头（末列 over_cap）副本，供旧消费方读取")
    p.add_argument("--out", help="配合 --export-legacy 写文件；缺省输出到 stdout")
    p.add_argument("--min-runs", type=int, default=int(_CFG["trend_min_runs"]), help="最少采样次数（CI 用 3）")
    p.add_argument("--version")
    p.add_argument("--timestamp")
    p.add_argument("--env")
    p.add_argument("--host-cpu")
    p.add_argument("--cores")
    p.add_argument("--host-name")
    p.add_argument("--load1")
    p.add_argument("--thr-ms")
    p.add_argument("--p50-ms")
    p.add_argument("--p95-min-ms")
    p.add_argument("--p95-median-ms")
    p.add_argument("--p95-max-ms")
    p.add_argument("--cv-pct")
    p.add_argument("--margin-pct")
    p.add_argument("--runs")
    p.add_argument("--source")
    p.add_argument("--over-thr", "--over-cap", dest="over_thr", default="-", help="p95 超过当前门禁 thr 的采样次数（旧名 --over-cap 仍兼容）；旧数据可写 -")
    p.add_argument("--judge", default="unknown", choices=sorted(JUDGES), help="这行的判定规则（ratio/relative/abs/unknown）")
    return p


def main() -> int:
    args = parser().parse_args()
    if args.status:
        if args.merge or args.json or args.export_legacy:
            fail("--status 不能与 --merge/--json/--export-legacy 同时使用")
        return status(Path(args.trend))
    if args.export_legacy:
        if args.merge or args.json:
            fail("--export-legacy 不能与 --merge/--json 同时使用")
        return export_legacy(Path(args.trend), Path(args.out) if args.out else None)
    if args.merge:
        if args.json:
            fail("--merge 与 --json 不能同时使用")
        return merge_trend(Path(args.trend), Path(args.merge), dry_run=args.dry_run)
    if args.min_runs < 1:
        fail(f"--min-runs 必须 >=1: {args.min_runs}")
    if args.json:
        try:
            payload = json.load(sys.stdin)
        except json.JSONDecodeError as exc:
            fail(f"stdin JSON 解析失败: {exc}")
        if not isinstance(payload, dict):
            fail("stdin JSON 必须是对象")
    else:
        payload = {
            "version": args.version,
            "timestamp": args.timestamp
            or datetime.now().astimezone().isoformat(timespec="seconds"),
            "env": args.env,
            "host_cpu": args.host_cpu,
            "cores": args.cores,
            "host_name": args.host_name,
            "load1": args.load1,
            "thr_ms": args.thr_ms,
            "p50_ms": args.p50_ms,
            "p95_min_ms": args.p95_min_ms,
            "p95_median_ms": args.p95_median_ms,
            "p95_max_ms": args.p95_max_ms,
            "cv_pct": args.cv_pct,
            "margin_pct": args.margin_pct,
            "runs": args.runs,
            "source": args.source,
            "over_thr": args.over_thr,
            "judge": args.judge,
        }
    row = build_row(payload, min_runs=args.min_runs)
    return record(Path(args.trend), row, dry_run=args.dry_run)


if __name__ == "__main__":
    raise SystemExit(main())
