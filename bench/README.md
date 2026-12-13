# pinyinbench — 整句准确率评测框架（M0）

做输入法最怕的是"改了一版，感觉变好了"——没有数字就没有判断依据。
这个框架就是先把尺子做出来。

## 快速开始

```sh
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt          # pypinyin + opencc

# 1. 自检：oracle 引擎必须 100%，否则说明框架本身算错了
python3 run_bench.py --corpus corpus/wiki.txt --engine oracle

# 2. 对照组：echo 引擎把拼音原样返回，分数应接近 0
python3 run_bench.py --corpus corpus/wiki.txt --engine echo --limit 100

# 3. 真实基线：libime（需在容器内编译好适配器）
python3 run_bench.py --corpus corpus/wiki.txt --cli /src/build/libime_bench --show 20
```

## 语料

`corpus/wiki.txt` 来自中文维基百科随机条目，抓下来后就固化在本地，保证可复现。

```sh
python3 fetch_corpus.py --target 3000 --out corpus/wiki.txt
```

- 只保留 4–30 字的**纯汉字**短句
- 中文维基正文繁简混排，抓取时已用 OpenCC 统一转**简体**
- 默认**续抓**（合并已有文件），网络中断后重跑不会丢之前的成果；`--fresh` 才重新来
- 抓取脚本对 API 友好：每批 50 篇，轮间隔 1 秒

现状：`corpus/wiki.txt` 408 句 / 7148 字（热点环境下中断，待补）。
**这个量够验证框架，不够出权威基线**——基线建议 ≥2000 句。

## 指标

| 指标 | 定义 | 备注 |
|---|---|---|
| 完全准确率 | 整句首选 == 标准答案 的比例 | 最严苛 |
| 综合准确率 | LCS 匹配字数 / 标准答案字数 | 容忍长度不等 |
| 平均码长 | 拼音串长度 / 汉字数 | 全拼约 3.03 键/字 |
| 延迟 P50 / P99 | 单次 `predict` 耗时 | 含 IPC，不含进程启动 |

口径对齐 AutoRime / hanzi-chai 的公开做法，便于和它们的数字横向比较。

## 引擎接口

引擎只需实现一件事：

```python
def predict(self, pinyin: str) -> list[str]:
    """给连续全拼，返回候选列表，第一个即首选。"""
```

- `OracleEngine` 作弊引擎，只用于自检框架（必须 100%）
- `EchoEngine` 占位引擎，验证非满分场景统计正确
- `CliEngine` 通过子进程行协议调外部引擎：`写 "<pinyin>\n"` → `读一行，候选 \t 分隔`

外部引擎可以是 C++（libime / 自研）、Rust、任何东西——只要遵守这个行协议。
进程常驻，避免启动开销污染延迟统计。

## 输出

每次运行都在 `results/` 下产出：

- `<engine>_cases.csv` — 逐句明细，可 diff、可回归
- `<engine>_summary.json` — 汇总指标

改动前后跑两次，直接对比 CSV 就知道是变好还是变坏。

## 语料

现有两份，用 `--corpus` 切换：

| 语料 | 来源 | 状态 |
|---|---|---|
| `corpus/news.txt` | 人民网 RSS（时政/国际/社会/财经等 10 频道） | ✅ **当前基线语料** |
| `corpus/wiki.txt` | 中文维基百科 | ⚠️ 保留作对照，**不适合做基线**（专有名词密集） |

```sh
python3 fetch_news_corpus.py --target 2000 --out corpus/news.txt   # 约 4MB
python3 fetch_corpus.py      --target 2000 --out corpus/wiki.txt   # 维基
```

抓取时的清洗规则：**含数字/拉丁字母的句子整句丢弃**。因为过滤非汉字时
"6月5日" 会变成 "月日"，造出残缺句拖低分数。含 `丨` 的编辑署名行同理。

## 当前基线（libime 1.0.16，2000 句人民网新闻）

| 指标 | 实测 | AutoRime 参考（人民日报） |
|---|---|---|
| 完全准确率（句级） | 30.55% | 58.93% |
| 综合准确率（字级） | **85.79%** | 88.67% |
| 平均码长 | 3.099 键/字 | 3.08 |
| 延迟 P50 / P99 | ~26 / ~55 ms | — |

换语料带来的变化：

| 语料 | 句级 | 字级 |
|---|---|---|
| 维基百科 | 23.45% | 79.38% |
| 新闻（未清洗） | 25.05% | 84.66% |
| **新闻（清洗后）** | **30.55%** | **85.79%** |

剩余差距主要来自**句长**（本语料平均 19.1 字 vs 对照 9.0 字）和**词库规模**
（Debian 的 sc.dict 只有 6MB，对照用 370 万条）。
注意 20 字以上长句的字级已达 **88.76%**，与对照的 88.67% 持平——引擎本身不差。
详见 `PLAN-A.md` 第 9、10 节。

## 当前基线（libime 1.1.17 重跑，2026 数据）

在 openEuler 22.03 上源码编译 fcitx5 5.1.23 + libime **1.1.17**（gcc 13 工具链），
数据为 2026 年最新：`zh_CN.lm` **34,736,327 B**（`lm_sc.arpa-20260629`）、
`sc.dict` **4,528,345 B**（`dict-20260907`）。`libime_bench` 启动时把这两个字节数
打到 stderr，是「词库版本」的直接证据。

同一份 `corpus/news.txt` 2000 句：

| 指标 | 1.0.16 | 1.1.17 | 变化 |
|---|---|---|---|
| 完全准确率（句级） | 30.55% | **39.55%** | +9.0 pct |
| 综合准确率（字级） | 85.79% | **88.82%** | +3.0 pct |
| 平均码长 | 3.099 | 3.099 | — |
| 延迟 P50 / P99（整句一次喂完） | ~26 / ~55 ms | 58.28 / 107.94 ms | 跨机器不可比 |

字级 88.82% 越过 88% 阈值 → **Route A 成立**：差距主要来自词库版本，详见 `PLAN-A.md` §12。

```sh
# 依赖：gcc-toolset-13 + 自建 deps（boost / ECM / zstd / gettext 等）
cmake --build <fcitx5-build> --target install -j8     # fcitx5 5.1.23
cmake --build <libime-build> --target install -j8     # libime 1.1.17（自动下载并生成 LM/词典）
python3 bench/run_bench.py --corpus corpus/news.txt \
  --cli cpp/build/libime_bench \
  --cli-arg <prefix>/lib64/libime/zh_CN.lm \
  --cli-arg <prefix>/share/libime/sc.dict --cli-arg 5
```

> libime 把 LM 从 `sc.lm` 重命名安装为 `zh_CN.lm`，在 `lib64/libime/`（openEuler
> 因 libdir=lib64）；`sc.dict` 在 `share/libime/`。适配器默认搜索路径已补 openEuler
> 的 `lib64`。此外 openEuler 的 boost-devel 不带 CMake config，libime 顶层的
> `find_package(Boost ... CONFIG)` 需改为 `MODULE`。

## 换语言模型（LM）评测

词库不是瓶颈（§13，rime-ice 88.4 万条无增益）后，下一步是**换语言模型**。流水线在
`lm/`（训练 `train_lm.sh` + 诊断 `diagnose_vocab.py`），完整结果与根因见 `lm/README.md` 与 `PLAN-A.md` §14。

| 模型 | 句级 | 字级 | 体量 |
|---|---|---|---|
| 官方 `zh_CN.lm`（本机 conda-forge/gcc-15 复现） | **39.60%** | **88.82%** | 34.7 MB |
| 自训 `zh_CN_news.lm`（THUCNews 3-gram） | 34.20% | 88.29% | 121.4 MB |

首版自训 LM **负向**：n-gram 数虽 5.5× 官方，但语料太小（52.9M 词）且时效差
（2005–2011 → 评测是 2026 新闻），转移概率噪声/过时。诊断证实**词表覆盖反而更高**
（99.4% vs 官方 97.3%），退化纯在概率质量。下一步换现代大语料（≥数亿词次）。

## 逐键延迟评测（perkey）

`run_bench.py` 里的「延迟」是整句一次喂完的 round-trip 耗时（平均 19 字约 26ms），
跟真实输入法「每敲一键、引擎增量更新」不是一回事。为此在 `cpp/libime_bench.cpp`
加了 `perkey` 逐键模式，配合 `bench/latency_perkey.py` 量单键成本：

```sh
python3 latency_perkey.py --corpus corpus/news.txt --cli /path/to/libime_bench --limit 1000
```

| 指标 | 1.0.16（1000 句 / 59803 键） | 1.1.17（2000 句 / 118309 键） |
|---|---|---|
| 平均单键 | 1.15 ms | **0.98 ms** |
| P50 / P99 | 0.92 / 2.86 ms | **0.80 / 2.54 ms** |

结论：之前 ~26ms 是「整句一次喂完」的口径，拆到单键只有 1ms 级——
真实逐键输入的体感延迟远低于整句一次喂完。两者不可比，各测各的。

## 首词命中率评测

整句准确率测「整句一次上屏」，首词命中率测「想要的词在不在第一位、要不要翻页」，
后者体感更直接。`bench/first_word.py` 支持两个词源：

```sh
# jieba 新闻分词词源
python3 first_word.py --source jieba --corpus corpus/news.txt --cli /path/to/libime_bench
# rime-essay 八股文词表（词+词频；词表缺省自动下载到 corpus/essay.txt）
python3 first_word.py --source essay --cli /path/to/libime_bench
```

| 词源 | 1.0.16 top1/top5 | 1.1.17 top1/top5 | 说明 |
|---|---|---|---|
| 新闻分词（jieba） | 89.30% / 97.00% | **89.33% / 96.00%** | @300 词，持平 |
| essay 词表 | 74.28% / 95.18% | **95.80% / 99.90%** | @2000 词，大涨 |

> 取样口径：jieba 旧基线对应约 300 词；essay 旧 74.28% 是旧引擎+旧词库（2022）。
> 新引擎 essay 各词量下均明显更高（@500=98.00%、@2000=95.80%、@10000=89.66%）。

> **坑（已踩）**：essay 词表是繁体，必须先 OpenCC 繁转简再生成拼音，否则
> 「一個」的 gold 是繁体、引擎却输出简体「一个」，整词被误判为未命中
> （500 词从 88% 虚降到 51%）。`first_word.py` 已默认走 t2s。

两套新工具和主评测一样，用 `oracle`（≈100%）/ `echo`（≈0%）自检，改动前后各跑一次即可回归。

## ✅ 已完成：libime 新版本基线重跑

原计划的 libime 1.1.5 基线已落地——本机 openEuler 22.03 无容器运行时，改为
**源码编译 libime 1.1.17**（比 1.1.5 更新），词库/语言模型为 2026 年数据。
结果见上「当前基线（libime 1.1.17 重跑）」：句级 30.55%→**39.55%**、
字级 85.79%→**88.82%**，**Route A 成立**（差距主要在词库版本）。
备选 docker 路径仍在 `docker/Dockerfile.noble`：

```sh
docker build -f docker/Dockerfile.noble -t pinyin-bench-1.1.5 .
docker run --rm -v "$PWD/bench":/bench -w /bench pinyin-bench-1.1.5 bash -c \
  "python3 run_bench.py --corpus corpus/news.txt --cli /src/build/libime_bench"
```

`libime_bench` 启动时会往 stderr 打印 `lm`/`dict` 路径与字节数——对比这一行
即可确认 sc.dict 规模有没有变。详见 `PLAN-A.md` 第 12 节。

## 容器构建踩坑记录

libime 在 Debian 12 上的路径全是"非标准"的，第一次构建会连撞 6 个错误，都记在 `docker/Dockerfile` 里了：

| 坑 | 现象 | 解法 |
|---|---|---|
| Docker Hub 拉不动 | `auth.docker.io` TLS 超时 | `docker build --build-arg BASE_IMAGE=<本地 Debian 镜像>` |
| 没有 `make` | cmake 报 `CMAKE_MAKE_PROGRAM is not set` | 干脆不用 cmake，直接 g++ |
| 头文件不在 `/usr/include` | `libime/core/lattice.h: No such file` | 实际在 `/usr/include/LibIME`，加 `-I` |
| core 头文件缺失 | `historybigram.h` 找不到 | `libimepinyin-dev` 不带 core 头，补装 `libimecore-dev` |
| Boost 头文件缺失 | `boost/range/adaptor/...` | 补装 `libboost-dev` |
| fcitx-utils 头缺失 | `fcitx-utils/macros.h` | 补装 `libfcitx5utils-dev`，路径 `/usr/include/Fcitx5/Utils` |
| 库名大小写 | `cannot find -limepinyin` | 真名是 **`libIMEPinyin` / `libIMECore`**（IME 大写） |
| 构造函数不接受 `std::string` | 重载匹配失败 | `UserLanguageModel(const char*)`、`dict->load(idx, const char*, fmt)` |
| 语言模型文件名 | 找不到 `sc.lm` | Debian 上叫 **`zh_CN.lm`**，在 `/usr/lib/<triplet>/libime/` |

## Route A：更大词典复测（无增益）

换 rime-ice（雾凇拼音，LGPL-3.0）`base`+`ext`+`8105` 去重后 **884,332 条**
（sc.dict 的 2.94 倍），`convert_rimeice.py` 转成 libime 二进制，LM `zh_CN.lm` 不变：

| 指标（news.txt 2000 句） | sc.dict 300,471 条 | rime-ice 884,332 条 |
|---|---|---|
| 句级 / 字级准确率 | 39.55% / 88.82% | 39.45% / 88.84% |
| 逐键延迟 avg / P50 / P99（ms） | 0.98 / 0.80 / 2.54 | 0.62 / 0.55 / 1.45 |
| 首词 essay top1 / top5 | 95.80% / 99.90% | 95.65% / 99.90% |
| 首词 jieba top1 / top5 | 80.40% / 93.10% | 80.25% / 93.00% |

结论：词库规模不是瓶颈，准确率提升来自 LM（详见 PLAN-A §12/§13）。
转换必须按「词内读音归一」给 cost（log 概率），全局词频留给 LM——见 `convert_rimeice.py`。

## 已知限制

- 维基语料偏书面、专有名词多，和日常聊天有分布差异；后续应补新闻 / 口语 / 技术三类
- 首词命中率目前只在「完美全拼、无模糊音、无用户词库」条件下测，未覆盖模糊音/简拼场景
- 评测不启用模糊音，也不加载用户词库——保证结果可复现

---

## 真实产品管线评测（v0.9.177 新增，替代 `run_bench.py` 做发布判断）

`run_bench.py` 测的是 `libime_bench`（一次整句、无 boost/切分/纠错），**不是用户实际用的管线**。
`eval.py` 只测 `pinyin_ime_cli --batch --top1`，即真实 CLI 的首选输出。

```sh
# 语料生成（一次性，需要 pypinyin；产物已入库，正常不需要重跑）
python3 bench/make_holdout.py --per-domain 300 --seed 42

# 零泄漏复核（CI 每次跑）
python3 bench/check_leakage.py

# 指标/门禁逻辑自检（不需要编译产物）
python3 bench/eval.py --selftest

# 真实评测（Linux，已编译 CLI）
python3 bench/eval.py --engine cli \
    --cli cpp/build/pinyin_ime_cli \
    --lm /usr/lib/x86_64-linux-gnu/libime/zh_CN.lm \
    --dict /usr/share/libime/sc.dict \
    --out bench/results/$(cat VERSION)

# 与冻结基线比对，回退超 1.0pp(句级)/0.5pp(字级) 即退出码 2
python3 bench/eval.py --engine cli ... --baseline bench/baseline.json
```

语料约束（由 `leakcheck.py` 判定，`make_holdout.py` 生成时执行同一套规则）：

- 与 `abbr_presets.h` 的 390 条预设**零交集**（拼音键 → 答案不得直接命中）
- 与 `cpp/*.h`、`cpp/*.cpp` 里 1982 条中文字符串字面量（模板/联想/长句预测）**零包含关系**
- 与 `cpp/eval_corpus.txt`、`cpp/eval_sentences.txt` 两份旧语料**零重叠**
- 纯汉字、6–40 字、跨域拼音与文本均不重复

已知局限（写进 `bench/holdout/manifest.json`）：未对 LM 训练语料去重，多音字按 pypinyin 默认读音。
因此该语料只用于**版本间回归对比**，不能对外宣称绝对准确率。

## 候选生成性能基线（perf）

`npm run bench:perf` 不再核对候选文本，而是测常驻生产 CLI 的候选生成耗时：
预热 20 条丢弃，测量 200 条，输出 P50/P95/P99/mean（ms），并追加
`bench/perf-history.tsv`（时间戳 + 版本 + mode + 四值）。用例在 `bench/perf/cases.txt`。

```sh
npm run --silent bench:perf
PINYIN_IME_CLI=/path/to/pinyin_ime_cli npm run --silent bench:perf
```

fcitx5 addon 的入口依赖桌面/UI 事件循环，无头环境不能直接调；这里用与 addon
共用 libime 候选路径的 CLI 作为最接近 API。计时含本机管道 IPC，绝对值偏保守，
适合同机版本间相对比较，不要和 addon 内部 per-key 延迟直接横比。

### 纯引擎对比（core）

```sh
cd /path/to/pinyin-ime
/path/to/pinyin_ime_cli --bench-loop 200
```

`--bench-loop N` 在同进程内预热 20 条后循环 N 次 `type()+candidates()`，
只对这两次调用计时，输出 `PERF(CORE)` 并追加同一份历史（`mode=core`）。
`bench:perf` 的常驻 CLI 行模式记为 `mode=ipc`，两者可直接对比：

| mode | 含义 | 计时范围 |
|---|---|---|
| `core` | 纯引擎候选生成 | `ctx.type()` + `ctx.candidates()` |
| `ipc` | 常驻 CLI 行模式 | 含 stdin/stdout 管道与行模式后处理 |

`bench/perf-history.tsv` v0.9.403 起为 19 列，**v0.9.411 起为 20 列**：`timestamp/version/mode/p50_ms/p95_ms/p99_ms/mean_ms/env/thr_ms/margin_pct/cpu_model/cpu_cores/host_name/host/load1/gate/judge/data/run_id/run_attempt`；
旧 6/7/10/13/15/16/17 列行自动补空，保持可读。`host` 为 `<cpu model>|<nproc>|<MemTotal>` 宿主指纹，`load1` 为门禁开始时的 1 分钟负载。gate 行 `mode=decode-gate`，`env=local|ci`。
第 16 列 `gate` 三值：`ok`（门禁通过）、`fail`（门禁失败，**留痕但不参与基线**）、`unknown`（旧行/无状态）。v0.9.370 起失败行也落盘（`gate-stable.sh` 与 `gate-decode.js` 两侧都写，`PINYIN_IME_HISTORY_FAIL=0` 回旧行为），选样侧 `gate-threshold.py`/`filter_perf_history.py` 一律按 `gate_fail` 剔除——留痕是给回放和排查用的，不是给阈值用的；趋势表仍只收通过行。**读第 16 列必须按 tab 切分**：CPU 型号与 host 列本身带空格，用默认空白分隔会把一行折成 25 段、`$16` 取到核数而非 `gate`（v0.9.372 修的正是这个坑）。开工快照看 `GATE STATUS HISTORY | ... kept N | fail N | gate-drop N ...`（`fail` 是原始失败行数，`gate-drop` 是因 gate 列被剔的可用样本数）。
第 18 列 `data`（v0.9.389）三值：`host`（CLI 自解析数据，wrapper 未 pin）、`chroot`（wrapper 把 chroot 的 `zh_CN.lm`/`sc.dict` 作位置参数 pin 给 CLI）、`unknown`（0.9.388 及以前的行，无从追溯；读侧按 `host` 家族处理）。**为什么要这一列**：同一份代码只换 libime 数据，10 次门禁 p95 差 3.6~9.6%、快测 p50 差 10.9~15.9%，与 15% 的 ratio 容差同量级，实测能把 `ratio 1.153/1.174` 的红翻成 `1.077/1.061` 的绿；行里没有这一列，事后无法分辨某批基线站哪套数据。写侧 `gate-stable.sh`/`gate-decode.js` 归一 `PINYIN_IME_GATE_DATA`（`host|default|空`→`host`、`chroot`→`chroot`，其它值直接失败）；选样侧 `gate-threshold.py --data host|chroot`（默认 `host`，`unknown` 归 `host`）保证两套数据不混进同一个中位数；`filter_perf_history.py --data host|chroot` 可单独筛，开工快照 `GATE STATUS HISTORY | ... | data host N chroot M unknown K` 直接把口径摆出来。

第 19 列 `run_id`（v0.9.403）：CI 写 `GITHUB_RUN_ID` 的纯数字，本机写 `-`；旧 18 列表头/行读入时自动补 `-`。**为什么要这一列**：`build-eval` 一次 run 会跑 4 条门禁样本，`gate-run-audit.py` 原按「版本不变 + 相邻 ≤600s」猜 run 边界，机器慢时会拆成假 run、连续两个 run 又可能并成一个；有 run_id 后可精确聚合，也能和 `perf-calib-<run_id>-a<attempt>.tsv` 按 `(run_id, attempt)` 对齐。`run_id=-` 的行仍走旧启发式，兼容本机历史。第 20 列 `run_attempt`（v0.9.411）：CI 写 `GITHUB_RUN_ATTEMPT` 正整数（通常 1，gh run rerun 为 2），本机/旧行写 `-`；`merge-history.sh` 的防重键是 `(run_id, run_attempt)`，旧 19 列 artifact 无 attempt 仍按 run_id 拒绝，20 列 artifact 才允许 a1/a2 并存。
`filter_perf_history.py` / `merge-history.sh` 同时接受 18/19/20 列表头，输出统一 20 列。

`bench/calib/`（v0.9.404）存 CI 上传的 `perf-calib-<run>-a<attempt>.tsv`（v0.9.412 起 16 列：`timestamp/cli_version/phase/run_id/run_attempt/host_name/cpu_model/cores/reps/loop/total_med_ms/total_min_ms/total_max_ms/cv_pct/type_med_ms/cand_med_ms`，每个 attempt 两行 `pre`/`post`；旧 15 列 `perf-calib-<run>.tsv` 仍兼容，attempt 记 `-`）。**为什么要入库**：探针值此前只停在 Actions 页面，想算「这次 run 的 gate p95 和机器快慢的比例」就得手工下载；现在 `scripts/pull-ci-calib.sh --runs <id>` / `--limit N` 一条命令取数（幂等、`--dry-run`、坏 schema 判失败），`scripts/gate-calib-join.py` 按 `(run_id, run_attempt)`（无 id 时按 `host_name+cpu_model` 且落在 PRE/POST 时间窗、只配旧 attempt=`-` 块）把同 run 的 4 条 gate 行配对，输出 `coef = p95中位/探针`、折算 `adjusted = p95×参考探针/探针`、`CALIB JOIN PAIR` 同机残差与 `--d-thr` 下的 D 判定。**读法**：`coef` 在同一台机器上很稳（7763 相邻两次 run p95 +16.1%、探针 +16.3%，残差 -0.2pp），跨实例有反例（C 低 7~8%），所以它只回答「这次慢是不是机器慢」，不替 ratio 阈值下结论；`adjusted` 用参考探针（默认配对 run 的探针中位）折算，跨机型比较前先看 `coef_spread`。

`data_seed`（v0.9.390，`bench/perf/thresholds.json`，默认 `host`）：某个口径的桶**一条可用样本都没有**时，阈值从哪来。设 `host` 时 `--data chroot` 会借同 env 的 host 基线起步（level 记 `seed-host`/`seed-cpu-group`，stderr 打 `GATE DATA SEED | env … | bucket none | borrow … | thr …`），设 `off` 回到 0.9.389 的行为（直接落 env abs）。**为什么必须有个起步口径**：chroot 桶为空时落 `local_abs_ms 3.3`，而 chroot 实测 p95 3.31~3.44 本就高于它 → 首跑判红 → fail 行不进基线 → 桶永远是空的，pin 参考数据就成了永久自锁。方向只允许 chroot←host：参考数据实测快 3.6~9.6%，借宿主口径只会偏宽松；反方向（host←chroot）会把阈值偷偷收紧，代码里直接禁止。`--spread/--risk` 在 seed 状态下报的是**被借的那批 host 样本**，不是 0 条——首跑最需要知道的恰恰是「借来的基线有多散」。快照侧 `PINYIN_IME_GATE_DATA=chroot bash scripts/gate-status.sh` 会按 chroot 口径选基线并打印 `data chroot | data-seed host`。

第 17 列 `judge`（v0.9.374）四值：`ratio`（阈值由 `baseline × ratio_factor` 得出）、`relative`（旧 relative 模式）、`abs`（阈值落到 env abs，如 4.0ms）、`unknown`（0.9.370–0.9.373 的旧行，未记录判定方式）。**为什么要这一列**：`gate-backtest.py` 要把历史逐条重判，但它只能模拟 ratio 阈值；把一条当时用 `abs 4.0` 判过的行（p95 3.9）拿去套 ratio 阈值（3.5），就会凭空造出 `fail`——全表 105 条可用样本里实测有 4 条属此类。现在回放只判 `ratio`/`relative`/旧 `unknown` 行，`abs` 行只当基线样本；表头会打 `GATE BACKTEST JUDGE | usable N | ratio … | abs … | unknown … | skip-abs N` 先把这件事说清。开工快照的 `ratio N` 是 kept 里 ratio 判过的行数，也就是「ratio 门禁真被验证过几次」的证据量（abs 行不能拿来验 ratio 口径）。写列的是两侧写入方：`gate-stable.sh` 写 `$GATE_MODE`，`gate-decode.sh --fast` 经 `PINYIN_IME_GATE_JUDGE_MODE` 透传给 `gate-decode.js`（直接 `npm run gate:decode` 默认 `abs`）。

`python3 scripts/gate-backtest.py --modes [--env local|ci|all]`（v0.9.382）按 env 重放整张表，并排三读法：`MODE recorded`（直接用第 9 列 `thr_ms`，当次真值）、`MODE abs`（该 env 的 abs 阈值全量判，即 B 方案反事实）、`MODE counterf`（复算 host→group→abs 基线，**只做对照**，行尾写明「非当时真相」）。`DIFF` 行在 `recorded` 覆盖的行上给 `saved-by-abs` / `added-by-abs` 两数——放宽口径必须同时看这两列。基线键是 `CPU|核数|host_name`，且只取同 env 样本；`--modes` 不能与 `--all-groups/--first-run/--cpu` 混用。

`bench/perf-trend.tsv` 是本机稳定门禁的趋势汇总，只收 `path=full`、10 次采样的中位行；v0.9.383 起判定方式不再限定 `relative + thr=4.0`（ratio 成为默认后那条门槛让表静默停写 77h），而是记**当次真实 thr 与 judge**，与 CI 表同义——同表并存多个 `thr_ms`，跨行汇总必须先按 `thr_ms` 分组；v0.9.380 起为 18 列、**v0.9.391 起为 19 列**：`version/timestamp/env/host_cpu/cores/host_name/load1/thr_ms/p50_ms/p95_min_ms/p95_median_ms/p95_max_ms/cv_pct/margin_pct/runs/source/over_thr/judge/data`（v0.9.356 前第 17 列叫 `over_cap`；`judge` 记录该行按 `ratio`/`relative`/`abs` 哪条规则判的，16/17/18 列旧行迁移补 `unknown`；第 19 列 `data` 与 history 第 18 列同义，`unknown` 读侧归 `host` 家族）。**为什么要这一列**：0.9.390 让 chroot 首跑能借宿主基线起步，chroot 行的 `thr_ms` 是「借来的宿主基线 ×1.15」，与 host 行同列不同义；不记口径就只能靠 `thr` 数字猜，`--drift` 按利用率（`p95_median/thr`）比会把「换了一套更快的数据」读成「快 10~15%」，与 0.9.384 修掉的 `abs/ratio` 混比是同一类假信号。`--drift` 的分组键因此是 `env+机型+核数+judge+data`，`TREND DRIFT` 行尾自带 `data host|chroot`，开工快照的 `GATE STATUS DRIFT` 每段也跟着打 `data`。`over_thr` 是 `p95 > thr_ms` 的次数；v0.9.338 起 `gate-stable.sh` 在本机 `full/10 次` 且 `scripts/trend_policy.py:local_trend_eligible` 放行时自动调用 `scripts/perf_trend.py` 追加（`thr > trend_thr_ms` 的行不进表）；`PINYIN_IME_TREND_RECORD=0` 关闭。v0.9.381 起 `python3 scripts/perf_trend.py --status --trend bench/perf-trend.tsv` 打印 `TREND STATUS | rows 8 | last <ts> | version <v> | judge <j> | source <s> | age_h 73.6`，`gate-status.sh` 用它在 `GATE STATUS TREND` 行给出 `state ok|stale:local|stale:ci`（阈值 `PINYIN_IME_TREND_STALE_H`，默认 72h）——停写 20 多个 run 而 CI 全绿那次，就是靠行数看不出表已经死了。3 次 fast-pass、单次快测和阈值实验行不写入，原始逐次采样仍放 `bench/perf-runs/`。v0.9.384 起 `perf_trend.py --drift [--window 5] [--drift-tol 3.0] [--cpu 机型]` 是该表的第一个分析型消费方：按 `env+host_cpu+cores+judge` 分组，只比**利用率** `p95_median_ms / thr_ms`（thr 已含该宿主该口径的基线），末行对前 window 行中位给 `delta` 与 `state flat|up|down|unknown`；`judge=unknown` 的旧行一律不参与（abs 的 thr 不随基线走，混比必出假信号）。v0.9.417 起 `--drift` 对可识别的 CI source `ci-run <run>`/`ci-run <run> a<N>` 做跨 attempt 去重：同一 run 只留最高 attempt（旧无 attempt 视为 0），避免同一次提交在漂移窗口被计两次；本机 `run <stem>` 与不可解析 source 不动，只有发生去重才在行尾输出 `dedupe N`。v0.9.385 起 `--drift` 的 unknown 原因带 ascii 字段 `reason empty|no-rows|no-judge|few|-`（中文解释在行尾 `note`），并接进 `gate-status.sh` 的 `GATE STATUS DRIFT` 行：`local n 1 state unknown reason few | ci n 6 state flat delta +0.0% last 0.868`，两侧各一段、`tol`/`window` 收在行尾；只报不判定，READY 仅在本机 `state up` 时加一句提示。v0.9.352 起诊断输出写作 `over-thr`、`GATE TAIL ... thr`，表示超过当次门禁阈值，不是 `4.0ms` 硬 cap；趋势列名自 v0.9.356 起为 `over_thr`，读入旧表头会就地迁移；仍按 `over_cap` 取列的外部消费方用 `perf_trend.py --export-legacy --out <file>` 导出旧表头副本（行内容不变）。
`bench/perf-trend-ci.tsv` 是 CI 趋势表，列与本机表相同（v0.9.391 起 19 列，含 `over_thr`/`judge`/`data`；旧文件末列 `over_cap`/缺 `judge`/缺 `data` 读入自动迁移），只收 `env=ci`、`runs>=3` 的行，判定模式为 `ratio`/`relative`/`abs` 都记录（v0.9.380 前准入门槛只认后两者，ratio 成默认后 CI 表因此停更）；v0.9.339 起 CI 门禁自动追加，workflow 从 v0.9.416 起导出 `perf-trend-ci-<run>-a<attempt>.tsv`，`source` 写 `ci-run <run> a<attempt>`；`history-sync.sh` 列出并逐份合并同 run 的 a1/a2（旧单份 `perf-trend-ci-<run>.tsv` 仍兼容），`perf_trend.py --merge` 校验去重后合并。CI 实际可能是 3 次 fast-pass，也可能前 3 次未全 `<80%` 而补到 10 次 full；两种都写 CI 表，用 `runs` 列区分，不与本机 10 次稳定中位混表。旧 16 列 artifact 仍可由 `--merge` 接收，末列补 `-`；需要旧列名的下游可用 `--export-legacy` 导出。


### 分段热点（v0.9.294）

`--bench-loop N` 还会输出：

```text
PERF(SPLIT): type p50 ... | candidates p50 ... | ratio ...
PERF(SPLIT-P): type p95 ... p99 ... | candidates p95 ... p99 ...
PERF(TYPE2): first p50 ... | middle p50 ... | last p50 ... | last-share ...%
PERF(SPLIT2): fetch p50 ... | convert p50 ... | sort p50 ... | dedup p50 ... | cursor p50 ...ms
PERF(SPLIT2-PCT): fetch ...% | convert ...% | sort ...% | dedup ...% | cursor ...%
```

`ratio = candidates_p50 / (type_p50 + candidates_p50)`。`middle` 是每条用例除首、末键外所有 `ctx.type()` 的合计；逐键均值约为 `middle / (字母数 - 2)`。


### 一次性解码 A/B（v0.9.295）

```sh
/path/to/pinyin_ime_cli --bench-loop 200 --decode-ab
```

同进程对比逐键 `ctx.type()` 与整串 `ctx.type(q)`，输出 `DECODE-AB`、`DECODE-AB-P`、`DECODE-DIFF`。v0.9.300 起行模式默认已切整串；`DECODE-DIFF` 统计 top1/候选列表/preedit/光标差异，任一非 0 都说明 batch 不能直接替换 legacy 逐键。


### 整句注入 A/B（v0.9.296）

```sh
/path/to/pinyin_ime_cli --inject-ab
```

读取 `bench/perf/inject-cases.txt` 的 20 句真实拼音，每句 10 轮共 200 次，对比行模式/`--batch` 的整串 batch 与旧逐键路径，输出 `BATCH-ON-PATH`、`BATCH-ON-PATH-P`、`BATCH-ON-PATH-DIFF`。只适用于整串已知的注入/批量评测，不适用于 addon 按键中间态。


### decode 门禁（v0.9.297）

```sh
npm run --silent gate:decode            # 默认稳定：预热 1 + 10 次 + 中位数
npm run --silent gate:decode -- --fast  # 单次自查
```

缩减版 `--inject-ab 10`，10 句 × 10 轮 = 100 次 A/B；断言 `delta <= -85%` 且 mismatch/top1/list/preedit/cursor 全 0。默认稳定模式本地约 55s；`--fast` 约 3–4s。CI 在单测之后执行，命令不变、自动走稳定模式。


### 绝对阈值（v0.9.298）

### 稳定测量（v0.9.305）

单次 gate p95 受调度迁移/背景负载影响；需要趋势判断时用：

```sh
GATE_SAMPLES=20 GATE_STABLE_WARMUP=1 GATE_STABLE_CPU=1 npm run --silent gate:stable
```

默认预热 1 次、`taskset -c 1` 固定单核；v0.9.307 起自适应；v0.9.335 起先采 3 次，只有全 `<80% thr` 才走 `fast-pass`，其余一律补到 10 次取中位 `full`，不再用 3 个样本的“≥2 次超阈值”early-fail。v0.9.308 起阈值 portable：`perf-history.tsv` 15 列（新增 `cpu_model`/`cpu_cores`/`host_name`/`host`/`load1`），同宿主类别最近 10 条 p95 中位 ×1.25、向上取 0.1ms、硬封顶 4.0ms；同宿主不足 3 条先用同 env 最近宿主 bootstrap，仍不足才回绝对阈值，绝对回退也受 4.0 硬顶。输出 `GATE ADAPTIVE | path ... | runs ... | p95 ... | saved ...`、`GATE STABLE | path ... | mode relative|abs | ...` 与 `GATE PORTABLE | col-added 3 | host-key y|n | gate-mode ... | local-margin ... | ci-margin ...`。容器内 `/proc/sys/vm/drop_caches` 只读时不强行清缓存。

v0.9.298 曾用 incremental p50 ≤30ms；v0.9.300 收到 3.8ms；v0.9.301 按 3 次 CI p95 最大值 3.851×1.3 改为 **5.1ms**；v0.9.303 拆成环境变量 `PINYIN_IME_DECODE_ABS_INC_MS`：本地默认 **3.3ms**（本地 p95 2.502×1.3），CI 显式覆盖 **5.1ms**；v0.9.304 加余量带：`margin=(thr-p95)/thr`，≥10% ok、3%–10% warn、<3% near、p95>thr fail，warn/near 提示重测基线。内置 batch 5ms / fast 50ms 的“双慢”样本必须被挡。输出 `GATE MARGIN | thr ... | p95 ... | margin ...% | state ... | history y`；v0.9.351–v0.9.369 期间 gate fail 不写 history（`history skip-fail`），**v0.9.370 起改为写 `gate=fail` 留痕、由选样侧剔除**（`PINYIN_IME_HISTORY_FAIL=0` 回 `skip-fail`），`gate-repeat` 任一次失败只回滚本 run 新增的**非 fail 行**（`gate=fail` 留痕保留，v0.9.372 起）。


### 增量解码分段（v0.9.299）

`--inject-ab N` 的 legacy 逐键分支会额外输出 `DECODE SPLIT` 与 `DECODE SPLIT-P95`：engine（逐键 type）、candidates（候选构建）、preedit（preedit/光标）。20 句 × 10 轮实测 engine 22.737ms、candidates 0.104ms、preedit 0.007ms，engine 占约 99.5%。该数据是 v0.9.299 定位依据，v0.9.300 已切整串 fast path。


### 整串重解码 fast path（v0.9.300）

CLI 行模式 `--incremental` 与默认路径都走整串一次 `type_pinyin_whole()`；`--inject-ab` 的 `prev` 仅保留 legacy 逐键基线。新增 `DECODE FASTPATH`：20 句 × 10 轮实测 p50 1.811ms / p95 2.470ms、delta -91.7%、diff 0；门禁阈值 v0.9.301 起为 5.1ms（3 次 CI p95 max×1.3）。
