#!/usr/bin/env bash
# 同机重建 A/B：一条命令构建两个 ref，各跑 N 个独立 fcitx5 进程。
#
# 用法：
#   CHROOT=/home/user/chroots/noble247 bench/compare-version.sh <refA> <refB> [次数]
#   CHROOT=... bench/compare-version.sh 0.9.256 HEAD --json
#   CHROOT=... bench/compare-version.sh 0.9.256 HEAD 30 \
#     --baseline bench/baseline/0.9.256.json
#   CHROOT=... bench/compare-version.sh 0.9.257 HEAD --runs 30 --baseline 0.9.256
#   CHROOT=... bench/compare-version.sh 0.9.260 HEAD --baseline intel-8457c
#
# --baseline 模式：A/B 两侧的三组指标（ctx.type、first log→pinyin、
# loaded lm→pinyin）分别与基线比；阈值从 bench/baseline/thresholds.json
# 读取（单位百分比，P50/P95 分项），任一超过即输出 REGRESSION 并退出 1。
# --baseline 可传路径或档位名：档位名在 bench/baseline/ 下查找，
# 如 0.9.256、amd-epyc、intel-8457c；找不到则列出档位并退出 4。
# 不传 --baseline 时按当前宿主选最高版本正式档；同宿主无正式档则回退
# bench/baseline/0.9.260-amd-epyc.json 并打印回退原因。
# --print-baseline：只解析并打印最终选中的档（文件、version、hostslug、runs、
# 三组 P95/gate、选中原因），不构建不采样；host 不匹配时列同目录所有档并给
# 建议命令，跨宿主仍退出 2。
# 读基线时先校验 host（/proc/cpuinfo model name + 核数）；不一致输出
# 「宿主已变更，基线不可比」并退出 2，与 REGRESSION 的 1 区分。
# 显式 --allow-host-mismatch 可继续跑，但结果标 NOT_COMPARABLE_HOST，
# 指标仅参考；此时完成跑分且指标未回归仍返回 0。
# 阈值文件缺失时用内置 10%，输出会标明「默认口径」。
# 候选样本 <20 直接退出 3；基线 runs <20 时 P95 输出 N/A 并跳过，P50 照常比。
# 启动两段的基线可带 p95_gate，用历史 30 进程 P95 作抗噪门。
# --update-baseline：跑完把 B 侧 P50/P95、host、runs、时间写入
# bench/baseline/<VERSION>-<hostslug>.json；同 host 覆盖留 .bak，
# 同名异 host 拒绝覆盖并退出 5。
# --recalibrate-host + --reason "<至少8字符>" + --update-baseline：显式跳过
# P95 gate 的 1.05 上限，并写 recalc_at/recalc_reason/prev_p95_gate/
# new_p95/new_p95_gate/host_drift_pct 审计字段；缺少 flag/reason 退 1。
#
# 输出：首键处理（ctx.type + refreshUI，历史 4.479/5.021 同口径）、
# first log→pinyin、loaded lm→pinyin 的 P50/P95 差值表。
# --json 写入 bench/results/compare-<A>-<B>.json（字段为 stats/samples 风格）。
#
# 说明：宿主机通常没有 fcitx5 开发依赖，默认应在测试 chroot 里构建/运行。
# 不设 CHROOT 时退回宿主机本地构建（需要 cmake/ninja/fcitx5/GTK3）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

exec python3 bench/compare_version.py "$@"
