# bench/repeat

CI `gate-repeat` 的逐次重复 sidecar（`perf-repeat-<run>-a<attempt>.tsv`）落盘目录。

- 表头与 `bench/perf-history.tsv` 一致（20 列），每行一次重复；失败 job 即使回滚
  history 里的绿色行，sidecar 仍保留完整的 `repeats / ok / fail` 分布。
- 拉取：`bash scripts/pull-ci-repeat.sh --runs <run_id>`。
- 只做取证，不参与阈值、门禁判定、趋势表或基线选样。
