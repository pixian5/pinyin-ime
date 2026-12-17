#!/usr/bin/env python3
# v0.9.365：门禁判定回放（只读诊断）。
#
# 为什么需要：`ratio` 门禁的 baseline 来自 history 的选样口径（现状 host →
# cpu-group 中位）。要判断「换口径会不会让历史判定翻转」，靠推演不可靠，
# 只能把 history 按时间顺序逐条重放：第 i 条的 baseline 只取它之前的样本
# （与生产一致），再比较几种口径判出的 fail 条数。
#
# 口径：
#   host-first  现状：同宿主样本 >= host_min_samples 用宿主中位，否则分组中位
#   group-med   忽略宿主，一律分组中位
#   group-p75   忽略宿主，一律分组 p75（inclusive）
#   group-max   忽略宿主，一律分组最大值
#   hybrid      宿主优先；新实例首跑用分组 p75（只放宽首跑那一次）
#
# 误判（false）定义：该条 fail，但它的 p95 不超过「本实例中位 × factor」——
# 也就是相对自己这台机器的常态没有变慢，fail 只可能来自实例间系统性偏移。
# 只读 history，不写盘、不改阈值、不参与门禁判定。
#
# v0.9.476：加「基线收不收红样本」这一维（--inclusion / --inclusion-compare）。
# 这是总输g 待拍板的一件事：现状 green-only（红样本永不进基线），另两个候选是
# all（红样本也进）与「同机连红 k 次后刷新」。回放能给出的只有一半答案——
# 换口径后**还剩几次红**；至于「少掉的那些红里有没有真回归」，history 自己判不了
# （真回归恰恰会抬高基线），必须靠探针的 host-slow 归因，所以输出里写明这一句，
# 不许拿「少红」当「变好」。
#
# v0.9.480：`--combo-scan 4.1:4` 验组合——cap 与 refresh 单轴各少 10 / 6 次红，
# 但两者会互相影响：cap 抬高后一部分红变绿，宿主的连红 streak 就断了，
# refresh 反而更少触发。所以「10+6=16」只是上界，实际必须重放。
# 这一版只算组合，不改任何口径；基准仍是 green@4.0（生产现状）。
# v0.9.479：`--refresh-scan 2,3,4` 补上第三条轴——「同机连红 k 次后刷新基线」。
# cap 扫描证明抬 cap 只解 cap 墙（5 次），而 RED MIX 里还有 5 次 baseline-deadlock：
# 红样本永远进不了基线，同机连红几次后阈值卡在旧档，重跑必然同红。refresh 口径
# 就是给这类自伤开口子，但白送的口子同样会放真回归，所以要像 cap 那样逐 k 报
# 「少几次红 + 放开的是哪几档」。基准固定 green（生产现状），归因仍用基准 cap。
# v0.9.478：`--cap-scan 4.0,4.3,4.5` 把 cap 这一项也量化——0.9.477 已经证明
# 「放宽收样口径」会吞掉真回归，那么剩下的候选就是抬 cap。抬 cap 同样有代价：
# 它只对「thr 被 cap 钉住」的宿主起作用（8370C 的 thr-raw 4.022 被削到 4.000，
# 只剩 0.5% 余量），但抬高之后**真回归也会一起过去**。所以这里不只报「少几次红」，
# 而是把「新放开的那几次」逐个查六档归因：cap-wall/baseline-deadlock 放开是好事，
# host-slow/suspected-regression 放开是漏放。基准口径固定 inclusion=green（生产现状），
# 样本筛选用最大 cap（否则各 cap 用的不是同一张表，差值没有意义）。
# v0.9.477：`--inclusion-missed` 回答 0.9.476 留下的那一半问题——「换收样口径后
# 少掉的红里，有几次是真回归」。做法是把 green 口径判红、all 口径判绿的行挑出来，
# 逐个按 (run, attempt) 去 calib 标定对上查，复用 gate-red-attrib 的六档归因。
# 这一步必须做：all 能少近四成红，靠的是**红样本抬高基线**，而真回归抬得比漂移更多，
# 于是真回归最容易被吞掉。不给「吞掉的是哪几档」，`all 44 (-28)` 就会被读成「变好了」。
# 归因缺 calib pair 的行仍单列「无标定」，不硬分类（与 RED MIX 同规矩）。
# v0.9.374：只判「当时真是 ratio 判的」行。history 第 17 列 judge 为 abs 的行，
# 判定用的是 env abs（如 4.0ms），拿它的 p95 去套 ratio 阈值必然「fail」——
# 这是假的。实测全表 105 条里 4 条属此类。judge=unknown 的旧行仍按老口径打分
# （否则整张表都不能回放），但表头会写明有多少条是这种不确定行。
# v0.9.484：`--refresh-rescue` 回答 refresh 拍板时的那句追问——「现在尾巴上这串
# 连红，上 k 会不会变绿」。`--refresh-scan` 只报总数（少几次红），看不出被救的
# 是陈年旧 run 还是眼前这波；本命令逐 run 比对 green / refresh-k 两次回放，
# 报「整 run 全绿 / 部分转绿 / 未救」以及每台宿主的尾连红长度与救回数。
# v0.9.485：`--host-axes cap:4.1,k:4,combo:4.1:4` 把基准与各候选视角逐宿主并排——
# 三 scan 只报总红数、`--by-host` 只拆基准；拍板要问的那句是「这套旋钮下去，
# 每台宿主各剩几次红」。口径与三 scan 一致：同一张表（按最大 cap 筛）、基准
# green@cap；硬红一律按**基准阈值**的余量量（换视角阈值会动，本视角硬红不可跨比）。
# v0.9.487：`--cap-scan` 每档多打一行 eff-factor = min(cap, base×1.15)/base——
# 「cap 把这行的有效倍率削到了多少」。此前 cap 削掉多少只能靠 `cap-binds` 是/否猜
# （0.9.477 真红是 3.498×1.15=4.022 被削到 4.000，只剩 0.5% 余量）；现在回放记录
# 多带第 8 项 thr_raw（cap 截断前的 base×factor），每档直接报：被削几行、哪些宿主、
# eff-factor 最小/中位、其中红几行。只读展示，判定公式（min(cap, base×factor)）一位不动。
# v0.9.495：`--run-axes-attrib` 给翻绿 run 按基准 cap/factor 打六档归因（复用
# gate-red-attrib，无标定单列）——回答「翻绿的 run 是 cap 墙/基线僵死这类自伤，
# 还是 host-slow/疑似回归这类真回归」。只读展示，阈值/判定一位不动。
# v0.9.496：修 `--env` 静默失效。此前 `--env` 只被 `--modes` 分支使用，单组明细 /
# --all-groups / --first-run 完全不看它——`--all-groups --env ci` 与 `--env local`
# 输出逐字节相同，还会把 local 的 9Y24/8457C 分组混进 CI 表。现在非 --modes 路径
# 同样按 env 过滤；默认 `--env all` 不过滤，旧命令输出逐位不变。
import argparse
import importlib.util
import statistics
import sys
from collections import Counter
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

POLICIES = ("host-first", "hybrid", "group-med", "group-p75", "group-max")
_POLICY_STAT = {
    # host-first 的 group 分支是 med；hybrid 只在「新实例首跑」用 p75，
    # 一旦有宿主样本就切回宿主中位 —— 灵敏度损失只落在首跑那一条。
    "host-first": "med",
    "hybrid": "p75",
    "group-med": "med",
    "group-p75": "p75",
    "group-max": "max",
}


def load_gate_threshold():
    """动态加载 gate-threshold.py，复用它的 read_rows / 过滤口径。

    复用而不是复制：history 的可用样本口径（host_key_matches + sample_usable）
    只能有一份实现，否则回放结论和真实判定会静默分叉。
    """
    spec = importlib.util.spec_from_file_location(
        "gate_threshold_shared", SCRIPT_DIR / "gate-threshold.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stat_of(values, how):
    """按口径取一个统计量；样本不足时退化成中位。"""
    if not values:
        return None
    if how == "med":
        return statistics.median(values)
    if how == "max":
        return max(values)
    if len(values) < 2:
        return statistics.median(values)
    # inclusive：与 gate-threshold.py --spread 的分位数口径保持一致。
    return statistics.quantiles(sorted(values), n=4, method="inclusive")[2]


def pick_group(rows, gt, cpu=None, cores=None):
    """选出要回放的分组：默认取可用样本最多的 CPU|核数 组合。"""
    if cpu and cores:
        # v0.9.366：允许直接粘贴 history / 门禁输出里的机型全名（含 (R)/(TM)/CPU
        # 后缀）。以前原样返回，随后拿未归一化的串去比 normalize_cpu 后的列，
        # 任何带后缀的写法都静默报「no usable samples」。
        return gt.normalize_cpu(cpu), str(cores).strip()
    counter = Counter(
        (gt.normalize_cpu(row[10].strip()), row[11].strip()) for row in rows
    )
    if not counter:
        return None, None
    return counter.most_common(1)[0][0]


JUDGE_ABS = ("abs",)


def judged_by_ratio(row) -> bool:
    """这行的判定方式是否属于 ratio 家族（含旧行 unknown/空）。

    judge 列不存在（16 列旧表）或为 unknown 时按 True：无法证明是 abs，
    沿用老口径，由调用方在表头写明不确定条数。
    """
    if len(row) < 17:
        return True
    judge = (row[16] or "").strip().lower()
    if judge in JUDGE_ABS:
        return False
    return True


def replay(rows, policy, factor, cap, host_min, group_min=1, abs_ms=None):
    """按时间顺序重放一组样本，返回 (scored, fails)。

    fails 元素：(host, p95, thr, level)；level 记录该条走的是宿主、分组基线还是 abs。

    v0.9.376：`group_min` 模拟待拍板的 A 方案（cpu-group 层最小样本数）。分组先验样本
    不足 group_min 时，真实门禁不会拿分组中位当基线，而是落到该 env 的 abs；这里同样
    用 abs 判（abs_ms 为 {"local": x, "ci": y}），level 记 "abs"。abs_ms=None 时退回
    旧行为（只看分组有没有样本），保证 `--group-min 1` 与历史输出完全一致。
    """
    ordered = sorted(rows, key=lambda row: row[0])
    prior = []
    scored = 0
    fails = []
    for row in ordered:
        p95 = float(row[4])
        if not judged_by_ratio(row):
            # abs 判过的行：只进 prior（它的 p95 仍是有效测量，可当基线样本），
            # 不进 scored/fails —— 拿它套 ratio 阈值只会生产假 fail。
            prior.append(row)
            continue
        host = row[12]
        host_values = [float(item[4]) for item in prior if item[12] == host]
        level = "group"
        if policy in ("host-first", "hybrid") and len(host_values) >= host_min:
            base = stat_of(host_values, "med")
            level = "host"
        elif abs_ms is not None and len(prior) < group_min:
            # 分组先验样本不足 A 方案门槛 → 真实门禁降级到该 env 的 abs。
            base = None
            scored += 1
            thr = min(cap, float(abs_ms.get((row[7] or "local").strip(), cap)))
            if p95 > thr + 1e-9:
                fails.append((host, p95, thr, "abs"))
            prior.append(row)
            continue
        else:
            base = stat_of([float(item[4]) for item in prior], _POLICY_STAT[policy])
        if base is not None:
            scored += 1
            thr = min(cap, base * factor)
            if p95 > thr + 1e-9:
                fails.append((host, p95, thr, level))
        prior.append(row)
    return scored, fails


def env_of(row) -> str:
    """行所属执行环境；空值按 local（老行没有 env 列的历史口径）。"""
    return (row[7] or "local").strip() or "local"


def resolve_prior_base(prior, row, gt, host_min, group_min, stat="median"):
    """按生产口径从前序样本解析基线：同 env 同宿主键 → 同 env 同 CPU|核数 → 都没有。

    v0.9.382：`replay()` 只在「单分组切片」里跑，prior 天然同分组；一旦跨机型
    重放整张 history，分组层就退化成「全表中位」——ci 的 9V45 会拿 6975P-C 的
    中位当基线，结论必然失真。本函数把三层解析原样复刻：

    * 宿主键是 **CPU|核数|host_name**（与 `gate-threshold.row_key` 一致），不是
      host_name。`runnervmdxvd2` 一个 hostname 见过 5 种 CPU，只按名字聚簇会把
      9V45 的快样本算进 7763 的基线，首版就是这么把 3 条记录算成红的。
    * 基线只取**同 env** 样本：local 的 3.3ms 机器没有资格给 ci 定基线。
    返回 (baseline 或 None, level)，None 表示该条只能落 env abs。
    """
    env = env_of(row)
    same_env = [item for item in prior if env_of(item) == env]
    how = "p75" if stat == "p75" else "med"
    host_key = (gt.normalize_cpu(row[10].strip()), row[11].strip(), row[12].strip())
    host_values = [
        float(item[4]) for item in same_env
        if (gt.normalize_cpu(item[10].strip()), item[11].strip(), item[12].strip()) == host_key
    ]
    if host_values and len(host_values) >= host_min:
        return stat_of(host_values, how), "host"
    group_key = host_key[:2]
    if group_key[0]:
        group_values = [
            float(item[4]) for item in same_env
            if (gt.normalize_cpu(item[10].strip()), item[11].strip()) == group_key
        ]
        if len(group_values) >= group_min:
            return stat_of(group_values, how), "group"
    return None, "abs"


def inclusion_usable(row, cap_ms) -> bool:
    """收样对比专用的可用性口径：与 `gt.sample_usable` 只差一条——**不排除 fail 行**。

    红样本必须留在表里：它既是「还剩几次红」的分子，也是 refresh 口径要被收进基线的那批。
    `sample_usable` 把 fail 行挡掉是对的（基线不该被失败样本拖高），但那意味着
    「拿它筛出来的表根本不含红」——用它算收样对比会得到 3/391 这种假数字。
    margin 一致性仍照查：红行的 margin 天生为负，只要求它与 (thr-p95)/thr 自洽。
    """
    cap_limit = float(cap_ms)
    try:
        p95 = float(row[4])
        thr = float(row[8])
        margin = float(row[9])
    except (IndexError, ValueError):
        return False
    if p95 <= 0 or thr <= 0 or thr > cap_limit:
        return False
    calculated = (thr - p95) / thr * 100.0
    return abs(calculated - margin) <= 0.1


def _recorded_fail(row) -> bool:
    """history 第 16 列 gate 的原样值——「当时红没红」，与任何回放口径无关。"""
    return len(row) > 15 and (row[15] or "").strip().lower() == "fail"


def _host_key_of(row, gt):
    """宿主键必须与 gate-threshold.row_key 同构：CPU|核数|hostname。

    只按 hostname 聚簇会把 9V45 的快样本算进 7763 的连红里（同名 runner 见过 5 种 CPU），
    连红长度一旦算错，「连红 k 次刷新」这个候选的 k 就失去了依据。
    """
    return (gt.normalize_cpu(row[10].strip()), row[11].strip(), row[12].strip())


def replay_env(rows, env, mode, gt, factor, cap, host_min, group_min, abs_by_env,
               stat="median", inclusion="all", refresh_k=3, factor_overrides=None,
               refresh_hosts=None):
    """整张 history 里只挑某个 env、按时间重放，返回逐条记录。

    记录：(ts, host, cpu, p95, thr, level, fail)。
    mode="ratio"：只判真按 ratio 家族判过的行（abs 行跳过，理由同 judged_by_ratio）。
    mode="abs"  ：一律用该 env 的 abs 阈值，判全部行 —— 这就是「换成 B 方案后
                  历史会怎么判」的反事实。

    v0.9.487：记录追加第 8 项 thr_raw——cap 截断前的阈值（base×factor；落 abs 时等于
    abs_thr）。判定公式不变（thr = min(cap, base×factor)）；多这一项是为了让 CAP SCAN
    能直接算 eff-factor = min(cap, base×factor)/base = factor×min(cap, thr_raw)/thr_raw，
    不用再靠 cap-binds 猜「削了多少」。既有调用只看下标 0~6，追加第 8 项不改任何旧输出。
    """
    ordered = sorted((row for row in rows if env_of(row) == env), key=lambda row: row[0])
    prior, out = [], []
    # inclusion 只决定「谁能进基线」，判定公式（min(cap, base*factor)）一位不动。
    #   all      ：红样本也进（本脚本历来如此，默认值保持既有输出不变）
    #   green    ：只有 gate=ok 的样本进（生产现状）
    #   refresh  ：绿样本 + 「该宿主当前连红 >= refresh_k」时的那串红样本
    green_prior = []
    streak = {}
    abs_thr = min(cap, float(abs_by_env.get(env, cap)))
    for row in ordered:
        p95 = float(row[4])
        if mode == "abs":
            thr, level, thr_raw = abs_thr, "abs", abs_thr
        elif not judged_by_ratio(row):
            prior.append(row)
            if _recorded_fail(row):
                streak.setdefault(_host_key_of(row, gt), []).append(row)
            else:
                green_prior.append(row)
                streak[_host_key_of(row, gt)] = []
            continue
        else:
            if inclusion == "all":
                sample = prior
            elif inclusion == "green":
                sample = green_prior
            else:
                extra = streak.get(_host_key_of(row, gt), [])
                # v0.9.492：refresh_hosts 限定只对指定 CPU 型号开 refresh 口子，其余宿主保持 green
                # （生产现状）；默认 None 时所有宿主都按 refresh_k 收样，与旧行为逐位一致。
                if refresh_hosts is not None and row[10].strip() not in refresh_hosts:
                    extra = []
                sample = green_prior + (extra if len(extra) >= refresh_k else [])
            base, level = resolve_prior_base(sample, row, gt, host_min, group_min, stat)
            if base is not None:
                # v0.9.491：factor_overrides 只对指定 CPU 型号覆盖 ratio 倍率（其余宿主仍用出厂 factor），
                # 用于只读预演「按宿主开小灶」；默认 None 时与旧回放逐位一致。
                f_row = factor
                if factor_overrides:
                    f_row = factor_overrides.get(row[10].strip(), factor)
                # v0.9.487：thr_raw 是 cap 截断前的阈值，给 CAP SCAN 算 eff-factor 用。
                thr_raw = base * f_row
                thr = min(cap, thr_raw)
            else:
                thr_raw = thr = abs_thr
        out.append((row[0], row[12], row[10].strip(), p95, thr, level,
                    p95 > thr + 1e-9, thr_raw))
        prior.append(row)
        if _recorded_fail(row):
            streak.setdefault(_host_key_of(row, gt), []).append(row)
        else:
            green_prior.append(row)
            streak[_host_key_of(row, gt)] = []
    return out


def inclusion_compare(rows, envs, gt, factor, cap, host_min, group_min, abs_by_env,
                      stat="median", refresh_k=3):
    """一行对比三种「基线收不收红样本」的回放结果（只读）。

    两个必须写进代码的口径：

    1. **只回放 judge=ratio/relative 的行**。`unknown` 是 16 列时代的旧行，当年按 env abs
       判（4.0ms），拿它套 ratio 阈值必然产假红：实测同一张表，含 unknown 是 71 红，
       只留 ratio 家族是 72 红但对得上 history 记录的 73 —— 前者是「行多了但错」。
    2. **先报 recorded 再报回放**。green 口径的回放红数必须贴着 recorded 才算模型可信；
       贴着才有资格谈另外两个口径少了多少。本次实测差 1（72 vs 73）。

    输出的是**还剩几次红**，不是「变好多少」：真回归恰恰会把基线抬高，
    「少红」既可能是自伤消失，也可能是真问题被吸收——这一层只能靠探针归因，
    history 自己判不了，所以行尾把这句话写死，防止被当成结论引用。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"INCLUSION | env {env} | 无 judge=ratio 家族样本")
            continue
        recorded = sum(1 for row in scoped if _recorded_fail(row))
        counts = []
        for label, incl in (("green", "green"), ("all", "all"),
                            (f"refresh{refresh_k}", "refresh")):
            recs = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                              abs_by_env, stat=stat, inclusion=incl, refresh_k=refresh_k)
            counts.append((label, len(recs), sum(1 for r in recs if r[6])))
        parts = []
        base_red = counts[0][2]
        for label, scored, red in counts:
            cell = f"{label} {red}"
            if label == "green":
                cell += f"（recorded {recorded}，差 {red - recorded:+d}）"
            else:
                cell += f" ({red - base_red:+d})"
            parts.append(cell)
        print(f"INCLUSION | env {env} | 样本 {len(scoped)}（judge=ratio 家族）| "
              + " | ".join(parts)
              + " | 少红不等于变好：真回归也会抬高基线，需用探针 host-slow 归因核对")


# 0b 选样口径：host-first 是现状（宿主中位，新宿主借分组中位）；hybrid 只在
# 新宿主首跑时借分组 p75；group-med / group-p75 全程按 cpu-group 选样。
POLICY_SCAN_POLICIES = ("host-first", "hybrid", "group-med", "group-p75")


def replay_policy(ordered, env, gt, factor, cap, host_min, group_min, abs_thr, policy):
    """按 0b 选样口径回放 judge=ratio 家族，含 fail 行，但基线只收 green 行。

    与 replay_env(inclusion="green") 的区别只在选样口径：这里把 host-first /
    hybrid / group-med / group-p75 四种基线策略放在同一条时间线上比较。
    返回记录与 replay_env 同构：(ts, host, cpu, p95, thr, level, fail, thr_raw)。
    """
    green = []
    recs = []
    for row in ordered:
        p95 = float(row[4])
        cpu = gt.normalize_cpu(row[10].strip())
        cores = row[11].strip()
        host_key = (cpu, cores, row[12].strip())
        group_key = (cpu, cores)
        host_values = [
            float(item[4]) for item in green
            if (gt.normalize_cpu(item[10].strip()), item[11].strip(), item[12].strip())
            == host_key
        ]
        group_values = [
            float(item[4]) for item in green
            if (gt.normalize_cpu(item[10].strip()), item[11].strip()) == group_key
        ]
        level = "abs"
        base = None
        if policy in ("host-first", "hybrid"):
            if host_values and len(host_values) >= host_min:
                base = stat_of(host_values, "med")
                level = "host"
            elif cpu and len(group_values) >= group_min:
                base = stat_of(group_values, "p75" if policy == "hybrid" else "med")
                level = "group"
        elif policy == "group-med" and cpu and len(group_values) >= group_min:
            base = stat_of(group_values, "med")
            level = "group"
        elif policy == "group-p75" and cpu and len(group_values) >= group_min:
            base = stat_of(group_values, "p75")
            level = "group"
        thr_raw = abs_thr if base is None else base * factor
        thr = min(cap, thr_raw)
        recs.append((row[0], row[12], row[10].strip(), p95, thr, level,
                     p95 > thr + 1e-9, thr_raw))
        # 与生产一致：fail 行只留在 scored 里看它红不红，不能进后续基线。
        if not _recorded_fail(row):
            green.append(row)
    return recs


def policy_scan(rows, envs, gt, factor, cap, host_min, group_min, abs_by_env,
                history=None, calib_dir=None):
    """0b 选样口径只读对比：含 fail 行回放，基线只用 green（生产现状）。"""
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"POLICY SCAN | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        n_fail = sum(1 for row in ordered if _recorded_fail(row))
        abs_thr = min(cap, float(abs_by_env.get(env, cap)))
        print(
            f"POLICY SCAN | env {env} | 样本 {len(ordered)}（judge=ratio 家族，含 fail {n_fail}）"
            f" | 基线只用 green（gate!=fail）| factor {factor:.2f} | cap {cap:.3f}"
        )
        base_recs = replay_policy(ordered, env, gt, factor, cap, host_min, group_min,
                                  abs_thr, "host-first")
        base_hard = [is_hard(rec) for rec in base_recs]
        base_hard_n = sum(base_hard)
        for policy in POLICY_SCAN_POLICIES:
            recs = (base_recs if policy == "host-first" else
                    replay_policy(ordered, env, gt, factor, cap, host_min, group_min,
                                  abs_thr, policy))
            red = sum(1 for rec in recs if rec[6])
            hard_left = sum(1 for rec, hard in zip(recs, base_hard)
                            if rec[6] and hard)
            freed = [(row, before, after) for row, before, after in zip(ordered, base_recs, recs)
                     if before[6] and not after[6]]
            newred = sum(1 for before, after in zip(base_recs, recs)
                         if not before[6] and after[6])
            freed_rows = [row for row, _, _ in freed]
            n_units = len(_bucket_units(freed_rows, ["无标定"] * len(freed_rows))[0])
            detail = (f"POLICY SCAN | {policy} | 红 {red} | 硬红(基准视角) {hard_left}/{base_hard_n}"
                      f" | 翻绿 {len(freed_rows)} 行（{n_units} 次 run）| 新红 {newred} 行")
            if freed_rows:
                buckets = ["无标定"] * len(freed_rows)
                note = ""
                if history:
                    try:
                        buckets = attribute_rows(freed_rows, history, calib_dir, env, cap, factor)
                    except (RuntimeError, OSError, ValueError, KeyError) as exc:
                        note = f"（归因不可用 {str(exc)[:60]}）"
                units, _ = _bucket_units(freed_rows, buckets)
                tally = Counter(units)
                real = tally["host-slow"] + tally["suspected-regression"]
                detail += (" | " + " | ".join(f"{key} {tally[key]}" for key in MISSED_BUCKETS)
                           + f" | 放开真回归 {real}/{len(units)} run{note}")
            print(detail)


MISSED_BUCKETS = ("host-slow", "suspected-regression", "cap-wall",
                  "baseline-deadlock", "path-jitter", "boundary-noise", "无标定")


def missed_rows(judged, green_recs, all_recs):
    """green 口径判红、all 口径判绿的行 —— 也就是「收红样本后被吞掉的那几次红」。

    三段序列一一对应（都由 replay_env 按同一 ts 顺序产出），长度不等说明上游
    改了跳过规则，直接不猜、不压平，交给调用方看空列表。
    """
    if not (len(judged) == len(green_recs) == len(all_recs)):
        return []
    return [row for row, green, allrec in zip(judged, green_recs, all_recs)
            if green[6] and not allrec[6]]


def _bucket_units(absorbed, buckets):
    """把「被放开」的行按 (run_id, attempt) 折成 run 级计数。

    计数单位必须是 run：一次 run 落 4 条 repeat 样本，按行会把 1 次真回归数成 4 次。
    同一 run 若跨档，取更严重的那档（MISSED_BUCKETS 顺序即严重度）。
    没有 run_id 的老行无法去重，各自单列，不编造合并。
    """
    per_run, no_id = {}, 0
    for row, bucket in zip(absorbed, buckets):
        key = _run_key(row)
        if key is None:
            no_id += 1
            continue
        prev = per_run.get(key)
        if prev is None or MISSED_BUCKETS.index(bucket) < MISSED_BUCKETS.index(prev):
            per_run[key] = bucket
    return list(per_run.values()) + ["无标定"] * no_id, per_run


def ratio_scoped(rows, env):
    """某个 env 下 judge 属 ratio 家族的样本——四条轴 / --with-margin / --by-host 共用一份筛选。

    为什么要有这个函数（v0.9.483）：0.9.481 的「单独 --with-margin」漏了这一步，直接拿
    整个 env 的表（含 145 条 unknown 旧行）去 replay_env；而 replay_env 的 `judged_by_ratio`
    对 unknown 返回 True（沿用老口径），于是 unknown 行也被算进了余量画像：
    实测 481 行 → 红 77，而四 scan 的基准是 428 行 → 红 78。当时把这一行差错记到
    「按生产 cap 筛样本」头上（实测 cap 4.0/4.1 筛出的 ratio 家族行数一样，都是 428）。
    unknown 是 16 列时代按 env abs 判的旧行（0.9.476 口径），套 ratio 阈值只会产假红；
    所以这里统一按 ratio 家族筛，所有视角对同一批 428 行说话。
    """
    return [
        row for row in rows
        if env_of(row) == env
        and (row[16].strip().lower() if len(row) > 16 and row[16].strip() else "unknown")
        in ("ratio", "relative")
    ]


def combo_scan(rows, envs, gt, factor, base_cap, pairs, host_min, group_min, abs_by_env,
               stat="median", history=None, calib_dir=None, examples=3,
               with_margin=False):
    """cap 与 refresh 同时生效时的红数（只读）。

    单轴收益不能相加：cap 抬高后一批红变绿，连红 streak 被打断，
    refresh 的触发次数会跟着变少。只有重放才能给出真实组合值。
    pairs 元素是 (cap, k)。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"COMBO SCAN | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        judged = [row for row in ordered if judged_by_ratio(row)]
        base = replay_env(scoped, env, "ratio", gt, factor, base_cap, host_min, group_min,
                          abs_by_env, stat=stat, inclusion="green")
        base_red = sum(1 for rec in base if rec[6])
        base_hard = sum(1 for rec in base if is_hard(rec))
        cells = [f"基准 green@{base_cap:g} 红 {base_red}"]
        details, margins = [], []
        for cap, k in pairs:
            recs = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                              abs_by_env, stat=stat, inclusion="refresh", refresh_k=k)
            red = sum(1 for rec in recs if rec[6])
            freed = [row for row, before, after in zip(judged, base, recs)
                     if before[6] and not after[6]]
            pct = (red - base_red) / base_red * 100.0 if base_red else 0.0
            cells.append(f"cap {cap:g} + refresh k {k} 红 {red}（{red - base_red:+d}，{pct:+.1f}%）")
            buckets, note = ["无标定"] * len(freed), ""
            if freed and history:
                try:
                    buckets = attribute_rows(freed, history, calib_dir, env, base_cap, factor)
                except (RuntimeError, OSError, ValueError, KeyError) as exc:
                    note = f"（归因不可用 {str(exc)[:60]}）"
            units, per_run = _bucket_units(freed, buckets)
            tally = Counter(units)
            real = tally["host-slow"] + tally["suspected-regression"]
            detail = (f"COMBO SCAN | env {env} | cap {cap:g} + k {k} 新放开 {len(freed)} 行"
                      f"（{len(units)} 次 run）| "
                      + " | ".join(f"{key} {tally[key]}" for key in MISSED_BUCKETS)
                      + f" | 放开真回归 {real}/{len(units)} run | "
                      + "单轴相加只是上界，这一行才是组合实测" + note)
            if per_run and examples > 0:
                detail += " | 例子 " + ", ".join(
                    f"{rid}:a{att}({bucket})"
                    for (rid, att), bucket in list(per_run.items())[:examples])
            details.append(detail)
            if with_margin:
                margins.append(freed_margin_line(
                    env, f"cap {cap:g} + k {k}", base, recs, base_hard))
        print(f"COMBO SCAN | env {env} | 样本 {len(scoped)} | " + " | ".join(cells))
        for line in details:
            print(line)
        if with_margin:
            print(margin_line(env, f"基准 green@{base_cap:g}", base))
            for marg in margins:
                print(marg)


def refresh_scan(rows, envs, gt, factor, cap, ks, host_min, group_min, abs_by_env,
                 stat="median", history=None, calib_dir=None, examples=3,
                 with_margin=False):
    """同机连红 k 次后刷新基线：每档少几次红、放开的是哪几档（只读）。

    基准是 green（生产现状），不是 all：refresh 是「在 green 上开口子」，
    拿 all 当基准会把「本来就会进基线的红样本」也算成本档的功劳。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"REFRESH SCAN | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        judged = [row for row in ordered if judged_by_ratio(row)]
        base = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                          abs_by_env, stat=stat, inclusion="green")
        base_red = sum(1 for rec in base if rec[6])
        base_hard = sum(1 for rec in base if is_hard(rec))
        cells = [f"基准 green 红 {base_red}"]
        details, margins = [], []
        for k in ks:
            recs = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                              abs_by_env, stat=stat, inclusion="refresh", refresh_k=k)
            red = sum(1 for rec in recs if rec[6])
            freed = [row for row, before, after in zip(judged, base, recs)
                     if before[6] and not after[6]]
            pct = (red - base_red) / base_red * 100.0 if base_red else 0.0
            cells.append(f"k {k} 红 {red}（{red - base_red:+d}，{pct:+.1f}%）")
            buckets, note = ["无标定"] * len(freed), ""
            if freed and history:
                try:
                    buckets = attribute_rows(freed, history, calib_dir, env, cap, factor)
                except (RuntimeError, OSError, ValueError, KeyError) as exc:
                    note = f"（归因不可用 {str(exc)[:60]}）"
            units, per_run = _bucket_units(freed, buckets)
            tally = Counter(units)
            real = tally["host-slow"] + tally["suspected-regression"]
            detail = (f"REFRESH SCAN | env {env} | k {k} 新放开 {len(freed)} 行"
                      f"（{len(units)} 次 run）| "
                      + " | ".join(f"{key} {tally[key]}" for key in MISSED_BUCKETS)
                      + f" | 放开真回归 {real}/{len(units)} run | "
                      + "僵死放开是收益，host-slow/疑似回归 放开是漏放" + note)
            if per_run and examples > 0:
                detail += " | 例子 " + ", ".join(
                    f"{rid}:a{att}({bucket})"
                    for (rid, att), bucket in list(per_run.items())[:examples])
            details.append(detail)
            if with_margin:
                margins.append(freed_margin_line(env, f"k {k}", base, recs, base_hard))
        print(f"REFRESH SCAN | env {env} | 样本 {len(scoped)} | " + " | ".join(cells))
        for line in details:
            print(line)
        if with_margin:
            print(margin_line(env, "基准 green", base))
            for marg in margins:
                print(marg)


def refresh_rescue(rows, envs, gt, factor, cap, host_min, group_min, abs_by_env,
                   stat="median", refresh_k=3, history=None, calib_dir=None):
    """refresh k 到底救回了哪些红 run、现在尾巴上的连红救不救得回（只读）。

    `--refresh-scan` 只报总数（少几次红 + 放开归因），回答不了拍板时的那句追问：
    「每台宿主现在连红这几跑，上 k 之后会不会变绿？」同一条时间线上并排重放
    green 与 refresh-k，按 run 聚合（没有 run_id 的老行各自单列，与 `_bucket_units`
    同口径）后分三类：
      - 整 run 全绿：这个 run 的每一行都被 k 救成绿；
      - 部分转绿：run 里还有行是红的，这个 run 仍算一次红；
      - 未救：红行数与 green 口径完全相同。
    再对每台宿主报「尾连红」——最后连续几次红 run 的长度和 k 救回几个。

    口径注意：replay_env 的 refresh 触发是**行级**的（按 recorded gate 累加该宿主
    连续 fail 的行数，凑够 k 才把整串红样本收进基线），不是 run 级，所以不能用
    「第几次连红」去手算，只能看回放结果。本函数只读回放，不改判定。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"REFRESH RESCUE | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        green = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                           abs_by_env, stat=stat, inclusion="green")
        ref = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                         abs_by_env, stat=stat, inclusion="refresh", refresh_k=refresh_k)
        units = {}
        for idx, (row, g, k) in enumerate(zip(ordered, green, ref)):
            key = _run_key(row)
            if key is None:
                # 老行没有 run_id，无法去重：每条单独成 unit，不编造合并（同 _bucket_units）
                key = ("", idx)
                label = f"老行@{row[0][:10]}"
            else:
                label = f"{key[0]}:a{key[1]}"
            unit = units.get(key)
            if unit is None:
                unit = units[key] = {"label": label, "hkey": _host_key_of(row, gt),
                                     "cpu": g[2], "g": 0, "k": 0}
            unit["g"] += int(bool(g[6]))
            unit["k"] += int(bool(k[6]))
        red_units = [unit for unit in units.values() if unit["g"] > 0]
        if not red_units:
            print(f"REFRESH RESCUE | env {env} | k {refresh_k} | 基准 green 无红 run")
            continue
        full = [unit for unit in red_units if unit["k"] == 0]
        part = [unit for unit in red_units if 0 < unit["k"] < unit["g"]]
        none_n = len(red_units) - len(full) - len(part)
        old_n = sum(1 for unit in red_units if unit["label"].startswith("老行@"))
        freed = [row for row, g, k in zip(ordered, green, ref) if g[6] and not k[6]]
        buckets, note = ["无标定"] * len(freed), ""
        if freed and history:
            try:
                buckets = attribute_rows(freed, history, calib_dir, env, cap, factor)
            except (RuntimeError, OSError, ValueError, KeyError) as exc:
                note = f" | 归因不可用（{str(exc)[:60]}）"
        out_units, _ = _bucket_units(freed, buckets)
        tally = Counter(out_units)
        real = tally["host-slow"] + tally["suspected-regression"]
        line = (f"REFRESH RESCUE | env {env} | k {refresh_k} | 红 {len(red_units)} 次 run-unit"
                f"（含无 run_id 老行 {old_n}）| 整 run 全绿 {len(full)} · 部分转绿 {len(part)}"
                f" · 未救 {none_n}")
        if freed:
            line += (f" | 被 k 捞回 {len(freed)} 行（{len(out_units)} 次 run）| "
                     + " | ".join(f"{key} {tally[key]}" for key in MISSED_BUCKETS if tally[key])
                     + f" | 真回归 {real}/{len(out_units)} run")
        else:
            line += " | k 没捞回任何行"
        if full:
            line += " | 全绿 run：" + "、".join(unit["label"] for unit in full)
        if part:
            line += " | 部分转绿 run：" + "、".join(unit["label"] for unit in part)
        print(line + note)
        # 每台宿主的「尾连红」：最后连续几次红 run（以 green 回放为准）与 k 救回几个
        per_host = {}
        for unit in units.values():
            per_host.setdefault(unit["hkey"], []).append(unit)
        tails = []
        for seq in per_host.values():
            tail = []
            for unit in reversed(seq):
                if unit["g"] > 0:
                    tail.append(unit)
                else:
                    break
            if tail:
                tail.reverse()
                tails.append((seq[-1]["cpu"], tail))
        # 短名撞车（本地 sandbox 同 CPU 多台、hostname 各不相同）时加 #序号 区分，
        # 否则同一个「8457C」打两行、读者以为重复打印。
        name_count = Counter(short_cpu(cpu) for cpu, _ in tails)
        seen = Counter()
        for cpu, tail in tails:
            name = short_cpu(cpu)
            if name_count[name] > 1:
                seen[name] += 1
                name = f"{name}#{seen[name]}"
            rescued = sum(1 for unit in tail if unit["k"] == 0)
            print(f"REFRESH RESCUE | env {env} | 尾连红 {name} | "
                  f"连红 {len(tail)} 次（{' → '.join(unit['label'] for unit in tail)}）| "
                  f"k {refresh_k} 救回 {rescued}/{len(tail)}")


def cap_scan(rows, envs, gt, factor, caps, host_min, group_min, abs_by_env,
             stat="median", refresh_k=3, history=None, calib_dir=None, examples=3,
             with_margin=False):
    """同一个 env、同一张表，在几个 cap 下各红几次，以及「新放开的是哪几档」。

    基准 cap 是 caps[0]；只报相对基准的变化，不报绝对红数变好/变坏——
    基准本身（green 口径 74 红 vs recorded 70）已经偏保守，拿绝对数当结论会跑偏。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"CAP SCAN | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        judged = [row for row in ordered if judged_by_ratio(row)]
        base_cap = caps[0]
        base = replay_env(scoped, env, "ratio", gt, factor, base_cap, host_min, group_min,
                          abs_by_env, stat=stat, inclusion="green", refresh_k=refresh_k)
        base_red = sum(1 for rec in base if rec[6])
        base_hard = sum(1 for rec in base if is_hard(rec))
        cells = [f"基准 cap {base_cap:g} 红 {base_red}"]
        details, margins, eff_lines = [], [], []
        for cap in caps[1:]:
            recs = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                              abs_by_env, stat=stat, inclusion="green", refresh_k=refresh_k)
            red = sum(1 for rec in recs if rec[6])
            freed = [row for row, before, after in zip(judged, base, recs)
                     if before[6] and not after[6]]
            pct = (red - base_red) / base_red * 100.0 if base_red else 0.0
            cells.append(f"cap {cap:g} 红 {red}（{red - base_red:+d}，{pct:+.1f}%）")
            buckets, note = ["无标定"] * len(freed), ""
            if freed and history:
                try:
                    # 归因必须按**基准 cap** 算：历史红跑的 thr 是在基准 cap 下被削出来的，
                    # 拿新 cap 去 classify 会把 cap-wall 认成 host-slow（thr 4.000 < 4.3），
                    # 于是「放开的是自伤」这个结论会反过来。
                    buckets = attribute_rows(freed, history, calib_dir, env, base_cap, factor)
                except (RuntimeError, OSError, ValueError, KeyError) as exc:
                    note = f"（归因不可用 {str(exc)[:60]}）"
            units, per_run = _bucket_units(freed, buckets)
            tally = Counter(units)
            real = tally["host-slow"] + tally["suspected-regression"]
            detail = (f"CAP SCAN | env {env} | cap {cap:g} 新放开 {len(freed)} 行"
                      f"（{len(units)} 次 run）| "
                      + " | ".join(f"{key} {tally[key]}" for key in MISSED_BUCKETS)
                      + f" | 放开真回归 {real}/{len(units)} run | "
                      + "cap-wall/僵死 放开是收益，host-slow/疑似回归 放开是漏放"
                      + note)
            if per_run and examples > 0:
                detail += " | 例子 " + ", ".join(
                    f"{rid}:a{att}({bucket})"
                    for (rid, att), bucket in list(per_run.items())[:examples])
            details.append(detail)
            # v0.9.487：该档的 eff-factor 行紧贴在它的放开明细之前——先说「削了多少」，
            # 再说「放开的是哪档」，读的人不用回头找 cap-binds。
            eff_lines.append(cap_eff_line(env, cap, factor, recs))
            if with_margin:
                margins.append(freed_margin_line(
                    env, f"cap {cap:g}", base, recs, base_hard))
        print(f"CAP SCAN | env {env} | 样本 {len(scoped)} | " + " | ".join(cells))
        # v0.9.487：基准 cap 也报一行 eff-factor（今天 cap 4.0 削了谁、削到多少）。
        print(cap_eff_line(env, base_cap, factor, base))
        for eff_line, line in zip(eff_lines, details):
            print(eff_line)
            print(line)
        if with_margin:
            print(margin_line(env, f"基准 cap {base_cap:g}", base))
            for marg in margins:
                print(marg)


MARGIN_HARD_PP = 10.0
# 分档线只是**显示用**的刻度，不是判定线：任何一档里的行都是真判红，
# 不许反向推导成「余量小就不算红」。刻度从紧到松，最后一项 None 是开口。
MARGIN_BANDS = ((1.0, "<=1%"), (3.0, "1-3%"), (5.0, "3-5%"),
                (10.0, "5-10%"), (None, ">10%"))


def margin_of(rec):
    """红行的超阈余量（%）= p95/thr - 1。只对红行有定义，绿行返回 None。

    为什么单看这个：run 内 4 条 repeat 的 cv 中位只有 0.85%（p75 1.45%），
    所以 1~3% 的余量**不是测量噪声**，是「同宿主基线随窗口漂移」的量——
    拿它当噪声清掉，等于把基线采样不足的问题藏起来（见 --with-margin 文档）。
    """
    thr = float(rec[4])
    if not rec[6] or thr <= 0:
        return None
    return (float(rec[3]) / thr - 1.0) * 100.0


def margin_band(x):
    for hi, label in MARGIN_BANDS:
        if hi is None or x <= hi:
            return label
    return MARGIN_BANDS[-1][1]


def is_hard(rec):
    """硬红 = 超阈 >10%。这一层才是「真问题」的规模：cap/refresh/p75 三个旋钮
    实测放开的行余量中位 1.2%~8.4%、最大 12.7%，几乎全落在脆红区。"""
    m = margin_of(rec)
    return m is not None and m > MARGIN_HARD_PP


def margin_line(env, label, recs):
    """一行：这批记录里红行的余量分布 + 硬红数。

    **硬红数不能跨视角比较**：余量是 p95 相对**当次阈值**算的，换个 cap/stat
    尺子就变了——p75 会把「本视角硬红」从 26 打到 11，那不是问题解决了，是
    分母的尺子抬高了。跨视角只能看 `freed_margin_line` 里的「基准阈值」列。
    """
    margins = [x for x in (margin_of(rec) for rec in recs) if x is not None]
    if not margins:
        return f"MARGIN | env {env} | {label} | 无红行"
    ordered = sorted(margins)
    med = ordered[len(ordered) // 2]
    tally = Counter(margin_band(x) for x in margins)
    hard = sum(1 for x in margins if x > MARGIN_HARD_PP)
    return (f"MARGIN | env {env} | {label} | 红 {len(margins)} | "
            f"余量中位 {med:.1f}% 最大 {ordered[-1]:.1f}% | "
            + " ".join(f"{label_:>6} {tally[label_]}"
                       for _, label_ in MARGIN_BANDS)
            + f" | 硬红(本视角阈值 >{MARGIN_HARD_PP:g}%) {hard}")


def freed_margin_line(env, label, base, recs, base_hard):
    """一行：这一步放开了几行、它们的余量有多薄、动到了几次硬红。

    「硬红剩 x/y」是拍板该看的那一列：总红数被脆红主导，任何微调都能刷低，
    但硬红几乎不动（实测 combo 4.1+k4 只碰到 26 次硬红里的 1 次）。

    这里的「硬红」一律按**基准阈值**量（`margin_of(before)`），与 `margin_line`
    的本视角阈值刻意不同——否则换了 cap 就连「被放开的行有多硬」都跟着漂。
    """
    freed = [margin_of(before) for before, after in zip(base, recs)
             if before[6] and not after[6]]
    freed = [x for x in freed if x is not None]
    if not freed:
        return f"MARGIN | env {env} | {label} | 放开 0 行 | 硬红剩 {base_hard}/{base_hard}"
    ordered = sorted(freed)
    med = ordered[len(ordered) // 2]
    hard = sum(1 for x in freed if x > MARGIN_HARD_PP)
    return (f"MARGIN | env {env} | {label} | 放开 {len(freed)} 行 | "
            f"余量中位 {med:.1f}% 最大 {ordered[-1]:.1f}% | "
            f"其中硬红(基准阈值) {hard} | 硬红剩 {base_hard - hard}/{base_hard}")


def _run_key(row):
    """(run_id, attempt)；没有 run_id 的行返回 None。

    v0.9.482：老行把 run_id 写成占位符 `-`（不是空串），旧版只看 `if rid` 就把
    它们当成同一个 run——3 条各自独立的老行被折成 1 个 unit，于是
    `--inclusion-missed` 报「10 次 run / 无标定 1」、实际是 12 次 run / 无标定 3。
    与 `_bucket_units` 自己的口径（「没有 run_id 的老行无法去重，各自单列，
    不编造合并」）相反，属于把不该合并的合并了。
    """
    rid = row[18].strip() if len(row) > 18 else ""
    att = (row[19].strip() or "-") if len(row) > 19 else "-"
    if not rid or rid == "-":
        return None
    return (rid, att)


def missed_line(env, absorbed, buckets, total_red, examples=3):
    """一行给出「被吞掉几次红 + 这几次分别归到哪档」。

    计数单位是 **run**，不是行：一次 run 会落 4 条 repeat 样本，按行数会把同一次红
    数 4 遍，「真回归被吞 10 次」立刻虚高。没有 run_id 的老行没法去重，各自单列。

    真回归 = host-slow + suspected-regression：这两档是机器/代码真的变慢了，
    被 all 口径吸收掉就等于漏放。cap-wall / baseline-deadlock 本来就是自伤，
    被吸收反而是好事——所以必须分档报，不能只报总数。
    """
    per_run, no_id = {}, 0
    for row, bucket in zip(absorbed, buckets):
        key = _run_key(row)
        if key is None:
            no_id += 1
            continue
        # 同一 run 的多个样本理论上同档；若不同，取「更严重」的那个，
        # 免得一次真回归被同 run 的边界噪声样本盖掉。
        prev = per_run.get(key)
        if prev is None or MISSED_BUCKETS.index(bucket) < MISSED_BUCKETS.index(prev):
            per_run[key] = bucket
    units = list(per_run.values()) + ["无标定"] * no_id
    tally = Counter(units)
    real = tally["host-slow"] + tally["suspected-regression"]
    parts = [f"{key} {tally[key]}" for key in MISSED_BUCKETS]
    sample = ""
    if per_run and examples > 0:
        picked = [f"{rid}:a{att}({bucket})"
                  for (rid, att), bucket in list(per_run.items())[:examples]]
        sample = " | 例子 " + ", ".join(picked)
    return (f"INCLUSION MISSED | env {env} | 被吸收 {len(absorbed)}/{total_red} 行"
            f"（{len(units)} 次 run）"
            + " | " + " | ".join(parts)
            + f" | 吸收掉的真回归 {real}/{len(units)} run"
            + " | 这一档才是拍板代价：自伤被吞是好事，真回归被吞是漏放"
            + sample)


def load_red_attrib():
    """动态加载 gate-red-attrib.py，复用它的六档归因口径。

    复用而不是重写：归因优先级（cap 墙 > 僵死 > 路径抖 > 宿主慢 > 疑似回归 > 边界）
    只能有一份实现，否则 `RED MIX` 与本行会对同一次红给出两个答案。
    """
    spec = importlib.util.spec_from_file_location(
        "gate_red_attrib_shared", SCRIPT_DIR / "gate-red-attrib.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def attribute_rows(rows_to_tag, history, calib_dir, env, cap, factor):
    """给每行查归因档位；查不到的记「无标定」，绝不猜。"""
    ra = load_red_attrib()
    payload = ra.join_data(Path(history), Path(calib_dir), env)
    runs = {(str(item.get("run")), str(item.get("run_attempt"))): item
            for item in (payload.get("runs") or [])}
    pairs = {(str(item.get("cur")), str(item.get("cur_attempt"))): item
             for item in (payload.get("pairs") or [])}
    versions = ra.load_versions(Path(history))
    buckets = []
    for row in rows_to_tag:
        rid = row[18].strip() if len(row) > 18 else ""
        att = (row[19].strip() or "-") if len(row) > 19 else "-"
        key = (rid, att)
        if key not in runs or key not in pairs:
            buckets.append("无标定")
            continue
        buckets.append(ra.summary_line(runs[key], versions, cap, factor, pairs)["bucket"])
    return buckets


def eff_factor_of(rec, cap, factor):
    """这一行在给定 cap 下的有效倍率 eff-factor = min(cap, base×factor)/base（v0.9.487）。

    记 raw = rec[7]（cap 截断前的 base×factor），则 base = raw/factor，
    eff = min(cap, raw) / (raw/factor) = factor × min(cap, raw) / raw。
    没被 cap 削的行 eff 恰为名义 factor（1.150）；被削的行越小说明削得越狠——
    0.9.477 真红 3.498×1.15=4.022 被削到 4.000，eff = 1.143（名义 1.150）。
    """
    raw = float(rec[7])
    if raw <= 0:
        return factor
    return factor * min(cap, raw) / raw


def cap_eff_line(env, cap, factor, recs):
    """CAP SCAN 的一档一行：这个 cap 把多少行的有效倍率削短、削到多少（v0.9.487）。

    只统计「被削」的行：thr_raw > cap（base×factor 被 cap 截成 cap）。逐宿主列出
    行数与最小 eff（与 `--by-host` 同一套 short_cpu 短名），并给出其中已判红的行数
    ——「被削得最狠的那几行现在是不是正好红着」就是 cap-wall 的直接读数。
    """
    capped = [rec for rec in recs if float(rec[7]) > cap + 1e-9]
    if not capped:
        return (f"CAP SCAN | env {env} | cap {cap:g} 未被 cap 削任何行"
                f"（eff-factor 全为名义 {factor:.3f}）")
    effs = sorted(eff_factor_of(rec, cap, factor) for rec in capped)
    by_cpu = {}
    for rec in capped:
        by_cpu.setdefault(short_cpu(rec[2]), []).append(rec)
    host_parts = []
    for cpu, items in sorted(by_cpu.items(), key=lambda kv: (-len(kv[1]), kv[0])):
        host_min = min(eff_factor_of(rec, cap, factor) for rec in items)
        host_parts.append(f"{cpu} {len(items)} 行（eff 最小 {host_min:.3f}）")
    red_n = sum(1 for rec in capped if rec[6])
    return (f"CAP SCAN | env {env} | cap {cap:g} 被 cap 削 {len(capped)} 行"
            f"（{len(by_cpu)} 台，其中红 {red_n} 行）| eff-factor 最小 {effs[0]:.3f}"
            f" 中位 {effs[len(effs) // 2]:.3f}（名义 {factor:.3f}）| 按宿主："
            + " · ".join(host_parts))


def short_cpu(cpu):
    """CPU 型号压成行内短名（9V45 / 7763 / 8573C / 8370C），只用于显示。

    规则：取「含数字、且不是 96-Core / 2.80GHz 这类尾巴」的 token。
    候选不唯一或一个都没有就原样返回全名——宁可行长一点，不许张冠李戴。
    """
    toks = [t for t in cpu.split()
            if any(ch.isdigit() for ch in t)
            and not t.endswith("GHz") and not t.endswith("-Core")]
    return toks[0] if len(toks) == 1 else cpu


def by_host(rows, envs, gt, factor, cap, host_min, group_min, abs_by_env,
            stat="median", history=None, calib_dir=None):
    """红按宿主（CPU 型号）拆开：硬红到底是不是一个「短清单」（只读）。

    0.9.481 量出硬红 28 次，但没说它们摊在几台机器上——而「按宿主开小灶」这个
    方案是否可行，全看这个数：只出在 3 台上是短清单，摊在十几台上就是尺子的问题。
    所以每台 CPU 报：红/硬红 行数、按 run 去重后的次数（老行各自单列，与
    `_bucket_units` 同口径）、硬红的超阈余量、以及归因（host-slow 是真慢、
    cap-wall / baseline-deadlock 是自伤）。
    归因：有硬红的宿主只看硬红；没有硬红的宿主退回看它的全部红行（行文写明）。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"BY HOST | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        recs = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                          abs_by_env, stat=stat, inclusion="green")
        red = [(row, rec) for row, rec in zip(ordered, recs) if rec[6]]
        n_cpu = len({rec[2] for rec in recs})
        if not red:
            print(f"BY HOST | env {env} | 基准 green@{cap:g} | 无红行（{n_cpu} 台 CPU）")
            continue
        groups = {}
        for row, rec in red:
            groups.setdefault(rec[2], []).append((row, rec))
        hard_rows = [(row, rec) for row, rec in red if is_hard(rec)]
        hard_n = len(hard_rows)
        hard_by_cpu = Counter(rec[2] for _, rec in hard_rows)
        summary = (f"BY HOST | env {env} | 基准 green@{cap:g} | 红 {len(red)} 行"
                   f"（{len(groups)}/{n_cpu} 台 CPU）| 硬红(本视角阈值 >{MARGIN_HARD_PP:g}%) {hard_n} 行")
        if hard_n:
            ranked = sorted(hard_by_cpu.items(), key=lambda kv: (-kv[1], kv[0]))
            summary += (f"（{len(ranked)}/{n_cpu} 台）| 硬红只出在："
                        + " · ".join(f"{short_cpu(cpu)} {n}（{n / hard_n * 100:.1f}%）"
                                     for cpu, n in ranked))
        print(summary)
        for cpu, items in sorted(
                groups.items(),
                key=lambda kv: (-hard_by_cpu.get(kv[0], 0), -len(kv[1]), kv[0])):
            rows_h = [row for row, _ in items]
            hards = [rec for _, rec in items if is_hard(rec)]
            units, _ = _bucket_units(rows_h, ["无标定"] * len(rows_h))
            # 有硬红就只看硬红的归因（拍板关心的就是这层）；没有硬红才退回看全部红行。
            target = [row for row, rec in items if is_hard(rec)] if hards else rows_h
            buckets, note = ["无标定"] * len(target), ""
            if history and target:
                try:
                    buckets = attribute_rows(target, history, calib_dir, env, cap, factor)
                except (RuntimeError, OSError, ValueError, KeyError) as exc:
                    note = f"（归因不可用 {str(exc)[:60]}）"
            target_units, _ = _bucket_units(target, buckets)
            tally = Counter(target_units)
            parts = " | ".join(f"{key} {tally[key]}" for key in MISSED_BUCKETS if tally[key])
            detail = (f"BY HOST | env {env} | {short_cpu(cpu)} | 红 {len(items)} 行"
                      f"（{len(units)} 次 run）| 硬红 {len(hards)} 行")
            if hards:
                margins = sorted(margin_of(rec) for rec in hards)
                detail += (f"（{len(target_units)} 次 run）| 硬红余量中位"
                           f" {margins[len(margins) // 2]:.1f}% 最大 {margins[-1]:.1f}%"
                           f" | 硬红归因 {parts}{note}")
            else:
                detail += f" | 红归因 {parts}{note}"
            print(detail)
        quiet = sorted({rec[2] for rec in recs} - set(groups))
        if quiet:
            print(f"BY HOST | env {env} | 无红 CPU {len(quiet)}/{n_cpu} 台："
                  + "、".join(short_cpu(cpu) for cpu in quiet))


def host_axes(rows, envs, gt, factor, base_cap, variants, host_min, group_min,
              abs_by_env, stat="median"):
    """基准与各候选视角（cap / refresh / combo）逐宿主并排（只读）。

    v0.9.485：`--cap-scan` / `--refresh-scan` / `--combo-scan` 只报总红数，
    `--by-host` 只拆基准视角——拍板前差的那一句是「这套旋钮下去，每台宿主
    各剩几次红」。这里在同一条时间线上把基准与每个候选各回放一遍，每台 CPU
    报 `红行/基准硬红剩`，括号里是红行相对基准的变化。

    `variants` 是 (label, cap, inclusion, refresh_k, refresh_host) 列表；cap 为 None 表示沿用
    基准 cap（`k:` 视角）；refresh_host 为 None 表示全局 refresh，写宿主短名/全名时只让该
    CPU 型号的连红刷新生效（`hostcombo:` 视角：cap 与按宿主 refresh 组合，如
    `hostcombo:4.1:9V45:2`）。硬红一律按**基准视角**的余量量（同 `freed_margin_line`）：
    换视角后阈值会动，本视角的 `is_hard` 会把「被上限削掉的余量」算成不硬，
    跨视角比就没有意义了。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"HOST AXIS | env {env} | 无 judge=ratio 家族样本")
            continue
        base_recs = replay_env(scoped, env, "ratio", gt, factor, base_cap, host_min,
                               group_min, abs_by_env, stat=stat, inclusion="green")
        hard_mask = [is_hard(rec) for rec in base_recs]

        def tally(recs):
            # 红行按 cpu 计；硬红只认「基准视角里是硬红、这个视角下仍红」的行。
            red, hard_left = Counter(), Counter()
            for idx, rec in enumerate(recs):
                if rec[6]:
                    red[rec[2]] += 1
                    if hard_mask[idx]:
                        hard_left[rec[2]] += 1
            return red, hard_left

        base_cpus_all = sorted({rec[2] for rec in base_recs})
        views, host_errors = [], []
        for label, cap_v, inclusion, k_v, host_token in variants:
            # v0.9.493：hostcombo 视角先用基准里出现过的 CPU 型号解析短名/全名，
            # 解析成功才把 refresh_hosts 收窄到这一台；解析失败照实打一行、不影响其它视角。
            refresh_hosts = None
            if host_token is not None:
                matches = [cpu for cpu in base_cpus_all
                           if cpu == host_token or short_cpu(cpu) == host_token]
                if not matches:
                    host_errors.append((label, f"宿主 {host_token} 不在样本里"
                                               f"（可选：{'、'.join(short_cpu(cpu) for cpu in base_cpus_all)}）"))
                    continue
                if len(matches) > 1:
                    host_errors.append((label, f"宿主短名 {host_token} 不唯一"
                                               f"（{'、'.join(matches)}），请写全名"))
                    continue
                refresh_hosts = {matches[0]}
            views.append((label, replay_env(
                scoped, env, "ratio", gt, factor, base_cap if cap_v is None else cap_v,
                host_min, group_min, abs_by_env, stat=stat, inclusion=inclusion,
                refresh_k=k_v, refresh_hosts=refresh_hosts)))
        base_red, base_hard_left = tally(base_recs)
        total_red, total_hard = sum(base_red.values()), sum(base_hard_left.values())
        # 基准红多的排前面；并列按短名排，输出顺序稳定（测试好断言）。
        base_cpus = sorted(base_red, key=lambda cpu: (-base_red[cpu], short_cpu(cpu)))
        all_cpus = set(base_red)
        for _, recs in views:
            all_cpus.update(rec[2] for rec in recs if rec[6])
        cpus = sorted(all_cpus, key=lambda cpu: (-base_red.get(cpu, 0), short_cpu(cpu)))
        cells = " · ".join(
            f"{short_cpu(cpu)} {base_red[cpu]}/{base_hard_left[cpu]}" for cpu in base_cpus
        ) or "无红行"
        print(f"HOST AXIS | env {env} | 样本 {len(scoped)} | 基准 green@{base_cap:g} | "
              f"红 {total_red} 行 | 基准硬红 {total_hard} 行 | {cells}")
        for label, msg in host_errors:
            print(f"HOST AXIS | env {env} | {label} | {msg}")
        for label, recs in views:
            red, hard_left = tally(recs)
            n_red, n_hard = sum(red.values()), sum(hard_left.values())
            cells = " · ".join(
                f"{short_cpu(cpu)} {red.get(cpu, 0)}/{hard_left.get(cpu, 0)}"
                f"（{red.get(cpu, 0) - base_red.get(cpu, 0):+d}）" for cpu in cpus)
            print(f"HOST AXIS | env {env} | {label} | 红 {n_red} 行（{n_red - total_red:+d}）| "
                  f"硬红剩 {n_hard}/{total_hard} | {cells}")


def run_axes(rows, envs, gt, factor, base_cap, variants, host_min, group_min,
             abs_by_env, stat="median", examples=5, history=None, calib_dir=None,
             attrib=False):
    """只读：候选旋钮的 run 级影响（v0.9.494）——红行少了不等于红 run 少了。

    `--host-axes` 只报行级红数（一行红也算一次），但 CI 失败是按 run 判的：
    一个 run 剩 1 行红和剩 4 行红同样失败。这里把基准与候选各回放到
    `_run_key(row)`（run_id+attempt）级，报「红 run 单元数 / 整 run 翻绿 /
    新红 / 部分转绿」，以及无 run_id 老行单列的行数（不编造合并，口径同
    `_run_key` 与 `--refresh-rescue`）。硬红仍按基准视角的余量量（跨视角可比）。
    只回放 judge=ratio 家族（同 `ratio_scoped`），判定/阈值/`thresholds.json` 一字不动。
    v0.9.495：`attrib=True` 时给每个候选的翻绿 run 补一行 `RUN AXIS ATTRIB`——把该 run
    在基准视角下的红行交给 `attribute_rows`（复用 gate-red-attrib 六档口径，按基准
    cap/factor 算），同一 run 跨档取更严重档；无标定单列，不把缺标定算成自伤或真回归。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"RUN AXIS | env {env} | 无 judge=ratio 家族样本")
            continue
        # replay_env 内部按 timestamp 字符串稳定排序；这里用同样的排序把记录对回原行。
        ordered = sorted(scoped, key=lambda row: row[0])
        base_recs = replay_env(scoped, env, "ratio", gt, factor, base_cap, host_min,
                               group_min, abs_by_env, stat=stat, inclusion="green")
        hard_mask = [is_hard(rec) for rec in base_recs]
        all_units = {key for row in ordered if (key := _run_key(row)) is not None}

        def summarize(recs, mask=None):
            # 返回：红行数、无 run_id 红行数、硬红行数、无 run_id 硬红行数、
            #       run 单元 -> {red: 红行数, cpu: 宿主}、含硬红的 run 单元集合。
            red_rows = noid_red = hard_rows = noid_hard = 0
            per, hard_units = {}, set()
            for idx, (row, rec) in enumerate(zip(ordered, recs)):
                if not rec[6]:
                    continue
                red_rows += 1
                is_h = bool(mask[idx]) if mask is not None else False
                if is_h:
                    hard_rows += 1
                key = _run_key(row)
                if key is None:
                    noid_red += 1
                    if is_h:
                        noid_hard += 1
                    continue
                slot = per.setdefault(key, {"red": 0, "cpu": row[10].strip()})
                slot["red"] += 1
                if is_h:
                    hard_units.add(key)
            return red_rows, noid_red, hard_rows, noid_hard, per, hard_units

        b_red, b_noid, b_hard, b_hard_noid, b_units, b_hard_units = summarize(
            base_recs, hard_mask)
        print("NOTE         run 单元按 run_id+attempt（仅 judge=ratio 家族）；无 run_id 老行单列不合并；"
              "翻绿 = 该 run 在新视角下 0 红行")
        if attrib:
            print("NOTE         --run-axes-attrib 按基准 cap/factor 归因翻绿 run 的基准红行"
                  "（复用 gate-red-attrib 六档；无标定单列；自伤翻绿=收益，真回归翻绿=漏放）")
        base_red_rows = {}
        for row, rec in zip(ordered, base_recs):
            if rec[6]:
                key = _run_key(row)
                if key is not None:
                    base_red_rows.setdefault(key, []).append(row)
        print(f"RUN AXIS | env {env} | 样本 {len(scoped)} | 基准 green@{base_cap:g} | "
              f"红 {b_red} 行 | 红 run 单元 {len(b_units)}/{len(all_units)}"
              f"（无 run_id 红行 {b_noid}）| 硬红 {b_hard} 行"
              f"（含硬红 run 单元 {len(b_hard_units)} + 无 run_id {b_hard_noid} 行）")
        base_cpus_all = sorted({rec[2] for rec in base_recs})
        for label, cap_v, inclusion, k_v, host_token in variants:
            refresh_hosts = None
            if host_token is not None:
                matches = [cpu for cpu in base_cpus_all
                           if cpu == host_token or short_cpu(cpu) == host_token]
                if not matches:
                    print(f"RUN AXIS | env {env} | {label} | 宿主 {host_token} 不在样本里"
                          f"（可选：{'、'.join(short_cpu(cpu) for cpu in base_cpus_all)}）")
                    continue
                if len(matches) > 1:
                    print(f"RUN AXIS | env {env} | {label} | 宿主短名 {host_token} 不唯一"
                          f"（{'、'.join(matches)}），请写全名")
                    continue
                refresh_hosts = {matches[0]}
            recs = replay_env(scoped, env, "ratio", gt, factor,
                              base_cap if cap_v is None else cap_v, host_min, group_min,
                              abs_by_env, stat=stat, inclusion=inclusion,
                              refresh_k=k_v, refresh_hosts=refresh_hosts)
            c_red, c_noid, _, _, c_units, _ = summarize(recs)
            hard_left = sum(1 for idx, rec in enumerate(recs) if rec[6] and hard_mask[idx])
            flips = sorted(key for key in b_units if key not in c_units)
            new_red = sorted(key for key in c_units if key not in b_units)
            partial = sorted(key for key in b_units
                             if key in c_units and c_units[key]["red"] < b_units[key]["red"])
            flip_counts = Counter(short_cpu(b_units[key]["cpu"]) for key in flips)
            flip_detail = " · ".join(
                f"{cpu} {n}"
                for cpu, n in sorted(flip_counts.items(), key=lambda item: (-item[1], item[0]))
            ) or "无"
            line = (f"RUN AXIS | env {env} | {label} | 红 {c_red} 行（{c_red - b_red:+d}）| "
                    f"硬红剩 {hard_left}/{b_hard} | 红 run 单元 {len(c_units)}/{len(all_units)}"
                    f"（{len(c_units) - len(b_units):+d}）| 翻绿 {len(flips)}（{flip_detail}）· "
                    f"新红 {len(new_red)} · 部分转绿 {len(partial)} | 无 run_id 红行 {c_noid}"
                    f"（{c_noid - b_noid:+d}）")
            if flips:
                shown = "、".join(f"{rid}:{att}" for rid, att in flips[:examples])
                more = f" 等 {len(flips)} 个" if len(flips) > examples else ""
                line += f" | 翻绿 run：{shown}{more}"
            print(line)
            if attrib and flips:
                # 同一 run 的基准红行一起送归因；按 MISSED_BUCKETS 顺序取最严重档。
                flip_rows = [row for key in flips for row in base_red_rows.get(key, [])]
                buckets, note = ["无标定"] * len(flip_rows), ""
                if history and flip_rows:
                    try:
                        # 归因固定按基准 cap/factor 算（同 --by-host / --host-factor-scan）。
                        buckets = attribute_rows(flip_rows, history, calib_dir, env,
                                                 base_cap, factor)
                    except (RuntimeError, OSError, ValueError, KeyError) as exc:
                        note = f"（归因不可用 {str(exc)[:60]}）"
                idx = 0
                per_flip = {}
                for key in flips:
                    rows_n = len(base_red_rows.get(key, []))
                    run_buckets = buckets[idx:idx + rows_n]
                    idx += rows_n
                    per_flip[key] = min(
                        run_buckets or ["无标定"],
                        key=lambda b: MISSED_BUCKETS.index(b)
                        if b in MISSED_BUCKETS else len(MISSED_BUCKETS) - 1,
                    )
                tally = Counter(per_flip[key] for key in flips)
                parts = " | ".join(f"{key} {tally[key]}"
                                   for key in MISSED_BUCKETS if tally[key])
                no_calib = tally["无标定"]
                banded = len(flips) - no_calib
                real = tally["host-slow"] + tally["suspected-regression"]
                self_harm = tally["cap-wall"] + tally["baseline-deadlock"]
                detail = "、".join(
                    f"{rid}:{att}({per_flip[(rid, att)]})"
                    for rid, att in flips[:examples]
                )
                if len(flips) > examples:
                    detail += f" 等 {len(flips)} 个"
                print(f"RUN AXIS ATTRIB | env {env} | {label} | 翻绿 {len(flips)} 次 run 归因："
                      f"{parts} | 真回归 {real}/{banded} 有标定 · 自伤 {self_harm}/{banded}"
                      f" | 无标定 {no_calib}{note} | 明细：{detail}")


def parse_axis_variants(raw, flag, parser):
    """--host-axes / --run-axes 共用的候选视角解析（v0.9.494 抽出，避免两份语法漂移）。"""
    variants = []
    for token in raw.split(","):
        token = token.strip()
        if not token:
            continue
        kind, _, rest = token.partition(":")
        if kind == "cap":
            try:
                cap_v = float(rest)
            except ValueError:
                parser.error(f"{flag} 里的 {token!r} 的 cap 不是数字")
            if cap_v <= 0:
                parser.error(f"{flag} 的 cap 必须 > 0")
            variants.append((f"cap {cap_v:g}", cap_v, "green", 3, None))
        elif kind == "k":
            try:
                k_v = int(rest)
            except ValueError:
                parser.error(f"{flag} 里的 {token!r} 的 k 不是整数")
            if k_v < 1:
                parser.error(f"{flag} 的 k 必须 >= 1（k=0 等于不要门禁）")
            # cap 留 None：解析发生在读配置之前，回放时用基准 cap（同 --refresh-scan）。
            variants.append((f"k {k_v}", None, "refresh", k_v, None))
        elif kind == "combo":
            parts = rest.split(":")
            try:
                if len(parts) != 2:
                    raise ValueError
                cap_v, k_v = float(parts[0]), int(parts[1])
            except ValueError:
                parser.error(f"{flag} 里的 {token!r} 要写成 combo:cap:k（如 combo:4.1:4）")
            if cap_v <= 0 or k_v < 1:
                parser.error(f"{flag} 的 combo cap 必须 > 0、k 必须 >= 1")
            variants.append((f"cap {cap_v:g} + k {k_v}", cap_v, "refresh", k_v, None))
        elif kind == "hostcombo":
            # v0.9.493：cap 与「按宿主 refresh」组合（只让一台 CPU 吃 refresh k）。
            parts = rest.split(":")
            if len(parts) != 3 or not parts[1].strip():
                parser.error(f"{flag} 里的 {token!r} 要写成 hostcombo:cap:HOST:k"
                             "（如 hostcombo:4.1:9V45:2）")
            try:
                cap_v, k_v = float(parts[0]), int(parts[2])
            except ValueError:
                parser.error(f"{flag} 里的 {token!r} 不是 hostcombo:cap:HOST:k 数字")
            if cap_v <= 0 or k_v < 1:
                parser.error(f"{flag} 的 hostcombo cap 必须 > 0、k 必须 >= 1")
            host_tok = parts[1].strip()
            variants.append(
                (f"cap {cap_v:g} + {host_tok} k {k_v}", cap_v, "refresh", k_v, host_tok))
        else:
            parser.error(f"{flag} 里的 {token!r} 认不出"
                         "（只认 cap:4.1 / k:4 / combo:4.1:4 / hostcombo:4.1:9V45:2）")
    if not variants:
        parser.error(f"{flag} 至少要给一个候选视角（如 cap:4.1,k:4,combo:4.1:4）")
    return variants


def host_factor_scan(rows, envs, gt, factor, cap, host, factors, host_min, group_min,
                     abs_by_env, stat="median", history=None, calib_dir=None):
    """只读预演「按宿主开小灶」：只把某一台 CPU 的 ratio 倍率调高，其余宿主不变。

    v0.9.491：拍板表里「按宿主开小灶（9V45）」一直缺一张曲线——调高 9V45 的倍率
    少几次红、动到几条硬红、新放开的路行按基准视角归到哪档（是自伤还是真回归）。
    这里复用 replay_env 的 factor_overrides：判定公式 min(cap, base×倍率) 一位不动，
    只是把目标 CPU 的倍率从出厂 factor 换成候选值；基线收样仍是 green（生产现状），
    硬红一律按基准视角的余量量（同 host_axes 的 hard_mask）。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"HOST FACTOR SCAN | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        base_recs = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                               abs_by_env, stat=stat, inclusion="green")
        cpus = sorted({rec[2] for rec in base_recs})
        matches = [cpu for cpu in cpus if cpu == host or short_cpu(cpu) == host]
        if not matches:
            print(f"HOST FACTOR SCAN | env {env} | 宿主 {host} 不在样本里"
                  f"（可选：{'、'.join(short_cpu(cpu) for cpu in cpus)}）")
            continue
        if len(matches) > 1:
            print(f"HOST FACTOR SCAN | env {env} | 宿主短名 {host} 不唯一"
                  f"（{'、'.join(matches)}），请写全名")
            continue
        target_cpu = matches[0]
        hard_mask = [is_hard(rec) for rec in base_recs]

        def tally(recs):
            # 红行按 cpu 计；硬红只认「基准视角里是硬红、这个视角下仍红」的行。
            red, hard_left = Counter(), Counter()
            for idx, rec in enumerate(recs):
                if rec[6]:
                    red[rec[2]] += 1
                    if hard_mask[idx]:
                        hard_left[rec[2]] += 1
            return red, hard_left

        base_red, base_hard = tally(base_recs)
        total_red, total_hard = sum(base_red.values()), sum(base_hard.values())
        base_cpus = sorted(base_red, key=lambda cpu: (-base_red[cpu], short_cpu(cpu)))
        cells = " · ".join(
            f"{short_cpu(cpu)} {base_red[cpu]}/{base_hard[cpu]}" for cpu in base_cpus) or "无红行"
        print(f"HOST FACTOR SCAN | env {env} | 样本 {len(scoped)} | 基准 factor {factor:.3f} "
              f"green@{cap:g} | 红 {total_red} 行 | 基准硬红 {total_hard} 行 | {cells}")
        target_red = base_red.get(target_cpu, 0)
        for f in factors:
            recs = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                              abs_by_env, stat=stat, inclusion="green",
                              factor_overrides={target_cpu: f})
            red, hard_left = tally(recs)
            n_red, n_hard = sum(red.values()), sum(hard_left.values())
            freed = [row for row, before, after in zip(ordered, base_recs, recs)
                     if before[6] and not after[6]]
            buckets, note = ["无标定"] * len(freed), ""
            if freed and history:
                try:
                    # 归因按**基准视角**的 cap/factor 算（同 cap_scan）。
                    buckets = attribute_rows(freed, history, calib_dir, env, cap, factor)
                except (RuntimeError, OSError, ValueError, KeyError) as exc:
                    note = f"（归因不可用 {str(exc)[:60]}）"
            units, _ = _bucket_units(freed, buckets)
            tally_units = Counter(units)
            real = tally_units["host-slow"] + tally_units["suspected-regression"]
            parts = " | ".join(f"{key} {tally_units[key]}" for key in MISSED_BUCKETS)
            t_red, t_hard = red.get(target_cpu, 0), hard_left.get(target_cpu, 0)
            print(f"HOST FACTOR SCAN | env {env} | {short_cpu(target_cpu)} factor {f:.3f} | "
                  f"红 {n_red} 行（{n_red - total_red:+d}）| 硬红剩 {n_hard}/{total_hard} | "
                  f"{short_cpu(target_cpu)} {t_red}/{t_hard}（{t_red - target_red:+d}）| "
                  f"新放开 {len(freed)} 行（{len(units)} 次 run）| {parts} | "
                  f"放开真回归 {real}/{len(units)} run | "
                  f"cap-wall/僵死 放开是收益，host-slow/疑似回归 放开是漏放{note}")


def host_refresh_scan(rows, envs, gt, factor, cap, host, ks, host_min, group_min,
                      abs_by_env, stat="median", history=None, calib_dir=None):
    """只读预演「按宿主开小灶」：只让某一台 CPU 型号的连红刷新生效，其余宿主保持 green。

    v0.9.492：0.9.491 的结论是 9V45 开小灶优先 refresh k 而不是调倍率，但现有
    `--refresh-scan` 只能全局开 k（会把 9V74 的 48998064566 也放掉）。这里用
    replay_env 的 refresh_hosts 把 refresh 口子限定在目标 CPU 上，其余宿主按生产
    green 口径收样；判定公式 min(cap, base×factor) 一位不动，归因与硬红仍按基准
    green@cap 视角（同 host_factor_scan）。
    """
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"HOST REFRESH SCAN | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        base_recs = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                               abs_by_env, stat=stat, inclusion="green")
        cpus = sorted({rec[2] for rec in base_recs})
        matches = [cpu for cpu in cpus if cpu == host or short_cpu(cpu) == host]
        if not matches:
            print(f"HOST REFRESH SCAN | env {env} | 宿主 {host} 不在样本里"
                  f"（可选：{'、'.join(short_cpu(cpu) for cpu in cpus)}）")
            continue
        if len(matches) > 1:
            print(f"HOST REFRESH SCAN | env {env} | 宿主短名 {host} 不唯一"
                  f"（{'、'.join(matches)}），请写全名")
            continue
        target_cpu = matches[0]
        hard_mask = [is_hard(rec) for rec in base_recs]

        def tally(recs):
            # 红行按 cpu 计；硬红只认「基准视角里是硬红、这个视角下仍红」的行。
            red, hard_left = Counter(), Counter()
            for idx, rec in enumerate(recs):
                if rec[6]:
                    red[rec[2]] += 1
                    if hard_mask[idx]:
                        hard_left[rec[2]] += 1
            return red, hard_left

        base_red, base_hard = tally(base_recs)
        total_red, total_hard = sum(base_red.values()), sum(base_hard.values())
        base_cpus = sorted(base_red, key=lambda cpu: (-base_red[cpu], short_cpu(cpu)))
        cells = " · ".join(
            f"{short_cpu(cpu)} {base_red[cpu]}/{base_hard[cpu]}" for cpu in base_cpus) or "无红行"
        print(f"HOST REFRESH SCAN | env {env} | 样本 {len(scoped)} | 基准 green@{cap:g} "
              f"| 红 {total_red} 行 | 基准硬红 {total_hard} 行 | {cells}")
        target_red = base_red.get(target_cpu, 0)
        for k in ks:
            recs = replay_env(ordered, env, "ratio", gt, factor, cap, host_min, group_min,
                              abs_by_env, stat=stat, inclusion="refresh", refresh_k=k,
                              refresh_hosts={target_cpu})
            red, hard_left = tally(recs)
            n_red, n_hard = sum(red.values()), sum(hard_left.values())
            freed = [row for row, before, after in zip(ordered, base_recs, recs)
                     if before[6] and not after[6]]
            buckets, note = ["无标定"] * len(freed), ""
            if freed and history:
                try:
                    # 归因按**基准视角**的 cap/factor 算（同 cap_scan / host_factor_scan）。
                    buckets = attribute_rows(freed, history, calib_dir, env, cap, factor)
                except (RuntimeError, OSError, ValueError, KeyError) as exc:
                    note = f"（归因不可用 {str(exc)[:60]}）"
            units, _ = _bucket_units(freed, buckets)
            tally_units = Counter(units)
            real = tally_units["host-slow"] + tally_units["suspected-regression"]
            parts = " | ".join(f"{key} {tally_units[key]}" for key in MISSED_BUCKETS)
            t_red, t_hard = red.get(target_cpu, 0), hard_left.get(target_cpu, 0)
            print(f"HOST REFRESH SCAN | env {env} | {short_cpu(target_cpu)} k {k} | "
                  f"红 {n_red} 行（{n_red - total_red:+d}）| 硬红剩 {n_hard}/{total_hard} | "
                  f"{short_cpu(target_cpu)} {t_red}/{t_hard}（{t_red - target_red:+d}）| "
                  f"新放开 {len(freed)} 行（{len(units)} 次 run）| {parts} | "
                  f"放开真回归 {real}/{len(units)} run | "
                  f"cap-wall/僵死 放开是收益，host-slow/疑似回归 放开是漏放{note}")


def inclusion_missed(rows, envs, gt, factor, cap, host_min, group_min, abs_by_env,
                     stat="median", refresh_k=3, history=None, calib_dir=None,
                     examples=3):
    """green 口径吞掉的那几次红，分别是哪一档（只读）。"""
    for env in envs:
        scoped = ratio_scoped(rows, env)
        if not scoped:
            print(f"INCLUSION MISSED | env {env} | 无 judge=ratio 家族样本")
            continue
        ordered = sorted(scoped, key=lambda row: row[0])
        judged = [row for row in ordered if judged_by_ratio(row)]
        green = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                           abs_by_env, stat=stat, inclusion="green", refresh_k=refresh_k)
        allrec = replay_env(scoped, env, "ratio", gt, factor, cap, host_min, group_min,
                            abs_by_env, stat=stat, inclusion="all", refresh_k=refresh_k)
        absorbed = missed_rows(judged, green, allrec)
        total_red = sum(1 for rec in green if rec[6])
        buckets = ["无标定"] * len(absorbed)
        note = ""
        if absorbed and history:
            try:
                buckets = attribute_rows(absorbed, history, calib_dir, env, cap, factor)
            except (RuntimeError, OSError, ValueError, KeyError) as exc:
                note = f" | 归因不可用（{str(exc)[:80]}）"
        print(missed_line(env, absorbed, buckets, total_red, examples=examples) + note)


def report_env_modes(rows, env, gt, factor, cap, host_min, group_min, abs_by_env,
                     fail_limit=20, stat="median"):
    """一个 env 三种读法并排：recorded（落盘 thr）/ abs（B 方案）/ counterf（回放）。

    为什么单开这张表：B（`ci_mode: "abs"`）与 C（人工删异常快行）吵了四轮，两边的
    数字都来自「单分组回放 + 手抄 job 日志」。而 history 第 9 列 `thr_ms` 就是**当次
    真实阈值**——直接拿它判，比任何回放都准。

    三种读法各能回答一个问题，缺一条就会得出相反的结论：
      recorded：当时到底红没红（只覆盖 judge=ratio 且 thr_ms>0 的行）；
      abs     ：换 B 方案后这些样本会不会红（覆盖全部可用行）；
      counterf：若历史基线能复现，ratio 会怎么判 —— 只用来量「口径差」，不可当事实，
                因为 CI 用的是当次 checkout，事后用同一份 history 复算不出当时的基线
                （实测同一批 9V74 行：落盘 thr 3.977，复算 3.614，差 10%）。
    """
    usable = [row for row in rows if env_of(row) == env]
    abs_thr = min(cap, float(abs_by_env.get(env, cap)))
    if not usable:
        print(f"GATE BACKTEST MODES | env {env} | 无可用样本")
        return 0
    judge_counts = Counter(
        (row[16].strip().lower() if len(row) > 16 and row[16].strip() else "unknown")
        for row in usable
    )
    recorded = []
    for row in usable:
        judge = (row[16] or "").strip().lower() if len(row) > 16 else ""
        try:
            thr = float(row[8])
        except (ValueError, IndexError):
            continue
        if judge in ("ratio", "relative") and thr > 0:
            recorded.append((row[0], row[12], row[10].strip(), float(row[4]), thr))
    abs_rows = [(row[0], row[12], row[10].strip(), float(row[4]), abs_thr) for row in usable]
    print(
        f"GATE BACKTEST MODES | env {env} | usable {len(usable)} "
        f"| judge ratio {judge_counts['ratio']} relative {judge_counts['relative']} "
        f"abs {judge_counts['abs']} unknown {judge_counts['unknown']} "
        f"| abs {abs_thr:.3f} | cap {cap:.3f} | factor {factor:.2f} "
        f"| host-min {host_min} | group-min {group_min}"
    )

    def worst(items, with_thr=True):
        if not items:
            return "worst -"
        hit = max(items, key=lambda item: item[3] / item[4])
        return (f"worst {hit[3]:.3f} @ {hit[2][:22]} thr {hit[4]:.3f} "
                f"({hit[3] / hit[4]:.3f}x)")

    r_fail = [item for item in recorded if item[3] > item[4] + 1e-9]
    print(f"MODE recorded | rows {len(recorded)} | fail {len(r_fail)} "
          f"| thr 来自落盘 thr_ms | {worst(recorded)}")
    a_fail = [item for item in abs_rows if item[3] > item[4] + 1e-9]
    print(f"MODE    abs    | rows {len(abs_rows)} | fail {len(a_fail)} | {worst(abs_rows)}")
    cf = replay_env(usable, env, "ratio", gt, factor, cap, host_min, group_min,
                    abs_by_env, stat)
    cf_scored = [item for item in cf]
    cf_fail = [item for item in cf_scored if item[6]]
    cf_hit = max(cf_fail, key=lambda item: item[3] / item[4]) if cf_fail else None
    cf_detail = (f"worst {cf_hit[3]:.3f} thr {cf_hit[4]:.3f} "
                 f"({cf_hit[3] / cf_hit[4]:.3f}x)") if cf_hit else "worst -"
    cf_levels = Counter(item[5] for item in cf_scored)
    print(f"MODE counterf | rows {len(cf_scored)} | fail {len(cf_fail)} | {cf_detail} "
          f"| level host {cf_levels['host']} group {cf_levels['group']} "
          f"abs {cf_levels['abs']} | 复算基线，非当时真相")
    # 差值只在「真按 ratio 判过」的行上算：abs/unknown 行当年就是 abs 4.0 判的，
    # 把它们算成「ratio 误杀」是假账。
    rec_ts = {item[0]: item[3] > item[4] + 1e-9 for item in recorded}
    abs_by_ts = {item[0]: item[3] > item[4] + 1e-9 for item in abs_rows}
    saved = [ts for ts, bad in rec_ts.items() if bad and not abs_by_ts.get(ts, False)]
    added = [ts for ts, bad in abs_by_ts.items() if bad and ts in rec_ts and not rec_ts[ts]]
    print(f"DIFF           | 同 {len(rec_ts)} 条（recorded）| ratio-fail "
          f"{sum(1 for bad in rec_ts.values() if bad)} / abs-fail "
          f"{sum(1 for ts in rec_ts if abs_by_ts.get(ts))} | saved-by-abs {len(saved)} "
          f"| added-by-abs {len(added)}")
    if r_fail:
        print("FAILS recorded")
        for ts, host, cpu, p95, thr in r_fail[:fail_limit]:
            short = host.split("-")[1] if host.startswith("vefaas-") else host
            print(f"  {short:<16}{cpu[:22]:<24}p95 {p95:.3f}  thr {thr:.3f}  "
                  f"{p95 / thr:.3f}x")
    if a_fail:
        print("FAILS abs")
        for ts, host, cpu, p95, thr in a_fail[:fail_limit]:
            short = host.split("-")[1] if host.startswith("vefaas-") else host
            print(f"  {short:<16}{cpu[:22]:<24}p95 {p95:.3f}  abs {thr:.3f}  "
                  f"{p95 / thr:.3f}x")
    return 0


def group_buckets(rows, gt):
    """按 CPU|核数 聚簇，返回 {(normalized_cpu, cores): [row, ...]}。

    机型列为空的旧行不参与：它们无法成为 cpu-group 的 key，列进来只会误导。
    """
    buckets = {}
    for row in rows:
        cpu = gt.normalize_cpu(row[10].strip())
        if not cpu:
            continue
        buckets.setdefault((cpu, row[11].strip()), []).append(row)
    return buckets


def summarize_groups(rows, gt, factor, cap, host_min, min_samples,
                     group_min=1, abs_ms=None):
    """逐分组一行汇总：口径差异是不是只出现在某一机型上一眼可见。"""
    buckets = group_buckets(rows, gt)
    picked = [(key, items) for key, items in buckets.items() if len(items) >= min_samples]
    picked.sort(key=lambda item: (-len(item[1]), item[0]))
    if not picked:
        print(f"GATE BACKTEST GROUPS: 没有可用样本 >= {min_samples} 的分组")
        return 1
    print(
        f"GATE BACKTEST GROUPS | groups {len(picked)} | factor {factor:.2f} "
        f"| cap {cap:.3f} | host-min {host_min} | group-min {group_min} "
        f"| min-samples {min_samples}"
    )
    print("NOTE         history 仅含 margin>=0 的过关行，本回放只能量误判、量不了漏判")
    rows_out = []
    for (cpu, cores), group in picked:
        display = next((row[10].strip() for row in group if row[10].strip()), cpu)
        label = f"{display}|{cores}"
        medians = instance_medians(group)
        values = [float(row[4]) for row in group]
        steady_med = stat_of(values, "med")
        thr_med = min(cap, steady_med * factor)
        det_min, star = None, False
        for host, med in medians.items():
            host_values = [float(row[4]) for row in group if row[12] == host]
            noise = (max(host_values) / med - 1.0) * 100.0
            det = (thr_med / med - 1.0) * 100.0
            if det_min is None or det < det_min:
                det_min, star = det, det < noise
        first_run, seen = 0, set()
        for row in group:
            if row[12] not in seen:
                first_run += 1
                seen.add(row[12])
        fails = {}
        for policy in ("host-first", "group-med", "group-p75"):
            scored, items = replay(group, policy, factor, cap, host_min, group_min, abs_ms)
            fails[policy] = len(items)
        # 自伤率（v0.9.368）：把分组全量样本套回本组稳态 thr，数有几条自己过不了。
        # 复用 gate-threshold.py 的 risk_fields，保证「over」的定义只有一份；
        # med 口径即现状（新宿主首跑借用），p75 口径即待拍板的放宽方案，
        # 两列并排后「放宽能消掉几条误判、代价是多少余量」在同一行里能直接读出来。
        ov_med = gt.risk_fields(values, thr_med)
        ov_p75 = gt.risk_fields(values, min(cap, stat_of(values, "p75") * factor))
        rows_out.append((
            label, len(group), len(medians), first_run,
            fails["host-first"], fails["group-med"], fails["group-p75"],
            "yes" if steady_med * factor >= cap else "-",
            f"{det_min:.1f}%{'*' if star else ''}",
            f"{ov_med[0]}/{len(values)}", f"{ov_p75[0]}/{len(values)}",
        ))
    width = min(44, max(len(item[0]) for item in rows_out) + 1)
    print(f"{'GROUP':<{width}}{'n':>4}{'inst':>5}{'first':>6}"
          f"{'f-host':>7}{'f-med':>6}{'f-p75':>6}{'cap':>5}{'det-med':>9}"
          f"{'ov-med':>8}{'ov-p75':>8}")
    for row in rows_out:
        label, n, inst, first, fh, fm, fp, cap_state, det, ov_med, ov_p75 = row
        print(f"{label:<{width}}{n:>4}{inst:>5}{first:>6}{fh:>7}{fm:>6}{fp:>6}"
              f"{cap_state:>5}{det:>9}{ov_med:>8}{ov_p75:>8}")
    print("cap   稳态 med 口径 thr 顶到 cap（此分组内各口径判定等价）")
    print("det-med  最慢实例在 med 口径下的可检测变慢幅度，* 表示小于该实例自身噪声")
    print("ov-med/ov-p75  本组样本套回 med / p75 口径稳态 thr 后的越界条数（分母=本组可用样本）")
    return 0


def first_run_rows(rows, factor, cap, host_min=1):
    """「借分组基线」的那几条：宿主先验样本不足 host_min_samples 时逐条预演。

    为什么单列这段：宿主一旦攒够样本，host-first 就切到宿主中位，实例偏移不再
    影响判定；med 与 p75 的差别全部落在这几条上。`host_min=1` 即现状（只有真首跑），
    传 3 就是「若把 host_min_samples 改成 3」的代价面。
    history 只落过关行，所以这里量的仍然是「误判」方向。
    返回 [(host, n_prior, p95, thr_med, thr_p75, fail_med, fail_p75), ...]。
    """
    ordered = sorted(rows, key=lambda row: row[0])
    seen = Counter()
    prior = []
    out = []
    for row in ordered:
        p95 = float(row[4])
        if not judged_by_ratio(row):
            seen[row[12]] += 1
            prior.append(row)
            continue
        if seen[row[12]] < host_min:
            base_values = [float(item[4]) for item in prior]
            # 本组第一条没有先验，任何口径都给不出 baseline，跳过而不是记 0。
            if base_values:
                thr_med = min(cap, statistics.median(base_values) * factor)
                thr_p75 = min(cap, stat_of(base_values, "p75") * factor)
                out.append((row[12], seen[row[12]], p95, thr_med, thr_p75,
                            p95 > thr_med + 1e-9, p95 > thr_p75 + 1e-9))
        seen[row[12]] += 1
        prior.append(row)
    return out


def report_first_runs(group, factor, cap, host_min=1):
    """单组首跑明细：每条首跑一行，末尾给 med / p75 的误判条数对比。"""
    items = first_run_rows(group, factor, cap, host_min)
    print(f"GATE BACKTEST FIRST RUN | usable {len(group)} | cold {len(items)} "
          f"| host-min {host_min} | factor {factor:.2f} | cap {cap:.3f}")
    if not items:
        print("FIRST RUN none | 本组没有「宿主样本不足 host-min 的先验行」")
        return 0
    print("NOTE          history 只含过关行，故本表量的是首跑误判，量不了漏判")
    print(f"{'INSTANCE':<12}{'prior':>6}{'p95':>7}{'thr-med':>9}{'thr-p75':>9}{'med':>6}{'p75':>6}")
    for host, n_prior, p95, thr_med, thr_p75, f_med, f_p75 in items:
        short = host.split("-")[1] if host.startswith("vefaas-") else host
        print(f"{short:<12}{n_prior:>6}{p95:>7.3f}{thr_med:>9.3f}{thr_p75:>9.3f}"
              f"{'fail' if f_med else 'ok':>6}{'fail' if f_p75 else 'ok':>6}")
    bad_med = sum(1 for item in items if item[5])
    bad_p75 = sum(1 for item in items if item[6])
    print(f"SUMMARY | cold {len(items)} | fail-med {bad_med} | fail-p75 {bad_p75} "
          f"| saved {bad_med - bad_p75}")
    print("saved    p75 口径（hybrid 的首跑分支）比现状 med 少误判的条数")
    return 0


def summarize_first_runs(rows, gt, factor, cap, min_samples, host_min=1):
    """--all-groups --first-run：分组各一行，看哪一组还有首跑误判。"""
    buckets = group_buckets(rows, gt)
    picked = [(key, items) for key, items in buckets.items() if len(items) >= min_samples]
    picked.sort(key=lambda item: (-len(item[1]), item[0]))
    if not picked:
        print(f"GATE BACKTEST FIRST RUN GROUPS: 没有可用样本 >= {min_samples} 的分组")
        return 1
    print(f"GATE BACKTEST FIRST RUN GROUPS | groups {len(picked)} | host-min {host_min} "
          f"| factor {factor:.2f} | cap {cap:.3f} | min-samples {min_samples}")
    print("NOTE          history 只含过关行，本表量的是首跑误判，量不了漏判")
    rows_out = []
    for (cpu, cores), group in picked:
        display = next((row[10].strip() for row in group if row[10].strip()), cpu)
        items = first_run_rows(group, factor, cap, host_min)
        bad_med = sum(1 for item in items if item[5])
        bad_p75 = sum(1 for item in items if item[6])
        rows_out.append((f"{display}|{cores}", len(items), bad_med, bad_p75,
                         bad_med - bad_p75))
    width = min(44, max(len(item[0]) for item in rows_out) + 1)
    print(f"{'GROUP':<{width}}{'cold':>6}{'fail-med':>9}{'fail-p75':>9}{'saved':>7}")
    for label, first, bad_med, bad_p75, saved in rows_out:
        print(f"{label:<{width}}{first:>6}{bad_med:>9}{bad_p75:>9}{saved:>7}")
    print("saved   p75 口径（hybrid 的首跑分支）比现状 med 少误判的条数")
    return 0


def instance_medians(rows):
    """每个 host_name 的 p95 中位：作为「这台机器的常态」基准。"""
    values = {}
    for row in rows:
        values.setdefault(row[12], []).append(float(row[4]))
    return {host: statistics.median(items) for host, items in values.items()}


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="按几种 baseline 选样口径回放 history，统计会判 fail 的条数（只读）"
    )
    parser.add_argument("--history", default="bench/perf-history.tsv")
    parser.add_argument("--cpu", default="", help="分组 CPU 型号；默认取样本最多的分组")
    parser.add_argument("--cores", default="", help="分组核数；与 --cpu 同时给出")
    parser.add_argument("--factor", type=float, default=None, help="ratio 容差，默认读统一配置")
    parser.add_argument("--cap", type=float, default=None, help="硬 cap，默认读统一配置")
    parser.add_argument(
        "--baseline-stat", choices=("median", "p75"), default=None,
        help="回放用的 ratio 基线统计量；默认读统一配置（median）",
    )
    parser.add_argument("--host-min", type=int, default=None, help="宿主基线最少样本数")
    parser.add_argument(
        "--group-min", type=int, default=None,
        help="cpu-group 基线最少样本数（模拟 A 方案）；不足时按该 env 的 abs 判，默认读配置",
    )
    parser.add_argument("--fail-limit", type=int, default=20, help="FAILS 明细最多打印多少条")
    parser.add_argument(
        "--all-groups", action="store_true",
        help="逐分组一行汇总（不做单组明细），用于判断口径问题是否只在某一机型",
    )
    parser.add_argument(
        "--min-group-samples", type=int, default=2,
        help="--all-groups 时最少可用样本数（默认 2）",
    )
    parser.add_argument(
        "--first-run", action="store_true",
        help="只看新实例首跑：med / p75 口径各会误判几条（只读，可与 --all-groups 组合）",
    )
    parser.add_argument(
        "--env", choices=("local", "ci", "all"), default="all",
        help="执行环境：--modes 对比哪几个 env（all=local+ci 各一张表）；"
             "单组 / --all-groups / --first-run 只回放该 env 的样本（all=不过滤，默认）",
    )
    parser.add_argument(
        "--inclusion", choices=("all", "green", "refresh"), default="all",
        help="只读：基线收不收红样本（all 默认=历来回放口径 / green=生产现状 / refresh=同机连红 k 次后收）",
    )
    parser.add_argument(
        "--refresh-k", type=int, default=3,
        help="只读：--inclusion refresh 用，连红达到几次才把那串红样本收进基线（默认 3，<1 被拒）",
    )
    parser.add_argument(
        "--inclusion-compare", action="store_true",
        help="只读：一行对比 green / all / refresh-k 三种收样口径还剩几次红（--modes 同坐标系）",
    )
    parser.add_argument(
        "--inclusion-missed", action="store_true",
        help="只读：green 口径判红、all 口径判绿的那几次红分别归到哪档（真回归会被吞几次）",
    )
    parser.add_argument(
        "--combo-scan", default="",
        help="只读：逗号分隔的 cap:k 列表（如 4.1:4），组合重放看真实红数（单轴相加只是上界）",
    )
    parser.add_argument(
        "--refresh-scan", default="",
        help="只读：逗号分隔的 k 列表（如 2,3,4），逐档看重放少几次红、放开的是哪几档",
    )
    parser.add_argument(
        "--cap-scan", default="",
        help="只读：逗号分隔的 cap 列表（如 4.0,4.3,4.5），逐档重放看红数与新放开的归因；第一个是基准",
    )
    parser.add_argument(
        "--with-margin", action="store_true",
        help="只读：给 cap/refresh/combo 扫描每个视角补一行超阈余量（红有多薄、动到几次硬红）；"
             "单独用则只打基准 green 的余量画像",
    )
    parser.add_argument(
        "--by-host", action="store_true",
        help="只读：红按宿主（CPU 型号）拆开——每台的红/硬红 行数、run 数、硬红余量、归因；"
             "回答「按宿主开小灶是不是一个短清单」",
    )
    parser.add_argument(
        "--refresh-rescue", action="store_true",
        help="只读：上 refresh k（--refresh-k）后到底救回了哪些红 run（整 run 全绿/部分转绿/未救），"
             "以及每台宿主尾部连红有几次被救回",
    )
    parser.add_argument(
        "--host-axes", default="",
        help="只读：逗号分隔的候选视角（cap:4.1 / k:4 / combo:4.1:4 / hostcombo:4.1:9V45:2），"
             "逐宿主并排基准与候选各剩几次红、硬红剩几个",
    )
    parser.add_argument(
        "--run-axes", default="",
        help="只读：逗号分隔的候选视角（同 --host-axes 语法）——按 run 单元（run_id+attempt）"
             "报红 run 数、整 run 翻绿/新红/部分转绿，回答「行级少红几次到底有几个 CI run 会变绿」",
    )
    parser.add_argument(
        "--run-axes-attrib", action="store_true",
        help="只读：配合 --run-axes，给翻绿 run 按基准 cap/factor 打六档归因（复用 gate-red-attrib；"
             "无标定单列），回答「翻绿的是自伤还是真回归」",
    )
    parser.add_argument(
        "--policy-scan", action="store_true",
        help="只读：对比 0b 选样口径（host-first / hybrid / group-med / group-p75）——"
             "含 fail 行回放、基线只用 green（gate!=fail），报红/硬红/翻绿 run 与六档归因",
    )
    parser.add_argument(
        "--host-factor-scan", default="",
        help="只读：HOST:f1,f2（如 9V45:1.2,1.25）——只把该 CPU 型号的 ratio 倍率调成各候选值，"
             "看少几次红、硬红剩多少、新放开的行归到哪档（按宿主开小灶预演）",
    )
    parser.add_argument(
        "--host-refresh-scan", default="",
        help="只读：HOST:k1,k2（如 9V45:2,3,4）——只让该 CPU 型号的连红刷新生效、其余宿主保持 green，"
             "看少几次红、硬红剩多少、新放开的行归到哪档（按宿主开小灶：refresh k 曲线）",
    )
    parser.add_argument(
        "--calib-dir", default="bench/calib",
        help="--inclusion-missed 用的标定目录（与 gate-red-attrib 同一份）",
    )
    parser.add_argument(
        "--modes", action="store_true",
        help="跨机型按生产口径重放整张 history，并排 ratio 与 env abs 两种判定（只读）",
    )
    args = parser.parse_args(argv)
    if args.all_groups and (args.cpu or args.cores):
        parser.error("--all-groups 与 --cpu/--cores 不能同时使用")
    if args.refresh_k < 1:
        parser.error("--refresh-k 必须 >= 1（连红 0 次就收红样本等于不要门禁）")
    combo_pairs = []
    if args.combo_scan.strip():
        for token in args.combo_scan.split(","):
            token = token.strip()
            if not token:
                continue
            if ":" not in token:
                parser.error(f"--combo-scan 里的 {token!r} 要写成 cap:k（如 4.1:4）")
            cap_s, k_s = token.split(":", 1)
            try:
                cap_v, k_v = float(cap_s), int(k_s)
            except ValueError:
                parser.error(f"--combo-scan 里的 {token!r} 不是 cap:k 数字")
            if cap_v <= 0 or k_v < 1:
                parser.error("--combo-scan 的 cap 必须 > 0、k 必须 >= 1")
            combo_pairs.append((cap_v, k_v))
        if not combo_pairs:
            parser.error("--combo-scan 至少给一组 cap:k")
        if args.inclusion_compare or args.inclusion_missed or args.refresh_scan.strip() \
                or args.cap_scan.strip():
            parser.error("--combo-scan 与 --inclusion-*/--cap-scan/--refresh-scan 不能同时用")
        args.modes = True
    refresh_ks = []
    if args.refresh_scan.strip():
        for token in args.refresh_scan.split(","):
            token = token.strip()
            if not token:
                continue
            try:
                value = int(token)
            except ValueError:
                parser.error(f"--refresh-scan 里的 {token!r} 不是整数")
            if value < 1:
                parser.error("--refresh-scan 的 k 必须 >= 1（k=0 等于不要门禁）")
            refresh_ks.append(value)
        if not refresh_ks:
            parser.error("--refresh-scan 至少给一个 k")
        if args.inclusion_compare or args.inclusion_missed or args.cap_scan.strip():
            parser.error("--refresh-scan 与 --inclusion-*/--cap-scan 不能同时用（重放口径不同）")
        args.modes = True
    cap_scan_caps = []
    if args.cap_scan.strip():
        for token in args.cap_scan.split(","):
            token = token.strip()
            if not token:
                continue
            try:
                value = float(token)
            except ValueError:
                parser.error(f"--cap-scan 里的 {token!r} 不是数字")
            if value <= 0:
                parser.error("--cap-scan 的 cap 必须 > 0")
            cap_scan_caps.append(value)
        if len(cap_scan_caps) < 2:
            parser.error("--cap-scan 至少给两个 cap（第一个是基准）")
        if cap_scan_caps != sorted(cap_scan_caps):
            parser.error("--cap-scan 必须按升序给（基准在前）")
        if args.inclusion_compare or args.inclusion_missed:
            parser.error("--cap-scan 与 --inclusion-compare/--inclusion-missed 不能同时用（三次重放口径不同）")
        args.modes = True
    host_axis_variants = (parse_axis_variants(args.host_axes, "--host-axes", parser)
                          if args.host_axes.strip() else [])
    run_axes_variants = (parse_axis_variants(args.run_axes, "--run-axes", parser)
                         if args.run_axes.strip() else [])
    host_factor_host, host_factor_values = "", []
    if args.host_factor_scan.strip():
        if ":" not in args.host_factor_scan:
            parser.error("--host-factor-scan 要写成 HOST:f1,f2（如 9V45:1.2,1.25）")
        host_factor_host, _, rest = args.host_factor_scan.partition(":")
        host_factor_host = host_factor_host.strip()
        if not host_factor_host:
            parser.error("--host-factor-scan 缺宿主 CPU 名")
        for token in rest.split(","):
            token = token.strip()
            if not token:
                continue
            try:
                value = float(token)
            except ValueError:
                parser.error(f"--host-factor-scan 里的 {token!r} 不是数字")
            if value <= 0:
                parser.error("--host-factor-scan 的倍率必须 > 0")
            host_factor_values.append(value)
        if not host_factor_values:
            parser.error("--host-factor-scan 至少给一个倍率")
    host_refresh_host, host_refresh_values = "", []
    if args.host_refresh_scan.strip():
        if ":" not in args.host_refresh_scan:
            parser.error("--host-refresh-scan 要写成 HOST:k1,k2（如 9V45:2,3,4）")
        host_refresh_host, _, rest = args.host_refresh_scan.partition(":")
        host_refresh_host = host_refresh_host.strip()
        if not host_refresh_host:
            parser.error("--host-refresh-scan 缺宿主 CPU 名")
        for token in rest.split(","):
            token = token.strip()
            if not token:
                continue
            try:
                value = int(token)
            except ValueError:
                parser.error(f"--host-refresh-scan 里的 {token!r} 不是整数")
            if value < 1:
                parser.error("--host-refresh-scan 的 k 必须 >= 1（k=0 等于不要门禁）")
            host_refresh_values.append(value)
        if not host_refresh_values:
            parser.error("--host-refresh-scan 至少给一个 k")
    if host_refresh_values and (combo_pairs or refresh_ks or cap_scan_caps
                                or host_axis_variants or host_factor_values
                                or args.inclusion_compare or args.inclusion_missed
                                or args.by_host or args.refresh_rescue or args.with_margin):
        parser.error("--host-refresh-scan 不能与 --cap-scan/--refresh-scan/--combo-scan/"
                     "--host-axes/--host-factor-scan/--inclusion-*/--by-host/--refresh-rescue/"
                     "--with-margin 同时用（回放口径不同）")
    if host_refresh_values:
        args.modes = True
    if host_factor_values and (combo_pairs or refresh_ks or cap_scan_caps
                               or host_axis_variants or args.inclusion_compare
                               or args.inclusion_missed or args.by_host
                               or args.refresh_rescue or args.with_margin):
        parser.error("--host-factor-scan 不能与 --cap-scan/--refresh-scan/--combo-scan/"
                     "--host-axes/--inclusion-*/--by-host/--refresh-rescue/--with-margin 同时用"
                     "（回放口径不同）")
    if host_factor_values:
        args.modes = True
    if host_axis_variants and (combo_pairs or refresh_ks or cap_scan_caps
                               or args.inclusion_compare or args.inclusion_missed
                               or args.by_host or args.refresh_rescue or args.with_margin):
        parser.error("--host-axes 不能与 --cap-scan/--refresh-scan/--combo-scan/"
                     "--inclusion-*/--by-host/--refresh-rescue/--with-margin 同时用（回放口径不同）")
    if host_axis_variants:
        # 同 --by-host：要在整张表按 env 重放的坐标系里才分得动这几台宿主。
        args.modes = True
    if args.run_axes_attrib and not run_axes_variants:
        parser.error("--run-axes-attrib 必须与 --run-axes 同时使用")
    if run_axes_variants and (combo_pairs or refresh_ks or cap_scan_caps
                              or host_axis_variants or host_factor_values or host_refresh_values
                              or args.inclusion_compare or args.inclusion_missed or args.by_host
                              or args.refresh_rescue or args.with_margin):
        parser.error("--run-axes 不能与 --cap-scan/--refresh-scan/--combo-scan/--host-axes/"
                     "--host-factor-scan/--host-refresh-scan/--inclusion-*/--by-host/"
                     "--refresh-rescue/--with-margin 同时用（回放口径不同）")
    if run_axes_variants:
        # 同 --host-axes：按 run 单元回放必须整张表按 env 重放，切片会抽走别的宿主样本。
        args.modes = True
    if args.by_host and (combo_pairs or refresh_ks or cap_scan_caps
                         or args.inclusion_compare or args.inclusion_missed):
        parser.error("--by-host 不能与 --cap-scan/--refresh-scan/--combo-scan/--inclusion-* 同时用")
    if args.by_host and args.with_margin:
        parser.error("--by-host 自带硬红余量，不能与 --with-margin 同时用")
    if args.refresh_rescue and (combo_pairs or refresh_ks or cap_scan_caps
                                or args.inclusion_compare or args.inclusion_missed
                                or args.by_host or args.with_margin):
        parser.error("--refresh-rescue 不能与 --cap-scan/--refresh-scan/--combo-scan/"
                     "--inclusion-*/--by-host/--with-margin 同时用（回放口径不同）")
    if args.refresh_rescue:
        # 同 --by-host：必须在整张表按 env 重放的坐标系里比 green / refresh-k 两条线。
        args.modes = True
    if args.policy_scan and (combo_pairs or refresh_ks or cap_scan_caps
                             or host_axis_variants or host_factor_values or host_refresh_values
                             or run_axes_variants or args.inclusion_compare
                             or args.inclusion_missed or args.by_host
                             or args.refresh_rescue or args.with_margin):
        parser.error("--policy-scan 不能与 --cap-scan/--refresh-scan/--combo-scan/--host-axes/"
                     "--host-factor-scan/--host-refresh-scan/--run-axes/--inclusion-*/"
                     "--by-host/--refresh-rescue/--with-margin 同时用（回放口径不同）")
    if args.policy_scan:
        # 与 --by-host 同理：0b 四种选样口径必须整张表按 env 重放，切片会抽走分组样本。
        args.modes = True
    if args.with_margin and not (combo_pairs or refresh_ks or cap_scan_caps):
        # 单独用时只回放一次基准，构不成一组对比——但仍然要在整表坐标系里，
        # 切片会把别的机型样本抽走，余量分布就不是生产的了。
        args.modes = True
    if args.by_host:
        # 同 --with-margin：整张表按 env 重放，才能按 CPU 型号分得动这几台宿主。
        args.modes = True
    if args.inclusion_missed and not args.modes:
        # 与 --inclusion-compare 同理：必须在「整张表按 env 重放」的坐标系里算，
        # 单分组切片会把别的机型样本抽走，被吸收的行就不是同一批。
        args.modes = True
    if args.inclusion_compare and not args.modes:
        # 对比必须在「整张表按 env 重放」的坐标系里做，单分组切片会把别的机型样本
        # 抽走，算出来的连红长度和基线都不是生产形态。
        args.modes = True
    if args.modes and (args.all_groups or args.first_run or args.cpu or args.cores):
        # --modes 是「整张表按 env 重放」，跟单分组/首跑不是同一个坐标系，混用只会
        # 得到一张自相矛盾的表；直接拒掉比默默取其一安全。
        parser.error("--modes 不能与 --all-groups/--first-run/--cpu/--cores 同时使用")

    gt = load_gate_threshold()
    factor = args.factor if args.factor is not None else float(gt.DEFAULT_RATIO_FACTOR)
    cap = args.cap if args.cap is not None else float(gt.DEFAULT_CAP_MS)
    host_min = args.host_min if args.host_min is not None else int(gt.DEFAULT_HOST_MIN_SAMPLES)
    group_min = (args.group_min if args.group_min is not None
                 else int(getattr(gt, "DEFAULT_GROUP_MIN_SAMPLES", 1)))
    group_min = max(1, group_min)
    stat = args.baseline_stat or str(getattr(gt, "DEFAULT_BASELINE_STAT", "median"))
    # 分组不足时的兜底阈值：按行自己的 env 取 abs（CI 4.0 / 本地 3.3）。
    abs_ms = {"local": float(gt._CFG["local_abs_ms"]), "ci": float(gt._CFG["ci_abs_ms"])} \
        if group_min > 1 else None

    path = Path(args.history)
    if not path.is_absolute() and not path.exists():
        path = Path.cwd() / args.history
    # v0.9.454：样本筛选必须与判定用同一个 cap。此前 --cap 只作用于判定，样本仍按
    # 生产 4.0 筛，cap 提到 4.2 的回放会把 thr∈(4.0,4.2] 的样本静默丢掉，结论偏保守。
    rows = [
        row for row in gt.read_rows(path)
        if gt.host_key_matches(row) and gt.sample_usable(row, cap_ms=cap)
    ]
    # v0.9.496：--env 以前只对 --modes 生效，单组 / --all-groups / --first-run 静默忽略
    # （实测 `--all-groups --env ci` 与 `--env local` 输出逐字节相同，还混进 local 分组）。
    # 非 --modes 路径按 env_of(row) 过滤；默认 all 不过滤，保持旧命令输出逐位不变。
    if not args.modes and args.env != "all":
        rows = [row for row in rows if env_of(row) == args.env]
    # v0.9.374：先亮出判定方式分布。abs 行不进判定统计（只当基线样本），
    # unknown 是 16 列时代的旧行，无法证明判定方式，仍按 ratio 口径回放。
    judge_counts = Counter(
        (row[16].strip().lower() if len(row) > 16 and row[16].strip() else "unknown")
        for row in rows
    )
    print(
        f"GATE BACKTEST JUDGE | usable {len(rows)} | ratio {judge_counts['ratio']} "
        f"| relative {judge_counts['relative']} | abs {judge_counts['abs']} "
        f"| unknown {judge_counts['unknown']} | skip-abs {judge_counts['abs']}"
    )
    print(
        f"GATE BACKTEST SAMPLE | cap {cap:.3f}（样本筛选与判定同口径）"
        f" | thr<={cap:.3f} 才算可用基线"
    )
    if not args.modes and args.env != "all":
        print(
            f"GATE BACKTEST ENV | {args.env} | 只回放 env={args.env} 的样本"
            f"（单组 / --all-groups / --first-run 与 --modes 同口径）"
        )
    if group_min > 1:
        print(
            f"NOTE         group-min {group_min}：分组先验样本不足时按该 env abs 判"
            f"（local {abs_ms['local']:.1f} / ci {abs_ms['ci']:.1f}），模拟 A 方案"
        )
    if judge_counts["abs"]:
        print("NOTE         abs 行判定用 env abs（如 4.0ms），不参与 ratio 判定统计，只当基线样本")
    if args.modes:
        abs_by_env = {
            "local": float(gt._CFG["local_abs_ms"]),
            "ci": float(gt._CFG["ci_abs_ms"]),
        }
        envs = ("local", "ci") if args.env == "all" else (args.env,)
        # 收样对比必须用「含红样本」的表（见 inclusion_usable），否则分母是假的。
        # cap-scan 要跨 cap 比较，样本必须用**最大 cap** 筛：否则每个 cap 用的是
        # 不同的表，红数差里混进了「样本被丢掉」的量，看起来像 cap 的功劳。
        extra_caps = (cap_scan_caps + [item[0] for item in combo_pairs]
                      + [item[1] for item in host_axis_variants + run_axes_variants
                         if item[1] is not None])
        sample_cap = max([cap] + extra_caps) if extra_caps else cap
        rows_inc = [
            row for row in gt.read_rows(path)
            if gt.host_key_matches(row) and inclusion_usable(row, sample_cap)
        ]
        if cap_scan_caps and sample_cap != cap:
            # 说清楚「表是按谁筛的」：上面那行 SAMPLE 打的是生产 cap，
            # cap-scan 实际用了更大的 cap 筛表，不点明就会被当成口径不一致。
            print(f"NOTE         cap-scan 样本按最大 cap {sample_cap:g} 筛（各档同一张表，差值才可比）")
        elif host_axis_variants and sample_cap != cap:
            # 同 cap-scan：cap 视角要抬高样本上限，否则各视角不是同一张表。
            print(f"NOTE         --host-axes 样本按最大 cap {sample_cap:g} 筛（各视角同一张表，差值才可比）")
        elif run_axes_variants and sample_cap != cap:
            # 同 host-axes：候选 cap 视角要抬高样本上限，否则各视角不是同一张表。
            print(f"NOTE         --run-axes 样本按最大 cap {sample_cap:g} 筛（各视角同一张表，差值才可比）")
        for env in envs:
            if args.policy_scan:
                policy_scan(rows_inc, (env,), gt, factor, cap, host_min, group_min,
                            abs_by_env, history=path, calib_dir=args.calib_dir)
                continue
            if run_axes_variants:
                run_axes(rows_inc, (env,), gt, factor, cap, run_axes_variants,
                         host_min, group_min, abs_by_env, stat=stat,
                         history=path, calib_dir=args.calib_dir,
                         attrib=args.run_axes_attrib)
                continue
            if host_factor_values:
                host_factor_scan(rows_inc, (env,), gt, factor, cap, host_factor_host,
                                 host_factor_values, host_min, group_min, abs_by_env,
                                 stat=stat, history=path, calib_dir=args.calib_dir)
                continue
            if host_refresh_values:
                host_refresh_scan(rows_inc, (env,), gt, factor, cap, host_refresh_host,
                                  host_refresh_values, host_min, group_min, abs_by_env,
                                  stat=stat, history=path, calib_dir=args.calib_dir)
                continue
            if host_axis_variants:
                host_axes(rows_inc, (env,), gt, factor, cap, host_axis_variants,
                          host_min, group_min, abs_by_env, stat=stat)
                continue
            if args.by_host:
                by_host(rows_inc, (env,), gt, factor, cap, host_min, group_min,
                        abs_by_env, stat=stat, history=path, calib_dir=args.calib_dir)
                continue
            if args.refresh_rescue:
                refresh_rescue(rows_inc, (env,), gt, factor, cap, host_min, group_min,
                               abs_by_env, stat=stat, refresh_k=args.refresh_k,
                               history=path, calib_dir=args.calib_dir)
                continue
            if args.with_margin and not (combo_pairs or refresh_ks or cap_scan_caps
                                         or args.inclusion_missed or args.inclusion_compare):
                # 余量画像固定用 green（生产现状）与三 scan 的基准同口径；
                # 想看 p75 画像就配 --baseline-stat p75，想看组合就看 --combo-scan。
                # v0.9.483：先按 ratio 家族筛行（与四 scan 同一份筛选），
                # 之前直接拿整张 env 表回放，unknown 旧行被一起算进余量画像（77 vs 78）。
                scoped = ratio_scoped(rows_inc, env)
                recs = replay_env(scoped, env, "ratio", gt, factor, cap, host_min,
                                  group_min, abs_by_env, stat=stat, inclusion="green",
                                  refresh_k=args.refresh_k)
                print(f"NOTE         单独 --with-margin 与三 scan 的基准同口径"
                      f"（judge=ratio 家族 {len(scoped)} 行）；unknown 旧行不再计入（0.9.483 修）")
                print(margin_line(env, f"green@{cap:g}", recs))
                continue
            if combo_pairs:
                combo_scan(rows_inc, (env,), gt, factor, cap, combo_pairs, host_min,
                           group_min, abs_by_env, stat=stat, history=path,
                           calib_dir=args.calib_dir, with_margin=args.with_margin)
                continue
            if refresh_ks:
                refresh_scan(rows_inc, (env,), gt, factor, cap, refresh_ks, host_min,
                             group_min, abs_by_env, stat=stat, history=path,
                             calib_dir=args.calib_dir, with_margin=args.with_margin)
                continue
            if cap_scan_caps:
                cap_scan(rows_inc, (env,), gt, factor, cap_scan_caps, host_min, group_min,
                         abs_by_env, stat=stat, refresh_k=args.refresh_k,
                         history=path, calib_dir=args.calib_dir,
                         with_margin=args.with_margin)
                continue
            if args.inclusion_missed:
                inclusion_missed(rows_inc, (env,), gt, factor, cap, host_min, group_min,
                                 abs_by_env, stat=stat, refresh_k=args.refresh_k,
                                 history=path, calib_dir=args.calib_dir)
            if args.inclusion_compare:
                inclusion_compare(rows_inc, (env,), gt, factor, cap, host_min, group_min,
                                  abs_by_env, stat=stat, refresh_k=args.refresh_k)
            if args.inclusion_missed or args.inclusion_compare:
                continue
            report_env_modes(rows, env, gt, factor, cap, host_min, group_min, abs_by_env,
                             stat=stat)
        return 0
    if args.all_groups:
        if args.first_run:
            return summarize_first_runs(
                rows, gt, factor, cap, max(1, args.min_group_samples), host_min
            )
        return summarize_groups(
            rows, gt, factor, cap, host_min, max(1, args.min_group_samples),
            group_min, abs_ms,
        )
    cpu, cores = pick_group(rows, gt, args.cpu or None, args.cores or None)
    if not cpu:
        print("GATE BACKTEST: no usable samples")
        return 1
    group = [
        row for row in rows
        if gt.normalize_cpu(row[10].strip()) == cpu and row[11].strip() == str(cores)
    ]
    if not group:
        print(f"GATE BACKTEST: group {cpu}|{cores} has no usable samples")
        return 1

    if args.first_run:
        if group_min > 1:
            print(f"NOTE         --first-run 不含 group-min {group_min} 的影响（只对比 med/p75 选样）")
        return report_first_runs(group, factor, cap, host_min)

    medians = instance_medians(group)
    display_cpu = next((row[10].strip() for row in group if row[10].strip()), cpu)
    print(
        f"GATE BACKTEST | group {display_cpu}|{cores} | usable {len(group)} "
        f"| instances {len(medians)} | factor {factor:.2f} | cap {cap:.3f} "
        f"| host-min {host_min} | group-min {group_min}"
    )
    # 口径边界（v0.9.371 更新）：v0.9.370 起失败行会以 gate=fail 落盘，但 sample_usable
    # 仍把 fail 行整段剔掉——所以回放用的还是「只含可用过关样本」的基线。失败行不参与
    # 计算，能量「误判」不能量「漏判」；漏判由运行时 4.0 cap 兜底。失败行目前只用于排查，
    # 等 history 里攒到真 fail 行，再单开「拿 fail 行做召回」的口径（现在做等于无数据空跑）。
    print("NOTE         history 的 fail 行被 sample_usable 剔除，本回放只能量误判、量不了漏判")
    print(f"{'POLICY':<11}{'scored':>7}{'fail':>6}{'false':>7}{'first':>7}")

    # 新实例首跑：该 host 在它之前没有任何样本 —— host-first 只能借分组中位，
    # 这是实例偏移唯一真正会影响判定的时刻。
    first_run = 0
    seen_hosts = set()
    for row in sorted(group, key=lambda row: row[0]):
        if row[12] not in seen_hosts:
            first_run += 1
            seen_hosts.add(row[12])

    details = {}
    for policy in POLICIES:
        scored, fails = replay(group, policy, factor, cap, host_min, group_min, abs_ms)
        false = [
            item for item in fails
            if item[1] <= medians[item[0]] * factor + 1e-9
        ]
        details[policy] = fails
        print(f"{policy:<11}{scored:>7}{len(fails):>6}{len(false):>7}{first_run:>7}")

    # 稳态灵敏度：用整组算 thr，再看每台机器还能容忍多大比例的真实变慢。
    print("SENSITIVITY | 稳态 thr 相对各实例中位的可检测变慢幅度（越大越钝）")
    steady_values = [float(row[4]) for row in group]
    for how in ("med", "p75", "max"):
        base = stat_of(steady_values, how)
        thr = min(cap, base * factor)
        det = sorted((thr / med - 1.0) * 100.0 for med in medians.values())
        print(
            f"{how:<5}thr {thr:.3f}  det {det[0]:.1f}%..{det[-1]:.1f}%"
            f"  (最慢 {det[0]:.1f}% / 最快 {det[-1]:.1f}%)"
        )

    # 实例表：noise=（该实例自身 max/med-1），det 小于 noise 的口径会把它自己的
    # 正常抖动判成 fail —— 标 star，这就是「结构性误判」。
    print("INSTANCE | noise=自身 max/med-1；det<noise 记 *")
    print(f"{'INSTANCE':<12}{'n':>3}{'med':>8}{'noise':>8}{'det-med':>9}{'det-p75':>9}{'det-max':>9}")
    steady = {how: min(cap, stat_of(steady_values, how) * factor) for how in ("med", "p75", "max")}
    for host, med in sorted(medians.items(), key=lambda item: item[1]):
        values = [float(row[4]) for row in group if row[12] == host]
        noise = (max(values) / med - 1.0) * 100.0
        short = host.split("-")[1] if host.startswith("vefaas-") else host
        cells = []
        for how in ("med", "p75", "max"):
            det = (steady[how] / med - 1.0) * 100.0
            cells.append(f"{det:>8.1f}{'*' if det < noise else ' '}")
        print(f"{short:<12}{len(values):>3}{med:>8.3f}{noise:>7.1f}%{''.join(cells)}")

    ordered_fails = [(policy, *item) for policy in POLICIES for item in details[policy]]
    if ordered_fails:
        print("FAILS")
        for policy, host, p95, thr, level in ordered_fails[:args.fail_limit]:
            offset = (p95 / medians[host] - 1.0) * 100.0
            tag = "误判" if p95 <= medians[host] * factor + 1e-9 else "真实变慢"
            short = host.split("-")[1] if host.startswith("vefaas-") else host
            print(
                f"{policy:<11}{short:<10}"
                f"  p95 {p95:.3f}  thr {thr:.3f}  {level:<6}"
                f"  相对实例中位 {offset:+.1f}%  {tag}"
            )
    else:
        print("FAILS none")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        # 管道给 head/tail 时静默退出，别把 traceback 当结果。
        sys.exit(0)
