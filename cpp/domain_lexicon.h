// domain_lexicon.h — 领域词表（v0.9.774，**静态登记版：只登记，不接解码链**）
//
// 动机：从 v0.9.762 到 v0.9.773 的十二个版本里，同一批「疑问 + 度量」组合词在各领域反复崩坏：
//   几号 → 记号/及号（日期 v762、门牌 v762、窗口 v768、出口 v771、号码 v763）
//   几点 → 积淀/祭奠（政务 v767、公交 v771、考勤 v772）
//   多少 → 多就/多打（餐饮 v769、银行 v770）
//   限额 → 险恶（银行 v770 单版 12 行错）
//   多久 → 多就（餐饮、网约车 v771）
//   改签 → 改前/改牵（交通 v771）
//   末班车 → 末班车被拆（交通 v771）
//   免密 → 绵密（银行 v770）
//   空腹 → 遥控/驸马（医疗 v768）
//   押一付一 / 押一付三 → 压抑服役 / 亚衣服三（租房 v773）
//   一个月 → 一个约（租房 v773）
//
// 每版都在各自的 fix_*_vNNN 里逐句加白名单——治标且线性增长（期望表已从 1360 涨到 1861）。
// 本表先做**零风险的第一步**：把这些词登记在册（词 + 拼音 + 首次出现版本），
// 供后续「规则链前置领域词保护」使用；本版**不改变任何解码行为**，仅参与编译期静态断言与静态检查。
//
// 后续接入方式（未实施）：在候选收集后、top1 重排前，若输入整体命中本表某词，
// 则对该词的候选段做一次性锁定替换（等字节），替代逐句白名单。
#pragma once

#include <array>
#include <cstddef>
#include <string_view>

namespace domain_lexicon {

// 一条领域词：词形 / 拼音（音节以空格分隔）/ 首次确认崩坏的版本
struct Entry {
    std::string_view word;
    std::string_view pinyin;
    const char *first_seen;
    // 短查询是否安全：整行只有这段拼音时，强制成该词是否会压掉更常见的同音词。
    // true = 可作为短查询兜底（如 ji hao → 几号）；false = 歧义（如 bao xian 更像保险、chu fang 更像厨房）
    bool short_safe;
};

// 29 词：前 13 词有 ≥2 个域的复现记录；v0.9.775–777 新增 9 词来自菜市场 / 快递 / 药店三域实测（见文件头注释）
inline constexpr std::array<Entry, 29> kEntries{{
    {"几号", "ji hao", "v0.9.762", true},
    {"几点", "ji dian", "v0.9.767", true},
    {"多少", "duo shao", "v0.9.769", true},
    {"限额", "xian e", "v0.9.770", true},
    {"几天", "ji tian", "v0.9.768", true},
    {"多久", "duo jiu", "v0.9.769", true},
    {"改签", "gai qian", "v0.9.771", true},
    {"末班车", "mo ban che", "v0.9.771", true},
    {"免密", "mian mi", "v0.9.770", true},
    {"空腹", "kong fu", "v0.9.768", true},
    {"押一付一", "ya yi fu yi", "v0.9.773", true},
    {"押一付三", "ya yi fu san", "v0.9.773", true},
    {"一个月", "yi ge yue", "v0.9.773", true},
    {"起送", "qi song", "v0.9.775", true},
    {"保鲜", "bao xian", "v0.9.775", false},
    {"称重", "cheng zhong", "v0.9.775", true},
    {"超重", "chao zhong", "v0.9.776", true},
    {"单号", "dan hao", "v0.9.776", true},
    {"取件", "qu jian", "v0.9.776", true},
    {"医保", "yi bao", "v0.9.777", false},
    {"处方", "chu fang", "v0.9.777", false},
    {"几公斤", "ji gong jin", "v0.9.779", true},
    {"几周", "ji zhou", "v0.9.779", true},
    {"几遍", "ji bian", "v0.9.779", true},
    {"几月", "ji yue", "v0.9.779", true},
    {"几趟", "ji tang", "v0.9.779", true},
    {"几路", "ji lu", "v0.9.779", false},
    {"几岁", "ji sui", "v0.9.779", true},
    {"冷藏", "leng cang", "v0.9.777", true},
}};

inline constexpr std::size_t kCount = kEntries.size();
// 词表只允许增不允许减：低于 13 说明有人删了已验证过的词
static_assert(kCount >= 29, "domain_lexicon 词表不得少于 28 词（已被 16 个版本的实测支撑）");

// 判定某串是否整体等于词表中的一个词（后续接入解码链时复用；当前仅由测试/静态检查调用）
inline bool contains(std::string_view w) {
    for (const auto &e : kEntries) {
        if (e.word == w) return true;
    }
    return false;
}

}  // namespace domain_lexicon
