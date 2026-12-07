# LONG INPUT RECHECK：0.9.331 长句复核

日期：2026-12-07 11:33
模型：豆包
版本：`0.9.331`；HEAD `8802fdc`

## 结论

- CLI 10 条长句复跑仍是 **top1 8/10、top3 9/10**；与 0.9.316 基线一致，没有因 0.9.331 单音节修复回归。
- addon 真实上屏复核：**#8 top1 = 帮我点一杯少糖的并没是**（只差 `冰美式` → `并没是`），**#10 top1 = 这桌再加两个才喝一碗米饭**；仍然是这两条。
- **#8 是双问题**：`冰美式` 不在 addon 词典；即使补词，CLI 模拟 addon 的 `NBest=45` 时正确句也只是 **top2**，不是 top1。
- **#10 是纯排序/切分歧义**：正确句 raw rank **3**、产品 rank **2**，`才喝` 压过 `菜和`；不需要补词。
- 本轮只复核，不改代码、词库、默认池或门禁。

## 复跑结果

CLI 口径：chroot `/home/user/chroots/noble24`，`PINYINIME_CHAR_LM=/src/data/char_trigram.bin`，`--extra-dict /src/data/lexicon.txt`，`--user-data` 为新预热目录，`--top-k 3`。

| # | 期望 | CLI top1 | CLI top3 |
|---:|---|---|:---:|
| 1–7, 9 | 日常/办公/点单 7 条 | 全部命中 | ✅ |
| 8 | 帮我点一杯少糖的冰美式 | 帮我点一杯烧烫的并没是 | ❌ |
| 10 | 这桌再加两个菜和一碗米饭 | 这桌再加两个才喝一碗米饭 | ✅（rank2） |

合计：CLI `top1 8/10`、`top3 9/10`。

## #8 帮我点一杯少糖的冰美式

- addon 实际：`帮我点一杯少糖的并没是`，只差最后一个词；说明 `NBest=45` 的 addon 池已经能看到 `少糖`，但 `冰美式` 不在 addon 词典。
- 加 `冰美式 bing'mei'shi 0` 后，`nbest_dump` 原始正确句 rank **38**；CLI 模拟 addon 的 `NBest=45` 时正确句 **top2**，top3 命中，top1 仍是 `并没是`。
- CLI 10 条输入长度 **30–38 字母**，全部低于代码的 `longInput >= 54` 阈值；CLI 默认 `NBest=5` 时 `rerankPool=10`，所以 `--top-k 60` 实际只输出 6 条，正确句 rank38 被截断。addon 的 `rerankPool()` 是 45，池口不是 addon 的 blocker。
- `data/lexicon.txt` 只有 `冰美式` 一行，且 **addon 默认不加载它**；CLI 的 `--extra-dict` 在用户 `user.dict` 非空时还会被后续 user dict 覆盖，复跑时要用空用户目录或把词预置进 user dict。

**判定**：`冰美式` 缺词是 addon #8 的直接原因；补词只能把 #8 从 top3 miss 提升到 top2/top3 hit，不能单独拿到 top1。要 top1 还需要词选择/短语加权。

## #10 这桌再加两个菜和一碗米饭

```
rank 0  -35.525  这桌再加两个才喝一碗米饭    (才|喝)
rank 1  -36.195  这桌再加两个菜喝一碗米饭    (菜|喝)
rank 2  -36.276  这桌再加两个彩盒一碗米饭    (彩盒)
rank 3  -36.334  这桌再加两个菜和一碗米饭    (菜|和一)  ← 正确
```

- 产品 `--top-k` 中正确句 rank **2**，top1 是 `才喝`。
- `菜和` 词条不是必需：正确路径已经由 `菜|和一|碗` 生成；给 `菜和` 加频的前几轮实验曾把 #10 变成 `财和` 第一，并让 #6/旧 30 条回归，净收益为负。
- 空用户目录下加入短语词条 `菜和一碗米饭 cai'he'yi'wan'mi'fan 0` 可把正确句顶到 top1，但这是针对单句的短语过拟合，不能直接作为通用修复。

## 可选方向

| 方向 | 收益 | 风险/代价 | 建议 |
|---|---|---|---|
| 让 addon 加载一个小型补充词典，补 `冰美式` | #8 top3 命中；top1 仍 8/10 | 需要 addon 加载路径 + 打包；可能引入同音词 | 可做的最小改动 |
| 给 `少糖的冰美式`/`菜和一碗米饭` 加短语 | 空用户探针可把 #8/#10 顶到 top1 | 过拟合单句；容易影响其它长句/旧 30 | 不建议直接入库 |
| 放大 CLI/addon 重排池到 40/60 | #8 候选可入池，top3 +1 | 真实 history p95 曾 4.36ms，越过 4.0ms | 不做 |
| 调 charLM/词频冲 #10 | 可能把 `菜和` 提前 | 前几轮已出现 #6/旧 30 回归 | 不做 |

## 复跑口径

```bash
sudo chroot /home/user/chroots/noble24 /bin/bash -lc '
  cd /src
  PINYINIME_CHAR_LM=/src/data/char_trigram.bin \
    /tmp/build/pinyin_ime_cli --batch /tmp/long_inputs.txt --top-k 3 --quiet \
    --extra-dict /src/data/lexicon.txt --user-data /tmp/u_fresh \
    /usr/lib/x86_64-linux-gnu/libime/zh_CN.lm /usr/share/libime/sc.dict
'
```

addon 单例：

```bash
PINYINIME_TEST_INPUT=bangwodianyibeishaotangdebingmeishi \
PINYINIME_TEST_EXPECT='帮我点一杯少糖的冰美式' \
  bash scripts/test_runtime_fcitx5.sh
```

## 边界

- 10 条用例都是 30–38 字母，不是代码里的 `>=54` 长输入；CLI 的 `top3 9/10` 不能直接等同于 addon 全量候选表现。
- #8 的 `冰美式` 词条和 #10 的 `菜和一碗米饭` 短语都只是定位实验，未写入仓库数据。
- 旧文档中的 8/10、9/10 已复核成立；不要把本轮的 CLI 6 条输出误判成 nbest 上限——`--top-k 60` 只限制输出，不扩候选池。
