// 快速输入基础模块 —— quick_input.h 的片段（v0.9.178 拆出）。
// 注意：本文件不是独立头文件，必须在 quick_input.h 的 namespace pinyin_ime 内 include；
// 拆分只为缩小 quick_input.h 体积、明确模块归属，不改变任何调用方代码。

// ── v 模式符号表 ──────────────────────────────────────────────
struct SymbolGroup {
    std::string key;         // 触发键（"1".."9","d","f" 等）
    std::string label;        // 显示标签
    std::vector<std::string> symbols;
};

inline const std::vector<SymbolGroup> &symbol_groups() {
    static const std::vector<SymbolGroup> groups = {
        {"1", "圈码", {"①","②","③","④","⑤","⑥","⑦","⑧","⑨","⑩",
                       "⑪","⑫","⑬","⑭","⑮","⑯","⑰","⑱","⑲","⑳"}},
        {"2", "星号", {"★","☆","♀","♂","○","●","◇","◆","□","■",
                       "△","▲","▽","▼","⊕","⊗","⊙","◎","※","✦"}},
        {"3", "箭头", {"→","←","↑","↓","↔","↕","⇒","⇐","⇑","⇓",
                       "↗","↘","↖","↙","↦","↪","↩","⇄","⇆","⇵"}},
        {"4", "数学", {"±","×","÷","≈","≠","≤","≥","∞","√","∑",
                       "∏","∫","∂","∇","∝","∈","∉","∪","∩","∀"}},
        {"5", "希腊", {"α","β","γ","δ","ε","ζ","η","θ","ι","κ",
                       "λ","μ","ν","ξ","π","ρ","σ","τ","φ","ψ",
                       "ω","Γ","Δ","Θ","Λ","Ξ","Π","Σ","Φ","Ψ"}},
        {"6", "罗马", {"Ⅰ","Ⅱ","Ⅲ","Ⅳ","Ⅴ","Ⅵ","Ⅶ","Ⅷ","Ⅸ","Ⅹ",
                       "Ⅺ","Ⅻ","ⅰ","ⅱ","ⅲ","ⅳ","ⅴ","ⅵ","ⅵ","ⅸ",
                       "ⅹ","ⅺ","ⅻ","ⅼ","ⅽ","ⅾ","ⅿ","ↀ","ↁ","ↂ"}},
        {"7", "单位", {"℃","℉","￥","‰","§","№","○","◎","●","◇",
                       "◆","□","■","△","▲","▽","▼","¢","£","€"}},
        {"8", "括号", {"「","」","『","』","【","】","〈","〉","《","》",
                       "〔","〕","〖","〗","〘","〙","〚","〛","﹁","﹂"}},
        {"9", "点线", {"·","•","…","—","–","‖","│","┃","┌","┐",
                       "└","┘","├","┤","┬","┴","┼","═","║","╔"}},
        {"d", "日期", {"年","月","日","时","分","秒","周","星期","季度","号"}},
        {"f", "分数", {"½","⅓","⅔","¼","¾","⅕","⅖","⅗","⅘","⅙",
                       "⅚","⅛","⅜","⅝","⅞","¹","²","³","⁴","ₐ"}},
        {"a", "拼音", {"ā","á","ǎ","à","ē","é","ě","è","ī","í",
                        "ǐ","ì","ō","ó","ǒ","ò","ū","ú","ǔ","ù",
                        "ǖ","ǘ","ǚ","ǜ","ê","ń","ň","ǹ","m̄","m̀"}},
        {"b", "方括", {"【","】","〖","〗","〘","〙","〚","〛","〔","〕",
                        "〝","〞","‹","›","«","»","《","》","〈","〉",
                        "﹛","﹜","﹝","﹞","｛","｝","［","］","﹃","﹄"}},
        {"c", "棋牌", {"♠","♥","♦","♣","♤","♡","♢","♧","🂡","🂢",
                        "🂣","🂤","🂥","🂦","🂧","🂨","🂩","🂪","🂫","🀀",
                        "🀁","🀂","🀃","🀄","🀅","🀆","🀇","🀈","🀉","🀊"}},
        {"e", "自然", {"☀","☁","☂","☃","☄","★","☆","☎","☑","☒",
                        "✓","✗","✦","✧","✩","✪","✫","✬","✭","✮",
                        "✯","✰","✱","✲","✳","✴","✵","✶","✷","✸"}},
        {"g", "几何", {"△","▲","▽","▼","◇","◆","○","●","□","■",
                        "◐","◑","◒","◓","◔","◕","◖","◗","◯","◮",
                        "⬠","⬡","⬢","⬣","⬤","⬥","⬦","⬧","⬨","⬩"}},
        {"h", "扩箭", {"➡","⬅","⬆","⬇","↗","↘","↖","↙","➜","➝",
                        "➞","➟","➠","⬱","⬲","⬳","⬴","⬵","⬶","⬷",
                        "⬸","⬹","⬺","⬻","⬼","⬽","⬾","⬿","⭀","⭁"}},
        {"i", "音乐", {"♪","♫","♬","♩","♭","♮","♯","𝄞","𝄢","𝄫",
                        "𝄐","𝄑","𝆒","𝆓","𝆔","𝆕","𝆖","𝆗","𝆘","𝆙",
                        "𝆚","𝆛","𝆜","𝆝","𝆞","𝆟","𝆠","𝆡","𝆢","𝆣"}},
        {"k", "特殊", {"©","®","™","℗","§","¶","†","‡","•","·",
                        "…","‰","‱","′","″","‴","‵","‶","‷","⌀",
                        "⌁","⌂","⌃","⌄","⌅","⌆","⌇","⌈","⌉","⌊"}},
        {"l", "制表", {"─","│","┌","┐","└","┘","├","┤","┬","┴",
                        "┼","═","║","╔","╗","╚","╝","╠","╣","╦",
                        "╩","╬","╭","╮","╯","╰","╱","╲","╳","╴"}},
        {"m", "扩数", {"∀","∁","∂","∃","∄","∅","∆","∇","∈","∉",
                        "∊","∋","∌","∍","∑","∏","∐","∫","∬","∭",
                        "∮","∪","∩","⊕","⊗","⊙","⊘","⊚","⊙","⋆"}},
        {"n", "扩号", {"①","②","③","④","⑤","⑥","⑦","⑧","⑨","⑩",
                        "⑴","⑵","⑶","⑷","⑸","⑹","⑺","⑻","⑼","⑽",
                        "⒈","⒉","⒊","⒋","⒌","⒍","⒎","⒏","⒐","⒑"}},
        {"s", "上下标", {"⁰","¹","²","³","⁴","⁵","⁶","⁷","⁸","⁹",
                         "₀","₁","₂","₃","₄","₅","₆","₇","₈","₉",
                         "ᵃ","ᵇ","ᶜ","ᵈ","ᵉ","ᶠ","ᵍ","ʰ","ⁱ","ʲ"}},
        {"t", "技术", {"⌘","⌥","⌃","⇧","⇪","⌫","⌦","⎋","⏎","⎇",
                        "⌧","⌨","〈","〉","⌬","⌭","⌮","⌯","⌰","⌱",
                        "⌲","⌳","⌴","⌵","⌶","⌷","⌸","⌹","⌺","⌻"}},
        {"u", "扩单", {"mg","kg","t","g","lb","oz","cm","dm","m","km",
                        "in","ft","yd","mi","㎡","m³","L","mL","gal","pt",
                        "Hz","kHz","MHz","GHz","W","kW","MW","V","A","Ω"}},
        {"w", "天气", {"☀","⛅","☁","🌧","❄","⛄","🌫","🌪","🌈","⚡",
                        "☔","🌤","🌥","🌦","🌨","🌬","💨","💧","🔥","✨",
                        "🌟","💫","⭐","🌙","🌞","🌝","🌚","🌛","🌜","🌑"}},
        {"x", "星座", {"♈","♉","♊","♋","♌","♍","♎","♏","♐","♑",
                        "♒","♓","⛎","★","☆","✡","✦","✧","✩","✪",
                        "✫","✬","✭","✮","✯","✰","✱","✲","✳","✴"}},
        {"y", "生肖", {"鼠","牛","虎","兔","龙","蛇","马","羊","猴","鸡",
                        "狗","猪","子","丑","寅","卯","辰","巳","午","未",
                        "申","酉","戌","亥","甲","乙","丙","丁","戊","己"}},
        {"z", "杂项", {"✓","✗","✔","✘","✕","✖","❀","❁","❂","❃",
                        "❄","❅","❆","❇","❈","❉","❊","❋","❌","❎",
                        "❏","❐","❑","❒","❓","❔","❕","❖","❗","❘"}},
    };
    return groups;
}

// v 模式：给定 v 后跟的子串（如 "1"、"2"），返回符号列表与标签。
// 返回空 vector 表示无匹配。
inline std::pair<std::vector<std::string>, std::string>
v_mode_lookup(const std::string &sub) {
    for (const auto &g : symbol_groups()) {
        if (g.key == sub) {
            return {g.symbols, g.label};
        }
    }
    // 模糊匹配：v 后直接打数字 1-9 或 d/f
    if (sub.size() == 1) {
        for (const auto &g : symbol_groups()) {
            if (g.key[0] == sub[0]) {
                return {g.symbols, g.label};
            }
        }
    }
    return {{}, ""};
}

// 判断是否进入 v 模式：输入串以 'v' 开头且长度 >= 2
inline bool is_v_mode(const std::string &input) {
    return input.size() >= 2 && input[0] == 'v';
}

// ── 日期/时间快速输入 ──────────────────────────────────────────
inline std::string current_date() {
    std::time_t t = std::time(nullptr);
    std::tm *lt = std::localtime(&t);
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%d年%d月%d日",
                  lt->tm_year + 1900, lt->tm_mon + 1, lt->tm_mday);
    return buf;
}

inline std::string current_date_short() {
    std::time_t t = std::time(nullptr);
    std::tm *lt = std::localtime(&t);
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
                  lt->tm_year + 1900, lt->tm_mon + 1, lt->tm_mday);
    return buf;
}

inline std::string current_time() {
    std::time_t t = std::time(nullptr);
    std::tm *lt = std::localtime(&t);
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d",
                  lt->tm_hour, lt->tm_min, lt->tm_sec);
    return buf;
}

inline std::string current_week() {
    std::time_t t = std::time(nullptr);
    std::tm *lt = std::localtime(&t);
    static const char *weeks[] = {"星期日","星期一","星期二","星期三",
                                   "星期四","星期五","星期六"};
    return weeks[lt->tm_wday];
}

inline std::string current_datetime() {
    return current_date() + " " + current_time();
}

// 日期/时间快捷词：输入 → 结果（空=不匹配）
inline std::string datetime_lookup(const std::string &input) {
    if (input == "date" || input == "rq") return current_date();
    if (input == "dates" || input == "rqs") return current_date_short();
    if (input == "time" || input == "sj") return current_time();
    if (input == "week" || input == "xq") return current_week();
    if (input == "now" || input == "dt") return current_datetime();
    // v0.9.123 扩展日期/时间
    if (input == "year" || input == "yn") {
        std::time_t t = std::time(nullptr);
        std::tm *lt = std::localtime(&t);
        char buf[16]; std::snprintf(buf, sizeof(buf), "%d年", lt->tm_year + 1900);
        return buf;
    }
    if (input == "month" || input == "yue") {
        std::time_t t = std::time(nullptr);
        std::tm *lt = std::localtime(&t);
        char buf[16]; std::snprintf(buf, sizeof(buf), "%d月", lt->tm_mon + 1);
        return buf;
    }
    if (input == "ts") {
        std::time_t t = std::time(nullptr);
        std::tm *lt = std::localtime(&t);
        char buf[32]; std::snprintf(buf, sizeof(buf), "%04d%02d%02d",
                     lt->tm_year + 1900, lt->tm_mon + 1, lt->tm_mday);
        return buf;
    }
    if (input == "hour" || input == "xs") {
        std::time_t t = std::time(nullptr);
        std::tm *lt = std::localtime(&t);
        char buf[16]; std::snprintf(buf, sizeof(buf), "%d时", lt->tm_hour);
        return buf;
    }
    if (input == "noon" || input == "zw") {
        std::time_t t = std::time(nullptr);
        std::tm *lt = std::localtime(&t);
        int h = lt->tm_hour;
        if (h < 6) return "凌晨";
        if (h < 12) return "上午";
        if (h == 12) return "正午";
        if (h < 18) return "下午";
        return "晚上";
    }
    return "";
}

inline bool is_datetime_trigger(const std::string &input) {
    return !datetime_lookup(input).empty();
}

// ── 简易计算器 ──────────────────────────────────────────────────
// 支持 + - * / × ÷ % ^ ( ) 及小数；输入纯算式时返回结果字符串。
inline bool is_calculator_input(const std::string &input) {
    if (input.empty()) return false;
    bool has_digit = false, has_op = false;
    for (size_t i = 0; i < input.size(); ++i) {
        unsigned char c = input[i];
        if (c >= '0' && c <= '9') { has_digit = true; continue; }
        if (c == '+' || c == '-' || c == '*' || c == '/' ||
            c == '%' || c == '^' || c == '.' ||
            c == '(' || c == ')') { has_op = true; continue; }
        // UTF-8 × (0xC3 0x97) and ÷ (0xC3 0xB7)
        if (c == 0xC3 && i + 1 < input.size()) {
            unsigned char next = input[i + 1];
            if (next == 0x97 || next == 0xB7) { has_op = true; ++i; continue; }
        }
        return false;  // 含非算式字符
    }
    // 必须同时有数字和运算符才算算式（纯数字不算）
    return has_digit && has_op;
}

// v0.9.665：算式求值的「为什么失败」要能区分。以前一律返回空串，调用方无法分辨
// 「语法不认识」和「除以零」—— 后者被当成「没算出来」继续往下走，最终落到解码器
// 输出一个孤零零的 `0`（`1/0` → `0`、`5/0` → `0`），用户会以为结果是 0。
enum class CalcStatus {
    Ok,      // 算出来了
    Syntax,  // 不是合法算式（未消费完 / 缺数字 / 括号不配对）
    DivZero  // 除数为 0（含 0.0、-0）
};

// 简易表达式求值（支持 + - * / ^ % 和括号、小数）
// 递归下降解析器；status 非空时回填失败原因。
inline std::string calculator_eval_expr(const std::string &expr, CalcStatus *status) {
    if (status) *status = CalcStatus::Syntax;
    // 预处理：× → *, ÷ → /
    std::string s;
    for (size_t i = 0; i < expr.size(); ++i) {
        unsigned char c = expr[i];
        if (c == 0xC3 && i + 1 < expr.size()) {
            unsigned char next = expr[i + 1];
            if (next == 0x97) { s += '*'; ++i; continue; }
            if (next == 0xB7) { s += '/'; ++i; continue; }
        }
        s += static_cast<char>(c);
    }
    size_t pos = 0;
    auto skip = [&]() { while (pos < s.size() && s[pos] == ' ') ++pos; };

    std::function<double()> parse_expr, parse_term, parse_factor, parse_pow;

    parse_pow = [&]() -> double {
        skip();
        double base = parse_factor();
        skip();
        if (pos < s.size() && s[pos] == '^') {
            ++pos;
            double exp = parse_pow();
            return std::pow(base, exp);
        }
        return base;
    };

    parse_factor = [&]() -> double {
        skip();
        if (pos >= s.size()) throw std::runtime_error("eof");
        if (s[pos] == '(') {
            ++pos;
            double v = parse_expr();
            skip();
            if (pos < s.size() && s[pos] == ')') ++pos;
            return v;
        }
        if (s[pos] == '-') {
            ++pos;
            return -parse_factor();
        }
        if (s[pos] == '+') {
            ++pos;
            return parse_factor();
        }
        size_t start = pos;
        while (pos < s.size() && ((s[pos] >= '0' && s[pos] <= '9') || s[pos] == '.'))
            ++pos;
        if (pos == start) throw std::runtime_error("num");
        return std::stod(s.substr(start, pos - start));
    };

    parse_term = [&]() -> double {
        double v = parse_pow();
        while (true) {
            skip();
            if (pos >= s.size()) break;
            char c = s[pos];
            if (c == '*') { ++pos; v *= parse_pow(); }
            else if (c == '/') { ++pos; double d = parse_pow(); if (d == 0) throw std::runtime_error("div0"); v /= d; }
            else if (c == '%') { ++pos; v = std::fmod(v, parse_pow()); }
            else break;
        }
        return v;
    };

    parse_expr = [&]() -> double {
        double v = parse_term();
        while (true) {
            skip();
            if (pos >= s.size()) break;
            char c = s[pos];
            if (c == '+') { ++pos; v += parse_term(); }
            else if (c == '-') { ++pos; v -= parse_term(); }
            else break;
        }
        return v;
    };

    try {
        pos = 0;
        double result = parse_expr();
        skip();
        if (pos != s.size()) return "";  // 未消费完，不算合法算式
        if (status) *status = CalcStatus::Ok;
        // 格式化：整数不显示小数点
        if (result == std::floor(result) && std::abs(result) < 1e15) {
            char buf[32];
            std::snprintf(buf, sizeof(buf), "%lld", static_cast<long long>(result));
            return buf;
        }
        char buf[32];
        std::snprintf(buf, sizeof(buf), "%.6g", result);
        return buf;
    } catch (const std::runtime_error &e) {
        // 只有除零这一种运行期错误（其余路径都抛 "syntax" 之外的标记前已返回空）
        if (status && std::string(e.what()) == "div0") *status = CalcStatus::DivZero;
        return "";
    } catch (...) {
        return "";
    }
}

// 老接口：只要结果，失败给空串（行为不变，调用方无需改）
inline std::string calculator_eval(const std::string &expr) {
    return calculator_eval_expr(expr, nullptr);
}

// v0.9.665：算式是不是「合法但除以零」。CLI/addon 用它把 `1/0` 原样透传，
// 而不是让下游解码器输出一个误导性的 `0`。
inline bool calculator_divides_by_zero(const std::string &expr) {
    CalcStatus st = CalcStatus::Syntax;
    if (!is_calculator_input(expr)) return false;
    calculator_eval_expr(expr, &st);
    return st == CalcStatus::DivZero;
}

// ── 数字转中文大写 ──────────────────────────────────────────────
inline std::string num_to_chinese_upper(long long n) {
    if (n == 0) return "零";
    static const char *digits[] = {"零","壹","贰","叁","肆","伍","陆","柒","捌","玖"};
    static const char *units[] = {"","拾","佰","仟"};
    static const char *big_units[] = {"","万","亿","万亿"};

    bool negative = n < 0;
    if (negative) n = -n;

    std::string result;
    if (negative) result += "负";

    // 分段处理（每4位一段）
    int sections[4] = {0,0,0,0};
    int sc = 0;
    while (n > 0 && sc < 4) {
        sections[sc++] = static_cast<int>(n % 10000);
        n /= 10000;
    }

    bool first_section = true;
    for (int i = sc - 1; i >= 0; --i) {
        int section = sections[i];
        if (section == 0) {
            if (!first_section && i > 0) {
                // 段间零处理
            }
            continue;
        }
        if (!first_section && section < 1000) {
            result += "零";
        }
        bool section_first = true;
        for (int j = 3; j >= 0; --j) {
            int d = (section / static_cast<int>(std::pow(10, j))) % 10;
            if (d == 0) {
                if (!section_first) {
                    // 段内零
                }
                continue;
            }
            if (!section_first && d > 0) {
                // 检查是否需要补零
            }
            result += digits[d];
            if (j > 0) result += units[j];
            section_first = false;
        }
        if (i > 0) result += big_units[i];
        first_section = false;
    }
    return result;
}

inline std::string num_to_chinese_lower(long long n) {
    if (n == 0) return "零";
    static const char *digits[] = {"零","一","二","三","四","五","六","七","八","九"};
    static const char *units[] = {"","十","百","千"};
    static const char *big_units[] = {"","万","亿","万亿"};

    bool negative = n < 0;
    if (negative) n = -n;

    std::string result;
    if (negative) result += "负";

    int sections[4] = {0,0,0,0};
    int sc = 0;
    while (n > 0 && sc < 4) {
        sections[sc++] = static_cast<int>(n % 10000);
        n /= 10000;
    }

    bool first_section = true;
    for (int i = sc - 1; i >= 0; --i) {
        int section = sections[i];
        if (section == 0) continue;
        if (!first_section && section < 1000) result += "零";
        bool section_first = true;
        for (int j = 3; j >= 0; --j) {
            int d = (section / static_cast<int>(std::pow(10, j))) % 10;
            if (d == 0) continue;
            // 段内补零
            if (!section_first) {
                int prev = (section / static_cast<int>(std::pow(10, j + 1))) % 10;
                if (prev == 0) result += "零";
            }
            // 十位为1且是首位时省略"一"（10→十, 12→十二, 10万→十万）
            if (d == 1 && j == 1 && section_first && first_section) {
                result += units[j];
            } else {
                result += digits[d];
                if (j > 0) result += units[j];
            }
            section_first = false;
        }
        if (i > 0) result += big_units[i];
        first_section = false;
    }
    return result;
}

// 判断是否纯数字
inline bool is_pure_number(const std::string &input) {
    if (input.empty()) return false;
    for (char c : input) {
        if (c < '0' || c > '9') return false;
    }
    return true;
}

// 数字输入的中文候选：纯数字 → [大写, 小写]
inline std::vector<std::string> number_candidates(const std::string &input) {
    if (!is_pure_number(input)) return {};
    long long n = std::atoll(input.c_str());
    if (n > 999999999999LL) return {};  // 超出范围
    std::vector<std::string> result;
    std::string lower = num_to_chinese_lower(n);
    std::string upper = num_to_chinese_upper(n);
    if (!lower.empty()) result.push_back(lower);
    if (!upper.empty() && upper != lower) result.push_back(upper);
    return result;
}

// ── v0.9.123 货币转换 ──────────────────────────────────────────
// ── v0.9.663：技术型数字（科学计数法 / 进制前缀 / 下划线分隔） ──────────
// `1e3`、`1.5e3`、`3.14e` 被当拼音解码（`1e3` → 「俄」，行模式 `3.14e` → 「。14e」）；
// `0x10` 更被计算器把 x 当乘号算成 0 —— 用户打型号、科学值、寄存器地址，拿到汉字或 0；
// `1_000` / `2E5` 两条路径都整行空白。这些都有明确「技术写法」形状，原样放行最安全。
inline bool looks_like_tech_number_v663(const std::string &s) {
    if (s.empty()) return false;
    // 进制前缀：0x1F / 0X1f / 0b101（必须真有数字，光 `0x` 不算）
    if (s.size() >= 3 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        bool any = false;
        for (size_t i = 2; i < s.size(); ++i) {
            const char c = s[i];
            if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                (c >= 'A' && c <= 'F')) {
                any = true;
                continue;
            }
            return false;
        }
        return any;
    }
    if (s.size() >= 3 && s[0] == '0' && (s[1] == 'b' || s[1] == 'B')) {
        bool any = false;
        for (size_t i = 2; i < s.size(); ++i) {
            if (s[i] == '0' || s[i] == '1') {
                any = true;
                continue;
            }
            return false;
        }
        return any;
    }
    // 下划线分隔的数字：1_000 / 4_294_967_296
    // 注意：这里**不能**在遇到别的字符时 return false —— `1e3` 的第一个非数字是 e，
    // 直接返回会把后面的科学计数法判断整段跳过（第一版就这么错，`1e3` 仍旧被解码成「俄」）。
    {
        bool allNumericSep = !s.empty();
        bool hasDigit = false, hasUnderscore = false;
        for (char c : s) {
            if (c >= '0' && c <= '9') hasDigit = true;
            else if (c == '_') hasUnderscore = true;
            else { allNumericSep = false; break; }
        }
        if (allNumericSep && hasDigit && hasUnderscore) return true;
    }
    // 科学计数法：只要「含数字 + 含 e/E + 只由 [0-9.eE+-] 组成」就按技术写法放行
    // （`3.14e`、`5.e3` 是节流/敲到一半的写法，也不该落进拼音解码）
    {
        bool hasDigit = false, hasE = false;
        for (char c : s) {
            if (c >= '0' && c <= '9') { hasDigit = true; continue; }
            if (c == 'e' || c == 'E') { hasE = true; continue; }
            if (c == '.' || c == '+' || c == '-') continue;
            return false;
        }
        if (hasDigit && hasE) return true;
    }
    return false;
}

// ── v0.9.661：金额数字解析 ─────────────────────────────────────
// `$1,234.56`、`¥99.9`、`99.5%` 此前整行被吞成空白 —— 货币与百分号都只吃「纯整数」。
// 这里把「千分位 + 一个小数点」统一解析成「整数位串 + 小数位串」，供两处复用。
// 千分位严格校验（首段 1-3 位、后续每组恰好 3 位），避免把 `1,2,3` 当成 123。
inline bool parse_amount_v661(const std::string &s, std::string &intDigits, std::string &frac) {
    intDigits.clear();
    frac.clear();
    if (s.empty()) return false;
    size_t dot = s.find('.');
    if (dot != std::string::npos && s.find('.', dot + 1) != std::string::npos) return false;
    std::string left = dot == std::string::npos ? s : s.substr(0, dot);
    std::string right = dot == std::string::npos ? std::string() : s.substr(dot + 1);
    if (left.empty()) return false;
    // 左半：按逗号分组校验
    std::vector<std::string> groups;
    std::string cur;
    for (char c : left) {
        if (c == ',') { groups.push_back(cur); cur.clear(); continue; }
        if (c < '0' || c > '9') return false;
        cur.push_back(c);
    }
    groups.push_back(cur);
    if (groups[0].empty()) return false;
    // v0.9.670：只有「带千分位逗号」时才要求首组 1–3 位；不带逗号的四位以上整数（1000、1234）
    // 以前被这里挡掉 —— `1000%` / `1500%` / `1234rmb` / `1234元` 整行空白或原样透传，
    // 用户打金额、涨幅全是常见输入。位数上限仍由各调用方自己把关（百分比 ≤6 位、金额另判）。
    if (groups.size() > 1 && groups[0].size() > 3) return false;
    for (size_t i = 1; i < groups.size(); ++i)
        if (groups[i].size() != 3) return false;
    for (auto &g : groups) intDigits += g;
    // 右半：全是数字（小数位，最多保留 4 位，够金额/百分比用）
    if (right.size() > 4) return false;
    for (char c : right)
        if (c < '0' || c > '9') return false;
    frac = right;
    return true;
}

// v0.9.661：金额统一格式化 —— 整数位按用户原样（保留千分位），小数补齐两位
inline std::string money_amount_str_v661(const std::string &rawNum, const std::string &frac) {
    std::string left = rawNum;
    const size_t dot = left.find('.');
    if (dot != std::string::npos) left = left.substr(0, dot);
    std::string f = frac;
    if (f.size() > 2) f = f.substr(0, 2);
    while (f.size() < 2) f.push_back('0');
    return left + "." + f;
}

// v0.9.661：人民币角分读法 —— 带小数的钱此前只读整数位（`12,345.67元` 丢掉 6 角 7 分）
inline std::string cny_jiao_fen_v661(const std::string &frac) {
    static const char *kUpper[] = {"零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"};
    std::string f = frac;
    while (f.size() < 2) f.push_back('0');
    const int jiao = f[0] - '0', fen = f[1] - '0';
    std::string out;
    if (jiao) out += std::string(kUpper[jiao]) + "角";
    if (fen) out += std::string(jiao ? "" : "零") + kUpper[fen] + "分";
    return out;
}

// 输入 "123rmb" → ["壹佰贰拾叁元", "123.00元"]
// 输入 "123$"  → ["$123.00"]
// 输入 "123usd"→ ["123.00美元", "$123.00"]
inline std::vector<std::string> currency_candidates(const std::string &input) {
    if (input.empty()) return {};
    // v0.9.686：币种代码写在**前面**（USD100 / RMB100 / CNY100 …）。
    // 缺陷：写后面能读（`100USD`→`$100.00`、`100RMB`→`壹佰元`），写前面整行透传 ——
    // 19 年财务报表式的写法反而零智能。做法是把前缀改写成等价的后缀形式再走下面同一段逻辑，
    // 两条写法（`USD100` 与 `100USD`）输出必然一致，不会引入新格式。
    {
        static const char *kCodePrefix[] = {"USD", "RMB", "CNY", "EUR", "GBP", "JPY"};
        for (const char *pre : kCodePrefix) {
            const size_t n = std::string(pre).size();  // 不引入 <cstring> 依赖
            if (input.size() <= n) continue;
            bool match = true;
            for (size_t k = 0; k < n; ++k) {
                if (std::toupper(static_cast<unsigned char>(input[k])) != pre[k]) { match = false; break; }
            }
            if (!match) continue;
            const std::string rest = input.substr(n);
            std::string intD, fr;
            if (!parse_amount_v661(rest, intD, fr)) continue;  // 后面不是完整金额就不接管
            return currency_candidates(rest + pre);            // 改写成后缀形式复用既有分支
        }
    }
    // v0.9.657：符号写在前面也算（$100 / ¥100 / €100 / £100）。
    // 此前只认「数字开头」，`$100`、`100元` 整行被吞成空白 —— 用户敲了钱数什么也没得到。
    {
        static const struct { const char *sym; const char *suffix; } kPrefix[] = {
            {"$", ".00"}, {"¥", ".00"}, {"€", ".00"}, {"£", ".00"},
        };
        for (const auto &pfx : kPrefix) {
            const size_t plen = std::string(pfx.sym).size();
            if (input.size() <= plen || input.compare(0, plen, pfx.sym) != 0) continue;
            std::string rest = input.substr(plen);
            // v0.9.661：允许千分位与小数（`$1,234.56` 此前整行空白、`¥99.9` 原样不识别）
            std::string intDigits, frac;
            if (!parse_amount_v661(rest, intDigits, frac)) continue;
            return {std::string(pfx.sym) + money_amount_str_v661(rest, frac)};
        }
    }
    // 提取数字前缀和货币后缀（v0.9.661：数字前缀允许千分位与小数）
    size_t i = 0;
    while (i < input.size() && ((input[i] >= '0' && input[i] <= '9') || input[i] == ',' ||
                                (input[i] == '.' && input.find('.', i + 1) == std::string::npos)))
        ++i;
    if (i == 0 || i == input.size()) return {};
    std::string numstr = input.substr(0, i);
    std::string suffix = input.substr(i);
    std::string intDigits661, frac661;
    if (!parse_amount_v661(numstr, intDigits661, frac661)) return {};
    numstr = intDigits661 + (frac661.empty() ? std::string() : "." + frac661);
    long long n = std::atoll(numstr.c_str());
    if (n > 999999999999LL) return {};

    std::vector<std::string> result;
    // 转小写比较
    std::string sfx;
    for (char c : suffix) sfx += static_cast<char>(std::tolower(c));

    // v0.9.661：金额里的小数参与输出（整数金额的输出保持不变）
    const std::string rawNum = input.substr(0, i);
    const std::string amt = money_amount_str_v661(rawNum, frac661);
    const std::string jiaoFen = cny_jiao_fen_v661(frac661);
    if (sfx == "rmb" || sfx == "r" || sfx == "元") {
        // v0.9.657：`100元` 此前整行丢成空白（只认 rmb/r 后缀）
        std::string upper = num_to_chinese_upper(n);
        result.push_back(jiaoFen.empty() ? upper + "元" : upper + "元" + jiaoFen);
        result.push_back(amt + "元");
    } else if (suffix == "$" || sfx == "usd") {
        result.push_back("$" + amt);
        if (sfx == "usd") result.push_back(amt + "美元");
    } else if (suffix == "€" || sfx == "eur") {
        result.push_back("€" + amt);
        if (sfx == "eur") result.push_back(amt + "欧元");
    } else if (suffix == "¥" || sfx == "jpy") {
        result.push_back("¥" + amt);
        if (sfx == "jpy") result.push_back(amt + "日元");
    } else if (suffix == "£" || sfx == "gbp") {
        result.push_back("£" + amt);
        if (sfx == "gbp") result.push_back(amt + "英镑");
    }
    return result;
}

inline bool is_currency_input(const std::string &input) {
    return !currency_candidates(input).empty();
}

// ── v0.9.123 单位换算 ──────────────────────────────────────────
// 输入 "1km" → ["1千米 = 1000米"]
// 输入 "1kg" → ["1千克 = 1000克"]
// 输入 "1mile" → ["1英里 ≈ 1.609千米"]
inline std::vector<std::string> unit_conversion(const std::string &input) {
    if (input.empty()) return {};
    size_t i = 0;
    // v0.9.657：数量允许小数（`3.5kg` 此前数字前缀只吃整数，整行落到拼音解码成「开关」）
    bool seenDot = false;
    while (i < input.size() && ((input[i] >= '0' && input[i] <= '9') ||
                                (input[i] == '.' && !seenDot && i > 0))) {
        if (input[i] == '.') seenDot = true;
        ++i;
    }
    if (i == 0 || i == input.size()) return {};
    std::string numstr = input.substr(0, i);
    std::string unit = input.substr(i);
    double n = std::atof(numstr.c_str());
    std::vector<std::string> result;
    // v0.9.680：体积单位要大小写不敏感（L/l/mL/ML 都是常见写法），这里备一份小写副本；
    // 既有单位仍用原始 `unit` 精确匹配，不动它们的行为。
    std::string unitLower = unit;
    for (auto &ch : unitLower) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));

    auto fmt = [](double v) -> std::string {
        if (v == std::floor(v) && std::abs(v) < 1e15) {
            char b[32]; std::snprintf(b, sizeof(b), "%lld", (long long)v); return b;
        }
        char b[32]; std::snprintf(b, sizeof(b), "%.3g", v); return b;
    };

    if (unit == "km") {
        result.push_back(numstr + "千米 = " + fmt(n * 1000) + "米");
    } else if (unit == "m") {
        result.push_back(numstr + "米 = " + fmt(n * 100) + "厘米");
    } else if (unit == "cm") {
        result.push_back(numstr + "厘米 = " + fmt(n / 100.0) + "米");
    } else if (unit == "kg") {
        result.push_back(numstr + "千克 = " + fmt(n * 1000) + "克");
    } else if (unit == "g") {
        result.push_back(numstr + "克 = " + fmt(n / 1000.0) + "千克");
    } else if (unit == "mile" || unit == "mi") {
        result.push_back(numstr + "英里 ≈ " + fmt(n * 1.609) + "千米");
    } else if (unit == "inch" || unit == "in") {
        result.push_back(numstr + "英寸 = " + fmt(n * 2.54) + "厘米");
    } else if (unit == "ft" || unit == "feet") {
        result.push_back(numstr + "英尺 = " + fmt(n * 0.3048) + "米");
    } else if (unit == "lb" || unit == "lbs") {
        result.push_back(numstr + "磅 ≈ " + fmt(n * 0.4536) + "千克");
    } else if (unit == "gal") {
        result.push_back(numstr + "加仑 ≈ " + fmt(n * 3.785) + "升");
    } else if (unitLower == "l" || unitLower == "liter" || unitLower == "litre") {
        // v0.9.680：体积单位此前整族没有入口 —— 长度/重量/速度/加仑都能换算，`3L` 却原样透传。
        // 大小写不敏感（`3L` / `3l` / `500mL` 都认），输出沿用既有「<原数字><中文单位> = <换算>」格式。
        result.push_back(numstr + "升 = " + fmt(n * 1000) + "毫升");
    } else if (unitLower == "ml" || unitLower == "milliliter" || unitLower == "millilitre") {
        result.push_back(numstr + "毫升 = " + fmt(n / 1000.0) + "升");
    } else if (unitLower == "min" || unitLower == "mins" || unitLower == "minute" ||
               unitLower == "minutes") {
        // v0.9.681：`min` 是**合法拼音音节**（民/敏），于是 `90min` 被整行当拼音解码，
        // 行模式出「九十米能」、batch 出「九十米你」—— 用户敲 90 分钟拿到一句乱码，且两条路径
        // 还不一致。同族的 `sec`/`hr`/`h`/`ms` 不是合法音节所以只是透传，但不修就把这一族
        // 修成「一半能读一半不能」（与 v0.9.679 的 +5%/-5% 同类问题），这里一并补全。
        result.push_back(numstr + "分钟 = " + fmt(n / 60.0) + "小时");
    } else if (unitLower == "sec" || unitLower == "secs" || unitLower == "second" ||
               unitLower == "seconds") {
        result.push_back(numstr + "秒 = " + fmt(n / 60.0) + "分钟");
    } else if (unitLower == "h" || unitLower == "hr" || unitLower == "hrs" ||
               unitLower == "hour" || unitLower == "hours") {
        result.push_back(numstr + "小时 = " + fmt(n * 60) + "分钟");
    } else if (unitLower == "ms" || unitLower == "millisecond" || unitLower == "milliseconds") {
        result.push_back(numstr + "毫秒 = " + fmt(n / 1000.0) + "秒");
    } else if (unit == "C" || unit == "celsius") {
        result.push_back(numstr + "°C = " + fmt(n * 9.0 / 5.0 + 32) + "°F");
    } else if (unit == "F" || unit == "fahrenheit") {
        result.push_back(numstr + "°F = " + fmt((n - 32) * 5.0 / 9.0) + "°C");
    }
    return result;
}

inline bool is_unit_conversion(const std::string &input) {
    return !unit_conversion(input).empty();
}

// ── v0.9.123 百分比转中文 ──────────────────────────────────────
// 输入 "50p" → "百分之五十"
inline std::string percent_to_chinese(const std::string &input) {
    if (input.empty()) return "";
    size_t i = 0;
    while (i < input.size() && ((input[i] >= '0' && input[i] <= '9') || input[i] == '.')) ++i;
    if (i == 0 || i >= input.size()) return "";
    if (input[i] != 'p' && input[i] != 'P') return "";
    if (i + 1 != input.size()) return "";
    // v0.9.661：允许小数（`99.5%` 此前整行空白）。整数位走中文读法，小数位逐位读。
    std::string intDigits, frac;
    if (!parse_amount_v661(input.substr(0, i), intDigits, frac)) return "";
    // v0.9.676：上限从 6 位/999999 放宽到 9 位/999999999 —— `1000000%`（一百万个百分点）
    // 以前静默落空、整行原样透传，而同族的 `999999%` 能读，纯属边界巧合。
    // 再大（≥10 位）仍放弃，交给原样透传，不猜。
    if (intDigits.size() > 9) return "";
    long long n = std::atoll(intDigits.c_str());
    if (n > 999999999) return "";
    std::string out = "百分之" + num_to_chinese_lower(n);
    if (!frac.empty()) {
        static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
        out += "点";
        for (char c : frac) out += kDigit[c - '0'];
    }
    return out;
}

// ─── v0.9.675：千分号 ‰（U+2030）─────────────────────────────────────
// `5‰` / `12.5‰` / `-0.5‰` 以前整行原样透传 —— 与 `5%` 同源的符号，一套读法缺一半。
// 复用百分比的数字解析（parse_amount_v661）与中文读法，只换前缀「千分之」。
inline std::string permille_to_chinese(const std::string &input) {
    static const std::string kMark = "‰";  // 3 字节
    if (input.size() <= kMark.size()) return "";
    if (input.compare(input.size() - kMark.size(), kMark.size(), kMark) != 0) return "";
    const std::string body = input.substr(0, input.size() - kMark.size());
    if (body.empty()) return "";
    std::string sign;
    std::string digits = body;
    if (digits[0] == '-' || digits[0] == '+') {
        if (digits[0] == '-') sign = "负";
        digits = digits.substr(1);
    }
    if (digits.empty()) return "";
    std::string intDigits, frac;
    if (!parse_amount_v661(digits, intDigits, frac)) return "";
    if (intDigits.size() > 6) return "";
    const long long n = std::atoll(intDigits.c_str());
    if (n > 999999) return "";
    std::string out = sign + "千分之" + num_to_chinese_lower(n);
    if (!frac.empty()) {
        static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
        out += "点";
        for (char c : frac) out += kDigit[c - '0'];
    }
    return out;
}

// ─── v0.9.675：中文数量单位（1万 / 10万 / 3万元 / 1.5万元 / 2千万 / 1234块钱）───
// 这些是中文里最高频的数量写法（金额、人口、播放量、距离），以前整行原样透传：
// 用户敲 `1万` 拿不到「一万」，而敲 `10000` 反而能拿到。这里按用户写的单位直读，
// **不做换算**（`1.5万元` → 一点五万元，不是一万五千元），避免改写用户表达。
inline bool chinese_unit_amount_v675(const std::string &in, std::string &out) {
    out.clear();
    if (in.size() < 4) return false;  // 至少「1万」（"万" 3 字节）
    // 1) 拆后缀：长的优先（千万/百万 要先于 万 匹配，否则 `2千万` 会被读成「两千」）
    std::string tail, unitText, matched;
    long long scale = 1;
    static const char *kTail[] = {"千万", "百万", "万", "亿", "千", "百"};
    static const char *kMoney[] = {"块钱", "万元", "亿元", "元"};
    // 钱类后缀：数字 + 单位 + 元/块钱，单位文本原样拼回（3万元 → 三万 + 元）
    for (const char *t : kMoney) {
        const std::string ts(t);
        if (in.size() > ts.size() && in.compare(in.size() - ts.size(), ts.size(), ts) == 0) {
            tail = ts;
            matched = ts;
            break;
        }
    }
    if (!tail.empty()) {
        if (tail == "万元") {
            unitText = "万元";
            tail = "万";
        } else if (tail == "亿元") {
            unitText = "亿元";
            tail = "亿";
        } else {
            unitText = tail;  // 元 / 块钱
            tail.clear();
        }
    } else {
        for (const char *t : kTail) {
            const std::string ts(t);
            if (in.size() > ts.size() && in.compare(in.size() - ts.size(), ts.size(), ts) == 0) {
                tail = ts;
                matched = ts;
                break;
            }
        }
        if (tail == "千万") {
            tail = "千";      // 数字 *1000，再挂「万」
            scale = 1000;
            unitText = "万";
        } else if (tail == "百万") {
            tail = "百";      // 数字 *100，再挂「万」
            scale = 100;
            unitText = "万";
        } else if (!tail.empty()) {
            unitText = tail;
            tail.clear();
        }
    }
    if (unitText.empty()) return false;
    // head 的边界按「原始命中的后缀长度」切，不能用 unitText+tail 反推
    // （`3万元` 的 unitText 已是「万元」，再减 tail 会把数字吃掉 → head 为空）
    if (matched.empty()) matched = unitText;
    std::string head = in.substr(0, in.size() - matched.size());
    if (head.empty()) return false;
    // 2) 头部必须是（可带负号的）数字，可含千分位逗号与一个小数点
    std::string sign;
    if (head[0] == '-') {
        sign = "负";
        head = head.substr(1);
    }
    if (head.empty()) return false;
    std::string intDigits, frac;
    if (!parse_amount_v661(head, intDigits, frac)) return false;
    if (intDigits.size() > 7) return false;  // 再大就不猜，原样透传更安全
    const long long n = std::atoll(intDigits.c_str());
    // 3) 拼读法：数字（乘 scale）+ 单位；「元/块钱」不乘 scale
    std::string numText = num_to_chinese_lower(n * scale);
    if (numText.empty()) return false;
    std::string text = sign + numText;
    if (!frac.empty()) {
        static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
        text += "点";
        for (char c : frac) text += kDigit[c - '0'];
    }
    out = text + unitText;
    return true;
}

// ─── v0.9.677：口语金额「块/毛/角」与省略读法（`10块` / `1块5` / `1块05` / `3块8毛`）──
// `1234块钱` 自 v0.9.675 能读，但单字「块」「毛」「角」全族都还在原样透传 —— 而这些恰恰是
// 口语里最常敲的写法。读法按口语直读、**不改数值**：`1块5` → 一块五（不补「毛」）、
// `1块05` → 一块零五、`1块半` → 一块半。
// 只认「数字开头」的行：`一块`/`两块八`（汉字数字）本就是中文，透传即正确。
inline std::string read_num_v677(const std::string &digits) {
    std::string intDigits, frac;
    if (!parse_amount_v661(digits, intDigits, frac)) return "";
    if (intDigits.size() > 7) return "";
    const long long n = std::atoll(intDigits.c_str());
    std::string out = num_to_chinese_lower(n);
    if (out.empty()) return "";
    if (!frac.empty()) {
        static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
        out += "点";
        for (char c : frac) out += kDigit[c - '0'];
    }
    return out;
}

inline bool colloquial_money_v677(const std::string &in, std::string &out) {
    out.clear();
    if (in.size() < 4) return false;
    // 只认数字开头的行（可带负号）；汉字开头交给原样透传
    if (!((in[0] >= '0' && in[0] <= '9') || in[0] == '-')) return false;

    static const std::string kKuai = "块";
    static const std::string kMao = "毛";
    static const std::string kJiao = "角";
    static const std::string kHalf = "半";

    // 1) `<num>毛` / `<num>角`
    for (const std::string *u : {&kMao, &kJiao}) {
        if (in.size() > u->size() && in.compare(in.size() - u->size(), u->size(), *u) == 0) {
            const std::string head = in.substr(0, in.size() - u->size());
            const std::string num = read_num_v677(head);
            // 坑：这里不能 return false —— `1块5毛` 也以「毛」结尾，但「毛」属于块的分位，
            // 必须继续往下由「块」分支处理，否则整行退回原样透传。
            if (!num.empty()) {
                out = num + *u;
                return true;
            }
            break;
        }
    }

    // 1.5) `<num>毛<num>` / `<num>角<num>` / `<num>元<num>`：省略分位，口语 `1毛5` = 一毛五
    for (const std::string *u : {&kMao, &kJiao}) {
        const size_t up = in.find(*u);
        if (up != std::string::npos && up > 0 && up + u->size() < in.size()) {
            const std::string headNum = read_num_v677(in.substr(0, up));
            const std::string tailDigits = in.substr(up + u->size());
            if (!headNum.empty() && tailDigits.size() == 1 && tailDigits[0] >= '0' && tailDigits[0] <= '9') {
                static const char *kDigit2[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
                out = headNum + *u + kDigit2[tailDigits[0] - '0'];
                return true;
            }
        }
    }

    // 1.8) `<num>元<digit>`：省略角位，`1元5` → 一元五（`1234元` 已在 8) 货币分支接走，不会到这）
    {
        const std::string kYuan = "元";
        const size_t yp = in.find(kYuan);
        if (yp != std::string::npos && yp > 0 && yp + kYuan.size() + 1 == in.size()) {
            const char d = in[in.size() - 1];
            if (d >= '0' && d <= '9') {
                const std::string headNum = read_num_v677(in.substr(0, yp));
                if (!headNum.empty()) {
                    static const char *kDigit3[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
                    out = headNum + kYuan + kDigit3[d - '0'];
                    return true;
                }
            }
        }
    }

    // 2) 必须含「块」，且「块」不能在开头
    const size_t kp = in.find(kKuai);
    if (kp == std::string::npos || kp == 0) return false;
    const std::string left = in.substr(0, kp);
    const std::string rest = in.substr(kp + kKuai.size());
    const std::string leftNum = read_num_v677(left);
    if (leftNum.empty()) return false;

    if (rest.empty()) {  // `<num>块`
        out = leftNum + kKuai;
        return true;
    }
    if (rest == kHalf) {  // `<num>块半`
        out = leftNum + kKuai + kHalf;
        return true;
    }
    if (rest.size() == kMao.size() && rest.compare(0, kMao.size(), kMao) == 0) {
        out = leftNum + kKuai + kMao;  // `<num>块毛`（少见，按字面读）
        return true;
    }
    // 3) `<num>块<num>[毛|角]` 或 `<num>块<num>`
    std::string mid = rest;
    std::string unitTail;
    if (mid.size() > kMao.size() && mid.compare(mid.size() - kMao.size(), kMao.size(), kMao) == 0) {
        unitTail = kMao;
        mid = mid.substr(0, mid.size() - kMao.size());
    } else if (mid.size() > kJiao.size() && mid.compare(mid.size() - kJiao.size(), kJiao.size(), kJiao) == 0) {
        unitTail = kJiao;
        mid = mid.substr(0, mid.size() - kJiao.size());
    }
    if (mid.empty()) return false;
    // mid 必须是 1-2 位纯数字（角位/分位），`1块5` / `1块05`
    if (mid.size() > 2) return false;
    for (char c : mid)
        if (c < '0' || c > '9') return false;
    static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
    std::string midText;
    if (mid.size() == 2 && mid[0] == '0') {
        midText = "零";
        midText += kDigit[mid[1] - '0'];  // `1块05` → 零五
    } else {
        for (char c : mid) midText += kDigit[c - '0'];
    }
    out = leftNum + kKuai + midText + unitTail;
    return true;
}

// ─── v0.9.677：数量单位省略末位（`3千5` = 三千五 / `1万5` = 一万五 / `1百5` = 一百五）──
// 口语里「三千五」「一万五」几乎不说完整位；以前整行原样透传，而 `3500`/`15000` 能读。
inline bool unit_ellipsis_v677(const std::string &in, std::string &out) {
    out.clear();
    if (in.size() < 5) return false;
    if (!(in[0] >= '0' && in[0] <= '9') && in[0] != '-') return false;
    // 末尾 1 位数字，且它前面紧跟数量单位汉字
    const char last = in[in.size() - 1];
    if (last < '0' || last > '9') return false;
    static const char *kUnits[] = {"千", "百", "万", "亿"};
    for (const char *u : kUnits) {
        const std::string us(u);
        const size_t up = in.size() - 1 - us.size();
        if (up == 0) continue;
        if (in.compare(up, us.size(), us) != 0) continue;
        const std::string headNum = read_num_v677(in.substr(0, up));
        if (headNum.empty()) continue;
        static const char *kDigit[] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
        out = headNum + us + kDigit[last - '0'];
        return true;
    }
    return false;
}

// ─── v0.9.679：成数 / 折扣（`3成` / `2折` / `7.5折`）──────────────────
// 只认「数字 + 成|折」这一最简形态：数字按中文读、单位原样拼回，不改数值
// （`7.5折` → 七点五折，不换算成七五折或七五成）。
inline bool cheng_zhe_v679(const std::string &in, std::string &out) {
    out.clear();
    if (in.size() < 4) return false;  // 「3成」= 1+3 字节
    std::string unit;
    if (in.compare(in.size() - 3, 3, "成") == 0) unit = "成";
    else if (in.compare(in.size() - 3, 3, "折") == 0) unit = "折";
    else return false;
    const std::string head = in.substr(0, in.size() - 3);
    if (head.empty()) return false;
    if (!((head[0] >= '0' && head[0] <= '9') || head[0] == '-')) return false;
    const std::string num = read_num_v677(head);
    if (num.empty()) return false;
    if (head[0] == '-') return false;  // 负折/负成无意义，交给原样透传
    out = num + unit;
    return true;
}

inline bool is_percent_input(const std::string &input) {
    return !percent_to_chinese(input).empty();
}

// ── v0.9.123 统一快速输入入口 ──────────────────────────────────
// 综合判断：给定输入串，返回快速输入候选列表。
// 优先级：日期时间 > 货币 > 单位换算 > 百分比 > 计算器 > 数字转中文
// v0.9.693：两位年份三段日期的判据定义在本文件后部（依赖 numeric_triple_v683），
// 这里先声明，避免为了调用把它搬到前面打乱原有分段。
inline bool short_year_date_v693(const std::string &core, std::string &out);

inline std::vector<std::string> quick_candidates(const std::string &input) {
    std::vector<std::string> result;
    // 1. 日期/时间
    std::string dt = datetime_lookup(input);
    if (!dt.empty()) { result.push_back(dt); return result; }
    // 1.5) v0.9.693：两位年份三段日期（`26/12/26`）。三条路（首列 / 备选 / boost 算式提前退出）
    // 共用 short_year_date_v693()，这里也要挡在计算器前面，否则同一入口只有它给算式。
    {
        std::string shortDate;
        if (short_year_date_v693(input, shortDate)) { result.push_back(shortDate); return result; }
    }
    // 2. 货币
    auto cur = currency_candidates(input);
    if (!cur.empty()) return cur;
    // 3. 单位换算
    auto units = unit_conversion(input);
    if (!units.empty()) return units;
    // 4. 百分比
    std::string pct = percent_to_chinese(input);
    if (!pct.empty()) { result.push_back(pct); return result; }
    // 5. 计算器
    if (is_calculator_input(input)) {
        std::string calc = calculator_eval(input);
        if (!calc.empty()) {
            result.push_back(input + "=" + calc);
            return result;
        }
    }
    // 6. 数字转中文
    auto nums = number_candidates(input);
    if (!nums.empty()) return nums;
    return {};
}

// ─── v0.9.683：书写形式的「另一种读法」────────────────────────────────
// `12/25` 是除法算式，也是 12 月 25 日；`10-20` 是减法，也是 10 到 20。此前只有算式一条路
// （`12/25`→`12/25=0.48`、`10-20`→`10-20=-10`），用户想写日期/范围**没有任何入口**。
// 做法是**只追加备选、绝不改首列**：首列仍是算好的结果（既有输出一字不动，`--top1` 口径与
// 期望表全部不受影响），日期/范围放第 2 候选，用户要就选。
//
// 保守门禁（宁可不给，也不猜错）：
//   - 只认「纯 a/b」「纯 a-b」「纯 a/b/c」三种形态（每段 1-4 位十进制，无符号、无小数点、无括号）；
//   - `a/b` 当月/日：月 1-12、日 1-31；`a-b` 当范围：两端 0-9999 且 b > a；
//   - `a/b/c` 当年/月/日：年 1900-2100、月 1-12、日 1-31；
//   - 任意一段有前导零（`01/02`）不当日期 —— 更像编号，不猜。
inline bool numeric_pair_v683(const std::string &s, std::string &a, std::string &b, char &sep) {
    a.clear();
    b.clear();
    sep = 0;
    for (size_t i = 0; i < s.size(); ++i) {
        char c = s[i];
        if (c >= '0' && c <= '9') {
            if (sep == 0) a.push_back(c); else b.push_back(c);
            if ((sep == 0 ? a.size() : b.size()) > 4) return false;
        } else if ((c == '/' || c == '-') && sep == 0 && !a.empty()) {
            sep = c;
        } else {
            return false;
        }
    }
    return sep != 0 && !a.empty() && !b.empty();
}

inline bool numeric_triple_v683(const std::string &s, std::string &a, std::string &b, std::string &c) {
    a.clear();
    b.clear();
    c.clear();
    int part = 0;
    for (size_t i = 0; i < s.size(); ++i) {
        char ch = s[i];
        if (ch >= '0' && ch <= '9') {
            std::string &dst = (part == 0 ? a : (part == 1 ? b : c));
            dst.push_back(ch);
            if (dst.size() > 4) return false;
        } else if (ch == '/' && part < 2 && !(part == 0 ? a : b).empty()) {
            ++part;
        } else {
            return false;
        }
    }
    return part == 2 && !a.empty() && !b.empty() && !c.empty();
}

// ─── v0.9.693：两位年份的三段日期 ─────────────────────────────────────
// `2026/12/25` 首列就是「2026年12月25日」（4 位年份走 iso_date_lookup），
// 但 `26/12/26` 一直落到算式分支：首列 `0.083333`、日期只在第二候选（v0.9.689 才补的备选）。
// 三段数字不可能是分数（26/12/26 这种写法用户绝不可能是想算除法），`--top1` 拿到
// 0.083333 对用户毫无意义。这里把判据抽成一份共用实现：首列、备选、boost 的算式提前退出
// 全部调它，避免「首列给日期、备选给算式」这种口径分叉。
//
// 保守门禁（宁可少给，不给错的）：
//   - 三段各 ≤2 位；**首段必须 > 12**（`12/12/26` 里 12 既可能是月也可能是 2012，歧义不猜）；
//   - 月 1-12、日 1-31；世纪按 POSIX 惯例：0–49→20xx、50–99→19xx；
//   - 分隔符斜杠与破折号都认（`26-12-26` 与 `26/12/26` 是同一种写法），但**必须一致**，
//     混用（`26/12-26`）不猜。为什么把 `-` 也拉进来：`26-12-26` 此前被当减法算出 `-12`，
//     比「小数」更离谱 —— 用户抄一个日期进来拿到负数，且没有任何日期候选。
inline bool short_year_date_v693(const std::string &core, std::string &out) {
    std::string parts[3];
    char sep = 0;
    int part = 0;
    for (char ch : core) {
        if (ch >= '0' && ch <= '9') {
            parts[part].push_back(ch);
            if (parts[part].size() > 2) return false;
        } else if ((ch == '/' || ch == '-') && part < 2 && !parts[part].empty() &&
                   (sep == 0 || ch == sep)) {
            if (sep == 0) sep = ch;
            ++part;
        } else {
            return false;
        }
    }
    if (part != 2 || parts[0].empty() || parts[1].empty() || parts[2].empty()) return false;
    const int yy = std::stoi(parts[0]), mi = std::stoi(parts[1]), di = std::stoi(parts[2]);
    if (yy <= 12) return false;
    if (mi < 1 || mi > 12 || di < 1 || di > 31) return false;
    const int year = (yy <= 49) ? 2000 + yy : 1900 + yy;
    out = std::to_string(year) + "年" + std::to_string(mi) + "月" + std::to_string(di) + "日";
    return true;
}

// 返回追加的候选（空串表示「不追加」）。
inline std::string alt_reading_v683(const std::string &core) {
    // 年/月/日：2026/12/25
    {
        std::string y, m, d;
        if (numeric_triple_v683(core, y, m, d)) {
            if (y.size() == 4) {
                if (y[0] == '0') return std::string();
                int yi = std::stoi(y), mi = std::stoi(m), di = std::stoi(d);
                if (yi >= 1900 && yi <= 2100 && mi >= 1 && mi <= 12 && di >= 1 && di <= 31)
                    return y + "年" + std::to_string(mi) + "月" + std::to_string(di) + "日";
                return std::string();
            }
            // v0.9.693：两位年份的判据已抽成 short_year_date_v693()（首列也要用同一份，
            // 两边各写一份必然分叉），这里只调它；判据本身没变（见该函数注释）。
            if (y.size() <= 2 && m.size() <= 2 && d.size() <= 2) {
                std::string date;
                if (short_year_date_v693(core, date)) return date;
            }
            return std::string();
        }
    }
    std::string a, b;
    char sep = 0;
    if (!numeric_pair_v683(core, a, b, sep)) return std::string();
    if (a.size() > 1 && a[0] == '0') return std::string();
    if (b.size() > 1 && b[0] == '0') return std::string();
    int ai = std::stoi(a), bi = std::stoi(b);
    if (sep == '/') {
        // 月/日。`3/4` 这类「分子小于分母」的分数写法同样可能是 3 月 4 日，一并给备选。
        if (ai >= 1 && ai <= 12 && bi >= 1 && bi <= 31 && b.size() <= 2)
            return a + "月" + b + "日";
        return std::string();
    }
    // 范围：`10-20` → 10 到 20（b 必须大于 a，否则不是范围）
    if (bi > ai) return a + "到" + b;
    return std::string();
}
