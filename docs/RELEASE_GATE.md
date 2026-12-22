# 发布门禁说明（RELEASE_GATE）

本文件是 `scripts/release_check.sh` 的固定文档清单。门禁会检查本文件存在，
并确认以下三条特殊说明没有被删掉；任何一条缺失都会阻断发布。

## 1. nedit XIM shim 边界

- 文件：`scripts/nedit_xim_shim.c`，仅测试矩阵使用，不进入 deb/rpm/runtime 安装包。
- 作用：NEdit 5.7 的 `lastActionHook` 会对 `self_insert` 先调
  `actionToString()`，提前消费 `XmImMbLookupString` 的 XIM commit；shim 只跳过
  启动时注册的第一个 `XtActionAddHook`，让 commit 留给 `selfInsertAP()`。
- 被测对象仍是发行版 stock nedit 二进制；没有改 NEdit 二进制、没有改输入法核心。
- 真实应用通过数必须按“stock nedit + 外部 shim”口径记录，不得写成“XIM 协议已修”。

## 2. 真实应用矩阵

- 入口：`scripts/run_real_app_matrix_proot.sh` → `scripts/test_real_app_matrix.sh`
  → `scripts/real_app_matrix.py`。
- 7 个客户端：GTK3 gedit、GTK4 gtk4-demo、Qt5 QTextEdit、Qt5 qterminal、
  X11 nedit、X11 xterm、Electron VS Code。
- qterminal 首启缓存优先由测试镜像构建阶段固化：
  `scripts/prepare_real_app_test_image.sh` 执行 `gtk-update-icon-cache -f -t`
  和测试用户 `fc-cache`，矩阵看到 `/var/lib/pinyin-ime-test-cache.stamp`
  即跳过每轮刷新；`REAL_APP_CACHE_SOURCE=refresh` 可强制回退。
  `ICON_CACHE_MODE=portable` 仍保留无 sudo 路径：复制主题到
  `/tmp/pinyin-ime-icon-theme/hicolor` 后由 proot 绑定，不调用 sudo。
- VS Code 主路径是 CDP DOM 就绪：`--remote-debugging-port=0` 自动分配端口，
  `Runtime.evaluate` 检查 `document.readyState === 'complete'` 且
  `.monaco-workbench` 高度 >100；CDP 不可用时记录 error/targets 并回退窗口
  灰度标准差，结果记 `method=pixel-fallback`。失败区分 `window_not_found`、
  `vscode_workbench_not_ready`、`addon_client_preedit_missing`、
  `vscode_commit_missing`。
- 0.9.243 起每个客户端都写 `client_ready` 和 `reason`，就绪方式分三类：
  - `method=cdp`：仅 VS Code（CDP DOM）；
  - `method=at-spi`：GTK3 gedit、GTK4 gtk4-demo 必过；Qt5 textedit 探针可接时
    记 at-spi，接不上必须 pixel 并写 `AT-SPI unavailable`；
  - `method=pixel-fallback`：qterminal、nedit、xterm，必须写清原因并落
    `client_ready_fallback` 日志。
  期望 native 客户端全部落日志；`cdp=1`，at-spi/pixel 合计 6。当前稳定口径是
  **6/7 + 白名单例外**（`electron-vscode` 停手刷新），不是 7/7。不允许把 pixel
  伪造成 CDP 或 AT-SPI；任一 native 客户端缺日志或 reason，
  `test_cdp_matrix_coverage.sh` 直接失败。
- 矩阵结果写入 `/tmp/real_app_matrix.json`，含 `duration_s`、每 app 的
  `timings.window_ms` 和 `timings.workbench_ms`。停手最后一键用进程内
  XTest 注入并立即取时间戳，避免 `xdotool` 进程启动开销污染延迟；判定窗口
  为 ±50ms，上界仍是 50ms。
- 启动不了、装不上、无输入上下文一律 SKIP 并写清缺什么包/能力，禁止算 PASS。
- 失败注入：`scripts/test_matrix_fault_injection.sh` 用 `window_not_found` 与
  `workbench_not_ready` 两种替身，并预置旧上屏文件“你好”；必须仍判
  `pass=false`、诊断码精确、结果中无 `commit`。日志在 `docs/faults/`。
- CI：`proot-ptrace-smoke` 是独立 ptrace 探针；`fault-injection-optional` 默认
  `vars.PINYIN_IME_ENABLE_FAULT_INJECTION != true` 时 skip，开启后要求
  `[self-hosted, linux, x64, pinyin-ime-matrix]` 测试镜像。GitHub 默认分支当前
  没有 workflow，且 PAT 缺 `workflow` scope，0.9.243 的 CI 结论仍是 **未跑
  （不覆盖）**，不得写成“CI 通过”。

## 3. 准确率冻结基线

- `bench/baseline.json` 的冻结基线是 **v0.9.198**（clean_corpus exact+5gram
  近似去重、alpha=0.25）；后续版本没有整体前移基线，是因为准确率主线尚未出现
  超过噪声的净提升。
- `release_check.sh` 读取 `_冻结基线版本`；只要 `version` 与它一致，且本文件
  仍有“冻结基线”说明，就记为通过，不再产生“基线未随版本前移”的提醒。
- 若未来真的前移基线，必须同时更新 `version`、`_冻结基线版本` 和本文件，
  并附评测报告；只改其中一处会被门禁阻断。

## 4. 发版命令

```bash
bash scripts/release_check.sh          # 常规门禁（chroot 内有构建产物时全项）
bash scripts/release-candidate.sh --matrix-exception electron-vscode --reason-file docs/20261203-0527-vs-code-idle-exception.md  # 显式白名单例外；未声明仍 7/7 硬失败
bash scripts/reproducible_package_test.sh  # deb/rpm 双构建 SHA256 2/2
bash scripts/test_package_lifecycle.sh      # deb/rpm 安装→升级→降级→purge 8/8
bash scripts/test_install.sh           # 安装矩阵 30/30
bash scripts/test_addon_packages.sh     # addon 20/20（16 基础 + deb 2 + RPM 2）
bash scripts/prepare_real_app_test_image.sh  # 测试镜像 hicolor/fontconfig 预热（需 sudo）
bash scripts/test_upgrade_install.sh   # 升级安装 5/5
bash scripts/run_real_app_matrix_proot.sh  # 真实应用矩阵 7/7（CDP 主路径）
bash scripts/test_cdp_matrix_coverage.sh    # 7 客户端就绪方式：cdp 1 / at-spi+pixel 6（逐条原因）
bash scripts/test_vscode_cdp_ready.sh       # 3 主题 × 2 缩放 CDP 就绪 6/6
make fault-injection                        # 失败注入 2/2（保留 make 入口）
bash scripts/test_qterminal_icon_cache.sh    # qterminal 缓存双路径
bash scripts/ci_proot_ptrace_smoke.sh        # proot 5.5 ptrace 探针（本地/CI）
```

## v0.9.254 性能门（整进程 / addon / 冷启动与热路径 P95）

- 整进程 RSS ≤ **82,000kB（82MB）**
- addon RSS ≤ **70,000kB（70MB）**
- 冷启动首键 P95 ≤ **10.000ms**
- 热路径 P95 ≤ **8.000ms**

实现与入口：

```bash
python3 scripts/perf_gate.py --whole-rss-kb 78796 --addon-rss-kb 66984 \
    --cold-p95-ms 4.784 --hot-p95-ms 3.953
bash scripts/perf_gate_check.sh release/0.9.254/perf-summary.json
bash scripts/test_perf_gate_negatives.sh
```

- 20 用例入口：`bash scripts/run_input_regression_252.sh /tmp/input254-all`。运行前置
  `PINYIN_PROFILE=0`，由 `scripts/build_latency_probe.sh` 编译的 LD_PRELOAD 探针
  写 `gate.tsv`；不再依赖 `input_lag.tsv`，整轮必须不生成该文件。
- 每个用例第一个 gate 样本算冷启动首键，其余样本算热路径；X01/X02 无拼音路径，
  延迟记 N/A，功能仍必须通过。
- `scripts/ci_static.sh` 每次跑负例 5/5；82,001 / 70,001 / 10.001 / 8.001
  四个负例必须非 0。
- `scripts/release_check.sh` 读取 `release/$VERSION/perf-summary.json`（可用
  `PERF_GATE_SUMMARY` 覆盖）；缺摘要直接阻断，不能用“没有数据”放行。
- 摘要至少包含 `whole_rss_kb`、`addon_rss_kb`、`cold_p95_ms`、`hot_p95_ms`；
  也兼容 `whole_rss_peak_kb` / `addon_rss_peak_kb` / `first_p95_ms` 别名；旧摘要
  缺 `hot_p95_ms` 时按 cold 同值兼容，仍受 8ms 热路径限制。
- 整进程与 addon 是两种口径：addon-only 关闭 classicui，整进程包含 classicui/候选窗字体，不能拿 addon 数字冒充整进程。

## 4. 发版必跑清单（v0.9.617 起）

- **全量发版** = `sudo -n bash scripts/preflight.sh --with-packages`（默认 16 步 + `all_smoke` / `release_dir` /
  `deb_perf` / `longspan` 四个可选步骤）。只跑默认 16 步**不足以**宣布可发布：那 16 步里没有一条真的装包。
- `all_smoke` 的 deb 通道自 v0.9.617 起一次做完「全新首装 + `--check-install` + addon 冒烟 +
  20 条真实输入 + 生命周期」（第二遍 `--clean --reuse --perf`），因此同一轮里的 `deb_perf` 步骤会被如实记为
  skip 并注明「已由 all_smoke 覆盖」。看到这条 skip 是正常的，看到「跑了但 0 样本」才是问题。
- 单独复查装出来的 addon 时用 `sudo -n bash packaging/deb_perf_smoke.sh`（默认装包→跑 20 条→卸包），
  它同时把回归摘要留到 `$CHROOT/tmp/reg-deb-perf/summary.json`，供 `make_release_dir.sh` 装配
  `release/<ver>/perf-summary.json`。
- `release_check.sh` 对性能摘要断言三件事：① 四项指标不超阈值；② `version` 与 `release_version` 都等于 `VERSION`；
  ③ `addon_path` 必须在 `/usr/lib/` 下 —— 即这些数字来自**安装进系统的包**，而不是仓库自编译产物。

## 5. 发布到 GitHub Release（0.9.620 起）

装配完 `release/<ver>/` 之后，发版还要多做一步——否则产物只在云电脑磁盘上（0.9.252 之后
360+ 个版本就是这么"发"的，谁也没拿到）：

```bash
bash scripts/make_release_dir.sh          # 装配 release/<ver>/ + 生成 SHA256SUMS/INSTALL/RELEASE-NOTES
bash scripts/publish_release.sh --dry-run  # 只校验 4 产物 + SHA256SUMS 并打印将执行的 gh 命令
bash scripts/publish_release.sh            # 打 tag v<ver> → gh release create → 上传 7 附件
```

发完必须做**回环校验**（上传成功 ≠ 能下载）：

```bash
gh release download v<ver> --pattern SHA256SUMS --pattern 'pinyin-ime_*_amd64.deb' -D /tmp/dltest
( cd /tmp/dltest && sha256sum -c <(grep "pinyin-ime_<ver>" SHA256SUMS) )
```
