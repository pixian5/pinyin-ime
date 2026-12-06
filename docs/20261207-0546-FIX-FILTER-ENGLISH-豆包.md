# FIX FILTER ENGLISH：纠错过滤英文单词/缩写（0.9.328）

## 问题

0.9.327 后 `--correct` 只剩 `cpu`→`凑`；`test`→`特色` 等英文/缩写仍会被当拼音纠错。
`--correct` 的 42 例快照还剩 1 例 `cpu` 差异。

## 修复

- `cpp/quick_input_modes.h`
  - 新增 `is_known_english_or_abbrev()`：仅对纯字母输入做精确匹配，覆盖：
    - `english_word_list()`（hello/test/world/code/...）
    - `common_english_words()`（python/git/http/json/...）
    - 常见技术缩写：`cpu/gpu/npu/api/url/http/https/ftp/ssh/tcp/udp/json/xml/html/css/sql/csv/yaml/toml/ui/ux/os/db/io/ai/ml/ci/cd/sdk/ide/cli/gui/ram/rom/usb/hdmi/pdf/ppt/docx/xlsx/jwt/oauth/sso/orm/mvc/mvvm/dom/bom/npm/pip/svn/vps/github/gitlab/vscode/keyboard/computer/...`
  - 只做精确匹配，不碰 `bjdx`、`yyds`、`xswl` 等中文简拼。
- `cpp/pinyin_ime_cli.cpp`
  - 批量/交互两条默认自动纠错入口都加 `!is_known_english_or_abbrev(line)`。
  - `--correct` 的交互上屏路径也加同样门控。
- `fcitx5-addon/pinyinime.cpp`
  - `EnableCorrect` 路径加同样门控。
- `cpp/quick_input_test.cpp`
  - 新增 6 项断言：`test/cpu/github` 命中，`bjdx/yyds/zhing` 不命中。

## 验证

- `--correct` 42 例快照：差异 **0**（`cpu` 恢复 `cpu`）。
- 抽检：
  - `test` → `test`
  - `cpu` → `cpu`
  - `github` → `github`（原 `该ithub`）
  - `hello` → `hello`
  - `bjdx` → `北京大学`、`yyds` → `永远的神`，未被英文过滤误伤
- `quick_input_test`：**727 passed, 0 failed**。
- PEAK30：**30/30**；默认 42 例快照：差异 0；preflight：5/5。
- `pinyin_corrector_test --self-test`：9/9 不变。

## 边界

- 只过滤“已知”英文/缩写；词表外英文仍可能被当拼音解码（CLI 既有行为）。
- addon `EnableCorrect` 默认仍为 `false`；逐键纠错性能问题未变，默认开启结论见 `20261207-0449-EVAL-DEFAULT-CORRECT-豆包.md`。
- 未改候选生成、nbest、rerankPool、CharLM、门禁阈值。
