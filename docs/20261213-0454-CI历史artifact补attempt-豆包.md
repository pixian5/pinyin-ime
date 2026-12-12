# CI 历史 artifact 补 attempt（0.9.413）

## 问题

0.9.412 修了 calib 的 attempt：

- calib artifact 名 `perf-calib-<run>-a<attempt>.tsv`；
- `pull-ci-calib.sh` 逐份下载；
- join 按 `(run_id, attempt)` 配对。

但 history 的取证链路还停留在旧口径：

- CI 导出 `perf-history-<run>.tsv`，上传同名 artifact；
- 同一 run 重跑后，attempt 1 和 attempt 2 产生**同名 artifact**；
- GitHub artifacts API 的 artifact 对象没有 `run_attempt` 字段；
- `history-sync.sh` 的 `find_artifact` 只返回第一份，`pull-ci-history.sh` 因此最多回捡一个 attempt；
- 即使 history TSV 行内已有 `run_attempt`，第二份也拿不到，「a2 可合并」只停在 merge-history 单测里。

这是比「D 怎么接入」更前置的问题：取不到 a2，所有 attempt 语义都不可验证。

## 改动

### 1. CI 导出名带 attempt

`.github/workflows/ci.yml`：

- 导出文件从 `perf-history-${GITHUB_RUN_ID}.tsv` 改为
  `perf-history-${GITHUB_RUN_ID}-a${GITHUB_RUN_ATTEMPT}.tsv`；
- artifact `name` / `path` 同步；
- 行内 `run_attempt` 仍由 `gate-stable.sh` / `gate-decode.js` 写入，两者现在一致。

### 2. history-sync 逐份合并

`scripts/history-sync.sh`：

- 新增 `list_history_artifacts`：
  - 兼容旧 `perf-history-<run>.tsv` / 无 `.tsv`；
  - 识别新 `perf-history-<run>-a<N>.tsv`（N 必须是数字）；
  - 按名字排序，a1 在前 a2 在后；
- history 段从「`find_artifact` 取一份」改为 `mapfile` 遍历所有匹配 artifact；
- 每份用独立临时目录下载、合并；累计 `rows +` / `dup` / `artifact-rows`；
- 多于一份时额外输出：
  `HISTORY SYNC | run <id> | attempts 2 | rows +8 / dup 0 | artifact-rows 8 | total <n>`；
- `--dry-run` 只在开始时复制一次原表，多份 artifact 依次合并到同一临时副本。

`pull-ci-history.sh` 不用改参数：它仍只传 run id，history-sync 自己会捞该 run 的全部 attempt。

### 3. 旧 artifact 兼容

旧 run 只有 `perf-history-<run>.tsv`，`list_history_artifacts` 按 exact match 命中，行为和 0.9.412 一致。

真实 0.9.412 run `49023889982` 的旧 artifact dry-run：

```
HISTORY SYNC DRY-RUN | run 49023889982 | artifact perf-history-49023889982.tsv | rows +0 / dup 4 | total 339
```

说明旧名单份仍能正常配对，不会因为新前缀规则被漏掉。

## 测试

新增 `scripts/test_history_sync_attempts.sh`，用假 `curl`/`unzip` 喂两份 artifact：

- `perf-history-777-a1.tsv`：4 行，`run_attempt=1`；
- `perf-history-777-a2.tsv`：4 行，`run_attempt=2`；
- 两份都出现在输出；
- 合并后 `attempts 2 | rows +8`，history 确实 8 行，attempt 1/2 都在；
- 再执行一次 `attempts 2 | rows +0`，行数仍 8（幂等）。

结果 `HISTORY_SYNC_ATTEMPTS_TEST OK (7/7)`。接入 `ci_static`：
`history-sync 列出多 attempt`、`CI history artifact 带 attempt`、`history-sync 多 attempt 自测`。

## 未做

- trend artifact 仍是 `perf-trend-ci-<run>.tsv`，重跑时两份同名，`find_artifact` 只取第一份。趋势是门禁余量的摘要行，不影响 D 配对；下一轮若需要趋势也分 attempt，再单独改。
- 真实 a2 artifact 尚未产生。本提交的 CI run 完成后，需要手动触发一次整 run rerun，确认 `perf-history-<run>-a2.tsv` 与 calib `...-a2.tsv` 同时存在，再由 `pull-ci-history.sh` / `pull-ci-calib.sh` 合并验证。
- 不改 `thresholds.json`、cap、D 语义。
