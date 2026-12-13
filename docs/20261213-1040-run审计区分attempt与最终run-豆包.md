# run 审计区分 attempt 与最终 run（0.9.418）

## 问题

`gate-run-audit.py` 从 0.9.411 起按 `(run_id, run_attempt)` 分开聚 attempt，这是对的：重跑前的失败证据必须保留。但顶层汇总仍把每个 attempt 都算作一个 red，真实 history 显示 `runs 65 | red 6`。

其中 `49025441361` 是 a1 gate 红、a2 整 run success。旧口径会让读者以为「这条提交最终仍是红 run」，和 GitHub Actions 的整 run 结论相反。attempt 级证据没错，错在把 attempt-red 当成 run-red。

## 修复

`gate-run-audit.py` 新增 `finalize_runs()`：

- 有 `run_id` 的 CI attempt 按 run_id 归并，最终 attempt 取 attempt 数字最大的一条（`-` 按 0）。
- 每个 attempt 保留原 verdict，另标 `attempts_in_run`、`final_attempt`、`final_verdict`、`run_final`。
- 汇总拆成 `attempt-red` 与 `run-red`；只有最终 attempt 仍红的 run 计入 `run-red`。
- 最终 attempt 绿、之前有红 attempt 时计入 `superseded`，并给被覆盖的红 attempt 标 `superseded_by`。
- 默认仍列出红 attempt（证据不消失），行尾输出 `superseded by aN (run final ok)`；最终仍红的 run 不标 superseded。
- 旧行没有 `run_id` 时，每个时间聚合组仍各自视为一个 run。

JSON 同步新增 `attempts`、`runs`、`attempt_red`、`red`（最终红 run）、`superseded`；`groups` 仍是 attempt 视图。

## 真实数据

首次回放（0.9.418 提交自身 run 之前）：

```
RUN AUDIT | env ci | data host | gap 600s | attempts 65 | samples 231 |
attempt-red 6 | runs 64 | run-red 5 | superseded 1 | mixed 0 |
hidden-median 0 | max-spread 24.1% | shown 6/65
```

被标记的一条：

```
run 49025441361 a1 | ... | verdict red | superseded by a2 (run final ok)
```

其余 5 条 attempt-red（3 条旧无 run_id 红 run、`48963535483`、`48998064566`）最终仍红，不标 superseded。

## 真实 rerun 验收

0.9.418 自身提交 `383bce9` 的 run `49057975276`：

- attempt 1 在 `runnervmdxvd2` / **AMD EPYC 9V45** 上 gate 红：p95 中位 2.761、range 2.674–2.857、thr 2.385、ratio 1.331，10/10 超阈值。
- 整 run 结束后用 `rerun-failed-jobs` 触发 attempt 2；a2 换到同 hostname 的 **AMD EPYC 7763**，gate 绿：p95 中位 3.625、range 3.619–3.647、thr 4.000、ratio 0.906。
- a1 的 history artifact 保留，a1 fail 4 行 + a2 ok 4 行同时回捡；趋势只有 a2（a1 gate 失败按设计跳过）。
- 回捡后 history 359 行、趋势 39 行、calib 15 份；audit 从 `attempts 65 / superseded 1` 变为：

```
attempts 67 | samples 239 | attempt-red 7 | runs 65 | run-red 5 | superseded 2
```

`49057975276 a1` 行尾标 `superseded by a2 (run final ok)`，最终 run 不再计入红。这也实测了「同 runname 换 CPU」：attempt 级证据保留 a1 的 9V45 慢机红，run 级结论按 a2 绿。

## 影响范围

- 只改审计视图，不参与门禁判定，不写 history，不改阈值、D 语义、趋势 schema。
- `GATE RUN AUDIT TEST 14→17/17`：新增 a1 红/a2 绿标 superseded、a1/a2 都红不标 superseded、JSON 计数。
- `ci_static` 新增 3 条静态断言：`finalize_runs`、`superseded by a`、汇总字段。
