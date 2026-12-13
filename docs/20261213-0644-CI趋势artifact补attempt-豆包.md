# CI 趋势 artifact 补 attempt（v0.9.416）

## 背景

0.9.413 给 history artifact 补了 attempt，0.9.412 给 calib 补了 attempt，但趋势 artifact 仍是单份 `perf-trend-ci-<run>.tsv`。同一 run rerun 后，API 里同名 artifact 只能取第一份，attempt2 的趋势行回捡不到；即使两份都能下载，趋势行 `source` 仍写 `ci-run <run>`，看不出是第几次 attempt。

## 改动

- `.github/workflows/ci.yml`：趋势导出/上传改为 `perf-trend-ci-<run>-a<attempt>.tsv`；导出前末行 `source` 必须等于 `ci-run <run> a<attempt>`。
- `scripts/gate-stable.sh`：CI 趋势 `source` 追加 attempt 后缀（`GITHUB_RUN_ATTEMPT` 缺失时保持旧写法，便于本机/旧环境兼容）。趋势表仍是 19 列，attempt 放进 `source` 文本，不新增 schema，避免动 `perf_trend.py` 的列索引和全部下游。
- `scripts/history-sync.sh`：把 artifact 名解析抽成 `list_attempt_artifacts <base>`；`list_history_artifacts` 与新增 `list_trend_artifacts` 共用。趋势段从 `find_artifact` 单份改为 `mapfile` 逐份下载、逐份 `perf_trend.py --merge`；多份额外输出 `attempts N | added X / dup Y | artifact-rows Z`。
- `scripts/test_history_sync_attempts.sh`：7→12 断言。同一份假 artifacts 里放 history a1/a2 与趋势 a1/a2；趋势两份分别合并，source 分别带 `a1`/`a2`，趋势表落 2 行；原有 history 幂等断言保留。

## 设计取舍

- 不往趋势表加第 20 列 `run_attempt`：`perf_trend.py` 的 `build_row`/`validate_row`/`upgrade_row`/`merge_trend`/`record`/`status`/`drift` 全部按 19 列索引，加列要同步改 7 处逻辑、全部旧表迁移和 `gate-status.sh` 消费方；attempt 放 `source` 已能区分同 run 两次成功 run，且历史行无需迁移。
- 旧单份 `perf-trend-ci-<run>.tsv` 继续兼容；本机没有 attempt 概念，仍写 `run <stem>`。

## 验证

- `HISTORY_SYNC_ATTEMPTS_TEST OK (12/12)`。
- 旧 run `49025441361` dry-run：history 两份 `dup 4+4`，趋势旧单份 `added 1 / dup 0`，说明旧命名路径未被破坏。
- `VERSION_MIRRORS_TEST 4/4`、`CHANGELOG_SEQUENCE_TEST 4/4`。
- 真实 head run `49036360939`（`343a206`）build-eval success，artifact 列表出现 `perf-trend-ci-49036360939-a1.tsv`；末行 `source=ci-run 49036360939 a1`，`judge=ratio`、`data=host`。说明导出名、source 后缀与 artifact 上传均生效。
- 复查发现：对成功 run `49037149898` 做全量 `POST /rerun` 后，attempt2 成功但 a1 三份 artifact 全部消失；`rerun-failed-jobs` 的旧 run `49025441361` 则保留 a1/a2。详见 `docs/20261213-0852-全量rerun删除旧attempt产物-豆包.md`。

## 未改

- 阈值、判定、D 折算语义均未动；D 四象限仍待用户拍板。
- 趋势表 schema 未变，0.9.391 起的 19 列口径继续有效。
