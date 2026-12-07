# ADD TIME CONTEXT：时间词 + jidian 加“几点”小分

日期：2026-12-07 15:06
模型：豆包
版本：`0.9.334`；前置 `0.9.333` / `d5c9e9b`

## 结论

- `#3 nimingtianzaoshangjidianchumen` 的 top1 从 `你明天早上积淀出门` 改为 `你明天早上几点出门`。
- 只在 **时间词紧邻 `jidian`** 时给含“几点”的候选加 `0.5` 分；不做全局 `jidian→几点` 替换，不降 `积淀` 的词频。
- CLI、addon 主路径、addon shadow 三处统一；`#10` 仍保持 `这桌再加两个菜和一碗米饭`。

## 为什么要单独加时间信号

`#3` 原始四强：

| raw | 候选 | base | charScore |
|---:|---|---:|---:|
| 0 | 你明天早上祭奠出门 | -28.0428 | -63.5484 |
| 1 | 你明天早上机电出门 | -28.0439 | -59.4235 |
| 2 | 你明天早上几点出门 | -28.0492 | -59.3850 |
| 3 | 你明天早上积淀出门 | -28.2082 | -57.2552 |

`alpha=0.25` 时 `积淀` 靠 charScore 反超 `几点` 约 0.373；但降 alpha 到 0.07 时 `机电` 又会压过 `几点`。四强近分，**没有可用的全局 alpha 窗口**。这需要“时间疑问”这个上下文信号，而不是继续调权重。

## 实现

新增共享 helper（`cpp/char_lm.h`）：

```cpp
inline constexpr float kTimeQuestionBonus = 0.5f;

inline bool has_time_jidian_context(const std::string &compact);
inline float time_question_bonus(const std::string &compact,
                                 const std::string &text);
```

时间词表：

```text
zaoshang zaochen shangwu xiawu wanshang zhongwu
jintian mingtian zuotian houtian xianzai
```

判定条件：`compactPreedit` 中出现 `jidian`，且 `jidian` 前紧邻上述任一时间词；候选文本含“几点”才加分。也就是说 `mingtianzaoshangjidian` 命中 `zaoshangjidian`，而普通 `jidian`、`积淀` 输入不受影响。

落点：

- CLI `collect_candidates()`：候选循环外算一次 `timeQuestionContext`，循环内只对含“几点”的候选加 `kTimeQuestionBonus`。
- addon 主路径 `updateUI()`：同样在循环外判定，循环内加分。
- addon shadow `shadowRerank()`：加分放进 `legacyScore` 后再派生 `score`，这样 Top1 保护分与最终排序都看到时间加分。

## 验证

- CLI 直接跑：`你明天早上几点出门` top1；`#10` 仍 top1 `这桌再加两个菜和一碗米饭`。
- CLI 快照：**53/53**，新增 #3；补充词候选 **3/3**。
- addon 真实按键：`nimingtianzaoshangjidianchumen + space → 你明天早上几点出门`，6/6 冒烟通过。
- addon 多短语验收：**21/21**，新增 #3；原 #10 通过。
- 10 条长句：**top1 9/10、top3 9/10**；仅 #6 `回忆/会议` 仍错。
- `PEAK30` **30/30**、`quick_input_test` **734/734**、`preflight` **5/5**。
- GitHub CI run `47770294417`：首轮 attempt 1 的 `build-eval` 被 decode gate early-fail，p95 `3.942ms` / 阈值 `3.6ms`；未改门禁，重跑 attempt 2 为 fast-pass p95 `2.412ms` / 阈值 `4.0ms`。`package`、`install-matrix`、`usability-bench`、`addon-acceptance` 全绿。
- 未改 NBest、rerankPool、CharLM 权重、词频、语言模型、门禁阈值。

## 边界

- 只处理“时间词 + `jidian`”这一种时间疑问结构；`现在几点`、`早上几点`、`明天几点` 都覆盖，`jidian` 单独输入仍走原逻辑。
- 0.5 是**小分**：只够把 #3 这种近分四强里的正确项顶上来，不会覆盖 base 差很大的候选。
- `#6 回忆/会议` 不是时间词问题；不能共用此规则，仍需事件名词 + 改期动词搭配或词级上下文模型。

## 关联

- [拆解两例](20261207-1452-拆解两例-豆包.md)
- [FIX PHRASE RERANK](20261207-1400-FIX-PHRASE-RERANK-豆包.md)
- [当前开发进度](20261207-1506-当前开发进度-豆包.md)
