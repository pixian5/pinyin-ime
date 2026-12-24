/*
 * pinyin-ime — Fcitx5 addon（输入法引擎）
 *
 * 把 libime 的拼音解码（PinyinIME + PinyinContext）接进 Fcitx5 框架，注册一个
 * 「pinyinime」输入法。这是本项目从「命令行输入法」走向「系统级输入法」的落地件。
 *
 * 架构（对照 fcitx5 官方 keyboard addon 的成熟骨架）：
 *   PinyinIMEEngine : InputMethodEngine   —— 每个 addon 一个，持共享的
 *       libime::PinyinIME（词典 + 语言模型，跨输入上下文共享）。
 *   PinyinIMEState  : InputContextProperty —— 每个输入上下文一个，持独立的
 *       libime::PinyinContext（候选 / 预编辑 / 选中状态）。
 *
 * 许可：跟随项目与 fcitx5 / libime（LGPL-2.1-or-later）。
 */
#ifndef _FCITX_MODULES_PINYINIME_PINYINIME_H_
#define _FCITX_MODULES_PINYINIME_PINYINIME_H_

#include <fcitx-config/configuration.h>
#include <fcitx-config/iniparser.h>
#include <fcitx-config/option.h>
#include <fcitx-utils/i18n.h>
#include <fcitx-utils/key.h>
#include <fcitx-utils/event.h>
#include <fcitx/event.h>
#include <fcitx/inputcontextproperty.h>
#include <fcitx/inputmethodengine.h>
#include <fcitx/instance.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include <libime/core/userlanguagemodel.h>
#include <libime/pinyin/pinyincontext.h>
#include <libime/pinyin/pinyindictionary.h>
#include <libime/pinyin/pinyinime.h>
#include <libime/pinyin/shuangpinprofile.h>

// v0.9.175: 云拼音客户端（独立编译单元，逐步从 quick_input.h 万能头里拆出来）
#include "cloud_pinyin.h"
#include "char_lm.h"
#include "mmap_text_dict.h"

namespace fcitx {

FCITX_CONFIGURATION(
    PinyinIMEConfig,
    Option<int> nbest{this, "NBest", _("Number of candidates"), 45};
    Option<int> pageSize{this, "PageSize", _("Candidates per page"), 5};
    Option<std::string> dataDir{this, "DataDir", _("Data directory"),
                                "/root/.local/pinyin-ime/share/libime"};
    Option<std::string> userDataDir{
        this, "UserDataDir", _("User data directory"),
        "~/.local/share/pinyin-ime"};
    Option<std::string> extraDictText{
        this, "ExtraDictText", _("Extra text dictionary (mmap sharded)"), ""};
    Option<bool> enableFuzzy{this, "EnableFuzzy", _("Enable fuzzy pinyin"),
                             false};
    Option<bool> fuzzyZ_ZH{this, "FuzzyZ_ZH", _("z <-> zh"), false};
    Option<bool> fuzzyC_CH{this, "FuzzyC_CH", _("c <-> ch"), false};
    Option<bool> fuzzyS_SH{this, "FuzzyS_SH", _("s <-> sh"), false};
    Option<bool> fuzzyL_N{this, "FuzzyL_N", _("l <-> n"), false};
    Option<bool> fuzzyL_R{this, "FuzzyL_R", _("l <-> r"), false};
    Option<bool> fuzzyF_H{this, "FuzzyF_H", _("f <-> h"), false};
    Option<bool> fuzzyAN_ANG{this, "FuzzyAN_ANG", _("an <-> ang"), false};
    Option<bool> fuzzyEN_ENG{this, "FuzzyEN_ENG", _("en <-> eng"), false};
    Option<bool> fuzzyIN_ING{this, "FuzzyIN_ING", _("in <-> ing"), false};
    Option<bool> fuzzyIAN_IANG{this, "FuzzyIAN_IANG", _("ian <-> iang"), false};
    Option<bool> fuzzyU_OU{this, "FuzzyU_OU", _("u <-> ou"), false};
    Option<bool> fuzzyUAN_UANG{this, "FuzzyUAN_UANG", _("uan <-> uang"), false};
    Option<bool> fuzzyV_U{this, "FuzzyV_U", _("v <-> u"), false};
    Option<bool> fuzzyVE_UE{this, "FuzzyVE_UE", _("ve <-> ue"), false};
    Option<bool> enableCorrect{
        this, "EnableCorrect", _("Enable M3 spelling correction"), false};
    Option<bool> enableShuangpin{
        this, "EnableShuangpin", _("Enable double pinyin (shuangpin)"), false};
    Option<std::string> shuangpinScheme{
        this, "ShuangpinScheme", _("Double pinyin scheme (xiaohe/ziranma/ms/ziguang/abc/zhongwenzhixing/pinyinjiajia/gb)"),
        "xiaohe"};
    // v0.9.175: 云拼音（默认关闭，接口协议见 cpp/cloud_pinyin.h）
    Option<bool> cloudPinyin{this, "CloudPinyin", _("Enable cloud pinyin"), false};
    Option<std::string> cloudEndpoint{
        this, "CloudEndpoint", _("Cloud pinyin endpoint (full URL)"), ""};
    Option<std::string> cloudApiKey{this, "CloudApiKey",
                                    _("Cloud pinyin API key (Bearer)"), ""};
    Option<int> cloudTimeoutMs{this, "CloudTimeoutMs",
                               _("Cloud pinyin timeout (ms)"), 1500};);

class PinyinIMEEngine;

// v0.9.219：shadow 工作线程完成后发布给 UI 的只读快照。
// 主线程只读快照，不碰 shadow context；线程内计算的候选/拼音串/代数
// 一次性拷贝到这里，避免 UI 读到半成品。
struct ShadowSnapshot {
    std::vector<std::string> candidates;
    std::string key;
    uint64_t generation = 0;
    bool active = false;
    // v0.9.223：诊断用。记录发起这次 shadow 请求的单调时间，主循环
    // 刷新完候选窗后据此算 request→UI 的端到端延迟；正常构建只多存
    // 一个 time_point，不改变候选/提交路径。
    std::chrono::steady_clock::time_point requestedAt{};
    // v0.9.233：纯 profiling 时间戳，用于把 request→可见拆成排队/计算/等待/UI。
    std::chrono::steady_clock::time_point workerStartAt{};
    std::chrono::steady_clock::time_point publishedAt{};
    mutable std::atomic<bool> uiProfileLogged{false};
};

// v0.9.216：shadow 候选的 CharLM 分数缓存。整句分数只算一次；输入新增
// 一个字时，用旧候选的句尾上下文只补算新增字符的 n-gram。缓存按 FIFO
// 限制条数，避免长会话无限增长。
struct ShadowScoreCache {
    std::unordered_map<std::string, pinyin_ime::CharLM::ScoreSnapshot> entries;
    std::deque<std::string> fifo;
    size_t limit = 8192;

    float score(pinyin_ime::CharLM *lm, const std::string &text);
    void clear();
};

class PinyinIMEState : public InputContextProperty {
    // v0.9.222：仅 TSan 自测构建打开，允许测试夹具访问线程/请求槽内部状态。
#ifdef PINYINIME_ENABLE_TEST_HOOKS
    friend class PinyinIMEStateTester;
    friend class PinyinIMEEngineTester;
#endif
public:
    PinyinIMEState(PinyinIMEEngine *engine, InputContext *inputContext);
    ~PinyinIMEState() override;

    // 清空当前输入状态并清掉 UI。
    void reset();
    // 重建候选（更新 page_/maxPage_），并刷新 preedit + candidate UI。
    void refreshUI();
    // 选中第 idx（全局索引，已含翻页偏移）个候选；整句选完即上屏。
    void selectCandidate(size_t idx);
    // 翻页：dir=-1 上一页 / +1 下一页。
    void flipPage(int dir);

    PinyinIMEEngine *engine_;
    InputContext *inputContext_;
    libime::PinyinContext context_;
    size_t page_ = 0;
    size_t maxPage_ = 0;
    // v0.9.175 云候选：第 0 页尾部预留槽位数，及云候选在索引空间里的起点
    size_t cloudShift_ = 0;
    size_t cloudIdxBase_ = SIZE_MAX;

    // 本地候选在索引空间里的起点/本页容量（第 0 页少 cloudShift_ 个）
    size_t localBegin() const {
        const size_t ps = pageSize();
        return page_ == 0 ? 0 : (ps - cloudShift_) + (page_ - 1) * ps;
    }
    size_t localPageCapacity() const {
        const size_t ps = pageSize();
        return page_ == 0 ? ps - cloudShift_ : ps;
    }
    KeyList selectionKeys_;
    // 候选焦点（页内 0..pageSize-1）：Ctrl+←/→ 移动，空格上屏焦点候选（默认 0=首选）。
    size_t candFocus_ = 0;
    // 简拼 boost：候选 boostSwap_ 与 0 交换显示（0=不交换），与 CLI 行为一致
    size_t boostSwap_ = 0;
    // boost 插入：预设词不在候选列表时，插入首位显示（空=不插入）
    std::string boostInsertWord_;
    // v0.9.249：文本词库前缀/简拼可能命中多个词（如 tameq → 4 个），
    // 单个 boostInsertWord_ 只能展示第一条；这里把前 N 条一起插入候选窗，
    // 让用户能看见并用数字键选择，而不是把未命中当命中。
    std::vector<std::string> textBoostWords_;
    size_t textBoostIdxBase_ = SIZE_MAX;

    // 中英切换（Tab）/ 中文标点（双/单引号智能配对）会话状态。
    bool englishMode_ = false;
    bool quoteOpen_ = false;
    bool singleQuoteOpen_ = false;
    std::string engBuf_;
    std::string rawInput_;  // 原始输入（未纠错），用于中英自动混输判断
    // v0.9.220：长输入只让 shadow context 解码。到 30 字母后主 context
    // 冻结在阈值前缀，longRaw_ 保存之后的原始字母/隔音符，UI 预编辑、
    // 退格和重建都读它，避免同一串拼音在主/shadow 各解码一遍。
    bool longMode_ = false;
    std::string longRaw_;
    // 当前预编辑原文：长输入取 longRaw_，短输入取主 context。
    std::string activeInputText() const;
    // 当前紧凑拼音串（去掉 ' 和空格），供 shadow 请求/提交/云查询共用。
    std::string activeCompact() const;
    // v0.9.330：纠错预览上下文。原始 context_ 保持用户实际输入，候选/选词
    // 改读 correctionCtx_；这样纠错不会在逐键阶段污染原文，数字/空格/点击
    // 又都基于同一份纠错候选。
    libime::PinyinContext &uiContext() {
        return correctionActive_ && correctionCtx_ ? *correctionCtx_ : context_;
    }
    const libime::PinyinContext &uiContext() const {
        return correctionActive_ && correctionCtx_ ? *correctionCtx_ : context_;
    }
    // 退出长输入态并清空 longRaw_；不负责重建主 context。
    void exitLongMode();
    // 长输入 shadow 不可用时，按 longRaw_ 从冻结前缀补齐主 context 再回退。
    void rebuildMainForLongFallback();
    // 表情选择（Ctrl-E）：1-9 选表情，[,]/[.] 翻页，Esc/Ctrl-E 返回中文。
    bool emojiMode_ = false;
    // 双拼运行时开关（Ctrl+Shift+S 切换，初始值来自配置）
    bool shuangpinEnabled_ = false;
    size_t emojiPage_ = 0;
    int emojiCategory_ = 0;      // v0.9.161: 表情分类
    bool emojiSearchMode_ = false; // v0.9.161: 表情搜索
    std::string emojiSearchBuf_;   // v0.9.161: 搜索缓冲
    std::string skinName_;          // v0.9.162: 皮肤名称
    // v 模式（搜狗式符号输入）：输入 v 后跟数字/字母进入符号选择。
    bool vMode_ = false;
    std::string vModeSub_;    // v 后的子输入（如 "1"）
    size_t vModePage_ = 0;    // v 模式翻页
    // 误上屏撤回栈：(上屏文本, 拼音串)，最近在上；deactivate（失焦）时清空。
    std::vector<std::pair<std::string, std::string>> undoStack_;

    size_t pageSize() const;
    // v0.9.197：字符 trigram 重排后的「显示位置 → 原始候选索引」映射。
    // 空/未启用时保持 libime 原顺序；启用时 selectCandidate 必须先做一次映射。
    std::vector<size_t> displayToRaw_;
    bool rerankActive_ = false;
    // v0.9.213：长句 shadow 候选空间。active 时显示与选择都走 shadowCands_。
    bool shadowActive_ = false;
    bool shadowDirty_ = false;
    std::vector<std::string> shadowCands_;
    // 以下三个成员只允许 shadowWorkerLoop 线程访问，主线程不得读写。
    std::unique_ptr<libime::PinyinContext> shadowCtx_;
    std::string shadowTyped_;
    ShadowScoreCache shadowScoreCache_;
    // v0.9.216：同一拼音串重绘时直接复用上次完整候选，不重复打分。
    // v0.9.219：主线程只用它判断当前显示快照是否对应最新 compact。
    std::string shadowCandsKey_;
    // v0.9.175 云拼音：当前拼音串对应的云候选（只在第 0 页追加到本地候选之后）
    std::vector<std::string> cloudWords_;
    // 触发一次后台云查询（同一拼音在引擎层去重，不会重复发请求）
    void kickCloudQuery();
    // 上屏一段已提交文本（整句 / 英文整行 / 标点），清面板并 commitString。
    void commitText(const std::string &text);
    // v0.9.228：跨句上下文。记录最近一次上屏文本的尾部两个字，作为下一句
    // 重排的语篇条件；只在主线程读写，只在 空格/数字键提交路径上更新。
    std::string contextTail() const;
    // 上屏中文标点：打拼音中先上屏首选，空闲直接上屏。
    void commitPunctuation(const std::string &fullwidth);
    // 误上屏撤回（Ctrl-Z）：通知应用删除刚上屏的文本、恢复拼音重新编辑。
    void undoLastCommit();
    // v0.9.219：把工作线程最新完成快照同步到 UI 可见字段。只在主线程调用。
    // v0.9.234：返回 true 表示本次真的换上了新快照（调用方据此决定是否重绘）。
    bool syncShadowSnapshot();
    void profileShadowUiLag();
    // v0.9.232：日常可用性测量（只打点，不改算法）。按键→候选刷新、
    // 选词键→commitString 两段延迟；长句仍用 profileShadowUiLag 的 ui_lag。
    void noteProfileKey();
    void profileKeyLag(size_t candidates);
    void profileCommitLag(size_t chars);
    // v0.9.219：空格/数字键提交前等待当前拼音串的 shadow 快照；
    // 返回 true 表示已拿到与当前 compact 完全一致的候选。
    // 超时返回 false，并让调用方回退到主 context，绝不能拿旧串候选上屏。
    bool waitForShadowCurrent(size_t timeoutMs = 50);
    // v0.9.219：作废当前 shadow 结果并让工作线程丢弃在飞任务。
    void invalidateShadow();

private:
    // v0.9.236：X11 零高度 caret 的延后规范化（post event 必须持有）。
    std::unique_ptr<fcitx::EventSource> cursorFixSource_;
    // v0.9.222：把 reset 的状态清理与 UI 刷新拆开；自测在无 InputContext
    // 的环境下只调用 resetState()，产品 reset() 行为保持不变。
    void resetState();
    void updateUI();
    // v0.9.330：按当前原始输入重建纠错预览；不修改 context_。
    void rebuildCorrectionPreview();
    void ensureShadowWorker();
    void requestShadowBuild(const std::string &compact);
    void shadowWorkerLoop();

    // v0.9.219：shadow 常驻工作线程与请求槽。请求只保留最新一条，
    // 连续快速按键时旧请求会被覆盖，避免排队放大延迟。
    std::thread shadowWorker_;
    std::mutex shadowRequestMutex_;
    std::condition_variable shadowRequestCv_;
    std::string shadowRequestCompact_;
    // v0.9.228：发起请求时的跨句上下文尾巴。主线程写、worker 只读拷贝，
    // 与 compact 一起受 shadowRequestMutex_ 保护。
    std::string shadowRequestContext_;
    uint64_t shadowRequestGeneration_ = 0;
    uint64_t shadowRequestSeq_ = 0;
    bool shadowRequestPending_ = false;
    std::chrono::steady_clock::time_point shadowRequestAt_;
    bool shadowStop_ = false;
    // 快照发布/等待用同一把锁；generation 用原子量供工作线程快速判废。
    std::mutex shadowSnapshotMutex_;
    std::condition_variable shadowResultCv_;
    std::shared_ptr<const ShadowSnapshot> shadowSnapshot_;
    std::atomic<uint64_t> shadowGeneration_{0};
    // v0.9.330：纠错预览（主线程独占）。correctionSource_ 是原始紧凑拼音，
    // 同一串重复 refresh 时直接复用，避免每次 UI 刷新都重建解码上下文。
    std::unique_ptr<libime::PinyinContext> correctionCtx_;
    bool correctionActive_ = false;
    std::string correctionSource_;
    // v0.9.232：可用性打点状态，仅主线程读写。
    std::chrono::steady_clock::time_point profileKeyAt_{};
    bool profileKeyPending_ = false;
    bool profileCommitPending_ = false;
    size_t profileKeyLen_ = 0;
#ifdef PINYINIME_ENABLE_TEST_HOOKS
    // 自测专用：让析构/重置用例确定 worker 已进入解码，而不是盲等。
    std::atomic<bool> testInDecode_{false};
    std::atomic<size_t> testTypeCount_{0};
#endif
};

class PinyinIMEEngine final : public InputMethodEngine {
#ifdef PINYINIME_ENABLE_TEST_HOOKS
    friend class PinyinIMEEngineTester;
#endif
public:
    PinyinIMEEngine(Instance *instance);
    ~PinyinIMEEngine() override;

    void keyEvent(const InputMethodEntry &entry, KeyEvent &keyEvent) override;
    std::vector<InputMethodEntry> listInputMethods() override;
    void deactivate(const InputMethodEntry &entry,
                    InputContextEvent &event) override;
    void reset(const InputMethodEntry &entry, InputContextEvent &event) override;

    const PinyinIMEConfig &config() const { return config_; }
    const Configuration *getConfig() const override { return &config_; }
    void setConfig(const RawConfig &config) override {
        config_.load(config, true);
        safeSaveAsIni(config_, "conf/pinyinime.conf");
        reloadConfig();
    }
    void reloadConfig() override;

    libime::PinyinIME *ime() { return ime_.get(); }
    pinyin_ime::CharLM *charLM() { return charLM_.get(); }
    // v0.9.213：长句 shadow 解码器（独立 PinyinIME，避免动主 context）。
    bool ensureShadowIME();
    libime::PinyinIME *shadowIME() { return shadowIme_.get(); }
    // v0.9.228：跨句上下文按输入上下文（IC uuid）记住最近上屏的尾部文本。
    // 放在 engine 上而不是 State 上：提交后 fcitx 可能重建 State，放 State
    // 会丢上下文（v0.9.228 实测 req 的 tail 恒为空就是这个问题）。
    void noteCommit(const ICUUID &uuid, const std::string &text);
    std::string contextTailFor(const ICUUID &uuid) const;
    // v0.9.197：重排池大小与 libime 的 nbest 保持一致（至少 10 个整句候选）
    size_t rerankPool() const {
        return std::max<size_t>(10, config().nbest.value());
    }
    // 用户词库 / 自学习历史落盘（destructor 与 deactivate 时调用）。
    void saveUserData();
    // v0.9.650：选词后不再立刻全量重写两个文件，只置脏标记；真正落盘推迟到「空闲」时。
    // 起因（实测）：saveUserData() 每次全量写 user.history + user.dict，而它挂在
    // selectCandidate（每次上屏一个词）上 —— 容器盘实测 1000 词 17.4ms / 1 万词 21.7ms /
    // 5 万词 42.7ms，而逐键 p95 目标是 3.075ms。用户每上屏一个词顿一下，SSD 也在被反复磨。
    // 现在的策略：Stop typing 800ms 后的第一个按键落盘；连续打字时最多每 10s 强制落一次
    // （崩溃最多丢 10s 学习数据，deactivate/destruct 仍无条件落盘，与官方 fcitx5 延迟保存同思路）。
    void markUserDataDirty() { userDataDirty_ = true; }
    void saveUserDataIfIdle();
    // v0.9.248：文本大词库查询。空/未就绪返回空，绝不阻塞首键。
    // v0.9.249：allowLoose=true 时支持前缀/简拼；只允许在“非完整拼音”输入上调用，
    // 避免 nihao 这类合法全拼被随机前缀词占首位。
    std::vector<std::string> extraTextCandidates(const std::string &input,
                                                 size_t limit = 10,
                                                 bool allowLoose = false);
    bool extraTextReady() const { return extraTextReady_.load(); }

    auto factory() { return &factory_; }
    Instance *instance() { return instance_; }
    // v0.9.175 云拼音客户端（配置启用时非空；线程共享，查询在后台线程执行）
    std::shared_ptr<pinyinime::CloudPinyinClient> cloudClient() { return cloud_; }
    // 标记/查询某拼音是否已有后台请求在飞（线程安全）
    bool cloudMarkInFlight(const std::string &py);
    void cloudClearInFlight(const std::string &py);
    // v0.9.192：云候选回填后「投递到主循环」的 EventSource。
    // fcitx 的 addPostEvent 返回 unique_ptr，析构即注销事件；以前直接丢弃返回值，
    // 结果是回调永远不触发——云候选到了也不刷新候选窗。这里由 engine 持有，
    // 后台线程写入、主线程事件循环执行，故加锁。
    void keepCloudRefreshSource(std::unique_ptr<fcitx::EventSource> source);
    // v0.9.219：shadow 工作线程完成后把「同步快照 + 刷新候选窗」投递回主循环。
    // 工作线程不能直接碰 InputContext / InputPanel。
    void postShadowRefresh();
    void keepShadowRefreshSource(std::unique_ptr<fcitx::EventSource> source);

private:
    bool ensureDataLoaded();

    Instance *instance_;
    std::mutex cloudSourceMutex_;
    std::unique_ptr<fcitx::EventSource> cloudRefreshSource_;
    std::mutex shadowSourceMutex_;
    std::unique_ptr<fcitx::EventSource> shadowRefreshSource_;
    // v0.9.234：worker 发布快照后写 pipe 唤醒主循环（addPostEvent/定时器在空闲时都不可靠）。
    int shadowWakeFds_[2] = {-1, -1};
    std::unique_ptr<fcitx::EventSourceIO> shadowWakeSource_;
    std::mutex shadowImeMutex_;
    PinyinIMEConfig config_;
    std::unique_ptr<libime::PinyinIME> ime_;
    std::unique_ptr<libime::PinyinIME> shadowIme_;
    // v0.9.228：IC uuid → 最近上屏尾部文本。只在主线程读写，一把短锁兜底
    // （同一 engine 可能被多个 IC 共享）。
    mutable std::mutex commitCtxMutex_;
    std::unordered_map<std::string, std::string> commitCtx_;
    std::string lmPath_;
    std::string dictPath_;
    std::unique_ptr<pinyin_ime::CharLM> charLM_;
    std::shared_ptr<pinyinime::CloudPinyinClient> cloud_;
    std::mutex cloudMutex_;
    std::unordered_set<std::string> cloudInFlight_;
    std::string userHistPath_, userDictPath_;
    // v0.9.662：用户数据目录（落盘失败标记 .save-failed 放在这里，跨会话提示用）
    std::string userDataDir_;
    // v0.9.649：用户自定义快捷词文件（CLI --phrase-add/--phrase-del 维护的那个）。
    // 之前 addon 只查内置 26 条内置短语，用户自己加的短语在真实输入法里**完全不生效**，
    // 只有 CLI 交互模式能用 —— 维护工具和使用入口之间断了。这里补上，路径与 CLI 完全一致。
    std::string userPhrasePath_;
    // v0.9.650：用户数据延迟落盘的状态位（见 markUserDataDirty 的说明）。
    bool userDataDirty_ = false;
    std::chrono::steady_clock::time_point lastKeyTime_{};
    std::chrono::steady_clock::time_point lastUserDataSave_{};
    // v0.9.654：落盘失败（磁盘满 / 目录只读 / HOME 被 remount 成只读）的状态。
    // 以前失败也照样清脏标记 → 这批学习数据直接放弃，用户完全无感（日志里的 WARN
    // 没人看）。现在失败保留脏标记并退避重试，且第一次失败必须明确告警一次。
    std::chrono::steady_clock::time_point lastUserDataSaveFail_{};
    std::chrono::steady_clock::time_point lastUserDataFailLog_{};
    int userDataSaveFailStreak_ = 0;
    // v0.9.248：大文本词库后台 mmap/扫描，首键不被 50 万词阻塞。
    std::shared_ptr<MmapTextDict> extraText_;
    std::mutex extraTextMutex_;
    std::thread extraTextThread_;
    std::atomic<bool> extraTextReady_{false};
    std::atomic<bool> extraTextStop_{false};
    bool extraTextLoading_ = false;
    void startExtraTextLoad(const std::string &path);
    // v0.9.652：三项「目录/词库」配置只在 ensureDataLoaded() 里读一次，改完保存此前
    // 毫无反应（用户会以为改坏了）。这里存下「真正生效的值」，reloadConfig 才能对比。
    std::string loadedDataDir_;
    std::string loadedUserDataDir_;
    std::string loadedExtraDictText_;
    void applyExtraTextChange(const std::string &newPath);
    FactoryFor<PinyinIMEState> factory_{
        [this](InputContext &ic) {
            // 关键：InputContext 创建时会为所有已注册 factory 建 property，
            // 此刻必须保证引擎数据已加载（否则 PinyinIMEState 用空引擎构造、
            // 后续 keyEvent 访问 context_ 即崩溃）。
            ensureDataLoaded();
            return ime_ ? new PinyinIMEState(this, &ic) : nullptr;
        }};
};

} // namespace fcitx

#endif // _FCITX_MODULES_PINYINIME_PINYINIME_H_