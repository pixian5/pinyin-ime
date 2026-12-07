# STABILIZE GATE：去掉 3 样本 early-fail，改 10 次中位

日期：2026-12-07 15:44
模型：豆包
版本：`0.9.335`；前置 `0.9.334` / `e611c68`

## 问题

`0.9.334` 的 CI run `47770294417` 首轮 `build-eval` 被 decode gate 的 `early-fail` 挡住：

- attempt 1：3 次 p95 `3.852-4.058ms`，中位 `3.942ms`；阈值 `3.6ms`，2/3 超阈值，直接 `early-fail`。
- attempt 2：同一提交复跑 `fast-pass`，p95 `2.412ms`，全绿。
- 同宿主 A/B：0.9.333/0.9.334 的 p50 约 `2.30/2.35ms`、p95 约 `3.65/3.70ms`，差异只有 1–2%，不足以解释首轮 9% 的失败幅度；主因是共享 runner 的频率/负载噪声。

3 个样本里只要有 2 个超阈值就整轮判红，对单次负载尖峰过于敏感；这是本轮要解决的“门禁不稳”，不是产品回归。

## 改动

只改 `scripts/gate-stable.sh` 的采样决策：

1. 先采 3 次。
2. **只有 3 次全部 `<80%` 阈值**才走 `fast-pass`。
3. 其余情况不再 `early-fail`，一律补到 `GATE_SAMPLES`（默认 10）次，取 p95 中位数判定。
4. 阈值算法、相对系数、绝对上限 `4.0ms`、`gate-decode.js` 和产品代码均未改。

`bench/README.md` 同步说明新的三路径：`fast-pass` / `full`；不再有 3 样本 `early-fail`。

## 验证

- `bash -n scripts/gate-stable.sh` 通过。
- `abs=3.0ms`、`GATE_SAMPLES=3`：3 样本走 `full`，中位 `3.998ms`，按阈值判红；确认不再走 `early-fail`。
- `abs=4.0ms`、`GATE_SAMPLES=3`：3 样本走 `full`，中位 `3.920ms`，通过。
- `abs=4.3ms / cap=5.0ms`、`GATE_SAMPLES=10`：走 `full`，p95 范围 `3.854-4.372ms`，中位 `3.949ms`，通过；10 次中位路径实际跑通。
- `abs=4.0ms`、`GATE_SAMPLES=10`：中位 `4.005ms`，仍判红；说明本机贴着 4.0ms 上限时没有被放宽。
- `abs=6.0ms / cap=7.0ms`、`GATE_SAMPLES=3`：3 次全 `<80%`，走 `fast-pass`，p95 中位 `3.910ms`；快速路径保留。
- GitHub CI run `47774524206`：`build-eval` 走 `fast-pass`，p95 `2.724ms` / 阈值 `4.0ms`；`package`、`install-matrix`、`usability-bench`、`addon-acceptance` 全绿。

## 代价与边界

- 当 p95 不满足 fast-pass 的 80% 余量时，CI 从 3 次采样增加到 10 次；单次 gate 约数秒，整轮增加几十秒，用来换掉 3 样本的误红。
- 若真实回归导致 10 次中位仍超阈值，门禁仍会红；这不是放宽，也没有把 4.0ms 上限抬高。
- 首轮慢宿主 + 10 次中位仍超阈值的，属于真实“该宿主慢”，应查宿主/A-B，而不是改门禁。
