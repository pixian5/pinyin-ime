#!/usr/bin/env bash
# 同机重建 A/B：一条命令构建两个 ref，各跑 N 个独立 fcitx5 进程。
#
# 用法：
#   CHROOT=/home/user/chroots/noble247 bench/compare-version.sh <refA> <refB> [次数]
#   CHROOT=... bench/compare-version.sh 0.9.256 HEAD --json
#   CHROOT=... bench/compare-version.sh 0.9.256 HEAD 30 \
#     --baseline bench/baseline/0.9.256.json
#   CHROOT=... bench/compare-version.sh 0.9.257 HEAD --runs 30 --baseline ...
#
# --baseline 模式：A/B 两侧的三组指标（ctx.type、first log→pinyin、
# loaded lm→pinyin）分别与基线比；阈值从 bench/baseline/thresholds.json
# 读取（单位百分比，P50/P95 分项），任一超过即输出 REGRESSION 并退出 1。
# 读基线时先校验 host（/proc/cpuinfo model name + 核数）；不一致输出
# 「宿主已变更，基线不可比」并退出 2，与 REGRESSION 的 1 区分。
# 阈值文件缺失时用内置 10%，输出会标明「默认口径」。
# 候选样本 <20 直接退出 3；基线 runs <20 时 P95 输出 N/A 并跳过，P50 照常比。
# 启动两段的基线可带 p95_gate，用历史 30 进程 P95 作抗噪门。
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
