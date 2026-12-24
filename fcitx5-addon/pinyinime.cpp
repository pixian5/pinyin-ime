#include <fcntl.h>
#include <unistd.h>
/*
 * pinyin-ime — Fcitx5 addon 实现。
 * 说明见 pinyinime.h。
 */
#include "pinyinime.h"

#include <fcitx-utils/key.h>
#include <fcitx-utils/keysym.h>
#include <fcitx-utils/log.h>
#include <fcitx-utils/macros.h>

#include <fcitx/addonfactory.h>
#include <fcitx/addonmanager.h>
#include <fcitx/candidatelist.h>
#include <fcitx/inputpanel.h>
#include <fcitx/text.h>
#include <fcitx/userinterface.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <ctime>
#include <exception>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include <fcitx-utils/event.h>

#include <libime/pinyin/pinyinencoder.h>

#include "emoji_list.h"
#include "pinyin_corrector.h"
#include "abbr_presets.h"
#include "data_fingerprint.h"
#include "quick_input.h"
#include "userdata_durability.h"  // v0.9.662：fsync + 落盘失败标记（跨会话）；v0.9.664 加坏文件备份修剪

namespace fcitx {

namespace {

constexpr char kConfFile[] = "conf/pinyinime.conf";

// 把路径里开头的 ~ 展开成 $HOME。
std::string expandHome(const std::string &path) {
    if (!path.empty() && path[0] == '~' &&
        (path.size() == 1 || path[1] == '/')) {
        if (const char *home = std::getenv("HOME"); home && *home) {
            return std::string(home) + path.substr(1);
        }
    }
    return path;
}

bool fileExists(const std::string &path) {
    if (path.empty()) {
        return false;
    }
    std::error_code ec;
    return std::filesystem::is_regular_file(path, ec);
}

// v0.9.664：坏文件备份保留份数（超出按 mtime 从旧到新删）。
constexpr size_t kCorruptKeep = 5;

// v0.9.653：坏文件备份用的时间戳（本地时间 YYYYMMDD-HHMMSS）。
// 只用于拼备份文件名，不参与任何逻辑判断。
std::string corruptStamp() {
    const std::time_t now = std::time(nullptr);
    std::tm tmv{};
    if (localtime_r(&now, &tmv) == nullptr) {
        return "00000000-000000";
    }
    char buf[32] = {0};
    if (std::strftime(buf, sizeof(buf), "%Y%m%d-%H%M%S", &tmv) == 0) {
        return "00000000-000000";
    }
    return buf;
}

// v0.9.653：加载失败的坏文件不删、不覆盖，改名成 <原名>.corrupt-<时间> 留在原目录。
// 为什么改名而不是删掉：user.dict 是用户唯一无法重建的数据，坏文件里往往还有能救出的
// 部分（比如截断在最后几个词），用户/维护者还能拿它做手工恢复；直接删才是真的没了。
// 返回 true 表示确实改名成功（日志里会打新路径，用户能照着找）。
bool quarantineCorruptFile(const std::string &path, const std::string &stamp,
                           const char *what, const char *why) {
    const std::string backup = path + ".corrupt-" + stamp;
    std::error_code ec;
    std::filesystem::rename(path, backup, ec);
    if (ec) {
        // 备份失败也只能继续启动：加载失败不该把整个输入法拖死。
        FCITX_WARN() << "pinyinime: " << what
                     << " 加载失败（" << why << "），且无法改名为 " << backup
                     << "：" << ec.message()
                     << "；原文件保留在原处，下次启动仍会尝试加载它";
        return false;
    }
    FCITX_WARN() << "pinyinime: " << what << " 加载失败（" << why
                 << "），坏文件已保留为 " << backup
                 << "；本次以空词库启动，新学的词会写入 " << path;
    // v0.9.664：备份留最近 5 份就够（够救数据、够对比），反复坏文件不再无限攒。
    // 目录/文件名拆开传给 prune：只清 "<原名>.corrupt-*" 且是普通文件的条目。
    const std::filesystem::path p(path);
    const size_t pruned = pinyin_ime::prune_corrupt_backups(
        p.parent_path().string(), p.filename().string(), kCorruptKeep);
    if (pruned > 0) {
        FCITX_WARN() << "pinyinime: 旧坏文件备份已清理 " << pruned
                     << " 份（保留最近 " << kCorruptKeep << " 份）";
    }
    return true;
}

// v0.9.332：随包安装的小型补充词典（data/lexicon.txt）。
// 不直接用 PinyinDictionary::load(UserDict, ...) —— 那会把用户自学习词库
// 整份覆盖掉；这里逐条 addWord 到 UserDict，与已有用户词合并。
std::string findBundledLexicon(const std::string &dataDir) {
    std::vector<std::string> candidates;
    if (!dataDir.empty()) {
        // 默认 DataDir=/usr/share/libime，补充词典在 /usr/share/pinyin-ime；
        // 保留相对路径写法，允许自定义 DataDir 把 pinyin-ime 数据放在旁边。
        candidates.push_back(dataDir + "/../pinyin-ime/lexicon.txt");
        candidates.push_back(dataDir + "/pinyin-ime/lexicon.txt");
    }
    candidates.push_back("/usr/share/pinyin-ime/lexicon.txt");
    candidates.push_back("/usr/local/share/pinyin-ime/lexicon.txt");
    for (const auto &path : candidates) {
        if (fileExists(path)) {
            return path;
        }
    }
    return {};
}

size_t loadBundledLexicon(libime::PinyinIME *ime, const std::string &path) {
    if (ime == nullptr || path.empty()) {
        return 0;
    }
    std::ifstream in(path);
    if (!in) {
        return 0;
    }
    size_t loaded = 0;
    size_t skipped = 0;
    std::string line;
    while (std::getline(in, line)) {
        if (!line.empty() && line.back() == '\r') {
            line.pop_back();
        }
        const auto first = line.find_first_not_of(" \t");
        if (first == std::string::npos || line[first] == '#') {
            continue;
        }
        std::istringstream iss(line);
        std::string word;
        std::string pinyin;
        float cost = 1.0f;
        if (!(iss >> word >> pinyin)) {
            ++skipped;
            continue;
        }
        if (!(iss >> cost)) {
            // 缺省代价取 1.0：libime 文本词典里 0 与系统词的相对强弱
            // 取决于具体词频，补充词给 1.0 才能稳定参与排序（实测
            // bingmeishi 由第 4 升到第 1）。
            cost = 1.0f;
        }
        try {
            ime->dict()->addWord(libime::PinyinDictionary::UserDict, pinyin,
                                 word, cost);
            ++loaded;
        } catch (const std::exception &e) {
            ++skipped;
            FCITX_WARN() << "pinyinime: bundled lexicon skip invalid word="
                         << word << " pinyin=" << pinyin
                         << " error=" << e.what();
        } catch (...) {
            ++skipped;
            FCITX_WARN() << "pinyinime: bundled lexicon skip invalid word="
                         << word << " pinyin=" << pinyin << " error=unknown";
        }
    }
    if (loaded > 0) {
        FCITX_INFO() << "pinyinime: bundled lexicon loaded words=" << loaded
                     << " path=" << path;
    }
    if (skipped > 0) {
        FCITX_WARN() << "pinyinime: bundled lexicon skipped lines=" << skipped
                     << " path=" << path;
    }
    return loaded;
}

// v0.9.204：评测专用候选转储。只有设置 PINYINIME_EVAL_CAND 时才写文件，
// 正常用户路径零 I/O。每次空格提交前把完整候选列表（含翻页池）写盘，
// 供 scripts/eval_addon_batch.py 统计 top-k / MRR，而不是只看 top1。
void dumpEvalCandidates(const std::string &raw,
                        const std::vector<std::string> &candidates) {
    const char *path = std::getenv("PINYINIME_EVAL_CAND");
    if (path == nullptr || *path == '\0') {
        return;
    }
    std::ofstream out(path, std::ios::trunc);
    if (!out) {
        return;
    }
    out << "RAW\t" << raw << "\n";
    for (const auto &candidate : candidates) {
        out << "CAND\t" << candidate << "\n";
    }
}

// v0.9.220：从主 context 预编辑提取长输入原始串。libime 会把 lv 的 v
// 显示成 UTF-8 的 ü；这里必须归一回 v，否则冻结后 shadow 会丢字母，
// 实测 1200 句会少 0.4pp Top1（v219 的 32.58 掉到 32.17）。
static std::string longRawFromPreedit(const std::string &preedit) {
    std::string out;
    out.reserve(preedit.size());
    for (size_t i = 0; i < preedit.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(preedit[i]);
        if (c == 0xC3 && i + 1 < preedit.size()) {
            const unsigned char n =
                static_cast<unsigned char>(preedit[i + 1]);
            if (n == 0xBC || n == 0x9C) {  // ü / Ü
                out.push_back('v');
                ++i;
                continue;
            }
        }
        if ((c >= 'a' && c <= 'z') || c == '\'') {
            out.push_back(static_cast<char>(c));
        }
    }
    return out;
}

// v0.9.216：去掉末尾 n 个 UTF-8 字符，用于在分数缓存里找最长的旧前缀。
static std::string dropLastUtf8(const std::string &s, size_t n) {
    size_t end = s.size();
    while (n > 0 && end > 0) {
        --end;
        while (end > 0 &&
               (static_cast<unsigned char>(s[end]) & 0xC0) == 0x80)
            --end;
        --n;
    }
    return s.substr(0, end);
}

// v0.9.217：二字词先验权重。只在 shadow 重排里使用；0.5 来自 1200 句
// 离线特征分析，加入后 Top5 提升且 Top1 由下面的保护逻辑固定。
constexpr float kShadowTwoCharWordBonus = 0.5f;
// v0.9.219：shadow 解码器后台常驻，但只在 30 字母起才接管 UI。
// 试过把预热提前到 10 字母：多算 10~29 的键，baike20 P50 554.4ms，
// 比 30 字母的 493.5ms 更差，已撤回。
constexpr size_t kShadowWarmFrom = 30;

// v0.9.234：仅供回归测试降低 shadow 触发阈值；产品正常运行不设该环境变量。
size_t shadowWarmFrom() {
    const char *env = std::getenv("PINYINIME_SHADOW_MIN");
    if (!env || !*env) return kShadowWarmFrom;
    const int v = std::atoi(env);
    return v >= 2 && v <= 80 ? static_cast<size_t>(v) : kShadowWarmFrom;
}

// v0.9.221 阶段剖析：仅 PINYINIME_PROFILE_SHADOW 环境变量开启时输出，
// 用于区分 type/候选枚举/CharLM 打分/排序，正常输入零文件 I/O。
struct ShadowStageProfile {
    double enumMs = 0;
    double scoreMs = 0;
    double sortMs = 0;
};
thread_local ShadowStageProfile g_shadowStageProfile;

// v0.9.223：6ms 静默窗口产品验证用。允许用环境变量覆盖窗口长度，
// 默认仍是 6ms；只影响 worker 的合并等待，不改变请求/快照协议。
// 线上用户不设置该变量，行为与 v0.9.222 完全一致。
size_t shadowDebounceMs() {
    const char *env = std::getenv("PINYINIME_SHADOW_DEBOUNCE_MS");
    if (!env || !*env) return 6;
    char *end = nullptr;
    const long v = std::strtol(env, &end, 10);
    if (end == env || *end != '\0') return 6;
    return static_cast<size_t>(std::max(0L, std::min(50L, v)));
}

// v0.9.228：跨句上下文权重。0 表示完全关闭（默认，产品行为不变）；
// 非 0 时把「上一句末尾两字 → 当前候选」的字符 LM 增益按该权重加进重排分。
// 只用于 A/B 实验，读取失败一律回落到 0。
float contextBeta() {
    const char *env = std::getenv("PINYINIME_CONTEXT_BETA");
    if (!env || !*env) return 0.0f;
    char *end = nullptr;
    const float v = std::strtof(env, &end);
    if (end == env || *end != '\0' || !std::isfinite(v)) return 0.0f;
    return std::max(-1.0f, std::min(1.0f, v));
}

// 跨句上下文增益：score(尾部两字 + 候选) - score(候选)。
// textScore 是调用方已经算好的「候选单独」分数，避免重复计算；
// 用 scoreAppend 复用尾部快照，成本约等于多算一遍候选的首字。
float contextBonus(pinyin_ime::CharLM *lm, const std::string &tail,
                   const std::string &text, float textScore) {
    if (!lm || tail.empty() || text.empty()) return 0.0f;
    const auto snap = lm->scoreSnapshot(tail);
    pinyin_ime::CharLM::ScoreSnapshot out;
    if (!lm->scoreAppend(snap, text, tail.size() + text.size(), &out))
        return lm->score(tail + text) - textScore;
    return out.score - textScore;
}

// profile 文件被 worker 和主循环同时 append；一把短锁保证行不交错。
std::mutex g_shadowProfileFileMutex;

// v0.9.228：跨句上下文诊断。设 PINYINIME_PROFILE_CONTEXT=文件路径 后，
// 每次提交/发起 shadow 请求都追加一行，用来确认"上一句真的被记住了"。
// 不设环境变量时零开销（一次 getenv）。
void contextDebugLog(const std::string &tag, const std::string &tail,
                     float beta) {
    const char *path = std::getenv("PINYINIME_PROFILE_CONTEXT");
    if (!path || !*path) return;
    std::lock_guard<std::mutex> lk(g_shadowProfileFileMutex);
    std::ofstream f(path, std::ios::app);
    if (f) f << tag << '\t' << tail.size() << '\t' << tail << '\t' << beta << '\n';
}

// v0.9.213：在独立 shadow PinyinIME 上整串批量解码并重排。
// 只读 shadow 的词典/LM，不改主 context；返回最多 max 个覆盖整串拼音的候选。
std::vector<std::string> shadowRerank(
    libime::PinyinContext *shadow, pinyin_ime::CharLM *lm,
    const std::string &raw, size_t max, ShadowScoreCache *scoreCache,
    const std::string &ctxTail, float ctxBeta) {
    std::vector<std::string> out;
    if (!shadow || !lm || raw.empty() || max == 0) return out;
    const auto enumStart = std::chrono::steady_clock::now();
    const auto &full = shadow->candidates();
    g_shadowStageProfile.enumMs =
        std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - enumStart)
            .count();
    struct Item {
        std::string text;
        float base;
        float legacyScore;
        float score;
        size_t order;
        size_t singleChars;
        size_t twoCharWords;
        size_t singlePairs;
    };
    std::vector<Item> items;
    items.reserve(full.size());
    // v0.9.334：时间词 + jidian 语境只算一次，shadow 与主路径同规则。
    const bool timeQuestionContext =
        pinyin_ime::has_time_jidian_context(raw);
    const auto scoreStart = std::chrono::steady_clock::now();
    for (size_t i = 0; i < full.size(); ++i) {
        std::string text = full[i].toString();
        if (text.empty()) continue;
        std::string cpy = pinyin_ime::compactPinyin(
            shadow->candidateFullPinyin(full[i]));
        if (cpy.size() != raw.size()) continue;
        const auto &nodes = full[i].sentence();
        // v0.9.333：与主路径同一套长句碎片化惩罚，避免 shadow 结果绕过。
        // 单字、二字词、相邻单字对在同一次节点扫描里统计。
        const bool phraseLike = raw.size() >= 24 && nodes.size() >= 6;
        size_t singleChars = 0;
        size_t twoCharWords = 0;
        size_t singlePairs = 0;
        bool prevSingle = false;
        bool eventReschedule = false;
        for (size_t k = 0; k < nodes.size(); ++k) {
            const auto *node = nodes[k];
            const size_t len = node ? node->word().size() : 0;
            const bool isSingle = len == 3;
            if (isSingle) {
                ++singleChars;
                if (phraseLike && prevSingle) ++singlePairs;
            }
            // v0.9.217：二字词数量作为词长先验。中文里稳定的词多落在
            // 两字，过长的合并词和过碎的单字串都会被这个信号相对压低。
            if (len == 6) ++twoCharWords;
            if (phraseLike && k + 1 < nodes.size()) {
                const auto *next = nodes[k + 1];
                if (node && next &&
                    pinyin_ime::is_event_reschedule_pair(node->word(),
                                                         next->word()))
                    eventReschedule = true;
            }
            prevSingle = isSingle;
        }
        float base = full[i].score();
        float lmScore = scoreCache ? scoreCache->score(lm, text)
                                   : lm->score(text);
        // v0.9.228：上下文分直接进 legacy/score 两条线，这样 Top1 保护
        // 固定的是「带上下文的最优」，而不是把上下文永远压在第 2 名以后。
        const float ctxGain =
            ctxBeta == 0.0f
                ? 0.0f
                : ctxBeta * contextBonus(lm, ctxTail, text, lmScore);
        float legacyScore = base +
                            pinyin_ime::CharLM::kAlpha * lmScore +
                            0.4f * static_cast<float>(singleChars) + ctxGain;
        if (phraseLike) {
            legacyScore -=
                pinyin_ime::CharLM::kLongSinglePairPenalty *
                static_cast<float>(singlePairs);
        }
        // v0.9.334：时间疑问加分放进 legacyScore，Top1 保护看到的是加分后分数。
        if (timeQuestionContext &&
            text.find("几点") != std::string::npos) {
            legacyScore += pinyin_ime::kTimeQuestionBonus;
        }
        // v0.9.336：事件名词 + 改期/取消动词的相邻词搭配。
        // 放进 legacyScore，Top1 保护看到搭配加分后的分数。
        if (eventReschedule) {
            legacyScore += pinyin_ime::kEventRescheduleBonus;
        }
        float score = legacyScore +
                      kShadowTwoCharWordBonus *
                          static_cast<float>(twoCharWords);
        items.push_back({text, base, legacyScore, score, i, singleChars,
                         twoCharWords, singlePairs});
    }
    g_shadowStageProfile.scoreMs =
        std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - scoreStart)
            .count();
    if (!items.empty() && items[0].text.size() >= 18) {
        float baseTop = items[0].base;
        for (const auto &it : items) baseTop = std::max(baseTop, it.base);
        for (auto &it : items) {
            if (it.base < baseTop - pinyin_ime::CharLM::kRerankBaseGate) {
                it.score -= pinyin_ime::CharLM::kRerankBasePenalty;
                it.legacyScore -= pinyin_ime::CharLM::kRerankBasePenalty;
            }
        }
    }
    // v0.9.217：Top1 保护。先按 v0.9.216 的旧分找出当时的首选并固定，
    // 避免新的词长先验把已验证的首选挤掉；第 2 名以后仍按新分数重排。
    size_t incumbent = 0;
    for (size_t i = 1; i < items.size(); ++i) {
        if (items[i].legacyScore > items[incumbent].legacyScore)
            incumbent = i;
    }
    const size_t incumbentOrder = items[incumbent].order;
    const auto sortStart = std::chrono::steady_clock::now();
    std::stable_sort(items.begin(), items.end(),
                     [incumbentOrder](const Item &a, const Item &b) {
                         if ((a.order == incumbentOrder) !=
                             (b.order == incumbentOrder))
                             return a.order == incumbentOrder;
                         if (a.score != b.score) return a.score > b.score;
                         return a.order < b.order;
                     });
    g_shadowStageProfile.sortMs =
        std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - sortStart)
            .count();
    for (auto &it : items) {
        if (out.size() >= max) break;
        if (std::find(out.begin(), out.end(), it.text) == out.end())
            out.push_back(std::move(it.text));
    }
    return out;
}

// 从候选里找第一个存在的文件；找不到返回空串并告警（列出试过的路径）。
std::string findData(const std::vector<std::string> &candidates,
                     const char *what) {
    for (const auto &p : candidates) {
        if (fileExists(p)) {
            return p;
        }
    }
    FCITX_WARN() << "pinyinime: cannot find " << what;
    for (const auto &p : candidates) {
        FCITX_WARN() << "pinyinime:   tried " << p;
    }
    return "";
}

// pinyin-ime addon disambiguation patch
// Insert after findData function (line 69), before commonFuzzyFlags


// 常见「好用度」模糊音集合（与 cpp/pinyin_ime_cli.cpp 保持一致）。
// Note: libime's fuzzyCost has been modified from log10(0.5) to log10(0.1)
// to ensure exact pinyin matches rank higher than fuzzy matches.
// Without this, common words like 限定 (via ian↔iang fuzzy of xiang) can
// outrank the exact match 想订, producing wrong candidates.
libime::PinyinFuzzyFlags buildFuzzyFlags(const PinyinIMEConfig &cfg) {
    using libime::PinyinFuzzyFlag;
    libime::PinyinFuzzyFlags flags;
    // 细粒度模糊音（每对独立开关，默认全关）
    if (cfg.fuzzyZ_ZH.value())      flags |= PinyinFuzzyFlag::Z_ZH;
    if (cfg.fuzzyC_CH.value())      flags |= PinyinFuzzyFlag::C_CH;
    if (cfg.fuzzyS_SH.value())      flags |= PinyinFuzzyFlag::S_SH;
    if (cfg.fuzzyL_N.value())       flags |= PinyinFuzzyFlag::L_N;
    // L_R：libime 1.1.5 无此枚举，跳过（新版 libime 支持 l/r 模糊）
    if (cfg.fuzzyF_H.value())       flags |= PinyinFuzzyFlag::F_H;
    if (cfg.fuzzyAN_ANG.value())    flags |= PinyinFuzzyFlag::AN_ANG;
    if (cfg.fuzzyEN_ENG.value())    flags |= PinyinFuzzyFlag::EN_ENG;
    if (cfg.fuzzyIN_ING.value())    flags |= PinyinFuzzyFlag::IN_ING;
    if (cfg.fuzzyIAN_IANG.value())  flags |= PinyinFuzzyFlag::IAN_IANG;
    if (cfg.fuzzyU_OU.value())      flags |= PinyinFuzzyFlag::U_OU;
    if (cfg.fuzzyUAN_UANG.value())  flags |= PinyinFuzzyFlag::UAN_UANG;
    if (cfg.fuzzyV_U.value())       flags |= PinyinFuzzyFlag::V_U;
    if (cfg.fuzzyVE_UE.value())     flags |= PinyinFuzzyFlag::VE_UE;
    // CommonTypo + AdvancedTypo 始终包含在 fuzzy 模式中
    if (cfg.enableFuzzy.value()) {
        flags |= PinyinFuzzyFlag::CommonTypo;
        flags |= PinyinFuzzyFlag::AdvancedTypo;
    }
    return flags;
}

// 双拼方案名 → libime 枚举（与 CLI sp_profile_from 保持一致）。

libime::ShuangpinBuiltinProfile shuangpinProfileFrom(std::string name) {

    for (auto &c : name) {

        c = static_cast<char>(::tolower(static_cast<unsigned char>(c)));

    }

    if (name == "ziranma") return libime::ShuangpinBuiltinProfile::Ziranma;

    if (name == "ms" || name == "微软") return libime::ShuangpinBuiltinProfile::MS;

    if (name == "ziguang" || name == "紫光") return libime::ShuangpinBuiltinProfile::Ziguang;

    if (name == "abc" || name == "智能abc") return libime::ShuangpinBuiltinProfile::ABC;

    if (name == "zhongwenzhixing" || name == "中文之星") return libime::ShuangpinBuiltinProfile::Zhongwenzhixing;

    if (name == "pinyinjiajia" || name == "拼音加加") return libime::ShuangpinBuiltinProfile::PinyinJiajia;

    if (name == "xiaohe" || name == "小鹤") return libime::ShuangpinBuiltinProfile::Xiaohe;

    // GB：libime 1.1.5 无此内置方案，回退小鹤
    if (name == "gb") return libime::ShuangpinBuiltinProfile::Xiaohe;

    FCITX_WARN() << "pinyinime: unknown shuangpin scheme \"" << name
                 << "\", falling back to Xiaohe";

    return libime::ShuangpinBuiltinProfile::Xiaohe;

}

// US 布局下把 (KeySym, Shift) 还原成屏幕上会出现的 ASCII 字符。
// 兼容「符号已折叠进 keysym」（如 Shift+/ → FcitxKey_question）与
// 「基键 + Shift 状态」（如 FcitxKey_1 + Shift → !）两套前端约定；非打印键返回空串。
std::string asciiFromKey(KeySym sym, bool shifted) {
    if (sym >= FcitxKey_a && sym <= FcitxKey_z) {
        return std::string(1, static_cast<char>(shifted ? sym - 32 : sym));
    }
    if (sym >= FcitxKey_A && sym <= FcitxKey_Z) {
        return std::string(1, static_cast<char>(sym));
    }
    switch (sym) {
    case FcitxKey_exclam:     return "!";
    case FcitxKey_quotedbl:   return "\"";
    case FcitxKey_colon:      return ":";
    case FcitxKey_question:   return "?";
    case FcitxKey_parenleft:  return "(";
    case FcitxKey_parenright: return ")";
    case FcitxKey_less:       return "<";
    case FcitxKey_greater:    return ">";
    default: break;
    }
    switch (sym) {
    case FcitxKey_0: return shifted ? ")" : "0";
    case FcitxKey_1: return shifted ? "!" : "1";
    case FcitxKey_2: return shifted ? "@" : "2";
    case FcitxKey_3: return shifted ? "#" : "3";
    case FcitxKey_4: return shifted ? "$" : "4";
    case FcitxKey_5: return shifted ? "%" : "5";
    case FcitxKey_6: return shifted ? "^" : "6";
    case FcitxKey_7: return shifted ? "&" : "7";
    case FcitxKey_8: return shifted ? "*" : "8";
    case FcitxKey_9: return shifted ? "(" : "9";
    case FcitxKey_space:      return " ";
    case FcitxKey_apostrophe: return shifted ? "\"" : "'";
    case FcitxKey_comma:      return shifted ? "<" : ",";
    case FcitxKey_minus:      return shifted ? "_" : "-";
    case FcitxKey_period:     return shifted ? ">" : ".";
    case FcitxKey_slash:      return shifted ? "?" : "/";
    case FcitxKey_semicolon:  return shifted ? ":" : ";";
    case FcitxKey_equal:      return shifted ? "+" : "=";
    case FcitxKey_bracketleft:  return shifted ? "{" : "[";
    case FcitxKey_backslash:    return shifted ? "|" : "\\";
    case FcitxKey_bracketright: return shifted ? "}" : "]";
    default: return "";
    }
}

// 半角 ASCII 标点 → 全角中文标点；非标点返回空串。
std::string fullwidthPunct(const std::string &ascii) {
    if (ascii.size() != 1) {
        return "";
    }
    switch (ascii[0]) {
    case ',': return "，";
    case '.': return "。";
    case ';': return "；";
    case ':': return "：";
    case '?': return "？";
    case '!': return "！";
    case '(': return "（";
    case ')': return "）";
    case '[': return "【";
    case ']': return "】";
    case '\\': return "、";
    default: return "";
    }
}

// UTF-8 字符串的「字符数」（按首字节统计，非字节数）。
// 用于撤回时告诉应用要按多少个 BackSpace 删除刚上屏的文本（xterm/编辑器按字符删）。
size_t utf8Len(const std::string &s) {
    size_t n = 0;
    for (unsigned char c : s) {
        if ((c & 0xC0) != 0x80) {
            ++n;
        }
    }
    return n;
}

} // namespace

float ShadowScoreCache::score(pinyin_ime::CharLM *lm,
                              const std::string &text) {
    if (!lm || text.empty()) return 0.0f;
    auto exact = entries.find(text);
    if (exact != entries.end()) return exact->second.score;

    // 增字场景：新候选通常是旧候选末尾多一个字。最多回溯 4 个 UTF-8
    // 字符，命中最长旧前缀后只补算新增部分。
    for (size_t back = 1; back <= 4 && back <= text.size(); ++back) {
        std::string prefix = dropLastUtf8(text, back);
        if (prefix.empty()) break;
        auto it = entries.find(prefix);
        if (it == entries.end()) continue;
        pinyin_ime::CharLM::ScoreSnapshot snap;
        if (lm->scoreAppend(it->second, text.substr(prefix.size()),
                            text.size(), &snap)) {
            float score = snap.score;
            entries.emplace(text, snap);
            fifo.push_back(text);
            if (fifo.size() > limit) {
                entries.erase(fifo.front());
                fifo.pop_front();
            }
            return score;
        }
        break;  // 更长前缀也跨不过 4-gram 阈值，直接整句重算
    }

    auto snap = lm->scoreSnapshot(text);
    float score = snap.score;
    entries.emplace(text, snap);
    fifo.push_back(text);
    if (fifo.size() > limit) {
        entries.erase(fifo.front());
        fifo.pop_front();
    }
    return score;
}

void ShadowScoreCache::clear() {
    entries.clear();
    fifo.clear();
}


// v0.9.90: 检查输入是否为有效拼音（能否分解为合法音节）
// 用于中英自动混输：无效拼音直接上屏英文
bool is_valid_pinyin(const std::string &raw) {
    if (raw.empty()) return false;
    static const std::set<std::string> syllables = {
        "a","ai","an","ang","ao","ba","bai","ban","bang","bao","bei","ben","beng","bi","bian","biao","bie","bin","bing","bo","bu",
        "ca","cai","can","cang","cao","ce","cen","ceng","cha","chai","chan","chang","chao","che","chen","cheng","chi","chong","chou","chu","chua","chuai","chuan","chuang","chui","chun","chuo","ci","cong","cou","cu","cuan","cui","cun","cuo",
        "da","dai","dan","dang","dao","de","dei","den","deng","di","dia","dian","diao","die","ding","diu","dong","dou","du","duan","dui","dun","duo",
        "e","ei","en","eng","er","fa","fan","fang","fei","fen","feng","fo","fou","fu",
        "ga","gai","gan","gang","gao","ge","gei","gen","geng","gong","gou","gu","gua","guai","guan","guang","gui","gun","guo",
        "ha","hai","han","hang","hao","he","hei","hen","heng","hong","hou","hu","hua","huai","huan","huang","hui","hun","huo",
        "ji","jia","jian","jiang","jiao","jie","jin","jing","jiong","jiu","ju","juan","jue","jun",
        "ka","kai","kan","kang","kao","ke","kei","ken","keng","kong","kou","ku","kua","kuai","kuan","kuang","kui","kun","kuo",
        "la","lai","lan","lang","lao","le","lei","leng","li","lia","lian","liang","liao","lie","lin","ling","liu","long","lou","lu","lv","lua","luan","lue","lun","luo",
        "ma","mai","man","mang","mao","me","mei","men","meng","mi","mian","miao","mie","min","ming","miu","mo","mou","mu",
        "na","nai","nan","nang","nao","ne","nei","nen","neng","ni","nian","niang","niao","nie","nin","ning","niu","nong","nou","nu","nv","nuan","nue","nuo",
        "o","ou","pa","pai","pan","pang","pao","pei","pen","peng","pi","pian","piao","pie","pin","ping","po","pou","pu",
        "qi","qia","qian","qiang","qiao","qie","qin","qing","qiong","qiu","qu","quan","que","qun",
        "ran","rang","rao","re","ren","reng","ri","rong","rou","ru","rua","ruan","rui","run","ruo",
        "sa","sai","san","sang","sao","se","sen","seng","sha","shai","shan","shang","shao","she","shen","sheng","shi","shong","shou","shu","shua","shuai","shuan","shuang","shui","shun","shuo","si","song","sou","su","suan","sui","sun","suo",
        "ta","tai","tan","tang","tao","te","teng","ti","tian","tiao","tie","ting","tong","tou","tu","tuan","tui","tun","tuo",
        "wa","wai","wan","wang","wei","wen","weng","wo","wu",
        "xi","xia","xian","xiang","xiao","xie","xin","xing","xiong","xiu","xu","xuan","xue","xun",
        "ya","yan","yang","yao","ye","yi","yin","ying","yo","yong","you","yu","yuan","yue","yun",
        "za","zai","zan","zang","zao","ze","zei","zen","zeng","zha","zhai","zhan","zhang","zhao","zhe","zhen","zheng","zhi","zhong","zhou","zhu","zhua","zhuai","zhuan","zhuang","zhui","zhun","zhuo","zi","zong","zou","zu","zuan","zui","zun","zuo"
    };
    int n = raw.size();
    std::vector<int> dp(n + 1, -1);
    dp[n] = 0;
    for (int i = n - 1; i >= 0; --i) {
        for (int len = 6; len >= 1; --len) {
            if (i + len > n) continue;
            if (syllables.count(raw.substr(i, len)) && dp[i + len] >= 0) {
                dp[i] = len;
                break;
            }
        }
    }
    return dp[0] >= 0;
}

// v0.9.112: 全拼→简拼动态记忆。
// 用户输入完整全拼并选词后，把「全拼首字母缩写=词」记忆到 abbr 文件。
// 只记忆真正的全拼（is_valid_pinyin 为 true），简拼/混合输入不记忆。
// preedit 是 libime 的原始 preedit（音节间以 ' 分隔，如 zhong'guo），
// 用它切分音节，取每音节首字母组成简拼。
inline void try_remember_abbr_from_full(const std::string &preedit,
                                        const std::string &word) {
    if (preedit.empty() || word.empty()) return;
    std::string compact;
    for (char c : preedit) {
        if (c != '\'' && c != ' ') compact.push_back(c);
    }
    // 仅全拼才记忆（合法音节串且非单音节——单音节简拼就是它自己，无意义）
    if (!is_valid_pinyin(compact) || compact.size() < 2) return;
    // 用 ' 切分音节；若 preedit 无 ' 则退化为整体（不切分，直接不记忆）
    std::vector<std::string> syllables;
    std::string cur;
    for (char c : preedit) {
        if (c == '\'') {
            if (!cur.empty()) { syllables.push_back(cur); cur.clear(); }
        } else if (c != ' ') {
            cur.push_back(c);
        }
    }
    if (!cur.empty()) syllables.push_back(cur);
    if (syllables.size() < 2) return;
    std::string abbr;
    for (const auto &s : syllables) {
        if (!s.empty()) abbr.push_back(s[0]);
    }
    if (abbr.size() < 2) return;
    pinyin_ime::remember_abbr(abbr, word);
}

// ---------------- PinyinIMEState ----------------

PinyinIMEState::~PinyinIMEState() {
    // v0.9.219：先让工作线程退出，再析构它持有的 shadow context。
    // 工作线程可能正在 type()/candidates()，必须 join，不能 detach。
    {
        std::lock_guard<std::mutex> lk(shadowRequestMutex_);
        shadowStop_ = true;
        shadowRequestPending_ = false;
    }
    shadowRequestCv_.notify_all();
    if (shadowWorker_.joinable()) {
        shadowWorker_.join();
    }
}

std::string PinyinIMEState::activeInputText() const {
    return longMode_ ? longRaw_ : context_.preedit();
}

std::string PinyinIMEState::activeCompact() const {
    return pinyin_ime::compactPinyin(activeInputText());
}

void PinyinIMEState::exitLongMode() {
    longMode_ = false;
    longRaw_.clear();
}

PinyinIMEState::PinyinIMEState(PinyinIMEEngine *engine, InputContext *ic)
    : engine_(engine), inputContext_(ic), context_(engine->ime()) {
    for (int i = 0; i < 9; ++i) {
        selectionKeys_.emplace_back(static_cast<KeySym>(FcitxKey_1 + i));
    }
    // 双拼：从引擎配置初始化运行时开关
    shuangpinEnabled_ = engine_->config().enableShuangpin.value();
    if (shuangpinEnabled_) {
        context_.setUseShuangpin(true);
    }
}

size_t PinyinIMEState::pageSize() const {
    return std::max<size_t>(1, static_cast<size_t>(
                                   engine_->config().pageSize.value()));
}

void PinyinIMEState::ensureShadowWorker() {
    if (shadowWorker_.joinable()) return;
    shadowStop_ = false;
    shadowWorker_ = std::thread([this]() { shadowWorkerLoop(); });
}

void PinyinIMEState::requestShadowBuild(const std::string &compact) {
    ensureShadowWorker();
    {
        std::lock_guard<std::mutex> lk(shadowRequestMutex_);
        if (shadowStop_) return;
        // v0.9.219：只保留最新 compact；工作线程等 6ms 静默后再算。
        // 5ms/键的连续高速输入不逐键解码，避免和主线程抢 CPU 把整段
        // 上屏延迟顶高；正常人手输入（>6ms/键）仍会逐键刷新候选。
        shadowRequestCompact_ = compact;
        shadowRequestContext_ = contextTail();
        contextDebugLog("req", shadowRequestContext_, contextBeta());
        shadowRequestGeneration_ = shadowGeneration_.load();
        ++shadowRequestSeq_;
        shadowRequestAt_ = std::chrono::steady_clock::now();
        shadowRequestPending_ = true;
    }
    shadowRequestCv_.notify_one();
    // v0.9.234：唤醒由 worker 发布后写 pipe 完成（见 postShadowRefresh），
    // 不再依赖空闲时不唤醒的 addPostEvent 或不可靠的定时器链。
}


void PinyinIMEState::shadowWorkerLoop() {
    uint64_t workerGeneration = 0;
    while (true) {
        std::string compact;
        std::string ctxTail;
        uint64_t generation = 0;
        std::chrono::steady_clock::time_point requestedAt{};
        {
            std::unique_lock<std::mutex> lk(shadowRequestMutex_);
            shadowRequestCv_.wait(lk, [this]() {
                return shadowStop_ || shadowRequestPending_;
            });
            if (shadowStop_) break;
            // 静默窗口：期间又来新键就重新计时，只算最后一次。
            while (shadowRequestPending_) {
                const uint64_t seq = shadowRequestSeq_;
                const auto deadline =
                    shadowRequestAt_ +
                    std::chrono::milliseconds(shadowDebounceMs());
                if (shadowRequestCv_.wait_until(
                        lk, deadline, [this, seq]() {
                            return shadowStop_ || shadowRequestSeq_ != seq;
                        })) {
                    if (shadowStop_) return;
                    continue;  // 新键到来，重新等静默
                }
                compact = shadowRequestCompact_;
                ctxTail = shadowRequestContext_;
                generation = shadowRequestGeneration_;
                requestedAt = shadowRequestAt_;
                shadowRequestPending_ = false;
            }
            if (shadowStop_) break;
        }
        if (compact.empty()) continue;
        const auto workerStartAt = std::chrono::steady_clock::now();

        if (generation != shadowGeneration_.load()) continue;
        if (compact.size() < shadowWarmFrom() || !engine_->charLM()) continue;
        // 首次 shadow 解码器也在这里懒加载；主线程不再调用，避免 UI 线程
        // 为创建 shadow IME 承担词典/LM 加载成本。
        if (!engine_->ensureShadowIME()) continue;
        if (generation != shadowGeneration_.load()) continue;

        // 新句子/退格/消歧导致前缀不连续时整串重建；否则只追加新增部分。
        // 静默合并可能一次补 3~9 个字母，超过 12 个才视为跳键重建；
        // 追加后若解码结果为空，下面会整串重建再算一次，兼顾质量与成本。
        const bool prefixLost =
            !shadowCtx_ || workerGeneration != generation ||
            compact.size() < shadowTyped_.size() ||
            compact.compare(0, shadowTyped_.size(), shadowTyped_) != 0;
        const bool bigJump =
            compact.size() > shadowTyped_.size() + 12;
        if (prefixLost || bigJump) {
            shadowCtx_ = std::make_unique<libime::PinyinContext>(
                engine_->shadowIME());
            shadowTyped_.clear();
            shadowScoreCache_.clear();
            workerGeneration = generation;
        }
        double typeMs = 0;
        // 诊断字段：只有追加时才计算增量，避免 compact 变短时 size_t 下溢。
        const size_t addLen =
            compact.size() > shadowTyped_.size()
                ? compact.size() - shadowTyped_.size()
                : 0;
        if (compact.size() > shadowTyped_.size()) {
            const auto typeStart = std::chrono::steady_clock::now();
#ifdef PINYINIME_ENABLE_TEST_HOOKS
            testTypeCount_.fetch_add(1, std::memory_order_relaxed);
            testInDecode_.store(true, std::memory_order_release);
#endif
            shadowCtx_->type(compact.substr(shadowTyped_.size()));
#ifdef PINYINIME_ENABLE_TEST_HOOKS
            // 仅覆盖 type() 阶段；后续 CharLM/排序同样在 worker 内，
            // 自测用这个窗口判断“worker 正在解码”。
            testInDecode_.store(false, std::memory_order_release);
#endif
            typeMs = std::chrono::duration<double, std::milli>(
                         std::chrono::steady_clock::now() - typeStart)
                         .count();
            shadowTyped_ = compact;
        }
        g_shadowStageProfile = ShadowStageProfile();
        const auto rerankStart = std::chrono::steady_clock::now();
        const float ctxBeta = contextBeta();
        auto candidates = shadowRerank(shadowCtx_.get(), engine_->charLM(),
                                       compact, 60, &shadowScoreCache_,
                                       ctxTail, ctxBeta);
        const double rerankMs = std::chrono::duration<double, std::milli>(
                                    std::chrono::steady_clock::now() -
                                    rerankStart)
                                    .count();
        if (const char *dbg = std::getenv("PINYINIME_PROFILE_SHADOW")) {
            std::lock_guard<std::mutex> lk(g_shadowProfileFileMutex);
            std::ofstream pf(dbg, std::ios::app);
            if (pf) {
                pf << compact.size() << '\t' << addLen << '\t' << typeMs
                   << '\t' << g_shadowStageProfile.enumMs << '\t'
                   << g_shadowStageProfile.scoreMs << '\t'
                   << g_shadowStageProfile.sortMs << '\t' << rerankMs
                   << '\t' << candidates.size() << '\n';
            }
        }
        if (candidates.empty() && !prefixLost) {
            // libime 对一次追加过多字母偶尔会给出空候选；整串重放一次。
            shadowCtx_ = std::make_unique<libime::PinyinContext>(
                engine_->shadowIME());
            shadowTyped_.clear();
            shadowScoreCache_.clear();
            shadowCtx_->type(compact);
            shadowTyped_ = compact;
            candidates = shadowRerank(shadowCtx_.get(), engine_->charLM(),
                                      compact, 60, &shadowScoreCache_,
                                      ctxTail, ctxBeta);
        }
        // 计算期间如果用户已清空/提交，本结果作废，不能发布旧串候选。
        if (generation != shadowGeneration_.load()) continue;

        auto snap = std::make_shared<ShadowSnapshot>();
        snap->candidates = std::move(candidates);
        snap->key = compact;
        snap->generation = generation;
        snap->active = !snap->candidates.empty();
        snap->requestedAt = requestedAt;
        snap->workerStartAt = workerStartAt;
        snap->publishedAt = std::chrono::steady_clock::now();
        {
            std::lock_guard<std::mutex> lk(shadowSnapshotMutex_);
            if (generation != shadowGeneration_.load()) continue;
            shadowSnapshot_ = std::move(snap);
        }
        shadowResultCv_.notify_all();
        // 工作线程绝不直接碰 InputContext/InputPanel；只投递主循环事件。
        engine_->postShadowRefresh();
    }
}

// v0.9.253：打点运行期总开关。PINYIN_PROFILE=0 强制关闭，优先级高于
// PINYINIME_PROFILE_INPUT_LAG；未设置时沿用旧行为（有日志路径才开）。
// 发布包不设这两个变量，因此默认关闭；关闭路径不 open/write 任何文件。
static bool profileEnabled() {
    const char *sw = std::getenv("PINYIN_PROFILE");
    if (sw && sw[0] == '0' && sw[1] == '\0') return false;
    const char *path = std::getenv("PINYINIME_PROFILE_INPUT_LAG");
    return path && *path;
}

// v0.9.232：日常可用性打点落盘。设 PINYINIME_PROFILE_INPUT_LAG=文件路径 后
// 每行 "<tag>\t<ms>\t<a>\t<b>"；不设时只有一次 getenv。
static void usabilityProfileLog(const char *tag, double ms, size_t a, size_t b) {
    if (!profileEnabled()) return;
    const char *path = std::getenv("PINYINIME_PROFILE_INPUT_LAG");
    if (!path || !*path) return;
    std::lock_guard<std::mutex> lk(g_shadowProfileFileMutex);
    std::ofstream f(path, std::ios::app);
    if (f)
        f << tag << '\t' << std::setprecision(17) << ms << '\t' << a << '\t'
          << b << '\n';
}

void PinyinIMEState::noteProfileKey() {
    if (!profileEnabled()) return;
    profileKeyAt_ = std::chrono::steady_clock::now();
    profileKeyPending_ = true;
    profileCommitPending_ = true;
    profileKeyLen_ = context_.preedit().size();
}

void PinyinIMEState::profileKeyLag(size_t candidates) {
    if (!profileKeyPending_) return;
    profileKeyPending_ = false;
    // 长句候选由 shadow 异步刷新，统一走 ui_lag，避免把"旧快照"记成按键延迟。
    if (longMode_) return;
    const double ms = std::chrono::duration<double, std::milli>(
                          std::chrono::steady_clock::now() - profileKeyAt_)
                          .count();
    usabilityProfileLog("key_to_cand", ms, profileKeyLen_, candidates);
}

void PinyinIMEState::profileCommitLag(size_t chars) {
    if (!profileCommitPending_) return;
    profileCommitPending_ = false;
    const double ms = std::chrono::duration<double, std::milli>(
                          std::chrono::steady_clock::now() - profileKeyAt_)
                          .count();
    // 鼠标点选没有新的按键起点，超过 1s 的旧起点不记，避免污染分布。
    if (ms > 1000.0) return;
    usabilityProfileLog("select_to_commit", ms, chars, 0);
}

void PinyinIMEState::profileShadowUiLag() {
    // 单独开关：写盘会占用主循环，不能和 worker 阶段剖析共用同一个
    // 环境变量；质量回归跑 PINYINIME_PROFILE_SHADOW 时不触发这里。
    const char *dbg = std::getenv("PINYINIME_PROFILE_UI_LAG");
    if (!dbg || !*dbg) return;
    std::shared_ptr<const ShadowSnapshot> snap;
    {
        std::lock_guard<std::mutex> lk(shadowSnapshotMutex_);
        snap = shadowSnapshot_;
    }
    if (!snap || snap->requestedAt.time_since_epoch().count() == 0) return;
    // 同一个快照只记一次；refreshUI 可能被普通按键再次调用。
    if (snap->uiProfileLogged.exchange(true, std::memory_order_relaxed)) {
        return;
    }
    const double lagMs = std::chrono::duration<double, std::milli>(
                              std::chrono::steady_clock::now() -
                              snap->requestedAt)
                              .count();
    std::lock_guard<std::mutex> lk(g_shadowProfileFileMutex);
    std::ofstream pf(dbg, std::ios::app);
    if (pf) {
        pf << "ui_lag\t" << lagMs << '\t' << snap->key.size() << '\t'
           << snap->candidates.size() << '\n';
    }
}

bool PinyinIMEState::syncShadowSnapshot() {
    std::shared_ptr<const ShadowSnapshot> snap;
    {
        std::lock_guard<std::mutex> lk(shadowSnapshotMutex_);
        snap = shadowSnapshot_;
    }
    if (!snap || snap->generation != shadowGeneration_.load()) return false;
    if (snap->key == shadowCandsKey_ && shadowActive_ == snap->active) return false;
    shadowCands_ = snap->candidates;
    shadowCandsKey_ = snap->key;
    shadowActive_ = snap->active && !shadowCands_.empty();
    // v0.9.233：纯 profiling，把 request→主线程消费拆成排队/计算/发布后等待。
    if (profileEnabled() &&
        snap->requestedAt.time_since_epoch().count() != 0 &&
        snap->publishedAt.time_since_epoch().count() != 0) {
        const auto now = std::chrono::steady_clock::now();
        const auto ms = [](auto a, auto b) {
            return std::chrono::duration<double, std::milli>(b - a).count();
        };
        usabilityProfileLog("long_breakdown", ms(snap->requestedAt, now),
                            ms(snap->requestedAt, snap->workerStartAt),
                            ms(snap->workerStartAt, snap->publishedAt));
    }
    // v0.9.232：主线程真正拿到新快照时记一次 request→可见延迟。
    profileShadowUiLag();
    return true;
}

void PinyinIMEState::rebuildMainForLongFallback() {
    // v0.9.220：长输入只在 shadow 不可用时回退主 context。
    // 正常路径每键只解码一次；这里只在 shadow 空候选/超时/索引不匹配时执行。
    if (!longMode_) return;
    const std::string raw = longRaw_;
    const std::string frozen = context_.preedit();
    const std::string frozenCompact = pinyin_ime::compactPinyin(frozen);
    // 优先从冻结的 30 字母前缀继续追加，保持与逐键输入相同的 libime
    // 上下文；只有前缀对不上才整串重建。
    size_t rawPrefixEnd = 0;
    size_t letterCount = 0;
    while (rawPrefixEnd < raw.size() && letterCount < frozenCompact.size()) {
        const char c = raw[rawPrefixEnd];
        if (c >= 'a' && c <= 'z') {
            ++letterCount;
        }
        ++rawPrefixEnd;
        if (letterCount >= frozenCompact.size()) break;
    }
    std::string rawPrefix;
    for (size_t i = 0; i < rawPrefixEnd; ++i) {
        const char c = raw[i];
        if (c >= 'a' && c <= 'z') rawPrefix.push_back(c);
    }
    const std::string suffix = raw.substr(rawPrefixEnd);
    exitLongMode();
    if (rawPrefix == frozenCompact) {
        // 回退路径逐字母补齐，模拟历史逐键输入的主 context 状态；这里
        // 只在 shadow 超时/空候选时触发，不在正常输入热路径。
        for (char c : suffix) context_.type(std::string(1, c));
    } else {
        context_.clear();
        if (!raw.empty()) context_.type(raw);
    }
    rawInput_.clear();
    for (char c : raw) {
        if ((c >= 'a' && c <= 'z') || c == '\'') {
            rawInput_.push_back(c);
        }
    }
}

bool PinyinIMEState::waitForShadowCurrent(size_t timeoutMs) {
    if (context_.empty()) return false;
    const std::string compact = activeCompact();
    if (compact.size() < shadowWarmFrom() || !engine_->charLM()) return false;

    const uint64_t generation = shadowGeneration_.load();
    bool matched = false;
    {
        std::unique_lock<std::mutex> lk(shadowSnapshotMutex_);
        auto isMatch = [this, generation, &compact]() {
            return shadowSnapshot_ &&
                   shadowSnapshot_->generation == generation &&
                   shadowSnapshot_->key == compact;
        };
        if (!isMatch()) {
            shadowResultCv_.wait_for(lk, std::chrono::milliseconds(timeoutMs),
                                     isMatch);
        }
        matched = isMatch();
    }
    if (!matched) {
        // 宁可回退主 context，也不能拿上一个拼音串的候选上屏。
        // 长输入主 context 冻结在 30 字母，回退前必须按当前串重建一次。
        invalidateShadow();
        rebuildMainForLongFallback();
        return false;
    }
    syncShadowSnapshot();
    if (longMode_ && !shadowActive_) {
        // shadow 对当前串没有候选（libime 偶发空结果）：按当前串重建主
        // context 再走主候选，绝不能用冻结的 30 字母前缀候选上屏。
        rebuildMainForLongFallback();
        return false;
    }
    return shadowActive_;
}

void PinyinIMEState::invalidateShadow() {
    // 代数加一，工作线程在飞任务的结果会自动判废；不 join、不阻塞 UI。
    shadowGeneration_.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(shadowRequestMutex_);
        shadowRequestPending_ = false;
        ++shadowRequestSeq_;
    }
    {
        std::lock_guard<std::mutex> lk(shadowSnapshotMutex_);
        shadowSnapshot_.reset();
    }
    shadowCands_.clear();
    shadowCandsKey_.clear();
    shadowActive_ = false;
    shadowResultCv_.notify_all();
}

void PinyinIMEEngine::noteCommit(const ICUUID &uuid, const std::string &text) {
    if (text.empty()) return;
    std::string key(reinterpret_cast<const char *>(uuid.data()), uuid.size());
    std::lock_guard<std::mutex> lk(commitCtxMutex_);
    std::string &buf = commitCtx_[key];
    buf += text;
    if (buf.size() > 32) {
        buf.erase(0, buf.size() - 32);
        // 抹掉被截断的半个 UTF-8 字符（续字节 10xxxxxx）。
        while (!buf.empty() &&
               (static_cast<unsigned char>(buf.front()) & 0xC0) == 0x80)
            buf.erase(0, 1);
    }
    // 防止长会话下 IC 越来越多：超过 64 个上下文就清空重建。
    if (commitCtx_.size() > 64) commitCtx_.clear();
}

std::string PinyinIMEEngine::contextTailFor(const ICUUID &uuid) const {
    std::string key(reinterpret_cast<const char *>(uuid.data()), uuid.size());
    std::lock_guard<std::mutex> lk(commitCtxMutex_);
    const auto it = commitCtx_.find(key);
    if (it == commitCtx_.end()) return {};
    const std::string &buf = it->second;
    std::string out;
    size_t end = buf.size();
    for (int n = 0; n < 2 && end > 0; ++n) {
        size_t i = end - 1;
        while (i > 0 && (static_cast<unsigned char>(buf[i]) & 0xC0) == 0x80)
            --i;
        out.insert(0, buf.substr(i, end - i));
        end = i;
    }
    return out;
}

std::string PinyinIMEState::contextTail() const {
    if (!inputContext_) return {};
    return engine_->contextTailFor(inputContext_->uuid());
}

void PinyinIMEState::commitText(const std::string &text) {
    // v0.9.228：跨句上下文记在 engine 上（按 IC uuid），提交后 State 被重建
    // 也不会丢；这里只负责写入并打点。
    if (inputContext_) engine_->noteCommit(inputContext_->uuid(), text);
    contextDebugLog("commit", contextTail(), contextBeta());
    inputContext_->inputPanel().reset();
    inputContext_->updatePreedit();
    inputContext_->updateUserInterface(UserInterfaceComponent::InputPanel);
    profileCommitLag(text.size());
    inputContext_->commitString(text);
}

void PinyinIMEState::resetState() {
    context_.clear();
    correctionCtx_.reset();
    correctionActive_ = false;
    correctionSource_.clear();
    exitLongMode();
    rawInput_.clear();
    // v0.9.219：shadow context 归工作线程所有，主线程只作废代数并清快照。
    invalidateShadow();
    shadowDirty_ = false;
    rawInput_.clear();
    page_ = 0;
    boostSwap_ = 0;
    boostInsertWord_.clear();
    textBoostWords_.clear();
    textBoostIdxBase_ = SIZE_MAX;
    maxPage_ = 0;
    candFocus_ = 0;
    englishMode_ = false;
    engBuf_.clear();
    vMode_ = false;
    vModeSub_.clear();
    vModePage_ = 0;
}

void PinyinIMEState::reset() {
    resetState();
    inputContext_->inputPanel().reset();
    inputContext_->updatePreedit();
    inputContext_->updateUserInterface(UserInterfaceComponent::InputPanel);
}

// v0.9.115: 可点击候选词 —— 鼠标点击时回调 selectCandidate(显示索引)，
// 使「点哪个词上屏哪个词」与数字键/空格行为一致。
// 官方 DisplayOnlyCandidateWord 的 select() 是空实现，点击无反应。
class PinyinCandidateWord : public CandidateWord {
public:
    PinyinCandidateWord(Text text, PinyinIMEState *state, size_t dispIdx)
        : CandidateWord(std::move(text)), state_(state), dispIdx_(dispIdx) {}

    void select(InputContext *) const override {
        state_->selectCandidate(dispIdx_);
    }

private:
    PinyinIMEState *state_;
    size_t dispIdx_;
};

void PinyinIMEState::updateUI() {
    // v0.9.219：先取工作线程最新完成快照，再决定是否发起新请求。
    syncShadowSnapshot();

    // 表情选择态：v0.9.161 分类浏览+搜索
    if (emojiMode_) {
        const size_t ps = pageSize();
        std::vector<std::string> emojis;
        std::string preeditLabel;
        if (emojiSearchMode_) {
            auto results = pinyin_ime::emoji_search(emojiSearchBuf_);
            for (const auto& r : results) emojis.push_back(r.first);
            preeditLabel = "表情搜索[" + emojiSearchBuf_ + "]";
        } else {
            auto cats = pinyin_ime::emoji_panel_categories();
            if (emojiCategory_ < 0) emojiCategory_ = 0;
            if (emojiCategory_ >= (int)cats.size()) emojiCategory_ = (int)cats.size() - 1;
            emojis = pinyin_ime::emoji_panel_by_category(cats[emojiCategory_]);
            preeditLabel = "表情[" + cats[emojiCategory_] + "] " +
                           std::to_string(emojiCategory_ + 1) + "/" +
                           std::to_string(cats.size());
        }
        const size_t maxPage = emojis.empty() ? 0 : (emojis.size() - 1) / ps;
        if (emojiPage_ > maxPage) {
            emojiPage_ = maxPage;
        }
        Text preeditText(preeditLabel + " 页" + std::to_string(emojiPage_ + 1) + "/" +
                         std::to_string(maxPage + 1));
        auto candidateList = std::make_unique<CommonCandidateList>();
        const size_t begin = emojiPage_ * ps;
        const size_t end = std::min<size_t>(emojis.size(), begin + ps);
        for (size_t i = begin; i < end; ++i) {
            candidateList->append<DisplayOnlyCandidateWord>(
                Text(emojis[i]));
        }
        candidateList->setPageSize(static_cast<int>(ps));
        candidateList->setSelectionKey(selectionKeys_);
        candidateList->setCursorIncludeUnselected(true);
        // v0.9.174: 显式把光标从初始的 -1 推进到 0，否则 classicui 不画选中态
        candidateList->nextCandidate();

        inputContext_->inputPanel().reset();
        inputContext_->inputPanel().setPreedit(preeditText);
        inputContext_->inputPanel().setCandidateList(std::move(candidateList));
        inputContext_->updatePreedit();
        inputContext_->updateUserInterface(UserInterfaceComponent::InputPanel);
        return;
    }

    // 英文态：预编辑显示英文缓冲（不出现候选），整行由回车一次性上屏。
    if (englishMode_) {
        Text preeditText("英文: " + engBuf_);
        inputContext_->inputPanel().reset();
        inputContext_->inputPanel().setPreedit(preeditText);
        inputContext_->updatePreedit();
        inputContext_->updateUserInterface(UserInterfaceComponent::InputPanel);
        return;
    }

    // v 模式（搜狗式符号输入）：预编辑显示提示，候选列出符号组。
    if (vMode_) {
        std::string preeditStr = "v" + vModeSub_;
        if (vModeSub_.empty()) {
            preeditStr = "v[1圈码 2星号 3箭头 4数学 5希腊 6罗马 7单位 8括号 9点线 d日期 f分数]";
        }
        Text preeditText(preeditStr);
        auto candidateList = std::make_unique<CommonCandidateList>();
        const size_t ps = pageSize();
        if (!vModeSub_.empty()) {
            auto [symbols, label] = pinyin_ime::v_mode_lookup(vModeSub_);
            if (!symbols.empty()) {
                const size_t maxPage = (symbols.size() - 1) / ps;
                if (vModePage_ > maxPage) vModePage_ = maxPage;
                const size_t begin = vModePage_ * ps;
                const size_t end = std::min<size_t>(symbols.size(), begin + ps);
                for (size_t i = begin; i < end; ++i) {
                    candidateList->append<DisplayOnlyCandidateWord>(
                        Text(symbols[i]));
                }
                candidateList->setPageSize(static_cast<int>(ps));
                candidateList->setSelectionKey(selectionKeys_);
                candidateList->setCursorIncludeUnselected(true);
                // v0.9.174: v 模式符号面板同样把光标推进到首项
                candidateList->nextCandidate();
            }
        }
        inputContext_->inputPanel().reset();
        inputContext_->inputPanel().setPreedit(preeditText);
        if (!vModeSub_.empty()) {
            inputContext_->inputPanel().setCandidateList(std::move(candidateList));
        }
        inputContext_->updatePreedit();
        inputContext_->updateUserInterface(UserInterfaceComponent::InputPanel);
        return;
    }

    // 预编辑（当前敲的拼音）+ 候选光标位置（逐词分段）。
    // v0.9.220：长输入主 context 已冻结，预编辑直接显示 longRaw_。
    std::string pre;
    size_t cursorPos = 0;
    if (longMode_) {
        pre = longRaw_;
        cursorPos = longRaw_.size();
    } else {
        auto preCursor = uiContext().preeditWithCursor();
        pre = preCursor.first;
        cursorPos = preCursor.second;
    }
    // v0.9.174: 5.1.7 的 Text 没有 applyFormat()，只能在 append 时带 TextFormatFlags；
    // 皮肤启用时给预编辑加下划线+粗体（原 applyFormat 写法在 5.1.7 头文件下编译不过）。
    TextFormatFlags preeditFlags = TextFormatFlag::NoFlag;
    if (!skinName_.empty())
        preeditFlags = TextFormatFlags(TextFormatFlag::Underline) | TextFormatFlag::Bold;
    Text preeditText;
    if (!pre.empty()) {
        preeditText.append(pre, preeditFlags);
        preeditText.setCursor(static_cast<int>(cursorPos));
    }

    // v0.9.213：长句 shadow 候选空间。v0.9.219 起主线程只发请求/读快照，
    // type()/candidates()/重排全部在 shadowWorkerLoop 内完成。
    if (shadowDirty_) {
        shadowDirty_ = false;
        std::string compact = activeCompact();
        if (compact.size() >= shadowWarmFrom() && engine_->charLM()) {
            if (!longMode_) {
                // 第一次跨过阈值：主 context 已解码出当前前缀，从这里开始
                // 冻结主 context，只把后续新增字母交给 shadow。
                longRaw_ = longRawFromPreedit(context_.preedit());
                longMode_ = true;
                compact = pinyin_ime::compactPinyin(longRaw_);
            }
            requestShadowBuild(compact);
        } else {
            // 低于 30 字母、退格或清空：作废在飞结果，回主 context。
            exitLongMode();
            invalidateShadow();
        }
        syncShadowSnapshot();
    }
    if (longMode_ && (!shadowActive_ || shadowCandsKey_ != activeCompact())) {
        // 长输入新键已发出、worker 快照还没到：只显示预编辑，不拿旧前缀候选
        // 或冻结的 30 字母主候选充数。等 postShadowRefresh 回来再画候选。
        inputContext_->inputPanel().reset();
        inputContext_->inputPanel().setPreedit(preeditText);
        inputContext_->updatePreedit();
        inputContext_->updateUserInterface(
            UserInterfaceComponent::InputPanel);
        return;
    }
    if (shadowActive_ && !shadowCands_.empty()) {
        const size_t sps = pageSize();
        maxPage_ = (shadowCands_.size() - 1) / sps;
        if (page_ > maxPage_) page_ = maxPage_;
        if (candFocus_ >= sps) candFocus_ = 0;
        const size_t sbegin = page_ * sps;
        const size_t send =
            std::min<size_t>(shadowCands_.size(), sbegin + sps);
        if (send > sbegin && candFocus_ >= send - sbegin) candFocus_ = 0;
        inputContext_->inputPanel().reset();
        inputContext_->inputPanel().setPreedit(preeditText);
        if (send > sbegin) {
            auto candidateList = std::make_unique<CommonCandidateList>();
            for (size_t si = sbegin; si < send; ++si) {
                candidateList->append<PinyinCandidateWord>(
                    Text(shadowCands_[si]), this, si);
            }
            candidateList->setPageSize(static_cast<int>(sps));
            candidateList->setSelectionKey(selectionKeys_);
            candidateList->setCursorIncludeUnselected(true);
            for (unsigned ci = 0; ci <= candFocus_; ++ci)
                candidateList->nextCandidate();
            inputContext_->inputPanel().setCandidateList(
                std::move(candidateList));
        }
        inputContext_->updatePreedit();
        inputContext_->updateUserInterface(
            UserInterfaceComponent::InputPanel);
        return;
    }

    // 候选（当前页）——仅在确实有候选时设置；空列表配 cursorIndex=0 会让
    // classicui 渲染时 candidateFromIndex(0) abort（实机崩溃，虚拟桌面实测发现）。
    const auto &cands = uiContext().candidatesToCursor();
    const size_t ps = pageSize();
    if (page_ > maxPage_) {
        page_ = maxPage_;
    }

    // v0.9.197: 字符 trigram 重排——只重排 libime 的整句候选，词级候选保持原序。
    // displayToRaw_ 是「显示索引 → 原始候选索引」的完整排列，渲染与选词共用。
    displayToRaw_.clear();
    rerankActive_ = false;
    // v0.9.330：纠错预览整页都是单字候选时不做 CharLM 重排。libime 的
    // base score 已按词频排好（zhong→中/重/终），CharLM 对孤立单字会把
    // 生僻字打高分。只在 correctionActive_ 下启用，避免改动普通输入排序。
    bool allSingleChar = correctionActive_ && !cands.empty();
    for (const auto &c : cands) {
        if (utf8Len(c.toString()) != 1) {
            allSingleChar = false;
            break;
        }
    }
    if (engine_->charLM() && !cands.empty() && !uiContext().empty() &&
        !allSingleChar) {
        const auto &full = uiContext().candidates();
        // 只重排覆盖整段拼音的候选：libime 的 candidates() 里还混有「你」这类
        // 只覆盖首音节的候选，把它们排到首位会导致空格只选中一个字（v0.9.197 实测）。
        std::string compactPreedit =
            pinyin_ime::compactPinyin(uiContext().preedit());
        size_t poolLimit = engine_->rerankPool();
        // v0.9.331：单音节 NBest>20 时 libime 会在前 20 条常规候选后追加
        // 生僻单字（zhong 的狆/伀/偅…）。这批条目的 base score 与常规候选
        // 不在同一量纲，纳入重排会把生僻字顶到首位；单音节只重排前 20 条。
        if (pinyin_ime::is_single_syllable_pinyin(compactPreedit)) {
            poolLimit = std::min<size_t>(poolLimit, 20);
        }
        const size_t pool = std::min(full.size(), poolLimit);
        // v0.9.334：时间词 + jidian 语境只算一次，不在每个候选上重复扫描。
        const bool timeQuestionContext =
            pinyin_ime::has_time_jidian_context(compactPreedit);
        struct Item {
            size_t raw;
            float base;
            float score;
            size_t order;
            std::string text;
        };
        std::vector<Item> items;
        // v0.9.228：跨句上下文（默认 beta=0，行为与 v0.9.227 完全一致）。
        const float ctxBeta = contextBeta();
        const std::string ctxTail = contextTail();
        std::vector<bool> used(cands.size(), false);
        for (size_t i = 0; i < pool; ++i) {
            std::string text = full[i].toString();
            if (text.empty()) continue;
            std::string compactCand = pinyin_ime::compactPinyin(
                uiContext().candidateFullPinyin(full[i]));
            if (pinyin_ime::is_full_pinyin_input(compactPreedit) &&
                compactCand.size() != compactPreedit.size())
                continue;
            size_t raw = cands.size();
            for (size_t k = 0; k < cands.size(); ++k) {
                if (!used[k] && cands[k].toString() == text) {
                    raw = k;
                    break;
                }
            }
            if (raw == cands.size()) continue;
            used[raw] = true;
            float base = full[i].score();
            // v0.9.333：长句碎片化惩罚。相邻两个单字词（“才|喝”）通常是
            // 一个词被切碎后的结果；对每个相邻对轻罚，保留“菜|和一”这类
            // 更完整的词边界。只在 >=24 字母且 >=6 个词时启用。
            const auto &nodes = full[i].sentence();
            size_t singlePairs = 0;
            bool eventReschedule = false;
            const bool phraseLike =
                compactPreedit.size() >= 24 && nodes.size() >= 6;
            if (phraseLike) {
                for (size_t k = 1; k < nodes.size(); ++k) {
                    const auto *a = nodes[k - 1];
                    const auto *b = nodes[k];
                    if (a && b && a->word().size() == 3 &&
                        b->word().size() == 3)
                        ++singlePairs;
                    if (a && b &&
                        pinyin_ime::is_event_reschedule_pair(a->word(),
                                                             b->word()))
                        eventReschedule = true;
                }
            }
            // v0.9.330：单字候选不做 CharLM 重排。CharLM 对孤立单字会把
            // 生僻字打高分（实测 zhong 前 25 条被狆/伀/偅占据），而 libime
            // 的 base score 才是词频主序；多字整句仍保留 CharLM 重排。
            const bool singleChar =
                correctionActive_ && utf8Len(text) == 1;
            const float textScore =
                singleChar ? 0.0f : engine_->charLM()->score(text);
            const float ctxGain =
                (ctxBeta == 0.0f || singleChar)
                    ? 0.0f
                    : ctxBeta * contextBonus(engine_->charLM(), ctxTail,
                                             text, textScore);
            float score = base +
                          pinyin_ime::CharLM::kAlpha * textScore + ctxGain;
            if (phraseLike) {
                score -= pinyin_ime::CharLM::kLongSinglePairPenalty *
                         static_cast<float>(singlePairs);
            }
            // v0.9.334：时间疑问小加分，只作用于“时间词 + jidian”上下文。
            if (timeQuestionContext &&
                text.find("几点") != std::string::npos) {
                score += pinyin_ime::kTimeQuestionBonus;
            }
            // v0.9.336：事件名词 + 改期/取消动词的相邻词搭配。
            if (eventReschedule) {
                score += pinyin_ime::kEventRescheduleBonus;
            }
            items.push_back({raw, base, score, i, text});
        }
        // 短候选不套门限，保持原 top1/短词规则。
        if (!items.empty() && items[0].text.size() >= 18) {
            float baseTop = items[0].base;
            for (const auto &item : items) baseTop = std::max(baseTop, item.base);
            for (auto &item : items) {
                if (item.base < baseTop - pinyin_ime::CharLM::kRerankBaseGate)
                    item.score -= pinyin_ime::CharLM::kRerankBasePenalty;
            }
        }
        std::stable_sort(items.begin(), items.end(),
                         [](const Item &a, const Item &b) {
                             if (a.score != b.score) return a.score > b.score;
                             return a.order < b.order;
                         });
        std::vector<size_t> order;
        order.reserve(cands.size());
        bool changed = false;
        for (auto &item : items) {
            if (item.raw != order.size()) changed = true;
            order.push_back(item.raw);
        }
        for (size_t k = 0; k < cands.size(); ++k) {
            if (!used[k]) order.push_back(k);
        }
        if (order.size() == cands.size()) {
            displayToRaw_ = std::move(order);
            rerankActive_ = changed;
        }
    }
    // v0.9.175: 云候选占第 0 页尾部槽位（cloudShift_），本地候选起点随之后移，
    // 保证本地候选一条都不丢；索引空间统一用 begin+dispK，selectCandidate 直接可用。
    const size_t begin = localBegin();
    const size_t end = std::min<size_t>(cands.size(), begin + localPageCapacity());

    // ── 简拼 boost（与 CLI 一致）──────────────────────────────
    // 若 preedit 匹配简拼预设（如 zg→中国），把预设词移到首位显示。
    // boostSwap_ 记录实际候选索引，selectCandidate 做索引映射。
    boostSwap_ = 0;
    boostInsertWord_.clear();
    textBoostWords_.clear();
    textBoostIdxBase_ = SIZE_MAX;
    if (page_ == 0 && end > begin + 1) {
        std::string preeditStr = uiContext().preedit();
        // 去掉隔音符和空格
        std::string compact;
        for (char c : preeditStr) {
            if (c != '\'' && c != ' ') compact.push_back(c);
        }
        std::string pword = pinyin_ime::lookup_pinyin_boost(compact);
        if (!pword.empty()) {
            // 在当前页候选中查找预设词
            for (size_t i = begin + 1; i < end; ++i) {
                if (cands[i].toString() == pword) {
                    boostSwap_ = i;
                    break;
                }
            }
            // 预设词不在当前页候选中：尝试在全局候选中查找
            if (boostSwap_ == 0) {
                for (size_t i = 1; i < cands.size(); ++i) {
                    if (cands[i].toString() == pword) {
                        boostSwap_ = i;
                        break;
                    }
                }
            }
        }
        // v0.9.51: 预设词不在候选列表中：插入首位（与 CLI boost_abbreviation 一致）
        if (boostSwap_ == 0 && !pword.empty()) {
            if (pword != compact) boostInsertWord_ = pword;
        }
        // v0.9.114: 完整匹配未命中时，尝试通用元音尾词组合（如 jrmsha→家人们好啊）
        if (boostSwap_ == 0 && boostInsertWord_.empty()) {
            std::string combined = pinyin_ime::vowel_tail_combined(compact);
            if (!combined.empty() && combined != compact) boostInsertWord_ = combined;
        }
        // v0.9.46: 完整匹配失败时，尝试后缀匹配
        if (boostSwap_ == 0) {
            std::vector<std::string> cand_strs;
            for (size_t i = 0; i < cands.size(); ++i)
                cand_strs.push_back(cands[i].toString());
            boostSwap_ = pinyin_ime::lookup_suffix_boost_index(compact, cand_strs);
        }
        // v0.9.248：文本大词库（mmap 分片）命中词插首位。只在没有内置
        // 简拼 boost 时插入；不改变 libime 候选池，选词仍走 boostInsertWord_
        // 的既有上屏路径。词库未就绪时直接跳过，首键不等待。
        // v0.9.249：先查完整拼音精确命中；只有 compact 不是合法完整拼音时，
        // 才补前缀/简拼查询，保证 nihao 这类正常全拼不被随机前缀词劫持。
        if (boostSwap_ == 0 && boostInsertWord_.empty() &&
            compact.size() >= 2 && engine_->extraTextReady()) {
            const bool loose = !is_valid_pinyin(compact);
            auto extra = engine_->extraTextCandidates(compact, 4);
            if (extra.empty() && loose)
                extra = engine_->extraTextCandidates(compact, 20, true);
            // 完整拼音精确命中仍只插第一条，保持 0.9.248 的稳定首选；
            // 前缀/简拼可能命中多条，全部放进候选窗（最多 9 条，正好一页），
            // 目标词不会因为只插第一条而“池里根本没有”。
            if (!loose) {
                if (!extra.empty()) textBoostWords_.push_back(extra[0]);
            } else {
                for (const auto &w : extra) {
                    bool inPool = false;
                    for (size_t i = 0; i < cands.size(); ++i) {
                        if (cands[i].toString() == w) {
                            inPool = true;
                            break;
                        }
                    }
                    if (inPool) continue;
                    if (std::find(textBoostWords_.begin(), textBoostWords_.end(), w) !=
                        textBoostWords_.end())
                        continue;
                    textBoostWords_.push_back(w);
                    if (textBoostWords_.size() >= 9) break;
                }
            }
        }
    }

    // 重排与简拼 boost 的协调：pword 已在候选里时，把它挪到显示首位；
    // 需要「插入首位」时退回原顺序，避免插入词造成索引错位。
    if (rerankActive_) {
        if (!boostInsertWord_.empty()) {
            displayToRaw_.clear();
            rerankActive_ = false;
        } else if (boostSwap_ > 0) {
            for (size_t d = 0; d < displayToRaw_.size(); ++d) {
                if (displayToRaw_[d] == boostSwap_) {
                    std::swap(displayToRaw_[0], displayToRaw_[d]);
                    break;
                }
            }
            boostSwap_ = 0;
        }
    }

    // v0.9.175: cloudWords_ 已在 refreshUI 里按缓存算好（含去重/限条数），
    // 这里只把它追加到第 0 页本地候选之后。

    inputContext_->inputPanel().reset();
    inputContext_->inputPanel().setPreedit(preeditText);
    if (end > begin) {
        auto candidateList = std::make_unique<CommonCandidateList>();
        const size_t pageBase = begin; // v0.9.175: 索引空间以本地候选起点为基准（云候选会占第 0 页尾部槽位）
        size_t dispK = 0;
        // v0.9.115: 鼠标点击候选上屏——用 PinyinCandidateWord（select() 回调
        // selectCandidate(显示索引)）替代 DisplayOnlyCandidateWord（select() 空实现，
        // 点击无效）。显示索引约定与数字键/空格一致：page*pageSize + 页内显示位。
        if (!boostInsertWord_.empty() && page_ == 0) {
            candidateList->append<PinyinCandidateWord>(Text(boostInsertWord_),
                                                       this, pageBase + dispK);
            ++dispK;
        }
        if (page_ == 0 && !textBoostWords_.empty()) {
            textBoostIdxBase_ = pageBase + dispK;
            for (const auto &word : textBoostWords_) {
                candidateList->append<PinyinCandidateWord>(Text(word), this,
                                                           pageBase + dispK);
                ++dispK;
            }
        }
        for (size_t i = begin; i < end; ++i) {
            size_t displayIdx = i;
            // v0.9.197：字符重排后的显示索引 → 原始候选索引
            if (rerankActive_ && i < displayToRaw_.size()) {
                displayIdx = displayToRaw_[i];
            // 简拼 boost：交换候选 0 和 boostSwap_ 的显示位置（仅未重排时）
            } else if (boostSwap_ > 0 && page_ == 0) {
                if (i == begin) displayIdx = boostSwap_;
                else if (i == boostSwap_) displayIdx = begin;
            }
            // v0.9.111: 移除首选候选的拼音标注（用户反馈第一项后面跟着完整全拼）
            Text candText(cands[displayIdx].toString());
            candidateList->append<PinyinCandidateWord>(candText, this,
                                                       pageBase + dispK);
            ++dispK;
        }
        // v0.9.175: 云候选（仅第 0 页）——排在本地候选之后，占 cloudShift_ 个预留槽位，
        // 索引 cloudIdxBase_..+n 由 selectCandidate 识别后直接上屏（不进 libime 上下文）。
        cloudIdxBase_ = SIZE_MAX;
        if (page_ == 0 && !cloudWords_.empty()) {
            cloudIdxBase_ = pageBase + dispK;
            for (size_t k = 0; k < cloudWords_.size(); ++k) {
                candidateList->append<PinyinCandidateWord>(Text(cloudWords_[k]),
                                                           this, cloudIdxBase_ + k);
            }
        }
        candidateList->setPageSize(static_cast<int>(ps));
        candidateList->setSelectionKey(selectionKeys_);
        candidateList->setCursorIncludeUnselected(true);
        // 候选焦点视觉高亮：把 classicui 的「高亮光标」对齐到 candFocus_（页内 0..8），
        // 让 Ctrl+←/→ 移动焦点后，候选窗里高亮的就是即将上屏的那个候选（第 15 轮只做了
        // 上屏语义、视觉仍固定在第 1 个）。candFocus_ 已在 keyEvent 钳制到 < end-begin，
        // 且 end>begin 时才走到这里，故索引必有效。翻页/新拼音/退格已把 candFocus_ 归零。
        // v0.9.174: 候选窗必须画出「选中态」。5.1.7 的 CommonCandidateList 没有
        // setCursorIndex，光标初始为 -1（classicui 见到 -1 就不画高亮），因此要
        // 至少 nextCandidate() 一次把光标推到 0；candFocus_>0 时再继续右移。
        // 旧实现只在 candFocus_>0 时移动，首选永远没有蓝色高亮，手感不像搜狗。
        for (unsigned ci = 0; ci <= candFocus_; ++ci)
            candidateList->nextCandidate();
        inputContext_->inputPanel().setCandidateList(std::move(candidateList));
    }
    inputContext_->updatePreedit();
    inputContext_->updateUserInterface(UserInterfaceComponent::InputPanel);
    // v0.9.236：X11 原生客户端（实测 nedit）的 XIM caret 高度为 0，
    // fcitx5 classicui 会固定下移 10px（xcbinputwindow.cpp:
    // y + (h ? h : 10 * dpi/96)）。客户端在本轮按键结束后还会写回
    // h=0，所以同步 setCursorRect 会被覆盖；投递一个 post event，在
    // 当前按键事件处理完之后把零高度矩形规范化为 1px，让 classicui
    // 收到最后一次 CursorRectChanged 重排。只改候选窗锚点。
    if (inputContext_->cursorRect().height() <= 0) {
        Instance *inst = engine_->instance();
        cursorFixSource_ = inst->eventLoop().addPostEvent([inst](EventSource *) {
            if (auto *ic = inst->mostRecentInputContext()) {
                const auto r = ic->cursorRect();
                if (r.height() <= 0 && r.width() >= 0) {
                    // Rect 构造参数是 (x1, y1, x2, y2)，不是宽高。
                    ic->setCursorRect(
                        Rect(r.left(), r.top(),
                             r.left() + std::max(1, r.width()), r.top() + 1),
                        ic->scaleFactor());
                }
            }
            return false;  // one-shot
        });
    }
}

void PinyinIMEState::kickCloudQuery() {
    auto cloud = engine_->cloudClient();
    if (!cloud) return;

    std::string py = activeCompact();
    if (py.size() < 2) return;
    // 已有缓存（含 cloud-cache 命中）就不必再请求
    if (!cloud->query_cache_only(py).empty()) return;
    if (!engine_->cloudMarkInFlight(py)) return;

    // 后台线程发 HTTP（超时 1.5s 上限），完成后把「刷新 UI」投递回主循环。
    // 注意：不能在线程里直接碰 InputContext / InputPanel（非线程安全）。
    // 捕获的是 shared_ptr 客户端与引擎指针，不碰 state，避免输入上下文销毁后 UAF。
    PinyinIMEEngine *eng = engine_;
    Instance *inst = engine_->instance();
    std::thread([cloud, eng, inst, py]() {
        auto cands = cloud->query(py);
        FCITX_DEBUG() << "pinyinime cloud: " << py << " -> " << cands.size()
                      << " candidates";
        eng->cloudClearInFlight(py);
        // 返回的 EventSource 必须由 engine 持有到回调执行，否则析构即注销事件
        eng->keepCloudRefreshSource(inst->eventLoop().addPostEvent(
            [inst, eng](EventSource *) {
                if (auto *ic = inst->mostRecentInputContext()) {
                    if (auto *st = ic->propertyFor(eng->factory())) {
                        st->refreshUI();
                    }
                }
                return false;  // one-shot
            }));
    }).detach();
}

void PinyinIMEState::rebuildCorrectionPreview() {
    // 纠错预览只在短输入、无 shadow/长句/英文/符号态时启用。长句仍走
    // shadow 候选；英文/数字/合法全拼不进入纠错，保持原候选路径。
    if (!engine_->config().enableCorrect.value() || longMode_ || shadowActive_ ||
        context_.empty() || englishMode_ || vMode_ || emojiMode_) {
        correctionCtx_.reset();
        correctionActive_ = false;
        correctionSource_.clear();
        return;
    }

    std::string raw;
    raw.reserve(context_.preedit().size());
    for (char c : context_.preedit()) {
        if (c != '\'' && c != ' ') raw.push_back(c);
    }
    if (raw == correctionSource_) {
        return;
    }
    correctionSource_ = raw;
    correctionCtx_.reset();
    correctionActive_ = false;

    if (raw.empty()) return;
    for (unsigned char c : raw) {
        if (c >= '0' && c <= '9') return;
    }
    // 与空格旧路径语义保持一致：只修“非合法全拼”的错拼；合法全拼交给
    // libime，避免把 senme/zongguo 这类正常音节组合强行改写。
    if (pinyin_corrector::is_full_pinyin(raw)) return;
    if (pinyin_ime::is_known_english_or_abbrev(raw)) return;
    if (!pinyin_corrector::should_correct(raw)) return;

    std::string fixed = pinyin_corrector::correct_to_string(raw);
    if (fixed.empty()) return;
    std::string fixedCompact;
    fixedCompact.reserve(fixed.size());
    for (unsigned char c : fixed) {
        if (std::isalpha(c)) fixedCompact.push_back(static_cast<char>(c));
    }
    if (fixedCompact.empty() || fixedCompact == raw) return;

    auto preview = std::make_unique<libime::PinyinContext>(engine_->ime());
    if (shuangpinEnabled_) {
        preview->setUseShuangpin(true);
    }
    for (char c : fixed) {
        preview->type(std::string(1, c));
    }
    if (preview->empty()) return;
    correctionCtx_ = std::move(preview);
    correctionActive_ = true;
}

void PinyinIMEState::refreshUI() {
    if (std::getenv("PINYINIME_PROFILE_CLIENT")) {
        // v0.9.235 应用矩阵诊断：客户端上报的光标矩形 + preedit 长度/当前页。
        // 只在测试环境变量开启时写盘，产品默认零开销。
        const auto r = inputContext_->cursorRect();
        const size_t packed =
            (static_cast<size_t>(static_cast<uint16_t>(r.width())) << 16) |
            static_cast<uint16_t>(r.height());
        usabilityProfileLog("client_rect", r.left(), r.top(), packed);
        usabilityProfileLog("client_preedit", context_.preedit().size(),
                            shadowCands_.size(), page_);
    }
    // v0.9.219：工作线程完成事件也会走这里；先同步快照再算云候选/页数。
    syncShadowSnapshot();
    // v0.9.330：候选/预编辑改用纠错预览上下文；原始 context_ 不动。
    rebuildCorrectionPreview();
    const size_t ps = pageSize();

    // v0.9.220：长输入主 context 冻结，不再枚举它的候选/查云缓存；
    // 页数直接由 shadow 快照长度决定，避免主 context 的重复枚举成本。
    if (longMode_) {
        cloudShift_ = 0;
        cloudWords_.clear();
        maxPage_ = shadowCands_.empty() ? 0 : (shadowCands_.size() - 1) / ps;
        if (page_ > maxPage_) page_ = maxPage_;
        const auto uiStart = std::chrono::steady_clock::now();
        updateUI();
        const double uiMs = std::chrono::duration<double, std::milli>(
                               std::chrono::steady_clock::now() - uiStart)
                               .count();
        if (profileEnabled()) {
            usabilityProfileLog("long_ui", uiMs, shadowCands_.size(), 0);
            // 回归断言用：刷新发生时的墙钟毫秒（epoch），便于验证"停手后无键刷新"。
            const double wallMs =
                std::chrono::duration<double, std::milli>(
                    std::chrono::system_clock::now().time_since_epoch())
                    .count();
            usabilityProfileLog("long_ui_at", wallMs, shadowCands_.size(),
                                shadowCandsKey_.size());
        }
        profileKeyLag(shadowCands_.size());
        // 长句的 UI 刷新可能由按键路径直接同步快照触发，不经过 postShadowRefresh；
        // 这里补一次 ui_lag，保证每条快照只记一次。
        profileShadowUiLag();
        return;
    }

    const auto &cands = uiContext().candidatesToCursor();

    // v0.9.175 云拼音候选：在 refreshUI 里一次算好（只读缓存，绝不阻塞输入路径），
    // updateUI 只负责把 cloudWords_ 追加到第 0 页尾部。
    cloudShift_ = 0;
    cloudWords_.clear();
    if (ps > 2 && !uiContext().empty()) {
        if (auto cloud = engine_->cloudClient()) {
            std::string py;
            for (char c : uiContext().preedit()) {
                if (c != '\'' && c != ' ') py.push_back(c);
            }
            if (py.size() >= 2) {
                // 本机最多取 2 条，且至少给本地候选留 1 个槽位
                size_t cap = std::min<size_t>(2, ps - 1);
                for (const auto &c : cloud->query_cache_only(py)) {
                    if (cloudWords_.size() >= cap) break;
                    // 与本页本地候选去重（云候选经常和首选重复）
                    bool dup = false;
                    for (size_t i = 0; i < std::min<size_t>(cands.size(), ps - cap); ++i) {
                        if (cands[i].toString() == c.chinese) { dup = true; break; }
                    }
                    if (!dup) cloudWords_.push_back(c.chinese);
                }
            }
        }
    }
    cloudShift_ = cloudWords_.size();

    const size_t firstCap = ps - cloudShift_;
    if (cands.empty()) {
        maxPage_ = 0;
    } else if (cands.size() <= firstCap) {
        maxPage_ = 0;
    } else {
        maxPage_ = 1 + (cands.size() - firstCap - 1) / ps;
    }
    if (page_ > maxPage_) {
        page_ = maxPage_;
    }
    updateUI();
    if (profileEnabled()) {
        // v0.9.236：所有 UI 刷新都记墙钟，供终端类客户端（无 longMode）测停手刷新。
        const double wallMs = std::chrono::duration<double, std::milli>(
            std::chrono::system_clock::now().time_since_epoch()).count();
        usabilityProfileLog("ui_at", wallMs, cands.size(), 0);
    }
    profileKeyLag(cands.size());
}

void PinyinIMEState::selectCandidate(size_t idx) {
    // v0.9.213：shadow 候选直接提交，不经过主 libime context。
    // v0.9.219：数字键/点击可能发生在工作线程刚完成但 UI 事件尚未执行时；
    // 提交前确认快照对应当前 compact，避免拿上一键的候选上屏。
    if (shadowActive_ && !context_.empty()) {
        const std::string currentCompact = activeCompact();
        if (shadowCandsKey_ != currentCompact) {
            waitForShadowCurrent(20);
        }
    }
    if (shadowActive_) {
        if (idx >= shadowCands_.size()) return;
        const std::string pinyin = activeCompact();
        const std::string text = shadowCands_[idx];
        undoStack_.emplace_back(text, pinyin);
        if (undoStack_.size() > 32) undoStack_.erase(undoStack_.begin());
        context_.clear();
        exitLongMode();
        rawInput_.clear();
        shadowDirty_ = false;
        // 代数加一，工作线程在飞任务自动判废；不在主线程 reset context。
        invalidateShadow();
        page_ = 0;
        maxPage_ = 0;
        candFocus_ = 0;
        commitText(text);
        refreshUI();
        return;
    }
    const auto &cands = uiContext().candidatesToCursor();
    // v0.9.249：文本词库前缀/简拼插入的多条候选，按插入区间直接上屏。
    if (page_ == 0 && textBoostIdxBase_ != SIZE_MAX && idx >= textBoostIdxBase_ &&
        idx < textBoostIdxBase_ + textBoostWords_.size()) {
        const std::string word = textBoostWords_[idx - textBoostIdxBase_];
        std::string pinyin;
        for (char c : uiContext().preedit()) {
            if (c != '\'' && c != ' ') pinyin.push_back(c);
        }
        undoStack_.emplace_back(word, pinyin);
        if (undoStack_.size() > 32) undoStack_.erase(undoStack_.begin());
        context_.clear();
        rawInput_.clear();
        boostSwap_ = 0;
        boostInsertWord_.clear();
        textBoostWords_.clear();
        textBoostIdxBase_ = SIZE_MAX;
        commitText(word);
        refreshUI();
        return;
    }
    // v0.9.175 云候选：占第 0 页尾部槽位，索引区间 [cloudIdxBase_, +cloudWords_.size())，
    // 直接上屏（不进 libime 上下文），并同样记进误上屏撤回栈。
    if (cloudIdxBase_ != SIZE_MAX && idx >= cloudIdxBase_ &&
        idx < cloudIdxBase_ + cloudWords_.size()) {
        const size_t k = idx - cloudIdxBase_;
        if (k < cloudWords_.size()) {
            const std::string word = cloudWords_[k];
            std::string pinyin;
            for (char c : uiContext().preedit()) {
                if (c != '\'' && c != ' ') pinyin.push_back(c);
            }
            undoStack_.emplace_back(word, pinyin);
            if (undoStack_.size() > 32) undoStack_.erase(undoStack_.begin());
            context_.clear();
            rawInput_.clear();
            boostSwap_ = 0;
            boostInsertWord_.clear();
            commitText(word);
            refreshUI();
            return;
        }
    }
    // v0.9.197：字符重排后，显示索引先映射回原始候选索引；简拼 boost 的
    // 原始索引交换仍在其后执行（重排启用时 boostSwap_ 已归零）。
    if (rerankActive_ && idx < displayToRaw_.size()) {
        idx = displayToRaw_[idx];
    }
    if (uiContext().empty() || idx >= cands.size()) {
        return;
    }
    // v0.9.112: 提前保存原始 preedit（含 ' 分隔音节），用于选词后记忆全拼→简拼
    const std::string rawPreedit = uiContext().preedit();
    // v0.9.51: boost 插入词处理：用户选首位且 boostInsertWord_ 非空时，直接提交预设词
    if (!boostInsertWord_.empty() && page_ == 0 && idx == 0) {
        std::string pinyin;
        for (char c : uiContext().preedit()) {
            if (c != '\'' && c != ' ') pinyin.push_back(c);
        }
        undoStack_.emplace_back(boostInsertWord_, pinyin);
        if (undoStack_.size() > 32) undoStack_.erase(undoStack_.begin());
        context_.clear();
        rawInput_.clear();
        commitText(boostInsertWord_);
        boostInsertWord_.clear();
        refreshUI();
        return;
    }
    // 简拼 boost 索引映射：显示位置 0↔boostSwap_ 交换
    if (boostSwap_ > 0 && page_ == 0) {
        if (idx == page_ * pageSize()) idx = boostSwap_;
        else if (idx == boostSwap_) idx = page_ * pageSize();
    }
    // 误上屏撤回：先收集恢复拼音（必须在此刻——selectCandidatesToCursor 之后
    // preedit() 会变化/清空，撤回时才能把拼音放回候选态）。
    std::string pinyin;
    for (char c : uiContext().preedit()) {
        if (c != '\'' && c != ' ') {
            pinyin.push_back(c);
        }
    }
    uiContext().selectCandidatesToCursor(idx);
    if (uiContext().selected()) {
        const std::string text = uiContext().sentence();
        if (!text.empty()) {
            // v0.9.112: 用户输入全拼并选词成功 → 记忆「全拼首字母=词」
            try_remember_abbr_from_full(rawPreedit, text);
            // 与 CLI commit() 语义一致——仅「候选整句上屏」进栈
            // （英文/标点/表情不动），上限 32 条防膨胀。
            undoStack_.emplace_back(text, pinyin);
            if (undoStack_.size() > 32) {
                undoStack_.erase(undoStack_.begin());
            }
            uiContext().learn();
            commitText(text);
        }
        reset();
    } else {
        // 只选了一个分段、还有后续：继续让候选指向下一段。
        uiContext().learn();
        refreshUI();
    }
    // v0.9.650：只置脏，不在这里全量重写两个文件（每次上屏 17-43ms）。
    // 真正落盘见 PinyinIMEEngine::saveUserDataIfIdle()。
    engine_->markUserDataDirty();
}

void PinyinIMEState::flipPage(int dir) {
    if (dir < 0) {
        if (page_ > 0) {
            --page_;
        }
    } else {
        if (page_ < maxPage_) {
            ++page_;
        }
    }
    candFocus_ = 0; // 翻页后焦点回到页首
    updateUI();
}

void PinyinIMEState::commitPunctuation(const std::string &fullwidth) {
    // 打拼音中：先上屏首选；空闲：直接上屏标点。与 CLI 的 select_and_commit 语义一致。
    if (!uiContext().empty()) {
        selectCandidate(0);
    }
    commitText(fullwidth);
    if (!uiContext().empty()) {
        refreshUI();
    }
}

void PinyinIMEState::undoLastCommit() {
    // 正在输入拼音时不撤回（避免误伤当前编辑）；无撤回历史直接忽略。
    if (!context_.empty() || undoStack_.empty()) {
        return;
    }
    const auto [text, pinyin] = undoStack_.back();
    undoStack_.pop_back();
    // 1) 向前台应用转发 BackSpace × text 字符数，删掉刚上屏的文本。
    //    （依赖应用支持退格删除；xterm/常见编辑器都支持。）
    for (size_t i = 0; i < utf8Len(text); ++i) {
        inputContext_->forwardKey(Key(FcitxKey_BackSpace, KeyState::NoState));
    }
    // 2) 把拼音恢复回候选态（与 CLI 撤回语义一致，用户可继续编辑/重上屏）。
    //    应用消歧，使撤回后预编辑与上屏前一致。
    context_.clear();
    exitLongMode();
    rawInput_.clear();
    page_ = 0;
    maxPage_ = 0;
    {
        std::string disambig = disambiguate_if_needed(pinyin); // v0.9.183：纯全拼不拆音节
        for (char c : disambig) {
            if ((c >= 'a' && c <= 'z') || c == '\'') {
                context_.type(std::string(1, c));
            }
        }
        shadowDirty_ = true;
    }
    refreshUI();
}

// ---------------- PinyinIMEEngine ----------------

static void usabilityProfileLog(const char *tag, double ms, size_t a, size_t b);

PinyinIMEEngine::PinyinIMEEngine(Instance *instance)
    : instance_(instance) {
    // v0.9.234：pipe 唤醒源，必须在主线程（构造函数）建立。
    if (pipe2(shadowWakeFds_, O_NONBLOCK | O_CLOEXEC) == 0) {
        shadowWakeSource_ = instance_->eventLoop().addIOEvent(
            shadowWakeFds_[0], IOEventFlag::In,
            [this](EventSourceIO *, int, IOEventFlags) {
                char buf[64];
                while (read(shadowWakeFds_[0], buf, sizeof(buf)) > 0) {
                }
                auto *ic = instance_->mostRecentInputContext();
                auto *st = ic ? ic->propertyFor(&factory_) : nullptr;
                const bool applied = st && st->syncShadowSnapshot();
                usabilityProfileLog("wake_io", 0, st ? 1 : 0, applied ? 1 : 0);
                if (applied) st->refreshUI();
                return true;  // 保留监听
            });
    } else {
        FCITX_WARN() << "pinyinime: shadow wake pipe failed";
    }
    // 关键顺序：必须先 reloadConfig()，再 registerProperty()。
    // registerProperty 会立即为「已存在」的 InputContext 调用 factory（见
    // pinyinime.h 中 factory_ 的 lambda），factory 内部调用 ensureDataLoaded()
    // 加载词典/LM。若此时配置尚未读取，DataDir/UserDataDir/EnableFuzzy 等
    // 会沿用编译默认值，用户在 conf/pinyinime.conf 里的设置不生效
    // （v0.9.101 及以前的实际缺陷：XIM server 先建 IC，addon 后加载）。
    //
    // fcitx5 的 addon 用户配置（conf/pinyinime.conf）默认由 DBus 模块 SetConfig
    // 载入；无 DBus 构建（如 headless Xvfb 实测）不会走该路径，故显式读取一次，
    // 使 EnableCorrect/DataDir/UserDataDir 等配置独立于 DBus 生效。
    reloadConfig();

    // v0.9.255：启动预热。libime 的词典 trie 与语言模型索引在第一次
    // type() 时才真正触达，冷首键会比稳态多约 2.7ms。这里在 addon
    // 初始化阶段构造一个临时 context，打一次 z 再清空，把这次一次性
    // 成本留在 daemon 启动阶段，绝不进入用户按键热路径。
    // 预打失败不影响功能：ensureDataLoaded() 返回 false 时照常注册，
    // 首次按键仍走原来的懒加载路径。
    if (ensureDataLoaded()) {
        // v0.9.256：预热是纯优化，任何异常都只能降级，不能阻止 addon 注册。
        try {
            const auto warmStart = std::chrono::steady_clock::now();
            {
                libime::PinyinContext warmContext(ime_.get());
                if (config().enableShuangpin.value()) {
                    warmContext.setUseShuangpin(true);
                }
                warmContext.type("z");
                warmContext.clear();
            }
            const double warmMs = std::chrono::duration<double, std::milli>(
                                      std::chrono::steady_clock::now() - warmStart)
                                      .count();
            FCITX_INFO() << "pinyinime: startup warmup type(z) " << warmMs
                         << "ms";
        } catch (const std::exception &e) {
            FCITX_WARN() << "pinyinime: startup warmup failed, continue: "
                         << e.what();
        } catch (...) {
            FCITX_WARN() << "pinyinime: startup warmup failed, continue: unknown";
        }
    }

    // FactoryFor 不会自动注册，必须显式注册到 InputContextManager，否则
    // slot_ = -1、propertyFor() 越界读垃圾指针。
    // （对照官方 keyboard addon 的 registerProperty("keyboardState", ...)）
    instance_->inputContextManager().registerProperty("pinyinimeState",
                                                      &factory_);
}

PinyinIMEEngine::~PinyinIMEEngine() {
    extraTextStop_ = true;
    if (extraTextThread_.joinable()) extraTextThread_.join();
    {
        std::lock_guard<std::mutex> lk(extraTextMutex_);
        extraText_.reset();
        extraTextReady_ = false;
    }
    saveUserData();
    shadowWakeSource_.reset();
    if (shadowWakeFds_[0] >= 0) close(shadowWakeFds_[0]);
    if (shadowWakeFds_[1] >= 0) close(shadowWakeFds_[1]);
}

bool PinyinIMEEngine::ensureDataLoaded() {
    if (ime_) {
        return true;
    }
    const std::string dataDir = config().dataDir.value();
    const std::vector<std::string> lmCandidates = {
        dataDir + "/libime/zh_CN.lm", dataDir + "/zh_CN.lm",
        "/usr/lib/libime/zh_CN.lm", "/usr/lib64/libime/zh_CN.lm",
        "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm",
        "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm",
        "/usr/share/libime/zh_CN.lm", "/usr/share/libime/sc.lm"};
    const std::vector<std::string> dictCandidates = {
        dataDir + "/sc.dict", dataDir + "/libime/sc.dict",
        "/usr/share/libime/sc.dict", "/usr/lib/libime/sc.dict",
        "/usr/lib64/libime/sc.dict",
        "/usr/lib/x86_64-linux-gnu/libime/sc.dict",
        "/usr/lib/aarch64-linux-gnu/libime/sc.dict"};
    // 先看有没有候选文件；真正的可读性/格式校验在 tryLoad 里做。
    const std::string firstLm = findData(lmCandidates, "language model (zh_CN.lm)");
    const std::string firstDict = findData(dictCandidates, "system dict (sc.dict)");
    if (firstLm.empty() || firstDict.empty()) {
        FCITX_WARN() << "pinyinime: data not found, pinyin engine disabled. "
                        "安装 libime 数据包，或在 conf 里设置 DataDir。";
        return false;
    }

    // v0.9.256：坏路径不能让 addon 创建失败。按 LM × dict 候选依次尝试；
    // 任一组合能构造并加载成功就采用，首个坏文件只记 warning 后跳过。
    auto tryLoad = [&](const std::string &lm, const std::string &dict) {
        try {
            auto candidate = std::make_unique<libime::PinyinIME>(
                std::make_unique<libime::PinyinDictionary>(),
                std::make_unique<libime::UserLanguageModel>(lm.c_str()));
            candidate->dict()->load(libime::PinyinDictionary::SystemDict,
                                    dict.c_str(),
                                    libime::PinyinDictFormat::Binary);
            ime_ = std::move(candidate);
            lmPath_ = lm;
            dictPath_ = dict;
            return true;
        } catch (const std::exception &e) {
            FCITX_WARN() << "pinyinime: data load failed lm=" << lm
                         << " dict=" << dict << " error=" << e.what();
        } catch (...) {
            FCITX_WARN() << "pinyinime: data load failed lm=" << lm
                         << " dict=" << dict << " error=unknown";
        }
        ime_.reset();
        return false;
    };

    bool loaded = false;
    for (const auto &lm : lmCandidates) {
        if (!fileExists(lm)) continue;
        for (const auto &dict : dictCandidates) {
            if (!fileExists(dict)) continue;
            if (tryLoad(lm, dict)) {
                loaded = true;
                break;
            }
        }
        if (loaded) break;
    }
    if (!loaded) {
        FCITX_WARN() << "pinyinime: no usable lm/dict pair, pinyin engine disabled";
        return false;
    }

    ime_->setNBest(
        static_cast<size_t>(std::max(1, config().nbest.value())));
    // v0.9.90: 音节分隔显示 — Pinyin 模式在音节间加空格，用户能看到引擎如何切分
    ime_->setPreeditMode(libime::PinyinPreeditMode::Pinyin);
    if (config().enableFuzzy.value()) {
        ime_->setFuzzyFlags(buildFuzzyFlags(config()));
    }

    // 双拼 profile（与 CLI setShuangpinProfile 一致）
    if (config().enableShuangpin.value()) {
        auto sp = shuangpinProfileFrom(config().shuangpinScheme.value());
        ime_->setShuangpinProfile(std::make_shared<libime::ShuangpinProfile>(sp));
    }

    // 用户词库 / 自学习历史持久化。用户数据坏了只丢用户词/历史，
    // 不能把已经加载好的系统词典/LM 一起拖死。
    const std::string userDir = expandHome(config().userDataDir.value());
    std::error_code ec;
    std::filesystem::create_directories(userDir, ec);
    // v0.9.654：这条 ec 以前被完全忽略。目录建不出来（磁盘满 / HOME 只读 / UserDataDir
    // 指到一个普通文件上）时，后面每一次落盘都会失败，而用户看到的是「输入法一切正常」——
    // 攒一个月的自造词一个都没存下来。这里启动就说清楚。
    if (ec) {
        FCITX_WARN() << "pinyinime: 用户数据目录不可用 " << userDir << "（"
                     << ec.message()
                     << "）：本次会话学到的词不会被保存。请检查该路径的权限与磁盘空间";
    }
    userHistPath_ = userDir + "/user.history";
    userDictPath_ = userDir + "/user.dict";
    userDataDir_ = userDir;
    // v0.9.662：上次会话的落盘失败必须让用户看见。以前「上次保存失败」只活在内存里，
    // 重启后完全消失 —— 用户以为词都在，其实那批学习数据早就没了。
    // 标记由 saveUserData() 写、成功落盘后清；这里只读不删（还没成功保存过）。
    {
        const std::string lastFail = pinyin_ime::read_save_failed_marker(userDir);
        if (!lastFail.empty()) {
            FCITX_WARN() << "pinyinime: 上次运行有学习数据没保存成功（" << lastFail
                         << "）：那批词可能已经丢失。请检查磁盘空间与 " << userDir
                         << " 的写权限；本次落盘成功后这条提示会自动消失";
        }
    }
    // v0.9.649：与 pinyin_ime_cli.cpp 的 phraseFile 保持同一路径，两个入口共用一份短语表。
    userPhrasePath_ = userDir + "/custom_phrases.txt";
    // v0.9.653：加载前先清掉上次异常退出（kill -9 / 断电）留下的 .tmp 残留。
    // v0.9.651 的原子写保证「不会出现半截正式文件」，但 rename 之前被打断就会留下
    // user.dict.tmp；它不会被任何代码读到，纯粹占盘（用户词库大时可达数百 KB），
    // 清掉是安全的：.tmp 只在 saveUserData() 内部短暂存在，进程启动时它必然是废的。
    for (const std::string &tmp : {userHistPath_ + ".tmp",
                                   userDictPath_ + ".tmp"}) {
        std::error_code tmpEc;
        if (std::filesystem::exists(tmp, tmpEc)) {
            std::filesystem::remove(tmp, tmpEc);
            FCITX_INFO() << "pinyinime: 已清理上次异常退出留下的残留 " << tmp;
        }
    }
    // v0.9.653：历史与用户词库**分别**加 try，且失败时把坏文件改名保留 + 明确告警。
    // 原来两者共用一个 try、catch 里只打一行 WARN：坏文件留在原地，下次启动照样失败，
    // 等于用户的词库永久丢失，而屏幕上没有任何提示——用户只会觉得「我打的词又忘了」。
    // user.dict 是唯一无法重建的数据（系统词典能重装），必须让用户看得见它在哪。
    {
        // 崩溃备份名用本地时间，便于用户自己在文件管理器里找；失败则不备份（不能因为
        // 备份不动就把「加载失败」变成「启动失败」）。
        const std::string stamp = corruptStamp();
        if (fileExists(userHistPath_)) {
            try {
                std::ifstream fin(userHistPath_);
                if (fin) {
                    ime_->model()->load(fin);
                }
            } catch (const std::exception &e) {
                quarantineCorruptFile(userHistPath_, stamp, "user.history", e.what());
            } catch (...) {
                quarantineCorruptFile(userHistPath_, stamp, "user.history", "unknown");
            }
        }
        const auto userDictStart = std::chrono::steady_clock::now();
        if (fileExists(userDictPath_)) {
            try {
                ime_->dict()->load(libime::PinyinDictionary::UserDict,
                                   userDictPath_.c_str(),
                                   libime::PinyinDictFormat::Binary);
            } catch (const std::exception &e) {
                quarantineCorruptFile(userDictPath_, stamp, "user.dict", e.what());
            } catch (...) {
                quarantineCorruptFile(userDictPath_, stamp, "user.dict", "unknown");
            }
        }
        {
            const double userMs = std::chrono::duration<double, std::milli>(
                                      std::chrono::steady_clock::now() -
                                      userDictStart)
                                      .count();
            std::error_code sizeEc;
            const auto userBytes =
                std::filesystem::file_size(userDictPath_, sizeEc);
            usabilityProfileLog("userdict_load", userMs,
                                sizeEc ? 0 : static_cast<size_t>(userBytes),
                                fileExists(userDictPath_) ? 1 : 0);
        }
    }
    // v0.9.651：门禁钩子。PINYINIME_SELFTEST_SAVE=1 时加载完用户数据立刻走一次落盘，
    // 让 addon_runtime_smoke 能真的观测到「写 .tmp → rename 覆盖」这条路径 —— 否则
    // 无头冒烟里根本不会选词，userDataDirty_ 永远是 false，原子写代码一次都跑不到。
    // 不设该变量时完全不执行，产品行为不变。
    if (const char *selftestSave = std::getenv("PINYINIME_SELFTEST_SAVE");
        selftestSave && *selftestSave == '1') {
        markUserDataDirty();
        saveUserData();
        // v0.9.662：配合 PINYINIME_SELFTEST_FSYNC_FAIL=1 时这里其实是「失败」，
        // 打 completion 字样会误导门禁判读，所以带上是否还脏（脏 = 没保存成功）。
        FCITX_INFO() << "pinyinime: SELFTEST_SAVE 落盘完成 hist=" << userHistPath_
                     << " dict=" << userDictPath_
                     << " dirty=" << (userDataDirty_ ? "1" : "0");
    }
    // v0.9.332：用户词库之后合并随包补充词，避免 load(UserDict) 覆盖用户词。
    loadBundledLexicon(ime_.get(), findBundledLexicon(dataDir));
    // v0.9.652：记下「这一次真正生效」的三项，供 reloadConfig 做变更对比。
    // 存原始配置值（不是 expandHome 之后的），这样和用户改完看到的字符串可比。
    loadedDataDir_ = config().dataDir.value();
    loadedUserDataDir_ = config().userDataDir.value();
    loadedExtraDictText_ = config().extraDictText.value();
    const std::string extraTextPath = expandHome(config().extraDictText.value());
    if (!extraTextPath.empty()) startExtraTextLoad(extraTextPath);
    charLM_ = pinyin_ime::CharLM::findDefault();
    if (charLM_) {
        FCITX_INFO() << "pinyinime: char rerank model=" << charLM_->path()
                     << " vocab=" << charLM_->vocabSize();
    } else {
        FCITX_WARN() << "pinyinime: char_trigram.bin not found, rerank disabled";
    }
    // v0.9.557：启动日志自述数据指纹（size/mtime），数据过旧时单独告警。
    // 同一版二进制换成 2022 系统数据，holdout 句级会从 32.17% 掉到 20.42%
    // （差 141 句 / 11.75pp），「装了却用旧数据」必须在日志里一眼可见。
    const std::string lmDesc = pinyin_ime::describe_data_file(lmPath_);
    const std::string dictDesc = pinyin_ime::describe_data_file(dictPath_);
    FCITX_INFO() << "pinyinime: loaded lm=" << lmPath_ << " dict=" << dictPath_;
    FCITX_INFO() << "pinyinime: DATA | lm " << lmPath_ << " " << lmDesc;
    FCITX_INFO() << "pinyinime: DATA | dict " << dictPath_ << " " << dictDesc;
    if (lmDesc.find("AGE=old") != std::string::npos) {
        FCITX_WARN() << "pinyinime: " << pinyin_ime::data_old_hint();
    }
    return true;
}

void PinyinIMEEngine::saveUserData() {
    if (!ime_ || userHistPath_.empty()) {
        return;
    }
    // v0.9.650：落盘完成才清脏标记并记时间，供 saveUserDataIfIdle 判「够久了」。
    // v0.9.654：**成功才清**。原来一进来就清，写失败（磁盘满 / 目录只读）时这批学习数据
    // 就被放弃了 —— 而失败只在日志里留一行 WARN，用户那边一切正常。
    const auto saveStart = std::chrono::steady_clock::now();
    // v0.9.651：改成原子写（写同目录 .tmp 再 rename）。
    // 原来直接 ofstream(userHistPath_, trunc) + dict->save(userDictPath_) 覆盖原文件：
    // 写到一半崩溃 / 断电 / 磁盘满，就留下一个半截的 user.history 或 user.dict，
    // 下次加载可能解析失败 —— 用户攒了几万个词的学习数据一次性全丢。
    // rename(2) 在同一文件系统内是原子的：失败时原文件原样保留，不会出现「半个文件」。
    // 代价是多一次 rename（微秒级），且多了 .tmp 这个中间文件（失败时会清掉）。
    const std::string histTmp = userHistPath_ + ".tmp";
    const std::string dictTmp = userDictPath_ + ".tmp";

    bool histOk = false;
    {
        std::ofstream fout(histTmp, std::ios::trunc | std::ios::binary);
        if (fout) {
            ime_->model()->save(fout);
            fout.close();
            histOk = !fout.fail();
        }
    }
    // v0.9.662：rename 只保证「不会出现半截文件」，不保证内容已经落盘。
    // 写 .tmp 后必须 fsync 文件本身，否则 rename 之后立即断电可能留下 0 长度文件。
    if (histOk && !pinyin_ime::fsync_file_durable(histTmp)) {
        FCITX_WARN() << "pinyinime: user.history fsync 失败 errno=" << errno << " "
                     << std::strerror(errno) << "（不 rename，旧文件已保留）";
        std::remove(histTmp.c_str());
        histOk = false;
    }
    if (histOk) {
        if (std::rename(histTmp.c_str(), userHistPath_.c_str()) != 0) {
            // 换不动就保留旧文件，宁可这次白写也不能把用户数据搞坏
            FCITX_WARN() << "pinyinime: user.history rename 失败 errno=" << errno
                         << " " << std::strerror(errno) << "（旧文件已保留）";
            std::remove(histTmp.c_str());
            histOk = false;  // v0.9.654：rename 失败也是失败，要让上层保脏标记
        }
    } else {
        FCITX_WARN() << "pinyinime: user.history 写临时文件失败，旧文件已保留";
        std::remove(histTmp.c_str());
    }

    bool dictOk = false;
    {
        // 用 ostream 重载写 .tmp（该重载 libime 有提供），再 rename 覆盖 user.dict
        std::ofstream fout(dictTmp, std::ios::trunc | std::ios::binary);
        if (fout) {
            ime_->dict()->save(libime::PinyinDictionary::UserDict, fout,
                               libime::PinyinDictFormat::Binary);
            fout.close();
            dictOk = !fout.fail();
        }
    }
    if (dictOk && !pinyin_ime::fsync_file_durable(dictTmp)) {
        FCITX_WARN() << "pinyinime: user.dict fsync 失败 errno=" << errno << " "
                     << std::strerror(errno) << "（不 rename，旧文件已保留）";
        std::remove(dictTmp.c_str());
        dictOk = false;
    }
    if (dictOk) {
        if (std::rename(dictTmp.c_str(), userDictPath_.c_str()) != 0) {
            FCITX_WARN() << "pinyinime: user.dict rename 失败 errno=" << errno
                         << " " << std::strerror(errno) << "（旧文件已保留）";
            std::remove(dictTmp.c_str());
            dictOk = false;  // v0.9.654：同上
        }
    } else {
        FCITX_WARN() << "pinyinime: user.dict 写临时文件失败，旧文件已保留";
        std::remove(dictTmp.c_str());
    }

    // v0.9.654：收尾统一决定脏标记与告警。两个文件都落地才算成功（只要有一个没落地，
    // 内存里的学习数据就比盘上多，必须留着脏标记下次再试）。
    // v0.9.662：rename 的目录项也要落盘，否则「换了文件名」这件事本身可能没生效。
    bool dirOk = false;
    if (histOk && dictOk) {
        dirOk = pinyin_ime::fsync_dir_of(userDictPath_);
        if (!dirOk) {
            FCITX_WARN() << "pinyinime: 用户数据目录 fsync 失败 errno=" << errno << " "
                         << std::strerror(errno) << "（文件已写入，但目录项可能没落盘）";
        }
    }
    const auto saveEnd = std::chrono::steady_clock::now();
    if (histOk && dictOk && dirOk) {
        userDataDirty_ = false;
        lastUserDataSave_ = saveEnd;
        userDataSaveFailStreak_ = 0;
        // v0.9.662：成功落盘 = 上次会话留下的失败标记可以清了
        if (!userDataDir_.empty()) pinyin_ime::clear_save_failed_marker(userDataDir_);
    } else {
        userDataDirty_ = true;  // 保留：下次按键还能重试，而不是把这次学的词丢掉
        lastUserDataSaveFail_ = saveEnd;
        ++userDataSaveFailStreak_;
        // 降噪：第 1 次必打，之后每分钟最多打一次。磁盘一直满时不能每 10 秒刷一屏。
        if (userDataSaveFailStreak_ == 1 ||
            (saveEnd - lastUserDataFailLog_) > std::chrono::seconds(60)) {
            lastUserDataFailLog_ = saveEnd;
            FCITX_WARN() << "pinyinime: 本次学习数据暂未保存（第 "
                         << userDataSaveFailStreak_ << " 次失败，hist="
                         << (histOk ? "ok" : "fail") << " dict="
                         << (dictOk ? "ok" : "fail") << " dir="
                         << (dirOk ? "ok" : "fail") << "）："
                         << "目录 " << userHistPath_ << " 所在位置不可写"
                         << "；稍后会自动重试";
        }
        // v0.9.662：把失败记到盘上（跨会话），下次启动会主动告警
        if (!userDataDir_.empty()) {
            pinyin_ime::write_save_failed_marker(userDataDir_,
                                                 histOk ? "ok" : "fail",
                                                 dictOk ? "ok" : "fail",
                                                 userDataSaveFailStreak_);
        }
    }
    // v0.9.650：埋点。用户报「切窗口/退出时卡一下」时，这是唯一能直接看到落盘成本的证据
    // （PINYINIME_PROFILE_INPUT_LAG 打开时写成一行 save_userdata）。
    usabilityProfileLog("save_userdata",
                        std::chrono::duration<double, std::milli>(
                            std::chrono::steady_clock::now() - saveStart).count(),
                        0, 0);
}

// v0.9.650：把「每次选词全量落盘」换成有界的延迟落盘。
//   - 用户停手 800ms 后的第一个按键 → 落盘（绝大多数场景：打完一句停一下）
//   - 连续打字不停手 → 最多每 10s 强制落一次（把崩溃时可能丢的学习数据限制在 10s 内）
//   - deactivate / 析构 → 无条件落盘（原有路径，不动）
// 实测收益见 pinyinime.h 里 markUserDataDirty 的注释（17.4/21.7/42.7ms → 只在空闲时付一次）。
void PinyinIMEEngine::saveUserDataIfIdle() {
    if (!userDataDirty_ || !ime_ || userHistPath_.empty()) {
        return;
    }
    const auto now = std::chrono::steady_clock::now();
    // v0.9.654：刚失败过就先别试。磁盘满 / 目录只读时，每按一个键都去写一次会把
    // 每次击键都拖上几十毫秒的失败代价（open+write 失败也要走系统调用），
    // 而这段时间里重试几乎不可能成功。30s 退避后自动再试。
    if (userDataSaveFailStreak_ > 0 &&
        (now - lastUserDataSaveFail_) < std::chrono::seconds(30)) {
        return;
    }
    const bool idle = (now - lastKeyTime_) > std::chrono::milliseconds(800);
    const bool stale = (now - lastUserDataSave_) > std::chrono::seconds(10);
    if (idle || stale) {
        saveUserData();
    }
}

void PinyinIMEEngine::startExtraTextLoad(const std::string &path) {
    std::lock_guard<std::mutex> lk(extraTextMutex_);
    if (extraTextLoading_ || extraText_) return;
    extraTextLoading_ = true;
    extraTextThread_ = std::thread([this, path]() {
        auto dict = std::make_shared<MmapTextDict>();
        const auto start = std::chrono::steady_clock::now();
        const bool ok = dict->open(path);
        const double ms = std::chrono::duration<double, std::milli>(
                              std::chrono::steady_clock::now() - start)
                              .count();
        usabilityProfileLog("extra_text_load", ms, ok ? 1 : 0, 0);
        {
            std::lock_guard<std::mutex> lk(extraTextMutex_);
            extraTextLoading_ = false;
            if (ok && !extraTextStop_) {
                extraText_ = std::move(dict);
                extraTextReady_ = true;
            }
        }
        // 不强行刷新当前 UI：首键必须保持可用；下一次按键会读到新词库。
        FCITX_INFO() << "pinyinime: extra text dict "
                     << (ok ? "ready" : "failed") << " path=" << path
                     << " open_ms=" << ms;
    });
}

// v0.9.652：ExtraDictText 热更新（DataDir/UserDataDir 不做，原因见 reloadConfig 注释）。
// 安全性依据：extraText_ 是 shared_ptr，读取侧在锁内拷一份就出锁使用，所以 reset() 不会
// 打断正在进行的查找（旧 mmap 等最后一个引用释放才 munmap）。
// 旧加载线程必须先 join 掉：startExtraTextLoad 里是直接给 extraTextThread_ 赋新值，
// 对着 joinable 的 thread 对象赋值会直接 std::terminate。
// join 必须放在锁外 —— 旧线程收尾时要拿 extraTextMutex_，持锁 join 就是死锁。
void PinyinIMEEngine::applyExtraTextChange(const std::string &newPath) {
    {
        std::lock_guard<std::mutex> lk(extraTextMutex_);
        extraText_.reset();
        extraTextReady_ = false;
        extraTextLoading_ = false;
    }
    if (extraTextThread_.joinable()) {
        // 旧线程只活在 open()（mmap）期间，通常 <100ms；大文件最坏几百 ms。
        extraTextThread_.join();
    }
    if (newPath.empty()) {
        FCITX_INFO() << "pinyinime: ExtraDictText 已清空，补充词库已卸载";
        return;
    }
    const std::string path = expandHome(newPath);
    startExtraTextLoad(path);
    FCITX_INFO() << "pinyinime: ExtraDictText 热更新加载中 path=" << path;
}

std::vector<std::string> PinyinIMEEngine::extraTextCandidates(
    const std::string &input, size_t limit, bool allowLoose) {
    std::shared_ptr<MmapTextDict> dict;
    {
        std::lock_guard<std::mutex> lk(extraTextMutex_);
        dict = extraText_;
    }
    if (!dict) return {};
    // v0.9.248：默认只置顶完整拼音精确命中；前缀/简拼随机词会污染正常全拼首键。
    // v0.9.249：调用方仅在 compact 不是合法完整拼音时置 allowLoose=true，
    // 支持 tameq / zmxg 这类未完成音节前缀与声母串。
    if (!allowLoose) return dict->lookupExact(input, limit);
    // 前缀/简拼候选按词长降序排列（更具体的长词优先），同长度按文件顺序；
    // 具体某词的名次仍由词库内容决定，不承诺首选就是用户目标。
    return dict->lookup(input, limit, true);
}

bool PinyinIMEEngine::ensureShadowIME() {
    // v0.9.219：shadow 解码器可能被多个输入上下文的常驻工作线程同时
    // 首次调用；用专用锁保护懒加载，避免重复构造/半初始化指针。
    std::lock_guard<std::mutex> lk(shadowImeMutex_);
    if (shadowIme_) return true;
    if (lmPath_.empty() || dictPath_.empty()) return false;
    shadowIme_ = std::make_unique<libime::PinyinIME>(
        std::make_unique<libime::PinyinDictionary>(),
        std::make_unique<libime::UserLanguageModel>(lmPath_.c_str()));
    shadowIme_->dict()->load(libime::PinyinDictionary::SystemDict,
                             dictPath_.c_str(),
                             libime::PinyinDictFormat::Binary);
    // 长句 shadow 也必须带补充词，否则同一输入在主/影两条路径上词库不一致。
    loadBundledLexicon(shadowIme_.get(),
                       findBundledLexicon(config().dataDir.value()));
    // 长句专用：与 CLI 的 60 候选池对齐。
    shadowIme_->setNBest(60);
    shadowIme_->setPreeditMode(libime::PinyinPreeditMode::Pinyin);
    if (config().enableFuzzy.value())
        shadowIme_->setFuzzyFlags(buildFuzzyFlags(config()));
    FCITX_INFO() << "pinyinime: shadow decoder ready";
    return true;
}

void PinyinIMEEngine::reloadConfig() {
    readAsIni(config_, kConfFile);
    // 注意：不在此处调用 ensureDataLoaded()，让引擎延迟到首次按键时创建，
    // 确保 setConfig 设置的 EnableFuzzy/EnableCorrect 在引擎创建时已生效。
    // 构造函数中本方法先于 registerProperty() 执行，保证 factory 触发的
    // ensureDataLoaded() 读到的是上述已加载的配置。
    if (ime_) {
        ime_->setNBest(
            static_cast<size_t>(std::max(1, config().nbest.value())));
        // 模糊音热更新（配置变更后即时生效）
        if (config().enableFuzzy.value()) {
            ime_->setFuzzyFlags(buildFuzzyFlags(config()));
        } else {
            ime_->setFuzzyFlags(libime::PinyinFuzzyFlags());
        }
        // 双拼 profile 热更新（配置变更后即时生效）
        if (config().enableShuangpin.value()) {
            auto sp = shuangpinProfileFrom(config().shuangpinScheme.value());
            ime_->setShuangpinProfile(std::make_shared<libime::ShuangpinProfile>(sp));
        }
    }

    // v0.9.175 云拼音客户端：只在「启用 + 配了 endpoint」时创建，否则彻底关闭，
    // 保证离线环境零影响（不建线程、不碰网络）。
    if (config().cloudPinyin.value() &&
        !config().cloudEndpoint.value().empty()) {
        pinyinime::CloudConfig cc;
        cc.enabled = true;
        cc.endpoint = config().cloudEndpoint.value();
        cc.api_key = config().cloudApiKey.value();
        cc.timeout_ms = std::max(200, config().cloudTimeoutMs.value());
        cc.connect_timeout_ms = std::min(cc.timeout_ms, 800);
        cloud_ = std::make_shared<pinyinime::CloudPinyinClient>(cc);
        FCITX_INFO() << "pinyinime: cloud pinyin enabled, endpoint="
                     << cc.endpoint << " timeout=" << cc.timeout_ms << "ms";
    } else {
        if (cloud_) {
            FCITX_INFO() << "pinyinime: cloud pinyin disabled";
        }
        cloud_ = nullptr;
    }

    // v0.9.652：三个「目录/词库」项以前改完保存**完全没反应**（只在 ensureDataLoaded 里读
    // 一次），用户会以为改坏了。这里对比快照：能安全热更新的立刻换，不能的明确告警。
    if (ime_) {
        const std::string wantExtra = config().extraDictText.value();
        if (wantExtra != loadedExtraDictText_) {
            FCITX_INFO() << "pinyinime: ExtraDictText changed, hot reload '"
                         << loadedExtraDictText_ << "' -> '" << wantExtra << "'";
            loadedExtraDictText_ = wantExtra;
            applyExtraTextChange(wantExtra);
        }
        // DataDir / UserDataDir **故意不热切换**：换目录要重新 load(SystemDict/UserDict)，
        // 而 libime 的 load 是「追加」还是「替换」没有定论，热切最坏会把当前会话学到的词
        // 冲掉 —— 这是数据风险，不做。但必须让用户知道「要重启才生效」，别静默无效。
        const std::string wantData = config().dataDir.value();
        if (wantData != loadedDataDir_) {
            FCITX_WARN() << "pinyinime: DataDir changed to '" << wantData
                         << "' but system dict/LM are NOT hot-reloaded; restart fcitx5 "
                            "to take effect (still using '"
                         << loadedDataDir_ << "')";
            loadedDataDir_ = wantData;
        }
        const std::string wantUser = config().userDataDir.value();
        if (wantUser != loadedUserDataDir_) {
            FCITX_WARN() << "pinyinime: UserDataDir changed to '" << wantUser
                         << "' but user dict/history are NOT hot-reloaded; restart fcitx5 "
                            "to take effect (still using '"
                         << loadedUserDataDir_ << "')";
            loadedUserDataDir_ = wantUser;
        }
    }
}

void PinyinIMEEngine::keepCloudRefreshSource(std::unique_ptr<EventSource> source) {
    // 旧 source 若尚未触发，析构会把它从事件循环注销；正常场景下一轮查询到来时
    // 上一轮早已执行完，这里只是防止 unique_ptr 无限堆积。
    std::lock_guard<std::mutex> lk(cloudSourceMutex_);
    cloudRefreshSource_ = std::move(source);
}

void PinyinIMEEngine::keepShadowRefreshSource(std::unique_ptr<EventSource> source) {
    // 与云候选分开持有：云查询的 one-shot 事件不能覆盖/取消 shadow 刷新事件。
    std::lock_guard<std::mutex> lk(shadowSourceMutex_);
    shadowRefreshSource_ = std::move(source);
}

void PinyinIMEEngine::postShadowRefresh() {
    // 工作线程只调用这个方法。真正碰 InputContext / InputPanel 的
    // syncShadowSnapshot()/refreshUI() 必须回到 fcitx 主循环执行。
    Instance *inst = instance_;
    if (shadowWakeFds_[1] >= 0) {
        const char one = 1;
        ssize_t n = write(shadowWakeFds_[1], &one, 1);
        (void)n;  // 非阻塞；EAGAIN 说明已有未读字节，足够唤醒
    }
    keepShadowRefreshSource(inst->eventLoop().addPostEvent(
        [inst, this](EventSource *) {
            auto *ic = inst->mostRecentInputContext();
            auto *st = ic ? ic->propertyFor(&factory_) : nullptr;
            usabilityProfileLog("post_event", 0, ic ? 1 : 0, st ? 1 : 0);
            if (st && st->syncShadowSnapshot()) {
                // pipe 已经消费过时 sync 返回 false，这里不再重复渲染。
                st->refreshUI();
                st->profileShadowUiLag();
            }
            return false;  // one-shot
        }));
}

bool PinyinIMEEngine::cloudMarkInFlight(const std::string &py) {
    std::lock_guard<std::mutex> lk(cloudMutex_);
    if (cloudInFlight_.size() >= 8) return false;  // 上限，防止快速输入堆积线程
    return cloudInFlight_.insert(py).second;
}

void PinyinIMEEngine::cloudClearInFlight(const std::string &py) {
    std::lock_guard<std::mutex> lk(cloudMutex_);
    cloudInFlight_.erase(py);
}

std::vector<InputMethodEntry> PinyinIMEEngine::listInputMethods() {
    std::vector<InputMethodEntry> result;
    result.push_back(std::move(
        InputMethodEntry("pinyinime", "Pinyin IME", "zh_CN", "pinyinime")
            .setNativeName("拼音")
            .setLabel("拼")
            .setIcon("input-keyboard")
            .setConfigurable(true)));
    return result;
}

void PinyinIMEEngine::keyEvent(const InputMethodEntry &entry, KeyEvent &event) {
    FCITX_UNUSED(entry);
    if (event.isRelease()) {
        return;
    }
    // v0.9.650：用户数据延迟落盘（只在空闲或够久时真写，见 saveUserDataIfIdle）。
    // 先判上一次按键是否已经停手（用旧时间戳），再更新本次时间戳。
    saveUserDataIfIdle();
    lastKeyTime_ = std::chrono::steady_clock::now();
    // 懒加载：fcitx5 启动时不一定调用 reloadConfig，首次按键前确保引擎与数据就绪。
    ensureDataLoaded();
    if (!ime_) {
        // 数据缺失（DataDir 未找到 zh_CN.lm/sc.dict）：不消费，交给应用/其它 IM。
        return;
    }
    auto *ic = event.inputContext();
    auto *state = ic->propertyFor(&factory_);
    if (!state) {
        // 引擎数据未就绪（DataDir 缺失）：不消费，交给应用/其它 IM。
        return;
    }
    auto &ctx = state->context_;
    state->noteProfileKey();

    // Ctrl-E：进入/退出 表情选择（必须在「组合键交给框架」守卫之前拦截；
    // 其余 Ctrl / Super / Alt 组合键仍交给框架）。
    if (event.key().check(FcitxKey_E, KeyState::Ctrl) ||
        event.key().check(FcitxKey_e, KeyState::Ctrl)) {
        state->emojiMode_ = !state->emojiMode_;
        if (state->emojiMode_) {
            state->emojiPage_ = 0;
        }
        state->refreshUI();
        event.filterAndAccept();
        return;
    }

    // 误上屏撤回（Ctrl-Z）：与 Ctrl-E 一样在「组合键交给框架」守卫之前拦截。
    if (event.key().check(FcitxKey_Z, KeyState::Ctrl) ||
        event.key().check(FcitxKey_z, KeyState::Ctrl)) {
        state->undoLastCommit();
        event.filterAndAccept();
        return;
    }

    // 双拼运行时切换（Ctrl+Shift+S）：全拼↔双拼即时切换，不影响已输入内容。
    if ((event.key().check(FcitxKey_S, KeyState::Ctrl_Shift) ||
         event.key().check(FcitxKey_s, KeyState::Ctrl_Shift))) {
        state->shuangpinEnabled_ = !state->shuangpinEnabled_;
        ctx.setUseShuangpin(state->shuangpinEnabled_);
        state->refreshUI();
        event.filterAndAccept();
        return;
    }

    // 候选焦点移动（Ctrl+←/→）：只在有拼音候选时拦截；空闲时透传给应用
    // （编辑器里 Ctrl+←/→ 是「按词移动文本光标」，不能吃掉）。
    if ((event.key().check(FcitxKey_Left, KeyState::Ctrl) ||
         event.key().check(FcitxKey_Right, KeyState::Ctrl)) &&
        !ctx.empty()) {
        const auto &ccands = ctx.candidatesToCursor();
        size_t begin = 0;
        size_t end = 0;
        if (state->shadowActive_) {
            // v0.9.213：shadow 模式下焦点范围按 shadowCands_ 计算。
            begin = state->page_ * state->pageSize();
            end = std::min<size_t>(state->shadowCands_.size(),
                                   begin + state->pageSize());
        } else if (!ccands.empty()) {
            begin = state->localBegin();
            end = std::min<size_t>(ccands.size(),
                                   begin + state->localPageCapacity());
        }
        if (end > begin) {
            if (event.key().check(FcitxKey_Left, KeyState::Ctrl)) {
                state->candFocus_ = state->candFocus_ > 0 ? state->candFocus_ - 1 : 0;
            } else {
                state->candFocus_ =
                    std::min<size_t>(state->candFocus_ + 1, end - begin - 1);
            }
        }
        state->refreshUI();
        event.filterAndAccept();
        return;
    }

    // 组合键（Ctrl / Super / Alt）交给框架，本引擎不处理（Shift 不算，需用于标点）。
    if (event.key().states().testAny(
            KeyStates{KeyState::Ctrl, KeyState::Super, KeyState::Alt})) {
        return;
    }

    const KeySym sym = event.key().sym();
    const bool shifted = event.key().states().test(KeyState::Shift);

    // ---- 中英切换（Tab）----
    if (event.key().check(FcitxKey_Tab)) {
        if (state->englishMode_) {
            // 英文 → 中文：英文缓冲保留，仅切回（与 CLI 一致）。
            state->englishMode_ = false;
        } else {
            // 中文 → 英文：清缓冲进入英文态（拼音仍保留在 context_，切回即恢复）。
            state->englishMode_ = true;
            state->engBuf_.clear();
        }
        state->refreshUI();
        event.filterAndAccept();
        return;
    }

    // ---- 英文态 ----
    if (state->englishMode_) {
        if (event.key().check(FcitxKey_Escape)) {
            // Esc：清缓冲并切回中文
            state->engBuf_.clear();
            state->englishMode_ = false;
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        if (event.key().check(FcitxKey_BackSpace)) {
            if (!state->engBuf_.empty()) {
                state->engBuf_.pop_back();
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        if (event.key().check(FcitxKey_Return)) {
            // 回车：整行上屏
            if (!state->engBuf_.empty()) {
                state->commitText(state->engBuf_);
                state->engBuf_.clear();
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        const std::string ascii = asciiFromKey(sym, shifted);
        if (!ascii.empty()) {
            state->engBuf_ += ascii;
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 英文态不认识的键：透传给应用。
        return;
    }

    // ---- 中文态 ----
    // 表情选择态：1-9 选表情、[,]/[.] 翻页、Esc 退出（Ctrl-E 已在上方守卫前处理）。
    if (state->emojiMode_) {
        const size_t ps = state->pageSize();
        if (event.key().check(FcitxKey_Escape)) {
            if (state->emojiSearchMode_) {
                state->emojiSearchMode_ = false;
                state->emojiSearchBuf_.clear();
            } else {
                state->emojiMode_ = false;
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // v0.9.161: ; 切换分类
        if (event.key().check(FcitxKey_semicolon)) {
            auto cats = pinyin_ime::emoji_panel_categories();
            state->emojiCategory_ = (state->emojiCategory_ + 1) % cats.size();
            state->emojiPage_ = 0;
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // v0.9.161: / 进入搜索
        if (event.key().check(FcitxKey_slash)) {
            state->emojiSearchMode_ = true;
            state->emojiSearchBuf_.clear();
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 搜索模式：字母追加搜索词
        if (state->emojiSearchMode_ && sym >= FcitxKey_a && sym <= FcitxKey_z) {
            state->emojiSearchBuf_ += static_cast<char>(sym - FcitxKey_a + 'a');
            state->emojiPage_ = 0;
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        if (event.key().check(FcitxKey_comma) ||
            event.key().check(FcitxKey_bracketleft)) {
            if (state->emojiPage_ > 0) {
                --state->emojiPage_;
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        if (event.key().check(FcitxKey_period) ||
            event.key().check(FcitxKey_bracketright)) {
            std::vector<std::string> emojis;
            if (state->emojiSearchMode_) {
                auto r = pinyin_ime::emoji_search(state->emojiSearchBuf_);
                for (const auto& e : r) emojis.push_back(e.first);
            } else {
                auto cats = pinyin_ime::emoji_panel_categories();
                if (state->emojiCategory_ >= 0 && state->emojiCategory_ < (int)cats.size())
                    emojis = pinyin_ime::emoji_panel_by_category(cats[state->emojiCategory_]);
            }
            const size_t maxPage = emojis.empty() ? 0 : (emojis.size() - 1) / ps;
            if (state->emojiPage_ < maxPage) {
                ++state->emojiPage_;
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        if (sym >= FcitxKey_1 && sym <= FcitxKey_9) {
            std::vector<std::string> emojis;
            if (state->emojiSearchMode_) {
                auto r = pinyin_ime::emoji_search(state->emojiSearchBuf_);
                for (const auto& e : r) emojis.push_back(e.first);
            } else {
                auto cats = pinyin_ime::emoji_panel_categories();
                if (state->emojiCategory_ >= 0 && state->emojiCategory_ < (int)cats.size())
                    emojis = pinyin_ime::emoji_panel_by_category(cats[state->emojiCategory_]);
            }
            const size_t idx = state->emojiPage_ * ps +
                               static_cast<size_t>(sym - FcitxKey_1);
            if (idx < emojis.size()) {
                state->commitText(emojis[idx]);
                state->emojiMode_ = false;
                state->emojiSearchMode_ = false;
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 表情态的其他键：吃掉，不交给应用。
        event.filterAndAccept();
        return;
    }

    // ---- v 模式（搜狗式符号输入）----
    // 入口：空闲时按 v 进入 v 模式（不传给解码器）
    if (!state->vMode_ && ctx.empty() && event.key().check(FcitxKey_v)) {
        state->vMode_ = true;
        state->vModeSub_.clear();
        state->vModePage_ = 0;
        state->refreshUI();
        event.filterAndAccept();
        return;
    }
    // v 模式中的按键处理
    if (state->vMode_) {
        // Esc：退出 v 模式
        if (event.key().check(FcitxKey_Escape)) {
            state->vMode_ = false;
            state->vModeSub_.clear();
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // Backspace：删子输入或退出
        if (event.key().check(FcitxKey_BackSpace)) {
            if (!state->vModeSub_.empty()) {
                state->vModeSub_.pop_back();
                state->vModePage_ = 0;
            } else {
                state->vMode_ = false;
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 翻页
        if (event.key().check(FcitxKey_comma) || event.key().check(FcitxKey_bracketleft) ||
            event.key().check(FcitxKey_minus) || event.key().check(FcitxKey_Page_Up)) {
            if (state->vModePage_ > 0) --state->vModePage_;
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        if (event.key().check(FcitxKey_period) || event.key().check(FcitxKey_bracketright) ||
            event.key().check(FcitxKey_equal) || event.key().check(FcitxKey_Page_Down)) {
            ++state->vModePage_;
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 数字 1-9：选符号（如果已有子输入）或设置子输入
        if (sym >= FcitxKey_1 && sym <= FcitxKey_9) {
            if (state->vModeSub_.empty()) {
                // 第一次输入：设置符号组
                state->vModeSub_ = std::string(1, '0' + (sym - FcitxKey_0));
                state->vModePage_ = 0;
                state->refreshUI();
                event.filterAndAccept();
                return;
            }
            // 已有子输入：选符号
            auto [symbols, label] = pinyin_ime::v_mode_lookup(state->vModeSub_);
            if (!symbols.empty()) {
                const size_t ps = state->pageSize();
                const size_t idx = state->vModePage_ * ps + static_cast<size_t>(sym - FcitxKey_1);
                if (idx < symbols.size()) {
                    state->commitText(symbols[idx]);
                    state->vMode_ = false;
                    state->vModeSub_.clear();
                }
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 字母 d/f：设置符号组
        if (sym == FcitxKey_d || sym == FcitxKey_f) {
            if (state->vModeSub_.empty()) {
                state->vModeSub_ = std::string(1, static_cast<char>(sym));
                state->vModePage_ = 0;
                state->refreshUI();
                event.filterAndAccept();
                return;
            }
        }
        // 空格：选第一个符号
        if (event.key().check(FcitxKey_space) && !state->vModeSub_.empty()) {
            auto [symbols, label] = pinyin_ime::v_mode_lookup(state->vModeSub_);
            if (!symbols.empty()) {
                const size_t ps = state->pageSize();
                const size_t idx = state->vModePage_ * ps;
                if (idx < symbols.size()) {
                    state->commitText(symbols[idx]);
                    state->vMode_ = false;
                    state->vModeSub_.clear();
                }
            }
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // 回车：上屏原始 v 输入
        if (event.key().check(FcitxKey_Return)) {
            std::string raw = "v" + state->vModeSub_;
            state->commitText(raw);
            state->vMode_ = false;
            state->vModeSub_.clear();
            state->refreshUI();
            event.filterAndAccept();
            return;
        }
        // v 模式其他键：吃掉
        event.filterAndAccept();
        return;
    }

    // 退格：删一个拼音字符
    if (event.key().check(FcitxKey_BackSpace)) {
        if (!ctx.empty()) {
            if (state->longMode_) {
                // v0.9.220：长输入主 context 冻结，退格只改 longRaw_。
                if (!state->longRaw_.empty()) {
                    state->longRaw_.pop_back();
                }
                const size_t compactLen = state->activeCompact().size();
                if (compactLen < shadowWarmFrom()) {
                    // 跌回 30 以下：用 longRaw_ 一次性重建主 context，退出长态。
                    const std::string raw = state->longRaw_;
                    state->exitLongMode();
                    ctx.clear();
                    if (!raw.empty()) ctx.type(raw);
                    state->rawInput_.clear();
                    for (char c : raw) {
                        if ((c >= 'a' && c <= 'z') || c == '\'') {
                            state->rawInput_.push_back(c);
                        }
                    }
                }
            } else {
                ctx.backspace();
            }
            state->shadowDirty_ = true;
            state->candFocus_ = 0;
            state->refreshUI();
            event.filterAndAccept();
        }
        return;
    }

    // Esc：清空预编辑
    if (event.key().check(FcitxKey_Escape)) {
        if (!ctx.empty()) {
            state->reset();
            event.filterAndAccept();
        }
        return;
    }

    // 左右箭头：候选光标按词边界移动（逐词分段）；无拼音时不消费，交给应用移动文本光标
    if (event.key().check(FcitxKey_Left) ||
        event.key().check(FcitxKey_Right)) {
        if (!ctx.empty()) {
            if (event.key().check(FcitxKey_Left)) {
                int b = ctx.pinyinBeforeCursor();
                if (b >= 0) {
                    state->page_ = 0;
                    ctx.setCursor(static_cast<size_t>(b));
                }
            } else {
                int a = ctx.pinyinAfterCursor();
                if (a >= 0) {
                    state->page_ = 0;
                    ctx.setCursor(static_cast<size_t>(a));
                }
            }
            state->refreshUI();
            event.filterAndAccept();
        }
        return;
    }

    // Home/End：候选光标跳句首/句尾；无拼音时不消费，交给应用移动文本光标
    if (event.key().check(FcitxKey_Home) ||
        event.key().check(FcitxKey_End)) {
        if (!ctx.empty()) {
            state->page_ = 0;
            if (event.key().check(FcitxKey_Home)) {
                ctx.setCursor(0);
            } else {
                ctx.setCursor(static_cast<size_t>(ctx.size()));
            }
            state->refreshUI();
            event.filterAndAccept();
        }
        return;
    }

    // PageUp/PageDown：候选翻页（与 - = , . [ ] 并列）；无拼音时不消费，交给应用/其它 IM
    if (event.key().check(FcitxKey_Page_Up) ||
        event.key().check(FcitxKey_Page_Down)) {
        if (!ctx.empty()) {
            state->flipPage(
                            event.key().check(FcitxKey_Page_Up) ? -1 : 1);
            event.filterAndAccept();
        }
        return;
    }

    // v0.9.115: 回车：上屏「用户原始输入」（字母 + 隔音符，去掉空格），不选中文候选；
    // 从 ctx.preedit() 取（始终与当前输入一致，退格后也准确），空则回退 rawInput_。
    // 无拼音时不消费（交给应用换行）。
    if (event.key().check(FcitxKey_Return)) {
        if (!ctx.empty()) {
            std::string raw;
            for (char c : state->activeInputText()) {
                if ((c >= 'a' && c <= 'z') || c == '\'') raw.push_back(c);
            }
            if (raw.empty()) raw = state->rawInput_;
            state->commitText(raw);
            state->reset();
            event.filterAndAccept();
        }
        return;
    }

    // 空格：上屏「焦点候选」（默认焦点 0 = 首选，与旧行为一致）
    if (event.key().check(FcitxKey_space)) {
        if (!ctx.empty()) {
            // v0.9.109: 英文检测（含双写辅音）— 中文拼音音节不含任何双写辅音
            // （ll/oo/ee/tt/ss/pp/mm/nn 等），而 hello/good/look/apple 等常见英文
            // 单词含双写。命中即判定为英文输入，跳过 M3 纠错（避免把 hello 误
            // 纠成 henli 再选中生僻候选），直接交给下方混输分支上屏英文。
            // v0.9.220：长输入用 longRaw_ 的紧凑串，不再依赖可能滞后的
            // rawInput_ / 冻结主 context。
            const std::string compactRaw = state->activeCompact();
            // v0.9.113: 若命中 boost 预设（已知中文简拼，如 yyds=永远的神），
            // 不判为英文（yy 双写在 yyds/yy 中是合法简拼，不是英文双写）。
            // 注意：英文直通（hello→hello）返回值等于输入，不算 knownAbbr。
            const bool knownAbbr = !compactRaw.empty() &&
                [&compactRaw]() {
                    const auto &w = pinyin_ime::lookup_pinyin_boost(compactRaw);
                    return !w.empty() && w != compactRaw;
                }();
            const bool englishDoubled =
                !compactRaw.empty() && !knownAbbr && !is_valid_pinyin(compactRaw) &&
                (compactRaw.find("aa") != std::string::npos ||
                 compactRaw.find("bb") != std::string::npos ||
                 compactRaw.find("cc") != std::string::npos ||
                 compactRaw.find("dd") != std::string::npos ||
                 compactRaw.find("ee") != std::string::npos ||
                 compactRaw.find("ff") != std::string::npos ||
                 compactRaw.find("gg") != std::string::npos ||
                 compactRaw.find("hh") != std::string::npos ||
                 compactRaw.find("ii") != std::string::npos ||
                 compactRaw.find("jj") != std::string::npos ||
                 compactRaw.find("kk") != std::string::npos ||
                 compactRaw.find("ll") != std::string::npos ||
                 compactRaw.find("mm") != std::string::npos ||
                 compactRaw.find("nn") != std::string::npos ||
                 compactRaw.find("oo") != std::string::npos ||
                 compactRaw.find("pp") != std::string::npos ||
                 compactRaw.find("qq") != std::string::npos ||
                 compactRaw.find("rr") != std::string::npos ||
                 compactRaw.find("ss") != std::string::npos ||
                 compactRaw.find("tt") != std::string::npos ||
                 compactRaw.find("uu") != std::string::npos ||
                 compactRaw.find("vv") != std::string::npos ||
                 compactRaw.find("ww") != std::string::npos ||
                 compactRaw.find("xx") != std::string::npos ||
                 compactRaw.find("yy") != std::string::npos ||
                 compactRaw.find("zz") != std::string::npos);
            // v0.9.330：纠错已前移到 refreshUI 的 correctionCtx_ 预览；
            // 这里不再改写 ctx，空格/数字/点击统一由 selectCandidate 读预览。
            // v0.9.110: 中英自动混输 — 关键修复：只要当前有中文候选，就优先选候选，
            // 不把原始输入当英文上屏。
            // 此前条件 `candidates().empty() || size>4` 会误伤「含简拼的混合输入」
            // （如 woshizg、nihaozg：is_valid_pinyin 因 zg 不是合法音节而判 false，
            // 但 libime 实际能给出“我是中国/你好中国”等候选），导致按空格把
            // 整个拼音串上屏。现在：
            //   - englishDoubled（含双写辅音）→ 明确英文，上屏英文；
            //   - 否则仅当「无任何候选」且「非合法拼音」才上屏英文；
            //   - 只要候选非空（无论紧凑拼音是否合法）→ 选候选。

            // 搜狗式快捷输入：日期/时间（date/rq/time/sj/week/xq/now/dt）
            {
                std::string dtResult = pinyin_ime::datetime_lookup(compactRaw);
                if (!dtResult.empty()) {
                    state->commitText(dtResult);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // 搜狗式计算器：输入为算式时，结果作为首选上屏
            if (pinyin_ime::is_calculator_input(compactRaw)) {
                std::string calcResult = pinyin_ime::calculator_eval(compactRaw);
                if (!calcResult.empty()) {
                    state->commitText(compactRaw + "=" + calcResult);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.123: 货币转换（123rmb → 壹佰贰拾叁元）
            {
                auto curResults = pinyin_ime::currency_candidates(compactRaw);
                if (!curResults.empty()) {
                    std::string joined;
                    for (size_t ci = 0; ci < curResults.size(); ++ci) {
                        if (ci > 0) joined += " ";
                        joined += curResults[ci];
                    }
                    state->commitText(joined);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.123: 单位换算（1km → 1千米=1000米）
            {
                auto unitResults = pinyin_ime::unit_conversion(compactRaw);
                if (!unitResults.empty()) {
                    std::string joined;
                    for (size_t ci = 0; ci < unitResults.size(); ++ci) {
                        if (ci > 0) joined += " ";
                        joined += unitResults[ci];
                    }
                    state->commitText(joined);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.123: 百分比转中文（50p → 百分之五十）
            {
                std::string pctResult = pinyin_ime::percent_to_chinese(compactRaw);
                if (!pctResult.empty()) {
                    state->commitText(pctResult);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.123: 纯数字转中文（123 → 一百二十三 壹佰贰拾叁）
            {
                auto numResults = pinyin_ime::number_candidates(compactRaw);
                if (!numResults.empty()) {
                    std::string joined;
                    for (size_t ci = 0; ci < numResults.size(); ++ci) {
                        if (ci > 0) joined += " ";
                        joined += numResults[ci];
                    }
                    state->commitText(joined);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.128: 自定义快捷词（addr→地址, todo→【待办】...）
            // v0.9.649：改走带用户文件的版本。此前只查内置短语，用户用 CLI --phrase-add
            // 加的短语在输入法里查不到（功能断链）。userPhrasePath_ 与 CLI 同一路径；
            // custom_phrase_lookup_ext 内部按「路径+size+mtime+inode」缓存，文件不变不碰磁盘，
            // 所以这个补全不会把每键延迟抬回去，而且用户改完文件立刻生效（缓存自动失效）。
            {
                auto customResults = pinyin_ime::custom_phrase_lookup_ext(
                    compactRaw, userPhrasePath_);
                if (!customResults.empty()) {
                    state->commitText(customResults[0]);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.129: 句式模板（xw→请问您需要什么帮助？...）
            {
                auto tmplResults = pinyin_ime::sentence_template_lookup(compactRaw);
                if (!tmplResults.empty()) {
                    state->commitText(tmplResults[0]);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.126: 成语速查（yffs→一帆风顺...）
            if (compactRaw.size() == 4) {
                auto idiomResults = pinyin_ime::idiom_lookup(compactRaw);
                if (!idiomResults.empty()) {
                    state->commitText(idiomResults[0]);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.126: 繁简转换（tf中国→中國）
            if (compactRaw.size() > 2 && compactRaw[0] == 't' && compactRaw[1] == 'f') {
                std::string tradResult = pinyin_ime::to_traditional(compactRaw.substr(2));
                if (!tradResult.empty() && tradResult != compactRaw.substr(2)) {
                    state->commitText(tradResult);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.127: 网址/邮箱智能识别
            {
                auto urlResults = pinyin_ime::smart_url_lookup(compactRaw);
                if (!urlResults.empty()) {
                    state->commitText(urlResults[0]);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }
            // v0.9.126: 中英文混输（hello→hello, json→json...）
            {
                auto mixedResults = pinyin_ime::mixed_input_lookup(compactRaw);
                if (!mixedResults.empty()) {
                    state->commitText(mixedResults[0]);
                    state->reset();
                    event.filterAndAccept();
                    return;
                }
            }

            if (englishDoubled ||
                (!compactRaw.empty() &&
                 state->uiContext().candidates().empty() &&
                 !is_valid_pinyin(compactRaw))) {
                state->commitText(state->rawInput_);
                state->reset();
                event.filterAndAccept();
                return;
            }
            // v0.9.219：空格提交前等待当前拼音串的 shadow 快照；正常情况
            // 工作线程在 100ms settle 内已完成，不会增加提交延迟。
            // 超时则自动作废 shadow、回退主 context，绝不拿旧串候选上屏。
            state->waitForShadowCurrent(50);
            // v0.9.204：只在评测环境变量存在时导出候选，正常输入不增加 I/O。
            // 必须按「显示顺序」导出：重排/简拼 boost 后，实际空格选的是
            // displayToRaw_[index]，直接倒原始候选会让 top1 对不上上屏结果。
            {
                std::vector<std::string> evalCands;
                evalCands.reserve(20);
                if (state->shadowActive_) {
                    // v0.9.213：shadow UI 的候选前 20 条就是真实显示顺序。
                    for (size_t i = 0;
                         i < state->shadowCands_.size() && evalCands.size() < 20;
                         ++i) {
                        evalCands.push_back(state->shadowCands_[i]);
                    }
                } else {
                    // v0.9.330：纠错预览开启时，评估候选也必须取预览上下文，
                    // 否则 displayToRaw_ 与 ctx 的候选列表长度/顺序不一致。
                    const auto &rawCands = state->uiContext().candidatesToCursor();
                    if (!state->boostInsertWord_.empty() && state->page_ == 0) {
                        evalCands.push_back(state->boostInsertWord_);
                    }
                    if (state->page_ == 0) {
                        for (const auto &word : state->textBoostWords_) {
                            if (evalCands.size() >= 20) break;
                            evalCands.push_back(word);
                        }
                    }
                    std::vector<size_t> order;
                    if (state->rerankActive_ &&
                        state->displayToRaw_.size() == rawCands.size()) {
                        order = state->displayToRaw_;
                    } else {
                        order.resize(rawCands.size());
                        for (size_t i = 0; i < order.size(); ++i) order[i] = i;
                        if (state->boostSwap_ > 0 && state->page_ == 0) {
                            std::swap(order[0], order[state->boostSwap_]);
                        }
                    }
                    for (size_t i = 0;
                         i < order.size() && evalCands.size() < 20; ++i) {
                        evalCands.push_back(rawCands[order[i]].toString());
                    }
                    if (state->page_ == 0) {
                        for (const auto &word : state->cloudWords_) {
                            if (evalCands.size() >= 20) break;
                            evalCands.push_back(word);
                        }
                    }
                }
                dumpEvalCandidates(compactRaw, evalCands);
            }
            state->selectCandidate(
                                   state->page_ * state->pageSize() + state->candFocus_);
            event.filterAndAccept();
        }
        return;
    }

    // 数字 1-9：选当前页第 N 个候选（全局索引 = page*pageSize + (N-1)）
    if (sym >= FcitxKey_1 && sym <= FcitxKey_9) {
        if (!ctx.empty()) {
            const size_t idx =
                state->page_ * state->pageSize() +
                static_cast<size_t>(sym - FcitxKey_1);
            state->selectCandidate(idx);
            event.filterAndAccept();
        }
        return;
    }

    // ---- 翻页 / 中文标点 / 引号智能配对 ----
    const std::string ascii = asciiFromKey(sym, shifted);
    const std::string fp = fullwidthPunct(ascii);

    // 引号 "：开“/闭”交替（空闲上屏；打拼音中先上屏首选再出引号）
    if (ascii == "\"") {
        if (!ctx.empty()) {
            state->selectCandidate(0);
        }
        state->commitText(state->quoteOpen_ ? "”" : "“");
        state->quoteOpen_ = !state->quoteOpen_;
        state->refreshUI();
        event.filterAndAccept();
        return;
    }

    const bool prevKey = (ascii == "-" || ascii == "," || ascii == "[");
    const bool nextKey = (ascii == "=" || ascii == "." || ascii == "]");

    if (prevKey || nextKey) {
        if (!ctx.empty()) {
            // 打拼音中：翻页
            state->flipPage( prevKey ? -1 : 1);
            event.filterAndAccept();
            return;
        }
        if (!fp.empty()) {
            // 空闲：, . [ ] 上屏全角标点；- = 无标点映射则透传
            state->commitPunctuation(fp);
            event.filterAndAccept();
            return;
        }
        return; // 空闲 - = ：不消费，透传给应用
    }

    if (!fp.empty()) {
        // 其余标点（; : ? ! ( ) \）：空闲直接上屏，打拼音中先上屏首选再出标点
        state->commitPunctuation(fp);
        event.filterAndAccept();
        return;
    }

    // 单引号：空闲→智能配对‘/’；打拼音中→仍是隔音符（xi'an）。
    // 注：shift+apostrophe 已由上面的 asciiFromKey 折叠为 '"'，此处仅处理非 shift 的 '。
    if (sym == FcitxKey_apostrophe && !shifted) {
        if (ctx.empty()) {
            state->commitText(state->singleQuoteOpen_ ? "’" : "‘");
            state->singleQuoteOpen_ = !state->singleQuoteOpen_;
            state->refreshUI();
        } else {
            if (state->longMode_) {
                state->longRaw_ += "'";
            } else {
                ctx.type("'");
            }
            state->shadowDirty_ = true;
            state->refreshUI();
        }
        event.filterAndAccept();
        return;
    }

    // 拼音字母（a-z）或隔音符 ' ：送入解码
    if (event.key().isLAZ() || event.key().check(FcitxKey_apostrophe)) {
        const std::string ch =
            sym == FcitxKey_apostrophe ? "'" : Key::keySymToUTF8(sym);
        if (!ch.empty()) {
            if (state->longMode_) {
                // v0.9.220：长输入只追加原始串，主 context 不再 type，
                // 解码由 shadow worker 独占。
                state->longRaw_ += ch;
            } else {
                ctx.type(ch);
            }
            state->rawInput_ += ch;
            // 拼音消歧：检查当前预编辑是否需要 xian→xi'an 拆分
            // 获取当前预编辑（去除空格/隔音符），应用消歧
            std::string rawPreedit;
            for (char c : state->activeInputText()) {
                if (c >= 'a' && c <= 'z') {
                    rawPreedit.push_back(c);
                }
            }
            // v0.9.203：逐键阶段 rawPreedit 往往只是半截拼音；长句一旦在
            // 前缀上调用 disambiguate_pinyin，会把合法的 xian 拆成 xi'an 并
            // 永久锁死（baike 长句实测从 78% 掉到 60%）。这里只对 <=4 的
            // 极短缩写保留消歧；长输入交给 libime 自己的增量切分。实测 1200
            // 句：<=4 为 30.25/86.24，<=8 反而降到 30.08/86.18。
            std::string disambig = rawPreedit;
            if (!state->longMode_ && rawPreedit.size() <= 4) {
                disambig = disambiguate_if_needed(rawPreedit);
            }
            if (!state->longMode_ && disambig != rawPreedit) {
                // 需要消歧：清空并重新输入拆分后的拼音
                ctx.clear();
                state->page_ = 0;
                for (char c : disambig) {
                    ctx.type(std::string(1, c));
                }
            }
            state->shadowDirty_ = true;
            state->candFocus_ = 0; // 新拼音改变候选，焦点回到首选
            state->refreshUI();
            // v0.9.175: 每次字母输入后触发一次后台云查询（有缓存/已请求则跳过）
            state->kickCloudQuery();
            event.filterAndAccept();
        }
        return;
    }

    // 其余键不处理（交给应用）。
}

void PinyinIMEEngine::reset(const InputMethodEntry &entry,
                            InputContextEvent &event) {
    FCITX_UNUSED(entry);
    auto *state = event.inputContext()->propertyFor(&factory_);
    state->reset();
}

void PinyinIMEEngine::deactivate(const InputMethodEntry &entry,
                                 InputContextEvent &event) {
    FCITX_UNUSED(entry);
    saveUserData();
    auto *state = event.inputContext()->propertyFor(&factory_);
    state->reset();
    // 失焦后撤回没有意义（文本已落在别的应用窗口），清空撤回栈防误伤。
    state->undoStack_.clear();
}

class PinyinIMEFactory : public AddonFactory {
    AddonInstance *create(AddonManager *manager) override {
        return new PinyinIMEEngine(manager->instance());
    }
};

} // namespace fcitx

FCITX_ADDON_FACTORY(fcitx::PinyinIMEFactory)  // 5.1.7 经典宏只带工厂类一个参数