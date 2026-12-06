// pinyin_corrector.cpp — CHIME 信道 + 音节先验 + 二元转移 的 C++ 移植。
//
// 与 correction/corrector.py 的 correct() 保持一致：整串连续全拼 → 最优
// 「切分 + 纠错」音节路径（二元 Viterbi，状态按 (位置, 最后一个音节) 展开）。
// 数据全部来自 correction_data.h（ASCII 拼音，无敏感文本），无运行时文件依赖。
#include "pinyin_corrector.h"

#include "correction_data.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>

namespace pinyin_corrector {

namespace data = pinyin_correction_data;

namespace {

// ---------- 1. 音节 Trie（单元编辑距离 ≤ maxDist 的候选生成） ----------

struct TrieNode {
    std::array<int, 26> next{}; // 索引到节点池，-1 表示无
    bool end = false;
    TrieNode() { next.fill(-1); }
};

class SyllableTrie {
public:
    explicit SyllableTrie() {
        pool_.emplace_back(); // root
        for (int i = 0; i < data::kNumSyllables; ++i) {
            insert(data::kSyllables[i]);
        }
    }

    void insert(const char *word) {
        int node = 0;
        for (const char *p = word; *p; ++p) {
            int c = static_cast<int>(*p - 'a');
            if (pool_[node].next[c] < 0) {
                pool_[node].next[c] = static_cast<int>(pool_.size());
                pool_.emplace_back();
            }
            node = pool_[node].next[c];
        }
        pool_[node].end = true;
    }

    // 是否能用「零编辑」把 query 完整切分为合法音节（即已是全拼）。
    // 简拼（整串含无法成音节的声母如 bjdx）/双拼/混合输入返回 false。
    bool canSegmentZeroEdit(const std::string &q) const {
        const size_t n = q.size();
        std::vector<char> reach(n + 1, 0);
        reach[0] = 1;
        for (size_t i = 0; i < n; ++i) {
            if (!reach[i]) {
                continue;
            }
            int node = 0;
            for (size_t j = i; j < n; ++j) {
                int c = static_cast<int>(q[j] - 'a');
                if (c < 0 || c >= 26) {
                    break;
                }
                int child = pool_[node].next[c];
                if (child < 0) {
                    break;
                }
                node = child;
                if (pool_[node].end) {
                    reach[j + 1] = 1;
                }
            }
        }
        return reach[n] != 0;
    }

    // 返回 (音节字符串, 单元编辑距离) 列表，编辑距离 ≤ maxDist。
    std::vector<std::pair<std::string, int>>
    search_within_edit_distance(const std::string &query, int maxDist) const {
        const int m = static_cast<int>(query.size());
        std::vector<std::pair<std::string, int>> results;
        std::string prefix;
        std::vector<int> rootRow(m + 1);
        for (int i = 0; i <= m; ++i) {
            rootRow[i] = i;
        }
        dfs(0, query, m, maxDist, rootRow, prefix, results);
        return results;
    }

private:
    void dfs(int node, const std::string &q, int m, int maxDist,
             const std::vector<int> &prevRow, std::string &prefix,
             std::vector<std::pair<std::string, int>> &results) const {
        if (pool_[node].end && prevRow[m] <= maxDist) {
            results.emplace_back(prefix, prevRow[m]);
        }
        // 剪枝：当前行最小值都超预算，则任何更长后缀只会更远，整棵子树砍掉。
        int rowMin = *std::min_element(prevRow.begin(), prevRow.end());
        if (rowMin > maxDist) {
            return;
        }
        for (int c = 0; c < 26; ++c) {
            int child = pool_[node].next[c];
            if (child < 0) {
                continue;
            }
            char ch = static_cast<char>('a' + c);
            std::vector<int> row(m + 1);
            row[0] = prevRow[0] + 1; // 延长前缀：需删除 query 前 j 个字符
            for (int i = 1; i <= m; ++i) {
                int d = std::min({row[i - 1] + 1, prevRow[i] + 1,
                                  prevRow[i - 1] + (q[static_cast<size_t>(i - 1)] == ch ? 0 : 1)});
                row[i] = d;
            }
            prefix.push_back(ch);
            dfs(child, q, m, maxDist, row, prefix, results);
            prefix.pop_back();
        }
    }

    std::vector<TrieNode> pool_;
};

// ---------- 2. 信道（noisy-channel）代价 ----------

constexpr double COST_INS_DEL = 1.0;
constexpr double COST_SUB_PHONETIC = 0.4;
constexpr double COST_SUB_ADJACENT = 0.6;
constexpr double COST_SUB_DEFAULT = 1.2;
constexpr double CONFUSION_COST = 0.35;

// 键盘物理相邻（QWERTY）。
const std::unordered_map<char, std::string> KEYBOARD_NEIGHBORS = {
    {'q', "was"}, {'w', "qeasd"}, {'e', "wrsdf"}, {'r', "etdfg"}, {'t', "ryfgh"},
    {'y', "tughj"}, {'u', "yihjk"}, {'i', "uojkl"}, {'o', "ipkl"}, {'p', "ol"},
    {'a', "qwsxz"}, {'s', "qweadzxc"}, {'d', "wersfcxv"}, {'f', "ertdgcvb"},
    {'g', "rtyfhvbn"}, {'h', "tyugjbnm"}, {'j', "yuihknm"}, {'k', "uiojlm"},
    {'l', "iopk"}, {'z', "asx"}, {'x', "asdzc"}, {'c', "sdfxv"}, {'v', "dfgcb"},
    {'b', "fghvn"}, {'n', "ghjbm"}, {'m', "hjkn"},
};

bool is_phonetic_swap(char a, char b) {
    if (a > b) std::swap(a, b);
    return (a == 'l' && b == 'n') || (a == 'l' && b == 'r') || (a == 'f' && b == 'h');
}

double sub_cost(char a, char b) {
    if (a == b) return 0.0;
    if (is_phonetic_swap(a, b)) return COST_SUB_PHONETIC;
    auto it = KEYBOARD_NEIGHBORS.find(a);
    if (it != KEYBOARD_NEIGHBORS.end() && it->second.find(b) != std::string::npos) {
        return COST_SUB_ADJACENT;
    }
    return COST_SUB_DEFAULT;
}

double generic_distance(const std::string &query, const std::string &target) {
    size_t m = query.size(), n = target.size();
    std::vector<double> prev(n + 1), cur(n + 1);
    for (size_t j = 0; j <= n; ++j) prev[j] = static_cast<double>(j) * COST_INS_DEL;
    for (size_t i = 1; i <= m; ++i) {
        cur[0] = static_cast<double>(i) * COST_INS_DEL;
        for (size_t j = 1; j <= n; ++j) {
            double d = std::min({cur[j - 1] + COST_INS_DEL, prev[j] + COST_INS_DEL,
                                 prev[j - 1] + sub_cost(query[i - 1], target[j - 1])});
            cur[j] = d;
        }
        std::swap(prev, cur);
    }
    return prev[n];
}

// 平翘舌 / 前后鼻音整音节混淆。
std::vector<std::string> confusion_siblings(const std::string &syl) {
    std::vector<std::string> out;
    const std::pair<const char *, const char *> retro[] = {
        {"zh", "z"}, {"ch", "c"}, {"sh", "s"}};
    for (const auto &[rt, plain] : retro) {
        if (syl.rfind(rt, 0) == 0 && syl.size() >= 2) {
            out.push_back(std::string(plain) + syl.substr(2));
        } else if (syl.rfind(plain, 0) == 0 && syl.size() >= 1) {
            out.push_back(std::string(rt) + syl.substr(1));
        }
    }
    const std::pair<const char *, const char *> nasal[] = {
        {"ing", "in"}, {"eng", "en"}, {"ang", "an"}, {"iang", "ian"}};
    for (const auto &[longf, shortf] : nasal) {
        auto ends = [&](const char *sf) {
            size_t l = std::char_traits<char>::length(sf);
            return syl.size() >= l && syl.compare(syl.size() - l, l, sf) == 0;
        };
        if (ends(longf)) {
            out.push_back(syl.substr(0, syl.size() - std::char_traits<char>::length(longf)) + shortf);
        } else if (ends(shortf)) {
            out.push_back(syl.substr(0, syl.size() - std::char_traits<char>::length(shortf)) + longf);
        }
    }
    // v0.9.326: j/q/x + ui 不是合法音节，常见把 jue/que/xue 打成 jui/qui/xui。
    // 只做「非法 jui → jue」单向映射，避免把合法 jue 反向纠成 jui。
    if (syl.size() == 3 && (syl[0] == 'j' || syl[0] == 'q' || syl[0] == 'x') &&
        syl[1] == 'u' && syl[2] == 'i') {
        out.push_back(std::string(1, syl[0]) + "ue");
    }
    // v0.9.27: 韵母音近混淆（ou↔ao, uo↔o, ui↔uei）
    const std::pair<const char *, const char *> vowelConf[] = {
        {"ou", "ao"}, {"uo", "o"}, {"ui", "uei"}, {"iu", "iou"}};
    for (const auto &[v1, v2] : vowelConf) {
        auto ends = [&](const char *sf) {
            size_t l = std::char_traits<char>::length(sf);
            return syl.size() >= l && syl.compare(syl.size() - l, l, sf) == 0;
        };
        if (ends(v1)) {
            out.push_back(syl.substr(0, syl.size() - std::char_traits<char>::length(v1)) + v2);
        } else if (ends(v2)) {
            out.push_back(syl.substr(0, syl.size() - std::char_traits<char>::length(v2)) + v1);
        }
    }
    return out;
}

double channel_score(const std::string &query, const std::string &target) {
    if (query == target) return 0.0;
    for (const auto &sib : confusion_siblings(query)) {
        if (sib == target) return CONFUSION_COST;
    }
    for (const auto &sib : confusion_siblings(target)) {
        if (sib == query) return CONFUSION_COST;
    }
    return generic_distance(query, target);
}

// ---------- 3. 音节先验 / 二元转移（运行时从固化数据建索引） ----------

struct Model {
    SyllableTrie trie;
    std::unordered_map<std::string, int> sylIndex;   // 音节 → 索引
    std::unordered_map<uint32_t, float> trans;       // key = prev<<16 | cur
    double denomFallback = 0.0;

    Model() : denomFallback(data::kSmooth * data::kDenomFallbackCount) {
        for (int i = 0; i < data::kNumSyllables; ++i) {
            sylIndex.emplace(data::kSyllables[i], i);
        }
        trans.reserve(static_cast<size_t>(data::kNumTrans) * 2);
        for (int i = 0; i < data::kNumTrans; ++i) {
            uint32_t key = (static_cast<uint32_t>(data::kTransPrev[i]) << 16) |
                           static_cast<uint32_t>(data::kTransCur[i]);
            trans.emplace(key, data::kTransCost[i]);
        }
    }

    double priorCost(const std::string &syl) const {
        auto it = sylIndex.find(syl);
        if (it == sylIndex.end()) return 0.42; // prior 兜底
        return data::kSyllablePriors[it->second];
    }

    double transitionCost(const std::string &prev, const std::string &cur) const {
        if (prev.empty()) return 0.0; // 句首
        auto pit = sylIndex.find(prev);
        auto cit = sylIndex.find(cur);
        if (pit == sylIndex.end() || cit == sylIndex.end()) return 0.0;
        uint32_t key = (static_cast<uint32_t>(pit->second) << 16) |
                       static_cast<uint32_t>(cit->second);
        auto tit = trans.find(key);
        double raw;
        if (tit != trans.end()) {
            raw = tit->second;
        } else {
            double d = data::kDenom[pit->second];
            raw = std::log(d / data::kSmooth);
        }
        return data::kLambda * raw;
    }
};

const Model &model() {
    static Model m;
    return m;
}

struct Candidate {
    std::string syl;
    int dist;
    double base; // channel + prior
};

constexpr int CAND_CAP = 16;
constexpr int BEAM_WIDTH = 64;
constexpr int MAX_SYLLABLE_LEN = 6;

// 子串 query 的 base 候选（信道 + 先验，不含转移），按 base 升序、截断 CAND_CAP。
std::vector<Candidate> baseCandidates(const std::string &query, int maxDist) {
    auto raw = model().trie.search_within_edit_distance(query, maxDist);
    std::vector<Candidate> out;
    out.reserve(raw.size());
    for (const auto &[syl, dist] : raw) {
        double base = channel_score(query, syl) + model().priorCost(syl);
        out.push_back({syl, dist, base});
    }
    std::sort(out.begin(), out.end(), [](const Candidate &a, const Candidate &b) {
        return a.base < b.base;
    });
    if (out.size() > CAND_CAP) out.resize(CAND_CAP);
    return out;
}

struct State {
    double cost;
    std::vector<std::string> path;
};

// 状态比较：代价 → 音节数 → 音节字典序（与 Python 的 tie-break 一致）。
bool stateBetter(const State &a, const State &b) {
    if (a.cost != b.cost) return a.cost < b.cost;
    if (a.path.size() != b.path.size()) return a.path.size() < b.path.size();
    return std::lexicographical_compare(a.path.begin(), a.path.end(), b.path.begin(), b.path.end());
}

using Frontier = std::unordered_map<std::string, State>;
using CandidateRow = std::array<std::vector<Candidate>, MAX_SYLLABLE_LEN + 1>;

// 前沿 beam 剪枝：只留前 BEAM_WIDTH。
void pruneFrontier(Frontier &states) {
    if (states.size() <= BEAM_WIDTH) return;
    std::vector<std::pair<std::string, State>> ranked;
    ranked.reserve(states.size());
    for (auto &kv : states) {
        ranked.emplace_back(std::move(kv.first), std::move(kv.second));
    }
    std::sort(ranked.begin(), ranked.end(),
              [](const auto &a, const auto &b) { return stateBetter(a.second, b.second); });
    Frontier kept;
    kept.reserve(BEAM_WIDTH);
    for (size_t t = 0; t < BEAM_WIDTH && t < ranked.size(); ++t) {
        kept.emplace(std::move(ranked[t].first), std::move(ranked[t].second));
    }
    states = std::move(kept);
}

const State *topState(const Frontier &states) {
    const State *top = nullptr;
    for (const auto &[syl, st] : states) {
        if (top == nullptr || stateBetter(st, *top)) top = &st;
    }
    return top;
}

// v0.9.329：纠错前缀缓存。
//
// 逐键输入时，旧前缀的 Viterbi 前沿可以直接复用：best[i] 只依赖 s[0..i)，
// 与后面的字符无关。缓存只保留最后 MAX_SYLLABLE_LEN 个位置（新音节最长 6，
// 更早的前沿不可能再跨到新字符），扩展到新输入时从缓存窗口继续算，避免整串重跑。
// 候选也只为「跨过旧末尾」的新子串生成；窗口内的旧候选不重复查询 Trie。
struct PrefixCacheEntry {
    std::string prefix;
    int maxDist = 2;
    size_t start = 0;                 // best[0] 对应的绝对位置
    std::vector<Frontier> best;       // best[start..prefix.size()]
};

constexpr size_t PREFIX_CACHE_ENTRIES = 4; // 保留最近 4 个前缀，覆盖退格
constexpr size_t PREFIX_CACHE_MAX_INPUT = 256; // 超长输入不缓存，避免路径副本占内存
thread_local std::vector<PrefixCacheEntry> prefix_cache;

PrefixCacheEntry *findPrefixEntry(const std::string &pinyin, int maxDist) {
    PrefixCacheEntry *best = nullptr;
    for (auto &entry : prefix_cache) {
        if (entry.maxDist != maxDist) continue;
        if (pinyin.size() < entry.prefix.size()) continue;
        if (pinyin.compare(0, entry.prefix.size(), entry.prefix) != 0) continue;
        if (best == nullptr || entry.prefix.size() > best->prefix.size()) {
            best = &entry;
        }
    }
    return best;
}

void putPrefixEntry(PrefixCacheEntry &&entry) {
    const std::string &prefix = entry.prefix;
    const int maxDist = entry.maxDist;
    prefix_cache.erase(
        std::remove_if(prefix_cache.begin(), prefix_cache.end(),
                       [&](const PrefixCacheEntry &e) {
                           return e.maxDist == maxDist && e.prefix == prefix;
                       }),
        prefix_cache.end());
    prefix_cache.insert(prefix_cache.begin(), std::move(entry));
    while (prefix_cache.size() > PREFIX_CACHE_ENTRIES) {
        prefix_cache.pop_back();
    }
}

void storePrefixEntry(const std::string &pinyin, int maxDist,
                      std::vector<Frontier> &best) {
    const size_t n = pinyin.size();
    if (n == 0 || n > PREFIX_CACHE_MAX_INPUT) return;
    constexpr size_t window = MAX_SYLLABLE_LEN - 1; // 5
    const size_t start = n > window ? n - window : 0;
    // 末位置在旧实现里没有展开，不会被剪枝；缓存前先按下一轮展开的口径剪一次。
    pruneFrontier(best[n]);
    PrefixCacheEntry entry;
    entry.prefix = pinyin;
    entry.maxDist = maxDist;
    entry.start = start;
    entry.best.reserve(n - start + 1);
    for (size_t i = start; i <= n; ++i) {
        entry.best.push_back(best[i]);
    }
    putPrefixEntry(std::move(entry));
}

} // namespace

std::optional<std::vector<std::string>> correct(const std::string &pinyin,
                                                int maxDist) {
    const size_t n = pinyin.size();
    if (n == 0) return std::nullopt;

    PrefixCacheEntry *cached = findPrefixEntry(pinyin, maxDist);
    if (cached && cached->prefix.size() == n) {
        const State *top = topState(cached->best.back());
        if (top == nullptr) return std::nullopt;
        return top->path;
    }

    // best[i][lastSyllable]（lastSyllable 空串表示句首）。
    std::vector<Frontier> best(n + 1);
    size_t start = 0;
    size_t cachedEnd = 0;
    if (cached != nullptr) {
        cachedEnd = cached->prefix.size();
        start = cached->start;
        for (size_t i = start; i <= cachedEnd; ++i) {
            best[i] = cached->best[i - start];
        }
    } else {
        best[0].emplace("", State{0.0, {}});
    }

    for (size_t i = start; i < n; ++i) {
        if (best[i].empty()) continue;
        pruneFrontier(best[i]);
        // 缓存命中的前缀内部状态已经定稿：i < cachedEnd 时只允许跨过旧末尾的 k，
        // 即 j = i + k > cachedEnd；否则从 1 开始正常扩展。
        const size_t kmin = (i < cachedEnd) ? (cachedEnd - i + 1) : 1;
        const size_t kmax = std::min<size_t>(n - i, MAX_SYLLABLE_LEN);
        if (kmin > kmax) continue;

        CandidateRow row;
        for (size_t k = kmin; k <= kmax; ++k) {
            row[k] = baseCandidates(pinyin.substr(i, k), maxDist);
        }
        for (const auto &[prevSyl, state] : best[i]) {
            for (size_t k = kmin; k <= kmax; ++k) {
                if (row[k].empty()) continue;
                const size_t j = i + k;
                for (const auto &cand : row[k]) {
                    double total = state.cost + cand.base +
                                   model().transitionCost(prevSyl, cand.syl);
                    State next{total, state.path};
                    next.path.push_back(cand.syl);
                    auto it = best[j].find(cand.syl);
                    if (it == best[j].end() || stateBetter(next, it->second)) {
                        best[j][cand.syl] = std::move(next);
                    }
                }
            }
        }
    }

    if (best[n].empty()) return std::nullopt;
    const State *top = topState(best[n]);
    if (top == nullptr) return std::nullopt;
    std::vector<std::string> result = top->path;
    storePrefixEntry(pinyin, maxDist, best);
    return result;
}

void clear_prefix_cache() {
    prefix_cache.clear();
}

bool is_full_pinyin(const std::string &pinyin) {
    return model().trie.canSegmentZeroEdit(pinyin);
}

// 拼音元音（含 v，ü 的输入代写）。
static bool isVowel(char c) {
    return c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' || c == 'v';
}

bool should_correct(const std::string &pinyin) {
    // v0.9.327: 含数字的输入不参与纠错。数字可能是手机键盘误触，也可能是
    // 金额/日期/型号；交给数字转换或原样上屏，避免 123→i、2026→哦也。
    for (unsigned char c : pinyin) {
        if (c >= '0' && c <= '9') return false;
    }
    // ① 零编辑可切分（真全拼）：直接放行（与旧门控一致，senme/cifan 等都在此列）。
    if (is_full_pinyin(pinyin)) {
        return true;
    }
    const size_t n = pinyin.size();
    if (n < 3) {
        return false; // zg 等 2 字母简拼：长度不足
    }
    size_t vowels = 0;
    for (char c : pinyin) {
        if (isVowel(c)) {
            ++vowels;
        }
    }

    // ② 删元音型（del）：全辅音串，疑似「漏打一个元音」（zhng→zhong/zheng）。
    //    用「音节数 + 元音分布」更强判据收紧：恰好补 1 个元音（maxDist=1，结果长 n+1）
    //    **且得到单个合法音节**才放行。多音节简拼（bjdx→bo|ji|de|xi）与混合输入被
    //    「音节数=1」过滤；字母数过短的全辅音串（n<4，多数 3 字简拼）仍不放开。
    if (vowels == 0) {
        if (n < 4) {
            return false;
        }
        auto r = correct(pinyin, 1);
        if (r && r->size() == 1) {
            const std::string &syl = (*r)[0];
            bool hasVowel = false;
            for (char c : syl) {
                if (isVowel(c)) {
                    hasVowel = true;
                    break;
                }
            }
            // 元音分布校验：结果音节含元音（合法拼音音节必有韵母），且确为「只补一个元音」
            // 的插入型纠错（结果恰比输入长 1），而非其他编辑类型。
            if (hasVowel && syl.size() == n + 1) {
                return true;
            }
        }
        return false; // 其余全辅音串：简拼 / 无法单音节兜底，不放开
    }

    // ③ 含元音的疑似全拼打错：保守启发式（见头文件注释）。
    auto r = correct(pinyin, 2); // 允许 1~2 处单元编辑（替换为主）
    if (!r) {
        return false;
    }
    // v0.9.326: 长句也可能只有一处替换型打错（如 zhejiadianzhendejuile）。
    // 不再用「音节数 <= 2」一刀切；改用「等长 + 替换数 1~2」约束，
    // 混合输入/简拼仍会因不等长或替换过多被拦下。
    std::string rejoin;
    for (const auto &syl : *r) {
        rejoin += syl;
    }
    if (rejoin.size() != n) {
        return false; // 不等长：含插入/删除，不是纯替换型打错
    }
    size_t diffs = 0;
    for (size_t i = 0; i < n; ++i) {
        if (pinyin[i] != rejoin[i]) {
            ++diffs;
        }
    }
    return diffs >= 1 && diffs <= 2;
}

std::string correct_to_string(const std::string &pinyin, int maxDist) {
    auto r = correct(pinyin, maxDist);
    if (!r) return "";
    std::string out;
    for (size_t i = 0; i < r->size(); ++i) {
        if (i) out += '\'';
        out += (*r)[i];
    }
    return out;
}

std::string auto_correct_to_string(const std::string &pinyin) {
    // v0.9.327: 数字输入一律跳过自动纠错。
    for (unsigned char c : pinyin) {
        if (c >= '0' && c <= '9') return "";
    }
    std::string compact;
    compact.reserve(pinyin.size());
    for (unsigned char c : pinyin) {
        if (std::isalpha(c)) compact.push_back(static_cast<char>(std::tolower(c)));
    }
    if (compact.empty() || is_full_pinyin(compact)) return "";
    // 只对长串启用：短串里英文/简拼/双拼比例高，宁可不纠。
    // 12 个字母以上基本是整句全拼，误伤面小；#24 的输入为 22 字母。
    if (compact.size() < 12) return "";
    if (!should_correct(compact)) return "";
    const std::string fixed = correct_to_string(compact);
    if (fixed.empty()) return "";

    std::string fixedCompact;
    fixedCompact.reserve(fixed.size());
    for (unsigned char c : fixed) {
        if (std::isalpha(c)) fixedCompact.push_back(static_cast<char>(std::tolower(c)));
    }
    // 只接受「等长替换型」：插入/删除型（如 zhng→zhong）不走默认路径，
    // 避免把简拼/漏打元音误当自动纠错；且纠正后必须能零编辑切成合法全拼。
    if (fixedCompact.size() != compact.size() || !is_full_pinyin(fixedCompact)) return "";
    size_t diffs = 0;
    for (size_t i = 0; i < compact.size(); ++i) {
        if (compact[i] != fixedCompact[i]) ++diffs;
    }
    if (diffs < 1 || diffs > 2) return "";
    return fixed;
}

} // namespace pinyin_corrector