// char_lm.h — 字符 trigram 重排序模型（v0.9.197）
//
// 目的：系统 zh_CN.lm 在 nbest 候选之间区分力不足。本模型不参与解码，
// 只对已经生成的整句候选做一个「像不像正常中文」的字符级打分，
// 再与 libime 原始路径分相加后重排。
//
// 模型由 scripts/train_char_lm.py 从 bench/corpus 训练生成，默认查找：
//   1. 环境变量 PINYINIME_CHAR_LM
//   2. ./data/char_trigram.bin
//   3. <可执行文件目录>/../share/pinyin-ime/char_trigram.bin
//   4. /usr/share/pinyin-ime/char_trigram.bin
#ifndef PINYIN_IME_CHAR_LM_H
#define PINYIN_IME_CHAR_LM_H

#include <cctype>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace pinyin_ime {

// v0.9.197：把拼音串压成小写纯字母，并把 UTF-8 的 ü/Ü 归一成 v，
// 供「候选是否覆盖整段输入」的长度比较使用（输入通常写 lv，候选可能回 lü）。
inline std::string compactPinyin(const std::string &input) {
    std::string out;
    out.reserve(input.size());
    for (size_t i = 0; i < input.size(); ++i) {
        unsigned char c = static_cast<unsigned char>(input[i]);
        if (c == 0xC3 && i + 1 < input.size()) {
            unsigned char n = static_cast<unsigned char>(input[i + 1]);
            if (n == 0xBC || n == 0x9C) { // ü / Ü
                out.push_back('v');
                ++i;
                continue;
            }
        }
        if (std::isalpha(c))
            out.push_back(static_cast<char>(std::tolower(c)));
    }
    return out;
}

// v0.9.334：时间疑问上下文。只在“时间词 + jidian”紧邻时生效。
inline constexpr float kTimeQuestionBonus = 0.5f;
// 避免把普通的“积淀/机电”候选一并抬高。输入已经 compactPinyin。
inline bool has_time_jidian_context(const std::string &compact) {
    static const char *kTimeWords[] = {
        "zaoshang", "zaochen", "shangwu", "xiawu", "wanshang",
        "zhongwu", "jintian", "mingtian", "zuotian", "houtian",
        "xianzai",
    };
    size_t pos = 0;
    while ((pos = compact.find("jidian", pos)) != std::string::npos) {
        for (const char *word : kTimeWords) {
            const size_t n = std::char_traits<char>::length(word);
            if (pos >= n && compact.compare(pos - n, n, word) == 0)
                return true;
        }
        pos += 6;
    }
    return false;
}

// 给“时间词 + jidian”语境中的“几点”候选一个小加分；不改变普通候选。
inline float time_question_bonus(const std::string &compact,
                                 const std::string &text) {
    if (text.find("几点") == std::string::npos) return 0.0f;
    return has_time_jidian_context(compact) ? kTimeQuestionBonus : 0.0f;
}

// v0.9.336：事件名词 + 改期/取消动词的搭配分。
// 只认相邻词节点，不写整句；用于 #6「会议改到」这类词级搭配。
inline constexpr float kEventRescheduleBonus = 1.5f;
inline bool is_event_noun(std::string_view word) {
    static const std::string_view kWords[] = {
        "会议", "日程", "安排", "时间", "活动", "课程", "面试",
        "约会", "聚餐", "行程", "议程", "例会", "大会", "培训",
        "考试", "比赛", "谈判", "发布会", "出差", "航班",
    };
    for (std::string_view w : kWords)
        if (word == w) return true;
    return false;
}
inline bool is_reschedule_verb(std::string_view word) {
    static const std::string_view kWords[] = {
        "改到", "改期", "改在", "改至", "推迟", "延后", "延期",
        "提前", "取消", "调整到", "挪到", "定在",
    };
    for (std::string_view w : kWords)
        if (word == w) return true;
    return false;
}
inline bool is_event_reschedule_pair(std::string_view noun,
                                     std::string_view verb) {
    return is_event_noun(noun) && is_reschedule_verb(verb);
}

class CharLM {
public:
    struct BiCtx {
        uint16_t prev;
        uint16_t total;
    };
    struct BiEntry {
        uint16_t prev;
        uint16_t ch;
        uint16_t count;
    };
    struct TriCtx {
        uint16_t p2;
        uint16_t p1;
        uint16_t total;
    };
    struct TriEntry {
        uint16_t p2;
        uint16_t p1;
        uint16_t ch;
        uint16_t count;
    };
    // v0.9.207：4-gram 上下文/条目；v1 模型没有这两段，加载后为空，
    // score() 自动回退到原 trigram 插值。
    struct QuadCtx {
        uint16_t p3;
        uint16_t p2;
        uint16_t p1;
        uint16_t total;
    };
    struct QuadEntry {
        uint16_t p3;
        uint16_t p2;
        uint16_t p1;
        uint16_t ch;
        uint16_t count;
    };

    // 加载失败返回 nullptr，并在 err（非空）里写明原因；不抛异常。
    static std::unique_ptr<CharLM> load(const std::string &path,
                                        std::string *err = nullptr);

    // 按固定顺序查找默认模型；全部不存在时返回 nullptr。
    static std::unique_ptr<CharLM> findDefault(const std::string &argv0 = "");

    // 整句字符 4-gram（v2）/trigram（v1）对数概率（越高越好，通常为负）。
    // v2 使用 stupid backoff：4-gram 命中用 log(c4/t4)，退回 3/2/1-gram
    // 时乘 0.4；与 scripts/train_char_lm.py 的计数口径一致。
    float score(std::string_view utf8) const;

    // v0.9.216：可增量复用的评分快照。除了总分，还保存句尾的 3 个字符
    // 上下文，供「在旧候选后面追加一个字」时只计算新增字符的 n-gram。
    struct ScoreSnapshot {
        float score = 0.0f;
        uint16_t p3 = 0;  // <s>/<unk> 占位，与 score() 内部一致
        uint16_t p2 = 0;
        uint16_t p1 = 0;
        size_t bytes = 0;
        bool useQuad = false;
    };

    // 与 score() 完全同口径，额外返回句尾上下文。
    ScoreSnapshot scoreSnapshot(std::string_view utf8) const;

    // 把 suffix 追加到 prefix 后复用 prefix 的分数，只计算新增字符。
    // totalBytes 是新整句的字节数，用于判断是否启用 4-gram；若新旧模型
    // 口径（trigram/4-gram）不一致则返回 false，调用方回退整句 score()。
    bool scoreAppend(const ScoreSnapshot &prefix, std::string_view suffix,
                     size_t totalBytes, ScoreSnapshot *out) const;

    // 重排权重：候选最终分 = libime 原分 + alpha * score()。
    // 0.25 来自 clean_corpus（exact + 5-gram 近似去重）上的 dev 调参；
    // 文档级 split 尚未完成，不能把该值当成最终最优。
    static constexpr float kAlpha = 0.25f;
    // 实验：4-gram 只允许在原 libime 分数接近的候选之间换位；原分差超过
    // 该门限的候选保持后排，避免把原本高置信的 top1 无条件换掉。
    static constexpr float kRerankBaseGate = 1.0f;
    // v0.9.210：低于门限的候选不再直接 -100 硬淘汰，而是 -1 软降权。
    // 这样仍保留“原分差接近者优先”的约束，同时不把 Top5 里本来可用的候选
    // 全部压到后面；实测 addon Top5 45.17%→46.17%，Top1 持平。
    static constexpr float kRerankBasePenalty = 1.0f;
    // v0.9.333：长句里相邻两个单字词（如“才|喝”）往往是把一个词切碎后
    // 留下的碎片；对每个相邻单字词对轻罚，优先保留“菜|和一”这类更完整的
    // 词边界。只在 >=24 个拼音字母且候选 >=6 个词时启用，避免短句误伤。
    static constexpr float kLongSinglePairPenalty = 0.5f;

    bool empty() const { return vocab_.empty(); }
    size_t vocabSize() const { return vocab_.size(); }
    const std::string &path() const { return path_; }

private:
    float logProb(uint16_t c2, uint16_t c1, uint16_t ch) const;
    float logQuadProb(uint16_t p3, uint16_t p2, uint16_t p1,
                      uint16_t ch) const;
    uint16_t idOf(std::string_view ch) const;

    std::string path_;
    std::vector<std::string> vocab_;
    std::unordered_map<std::string, uint16_t> ids_;
    std::vector<uint16_t> unigram_;
    uint32_t unigramTotal_ = 0;
    std::vector<BiCtx> biCtx_;
    std::vector<BiEntry> biEntry_;
    std::vector<TriCtx> triCtx_;
    std::vector<TriEntry> triEntry_;
    uint16_t version_ = 1;
    std::vector<QuadCtx> quadCtx_;
    std::vector<QuadEntry> quadEntry_;
};

}  // namespace pinyin_ime

#endif  // PINYIN_IME_CHAR_LM_H
