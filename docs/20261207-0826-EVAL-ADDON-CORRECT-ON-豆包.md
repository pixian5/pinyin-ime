# EVAL ADDON CORRECT ON：0.9.329 开启纠错真实上屏

- 日期：2026-12-07 08:26
- 版本：`0.9.329`（代码未改，`VERSION` 保持 0.9.329）
- 环境：Ubuntu 24.04 chroot `noble24`，fcitx5 **5.1.7**，Xvfb 800×600，GTK3 Entry + xdotool 真实按键，私有 `HOME` 与 `UserDataDir`
- addon：`/tmp/build-addon/libpinyinime.so`（0.9.329 构建），安装到 chroot `/usr/lib/x86_64-linux-gnu/fcitx5/`
- 配置：`EnableCorrect=True`，其余保持默认（含 `NBest=45`、`PageSize=5`）
- 后续：0.9.330 已修 P0 统一提交路径，见 [FIX ADDON CORRECT PREVIEW](20261207-0925-FIX-ADDON-CORRECT-PREVIEW-豆包.md)；本文保留旧实现结论与矩阵，P0 段落已不再代表当前代码。

## 结论

**不建议把 addon `EnableCorrect` 默认改为 true。** 空格路径能修正部分错拼，但存在三个阻断项：

1. 纠错只在**空格提交**分支执行；数字选词、回车提交绕过纠错，候选列表本身也仍是错拼串的候选。
2. `senme`、`zongguo` 这类**合法音节但语义打错**的输入不会纠错（门控 `!is_full_pinyin` 直接放行）；与旧 `xvfb_ime_test.sh` 的期望不一致。
3. addon 默认 `NBest=45` 时，`zhong` 的首选是生僻字 `狆`，常用 `中` 掉到第 26 位；这会掩盖纠错效果，也是长句 `dian` 选成“电”的原因之一。该现象在关闭纠错时完全相同，不是 0.9.329 前缀缓存引入。

本轮只做真实上屏评估，未改代码、未改默认值。

## 真实上屏矩阵

| 输入 | EnableCorrect=True | EnableCorrect=False | 判定 |
|---|---|---|---|
| `nihao` | 你好 | 你好 | 基线通过 |
| `zhing` | **中** | 至嗯 | 纠错生效 |
| `zhng` | **重** | 中嗯 | 纠错触发，但首选不是“中” |
| `zhejiadianzhendejuile` | **这家电真的绝了** | 这家店真的具ile | `juile→jue` 生效；“店/电”未修 |
| `senme` | 森么 | 森么 | 合法音节，门控不纠 |
| `zongguo` | 宗国 | 宗国 | 合法音节，门控不纠 |
| `zg` | 中国 | 中国 | 简拼未误伤 |
| `woshizg` | 我是中国 | — | 简拼混输未误伤 |
| `hello` | hello | — | 英文直通 |
| `test` | test | — | 英文直通 |
| `cpu` | 曾朴 | 曾朴 | 非纠错回归；有中文候选时空格选候选 |
| `github` | `https://github.com` | 同左 | 命中 quickphrase，非纠错 |
| `123` | `123 ` | 同左 | 数字直通，尾空格来自空格键 |
| `u1s1` | `u数 ` | 同左 | `1` 被当作候选选择键，非纠错 |
| `zhong` | 狆 | 狆 | `NBest=45` 基础排序问题 |

补充：`zhing + 2` → `之嗯`，`zhng + 2` → `这嗯`，`zhng + 1` → `中嗯`。数字选词没有走纠错，直接选的是错拼串的候选。

## 根因定位

### 1. 纠错只在空格分支

`fcitx5-addon/pinyinime.cpp` 的 `keyEvent` 中，`EnableCorrect` 代码位于 `FcitxKey_space` 分支内，约 2797 行；数字键候选选择、`Return` 原始输入提交都在更早的分支。结果是：

- 空格：先纠错，再选候选；
- 数字键：不纠错，直接按原错拼候选选词；
- 回车：不纠错，直接上屏原始字母。

这解释了 `zhing + 2 → 之嗯`、`zhng + 1 → 中嗯`。

### 2. 合法拼音门控

同一段的条件是：

```cpp
!pinyin_corrector::is_full_pinyin(cont) &&
!pinyin_ime::is_known_english_or_abbrev(cont) &&
pinyin_corrector::should_correct(cont)
```

`senme`（sen + me）、`zongguo`（zong + guo）都是合法音节组合，因此不会进入纠错。当前策略是“只修非法全拼”，与旧验收中 `senme→什么`、`zongguo→中国` 的期望冲突；是否放宽需要单独定策略，不能直接删门控。

### 3. NBest=45 的首选异常

同一 chroot 内用 CLI 复现：

```text
nbest=5  zhong -> 中, 种, 重
nbest=10 zhong -> 中, 种, 重
nbest=30 zhong -> 狆, 伀, 偅
nbest=45 zhong -> 狆, 伀, 偅 ... 中（第 26 位）
```

addon 默认 `NBest=45`，并按 45 个候选做 CharLM 重排，首选因此变成生僻字。把测试配置改为 `NBest=10` 后 `zhong→中` 恢复，但 `zhejiadianzhendejuile` 仍是“这家电真的绝了”、`zhng` 仍是“重”，说明长句的“店/电”和 `zhng` 的二选一还有独立的重排问题，不能只靠降 NBest 解决。

## 建议（待拍板）

- **P0**：把纠错前移到候选生成/统一提交路径，保证空格、数字、回车看到同一份纠错结果；否则“开纠错”只覆盖一种上屏方式。
- **P1**：确定合法音节 typo 的策略。可在高置信易混对（如 `sen/shen`、`zong/zhong`）上做白名单式放宽，但必须先补回归，避免把正常全拼改坏。
- **P1**：单独修 `NBest=45 + CharLM` 的首选排序；在修好前不要默认开启纠错。可先评估降低 NBest、限制重排池或对短输入保留 base top1，但不能直接放宽门禁。
- 保持 addon `EnableCorrect=False`，本轮结论不变。

## 复现要点

```bash
# chroot 内安装 0.9.329 addon（备份旧库后覆盖）
cp -a /usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so \
      /usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so.bak-before-0.9.329
cp -f /tmp/build-addon/libpinyinime.so \
      /usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so

# 临时复制 scripts/test_runtime_fcitx5.sh，在私有 HOME 写入：
#   DataDir=/usr/share/libime
#   UserDataDir=$HOME/.local/share/pinyin-ime
#   EnableCorrect=True
# 然后逐例运行：
PINYINIME_TEST_INPUT='zhejiadianzhendejuile' \
PINYINIME_TEST_EXPECT='这家店真的绝了' \
bash /tmp/test_runtime_correct.sh
```

测试脚本为临时副本，未入库；矩阵使用 Xvfb + GTK3 Entry + xdotool，每例独立 `dbus-run-session` 与私有用户数据。

## 边界

- 只测 X11/GTK3 真实上屏，未测 Wayland、Qt、真实物理键盘。
- 未测 54 字母以上 shadow 长句、退格中改、候选翻页后的纠错。
- 未改候选生成、nbest、rerankPool、CharLM、门禁；0.9.329 代码与默认值均未变。
