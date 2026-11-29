# GitHub CI 恢复：TSan 从 workflow 挪进 ci_build.sh（2026-11-29 18:15）

## 问题

从 v0.9.222 起，GitHub PAT 只有 `repo` scope，GitHub 拒绝任何修改 `.github/workflows/ci.yml` 的推送：

```
refusing to allow a Personal Access Token to create or update workflow
`.github/workflows/ci.yml` without `workflow` scope
```

于是 v0.9.222 / v0.9.223 / v0.9.224 都只能推 GitCode，GitHub `main` 停在 `d4d8e4e`，GitHub Actions 自 2026-11-29 01:27 起再没跑过。TSan 门禁只存在于本地，远端无记录。

## 方案

不改 workflow（改不了），把 TSan 挪进 workflow 已经在跑的脚本：

1. 新增 `scripts/ci_tsan_gate.sh`：有 `sudo` 且 `vm.mmap_rnd_bits > 28` 时降 28（GitHub ubuntu-24.04 的 TSan `unexpected memory mapping` 兼容做法），随后调 `scripts/tsan_test.sh`。
2. `scripts/ci_build.sh` 末尾调用 `ci_tsan_gate.sh`，位置在 holdout 评测之后、成功横幅之前。
3. `.github/workflows/ci.yml` 回退到远端 `d4d8e4e` 的版本（即去掉之前加的 8 行 TSan step），这样本次推送不触碰 workflow，PAT 可以推。

结果：GitHub 的 `build-eval` job 里，`bash scripts/ci_build.sh` 会自带 TSan；workflow 文件本身与远端完全一致，后续推送不再被 scope 卡住。

## 为什么不是别的做法

- **申请 workflow scope**：需要用户在浏览器完成 OAuth 授权，本轮没有可用会话，不能替用户点。
- **推一个不含 workflow 改动的分支**：代码能上去，但等于把 TSan 从 CI 里摘掉，属于降级，且以后每次改 workflow 仍然要 scope。
- **伪造 CI 结果**：禁止。

## 验证

- 本地 chroot 单跑 `bash scripts/ci_tsan_gate.sh`：8 类用例 + 双端交替强杀/重建全过，`gate_rc=0`。
- 本地 chroot 全量 `bash scripts/ci_build.sh`：见下节。

## 本地 ci_build 结果

`bash scripts/ci_build.sh`（chroot，2 线程）全流程通过，末尾新增段：

```
== Shadow worker TSan 并发门禁 ==
✅ 空格提交：已上屏
✅ 数字键提交：等待后已上屏
✅ 析构时 worker 正在解码：join 在 5s 内返回
✅ 两端交替强杀/重建：完成且无挂死
TSan 并发自测通过 ✅
CI 构建与评测全部通过 ✅
```

中途踩坑：`/src` 里 cpp/build 之前由 root 构建，`configure_file` 报 `Operation not permitted`；`chown -R 1234:1234 /src` 后正常。chroot 内的 CI 脚本是无特权用户跑的，属主错就会假失败。

## GitHub Actions 结果

commit `bb59cac`，run [46251845893](https://github.com/pixian5/pinyin-ime/actions/runs/46251845893)：

| job | 结果 | 用时 |
|---|---|---|
| build-eval（含 TSan） | success | 4m06s |
| package | success | 1m58s |
| install-matrix | success | 1m39s |
| addon-acceptance | success | 5m34s |
| addon-full-eval | skipped（仅定时/手动） | — |

build-eval 日志末尾确认 TSan 段真实执行：

```
== Shadow worker TSan 并发门禁 ==
TSAN warmup: ok in 21ms
✅ 快速连续按键：最终快照等于最后一串
✅ 6ms 合并：没有逐请求重复解码
✅ 退格跌回 30 以下：旧快照已作废
✅ reset：快照为空
✅ 空格提交：已上屏
✅ 数字键提交：等待后已上屏
✅ 析构时 worker 正在解码：join 在 5s 内返回
✅ 两端交替强杀/重建：完成且无挂死
TSan 并发门禁通过 ✅
CI 构建与评测全部通过 ✅
```

holdout 评测同 run 为 Top1 32.42% / 字级 86.4%，基线门禁通过（与本地 32.5% 同量级，属正常波动）。

补充事实：本次 runner 的 `vm.mmap_rnd_bits` 已 ≤28，`ci_tsan_gate.sh` 没有打印降值日志，说明 ASLR 兼容分支只是保险，没有实际改写内核参数。

GitHub `main` 现有 `d4d8e4e..bb59cac`，历史三个版本的代码与文档都已上去。

## 局限

- 版本号保持 `0.9.224`：本轮只改 CI 脚本与 workflow 回退，没有产品源码变化，已交付的 0.9.224 包仍然有效；升版会让刚上传的三件套与树内版本不一致，反而更乱。
- workflow 里不再有独立的 "Shadow worker TSan gate" step，TSan 日志混在 `build-eval` 的 `Build, test and evaluate` 步骤末尾；定位失败时看该 step 的最后 30 行。
