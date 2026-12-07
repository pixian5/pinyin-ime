# ADD SINGLE-SYLLABLE BASELINE：单音节 CLI 基准扩容（0.9.331）

## 背景

0.9.331 修复了单音节在 `NBest=45` 下被 libime 追加生僻单字顶掉首选的问题，但原有 42 例 CLI 快照只覆盖 `a` / `e` / `o` 等单字母，没有 `zhong` / `zhang` / `wang` 这类会被追加组影响的单音节，无法防止回归。

## 变更

- `bench/snapshots/cli_cases.txt` 新增 8 条：`u1s1`、`zhong`、`zhang`、`wang`、`ta`、`zai`、`shang`、`li`。
- `bench/snapshots/cli_expected.tsv` 同步 top1 期望：`有一说一`、`中`、`长`、`王`、`他`、`在`、`上`、`里`。
- 快照总数从 **42** 增至 **50**；`u1s1` 作为负向控制，确认单音节限制没有影响缩写预设。

## 验证

- chroot CLI `0.9.331`：**50/50，差异 0**。
- `bash scripts/preflight.sh --json`：**5/5 通过**，`PREFLIGHT OK (8s)`；`bench_snapshot` **1s，50 例 0 差异**。
- 未改生产代码、版本号、`NBest` 默认值、词库、语言模型或门禁阈值。

## 说明

- 这 8 条是 top1 行为基准，不替代 addon 真实上屏用例；addon 侧已有 `zhong/zhang/wang/ta` 四例。
- 后续若调整单音节重排池边界，先跑本基准，再复核 `nbest_dump` 的常规候选/追加组边界。

## CI

- GitHub Actions run：[47739257519](https://github.com/pixian5/pinyin-ime/actions/runs/47739257519)，提交 `7288eea`。
- `build-eval` 的 `Preflight checks` **success**（1s），`Benchmark and baseline gate` **success**；`package`、`proot-ptrace-smoke`、`install-matrix`、`usability-bench`、`addon-acceptance` 均 success；`fault-injection-optional`、`addon-full-eval` 按预期 skip，无 failure。
