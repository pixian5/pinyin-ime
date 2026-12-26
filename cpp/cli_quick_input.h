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

// ─── v0.9.678：时间口语（`3点半` / `12点半` / `3点30` / `10点05分`）────────
// 与 `3:30` 同源：都交给 clock_time_chinese() 出读法，只是输入走中文「点」而不是冒号。
// 校验从严：小时 0-23、分钟 0-59，且拼回必须与原文一致（`03点30` 这类不认，避免改写）。
inline bool clock_spoken_lookup_v678(const std::string &core, std::string &out) {
    const size_t p = core.find("点");
    if (p == std::string::npos || p == 0) return false;
    const std::string hs = core.substr(0, p);
    if (hs.empty() || hs.size() > 2) return false;
    for (char c : hs)
        if (c < '0' || c > '9') return false;
    if (hs.size() == 2 && hs[0] == '0') return false;  // 03点 不认
    const int h = std::atoi(hs.c_str());
    if (h < 0 || h > 23) return false;
    std::string tail = core.substr(p + 3);  // 「点」3 字节
    int m = -1;
    if (tail == "半") {
        m = 30;
    } else if (tail == "整") {
        m = 0;  // `9点整` → 九点整（与 `9:00` 的读法一致）
    } else if (!tail.empty()) {
        bool hasFen = false;
        if (tail.size() > 3 && tail.compare(tail.size() - 3, 3, "分") == 0) {
            hasFen = true;
            tail = tail.substr(0, tail.size() - 3);
        }
        (void)hasFen;
        if (tail.empty() || tail.size() > 2) return false;
        for (char c : tail)
            if (c < '0' || c > '9') return false;
        m = std::atoi(tail.c_str());
        if (m < 0 || m > 59) return false;
        // 拼回校验：允许前导零（`10点05分` 是真实写法），但 `3点005` 已被长度挡住。
        // 只比「去前导零后的数字」，这样 `3点5` 与 `3点05` 都认、`3点50` 也认。
        std::string ts = tail;
        while (ts.size() > 1 && ts[0] == '0') ts = ts.substr(1);
        char buf[16];
        std::snprintf(buf, sizeof(buf), "%d", m);
        if (ts != buf) return false;
    } else {
        return false;  // 只有 `3点` 不处理（可能是正文）
    }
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

// v0.9.682：千分位 + 单位（`1,234.56km`）。`strip_thousands` 只认「整行纯数字」，
// 尾巴一旦带上单位字母就原地 return（thousands=false）；而 `unit_conversion` 收到带逗号的
// 数字又 parse 失败 —— 两头都不认，于是同内容不写逗号能换算（`1234.56km`→1234.56千米 = 1234560米）、
// 写了逗号反而整行透传。这里把尾部字母串切出来，头部复用 `strip_thousands`。
inline std::string strip_thousands_units(const std::string &line, bool &ok);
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

// v0.9.682：千分位 + 单位（`1,234.56km`）。`strip_thousands` 只认「整行纯数字」，
// 尾巴一旦带上单位字母就原地 return（thousands=false）；而 `unit_conversion` 收到带逗号的
// 数字又 parse 失败 —— 两头都不认，于是同内容不写逗号能换算（`1234.56km`→1234.56千米 = 1234560米）、
// 写了逗号反而整行透传。这里把尾部字母串切出来，头部复用 `strip_thousands`。
inline std::string strip_thousands_units(const std::string &line, bool &ok) {
    ok = false;
    if (line.find(',') == std::string::npos) return line;
    size_t cut = line.size();
    while (cut > 0 && std::isalpha(static_cast<unsigned char>(line[cut - 1]))) --cut;
    if (cut == line.size() || cut == 0) return line;  // 无单位 / 全是字母
    bool th = false;
    std::string plain = strip_thousands(line.substr(0, cut), th);
    if (!th) return line;
    ok = true;
    return plain + line.substr(cut);
}

// ─── v0.9.660：小数 ───────────────────────────────────────────────────
// `3.14` 此前 batch 空行、行模式「。14」（整数部分被解码器吃掉），`0.5` → 「。5」，
// `1.0` → 「1.0=1」。这里按搜狗口径读「三点一四 / 负三点五」，小数位逐位读。
inline bool decimal_lookup_v660(const std::string &line, std::string &out) {
    size_t i = 0;
    bool neg = false;
    if (i < line.size() && (line[i] == '-' || line[i] == '+')) {
        neg = (line[i] == '-');
        ++i;
    }
    size_t intStart = i;
    while (i < line.size() && line[i] >= '0' && line[i] <= '9') ++i;
    // v0.9.663：允许前导点（`.5`、`-.5`）—— 此前 `.5` 落进计算器输出 `.5=0.5`（垃圾形式）
    if (i >= line.size() || line[i] != '.') return false;
    std::string intPart = line.substr(intStart, i - intStart);
    ++i;
    size_t fracStart = i;
    while (i < line.size() && line[i] >= '0' && line[i] <= '9') ++i;
    if (i == fracStart || i != line.size()) return false;
    static const char *kLegal[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
    std::string s;
    if (intPart.empty()) {
        s = "零";  // `.5` → 零点五（整数段没写就是零，别让计算器先接走）
    } else {
        auto nums = number_candidates(intPart);
        if (nums.empty()) return false;
        s = nums[0];
    }
    s += "点";
    for (size_t k = fracStart; k < line.size(); ++k) s += kLegal[line[k] - '0'];
    out = (neg ? "负" : "") + s;
    return true;
}

// ─── v0.9.660：速度写法 ───────────────────────────────────────────────
// `100km/h` 此前输出「一百公里和」（数字+量词转换只吃了 `km`，剩下的 `/h` 交给解码器当拼音）、
// `100m/s` → 「模式」、`100kmh` → 「一百公里和」。这里把常见速度单位整体读出来。
inline bool speed_lookup_v660(const std::string &line, std::string &out) {
    size_t i = 0;
    while (i < line.size() && ((line[i] >= '0' && line[i] <= '9') || line[i] == '.')) ++i;
    if (i == 0 || i >= line.size()) return false;
    std::string num = line.substr(0, i);
    if (num.front() == '.' || num.back() == '.') return false;
    std::string unit = line.substr(i);
    if (unit == "km/h" || unit == "km/hour" || unit == "km/hr" || unit == "kmh") {
        out = num + "公里每小时";
        return true;
    }
    if (unit == "m/s") {
        out = num + "米每秒";
        return true;
    }
    return false;
}

// ─── v0.9.660：不是拼音的行不能交给解码器乱译 ─────────────────────────
// `abc123` → 「啊保持」、`No.3` → `[纠错]oN.3`、`@user` → `[纠错]u@ser`、
// `x=1` → 「新」、`C++`/`#1`/`5'10"` → 空行、`10:30pm` → 「排名」/「：30pm」。
// 判据只收「明确不是拼音」的：技术符号、或字母数字混排且字母不构成拼音。
// `woyao3gepingguo`（字母是拼音）不会被这条拦，仍然走数字+量词转换。
inline bool line_looks_non_pinyin_v660(const std::string &line) {
    bool hasDigit = false, hasLetter = false;
    for (char c : line) {
        if (c >= '0' && c <= '9') hasDigit = true;
        else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) hasLetter = true;
    }
    // 注意：撇号 `'` 不算技术符号 —— `xi'an`、`qi'an` 是标准拼音隔音符写法，
    // 误拦会让 55 例快照里两例从「西安/奇案」退回原样（v0.9.660 实测踩到）。
    for (char c : line) {
        if (c == '@' || c == '#' || c == '=' || c == '+' || c == '"') return true;
    }
    if (hasDigit && hasLetter) {
        std::string letters;
        for (char c : line) {
            if (c >= 'a' && c <= 'z') letters.push_back(c);
            else if (c >= 'A' && c <= 'Z') letters.push_back(static_cast<char>(c - 'A' + 'a'));
        }
        if (!pinyin_fully_segmentable(letters)) return true;
    }
    return false;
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
    // 4.9) v0.9.678：手机号（11 位、1 开头、纯数字）原样透传。
    // 实测 `13800138000` 被读成「一百三十八亿零一十三万八千 / 壹佰叁拾捌亿…」——
    // 用户填手机号却拿到一串亿级读数，明显不是想要的。11 位 1 开头在国内等价手机号，
    // 误判代价（少一个数字读法）远低于把号码读成天文数字。
    if (line.size() == 11 && line[0] == '1') {
        bool allDigits = true;
        for (char c : line)
            if (c < '0' || c > '9') {
                allDigits = false;
                break;
            }
        if (allDigits) {
            out.handled = true;
            out.fields.push_back(line);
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
    // 6.39) v0.9.672：全角百分号 `％`（U+FF05）按半角 `%` 处理。
    // 从文档/聊天里复制过来的「50％」「12.5％」以前整行原样透传（连提示都没有），
    // 与手敲 `50%` 得到「百分之五十」的体验完全不一致；中文环境里全角符号本来就是常见形态。
    // 只认行尾的全角百分号，行中的 `％`（`50％off`）不动，避免改写用户正文。
    std::string pctLine = line;
    if (pctLine.size() >= 3 && pctLine.compare(pctLine.size() - 3, 3, "％") == 0) {
        pctLine.replace(pctLine.size() - 3, 3, "%");
    }
    // 6.395) v0.9.675：千分号 ‰（`5‰` / `12.5‰` / `-0.5‰`）—— 与 `%` 同源符号，以前整行原样透传。
    {
        const std::string permille = permille_to_chinese(pctLine);
        if (!permille.empty()) {
            out.handled = true;
            out.fields.push_back(permille);
            return out;
        }
    }
    // 6.4) 百分号优先（`50%` 曾掉进计算器被算成 0）
    if (pctLine.size() >= 2 && pctLine.back() == '%') {
        // percent_to_chinese 只认尾部 p/P（`50p`）；这里把 % 换成 p 复用它，避免再写一份数字读法
        std::string pct = percent_to_chinese(pctLine.substr(0, pctLine.size() - 1) + "p");
        if (!pct.empty()) {
            out.handled = true;
            out.fields.push_back(std::move(pct));
            return out;
        }
    }
    // 6.41) v0.9.670：带负号 / 带千分位逗号的百分数（`-5%`、`-0.5%`、`1,500%`）。
    // 6.4 的 percent_to_chinese 只认「数字开头」，负号一律返回空串 —— 整行于是继续往下走，
    // 最后被分隔符/标点那条链处理：`-0.5%` 输出 `。5%`、`1,500%` 输出 `，500%`（数字被吞掉，
    // 只剩标点 + 尾巴，两条路径还各坏一种：`-5%` 行模式空行、batch 空）。跌幅（-0.5%）是真实
    // 高频输入，这里按「负 + 百分之…」读，与 `-5` → `负五` 口径一致；逗号按千分位去掉（`1,500%`
    // → 百分之一千五百），分组规不规整都归一到数字上，不再把数字丢掉当标点上屏。
    if (pctLine.size() >= 2 && pctLine.back() == '%') {
        std::string body = pctLine.substr(0, pctLine.size() - 1);
        bool neg = false;
        // v0.9.679：正号也要吃掉 —— `-5%` 能读「负百分之五」，而 `+5%`（涨幅）此前整行原样透传，
        // 同一族符号一半有读法一半没有。`+5%` 读「百分之五」（不加「正」，与 `+5` → 五 一致）。
        if (!body.empty() && (body[0] == '-' || body[0] == '+')) {
            neg = body[0] == '-';
            body.erase(0, 1);
        }
        std::string digits;
        int dots = 0;
        bool bodyOk = !body.empty();
        for (char c : body) {
            if (c >= '0' && c <= '9') {
                digits.push_back(c);
                continue;
            }
            if (c == ',') {  // 千分位分隔符：只允许夹在数字之间
                if (digits.empty()) { bodyOk = false; break; }
                continue;
            }
            if (c == '.') {
                if (++dots > 1) { bodyOk = false; break; }
                if (digits.empty()) digits = "0";  // `-.5%` 这类前导点
                digits.push_back('.');
                continue;
            }
            bodyOk = false;  // 出现别的字符：不是百分数，交回后面的链
            break;
        }
        if (bodyOk && !digits.empty() && digits.back() != '.') {
            const std::string pct = percent_to_chinese(digits + "p");
            if (!pct.empty()) {
                out.handled = true;
                out.fields.push_back(neg ? "负" + pct : pct);
                return out;
            }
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
            // 带小数的千分位（1,000.50）—— v0.9.679：以前只输出去掉逗号的裸数字 `1000.50`，
            // 既不是中文读法也不是原样，属半成品；而同样内容不写逗号（`1000.50`）能读「一千点五」。
            // 这里直接交给小数读法，与不写逗号的输入口径一致。
            if (plain.find('.') != std::string::npos) {
                std::string decOut;
                if (decimal_lookup_v660(plain, decOut)) {
                    out.handled = true;
                    out.fields.push_back(std::move(decOut));
                    return out;
                }
                out.handled = true;
                out.fields.push_back(plain);
                return out;
            }
        }
    }
    // 6.455) 千分位 + 单位（`1,234.56km` / `12,345.6kg`）—— v0.9.682
    // 半成品：同内容不写逗号（`1234.56km`→1234.56千米 = 1234560米）能换算，写了逗号反而整行透传。
    // 根因是两个函数各管一半：`strip_thousands` 要求整行纯数字、`unit_conversion` 不认逗号。
    // 这里先剥千分位逗号，再把剥好的串交给现成的单位换算，读法与 `1234.56km` 必然一致。
    {
        bool th = false;
        std::string plain = strip_thousands_units(line, th);
        if (th) {
            auto units = unit_conversion(plain);
            if (!units.empty()) {
                out.handled = true;
                out.fields = std::move(units);
                return out;
            }
        }
    }

    // 6.46) 小数（3.14 → 三点一四、-3.5 → 负三点五）—— 此前整数部分被解码器吃掉
    {
        std::string decimalOut;
        if (decimal_lookup_v660(line, decimalOut)) {
            out.handled = true;
            out.fields.push_back(std::move(decimalOut));
            return out;
        }
    }
    // 6.47) 速度（100km/h → 100公里每小时、100m/s → 100米每秒）
    {
        std::string speedOut;
        if (speed_lookup_v660(line, speedOut)) {
            out.handled = true;
            out.fields.push_back(std::move(speedOut));
            return out;
        }
    }
    // 6.44) v0.9.663：技术型数字（科学计数法 `1e3` / 进制前缀 `0x10` / 下划线 `1_000`）原样透传
    // 此前 `1e3` 被解码成「俄」、`0x10` 被算成 0、`1_000` 与 `2E5` 整行空白。
    if (looks_like_tech_number_v663(line)) {
        out.handled = true;
        out.fields.push_back(line);
        return out;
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
    // 6.52) v0.9.693：两位年份三段日期（`26/12/26` → 2026年12月26日）。
    // 4 位年份走上面 6.5，两位年份以前落到算式首列 `0.083333`（日期只在第二候选）。
    // 判据来自 short_year_date_v693()（与备选、boost 算式提前退出同一份），
    // 且必须挡在下面的计算器分支前 —— 否则 `--top1` 拿到的是小数。
    {
        std::string shortDate;
        if (short_year_date_v693(line, shortDate)) {
            out.handled = true;
            out.fields.push_back(std::move(shortDate));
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
    // 6.61) v0.9.678：时间口语 `3点半` / `3点30` / `12点半` / `10点05分`。
    // `3:30` 自 v0.9.657 能读「三点半」，但用户手敲的「点半」写法全族原样透传 ——
    // 约时间时最常敲的就是这种。只认「数字 + 点 + (半|1~2 位数字 + 可选「分」)」。
    {
        std::string spoken;
        if (clock_spoken_lookup_v678(line, spoken)) {
            out.handled = true;
            out.fields.push_back(std::move(spoken));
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
    // 6.75) v0.9.661：`(3)`、`(3.5)` —— 括号里只有一个数不是算式，此前括号被吃掉只剩 `3`
    if (line.size() >= 3 && line.front() == '(' && line.back() == ')') {
        bool innerOk = true, sawDot = false;
        for (size_t i = 1; i + 1 < line.size(); ++i) {
            char c = line[i];
            if (c >= '0' && c <= '9') continue;
            if (c == '.' && !sawDot) { sawDot = true; continue; }
            innerOk = false;
            break;
        }
        if (innerOk) {
            out.handled = true;
            out.fields.push_back(line);
            return out;
        }
    }
    // 7) 计算器（1+1= → 1+1=2）
    // v0.9.660：带前导 + 的号码（+86）不是算式 —— 此前输出 `+86=86`，交给末尾原样透传
    if (is_calculator_input(line) && !(line.size() >= 2 && line[0] == '+')) {
        std::string calcResult = calculator_eval(line);
        // v0.9.659：结果与输入相同说明「什么也没算出来」，此时输出 `输入=输入` 是垃圾
        if (!calcResult.empty() && calcResult != line) {
            out.handled = true;
            out.fields.push_back(line + "=" + calcResult);
            return out;
        }
        // v0.9.665：除以零此前「算不出来」继续往下走，最后被解码器输出成孤零零的 `0`
        // （`1/0` → `0`、`5/0` → `0`、`1/0.0` → `[分词] 1'/'0'.'0`）—— 全是误导。
        // 这里原样透传用户输入：不改写、不编造结果，用户一眼看出「这式子没算」。
        if (calculator_divides_by_zero(line)) {
            out.handled = true;
            out.fields.push_back(line);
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
    // 9.5) v0.9.675：中文数量单位（1万 / 10万 / 3万元 / 1.5万元 / 2千万 / 1234块钱）
    // 含汉字的行以前统一走「原样透传」，于是「用户敲 1万 不如敲 10000」。
    // 只认「数字 + 万/亿/千/百/千万/百万 + 可选 元/钱」这一族，其余含汉字行照旧透传。
    {
        std::string unitAmount;
        if (chinese_unit_amount_v675(line, unitAmount)) {
            out.handled = true;
            out.fields.push_back(unitAmount);
            return out;
        }
    }
    // 9.6) v0.9.677：口语金额（`10块` / `1块5` / `1块05` / `3块8毛` / `1块半` / `8毛`）
    // `1234块钱` 自 0.9.675 能读，单字「块/毛/角」全族却还在透传 —— 口语里反而更常敲。
    {
        std::string money;
        if (colloquial_money_v677(line, money)) {
            out.handled = true;
            out.fields.push_back(money);
            return out;
        }
    }
    // 9.65) v0.9.677：数量单位省略末位（`3千5` → 三千五 / `1万5` → 一万五）
    {
        std::string ell;
        if (unit_ellipsis_v677(line, ell)) {
            out.handled = true;
            out.fields.push_back(ell);
            return out;
        }
    }
    // 9.7) v0.9.679：成数与折扣（`3成` → 三成、`2折` → 二折）。
    // 电商/生活里「打几折」「涨几成」是高频写法，此前整行原样透传；`八折` 这类汉字写法
    // 本就无需处理，照旧透传。
    {
        std::string cn;
        if (cheng_zhe_v679(line, cn)) {
            out.handled = true;
            out.fields.push_back(std::move(cn));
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
    // 18.5) v0.9.671 / 672 / 678：整行只由数字 / 逗号 / 点 / 冒号 / 波浪号组成，却没有任何分支认它 —— 原样透传。
    // 典型 `1,2345`（千分位多打一位）、`1,,2`、`1.2,3`、`1:2`（比分）、`25:00`（时刻笔误）：
    // 以前落到下层的「分隔符 → 标点」处理，行模式输出 `，2345` / `：2`（数字整段被当标点吞掉）、
    // batch 空行，两条路径还不一致。这类行没有「读成中文」的确定答案（`1.2.3` 已是同口径原样透传），
    // 送回原样最安全；合法的 `12:34`、`9:00` 早在时钟分支被接走，不受影响。
    if (!out.handled) {
        bool onlyDigitsPunct = !line.empty();
        for (char c : line) {
            if (!((c >= '0' && c <= '9') || c == ',' || c == '.' || c == ':' || c == '~')) {
                onlyDigitsPunct = false;
                break;
            }
        }
        if (onlyDigitsPunct) {
            out.handled = true;
            out.fields.push_back(line);
        }
    }
    // 18.55) v0.9.673：带百分号的算式残渣（`1/2%`、`2/3%`）—— 计算器不认 `%`，百分号分支不认 `/`，
    // 两条分支都判定失败，最后只剩空行（输入被静默丢弃，用户以为输入法没反应）。
    // 只收「含 `%` 且每个字符都在 `0-9 , . : / %` 里」的行：不碰纯算式（`1/2` → 0.5、
    // `1/2/3` → 0.166667 由计算器分支接走），也不碰任何含字母/汉字的行。
    if (!out.handled && line.find('%') != std::string::npos) {
        bool pctExprOnly = !line.empty();
        for (char c : line) {
            if (!((c >= '0' && c <= '9') || c == ',' || c == '.' || c == ':' || c == '/' || c == '%')) {
                pctExprOnly = false;
                break;
            }
        }
        if (pctExprOnly) {
            out.handled = true;
            out.fields.push_back(line);
        }
    }
    // 19) 含中文的行原样透传：解码器只认拼音，此前这类行会输出空行（输入被静默丢弃）
    if (!out.handled && (line_has_cjk(line) || line_has_non_ascii(line) ||
                         line_looks_non_pinyin_v660(line))) {
        out.handled = true;
        out.fields.push_back(line);
    }
    return out;
}

// ─── v0.9.674：全角数字族归一 ─────────────────────────────────────────
// 用户从 PDF / 网页 / 聊天里复制来的 `５０％`、`１２３４`、`１，２３４` 以前整行原样透传（零智能），
// 而同样的半角写法都有中文读法 —— 这类行没有任何「保留原样更对」的理由。
// 只归一「整行恰好都是全角数字/全角逗号/全角点/全角百分号/全角负号」的行：
// 含任何汉字、字母、或半角字符混排一律不动（混排时 3 字节对齐也会断，直接放弃最保守）。
// ─── v0.9.676：全角数字 + 汉字数量单位（`１万` / `１２３４块钱` / `１．５万元`）──
// v0.9.674 的全角归一遇到汉字就整行放弃，于是「从 PDF 复制的 `１２３４块钱`」零智能；
// 而写成半角 `1234块钱` 有读法（v0.9.675 起的 9.5 分支）。这里补上「数量单位汉字」这族：
// 只放行 万/亿/千/百/元/块/钱，其余汉字（个、公、里…）照旧放弃，绝不改写用户正文。
// v0.9.686：全角人民币符号 `￥`(U+FFE5) → 半角 `¥`(U+00A5)。
//
// 缺陷：`¥100` 出 `¥100.00`，而 `￥100` 原样透传 —— 两个字符视觉几乎一样，
// 中文输入法打出来的**恰好是全角 U+FFE5**，于是最常用的写法反而零智能。
// 归一是无条件的（不看整行结构）：只替换这一个字符，其余字节原样，
// 归一后必然走与 `¥100` 完全相同的那条既有分支，输出不会出现新格式。
inline std::string normalize_yen_sign_v686(const std::string &in) {
    static const char kFull[] = "\xEF\xBF\xA5";  // U+FFE5 ￥
    static const char kHalf[] = "\xC2\xA5";       // U+00A5 ¥
    std::string out;
    out.reserve(in.size());
    for (size_t i = 0; i < in.size();) {
        if (in.compare(i, 3, kFull) == 0) { out += kHalf; i += 3; }
        else out.push_back(in[i++]);
    }
    return out;
}

// ─── v0.9.688：`¥100元` / `¥1,234.5元` / `¥100块` 剥符号 ─────────────────
// 缺陷：`100元` → `壹佰元`、`100块钱` → `一百块钱`、`1,234.5元` → `壹仟贰佰叁拾肆元伍角`
// 都能读，但**加上人民币符号就整行透传**（`¥100元`、`¥1,234.5元`、`¥100块`、`¥0.5元`、
// `¥100万元`、`¥100亿元` 全都不认）。而「符号 + 金额 + 元」恰恰是最常见的金额写法之一
// （表格、合同、聊天里几乎都这么写）。
// 人民币符号在这里是**冗余信息**：后面那个「元/块/钱」已经表明是人民币，剥掉符号一个字节
// 的信息都不丢，剥完正好走既有的金额分支（不改那条分支一行）。
// 只处理「整行恰好 = ¥ + 金额 + 元/块/钱」这一种形态：
//   · `¥100`（无单位）不动 → 仍出 `¥100.00`（既有已验证写法）；
//   · `¥元` / `¥abc` / `¥100abc` 不动（金额必须至少一位数字且后面紧跟单位）；
//   · `$` / `€` / `£` **不剥**：`$100元` 里符号与「元」自相矛盾，剥了会把币种读丢，
//     宁可透传（与本项目对 `HK$100` 的既有策略一致 —— 币种信息不能悄悄改）。
inline std::string strip_yuan_symbol_v688(const std::string &in) {
    static const std::string kYen = "\xC2\xA5";  // ¥（v0.9.686 已把全角 ￥ 归一到这里）
    if (in.size() <= kYen.size() || in.compare(0, kYen.size(), kYen) != 0) return in;
    size_t i = kYen.size();
    size_t digits = 0;
    while (i < in.size()) {
        const char c = in[i];
        if (c >= '0' && c <= '9') { ++i; ++digits; continue; }
        if (c == ',' || c == '.') { ++i; continue; }
        break;
    }
    if (digits == 0) return in;  // ¥元 / ¥abc：金额位没有数字，不动
    // 「万元 / 亿元」放最前：循环按顺序试，长的必须先试，否则 `¥100万元` 会在 `元` 处失配
    static const char *kUnits[] = {"万元", "亿元", "元", "块", "钱"};
    for (const char *u : kUnits) {
        const std::string us(u);
        // 单位必须**吃掉到行尾**（`¥100元整` 这类带尾巴的先不动，留给后续版本）
        if (i + us.size() == in.size() && in.compare(i, us.size(), us) == 0)
            return in.substr(kYen.size());
    }
    return in;
}

// ─── v0.9.690：票据金额 `100元整` / `100块整` / `¥100元整` ─────────────────
// 缺陷：`100元` → `壹佰元`、`100块` → `一百块` 都能读，但**票据写法加个「整」就整行透传**
// （`100元整`、`1000元整`、`100块整`、`¥100元整` 全都不认）。而「元整」正是发票、收据、
// 合同大写金额的标准结尾 —— 用户从票据上抄数字进来，恰恰都是带「整」的。
// 修法：只剥末尾那个「整」，读法与你已经验证过的 `100元`/`100块` 完全一致，读出来再把
// 「整」拼回去（与行尾标点的处理同构：剥掉 → 读 → 拼回）。
// 只在「整」前面是 `元`/`块` 且更前面至少有一位 ASCII 数字时才剥：
//   · `壹佰元整`（已经是中文）不剥 —— 没有数字，透传；
//   · `元整`（没有金额）不剥；
//   · `100元整abc` / `100元 整`（有空格）不剥。
inline bool split_zheng_suffix_v690(const std::string &in, std::string &core) {
    static const char kZheng[] = "整";  // 3 字节
    if (in.size() < 7) return false;    // 最少 `1元整` = 1 + 3 + 3
    if (in.compare(in.size() - 3, 3, kZheng) != 0) return false;
    const std::string head = in.substr(0, in.size() - 3);
    // v0.9.691：`100元人民币整` —— 「整」前面挂的是「人民币」而不是「元」，
    // 也要能剥（剥完由 v0.9.691 的 strip_rmb_marker 再去掉「人民币」）。
    static const char *kUnits[] = {"元", "块", "人民币", "RMB", "CNY", "rmb", "cny"};
    for (const char *u : kUnits) {
        const std::string us(u);
        if (head.size() <= us.size()) continue;
        if (head.compare(head.size() - us.size(), us.size(), us) != 0) continue;
        bool hasDigit = false;
        for (char c : head)
            if (c >= '0' && c <= '9') { hasDigit = true; break; }
        if (!hasDigit) continue;  // `壹佰元整` / `元整`：没有数字，不接管
        core.assign(head);
        return true;
    }
    return false;
}

// ─── v0.9.691：人民币标记冗余（`100元人民币` / `人民币100元` / `RMB100元`）────────
// 缺陷：`100元` → `壹佰元` 能读，但把币种说清楚就整行透传：
//   · 后缀 —— `100元人民币`、`1000元人民币`、`100块人民币`、`100块钱人民币`、
//     `1万元人民币`、`¥100元人民币`；
//   · 前缀 —— `人民币100元`、`人民币1,234.5元`、`人民币1万元`；
//   · 币种码 —— `RMB100元`、`CNY100元`、`rmb100元`（而 `RMB100` 从 v0.9.686 起已经能读）。
// 而「元/块/钱」本身就是人民币单位，「人民币」这三个字是**冗余强调**（填表单、写合同、
// 报价单时常见的写法）—— 剥掉不影响金额语义，读法与 `100元` 完全一致。
// 只在「剥完仍然是一个完整金额」时才剥（要求剩下那截末尾是 元/块/钱、且里面有 ASCII 数字）：
//   · `RMB100` 不剥 —— 不带动中文单位，交给 v0.9.686 的币种后缀转换（`壹佰元`），
//     这里剥了会退化成 `一百`，反而丢币种；
//   · `人民币` / `RMB` 单独、`100人民币`（无单位）、`100美元人民币` 一律不接管。
inline bool strip_rmb_marker_v691(const std::string &in, std::string &out) {
    static const char kRmb[] = "人民币";  // 9 字节
    static const char kYuan[] = "元";
    static const char kKuai[] = "块";
    static const char kQian[] = "钱";
    static const char *kUnits[] = {"元", "块", "钱"};
    auto has_digit = [](const std::string &s) {
        for (char c : s)
            if (c >= '0' && c <= '9') return true;
        return false;
    };
    // 外币单位黑名单：`100美元人民币` 里那个「元」是**美元**的元，剥掉「人民币」会得到
    // `100美元` —— 语义自相矛盾（既说美元又说人民币）。凡以这些结尾的一律不接管。
    static const char *kForeign[] = {"美元", "欧元", "日元", "港元", "韩元", "英镑",
                                     "卢布", "法郎", "加元", "澳元", "台币", "港币"};
    auto ends_with_unit = [](const std::string &s) {
        for (const char *f : kForeign) {
            const std::string fs(f);
            if (s.size() >= fs.size() && s.compare(s.size() - fs.size(), fs.size(), fs) == 0) return false;
        }
        for (const char *u : kUnits) {
            const std::string us(u);
            if (s.size() > us.size() && s.compare(s.size() - us.size(), us.size(), us) == 0) return true;
        }
        return false;
    };
    const std::string kRmbStr(kRmb);
    // ① 后缀「人民币」：`100元人民币` → `100元`
    if (in.size() > kRmbStr.size() && in.compare(in.size() - kRmbStr.size(), kRmbStr.size(), kRmbStr) == 0) {
        const std::string head = in.substr(0, in.size() - kRmbStr.size());
        if (ends_with_unit(head) && has_digit(head)) {
            out.assign(head);
            return true;
        }
    }
    // ② 前缀「人民币」：`人民币100元` → `100元`
    if (in.size() > kRmbStr.size() && in.compare(0, kRmbStr.size(), kRmbStr) == 0) {
        const std::string rest = in.substr(kRmbStr.size());
        if (ends_with_unit(rest) && has_digit(rest)) {
            out.assign(rest);
            return true;
        }
    }
    // ③ 前缀币种码 RMB / CNY：`RMB100元` → `100元`（注意 `RMB100` 不剥，留给币种后缀转换）
    static const char *kCodes[] = {"RMB", "CNY"};
    for (const char *c : kCodes) {
        const std::string cs(c);
        if (in.size() <= cs.size()) continue;
        bool pre = true;
        for (size_t i = 0; i < cs.size(); ++i) {
            const char a = in[i], b = cs[i];
            const char la = (a >= 'a' && a <= 'z') ? static_cast<char>(a - 32) : a;
            if (la != b) { pre = false; break; }
        }
        if (!pre) continue;
        const std::string rest = in.substr(cs.size());
        if (ends_with_unit(rest) && has_digit(rest)) {
            out.assign(rest);
            return true;
        }
    }
    // ④ 后缀币种码：`100元RMB` → `100元`
    for (const char *c : kCodes) {
        const std::string cs(c);
        if (in.size() <= cs.size()) continue;
        const size_t at = in.size() - cs.size();
        bool suf = true;
        for (size_t i = 0; i < cs.size(); ++i) {
            const char a = in[at + i], b = cs[i];
            const char la = (a >= 'a' && a <= 'z') ? static_cast<char>(a - 32) : a;
            if (la != b) { suf = false; break; }
        }
        if (!suf) continue;
        const std::string head = in.substr(0, at);
        if (ends_with_unit(head) && has_digit(head)) {
            out.assign(head);
            return true;
        }
    }
    return false;
}

inline bool normalize_fullwidth_amount_v676(const std::string &in, std::string &out) {
    out.clear();
    if (in.empty()) return false;
    static const char *kUnits[] = {"万", "亿", "千", "百", "元", "块", "钱"};
    bool hasUnit = false;
    for (size_t i = 0; i < in.size();) {
        if (static_cast<unsigned char>(in[i]) == 0xEF && i + 2 < in.size() &&
            static_cast<unsigned char>(in[i + 1]) == 0xBC) {
            const unsigned char b2 = static_cast<unsigned char>(in[i + 2]);
            if (b2 >= 0x90 && b2 <= 0x99) {  // ０-９
                out.push_back(static_cast<char>('0' + (b2 - 0x90)));
                i += 3;
                continue;
            }
            switch (b2) {
                case 0x8C: out.push_back(','); break;  // ，
                case 0x8E: out.push_back('.'); break;  // ．
                case 0x85: out.push_back('%'); break;  // ％
                case 0x8D: out.push_back('-'); break;  // －
                // v0.9.687：全角运算符补齐。既有实现只认 － × ÷（＋ 与 ／ 整行透传），
                // 同一套全角符号三个认、两个不认 —— 而 ＋ 与 ／ 恰恰是用户最常敲的两个
                // （`1＋2` 算不出来、`12／25` 连日期都不给）。
                case 0x8B: out.push_back('+'); break;  // ＋U+FF0B
                case 0x8F: out.push_back('/'); break;  // ／U+FF0F
                default: return false;
            }
            i += 3;
            continue;
        }
        const char c = in[i];
        if ((c >= '0' && c <= '9') || c == ',' || c == '.' || c == '%' || c == '-' ||
            c == '+' || c == '/') {  // v0.9.687：＋ ／ 归一后要能整行通过
            out.push_back(c);
            ++i;
            continue;
        }
        bool unitHit = false;
        for (const char *u : kUnits) {
            const std::string us(u);
            if (in.compare(i, us.size(), us) == 0) {
                out += us;
                i += us.size();
                hasUnit = true;
                unitHit = true;
                break;
            }
        }
        if (unitHit) continue;
        return false;  // 表外字符（个/公/里/字母…）：不归一
    }
    return hasUnit && !out.empty();
}

inline bool normalize_fullwidth_numeric_v674(const std::string &in, std::string &out) {
    out.clear();
    if (in.empty()) return false;
    // 逐字符扫描：全角 3 字节字符按表映射，半角数字/符号直接放行（支持 `５０%` 这种混排），
    // 遇到表外的字符（汉字、字母、全角冒号…）立刻放弃 —— 绝不改写用户正文。
    for (size_t i = 0; i < in.size();) {
        if (static_cast<unsigned char>(in[i]) == 0xEF && i + 2 < in.size() + 0 &&
            static_cast<unsigned char>(in[i + 1]) == 0xBC) {
            const unsigned char b2 = static_cast<unsigned char>(in[i + 2]);
            if (b2 >= 0x90 && b2 <= 0x99) {  // ０-９
                out.push_back(static_cast<char>('0' + (b2 - 0x90)));
                i += 3;
                continue;
            }
            switch (b2) {
                case 0x8C: out.push_back(','); break;  // ，U+FF0C
                case 0x8E: out.push_back('.'); break;  // ．U+FF0E
                case 0x85: out.push_back('%'); break;  // ％U+FF05
                case 0x8D: out.push_back('-'); break;  // －U+FF0D
                case 0x8B: out.push_back('+'); break;  // ＋U+FF0B（v0.9.687）
                case 0x8F: out.push_back('/'); break;  // ／U+FF0F（v0.9.687）
                default: return false;                 // 其他全角字符（含冒号）：不归一
            }
            i += 3;
            continue;
        }
        const char c = in[i];
        if ((c >= '0' && c <= '9') || c == ',' || c == '.' || c == '%' || c == '-' ||
            c == '+' || c == '/') {  // v0.9.687：＋ ／ 归一后要能整行通过
            out.push_back(c);
            ++i;
            continue;
        }
        return false;
    }
    return !out.empty();
}

// ─── v0.9.692：×÷ 与全角运算符 / 括号混排的算式 ────────────────────────────
// 缺陷：`1＋2` 能算（v0.9.687 把 ＋／ 补进了全角归一的字符表），但一旦混进中文输入法
// 打出来的 ×（U+00D7）或 ÷（U+00F7），整行归一就整体放弃 —— `2×3＋1`、`3÷2`、
// `（1＋2）`、`（10－3）` 全透传。而「敲 * 出 ×、敲 + 出 ＋」正是中文输入法的默认行为，
// 所以 `2×3＋1` 就是用户真会敲出来的形态。
// 根因：v0.9.674 的全角归一是「整行都在表内才归一」的全有全无语义；×÷ 是 2 字节
// （C3 97 / C3 B7），不在那张 3 字节全角表里，遇到就 return false，连带 ＋／也没归一。
// 修法：独立一层「字符级归一 + 只当归一后确实是算式才采用」——
//   ① 全角运算符 / 括号 / 数字映射为半角，× ÷ **原样保留**（is_calculator_input 认它们）；
//   ② 归一结果必须通过 is_calculator_input 才替换 src，否则保持原文。
//   这样绝不会改写用户正文（`（1,2）`、`（12）`、`1＋2×` 判不出算式就原地不动），
//   而真正的算式一律走既有 calculator 分支（那一支一行没改）。
// v0.9.692：算式里必须真的有运算符。括号与数字不算 —— `（12）` 归一成 `(12)` 会通过
// is_calculator_input（它把括号也算 op），但算法算不出东西，最终把用户输入改写成半角。
inline bool has_real_operator_v692(const std::string &s) {
    for (size_t i = 0; i < s.size(); ++i) {
        const char c = s[i];
        if (c == '+' || c == '-' || c == '*' || c == '/' || c == '%' || c == '^') return true;
        if (static_cast<unsigned char>(c) == 0xC3 && i + 1 < s.size()) {
            const unsigned char b2 = static_cast<unsigned char>(s[i + 1]);
            if (b2 == 0x97 || b2 == 0xB7) return true;  // × ÷
        }
    }
    return false;
}

inline bool normalize_fullwidth_ops_v692(const std::string &in, std::string &out) {
    out.clear();
    bool changed = false;
    for (size_t i = 0; i < in.size();) {
        if (static_cast<unsigned char>(in[i]) == 0xC3 && i + 1 < in.size()) {
            const unsigned char b2 = static_cast<unsigned char>(in[i + 1]);
            if (b2 == 0x97 || b2 == 0xB7) {  // × ÷ 原样保留
                out.push_back(in[i]);
                out.push_back(in[i + 1]);
                i += 2;
                continue;
            }
        }
        if (static_cast<unsigned char>(in[i]) == 0xEF && i + 2 < in.size() &&
            static_cast<unsigned char>(in[i + 1]) == 0xBC) {
            const unsigned char b2 = static_cast<unsigned char>(in[i + 2]);
            if (b2 >= 0x90 && b2 <= 0x99) {  // ０-９
                out.push_back(static_cast<char>('0' + (b2 - 0x90)));
                changed = true;
                i += 3;
                continue;
            }
            char m = 0;
            switch (b2) {
                case 0x88: m = '('; break;  // （U+FF08
                case 0x89: m = ')'; break;  // ）U+FF09
                case 0x8B: m = '+'; break;  // ＋U+FF0B
                case 0x8D: m = '-'; break;  // －U+FF0D
                case 0x8F: m = '/'; break;  // ／U+FF0F
                case 0x85: m = '%'; break;  // ％U+FF05
                case 0x8E: m = '.'; break;  // ．U+FF0E
                default: break;
            }
            if (m) {
                out.push_back(m);
                changed = true;
                i += 3;
                continue;
            }
            out.append(in, i, 3);  // 其他全角字符原样保留（是否算式由调用方判定）
            i += 3;
            continue;
        }
        out.push_back(in[i]);
        ++i;
    }
    return changed;
}

// ─── 对外入口：剥尾标点 → 判定核心 → 把标点拼回每个结果 ───────────────
inline CliQuickInput cli_quick_input(const std::string &line, const std::string &phraseFilePath) {
    CliQuickInput out;
    if (line.empty()) return out;
    std::string tailPunct;
    std::string src = line;
    // v0.9.674：整行全角数字族先归一为半角，再走同一条判定链（输出都是中文，不会改写用户符号）
    // v0.9.676：先试「全角数字 + 数量单位汉字」（`１２３４块钱`），再试纯数字族
    // v0.9.694：全角数字族 + 行尾中文标点。两个归一函数都是「整行都在表内才归一」的
    // 全有全无语义，而行尾 `。`（U+3002）是 3 字节、不在那张表里 —— 扫到就整行放弃，
    // 于是同一个数字族「带半角句号能读、带中文句号原样透传」（实测：`1+2。`→`1+2=3。`
    // 而 `1＋2。`→透传；`123。`→一百二十三。 而 `１２３。`→透传；
    // `1234块钱。` 而 `１２３４块钱。`、`50％。` 而 `５０％。`、`26/12/26。` 而 `26／12／26。`
    // 全是同一个病）。而中文句号恰恰是中文输入法打完数字最常跟的字符。
    // 做法与 v0.9.690 剥「整」同构：**先把行尾标点剥下来 → 归一正文 → 再把标点拼回**。
    // 只在「正文确实归一成功」时采用；正文归一一律失败就保持原行，绝不改写用户正文。
    std::string fw;
    bool fwOk = normalize_fullwidth_amount_v676(line, fw) ||
                normalize_fullwidth_numeric_v674(line, fw);
    if (!fwOk) {
        std::string punctTail;
        const std::string punctBody = split_trailing_punct(line, punctTail);
        if (!punctTail.empty() && !punctBody.empty()) {
            std::string bodyFw;
            if (normalize_fullwidth_amount_v676(punctBody, bodyFw) ||
                normalize_fullwidth_numeric_v674(punctBody, bodyFw)) {
                fw = bodyFw + punctTail;
                fwOk = true;
            }
        }
    }
    if (fwOk) src = fw;
    // v0.9.692：× ÷ 与全角运算符 / 括号混排（`2×3＋1`、`（1＋2）`）。
    // 只当归一之后确实是算式才采用 —— 判不出就保持原文，绝不改写用户正文。
    // 判据要两条：①是算式形态；②**必须含真正的运算符**（+ - * / % ^ × ÷）。
    // 只有括号与数字（`（12）`、`（1）`）不算 —— 否则会把整行归一成 `(12)` 却算不出，
    // 最终把用户的全角输入改写成半角（实测踩过）。
    std::string ops;
    if (normalize_fullwidth_ops_v692(src, ops) && has_real_operator_v692(ops) &&
        is_calculator_input(ops)) {
        // 第三道也是最硬的门：必须**真的算得出结果**才采用归一结果。
        // 否则 `1＋2×` 这种「形态像算式但求值失败」的行会被半角化成 `1+2×` 再吐出去，
        // 等于改写用户输入（实测撞到）。
        const std::string r = calculator_eval(ops);
        if (!r.empty() && r != ops) src = ops;
    }
    // v0.9.686：全角 ￥ 先归一为半角 ¥（无条件，只换这一个字符）
    src = normalize_yen_sign_v686(src);
    // v0.9.688：`¥100元` 剥掉冗余的人民币符号，走既有「数字+元」分支（不改那条分支）
    src = strip_yuan_symbol_v688(src);
    std::string core = split_trailing_punct(src, tailPunct);
    // 纯标点行（`。` 单独一个）不是快捷输入，交回上层按标点处理
    if (core.empty()) return out;
    // v0.9.690：票据写法 `100元整` —— 先剥「整」，剥完可能还要剥 ¥ 符号（`¥100元整`），
    // 读出来再把「整」拼回（与行尾标点同构：剥掉 → 读 → 拼回）。
    std::string zhengCore;
    const bool hasZheng = split_zheng_suffix_v690(core, zhengCore);
    if (hasZheng) core = zhengCore;
    // v0.9.691：`¥100元人民币` 这种「符号 + 金额 + 单位 + 人民币」三种冗余叠在一起，
    // 顺序必须是 整 → 人民币 → ¥（剥完一层才露出一层的形态），反过来谁都认不出。
    std::string rmbCore;
    if (strip_rmb_marker_v691(core, rmbCore)) core = rmbCore;
    core = strip_yuan_symbol_v688(core);
    out = cli_quick_input_core(core, phraseFilePath);
    if (out.handled && hasZheng) {
        for (auto &f : out.fields) f += "整";
    }
    // v0.9.683：只给算式类结果追加另一种读法（日期 / 范围），首列一字不动。
    if (out.handled && !out.fields.empty()) {
        // 门禁用「输入本身是不是算式形态」：算式分支的输出来路有三种
        // （`12/25=0.48` 带原样前缀、`3/4`→`0.75` 裸小数、`10-20`→`-10` 裸负数），
        // 按输出形态匹配会漏掉后两种。
        if (is_calculator_input(core)) {
            std::string alt = alt_reading_v683(core);
            if (!alt.empty() && alt != out.fields.front()) out.fields.push_back(alt);
        }
    }
    if (out.handled && !tailPunct.empty()) {
        for (auto &f : out.fields) f += tailPunct;
    }
    return out;
}

}  // namespace pinyin_ime
