# FIX SKIP DIGITS：纠错跳过数字输入（0.9.327）

## 问题

`--correct` / addon `EnableCorrect` 路径会先把数字映射成字母（`1→i`、`0→o`、`6→y`、`9→p`），再走纠错：

- `123` → `i`
- `2026` → `哦也`
- `u1s1` → `意思`（本应命中网络缩写 `有一说一`）

纯数字/数字混合输入被当成拼音打错，属于明显回归。

## 修复

- `cpp/pinyin_corrector.cpp`
  - `should_correct()` 开头检查 `0-9`，含数字直接返回 `false`。
  - `auto_correct_to_string()` 同样先查数字，含数字返回空串。
- `cpp/pinyin_ime_cli.cpp`
  - 两处 `--correct` 数字→字母预处理都加 `lineHasDigit` 门控：输入含数字时既不映射，也不进入纠错；交给数字转换或原样输出。
- `cpp/pinyin_corrector_test.cpp`
  - `--self-test` 从 6 项扩到 9 项：新增 `123`、`u1s1`、`should_correct("2026")==false`。

## 验证

- `pinyin_corrector_test --self-test`：**9/9 PASS**。
- `--correct` 下：
  - `123` → 空
  - `2026` → 空
  - `u1s1` → `有一说一`
  - `nihoa` / `zhing` / `zhng` / `juile` 仍按预期纠错。
- 42 例 CLI 快照：
  - 默认路径差异 **0**；
  - `--correct` 快照差异从 3 降到 **1**，仅剩 `cpu`→`凑`（英文缩写问题，未在本次范围）。
- PEAK30：**30/30**，`known-issue 0`，`unexpected 0`。
- `npm run preflight`：5/5。

## 边界

- 本次只处理数字；`test`、`cpu` 等英文/缩写仍可能在 `--correct` 下被误纠。
- addon `EnableCorrect` 默认仍为 `false`；逐键性能问题见 `20261207-0449-EVAL-DEFAULT-CORRECT-豆包.md`，未改默认值。
- 未改候选生成、nbest、rerankPool、CharLM、门禁阈值。
