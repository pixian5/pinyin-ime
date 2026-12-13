# 0.9.434：sidecar 必须覆盖全部 history 行

## 背景

0.9.429 起的 sidecar 契约校验只看**文件内部**：文件名、20 列、行宽、gate、run/attempt、version、p95、timestamp。它能发现“文件本身写坏”，但不能发现“文件少了一行”。

真实红 run `49124639230` 已经证明：history artifact 在失败回滚后只剩 2 条 fail，sidecar 保留完整 4 次。`shadow = sidecar 行数 - history 行数` 用来统计被隐藏的绿行。但如果 sidecar 因为生成 bug、merge 事故或人工截断，正好漏掉一条 history 里的 fail 行：

- sidecar 内部仍然 schema 合法；
- `shadow` 仍然算得 0 或正数；
- `GATE STATUS REPEAT` 仍会 `state ok`；
- 结果是最关键的 fail 证据静默缺块，审计看不出来。

目录审计 0.9.431 也只校验每份文件自身，无法发现这种跨文件缺行。

## 改动

`scripts/check_repeat_sidecar.py`：

- 新增 `--history <perf-history.tsv>`（单文件、目录模式均可）。
- 读取 history 的 `run_id` / `run_attempt` / `timestamp`，按 `(run_id, run_attempt)` 汇总每条时间戳的计数。
- 对每份 sidecar，要求同 run/attempt 的**每条 history 时间戳**都在 sidecar 中出现，且出现次数不少于 history 次数。
- 缺失时打印：

  ```text
  REPEAT SIDECAR FAIL: <file>: history 时间戳 '<ts>' 在 sidecar 中出现 N 次，少于 history 的 M 次
  ```

  退出 1。
- 不要求 sidecar 与 history 行数相等：sidecar 是完整重复分布，history 在失败回滚后可能只是子集；只要求覆盖 history，额外绿行由 `shadow` 解释。
- `--history` 缺列、行宽不一致时按契约错误拒绝。

`scripts/gate-status.sh`：

- 内嵌 Python 读取 history 时同时收集 `(run_id, run_attempt) -> Counter(timestamp)`。
- 调用 `validate_file(..., history_by_key=hist_ts)`；sidecar 内部合法但漏 history 行时计入 `bad`、`state bad`。
- `GATE STATUS REPEAT` 与 `ci_static --history` 使用同一覆盖规则。

`scripts/ci_static.sh`：

- 仓库目录审计改为 `python3 scripts/check_repeat_sidecar.py --dir bench/repeat --history bench/perf-history.tsv`。
- 新增“漏 history 行判 bad”的测试断言。

## 测试

`scripts/test_check_repeat_sidecar.py` 新增 3 例（`23/23`）：

1. history 只有 2 条 fail，sidecar 4 条完整 → 通过；
2. history 有一条时间戳不在 sidecar → 失败；
3. history 同一时间戳出现 2 次、sidecar 只有 1 次 → 失败（计数校验）。

`scripts/test_gate_status.sh` 新增 1 例（`51/51`）：

- 合成 sidecar 原本 4 行、history 2 行、`shadow 2`；
- 把 sidecar 中对应同一个 history 基样本的 2 行时间戳改成一个不存在的时间戳；
- 旧逻辑只看 4 列，仍会 `state ok`；
- 新逻辑必须 `bad 1 | state bad`。

## 验证

- 真实 12 份 sidecar 全部覆盖 history：`REPEAT SIDECAR DIR OK | files 12 | rows 48 | ok 46 | fail 2 | versions 0.9.424–0.9.434`。
- `GATE STATUS REPEAT | files 12 | bad 0 | rows 48 | ok 46 | fail 2 | shadow 2 | state ok`。
- `CI_STATIC OK`、`PREFLIGHT OK (80s)`；`CHECK_REPEAT_SIDECAR_TEST 23/23`、`GATE_STATUS_TEST 51/51`。
- 0.9.434 自身 run `49150685741` 整 run `completed success`（6 success / 2 skipped）；`build-eval`/`Validate repeat snapshot` success；回捡 history 433 / 趋势 54 / calib 34 / sidecar 12，审计 87/12/83/8/2，`last 49150685741 a1 ok ver 0.9.434`。D 该 run `p95-med 2.714 / thr 3.155 / adjusted 2.714 / pass +14.0% / flip -`。

## 边界

- 只校验 history 的覆盖关系，不要求 sidecar 行数等于 history，不改变 `shadow` 定义。
- 不改 sidecar schema、阈值、判定、D、cap。
- 如果 history 文件本身缺列/行宽坏，审计直接失败；这属于数据文件损坏，不再往下猜。
