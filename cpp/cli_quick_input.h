// cli_quick_input.h — CLI 行模式的「搜狗式快捷输入」判定块（v0.9.656 抽出共用）
//
// 为什么抽出来：
//   `pinyin_ime_cli.cpp` 里有两条逐行处理路径 —— stdin 行模式与 `--batch`。快捷输入块
//   （v/u/i 模式、数字转中文、货币、单位、百分比、日期、计算器、句式模板、自定义短语、
//   中英混输、成语、错音纠正、繁简、网址/邮箱）此前**只写在 stdin 那条**里。
//   于是同一个输入在 `--batch` 下完全不同的结果：`123` 在行模式是「一百二十三」，
//   用 `--batch` 是一行空白；`yffs` 是「一帆风顺」vs 原样回显。
//   而 `bench/eval.py`、peak30、路径一致性等评测**全走 `--batch`** ——
//   也就是说评测数字衡量的不是用户真正走的路径（v0.9.548 踩过同族的坑：
//   0.9.547 的重排只加进 batch，PEAK30 全绿而用户路径没生效）。
//
// 设计约束：
//   - 纯判定 + 返回字段，不直接打印：两条路径各自的输出口径（--top1 / --json / 制表符）不变；
//   - 分支顺序与原来 stdin 块**逐条一致**，不趁机改语义（顺序变了输出就会变）；
//   - 自定义短语走 `custom_phrase_lookup_ext(line, phraseFilePath)`：原来用的是只查内置
//     26 条、不读用户 `custom_phrases.txt` 的版本 —— 用户 `--phrase-add` 加的词
//     在行模式里同样查不到（v0.9.649 只修了 addon 侧）。
//
// 已知遗留（本轮不动，见 docs/20261224-1730-批处理与用户路径不一致-豆包.md）：
//   `smart_url_lookup` 与 `dp_pinyin_segment_hint` 原来被错写在 `tf` 前缀分支的内部，
//   非 `tf` 开头的行根本走不到（网址/邮箱识别等于死代码）。本轮按原语义搬过来保持一致，
//   单独列为下一步缺陷候选，避免「重构 + 顺手改语义」混在一起无法定位。
#pragma once

#include <cstdio>
#include <string>
#include <vector>

#include "quick_input.h"  // 已在 namespace pinyin_ime 内 include 了 quick_input_rank.h

namespace pinyin_ime {

// 快捷输入判定结果。
struct CliQuickInput {
    bool handled = false;           // true = 该行已处理，调用方不要再走拼音解码
    std::vector<std::string> fields; // 按上屏顺序的结果字段（通常 1 个，候选类多个）
    std::string segHint;            // 非空 = 要在 stderr 打「[分词] …」提示（不影响 stdout）
};


// ─── v0.9.657：行尾标点容忍 ───────────────────────────────────────────
// 用户敲 `123,`、`50p。`、`yffs.` 时，判定块拿整行做精确匹配必然失败，整条快捷输入哑掉，
// 甚至回落成拼音解码出乱码。标点对判定没有意义，但**必须原样留在结果后面**，
// 否则用户敲的逗号句号会凭空消失。
inline bool is_trailing_ascii_punct(char c) {
    switch (c) {
        case ',': case '.': case '?': case '!': case ';': case ':':
            return true;
        default:
            return false;
    }
}

// 从行尾剥标点：ASCII 单字节 + 常见全角标点（三字节 UTF-8）。
inline std::string split_trailing_punct(const std::string &line, std::string &suffix) {
    suffix.clear();
    size_t end = line.size();
    while (end > 0) {
        char last = line[end - 1];
        if (is_trailing_ascii_punct(last)) {
            suffix.insert(suffix.begin(), last);
            --end;
            continue;
        }
        if (end >= 3) {
            std::string glyph = line.substr(end - 3, 3);
            if (glyph == "，" || glyph == "。" || glyph == "？" || glyph == "！" ||
                glyph == "、" || glyph == "；" || glyph == "：" || glyph == "…") {
                suffix = glyph + suffix;
                end -= 3;
                continue;
            }
        }
        break;
    }
    return line.substr(0, end);
}

// ─── v0.9.657：ISO 日期不是算术式 ─────────────────────────────────────
// `2026-12-24` 此前掉进计算器分支被算成 1990：用户打日期得到一个不相干的数字，无声无息。
inline bool iso_date_lookup(const std::string &core, std::string &out) {
    if (core.size() != 10) return false;
    int y = 0, m = 0, d = 0;
    char s1 = 0, s2 = 0;
    if (std::sscanf(core.c_str(), "%4d%c%2d%c%2d", &y, &s1, &m, &s2, &d) != 5) return false;
    if (!((s1 == '-' && s2 == '-') || (s1 == '/' && s2 == '/'))) return false;
    if (y < 1900 || y > 2200 || m < 1 || m > 12 || d < 1 || d > 31) return false;
    char buf[16];
    std::snprintf(buf, sizeof(buf), "%04d%c%02d%c%02d", y, s1, m, s2, d);
    if (core != buf) return false;
    out = std::to_string(y) + "年" + std::to_string(m) + "月" + std::to_string(d) + "日";
    return true;
}

// ─── 判定主体（只看核心，不含行尾标点）───────────────────────────────
// ─── v0.9.657：时钟时间 ───────────────────────────────────────────────
// `3:30` 此前两条路径都给不出结果（batch 空白、行模式只剩「：30」）——
// 用户敲时间就丢了输入。这里按搜狗习惯给「三点三十分 / 三点半」。
inline std::string clock_time_chinese(int h, int m) {
    static const char *kHour[] = {"零", "一", "二", "三", "四", "五", "六", "七",
                                  "八", "九", "十", "十一", "十二", "十三", "十四",
                                  "十五", "十六", "十七", "十八", "十九", "二十",
                                  "二十一", "二十二", "二十三"};
    static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
    auto num2cn = [&](int v) -> std::string {
        if (v < 10) return kDigit[v];
        if (v < 20) return v == 10 ? std::string("十") : std::string("十") + kDigit[v % 10];
        std::string r = kDigit[v / 10];
        r += "十";
        if (v % 10) r += kDigit[v % 10];
        return r;
    };
    std::string out = (h >= 0 && h <= 23) ? kHour[h] : num2cn(h);
    out += "点";
    if (m == 0) out += "整";
    else if (m == 30) out += "半";
    else out += num2cn(m) + "分";
    return out;
}

inline bool clock_time_lookup(const std::string &core, std::string &out) {
    int h = 0, m = 0;
    if (core.size() < 4 || core.size() > 5) return false;
    if (std::sscanf(core.c_str(), "%2d:%2d", &h, &m) != 2) return false;
    if (h < 0 || h > 23 || m < 0 || m > 59) return false;
    char buf[8];
    std::snprintf(buf, sizeof(buf), "%d:%02d", h, m);
    if (core != buf) return false;
    out = clock_time_chinese(h, m);
    return true;
}

// ─── v0.9.658：含中文的行不能静默丢弃 ────────────────────────────────
// 实测：`你好，`、`2月3日`、`第3章`、`一加一` 在两条路径上都是**空行**。
// 解码器只认拼音，遇到既有中文又没有拼音可切的行就什么也不输出 ——
// 用户敲的整句话被无声吞掉，比「给错候选」严重得多。这里做原样透传。
inline bool line_has_cjk(const std::string &line) {
    for (size_t i = 0; i + 2 < line.size(); ++i) {
        unsigned char b0 = static_cast<unsigned char>(line[i]);
        if (b0 >= 0xE4 && b0 <= 0xE9) {  // CJK 统一表意文字主体（U+4E00..U+9FFF）的 UTF-8 首字节
            unsigned char b1 = static_cast<unsigned char>(line[i + 1]);
            unsigned char b2 = static_cast<unsigned char>(line[i + 2]);
            if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80) return true;
        }
    }
    return false;
}

// ─── v0.9.659：非 ASCII 的行同样不能静默丢弃 ──────────────────────────
// 上一版只认 CJK 主体区（E4–E9），于是 `25℃`（U+2103）、`——`（U+2014）、`°C`、`×`
// 这些「看着像中文、字节不在 E4–E9」的字符仍被解码器吞成空行。
// 拼音只可能是 ASCII，行里出现任何非 ASCII 字节就说明它不是拼音 —— 一律原样透传。
inline bool line_has_non_ascii(const std::string &line) {
    for (unsigned char c : line)
        if (c >= 0x80) return true;
    return false;
}

// 千分位：`1,000` / `1,000.50` 此前被拆段拆成「，000」「，000。50」（逗号还被转成全角）。
// 结构必须是「1-3 位 + 若干组恰好 3 位」（可选 .小数），否则当普通句子放过。
inline std::string strip_thousands(const std::string &line, bool &ok) {
    ok = false;
    if (line.find(',') == std::string::npos) return line;
    std::string head = line;
    std::string frac;
    size_t dot = line.find('.');
    if (dot != std::string::npos) {
        head = line.substr(0, dot);
        frac = line.substr(dot + 1);
        if (frac.empty()) return line;
        for (char c : frac) if (c < '0' || c > '9') return line;
    }
    std::vector<std::string> groups;
    std::string cur;
    for (char c : head) {
        if (c == ',') { groups.push_back(cur); cur.clear(); continue; }
        if (c < '0' || c > '9') return line;
        cur.push_back(c);
    }
    groups.push_back(cur);
    if (groups.size() < 2) return line;
    if (groups[0].empty() || groups[0].size() > 3) return line;
    for (size_t i = 1; i < groups.size(); ++i)
        if (groups[i].size() != 3) return line;
    std::string digits;
    for (auto &g : groups) digits += g;
    ok = true;
    return dot != std::string::npos ? digits + "." + frac : digits;
}

inline CliQuickInput cli_quick_input_core(const std::string &line, const std::string &phraseFilePath) {
    CliQuickInput out;
    if (line.empty()) return out;

    std::string compactRaw;
    compactRaw.reserve(line.size());
    for (char c : line)
        if (c >= 'a' && c <= 'z') compactRaw.push_back(c);

    // 1) v 模式符号（va→āáǎà, vb→【】, vc→♠♥ ...）
    if (is_v_mode(line)) {
        auto [syms, label] = v_mode_lookup(line.substr(1));
        (void)label;
        if (!syms.empty()) {
            out.handled = true;
            out.fields = std::move(syms);
            return out;
        }
    }
    // 2) u 模式笔画输入（uhsp→横竖撇→仁亿什...）
    if (is_u_mode(line)) {
        auto chars = u_mode_lookup(line.substr(1));
        if (!chars.empty()) {
            out.handled = true;
            out.fields = std::move(chars);
            return out;
        }
    }
    // 3) i 模式快捷短语（ih→你好 ix→谢谢 iz→再见）
    if (is_i_mode(line)) {
        auto phrases = i_mode_lookup(line.substr(1));
        if (!phrases.empty()) {
            out.handled = true;
            out.fields = std::move(phrases);
            return out;
        }
    }
    // 4) Tab 英文补全（至少 5 字符，且首选不等于输入本身）
    if (is_english_input(line) && line.size() >= 5) {
        auto words = tab_complete(line);
        if (!words.empty() && words[0] != line) {
            out.handled = true;
            out.fields = std::move(words);
            return out;
        }
    }
    // 5) 纯数字转中文（123→一百二十三/壹佰贰拾叁）
    {
        auto numResults = number_candidates(line);
        if (!numResults.empty()) {
            out.handled = true;
            out.fields = std::move(numResults);
            return out;
        }
    }
    // 6) 日期/时间（用只含 a-z 的 compactRaw，date→日期这类拼音缩写靠它）
    {
        std::string dtResult = datetime_lookup(compactRaw);
        if (!dtResult.empty()) {
            out.handled = true;
            out.fields.push_back(std::move(dtResult));
            return out;
        }
    }
    // 6.4) 百分号优先（`50%` 曾掉进计算器被算成 0）
    if (line.size() >= 2 && line.back() == '%') {
        // percent_to_chinese 只认尾部 p/P（`50p`）；这里把 % 换成 p 复用它，避免再写一份数字读法
        std::string pct = percent_to_chinese(line.substr(0, line.size() - 1) + "p");
        if (!pct.empty()) {
            out.handled = true;
            out.fields.push_back(std::move(pct));
            return out;
        }
    }
    // 6.45) 千分位（1,000 → 一千）
    {
        bool thousands = false;
        std::string plain = strip_thousands(line, thousands);
        if (thousands) {
            auto numResults = number_candidates(plain);
            if (!numResults.empty()) {
                out.handled = true;
                out.fields = std::move(numResults);
                return out;
            }
            // 带小数的千分位（1,000.50）：数字读法不支持小数，输出规范化数字而不是被拆成「，000。50」
            if (plain.find('.') != std::string::npos) {
                out.handled = true;
                out.fields.push_back(plain);
                return out;
            }
        }
    }
    // 6.5) ISO 日期（2026-12-24 → 2026年12月24日）—— 必须挡在计算器前面
    {
        std::string isoOut;
        if (iso_date_lookup(line, isoOut)) {
            out.handled = true;
            out.fields.push_back(std::move(isoOut));
            return out;
        }
    }
    // 6.6) 时钟时间（3:30 → 三点半）
    {
        std::string clockOut;
        if (clock_time_lookup(line, clockOut)) {
            out.handled = true;
            out.fields.push_back(std::move(clockOut));
            return out;
        }
    }
    // 6.55) 版本号 / IP（1.2.3、192.168.1.1、v1.0.9）—— 必须挡在计算器前面
    // 此前被算成 `1.2.3=1.2`、`192.168.1.1=192.168`：用户打版本号、打 IP 拿到垃圾。
    if (looks_like_dotted_number_v659(line)) {
        out.handled = true;
        out.fields.push_back(line);
        return out;
    }
    // 6.65) 时间区间 / 多个冒号（10:00-11:00）不是单个时刻
    // 此前 batch 输出空行、行模式输出「：00-11：00」（时间被撕成两半）。
    {
        size_t colons = 0;
        for (char c : line) if (c == ':') ++colons;
        if (colons >= 2) {
            out.handled = true;
            out.fields.push_back(line);
            return out;
        }
    }
    // 6.7) 单个负数（-5）：计算器对它只会原样回显成「-5=-5」，这里读成「负五」。
    if (line.size() >= 2 && line[0] == '-') {
        bool restDigits = true;
        for (size_t i = 1; i < line.size(); ++i)
            if (line[i] < '0' || line[i] > '9') { restDigits = false; break; }
        if (restDigits) {
            auto negNums = number_candidates(line.substr(1));
            if (!negNums.empty()) {
                out.handled = true;
                out.fields.push_back("负" + negNums[0]);
                return out;
            }
        }
    }
    // 7) 计算器（1+1= → 1+1=2）
    if (is_calculator_input(line)) {
        std::string calcResult = calculator_eval(line);
        // v0.9.659：结果与输入相同说明「什么也没算出来」，此时输出 `输入=输入` 是垃圾
        if (!calcResult.empty() && calcResult != line) {
            out.handled = true;
            out.fields.push_back(line + "=" + calcResult);
            return out;
        }
    }
    // 8) 货币转换（123rmb → 壹佰贰拾叁元）
    {
        auto curResults = currency_candidates(line);
        if (!curResults.empty()) {
            out.handled = true;
            out.fields = std::move(curResults);
            return out;
        }
    }
    // 9) 单位换算（1km → 1千米 = 1000米）
    {
        auto unitResults = unit_conversion(line);
        if (!unitResults.empty()) {
            out.handled = true;
            out.fields = std::move(unitResults);
            return out;
        }
    }
    // 10) 百分比转中文（50p → 百分之五十）
    {
        std::string pctResult = percent_to_chinese(line);
        if (!pctResult.empty()) {
            out.handled = true;
            out.fields.push_back(std::move(pctResult));
            return out;
        }
    }
    // 11) 句式模板（xw→请问您需要什么帮助？, td→【待办】...）
    // v0.9.656：单字符不参与「缩写/短语」判定。`custom_phrase_lookup_ext` 与模板查找都是
    // 前缀匹配，于是 `a` 命中 `ad=我的地址是`、`e` 命中 `em=我的邮箱是` ——
    // 用户打单字母想要的是「啊 / 俄」，不是一句地址模板。
    // （这一条同时消除了 --batch 与行模式统一后对单字母输入的影响。）
    if (line.size() >= 2) {
        auto tmplResults = sentence_template_lookup(line);
        if (!tmplResults.empty()) {
            out.handled = true;
            out.fields = std::move(tmplResults);
            return out;
        }
    }
    // 12) 自定义快捷词（内置 26 条 + 用户 custom_phrases.txt）
    if (line.size() >= 2) {
        auto customResults = custom_phrase_lookup_ext(line, phraseFilePath);
        if (!customResults.empty()) {
            out.handled = true;
            out.fields = std::move(customResults);
            return out;
        }
    }
    // 13) 中英文混输（hello→hello, py→python...）
    {
        auto mixedResults = mixed_input_lookup(line);
        if (!mixedResults.empty()) {
            out.handled = true;
            out.fields = std::move(mixedResults);
            return out;
        }
    }
    // 14) 成语速查（yffs→一帆风顺, mdcg→马到成功...）
    {
        auto idiomResults = idiom_lookup(line);
        if (!idiomResults.empty()) {
            out.handled = true;
            out.fields = std::move(idiomResults);
            return out;
        }
    }
    // 15) 错音纠正（nihoa→nihao, zhonggu→zhongguo...）
    {
        auto typoResults = typo_correction_lookup(line);
        if (!typoResults.empty()) {
            out.handled = true;
            for (auto &t : typoResults) out.fields.push_back("[纠错]" + t);
            return out;
        }
    }
    // 16) 繁简转换（tf 前缀 + 简体文本 → 繁体）
    if (line.size() > 2 && line.substr(0, 2) == "tf") {
        std::string tradText = to_traditional(line.substr(2));
        if (!tradText.empty() && tradText != line.substr(2)) {
            out.handled = true;
            out.fields.push_back(std::move(tradText));
            return out;
        }
    }
    // 17) 网址/邮箱智能识别（v0.9.657：从 tf 分支里提出来 —— 原来非 tf 开头根本走不到，
    //     等于 `admin@x.com`、`www.baidu.com` 永不识别。为免抢拼音，只在输入确实带
    //     `@`、`.` 或协议前缀时才认；`zhihu` 这种裸词仍然交给拼音解码出「知乎」。)
    if (line.find('@') != std::string::npos || line.find('.') != std::string::npos ||
        line.rfind("www.", 0) == 0 || line.rfind("http://", 0) == 0 ||
        line.rfind("https://", 0) == 0) {
        auto urlResults = smart_url_lookup(line);
        if (!urlResults.empty()) {
            out.handled = true;
            out.fields = std::move(urlResults);
            return out;
        }
    }
    // 18) 拼音分词提示（只打 stderr，不消费该行）
    out.segHint = dp_pinyin_segment_hint(line);
    // 19) 含中文的行原样透传：解码器只认拼音，此前这类行会输出空行（输入被静默丢弃）
    if (!out.handled && (line_has_cjk(line) || line_has_non_ascii(line))) {
        out.handled = true;
        out.fields.push_back(line);
    }
    return out;
}

// ─── 对外入口：剥尾标点 → 判定核心 → 把标点拼回每个结果 ───────────────
inline CliQuickInput cli_quick_input(const std::string &line, const std::string &phraseFilePath) {
    CliQuickInput out;
    if (line.empty()) return out;
    std::string tailPunct;
    const std::string core = split_trailing_punct(line, tailPunct);
    // 纯标点行（`。` 单独一个）不是快捷输入，交回上层按标点处理
    if (core.empty()) return out;
    out = cli_quick_input_core(core, phraseFilePath);
    if (out.handled && !tailPunct.empty()) {
        for (auto &f : out.fields) f += tailPunct;
    }
    return out;
}

}  // namespace pinyin_ime
