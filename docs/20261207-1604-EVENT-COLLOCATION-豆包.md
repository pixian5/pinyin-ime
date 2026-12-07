# EVENT COLLOCATION：事件名词 + 改期动词的相邻搭配分

日期：2026-12-07 16:04
模型：豆包
版本：`0.9.336`；前置 `0.9.335` / `d42ee45`

## 结论

- `#6 xiazhouyidehuiyigaidaoxiawusandian` 的 top1 从 `下周一的回忆改到下午三点` 改为 `下周一的会议改到下午三点`。
- 只在**事件名词词节点紧邻改期/取消动词词节点**时，给整句候选加 `1.5` 分；不写 `huiyigaidaoxiawusandian` 整句短语，不改词频，不靠全局 alpha。
- CLI、addon 主路径、addon shadow 三处统一；`#3`、`#10` 保持原结果。

## 为什么不用整句短语/alpha

`#6` 四强原始分数：

| raw | 候选 | base | charScore |
|---:|---|---:|---:|
| 0 | 下周一的回忆改到下午三点 | -35.3586 | -70.6750 |
| 4 | 下周一的会议改到下午三点 | -35.6273 | -74.0808 |

- base 差 `0.269`，char 差 `3.406`，词级 LM 和 CharLM 同时偏向 `回忆`。
- 把 alpha 降到 0，`回忆` 仍以 base 领先；调高 alpha 只会扩大差距。
- `会议` 单独输入 `huiyi` 时 char 反而更好，放进整句却反转；说明缺的不是词频，而是“会议 + 改到”这种词级搭配。
- 写整句短语会把个例焊死，下一句“日程改到/面试推迟”仍然无效。

## 实现

新增共享 helper（`cpp/char_lm.h`）：

```cpp
inline constexpr float kEventRescheduleBonus = 1.5f;
bool is_event_noun(std::string_view);
bool is_reschedule_verb(std::string_view);
bool is_event_reschedule_pair(std::string_view noun, std::string_view verb);
```

事件名词表：

```text
会议 日程 安排 时间 活动 课程 面试 约会 聚餐
行程 议程 例会 大会 培训 考试 比赛 谈判 发布会 出差 航班
```

改期/取消动词表：

```text
改到 改期 改在 改至 推迟 延后 延期 提前
取消 调整到 挪到 定在
```

判定条件：候选分词后的**相邻两个词节点**，前一个是事件名词、后一个是改期/取消动词；满足时整句加 `1.5`。只在长句路径生效（`compactPreedit` 至少 24 个字母、节点至少 6 个），短输入不参与。

落点：

- CLI `collect_candidates()`：节点循环内用 `k+1` 检查相邻词；不再额外遍历。
- addon 主路径 `updateUI()`：节点循环内同样检查。
- addon shadow `shadowRerank()`：检查后把加分放进 `legacyScore`，Top1 保护分和最终排序都看到搭配分。

## 验证

- CLI `0.9.336` 重建（`--version` 已为 `0.9.336`）后直接跑：
  - `xiazhouyidehuiyigaidaoxiawusandian` → `下周一的会议改到下午三点`；
  - `nimingtianzaoshangjidianchumen` → `你明天早上几点出门`；
  - `zhezhuozaijialianggecaiheyiwanmifan` → `这桌再加两个菜和一碗米饭`。
- CLI 快照：**54/54**，新增 `#6`；补充词回归 **3/3**。
- addon 重建 `/src/fcitx5-addon/build/libpinyinime.so` 并安装后，真实按键多短语验收：**22/22**，其中 `xiazhouyidehuiyigaidaoxiawusandian + 空格 → 下周一的会议改到下午三点`。
- 10 条长句（逐条独立空用户数据、`--top1`）：**top1 10/10、top3 10/10**（带 `--extra-dict data/lexicon.txt`）；裸 CLI 不带随包词典时 #8 缺 `冰美式`，为 9/10；详见 [查少糖](20261207-1726-查少糖-豆包.md)。
- `PEAK30` **30/30**；`quick_input_test` **734/734**；`preflight` **5/5**。
- 稳定 decode 门禁 10 次：`path=full`，p95 范围 `3.871-4.382ms`，中位 **3.924ms**，cap `4.0ms`，`cv 3.74%`，通过；单次采样曾出现 `4.110ms` fail，10 次中位未放宽阈值。
- GitHub CI run [47780554804](https://github.com/pixian5/pinyin-ime/actions/runs/47780554804) 全绿：`build-eval`、`package`、`proot-ptrace-smoke`、`install-matrix`、`usability-bench`、`addon-acceptance` 均 success；`fault-injection-optional`、`addon-full-eval` 按条件 skipped。

## 边界与代价

- 词表是窄类，只覆盖“事件名词 + 改期/取消动词”的相邻搭配；不会处理“会议明天改到”“把会议改到”这类中间隔词结构。
- 只在长句路径生效，短输入、单字、普通词对不受影响。
- 每次候选仍只扫一遍节点；性能门禁中位 `3.924ms`，距 4.0ms 上限只有 `1.9%` 余量，后续任何新增长句逻辑都要先看门禁，不要直接放宽 4.0ms。
- 未改 NBest、rerankPool、CharLM 权重、词频、语言模型、门禁阈值。

## 关联

- [拆解两例](20261207-1452-拆解两例-豆包.md)
- [ADD TIME CONTEXT](20261207-1506-ADD-TIME-CONTEXT-豆包.md)
- [STABILIZE GATE](20261207-1544-STABILIZE-GATE-豆包.md)
- [当前开发进度](20261207-1604-当前开发进度-豆包.md)
- [下一步待实现](20261207-1604-下一步待实现-豆包.md)
