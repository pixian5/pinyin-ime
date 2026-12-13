# HANDOFF — pinyin-ime

- 交接时间：2026-12-14 01:32（0.9.432）
- 仓库：`/home/user/code/pinyin-ime`（分支 `main`）
- 当前版本：`0.9.432`
- 编写时 HEAD：以 `git log -1` 为准（本文件提交后 HEAD 会前进一位）
- **最新（0.9.432，01:32 源码轮）**：repeat 快照与 CI 审计同源。`gate-status.sh` 不再维护只看 4 列的简化校验，改为导入 `check_repeat_sidecar.py` 的 `validate_file`；坏 timestamp/p95/文件内 version 不一致会计入 `bad`。`GATE_STATUS_TEST 50/50`（新增坏 timestamp 用例）；真实 `files 10 | bad 0 | rows 40 | ok 38 | fail 2 | state ok`；`CI_STATIC OK`、`PREFLIGHT OK (131s)`；自身 run `49141660926` 整 run success（6 success / 2 skipped），回捡 425/52/32、审计 85/12/81/8/2，D pair `adjusted 2.649 / pass +13.4%`。不改阈值/判定/D。详见 `docs/20261214-0132-repeat快照与CI审计同源-豆包.md`。
- **0.9.431（01:01 源码轮）**：repeat sidecar 全目录审计。`check_repeat_sidecar.py` 新增 `--dir`，按每个文件首条数据行的 version 校验，可一次审计跨版本历史 sidecar；`ci_static` 直接跑 `--dir bench/repeat`，仓库中已存在的坏文件不再只能靠 `gate-status` 事后显示。`CHECK_REPEAT_SIDECAR_TEST 20/20`（新增 6 例目录用例）；真实 `files 9 | rows 36 | ok 34 | fail 2 | versions 0.9.424–0.9.431`；`CI_STATIC OK`、`PREFLIGHT OK (127s)`；两入口 20/20 回归通过。自身 run `49138555213` 整 run success（6 success / 2 skipped），`build-eval`/`Validate repeat snapshot` success，回捡 421/51/31、审计 84/12/80/8/2，D pair `adjusted 2.667 / pass +13.6%`。不改阈值/判定/D。详见 `docs/20261214-0101-sidecar全目录审计-豆包.md`、`docs/20261214-0101-当前开发进度-豆包.md`、`docs/20261214-0101-下一步待实现-豆包.md`。
- **0.9.430（00:27 源码轮）**：坏 sidecar 自愈。`history-sync.sh` 与 `pull-ci-repeat.sh` 遇到已存在 sidecar 不再盲跳，先用 `check_repeat_sidecar.py` 按文件数据行 version 复验；不合格打印 `replace bad exists`、删除后重拉，合格才 `skip exists`；dry-run 只报告不删除。`HISTORY_SYNC_ATTEMPTS_TEST 20/20`、`PULL_CI_REPEAT_TEST 20/20`；`ci_static` 增加两入口复验与自愈断言。自身 run `49134801334` `build-eval` success、生产端校验 success，回捡 417/50/30、sidecar 8、审计 83/12/79/8/2；最新 D pair `gate ok` 但 D `adjusted 2.410 / fail -1.2% / flip red`。不改阈值/判定/D。详见 `docs/20261214-0027-坏sidecar自愈-豆包.md`、`docs/20261214-0027-当前开发进度-豆包.md`、`docs/20261214-0027-下一步待实现-豆包.md`。
- **0.9.429（22:32 源码轮）**：sidecar 生产端校验。新增 `check_repeat_sidecar.py`，CI 在 `Export repeat snapshot` 之后、上传之前校验真实文件：文件名与 run/attempt、20 列固定顺序、行宽、`gate`、`run_id`/`run_attempt`、`version`、`p95_ms`、ISO 时间戳；坏文件使 `build-eval` 失败，仍由 `if: always()` 上传供取证。`CHECK_REPEAT_SIDECAR_TEST 14/14`；现有 6 份 sidecar 按各自版本审计 `pass 6 / fail 0`；`ci_static` 增加生产端校验与 CI 步骤断言。源码 run `49122562739` 整 run success，真实 artifact `rows 4 | ok 4 | fail 0 | version 0.9.429`。仅文档 run `49124639230` 红：sidecar `ok 2 / fail 2`，history 仅 2 fail，`shadow 2`，趋势 skip；D `adjusted 2.470 / fail -3.5%`。回捡后数据 413/49/29、sidecar 7（2 fail）、审计 82/12/78/8/2，`last`/`last-red` 均 49124639230 a1 red。不改阈值/判定/D。详见 `docs/20261213-2232-sidecar生产端校验-豆包.md`、`docs/20261213-2232-当前开发进度-豆包.md`、`docs/20261213-2232-下一步待实现-豆包.md`。
- **0.9.428（20:53 源码轮）**：手工补拉 sidecar 取值校验。`pull-ci-repeat.sh` 下载后逐行校验 `run_id` 与 `--runs`、`run_attempt` 与文件名 `aN`，不符判 `fail schema`、不落盘；自测修正 a2 夹具复用 a1 attempt 的漏洞，新增错标 a2 用例。`PULL_CI_REPEAT_TEST 18/18`；自身 run `49112481479` 整 run success；回捡后 5 份 sidecar 均通过，`files 5 | rows 20 | shadow 0 | state ok`；数据 407/48/27、审计 80/11/76/7/2。不改阈值/判定/D。详见 `docs/20261213-2053-手工补拉取值校验-豆包.md`、`docs/20261213-2053-当前开发进度-豆包.md`、`docs/20261213-2053-下一步待实现-豆包.md`。
- **0.9.427（20:30 源码轮）**：repeat sidecar 取值校验。`history-sync.sh` 回捡时逐行校验 `run_id` 与 artifact、`run_attempt` 与文件名 `aN`，不符判 `bad schema` 不落盘；`gate-status.sh` 的 `GATE STATUS REPEAT` 把错标 sidecar 计入 `bad`、`state bad`，不误算 shadow。`HISTORY_SYNC_ATTEMPTS_TEST 18/18`、`GATE_STATUS_TEST 48/48`；真实 `files 4 | rows 16 | ok 16 | fail 0 | shadow 0 | state ok`；0.9.427 自身 run `49110351618` 整 run success，回捡后 history 403 / 趋势 47 / calib 26。不改阈值/判定/D/趋势 schema。详见 `docs/20261213-2030-sidecar取值校验-豆包.md`、`docs/20261213-2030-当前开发进度-豆包.md`、`docs/20261213-2030-下一步待实现-豆包.md`。
- **0.9.426（19:49 源码轮）**：开工快照显示 repeat sidecar。`gate-status.sh` 新增 `GATE STATUS REPEAT`：`files / bad / rows / ok / fail / shadow / latest / state`；`shadow` 按 `(run_id, run_attempt)` 对 history 计数，history 未回捡时 `state partial`、`shadow -`。新增 `PINYIN_IME_REPEAT_DIR`（默认 `bench/repeat`）；不参与 READY/阈值/判定/D。`GATE_STATUS_TEST 47/47`（合成 4 行 sidecar、history 2 fail → `shadow 2`）；真实 `files 3 | rows 12 | ok 12 | fail 0 | shadow 0 | state ok`；0.9.426 自身 run `49106559113` 整 run success，回捡后 history 399 / 趋势 46 / calib 25。详见 `docs/20261213-1949-开工快照显示repeat-豆包.md`、`docs/20261213-1949-当前开发进度-豆包.md`、`docs/20261213-1949-下一步待实现-豆包.md`。
- **0.9.425（18:30 源码轮）**：repeat sidecar 自动回捡。`history-sync.sh` 新增 `--repeat-dir`（默认 `bench/repeat`），在 history 之后、趋势守卫之前下载 `perf-repeat-<run>-a<attempt>.tsv`；全红 run 无 `gate=ok` 时也先落 sidecar。逐份校验 20 列与 `run_id`/`run_attempt`/`gate`，输出 `rows / ok / fail / history / shadow`；`shadow` 是 sidecar 比同 attempt history artifact 多出的行。`pull-ci-history` 自动获得 sidecar，`pull-ci-repeat` 保留手工补拉。`HISTORY_SYNC_ATTEMPTS_TEST 16/16`、`HISTORY_SYNC_TREND_GUARD_TEST 10/10`；真实 `49095460571` 非 dry-run `rows 4 | ok 4 | fail 0 | history 4 | shadow 0 | saved`，dry-run 不写盘；自身 run `49099248734` 整 run success，自动回捡 sidecar 4 行 all ok，history 395 / 趋势 45 / calib 24。不改阈值/判定/D/趋势 schema。详见 `docs/20261213-1830-repeat-sidecar自动回捡-豆包.md`、`docs/20261213-1830-当前开发进度-豆包.md`、`docs/20261213-1830-下一步待实现-豆包.md`。
- **0.9.424（17:52 源码轮）**：重复门禁全量 sidecar。`gate-repeat.sh` 新增 `PINYIN_IME_REPEAT_OUT`，每次重复前后按 history 行数差抄下新增行；循环结束、history 回滚后组装 `perf-repeat-<run>-a<attempt>.tsv`（表头 20 列），失败 job 仍保留完整 `repeats / ok / fail` 分布。CI `Decode gate` 设置 sidecar 路径，新增 `Export repeat snapshot` / `Upload repeat snapshot`（`if: always()`）；新增 `pull-ci-repeat.sh` 拉取到 `bench/repeat/`，a1/a2 分文件不覆盖。`GATE_REPEAT_TEST 5/5`（新增 `ok,fail,ok,ok` 断言）、`PULL_CI_REPEAT_TEST 16/16`。真实 run `49095460571` 整 run success，sidecar 4 行 all ok；回捡后 history 391 / 趋势 44 / calib 23，审计 `76/11/72/7/2`，`last 49095460571 a1 ok ver 0.9.424`。只做取证，不改阈值/判定/D/趋势 schema。详见 `docs/20261213-1752-重复门禁全量侧车-豆包.md`、`docs/20261213-1752-当前开发进度-豆包.md`、`docs/20261213-1752-下一步待实现-豆包.md`。
- **最新（0.9.423 数据验收，16:44 数据/文档轮）**：`50dceff` 纯数据提交触发 run `49080947219`，三次 `rerun-failed-jobs` 的 `build-eval` 全 failure，其余 7 job 为 5 success / 2 skipped。a1 EPYC 7763 4/4 红（p95 4.040 / thr 4.000，D pass +1.6%）、a2 EPYC 9V45 4/4 红（2.711 / 2.385，D fail -10.2%）、a3 EPYC 9V74 2/4 红（3.577 / 3.535，PRE 19.672→POST 21.940 +11.5%，D pass +2.9%）；a3 前 2 次绿、后 2 次红，单 job 内台阶约 +20%，失败 job 的 history artifact 只留 2 条 fail。回捡后 history 385→387、趋势 43、calib 19→22；审计 `attempts 75 / attempt-red 11 / runs 71 / run-red 7 / superseded 2 / last 49080947219 a3 red ver 0.9.423`。同代码 `b535fa1` 在 6975P-C 整 run success，本次红不能归因代码；D 14 对 `adjusted 2.380–3.935 / spread 12.5% / d-margin-min -13.2% / flips green 4 red 1`，D 救不了 a2。不再重跑 a4；不改阈值/判定/D/趋势 schema。详见 `docs/20261213-1644-纯数据提交三attempt全红-豆包.md`、`docs/20261213-1644-当前开发进度-豆包.md`、`docs/20261213-1644-下一步待实现-豆包.md`。
- **0.9.423（14:52，源码/数据轮）**：`history-sync.sh` 增加失败趋势守卫——某个 attempt 的 history artifact 没有 `gate=ok` 样本时，对应 `perf-trend-ci-...-aN.tsv` 直接跳过；history 的 fail 行照常合并。`pull-ci-history.sh` 修正计数：历史有 `rows +N`、趋势被守卫跳过记 `ok`，只有两边都 `+0` 才记 `skip`。真实反例 `49069131113` 旧趋势绿行 dry-run 原会 `added 1`，现在 `skip | 无 gate=ok 历史样本`。回捡 0.9.419/421/422：history 359→371、趋势 39→42、calib 15→18；`49069131113` 只入库 2 条 fail 行到 history 373，趋势仍 42 且无该 run。0.9.423 自身 run `49079406262` 整 run success，addon `22/22`，回捡后 history 377、趋势 43、calib 19。审计 `attempts 72 / attempt-red 8 / runs 70 / run-red 6 / superseded 2`，`last-red 49069131113 a1`。D 12 run：`coef 0.1552–0.1844 spread 17.9%`、`adjusted 2.306–3.672 spread 12.9% (within-host)`、`d-margin-min -9.7%`、`flips green 2 red 0`。新增 `HISTORY_SYNC_TREND_GUARD_TEST 6/6`、`PULL_CI_HISTORY_TEST 9/9`；`PREFLIGHT OK (76s)`。不改阈值/判定/D/趋势 schema。详见 `docs/20261213-1452-失败run绿色趋势不入库-豆包.md`、`docs/20261213-1452-当前开发进度-豆包.md`、`docs/20261213-1452-下一步待实现-豆包.md`。
- **最新（0.9.422，14:28 源码轮）**：修 addon 长句真实上屏误红。`test_runtime_fcitx5.sh` 的 GTK dump 从固定 25s 改为 `30000 + 输入长度*100ms`（下限 30s），由 `PINYINIME_TEST_TYPE_TIMEOUT` 传给 Python；`xdotool type/key` 加 `--clearmodifiers`。真实反例 run `49070509745`：addon-acceptance 21 通过 1 失败，85 字母长句只捕获 `TEXT=[hcijouzu ]`，同轮性能 build-eval 全绿。真实 run `49077152788`（`afd2777`）completed success，addon-acceptance `22 通过，0 失败`；commit `afd2777` 双远端已推。`PREFLIGHT OK (78s)`；`ci_static` 新增 2 条断言。不改产品代码/阈值/判定/D。详见 `docs/20261213-1428-addon长句不再提前dump误红-豆包.md`、`docs/20261213-1428-当前开发进度-豆包.md`、`docs/20261213-1428-下一步待实现-豆包.md`。
- **最新（0.9.421，13:08 源码轮）**：修 `gate-repeat.sh` 失败 job 仍写绿色趋势的取证矛盾——前序重复已有 fail 时，最后一次即使门禁绿也强制 `PINYIN_IME_TREND_RECORD=0`，收尾打 `GATE REPEAT TREND | skipped`。真实反例 run `49069131113`（0.9.420）：4 次重复 2 红 1 绿，job failure，history artifact 只剩 2 条 `gate=fail`，trend artifact 仍有 `p95 3.947 / gate ok` 绿色行。`GATE_REPEAT_TEST 5/5` 新增 trend 调用序列 `0,0,0,0` 与 skipped 断言。不改阈值/判定/D/趋势 schema。详见 `docs/20261213-1308-失败job不再写绿色趋势-豆包.md`、`docs/20261213-1308-当前开发进度-豆包.md`、`docs/20261213-1308-下一步待实现-豆包.md`。
- **最新（0.9.420，12:52 源码轮）**：`gate-run-audit.py --status` 的 `last`/`last-red` 追加 `ver` 与 `age`；`GATE STATUS RUNS` 同步，明确 last 是「最后回检到的 run」而非远端最新 run。真实快照 `last 49057975276 a2 ok ver 0.9.418 age 1.7h`，HEAD 已 0.9.420，落后一眼可见。`GATE RUN AUDIT TEST 19/19`、`GATE_STATUS_TEST 43→44/44`。不改阈值/判定/D。详见 `docs/20261213-1252-RUNS快照标明版本与年龄-豆包.md`、`docs/20261213-1252-当前开发进度-豆包.md`、`docs/20261213-1252-下一步待实现-豆包.md`。
- **最新（0.9.419，12:31 源码轮）**：`gate-run-audit.py` 新增 `--status` 单行视图；`gate-status.sh` 固定打 `GATE STATUS RUNS`，给 CI attempt/最终 run 双计数并附 `last`/`last-red`。真实快照 `attempts 67 | attempt-red 7 | runs 65 | run-red 5 | superseded 2 | last 49057975276 a2 ok | last-red 48998064566 red`；只读遥测，不改 READY/阈值/判定/D。`GATE RUN AUDIT TEST 17→19/19`、`GATE_STATUS_TEST 42→43/43`。commit `3a71b41` 双远端已推；head run `49067418516` 整 run success。详见 `docs/20261213-1231-run审计接进开工快照-豆包.md`、`docs/20261213-1231-当前开发进度-豆包.md`、`docs/20261213-1231-下一步待实现-豆包.md`。
- **最新（0.9.417，09:06 源码轮）**：`perf_trend.py --drift` 新增跨 attempt 去重。同一 CI run 的 `ci-run <run> a1/a2` 只保留最高 attempt，避免同一次提交在漂移窗口被计两次；旧无 attempt 视为 0，本机 `run <stem>` 与不可解析 source 不动；仅发生去重时在行尾输出 `dedupe N`。`PERF_TREND_TEST 26→27/27`（同 run a1/a2 + 两个独立 run → `n 3`、`dedupe 1`、`state flat`）；现网 CI 表无重复，输出 `n 16` 不变。趋势表仍 19 列；阈值/判定/D 未改。真实 run `49049762689` 整 run success，回捡 history 347→351、趋势 37→38、calib 12→13；新增 Xeon 8573C D 样本 adjusted 3.363、D pass +15.9%，`d-margin-min` 仍 -4.2%。详见 `docs/20261213-0906-drift跨attempt去重-豆包.md`、`docs/20261213-0906-当前开发进度-豆包.md`、`docs/20261213-0906-下一步待实现-豆包.md`。
- **最新（0.9.416，06:44 源码轮）**：CI 趋势 artifact 补 attempt。导出/上传改 `perf-trend-ci-<run>-a<attempt>.tsv`；`gate-stable.sh` 的 CI 趋势 `source` 写 `ci-run <run> a<attempt>`，趋势表仍 19 列不新增 schema。`history-sync.sh` 抽出 `list_attempt_artifacts`，新增 `list_trend_artifacts`，逐份下载并合并同 run 的旧单份/a1/a2，多份输出 `attempts N | added X`；`pull-ci-history.sh` 无新参数。`HISTORY_SYNC_ATTEMPTS_TEST 7→12/12`：history/趋势各 a1/a2 同时合并，趋势 source 分别带 a1/a2；旧 run `49025441361` dry-run 趋势 `added 1`。真实 head run `49036360939` build-eval success，趋势 artifact `-a1.tsv`、`source=ci-run 49036360939 a1`。复查发现全量 `POST /rerun` 会删除上一 attempt 的 a1 三份 artifact（run `49037149898` 只剩 a2），红 run 须走 `rerun-failed-jobs`；全量重跑前先落盘 a1。`PREFLIGHT OK (62s)`、PEAK30 30/30。阈值/判定/D 未改。详见 `docs/20261213-0644-CI趋势artifact补attempt-豆包.md`、`docs/20261213-0644-当前开发进度-豆包.md`、`docs/20261213-0644-下一步待实现-豆包.md`。
- **最新（0.9.415，06:29 源码轮）**：bench 列口径修正。`bench/README` history 从「0.9.403 的 19 列」改为「0.9.411 的 20 列」并补第 20 列 `run_attempt`、18/19/20 兼容输出 20；calib 改 0.9.412 的 16 列、artifact 名 `-a<attempt>`、`(run_id, attempt)` 配对。`ci_static` 的「声明 19 列」断言改 20，并新增 `run_attempt`、calib 16 列检查。不改运行逻辑/阈值/判定/数据。详见 `docs/20261213-0629-bench列口径修正-豆包.md`、`docs/20261213-0629-当前开发进度-豆包.md`、`docs/20261213-0629-下一步待实现-豆包.md`。
- **最新（0.9.414，05:20 源码轮）**：真实 run `49025441361` attempt1 gate 红、attempt2 全 run success；history/calib 均产出 a1/a2，history 回捡 +8（339→347）、趋势 36→37；audit 分 `a1 red`/`a2 ok`，join 分 `a1 D fail`（2.484/2.385）与 `a2 D pass`（2.761/3.175）。发现并修 `pull-ci-calib.sh` 多 attempt 共用 `$TMP/<run>.zip/out` 导致 a2 内容覆盖 a1：改按目标名独立 zip/out、下载前清空；`PULL_CI_CALIB_TEST 15/15` 增加 a1/a2 内容不同断言；calib 10→12。趋势 artifact 仍单份未拆 attempt；阈值/判定未改。详见 `docs/20261213-0520-真实a2回捡与calib覆盖修复-豆包.md`、`docs/20261213-0520-当前开发进度-豆包.md`、`docs/20261213-0520-下一步待实现-豆包.md`。
- **最新（0.9.413，04:54 源码轮）**：CI history artifact 补 attempt。导出/上传名改 `perf-history-<run>-a<attempt>.tsv`；`history-sync.sh` 新增 `list_history_artifacts`，逐份下载并合并同 run 的旧单份/a1/a2，多份输出 `attempts N | rows +X`；`pull-ci-history.sh` 不变参数即可回捡全部 attempt。新增 `HISTORY_SYNC_ATTEMPTS_TEST 7/7`（a1/a2 `rows +8`、attempt 1/2 都在、重复 `rows +0`）；旧 0.9.412 artifact dry-run `rows +0/dup 4` 兼容。真实 a2 待本 run 完成后整 run rerun 验证；trend artifact 仍单份、未拆 attempt；阈值/判定未改。详见 `docs/20261213-0454-CI历史artifact补attempt-豆包.md`、`docs/20261213-0454-当前开发进度-豆包.md`、`docs/20261213-0454-下一步待实现-豆包.md`。
- **最新（0.9.412，04:28 源码轮）**：CI 标定探针补 `run_attempt`。`gate-calib.py` TSV 15→16 列，第 5 列 `run_attempt`；CI 输出/artifact 名 `perf-calib-<run>-a<attempt>.tsv`，PRE/POST 显式传 `GITHUB_RUN_ATTEMPT`；`pull-ci-calib.sh` 逐 artifact 下载，a1/a2 不再覆盖；`gate-calib-join.py` 按 `(run_id, run_attempt)` 精确配对，旧 15 列块 attempt=`-` 只配旧行，同 run 多 attempt 不再整 run 跳过。`GATE_CALIB_TEST 21/21`、`GATE_CALIB_JOIN_TEST 38/38`、`PULL_CI_CALIB_TEST 15/15`；10 份标定回放 `blocks 10`、`matched 40`、`spread 7.4% (within-host)`、`flips green 2 red 0`。真实 run `49023889982` build-eval success，artifact `perf-calib-49023889982-a1.tsv` 3 行 16 列、attempt=1，join 输出 `run 49023889982 a1`、`coef 0.1630`、`D pass`；回捡后 history 339 行、趋势 36 行、calib 10 份。阈值/判定未改。详见 `docs/20261213-0428-标定探针补attempt-豆包.md`、`docs/20261213-0428-当前开发进度-豆包.md`、`docs/20261213-0428-下一步待实现-豆包.md`。
- **最新（0.9.411，02:28 源码轮）**：history 从 19 列扩到 20 列，末列 `run_attempt`；CI 写 `GITHUB_RUN_ATTEMPT`，本机/旧行 `-`。`merge-history.sh` 防重键改为 `(run_id, run_attempt)`：attempt 2 可追加，同一 attempt 重复仍拒绝；旧 19 列 artifact 无 attempt 仍按 run_id 拒绝。`gate-run-audit.py` 按 `(run_id, version, attempt)` 分 `a1`/`a2`；`gate-calib-join.py` 对多 attempt run 打 `CALIB JOIN SKIP` 跳过，因 calib 无 attempt。`MERGE_HISTORY_TEST 7→9/9`、`PERF_FILTER_TEST 18→21/21`、`GATE_RUN_AUDIT_TEST 13→14/14`、`GATE_CALIB_JOIN_TEST 32→35/35`。history 331 行已迁移 20 列。CI `49011506120` build-eval success，artifact 4 行 20 列 `run_attempt=1`，回捡后 335 行、趋势 35 行。详见 `docs/20261213-0228-run_attempt列防重跑混淆-豆包.md`、`docs/20261213-0228-当前开发进度-豆包.md`、`docs/20261213-0228-下一步待实现-豆包.md`。
- **最新（0.9.410，00:52 源码轮）**：`merge-history.sh` 增加 run_id 重跑防护——新行带已存在 `run_id` 时 exit 2，拒绝 attempt 2 的 ok 行与 attempt 1 的 fail 行混成同 run_id。0.9.409 run `48998064566` attempt 1 gate 红（p95 3.609–3.698、baseline 3.132、ratio 1.152–1.181，机器慢），attempt 2 全 run success；attempt 2 history 未合并。`MERGE_HISTORY_TEST 6→7/7`。详见 `docs/20261213-0052-重跑runid混入防护-豆包.md`、`docs/20261213-0028-当前开发进度-豆包.md`、`docs/20261213-0028-下一步待实现-豆包.md`。
- **0.9.409（00:28 源码轮）**：修 0.9.408 汇总口径——`host|cpu` 参考下每条 run 的参考不同，原 `adjusted spread` 把 9V45 自身基准与 9V74 组中位混成 54.8%；现在只报组内最大极差，输出 `spread 3.0% (within-host)`，JSON 加 `adj_spread_scope`。9 run 四象限：`global+4.0`/`host+4.0`/`host+run` 均 `flips green 2 red 0`；`global+run` 是 `green 2 red 2`、`d-margin-min -41.9%`（9V45 与 Xeon 6975P-C 假红）；新红 run `48998064566`（`d4053b2`）也无 `cpp/` 源码，host 折算 3.532 / thr 3.602 仅 +1.9%，9 run 系数极差 7.4%。红 run `48963535483` 的 `f2db0f5` 与同机绿 run `48957819270` 的 `e744d3b` 都无 `cpp/` 源码，翻绿是机器慢识别。`GATE_CALIB_JOIN_TEST 30→32/32`。详见 `docs/20261213-0028-D折算spread口径修正-豆包.md`、`docs/20261213-0028-当前开发进度-豆包.md`、`docs/20261213-0028-下一步待实现-豆包.md`。
- **0.9.408（23:07 源码轮）**：`gate-calib-join.py` 新增 `--ref-scope global|host|cpu`；host/cpu 用同组所有 run 探针中位作参考（同组中位，非留一法）。7 run：`--ref-scope host --d-thr run` 下 9V45 折算回自身 2.075ms（thr 2.359，pass，不再假红），7763 红 run 折算 3.810ms（thr 4.000，pass）翻绿；汇总 `flips green 1 red 0`、`d-margin-min +4.6%`；组内系数极差 3.0%；第 8 对 Xeon 6975P-C `48989777642` p95 2.822ms / 探针 17.291ms / 系数 0.1632，`D pass`；数据 327/34/8。不改阈值/判定。`GATE_CALIB_JOIN_TEST 26→30/30`。详见 `docs/20261212-2307-D按同组基准折算-豆包.md`、`docs/20261212-2307-当前开发进度-豆包.md`、`docs/20261212-2307-下一步待实现-豆包.md`。
- **0.9.407（22:47 CI 假红修复）**：0.9.406 run `48986096525`（`2099e65`）的 `build-eval` 步骤 5 失败，`GATE_STATUS_TEST 40 pass / 1 fail`；失败是 `test_gate_status.sh` 默认 group-min 用例只接受 `level cpu-group|host`，而新 runner 当前 CPU 组无样本时 `gate-threshold.py` 正常返回 `global-skip`（baseline-n 278），被误判。断言放宽到 `cpu-group|host|global-skip|seed-host|seed-cpu-group`，不改阈值/选样/判定；`GATE_STATUS_TEST 42/42`。详见 `docs/20261212-2247-CI-global-skip测试假红-豆包.md`。0.9.406 的 `--d-thr run` 功能不变。CI 重跑 run `48987855367` **整 run success**；同 run 第 7 对 9V74 p95 2.968ms / 折算 3.286ms / 系数 0.1596，两种 D 口径均 pass；history 319→323 行、趋势 32→33 行、标定 7 份。
- **0.9.406（22:29 源码轮）**：`gate-calib-join.py` 新增 `--d-thr run`，用每条 run 自己的 `thr` 判折算 p95，而不是固定 4.0。真实 6 run：默认 4.0 下折算 3.400–3.481、`flips green 1 red 0`、`d-margin-min +13.0%`；`--d-thr run` 下同样 3.400–3.481，但 9V45 `48952913335` 的 3.440 对自身 thr 2.359 判 `D fail` 翻红，汇总 `flips green 1 red 1`、`d-margin-min -45.8%`。同一套 D 系数在「固定 SLO」与「保留逐 run 阈值」两种语义下结论相反，不能直接替代 ratio 阈值。`GATE_CALIB_JOIN_TEST 23→26/26`。详见 `docs/20261212-2229-D按run阈值回放-豆包.md`、`docs/20261212-2229-当前开发进度-豆包.md`、`docs/20261212-2229-下一步待实现-豆包.md`。数据未动（history 319/趋势 32）。
- **0.9.405 假红取证（20:47，与 0.9.404 同轮补丁）**：修 0.9.404 的 CI 假红。run `48975527408` 的 `build-eval` 失败不在门禁，而是 `ci_static` 的 `PULL_CI_CALIB_TEST` 12/13：`test_pull_ci_calib.sh` 的假 `curl` 用例没注入 `GITHUB_TOKEN`，GitHub runner 没有 `~/.git-credentials`，`pull-ci-calib.sh` 在 token 前置检查处 exit 2。现在 `run_case`（已存在/无 artifact/成功下载/坏 schema/dry-run）与非法 run id 用例注入 `GITHUB_TOKEN=stub-token`，仍走假 `curl`、不联网；无令牌分支保留独立用例。模拟 CI（空 `HOME`、无 token）`PULL_CI_CALIB_TEST 13/13`、`ci_static` 全过；`PREFLIGHT OK (74s)`、PEAK30 30/30、bench snapshot 55/55；chroot CLI 重建到 0.9.405。回捡前历史 315 行/趋势 31 行（本轮收尾已回捡 0.9.405 run，见 0.9.404 段末尾）。CI 实证：run `48976720278` 的 `build-eval` 步骤 5/6/7/14 全 success，preflight 假红消除。详见 `docs/20261212-2047-CI无凭据拉取自测假红-豆包.md`、`docs/20261212-2047-当前开发进度-豆包.md`、`docs/20261212-2047-下一步待实现-豆包.md`。
- **0.9.404（21:40 源码轮）**：把 0.9.399~0.9.403 四轮造好的标定探针接上第一个消费方。新增 `scripts/pull-ci-calib.sh`（`--runs`/`--limit` 下载 `perf-calib-<run>.tsv` 到 `bench/calib/`，幂等 + schema 校验）与只读 `scripts/gate-calib-join.py`（run_id 优先配对，无 id 按 host+cpu+PRE/POST 时间窗；输出 `coef`、折算 `adjusted`、`CALIB JOIN PAIR` 同机残差、`--d-thr` 下 D 判定与 flip）。入库 5 份标定 TSV（9V45/9V74×2/7763×2）；回捡 4 个 run 后 history 303→**315 行**（fail 19）、CI 趋势 28→**31 行**。回放：原始 p95 2.075–4.098（极差 **57.3%**），探针折算后 3.492–3.575（极差 **2.4%**）；红 run `48963535483` 与 45 分钟前同机同代码 `48957819270` 对比 p95 **+16.1%** / 探针 **+16.3%** / 残差 **-0.2pp**，归因机器变慢，折算 3.492（+12.7%）会翻绿；反例 C（`48941899184`，无 artifact）系数 5.67~5.73，比五对低 7~8%，全局固定系数仍不安全。另量化 cap 隐性收紧：7763 基线 3.623×1.15=4.166 被 cap 4.0 压住，实际 ratio 容忍只有 **1.104**，本次 1.131 在无 cap 口径下本应绿。`GATE_CALIB_JOIN_TEST 23/23`、`PULL_CI_CALIB_TEST 13/13`、`ci_static` +7；0.9.405 补丁（同轮）：`PULL_CI_CALIB_TEST` 在 CI 无凭据下失败 → 测试默认假令牌、解包改用 `python3 zipfile`；自身 run `48976720278` 的 `build-eval` success（p95 中位 2.997、ratio 0.945–0.958、整 run cancelled），第 6 对系数 0.1619，9V74 第 3 个同机对 p95 -15.1% / 探针 -14.8% / 残差 -0.4pp，回捡后 history 319 行、趋势 32 行。阈值/gate 判定未改，D 仍未接入。详见 `docs/20261212-2140-标定配对回放与红run归因-豆包.md`、`docs/20261212-2140-当前开发进度-豆包.md`、`docs/20261212-2140-下一步待实现-豆包.md`。
- **0.9.403（17:02 源码轮）**：history 加第 19 列 `run_id`，让同 run 的 4 条 gate p95 与 `perf-calib-<run>.tsv` 精确配对，替换 `gate-run-audit.py` 的 600s 猜边界。CI 写 `GITHUB_RUN_ID` 纯数字，本机/旧行写 `-`；`gate-stable.sh` / 快测 `gate-decode.js` 写侧补列并迁移旧表，`filter_perf_history.py` / `merge-history.sh` 同时接受 18/19 列（merge 兼容 10/13/15/16/17/18/19），输出统一 19 列。`gate-run-audit.py` 有 id 时按 `(run_id, version)` 全局分组：同 run 跨 gap 不拆、不同 id 相邻不并；`-` 行仍走 600s 启发式。历史 295 行已补 `-`。`PERF_FILTER_TEST` 18/18、`GATE_RUN_AUDIT_TEST` 13/13、`MERGE_HISTORY_TEST` 6/6、`GATE_STATUS_TEST` 42/42；`ci_static` +6 条 schema 断言。本地 `PREFLIGHT OK (70s)`、bench snapshot 55/55、PEAK30 30/30（chroot CLI 0.9.403，数据指纹 `14a15a0c/1535ac90`）。0.9.403 自身 run `48956354482` 整 run success：history artifact 4 行 19 列、`run_id` 全为 `48956354482`，`gate-run-audit --json` 聚成 1 run / 4 samples；第五对标定 EPYC 9V74 / 4c，PRE 21.672ms / POST 21.774ms，gate p95 中位 3.532ms，系数 6.136（与 A 6.118 同型号差 0.29%）。已回捡 run `48956354482`：history 295→**299 行**、CI 趋势 27→**28 行**，`merge-history.sh` 首次合并真实 19 列 artifact。数据提交 `f2db0f5` 的 run `48963535483` 的 `build-eval` **失败**：gate 4/4 红、p95 `4.170/4.123/4.072/4.048`、中位 **4.0975ms**、thr 4.000（cap）、ratio 1.138；同 run 标定 PRE **26.179ms** / POST **24.807ms**（-5.24%），第六对系数 **6.389**，六对范围 **5.729–6.389（11.5%）**。中位系数 6.127 回放六对判定不翻（F 预测 4.273 仍红），但 C 低估 **6.47%**。已回捡红 run：history 299→**303 行**（fail 19），红 run 不写趋势（仍 28 行）。阈值/gate 判定未改，D 仍暂不接入。详见 `docs/20261212-1702-history加run-id精确配对-豆包.md`、`docs/20261212-1702-当前开发进度-豆包.md`、`docs/20261212-1702-下一步待实现-豆包.md`、`docs/20261212-1725-0.9.403首run验证与第五标定对-豆包.md`、`docs/20261212-2028-首个红run标定对与D判定-豆包.md`。**注意：下方 0.9.402 及更早段落为历史记录，最新状态以本段与 `/home/user/handoff/Linux输入法.md` 为准。**
- **0.9.402（16:31 源码轮）**：CI 标定取证落盘。`gate-calib.py` 新增 `--phase pre|post|single` 与 `--run-id`（默认 `GITHUB_RUN_ID`），`--out` TSV 从 10 列扩为 15 列（`phase/run_id/host_name/cpu_model/cores` + 原 10 列），`--json` 同步带元数据。`ci.yml` 的 PRE/POST 写同一个 `perf-calib-${GITHUB_RUN_ID}.tsv`，新增 `Upload calibration snapshot` artifact（`if: always()`、缺失只 warn）；探针仍 `continue-on-error`、不参与判定。`test_gate_calib.py` 13→**17/17**，`ci_static` +3 条断言并全过；VERSION/README/CHANGELOG/CLI 快照镜像 0.9.402，chroot CLI 已重建。本地实测 PRE 20.345ms / POST 20.162ms（EPYC 9Y24 / 2c），同一 TSV 两行、15 列完整。0.9.402 自身 run `48952913335` 的 `build-eval` success，artifact `perf-calib-48952913335.tsv` 实际生成（2 行 15 列）：PRE 13.019ms / POST 12.495ms，gate p95 `2.070/2.075/2.074/2.083`（中位 2.0745），系数 6.276，是第四对；四对系数范围 5.729–6.276（约 9.6%）。history 295 行、CI 趋势 27 行、本机趋势 10 行未动；阈值/gate 判定未改；D 仍暂不接入。详见 `docs/20261212-1631-CI标定数据落盘-豆包.md`、`docs/20261212-1631-当前开发进度-豆包.md`、`docs/20261212-1631-下一步待实现-豆包.md`。
- **0.9.401+（14:58 文档轮）**：第三标定样本 `48941899184` 推翻「探针与 gate 等比例」：run `48941899184` PRE 16.907ms / POST 16.531ms、gate p95 `2.915/2.988/2.986/2.778`；B/C 同 Xeon 6975P-C 不同实例，探针 +5.25%、gate +11.61%，归一化低估 5.7%。A→B 的 0.58pp 只是两点巧合，D 暂不接入。history 295 行、CI 趋势 27 行未动。详见 `docs/20261212-1458-第三样本推翻等比例标定-豆包.md`。
- **0.9.389（本轮）**：history 加第 18 列 `data`（`host`/`chroot`/`unknown`），把「这条样本站哪套数据」落到行里。0.9.388 只提供了 `PINYIN_IME_GATE_DATA=chroot` 开关，未 pin 时行与 pin 后无法区分——手动跑一次就会往基线塞一条不可追溯的样本。写侧 `gate-stable.sh`/`gate-decode.js` 归一环境变量（`host|default|空`→host、`chroot`→chroot、其它值直接失败），17 列旧表与 10/13/15/16/17 列 artifact 迁移补 `unknown`；读侧 `gate-threshold.py --data host|chroot`（默认 host、unknown 归 host）**在 read_rows 之后按口径过滤整张表**，baseline/`--spread`/`--risk`/`--budget-sweep` 同源；`filter_perf_history.py` 校验三值、汇总打 `data host N chroot M unknown K`、新增 `--data`；`GATE STATUS HISTORY` 行尾同步打印口径计数；`GATE STABLE` 摘要打归一后的 `| data host|chroot`。实测：`--data chroot` → `abs 3.300 / local_n 0 / level none`（chroot 桶空，不借 host 基线）；`--data host` 与改前逐字段一致（`ratio 3.585 / baseline 3.117 cpu-group n 51`）。本轮本机 10 次 `median 3.639 / thr 3.585 / ratio 1.167 / cv 8.54%` 判红（`host-match none`，实例漂移非回归），fail 行正常带 `data host` 落盘（history 244→245 行）。**新发现（pin 决策阻塞）**：pin 后 chroot 桶 0 条 → 阈值退 `local_abs_ms 3.3`，而 0.9.388 实测 chroot p95 3.307–3.438 → 大概率判红，fail 行又不进基线 → 自锁；pin 前必须先定 chroot 首跑起步口径。`PERF_FILTER_TEST 15/15`、`GATE_STATUS_TEST 39/39`、`ci_static` +5、`QUALITY 55/55`（CLI 已重建 0.9.389）、`preflight 5/5`。run `48793917966` **success**（6 success / 2 skipped）：CI 侧 4 次 `ratio 0.999–1.009`、`p95 3.276–3.450`、`thr 3.602–3.614`、`batch-p50 2.266–2.351`，4 行全带 `data host`/`judge ratio`/`gate ok`；回捡后 history **249 行**、CI 趋势 **19 行**（commit `8994e7f`）。 详见 `docs/20261211-2135-数据口径随行落盘-豆包.md`。
- **0.9.388（本轮）**：把 0.9.386「只报不量」的数据口径问题**量出来**。新增包装开关 `PINYIN_IME_GATE_DATA=chroot`：把 chroot 的 `zh_CN.lm`/`sc.dict` 当位置参数 `[lm][dict]` 传给 CLI（产品本就支持该入参），默认 `host` 不变；新增 `scripts/gate_data_ab.py`：两种口径各跑一遍 `gate-stable`（默认 10 次），并排给 p95/fast-p50/batch-p50/ratio/gate 与差值，**显式关掉 history 与趋势写入**（两套数据的行在表里无法区分），并先用 `--stats` 守卫「pin 是否真的生效」（相同则退出 2）。实测（EPYC 9Y24/2c，三对 10 次中位数）：p95 差 **-3.6% / -6.6% / -9.6%**、快测 p50 差 **-10.9% / -14.0% / -15.9%**（参考数据更快），host 两轮 `ratio 1.153/1.174` 判红、同轮 chroot `1.077/1.061` 判绿 —— **同一份代码的判定被数据口径翻转**；第三对反序跑（先 chroot 后 host）同向且更大，排除顺序/热漂移。pin 的保真度：`check_cli_data.py` 报 `state ok`，`--batch` 55 例与真 chroot 完全一致（`QUALITY | n 55 pass 55 fail 0`）。`GATE STABLE` 行尾新增 `| data host|chroot|default`；`GATE_DATA_AB_TEST 9/9`、`ci_static` +6。顺带回捡 run `48774322648`（0.9.387，success）：history **236→240 行**、CI 趋势 **16→17 行**。未改产品代码、阈值与 history 采样；`local_abs_ms 3.3`、`batch_p50_ms 3.0`、是否 pin 数据这三个待拍板项现在有了同一台机器上的换算依据。详见 `docs/20261211-2037-数据口径AB实测-豆包.md`。
- **0.9.387（本轮）**：把「参考数据评测」做成一条可信命令。查 0.9.386 的 57/57 时先比文件发现：`rebuild_gate_cli.sh` 只在**真正编译**时 `rsync`，版本号一致就 `up-to-date` 早退、不碰 `$SRC`；于是 chroot `/src347` 停在上轮实验中间——`bench/snapshots/cli_cases.txt` 57 例（仓库 55）、`cli_expected.tsv` md5 不同、`data/lexicon.txt` 还留着已撤销的 `会议室 hui'yi'shi 1`。照那个目录评质量，测的是已丢弃的内容。新增 `scripts/quality_check.py`，固定顺序：**按 md5 对齐 HEAD 用例/期望/词典 → 校验 chroot 内二进制版本 = `VERSION` （否则提示 `rebuild_gate_cli.sh --force` 并退出 2）→ 校验 chroot 内 `zh_CN.lm`/`sc.dict` md5 = 快照头指纹（mismatch 退出 2）→ chroot 内 `--batch … --top1 --quiet --user-data /tmp/qc-ud-<pid> --extra-dict $SRC/data/lexicon.txt` 逐条比对**，输出 `QUALITY SYNC | …`、`QUALITY CLI | version … | expect … | ok`、`QUALITY | n 55 pass 55 fail 0 | lm 14a15a0c… dict 1535ac90… | data reference | state ok`；退出码 0=全对 / 1=有差异 / 2=结论不可用。`--results FILE` 可离线比对（自测不碰 chroot），`--no-sync`、`CHROOT`/`SRC` 可覆盖。实测仓库 HEAD **55/55 全对**（0.9.386 记的 57/57 是旧树）。`QUALITY_CHECK_TEST 6/6`、`ci_static` +5（含「重建脚本提示评测入口」）；`rebuild_gate_cli.sh` 早退分支打印「本条早退不同步快照/词典」，`gate-status.sh` READY 的数据提示补「质量评测用 `bash scripts/quality_check.py`」。顺带回捡 run `48765689542`（`d19f350`，success）：history **232→236 行**、CI 趋势 **15→16 行**。未改产品代码、阈值、cap 与历史采样。顺带修 **preflight 假全绿**：其 chroot 快照分支默认 `/src` + `/tmp/build/pinyin_ime_cli`，实测停在 **0.9.343（12-07）**，近几轮 `preflight 5/5` 验的是四天前的代码；`preflight.sh` 默认改 `/src347`，新增 `bench_snapshot_chroot()`（对齐用例/词典 → 断言 CLI 版本 = VERSION → 失败即 `PREFLIGHT FAIL`，打印 `SNAPSHOT SYNC`/`SNAPSHOT CLI`），`ci_static` +3。详见 `docs/20261211-1930-参考数据评测一条命令-豆包.md`。
- **0.9.386（本轮）**：门禁 CLI 的 libime 数据口径可见化。`/tmp/pinyin_ime_cli.sh` 用 `ld-linux` 起 chroot 里的二进制，**动态库来自 chroot、数据文件来自宿主机**：CLI 实际加载 `/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm`（2022-02，md5 `bdbcf89b…`）与 `/usr/share/libime/sc.dict`（`d7d5074b…`），而快照头记录、CI/生产用的是 chroot 的 2024 版（`14a15a0c…` / `1535ac90…`）。同一份源码在宿主数据下 57 条快照有 6 条对不上（`xingqi→星期`、`zhang→张`、`jrsm→进入什么`、`冰美式` 长句等）、PEAK30 `24/30`；在真 `chroot`（`sudo -n chroot … /src347/cpp/build/pinyin_ime_cli`）里 **57/57 与期望完全一致**，`会议室`/`zhang→长` 全对（**注意：该 chroot 副本当时已落后于仓库**——用例 57 vs 55、lexicon 还留着已撤销的「会议室」，见 0.9.387；对 HEAD 的正确基线是 55/55）—— 那些「回归」是假信号，产品侧没 bug。准备加的 `会议室` 词条已撤：参考数据下本来就是对，加了反而把「这段回忆是珍贵的财富」扳成「会议室」（cost 1~20 全试过都扳）。新增 `scripts/check_cli_data.py`（`--stats` 取实际 lm/dict → md5 → 比对快照头指纹，输出 `CLI DATA | … | state ok|mismatch|unknown`，`--strict` 时 mismatch 退出 3）；`check_cli_version.sh` 顺带调用（只报警不阻断），`gate-status.sh` 新增 `GATE STATUS DATA` 行、`READY` 非 ok 时追加 `data mismatch` 提示但不翻判定。`CHECK_CLI_DATA_TEST 5/5`、`ci_static` +5 且全绿。未改产品代码、词频、阈值与 4.0ms cap。详见 `docs/20261211-1830-CLI加载的是宿主旧词典-豆包.md`。
- **0.9.385（本轮）**：漂移视图接进开工快照。0.9.384 的 `--drift` 与 0.9.381 之前的 `--status` 同病：命令、README、测试都齐，但没人会在开工时手动敲，等于没有消费方。`gate-status.sh` 新增 `GATE STATUS DRIFT | local n 1 state unknown reason few | ci n 6 state flat delta +0.0% last 0.868 | tol 3.0% | window 5`：已知口径只打 `delta/last`，未知只打 ascii `reason empty|no-rows|no-judge|few`（原来原因塞在 `state unknown（…）` 的括号里，`awk` 一切就只剩半句）。`n` 统一为参与比较行数、未知分支也打 0；两张表路径可覆盖（`PINYIN_IME_TREND_LOCAL`/`PINYIN_IME_TREND_CI`），`PINYIN_IME_DRIFT_WINDOW`/`PINYIN_IME_DRIFT_TOL` 随行，自测才能造「明确变慢」的输入。READY 只在本机 `state up` 时加提示、不翻判定（实例漂移不是回归）。顺带回捡两个 run（`48731790800` / `48746534127`，均 success）：CI 趋势 12→14 行、history 219→227 行，新增利用率 0.832/0.868，同口径 6 行仍 `flat`。`PERF_TREND_TEST 21→22/22`、`GATE_STATUS_TEST 35→39/39`、`ci_static` +5。详见 `docs/20261211-1733-漂移接进开工快照-豆包.md`。
- **0.9.382（本轮）**：`gate-backtest.py --modes`（配 `--env local|ci|all`）在整张 history 上并排三读法：`recorded`（落盘第 9 列 `thr_ms`，当次真值）、`abs`（该 env abs 全量判，B 方案反事实）、`counterf`（复算基线，明确标注「非当时真相」）。宿主键改为 `CPU|核数|host_name`（`runnervmdxvd2` 见过 4 种 CPU，按名字聚簇会把快样本算进别人的基线），基线只取同 env 样本。实测 ci：abs `0/89` 误杀、最紧 `3.879`（余量 3.0%）；local：abs 3.3 误杀 `19/96` → **B 只能用于 ci**。`recorded` 最紧一条 9V45 `2.233/2.267` 只过 1.5%，说明 ci 的病根是「基线被快实例钉死」。同批 9V74 行落盘 `thr 3.977`、复算 `3.614`，差 10% → 事后复算不可信。`GATE_BACKTEST_TEST 48/48`、`ci_static` +5。CI：commit `ebdcfa1` 的 run `48714818652` **success**（6 success / 2 skipped），落 `ip-10-0-140-200` / Xeon 6975P-C，四次 `ratio 0.968–1.006`、`p95 2.687–2.705`、`batch-p50 1.972–1.992`（对 3.0 余量 34%），`TREND RECORDED | p95 2.705ms | judge ratio`；回捡后 history **208 行**、CI 趋势 **10 行**。详见 `docs/20261211-1240-CI口径实测对比-豆包.md`。
- **0.9.384（本轮）**：趋势表接第一个分析型消费方 `perf_trend.py --drift`。0.9.381 的 `--status` 只回答「表还活着吗」，没有任何代码看「最近是不是变慢了」。指标取**利用率** `p95_median/thr`（分母已含该宿主该口径基线），分组键 `env+host_cpu+cores+judge`；直接比 `p95_ms` 会串味：本机 `0.9.347 abs 3.019 → 0.9.383 ratio 3.439` 是 +13.9% 假回归，CI 把 5 条 `judge=unknown` 旧行混进来读出 +9.0% 假 up。`judge=unknown` 一律不参与；口径取该机型「有明确 judge 的行」里最多的那个（并列取末行，不能直接用末行 judge），只描述不判定（不足 2 行给 unknown、退出码 0）。实测 CI 6975P-C `n 4 / skip-judge 5 / last 0.888 / prev-med 0.868 / +2.3% / flat`（四次 ratio 行利用率 0.864/0.875/0.868/0.888）；本机表仅 1 条 ratio 行 → unknown。`PERF_TREND_TEST 16→21/21`、`ci_static` +5（含「`--drift` 跑完趋势表字节不变」）。**本轮本机门禁判红（实例漂移，非回归）**：宿主名与 2 小时前不同（`host-match none / local-n 0`），落 `cpu-group 3.600 (n 14, age 3.7d)`，`3.600×1.15=4.14` 顶 cap 4.0，10 次 `median 4.101`（3.973–4.512、CV 3.97）越 cap → `gate fail`，快测 `p50 3.178 / p95 3.951` 同时越 `batch_p50 3.0`；fail 行按 0.9.370 规则留痕（history 217→219 行，`fail 3`），趋势按设计跳过——0.9.383 新加的 `GATE TREND | skipped | local: <原因>` 首次实战生效。详见 `docs/20261211-1635-趋势漂移视图-豆包.md`。
- **0.9.383（本轮）**：本机趋势表接 ratio 口径。0.9.381 的 stale 检测第一轮就报 `trend stale:local`，查下去不是没人跑门禁：本机趋势资格写死 `gate_mode=relative` 且 `thr==4.0`，而 0.9.361 起本机也默认 ratio（`thr = baseline×1.15`，当次 3.574），两条同时不成立 → `bench/perf-trend.tsv` 自 0.9.347 起 77h 没长行且永不自愈。资格收敛到 `trend_policy.local_trend_eligible()`（放行 abs/relative/ratio，保留 `path=full`、`runs>=10`、`thr<=trend_thr_ms`），跳过时打 `GATE TREND | skipped | local: <原因>`；记录内容不变（当次真 `thr_ms` + `judge`），代价是本机表从此多 thr、跨行比较须先分组。实测本机 10 次 `p95 3.439ms`（3.339–3.598、CV 2.82）、`thr 3.574`、`ratio 1.107`、余量 3.76%、`gate ok`；本机表 8→9 行、`GATE STATUS TREND | state ok`（原 `stale:local` 消失）、`READY` 不再带 stale 尾巴。`TREND_POLICY_TEST 21/21`（+11）、`ci_static` +5。数据提交 `992cfa2` 回捡了 run `48716849507`（`+4 history / +1 trend`）。CI：`fb905bc` 的 run `48729649245` **success**（6/2 skipped），`build-eval` 落 Xeon 6975P-C、`baseline 2.732 (host) / n 3`、`ratio 1.021`、`p95 2.789`、`TREND RECORDED | p95 2.789ms | judge ratio`；回捡后 history **217 行**、CI 趋势 **12 行**，两表 `state ok`。详见 `docs/20261211-1430-本机趋势表接ratio口径-豆包.md`。
- 工作区：提交前有本轮改动；提交后应 clean
- CI：`af441aa`+`a0b7ba0`（0.9.364）的 [run 48398886443](https://github.com/pixian5/pinyin-ime/actions/runs/48398886443) 为 **success**（6 success / 2 skipped）；0.9.365 的 [run 48409933042](https://github.com/pixian5/pinyin-ime/actions/runs/48409933042) success（6 success / 2 skipped）；0.9.367 的 [run 48431148825](https://github.com/pixian5/pinyin-ime/actions/runs/48431148825) success；0.9.368 的 [run 48440133988](https://github.com/pixian5/pinyin-ime/actions/runs/48440133988) success；0.9.369 的 [run 48456982364](https://github.com/pixian5/pinyin-ime/actions/runs/48456982364) success；0.9.370 的 [run 48472853854](https://github.com/pixian5/pinyin-ime/actions/runs/48472853854) success；**0.9.370 之后的纯文档提交 `2f5c9d8` 的 [run 48474787559](https://github.com/pixian5/pinyin-ime/actions/runs/48474787559) `build-eval` failure**（Decode gate，`runnervmdxvd2`/EPYC 9V45 唯一一条 12-07 样本形成 n=1 基线；0.9.371 的 [run 48489028243](https://github.com/pixian5/pinyin-ime/actions/runs/48489028243) 分到 `ip-10-0-131-124`/6975P-C 则 `build-eval` success——该红是**绑定 runner 的偶发**，见待办 P0；随后文档提交 `3f563f3` 的 [run 48489920401](https://github.com/pixian5/pinyin-ime/actions/runs/48489920401) 又被分回该宿主，三次 `ratio 1.348/1.365/1.394` 全挂，其余 7 job 全 success）；0.9.372 的 [run 48505479546](https://github.com/pixian5/pinyin-ime/actions/runs/48505479546) 为 **success**（6 success / 2 skipped，`build-eval` 通过，未命中坏宿主）；0.9.373 的 [run 48526095843](https://github.com/pixian5/pinyin-ime/actions/runs/48526095843) **attempt 1 `build-eval` fail**（`runnervmdxvd2`/EPYC 9V74 4c，`baseline 3.298 | baseline-n 2 | age 4.3d`，四次 `ratio 1.151–1.159`、`cv<1.4%`），**attempt 2（`rerun-failed-jobs`）同机同型号 pass**（`p95 3.002–3.562`、`ratio 1.031–1.052`）——同宿主字符串两次差约 15%，整 run 最终 **success**；0.9.377 的 [run 48618048311](https://github.com/pixian5/pinyin-ime/actions/runs/48618048311)（`4e14069`）`build-eval` **fail**——不是判定问题，是 `test_gate_status.sh` 第 9 节依赖「本机在 history 里有样本」，CI runner 上 `src none → state none`，断言挂；已在 `5017254` 改为用本机身份造合成样本。修后 [run 48620253557](https://github.com/pixian5/pinyin-ime/actions/runs/48620253557) **success**（6 success / 2 skipped），`build-eval` 落 `ip-10-0-139-215`（Xeon 6975P-C / 4c），四次 `ratio 1.048/0.999/0.989/0.979 / gate ok`、`batch-p50 2.03–2.06`（余量 45%+）、`ci-mode - | mode ratio`、`GATE_STATUS_TEST 33/33`；0.9.378 的 [run 48642444152](https://github.com/pixian5/pinyin-ime/actions/runs/48642444152)（`7107f01`）**success**（6 success / 2 skipped），`build-eval` 落 `runnervmdxvd2`（EPYC 9V74 / 4c）——**同一 hostname 的 batch-p50 这次是 2.15**（0.9.376 那次是 2.548–2.849），四次 `ratio 0.921/0.963/0.974/0.996 / gate ok`、`GATE_THRESHOLD_TEST 39/39`；；0.9.381 的 [run 48699386044](https://github.com/pixian5/pinyin-ime/actions/runs/48699386044)（`c3c1c4f`）`build-eval` **fail**，其余 6 success / 2 skipped——与 0.9.381 改动无关：`runnervmdxvd2`/**EPYC 9V45**（CPU 与基线同型号、host 同名、`baseline-n 9`、`age 0.1d`，baseline 1.996 来自 12-10 23:04 那批 `p95 1.976–1.996` 的快实例），本次四次 `p95 2.627–2.837` → `ratio 1.316–1.421` 全挂；即「同名字同型号的快实例把基线钉在快的一端」，A（`host_min_samples`，n=9 已够）与 D（年龄上限，0.1d）都救不了，只剩 B（`ci_mode abs`）或 C（删异常行）。**随后文档提交 `e85d9e8` 的 [run 48700295333](https://github.com/pixian5/pinyin-ime/actions/runs/48700295333) success**：同一 `runnervmdxvd2` 这次是 **EPYC 7763**、`baseline 3.617 / n 5`、四次 `ratio 0.966–0.979 / gate ok`，`TREND RECORDED | p95 3.509ms | judge ratio`；回捡后 history **204 行**（`ci 93 / kept 160 / ratio 40`）、CI 趋势表 **9 行**

0.9.381 让「**表不动了**」在开工第一眼可见。0.9.380 修的是结果不是原因：趋势表停写 20 多个 run、CI 却全绿，而旧快照只打 `GATE STATUS TREND | local 8 | ci 7` 行数——行数与停写前一天完全一样，没人看得出它死了。现在 `perf_trend.py --status` 打印末行 `version/judge/source/age_h`（年龄按时间戳自带时区算：本机表 `+08:00`、CI 表 `+00:00`，字符串比较会把 73.6h 算错；无时区时间戳直接报错，不猜本地时区），`gate-status.sh` 的 TREND 行补 `state ok|stale:local|stale:ci|stale:local,ci|unknown`，阈值 `PINYIN_IME_TREND_STALE_H`（默认 72h，**不进 `thresholds.json`**：那份是门禁判定真相，遥测告警是观察口径），`READY` 行末尾在 stale 时追加提示但**不翻转判定**——趋势停写不该拦采样，但必须在同一屏说出来。实测本机表 73.6h 未增长 → `stale:local`，CI 表 1.7h → `ok`；`PINYIN_IME_TREND_STALE_H=999` 复测 `state ok`。`PERF_TREND_TEST 16/16`、`GATE_STATUS_TEST 35/35`、`ci_static` +4；顺带删掉 `perf_trend.py` 里被覆盖的截断版 `existing_lines()`。**仍未解决**：本机表停写是口径问题（准入要 `thr=4.0`），要么改 ratio 口径、要么宣告停用，等用户拍板。

0.9.380 修的是**趋势表停更**：`bench/perf-trend-ci.tsv` 自 0.9.347 之后再没长过行，20 多个 run 的 `perf-trend-ci-<run>.tsv` artifact 一个都没有，而 CI 全程绿灯（`if-no-files-found: warn` 把「无产物」降成了 warning）。根因不在 workflow，在准入门槛：`trend_policy.ci_trend_eligible()` 只放行 `abs`/`relative`，而 0.9.361 起 CI 默认判定是 `ratio`，于是每个 run 都打 `GATE TREND | skipped | gate_mode=ratio`，写入前就被拒。现在放行 `ratio`，并给趋势表补第 **18 列 `judge`**：ratio 行上 `over_thr` 只是「硬 cap 4.0 越界次数」，某台 baseline 1.6 的机器 ratio 门限 1.84 早早判红、`over_thr` 仍是 0——没有 judge 列，读表的人只能靠版本号猜。16/17 列旧表与旧 artifact 读入就地补 `unknown`，`--export-legacy` 仍输出 17 列 `over_cap` 副本。两张仓库内表已迁移（8 行 / 7 行，全 `unknown`）；CI run [48683312566](https://github.com/pixian5/pinyin-ime/actions/runs/48683312566) **端到端验证通过**（整 run success，`TREND RECORDED | p95 2.877ms | runs 10 | judge ratio`，`perf-trend-ci-<run>.tsv` 20 多个 run 来首次生成，回捡后趋势表 8 行、history 200 行）；`TREND_POLICY_TEST 10/10`、`PERF_TREND_TEST 13/13`、`ci_static` +7 断言。端到端要等下一个 CI run 才见分晓。**仍未解决**：本机趋势表准入要求 `thr=4.0`，而本机已是 3.3，所以它不会自动恢复，要么改口径、要么宣告停用。

0.9.379 把「**CI 样本回仓库**」这条断链接上了。`history-sync.sh` 一直能同步 artifact，但**一次只同步最近一次 run**，断几轮就没人逐个 `--run` 补，仓库里 `env=ci` 长期 17 行（usable 13），`--budget-sweep --env ci` 等于空转，0.9.377 那个「CI 只剩 5–7%」只能靠 job 日志手抄。新增 `scripts/pull-ci-history.sh`（`--limit N` / `--runs id1,id2` / `--dry-run`）只做「挑 run id + 循环调用 history-sync」，合并/去重仍只有一份。顺带修 `merge-history.sh` 的**校验顺序**：原来先 `validate_new()` 再去重，而 cancelled 的 run `48618048311` 的 artifact 带**整份 128 行 history**，其中 0.9.29x 老行 `env=-`、cpu/host 为空，本地早就有却被判「empty cpu_model/host_name」，整次合并 rc=2——改成先去重后校验，坏新行仍然失败。追平最近 20 次 run：history **128 → 193 行**、`env=ci` **17 → 81 行**（usable 77）、`kept 84 → 148`、`hosts 31 → 37`。**结论**：ci 最坏 `batch p50 2.849 @ runnervmdxvd2`，对 `batch_p50_ms 3.0` 只剩 **+5.3%**（0.9.377 的手抄结论在仓库内数据上成立），`3.3` 则 +15.8%；local 104 条不变（3.0→2 红、最坏 3.156 `-4.9%`，3.3→0 条 `+4.6%`）。`PULL_CI_HISTORY_TEST 8/8`、`MERGE_HISTORY_TEST 5/5`、`ci_static` +7 断言、`preflight` 5/5、CLI 重建 0.9.379。

0.9.378 把「**换一档预算会怎样**」做成一次只读命令。0.9.377 只能说清本机余量，说不出候选值的后果，于是 `batch_p50_ms` 这道配置题只能改 JSON、重跑门禁、再改回来。现在 `gate-threshold.py --budget-sweep`（`--budget-candidates`，默认 `3.0,3.2,3.3,3.5,thr*0.85`）把候选灌回 history，在 **stderr** 逐档打印 `over k/n (p%) | worst <p50> @ <host> (±h%) | hosts a(n)`；`thr*系数` 按每行自己的 `thr_ms` 联动且**以现值为地板**（等价 `max(batch_p50_ms, thr*0.85)`，少了地板快机器会先红）。口径刻意**含 `gate=fail` 行**：问的是「这条预算会不会判红」，只数 usable 会把已红的那条剔掉（首版就把它滤没了，显示 `over 0/104`）。`GATE_STATUS_SWEEP=1 bash scripts/gate-status.sh` 可直接看，但必须单独一次调用——原命令用 `2>&1` 收 tab 行，stderr 混流会让 47 个字段全错位。实测 104 条 local：`3.0` → 2 条红、`3.2` → 0 条（最坏行只剩 +1.4%）、`3.3` → 0 条（+4.6%）、`thr*0.85` → 0 条（+7.7%）；17 条 ci 最坏 2.724，对 3.0 余量 +10.1%。**局限**：CI 跑出来的行不回写仓库，ci 档解释力有限，0.9.377 那个「只剩 5–7%」是从 job 日志得出、不是从 history。（0.9.379 回填：run [48668501622](https://github.com/pixian5/pinyin-ime/actions/runs/48668501622) **success**，`build-eval` 四次 `ratio 0.892/0.887/0.898/0.944 / gate ok`、`PULL_CI_HISTORY_TEST 8/8`、`MERGE_HISTORY_TEST 5/5`；该 run 落 `runnervmdxvd2` 但 CPU 是 **EPYC 9V45**、`batch-p50 1.45`；随后文档提交 `f34b915` 的 [run 48670786357](https://github.com/pixian5/pinyin-ime/actions/runs/48670786357) 也 **success**（6 success / 2 skipped），同一个 `runnervmdxvd2` 这次是 **EPYC 7763**、`baseline 3.62–3.65 (host)`、`ratio 0.992/1.008/1.006/0.997`、`batch-p50 2.59–2.61`——同一 hostname 已见过 4 种 CPU（9V74/9V45/8573C/7763）、p50 跨度 1.45–2.85）`GATE_THRESHOLD_TEST 39/39`、`ci_static` +5 断言。

0.9.377 把 **batch 绝对预算**（`batch_p50_ms 3.0` / `batch_p95_ms 5.0`）从隐形变可见。动因是 0.9.376 落的真 fail 行自相矛盾：`p95 3.961 < thr 4.000 | margin +1.0% | gate fail`——真因是 `absPass()` 里的 batch p50 3.156 > 3.0，而 history 只有一列 `thr_ms`，读表的人只能反推（我先怀疑配置、再怀疑抖动，最后才对上 p50）。现在：`gate-decode.js` 拆出 `absFailReason()`，`DECODE GATE` 行尾打印 `reason`（`relative`/`dblslow`/`batch-p50`/`batch-p95`/`fast-p95`），`GATE MARGIN` **行尾**追加两条预算余量；`gate-threshold.py` 新增 `--budget`（9 字段，本机无样本时退同 CPU/核数分组中位预测首跑）；`gate-status.sh` 新增 `GATE STATUS BUDGET | src host/group/none | n | p50 x/3.000 (+h%) | p95 y/5.000 (+h%) | state ok/warn/near/over`，`state over` 时结论直接 `NOT-READY`。默认判定零变化（只加输出）。实跑：`GATE STATUS BUDGET | src group | n 50 | state ok`；稳定门禁 `p95 3.480 / ratio 1.123 / gate ok`、`history y`。

0.9.376 把 cpu-group 层的样本数门槛做成配置：`bench/perf/thresholds.json` 新增 `group_min_samples`（默认 **1 = 旧行为**，合法 1..window）。此前只有 host 层有 `host_min_samples`，分组层是 `if group_values:` 无条件接受 n=1——某机型全组只剩一条三天前、还偏快的样本时，阈值就被永久钉在另一台机器上（0.9.373 那次 CI 全红的同款病）。现在分组样本不足门槛时不再拿分组中位，落到本 env 的 abs，并在快照里标 `level group-skip`（与「连全局都没有」的 `none`、「只有全局被跳过」的 `global-skip` 区分开）。`gate-backtest.py` 同时新增 `--group-min`（分组先验不足时按该行 env 的 abs 判），把待拍的 A 方案（`host_min_samples` + `group_min_samples`）变成可回放。**回放结论推翻了「A 是放宽」的直觉**：A 形态在本地新增 6 条冷启动 fail（9Y24 +1 / 8457C +3 / 6986P +2），根因是 `local_abs_ms 3.3` 比 8457C 中位 3.61、6986P 中位 3.39 都紧——A 实际是把首跑改判到更严的口径。默认值等于旧行为，判定零变化。

0.9.375 把「CI 判定口径」做成配置项：`bench/perf/thresholds.json` 新增 `ci_mode`（`""` / `ratio` / `relative` / `abs`，**默认空 = 沿用 ratio**），新增 `scripts/lib_gate_mode.sh` 的 `gate_effective_mode <env>` 统一解析（显式 `PINYIN_IME_GATE_MODE` > `ci_mode`（只对 `env=ci` 生效）> `ratio`），`gate-stable.sh`、`gate-decode.sh --fast`、`gate-status.sh` 三处不再各写 `${PINYIN_IME_GATE_MODE:-ratio}`。动因是待拍的 B 方案（`env=ci` 一律 abs 4.0）**原先没有落地路径**：`ci.yml` 从不注入 `PINYIN_IME_GATE_MODE`，而 PAT 没有 `workflow` scope、推不动 workflow——推荐了三轮却做不了。现在切口径只改一行 JSON；`GATE STATUS --env ci` 可直接预演结果（`mode abs` / `thr 4.000`），`judge` 列保证切完能分辨历史行。默认值等于旧行为，local/CI 判定零变化。

0.9.374 给 history 加了第 17 列 `judge`（判定方式：`ratio`/`relative`/`abs`/`unknown`）。动因是回放造假 fail：`gate-backtest.py` 会把 12-06 那批「当时用 env abs（3.3/4.0/4.1）判过」的行拿去套 ratio 阈值，105 条可用样本里有 4 条被凭空判成 fail，而 `thr_ms` 只有一个数字、事后无法分辨阈值是 ratio 算的还是 abs 落的。现在 `gate-stable.sh` 写 `$GATE_MODE`、`gate-decode.sh --fast` 经 `PINYIN_IME_GATE_JUDGE_MODE` 透传给 `gate-decode.js`；回放只判 ratio/relative/旧 unknown 行（abs 行只当基线样本）并先打 `GATE BACKTEST JUDGE | usable … skip-abs …`；`GATE STATUS HISTORY` 行尾多一个 `ratio N`，那是 ratio 门禁真正的证据量——abs 行再多也不能拿来验 ratio 口径。

0.9.373 给 baseline 加了「新鲜度」这一维：`gate-threshold.py --spread` 现在多输出 `since/until/age`（这批样本最老/最新一条的采样时间、最新一条距今多少天），`GATE STATUS SPREAD` 与 `GATE STABLE HOST` 两行都会带上；选样口径收成 `baseline_pairs()` 一份，分散度与新鲜度同源，不传 `--spread` 时仍 18 字段、判定零变化。动因是 0.9.372 之前那次 CI 全红：坏宿主在表里只有 12-07 一条样本（n=1、三天前、还是全表最快的一条），快照和日志里只写 `baseline-n 1`，看不出它有多旧。

0.9.372 修掉一条「留痕从未生效」的链路：`gate-repeat.sh` 的失败回滚是 0.9.351 时代的整文件快照还原，0.9.370 让失败行也落盘后，这条规则开始把 `gate=fail` 一起删掉——只有在失败的 run 里才需要留痕，而恰好这些 run 的留痕被抹了，所以仓库 history 的 `fail` 计数一直恒为 0。现改为按行取舍：原始行全留、本 run 新增行只留 `gate=fail`（选样侧 `sample_usable` 本就剔除它，阈值零变化）。同处 awk 还漏了 `-F'\t'`，机型带空格会把一行折成 25 段、`$16` 取到核数，fail 行全漏判。`GATE_REPEAT_TEST 4/4`。

本文是接手入口；详细变更只看 `docs/` 对应日期文档，不要把本文当成完整历史。

## 1. 当前版本与状态

| 项 | 当前值 |
|---|---|
| 源码版本 | `0.9.381` |
| 当前 history | **204** 行数据（**17 列**；`env=ci` 93 行 / `env=local` 104 行 / 老行 7 行 / 其余为 0.9.29x 老行（`env` 为空或 `-`，被 filter 的 host_missing 剔掉）；第 16 列 `gate` = `ok`/`fail`/`unknown`，第 17 列 `judge` = `ratio`/`relative`/`abs`/`unknown`；`fail 1` = 0.9.376 本机慢沙箱快测落的第一条真 fail 行，因 batch p50 3.156 > 3.0 判红、p95 3.961 仍在 4.0 内） |
| 严格过滤后 | **160** 条（`kept 160 / dropped 44`：`gate_fail 1`、`host_missing 30`、`margin_negative 3`、`mode 7`、`thr_over_cap 3`；其中 `judge=ratio 40`，其余 120 条旧 `unknown`） |
| `perf-trend.tsv` | **8** 行数据（18 列，历史行全 `unknown`）；**末行 0.9.347（12-08 08:54），已 73h+ 未增长** → `GATE STATUS TREND` 报 `stale:local`（准入要求 `thr=4.0`，本机已是 3.3/3.574，属口径问题待拍板） |
| `perf-trend-ci.tsv` | **9** 行数据（18 列）；末行 `0.9.381 / thr 4.000 / p95 3.509 / judge ratio`（run 48700295333），年龄随 run 增长（`--status` 可查） |
| 本次会话宿主 | `vefaas-s1hw14bh-…-sandbox`（EPYC 9Y24 / 2c），1 条 `gate-stable` 样本（p95 3.480 / ratio 1.123 / gate ok）。**0.9.378 收尾时该实例明显变慢**：10 次采样 `p95-range 3.582–4.480 / median 3.652 / cv 8.32% / ratio 1.175`（thr 3.574）→ `gate fail`，`batch-p50 2.821`（余量 6%）；本轮**未落盘**（`PINYIN_IME_GATE_HISTORY=0`），避免把实例漂移当回归写进 history；上一会话的 `vefaas-v7rtvflj-…`（8457C / 2c）留 1 条 fail 样本（不进基线） |
| 同 CPU 分组 | `AMD EPYC 9Y24 96-Core|2`（50 条，baseline 3.108，thr 3.574，`GATE STATUS BUDGET | src group | p50 2.223/3.000 (+35.0%) | state ok`）|
| 门禁模式 | `ratio`，baseline 级别 host → cpu-group；**默认不回退全局中位**；host/group 两层门槛默认都是 1 |
| ratio 上限 | `1.15` |
| 硬 cap | `4.0ms`（CI 与本地一致） |
| chroot CLI | `0.9.380`，由 `scripts/rebuild_gate_cli.sh` 重建 |
| 已知宿主 | `huf53m4u`（3 条，baseline 3.518）、`xsd9rmow`（3 条，3.298）、`81m`/`g6g4`/`8u4p`（各 3 条）、`m44`（0 条，实例不可达） |

严格过滤统计（`scripts/filter_perf_history.py --history bench/perf-history.tsv`）：

```text
PERF_FILTER OK | input 127 | kept 83 | dropped 44 | versions 31 | output stdout | judge ratio 3 relative 0 abs 0 unknown 80
DROP host_missing 30 / margin_negative 3 / mode 7 / thr_over_cap 3
```

## 2. 门禁判定（0.9.353 起 ratio；0.9.361 起不回退全局）

1. baseline 优先取 history 中**同宿主** p95 中位（样本数 ≥ `host_min_samples`，当前 1）；
2. 无同宿主样本 → 同 `cpu_model + cpu_cores` 分组 p95 中位；
3. 仍无 → **不再借全局中位**，直接回落本 env 的 abs（local 3.3 / ci 4.0），诊断 level 记 `global-skip`；`ratio_global_fallback=true` 或 `--ratio-global` 可恢复旧行为；
4. `ratio = 本轮 10 采样 p95 中位 / baseline`，`ratio > 1.15` 判 fail；
5. `p95 > 4.0ms` 直接 fail，不受 ratio 影响；batch p50>3.0 / p95>5.0 仍 fail。

`thr = min(4.0, baseline × factor)` 只用于打印和 history 审计；判定按未四舍五入的 ratio 比较。

`bash scripts/gate-status.sh` 的 `GATE STATUS SPREAD` 行给出这批 baseline 的 `n/min/p25/med/p75/max`、`range=(max-min)/med`，以及新鲜度 `since/until/age`（0.9.373）。**先看 `n` 和 `age` 再看结论**：`n` 小说明基线是借来的，`age` 大说明它可能代表另一台机器/另一个负载档位——`baseline-n 1 / age 3.2d` 这种组合基本可以直接判定「阈值不可信」，而不是回归。当前 `cpu-group`（EPYC 9Y24 / 2c）48 条：`2.983–3.618`、med `3.098`、range **20.5%**，已超过 15% 的 ratio 容差——慢实例可能被误判 fail，读到 fail 先看 SPREAD。

`python3 scripts/gate-backtest.py` 是配套回放（0.9.365，只读）：按时间顺序重放同分组样本，第 i 条只用之前的样本算 baseline，比较 `host-first`（现状）/ `hybrid`（首跑放宽到分组 p75）/ `group-med` / `group-p75` / `group-max`。实跑 48 条 / 11 实例：`host-first`、`hybrid`、`p75`、`max` 都是 **0 fail**，只有 `group-med` 误判 1 条（`huf53m4u` 3.618）；结论是实例偏移只影响**新实例首跑**（47 条里 11 条），且 med 给最慢实例只留 1.3% 余量（自身噪声 2.8%）属结构性必挂。要改口径先跑它，别用 fail 条数当依据。
`python3 scripts/gate-backtest.py --all-groups`（0.9.366）逐分组一行汇总 `n/inst/first/f-host/f-med/f-p75/cap/det-med/ov-med/ov-p75`：5 组实跑只有 `EPYC 9Y24|2` 既未顶 cap 又余量不足（1.3% < 噪声 2.8%），`Xeon 8457C|2` 的 `med×1.15=4.14` 顶 cap（三口径等价）、`Xeon 6975P-C|4` 余量 12.8%，即**口径三选只影响 EPYC 9Y24 机型**；`--cpu` 入参已归一化，可直接粘贴机型全名。0.9.368 起表尾追加 `ov-med`/`ov-p75`（`k/n`，复用 `risk_fields`）：该组只有 `1/48` vs `0/48`，其余全 `0/n`，即 p75 方案的全部收益是消掉这 1 条。

`python3 scripts/gate-backtest.py --modes --env ci`（0.9.382）跨机型按 env 重放整张 history，三读法并排；`DIFF` 行给 `saved-by-abs` / `added-by-abs`，是 `ci_mode` 拍板的直接依据。`python3 scripts/gate-backtest.py --first-run`（0.9.369）只预演「宿主先验样本 < `host_min_samples`、必须借分组基线」的冷启动行，给 `thr-med`/`thr-p75` 与判定；现状（host-min 1）EPYC 9Y24|2 冷启动 **10 条、med 与 p75 都 0 fail**，即口径三选在本 history 上**收益为 0**；`--host-min 3` 把窗口扩到 32 条并多 1 条 med 误判（`huf53m4u` 3.518 vs thr 3.539）。因此 `over-thr`/`ov-med` 只能当**静态上界**读，不代表首跑概率。
开工快照另有 `GATE STATUS RISK`（0.9.367）：`gate-threshold.py --risk` 把该 level 实际使用的样本套回当前 `thr`，给 `over-thr 1/48 2.1%`、`worst-margin -1.5%`、`state warn`——分散度只说样本多宽，自伤率才说「有几条自己过不了本阈值」，新宿主首跑只能借分组分布，`over/n` 即首跑误判的经验概率。

为什么去掉全局回退：CI `runnervmdxvd2`（AMD EPYC 7763 / 4c）实测 p95 约 3.96，全局中位 3.074 → ratio 1.29 连挂 4 次；该 runner 比本地 9Y24 慢约 29%，跨机型不可比。修复后 `8d2c965` 的 `build-eval` 日志为 `ratio-global 0`、`ratio 0.994/1.004`、`thr 4.000`。

## 3. 未完成项

### P0（优先于下面一条）：ratio 的回退链门槛 —— A/B 都已可配置，等拍板

**0.9.376 起机制补齐**：cpu-group 层也有门槛 `group_min_samples`（默认 1），`gate-backtest.py --group-min` 可回放 A 形态。**A 和 B 现在都只剩改一行 JSON**：
- B（`env=ci` 一律 abs 4.0）：`thresholds.json` 的 `ci_mode` 改 `"abs"`（0.9.375 起）；
- A（把 host / group 两层最小样本数都收紧）：`host_min_samples: 3` + `group_min_samples: 3`（0.9.376 起）。

**0.9.376 新取证（改变结论）**：A 形态在本地历史会**新增 6 条冷启动 fail**（host-first 口径：9Y24 +1、8457C +3、6986P +2），因为分组样本不足时降级的 `local_abs_ms 3.3` 比 `8457C/2c` 中位 3.61、`6986P-C/2c` 中位 3.39 都紧——A 不是「放宽分组基线」，而是「把首跑改判到更严的本地 abs」。这使 A 从「候选修法」降级为「需要同时上调 `local_abs_ms` 才成立」。详见 [分组最小样本数](20261211-0035-分组最小样本数-豆包.md)。

`gate-threshold.py::ratio_baseline` 只给 host 层校验 `host_min_samples`，cpu-group 层 `if group_values:` 无条件接受 n=1（0.9.376 之前），`min_samples 3` 只被 relative 模式的 `pick()` 读。后果：新 CPU 型号首次进表的那条样本，会成为该机型后续所有 run 的基线。

2026-12-10 实测（run [48474787559](https://github.com/pixian5/pinyin-ime/actions/runs/48474787559)，纯文档提交 `2f5c9d8` 被判红）：`runnervmdxvd2`（EPYC 9V45/4c）只有一条 12-07 样本 `p50 1.433 / p95 1.971`（全表最快 CI 样本），当天同机 `p50 1.756 / p95 2.576–2.671` → `ratio 1.307/1.355 > 1.15` 连挂两次；同一 history 下 `--host-min-samples 1` 与 `3` 输出完全相同（group n=1，baseline 仍 1.971）。

候选：A 给 group 层套 `min_samples`（配置里已写 3，属落实既有配置）/ B `env=ci` 一律走 abs 4.0（承认 CI 上 ratio 无意义）/ C 人工删异常行（不可审计，会复现）/ D 新增基线年龄上限（如 `host_max_age_days`）。A 下那次会 pass（abs 4.0 vs 2.671，余量 33%），6975P-C|4(9)、EPYC 9Y24|2(48) 不受影响。

**0.9.373 补充取证（重要）**：run `48526095843` 同一 commit、同一 history、同一 `runnervmdxvd2` 与同一 `EPYC 9V74 80-Core` 字符串，attempt 1 `p95 3.795–3.821 / cv<1.4% / ratio 1.151–1.159` 判 fail，attempt 2（rerun）`p95 3.002–3.562 / ratio 1.031–1.052` pass——相隔 10 分钟差约 15%；该 hostname 在 history 里先后出现过 3 种 CPU 型号。两点结论：① **A 单独修不了本次**（判定走 `level=host`、`host-samples 2 >= host_min_samples 1`，要退 abs 必须同时把 `host_min_samples` 提到 3）；② **B 一次覆盖两类红**（3.81 与 3.56 都 < 4.0）。详见 [CI 同宿主两次重跑差 15%](20261210-1855-CI同宿主两次重跑差15%-豆包.md) 与 [CI 比率基线单样本](20261210-1452-CI比率基线单样本-豆包.md) 的「后续取证」节。

### P0：`local_abs_ms 3.3` 对新硬件是否过紧（新，独立于 A/B）

任何**全新 CPU 家族**首跑：host 无样本、group 无样本、全局被默认跳过 → 落 abs 3.3；只要该机真实速度 3.4–3.6ms（8457C 中位 3.61 就是），首跑必红且无法自证。候选：把 `local_abs_ms` 提到 3.6 / 给 abs 加首跑宽限 / 接受（新机型首跑本来就要人看一眼）。

### P0：`batch_p50_ms 3.0` 对 CI runner 只剩 5–7% 余量（新，0.9.377 取证）

`absPass()` 里除了本 env abs 还卡 `batch_p50_ms 3.0` / `batch_p95_ms 5.0`，两条都**与 baseline 无关**。0.9.376 的 CI run `48595194963`（`runnervmdxvd2` / EPYC 9V74 4c）四次采样的 batch p50 是 `2.548 / 2.798 / 2.849 / 2.800`，对 3.0 只剩 `17.7% / 7.2% / 5.3% / 7.1%`；而同一条样本的 p95 ratio 只有 `1.054–1.103`（对 1.15 还有 4–8pp）。**结论：该宿主上最紧的判据是 p50 预算，不是 ratio**，p50 抖 5% 就红，而 p95 还稳稳的。0.9.376 本机那条 `p95 3.961 < thr 4.000 却 gate=fail` 是同一个病（batch p50 3.156）。

候选：① `batch_p50_ms` 提到 3.3（与 `local_abs_ms` 同量级）；② 让预算跟阈值联动（如 `max(batch_p50_ms, thr*0.85)`，比例口径下自动放宽）；③ 不动，接受慢机器必红。三种都只改配置或一行代码，等拍板。

**0.9.378 扫描给的数字**（`--budget-sweep`，104 条 local / 17 条 ci）：

| 候选 | local 红线 | 最坏行余量 |
|---|---|---|
| 3.0（现状） | 2/104 (1.9%) | -4.9% |
| 3.2 | 0/104 | +1.4% |
| 3.3 | 0/104 | +4.6% |
| 3.5 | 0/104 | +10.9% |
| `thr*0.85`（带地板） | 0/104 | +7.7% |

读法：3.2 是「刚好够」，3.3 留 4.6% 抗噪，`thr*0.85` 给慢实例自动放宽、快机器维持 3.0。**0.9.379 补了 CI 侧证据**：追平 20 次 run 后 `env=ci` 17 → 81 行（usable 77），`GATE BUDGET SWEEP | env ci` 给出最坏 `2.849 @ runnervmdxvd2`，对 3.0 只剩 **+5.3%**、对 3.2 **+12.3%**、对 3.3 **+15.8%**——0.9.378 记的「ci 档解释力有限」已被仓库内数据推翻，0.9.377 手抄的 5–7% 成立。**建议：直接定 3.3**（local 最坏 3.156 → +4.6%、ci 最坏 2.849 → +15.8%，两边都过且不倒挂）；等用户拍板。

### P0：`host_min_samples` 是否切 3（等用户拍板）

机制与测试已就绪，改 `bench/perf/thresholds.json` 一行即可；设为 3 的副作用是新宿主前两次门禁走 `cpu-group`（不再用 1–2 条样本自举 baseline）。

### P1：给当前宿主补 bootstrap

当前宿主 0 条，走 `cpu-group`。补 3 条 10 采样后才有 host 级 baseline；命令见第 6 节，`PINYIN_IME_CLI=/tmp/pinyin_ime_cli.sh`（由重建脚本生成）。

### P1：m44 补样（若仍要求）

必须在 m44 实际可达时重新采样，不能用其它宿主样本替代；先 `hostname` + `gate-threshold` 确认 `match/local_n` 再跑。

### P1：CI `addon-acceptance` 偶发慢/挂

`build-eval`、`package`、`install-matrix` 已稳定；`addon-acceptance` 历史上出现过首轮短语验收失败后单跑通过，也有长时间 in_progress。失败先看失败 phrase 再单独重跑该 job，不要把 addon flake 当门禁回归。

### P2：趋势表旧列名消费方

第 17 列已统一 `over_thr`、第 18 列为 `judge`；外部仍按 `over_cap` 取数的，用 `perf_trend.py --export-legacy` 导出 17 列旧表头副本过渡。

## 4. 已否决方案

| 方案 | 结论与原因 |
|---|---|
| 放宽 `4.0ms` 硬 cap | 否决。cap 是审计边界，不用机器慢换通过率。 |
| 跨机型借全局中位算 ratio | 否决（0.9.361）。CI 7763 与本地 9Y24 差约 29%，ratio 1.29 连挂 4 次。 |
| 伪造/补造 history 样本 | 否决。只能真实采样；其它宿主样本不能写成 m44。 |
| 失败样本继续写 history | **0.9.370 起改为写**：`gate=fail` 只留痕，选样侧（`gate-threshold.py` / `filter_perf_history.py`）按 `gate` 列剔除；`PINYIN_IME_HISTORY_FAIL=0` 回旧行为。0.9.351 的「失败不写」已否决（会挖空时间序列）。 |
| 把 ratio 的 `thr` 四舍五入到 1 位 | 否决。会把 3.542 写成 3.500，history 审计失真。 |
| 用宿主 glibc 直接跑 chroot CLI | 否决。glibc/GLIBCXX 版本不够，必须 ld-linux 包装。 |
| 手写 rsync/cmake/包装流程 | 否决（0.9.362）。已固化为 `scripts/rebuild_gate_cli.sh`。 |

## 5. 关键路径

| 路径 | 作用 |
|---|---|
| `scripts/gate-threshold.py` | ratio baseline 选择、thr 计算、`sample_usable()`；输出 18 列（`--spread` 再 +6 分散度 +3 新鲜度，`--risk` 再 +4 自伤率） |
| `scripts/gate-stable.sh` | 稳定门禁；CLI 版本/机型校验、ratio 判定、4.0 cap、batch 门限、只在 gate ok 写 history；带 `--spread`，`GATE STABLE HOST` 打 `since/until/age` |
| `scripts/gate-repeat.sh` | 同宿重复门禁；失败只回滚本 run 的**非 fail** 行（`gate=fail` 留痕保留，0.9.372 起） |
| `scripts/gate-decode.sh` | 门禁入口；`--fast` 单次自查，默认 ratio |
| `bench/perf/gate-decode.js` | 单次采样；thr 打印 3 位小数；v0.9.370 起表头/行都带第 16 列 `gate`，失败写 `fail`（`PINYIN_IME_HISTORY_FAIL=0` 关闭），诊断假样本一律不写 |
| `scripts/perf_thresholds.py` | 统一阈值配置读取/校验；导出 shell 变量 |
| `bench/perf/thresholds.json` | `local_abs 3.3 / ci_abs 4.0 / cap 4.0 / guard 3.9 / factor 1.25 / ratio_factor 1.15 / ratio_global_fallback false / host_min_samples 1` |
| `scripts/rebuild_gate_cli.sh` | chroot 同步 + 增量编译 + ld-linux 包装 + 版本校验（幂等） |
| `scripts/gate-status.sh` | 开工快照：宿主/机型/CLI 版本/history 计数/趋势/阈值/baseline 级别/分散度/新鲜度/自伤率（只读） |
| `scripts/check_cli_version.sh` | 采样前比对 CLI `--version` 与 `VERSION`，不一致 exit 3 |
| `bench/perf-history.tsv` | 16 列门禁历史；123 行数据 |
| `bench/perf-trend.tsv` | 本机趋势（18 列，末列 `judge`）；8 行；仍不会被自动追加（准入要求 `thr=4.0`，本机已是 3.3） |
| `bench/perf-trend-ci.tsv` | CI 趋势表；7 行；0.9.380 起 ratio 模式也记录，等下一个 CI run 验证 |
| `scripts/ci_static.sh` | 版本镜像、docs 索引、门禁文案、配置/测试检查 |
| `docs/20261210-0127-gate-CLI重建脚本-豆包.md` | chroot CLI 重建脚本 |
| `docs/20261210-0900-ratio不回退全局-豆包.md` | 全局回退移除与 CI 复现 |

## 6. 环境依赖与验证命令

基础：Linux x86_64、Python 3.12、Node 22、Bash/coreutils/awk/grep；远端 `origin` = GitHub `pixian5/pinyin-ime`，`gitcode` = GitCode `laotongtian/pinyin-ime`；凭据在 `~/.git-credentials`（**无 `workflow` scope，改 `.github/workflows/*` 会被拒推**）。

chroot CLI：不要手写包装，直接

```bash
bash scripts/rebuild_gate_cli.sh          # 同步+编译+写 /tmp/pinyin_ime_cli.sh+校验版本
/tmp/pinyin_ime_cli.sh --version          # 应等于 VERSION
```

数据：`/home/user/chroots/noble24/usr/share/libime/zh_CN.lm`、`.../sc.dict`。`/tmp` 每会话清空，重建脚本会重写包装。

验证：

```bash
cd /home/user/code/pinyin-ime

bash scripts/gate-status.sh              # 开工先跑：状态一行行看完再决定要不要采样
bash scripts/ci_static.sh
python3 scripts/test_gate_threshold.py      # 18/18
python3 scripts/test_perf_thresholds.py     # 10/10
python3 scripts/test_perf_trend.py          # 11/11
python3 scripts/test_filter_perf_history.py # 6/6
bash scripts/test_gate_repeat.sh            # 3/3
bash scripts/test_cli_version.sh            # 4/4
bash scripts/test_gate_status.sh            # 14/14
python3 scripts/test_check_host_model.py    # 6/6

python3 scripts/gate-threshold.py \
  --env local --history bench/perf-history.tsv \
  --abs 3.3 --abs-ci 4.0 --cap 4.0 --ratio-factor 1.15
```

单次快测（不写 history）：

```bash
PINYIN_IME_CLI=/tmp/pinyin_ime_cli.sh PINYIN_IME_GATE_HISTORY=0 \
PINYIN_IME_TREND_RECORD=0 bash scripts/gate-decode.sh --fast
```

补样（宿主必须与样本一致；fail 行会落盘且 0.9.372 起不再被回滚撤掉，选样侧一律剔除）：

```bash
cp bench/perf-history.tsv /tmp/perf-history-before-bootstrap.tsv
GATE_REPEATS=3 GATE_SAMPLES=10 GATE_STABLE_WARMUP=1 GATE_STABLE_CPU=1 \
PINYIN_IME_TREND_RECORD=0 PINYIN_IME_CLI=/tmp/pinyin_ime_cli.sh \
PINYIN_IME_LM=/home/user/chroots/noble24/usr/share/libime/zh_CN.lm \
PINYIN_IME_DICT=/home/user/chroots/noble24/usr/share/libime/sc.dict \
bash scripts/gate-repeat.sh
```

补完检查 `git diff bench/perf-history.tsv`，不要把验证临时行提交。

## 7. 接手顺序

1. `bash scripts/gate-status.sh`（含 hostname/版本/HEAD/脏文件/history 计数/baseline 级别）；工作区不干净先停。
2. 读本文 + 最近两篇 docs（`20261210-0900`、`20261210-0127`）。
3. `bash scripts/rebuild_gate_cli.sh`（版本一致会秒退），确认 CLI 与 `VERSION` 对齐。
4. 跑 `gate-threshold.py` 确认 `mode / local_n / match / baseline level`；再跑第 6 节自测。
5. 宿主变化不要惊讶：baseline 只按 host → cpu-group 回退，默认不借全局；新宿主前 1–2 次走 cpu-group 属正常。
