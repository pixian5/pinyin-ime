# fcitx5 addon 经验

- **真实上屏测试必须隔离会话**：用 `dbus-run-session` 包住 fcitx5、GTK im module 和测试前台，否则 GTK 与 fcitx5 不在同一 session bus，按键不会进入 addon。再配私有 `HOME`/`XDG_CONFIG_HOME`/`XDG_RUNTIME_DIR`/`DISPLAY`。
- **首句最容易假失败**：窗口 focus 后 fcitx5 还要切输入上下文；不等 0.8s 就把拼音原样回显进 Entry，会被误判成“addon 不工作”。
- **候选索引有三套空间**：libime 原始候选、`displayToRaw_` 重排后的显示索引、云候选/boost 插入槽位。`selectCandidate` 必须按同一映射走；短候选被重排到首位会让空格只上屏一个字（v0.9.197 已修）。
- **空格提交不等于当前显示首选**：重排、简拼 boost、`boostInsertWord_`、云候选都会改变实际索引；调试时打印 `idx/rerankActive/displayToRaw[0]/boostSwap/page/focus`，不要只看候选窗文字。
- **逐键消歧不要对半截拼音做 `ctx.clear()+重打`**：长句前缀 `xian` 会被拆成 `xi'an` 并永久锁死；只对 <=4 字母短缩写逐键消歧，长输入交给 libime 增量切分（v0.9.203 实测 28.00→30.25 / 80.31→86.24）。
- **不要每键都跑全量字符重排**：`refreshUI()` 里 `candidatesToCursor()` + 排序对长 preedit 很贵；长句 P95 会到 1.7s。可先更新 preedit，候选/重排去抖，提交前再补一次。
- **addon 的“真实路径”与 CLI batch 不同**：addon 每键刷新候选，libime 的增量切分可能与整串解码不同；不要拿 batch 结果直接判断 addon 排序 bug。
- **安装依赖要按发行版包名写**：Ubuntu 24.04 没有名为 `libime` 的包；deb 应依赖 `fcitx5, libimecore0, libimepinyin0, libime-data`。`--ignore-depends` 只能验证文件布局，不能证明普通用户能装。
- **配置默认值要核对**：`NBest=45`、`PageSize=9`、`EnableFuzzy=False`、`EnableCorrect=False`、`DataDir=/usr/share/libime`；CLI 评测默认 nbest=10，比较前先固定口径。
- **评测转储要绕开 UI 分页，但不能绕开显示索引**：直接 `ctx.candidatesToCursor()` 是 libime 原始池，空格实际选的是 `displayToRaw_[0]`/boost 后的候选；按显示顺序生成列表，Top1 才能和上屏结果一致。
- **addon 评测必须确认模型真的加载了**：`findDefault()` 会先找当前目录 `data/char_trigram.bin`，再找 `/usr/share/pinyin-ime/`；评测日志出现 `char_trigram.bin not found, rerank disabled` 时，结果只是无重排基线。全量前先 `PINYINIME_CHAR_LM=/usr/share/pinyin-ime/char_trigram.bin` 固定路径，或看启动日志的 `char rerank model=`。
- **夜间 job 要复用 package 产物**：独立 schedule run 没有上一次 push 的 artifact，必须在同一 workflow 里 `needs: package`，再下载 `pinyin-ime-${{ github.sha }}` 安装，否则会误以为缺包。
- **shadow 不能靠单点插入主候选**：把 shadow 首选塞进 `boostInsertWord_` 会打破显示索引/提交时序，v0.9.213 前的两种接法都掉到 0%～2%；必须让 `updateUI` 整段切到独立 `shadowCands_`，并让 `selectCandidate`、翻页、数字键、点击、Ctrl+←/→ 共用同一索引。
- **shadow 解码要持久 context，不能每键整串重放**：每键新建 `PinyinContext` 整串 type 会让单句 P50 ~500ms，连续输入时事件积压、空格超时，400 句 Top1 0.5% 且把上一句文本带入。跨阈值整串一次，之后增量 type，退格/消歧再重建。
- **shadow 候选池不是越大越好**：NBest60→100 在 400 句 Top1 无变化，wiki Top5 只 +1 句，P95 反而到 1.0s；先把 60 作为默认，增大前必须看延迟。
- **长句 shadow 的 Top1 增益不是全域**：v0.9.213 全量 baike +1.67、recent +2.34、news 持平、wiki -0.67；wiki 专名仍需实体词表，候选池/重排救不回来。
- **shadow 预热要早于显示阈值**：v0.9.213 在 54 字母才整串解码，首次长句多 500ms；v0.9.214 从 30 字母增量预热、54 才显示，1200 句质量逐项不变，P95 788.9→677.4ms。不要降到 10，第二份 LM 太早加载会把 baike P50 拉高约 45ms。
- **shadow 显示阈值提前可直接换 Top1**：v0.9.214 只在 54 字母显示，400 句中 30~53 字母的中句仍走主路径；v0.9.215 把显示阈值降到 30，1200 句 Top1 31.75→32.58（+10 句），wiki +5、recent +3、news +2。降阈值不是免费：30~53 每键完整重排，P95 +47ms。
- **中句 shadow 不能用 base-only 降级**：30~53 字母跳过 CharLM/单字奖励只按 base 排序，400 句 Top1 从 33.50 回到 32.25，延迟只省 15ms；Top1 增益正来自 CharLM 重排，不能省。
- **首屏塞主 context 候选救不了 Top5**：shadow 首选后补主 top4，400 句 Top5 只 +3、Top1 不变、P95 +60ms；最终整串时主 top4 只能覆盖 shadow Top5 漏句的 4/188。early-step 快照的主排名不能当最终排名用。
- **chroot 单测前清 root 遗留文件**：用 `--userspec` 非 root 跑 `quick_input_test` 时，之前 root 跑留下的 `/tmp/test_recent.txt`、`/tmp/test_skin.ini`、`/tmp/test_user_dict.txt`、`/tmp/test_freq.txt`、`/tmp/test_cloud_cache` 权限是 root:644，会让保存类断言误报 10 个失败；`/tmp/cf_out.log`、`/tmp/fuzz_segment_test` 也会让 CLI 功能测试和 fuzz 编译失败。先删这些再跑，别误判成代码回归。
- **shadow 逐键 CharLM 可以用后缀增量复用**：v0.9.216 把 `score()` 拆成 `ScoreSnapshot` + `scoreAppend()`，扣掉旧前缀的 `</s>` 后只算新增字符；300 组前缀追加对照 0 误差。1200 句 P95 724→648.5ms，Top1 不变。跨 trigram/4-gram 阈值必须拒绝拼接、回退整句。
- **shadow 尾延迟不在打分条数**：中句只显示 20 条、base 初筛 200 条都把 P95 留在 723~726ms；真正成本是首次 `shadowCtx_->candidates()` 的整串枚举。优化要先拆开枚举与打分计时。

## shadow 解码搬后台线程（v0.9.219）

- **后台线程只解决 UI 停顿，不减少总 CPU 工作量**：2 核 VM 上 worker 与主线程/xdotool/GTK 抢 CPU，P50 仍约 488ms；P95/P99 才会明显下降（642→598、774→648ms）。
- **不能只保留最新一条请求让 worker 跳键**：30→49 字母一次追加会让 libime 返回空候选，400 句 Top1 5.25%、候选池均值 3.0，空格最终提交拼音。跳键必须整串重建，或至少补空结果重建。
- **静默合并的“大跳阈值”决定质量**：阈值 +4 时 wiki 100 句 Top1 从 20.00 掉到 11.00%，因为频繁整串重建把最终快照拖过提交等待；+12 并保留追加后空结果整串重建，wiki 恢复 20.00/34.00，与 v0.9.218 逐项一致。
- **UI 只读完成快照，提交前最多等一次**：空格 `waitForShadowCurrent(50)`，数字/点击 20ms；超时就 `invalidateShadow()` 回退主 context，绝不能拿上一键候选上屏。
- **worker 不碰 `InputContext`/`InputPanel`**：算完通过 `postShadowRefresh()` 投递 one-shot 到 fcitx 主循环，主循环里才 `syncShadowSnapshot()` + `refreshUI()`。
- **线程生命周期**：`PinyinIMEState` 析构先置停止位、清 pending、`notify_all`、`join`，再让成员 `shadowCtx_` 析构；不要 detach，否则 worker 可能在 type() 时读悬垂 context。
- **多输入上下文首次懒加载要加锁**：`ensureShadowIME()` 用独立 `shadowImeMutex_`，否则两个 worker 同时构造 shadow 词典/LM。

## 长输入主 context 冻结（v0.9.220）

- **单份解码上下文**：≥30 字母后主 `context_` 冻结，只追加 `longRaw_`；shadow worker 独占解码。UI 只读完成快照，`refreshUI` 长态跳过主候选枚举和云缓存。
- **预编辑串要独立保存**：`activeInputText()` 长态返回 `longRaw_`，短态返回 `context_.preedit()`；`activeCompact()` 统一去 `'`/空格。任何提交/等待/页数计算都走这两个入口，别再直接读 `context_.preedit()`。
- **退格跌破阈值要重建**：长态只 pop `longRaw_`；<30 时 `ctx.clear()+type(raw)` 重建主 context 并退出长态，否则主候选还停在 30 字母前缀。
- **M3 纠错必须跳过长态**：纠错块会 `ctx.clear()+重打`，直接破坏冻结主 context。
- **冻结捕获要处理 `ü`**：`longRawFromPreedit` 把 UTF-8 `ü/Ü` 归一为 `v`，保留字母和隔音符；漏掉会让 `lv` 长句少字母，质量掉 0.4pp。
- **回退逐字母补齐**：shadow 超时/空候选时，从冻结前缀逐字母追加后缀；`clear()+整串 type` 与历史逐键状态不等价，但逐字母补齐只在回退路径，不影响热路径。

## shadow 线程的 TSan 门禁（v0.9.222）

- **TSan 必须测真实 state，不要只测一个简化队列**：`shadow_tsan_test` 直接构造 `PinyinIMEEngine`/`PinyinIMEState`，走真实 `requestShadowBuild()`、`waitForShadowCurrent()`、`invalidateShadow()`、`resetState()` 和析构 join；否则测不到请求槽/快照代数/worker 生命周期的交互。
- **测试夹具不要并发构造 `fcitx::InputContext`**：首轮 TSan 在 `libFcitx5Core` 报竞争，own 栈落在 `makeState()`；根因是两个测试线程同时 `new TestInputContext`。fcitx 的 `InputContext`/`InputContextManager` 只允许主线程构造。改成主线程建一个 IC、两个线程只并发构造/析构 `PinyinIMEState` 后干净。
- **测试输入要同时更新 `longRaw_`**：直接 `requestShadowBuild(compact)` 只改请求槽，`waitForShadowCurrent()` 的 `activeCompact()` 仍读旧 `longRaw_`，会误报“快照丢失”。夹具必须模拟真实按键：先写 `longRaw_` 再发请求。
- **冷启动等待不能按 native 估算**：TSan 下首轮 shadow 解码/CharLM 打分明显变慢；先做一次不计断言的 warmup，再把各用例等待放到 3s，避免把 TSan 慢速误判成产品丢快照。
- **析构/重置用例用探针而不是 sleep**：`testInDecode_` 在 `type()` 前后置位，确保“worker 正在解码”时执行 `delete`/`reset`；仅靠 sleep 会随机测到空闲状态。
- **测试探针只放宏内**：`PINYINIME_ENABLE_TEST_HOOKS` 默认不定义，friend/atomic 探针不进入产品 `.so`；`resetState()` 拆分保持产品 `reset()` 的 UI 行为。
- **TSan 通过不等于可以 detach**：本轮验证的是当前 join 协议；任何把 `shadowWorker_` 改成 detach、或让 worker 直接碰 InputPanel 的改动，都要重跑 8 类用例。
- **CI 里 TSan 放 build-eval**：GitHub 的 `build-eval` 已装 libime/fcitx5 依赖，追加 `scripts/tsan_test.sh` 即可；单独 job 会重复 apt 安装。

## 冷首预热（v0.9.255）

- **冷首贵在 libime 词典/LM 首次触达，不是 refreshUI**：0.9.254 的 30 独立进程冷首 `ctx.type('z')` 为 6.942/7.916ms，稳态 4.243/4.949ms；预热一次后冷首 4.479/5.021ms，基本回到稳态。
- **预热要放在 addon 构造、`registerProperty()` 之前**：构造临时 `libime::PinyinContext`，`type("z")` 后 `clear()`；不要在 `keyEvent()` 的懒加载 `ensureDataLoaded()` 里做，否则 8–9ms 会直接进入首键。
- **预热自身是启动成本**：30 进程 P50 8.100ms / P95 9.247ms（max 10.883ms）；不能算进按键延迟门，也不要在 `refreshUI()` 里重复做。
- **临时 context 不碰用户数据**：不提交、不学习，`type` 后立即 `clear()`；DataDir 缺失时跳过，保留原来的懒加载兜底。
- **20 用例 cold 不能替代 30 进程冷启动**：20 用例是逐用例首键，17 条同进程；严格冷启动必须 30 个独立进程、每进程一键。
- **启动增量别拿 `warmup` 日志当全部**：v0.9.255 实测 `startup warmup type(z)` 8.281/9.546ms，但 addon 整段还受词典/LM 加载影响；纯增量看 `loaded lm → pinyinime Loaded` 的 8.659/9.981ms vs 0.082/0.109ms。
