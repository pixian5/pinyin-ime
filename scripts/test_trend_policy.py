#!/usr/bin/env python3
"""scripts/trend_policy.py 的自测。"""

from trend_policy import ci_trend_eligible, local_trend_eligible


def decide_ci(**overrides):
    base = dict(
        env="ci",
        gate_mode="relative",
        runs=3,
        gate_ok=True,
        history_ok=True,
        thr=3.4,
        trend_enabled=True,
        group_enabled=True,
    )
    base.update(overrides)
    return ci_trend_eligible(**base)


def decide_local(**overrides):
    base = dict(
        path_label="full",
        env="local",
        gate_mode="ratio",
        runs=10,
        gate_ok=True,
        history_ok=True,
        trend_enabled=True,
        thr=3.574,
        min_runs=10,
    )
    base.update(overrides)
    # 与 gate-stable.sh 一致：不显式传 trend_thr 时用模块常量（4.0）。
    return local_trend_eligible(**base)


CI_CASES = [
    ("CI 3.4 默认记录", decide_ci(), True, ""),
    ("CI 3.4 关闭分组", decide_ci(group_enabled=False), False, "GROUP=0"),
    ("CI 4.0 关闭分组仍记录", decide_ci(group_enabled=False, thr=4.0), True, ""),
    ("CI 2 次不足", decide_ci(runs=2), False, "runs=2"),
    ("本机不走 CI 表", decide_ci(env="local"), False, "env=local"),
    ("总开关关闭", decide_ci(trend_enabled=False), False, "TREND_RECORD=0"),
    ("CI abs 3.4 默认记录", decide_ci(gate_mode="abs"), True, ""),
    # 0.9.380：ratio 是 CI 现用默认模式，必须记录，否则 CI 趋势表永久停更。
    ("CI ratio 4.0 默认记录", decide_ci(gate_mode="ratio", thr=4.0), True, ""),
    ("CI ratio 分组关闭 + 非 4.0 跳过", decide_ci(gate_mode="ratio", group_enabled=False, thr=3.4), False, "GROUP=0"),
    ("未知 mode 拒绝", decide_ci(gate_mode="strict"), False, "gate_mode="),
    # 0.9.394：门禁失败与 history 写失败必须分开报，CI 红时不再甩锅给文件权限。
    ("CI 门禁失败原因", decide_ci(gate_ok=False), False, "gate failed"),
    ("CI history 不可写原因", decide_ci(history_ok=False), False, "history not writable"),
]

LOCAL_CASES = [
    # 0.9.383：本机也走 ratio，thr 是 baseline×1.15，不再是 4.0；旧条件两条同时不成立，
    # 本机趋势表静默停写 77h。这几条锁住「ratio + 非 4.0 thr 必须记录」。
    ("本机 ratio 3.574 记录", decide_local(), True, ""),
    ("本机 relative 4.0 仍记录", decide_local(gate_mode="relative", thr=4.0), True, ""),
    ("本机 abs 3.3 记录", decide_local(gate_mode="abs", thr=3.3), True, ""),
    ("本机 9 次不足", decide_local(runs=9), False, "runs=9 < 10"),
    ("本机 fast 路径不写", decide_local(path_label="fast"), False, "path=fast"),
    ("本机 env=ci 不写本机表", decide_local(env="ci"), False, "env=ci"),
    ("本机总开关关闭", decide_local(trend_enabled=False), False, "TREND_RECORD=0"),
    ("本机 gate fail 不写", decide_local(gate_ok=False), False, "gate failed"),
    ("本机 history 不可写原因", decide_local(history_ok=False), False, "history not writable"),
    ("本机 thr 超 cap 不写", decide_local(thr=4.2), False, "> cap"),
    ("本机未知 mode 拒绝", decide_local(gate_mode="strict"), False, "gate_mode="),
    # trend_thr 可覆盖：cap 降到 3.5 时 3.574 的行就不该进表。
    ("cap 收紧后 3.574 拒绝", decide_local(trend_thr=3.5), False, "> cap 3.5"),
]


def run(prefix: str, cases) -> int:
    passed = 0
    for name, (got, reason), want, reason_part in cases:
        if got != want:
            raise SystemExit(
                f"TREND_POLICY_TEST FAIL: {prefix}{name}: got={got} want={want} reason={reason}"
            )
        if reason_part and reason_part not in reason:
            raise SystemExit(
                f"TREND_POLICY_TEST FAIL: {prefix}{name}: reason={reason!r} 缺少 {reason_part!r}"
            )
        passed += 1
    return passed


passed = run("", CI_CASES) + run("local ", LOCAL_CASES)
total = len(CI_CASES) + len(LOCAL_CASES)
print(f"TREND_POLICY_TEST OK ({passed}/{total})")
