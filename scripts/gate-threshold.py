#!/usr/bin/env python3
# v0.9.353：默认 ratio：当前宿主 p95 中位 / history 同宿主 p95 中位 > ratio_factor
# 判 fail；无同宿主样本时回退同 CPU+核数分组中位，再回退全局中位。4.0ms 硬 cap
# 仍然优先。legacy relative/abs 仅保留给显式调用和旧测试。
import argparse
import os
import math
import platform
import socket
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path

import lib_bands
import perf_thresholds

HISTORY_FIELDS = 15
try:
    _CFG = perf_thresholds.load()
except perf_thresholds.ThresholdError as exc:
    print(f"GATE THRESHOLD FAIL: {exc}", file=sys.stderr)
    raise SystemExit(2)
DEFAULT_MIN_SAMPLES = int(_CFG["min_samples"])
DEFAULT_WINDOW = int(_CFG["window"])
DEFAULT_FACTOR = float(_CFG["relative_factor"])
DEFAULT_CAP_MS = float(_CFG["cap_ms"])
DEFAULT_GUARD_MS = float(_CFG["relative_guard_ms"])
DEFAULT_RATIO_FACTOR = float(_CFG["ratio_factor"])
DEFAULT_BATCH_P50_MS = float(_CFG["batch_p50_ms"])
DEFAULT_BATCH_P95_MS = float(_CFG["batch_p95_ms"])
DEFAULT_RATIO_GLOBAL = bool(_CFG.get("ratio_global_fallback", False))
# host 级 baseline 启用门槛；默认 1 即旧行为，设 3 可压住单条样本的 ratio 抖动。
DEFAULT_HOST_MIN_SAMPLES = int(_CFG.get("host_min_samples", 1))
# group_min_samples（v0.9.376）：cpu-group 层最小样本数；默认 1 = 旧行为。
DEFAULT_GROUP_MIN_SAMPLES = int(_CFG.get("group_min_samples", 1))
# baseline_stat（v0.9.396）：ratio 基线取中位（默认）还是 p75；只影响 ratio。
DEFAULT_BASELINE_STAT = str(_CFG.get("baseline_stat", "median"))
# data_seed（v0.9.390）：chroot 桶为空时是否借同 env 的 host 基线起步。
# 默认 host；off 保留 0.9.389 的行为（直接落 env abs → pin 后自锁）。
DEFAULT_DATA_SEED = str(_CFG.get("data_seed", "host"))
# --budget-sweep 候选（v0.9.378）：现值 3.0、几档更松的常量、以及跟 thr 联动的
# `thr*0.85`（慢实例按自己当时的阈值抬预算，快机器不受影响）。
DEFAULT_BUDGET_CANDIDATES = "3.0,3.2,3.3,3.5,thr*0.85"


def cpu_model() -> str:
    try:
        for line in Path("/proc/cpuinfo").read_text(errors="replace").splitlines():
            if line.lower().startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor().strip()


def cpu_cores() -> int:
    # 与 Node os.cpus().length 对齐：数 /proc/cpuinfo 的逻辑 processor，
    # 不用 os.cpu_count()/sched_getaffinity（taskset -c 1 或容器 quota 会把它压成 1）。
    try:
        n = sum(1 for line in Path("/proc/cpuinfo").read_text(errors="replace").splitlines()
                if line.startswith("processor"))
        if n:
            return n
    except OSError:
        pass
    try:
        return len(os.sched_getaffinity(0)) or 1
    except AttributeError:
        return os.cpu_count() or 1


def host_name() -> str:
    return socket.gethostname()


# history 里被当作门禁数据的 mode 取值（其它 benchmark 的 ipc/split/core 行不进基线）。
GATE_MODES = ("decode-gate", "decode-ci")


def _row_is_fail(cols) -> bool:
    """第 16 列 gate=fail。只用于统计「被跳过的行里有没有红证据」，不参与判定。"""
    return len(cols) > 15 and cols[15].strip().lower() == "fail"


# v0.9.474：skip-mode 里藏着的「自家 mode 拼错」单独显形。
# 背景：写 history 的脚本如果把 mode 写成 `decode-gat` / `decode_gate`，那一行会被当成
# 「别的 benchmark」静默跳过——基线少一条样本、红证据也可能一起消失，而 `HISTORY SHAPE`
# 只报一句 `skip-mode N`，看着和合法的 ipc/split/core 一模一样。这里加一层「长得像不像」
# 的判断，只报警不改判定。
MODE_TYPO_MAX_DIST = 2   # 编辑距离上限（要求两边都够长，见 mode_near_miss）
MODE_TYPO_MIN_LEN = 6    # 太短的 mode（ipc/core）不参与近似判断，避免误报


def _levenshtein(a: str, b: str) -> int:
    """经典编辑距离（插入/删除/替换各算 1），只用于 mode 近似判断，规模个位数。"""
    if a == b:
        return 0
    if len(a) > len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def mode_near_miss(mode: str):
    """mode 不在 GATE_MODES 里时，判断它像不像「自家 mode 拼错了」。

    返回最像的那个已知 mode（提示用），不像则返回 None。三条规则都要求「几乎一样」，
    宁可不报也不误报——把 `ipc`/`split`/`core` 这类真的别的 benchmark 报成拼写错，
    等于天天喊狼来了，最后没人看这行：
      1. 只差分隔符（`decode_gate` / `decode.gate` / `decode gate`）→ 一定是拼错
      2. 前缀关系且长度差 <= 3（`decode-gat` / `decode-gates`）→ 拼错或分叉命名，都该看一眼
      3. 编辑距离 <= 2，且两边长度都 >= MODE_TYPO_MIN_LEN（`decode-gate ` 多空格、`decod-gate`）
    """
    raw = mode or ""
    if raw in GATE_MODES:            # 调用方只在「不在门禁口径」时才会问；双保险
        return None
    low = raw.strip().lower()
    if not low:
        return None

    def _norm(s: str) -> str:            # 去首尾空白 + 分隔符统一成 `-`
        return "".join("-" if c in "_. " else c for c in s.strip().lower())

    for known in GATE_MODES:
        if _norm(raw) == _norm(known):
            return known
    for known in GATE_MODES:
        if low.startswith(known) or known.startswith(low):
            # 前缀相同还不够：`decode` 是 `decode-ci` 的前缀，但它是名字太短而不是拼错。
            # 要求两边至少一致到第 8 个字符（`decode-g` / `decode-c`），才当成拼错/分叉命名。
            common = 0
            for ca, cb in zip(low, known):
                if ca != cb:
                    break
                common += 1
            if common >= 8 and abs(len(low) - len(known)) <= 3:
                return known
    for known in GATE_MODES:
        if min(len(low), len(known)) < MODE_TYPO_MIN_LEN:
            continue
        if _levenshtein(low, known) <= MODE_TYPO_MAX_DIST:
            return known
    return None


def read_rows_with_stats(path: Path):
    """按门禁口径读 history，并如实记下被跳过的行数——丢行不许是静默的。

    v0.9.471：这里一直是「读得到就用、读不到就 continue」，四种跳过理由全都无声无息。
    丢一行的后果不对称：短行/坏 p95 只是少一条样本，而**丢一条 gate=fail 的行等于抹掉一次红**，
    run 审计和连红统计会一起变好看。这个仓库已经为「静默跳过」付过两次学费
    （0.9.380 趋势表停写、0.9.461 测试条数漂移），所以口径统计要跟着读取一起回来。

    分类：
      bad        —— 坏行：列数不足 10 / p95 非数字 / p95<=0（数据损坏，应视为异常）
      skip-mode  —— mode 不是门禁口径（其它 benchmark；但也可能是拼写错，按「跳过」而非「坏」计）
      mode_typo  —— skip-mode 的子集：mode 长得像自家 mode 拼错（v0.9.474，只报不改判定）
      fail_drop  —— 被跳过的行里 gate=fail 的条数（红证据丢失，单独计数）
    """
    stats = {"lines": 0, "used": 0, "bad": 0, "skip_mode": 0, "fail_drop": 0,
             "short": 0, "p95": 0, "nonpos": 0, "mode_typo": 0, "mode_typo_names": []}
    rows = []
    if not path.exists():
        return rows, stats
    for line in path.read_text(errors="replace").splitlines():
        if not line or line.startswith("timestamp\t"):
            continue
        stats["lines"] += 1
        cols = line.split("\t")
        if len(cols) < 10:
            stats["short"] += 1
            stats["bad"] += 1
            # 列数太少，无法判断 gate 列；这种行连红证据都可能被吞掉。
            continue
        if len(cols) < HISTORY_FIELDS:
            cols += [""] * (HISTORY_FIELDS - len(cols))
        if cols[2] not in GATE_MODES:
            stats["skip_mode"] += 1
            near = mode_near_miss(cols[2])
            if near:
                stats["mode_typo"] += 1
                pair = f"{cols[2].strip()}→{near}"
                # 例子最多留 3 个、只留去重后的，免得一行被刷爆
                if pair not in stats["mode_typo_names"] and len(stats["mode_typo_names"]) < 3:
                    stats["mode_typo_names"].append(pair)
            if _row_is_fail(cols):
                stats["fail_drop"] += 1
            continue
        try:
            p95 = float(cols[4])
        except ValueError:
            stats["p95"] += 1
            stats["bad"] += 1
            if _row_is_fail(cols):
                stats["fail_drop"] += 1
            continue
        if p95 <= 0:
            stats["nonpos"] += 1
            stats["bad"] += 1
            if _row_is_fail(cols):
                stats["fail_drop"] += 1
            continue
        stats["used"] += 1
        rows.append(cols)
    return rows, stats


def read_rows(path: Path):
    """只要行、不要统计的老接口：保留给所有既有调用方，口径只有一份。"""
    return read_rows_with_stats(path)[0]


def normalize_cpu(cpu: str) -> str:
    s = cpu.lower()
    for token in ("(r)", "(tm)", "cpu", "processor", "64-core", "32-core", "16-core"):
        s = s.replace(token, " ")
    return " ".join(s.split())


def row_key(row) -> str:
    # host_name 是 key 的一部分：不同 sandbox 即使 CPU/核数相同也不混样。
    return f"{normalize_cpu(row[10].strip())}|{row[11].strip()}|{row[12].strip()}"


def sample_usable(row, cap_ms=None) -> bool:
    """只让通过口径的旧样本进入阈值窗口。

    cap_ms（v0.9.454）：样本筛选用的 cap 上限；None 用生产配置 DEFAULT_CAP_MS。
    回放/审计工具传自定义 cap 时必须同时改这里，否则「判定用 cap 4.2、样本仍按
    4.0 筛」会让 cap 实验的样本集与判定口径分叉，结论偏保守且静默。

    v0.9.370 起 `gate-stable.sh` 也把门禁失败行落盘（第 16 列 `gate` 写 `fail`），
    目的是让回归在 history/趋势里留痕；这些行必须挡在基线之外，否则失败样本
    会把宿主中位（或分组中位）拖高，等于自己抬高门槛、掩盖真实回归（自伤）。
    旧 history 没有 gate 列、或写的是 `unknown` 时按“未标记”处理，继续走下面的
    数值兜底（负 margin、超 cap、margin 不一致）。
    """
    if len(row) > 15 and row[15].strip().lower() == "fail":
        return False
    cap_limit = float(DEFAULT_CAP_MS if cap_ms is None else cap_ms)
    try:
        p95 = float(row[4])
        thr = float(row[8])
        margin = float(row[9])
    except (IndexError, ValueError):
        return False
    if p95 <= 0 or thr <= 0 or thr > cap_limit:
        return False
    if margin < 0:
        return False
    calculated = (thr - p95) / thr * 100.0
    if abs(calculated - margin) > 0.1:
        return False
    return True


def host_key_matches(row) -> bool:
    """history 的 host 指纹必须与 CPU/核数列一致；空指纹是旧行，保留。"""
    fingerprint = row[13].strip()
    if not fingerprint:
        return True
    parts = fingerprint.split("|")
    if len(parts) != 3 or not parts[2].strip():
        return False
    return (
        normalize_cpu(parts[0]) == normalize_cpu(row[10].strip())
        and parts[1].strip() == row[11].strip()
    )


def recent_host_key(rows, env, current_key):
    """返回该 env 最近的宿主键；仅用于跨 env 展示，不参与本 env 判定。"""
    env_rows = [r for r in rows if r[7] == env and r[10].strip() and r[11].strip()]
    if env_rows and row_key(env_rows[-1]) == current_key:
        return current_key
    if env_rows:
        return row_key(env_rows[-1])
    return current_key


def baseline_value(values, stat="median"):
    """ratio 基线统计量：median（默认）或 p75（v0.9.396，opt-in）。

    p75 只在样本桶偏小、且当前阈值比桶自身 max 还窄时有意义：9V45 那台 n=9、
    med 1.996 / p75 2.233 / max 2.497，median×1.15=2.295 会把 2/9 条历史样本判红；
    p75×1.15=2.568 与桶自身的宽度的自洽。大样本桶两者接近，默认仍取 median。
    """
    if not values:
        return 0.0
    if stat == "p75":
        if len(values) == 1:
            return values[0]
        # 与 gate-baseline-audit.py 同口径：inclusive 插值，小样本不退化到 max。
        return statistics.quantiles(values, n=4, method="inclusive")[2]
    return statistics.median(values)


def ratio_baseline(rows, key, cpu, cores, host_min_samples=1, group_min_samples=1,
                   allow_global=False, stat="median", cap_ms=None):
    """ratio 基线：当前宿主（样本数需 >= host_min_samples）> 同 CPU/核数分组 > 全局，均只取可用样本。

    v0.9.376：分组层也加样本数门槛 group_min_samples。分组有样本但不足门槛时：
    - allow_global 开着 → 继续回退全局（旧链的下一级）；
    - 否则返回 level="group-skip"（baseline 仍给分组中位，只作诊断），
      由 ratio_pick 落成该 env 的 abs —— 对应待拍板的 A 方案。
    """
    # cap_ms（v0.9.455）：`--cap` 必须同时作用于「谁算可用样本」，否则实验 cap 时
    # 基线集与判定口径分叉（0.9.454 在回放器里修过同一个坑）。
    usable = [row for row in rows if host_key_matches(row) and sample_usable(row, cap_ms=cap_ms)]

    host_values = [float(row[4]) for row in usable if row_key(row) == key]
    if host_values and len(host_values) >= host_min_samples:
        return baseline_value(host_values, stat), "host", len(host_values)

    normalized_cpu = normalize_cpu(cpu)
    group_values = [
        float(row[4]) for row in usable
        if normalize_cpu(row[10].strip()) == normalized_cpu
        and row[11].strip() == str(cores)
    ]
    group_ok = len(group_values) >= group_min_samples
    if group_values and group_ok:
        return baseline_value(group_values, stat), "cpu-group", len(group_values)

    global_values = [float(row[4]) for row in usable]
    if group_values and not allow_global:
        # 分组样本可数但不够门槛：不当基线，也不偷偷借全局中位（跨机型不可比）。
        return baseline_value(group_values, stat), "group-skip", len(group_values)
    if global_values:
        return baseline_value(global_values, stat), "global", len(global_values)
    if group_values:
        return baseline_value(group_values, stat), "group-skip", len(group_values)
    return 0.0, "none", 0


def _parse_ts(text: str):
    """history 第一列是 ISO8601（如 `2026-12-07T20:00:00+08:00`）；解析不了返回 None。

    老行/空列不该让整个门禁崩掉，所以这里是「尽力而为」：拿不到时间就当没有，
    新鲜度字段退化成 `-`，判定完全不受影响。
    """
    s = (text or "").strip()
    if not s:
        return None
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def baseline_pairs(rows, level, key, cpu, cores, cap_ms=None):
    """返回该 level 实际参与取中位的 (时间戳, p95) 对。

    这是 `baseline_spread_values` / `provenance_fields` 的唯一选样口径：分散度
    和新鲜度必须来自同一批样本，否则「n 与 SPREAD 的 n 对不上」这类不一致会
    再次出现（0.9.371 刚为 HISTORY 行修过一次同类问题）。
    时间戳解析失败时给 None，由 provenance_fields 跳过。
    """
    # v0.9.390：`seed-<level>` 表示这批基线是从另一个数据口径借来的（目前只有
    # chroot←host）。剥掉前缀后按内层 level 选样，`--spread/--risk` 才报得出
    # 「借来的这批有多散」；否则首跑 SPREAD 恒为 n 0，等于把最需要看的诊断关掉。
    if level.startswith("seed-"):
        level = level[len("seed-"):]
    usable = [row for row in rows if host_key_matches(row) and sample_usable(row, cap_ms=cap_ms)]
    if level == "host":
        picked = [row for row in usable if row_key(row) == key]
    elif level == "cpu-group":
        normalized_cpu = normalize_cpu(cpu)
        picked = [
            row for row in usable
            if normalize_cpu(row[10].strip()) == normalized_cpu
            and row[11].strip() == str(cores)
        ]
    elif level in ("global", "global-skip"):
        picked = list(usable)
    else:
        picked = []
    return [(_parse_ts(row[0]), float(row[4])) for row in picked]


def baseline_spread_values(rows, level, key, cpu, cores, cap_ms=None):
    """返回该 level 实际参与取中位的样本 p95 列表（--spread 诊断用）。

    只读，不改变阈值判定：目的是让「这批 baseline 到底有多散」可见——同一
    CPU|核数 分组里不同实例的系统性偏移可达 ±20%，与 15% 的 ratio 容差同量级，
    看不到分散度就无法判断一次 fail 是回归还是换了台慢机器。
    """
    return [p95 for _, p95 in baseline_pairs(rows, level, key, cpu, cores, cap_ms=cap_ms)]


def provenance_fields(pairs, now=None):
    """把 (时间戳, p95) 对压成 3 个 tab 字段：since / until / age。

    为什么快照里要报新鲜度：0.9.372 之前排一次 CI 全红，真实原因只有翻 history
    才看得见——该宿主全部可用基线只有 12-07 一条样本（n=1、约三天前、还是全表
    最快的一条），当天同机 p50 已从 1.43 涨到 1.75，于是 ratio 恒在 1.35 以上。
    基线不设过期，样本越老越可能代表另一台机器或另一个负载档位；把「这批样本
    最老/最新一条是什么时候」「距现在多久」直接摆到开工快照上，就不用再靠人肉
    grep 才发现「我在拿三天前的单条样本判今天这台机器」。
    只读诊断，不改变判定。
    """
    stamps = sorted(ts for ts, _ in pairs if ts is not None)
    if not stamps:
        return ["-", "-", "-"]
    if now is None:
        now = datetime.now(timezone.utc)
    oldest, newest = stamps[0], stamps[-1]
    age_days = (now - newest).total_seconds() / 86400.0
    if age_days < 0:  # 时钟漂移/未来样本：不显示负数，按刚采过处理
        age_days = 0.0
    return [
        oldest.strftime("%Y-%m-%dT%H:%M"),
        newest.strftime("%Y-%m-%dT%H:%M"),
        f"{age_days:.1f}d",
    ]


def max_age_field(pairs, now=None):
    """窗口最慢那条（决定 cap 墙余量的那条）距现在多少小时（v0.9.463）。

    为什么单独报这个：`wall` = 离 cap 还剩多少，由窗口 max 定义；但 max 可能是
    一天前测的。0.9.462 实测 EPYC 7763 的 wall 1.7% 由 21.6 小时前的 3.933 定义，
    最近 4 条只有 3.538~3.696（wall 7.6%）——不报墙龄，开工第一眼就会为旧账加保险。
    只读诊断，不改变任何判定。
    """
    usable = [(ts, p95) for ts, p95 in pairs if ts is not None]
    if not usable:
        return ["-"]
    if now is None:
        now = datetime.now(timezone.utc)
    _, max_p95 = max(usable, key=lambda item: item[1])
    max_ts = next(ts for ts, p95 in usable if p95 == max_p95)
    hours = (now - max_ts).total_seconds() / 3600.0
    if hours < 0:  # 时钟漂移/未来样本：不显示负数
        hours = 0.0
    return [f"{hours:.1f}"]


def spread_fields(values):
    """把样本列表压成 6 个 tab 字段：n / min / p25 / med / p75 / max。"""
    if not values:
        return ["0", "0.000", "0.000", "0.000", "0.000", "0.000"]
    ordered = sorted(values)
    if len(ordered) == 1:
        p25 = p75 = ordered[0]
    else:
        # inclusive：端点参与插值，小样本下 p25/p75 不会退化成 min/max。
        p25, _, p75 = statistics.quantiles(ordered, n=4, method="inclusive")
    return [
        str(len(ordered)),
        f"{ordered[0]:.3f}",
        f"{p25:.3f}",
        f"{statistics.median(ordered):.3f}",
        f"{p75:.3f}",
        f"{ordered[-1]:.3f}",
    ]


def risk_fields(values, thr):
    """把同一批 baseline 样本套回当前阈值，压成 4 个 tab 字段（--risk 诊断用）。

    为什么看「自伤率」而不是只看分散度：分散度（--spread）只说样本有多宽，
    真正决定新宿主首跑结果的，是这批历史里有多少条 p95 本身就超过当前 thr。
    新宿主在 history 里 0 条样本（云主机每会话换实例名），首跑只能借分组分布。
    但注意 over 是**静态上界**，不能直接读作首跑误判概率：生产 baseline 取的是
    前序样本中位，宿主攒够样本后就切宿主分支（慢实例自己托住自己），所以整组
    样本里越界的那几条未必落在首跑。要真实首跑代价用 `gate-backtest.py --first-run`
    （0.9.369 实测 EPYC 9Y24|2 首跑 0/10 误判）。只读，不改变阈值、不参与判定。
    """
    if not values:
        return ["0", "0.0", "+0.0", "none"]
    over = sum(1 for value in values if value > thr + 1e-9)
    pct = over / len(values) * 100.0
    worst = max(values)
    margin = (thr / worst - 1.0) * 100.0 if worst > 0 else 0.0
    # 分级只用于人眼快速取舍：0 条 = ok；≤5% = warn（偶发，先看实例）；更多 = high。
    state = "ok" if over == 0 else ("warn" if pct <= 5.0 else "high")
    return [str(over), f"{pct:.1f}", f"{margin:+.1f}", state]


def budget_fields(rows, env, key, cpu, cores, budget_p50, budget_p95, src_prefix="", cap_ms=None):
    """把 batch 绝对预算套到本机实际 p50/p95 上，算余量（--budget 诊断用，只读）。

    为什么单列这条：`gate-decode.js` 的 `absPass()` 除了本 env 的 abs 阈值，还隐含
    卡 batch p50 <= batch_p50_ms、batch p95 <= batch_p95_ms。后两条是**与 baseline
    无关的绝对下限**，不会出现在 ratio 计算里，也不在 `GATE STATUS BASE` 里——所以
    会出现「p95 3.961 < thr 4.000 却 gate=fail」这种表里矛盾的行（本机 batch p50
    3.156 > 3.000）。这条预算在慢机器上比 thr 更早触底，必须提前看见余量。
    样本来源：本机 usable 样本中位；本机没样本（新实例首跑）时退到同 CPU/核数分组中位。
    """
    def med(values):
        vals = sorted(values)
        n = len(vals)
        if n == 0:
            return 0.0
        mid = n // 2
        return vals[mid] if n % 2 else (vals[mid - 1] + vals[mid]) / 2.0

    host_rows = [row for row in rows
                 if row[7] == env and row_key(row) == key
                 and host_key_matches(row) and sample_usable(row, cap_ms=cap_ms)]
    # src_prefix（v0.9.390）：这批 p50/p95 来自被借的数据口径时标 `seed-host`，
    # 否则快照里一串 host 数字分不清是「本口径测的」还是「借来的那套」。
    src = f"{src_prefix}host"
    pool = host_rows
    if not pool:
        pool = [row for row in rows
                if row[7] == env and normalize_cpu(row[10].strip()) == normalize_cpu(cpu)
                and row[11].strip() == str(cores) and sample_usable(row, cap_ms=cap_ms)]
        src = f"{src_prefix}group" if pool else "none"
    if not pool:
        return ["none", "0", f"{budget_p50:.3f}", "0.000", "+0.0",
                f"{budget_p95:.3f}", "0.000", "+0.0", "none"]
    p50 = med([float(row[3]) for row in pool if float(row[3]) > 0])
    p95 = med([float(row[4]) for row in pool])
    hr50 = (budget_p50 / p50 - 1.0) * 100.0 if p50 > 0 else 0.0
    hr95 = (budget_p95 / p95 - 1.0) * 100.0 if p95 > 0 else 0.0
    worst = min(hr50, hr95)
    # 分级：>=10% ok / >=3% warn / >=0 near / <0 over（历史中位就已超预算=必红）。
    state = "ok" if worst >= 10.0 else ("warn" if worst >= 3.0 else ("near" if worst >= 0 else "over"))
    return [src, str(len(pool)), f"{budget_p50:.3f}", f"{p50:.3f}", f"{hr50:+.1f}",
            f"{budget_p95:.3f}", f"{p95:.3f}", f"{hr95:+.1f}", state]


def parse_budget_candidate(text):
    """解析候选预算：`3.3` 这种常量，或 `thr*0.85` 这种按行联动的形态。"""
    raw = text.strip()
    if not raw:
        raise ValueError("空候选")
    if raw.startswith("thr*"):
        factor = float(raw[4:])
        if factor <= 0:
            raise ValueError(f"候选 {raw}: 系数必须 >0")
        return "thr", factor
    value = float(raw)
    if value <= 0:
        raise ValueError(f"候选 {raw}: 预算必须 >0")
    return "abs", value


def budget_sweep(rows, env, candidates, base_p50, cap_ms=None):
    """把候选 batch p50 预算灌回历史，数「会红几条 / 最坏是谁」（--budget-sweep，只读）。

    为什么需要：batch p50 是**绝对**预算，调它是一道配置题。拍板前要能回答
    「放宽到 X 少几条红」「还有没有别的宿主在 X 下依然贴地」——0.9.377 只让当前
    主机的余量可见，看不到别的宿主、也看不到换档后的后果，于是每条候选只能凭感觉挑。
    这里给的是**同一批历史样本上**不同预算的红线条数与最坏宿主，不是预测：样本换了
    数字就换，所以每次现跑，不落盘。
    口径：数本 env **全部** p50>0 的行，连 gate=fail 一起算——问的是「这条预算会不会
    把历史的这一条判红」，与被不被选进基线无关；只数 usable 会把已经红过的行剔掉，
    结果恒偏小（本机那条 p50 3.156 的 fail 行就是这么消失的）。usable 条数单列在表头
    供对照。`thr*0.85` 按每行自己的 thr_ms 联动，且以 base 为地板，即 P0 里那个
    `max(batch_p50_ms, thr*0.85)` 方案——快机器 thr 低，但不会因此比现值更紧。
    """
    pool = [row for row in rows if row[7] == env and float(row[3]) > 0]
    out = []
    for raw in candidates:
        kind, factor = parse_budget_candidate(raw)
        limit_of = ((lambda row: max(base_p50, float(row[8]) * factor)) if kind == "thr"
                    else (lambda row: factor))
        over_rows = [row for row in pool if float(row[3]) > limit_of(row) + 1e-9]
        worst_row, worst_hr = None, None
        for row in pool:
            hr = (limit_of(row) / float(row[3]) - 1.0) * 100.0
            if worst_hr is None or hr < worst_hr:
                worst_row, worst_hr = row, hr
        # 红线散布在哪些宿主：同 hostname 会跨机型复用，只报条数不报机型没意义。
        counts = {}
        for row in over_rows:
            name = row[12].strip() or "-"
            counts[name] = counts.get(name, 0) + 1
        ranked = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
        hosts = ",".join(f"{name}({n})" for name, n in ranked[:3]) or "-"
        if len(ranked) > 3:
            hosts += f",+{len(ranked) - 3}"
        n = len(pool)
        pct = len(over_rows) / n * 100.0 if n else 0.0
        out.append([raw, f"{len(over_rows)}/{n}", f"{pct:.1f}",
                    f"{float(worst_row[3]):.3f}" if worst_row else "0.000",
                    (worst_row[12].strip() or "-") if worst_row else "-",
                    f"{worst_hr:+.1f}" if worst_hr is not None else "+0.0",
                    hosts])
    return len([row for row in pool if sample_usable(row, cap_ms=cap_ms)]), len(pool), out


def ratio_pick(rows, env, key, abs_ms, cap_ms, ratio_factor, cpu, cores,
               host_min_samples=1, allow_global=False, group_min_samples=1,
               seed_rows=None, report=True, stat="median"):
    """返回 ratio 阈值。

    baseline 只认同宿主或同 CPU+核数 分组：跨机型借全局中位会把慢机器误判成
    回归（CI 7763 4c 实测 3.97ms 对全局 3.074ms 即 ratio 1.29）。默认不再回退
    全局，直接走 abs；`--ratio-global` / `ratio_global_fallback: true` 可恢复。

    v0.9.390（seed_rows）：本口径桶完全为空（level none）时，允许拿另一套数据
    口径的样本起步，level 记 `seed-<host|cpu-group>`。这是为 pin 参考数据准备
    的「第一跑」通道：chroot 桶 0 条时旧逻辑落 abs 3.3，而 chroot 实测 p95
    3.31~3.44 本就高于它 → 首跑必红 → fail 行不进基线 → 桶永远是空的。
    只借 host 口径、不借 global，因为跨机型不可比这条规则对两套数据同样成立。
    """
    baseline, level, baseline_n = ratio_baseline(
        rows, key, cpu, cores, host_min_samples, group_min_samples, allow_global, stat,
        cap_ms=cap_ms)
    if level in ("global", "group-skip") and not allow_global:
        # 保留 baseline 数值供诊断，但阈值按本 env 的 abs。
        # `global-skip` = 只有全局可用，被「不回退全局」跳过；`group-skip` = 分组样本
        # 不足 group_min_samples 被跳过（A 方案生效时的典型快照）。两种都要留痕，
        # 否则看快照分不清是「没样本」还是「样本数不够」。
        tag = "global-skip" if level == "global" else "group-skip"
        return (round(min(abs_ms, cap_ms), 1), "abs", 0, 0.0, "none", 0.0, 0.0,
                tag, baseline_n, 0.0)
    if baseline <= 0 and seed_rows:
        # 桶内一条可用样本都没有：借另一口径的同宿主/同分组基线，仍走 ratio。
        # 不借 seed 侧的 global（跨机型不可比），也不放松 ratio_factor——借来的
        # 基线本身已经偏宽松（参考数据 p95 快 3.6~9.6%），再乘系数等于双重放宽。
        seed_baseline, seed_level, seed_n = ratio_baseline(
            seed_rows, key, cpu, cores, host_min_samples, group_min_samples, allow_global, stat,
            cap_ms=cap_ms)
        if seed_baseline > 0 and seed_level in ("host", "cpu-group"):
            seeded_thr = round(min(cap_ms, seed_baseline * ratio_factor), 3)
            # 一次调用会同时算 local/ci 两个阈值，只给真正请求的那个 env 打日志，
            # 否则 `--env local` 会打两行、其中一行是没人看的旁支。
            if report:
                print(
                    f"GATE DATA SEED | env {env} | bucket none "
                    f"| borrow {seed_level} {seed_baseline:.3f} (n {seed_n}) "
                    f"| thr {seeded_thr:.3f} | note 参考数据实测快 3.6~9.6%，借宿主口径偏宽松",
                    file=sys.stderr,
                )
            return (seeded_thr, "ratio", 0, 0.0, "seed", 0.0, seed_baseline,
                    f"seed-{seed_level}", seed_n, seeded_thr)
    if baseline <= 0:
        return round(min(abs_ms, cap_ms), 1), "abs", 0, 0.0, "none", 0.0, 0.0, "none", 0, 0.0
    thr = min(cap_ms, baseline * ratio_factor)
    # 同一宿主样本数供报告；没有同宿主时 local_n 仍记 0。
    host_n = sum(1 for row in rows if row[7] == env and row_key(row) == key
                 and host_key_matches(row) and sample_usable(row, cap_ms=cap_ms))
    latest = 0.0
    for row in rows:
        if row[7] == env and row_key(row) == key and host_key_matches(row) \
                and sample_usable(row, cap_ms=cap_ms):
            latest = float(row[4])
    p50 = 0.0
    if host_n:
        p50 = statistics.median([
            float(row[3]) for row in rows
            if row[7] == env and row_key(row) == key and host_key_matches(row)
            and sample_usable(row, cap_ms=cap_ms) and float(row[3]) > 0
        ] or [0.0])
    return round(thr, 3), "ratio", host_n, latest, ("same" if level == "host" else "none"), p50, baseline, level, baseline_n, thr


def pick(rows, env, key, abs_ms, factor, cap_ms, guard_ms, window, min_samples):
    """只使用当前宿主键的样本。

    key 已包含 CPU|核数|host_name，禁止跨宿主借样本。
    - same：当前宿主窗口 >= min_samples，使用 relative；
    - none：宿主样本不足，回退 env abs。

    relative 结果先按 relative_guard_ms 软护栏封顶，再由 cap_ms 硬封顶；
    软护栏只约束 relative，abs 回退仍按 env abs（不超过 cap）。
    """
    def values_for(k):
        out = []
        p50 = []
        last = 0.0
        for row in rows:
            if row[7] != env or row_key(row) != k:
                continue
            if not host_key_matches(row) or not sample_usable(row, cap_ms=cap_ms):
                continue
            out.append(float(row[4]))
            last = float(row[4])
            try:
                v50 = float(row[3])
            except ValueError:
                v50 = 0.0
            if v50 > 0:
                p50.append(v50)
        return out[-window:], last, p50[-window:]

    vals, latest, p50s = values_for(key)
    n = len(vals)
    p50 = statistics.median(p50s) if p50s else 0.0
    if n >= min_samples:
        raw = statistics.median(vals) * factor
        rel = math.ceil(min(cap_ms, raw) * 10) / 10
        if rel > guard_ms:
            print(
                f"GATE THRESHOLD GUARD | raw {raw:.3f} -> {guard_ms:.1f} "
                f"(cap {cap_ms:.1f})",
                file=sys.stderr,
            )
            rel = guard_ms
        return rel, "relative", n, latest, "same", p50
    # 样本不足只走 abs；不再借同 CPU 的其他 host_name。
    return round(min(abs_ms, cap_ms), 1), "abs", n, latest, "none", p50



def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--env", choices=("local", "ci"), required=True)
    ap.add_argument("--history", required=True)
    ap.add_argument("--abs", type=float, default=float(_CFG["local_abs_ms"]))
    ap.add_argument("--abs-ci", type=float, default=float(_CFG["ci_abs_ms"]))
    ap.add_argument("--factor", type=float, default=DEFAULT_FACTOR)
    ap.add_argument("--cap", type=float, default=DEFAULT_CAP_MS)
    ap.add_argument("--guard", type=float, default=DEFAULT_GUARD_MS,
                    help="relative 软护栏 ms；只约束 relative，不约束 ratio/abs")
    ap.add_argument("--ratio-factor", type=float, default=DEFAULT_RATIO_FACTOR,
                    help="ratio 上限；当前 p95 中位 / baseline 超过它判 fail")
    ap.add_argument("--baseline-stat", choices=("median", "p75"), default=DEFAULT_BASELINE_STAT,
                    help="ratio 基线统计量：median（默认）或 p75（opt-in，只读配置/本参数）")
    ap.add_argument("--window", type=int, default=DEFAULT_WINDOW,
                    help="relative 模式相对阈值的回看窗口条数（仅 --mode relative 生效；ratio/abs 忽略）")
    ap.add_argument("--min-samples", type=int, default=DEFAULT_MIN_SAMPLES,
                    help="relative 模式启用 relative 的最小样本数（仅 --mode relative 生效；ratio/abs 忽略）")
    ap.add_argument("--cpu", default="")
    ap.add_argument("--cores", type=int, default=0)
    ap.add_argument("--host", default="", help=argparse.SUPPRESS)
    ap.add_argument("--host-min-samples", type=int, default=None,
                    help="host 级 baseline 启用门槛（默认读配置，1=旧行为）")
    ap.add_argument("--group-min-samples", type=int, default=None,
                    help="cpu-group 级 baseline 启用门槛（默认读配置，1=旧行为）")
    ap.add_argument("--ratio-global", action=argparse.BooleanOptionalAction, default=None,
                    help="ratio 无同宿主/同 CPU 分组样本时是否回退全局中位（默认读配置，false）")
    ap.add_argument("--mode", choices=("ratio", "relative", "abs"), default="ratio")
    # v0.9.389：按数据口径选基线。host=CLI 自解析（含 0.9.388 及以前无从追溯的老行），
    # chroot=pin 了 chroot 参考数据。两套数据实测 p95 差 3.6~9.6%——同一份代码的
    # ratio 判定会被数据口径翻转（host 1.153/1.174 红、chroot 1.077/1.061 绿），
    # 所以两种样本绝不能混进同一个中位数。
    ap.add_argument("--data", choices=("host", "chroot"), default="host",
                    help="baseline 只取该数据口径的样本（unknown 归 host；默认 host）")
    # v0.9.390：chroot 桶为空时不许直接落 abs（那会自锁），默认借同 env 的 host 基线。
    ap.add_argument("--data-seed", choices=("off", "host"), default=None,
                    help="某口径桶为空时是否借 host 基线起步（默认读配置 data_seed，host）")
    ap.add_argument("--spread", action="store_true",
                    help="追加 baseline 样本分散度 6 字段（n/min/p25/med/p75/max）与新鲜度 3 字段（since/until/age），不改变判定")
    ap.add_argument("--risk", action="store_true",
                    help="追加阈值自伤 4 字段（over/over_pct/worst_margin/state），隐含 --spread，不改变判定")
    ap.add_argument("--batch-p50", type=float, default=DEFAULT_BATCH_P50_MS,
                    help="batch p50 绝对预算（默认读配置 batch_p50_ms）")
    ap.add_argument("--batch-p95", type=float, default=DEFAULT_BATCH_P95_MS,
                    help="batch p95 绝对预算（默认读配置 batch_p95_ms）")
    ap.add_argument("--bands-line", action="store_true",
                    help="只读：只打印一行 `GATE BANDS | …`（本机基线样本的档位），不打 tab 字段")
    ap.add_argument("--band-ms", type=float, default=0.3,
                    help="只读：档位切分间隔（毫秒，默认 0.3）")
    ap.add_argument("--band-age", dest="bands_age", action="store_true", default=True,
                    help="只读：档位带「该档最新样本多久前」（默认开）")
    ap.add_argument("--budget", action="store_true",
                    help="追加 batch 绝对预算 9 字段（src/n/b50/p50/hr50/b95/p95/hr95/state），只读诊断")
    ap.add_argument("--budget-sweep", action="store_true",
                    help="在 stderr 打印 batch p50 候选预算的红线条数与最坏宿主（只读，供拍板）")
    ap.add_argument("--budget-candidates", default=DEFAULT_BUDGET_CANDIDATES,
                    help=f"逗号分隔的候选预算，支持 thr*系数（默认 {DEFAULT_BUDGET_CANDIDATES}）")
    args = ap.parse_args()
    if args.factor <= 1.0:
        print("GATE THRESHOLD FAIL: factor 必须 >1", file=sys.stderr)
        raise SystemExit(2)
    if args.cap <= 0:
        print("GATE THRESHOLD FAIL: cap 必须 >0", file=sys.stderr)
        raise SystemExit(2)
    if args.guard <= 0 or args.guard > args.cap:
        print("GATE THRESHOLD FAIL: guard 必须在 (0, cap] 内", file=sys.stderr)
        raise SystemExit(2)
    if args.ratio_factor <= 1.0:
        print("GATE THRESHOLD FAIL: ratio-factor 必须 >1", file=sys.stderr)
        raise SystemExit(2)
    if args.abs <= 0 or args.abs > args.cap:
        print("GATE THRESHOLD FAIL: abs 必须在 (0, cap] 内", file=sys.stderr)
        raise SystemExit(2)
    if args.abs_ci <= 0 or args.abs_ci > args.cap:
        print("GATE THRESHOLD FAIL: abs-ci 必须在 (0, cap] 内", file=sys.stderr)
        raise SystemExit(2)
    if args.window < 1:
        print(f"GATE THRESHOLD FAIL: window 必须 >=1: {args.window}", file=sys.stderr)
        raise SystemExit(2)
    if args.min_samples < 1:
        print(f"GATE THRESHOLD FAIL: min-samples 必须 >=1: {args.min_samples}", file=sys.stderr)
        raise SystemExit(2)
    # v0.9.498：--window/--min-samples 只被 legacy relative 的 pick() 读取，ratio/abs 模式
    # 静默忽略它们曾让人误以为调了有效参数。这里不改判定、不动 stdout 的 tab 字段，
    # 只在显式传入非默认值时打一行 stderr NOTE；gate-status.sh 传的是配置默认值，不会触发。
    if args.mode != "relative" and (
            args.window != DEFAULT_WINDOW or args.min_samples != DEFAULT_MIN_SAMPLES):
        print(
            f"GATE THRESHOLD NOTE: mode={args.mode} 不使用 --window/--min-samples"
            f"（仅 --mode relative 生效）；忽略 window={args.window} min-samples={args.min_samples}"
            f"（默认 {DEFAULT_WINDOW}/{DEFAULT_MIN_SAMPLES}）",
            file=sys.stderr,
        )

    all_rows = read_rows(Path(args.history))
    # 第 18 列 data 存在时按口径过滤；缺列（<18 列的老表）与 unknown 都算 host。
    def _data_family(row) -> str:
        if len(row) > 17 and row[17].strip().lower() == "chroot":
            return "chroot"
        return "host"
    rows = [row for row in all_rows if _data_family(row) == args.data]
    # v0.9.390：起步口径。只有「当前口径 = chroot、配置允许 seed」才准备借样本，
    # 且方向固定为 chroot←host：参考数据更快，拿它当宿主基线会把阈值偷偷收紧。
    # seed 侧同样按 env 过滤——不同 env 的宿主名/负载档位不可比。
    data_seed = args.data_seed if args.data_seed is not None else DEFAULT_DATA_SEED
    seed_rows = {"local": None, "ci": None}
    if args.data == "chroot" and data_seed == "host":
        for _env in ("local", "ci"):
            seed_rows[_env] = [row for row in all_rows
                               if _data_family(row) == "host" and row[7] == _env]
    sweep = None
    if args.budget_sweep:
        # 候选写错要在跑判定前就失败，别让半条输出先落到 stdout。
        try:
            sweep = budget_sweep(rows, args.env,
                                 [c for c in args.budget_candidates.split(",") if c.strip()],
                                 args.batch_p50, cap_ms=args.cap)
        except ValueError as exc:
            print(f"GATE THRESHOLD FAIL: {exc}", file=sys.stderr)
            raise SystemExit(2)
    cpu = args.cpu or cpu_model()
    cores = args.cores or cpu_cores()
    host = args.host or host_name()
    host_min_samples = args.host_min_samples if args.host_min_samples is not None else DEFAULT_HOST_MIN_SAMPLES
    group_min_samples = (args.group_min_samples if args.group_min_samples is not None
                         else DEFAULT_GROUP_MIN_SAMPLES)
    allow_global = args.ratio_global if args.ratio_global is not None else DEFAULT_RATIO_GLOBAL
    if host_min_samples < 1:
        print(f"GATE THRESHOLD FAIL: host-min-samples 必须 >=1: {host_min_samples}", file=sys.stderr)
        return 2
    if group_min_samples < 1:
        print(f"GATE THRESHOLD FAIL: group-min-samples 必须 >=1: {group_min_samples}", file=sys.stderr)
        return 2
    current_key = f"{normalize_cpu(cpu)}|{cores}|{host}"
    local_key = current_key if args.env == "local" else recent_host_key(rows, "local", current_key)
    ci_key = current_key if args.env == "ci" else recent_host_key(rows, "ci", current_key)

    if args.mode == "abs":
        local_thr, local_mode, local_n, local_p95, local_match = round(min(args.abs, args.cap), 1), "abs", 0, 0.0, "none"
        ci_thr, ci_mode, ci_n, ci_p95, ci_match = round(min(args.abs_ci, args.cap), 1), "abs", 0, 0.0, "none"
        local_p50 = ci_p50 = 0.0
        local_baseline, local_level, local_baseline_n = 0.0, "none", 0
        ci_baseline, ci_level, ci_baseline_n = 0.0, "none", 0
    elif args.mode == "ratio":
        (local_thr, local_mode, local_n, local_p95, local_match, local_p50,
         local_baseline, local_level, local_baseline_n, _) = ratio_pick(
            rows, "local", local_key, args.abs, args.cap, args.ratio_factor, cpu, cores,
            host_min_samples, allow_global, group_min_samples, seed_rows["local"],
            report=(args.env == "local"), stat=args.baseline_stat)
        (ci_thr, ci_mode, ci_n, ci_p95, ci_match, ci_p50,
         ci_baseline, ci_level, ci_baseline_n, _) = ratio_pick(
            rows, "ci", ci_key, args.abs_ci, args.cap, args.ratio_factor, cpu, cores,
            host_min_samples, allow_global, group_min_samples, seed_rows["ci"],
            report=(args.env == "ci"), stat=args.baseline_stat)
    else:
        local_thr, local_mode, local_n, local_p95, local_match, local_p50 = pick(
            rows, "local", local_key, args.abs, args.factor, args.cap, args.guard,
            args.window, args.min_samples)
        ci_thr, ci_mode, ci_n, ci_p95, ci_match, ci_p50 = pick(
            rows, "ci", ci_key, args.abs_ci, args.factor, args.cap, args.guard,
            args.window, args.min_samples)
        local_baseline, local_level, local_baseline_n = 0.0, "none", 0
        ci_baseline, ci_level, ci_baseline_n = 0.0, "none", 0

    mode = local_mode if args.env == "local" else ci_mode
    thr = local_thr if args.env == "local" else ci_thr
    current_match = local_match if args.env == "local" else ci_match
    current_baseline = local_baseline if args.env == "local" else ci_baseline
    current_level = local_level if args.env == "local" else ci_level
    current_baseline_n = local_baseline_n if args.env == "local" else ci_baseline_n
    # v0.9.468：开工快照的档位行。只读，且只打一行——tab 字段那条路径一个字都不动。
    # 0.9.467 之前「本机基线有几档」只有红跑（ci-red-probe）时看得见，开工第一眼看不到；
    # 双峰机器（9V45）在 green-only 基线下必红，而本地快照当时只报 baseline 与 wall，看不出这一点。
    # 报的是「阈值实际用的那批样本」（baseline_pairs 全量），不是最近 window 条——
    # 审计脚本 gate-baseline-audit.py 走 window，两者口径不同但都诚实，行里带 n 供核对。
    if args.bands_line:
        band_rows = rows
        if current_level.startswith("seed-"):
            band_rows = (seed_rows["local"] if args.env == "local" else seed_rows["ci"]) or []
        band_key = local_key if args.env == "local" else ci_key
        # 口径必须与 baseline 同源：直接复用 baseline_pairs，不再自己筛一次样本。
        pairs = baseline_pairs(band_rows, current_level, band_key, cpu, cores, cap_ms=args.cap)
        bands = lib_bands.band_profile(
            [(p95, ts) for ts, p95 in pairs],
            datetime.now(timezone.utc) if args.bands_age else None,
            args.band_ms,
        )
        # 只在 level=host/seed-host 时打印：只有这两档的样本是「这台机器自己」产出的。
        # 回退到 cpu-group/global 时那批样本混着别的实例，打成「本机有 6 档」是假话
        #（本机实测回退时 n 462、6 档，读的人会以为自己的机器有六档）。
        # 单档也不打印：那等于什么都没多说，只会给每次开工多加一行噪音。
        own_host = current_level in ("host", "seed-host")
        if own_host and len(bands) >= 2:
            print(f"GATE BANDS | level {current_level} | n {len(pairs)} | "
                  + lib_bands.render_bands(bands, args.band_ms))
        return
    host_key_ok = "y" if cpu and cores and host else "n"
    # 输出固定 tab 分隔；CPU model 含空格，shell 必须用 IFS=$'\t' 读取。
    fields = [
        f"{thr:.3f}", mode, host_key_ok,
        f"{local_thr:.3f}", f"{ci_thr:.3f}",
        f"{local_p95:.3f}", f"{ci_p95:.3f}",
        str(local_n), str(ci_n),
        cpu, str(cores), host, current_match,
        f"{local_p50:.3f}", f"{ci_p50:.3f}",
        f"{current_baseline:.3f}", current_level, str(current_baseline_n),
    ]
    if args.spread or args.risk:
        spread_key = local_key if args.env == "local" else ci_key
        # v0.9.390：level 带 `seed-` 前缀时，基线样本在另一口径的表里；用错表会
        # 让 SPREAD/RISK 恒报 n 0，恰好把「借来的这批散不散」藏起来。
        spread_rows = rows
        if current_level.startswith("seed-"):
            spread_rows = (seed_rows["local"] if args.env == "local" else seed_rows["ci"]) or []
        spread_pairs = baseline_pairs(spread_rows, current_level, spread_key, cpu, cores,
                                      cap_ms=args.cap)
        spread_values = [p95 for _, p95 in spread_pairs]
        fields += spread_fields(spread_values)
        # 新鲜度（0.9.373）：since/until/age，跟分散度同一批样本，只读不改判定。
        fields += provenance_fields(spread_pairs)
        spread_pairs_for_age = spread_pairs
        if args.risk:
            # 自伤率：同一批 baseline 样本套回本 env 的 thr，看有多少条自己就过不了。
            fields += risk_fields(spread_values, thr)
    if args.budget:
        # batch 预算：与 baseline 无关的绝对下限，慢机器上比 thr 更早判红。
        # v0.9.390：seed 状态下用被借的样本估预算，否则首跑恒 `src none`——
        # 而 decode 那边照样卡 batch p50/p95，快照不预警等于把最紧的约束藏起来。
        budget_rows, budget_prefix = rows, ""
        if current_level.startswith("seed-"):
            budget_rows = (seed_rows["local"] if args.env == "local" else seed_rows["ci"]) or []
            budget_prefix = "seed-"
        fields += budget_fields(budget_rows, args.env,
                                local_key if args.env == "local" else ci_key,
                                cpu, cores, args.batch_p50, args.batch_p95, budget_prefix,
                                cap_ms=args.cap)
    # 墙龄（v0.9.463）：必须放在**最后一个字段**，否则会污染前面所有按位置读的脚本。
    # 条件与 spread 段一致：gate-status.sh 只传 --risk 不传 --spread，若这里只认 --spread
    # 就会出现「默认开工快照拿不到墙龄」——那正是这个字段最该出现的场合。
    if args.spread or args.risk:
        # 直接复用 spread 段算好的那批样本，不重算：重算一次就等于再造一份「哪批样本」，
        # 而那正是 0.9.454~0.9.456 花三个版本收口掉的分叉。
        fields += max_age_field(spread_pairs_for_age)
    print("\t".join(fields))
    if sweep is not None:
        usable_n, pool_n, sweep_rows = sweep
        print(f"GATE BUDGET SWEEP | env {args.env} | n {pool_n} | usable {usable_n} "
              f"| base {args.batch_p50:.3f} | cand {len(sweep_rows)}", file=sys.stderr)
        for raw, frac, pct, worst, worst_host, hr, hosts in sweep_rows:
            print(f"GATE BUDGET SWEEP | {raw} | over {frac} ({pct}%) "
                  f"| worst {worst} @ {worst_host} ({hr}%) | hosts {hosts}", file=sys.stderr)


if __name__ == "__main__":
    main()
