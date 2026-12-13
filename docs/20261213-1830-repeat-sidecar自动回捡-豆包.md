# repeat sidecar 自动回捡（0.9.425）

## 背景

0.9.424 已让 `gate-repeat.sh` 把每次重复的完整 history 行写进 `perf-repeat-<run>-a<attempt>.tsv`，CI 也上传 artifact；但取数仍靠手工 `pull-ci-repeat.sh`。日常 `npm run history:sync` / `pull-ci-history.sh` 不会碰 repeat，30 天后 artifact 过期，完整分布又回到只能看 job 日志的状态。

更具体的坑：`history-sync.sh` 在 history 之后有一个趋势守卫，检测到本次 run 没有任何 `gate=ok` 历史样本就 `exit 0`。如果 repeat 段放在守卫之后，**全红 run 恰好拿不到 sidecar**——那正是最需要它的时候。

## 改动

### 1. `history-sync.sh` 自动回捡 repeat

- 新增 `--repeat-dir`，默认 `bench/repeat`。
- 复用现有 `artifacts_json` 与 `download_artifact`，按 `perf-repeat-<run>-a<attempt>.tsv` 逐份下载，不额外请求 API。
- repeat 段放在 `# ---- CI trend ----` 之前，也就是趋势守卫提前退之前；全红 run 先落 sidecar，再决定趋势跳过。
- 幂等：目标已存在打 `skip exists`，不覆盖。
- `--dry-run` 只打印 `REPEAT SYNC DRY-RUN ... | dry | 将下载`，不创建目录、不落文件。

### 2. schema 与分布

每份 sidecar 校验：

- 至少 1 条数据行；
- 表头必须含 `p95_ms`、`run_id`、`run_attempt`、`gate`；
- 所有数据行与表头同宽（20 列）。

通过后输出：

```
REPEAT SYNC | run <id> | artifact perf-repeat-<run>-a<n>.tsv |
  rows N | ok K | fail F | history H | shadow S | saved
```

- `rows`：sidecar 全量行数；
- `ok` / `fail`：按第 16 列 `gate` 计数；
- `history`：同 attempt 的 history artifact 行数（来自本轮已下载的 history）；
- `shadow`：`max(0, rows - history)`，即 sidecar 里存在、但被 history 回滚撤掉的绿行数量。全红 run 的 `shadow` 直接指出「artifact 看不到的绿行」。
- 多 attempt 汇总：`attempts N | rows X | ok Y | fail Z | saved K | skip S | failed F`。

### 3. 保留手工入口

`pull-ci-repeat.sh` 继续保留，用于补历史 run 或单独拉取；日常回捡不需要再单独跑。

## 验证

- `bash scripts/test_history_sync_attempts.sh`：`HISTORY_SYNC_ATTEMPTS_TEST OK (16/16)`。
  - 两份 repeat a1/a2 都被自动下载；
  - 每份 `rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved`；
  - 重跑打 `skip exists`，不覆盖。
- `bash scripts/test_history_sync_trend_guard.sh`：`HISTORY_SYNC_TREND_GUARD_TEST OK (10/10)`。
  - 新增全红场景：history artifact 只有 2 条 fail，repeat sidecar 4 行（2 ok 2 fail），`gate=ok` 为 0；
  - 输出 `REPEAT SYNC ... rows 4 | ok 2 | fail 2 | history 2 | shadow 2 | saved`；
  - 趋势仍 `skip | 无 gate=ok 历史样本`，sidecar 已落盘。
- 真实 run `49095460571` 非 dry-run：
  - `REPEAT SYNC | ... | rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved`
  - 临时 `--repeat-dir /tmp/repeat-live-check` 只写 1 份 4 行 sidecar，history/趋势仍是 `rows +0`。
- 真实 run `49095460571` dry-run：
  - `REPEAT SYNC DRY-RUN ... | dry | 将下载`
  - `/tmp/repeat-dry-check` 未创建，证明 dry-run 不写盘。
- 0.9.425 自身 run `49099248734`（提交 `35650fa`）：build-eval 日志 `GATE REPEAT SIDECAR | rows 4 | ok 4 | fail 0`；日常回捡自动落盘 `REPEAT SYNC | rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved`，history 395 / 趋势 45 / calib 24；整 run success（6 success / 2 skipped）。
- 未改阈值、判定、D、趋势 schema；本次不改产品源码。

## 边界

- `history` 是该 attempt 的 history artifact 行数，不是整张 `bench/perf-history.tsv` 里该 attempt 的总行数；`shadow` 只解释本次 artifact 与 sidecar 的差，不等价于全局缺行数。
- repeat sidecar 仍不并入 history、不进基线、不进趋势；它只是同 job 的逐次取证。
- 下载失败或 schema 不对只打 `bad artifact` / `bad schema`，不会中断 history 合并；但该份 sidecar 不会落盘。
- 全红 run 的 `HISTORY_OK_ROWS=0` 仍会让趋势段 `exit 0`，这是既有策略；repeat 已在 exit 之前完成。
