# compare-version 同机重建 A/B 脚本

- 日期：2026-12-04 17:19
- 版本：`0.9.256`（本轮不改产品代码，版本不变）
- 目的：把 0.9.256 临时做过的“同机重建 A/B”固化成一条命令，以后不再手工 build/install/恢复 addon。

## 用法

```bash
CHROOT=/home/user/chroots/noble247 bench/compare-version.sh <refA> <refB> [次数]
CHROOT=/home/user/chroots/noble247 bench/compare-version.sh 0.9.256 HEAD 30 --json
```

- `<refA>/<refB>` 可以是 commit、tag、分支；没有 tag 的版本号（如 `0.9.256`）会按 `VERSION` 历史反查到 `0d708aa`。
- 不设 `CHROOT` 时退回宿主机本地构建；当前宿主没有 fcitx5/libime 开发依赖，实际应在 `noble247` 里跑。
- `--json` 输出 `bench/results/compare-<A>-<B>.json`，字段为 `metrics.{a,b}.{ctx_type,first_to_pinyin,loaded_lm_to_pinyin,warmup}.{stats,samples}`，并带 `delta`、`builds.sha256`、`all_ok`。
- 脚本用宿主机 `git worktree` 建两个临时 ref，复制进 chroot 构建；每轮按 ref 安装自己的 `libpinyinime.so`，跑完 `trap` 恢复原 addon。产品源码不变。

## 口径

- 每轮是独立进程：私有 Xvfb + dbus + fcitx5 + GTK3 Entry，只敲一个 `z`。
- 首键指标沿用历史 trace 的实际覆盖段：从字母键分支开始，到 `state->refreshUI()` 结束，即 **`ctx.type + refreshUI`**。0.9.255/0.9.256 历史 `4.479/5.021`、`4.497/5.578` 只有按这一段才能复现；只包 `ctx.type(ch)` 会得到约 3.2ms 的窄口径，不能与历史表直接比。
- 启动指标从 fcitx5 日志时间戳取：`first log → Loaded addon pinyinime`、`loaded lm → Loaded addon pinyinime`，另列 `startup warmup type(z)`。
- P50/P95 与历史一致：30 个样本时 P95 取 sorted 第 29 个（0-based 28）。

## 自检：0.9.256 vs HEAD，30 次

命令：

```bash
CHROOT=/home/user/chroots/noble247 bench/compare-version.sh 0.9.256 HEAD 30 --json
```

结果（单位 ms，P50/P95）：

| 指标 | 0.9.256 | HEAD | ΔP50 | ΔP95 |
|---|---:|---:|---:|---:|
| 首键（ctx.type + refreshUI） | **4.232 / 4.984** | **4.237 / 4.705** | +0.005 | −0.279 |
| first log→pinyinime | 374.601 / 430.949 | 390.185 / 421.975 | +15.584 | −8.974 |
| loaded lm→pinyinime | 6.507 / 7.488 | 6.674 / 6.899 | +0.167 | −0.589 |
| startup warmup | 6.373 / 7.325 | 6.459 / 6.798 | +0.086 | −0.527 |

- `all_ok=true`，两个 ref 的 trace 构建 SHA256 都是 `1f88126d01f6bbbe48958a9f81538c449cfd1db48bae75f995b9d0b7abd948b1`；`0d708aa` 与 `HEAD` 产品源码相同，符合预期。
- 首键 4.232/4.984 落在历史 0.9.256 样本区间（最小 3.769、最大 6.011）内，比历史 P50/P95 低 0.265/0.594ms，属于宿主状态差异；同机 A/B 差值只有 +0.005/−0.279ms。
- 启动两段比历史 512.921/604.119、9.065/10.916 更低，方向是更快，不是回退；启动绝对值受页缓存/宿主负载影响，只作 sanity，不作硬门。
- 跑完 addon 已恢复为产品 SHA256 `dab1021c9491071b63d936ff4863eada28625f201d98aa0c1667e6934dc2fd69`。

## 产物

- `bench/compare-version.sh`：入口。
- `bench/compare_version.py`：worktree/构建/安装/运行/统计。
- `bench/compare_version_run.py`：单进程 Xvfb + fcitx5 + GTK harness。
- `bench/results/compare-0.9.256-HEAD.json`：本次 30 次自检；`.gitignore` 忽略 `bench/results/`，已强制加入。
- 本轮不改 `fcitx5-addon/pinyinime.cpp`，不改 `VERSION`。

## 已知限制

- 只支持包含相同字母键分支结构的 ref；老源码若没有对应 `state->refreshUI()` 位置，脚本会拒绝打点，不会静默换窄口径。
- 依赖 `CHROOT` 内的 cmake/ninja/fcitx5/Xvfb/xdotool/GTK3/dbus-run-session；宿主机只负责 git 和临时 worktree。
- 30+30 次约 7 分钟；`--json` 路径按 ref 字符串清洗，版本号点号保留。
