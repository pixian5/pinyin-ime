# FIX SINGLE-SYLLABLE RANK：单音节 NBest45 排序修复（0.9.331）

- 日期：2026-12-07 09:59
- 版本：`0.9.331`
- 分支：`main`
- 关联：[0.9.330 纠错预览](20261207-0925-FIX-ADDON-CORRECT-PREVIEW-豆包.md)

## 现象

addon 默认 `NBest=45` 时，单音节输入的首选被生僻字占据：

| 输入 | 修复前 top1 | 修复后 top1 |
|---|---|---|
| `zhong` | 狆 | 中 |
| `zhang` | 幛 | 长 |
| `wang` | 徃 | 王 |
| `li` | 吏 | 里 |
| `ta` | 遝 | 他 |
| `zai` | 儎 | 在 |
| `shang` | 鬺 | 上 |

`NBest=10` 时上述输入大多正常，说明不是词典缺词，而是候选池一扩大就引入了排序问题。

## 根因

`nbest_dump` 显示 libime 的 `candidates()` 在 `NBest=45` 时并不是一条单调的分数序列：

```text
rank 0  中   base=-11.6875
rank 1  重   base=-12.8605
...
rank 19 蚣   base=-14.1031
rank 20 狆   base=-5.6268
rank 21 伀   base=-5.6275
```

前 20 条是常规候选，第 20 条起是 libime 追加的一批生僻单字；这些追加项的 `base` 与常规候选不在同一量纲，而 CLI/addon 的重排按 `score` 从高到低排序，`-5.6268 > -11.6875`，于是“狆”被顶到“中”前面。

`NBest=10` 时追加组不进入候选池，所以正常。问题不在 CharLM，也不在词库缺词。

## 修复

新增共享判定：

```cpp
// cpp/quick_input_sentence.h
inline bool is_single_syllable_pinyin(const std::string &s);
```

仅当输入是**一个合法音节**（`zhong` / `zhang` / `xian` 等）时，把重排池限制为前 20 条：

- CLI `collect_candidates()`：`poolLimit = min(max(max, rerankPool), 20)`；
- addon `updateUI()`：`poolLimit = min(engine_->rerankPool(), 20)`。

多音节（`nihao`、`zhongguo`）、长句、含数字混输（`u1s1`）不触发该限制，继续使用原重排池；`NBest` 默认值仍为 `45`，词库、语言模型、门禁阈值均未改。

## 验证

- CLI `NBest=45`：`zhong→中`、`zhang→长`、`wang→王`、`li→里`、`ta→他`、`zai→在`、`shang→上`；`nihao→你好`、`zhongguo→中国`、`u1s1→有一说一` 不变。
- addon 真实按键（默认 `NBest=45`）：新增 `zhong→中`、`zhang→长`、`wang→王`、`ta→他` 四例，连同原有用例 **17/17 通过**。
- `quick_input_test` **734/734**（新增 7 条单音节判定）。
- 修复当时 42 例 CLI 快照差异 **0**；`warnings_check.sh --all` 无警告。

补充完整门禁：

- `bash scripts/ci_build.sh pre-benchmark`：CLI/addon 构建、quick_input_test **734/734**、self-test **13/13**、warnings 通过、CLI 快捷词 **9/9**、fuzz 500 次通过。
- `bash scripts/ci_build.sh benchmark-only`：扩容前 42 例快照 **0 差异**；holdout 1200 句 top1 **32.42%** / top3 **86.4%**，基线门禁通过；Shadow worker TSan 并发门禁通过。
- `bash scripts/preflight.sh --json`：5/5 通过，`PREFLIGHT OK`，扩容前 42 例快照 0 差异。
- `bash scripts/build_packages.sh all`：deb/rpm/runtime 版本均为 `0.9.331`，SHA256 清单生成成功。

## 回归基准

- CLI 快照从 **42** 扩到 **50**：新增 `u1s1`、`zhong`、`zhang`、`wang`、`ta`、`zai`、`shang`、`li`，锁定 top1；`u1s1` 同时作为“单音节限制不影响缩写预设”的负向控制。
- chroot CLI `0.9.331`：**50/50，差异 0**；`preflight.sh --json`：**5/5 通过**，`bench_snapshot` 1s、50 例 0 差异。
- 详见 **[单音节 CLI 基准](20261207-1056-ADD-SINGLE-SYLLABLE-BASELINE-豆包.md)**。

## CI

- GitHub Actions run：[47735911114](https://github.com/pixian5/pinyin-ime/actions/runs/47735911114)，提交 `cc8312b`。
- 所有 job 完成，无 failure：`package`、`build-eval`、`proot-ptrace-smoke`、`install-matrix`、`addon-acceptance`、`usability-bench` 成功；`fault-injection-optional`、`addon-full-eval` 按预期跳过。
- `addon-acceptance` 执行 `scripts/test_addon_phrases.sh`（17 例）成功；脚本对 FAIL/SKIP 均退出非零，因此该 job 成功即 17/17。

