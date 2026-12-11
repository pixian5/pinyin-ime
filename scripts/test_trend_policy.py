#!/usr/bin/env python3
"""scripts/trend_policy.py 的自测。"""

from trend_policy import ci_trend_eligible


def decide(**overrides):
    base = dict(
        env="ci",
        gate_mode="relative",
        runs=3,
        history_ok=True,
        thr=3.4,
        trend_enabled=True,
        group_enabled=True,
    )
    base.update(overrides)
    return ci_trend_eligible(**base)


CASES = [
    ("CI 3.4 默认记录", decide(), True, ""),
    ("CI 3.4 关闭分组", decide(group_enabled=False), False, "GROUP=0"),
    ("CI 4.0 关闭分组仍记录", decide(group_enabled=False, thr=4.0), True, ""),
    ("CI 2 次不足", decide(runs=2), False, "runs=2"),
    ("本机不走 CI 表", decide(env="local"), False, "env=local"),
    ("总开关关闭", decide(trend_enabled=False), False, "TREND_RECORD=0"),
    ("CI abs 3.4 默认记录", decide(gate_mode="abs"), True, ""),
    # 0.9.380：ratio 是 CI 现用默认模式，必须记录，否则 CI 趋势表永久停更。
    ("CI ratio 4.0 默认记录", decide(gate_mode="ratio", thr=4.0), True, ""),
    ("CI ratio 分组关闭 + 非 4.0 跳过", decide(gate_mode="ratio", group_enabled=False, thr=3.4), False, "GROUP=0"),
    ("未知 mode 拒绝", decide(gate_mode="strict"), False, "gate_mode="),
]

passed = 0
for name, (got, reason), want, reason_part in CASES:
    if got != want:
        raise SystemExit(f"TREND_POLICY_TEST FAIL: {name}: got={got} want={want} reason={reason}")
    if reason_part and reason_part not in reason:
        raise SystemExit(f"TREND_POLICY_TEST FAIL: {name}: reason={reason!r} 缺少 {reason_part!r}")
    passed += 1

print(f"TREND_POLICY_TEST OK ({passed}/{len(CASES)})")
