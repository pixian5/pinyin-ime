#!/usr/bin/env python3
"""把一次稳定门禁的结果追加到趋势 TSV，或合并 CI artifact。

本机表 bench/perf-trend.tsv 只收 10 次以上采样、thr=trend_thr_ms（默认 4.0）的稳定中位行；
CI 表 bench/perf-trend-ci.tsv 收 env=ci、runs>=3 的行（--min-runs 3），
不同 thr_ms 的行都保留；比较/汇总时按 thr_ms 分组，不能跨组算均值。
gate-stable.sh 在对应分支自动调用。也可以用 --json 从 stdin 读字段，
用 --merge 把 perf-trend-ci-<run>.tsv 合并进目标表，或做 dry-run/补记。
v0.9.380 起表为 18 列，末列 judge 记录该行是被 ratio/relative/abs 哪条规则判的
（ratio 成为默认后，thr_ms 相同已不足以区分判定语义）；16/17 列旧行读入补 unknown。
v0.9.384 起 --drift 提供该表第一个分析型消费方：按 env+机型+核数+judge+data 分组，比「利用率」p95_median/thr（thr 已含该宿主基线），末行 vs 前 window 行中位。
v0.9.391 起表为 19 列，末列 data（host/chroot/unknown）与 history 第 18 列同义：chroot 行的 thr 是
「借宿主基线 ×1.15」（seed 起步），利用率与 host 行不可比，混进同一个分组必然读出假漂移；
18 列旧行读入补 unknown（读侧 unknown 归 host 家族，与 history 口径一致）。
v0.9.417 起 --drift 对同一 CI run 的多个 attempt 去重，只留最高 attempt，避免重跑重复计权。
v0.9.385 起 --drift 每行都带 ascii 的 `reason <token>`（empty/no-rows/no-judge/few/-）与行尾 `note <中文>`，
供 gate-status.sh 直接按字段消费；unknown 不再只能从中文括号里猜。
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from datetime import datetime
from pathlib import Path

import perf_thresholds

_CFG = perf_thresholds.load()

HEADER_18 = (
    "version\ttimestamp\tenv\thost_cpu\tcores\thost_name\tload1\t"
    "thr_ms\tp50_ms\tp95_min_ms\tp95_median_ms\tp95_max_ms\tcv_pct\t"
    "margin_pct\truns\tsource\tover_thr\tjudge"
)
# v0.9.391：第 19 列 data（host/chroot/unknown）。0.9.390 给 chroot 首跑加了 seed
# 起步口径后，chroot 行会开始进趋势表，而它的 thr 是「借宿主基线 ×1.15」——
# 与 host 行同列不同义，不记口径就只能靠 thr 数字猜，`--drift` 会把换数据读成快 15%。
HEADER = HEADER_18 + "\tdata"
# v0.9.380：第 18 列 judge（ratio/relative/abs/unknown），与 history 第 17 列同义，
# 因为 ratio 模式成为默认后「thr_ms 相等」已不足以说明这行是被哪条规则判的。
HEADER_17 = HEADER_18.rsplit("\t", 1)[0]
LEGACY_HEADER = HEADER_17.rsplit("\t", 1)[0]
# 旧 17 列表头：最后一列历史名为 over_cap，读入时自动迁移为 over_thr。
OLD_HEADER = LEGACY_HEADER + "\tover_cap"
COLUMNS = HEADER.split("\t")
JUDGES = {"ratio", "relative", "abs", "unknown"}
DATAS = {"host", "chroot", "unknown"}


def data_family(fields: dict[str, str]) -> str:
    """这一行站哪套数据；unknown（18 列旧行）按 host 家族处理，与 history 同口径。"""
    return "chroot" if str(fields.get("data", "")).strip().lower() == "chroot" else "host"

_CI_SOURCE_RE = re.compile(r"ci-run (\d+)(?: a(\d+))?$")


def dedupe_attempts(rows: list[dict[str, str]]) -> tuple[list[dict[str, str]], int]:
    """同一 CI run 的多个 attempt 只留最后/最高 attempt，避免漂移窗口重复计权。

    v0.9.417：趋势表把 attempt 放在 source 文本里（`ci-run <run> a<N>`），
    同 run 的 a1/a2 若都进同一 judge 分组，`--drift` 会把同一提交测两次，
    窗口里重复计权；a2 覆盖 a1 的机器状态时还会把「重跑变快/变慢」读成趋势。
    只对可识别的 CI source 去重；本机 `run <stem>` 与旧无 attempt 行保持不变。
    旧 `ci-run <run>` 视为 attempt 0，遇到同 run 的 aN 时由 aN 取代。
    """
    non_ci: list[tuple[int, dict[str, str]]] = []
    latest: dict[str, tuple[int, int, dict[str, str]]] = {}
    for idx, row in enumerate(rows):
        match = _CI_SOURCE_RE.fullmatch(str(row.get("source", "")).strip())
        if not match:
            non_ci.append((idx, row))
            continue
        run = match.group(1)
        attempt = int(match.group(2) or 0)
        prev = latest.get(run)
        if prev is None or attempt >= prev[0]:
            latest[run] = (attempt, idx, row)
    kept = non_ci + [(idx, row) for _attempt, idx, row in latest.values()]
    kept.sort(key=lambda item: item[0])
    return [row for _idx, row in kept], len(rows) - len(kept)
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

    # 缺省 unknown：兼容只发 16/17/18 列字段的旧生产者（CI artifact 目前仍是 18 列）。
    data = str(payload.get("data", "") or "").strip().lower() or "unknown"
    if data not in DATAS:
        fail(f"data 必须是 {'/'.join(sorted(DATAS))}: {data}")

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
        data,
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
    """把 16/17/18 列旧行补齐到当前 19 列，不改列含义。

    data 一律补 unknown（不是 host）：0.9.391 之前的行无从追溯——虽然事实上那段
    时间只跑过 host，但「事实上」正是 0.9.389 在 history 上拒绝直接写 host 的理由。
    读侧 data_family() 把 unknown 归 host 家族，所以基线与分组行为不变。
    """
    if header == HEADER:
        return line
    if header == HEADER_18:
        return line + "\tunknown"                  # 只缺 data
    if header == LEGACY_HEADER:
        return line + "\t-\tunknown\tunknown"      # 无 over_thr：补 `-`、judge、data
    if header in (OLD_HEADER, HEADER_17):
        return line + "\tunknown\tunknown"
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
        if header not in (HEADER_18, OLD_HEADER, HEADER_17, LEGACY_HEADER):
            fail(f"{path} 表头不匹配")
        if header == HEADER_18:
            note = "+data"
        elif header == OLD_HEADER:
            note = "over_cap -> over_thr, +judge, +data"
        elif header == HEADER_17:
            note = "+judge, +data"
        else:
            note = "- -> over_thr, +judge, +data"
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
            "version - | judge - | data - | source - | age_h -"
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
        f"data {data_family(payload)} | source {source} | age_h {age_h:.1f}"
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
        f"over-thr {fields[16]} | judge {fields[17]} | data {fields[18]}"
    )
    return 0


def drift(
    path: Path,
    *,
    window: int = 5,
    tol: float = 3.0,
    cpu: str | None = None,
    cores: str | None = None,
    data: str | None = None,
) -> int:
    """同一判定口径内的趋势漂移：末行「利用率」相对前 window 行的变化。

    v0.9.384：趋势表此前只有一个消费方 —— `--status` 回答「表还活着吗」，
    没有任何东西回答「最近的样本比之前慢了没有」。直接比 p95_ms 会串味：
    同一张表里并存 abs 行（thr 固定 4.0，天然留 20%+ 余量）与 ratio 行
    （thr = 该宿主基线 × 1.15，余量天生只有 15%），跨口径比 p95 必然是
    「越跑越快」的假信号（本机表 0.9.347 abs 3.019 → 0.9.383 ratio 3.439，
    按 ms 比是 +13.9%，按利用率比只差 0.755 → 0.962 也是假信号，原因同样是
    口径与宿主实例都变了）。

    所以分组键取 `env + host_cpu + cores + judge`，指标取「利用率」
    `p95_median_ms / thr_ms` —— 分母已经把该宿主该口径的基线归一化掉，
    0.95 就是「吃掉了阈值的 95%」，跨宿主可比、跨版本可比。
    只做描述，不做判定，不改阈值；未知就打印 unknown，绝不阻塞开工。
    """
    if window < 1:
        fail(f"--window 必须 >=1: {window}")
    rows: list[dict[str, str]] = []
    if path.exists():
        lines = existing_lines(path)
        rows = [dict(zip(COLUMNS, line.split("\t"))) for line in lines[1:] if line]
    # v0.9.385：unknown 的原因从中文括号里拆成独立的 `reason <token>` 字段。
    # 原因：gate-status.sh 要按字段读这条输出组 DRIFT 行，中文括号里的半句话
    # 一旦被 awk 按空格切开就只剩 `unknown（同口径不足`，谁也不知道该怎么比。
    # token 只用 ascii（empty/no-rows/no-judge/few/-），中文解释挪到行尾 note。
    if not rows:
        print(
            f"TREND DRIFT | file {path} | env - | host - | data - | judge - | n 0 | "
            "reason empty | state unknown | note 空表"
        )
        return 0
    # v0.9.391：只想看某一套数据的漂移时显式过滤。默认取末行所属口径——
    # chroot 行一旦成为末行，host 的漂移就不在快照里，手工查要能指定。
    if data:
        rows = [r for r in rows if data_family(r) == data]
        if not rows:
            print(
                f"TREND DRIFT | file {path} | env - | host - | data {data} | judge - | n 0 | "
                "reason no-rows | state unknown | note 该口径没有行"
            )
            return 0
    if cpu:
        rows = [r for r in rows if r["host_cpu"] == cpu]
        if cores:
            rows = [r for r in rows if r["cores"] == cores]
        if not rows:
            print(
                f"TREND DRIFT | file {path} | host {cpu} | data - | n 0 | "
                "reason no-rows | state unknown | note 该机型没有行"
            )
            return 0
    last = rows[-1]
    fam = data_family(last)
    label = f"{last['host_cpu']}|{last['cores']}"
    # v0.9.391：分组键加上数据口径。chroot 行的 thr 是「借宿主基线 ×1.15」（seed 起步），
    # 与 host 行同列不同义；混在一组按利用率比，会把「换了一套更快的数据」读成
    # 「变快了 10~15%」，与 0.9.384 修掉的那个假信号是同一类病。
    same_fleet = [
        r for r in rows
        if (r["env"], r["host_cpu"], r["cores"], data_family(r))
        == (last["env"], last["host_cpu"], last["cores"], fam)
    ]
    # 口径由「该机型行数最多的、有明确 judge 的行」决定，并列取末行；unknown 旧行一律不参与：
    # abs 行的 thr 是固定 4.0（不随宿主基线走），拿它的利用率跟 ratio 行比必然出假信号
    # （CI 表 5 条 6975P-C 旧行是 4.000/3.400/3.329 混着写的，跨口径比出 +9.0% 的假 up）。
    counts: dict[str, int] = {}
    for r in same_fleet:
        counts[r["judge"]] = counts.get(r["judge"], 0) + 1
    counts.pop("unknown", None)
    if not counts:
        print(
            f"TREND DRIFT | file {path} | env {last['env']} | host {label} | data {fam} | n 0 | "
            f"rows {len(same_fleet)} | reason no-judge | state unknown | "
            "note 只有 judge unknown 的旧行，口径未记录"
        )
        return 0
    top = max(counts.values())
    judge = next(r["judge"] for r in reversed(same_fleet) if counts.get(r["judge"]) == top)
    group = [r for r in same_fleet if r["judge"] == judge]
    skip_judge = len(same_fleet) - len(group)
    group, dropped = dedupe_attempts(group)
    last = group[-1]

    def util(row: dict[str, str]) -> float:
        return float(row["p95_median_ms"]) / float(row["thr_ms"])

    series = [util(r) for r in group]
    head = (
        f"TREND DRIFT | file {path} | env {last['env']} | host {label} | "
        f"data {fam} | judge {judge} | n {len(series)}"
    )
    if len(series) < 2:
        print(
            f"{head} | skip-judge {skip_judge} | reason few | state unknown | "
            "note 同口径不足 2 行，攒够再看"
            + (f" | dedupe {dropped}" if dropped else "")
        )
        return 0
    prev = series[-(window + 1) : -1] or series[:-1]
    prev_sorted = sorted(prev)
    mid = len(prev_sorted) // 2
    prev_med = (
        prev_sorted[mid]
        if len(prev_sorted) % 2
        else (prev_sorted[mid - 1] + prev_sorted[mid]) / 2
    )
    delta = (series[-1] - prev_med) / prev_med * 100
    state = "flat" if abs(delta) <= tol else ("up" if delta > 0 else "down")
    print(
        f"{head} | skip-judge {skip_judge} | window {window} | prev-n {len(prev)} | "
        f"last {series[-1]:.3f} | prev-med {prev_med:.3f} | delta {delta:+.1f}% | "
        f"tol {tol:.1f}% | reason - | state {state}"
        + (f" | dedupe {dropped}" if dropped else "")
    )
    return 0


def export_legacy(source: Path, out: Path | None) -> int:
    """导出旧表头（末列 over_cap）的副本，供尚未迁移的外部消费方继续读取。

    只换表头名与输出位置，行内容与列序不变（judge、data 两列丢弃）；16 列旧 artifact 自动补 `-`。
    """
    if not source.exists():
        fail(f"{source} 不存在")
    lines = source.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        fail(f"{source} 为空")
    header = lines[0].lstrip("\ufeff")
    if header not in (HEADER, HEADER_18, OLD_HEADER, HEADER_17, LEGACY_HEADER):
        fail(f"{source} 表头不匹配")
    rows: list[str] = []
    for lineno, line in enumerate(lines[1:], start=2):
        if not line:
            continue
        upgraded = upgrade_row(line, header)
        validate_row(upgraded, f"{source} 第 {lineno} 行")
        rows.append("\t".join(upgraded.split("\t")[:17]))  # 砍掉 judge 与 data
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


def expect_source(line: str, where: str, expect_run: str, expect_attempt: str) -> None:
    """只校验真正新增的行：source 必须是本次下载的 ci-run 及其 attempt。"""
    fields = dict(zip(COLUMNS, line.split("\t")))
    source = fields.get("source", "").strip()
    match = _CI_SOURCE_RE.fullmatch(source)
    if not match:
        fail(f"{where}: source 不是 ci-run <run> [a<attempt>]: {source!r}")
    run = match.group(1)
    attempt = int(match.group(2) or 0)
    if expect_run and run != expect_run:
        fail(f"{where}: source run={run} 与期望 {expect_run} 不一致")
    if expect_attempt:
        want = int(expect_attempt)
        if attempt != want and not (attempt == 0 and want == 1):
            fail(f"{where}: source attempt={attempt or '-'} 与期望 {want} 不一致")


def merge_trend(
    path: Path,
    artifact: Path,
    *,
    dry_run: bool,
    expect_run: str = "",
    expect_attempt: str = "",
) -> int:
    lines = existing_lines(path)
    artifact_lines = artifact.read_text(encoding="utf-8", errors="replace").splitlines()
    if not artifact_lines:
        fail(f"{artifact} 为空")
    artifact_header = artifact_lines[0].lstrip("\ufeff")
    if artifact_header not in (HEADER, HEADER_18, HEADER_17, LEGACY_HEADER, OLD_HEADER):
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
        if expect_run or expect_attempt:
            expect_source(line, f"{artifact} 第 {lineno} 行", expect_run, expect_attempt)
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
    p.add_argument("--expect-run", help="配合 --merge：新增行 source 必须属于该 run")
    p.add_argument("--expect-attempt", help="配合 --merge：新增行 source 必须属于该 attempt")
    p.add_argument("--status", action="store_true", help="只打印趋势表新鲜度（行数/末行年龄），不写盘")
    p.add_argument("--drift", action="store_true", help="只打印同口径利用率漂移（末行 vs 前 window 行），不写盘")
    p.add_argument("--window", type=int, default=5, help="配合 --drift：前多少行取中位做对照（默认 5）")
    p.add_argument("--drift-tol", type=float, default=3.0, help="配合 --drift：|delta| 超过多少百分比算 up/down（默认 3.0）")
    p.add_argument("--cpu", help="配合 --drift：只看该机型的行（缺省取末行机型）")
    # 与写入侧的 --data 同名会让 dest 冲突，这里分开命名。
    p.add_argument("--data-family", choices=("host", "chroot"),
                   help="配合 --drift：只看该数据口径的行（缺省取末行口径）")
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
    # v0.9.391：这行测的是哪套数据。gate-stable 走 --json 总会带；手敲 CLI 不写就是 unknown。
    p.add_argument("--data", default="unknown", choices=sorted(DATAS), help="这行的数据口径（host/chroot/unknown）")
    return p


def main() -> int:
    args = parser().parse_args()
    if args.status:
        if args.merge or args.json or args.export_legacy or args.drift:
            fail("--status 不能与 --merge/--json/--export-legacy/--drift 同时使用")
        return status(Path(args.trend))
    if args.drift:
        if args.merge or args.json or args.export_legacy:
            fail("--drift 不能与 --merge/--json/--export-legacy 同时使用")
        return drift(
            Path(args.trend),
            window=args.window,
            tol=args.drift_tol,
            cpu=args.cpu,
            cores=args.cores,
            data=args.data_family,
        )
    if (args.expect_run or args.expect_attempt) and not args.merge:
        fail("--expect-run/--expect-attempt 只能配合 --merge 使用")
    if args.expect_attempt and not args.expect_run:
        fail("--expect-attempt 必须同时给 --expect-run")
    if args.export_legacy:
        if args.merge or args.json:
            fail("--export-legacy 不能与 --merge/--json 同时使用")
        return export_legacy(Path(args.trend), Path(args.out) if args.out else None)
    if args.merge:
        if args.json:
            fail("--merge 与 --json 不能同时使用")
        return merge_trend(
            Path(args.trend),
            Path(args.merge),
            dry_run=args.dry_run,
            expect_run=args.expect_run or "",
            expect_attempt=args.expect_attempt or "",
        )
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
            "data": args.data,
            "judge": args.judge,
        }
    row = build_row(payload, min_runs=args.min_runs)
    return record(Path(args.trend), row, dry_run=args.dry_run)


if __name__ == "__main__":
    raise SystemExit(main())
