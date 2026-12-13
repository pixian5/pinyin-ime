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

## 影响范围

- 只改审计视图，不参与门禁判定，不写 history，不改阈值、D 语义、趋势 schema。
- `GATE RUN AUDIT TEST 14→17/17`：新增 a1 红/a2 绿标 superseded、a1/a2 都红不标 superseded、JSON 计数。
- `ci_static` 新增 3 条静态断言：`finalize_runs`、`superseded by a`、汇总字段。
