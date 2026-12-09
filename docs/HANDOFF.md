# HANDOFF — pinyin-ime

- 交接时间：2026-12-09 00:24（Asia/Shanghai），2026-12-10 01:27 增补（版本 0.9.362）
- 仓库：`/home/user/code/pinyin-ime`
- 当前版本：`0.9.362`（脚本/门禁侧；产品代码未动）
- 分支：`main`
- 编写时 HEAD：以 `git log -1` 为准（本文件提交后 HEAD 会前进一位）
- 工作区：提交前有本轮改动；提交后应 clean
- CI：推送后核对 GitHub Actions；本轮不预称已绿

> **12-10 01:27 增补**：新增 `scripts/rebuild_gate_cli.sh`（同步+编译+ld-linux 包装+版本校验，幂等），CLI 已重建到 `0.9.362`；`ratio_global_fallback` 默认 false（v0.9.361）。本文第 1 节表格仍是 12-09 快照，宿主/行数以 `/home/user/handoff/Linux输入法.md` 为准。详见 [门禁 CLI 重建脚本](20261210-0127-gate-CLI重建脚本-豆包.md)。
>
> **15:32 增补**：`0.9.354` 修复 `PINYIN_IME_GATE_HISTORY=0` 仍写盘（详见 [GATE_HISTORY 关闭仍写盘](20261209-1532-GATE_HISTORY关闭仍写盘-豆包.md)）；history **117** 行；宿主已漂到 `vefaas-huf53m4u-...`（Intel Xeon 8457C，cpu-group baseline 3.6 / thr 4.0，尚无 10 采样 bootstrap）。第 1 节表格是 00:24 快照，宿主/行数以本增补为准。

本文是接手入口；详细变更只看 `docs/` 对应日期文档，不要把本文当成完整历史。

## 1. 当前版本与状态

| 项 | 当前值 |
|---|---|
| 源码版本 | `0.9.353` |
| 当前 history | **111** 行 |
| 严格过滤后 | **68** 条 |
| `perf-trend.tsv` | **8** 行（文件 9 行含表头） |
| 当前实际宿主 | `vefaas-81mtt4af-vzvp77pe4k-dcc2p5o3ce630cbgbkq0-sandbox` |
| 当前宿主样本 | **3** 条（`local_n 3 / match same`） |
| 当前门禁实测 | `3.530ms / ratio / local_n 3 / match same` |
| baseline | `3.070ms`（host） |
| ratio 上限 | `1.15` |
| 硬 cap | `4.0ms` |
| 旧宿主 | `vefaas-llu7ntyk-...`（3 条）、`vefaas-y76cswiu-...`（0 条）、`vefaas-m44bty6k-...`（0 条） |

**宿主事实**：用户本轮指定给 `vefaas-m44bty6k-...` 补 3 条 bootstrap；执行时云主机实例已切成 `vefaas-81mtt4af-...`，m44 不再可达。3 条样本真实采在 81m，没有改 hostname、没有跨宿主伪写；m44 仍为 0 条。严格只看 m44，这项仍未完成。

严格过滤统计：

```text
PERF_FILTER | input 111 | kept 68 | dropped 43
DROP host_missing 30 / margin_negative 3 / mode 7 / thr_over_cap 3
```

## 2. ratio 门禁（0.9.353）

默认判定不再是 `abs 3.3`：

1. baseline 优先取 history 中**同宿主** p95 中位；
2. 无同宿主样本 → 同 `cpu_model + cpu_cores` 分组 p95 中位；
3. 再无 → 全局 p95 中位；
4. `ratio = 本轮 10 采样 p95 中位 / baseline`，`ratio > 1.15` 判 fail；
5. `p95 > 4.0ms` 直接 fail，不受 ratio 影响；batch p50>3.0 / p95>5.0 仍 fail。

`thr = min(4.0, baseline × 1.15)` 只用于打印和 history 审计；判定按未四舍五入的 ratio 比较。只有完全没有 history 时才回退 `abs`。

三轮结果：

| 轮次 | p95 中位 | baseline | 级别 | ratio | thr | local_n | match |
|---|---:|---:|---|---:|---:|---:|---|
| 1 | 3.074ms | 3.080ms | cpu-group | 0.998 | 3.542ms | 0 | none |
| 2 | 3.010ms | 3.074ms | host | 0.979 | 3.535ms | 1 | same |
| 3 | 3.070ms | 3.042ms | host | 1.009 | 3.498ms | 2 | same |

三轮均 `gate ok / fails 0`，`history +3 total 111`；补后阈值 3.530ms / same / local_n 3。

## 3. 未完成项

### P0：m44 补样（若仍要求）

必须在 m44 实际可达时重新采样；不能用 81m 样本替代。先跑 `hostname` 和 `gate-threshold` 确认 `match/local_n`，再按第 6 节命令跑 3 轮 10 采样。

### P0：CI 验证

`0.9.353` 已推送（`cbe2ff7`）；`0.9.354` 推送后核对 `ci_static`、`gate:repeat`、`build-eval`、`addon-acceptance`；若 addon 首轮 flake，先看失败 phrase 再单独重跑该 job。

### P1：ratio 长跑观察

当前 ratio 0.98–1.01，离 1.15 还有余量；若后续 baseline 长期偏低导致误报，先评估 history 时间窗，不要直接调 1.15。

### P1：旧 history 无 gate 状态

`sample_usable()` 只能过滤可推导坏行；旧 15 列中 margin 为正但实际 fail 的行无法回溯。新增第 16 列 `gate` 仍需迁移评估。

### P1：趋势列 `over_cap` 未改名

`perf_trend.py` 诊断已用 `over-thr`，第 17 列仍叫 `over_cap`；改 schema 要迁移所有消费方，另立版本。

### P1：本机 CLI 仍是 0.9.349

chroot CLI 为 `0.9.349`，源码/快照为 `0.9.353`；门禁工具验证可用，产品 snapshot/addon 验收需重建 0.9.353 后再跑。

## 4. 已否决方案

| 方案 | 结论与原因 |
|---|---|
| 继续调 `abs 3.3` 与宿主波动较劲 | 否决。m44 三轮 p95 中位 3.314/3.388/3.328 全 fail，且 local_n 永远 0；已改 ratio。 |
| 放宽 `4.0ms` 硬 cap | 否决。cap 是审计边界，不用机器慢换通过率。 |
| 伪造/补造 history 样本 | 否决。只能真实采样；81m 样本不能写成 m44。 |
| 跨宿主借样本 | 否决。阈值 key 仍含 `host_name`；无同宿主时才按 cpu-group/global 取 baseline。 |
| 失败样本继续写 history | 否决。仍只在 gate ok 时写，gate-repeat 失败整 run 回滚。 |
| 把 ratio 的 `thr` 四舍五入到 1 位 | 否决。会把 3.542 写成 3.500，history 审计失真；thr 打印统一 3 位小数。 |
| 把趋势列 `over_cap` 直接改名 | 暂缓。17 列 schema 和 CI 消费方要迁移。 |

## 5. 关键路径

| 路径 | 作用 |
|---|---|
| `scripts/gate-threshold.py` | ratio baseline 选择、thr 计算、`sample_usable()`；输出 18 列 |
| `scripts/gate-stable.sh` | 稳定门禁；ratio 判定、4.0 cap、batch 门限、只在 gate ok 写 history |
| `scripts/gate-repeat.sh` | 同宿重复门禁；失败整 run 回滚 |
| `scripts/gate-decode.sh` | 门禁入口；`--fast` 默认 ratio |
| `bench/perf/gate-decode.js` | 单次采样；thr 打印 3 位小数；失败不写 history |
| `scripts/perf_thresholds.py` | 统一阈值配置读取/校验；含 `ratio_factor` |
| `bench/perf/thresholds.json` | `local_abs 3.3 / ci_abs 4.0 / cap 4.0 / guard 3.9 / factor 1.25 / ratio_factor 1.15 / min_samples 3` |
| `bench/perf-history.tsv` | 15 列门禁历史；当前 111 行 |
| `bench/perf-trend.tsv` | 本机趋势；8 行 |
| `bench/perf-trend-ci.tsv` | CI 趋势表；17 列 |
| `scripts/ci_static.sh` | 版本镜像、docs 索引、门禁文案、配置/测试检查 |
| `docs/20261209-0021-ratio门禁-豆包.md` | 本轮改动/采样详情 |
| `docs/20261209-0021-当前开发进度-豆包.md` | 当前进度 |
| `docs/20261209-0021-下一步待实现-豆包.md` | 后续项 |
| `docs/HANDOFF.md` | 本文 |

## 6. 环境依赖与验证命令

基础：Linux x86_64、Python 3.12、Node 22、Bash/coreutils/awk/grep；远端 `origin` = GitHub `pixian5/pinyin-ime`，`gitcode` = GitCode `laotongtian/pinyin-ime`；凭据在 `~/.git-credentials`，不要写进仓库。

chroot CLI（临时）：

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
/tmp/pinyin_ime_cli_0349.sh --version   # 0.9.349
```

数据：`/home/user/chroots/noble24/usr/share/libime/zh_CN.lm`、`.../sc.dict`。

验证：

```bash
cd /home/user/code/pinyin-ime

bash scripts/ci_static.sh
python3 scripts/test_gate_threshold.py      # 16/16
python3 scripts/test_perf_thresholds.py     # 9/9
python3 scripts/test_perf_trend.py          # 9/9
python3 scripts/test_filter_perf_history.py # 6/6
bash scripts/test_gate_repeat.sh            # 3/3

python3 scripts/gate-threshold.py \
  --env local --history bench/perf-history.tsv \
  --abs 3.3 --abs-ci 4.0 --cap 4.0 --ratio-factor 1.15
# 预期：thr 3.530 / ratio / local_n 3 / match same / baseline 3.070 host
```

补样（宿主必须与样本一致）：

```bash
cp bench/perf-history.tsv /tmp/perf-history-before-bootstrap.tsv
GATE_REPEATS=3 GATE_SAMPLES=10 GATE_STABLE_WARMUP=1 GATE_STABLE_CPU=1 \
PINYIN_IME_TREND_RECORD=0 \
PINYIN_IME_CLI=/tmp/pinyin_ime_cli_0349.sh \
PINYIN_IME_LM=/home/user/chroots/noble24/usr/share/libime/zh_CN.lm \
PINYIN_IME_DICT=/home/user/chroots/noble24/usr/share/libime/sc.dict \
bash scripts/gate-repeat.sh
```

只有 `gate ok` 的汇总行会写 history；任一次 fail，`gate-repeat` 整 run 回滚。补完检查 `git diff bench/perf-history.tsv`，不要把验证临时行提交。

## 7. 接手顺序

1. 先跑 `hostname`、`git log -1`、`git status`，确认宿主和版本。
2. 读本文 + `docs/20261209-0021-*` 三篇。
3. 跑 `gate-threshold.py`，确认 `mode / local_n / match / baseline level`。
4. 跑第 6 节自测；再决定是否补样或跑 CI。
5. 宿主变化时不要惊讶：history key 含 `host_name`，旧样本不会被借用；按 ratio 的 cpu-group/global 层级回退即可。
