# FIX ADDON CORRECT PREVIEW：纠错前移到统一候选预览（0.9.330）

- 日期：2026-12-07 09:25
- 版本：`0.9.330`
- 分支：`main`
- 关联：[0.9.329 开纠错上屏评估](20261207-0826-EVAL-ADDON-CORRECT-ON-豆包.md)

## 问题（P0）

0.9.329 及以前，fcitx5 addon 的纠错只在**空格分支**里临时改写 `context_`：

```text
空格 → 判 should_correct → correct_to_string → context_.clear() + type(fixed)
     → 再 selectCandidate()
```

数字选词、鼠标点击、标点自动选首选都绕过这段改写，直接读原始 `context_` 的候选，所以出现：

- `zhing` + 空格 → `中`，但 `zhing` + 数字 2 → `之嗯`；
- `zhng` + 空格 → `中`，但 `zhng` + 数字 1 → `中嗯`；
- `zhing!` 等标点自动选首选也不纠错。

同时，旧实现逐键显示的是未纠错候选，按空格才突然换成纠错候选，候选窗与上屏结果可能不一致。

## 方案：独立纠错预览上下文

没有在逐键阶段改写用户输入，而是让原始 `context_` 与纠错预览彻底分离：

- `context_` 始终保存用户实际敲入的原始拼音；逐键、退格、继续输入都只改它。
- `PinyinIMEState::rebuildCorrectionPreview()` 在 `refreshUI()` 里根据原始紧凑拼音判断是否需要纠错：
  - `EnableCorrect` 开启；
  - 非长句 / shadow / 英文 / v 模式 / 表情模式；
  - 原始串非空、无数字、非合法全拼、非已知英文/缩写；
  - `should_correct(raw)` 为真；
  - `correct_to_string(raw)` 非空且与 raw 不同。
- 需要纠错时新建独立 `libime::PinyinContext correctionCtx_`，逐字 `type(fixed)`，并置 `correctionActive_=true`。
- `uiContext()` 有预览时返回 `correctionCtx_`，否则返回 `context_`。候选、预编辑、云候选、rerank、boost 全部改读 `uiContext()`。
- `selectCandidate()` 的候选列表、preedit、`selectCandidatesToCursor`、`sentence`、`learn` 全部改读 `uiContext()`。空格、数字、鼠标点击、标点自动选首选因此共享同一份纠错候选。
- `resetState()` 清空 `correctionCtx_` / `correctionActive_` / `correctionSource_`，避免状态泄漏到下一次输入。

### 排序保护

最初尝试在全局 rerank 中对单字候选跳过 CharLM：`zhing→中` 修好了，但普通输入 `u1s1` 从 `u数 ` 变成 `u是 `，属于越界改动。

最终限制在 `correctionActive_` 下：

- 纠错预览整页都是单字时，跳过 CharLM rerank；
- 预览里的单字候选不加 CharLM 分与上下文分；
- 普通输入 rerank 完全保持原逻辑，`u1s1` 恢复 `u数 `。

这样 `zhing` 预览恢复 libime base 顺序 `中 / 重 / 终 / 种 / 众 / 钟 ...`，数字 1/2/3 分别对应 `中/重/终`。

## 真实按键矩阵

环境：chroot `noble24`（Ubuntu 24.04，fcitx5 5.1.7），Xvfb + GTK3 Entry + xdotool 真实按键；addon `EnableCorrect=True`，`NBest=45`。

| 输入 | 选词方式 | 结果 | 判定 |
|---|---|---|---|
| `nihao` | 空格 | `你好` | PASS |
| `zhing` | 空格 | `中` | PASS |
| `zhing` | 数字 2 | `重` | PASS |
| `zhing` | 数字 3 | `终` | PASS |
| `zhng` | 数字 1 | `中` | PASS |
| `zhng` | 数字 2 | `重` | PASS |
| `zhejiadianzhendejuile` | 空格 | `这家店真的绝了` | PASS |
| `zhing!` | 自动选首选+标点 | `中！ ` | PASS |
| `zhing` 退格 1 次再补 `g` | 空格 | `中` | PASS |
| `u1s1` | 空格 | `u数 ` | PASS（无回归） |
| `hello` / `test` | 空格 | `hello` / `test` | PASS |
| `zhing` | 回车 | `zhing` | PASS（保留原始输入语义） |
| `senme` / `zongguo` | 空格 | `森么` / `宗国` | 未改（合法全拼策略） |

## 自动化回归

`scripts/test_runtime_fcitx5.sh` 新增可选 `PINYINIME_TEST_ENABLE_CORRECT=1`：在私有 HOME 写 `conf/pinyinime.conf`，默认不写，保持原 6 项冒烟口径。

`scripts/test_addon_phrases.sh` 新增 `CORRECT_CASES`：

- `zhing|中|space|1`
- `zhing|重|2|1`
- `zhing!|中！ |space|1`
- `zhejiadianzhendejuile|这家店真的绝了|space|1`

覆盖空格、数字选词、标点自动选首选、长句纠错；CI 的 `addon-acceptance` 会真实按键跑这组用例。

## 验证

- chroot `noble24` 内 `cmake --build /tmp/build-addon`：Release 编译通过。
- `bash scripts/warnings_check.sh --all`：quick_input_test / CLI / addon 均无警告，门禁通过。
- `bash scripts/test_addon_phrases.sh`：**13 通过，0 失败，0 跳过**（原有 9 例 + 新增 4 例纠错真实上屏）。
- `bash scripts/ci_build.sh pre-benchmark`：CLI/addon 构建、`quick_input_test 727/727`、`pinyin_corrector_test 13/13`、警告门禁、CLI 快捷词 9/9、fuzz 500 次全部通过。
- `bash scripts/ci_build.sh benchmark-only`：42 例快照 **0 差异**；holdout 1200 句 top1 **32.42%** / top3 **86.4%**，基线门禁通过；Shadow worker TSan 并发门禁通过。
- `bash scripts/preflight.sh --json`：5/5 通过，`PREFLIGHT OK`，42 例快照 0 差异。
- `bash scripts/build_packages.sh all`：生成 `dist/pinyin-ime_0.9.330_amd64.deb`、`dist/pinyin-ime-0.9.330-1.x86_64.rpm`、`dist/pinyin-ime-runtime-0.9.330-x86_64.tar.gz`。
- GitHub Actions run [47731000323](https://github.com/pixian5/pinyin-ime/actions/runs/47731000323)：整体成功，9 个 job success、2 个 skip（fault-injection-optional、addon-full-eval 周任务）、0 failure；`addon-acceptance` 已在 CI 真实按键跑通新增纠错用例。

## 已知未修

1. **普通输入 `zhong` 在 `NBest=45` 下首选仍是生僻字“狆”**，常用“中”在第 26 位；关闭纠错同样存在，不属于本次预览路径。`NBest=10` 可恢复 `zhong→中`，但全局跳过单字 CharLM 会让 `u1s1` 回归，需独立评估基础单字排序。
2. `senme` / `zongguo` 是合法音节组合，被 `is_full_pinyin` 门控放行，开启/关闭都不纠；是否放宽合法音节 typo 未定。
3. 回车保持“上屏用户原始输入”语义，不纠错；已验证 `zhing + Return → zhing`。
4. `EnableCorrect` 默认仍为 `false`，本次只修行为，不改默认值。
