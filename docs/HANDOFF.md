# HANDOFF — pinyin-ime

- 交接时间：2026-12-08 14:45（Asia/Shanghai）
- 仓库：`/home/user/code/pinyin-ime`
- 当前版本：`0.9.352`
- 分支：`main`
- 编写时 HEAD：`436631f docs: 记录 0.9.352 CI 全绿 [skip ci]`（本文件提交后 HEAD 会前进一位）
- 对应源码提交：`df90e98 fix: 门禁诊断区分 thr 与 4.0ms cap`
- 工作区：clean
- CI：[run 47999640059](https://github.com/pixian5/pinyin-ime/actions/runs/47999640059)，attempt 2 最终 **Success**

本文是接手入口；详细变更只看 `docs/` 对应日期文档，不要把本文当成完整历史。

## 1. 当前版本与状态

| 项 | 当前值 |
|---|---|
| 源码版本 | `0.9.352` |
| 当前 history | **108** 行 |
| 严格过滤后 | **65** 条 |
| `perf-trend.tsv` | **8** 行 |
| 当前宿主 | `vefaas-y76cswiu-qkin53ynct-dcbql3o55nnon2gguaf0-sandbox` |
| 当前宿主样本 | **0** 条 |
| 当前门禁实测 | `3.3ms / abs / local_n 0 / match none` |
| 硬 cap | `4.0ms` |
| relative guard | `3.9ms` |
| 旧宿主已记录阈值 | `relative 3.9 / same / local_n 3`（`vefaas-llu7ntyk-...` 的 3 条） |

**关键注意**：README / 0.9.352 发布说明里的 `relative 3.9 / same / local_n 3` 是上一个宿主 `vefaas-llu7ntyk-...` 的记录。交接时宿主已经换成 `vefaas-y76cswiu-...`，同宿主 history 为 0，门禁当前实际回退 `abs 3.3`，不是 3.9。不能把旧宿主的 3.9 直接套到新宿主。

当前 history 严格过滤统计：

```text
PERF_FILTER OK | input 108 | kept 65 | dropped 43 | versions 25
DROP host_missing 30 / margin_negative 3 / mode 7 / thr_over_cap 3
```

## 2. 未完成项

### P0：给当前宿主补 3 条 bootstrap

当前宿主 `vefaas-y76cswiu-...` 为 0 条，门禁走 `abs 3.3`。要恢复同宿主 `relative`，先补至少 3 条有效样本；补样前不要改阈值算法，也不要跨宿主借样本。

```bash
cd /home/user/code/pinyin-ime
cp bench/perf-history.tsv /tmp/perf-history-before-bootstrap.tsv

GATE_REPEATS=3 GATE_SAMPLES=10 GATE_STABLE_WARMUP=1 GATE_STABLE_CPU=1 \
PINYIN_IME_TREND_RECORD=0 \
PINYIN_IME_CLI=/tmp/pinyin_ime_cli_0349.sh \
PINYIN_IME_LM=/home/user/chroots/noble24/usr/share/libime/zh_CN.lm \
PINYIN_IME_DICT=/home/user/chroots/noble24/usr/share/libime/sc.dict \
bash scripts/gate-repeat.sh
```

- 只有 `gate ok` 的汇总行会落 history；任一次 fail，`gate-repeat.sh` 会整 run 回滚。
- 三条样本后按新宿主样本中位数 ×1.25 计算；若 p95 接近上一宿主的 3.29ms，raw 4.112 会被 guard 截到 3.9。**不要预设 3.9，必须看实测**；若新宿主更慢，仍受 4.0 cap 约束。
- 补完必须重新看 `git diff bench/perf-history.tsv`，不要把验证用的临时行提交。
- 补样前先确认 `/tmp/pinyin_ime_cli_0349.sh` 存在；该文件是临时 wrapper，云主机重启/换实例后会消失，重建方法见第 5 节。

### P0：`PINYIN_IME_GATE_HISTORY=0` 不能完全阻止写 history

`gate-stable.sh` 的子采样会遵守 `PINYIN_IME_GATE_HISTORY=0`，但汇总行仍可能在 `gate ok` 时追加。0.9.352 验证新诊断文案时就误写过 1 行，随后已删除。当前若要“只看输出不落盘”，不要直接跑 `gate-stable.sh`；先备份 history，或使用临时仓库副本，跑完按时间戳删除本 run 的行。这是一个已知的小坑，尚未修。

### P1：旧 history 没有 gate 状态

`sample_usable()` 只能识别负 margin、超 cap、margin 不一致等可推导坏行；旧 15 列 history 里“margin 为正、但实际 rc/相对差异失败”的行无法回溯识别。新增第 16 列 `gate` 或独立 fail 表仍是评估项，未实施。

### P1：趋势列仍叫 `over_cap`

0.9.352 只改了诊断文案：`GATE STABLE` / `GATE TAIL` / `TREND RECORDED` 用 `over-thr`，含义是 `p95 > 当前 thr`。趋势表第 17 列仍是 `over_cap`，`perf_trend.py --over-cap` 仍是历史参数名。改列名要迁移 `perf-trend.tsv`、`perf-trend-ci.tsv`、CI 取列、历史表头和所有消费方，不能顺手改。

### P1：本机 CLI 仍是 0.9.349

chroot 里的 `pinyin_ime_cli` 是 `0.9.349`，而源码/快照是 `0.9.352`。门禁工具验证可以用 0.9.349；`bench snapshot`、addon 真实上屏和完整产品验收必须重建 0.9.352 后再跑。不要用 0.9.349 去跑 0.9.352 的 snapshot 后误判失败。

### P1：CI `addon-acceptance` 曾首轮失败

0.9.352 的 CI attempt 1 只有 `addon-acceptance` 的 `Run addon phrase acceptance` 退出 1；单独重跑该 job 后 attempt 2 通过，其余 job 首轮全绿。根因未定位，暂按环境/真实上屏 flake 处理。若再出现，先看该 job 的失败 phrase，再决定是否重跑，不要直接改测试断言。

### P2：外部日志消费方可能仍找 `over-cap`

仓库内已检查，没有按旧 `GATE ... over-cap` 解析的入口；外部看板/检索若依赖旧字符串，需要更新为 `over-thr`。这属于消费方迁移，不要为了兼容把诊断文案改回去。

## 3. 已否决方案

| 方案 | 结论与原因 |
|---|---|
| 放宽 `4.0ms` 硬 cap | 否决。cap 是审计边界，不能用“当前机器慢”换通过率。 |
| 伪造/补造 history 样本 | 否决。只能真实采样；坏样本、失败样本不能进阈值窗口。 |
| guard 直接取 `3.8ms` | 否决。0.9.350 取 3.9 是为了先保持当时判定不变，只阻止上漂到 4.0；3.8 是另一项收紧决策。 |
| 现在改成分位阈值（p90/p95） | 暂缓。旧宿主 10 窗 p50–p99 算出来都四舍五入到 3.9，换分位没有实际变化；当前新宿主又没有样本。先补样，若要分位口径再单独加 `relative_quantile`，不能默默替换 median。 |
| 跨宿主借 `same-key` / `latest` 样本 | 否决。0.9.349 起阈值 key 必须含 `host_name`，跨宿主会污染窗口。 |
| 失败样本继续写 history | 否决。0.9.351 已改为只有 `gate ok` 才写，`gate-repeat` 失败整 run 回滚。 |
| 只回滚失败的那一行 | 否决。一个 run 内前半通过、后半失败的行仍会抬高下一次阈值，必须整 run 回滚。 |
| 把趋势列 `over_cap` 直接改名 `over_thr` | 暂缓。17 列 schema 和 CI 消费方都要迁移，0.9.352 只改诊断文案。 |
| 把 `over-thr` 当成“超过 4.0 cap” | 否决。`over-thr` 是超过当次阈值；实际超 4.0 的样本要单独看 `p95 > 4.0`。 |
| 复用旧 CI `5.1ms` 阈值 | 否决。0.9.348 已统一为 `ci_abs_ms=4.0`；旧 5.1 是历史口径。 |
| 现在加 history 第 16 列 gate 状态 | 暂缓。需要迁移旧 15 列行、过滤脚本和消费方，当前先用 `sample_usable()` 兜底。 |

## 4. 关键路径

| 路径 | 作用 |
|---|---|
| `scripts/gate-threshold.py` | 按 `CPU\|核数\|host_name` 选窗口，算 `median(p95)×1.25`，再受 guard/cap 约束；含 `sample_usable()` |
| `scripts/gate-stable.sh` | 稳定门禁：预热 + 多次采样、诊断输出、只在 gate ok 时追加 history |
| `scripts/gate-repeat.sh` | 同宿重复门禁；启动备份 history，失败整 run 回滚 |
| `scripts/gate-decode.sh` | 快速门禁入口，`--fast` 传 guard；单次采样由 JS 写 history |
| `bench/perf/gate-decode.js` | 单次 decode 采样与 `appendHistory()`；失败不写 |
| `scripts/perf_thresholds.py` | 统一阈值配置读取/校验；输出 shell 变量 |
| `bench/perf/thresholds.json` | `local_abs 3.3 / ci_abs 4.0 / cap 4.0 / guard 3.9 / factor 1.25 / min_samples 3` |
| `scripts/filter_perf_history.py` | history 严格过滤；当前 108→65 |
| `scripts/perf_trend.py` | 17 列趋势写入/合并；诊断输出 `over-thr`，列名仍 `over_cap` |
| `bench/perf-history.tsv` | 15 列门禁历史；当前 108 行 |
| `bench/perf-trend.tsv` | 本机趋势；当前 8 行 |
| `bench/perf-trend-ci.tsv` | CI 趋势表；17 列 |
| `bench/perf-runs/` | 每次采样的逐样本文件，排查超阈值的原始来源 |
| `scripts/ci_static.sh` | 静态回归：版本镜像、docs 索引、门禁文案、配置/测试检查 |
| `VERSION` / `README.md` / `CHANGELOG.md` / `packaging/pinyin-ime.spec` / `bench/snapshots/cli_expected.tsv` | 版本镜像；发版时同步 |
| `.github/workflows/ci.yml` | GitHub Actions：build-eval、package、addon、install、usability 等 |
| `docs/20261208-1404-诊断文案-豆包.md` | 0.9.352 改动详情 |
| `docs/20261208-1404-当前开发进度-豆包.md` | 0.9.352 进度 |
| `docs/20261208-1404-下一步待实现-豆包.md` | 0.9.352 后续项 |
| `docs/20261208-1337-补宿主样本-豆包.md` | 上一个宿主补样方法/结果 |
| `docs/HANDOFF.md` | 本文 |

## 5. 环境依赖

### 基础

- Linux x86_64（当前云主机）；Python **3.12.11**、Node **v22.23.4**、Bash/coreutils/awk/grep。
- 远端：`origin` = GitHub `pixian5/pinyin-ime`；`gitcode` = GitCode `laotongtian/pinyin-ime`。
- Git 凭据在 `~/.git-credentials`（`credential.helper=store`）；不要把 token 写进仓库或文档。
- CI 运行在 GitHub Actions Ubuntu 24.04；addon 验收依赖 `fcitx5`、`libime-data`、`libime-data-language-model`、`dbus`、`Xvfb`、`xdotool`、`python3-gi`、GTK3。
- 门禁工具本身不需要 GUI；只有 addon/真实上屏验收需要 Xvfb + fcitx5。

### 本机 chroot CLI（临时）

当前 chroot：`/home/user/chroots/noble24`；CLI：`/home/user/chroots/noble24/src347/cpp/build/pinyin_ime_cli`；版本 **0.9.349**。`chroot` 命令在当前沙箱可能不可用，使用宿主 loader 直接跑：

```bash
cat >/tmp/pinyin_ime_cli_0349.sh <<'SH'
#!/bin/bash
set -euo pipefail
CH=/home/user/chroots/noble24
exec "$CH/lib64/ld-linux-x86-64.so.2" \
  --library-path "$CH/lib/x86_64-linux-gnu:$CH/usr/lib/x86_64-linux-gnu:$CH/usr/local/lib" \
  "$CH/src347/cpp/build/pinyin_ime_cli" "$@"
SH
chmod +x /tmp/pinyin_ime_cli_0349.sh
/tmp/pinyin_ime_cli_0349.sh --version   # 预期 pinyin_ime_cli 0.9.349
```

配套数据：

- LM：`/home/user/chroots/noble24/usr/share/libime/zh_CN.lm`
- 词典：`/home/user/chroots/noble24/usr/share/libime/sc.dict`

`/tmp/pinyin_ime_cli_0349.sh` 不是仓库文件，云主机换实例后会丢；补样前先按上面重建。

### 宿主会变

云主机实例名是 `vefaas-...-sandbox`，交接时已从 `vefaas-llu7ntyk-...` 换成 `vefaas-y76cswiu-...`。history 以 `CPU|核数|host_name` 为 key；换宿主后旧样本不会被借用，门禁会回退 `abs`。这是设计行为，不是故障。

## 6. 验证命令

在仓库根目录执行：

```bash
cd /home/user/code/pinyin-ime

# 1) 静态检查：版本镜像、docs 索引、诊断文案、配置/测试
bash scripts/ci_static.sh
# 预期：MIRROR OK 0.9.352；DOCS_INDEX OK（文档数以实际为准）；静态检查全部通过

# 2) 核心自测
python3 scripts/test_perf_trend.py          # PERF_TREND_TEST 9/9
python3 scripts/test_gate_threshold.py      # GATE_THRESHOLD_TEST 12/12
bash scripts/test_gate_repeat.sh            # GATE_REPEAT_TEST 3/3
python3 scripts/test_perf_thresholds.py     # PERF_THRESHOLDS_TEST 8/8
python3 scripts/test_filter_perf_history.py # PERF_FILTER_TEST 6/6

# 3) 当前阈值（交接时新宿主 0 样本）
python3 scripts/gate-threshold.py \
  --env local --history bench/perf-history.tsv \
  --abs 3.3 --abs-ci 4.0 --factor 1.25 --cap 4.0 --guard 3.9 --min-samples 3
# 预期当前：3.3  abs  0.000  0  none
# 补 3 条同宿主样本后：mode=relative / match=same / n=3；阈值按新宿主 p95 中位数 ×1.25 计算，
# 若接近上一宿主 3.29ms 则 raw 4.112 被 guard 截到 3.9；不要预设结果。

# 4) 快速门禁文案（会写 history；只看输出时先备份或设 PINYIN_IME_GATE_HISTORY=0）
PINYIN_IME_CLI=/tmp/pinyin_ime_cli_0349.sh \
PINYIN_IME_LM=/home/user/chroots/noble24/usr/share/libime/zh_CN.lm \
PINYIN_IME_DICT=/home/user/chroots/noble24/usr/share/libime/sc.dict \
bash scripts/gate-decode.sh --fast
# 预期包含 DECODE GATE2 | ... | thr 3.9ms（新宿主补样前可能为 3.3ms）
```

注意：`gate-stable.sh` 的 `PINYIN_IME_GATE_HISTORY=0` 只影响子采样，不保证不写汇总行；不要用它当“只读验证”。

### 完整 CI

推送后看 GitHub Actions：

```text
https://github.com/pixian5/pinyin-ime/actions
```

2026-12-08 的 0.9.352 验证 run：

- [47999640059](https://github.com/pixian5/pinyin-ime/actions/runs/47999640059) — **Success**（attempt 2；首轮 addon-acceptance 失败，单独重跑通过）
- 历史基线：[47995877043](https://github.com/pixian5/pinyin-ime/actions/runs/47995877043) — 0.9.351 补样 Success
- 历史基线：[47989532805](https://github.com/pixian5/pinyin-ime/actions/runs/47989532805) — 0.9.351 坏样本隔离 Success

## 7. 交接检查清单

1. 先读本文和第 4 节列出的 0.9.352 三篇文档。
2. `git status` 必须 clean；确认 `VERSION` / README / CHANGELOG / snapshot 都是 `0.9.352`。
3. 跑 `python3 scripts/gate-threshold.py ...` 看当前宿主；若 `match none`，先补 3 条样本，不要直接改 guard/cap。
4. 跑 `bash scripts/ci_static.sh`；失败先看 `MIRROR_MISMATCH` / `DOCS_INDEX` / 诊断文案检查。
5. 任何 gate 失败先确认 history 没有新增失败行；`gate-repeat` 失败应看到 `GATE REPEAT ROLLBACK`。
6. 不要放宽 4.0ms cap，不要跨宿主借样本，不要伪造 history，不要为了过门禁改测试断言。
7. 改源码记得版本 `+0.0.1`，同步 `docs/`、`文档索引.md`、README/CHANGELOG/快照，推送 GitHub + GitCode 并等 CI 成功。
