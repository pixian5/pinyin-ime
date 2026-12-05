# CI 完整 preflight 纳入 bench（0.9.289）

## 目标

把 `bench/snapshots/cli_expected.tsv` 的 42 例 CLI 快照纳入 CI 的 `Preflight checks`，替代此前固定 `--skip-bench` 的做法；先测耗时，再决定是否保留跳过。

## 实测

- 测量 run：`47507087791`（临时分支 `33ef5f7`，Ubuntu 24.04，先 `Build and unit tests` 构建 CLI）。
- `Preflight checks` step：5s。
- preflight JSON：`total_seconds=2`。
- 五步耗时：`ci_static` 1s，`test_changelog_sequence` 0s，`test_version_mirrors` 0s，`classifier_unit_tests` 0s，`bench_snapshot` 1s。
- bench 输出：`共 42 例，差异 0 例` / `✅ 快照全部一致（42 例）`。

## 决策

2s 远低于 90s 门限，因此 `build-eval` 去掉 `--skip-bench`，完整跑五步；不启用“保留 skip + artifact 上传本地 bench 结果”的回退分支。

## Summary 与失败路径

- `Preflight checks` 继续用 node 把 JSON 渲染进 `$GITHUB_STEP_SUMMARY`，bench 行为 `| \`bench_snapshot\` | ✅ OK | 1 |`，最后 `| **Total** | **✅ OK** | **2** |`。
- 写完 summary 后 `cat "$GITHUB_STEP_SUMMARY"`，CI 日志可直接看到表格；未登录 GitHub 的页面不显示 Summary，需登录查看。
- preflight 失败时仍先写 `❌ FAIL` 与 `失败步骤`，再按原退出码退出；本地已用夹具模拟 exit 7。

## 版本

`VERSION`、README 顶部、CHANGELOG 最新条目、CLI 快照版本字段同步到 `0.9.289`。
