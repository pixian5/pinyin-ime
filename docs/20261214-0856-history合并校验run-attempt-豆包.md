# history 合并校验 run/attempt（0.9.439，豆包）

## 问题

`history-sync.sh` 下载 `perf-history-<run>-a<attempt>.tsv` 后直接交给 `merge-history.sh`。原合并器只校验新行的列宽、数值与 gate 取值，不校验新行的 `run_id` / `run_attempt` 是否属于本次下载的 run。错 run 或错 attempt 的 artifact 内容（例如把别的 run 的样本塞进当前文件）会被静默追加进 `bench/perf-history.tsv`，随后 sidecar 覆盖校验按 `(run_id, attempt)` 找不到对应 history，取证链断在数据层。

## 改动

- `merge-history.sh` 新增两个可选参数：
  - `--expect-run <id>`：只对**真正新增**的行校验 `run_id` 必须等于该值；
  - `--expect-attempt <n>`：新增 20 列行时校验 `run_attempt`；旧 19 列补 `-` 的行跳过 attempt 期望。
- 只校验新增行，`artifact` 带整份 history 时旧行已在本地，不会误伤。
- `history-sync.sh` 合并时传 `--expect-run "$RUN_ID"`，有 attempt 时再传 `--expect-attempt "$ART_ATTEMPT"`。
- `ci_static` 增加两条断言，锁定两个参数都在自动回捡链路中。

## 验证

- `MERGE_HISTORY_TEST 13/13`：新增错 run 拒绝、正确 run 接受、错 attempt 拒绝、旧 19 列无 attempt 通过四例。
- `HISTORY_SYNC_ATTEMPTS_TEST 20/20`、`HISTORY_SYNC_TREND_GUARD_TEST 10/10`。
- 实跑 `history-sync.sh --run 49176699768`：`rows +0 / dup 4`、sidecar `skip exists`、趋势 `added 0 / dup 1`，新参数不影响正常回捡。
- `CI_STATIC OK`、`PREFLIGHT OK (152s)`。
- 不改阈值、门禁判定、D 语义与 cap。

## 自身 run 49188914301（全绿）

- 整 run `completed success`（6 success / 2 skipped）；自动回捡带 `--expect-run`/`--expect-attempt` 正常，`rows +4 / dup 0`。
- 回捡：history 452 / 趋势 58 / calib 39 / sidecar 17；sidecar `rows 4 | ok 4 | fail 0`；审计 `92/13/88/9/2`。
- D：CPU Xeon 6975P-C，`p95-med 2.756 / range 2.740-2.835 / thr 3.160 / probe 17.040 / coef 0.1617 / adjusted 2.756 / pass +12.8% / flip -`。
