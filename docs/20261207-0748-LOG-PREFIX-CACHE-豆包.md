# LOG PREFIX CACHE：0.9.329 执行日志

- 日期：2026-12-07 07:48
- 版本：`0.9.329`
- commit：`ab08d80`（`feat(correct): 增加纠错前缀缓存`）
- 范围：只改 `cpp/pinyin_corrector.*` 与自检；未改候选生成、nbest、rerankPool、CharLM、门禁阈值
- 文档：`docs/20261207-0655-FEAT-PREFIX-CACHE-豆包.md`（设计与性能）、`...-当前开发进度-豆包.md`、`...-下一步待实现-豆包.md`

## 代码改动

1. `cpp/pinyin_corrector.cpp` 新增线程内 `thread_local` 前缀缓存，缓存项只保留输入前缀最后 `MAX_SYLLABLE_LEN`（6）个位置的 Viterbi 前沿。
2. 新输入以缓存前缀开头时，从缓存窗口继续；`i < cachedEnd` 时只生成 `j = i + k > cachedEnd` 的跨旧末尾候选，内部已定稿转移跳过。
3. 完全相同前缀直接返回缓存 top1；`maxDist=1/2` 分开缓存；保留最近 4 个前缀；超过 256 字母不缓存。
4. 新增 `pinyin_corrector::clear_prefix_cache()`，仅供测试/基准隔离。
5. `cpp/pinyin_corrector_test.cpp` 自检从 9 项扩到 13 项：增量等价、跨多字符扩展、退格、maxDist 隔离。

## 本机构建与自检

```text
g++ -std=c++20 -O3 -DNDEBUG -Icpp cpp/pinyin_corrector.cpp cpp/pinyin_corrector_test.cpp -o /tmp/pinyin_corrector_test_new
/tmp/pinyin_corrector_test_new --self-test
```

结果：

```text
PASS prefix cache incremental equivalence
PASS prefix cache multi-char extension
PASS prefix cache backspace
PASS prefix cache maxDist isolation
PASS long juile→jue
PASS short typo below length gate
PASS valid full pinyin untouched
PASS abbr untouched
PASS english untouched
PASS insert-type typo not auto
PASS digits untouched
PASS digit-mixed untouched
PASS should_correct rejects digits
PINYIN_CORRECTOR_SELF_TEST OK
```

自检耗时约 `0.324s`（含 22 个前缀的冷/热对比）。

ASan/UBSan：

```text
g++ -std=c++20 -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer -Icpp ... -o /tmp/pinyin_corrector_test_asan
ASAN_OPTIONS=detect_leaks=1 /tmp/pinyin_corrector_test_asan --self-test
```

结果：`PINYIN_CORRECTOR_SELF_TEST OK`，无 sanitizer 报错。

## 随机对拍

临时程序 `/tmp/cache_fuzz.cpp`：固定长句 + 40 条随机小写串，逐前缀冷启动/增量/退格/重复调用对比，输出：

```text
checks=2001 fails=0
```

另跑 `maxDist=1` 固定样本对拍：`d1 fails=0`；300 字母超长输入验证：`exact_same=1`、`extend_same=1`。

## chroot 构建与回归

源码与 `VERSION` 同步到 `/home/user/chroots/noble24/src` 后：

```text
cmake /src/cpp -B /tmp/build -DCMAKE_BUILD_TYPE=Release
cmake --build /tmp/build --target pinyin_ime_cli pinyin_corrector_test -j4
/tmp/build/pinyin_ime_cli --version
/tmp/build/pinyin_corrector_test --self-test
```

结果：`pinyin_ime_cli 0.9.329`、`PINYIN_CORRECTOR_SELF_TEST OK`。

addon 编译：

```text
cmake -S fcitx5-addon -B /tmp/build-addon -DCMAKE_BUILD_TYPE=Release
cmake --build /tmp/build-addon -j4
```

结果：`Built target pinyinime`。

警告门禁（chroot）：

```text
bash scripts/warnings_check.sh --all
```

结果：`quick_input_test`、`pinyin_ime_cli`、`fcitx5-addon` 均无警告，`警告门禁通过 ✅`。

`quick_input_test`：`727 passed, 0 failed`。

## 功能回归

```text
npm run --silent bench:peak30
npm run --silent preflight -- --json
```

结果：

```text
PEAK30 | hit 30/30 | known-issue 0 | unexpected 0
{"ok":true,...,"total_seconds":5}
PREFLIGHT OK (5s)
```

`--correct` 42 例快照（chroot CLI，fresh user-data）：

```text
cases 42 out 42 diff 0
```

关键输入抽检：

```text
zhejiadianzhendejuile → 这家店真的绝了
cpu → cpu
test → test
u1s1 → 有一说一
zhng → 中
juile → 绝了
```

## 性能（Release，AMD EPYC 9Y24，2 vCPU，60 次）

`correct()`：

| 输入长度 | 冷启动 p50 | 冷启动 p95 | 增量扩展 p50 | 增量扩展 p95 |
|---:|---:|---:|---:|---:|
| 5（`juile`） | 1.205 | 1.829 | 0.473 | 0.506 |
| 10 | 4.384 | 5.044 | 0.859 | 0.907 |
| 15 | 7.414 | 7.621 | 0.735 | 0.756 |
| 19 | 9.680 | 9.923 | 0.738 | 0.780 |
| 21（#24） | 10.821 | 11.806 | 0.593 | 0.678 |

- 21 字母单步扩展：`10.821 → 0.593ms`（约 18.2×）。
- 1→21 键序列：缓存 `11.88ms`，全冷 `104.86ms`（约 8.8×）；每键 `0.566ms` vs `4.993ms`。
- `should_correct + correct_to_string` 整串：p50 `10.791ms`、p95 `11.591ms`。

## 提交与 CI

```text
git push origin main   # c2854b6..ab08d80
git push gitcode main  # c2854b6..ab08d80
```

GitHub Actions run `47713730761`（commit `ab08d80`）：

- 整体 `success`。
- `build-eval` success：`PINYIN_CORRECTOR_SELF_TEST OK`、`PEAK30 30/30`、42 例快照 0 差异、`GATE STABLE p95 2.704ms`（门禁 4.0）。
- `addon-acceptance` success；`install-matrix`、`package`、`proot-ptrace-smoke`、`usability-bench` 均 success；`fault-injection-optional`、`addon-full-eval` 按配置 skipped。

## 边界

- 只对“新输入以旧前缀开头”生效；中间插入/删除、退格超过 4 个前缀回退全量重算，最坏不劣于 0.9.328。
- 缓存只在当前线程；多线程各自一份，不加锁。
- addon `EnableCorrect` 默认仍 `false`；缓存已把长句逐键成本从 10ms 级降到 0.6ms 级，默认开启仍需真实上屏回归。
