# FIX PHRASE RERANK：长句相邻单字词对轻罚

日期：2026-12-07 14:00
模型：豆包
版本：`0.9.333`；前置 HEAD `e03638c`

## 结论

- `#10 zhezhuozaijialianggecaiheyiwanmifan` 的 top1 从 `这桌再加两个才喝一碗米饭` 改为 `这桌再加两个菜和一碗米饭`。
- 没有新增 `菜和` 词条，也没有改词频、CharLM、NBest、rerankPool 或门禁阈值。
- 改动是长句重排里的一个通用词边界信号：输入 `>=24` 个拼音字母、候选 `>=6` 个词时，每出现一个“相邻两个单字词”扣 `0.5` 分。`才|喝` 是两个相邻单字词，`菜|和一` 不是，因此正确切分获得相对优势。

## 诊断

原始候选（chroot，`nbest_dump 60`，带 `data/char_trigram.bin`）：

| raw rank | 候选 | base | charScore | 词序列 |
|---:|---|---:|---:|---|
| 0 | 这桌再加两个才喝一碗米饭 | -35.525 | -91.226 | `这|桌|再加|两个|才|喝|一碗|米饭` |
| 1 | 这桌再加两个菜喝一碗米饭 | -36.195 | -92.660 | `这|桌|再加|两个|菜|喝|一碗|米饭` |
| 2 | 这桌再加两个彩盒一碗米饭 | -36.276 | -92.814 | `这|桌|再加|两个|彩盒|一碗|米饭` |
| 3 | 这桌再加两个菜和一碗米饭 | -36.334 | -89.877 | `这|桌|再加|两个|菜|和一|碗|米饭` |

- 正确句 base 比 top1 低 `0.809`，但 charScore 好 `1.349`；`kAlpha=0.25` 时 charLM 只补 `0.337`，还不够翻过 base 差。
- 两条路径词数都是 8，不能靠“词数多/少”区分；差别在 `才|喝` 是**相邻两个单字词**，而正确路径是 `菜|和一`，至少有一个二字词。
- 之前实验已证明：给 `菜和` 加词频会变成 `财和` 第一，并让 #6/旧 30 条回归；给整句加短语属于过拟合，不采用。

## 实现

新增共享常量：

```cpp
// cpp/char_lm.h
static constexpr float kLongSinglePairPenalty = 0.5f;
```

候选打分时统计 `sentence()` 中相邻两个节点是否都是 3 字节单字：

```cpp
size_t singlePairs = 0;
if (compactPreedit.size() >= 24 && nodes.size() >= 6) {
    for (size_t k = 1; k < nodes.size(); ++k)
        if (a->word().size() == 3 && b->word().size() == 3)
            ++singlePairs;
}
score -= kLongSinglePairPenalty * singlePairs;
```

应用位置：

- CLI `collect_candidates()`：所有长句批量/行模式路径。单字奖励和相邻单字对计数合并在同一次节点扫描里，长句判定提到候选循环外，避免为惩罚多遍历一次 `sentence()`。
- addon 主路径 `updateUI()`：30 字母以下仍在主 context 的候选。
- addon shadow `shadowRerank()`：30 字母以上长句走 shadow，必须同样计入；shadow 的 `legacyScore`（Top1 保护分）也加入惩罚，否则原 top1 会被保护逻辑锁住。单字、二字词、相邻单字对也在同一次扫描里统计。

## 验证

### #10

- CLI：`这桌再加两个菜和一碗米饭` 为 top1。
- addon 真实按键 + 空格：`这桌再加两个菜和一碗米饭`，6/6 冒烟通过。
- 未加任何词条；`data/lexicon.txt` 仍只有 `冰美式` 一行。

### 回归

- CLI 快照：**52/52**，新增 `#10` 用例；补充词候选回归 **3/3**。
- addon 多短语验收：**20/20**，新增 #10；原 #8 `帮我点一杯少糖的冰美式` 仍通过。
- 10 条长句：**top1 8/10、top3 9/10**；#10 已修复，#3 `积淀/几点`、#6 `回忆/会议` 仍未修，本次未引入新错误。
- PEAK30：**30/30**。
- `quick_input_test`：**734/734**。
- `preflight`：**5/5**（本地，详见验证日志）。
- CI run [47763943636](https://github.com/pixian5/pinyin-ime/actions/runs/47763943636)（`0b28cda`）全部相关 job 成功：`build-eval`、`addon-acceptance`、`install-matrix`、`usability-bench`、`package`；本次手动 dispatch 还跑了 1200 句 `addon-full-eval`，也成功。
- 性能门禁未放宽。首轮 run `47762379384` 的 decode gate p95 `3.610ms`、阈值 `3.6ms`，2/3 样本超限 early-fail；把单字奖励、相邻单字对统计合并在同一次 `sentence()` 扫描，并把长句判定提到候选循环外后，run `47763943636` 的 `build-eval` 通过。没有改 `NBest`、`rerankPool`、CharLM、语言模型或门禁配置。

## 边界

- 这是**长句词边界**信号，不是通用语言理解；只对 `>=24` 字母且 `>=6` 个词生效，短输入不参与。
- 相邻单字词对在正常中文里也可能出现（如“我和他”），所以惩罚值只取 `0.5`，目标是压过近分同音候选，不做硬淘汰。
- #3、#6 是不同的排序问题（charLM/词选择），不在本次范围；不要用同一惩罚继续硬调。

## 关联

- [当前开发进度](20261207-1400-当前开发进度-豆包.md)
- [下一步待实现](20261207-1400-下一步待实现-豆包.md)
- [ADD LEXICON](20261207-1150-ADD-LEXICON-豆包.md)
