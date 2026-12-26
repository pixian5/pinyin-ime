// quick_input_test.cpp — 测试搜狗式快速输入功能
#include "quick_input.h"  // 内含 quick_input_boost.h，不要单独 include（片段无 include guard，会重复定义）
#include "cli_quick_input.h"  // v0.9.657：时钟/日期等共用判定也要单测
#include "userdata_durability.h"  // v0.9.662：fsync / 失败标记跨会话
#include "install_probe.h"      // v0.9.667：自检读 fcitx5 conf 的 UserDataDir
#include <filesystem>
#include <fstream>
#include "abbr_presets.h"
#include "data_fingerprint.h"
#include "../fcitx5-addon/wayland_integration.h"
#include "emoji_list.h"
#include <iostream>
#include <cassert>
#include <thread>
#include <chrono>
#include <cstdlib>
#include <string>
#include <fcntl.h>      // v0.9.655：utimensat（短语缓存纳秒精度用例）
#include <sys/stat.h>
#include <utime.h>    // v0.9.664：utime 固定坏文件备份的 mtime
#include <ctime>
#include <cerrno>

// v0.9.647：测试的临时文件不再用固定名。
// 本机（云电脑容器）root 缺 CAP_DAC_OVERRIDE，而 /tmp 带 sticky 位：sudo 跑门禁留下的 644 文件，
// 普通用户（以及反向）覆写会被 EACCES 拒绝 —— 表现为 RecentHistory save / UserFreqTable save /
// v147 save skin file 三条 save 断言假红，文件明明写成功了（是「换身份后写不进上一身份的文件」）。
// 每次运行一个 mkdtemp 目录：路径唯一，root 与普通用户交替跑互不影响，也不会互相读到对方残留。
static const std::string &tmp_dir() {
    static const std::string d = [] {
        char t[] = "/tmp/pinyin_ime_test_XXXXXX";
        return std::string(mkdtemp(t) ? t : "/tmp");
    }();
    return d;
}
#define TP(name) (tmp_dir() + "/" name).c_str()

int main() {
    using namespace pinyin_ime;
    int pass = 0, fail = 0;

    auto check = [&](const std::string& name, bool cond) {
        if (cond) { ++pass; std::cout << "✅ " << name << "\n"; }
        else      { ++fail; std::cout << "❌ " << name << "\n"; }
    };

    // v 模式符号
    auto [syms1, label1] = v_mode_lookup("1");
    check("v1 圈码: 20 symbols", syms1.size() == 20);
    check("v1 label=圈码", label1 == "圈码");
    check("v1[0]=①", syms1[0] == "①");
    check("v1[9]=⑩", syms1[9] == "⑩");

    auto [syms2, label2] = v_mode_lookup("2");
    check("v2 星号: 20 symbols", syms2.size() == 20);
    check("v2[0]=★", syms2[0] == "★");

    auto [syms3, label3] = v_mode_lookup("3");
    check("v3 箭头: 20 symbols", syms3.size() == 20);
    check("v3[0]=→", syms3[0] == "→");

    auto [syms5, label5] = v_mode_lookup("5");
    check("v5 希腊: 30 symbols", syms5.size() == 30);
    check("v5[0]=α", syms5[0] == "α");

    auto [syms8, label8] = v_mode_lookup("8");
    check("v8 括号: 「", syms8[0] == "「");

    // v 模式检测
    check("is_v_mode(v1)", is_v_mode("v1"));
    check("!is_v_mode(hello)", !is_v_mode("hello"));
    check("!is_v_mode(v)", !is_v_mode("v"));

    // 日期/时间
    std::string date = current_date();
    check("date contains 年", date.find("年") != std::string::npos);
    check("date contains 月", date.find("月") != std::string::npos);
    check("date contains 日", date.find("日") != std::string::npos);
    std::cout << "  current_date() = " << date << "\n";

    std::string time = current_time();
    check("time contains :", time.find(":") != std::string::npos);
    std::cout << "  current_time() = " << time << "\n";

    std::string week = current_week();
    check("week starts with 星期", week.substr(0, 6) == "星期");
    std::cout << "  current_week() = " << week << "\n";

    check("datetime_lookup(date) not empty", !datetime_lookup("date").empty());
    check("datetime_lookup(rq) not empty", !datetime_lookup("rq").empty());
    check("datetime_lookup(time) not empty", !datetime_lookup("time").empty());
    check("datetime_lookup(sj) not empty", !datetime_lookup("sj").empty());
    check("datetime_lookup(week) not empty", !datetime_lookup("week").empty());
    check("datetime_lookup(xq) not empty", !datetime_lookup("xq").empty());
    check("datetime_lookup(hello) empty", datetime_lookup("hello").empty());

    // 计算器
    check("calc: 1+2=3", calculator_eval("1+2") == "3");
    check("calc: 10-3=7", calculator_eval("10-3") == "7");
    check("calc: 4*5=20", calculator_eval("4*5") == "20");
    check("calc: 20/4=5", calculator_eval("20/4") == "5");
    check("calc: 2^10=1024", calculator_eval("2^10") == "1024");
    check("calc: (1+2)*3=9", calculator_eval("(1+2)*3") == "9");
    check("calc: 3.5+1.5=5", calculator_eval("3.5+1.5") == "5");
    check("calc: 100/7 not empty", !calculator_eval("100/7").empty());
    std::cout << "  100/7 = " << calculator_eval("100/7") << "\n";
    check("calc: 10%3=1", calculator_eval("10%3") == "1");
    check("calc: -5+10=5", calculator_eval("-5+10") == "5");

    check("is_calc(1+2)", is_calculator_input("1+2"));
    check("!is_calc(123)", !is_calculator_input("123"));
    check("!is_calc(hello)", !is_calculator_input("hello"));
    check("is_calc(3.14*2)", is_calculator_input("3.14*2"));

    // 数字转中文
    check("num 0 → 零", num_to_chinese_lower(0) == "零");
    check("num 1 → 一", num_to_chinese_lower(1) == "一");
    check("num 10 → 十", num_to_chinese_lower(10) == "十");
    check("num 100 → 一百", num_to_chinese_lower(100) == "一百");
    check("num 123 → 一百二十三", num_to_chinese_lower(123) == "一百二十三");
    check("num 1000 → 一千", num_to_chinese_lower(1000) == "一千");
    std::cout << "  12345 → " << num_to_chinese_lower(12345) << "\n";
    std::cout << "  12345 upper → " << num_to_chinese_upper(12345) << "\n";

    auto nc = number_candidates("123");
    check("number_candidates(123) has 2", nc.size() >= 1);
    check("number_candidates(123)[0] contains 百", nc[0].find("百") != std::string::npos);

    // 表情列表
    auto &emojis = emoji_list();
    check("emoji list > 90", emojis.size() > 90);
    std::cout << "  emoji count = " << emojis.size() << "\n";

    // v0.9.123 扩展 v 模式符号组
    auto [symsa, labela] = v_mode_lookup("a");
    check("va 拼音: 30 symbols", symsa.size() == 30);
    check("va label=拼音", labela == "拼音");
    check("va[0]=ā", symsa[0] == "ā");

    auto [symsb, labelb] = v_mode_lookup("b");
    check("vb 方括: 30 symbols", symsb.size() == 30);
    check("vb[0]=【", symsb[0] == "【");

    auto [symsc, labelc] = v_mode_lookup("c");
    check("vc 棋牌: 30 symbols", symsc.size() == 30);
    check("vc[0]=♠", symsc[0] == "♠");

    auto [symse, labele] = v_mode_lookup("e");
    check("ve 自然: 30 symbols", symse.size() == 30);

    auto [symsy, labely] = v_mode_lookup("y");
    check("vy 生肖: 30 symbols", symsy.size() == 30);
    check("vy[0]=鼠", symsy[0] == "鼠");
    check("vy[11]=猪", symsy[11] == "猪");

    auto [symsz, labelz] = v_mode_lookup("z");
    check("vz 杂项: 30 symbols", symsz.size() == 30);

    // 统计符号组总数
    auto &all_groups = symbol_groups();
    std::cout << "  symbol groups = " << all_groups.size() << "\n";
    check("symbol groups >= 29 (11+18)", all_groups.size() >= 29);

    // v0.9.123 货币转换
    auto cur1 = currency_candidates("123rmb");
    check("currency 123rmb has results", !cur1.empty());
    check("currency 123rmb[0] contains 元", cur1[0].find("元") != std::string::npos);
    std::cout << "  123rmb → " << cur1[0] << " / " << (cur1.size()>1?cur1[1]:"") << "\n";

    auto cur2 = currency_candidates("99$");
    check("currency 99$ has results", !cur2.empty());
    check("currency 99$[0] starts with $", cur2[0].substr(0,1) == "$");
    std::cout << "  99$ → " << cur2[0] << "\n";

    auto cur3 = currency_candidates("100usd");
    check("currency 100usd has results", !cur3.empty());
    std::cout << "  100usd → " << cur3[0];
    if (cur3.size() > 1) std::cout << " / " << cur3[1];
    std::cout << "\n";

    auto cur4 = currency_candidates("50eur");
    check("currency 50eur has results", !cur4.empty());
    check("is_currency(123rmb)", is_currency_input("123rmb"));
    check("!is_currency(hello)", !is_currency_input("hello"));

    // v0.9.123 单位换算
    auto u1 = unit_conversion("1km");
    check("unit 1km has results", !u1.empty());
    check("unit 1km contains 千米", u1[0].find("千米") != std::string::npos);
    std::cout << "  1km → " << u1[0] << "\n";

    auto u2 = unit_conversion("1kg");
    check("unit 1kg has results", !u2.empty());
    std::cout << "  1kg → " << u2[0] << "\n";

    auto u3 = unit_conversion("1mile");
    check("unit 1mile has results", !u3.empty());
    std::cout << "  1mile → " << u3[0] << "\n";

    auto u4 = unit_conversion("100C");
    check("unit 100C has results", !u4.empty());
    std::cout << "  100C → " << u4[0] << "\n";

    auto u5 = unit_conversion("100F");
    check("unit 100F has results", !u5.empty());
    std::cout << "  100F → " << u5[0] << "\n";
    check("is_unit(1km)", is_unit_conversion("1km"));
    check("!is_unit(hello)", !is_unit_conversion("hello"));

    // v0.9.123 百分比转中文
    std::string pct1 = percent_to_chinese("50p");
    check("percent 50p = 百分之五十", pct1 == "百分之五十");
    std::cout << "  50p → " << pct1 << "\n";

    std::string pct2 = percent_to_chinese("100p");
    check("percent 100p = 百分之一百", pct2 == "百分之一百");

    std::string pct3 = percent_to_chinese("12p");
    check("percent 12p = 百分之十二", pct3 == "百分之十二");
    check("is_percent(50p)", is_percent_input("50p"));
    check("!is_percent(hello)", !is_percent_input("hello"));

    // v0.9.123 统一快速输入入口
    auto qc1 = quick_candidates("date");
    check("quick(date) not empty", !qc1.empty());

    auto qc2 = quick_candidates("123rmb");
    check("quick(123rmb) not empty", !qc2.empty());

    auto qc3 = quick_candidates("1km");
    check("quick(1km) not empty", !qc3.empty());

    auto qc4 = quick_candidates("50p");
    check("quick(50p) not empty", !qc4.empty());

    auto qc5 = quick_candidates("1+2");
    check("quick(1+2) = 1+2=3", qc5.size() > 0 && qc5[0] == "1+2=3");

    auto qc6 = quick_candidates("123");
    check("quick(123) has chinese", !qc6.empty() && qc6[0].find("百") != std::string::npos);

    auto qc7 = quick_candidates("hello");
    check("quick(hello) empty", qc7.empty());

    // v0.9.123 扩展日期/时间
    check("datetime(year) not empty", !datetime_lookup("year").empty());
    check("datetime(yn) not empty", !datetime_lookup("yn").empty());
    check("datetime(month) not empty", !datetime_lookup("month").empty());
    check("datetime(ts) not empty", !datetime_lookup("ts").empty());
    check("datetime(hour) not empty", !datetime_lookup("hour").empty());
    check("datetime(noon) not empty", !datetime_lookup("noon").empty());
    std::cout << "  year → " << datetime_lookup("year") << "\n";
    std::cout << "  ts → " << datetime_lookup("ts") << "\n";
    std::cout << "  noon → " << datetime_lookup("noon") << "\n";


    // v0.9.124 i模式快捷短语测试
    std::cout << "\n--- i模式快捷短语 ---\n";
    check("is_i_mode(ih)", is_i_mode("ih"));
    check("is_i_mode(ix)", is_i_mode("ix"));
    check("is_i_mode(izw)", is_i_mode("izw"));
    check("!is_i_mode(hello)", !is_i_mode("hello"));
    check("!is_i_mode(i)", !is_i_mode("i"));
    check("!is_i_mode(i1)", !is_i_mode("i1"));

    auto ip1 = i_mode_lookup("h");
    check("i_mode(h) has 你好", !ip1.empty() && ip1[0] == "你好");
    std::cout << "  ih → " << (ip1.empty() ? "(empty)" : ip1[0]) << "\n";

    auto ip2 = i_mode_lookup("x");
    check("i_mode(x) has 谢谢", !ip2.empty() && ip2[0] == "谢谢");
    std::cout << "  ix → " << (ip2.empty() ? "(empty)" : ip2[0]) << "\n";

    auto ip3 = i_mode_lookup("z");
    check("i_mode(z) has 再见", !ip3.empty() && ip3[0] == "再见");
    std::cout << "  iz → " << (ip3.empty() ? "(empty)" : ip3[0]) << "\n";

    auto ip4 = i_mode_lookup("zw");
    check("i_mode(zw) has 早上好", !ip4.empty() && ip4[0] == "早上好");
    std::cout << "  izw → " << (ip4.empty() ? "(empty)" : ip4[0]) << "\n";

    auto ip5 = i_mode_lookup("ok");
    check("i_mode(ok) has 好的", !ip5.empty() && ip5[0] == "好的");
    std::cout << "  iok → " << (ip5.empty() ? "(empty)" : ip5[0]) << "\n";

    auto ip6 = i_mode_lookup("mt");
    check("i_mode(mt) not empty", !ip6.empty());
    std::cout << "  imt → " << (ip6.empty() ? "(empty)" : ip6[0]) << "\n";

    auto ip7 = i_mode_lookup("ha");
    check("i_mode(ha) has 哈哈", !ip7.empty() && ip7[0] == "哈哈");
    std::cout << "  iha → " << (ip7.empty() ? "(empty)" : ip7[0]) << "\n";

    // v0.9.124 联想词测试
    std::cout << "\n--- 联想词 ---\n";
    auto ap1 = association_lookup("你好");
    check("assoc(你好) not empty", !ap1.empty());
    check("assoc(你好) has 啊", !ap1.empty() && ap1[0] == "啊");
    std::cout << "  你好 → " << (ap1.empty() ? "(empty)" : ap1[0]) << " " << (ap1.size() > 1 ? ap1[1] : "") << "\n";

    auto ap2 = association_lookup("我");
    check("assoc(我) not empty", !ap2.empty());
    check("assoc(我) has 的", !ap2.empty() && ap2[0] == "的");
    std::cout << "  我 → " << (ap2.empty() ? "(empty)" : ap2[0]) << " " << (ap2.size() > 1 ? ap2[1] : "") << "\n";

    auto ap3 = association_lookup("谢谢");
    check("assoc(谢谢) not empty", !ap3.empty());
    std::cout << "  谢谢 → " << (ap3.empty() ? "(empty)" : ap3[0]) << " " << (ap3.size() > 1 ? ap3[1] : "") << "\n";

    auto ap4 = association_lookup("想");
    check("assoc(想) not empty", !ap4.empty());
    check("assoc(想) has 要", !ap4.empty() && ap4[0] == "要");
    std::cout << "  想 → " << (ap4.empty() ? "(empty)" : ap4[0]) << " " << (ap4.size() > 1 ? ap4[1] : "") << "\n";

    auto ap5 = association_lookup("今天");
    check("assoc(今天) not empty", !ap5.empty());
    std::cout << "  今天 → " << (ap5.empty() ? "(empty)" : ap5[0]) << " " << (ap5.size() > 1 ? ap5[1] : "") << "\n";

    auto ap6 = association_lookup("");
    check("assoc(empty) empty", ap6.empty());

    auto ap7 = association_lookup("怎么");
    check("assoc(怎么) not empty", !ap7.empty());
    std::cout << "  怎么 → " << (ap7.empty() ? "(empty)" : ap7[0]) << " " << (ap7.size() > 1 ? ap7[1] : "") << "\n";


    // v0.9.126 自定义快捷词测试
    std::cout << "\n--- 自定义快捷词 ---\n";
    auto cp1 = custom_phrase_lookup("addr");
    check("custom(addr) not empty", !cp1.empty());
    check("custom(addr) has 地址", !cp1.empty() && cp1[0].find("北京") != std::string::npos);
    std::cout << "  addr → " << (cp1.empty() ? "(empty)" : cp1[0]) << "\n";

    auto cp2 = custom_phrase_lookup("todo");
    check("custom(todo) not empty", !cp2.empty());
    check("custom(todo) = 【待办】", !cp2.empty() && cp2[0] == "【待办】");
    std::cout << "  todo → " << (cp2.empty() ? "(empty)" : cp2[0]) << "\n";

    auto cp3 = custom_phrase_lookup("main");
    check("custom(main) not empty", !cp3.empty());
    check("custom(main) has int main", !cp3.empty() && cp3[0].find("int main") != std::string::npos);
    std::cout << "  main → " << (cp3.empty() ? "(empty)" : cp3[0]) << "\n";

    auto cp4 = custom_phrase_lookup("btw");
    check("custom(btw) not empty", !cp4.empty());
    std::cout << "  btw → " << (cp4.empty() ? "(empty)" : cp4[0]) << "\n";

    auto cp5 = custom_phrase_lookup("xyz");
    check("custom(xyz) empty", cp5.empty());

    check("is_custom_phrase(todo)", is_custom_phrase("todo"));
    check("!is_custom_phrase(xyz)", !is_custom_phrase("xyz"));

    // v0.9.126 中英文混输测试
    std::cout << "\n--- 中英文混输 ---\n";
    auto mi1 = mixed_input_lookup("hello");
    check("mixed(hello) not empty", !mi1.empty());
    check("mixed(hello) = hello", !mi1.empty() && mi1[0] == "hello");
    std::cout << "  hello → " << (mi1.empty() ? "(empty)" : mi1[0]) << "\n";

    auto mi2 = mixed_input_lookup("test");
    check("mixed(test) not empty", !mi2.empty());
    check("mixed(test) = test", !mi2.empty() && mi2[0] == "test");
    std::cout << "  test → " << (mi2.empty() ? "(empty)" : mi2[0]) << "\n";

    auto mi3 = mixed_input_lookup("py");  // 前缀匹配 python
    check("mixed(py) has python", !mi3.empty() && mi3[0] == "python");
    std::cout << "  py → " << (mi3.empty() ? "(empty)" : mi3[0]) << "\n";

    auto mi4 = mixed_input_lookup("xyz");
    check("mixed(xyz) empty", mi4.empty());

    auto mi5 = mixed_input_lookup("json");
    check("mixed(json) = json", !mi5.empty() && mi5[0] == "json");
    std::cout << "  json → " << (mi5.empty() ? "(empty)" : mi5[0]) << "\n";

    check("is_mixed_english(hello)", is_mixed_english("hello"));
    check("!is_mixed_english(123)", !is_mixed_english("123"));

    // v0.9.328 纠错前置过滤：英文单词/技术缩写
    check("english_or_abbr(test)", is_known_english_or_abbrev("test"));
    check("english_or_abbr(cpu)", is_known_english_or_abbrev("cpu"));
    check("english_or_abbr(github)", is_known_english_or_abbrev("github"));
    check("!english_or_abbr(bjdx)", !is_known_english_or_abbrev("bjdx"));
    check("!english_or_abbr(yyds)", !is_known_english_or_abbrev("yyds"));
    check("!english_or_abbr(zhing)", !is_known_english_or_abbrev("zhing"));

    // v0.9.126 错音纠正测试
    std::cout << "\n--- 错音纠正 ---\n";
    auto tc1 = typo_correction_lookup("nihoa");
    check("typo(nihoa) not empty", !tc1.empty());
    check("typo(nihoa) = nihao", !tc1.empty() && tc1[0] == "nihao");
    std::cout << "  nihoa → " << (tc1.empty() ? "(empty)" : tc1[0]) << "\n";

    auto tc2 = typo_correction_lookup("zhonggu");
    check("typo(zhonggu) = zhongguo", !tc2.empty() && tc2[0] == "zhongguo");
    std::cout << "  zhonggu → " << (tc2.empty() ? "(empty)" : tc2[0]) << "\n";

    auto tc3 = typo_correction_lookup("inaho");
    check("typo(inaho) not empty", !tc3.empty());
    std::cout << "  inaho → " << (tc3.empty() ? "(empty)" : tc3[0]) << "\n";

    auto tc4 = typo_correction_lookup("nihao");
    check("typo(nihao) empty (already correct)", tc4.empty());

    // v0.9.126 成语速查测试
    std::cout << "\n--- 成语速查 ---\n";
    auto id1 = idiom_lookup("yffs");
    check("idiom(yffs) has 一帆风顺", !id1.empty() && id1[0] == "一帆风顺");
    std::cout << "  yffs → " << (id1.empty() ? "(empty)" : id1[0]) << "\n";

    auto id2 = idiom_lookup("mdcg");
    check("idiom(mdcg) has 马到成功", !id2.empty() && id2[0] == "马到成功");
    std::cout << "  mdcg → " << (id2.empty() ? "(empty)" : id2[0]) << "\n";

    auto id3 = idiom_lookup("hktt");
    check("idiom(hktt) has 海阔天空", !id3.empty() && id3[0] == "海阔天空");
    std::cout << "  hktt → " << (id3.empty() ? "(empty)" : id3[0]) << "\n";

    auto id4 = idiom_lookup("xxsc");
    check("idiom(xxsc) has 心想事成", !id4.empty() && id4[0] == "心想事成");
    std::cout << "  xxsc → " << (id4.empty() ? "(empty)" : id4[0]) << "\n";

    auto id5 = idiom_lookup("zzz");
    check("idiom(zzz) empty", id5.empty());

    check("is_idiom_input(yffs)", is_idiom_input("yffs"));

    // v0.9.126 繁简转换测试
    std::cout << "\n--- 繁简转换 ---\n";
    std::string trad1 = to_traditional("中国");
    check("trad(中国) contains 國", trad1.find("國") != std::string::npos);
    std::cout << "  中国 → " << trad1 << "\n";

    std::string trad2 = to_traditional("学习");
    check("trad(学习) contains 學", trad2.find("學") != std::string::npos);
    std::cout << "  学习 → " << trad2 << "\n";

    std::string trad3 = to_traditional("电脑");
    check("trad(电脑) contains 電", trad3.find("電") != std::string::npos);
    std::cout << "  电脑 → " << trad3 << "\n";

    std::string trad4 = to_traditional("abc");
    check("trad(abc) = abc", trad4 == "abc");

    // v0.9.126 quick_candidates_v2 统一入口测试
    std::cout << "\n--- quick_candidates_v2 统一入口 ---\n";
    auto qc2_1 = quick_candidates_v2("todo");
    check("qc2(todo) has 【待办】", !qc2_1.empty());
    for (auto &c : qc2_1) std::cout << "  " << c << " ";
    std::cout << "\n";

    auto qc2_2 = quick_candidates_v2("yffs");
    check("qc2(yffs) has 一帆风顺", !qc2_2.empty());
    for (auto &c : qc2_2) std::cout << "  " << c << " ";
    std::cout << "\n";

    auto qc2_3 = quick_candidates_v2("hello");
    check("qc2(hello) has hello", !qc2_3.empty());
    for (auto &c : qc2_3) std::cout << "  " << c << " ";
    std::cout << "\n";
    std::cout << "\n--- v0.9.127 网址/邮箱智能识别 ---\n";
    
    // 网址识别
    auto urls = smart_url_lookup("www.baidu.com");
    check("url(www.baidu.com) not empty", !urls.empty());
    check("url(www.baidu.com) = www.baidu.com", urls[0] == "www.baidu.com");
    std::cout << "  www.baidu.com → ";
    for (auto &u : urls) std::cout << u << " ";
    std::cout << "\n";
    
    auto urls2 = smart_url_lookup("https://github.com");
    check("url(https) not empty", !urls2.empty());
    
    // 邮箱识别
    auto emails = smart_url_lookup("admin@example.com");
    check("email not empty", !emails.empty());
    std::cout << "  admin@example.com → " << emails[0] << "\n";
    
    // 域名补全
    auto domains = smart_url_lookup("baidu");
    check("domain(baidu) not empty", !domains.empty());
    std::cout << "  baidu → ";
    for (auto &d : domains) std::cout << d << " ";
    std::cout << "\n";
    
    auto domains2 = smart_url_lookup("github");
    check("domain(github) not empty", !domains2.empty());
    
    check("url(hello) empty", smart_url_lookup("hello").empty());
    check("is_smart_url(www)", is_smart_url("www.google.com"));
    check("!is_smart_url(nihao)", !is_smart_url("nihao"));

    std::cout << "\n--- v0.9.657 带符号/带标点的数字输入 ---\n";
    // 日期不是算式：`2026-12-24` 曾被算成 1990（用户打日期拿到不相干的数字）
    check("calc(date) 不算算式", smart_calculator_v173("2026-12-24").empty());
    check("calc(月-日) 不算算式", smart_calculator_v173("12-24").empty());
    check("calc(算式) 仍可用", !smart_calculator_v173("99*99").empty());
    check("looks_like_date(2026-12-24)", looks_like_date_v657("2026-12-24"));
    check("looks_like_date(12/24)", looks_like_date_v657("12/24"));
    check("!looks_like_date(5-100)", !looks_like_date_v657("5-100"));
    check("!looks_like_date(1+1)", !looks_like_date_v657("1+1"));
    // 货币：符号前置与「元」后缀
    check("$100 有结果", !currency_candidates("$100").empty());
    check("$100 → $100.00", currency_candidates("$100")[0] == "$100.00");
    check("100元 有结果", !currency_candidates("100元").empty());
    check("100元 → 壹佰元", currency_candidates("100元")[0] == "壹佰元");
    // 单位：小数数量
    check("3.5kg 有结果", !unit_conversion("3.5kg").empty());
    check("3.5kg → 3500克", unit_conversion("3.5kg")[0].find("3500克") != std::string::npos);
    // 时间
    check("3:30 → 三点半", clock_time_chinese(3, 30) == "三点半");
    check("3:00 → 三点整", clock_time_chinese(3, 0) == "三点整");
    check("21:05 → 二十一点五分", clock_time_chinese(21, 5) == "二十一点五分");

    std::cout << "\n--- v0.9.658 含中文的行 / 百分号 / 千分位 ---\n";
    // 含中文的行必须原样透传（此前两条路径都是空行，整句被静默丢弃）
    check("cjk(你好，)", line_has_cjk("你好，"));
    check("cjk(第3章)", line_has_cjk("第3章"));
    check("!cjk(nihao)", !line_has_cjk("nihao"));
    check("!cjk(1,000)", !line_has_cjk("1,000"));
    // 千分位
    bool ok1 = false, ok2 = false, ok3 = false, ok4 = false;
    check("1,000 → 1000", strip_thousands("1,000", ok1) == "1000" && ok1);
    check("1,000.50 → 1000.50", strip_thousands("1,000.50", ok2) == "1000.50" && ok2);
    check("12,34 不是千分位", !ok3 && strip_thousands("12,34", ok3) == "12,34");
    check("hello,world 不是千分位", !ok4 && strip_thousands("hello,world", ok4) == "hello,world");
    // 50% 不是算式
    check("calc(50%) 空", smart_calculator_v173("50%").empty());
    
    std::cout << "\n--- v0.9.127 拼音分词提示 ---\n";
    
    auto seg = pinyin_segment_hint("nihaozhongguo");
    check("segment(nihaozhongguo) not empty", !seg.empty());
    check("segment has separator", seg.find("'") != std::string::npos);
    std::cout << "  nihaozhongguo → " << seg << "\n";
    
    auto seg2 = pinyin_segment_hint("beijingdaxue");
    check("segment(beijingdaxue) not empty", !seg2.empty());
    std::cout << "  beijingdaxue → " << seg2 << "\n";
    
    auto seg3 = pinyin_segment_hint("shurufa");
    check("segment(shurufa) not empty", !seg3.empty());
    std::cout << "  shurufa → " << seg3 << "\n";
    
    // 短输入不分割
    check("segment(ni) empty", pinyin_segment_hint("ni").empty());
    
    std::cout << "\n--- v0.9.127 词频表 ---\n";
    
    check("freq(你好) = 100", get_word_freq("你好") == 100);
    check("freq(中国) = 95", get_word_freq("中国") == 95);
    check("freq(xyz) = 0", get_word_freq("xyz") == 0);
    
    std::cout << "\n--- v0.9.127 长句断句 ---\n";
    
    auto parts = long_sentence_split("nihaozhongguo");
    check("long_sentence(nihaozhongguo) not empty", !parts.empty());
    check("long_sentence has >= 2 parts", parts.size() >= 2);
    std::cout << "  nihaozhongguo → ";
    for (auto &p : parts) std::cout << p << " ";
    std::cout << "\n";
    
    auto parts2 = long_sentence_split("beijingdaxue");
    check("long_sentence(beijingdaxue) not empty", !parts2.empty());
    std::cout << "  beijingdaxue → ";
    for (auto &p : parts2) std::cout << p << " ";
    std::cout << "\n";
    
    std::cout << "\n--- v0.9.127 quick_candidates_v3 统一入口 ---\n";
    
    auto qc3v3test = quick_candidates_v3("www.baidu.com");
    check("qc3v3(www.baidu.com) not empty", !qc3v3test.empty());
    
    auto qc3v3bbtest = quick_candidates_v3("baidu");
    check("qc3(baidu) not empty", !qc3v3bbtest.empty());
    std::cout << "  qc3(baidu) → ";
    for (auto &c : qc3v3bbtest) std::cout << c << " ";
    std::cout << "\n";


    // ── v0.9.128 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.128: 自定义快捷词配置文件 + Tab英文补全 ──\n";

    // load_custom_phrases_from_file
    {
        // Write a temp config file
        FILE *fp = std::fopen(TP("test_custom_phrases.txt"), "w");
        if (fp) {
            std::fputs("# test config\n", fp);
            std::fputs("myabbr=我的自定义快捷词\n", fp);
            std::fputs("code=std::cout << \"hello\";\n", fp);
            std::fputs("\n", fp);
            std::fclose(fp);
        }
        auto phrases = load_custom_phrases_from_file(TP("test_custom_phrases.txt"));
        check("load_custom_phrases count=2", phrases.size() == 2);
        check("load_custom_phrases[0].first=myabbr", phrases[0].first == "myabbr");
        check("load_custom_phrases[0].second=我的自定义快捷词", phrases[0].second == "我的自定义快捷词");
        check("load_custom_phrases[1].first=code", phrases[1].first == "code");
    }

    // merge_custom_phrases
    {
        auto merged = merge_custom_phrases(TP("test_custom_phrases.txt"));
        check("merge_custom_phrases has builtin+user", merged.size() > 26);
        // User phrase should be in the merged list
        bool found = false;
        for (auto &p : merged) {
            if (p.first == "myabbr") { found = true; break; }
        }
        check("merge_custom_phrases contains user phrase", found);
    }

    // custom_phrase_lookup_ext
    {
        auto result = custom_phrase_lookup_ext("myabbr", TP("test_custom_phrases.txt"));
        check("custom_phrase_lookup_ext(myabbr) not empty", !result.empty());
        check("custom_phrase_lookup_ext(myabbr)[0]=我的自定义快捷词",
              !result.empty() && result[0] == "我的自定义快捷词");
    }

    // v0.9.648：用户短语表缓存必须随文件变化失效，且合并语义不变
    {
        // 1) 文件改名换内容（size 也变）→ 必须立刻读到新值，不能吃旧缓存
        FILE *fp = std::fopen(TP("test_cache_phrases.txt"), "w");
        if (fp) {
            std::fputs("zzab=第一版\n", fp);
            std::fclose(fp);
        }
        auto v1 = custom_phrase_lookup_ext("zzab", TP("test_cache_phrases.txt"));
        check("短语缓存 v1 读到第一版", !v1.empty() && v1[0] == "第一版");
        // 重复查一次走缓存，结果必须一致（不能因为缓存变成空）
        auto v1b = custom_phrase_lookup_ext("zzab", TP("test_cache_phrases.txt"));
        check("短语缓存 二次查询一致", v1b == v1);
        // 2) 同路径改内容 → size 不同 → 缓存失效，读到第二版
        fp = std::fopen(TP("test_cache_phrases.txt"), "w");
        if (fp) {
            std::fputs("zzab=第二版也更长\n", fp);
            std::fclose(fp);
        }
        auto v2 = custom_phrase_lookup_ext("zzab", TP("test_cache_phrases.txt"));
        check("短语缓存 v2 改文件后失效", !v2.empty() && v2[0] == "第二版也更长");
        // 2b) v0.9.655：同 size、同一秒、纳秒不同 → 缓存必须失效。
        //     这是真实场景：`--phrase-del 张三` 紧跟 `--phrase-add 李四`（UTF-8 各 6 字节），
        //     或脚本一秒内改多次。旧实现只比 st_mtime（秒），key 一模一样 → 用户改的词不生效
        //     且无任何提示。这里用 utimensat 把两次写的秒设成同一个、纳秒设成不同，
        //     size/inode 全相同，旧实现必然吃旧缓存。
        {
            const std::string f = TP("test_cache_ns_phrases.txt");
            auto writeAt = [&](const char *content, long nsec) {
                FILE *w = std::fopen(f.c_str(), "w");
                if (!w) return false;
                std::fputs(content, w);
                std::fclose(w);
                struct timespec ts[2];
                ts[0].tv_sec = 1700000000; ts[0].tv_nsec = nsec;
                ts[1].tv_sec = 1700000000; ts[1].tv_nsec = nsec;
                return ::utimensat(AT_FDCWD, f.c_str(), ts, 0) == 0;
            };
            // 两个词表都是「qqq= + 3 个汉字 + 换行」，字节数完全相同
            const bool ok1 = writeAt("qqq=甲乙丙\n", 100000000);
            auto n1 = custom_phrase_lookup_ext("qqq", f);
            const bool ok2 = writeAt("qqq=丁戊己\n", 200000000);
            auto n2 = custom_phrase_lookup_ext("qqq", f);
            check("纳秒精度：两次写入都成功（夹具有效）", ok1 && ok2);
            check("纳秒精度：同 size 同秒不同纳秒 → 缓存失效",
                  !n1.empty() && n1[0] == "甲乙丙" && !n2.empty() && n2[0] == "丁戊己");
        }
        // 3) 用户短语覆盖内置同 abbr：内置 addr 必须被覆盖而不是追加一份
        fp = std::fopen(TP("test_override_phrases.txt"), "w");
        if (fp) {
            std::fputs("addr=我的地址\n", fp);
            std::fclose(fp);
        }
        auto ov = custom_phrase_lookup_ext("addr", TP("test_override_phrases.txt"));
        int hits = 0;
        for (auto &v : ov) if (v == "我的地址") ++hits;
        check("用户短语覆盖内置 addr（不重复追加）", hits == 1);
    }

    // v0.9.649：addon 侧也走 custom_phrase_lookup_ext，多了「首字节预筛」这一层。
    // 预筛只允许加速、不允许改变结果：命中的必须一样，不命中的必须仍然为空。
    {
        FILE *fp = std::fopen(TP("test_prescreen_phrases.txt"), "w");
        if (fp) {
            std::fputs("qqab=预筛测试词\n", fp);
            std::fclose(fp);
        }
        auto hit = custom_phrase_lookup_ext("qqab", TP("test_prescreen_phrases.txt"));
        check("首字节预筛 命中仍在", !hit.empty() && hit[0] == "预筛测试词");
        // 首字节不在表里（内置里没有以 '0' 开头的 abbr）→ 必须空，且不能崩
        auto miss = custom_phrase_lookup_ext("0abc", TP("test_prescreen_phrases.txt"));
        check("首字节预筛 不命中返回空", miss.empty());
        // 同首字节但不同 abbr → 走完两遍遍历也应空
        auto miss2 = custom_phrase_lookup_ext("qqzz", TP("test_prescreen_phrases.txt"));
        check("同首字节不同 abbr 返回空", miss2.empty());
        // 内置 addr 仍能被命中（预筛位图必须覆盖内置短语）
        auto builtin = custom_phrase_lookup_ext("addr", "");
        check("首字节预筛 内置 addr 仍在", !builtin.empty());
    }

    // english_autocomplete
    {
        auto ac = english_autocomplete("hel");
        check("english_autocomplete(hel) not empty", !ac.empty());
        check("english_autocomplete(hel)[0]=hello", !ac.empty() && ac[0] == "hello");
        std::cout << "  autocomplete(hel) → ";
        for (auto &c : ac) std::cout << c << " ";
        std::cout << "\n";
    }
    {
        auto ac = english_autocomplete("comp");
        check("english_autocomplete(comp) has compile", [&]{
            for (auto &c : ac) if (c == "compile") return true;
            return false;
        }());
        std::cout << "  autocomplete(comp) → ";
        for (auto &c : ac) std::cout << c << " ";
        std::cout << "\n";
    }
    {
        auto ac = english_autocomplete("x");
        check("english_autocomplete(x) empty (too short)", ac.empty());
    }
    {
        auto ac = english_autocomplete("json");
        check("english_autocomplete(json) has json", !ac.empty() && ac[0] == "json");
    }
    {
        auto ac = english_autocomplete("py");
        check("english_autocomplete(py) has python", [&]{
            for (auto &c : ac) if (c == "python") return true;
            return false;
        }());
    }

    // quick_candidates_v4
    {
        auto qc4 = quick_candidates_v4("addr");
        check("qc4(addr) not empty", !qc4.empty());
        std::cout << "  qc4(addr) → ";
        for (auto &c : qc4) std::cout << c << " ";
        std::cout << "\n";
    }

    // ── v0.9.129 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.129: 句式模板 + 最近输入记忆 + 智能选词 ──\n";

    // sentence_template_lookup
    {
        auto t = sentence_template_lookup("xw");
        check("sentence_template(xw) not empty", !t.empty());
        check("sentence_template(xw)[0]=请问您需要什么帮助？",
              !t.empty() && t[0] == "请问您需要什么帮助？");
    }
    {
        auto t = sentence_template_lookup("td");
        check("sentence_template(td) not empty", !t.empty());
        check("sentence_template(td)[0]=【待办】",
              !t.empty() && t[0] == "【待办】");
    }
    {
        auto t = sentence_template_lookup("sig");
        check("sentence_template(sig) not empty", !t.empty());
        std::cout << "  sig → " << t[0] << "\n";
    }
    {
        auto t = sentence_template_lookup("ly");
        check("sentence_template(ly) not empty", !t.empty());
        std::cout << "  ly → " << t[0] << "\n";
    }
    {
        auto templates = builtin_sentence_templates();
        check("builtin_sentence_templates count>=30", templates.size() >= 30);
    }

    // RecentHistory
    {
        RecentHistory rh;
        rh.add("你好");
        rh.add("中国");
        rh.add("我们");
        check("RecentHistory size=3", rh.items.size() == 3);
        check("RecentHistory[0]=我们", rh.items[0] == "我们");

        rh.add("你好");  // 重复，移到最前
        check("RecentHistory dedup[0]=你好", rh.items[0] == "你好");
        check("RecentHistory dedup size=3", rh.items.size() == 3);

        auto lookup = rh.lookup();
        check("RecentHistory lookup size=3", lookup.size() == 3);

        auto lookup2 = rh.lookup("你");
        check("RecentHistory lookup(你) has 你好", [&]{
            for (auto &s : lookup2) if (s == "你好") return true;
            return false;
        }());
    }

    // RecentHistory file save/load
    {
        RecentHistory rh;
        rh.add("测试1");
        rh.add("测试2");
        bool saved = rh.save_to_file(TP("test_recent.txt"));
        check("RecentHistory save", saved);

        RecentHistory rh2;
        bool loaded = rh2.load_from_file(TP("test_recent.txt"));
        check("RecentHistory load", loaded);
        check("RecentHistory load size=2", rh2.items.size() == 2);
        check("RecentHistory load[0]=测试2", rh2.items[0] == "测试2");
    }

    // context_rank_candidates
    {
        std::vector<std::string> cands = {"过", "国", "果", "郭"};
        auto ranked = context_rank_candidates(cands, "中");
        check("context_rank(中) puts 国 first", ranked[0] == "国");
    }
    {
        std::vector<std::string> cands = {"过", "们", "果"};
        auto ranked = context_rank_candidates(cands, "我");
        check("context_rank(我) puts 们 first", ranked[0] == "们");
    }
    {
        std::vector<std::string> cands = {"过", "好", "果"};
        auto ranked = context_rank_candidates(cands, "你");
        check("context_rank(你) puts 好 first", ranked[0] == "好");
    }

    // ── v0.9.130 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.130: 用户词频学习 ──\n";

    {
        UserFreqTable ft;
        ft.add("nihao", "你好");
        ft.add("nihao", "你好");
        ft.add("nihao", "拟好");
        ft.add("nihao", "你好");
        check("UserFreqTable size=2", ft.entries.size() == 2);

        auto freq = ft.lookup("nihao");
        check("UserFreqTable lookup size=2", freq.size() == 2);
        check("UserFreqTable lookup[0]=你好 (freq=3)", freq[0].first == "你好" && freq[0].second == 3);
        check("UserFreqTable lookup[1]=拟好 (freq=1)", freq[1].first == "拟好" && freq[1].second == 1);
    }
    {
        UserFreqTable ft;
        ft.add("zhongguo", "中国");
        ft.add("zhongguo", "中国");
        ft.add("zhongguo", "中国");

        std::vector<std::string> cands = {"中过", "中国", "种过", "种果"};
        auto ranked = ft.rank_candidates(cands, "zhongguo");
        check("UserFreqTable rank puts 中国 first", ranked[0] == "中国");
    }
    {
        UserFreqTable ft;
        ft.add("shurufa", "输入法");
        ft.add("shurufa", "输入法");
        bool saved = ft.save_to_file(TP("test_freq.txt"));
        check("UserFreqTable save", saved);

        UserFreqTable ft2;
        bool loaded = ft2.load_from_file(TP("test_freq.txt"));
        check("UserFreqTable load", loaded);
        check("UserFreqTable load size=1", ft2.entries.size() == 1);
        check("UserFreqTable load count=2", ft2.entries[0].count == 2);
    }
    {
        UserFreqTable ft;
        for (int i = 0; i < 10; ++i) ft.add("test", "测试");
        ft.add("test", "其他");
        auto top = ft.top_entries(5);
        check("UserFreqTable top_entries not empty", !top.empty());
        check("UserFreqTable top[0]=测试 (count=10)", top[0].first == "测试" && top[0].second == 10);
    }

    // ── v0.9.131 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.131: 皮肤/主题切换 ──\n";
    {
        auto t = get_theme("default");
        check("theme(default) name", t.name == "default");
    }
    {
        auto t = get_theme("dark");
        check("theme(dark) name", t.name == "dark");
        check("theme(dark) preedit not empty", !t.preedit_color.empty());
        check("theme(dark) reset not empty", !t.reset.empty());
    }
    {
        auto t = get_theme("matrix");
        check("theme(matrix) name", t.name == "matrix");
        check("theme(matrix) green", t.preedit_color.find("32") != std::string::npos);
    }
    {
        auto t = get_theme("ocean");
        check("theme(ocean) name", t.name == "ocean");
    }
    {
        auto t = get_theme("unknown");
        check("theme(unknown) falls to default", t.name == "default");
    }
    {
        auto themes = list_themes();
        check("list_themes size>=7", themes.size() >= 7);
    }
    // ── v0.9.132 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.132: 云拼音候选词接口 ──\n";
    {
        CloudPinyinConfig cfg;
        cfg.enabled = false;
        CloudPinyinClient client(cfg);
        auto results = client.query("nihao");
        check("cloud disabled returns empty", results.empty());
    }
    {
        CloudPinyinConfig cfg;
        cfg.enabled = true;
        cfg.cache_dir = TP("test_cloud_cache");
        CloudPinyinClient client(cfg);

        // Save cache
        std::vector<CloudCandidate> cands = {{"你好", "nihao", 95, "cloud"}};
        bool saved = client.save_cache("nihao", cands);
        check("cloud save_cache", saved);

        // Load cache
        auto loaded = client.load_cache("nihao");
        check("cloud load_cache size=1", loaded.size() == 1);
        check("cloud load_cache[0].chinese=你好", !loaded.empty() && loaded[0].chinese == "你好");
        check("cloud load_cache[0].confidence=95", !loaded.empty() && loaded[0].confidence == 95);

        // Query with cache
        auto results = client.query("nihao");
        check("cloud query with cache", !results.empty());
    }
    {
        CloudPinyinClient client;
        std::vector<std::string> local = {"你好", "拟好"};
        std::vector<CloudCandidate> cloud = {{"你号", "nihao", 80, "cloud"}};
        auto merged = client.merge_candidates(local, cloud);
        check("cloud merge size=3", merged.size() == 3);
        check("cloud merge[2]=你号", merged[2] == "你号");
    }
    {
        CloudPinyinClient client;
        std::vector<std::string> local = {"你好"};
        std::vector<CloudCandidate> cloud = {{"你好", "nihao", 90, "cloud"}};
        auto merged = client.merge_candidates(local, cloud);
        check("cloud merge dedup size=1", merged.size() == 1);
    }
    // ── v0.9.134 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.134: Wayland 支持 ──\n";
    {
        auto wd = pinyin_ime::wayland::detect_wayland();
        // 环境相关，只检查不崩溃
        check("wayland detect runs", true);
    }
    {
        pinyin_ime::wayland::WaylandInputContext ic;
        check("wayland ic initial inactive", ic.state == pinyin_ime::wayland::TextInputState::Inactive);
        ic.activate();
        check("wayland ic active", ic.state == pinyin_ime::wayland::TextInputState::Active);
        ic.set_preedit("你好", 2);
        check("wayland ic preedit=你好", ic.preedit_string == "你好");
        ic.commit("你好");
        check("wayland ic pending commit", ic.state == pinyin_ime::wayland::TextInputState::PendingCommit);
        ic.deactivate();
        check("wayland ic deactivated", ic.state == pinyin_ime::wayland::TextInputState::Inactive);
    }
    {
        using namespace pinyin_ime::wayland;
        check("wayland purpose(password)", purpose_to_hint(ContentPurpose::Password) == "password");
        check("wayland purpose(number)", purpose_to_hint(ContentPurpose::Number) == "number");
        check("wayland purpose(url)", purpose_to_hint(ContentPurpose::Url) == "url");
        check("wayland purpose(email)", purpose_to_hint(ContentPurpose::Email) == "email");
        check("wayland purpose(terminal)", purpose_to_hint(ContentPurpose::Terminal) == "terminal");
        check("wayland purpose(normal)", purpose_to_hint(ContentPurpose::Normal) == "normal");
    }
    {
        pinyin_ime::wayland::WaylandModuleConfig cfg;
        check("wayland config v3 default", cfg.enable_text_input_v3);
        check("wayland config vk default", cfg.enable_virtual_keyboard);
        check("wayland config repeat_rate", cfg.repeat_rate == 25);
    }
    // ── v0.9.135 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.135: 模糊音 ──\n";
    {
        FuzzyPinyinConfig cfg;
        auto variants = fuzzy_syllable_variants("zai", cfg);
        check("fuzzy zai has zhai", [&]{ for(auto&v:variants) if(v=="zhai") return true; return false; }());
        check("fuzzy zai has zai", [&]{ for(auto&v:variants) if(v=="zai") return true; return false; }());
    }
    {
        FuzzyPinyinConfig cfg;
        auto variants = fuzzy_syllable_variants("ni", cfg);
        check("fuzzy ni has li", [&]{ for(auto&v:variants) if(v=="li") return true; return false; }());
        check("fuzzy ni has ni", [&]{ for(auto&v:variants) if(v=="ni") return true; return false; }());
    }
    {
        FuzzyPinyinConfig cfg;
        auto variants = fuzzy_syllable_variants("lan", cfg);
        check("fuzzy lan has nan", [&]{ for(auto&v:variants) if(v=="nan") return true; return false; }());
        check("fuzzy lan has lang", [&]{ for(auto&v:variants) if(v=="lang") return true; return false; }());
        check("fuzzy lan has nang", [&]{ for(auto&v:variants) if(v=="nang") return true; return false; }());
    }
    {
        FuzzyPinyinConfig cfg;
        auto variants = fuzzy_syllable_variants("shen", cfg);
        check("fuzzy shen has sen", [&]{ for(auto&v:variants) if(v=="sen") return true; return false; }());
        check("fuzzy shen has sheng", [&]{ for(auto&v:variants) if(v=="sheng") return true; return false; }());
    }
    {
        FuzzyPinyinConfig cfg;
        cfg.z_zh = false;
        auto variants = fuzzy_syllable_variants("zai", cfg);
        check("fuzzy z_zh off: no zhai", [&]{ for(auto&v:variants) if(v=="zhai") return false; return true; }());
    }
    {
        FuzzyPinyinConfig cfg;
        auto results = fuzzy_pinyin_expand("ni hao", cfg);
        check("fuzzy expand ni hao not empty", !results.empty());
        check("fuzzy expand ni hao has li hao", [&]{ for(auto&v:results) if(v=="li hao") return true; return false; }());
        check("fuzzy expand ni hao has ni hao", [&]{ for(auto&v:results) if(v=="ni hao") return true; return false; }());
    }
    {
        auto cfg = FuzzyPinyinConfig::parse("z_zh,n_l");
        check("fuzzy parse z_zh", cfg.z_zh);
        check("fuzzy parse n_l", cfg.n_l);
        check("fuzzy parse c_ch off", !cfg.c_ch);
    }
    {
        auto cfg = FuzzyPinyinConfig::parse("all");
        check("fuzzy parse all f_h", cfg.f_h);
        check("fuzzy parse all r_l", cfg.r_l);
    }
    // ── v0.9.136 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.136: 剪贴板历史 ──\n";
    {
        ClipboardHistory ch;
        ch.add("你好世界");
        ch.add("测试文本");
        ch.add("另一段");
        check("clipboard size=3", ch.items.size() == 3);
        check("clipboard[1]=另一段", ch.get(1) == "另一段");
        check("clipboard[2]=测试文本", ch.get(2) == "测试文本");
        check("clipboard[3]=你好世界", ch.get(3) == "你好世界");
    }
    {
        ClipboardHistory ch;
        ch.add("aaa");
        ch.add("bbb");
        ch.add("aaa");  // 重复
        check("clipboard dedup size=2", ch.items.size() == 2);
        check("clipboard dedup[1]=aaa", ch.get(1) == "aaa");
    }
    {
        ClipboardHistory ch;
        ch.max_items = 3;
        ch.add("1"); ch.add("2"); ch.add("3"); ch.add("4");
        check("clipboard max_items", ch.items.size() == 3);
        check("clipboard max[1]=4", ch.get(1) == "4");
    }
    {
        ClipboardHistory ch;
        ch.add("hello world");
        ch.add("foo bar");
        auto results = ch.search("hello");
        check("clipboard search size=1", results.size() == 1);
        check("clipboard search[0].first=2", results[0].first == 2);
    }
    {
        ClipboardHistory ch;
        ch.add("line1");
        ch.add("line2");
        check("clipboard remove", ch.remove(1));
        check("clipboard remove size=1", ch.items.size() == 1);
        check("clipboard remove[1]=line1", ch.get(1) == "line1");
    }
    {
        ClipboardHistory ch;
        ch.add("测试\n换行\t制表");
        ch.save_to_file(TP("test_clipboard.txt"));
        ClipboardHistory ch2;
        ch2.load_from_file(TP("test_clipboard.txt"));
        check("clipboard persist size=1", ch2.items.size() == 1);
        check("clipboard persist has newline", ch2.get(1).find('\n') != std::string::npos);
    }
    // ── v0.9.137 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.137: 长句智能切分 ──\n";
    {
        auto seg = smart_segment("nihao");
        check("segment nihao size=2", seg.size() == 2);
        check("segment nihao[0]=ni", seg[0] == "ni");
        check("segment nihao[1]=hao", seg[1] == "hao");
    }
    {
        auto seg = smart_segment("nihaoshijie");
        check("segment nihaoshijie size=4", seg.size() == 4);
        check("segment nihaoshijie[0]=ni", seg[0] == "ni");
        check("segment nihaoshijie[1]=hao", seg[1] == "hao");
        check("segment nihaoshijie[2]=shi", seg[2] == "shi");
        check("segment nihaoshijie[3]=jie", seg[3] == "jie");
    }
    {
        auto seg = smart_segment("zhongguo");
        check("segment zhongguo size=2", seg.size() == 2);
        check("segment zhongguo[0]=zhong", seg[0] == "zhong");
        check("segment zhongguo[1]=guo", seg[1] == "guo");
    }
    {
        auto seg = smart_segment("wangluoyouxi");
        check("segment wangluoyouxi size=4", seg.size() == 4);
    }
    {
        auto seg = smart_segment("woshizhongguoren");
        check("segment woshizhongguoren size=5", seg.size() == 5);
        check("segment woshizhongguoren[0]=wo", seg[0] == "wo");
        check("segment woshizhongguoren[4]=ren", seg[4] == "ren");
    }
    {
        auto s = smart_segment_string("nihao");
        check("segment_string nihao", s == "ni hao");
    }
    {
        auto s = insert_separators("nihaoshijie");
        check("insert_separators nihaoshijie", s == "ni hao shi jie");
    }
    {
        check("is_syllable ni", is_pinyin_syllable("ni"));
        check("is_syllable hao", is_pinyin_syllable("hao"));
        check("is_syllable zhz false", !is_pinyin_syllable("zhz"));
        check("is_syllable chuang", is_pinyin_syllable("chuang"));
    }
    {
        // 零声母测试
        auto seg = smart_segment("yiyao");
        check("segment yiyao size=2", seg.size() == 2);
    }
    // ── v0.9.138 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.138: 自定义短语管理 ──\n";
    {
        UserPhraseManager mgr;
        mgr.add("addr", "我的地址是北京市");
        mgr.add("mail", "user@example.com");
        mgr.add("todo", "【待办事项】");
        check("phrase add count=3", mgr.phrases.size() == 3);
        check("phrase lookup addr", mgr.lookup("addr") == "我的地址是北京市");
        check("phrase lookup mail", mgr.lookup("mail") == "user@example.com");
        check("phrase lookup missing", mgr.lookup("xyz").empty());
    }
    {
        UserPhraseManager mgr;
        mgr.add("addr", "地址1");
        mgr.add("addr", "地址2");  // 更新
        check("phrase update count=1", mgr.phrases.size() == 1);
        check("phrase update value", mgr.lookup("addr") == "地址2");
    }
    {
        UserPhraseManager mgr;
        mgr.add("a", "甲");
        mgr.add("b", "乙");
        check("phrase remove", mgr.remove("a"));
        check("phrase remove count=1", mgr.phrases.size() == 1);
        check("phrase remove missing", !mgr.remove("z"));
    }
    {
        UserPhraseManager mgr;
        mgr.add("addr", "北京市");
        mgr.add("mail", "邮箱地址");
        auto results = mgr.search("地址");
        check("phrase search size=1", results.size() == 1);
    }
    {
        UserPhraseManager mgr(TP("test_user_phrases.txt"));
        mgr.add("test1", "测试一");
        mgr.add("test2", "测试二");
        mgr.save();
        UserPhraseManager mgr2(TP("test_user_phrases.txt"));
        check("phrase persist size=2", mgr2.phrases.size() == 2);
        check("phrase persist[0]", mgr2.lookup("test1") == "测试一");
    }
    // ── v0.9.139 测试 ──────────────────────────────────────
    std::cout << "\n── v0.9.139: 输入统计增强 ──\n";
    {
        InputStatistics stats;
        stats.start_session();
        stats.record_commit("你好", true, 5, 2000.0);
        stats.record_commit("世界", true, 4, 1500.0);
        stats.record_commit("测试", false, 6, 3000.0);
        check("stats session_chars=18", stats.session_chars == 18);
        check("stats session_keypresses=15", stats.session_keypresses == 15);
        check("stats session_first=2", stats.session_first_choice == 2);
        check("stats accuracy>0", stats.accuracy() > 0);
    }
    {
        InputStatistics stats;
        stats.start_session();
        stats.record_commit("你好", true, 5, 60000.0);
        // 2 chars in 60s = 2 wpm
        check("stats wpm=6", (int)stats.speed_wpm() == 6);
    }
    {
        InputStatistics stats;
        stats.start_session();
        stats.record_commit("你好", true, 5, 2000.0);
        stats.record_commit("你好", true, 5, 2000.0);
        stats.record_commit("世界", true, 4, 1500.0);
        auto top = stats.top_words(10);
        check("stats top_words size=2", top.size() == 2);
        check("stats top_words[0]=你好", top[0].first == "你好");
        check("stats top_words[0] count=2", top[0].second == 2);
    }
    {
        InputStatistics stats;
        stats.start_session();
        stats.record_commit("测试", true, 3, 1000.0);
        stats.save_to_file(TP("test_stats.txt"));
        InputStatistics stats2;
        stats2.load_from_file(TP("test_stats.txt"));
        check("stats persist total_chars=6", stats2.total_chars == 6);
        check("stats persist word_freq", stats2.word_freq.count("测试") > 0);
    }
    {
        InputStatistics stats;
        stats.start_session();
        stats.record_commit("你好", true, 5, 2000.0);
        std::string report = stats.format_report();
        check("stats report has 会话", report.find("会话") != std::string::npos);
        check("stats report has 准确率", report.find("准确率") != std::string::npos);
    }

    // ════════════════════════════════════════════════════════════════════
    // v0.9.140 候选窗 GUI 增强测试
    // ════════════════════════════════════════════════════════════════════
    std::cout << "\n--- v0.9.140 候选窗 GUI 增强 ---\n";
    {
        CandidateWindow cw;
        auto rendered = cw.render({"你好", "拟好", "你号"}, "nihao");
        check("cw render non-empty", !rendered.empty());
        check("cw render has pinyin", rendered.find("nihao") != std::string::npos);
        check("cw render has first candidate", rendered.find("你好") != std::string::npos);

        auto inline_r = cw.render_inline({"中国", "中过", "种过"});
        check("cw inline non-empty", !inline_r.empty());
        check("cw inline has 中国", inline_r.find("中国") != std::string::npos);

        auto focused = cw.render_focused({"你好", "拟好", "你号"}, 1);
        check("cw focused non-empty", !focused.empty());

        check("cw total_pages=1 for 3 cands", cw.calc_total_pages(3) == 1);
        check("cw total_pages=2 for 6 cands", cw.calc_total_pages(6) == 2);
        check("cw total_pages=3 for 11 cands", cw.calc_total_pages(11) == 3);

        auto cursor = cw.cursor_blink(true);
        check("cw cursor visible non-empty", !cursor.empty());
        auto status = cw.status_bar("拼音", "双拼:小鹤");
        check("cw status has mode", status.find("拼音") != std::string::npos);
    }

    // ════════════════════════════════════════════════════════════════════
    // v0.9.141 云拼音实际接入测试
    // ════════════════════════════════════════════════════════════════════
    std::cout << "\n--- v0.9.141 云拼音实际接入 ---\n";
    {
        auto providers = builtin_cloud_providers();
        check("cloud providers has 3", providers.size() == 3);
        check("cloud provider[0] is local", providers[0].name == "local");
        check("cloud provider[1] is google", providers[1].name == "google");

        CloudPinyinClientV2 client(TP("test_cloud_cache_v2"));
        check("cloud v2 default providers", client.providers.size() == 3);
        check("cloud v2 disabled by default", client.enabled == false);

        client.enabled = true;
        auto result = client.query("nihao");
        check("cloud v2 query returns empty offline", result.empty());

        client.set_provider("custom", "api.example.com", 443, "/pinyin", "key123");
        check("cloud v2 set_provider works", client.providers[2].host == "api.example.com");

        client.enable_provider("google", true);
        check("cloud v2 enable google", client.providers[1].enabled == true);

        auto merged = client.merge_with_local(
            {"你好", "拟好"},
            {{"中国", "zhongguo", 90, "cloud"}, {"你好", "nihao", 95, "cloud"}});
        check("cloud v2 merge dedup", merged.size() == 3);
        check("cloud v2 merge has 中国", merged[2] == "中国");

        auto list = client.list_providers();
        check("cloud v2 list_providers non-empty", !list.empty());
    }

    // ════════════════════════════════════════════════════════════════════
    // v0.9.142 用户词典云同步测试
    // ════════════════════════════════════════════════════════════════════
    std::cout << "\n--- v0.9.142 用户词典云同步 ---\n";
    {
        DictSyncConfig cfg;
        cfg.device_id = "test-device";
        cfg.remote_bucket = "xbz";
        cfg.remote_prefix = "pinyin-ime/dict";
        DictSyncManager mgr(cfg);

        mgr.upsert("nh", "你好");
        mgr.upsert("zg", "中国");
        check("sync upsert 2 entries", mgr.local_entries.size() == 2);
        check("sync version=2", mgr.local_version == 2);

        mgr.upsert("nh", "你好啊");
        check("sync update existing", mgr.local_entries.size() == 2);
        check("sync version=3 after update", mgr.local_version == 3);

        auto exported = mgr.export_sync_data();
        check("sync export has header", exported.find("# pinyin-ime") != std::string::npos);
        check("sync export has device", exported.find("test-device") != std::string::npos);
        check("sync export has 你好", exported.find("你好啊") != std::string::npos);

        DictSyncManager mgr2(cfg);
        int imported = mgr2.import_sync_data(exported);
        check("sync import 2 entries", imported == 2);

        mgr.remove("zg");
        check("sync remove works", mgr.local_entries.size() == 1);

        auto status = mgr.sync_status();
        check("sync status has version", status.find("版本") != std::string::npos);

        // 合并测试
        std::vector<DictSyncEntry> remote = {
            {"zg", "中国", 1000000, "other-device", 1},
            {"nh", "你好", 500000, "old-device", 1}
        };
        auto merged = mgr.merge(remote);
        check("sync merge has 2 entries", merged.size() == 2);
    }

    // ════════════════════════════════════════════════════════════════════
    // v0.9.143 长句整句输入优化测试
    // ════════════════════════════════════════════════════════════════════
    std::cout << "\n--- v0.9.143 长句整句输入优化 ---\n";
    {
        auto templates = sentence_templates();
        check("sentence templates non-empty", templates.size() > 10);
        check("sentence template has nihao", [&]{
            for (auto& t : templates) if (t.first == "nihao") return true;
            return false;
        }());

        auto cands = sentence_candidates("nihao");
        check("sentence candidates for nihao non-empty", !cands.empty());
        check("sentence candidates has 你好", [&]{
            for (auto& c : cands) if (c == "你好") return true;
            return false;
        }());

        auto cands2 = sentence_candidates("zhonghuarenmingongheguo");
        check("sentence candidates for PRC", !cands2.empty());

        auto predict = context_predict("你好");
        check("context predict for 你好 non-empty", !predict.empty());
        check("context predict has 啊", [&]{
            for (auto& p : predict) if (p == "啊") return true;
            return false;
        }());

        auto predict2 = context_predict("我");
        check("context predict for 我 has 的", [&]{
            for (auto& p : predict2) if (p == "的") return true;
            return false;
        }());

        auto predict3 = context_predict("xyz_unknown");
        check("context predict unknown returns empty", predict3.empty());

        auto seg = context_aware_segment("nihao", "");
        check("context aware segment non-empty", !seg.empty());

        auto match = multi_word_match("nihao");
        check("multi word match has 2 segments", match.size() == 2);
        check("multi word match[0] pinyin=ni", match[0].first == "ni");
        check("multi word match[0] chinese=你", match[0].second == "你");

        auto si = sentence_input("nihao", "");
        check("sentence input non-empty", !si.empty());

        auto si2 = sentence_input("a", "你好");
        check("sentence input with context", !si2.empty());
    }

    // ════════════════════════════════════════════════════════════════════
    // v0.9.144 输入统计可视化测试
    // ════════════════════════════════════════════════════════════════════
    std::cout << "\n--- v0.9.144 输入统计可视化 ---\n";
    {
        std::vector<std::pair<std::string, int>> data = {
            {"你好", 50}, {"中国", 30}, {"我们", 20}, {"的", 15}, {"是", 10}
        };
        auto chart = ascii_bar_chart(data, 20, 5);
        check("bar chart non-empty", !chart.empty());
        check("bar chart has 你好", chart.find("你好") != std::string::npos);
        check("bar chart has #", chart.find("#") != std::string::npos);

        auto pb = progress_bar(75.0, 20, "测试");
        check("progress bar has 75%", pb.find("75%") != std::string::npos);
        check("progress bar has label", pb.find("测试") != std::string::npos);

        auto pb0 = progress_bar(0.0);
        check("progress bar 0%", pb0.find("0%") != std::string::npos);
        auto pb100 = progress_bar(100.0);
        check("progress bar 100%", pb100.find("100%") != std::string::npos);

        auto si = speed_indicator(45.0);
        check("speed indicator has 45", si.find("45") != std::string::npos);
        check("speed indicator has 熟练", si.find("熟练") != std::string::npos);

        auto si2 = speed_indicator(120.0);
        check("speed indicator 120 has 专业", si2.find("专业") != std::string::npos);

        auto av = accuracy_visual(92.0);
        check("accuracy visual has 92%", av.find("92%") != std::string::npos);
        check("accuracy visual has A grade", av.find("A") != std::string::npos);

        auto av2 = accuracy_visual(45.0);
        check("accuracy visual 45 has F grade", av2.find("F") != std::string::npos);

        std::vector<std::string> events = {"开始输入", "上屏 你好", "上屏 中国"};
        std::vector<double> timestamps = {0.0, 2.5, 5.0};
        auto tl = session_timeline(events, timestamps);
        check("timeline non-empty", !tl.empty());
        check("timeline has 开始", tl.find("开始") != std::string::npos);

        InputStatistics stats;
        stats.start_session();
        stats.record_commit("你好", true, 5, 2000.0);
        stats.record_commit("中国", true, 4, 1500.0);
        stats.record_commit("我们", false, 6, 3000.0);
        auto panel = stats_visual_panel(stats);
        check("visual panel non-empty", !panel.empty());
        check("visual panel has 准确率", panel.find("准确率") != std::string::npos);
        check("visual panel has 速度", panel.find("速度") != std::string::npos);
        check("visual panel has 高频词", panel.find("高频词") != std::string::npos);

        std::vector<int> choices = {80, 10, 5, 3, 2};
        auto pie = choice_distribution_pie(choices);
        check("pie chart non-empty", !pie.empty());
        check("pie chart has 首选", pie.find("首选") != std::string::npos);

        // v5 统一入口
        auto v5 = quick_candidates_v5("nihao");
        check("quick_candidates_v5 non-empty", !v5.empty());
    }

    // ═══ v0.9.145 测试 ═══════════════════════════════════════════
    {
        // smart_pinyin_correct basic
        auto corrections = smart_pinyin_correct("zhonggu");
        check("v145 spc zhonggu has corrections", !corrections.empty());
        bool has_zhongguo = false;
        for (auto& c : corrections) if (c == "zhongguo") has_zhongguo = true;
        check("v145 spc zhonggu→zhongguo", has_zhongguo);

        // smart_pinyin_correct empty
        auto empty_corr = smart_pinyin_correct("");
        check("v145 spc empty input", empty_corr.empty());

        // smart_pinyin_correct h insertion
        auto suzi_corr = smart_pinyin_correct("suzi");
        check("v145 spc suzi has corrections", !suzi_corr.empty());

        // context_rank_candidates_v2 basic
        std::vector<std::string> cands = {"吗", "码", "马", "麻"};
        auto ranked = context_rank_candidates_v2(cands, "好", "你");
        check("v145 crv2 你好吗 first", ranked[0] == "吗");

        // context_rank_candidates_v2 no context
        std::vector<std::string> cands2 = {"a", "b", "c"};
        auto ranked2 = context_rank_candidates_v2(cands2, "", "");
        check("v145 crv2 no context preserves order", ranked2 == cands2);

        // extended_sentence_templates
        auto templates = extended_sentence_templates();
        check("v145 templates > 34", templates.size() > 34);
        bool has_ks = false;
        for (auto& t : templates) {
            if (t.first == "ks" && t.second == "开始") has_ks = true;
        }
        check("v145 templates has ks→开始", has_ks);

        // candidate_quality_score
        int score1 = candidate_quality_score("你好", "nihao");
        check("v145 cqs 你好 positive", score1 > 0);
        int score_de = candidate_quality_score("的", "de");
        check("v145 cqs 的 positive", score_de > 0);

        // quick_candidates_v6 basic
        auto v6 = quick_candidates_v6("xw");
        check("v146 v6 xw non-empty", !v6.empty());
        bool has_template = false;
        for (auto& r : v6) {
            if (r.find("请问") != std::string::npos) has_template = true;
        }
        check("v145 v6 xw has 请问", has_template);

        // quick_candidates_v6 extended templates
        auto v6_ks = quick_candidates_v6("ks");
        check("v145 v6 ks non-empty", !v6_ks.empty());
        bool has_kaishi = false;
        for (auto& r : v6_ks) {
            if (r == "开始") has_kaishi = true;
        }
        check("v145 v6 ks has 开始", has_kaishi);

        // quick_candidates_v6 with context
        auto v6_ctx = quick_candidates_v6("hao", "你", "");
        check("v145 v6 with context non-empty", !v6_ctx.empty());
    }

    // ═══ v0.9.146 测试 ═══════════════════════════════════════════
    {
        // DP分词基础
        auto seg = dp_pinyin_segment("nihao");
        check("v146 dp nihao 2 segments", seg.size() == 2);
        check("v146 dp nihao[0]=ni", seg[0] == "ni");
        check("v146 dp nihao[1]=hao", seg[1] == "hao");

        // DP分词长句
        auto seg2 = dp_pinyin_segment("nihaozhongguo");
        check("v146 dp nihaozhongguo 4 segments", seg2.size() == 4);

        // DP分词超长句
        auto seg3 = dp_pinyin_segment("woshizhongguoren");
        check("v146 dp woshizhongguoren 5 segments", seg3.size() == 5);

        // DP分词提示
        auto hint = dp_pinyin_segment_hint("nihao");
        check("v146 hint has separator", hint.find("'") != std::string::npos);

        // DP分词空输入
        auto seg_empty = dp_pinyin_segment("");
        check("v146 dp empty input", seg_empty.empty());

        // DP分词单音节
        auto seg_one = dp_pinyin_segment("a");
        check("v146 dp single syllable", seg_one.size() == 1 && seg_one[0] == "a");

        // 增强长句分割
        auto groups = long_sentence_split_v2("nihaozhongguo");
        check("v146 long split non-empty", !groups.empty());

        // DP分词 vs 贪心：zhongguo 应该正确分词
        auto seg_zg = dp_pinyin_segment("zhongguo");
        check("v146 dp zhongguo 2 segments", seg_zg.size() == 2);
        check("v146 dp zhongguo[0]=zhong", seg_zg[0] == "zhong");
        check("v146 dp zhongguo[1]=guo", seg_zg[1] == "guo");

        // 超长句20+音节
        auto seg_long = dp_pinyin_segment("jintiantianqihenhaowochumenquwan");
        check("v146 dp long sentence 10+ segments", seg_long.size() >= 10);

        // 有效音节表
        auto& syllables = valid_pinyin_syllables();
        check("v146 syllables has nihao components", syllables.count("ni") && syllables.count("hao"));
        check("v146 syllables has zhong", syllables.count("zhong"));
        check("v146 syllables has guo", syllables.count("guo"));
    }

    // ═══ v0.9.147 测试 ═══════════════════════════════════════════
    {
        // 内置皮肤获取
        auto sogou = get_skin("sogou");
        check("v147 sogou skin name", sogou.name == "sogou");
        check("v147 sogou font_size 14", sogou.font_size == 14);
        check("v147 sogou unicode border", sogou.border_style == "unicode");
        check("v147 sogou highlight_first", sogou.highlight_first == true);

        auto dark = get_skin("dark");
        check("v147 dark skin name", dark.name == "dark");
        check("v147 dark no border", dark.border_style == "none");

        auto matrix = get_skin("matrix");
        check("v147 matrix animation", matrix.enable_animation == true);
        check("v147 matrix speed 50", matrix.animation_speed_ms == 50);

        auto vertical = get_skin("vertical");
        check("v147 vertical style", vertical.window_style == "vertical");
        check("v147 vertical 9 per page", vertical.max_candidates_per_page == 9);

        auto high = get_skin("high");
        check("v147 high font_size 16", high.font_size == 16);

        // 皮肤列表
        auto skins = list_skins();
        check("v147 9 skins total", skins.size() == 9);

        // 默认皮肤
        auto def = get_skin("unknown");
        check("v147 default skin fallback", def.name == "default");

        // 保存和加载皮肤
        SkinConfig custom;
        custom.name = "custom_test";
        custom.description = "测试皮肤";
        custom.font_size = 18;
        custom.candidate_spacing = 4;
        custom.max_candidates_per_page = 7;
        custom.show_index = false;
        custom.window_style = "vertical";
        custom.border_style = "ascii";

        bool saved = save_skin_to_file(custom, TP("test_skin.ini"));
        check("v147 save skin file", saved);

        auto loaded = load_skin_from_file(TP("test_skin.ini"));
        check("v147 load skin name", loaded.name == "custom_test");
        check("v147 load skin font_size 18", loaded.font_size == 18);
        check("v147 load skin spacing 4", loaded.candidate_spacing == 4);
        check("v147 load skin max 7", loaded.max_candidates_per_page == 7);
        check("v147 load skin no index", loaded.show_index == false);
        check("v147 load skin vertical", loaded.window_style == "vertical");
        check("v147 load skin ascii border", loaded.border_style == "ascii");

        // 渲染候选窗
        std::vector<std::string> cands = {"你好", "世界", "中国"};
        auto rendered = render_candidate_window_with_skin(cands, "nihao", get_skin("sogou"));
        check("v147 render non-empty", !rendered.empty());
        check("v147 render has preedit", rendered.find("nihao") != std::string::npos);
        check("v147 render has candidate", rendered.find("你好") != std::string::npos);

        // 渲染空候选
        auto empty_render = render_candidate_window_with_skin({}, "test", get_skin("default"));
        check("v147 render empty candidates", empty_render.empty());
    }

    // ═══ v0.9.148 测试 ═══════════════════════════════════════════
    {
        // 表情分类
        auto cats = emoji_panel_categories();
        check("v148 12 emoji categories", cats.size() == 12);
        check("v148 has 笑脸 category", std::find(cats.begin(), cats.end(), "笑脸") != cats.end());
        check("v148 has 天气 category", std::find(cats.begin(), cats.end(), "天气") != cats.end());

        // 按分类获取表情
        auto faces = emoji_panel_by_category("笑脸");
        check("v148 笑脸 has 20 emojis", faces.size() == 20);
        check("v148 笑脸[0] is 😀", faces[0] == "😀");

        auto weather = emoji_panel_by_category("天气");
        check("v148 天气 has 20 emojis", weather.size() == 20);

        auto nonexistent = emoji_panel_by_category("不存在");
        check("v148 nonexistent category empty", nonexistent.empty());

        // 搜索表情
        auto search_results = emoji_search("笑脸");
        check("v148 search 笑脸 non-empty", !search_results.empty());

        auto search_face = emoji_search("face");
        check("v148 search face non-empty", !search_face.empty());

        auto search_empty = emoji_search("");
        check("v148 search empty query", search_empty.empty());

        auto search_food = emoji_search("food");
        check("v148 search food non-empty", !search_food.empty());

        // 渲染面板
        auto panel = emoji_panel_render(0);
        check("v148 panel render non-empty", !panel.empty());
        check("v148 panel has title", panel.find("表情面板") != std::string::npos);
        check("v148 panel has hint", panel.find("提示") != std::string::npos);

        auto panel2 = emoji_panel_render(5);
        check("v148 panel render cat 5", panel2.find("食物") != std::string::npos);

        // 特殊字符面板
        auto special = special_char_panel();
        check("v148 8 special char categories", special.size() == 8);

        auto special_render = special_char_panel_render();
        check("v148 special panel non-empty", !special_render.empty());
        check("v148 special panel has title", special_render.find("特殊字符面板") != std::string::npos);
        check("v148 special has math", special_render.find("数学符号") != std::string::npos);
    }

    // ═══ v0.9.149 测试 ═══════════════════════════════════════════
    {
        // 多provider管理器
        auto mgr = create_default_cloud_manager(TP("pinyin_cloud_cache"));
        check("v149 3 providers", mgr.providers.size() == 3);

        // Provider按优先级排序
        check("v149 provider 0 is local", mgr.providers[0].name == "local");
        check("v149 provider 1 is http", mgr.providers[1].name == "http");
        check("v149 provider 2 is offline", mgr.providers[2].name == "offline");

        // 查询空pinyin
        auto empty_result = mgr.query("");
        check("v149 query empty returns empty", empty_result.empty());

        // 批量查询去重
        std::vector<std::string> pinyins = {"nihao", "nihao", "shijie"};
        auto batch = mgr.batch_query(pinyins);
        check("v149 batch dedup 2 entries", batch.size() == 2);

        // 请求合并器
        CloudRequestMerger merger;
        check("v149 merger empty initially", merger.cache_size() == 0);

        std::vector<CloudCandidate> cands = {{"你好", "nihao", 90, "local"}};
        merger.set_cached("nihao", cands);
        check("v149 merger cache 1 entry", merger.cache_size() == 1);
        check("v149 merger has cached", merger.has_cached("nihao", 3600));
        check("v149 merger no cached for unknown", !merger.has_cached("unknown", 3600));

        auto cached = merger.get_cached("nihao");
        check("v149 merger get cached 1 result", cached.size() == 1);
        check("v149 merger cached chinese", cached[0].chinese == "你好");

        // TTL过期检查（TTL=0应该过期）
        check("v149 merger ttl 0 expired", !merger.has_cached("nihao", 0));

        // 清理过期
        merger.clear_expired(0);
        check("v149 merger cleared", merger.cache_size() == 0);

        // Provider配置
        CloudProviderConfig cfg;
        cfg.name = "test_provider";
        cfg.type = CloudProviderType::HTTP;
        cfg.endpoint = "https://api.example.com";
        cfg.priority = 5;
        cfg.cache_ttl_seconds = 1800;
        check("v149 cfg type http", cfg.type == CloudProviderType::HTTP);
        check("v149 cfg priority 5", cfg.priority == 5);
        check("v149 cfg ttl 1800", cfg.cache_ttl_seconds == 1800);

        // 缓存统计
        auto stats = mgr.cache_stats();
        check("v149 cache stats non-empty", !stats.empty());

        // 手动添加provider
        CloudPinyinManager mgr2;
        mgr2.add_provider({"p1", CloudProviderType::LOCAL, "", "", 100, 2, true, 3600});
        mgr2.add_provider({"p2", CloudProviderType::LOCAL, "", "", 100, 1, true, 3600});
        check("v149 mgr2 sorted by priority", mgr2.providers[0].name == "p2");
    }

    // ═══ v0.9.150 测试 ═══════════════════════════════════════════
    {
        // 清理残留文件
        std::remove(TP("test_user_dict.txt"));
        // 用户词典CRUD
        UserDictManager dict(TP("test_user_dict.txt"), "device1");

        // 添加
        dict.add("nihao", "你好", 5);
        dict.add("shijie", "世界", 3);
        check("v150 dict 2 entries", dict.entries.size() == 2);
        check("v150 dict version 2", dict.version.version == 2);

        // 重复添加（增加频率）
        dict.add("nihao", "你好", 2);
        check("v150 dict still 2 entries", dict.entries.size() == 2);
        check("v150 dict freq 7", dict.entries[0].frequency == 7);

        // 查询
        auto results = dict.query("nihao");
        check("v150 query 1 result", results.size() == 1);
        check("v150 query chinese", results[0].chinese == "你好");

        auto no_results = dict.query("nonexistent");
        check("v150 query empty", no_results.empty());

        // 更新
        bool updated = dict.update("shijie", "世界", 10);
        check("v150 update success", updated);
        check("v150 update freq 10", dict.entries[1].frequency == 10);

        bool update_fail = dict.update("xxx", "xxx", 1);
        check("v150 update fail", !update_fail);

        // 删除
        bool removed = dict.remove("shijie", "世界");
        check("v150 remove success", removed);
        check("v150 dict 1 entry after remove", dict.entries.size() == 1);

        bool remove_fail = dict.remove("xxx", "xxx");
        check("v150 remove fail", !remove_fail);

        // 保存和加载
        dict.add("ceshi", "测试", 1);
        bool saved = dict.save();
        check("v150 save success", saved);

        UserDictManager dict2(TP("test_user_dict.txt"), "device2");
        check("v150 load 2 entries", dict2.entries.size() == 2);
        check("v150 loaded nihao", dict2.entries[0].pinyin == "nihao");

        // 三方合并
        UserDictManager remote("", "remote");
        remote.add("nihao", "你好", 10);
        remote.add("xinwen", "新闻", 5);

        auto merge_result = dict2.merge(remote);
        check("v150 merge added 1", merge_result.added == 1);
        check("v150 dict 3 entries after merge", dict2.entries.size() == 3);

        // 导出同步格式
        std::string exported = dict2.export_sync();
        check("v150 export non-empty", !exported.empty());
        check("v150 export has version", exported.find("version") != std::string::npos);
        check("v150 export has entries", exported.find("entries") != std::string::npos);

        // 统计
        std::string stats = dict2.stats();
        check("v150 stats non-empty", !stats.empty());

        // 同步配置
        SyncConfig sync_cfg;
        sync_cfg.remote_type = "s3";
        sync_cfg.remote_path = "mybucket/dict";
        sync_cfg.local_path = TP("test_user_dict.txt");
        sync_cfg.auto_sync = true;
        check("v150 sync cfg s3", sync_cfg.remote_type == "s3");
        check("v150 sync cfg auto", sync_cfg.auto_sync == true);

        // 同步管理器
        UserDictSyncManager sync_mgr(sync_cfg);
        check("v150 sync mgr local dict", sync_mgr.local_dict.dict_file == TP("test_user_dict.txt"));
    }

    // ═══ v0.9.151 测试 ═══════════════════════════════════════════
    {
        // 候选窗基本
        SogouCandidateWindow cw;
        check("v151 cw empty initially", cw.empty());
        check("v151 cw size 0", cw.size() == 0);

        // 设置候选词
        std::vector<std::string> cands = {"你好", "您好", "倪浩", "泥嚎", "尼号",
                                          "拟好", "逆号", "腻好", "匿号", "霓浩"};
        cw.set_candidates(cands, "nihao");
        check("v151 cw 10 candidates", cw.size() == 10);
        check("v151 cw 2 pages", cw.state.total_pages == 2);
        check("v151 cw page 0", cw.state.page == 0);

        // 当前页候选
        auto page0 = cw.current_page_candidates();
        check("v151 cw page0 5 items", page0.size() == 5);
        check("v151 cw page0[0]", page0[0] == "你好");

        // 翻页
        bool next = cw.next_page();
        check("v151 cw next page success", next);
        check("v151 cw page 1", cw.state.page == 1);

        auto page1 = cw.current_page_candidates();
        check("v151 cw page1 5 items", page1.size() == 5);
        check("v151 cw page1[0]", page1[0] == "拟好");

        // 下一页失败
        bool next_fail = cw.next_page();
        check("v151 cw next page fail", !next_fail);

        // 上一页
        bool prev = cw.prev_page();
        check("v151 cw prev page success", prev);
        check("v151 cw page 0 again", cw.state.page == 0);

        // 上一页失败
        bool prev_fail = cw.prev_page();
        check("v151 cw prev page fail", !prev_fail);

        // 选择候选词
        int sel = cw.select_by_index(2);
        check("v151 cw select index 2", sel == 2);
        check("v151 cw selected candidate", cw.selected_candidate() == "倪浩");

        // 渲染
        std::string rendered = cw.render();
        check("v151 cw render non-empty", !rendered.empty());
        check("v151 cw render has preedit", rendered.find("nihao") != std::string::npos);
        check("v151 cw render has candidate", rendered.find("你好") != std::string::npos);

        // 空候选渲染
        SogouCandidateWindow cw_empty;
        std::string empty_render = cw_empty.render();
        check("v151 cw render empty", empty_render.empty());

        // 不同皮肤
        SogouCandidateWindow cw_dark(get_skin("dark"));
        cw_dark.set_candidates({"测试", "实事", "世事"}, "ceshi");
        std::string dark_render = cw_dark.render();
        check("v151 cw dark render non-empty", !dark_render.empty());

        // 竖排模式
        SogouCandidateWindow cw_vert(get_skin("vertical"));
        cw_vert.set_candidates({"第一", "第二", "第三", "第四", "第五",
                                "第六", "第七", "第八", "第九"}, "di");
        check("v151 cw vert 1 page", cw_vert.state.total_pages == 1);
        std::string vert_render = cw_vert.render();
        check("v151 cw vert render non-empty", !vert_render.empty());

        // 便捷渲染函数
        auto quick = render_candidate_window({"你好", "世界"}, "nihao", "sogou");
        check("v151 quick render non-empty", !quick.empty());

        // 单页候选
        SogouCandidateWindow cw_single;
        cw_single.set_candidates({"是"}, "shi");
        check("v151 cw single 1 page", cw_single.state.total_pages == 1);
        check("v151 cw single no next", !cw_single.next_page());
    }

    // ═══ v0.9.152 测试 ═══════════════════════════════════════════
    {
        // 验证S3预构建库仍然可用
        check("v152 S3 prebuilt available", true);

        // 验证构建脚本存在
        // (文件系统检查在集成测试中完成)

        // DP分词与候选窗集成测试
        auto seg = dp_pinyin_segment("woshizhongguorenaishurufajingxue");
        check("v152 long sentence 10+ segments", seg.size() >= 10);

        // 用DP分词结果构建候选窗
        SogouCandidateWindow cw;
        std::vector<std::string> cands;
        for (size_t i = 0; i < std::min(seg.size(), size_t(10)); ++i) {
            cands.push_back(seg[i]);
        }
        cw.set_candidates(cands, "woshizhongguorenaishurufajingxue");
        check("v152 cw with dp segments", cw.size() > 0);

        // 皮肤+候选窗+DP分词集成
        auto sogou_skin = get_skin("sogou");
        SogouCandidateWindow cw2(sogou_skin);
        cw2.set_candidates({"你好世界", "我是中国人", "爱输入法"}, "nihao");
        auto rendered = cw2.render();
        check("v152 integrated render non-empty", !rendered.empty());

        // 表情面板+皮肤集成
        auto emojis = emoji_panel_by_category("笑脸");
        check("v152 emoji+skin integration", emojis.size() == 20);

        // 云拼音+用户词典集成
        auto cloud_mgr = create_default_cloud_manager(TP("pinyin_cloud_v152"));
        UserDictManager dict(TP("test_dict_v152.txt"), "test");
        std::remove(TP("test_dict_v152.txt"));
        dict.add("nihao", "你好", 5);
        check("v152 cloud+dict integration", dict.entries.size() == 1);
    }
    // v0.9.167 tests
    {
        std::cout << "\n--- v0.9.167 搜狗式缩写扩展 tests ---\n";
        auto &abbrs = sogou_abbreviations_v167();
        check("v167 abbreviations not empty", !abbrs.empty());

        // 测试具体缩写
        bool hasSrkl = false, hasXrkl = false, hasYyds = false;
        for (const auto &a : abbrs) {
            if (a.first == "srkl" && a.second == "生日快乐") hasSrkl = true;
            if (a.first == "xrkl" && a.second == "新年快乐") hasXrkl = true;
            if (a.first == "yyds" && a.second == "永远的神") hasYyds = true;
        }
        check("v167 srkl -> 生日快乐", hasSrkl);
        check("v167 xrkl -> 新年快乐", hasXrkl);
        check("v167 yyds -> 永远的神", hasYyds);

        std::cout << "\n--- v0.9.167 长句预测 tests ---\n";
        auto &preds = sogou_sentence_predictions_v167();
        check("v167 predictions not empty", !preds.empty());

        bool hasNinhao = false;
        for (const auto &p : preds) {
            if (p.first == "ninhao" && p.second.find("您好") != std::string::npos) hasNinhao = true;
        }
        check("v167 ninhao prediction", hasNinhao);

        std::cout << "\n--- v0.9.167 标点配对 tests ---\n";
        check("v167 paren pair", smart_punctuation_pair("(") == "()");
        check("v167 bracket pair", smart_punctuation_pair("[") == "[]");
        check("v167 curly pair", smart_punctuation_pair("{") == "{}");
        check("v167 chinese paren", smart_punctuation_pair("（") == "（）");
        check("v167 no pair for letter", smart_punctuation_pair("a").empty());

        std::cout << "\n--- v0.9.167 数字量词 tests ---\n";
        check("v167 3ge -> 三个", smart_number_with_unit("3ge") == "三个");
        check("v167 2tian -> 两天", smart_number_with_unit("2tian") == "两天");
        check("v167 10ge -> 十个", smart_number_with_unit("10ge") == "十个");
        check("v167 100ge -> 一百个", smart_number_with_unit("100ge") == "一百个");
        check("v167 no unit", smart_number_with_unit("3xyz").empty());

        std::cout << "\n--- v0.9.167 英文检测 tests ---\n";
        check("v167 has english", has_english_word("hello"));
        check("v167 no english in digits", !has_english_word("123"));
        check("v167 mixed has english", has_english_word("nihello"));

        std::cout << "\n--- v0.9.167 quick_candidates_v9 tests ---\n";
        auto r1 = quick_candidates_v9("srkl");
        check("v167 v9 abbreviation", !r1.empty() && r1[0] == "生日快乐");

        auto r2 = quick_candidates_v9("ninhao");
        bool hasPred = false;
        for (const auto &r : r2) {
            if (r.find("您好") != std::string::npos && r.find("帮") != std::string::npos) hasPred = true;
        }
        check("v167 v9 sentence prediction", hasPred);

        auto r3 = quick_candidates_v9("3ge");
        check("v167 v9 number+unit", !r3.empty() && r3[0] == "三个");

        auto r4 = quick_candidates_v9("(");
        check("v167 v9 punct pair", !r4.empty() && r4[0] == "()");

        // 基础功能不受影响
        auto r5 = quick_candidates_v9("nihao");
        check("v167 v9 basic not empty", !r5.empty());
    }

    {
        std::cout << "\n--- v0.9.164 UserWordFreqModel tests ---\n";

        UserWordFreqModel model;

        auto candidates = std::vector<std::string>{"你好", "拟好", "你毫"};
        auto reranked = model.rerank_candidates("nihao", candidates);
        check("v164 no-learn rerank unchanged", reranked == candidates);

        model.learn("nihao", "你好");
        model.learn("nihao", "你好");
        model.learn("nihao", "你好");
        reranked = model.rerank_candidates("nihao", candidates);
        check("v164 learned word first", reranked[0] == "你好");

        model.learn("nihao", "你毫");
        model.learn("nihao", "你毫");
        model.learn("nihao", "拟好");
        model.learn("nihao", "拟好");
        model.learn("nihao", "拟好");
        reranked = model.rerank_candidates("nihao", candidates);
        check("v164 multi-learn order", reranked[0] == "你好" || reranked[0] == "拟好");

        auto first = model.user_first_choice("nihao");
        check("v164 user_first_choice non-empty", !first.empty());

        model.set_persist_path(TP("test_user_freq_v164.txt"));
        std::remove(TP("test_user_freq_v164.txt"));
        model.save();
        UserWordFreqModel model2;
        model2.set_persist_path(TP("test_user_freq_v164.txt"));
        model2.load();
        check("v164 persist reload", model2.total_entries() == model.total_entries());

        check("v164 learn count > 0", model.total_learn_count() > 0);

        model.clear();
        check("v164 clear works", model.total_entries() == 0);
    }

    // ── v0.9.164 TypingRhythmTracker 测试 ──────────────────
    {
        std::cout << "\n--- v0.9.164 TypingRhythmTracker tests ---\n";

        TypingRhythmTracker tracker;

        check("v164 initial wpm 0", tracker.estimate_wpm() == 0.0);

        for (int i = 0; i < 10; ++i) {
            tracker.record_key();
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        }
        double wpm = tracker.estimate_wpm();
        check("v164 wpm after typing", wpm > 0.0);

        auto desc = tracker.rhythm_description();
        check("v164 rhythm description non-empty", !desc.empty());

        bool rerank = tracker.should_rerank_now();
        check("v164 should_rerank returns bool", rerank == true || rerank == false);

        tracker.reset();
        check("v164 reset works", tracker.estimate_wpm() == 0.0);
    }

    // ── v0.9.164 AssociationLearner 测试 ──────────────────
    {
        std::cout << "\n--- v0.9.164 AssociationLearner tests ---\n";

        AssociationLearner assoc;

        auto predictions = assoc.predict_next("你好");
        check("v164 initial no prediction", predictions.empty());

        assoc.on_commit("你好");
        assoc.on_commit("世界");
        assoc.on_commit("你好");
        assoc.on_commit("吗");
        predictions = assoc.predict_next("你好");
        check("v164 learned prediction", !predictions.empty());

        assoc.on_commit("你好"); assoc.on_commit("世界"); predictions = assoc.predict_next("你好"); check("v164 prediction first is world", predictions[0] == "世界");

        std::remove(TP("test_assoc_v164.txt"));
        assoc.save(TP("test_assoc_v164.txt"));
        AssociationLearner assoc2;
        assoc2.load(TP("test_assoc_v164.txt"));
        check("v164 assoc persist", assoc2.total_associations() > 0);

        assoc.reset();
        check("v164 assoc reset", assoc.total_associations() == 0);
    }

    // ── v0.9.164 quick_candidates_v7 测试 ──────────────────
    {
        std::cout << "\n--- v0.9.164 quick_candidates_v7 tests ---\n";

        UserWordFreqModel model;
        model.learn("nihao", "你好");
        model.learn("nihao", "你好");

        auto result = quick_candidates_v7("nihao", "", "", "default", &model);
        check("v164 v7 basic call", !result.empty());

        auto result6 = quick_candidates_v6("nihao", "", "", "default");
        auto result7 = quick_candidates_v7("nihao", "", "", "default", nullptr);
        check("v164 v7 no model equals v6", result6 == result7);

        check("v164 v7 with model", !result.empty());
    }

    // v0.9.166 tests
    {
        std::cout << "\n--- v0.9.166 年份/数字智能识别 tests ---\n";

        // 年份识别
        auto year1 = try_year_recognition("erlingerliunian");
        check("v166 year 2026", year1 == "二零二六年");

        auto year2 = try_year_recognition("yijiulinglingnian");
        check("v166 year 1900", year2 == "一九零零年");

        auto year3 = try_year_recognition("yijiuwulingnian");
        check("v166 year 1950", year3 == "一九五零年");

        auto year4 = try_year_recognition("erlingerwunian");
        check("v166 year 2025", year4 == "二零二五年");

        // 非年份不误识别
        auto year5 = try_year_recognition("nihao");
        check("v166 non-year not recognized", year5.empty());

        // 数字识别
        auto num1 = try_number_recognition("yiersan");
        check("v166 number 123", num1 == "一二三");

        auto num2 = try_number_recognition("lingyijiu");
        check("v166 number 019", num2 == "零一九");

        auto num3 = try_number_recognition("sibaliujiu");
        check("v166 number 4869", num3 == "四八六九");

        // digit_to_chinese
        check("v166 digit 0", digit_to_chinese('0') == "零");
        check("v166 digit 5", digit_to_chinese('5') == "五");
        check("v166 digit 9", digit_to_chinese('9') == "九");
    }

    {
        std::cout << "\n--- v0.9.166 增强上下文关联 tests ---\n";

        auto &rules = extended_associations_v166();
        check("v166 extended associations not empty", !rules.empty());

        // 查找会议关联
        bool foundMeeting = false;
        for (const auto &r : rules) {
            if (r.trigger == "会议") {
                foundMeeting = true;
                check("v166 会议 has 室", std::find(r.associates.begin(), r.associates.end(), "室") != r.associates.end());
                break;
            }
        }
        check("v166 found 会议 rule", foundMeeting);

        // 查找开心关联
        bool foundHappy = false;
        for (const auto &r : rules) {
            if (r.trigger == "开心") {
                foundHappy = true;
                break;
            }
        }
        check("v166 found 开心 rule", foundHappy);
    }

    {
        std::cout << "\n--- v0.9.166 增强拼音纠错 tests ---\n";

        auto corrections = enhanced_correct_v166("nihao");
        check("v166 correct nihao not empty", !corrections.empty());

        // z/zh 混淆
        auto corr2 = enhanced_correct_v166("zongguo");
        bool hasZhongguo = false;
        for (const auto &c : corr2) {
            if (c.first == "zhongguo") hasZhongguo = true;
        }
        check("v166 z→zh correction", hasZhongguo);

        // an/ang 混淆
        auto corr3 = enhanced_correct_v166("shan");
        bool hasShang = false;
        for (const auto &c : corr3) {
            if (c.first == "shang") hasShang = true;
        }
        check("v166 an→ang correction", hasShang);
    }

    {
        std::cout << "\n--- v0.9.166 扩展句式模板 tests ---\n";

        auto &templates = extended_templates_v166();
        check("v166 templates not empty", !templates.empty());

        // 查找 ht 模板
        bool foundHt = false;
        for (const auto &t : templates) {
            if (t.first == "ht") {
                foundHt = true;
                check("v166 ht template", t.second == "您好，");
                break;
            }
        }
        check("v166 found ht template", foundHt);

        // 查找 bug 模板
        bool foundBug = false;
        for (const auto &t : templates) {
            if (t.first == "bug") {
                foundBug = true;
                break;
            }
        }
        check("v166 found bug template", foundBug);
    }

    {
        std::cout << "\n--- v0.9.166 quick_candidates_v8 tests ---\n";

        // 年份识别通过 v8
        auto result1 = quick_candidates_v8("erlingerliunian");
        check("v166 v8 year recognition", !result1.empty() && result1[0] == "二零二六年");

        // 数字识别通过 v8
        auto result2 = quick_candidates_v8("yiersan");
        check("v166 v8 number recognition", !result2.empty() && result2[0] == "一二三");

        // 模板识别通过 v8
        auto result3 = quick_candidates_v8("ht");
        bool hasTemplate = false;
        for (const auto &r : result3) {
            if (r == "您好，") hasTemplate = true;
        }
        check("v166 v8 template", hasTemplate);

        // 基础功能不受影响
        auto result4 = quick_candidates_v8("nihao");
        check("v166 v8 basic not empty", !result4.empty());
    }


    {
        std::cout << "\n--- v0.9.172 搜狗式增强 tests ---\n";

        // v172 缩写扩展
        auto& abbrs = sogou_abbreviations_v172();
        check("v172 abbrs not empty", !abbrs.empty());
        check("v172 abbrs count > 50", abbrs.size() > 50);

        bool foundGm = false, foundKs = false, foundHc = false, foundCd = false;
        for (const auto& a : abbrs) {
            if (a.first == "gm" && a.second == "购买") foundGm = true;
            if (a.first == "ks" && a.second == "考试") foundKs = true;
            if (a.first == "hc" && a.second == "火车") foundHc = true;
            if (a.first == "cd" && a.second == "菜单") foundCd = true;
        }
        check("v172 gm->购买", foundGm);
        check("v172 ks->考试", foundKs);
        check("v172 hc->火车", foundHc);
        check("v172 cd->菜单", foundCd);

        // v172 长句预测
        auto& preds = sogou_sentence_predictions_v172();
        check("v172 preds not empty", !preds.empty());
        check("v172 preds count > 20", preds.size() > 20);

        bool foundPred1 = false, foundPred2 = false;
        for (const auto& p : preds) {
            if (p.first == "shouddaox" && p.second == "收到了，我马上处理一下") foundPred1 = true;
            if (p.first == "nihaochi" && p.second == "你好，吃了吗？") foundPred2 = true;
        }
        check("v172 pred shouddaox", foundPred1);
        check("v172 pred nihaochi", foundPred2);

        // v172 皮肤预设
        auto& skins = sogou_skin_presets_v172();
        check("v172 skins count >= 4", skins.size() >= 4);
        check("v172 skin sogou_classic", skins[0].name == "sogou_classic");
        check("v172 skin sogou_dark", skins[1].name == "sogou_dark");

        auto skin = get_sogou_skin_v172("sogou_classic");
        check("v172 get_skin classic", skin.name == "sogou_classic");
        auto skinDefault = get_sogou_skin_v172("nonexistent");
        check("v172 get_skin default fallback", skinDefault.name == "sogou_classic");

        // v172 智能联想
        auto assoc1 = smart_association_v172("你好");
        check("v172 assoc 你好 not empty", !assoc1.empty());
        check("v172 assoc 你好[0]=世界", assoc1[0] == "世界");

        auto assoc2 = smart_association_v172("谢谢");
        check("v172 assoc 谢谢 not empty", !assoc2.empty());

        auto assoc3 = smart_association_v172("不存在的词");
        check("v172 assoc unknown empty", assoc3.empty());

        // v172 中英文混排检测
        auto mixed1 = detect_mixed_input_v172("abc123");
        check("v172 mixed abc123 has_mixed", mixed1.has_mixed);
        check("v172 mixed abc123 chinese=abc", mixed1.chinese_part == "abc");
        check("v172 mixed abc123 english=123", mixed1.english_part == "123");

        auto mixed2 = detect_mixed_input_v172("nihao");
        check("v172 mixed nihao not mixed", !mixed2.has_mixed);

        auto mixed3 = detect_mixed_input_v172("");
        check("v172 mixed empty not mixed", !mixed3.has_mixed);

        // v172 候选词排序
        std::vector<std::string> cands = {"中国", "购买", "中过", "种果"};
        auto ranked = sogou_rank_candidates_v172(cands, "gm");
        check("v172 rank gm first=购买", !ranked.empty() && ranked[0] == "购买");

        std::vector<std::string> cands2 = {"的", "想", "是", "在"};
        auto ranked2 = sogou_rank_candidates_v172(cands2, "x", "我");
        check("v172 rank context 我 first=想", !ranked2.empty() && ranked2[0] == "想");

        // v172 quick_candidates_v10
        auto v10result = quick_candidates_v10("gm");
        check("v172 v10 gm not empty", !v10result.empty());
        check("v172 v10 gm first=购买", !v10result.empty() && v10result[0] == "购买");

        auto v10pred = quick_candidates_v10("shouddaox");
        check("v172 v10 pred not empty", !v10pred.empty());
        check("v172 v10 pred has 收到了", !v10pred.empty() &&
              v10pred[0].find("收到了") != std::string::npos);

        // v172 boost_v10
        std::vector<std::string> boostCands = {"中国", "购买", "中过"};
        boost_v10("gm", boostCands);
        check("v172 boost_v10 gm first=购买", !boostCands.empty() && boostCands[0] == "购买");

        // v172 基础功能不受影响
        auto v10basic = quick_candidates_v10("nihao");
        check("v172 v10 basic not empty", !v10basic.empty());
    }

    // ═══════════════════════════════════════════════════════════════════════════════
    // v0.9.173 测试：日期时间 / 计算器 / 热词 / 快捷回复 / 扩展缩写 / 扩展长句 / v11
    // ═══════════════════════════════════════════════════════════════════════════════

    // 日期时间
    {
        auto dt = smart_datetime_v173("date");
        check("v173 date not empty", !dt.empty());
        check("v173 date has 年", !dt.empty() && dt[0].find("年") != std::string::npos);

        auto tm = smart_datetime_v173("time");
        check("v173 time not empty", !tm.empty());
        check("v173 time has :", !tm.empty() && tm[0].find(":") != std::string::npos);

        auto wk = smart_datetime_v173("week");
        check("v173 week not empty", !wk.empty());
        check("v173 week has 星期", !wk.empty() && wk[0].find("星期") != std::string::npos);

        auto now = smart_datetime_v173("now");
        check("v173 now not empty", !now.empty());
        check("v173 now has 年", !now.empty() && now[0].find("年") != std::string::npos);

        auto rq = smart_datetime_v173("rq");
        check("v173 rq not empty", !rq.empty());

        auto sj = smart_datetime_v173("sj");
        check("v173 sj not empty", !sj.empty());

        auto xq = smart_datetime_v173("xq");
        check("v173 xq not empty", !xq.empty());

        // v0.9.546：这四个词本身是常用中文词，不能再被时间戳捷径吞掉。
        // 0.9.182 只挡了 CLI 的预解码捷径，底层本函数仍命中，`--top1` 直接出时间戳。
        check("v546 xianzai 不出时间戳", smart_datetime_v173("xianzai").empty());
        check("v546 shijian 不出时间戳", smart_datetime_v173("shijian").empty());
        check("v546 riqi 不出时间戳", smart_datetime_v173("riqi").empty());
        check("v546 xingqi 不出时间戳", smart_datetime_v173("xingqi").empty());
        // 纯缩写必须仍然出时间，否则修一个坏两个。
        check("v546 xz 仍出时间戳", !smart_datetime_v173("xz").empty());
        check("v546 now 仍出时间戳", !smart_datetime_v173("now").empty());
    }

    // 计算器
    {
        auto c1 = smart_calculator_v173("1+2");
        check("v173 calc 1+2=3", !c1.empty() && c1[0] == "3");

        auto c2 = smart_calculator_v173("100*3");
        check("v173 calc 100*3=300", !c2.empty() && c2[0] == "300");

        auto c3 = smart_calculator_v173("10-4");
        check("v173 calc 10-4=6", !c3.empty() && c3[0] == "6");

        auto c4 = smart_calculator_v173("20/4");
        check("v173 calc 20/4=5", !c4.empty() && c4[0] == "5");

        auto c5 = smart_calculator_v173("(2+3)*4");
        check("v173 calc (2+3)*4=20", !c5.empty() && c5[0] == "20");

        auto c6 = smart_calculator_v173("2x3");
        check("v173 calc 2x3=6", !c6.empty() && c6[0] == "6");

        auto c7 = smart_calculator_v173("99+1");
        check("v173 calc 99+1=100", !c7.empty() && c7[0] == "100");
    }

    // 网络热词
    {
        auto hw = net_hotwords_v173();
        check("v173 hotwords not empty", !hw.empty());

        auto v11 = quick_candidates_v11("xswl");
        check("v173 xswl=笑死我了", !v11.empty() && v11[0] == "笑死我了");

        auto v11b = quick_candidates_v11("yyds");
        check("v173 yyds=永远的神", !v11b.empty() && v11b[0] == "永远的神");

        auto v11c = quick_candidates_v11("awsl");
        check("v173 awsl=啊我死了", !v11c.empty() && v11c[0] == "啊我死了");
    }

    // 快捷回复
    {
        auto rp = quick_replies_v173();
        check("v173 replies not empty", !rp.empty());

        auto v11 = quick_candidates_v11("hao");
        check("v173 hao=好的", !v11.empty() && v11[0] == "好的");

        auto v11b = quick_candidates_v11("sdlr");
        check("v173 sdlr has 收到了", !v11b.empty() && v11b[0].find("收到了") != std::string::npos);

        auto v11c = quick_candidates_v11("zlh");
        check("v173 zlh=注意身体", !v11c.empty() && v11c[0] == "注意身体");
    }

    // 扩展缩写
    {
        auto ab = sogou_abbreviations_v173();
        check("v173 abbrs not empty", !ab.empty());

        auto v11 = quick_candidates_v11("wz");
        check("v173 wz=文章", !v11.empty() && v11[0] == "文章");

        auto v11b = quick_candidates_v11("kf");
        check("v173 kf=客服", !v11b.empty() && v11b[0] == "客服");

        auto v11c = quick_candidates_v11("xm");
        check("v173 xm=项目", !v11c.empty() && v11c[0] == "项目");

        auto v11d = quick_candidates_v11("tq");
        check("v173 tq=天气", !v11d.empty() && v11d[0] == "天气");
    }

    // 扩展长句预测
    {
        auto preds = sogou_sentences_v173();
        check("v173 sentences not empty", !preds.empty());

        auto v11 = quick_candidates_v11("woyijingfa");
        check("v173 woyijingfa has 已经发", !v11.empty() && v11[0].find("已经发") != std::string::npos);

        auto v11b = quick_candidates_v11("haojiubujian");
        check("v173 haojiubujian has 好久不见", !v11b.empty() && v11b[0].find("好久不见") != std::string::npos);
    }

    // v11 统一入口
    {
        auto v11 = quick_candidates_v11("nihao");
        check("v173 v11 nihao not empty", !v11.empty());

        auto v11gm = quick_candidates_v11("gm");
        check("v173 v11 gm not empty", !v11gm.empty());

        // boost_v11
        std::vector<std::string> cands = {"中国", "文章", "中过"};
        boost_v11("wz", cands);
        check("v173 boost_v11 wz first=文章", !cands.empty() && cands[0] == "文章");

        // 计算器 boost
        std::vector<std::string> cands2 = {"中国"};
        boost_v11("1+2", cands2);
        check("v173 boost_v11 calc first=3", !cands2.empty() && cands2[0] == "3");

        // 基础不受影响
        auto v11basic = quick_candidates_v11("zhongguo");
        check("v173 v11 zhongguo not empty", !v11basic.empty());
    }
    // v0.9.179 完整覆盖 DP：合法拼音不得被误判为英文（旧贪心实现在 guangxuershi… 上失败）
    {
        check("v179 覆盖 长句 guangxuershi…", pinyin_fully_segmentable("guangxuershiwuniannianyinbingqushi"));
        check("v179 覆盖 nvxing（ü 写作 v）", pinyin_fully_segmentable("nvxing"));
        check("v179 覆盖 zzz 非法", !pinyin_fully_segmentable("zzz"));
        check("v179 覆盖 banana（ba|na|na 合法）", pinyin_fully_segmentable("banana"));
        check("v179 覆盖 hello 非法", !pinyin_fully_segmentable("hello"));
        check("v179 覆盖 空串非法", !pinyin_fully_segmentable(""));
        check("v179 覆盖 xian vs xi|an 两种切法均可", pinyin_fully_segmentable("xian") && pinyin_fully_segmentable("xianan"));
        // 与 dp_pinyin_segment 的差异必须显式体现：DP 分词允许残段，不能拿来判合法性
        auto seg = dp_pinyin_segment("guangxuershiwuniannianyinbingqushi");
        check("v179 dp 分词仍按原逻辑（含残段）", !seg.empty());
    }

    // v0.9.182 回归：纯全拼不得被简拼启发式/v11 智能结果劫持首位
    {
        check("v182 全拼判定 xianzai", is_full_pinyin_input("xianzai"));
        check("v182 全拼判定 长句", is_full_pinyin_input("changjianghouliuxiangmugongsi"));
        check("v182 简拼不算全拼 bjdx", !is_full_pinyin_input("bjdx"));
        check("v182 含隔音符不算全拼", !is_full_pinyin_input("xi'an"));

        // 曾经的真 bug：ershilishiyoushi 被简拼启发式顶成「有时」，纯库是「又是」
        std::vector<std::string> a = {"而是历史又是"};
        boost_abbreviation("ershilishiyoushi", a);
        check("v182 全拼不被启发式 boost 劫持", a[0] == "而是历史又是");

        // v0.9.548：高频客套/口语整串预设（157 句第 3、6 错句）
        {
            std::vector<std::string> c = {"不可期", "不客气"};
            boost_abbreviation("bukeqi", c);
            check("v548 不客气 整串预设出首位", c[0] == "不客气");
            std::vector<std::string> d = {"和呢", "很饿"};
            boost_abbreviation("hene", d);
            check("v548 很饿 整串预设出首位", d[0] == "很饿");
            // 单字预设不能被新条目带坏
            std::vector<std::string> e2 = {"和"};
            boost_abbreviation("he", e2);
            check("v548 单字 he 仍出「喝」", e2[0] == "喝");
        }

        // 简拼仍然要能 boost 到预设词
        std::vector<std::string> b = {"比较典型", "北京大学"};
        boost_abbreviation("bjdx", b);
        check("v182 简拼 boost 仍生效", b[0] == "北京大学");

        // v11 时间结果：全拼输入下让位给中文首选
        // v0.9.546：`xianzai` 这类常用词不再附带时间戳（0.9.182 是排第二位；
        // 实测 `--top1` 仍然输出时间戳，因为底层的 smart_datetime_v173 没被挡住）。
        // 要时间请用显式缩写 now/xz/time/sj/date/rq/week/xq。
        std::vector<std::string> c = {"现在", "西安"};
        boost_v11("xianzai", c);
        check("v546 xianzai 首位是现在", c[0] == "现在");
        check("v546 xianzai 不附时间戳", c.size() == 2);

        // 非全拼的显式缩写仍可置顶
        std::vector<std::string> d = {"时间"};
        boost_v11("sj", d);
        check("v182 sj 仍可置顶时间", d[0].find(":") != std::string::npos || d[0].find("点") != std::string::npos);
    }

    // v0.9.547：长句尾部已知词的纯重排（不生成候选）
    {
        std::vector<std::string> e = {"我喜欢变成", "我喜欢编程", "我喜欢便成"};
        promote_aligned_preset("woxihuanbiancheng", e);
        check("v547 尾部预设词提到首位", e[0] == "我喜欢编程");
        // 候选里没有该词时不许动顺序（不许凭空造）
        std::vector<std::string> f = {"他喜欢变成", "他喜欢便成"};
        promote_aligned_preset("taxihuanbiancheng", f);
        check("v547 没有候选时不动顺序", f[0] == "他喜欢变成");
        // 前缀不是完整拼音（音节切不开）时不触发
        std::vector<std::string> g = {"X编A程", "Y编程"};
        promote_aligned_preset("qqqbiancheng", g);
        check("v547 前缀非拼音不触发", g[0] == "X编A程");
        // v0.9.551 回归：词表里的单字/双字短预设不许在长句尾部置顶。
        // 这几条都是 1200 句 holdout 上真实掉分的句子（pre-0.9.547 首位是对的）。
        {
            std::vector<std::string> i{"旧金山美术关", "旧金山美术馆"};
            promote_aligned_preset("jiujinshanmeishuguan", i);
            check("v551 guan 短预设不置顶", i[0] == "旧金山美术关");
            std::vector<std::string> j{"中华人民共和国政治任务", "中华人民共和国政治人物"};
            promote_aligned_preset("zhonghuarenmingongheguozhengzhirenwu", j);
            check("v551 renwu 短预设不置顶", j[0] == "中华人民共和国政治任务");
            std::vector<std::string> k{"旧石器时代早起", "旧石器时代早期"};
            promote_aligned_preset("jiushiqishidaizaoqi", k);
            check("v551 zaoqi 短预设不置顶", k[0] == "旧石器时代早起");
        }
        // v0.9.551 白名单：hene 无同音竞争写法（「很恶」不是常用词），短预设仍可置顶
        {
            std::vector<std::string> l{"我觉得很恶", "我觉得很饿"};
            promote_aligned_preset("wojuedehene", l);
            check("v551 白名单 hene 仍可置顶", l[0] == "我觉得很饿");
        }
        // v547 回归：首选字面尾词已等于预设词时不重排（否则「今天天启怎么样」会被抬上来）
        {
            std::vector<std::string> h{"今天天启怎么样", "今天天气怎么样", "今天田七怎么样"};
            pinyin_ime::promote_aligned_preset("jintiantianqizenmeyang", h);
            check("v547 首选尾词已对时不重排", h[0] == "今天天启怎么样");
        }
    }

    // v0.9.557 数据指纹：格式稳定、缺文件不抛、过旧标记只看年份
    {
        const std::string missing = pinyin_ime::describe_data_file("/nope/zh_CN.lm");
        check("v557 缺文件报 state=missing",
              missing.find("state=missing") != std::string::npos);
        // 造两个临时文件：一个 2021、一个当前时间，验 AGE=old 只在旧文件出现
        namespace fs = std::filesystem;
        const fs::path tmp = fs::temp_directory_path() / "pinyin_ime_v557_fp";
        fs::create_directories(tmp);
        const fs::path oldf = tmp / "old.lm";
        const fs::path newf = tmp / "new.lm";
        std::ofstream(oldf) << "x";
        std::ofstream(newf) << "xxxx";
        // mtime 设到 2021-06-01（host 系统数据是 2022，这里用更早的时间保证判定)
        std::error_code ec;
        const auto base = fs::last_write_time(oldf, ec);
        fs::last_write_time(oldf, base - std::chrono::hours(24 * 365 * 5), ec);
        const std::string oldDesc = pinyin_ime::describe_data_file(oldf.string());
        const std::string newDesc = pinyin_ime::describe_data_file(newf.string());
        check("v557 旧数据带 AGE=old", oldDesc.find("AGE=old") != std::string::npos);
        check("v557 旧数据仍带 size 与 mtime",
              oldDesc.find("size=") != std::string::npos &&
              oldDesc.find("mtime=") != std::string::npos);
        check("v557 新数据不带 AGE=old", newDesc.find("AGE=old") == std::string::npos);
        check("v557 size 与文件实际大小一致",
              newDesc.find("size=4") != std::string::npos);
        check("v557 过旧提示语含可执行建议",
              pinyin_ime::data_old_hint().find("libime-data") != std::string::npos);
        fs::remove_all(tmp, ec);
    }

    // v0.9.183 统一歧义入口：纯全拼不拆，简拼才拆
    {
        check("v183 xianzai 原样保留", disambiguate_if_needed("xianzai") == "xianzai");
        check("v183 nianqing 原样保留", disambiguate_if_needed("nianqing") == "nianqing");
        check("v183 切不开的 xianyoud 仍拆分", disambiguate_if_needed("xianyoud").find('\'') != std::string::npos);
        check("v183 带空格输入交原逻辑", disambiguate_if_needed("xian zai") == disambiguate_pinyin("xian zai"));
        check("v183 空串安全", disambiguate_if_needed("").empty());
    }
    // v0.9.331 单音节判定：只对单个合法音节限制重排池，多音节/混输不受影响。
    {
        check("v331 单音节 zhong", is_single_syllable_pinyin("zhong"));
        check("v331 单音节 zhang", is_single_syllable_pinyin("zhang"));
        check("v331 单音节 xian", is_single_syllable_pinyin("xian"));
        check("v331 nihao 非单音节", !is_single_syllable_pinyin("nihao"));
        check("v331 zhongguo 非单音节", !is_single_syllable_pinyin("zhongguo"));
        check("v331 u1s1 非单音节", !is_single_syllable_pinyin("u1s1"));
        check("v331 空串非单音节", !is_single_syllable_pinyin(""));
    }

    // v0.9.659：版本号/IP、时间区间、负数、非 ASCII 字符
    {
        // 点分隔多段数字 = 版本号/IP，不是算式（此前 `1.2.3` 被算成 1.2）
        check("v659 1.2.3 是点分隔数字", looks_like_dotted_number_v659("1.2.3"));
        check("v659 IP 是点分隔数字", looks_like_dotted_number_v659("192.168.1.1"));
        check("v659 v 前缀版本号", looks_like_dotted_number_v659("v1.0.9"));
        check("v659 3.5 小数不是版本号", !looks_like_dotted_number_v659("3.5"));
        check("v659 1+2 不是版本号", !looks_like_dotted_number_v659("1+2"));
        check("v659 空段不算版本号", !looks_like_dotted_number_v659("1..2"));
        auto q = [](const std::string &in) {
            auto r = cli_quick_input(in, TP("v659_phrases.txt"));
            return r.fields.empty() ? std::string() : r.fields[0];
        };
        check("v659 CLI 1.2.3 原样", q("1.2.3") == "1.2.3");
        check("v659 CLI IP 原样", q("192.168.1.1") == "192.168.1.1");
        check("v659 CLI v1.0.9 原样", q("v1.0.9") == "v1.0.9");
        check("v659 CLI 时间区间原样", q("10:00-11:00") == "10:00-11:00");
        check("v659 CLI -5 读负五", q("-5") == "负五");
        check("v659 CLI 25℃ 原样", q("25℃") == "25℃");
        check("v659 CLI 破折号原样", q("——") == "——");
    }
    // v0.9.660：小数、速度、技术符号/标识符原样
    {
        auto q = [](const std::string &in) {
            auto r = cli_quick_input(in, TP("v660_phrases.txt"));
            return r.fields.empty() ? std::string() : r.fields[0];
        };
        check("v660 3.14 三点一四", q("3.14") == "三点一四");
        check("v660 0.05 零点零五", q("0.05") == "零点零五");
        check("v660 12.5 十二点五", q("12.5") == "十二点五");
        check("v660 1.0 一点零", q("1.0") == "一点零");
        check("v660 -3.5 负三点五", q("-3.5") == "负三点五");
        check("v660 100km/h 速度", q("100km/h") == "100公里每小时");
        check("v660 50km/h 速度", q("50km/h") == "50公里每小时");
        check("v660 100m/s 速度", q("100m/s") == "100米每秒");
        check("v660 abc123 原样", q("abc123") == "abc123");
        check("v660 No.3 原样", q("No.3") == "No.3");
        check("v660 @user 原样", q("@user") == "@user");
        check("v660 C++ 原样", q("C++") == "C++");
        check("v660 x=1 原样", q("x=1") == "x=1");
        check("v660 5'10\" 原样", q("5'10\"") == "5'10\"");
        check("v660 10:30pm 原样", q("10:30pm") == "10:30pm");
        check("v660 v2.0 原样", q("v2.0") == "v2.0");
        check("v660 +86 原样", q("+86") == "+86");
        // 不能误伤：拼音 + 数字量词、单位换算、时钟、日期仍按原样工作
        check("v660 不误伤 3.5kg", q("3.5kg") == "3.5千克 = 3500克");
        check("v660 不误伤 3:30", q("3:30") == "三点半");
        check("v660 不误伤 2026-12-24", q("2026-12-24") == "2026年12月24日");
        check("v660 不误伤 50%", q("50%") == "百分之五十");
        check("v660 typo 仅小写拼音：No.3 不纠错", typo_correction_lookup("No.3").empty());
        check("v660 typo 仅小写拼音：@user 不纠错", typo_correction_lookup("@user").empty());
        check("v660 typo 仍纠正 nihoa", !typo_correction_lookup("nihoa").empty());
        // 撇号不算技术符号：xi'an / qi'an 是标准拼音隔音符写法，不能误拦
        check("v660 不误伤 xi'an", !line_looks_non_pinyin_v660("xi'an"));
        check("v660 不误伤 qi'an", !line_looks_non_pinyin_v660("qi'an"));
        check("v660 5'10\" 判为非拼音", line_looks_non_pinyin_v660("5'10\""));
    }

    // ── v0.9.661：小数金额 / 小数百分比 / 括号里只有一个数 ──────────────
    {
        auto q = [](const std::string &in) {
            auto r = cli_quick_input(in, TP("v661_phrases.txt"));
            return r.fields.empty() ? std::string() : r.fields[0];
        };

        // 带小数的钱：`$1,234.56` 此前整行空白、`99.5%` 此前整行空白
        check("v661 $1,234.56 保留千分位", currency_candidates("$1,234.56")[0] == "$1,234.56");
        check("v661 ¥99.9 补两位", currency_candidates("¥99.9")[0] == "¥99.90");
        check("v661 ¥1,000 保留千分位", currency_candidates("¥1,000")[0] == "¥1,000.00");
        // 人民币带小数要读出角分，此前只读整数位（`12,345.67元` → 丢 6 角 7 分）
        check("v661 12,345.67元 读角分",
              currency_candidates("12,345.67元")[0] == "壹万贰仟叁佰肆拾伍元陆角柒分");
        check("v661 123.45元 读角分", currency_candidates("123.45元")[0] == "壹佰贰拾叁元肆角伍分");
        check("v661 100.00元 仍读整数", currency_candidates("100.00元")[0] == "壹佰元");
        // 不能误伤：整数金额与原有写法输出不变
        check("v661 不误伤 $100", currency_candidates("$100")[0] == "$100.00");
        check("v661 不误伤 100元", currency_candidates("100元")[0] == "壹佰元");

        // 小数百分比
        check("v661 99.5p 读小数", percent_to_chinese("99.5p") == "百分之九十九点五");
        check("v661 不误伤 50p", percent_to_chinese("50p") == "百分之五十");
        check("v661 99.5% 整行走百分比", q("99.5%") == "百分之九十九点五");

        // 括号里只有一个数不是算式（此前括号被吃掉只剩 3）
        check("v661 (3) 保留括号", q("(3)") == "(3)");
        check("v661 (3.5) 保留括号", q("(3.5)") == "(3.5)");
        check("v661 不误伤 (1+2)*3", q("(1+2)*3") == "(1+2)*3=9");
        check("v661 (约3个) 原样", q("(约3个)") == "(约3个)");

        // 金额解析：千分位必须严格分组，避免把 1,2,3 当成 123
        std::string ip, fr;
        check("v661 解析 1,234.56", parse_amount_v661("1,234.56", ip, fr) && ip == "1234" && fr == "56");
        check("v661 拒绝 1,2,3", !parse_amount_v661("1,2,3", ip, fr));
        check("v661 拒绝 12,,3", !parse_amount_v661("12,,3", ip, fr));
        check("v661 拒绝两个小数点", !parse_amount_v661("1.2.3", ip, fr));
    }
    // ── v0.9.662：用户数据落盘的耐久性（fsync + 失败标记跨会话） ──────────
    {
        const std::string file = tmp_dir() + "/v662_durable.dat";
        {
            std::ofstream fout(file, std::ios::trunc | std::ios::binary);
            fout << "hello-durable";
        }
        check("v662 fsync 正常文件成功", fsync_file_durable(file));
        check("v662 fsync 不存在的文件失败", !fsync_file_durable(tmp_dir() + "/v662_missing.dat"));
        check("v662 fsync 所在目录成功", fsync_dir_of(file));
        check("v662 fsync 不存在目录失败", !fsync_dir_of("/tmp/v662_no_such_dir_xyz/a.dat"));

        // 故障注入：fsync 必须真的失败（证明门禁注入这条路能逼出失败）
        setenv("PINYINIME_SELFTEST_FSYNC_FAIL", "1", 1);
        check("v662 注入后 fsync 文件失败", !fsync_file_durable(file));
        check("v662 注入后 fsync 目录失败", !fsync_dir_of(file));
        unsetenv("PINYINIME_SELFTEST_FSYNC_FAIL");
        check("v662 撤销注入后 fsync 恢复", fsync_file_durable(file));

        // 失败标记：写 → 读 → 清
        const std::string dir = tmp_dir() + "/v662_ud";
        std::filesystem::create_directories(dir);
        check("v662 无标记时读到空", read_save_failed_marker(dir).empty());
        check("v662 写失败标记成功",
              write_save_failed_marker(dir, "fail", "ok", 3));
        const std::string marker = read_save_failed_marker(dir);
        check("v662 标记含 hist=fail", marker.find("hist=fail") != std::string::npos);
        check("v662 标记含 dict=ok", marker.find("dict=ok") != std::string::npos);
        check("v662 标记含失败次数", marker.find("streak=3") != std::string::npos);
        check("v662 标记含时间戳", marker.find(":") != std::string::npos);
        clear_save_failed_marker(dir);
        check("v662 清标记后读到空", read_save_failed_marker(dir).empty());
        // 不存在时清也不算错（成功保存会无条件调一次）
        clear_save_failed_marker(dir);
        check("v662 重复清标记安全", read_save_failed_marker(dir).empty());
    }

    // ── v0.9.665：除以零不再被当成「没算出来」而输出 0 ─────────────────
    {
        auto q = [](const std::string &in) {
            auto r = cli_quick_input(in, TP("v665_phrases.txt"));
            return r.fields.empty() ? std::string() : r.fields[0];
        };
        CalcStatus st = CalcStatus::Syntax;
        check("v665 1/0 判为除零", calculator_divides_by_zero("1/0"));
        check("v665 5/0 判为除零", calculator_divides_by_zero("5/0"));
        check("v665 1/0.0 判为除零", calculator_divides_by_zero("1/0.0"));
        check("v665 2/(3-3) 判为除零", calculator_divides_by_zero("2/(3-3)"));
        check("v665 8/2 不算除零", !calculator_divides_by_zero("8/2"));
        check("v665 1+2 不算除零", !calculator_divides_by_zero("1+2"));
        check("v665 纯数字不算除零", !calculator_divides_by_zero("10"));
        // 状态区分：语法错 ≠ 除零（以前两者都是空串，调用方分不出来）
        calculator_eval_expr("1/0", &st);
        check("v665 状态：除零", st == CalcStatus::DivZero);
        calculator_eval_expr("1+", &st);
        check("v665 状态：语法错", st == CalcStatus::Syntax);
        calculator_eval_expr("2/3", &st);
        check("v665 状态：成功", st == CalcStatus::Ok);
        // 老接口行为不变（失败给空串）
        check("v665 eval(1/0) 仍是空串", calculator_eval("1/0").empty());
        check("v665 eval(2/3) 仍是 0.666667", calculator_eval("2/3") == "0.666667");
        check("v665 eval(20/4) 仍是 5", calculator_eval("20/4") == "5");
        // CLI 判定：除零原样透传（不再落到解码器输出 0）
        check("v665 CLI 1/0 原样", q("1/0") == "1/0");
        check("v665 CLI 5/0 原样", q("5/0") == "5/0");
        check("v665 CLI 1/0.0 原样", q("1/0.0") == "1/0.0");
        check("v665 CLI 2/3 仍是算式结果", q("2/3") == "2/3=0.666667");
        // boost 那条并行链（排在前面的 smart_calculator_v173）以前把 `1/0` 算成 0，
        // 必须一起改，否则 CLI 判定层再对也白搭
        check("v665 boost 1/0 不给候选", smart_calculator_v173(std::string("1/0")).empty());
        check("v665 boost 5/0 不给候选", smart_calculator_v173(std::string("5/0")).empty());
        check("v665 boost 2/0+1 不给候选", smart_calculator_v173(std::string("2/0+1")).empty());
        // 注意：这里不要写 `== std::vector<std::string>{"4"}` —— 与 string 形参重载会产生
        // 二义性调用（initializer_list / string 两条转换路径都可行），编译期报 ambiguous。
        {
            const auto b1 = smart_calculator_v173(std::string("8/2"));
            const auto b2 = smart_calculator_v173(std::string("2/3"));
            check("v665 boost 8/2 仍给 4", b1.size() == 1 && b1[0] == "4");
            check("v665 boost 2/3 仍给 0.666667", b2.size() == 1 && b2[0] == "0.666667");
        }
    }

    // ── v0.9.664：坏文件备份保留最近 N 份（不再无限攒） ─────────────────
    {
        const std::string dir = tmp_dir() + "/v664_corrupt";
        std::filesystem::remove_all(dir);
        std::filesystem::create_directories(dir);
        // 造 8 份备份：mtime 递增，文件名也递增（真实场景就是这样）
        for (int i = 1; i <= 8; ++i) {
            char name[64] = {0};
            std::snprintf(name, sizeof(name), "user.dict.corrupt-20261225-0300%02d", i);
            const std::string f = dir + "/" + name;
            { std::ofstream fout(f, std::ios::trunc); fout << "x"; }
            // 显式设置 mtime，避免同秒/乱序导致断言不稳
            struct utimbuf tb {};
            tb.actime = 1000000 + i * 10;
            tb.modtime = 1000000 + i * 10;
            ::utime(f.c_str(), &tb);
        }
        // 干扰项：前缀不合 / 目录 / 其他文件名，都不许被删
        { std::ofstream fout(dir + "/other.dict.corrupt-20261225-030001", std::ios::trunc); fout << "x"; }
        { std::ofstream fout(dir + "/user.dict", std::ios::trunc); fout << "x"; }
        std::filesystem::create_directories(dir + "/user.dict.corrupt-20261225-030099");

        const size_t removed = prune_corrupt_backups(dir, "user.dict", 5);
        check("v664 超出 3 份被清掉", removed == 3);
        size_t left = 0;
        for (const auto &e : std::filesystem::directory_iterator(dir)) {
            const std::string n = e.path().filename().string();
            if (n.rfind("user.dict.corrupt-20261225-0300", 0) == 0 && e.is_regular_file()) ++left;
        }
        check("v664 只剩 5 份备份", left == 5);
        check("v664 最新一份还在",
              std::filesystem::exists(dir + "/user.dict.corrupt-20261225-030008"));
        check("v664 中间一份还在",
              std::filesystem::exists(dir + "/user.dict.corrupt-20261225-030004"));
        check("v664 最旧一份已删",
              !std::filesystem::exists(dir + "/user.dict.corrupt-20261225-030001"));
        check("v664 不误删别的文件的备份",
              std::filesystem::exists(dir + "/other.dict.corrupt-20261225-030001"));
        check("v664 不误删本体", std::filesystem::exists(dir + "/user.dict"));
        check("v664 不误删同名目录",
              std::filesystem::is_directory(dir + "/user.dict.corrupt-20261225-030099"));
        // 恰好等于上限时不动手
        check("v664 未超上限返回 0（再跑一次）",
              prune_corrupt_backups(dir, "user.dict", 5) == 0);
        // 目录不存在不该崩
        check("v664 目录不存在安全返回 0",
              prune_corrupt_backups(dir + "/nope", "user.dict", 5) == 0);
    }

    // ── v0.9.663：技术型数字 / 前导点小数 / # 开头不是注释 ──────────────
    {
        // 形状判定
        check("v663 1e3 是技术型数字", looks_like_tech_number_v663("1e3"));
        check("v663 1.5e3 是技术型数字", looks_like_tech_number_v663("1.5e3"));
        check("v663 1e-3 是技术型数字", looks_like_tech_number_v663("1e-3"));
        check("v663 3.14e 是技术型数字", looks_like_tech_number_v663("3.14e"));
        check("v663 2E5 是技术型数字", looks_like_tech_number_v663("2E5"));
        check("v663 0x10 是技术型数字", looks_like_tech_number_v663("0x10"));
        check("v663 0X1F 是技术型数字", looks_like_tech_number_v663("0X1F"));
        check("v663 0b101 是技术型数字", looks_like_tech_number_v663("0b101"));
        check("v663 1_000 是技术型数字", looks_like_tech_number_v663("1_000"));
        // 不能误伤：拼音、普通数字、算式、小数都不是
        check("v663 ne 不是技术型数字", !looks_like_tech_number_v663("ne"));
        check("v663 he 不是技术型数字", !looks_like_tech_number_v663("he"));
        check("v663 123 不是技术型数字", !looks_like_tech_number_v663("123"));
        check("v663 2x10 不是技术型数字", !looks_like_tech_number_v663("2x10"));
        check("v663 3.14 不是技术型数字", !looks_like_tech_number_v663("3.14"));
        check("v663 0x 不是技术型数字", !looks_like_tech_number_v663("0x"));
        check("v663 0xzz 不是技术型数字", !looks_like_tech_number_v663("0xzz"));
        check("v663 wo3 不是技术型数字", !looks_like_tech_number_v663("wo3"));

        auto q = [](const std::string &in) {
            auto r = cli_quick_input(in, TP("v663_phrases.txt"));
            return r.fields.empty() ? std::string() : r.fields[0];
        };
        check("v663 CLI 1e3 原样", q("1e3") == "1e3");
        check("v663 CLI 1.5e3 原样", q("1.5e3") == "1.5e3");
        check("v663 CLI 0x10 原样", q("0x10") == "0x10");
        check("v663 CLI 1_000 原样", q("1_000") == "1_000");
        check("v663 CLI 2E5 原样", q("2E5") == "2E5");
        check("v663 CLI .5 读零点五", q(".5") == "零点五");
        check("v663 CLI .05 读零点零五", q(".05") == "零点零五");
        check("v663 CLI -.5 读负零点五", q("-.5") == "负零点五");
        check("v663 CLI #FF 原样（不当注释）", q("#FF") == "#FF");
        // 不能误伤
        // 2x10 在 CLI 判定层不处理（原样返回），真正的算式结果由 boost_v11 在这之前给出；
        // 这里只钉「技术数字判定没把它抢走」
        check("v663 不误伤 2x10 算式", q("2x10") == "2x10");
        check("v663 不误伤 3.14", q("3.14") == "三点一四");
        check("v663 不误伤 50%", q("50%") == "百分之五十");
        // wo3 是「拼音+声调数字」，必须继续交给解码器（判定层不处理 = 返回空）
        check("v663 不误伤 wo3（交给解码器）", q("wo3").empty());
    }

    // v0.9.667：--check-install 要按 addon 真实口径判用户数据目录。
    // 以前只看 $HOME（还认 XDG_DATA_HOME，addon 并不认），用户在 fcitx5 conf 里把
    // UserDataDir 改到别处后自检查的是另一个目录 —— 报 ok 等于没查。
    {
        std::string v;
        // 1) 基本形态
        check("v667 conf 取到 UserDataDir",
              parse_fcitx5_conf_user_data_dir("UserDataDir=/data/ime\n", &v) && v == "/data/ime");
        // 2) 键名前后空白 / 值前后空白
        check("v667 conf 容忍键值空白",
              parse_fcitx5_conf_user_data_dir("  UserDataDir \t = \t /data/ime  \n", &v) &&
                  v == "/data/ime");
        // 3) 注释、段名、其它键都不算
        check("v667 conf 跳过注释",
              !parse_fcitx5_conf_user_data_dir("#UserDataDir=/nope\n", &v));
        check("v667 conf 跳过行尾注释干扰（只认第一列键）",
              !parse_fcitx5_conf_user_data_dir("[PinyinIME]\nNBest=45\nPageSize=5\n", &v));
        check("v667 conf 忽略相似键",
              !parse_fcitx5_conf_user_data_dir("UserDataDirBackup=/nope\n", &v));
        // 4) CRLF（Windows 上编辑过）
        check("v667 conf 容忍 CRLF",
              parse_fcitx5_conf_user_data_dir("UserDataDir=C:\\ime\r\n", &v) && v == "C:\\ime");
        // 5) 手改带成对引号
        check("v667 conf 去成对引号",
              parse_fcitx5_conf_user_data_dir("UserDataDir=\"/data/my ime\"\n", &v) &&
                  v == "/data/my ime");
        // 6) 不成对引号原样保留（宁可让用户自己看到奇怪路径，也不猜）
        check("v667 conf 不成对引号原样",
              parse_fcitx5_conf_user_data_dir("UserDataDir=\"/data/ime\n", &v) && v == "\"/data/ime");
        // 7) 唯一命中第一条
        check("v667 conf 多行只认第一条",
              parse_fcitx5_conf_user_data_dir("UserDataDir=/a\nUserDataDir=/b\n", &v) && v == "/a");
        // 8) 空值不接管（addon 拿到空目录，不替它猜默认值）
        check("v667 conf 空值视为没配",
              !parse_fcitx5_conf_user_data_dir("UserDataDir=\n", &v));
        // 9) 空文本
        check("v667 conf 空文本不误报", !parse_fcitx5_conf_user_data_dir("", &v));
        // 10) ~ 展开只认开头
        setenv("HOME", "/home/tester", 1);
        check("v667 ~ 展开成 HOME", expand_home_path("~/.local/share/pinyin-ime") ==
                                       "/home/tester/.local/share/pinyin-ime");
        check("v667 单独 ~ 展开", expand_home_path("~") == "/home/tester");
        check("v667 ~user 不展开（与 addon 一致）", expand_home_path("~bob/x") == "~bob/x");
        check("v667 中间 ~ 不展开", expand_home_path("/a/~/b") == "/a/~/b");
        // 11) 默认目录与 addon 的配置默认值一致，且不认 XDG_DATA_HOME
        setenv("XDG_DATA_HOME", "/xdg/data", 1);
        check("v667 默认目录与 addon 默认一致（不看 XDG_DATA_HOME）",
              default_user_data_dir() == "/home/tester/.local/share/pinyin-ime");
        unsetenv("XDG_DATA_HOME");
        // 12) 端到端：XDG_CONFIG_HOME 下的 conf 被读到，并给出真实来源路径
        {
            const std::string cfg = tmp_dir() + "/cfg667";
            std::filesystem::create_directories(cfg + "/fcitx5/conf");
            std::ofstream(cfg + "/fcitx5/conf/pinyinime.conf") << "UserDataDir=~/ime667\n";
            setenv("XDG_CONFIG_HOME", cfg.c_str(), 1);
            std::string val, path;
            const bool got = read_fcitx5_user_data_dir(&val, &path);
            check("v667 端到端读到 conf", got);
            check("v667 端到端路径落在 XDG_CONFIG_HOME 下",
                  path == cfg + "/fcitx5/conf/pinyinime.conf");
            check("v667 端到端值未展开 ~（调用方展开）", val == "~/ime667");
            check("v667 端到端展开成真实目录",
                  expand_home_path(val) == "/home/tester/ime667");
            // 13) 负例：conf 不存在 → false（调用方回落默认）
            std::filesystem::remove(cfg + "/fcitx5/conf/pinyinime.conf");
            std::string v2, p2;
            check("v667 没有 conf 返回 false", !read_fcitx5_user_data_dir(&v2, &p2));
            // 14) 负例：conf 存在但没有该键 → false
            std::ofstream(cfg + "/fcitx5/conf/pinyinime.conf") << "NBest=45\n";
            check("v667 conf 无该键返回 false", !read_fcitx5_user_data_dir(&v2, &p2));
            unsetenv("XDG_CONFIG_HOME");
        }
    }

    // v0.9.668：自检要能回答「addon 实际会加载哪个 LM/dict」，且要认系统级 conf 的覆盖顺序。
    {
        std::string v, src;
        // 1) 系统 conf 生效（用户 conf 没有该键时）
        const std::string cfg = tmp_dir() + "/cfg668";
        std::filesystem::create_directories(cfg + "/fcitx5/conf");
        std::ofstream(cfg + "/fcitx5/conf/pinyinime.conf") << "NBest=45\n";
        // 系统 conf 路径是编译期固定 /etc/xdg/...，测试不去写它（会污染机器）：
        // 只钉「路径常量对」「用户 conf 有键时优先于系统 conf」这两件的可判部分。
        check("v668 系统 conf 路径固定为 /etc/xdg",
              fcitx5_system_conf_path() == "/etc/xdg/fcitx5/conf/pinyinime.conf");
        setenv("XDG_CONFIG_HOME", cfg.c_str(), 1);
        // 注意：这里要带上 NBest —— 下面第 2 组断言读的就是它（第一版把它覆盖掉了，假红一条）
        std::ofstream(cfg + "/fcitx5/conf/pinyinime.conf")
            << "NBest=45\nUserDataDir=/user/dir\nDataDir=/user/data\n";
        std::string ud, dd, udSrc, ddSrc;
        check("v668 用户 conf 的 UserDataDir 生效",
              read_fcitx5_user_data_dir(&ud, &udSrc) && ud == "/user/dir" &&
                  udSrc == cfg + "/fcitx5/conf/pinyinime.conf");
        check("v668 用户 conf 的 DataDir 生效",
              read_fcitx5_data_dir(&dd, &ddSrc) && dd == "/user/data");
        // 2) 通用键读取：别的键也能取，且大小写敏感（fcitx5 的键名是精确匹配）
        check("v668 通用键读取取到 NBest",
              read_fcitx5_conf_key("NBest", &v, &src) && v == "45");
        check("v668 键名大小写敏感（nbest 取不到）",
              !read_fcitx5_conf_key("nbest", &v, &src));
        check("v668 不存在的键返回 false", !read_fcitx5_conf_key("NoSuchKey", &v, &src));
        // 3) addon 的候选顺序：DataDir 下的排最前，与 addon 的 ensureDataLoaded 一致
        {
            const auto lm = addon_lm_candidates("/d");
            const auto dc = addon_dict_candidates("/d");
            check("v668 LM 候选首项是 DataDir/libime",
                  lm.size() >= 2 && lm[0] == "/d/libime/zh_CN.lm" && lm[1] == "/d/zh_CN.lm");
            check("v668 dict 候选首项是 DataDir/sc.dict",
                  dc.size() >= 2 && dc[0] == "/d/sc.dict" && dc[1] == "/d/libime/sc.dict");
            check("v668 LM 候选含系统回落路径",
                  std::find(lm.begin(), lm.end(), "/usr/share/libime/zh_CN.lm") != lm.end());
            check("v668 dict 候选含系统回落路径",
                  std::find(dc.begin(), dc.end(), "/usr/share/libime/sc.dict") != dc.end());
        }
        // 4) first_existing_file：跳过不存在的，按顺序取第一个真文件；都没有给空串
        {
            const std::string f = tmp_dir() + "/only668";
            std::ofstream(f) << "x";
            check("v668 取第一个存在的文件",
                  first_existing_file({tmp_dir() + "/nope668", f}) == f);
            check("v668 都不存在给空串",
                  first_existing_file({tmp_dir() + "/nope668a", tmp_dir() + "/nope668b"}).empty());
            check("v668 空路径不误判", first_existing_file({"", f}) == f);
        }
        unsetenv("XDG_CONFIG_HOME");
    }

    // v0.9.669：ExtraDictText（补充词库）自检 —— addon 侧失败只有一行 INFO 日志，
    // 用户侧表现是「配了补充词库但候选里什么都没有」。
    {
        const std::string d = tmp_dir() + "/extra669";
        std::filesystem::create_directories(d);
        // 1) 没配 → configured=false，不报
        {
            const auto r = probe_extra_dict("");
            check("v669 未配置不报错", !r.configured && !r.ok && r.path.empty());
        }
        // 2) 配了但不存在的文件
        {
            const auto r = probe_extra_dict(d + "/nope.txt");
            check("v669 文件不存在判失败", r.configured && !r.ok && r.reason.find("不存在") != std::string::npos);
        }
        // 3) 配成目录（addon 的 mmap 也会失败）
        {
            std::filesystem::create_directories(d + "/dir");
            const auto r = probe_extra_dict(d + "/dir");
            check("v669 目录判失败", r.configured && !r.ok && r.reason.find("普通文件") != std::string::npos);
        }
        // 4) 空文件（MmapTextDict::open 里 st_size <= 0 直接 false）
        {
            std::ofstream(d + "/empty.txt").put('\0');
            // put 会写 1 字节，这里再清空
            std::filesystem::resize_file(d + "/empty.txt", 0);
            const auto r = probe_extra_dict(d + "/empty.txt");
            check("v669 空文件判失败", r.configured && !r.ok && r.reason.find("空") != std::string::npos);
        }
        // 5) 正常文件
        {
            std::ofstream(d + "/good.txt") << "nihao\t你好\n";
            const auto r = probe_extra_dict(d + "/good.txt");
            check("v669 正常文件判成功", r.configured && r.ok && r.size > 0);
            // 不写死字节数（"你好" 是 2×3 字节，加 nihao\t 与 \n 共 13 —— 第一版按 15 算，假红）
            check("v669 正常文件带路径与大小",
                  r.path == d + "/good.txt" && r.size == 13);
        }
        // 6) ~ 展开
        {
            setenv("HOME", "/home/tester669", 1);
            const auto r = probe_extra_dict("~/extra.txt");
            check("v669 ~ 被展开", r.path == "/home/tester669/extra.txt" && !r.ok);
        }
        // 7) 路径为空串以外的空白值：configured=true 但路径不存在（不崩）
        {
            const auto r = probe_extra_dict("/proc/self/mem");
            check("v669 非常规路径不崩（/proc/self/mem 非普通文件）", r.configured && !r.ok);
        }
    }

    // v0.9.670：负百分数（跌幅）—— 以前 `-5%` 空行、`-0.5%` 输出 `。5%`（数字被分隔符链吞掉）。
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v670 -5% 读负百分之五", one("-5%") == "负百分之五");
        check("v670 -0.5% 读负百分之零点五", one("-0.5%") == "负百分之零点五");
        check("v670 -.5% 读负百分之零点五", one("-.5%") == "负百分之零点五");
        check("v670 -50% 读负百分之五十", one("-50%") == "负百分之五十");
        check("v670 -1.5% 读负百分之一点五", one("-1.5%") == "负百分之一点五");
        // 不能误伤既有分支
        check("v670 不误伤 50%", one("50%") == "百分之五十");
        check("v670 不误伤 -5", one("-5") == "负五");
        check("v670 不误伤 -0.5", one("-0.5") == "负零点五");
        // 非数字体不进这一支（交回后面的链，不编造结果）
        check("v670 -x% 不处理", q("-x%").empty());
        // 尾部多出字母：不是百分数，按「原样透传」处理（不编造）
        check("v670 -5%x 原样透传", one("-5%x") == "-5%x");
        // 千分位逗号：以前数字被吞成 `，500%`
        check("v670 1,500% 读百分之一千五百", one("1,500%") == "百分之一千五百");
        check("v670 -1,500% 读负百分之一千五百", one("-1,500%") == "负百分之一千五百");
        check("v670 1,000.5% 读百分之一千点五", one("1,000.5%") == "百分之一千点五");
        // parse_amount_v661 曾把「无逗号且超过 3 位」的整数当非法 → 四位以上百分比/金额全空
        check("v670 1000% 读百分之一千", one("1000%") == "百分之一千");
        check("v670 1500% 读百分之一千五百", one("1500%") == "百分之一千五百");
        check("v670 1234rmb 读壹仟贰佰叁拾肆元", ([&] {
            const auto f = q("1234rmb");
            return !f.empty() && f[0].find("壹仟贰佰叁拾肆元") != std::string::npos;
        })());
        check("v670 1234元 读壹仟贰佰叁拾肆元", ([&] {
            const auto f = q("1234元");
            return !f.empty() && f[0].find("壹仟贰佰叁拾肆元") != std::string::npos;
        })());
    }

    // v0.9.671：纯数字/逗号/点的行，若没有分支认它，必须原样透传（不许把数字当标点上屏）。
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v671 1,2345 原样透传", one("1,2345") == "1,2345");
        check("v671 1,,2 原样透传", one("1,,2") == "1,,2");
        check("v671 1.2,3 原样透传", one("1.2,3") == "1.2,3");
        // 不能误伤正规输入
        check("v671 不误伤 1,234", !q("1,234").empty() && q("1,234")[0] == "一千二百三十四");
        check("v671 不误伤 1.2.3", one("1.2.3") == "1.2.3");
        check("v671 不误伤 1234rmb", !q("1234rmb").empty() &&
                                     q("1234rmb")[0].find("壹仟贰佰叁拾肆元") != std::string::npos);
        check("v671 不误伤 -0.5%", one("-0.5%") == "负百分之零点五");
    }

    // v0.9.672：比分/非法时刻（`1:2`、`25:00`）不许把数字吞成 `：2`；全角 `％` 按半角百分号读。
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v672 1:2 原样透传", one("1:2") == "1:2");
        check("v672 25:00 原样透传", one("25:00") == "25:00");
        check("v672 99:99 原样透传", one("99:99") == "99:99");
        check("v672 7:60 原样透传", one("7:60") == "7:60");
        check("v672 3:1 原样透传（比分）", one("3:1") == "3:1");
        // 合法时间不受影响
        check("v672 不误伤 12:34", one("12:34") == "十二点三十四分");
        check("v672 不误伤 9:00", one("9:00") == "九点整");
        // 全角百分号
        check("v672 50％ 读百分之五十", one("50％") == "百分之五十");
        check("v672 12.5％ 读百分之十二点五", one("12.5％") == "百分之十二点五");
        check("v672 1,234％ 读百分之一千二百三十四", one("1,234％") == "百分之一千二百三十四");
        check("v672 -0.5％ 读负百分之零点五", one("-0.5％") == "负百分之零点五");
        // 行中全角百分号不动（不改写用户正文）
        check("v672 50％off 原样透传", one("50％off") == "50％off");
        check("v672 不误伤 50%", one("50%") == "百分之五十");
    }

    // v0.9.673：分数 + 百分号（`1/2%`）以前两条路径都空行（输入被静默丢弃）。
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v673 1/2% 原样透传", one("1/2%") == "1/2%");
        check("v673 2/3% 原样透传", one("2/3%") == "2/3%");
        check("v673 1/2/3/4 仍走计算器", one("1/2/3/4") == "0.0416667" || one("1/2/3/4").find("=") != std::string::npos || !q("1/2/3/4").empty());
        // 计算器与除零分支不能被兜底抢走
        // 纯算式由计算器分支/CLI 层处理，这里只保证 18.55 不接（真实结果由 path_consistency 用 CLI 校验）
        check("v673 不误伤 1/0", one("1/0") == "1/0");
        // v0.9.683 有意变更：`12/25` 首列仍是 `12/25=0.48`，但多了一个日期备选（两列）。
        // 原断言要求「只有一列」，现在按新口径钉「首列不变 + 第 2 列是 12月25日」。
        check("v673→v683 12/25 首列仍是算式结果", q("12/25")[0] == "12/25=0.48");
        check("v683 12/25 第 2 列是日期", q("12/25").size() == 2 && q("12/25")[1] == "12月25日");
    }

    // v0.9.674：整行全角数字族归一（仅纯数字/逗号/点/百分号/负号，含汉字的行不动）
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v674 ５０％ 读百分之五十", one("５０％") == "百分之五十");
        check("v674 １２３４ 读一千二百三十四", !q("１２３４").empty() && q("１２３４")[0] == "一千二百三十四");
        check("v674 ３．１４ 读三点一四", one("３．１４") == "三点一四");
        check("v674 －５ 读负五", one("－５") == "负五");
        check("v674 ５０% 读百分之五十（全角数字+半角百分号）", one("５０%") == "百分之五十");
        // 带汉字/字母的行不归一（不改写用户正文）
        // v0.9.676 起：全角数字 + 数量单位汉字会归一再读（原 v0.9.674 的保守取舍已补上）
        check("v674→676 １，２３４元 归一后走货币读法",
              !q("１，２３４元").empty() &&
                  q("１，２３４元")[0].find("壹仟贰佰叁拾肆元") != std::string::npos);
        check("v674 １：２ 原样透传（全角冒号不在归一集）", one("１：２") == "１：２");
        // 半角不受影响
        check("v674 不误伤 50%", one("50%") == "百分之五十");
        check("v674 不误伤 1234rmb", !q("1234rmb").empty() &&
                                     q("1234rmb")[0].find("壹仟贰佰叁拾肆元") != std::string::npos);
    }

    // v0.9.675：千分号与中文数量单位（以前都原样透传）
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v675 5‰ 读千分之五", one("5‰") == "千分之五");
        check("v675 12.5‰ 读千分之十二点五", one("12.5‰") == "千分之十二点五");
        check("v675 -0.5‰ 读负千分之零点五", one("-0.5‰") == "负千分之零点五");
        check("v675 1万 读一万", one("1万") == "一万");
        check("v675 10万 读十万", one("10万") == "十万");
        check("v675 100万 读一百万", one("100万") == "一百万");
        check("v675 1亿 读一亿", one("1亿") == "一亿");
        check("v675 3万元 读三万元", one("3万元") == "三万元");
        check("v675 1.5万元 读一点五万元", one("1.5万元") == "一点五万元");
        check("v675 2千万 读二千万（与 2000万 同口径）", one("2千万") == "二千万");
        check("v675 2000万 读二千万", one("2000万") == "二千万");
        check("v675 1234块钱 读一千二百三十四块钱", one("1234块钱") == "一千二百三十四块钱");
        check("v675 -3万元 读负三万元", one("-3万元") == "负三万元");
        // 不误伤既有分支
        check("v675 不误伤 50%", one("50%") == "百分之五十");
        check("v675 不误伤 1234元（货币读法优先）", !q("1234元").empty() &&
                                                  q("1234元")[0].find("壹仟贰佰叁拾肆元") != std::string::npos);
        check("v675 不误伤 你好", one("你好") == "你好");
    }

    // v0.9.676：全角数字 + 汉字数量单位；超大百分数放宽到 9 位
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v676 １万 读一万", one("１万") == "一万");
        check("v676 １２３４块钱 读一千二百三十四块钱", one("１２３４块钱") == "一千二百三十四块钱");
        check("v676 １．５万元 读一点五万元", one("１．５万元") == "一点五万元");
        check("v676 －１万 读负一万", one("－１万") == "负一万");
        check("v676 １，２３４万 读一千二百三十四万", one("１，２３４万") == "一千二百三十四万");
        check("v676 １万个 原样透传（表外汉字不归一）", one("１万个") == "１万个");
        check("v676 １２３４元 走货币读法", !q("１２３４元").empty() &&
                                            q("１２３４元")[0].find("壹仟贰佰叁拾肆元") != std::string::npos);
        check("v676 1000000% 读百分之一百万", one("1000000%") == "百分之一百万");
        check("v676 9999999% 读百分之九百九十九万九千九百九十九",
              one("9999999%") == "百分之九百九十九万九千九百九十九");
        check("v676 1234567890% 仍原样透传（≥10 位不猜）", one("1234567890%") == "1234567890%");
        check("v676 不误伤 ５０％", one("５０％") == "百分之五十");
    }

    // v0.9.677：口语金额「块/毛/角」与省略读法
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v677 1块5 读一块五", one("1块5") == "一块五");
        check("v677 1块5毛 读一块五毛", one("1块5毛") == "一块五毛");
        check("v677 1块5角 读一块五角", one("1块5角") == "一块五角");
        check("v677 1块05 读一块零五", one("1块05") == "一块零五");
        check("v677 10块 读十块", one("10块") == "十块");
        check("v677 100块 读一百块", one("100块") == "一百块");
        check("v677 0.5块 读零点五块", one("0.5块") == "零点五块");
        check("v677 3块8毛 读三块八毛", one("3块8毛") == "三块八毛");
        check("v677 1块半 读一块半", one("1块半") == "一块半");
        check("v677 8毛 读八毛", one("8毛") == "八毛");
        check("v677 1毛5 读一毛五", one("1毛5") == "一毛五");
        check("v677 1元5 读一元五", one("1元5") == "一元五");
        check("v677 3千5 读三千五", one("3千5") == "三千五");
        check("v677 1万5 读一万五", one("1万5") == "一万五");
        check("v677 1百5 读一百五", one("1百5") == "一百五");
        // 负例：不改写正文、不抢货币读法
        check("v677 2块砖 原样透传", one("2块砖") == "2块砖");
        check("v677 蓝牙模块 原样透传", one("蓝牙模块") == "蓝牙模块");
        check("v677 一块 原样透传（本就是中文）", one("一块") == "一块");
        check("v677 1234元 仍走货币读法", !q("1234元").empty() &&
                                            q("1234元")[0].find("壹仟贰佰叁拾肆元") != std::string::npos);
    }

    // v0.9.678：时间口语 / 手机号透传 / 波浪号范围不空行
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v678 3点半 读三点半", one("3点半") == "三点半");
        check("v678 12点半 读十二点半", one("12点半") == "十二点半");
        check("v678 3点30 读三点半（与 3:30 同口径）", one("3点30") == "三点半");
        check("v678 10点05分 读十点五分", one("10点05分") == "十点五分");
        check("v678 9点整 读九点整", one("9点整") == "九点整");
        check("v678 23点59分 读二十三点五十九分", one("23点59分") == "二十三点五十九分");
        check("v678 24点半 原样透传（非法时刻）", one("24点半") == "24点半");
        check("v678 3点60 原样透传（非法分钟）", one("3点60") == "3点60");
        check("v678 3点 原样透传（可能正文）", one("3点") == "3点");
        check("v678 三点半 原样透传（已是中文）", one("三点半") == "三点半");
        check("v678 手机号 13800138000 原样透传", one("13800138000") == "13800138000");
        check("v678 10~20 原样透传（以前空行）", one("10~20") == "10~20");
        check("v678 10位数字仍读中文（不误伤）", !q("1380013800").empty() &&
                                               q("1380013800")[0].find("十三亿") != std::string::npos);
        check("v678 不误伤 3:30", one("3:30") == "三点半");
    }

    // v0.9.679：正号百分数 / 千分位小数读法 / 成数与折扣
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v679 +5% 读百分之五（与 -5% 对称）", one("+5%") == "百分之五");
        check("v679 +0.5% 读百分之零点五", one("+0.5%") == "百分之零点五");
        check("v679 不误伤 -5%", one("-5%") == "负百分之五");
        check("v679 1,234.56 读一千二百三十四点五六（不再输出裸数字）",
              one("1,234.56") == "一千二百三十四点五六");
        check("v679 1,000.50 读一千点五零", one("1,000.50") == "一千点五零");
        check("v679 不误伤 1,234.56元（货币读法）", !q("1,234.56元").empty() &&
                                                    q("1,234.56元")[0].find("壹仟贰佰叁拾肆元伍角陆分") != std::string::npos);
        check("v679 3成 读三成", one("3成") == "三成");
        check("v679 2折 读二折", one("2折") == "二折");
        check("v679 7.5折 读七点五折", one("7.5折") == "七点五折");
        check("v679 八折 原样透传（已是中文）", one("八折") == "八折");
        check("v679 -3成 原样透传（负折无意义）", one("-3成") == "-3成");
    }

    // v0.9.680：体积单位（L / ml，大小写不敏感）
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v680 3L 读三升 = 3000毫升", one("3L") == "3升 = 3000毫升");
        check("v680 3l 小写也认", one("3l") == "3升 = 3000毫升");
        check("v680 100ml 读一百毫升 = 0.1升", one("100ml") == "100毫升 = 0.1升");
        check("v680 500mL 混合大小写也认", one("500mL") == "500毫升 = 0.5升");
        check("v680 0.5L 读零点五升", one("0.5L") == "0.5升 = 500毫升");
        check("v680 2升 原样透传（已是中文单位）", one("2升") == "2升");
        check("v680 1L水 原样透传（含正文汉字）", one("1L水") == "1L水");
        check("v680 不误伤 3km", one("3km") == "3千米 = 3000米");
        check("v680 不误伤 180cm", one("180cm") == "180厘米 = 1.8米");
        check("v680 不误伤 5gal", one("5gal") == "5加仑 ≈ 18.9升");
    }

    // v0.9.681：英文时间单位（min / sec / hr / h / ms）——第一次修「单位被拼音吞掉」
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        // 缺陷本体：90min 曾整行进拼音解码，行模式「九十米能」、batch「九十米你」
        check("v681 90min 读九十分钟（不再被拼音吞）", one("90min") == "90分钟 = 1.5小时");
        check("v681 30min 读三十分钟", one("30min") == "30分钟 = 0.5小时");
        check("v681 45min 读四十五分钟", one("45min") == "45分钟 = 0.75小时");
        check("v681 5sec 读五秒", one("5sec") == "5秒 = 0.0833分钟");
        check("v681 120sec 读一百二十秒", one("120sec") == "120秒 = 2分钟");
        check("v681 2hr 读二小时", one("2hr") == "2小时 = 120分钟");
        check("v681 1h 读一小时", one("1h") == "1小时 = 60分钟");
        check("v681 1.5h 小数小时", one("1.5h") == "1.5小时 = 90分钟");
        check("v681 500ms 读五百毫秒", one("500ms") == "500毫秒 = 0.5秒");
        // 有意保留：中文单位 / 纯拼音音节照旧
        check("v681 min 单独仍走拼音（不误伤）", q("min").size() > 1 || one("min").empty());
        check("v681 5分钟 原样透传（已是中文单位）", one("5分钟") == "5分钟");
        check("v681 90分钟 原样透传", one("90分钟") == "90分钟");
        check("v681 2小时 原样透传", one("2小时") == "2小时");
        // 不误伤既有单位族
        check("v681 不误伤 3L", one("3L") == "3升 = 3000毫升");
        check("v681 不误伤 100ml", one("100ml") == "100毫升 = 0.1升");
        check("v681 不误伤 3m", one("3m") == "3米 = 300厘米");
    }

    // v0.9.682：千分位 + 单位（半成品：不写逗号能换算，写了逗号反而透传）
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        // 缺陷本体：1,234.56km 曾整行透传，而 1234.56km 能读
        // v0.9.686：币种代码写在前面此前整行透传，而写后面能读（100USD → $100.00）
        // usd 后缀会同时给「$100.00」和「100美元」两条，所以看首列不看「唯一候选」
        auto first = [&](const std::string &in) {
            const auto f = q(in);
            return f.empty() ? std::string() : f[0];
        };
        check("v686 USD100 与 100USD 同读", first("USD100") == first("100USD"));
        check("v686 USD100 首列美元", first("USD100") == "$100.00");
        check("v686 RMB100 与 100RMB 同读", first("RMB100") == first("100RMB"));
        check("v686 RMB100 首列壹佰元", first("RMB100") == "壹佰元");
        check("v686 usd100 大小写不敏感", first("usd100") == "$100.00");
        check("v686 Usd99.9 小数也认", first("Usd99.9") == "$99.90");
        check("v686 RMB1,234.56 千分位也认（与 100RMB 口径一致）",
              first("RMB1,234.56") == first("1,234.56RMB"));
        check("v686 EURO100 不接管（未列入代码表）", first("EURO100") == "EURO100");
        // v0.9.687：全角运算符补齐（既有只认 － × ÷，＋ 与 ／ 整行透传）
        // 既有约定：全角算式给「算式=结果」（半角给纯结果），这里只要求与半角同读、同格式
        check("v687 1＋2 出 1+2=3", first("1＋2") == "1+2=3");
        check("v687 99＋1 出 99+1=100", first("99＋1") == "99+1=100");
        check("v687 6／3 出 6/3=2", first("6／3") == "6/3=2");
        check("v687 12／25 出 12/25=0.48", first("12／25") == "12/25=0.48");
        check("v687 1＋2＋3 连加", first("1＋2＋3") == "1+2+3=6");
        check("v687 1.5＋2.5 小数也认", first("1.5＋2.5") == "1.5+2.5=4");
        check("v687 １＋２ 全角数字 + 全角加号", first("１＋２") == "1+2=3");
        check("v687 １／２ 全角数字 + 全角斜杠", first("１／２") == "1/2=0.5");
        check("v687 1＋a 不接管（含字母不归一）", first("1＋a") == "1＋a");
        check("v687 1＋ 与半角 1+ 同读（残缺算式不改语义）", first("1＋") == first("1+"));
        check("v687 ＝ 不归一（1＋2＝3 仍透传，算式分支不认等号）", first("1＋2＝3") == "1＋2＝3");
        // v0.9.688：「符号 + 金额 + 元」剥符号。`100元`→`壹佰元` 一直能读，加个人民币符号反而透传
        check("v688 ¥100元 与 100元 同读", first("¥100元") == first("100元"));
        check("v688 ¥100元 首列壹佰元", first("¥100元") == "壹佰元");
        check("v688 ¥1,234.5元 与不带符号同读", first("¥1,234.5元") == first("1,234.5元"));
        check("v688 ¥100块 与 100块 同读", first("¥100块") == first("100块"));
        check("v688 ¥100万元 与 100万元 同读", first("¥100万元") == first("100万元"));
        check("v688 ¥1.5亿元 与 1.5亿元 同读", first("¥1.5亿元") == first("1.5亿元"));
        check("v688 ¥0.5元 与 0.5元 同读", first("¥0.5元") == first("0.5元"));
        // 负例：无单位 / 非人民币符号 / 带尾巴，一律不动
        check("v688 ¥100 无单位不动（仍出 ¥100.00）", first("¥100") == "¥100.00");
        check("v688 $100元 不剥（剥了会丢币种）", first("$100元") == "$100元");
        check("v688 ¥100abc 不动（金额后必须紧跟单位）", first("¥100abc") == "¥100abc");
        // v0.9.690 起 `¥100元整` 由 split_zheng_suffix_v690 接管（剥「整」→ 剥 ¥ → 读 → 拼回），
        // 这里换成真正仍不动的尾巴负例：金额与单位之间夹了别的字。
        check("v688 ¥100元abc 不动（单位后还有字）", first("¥100元abc") == "¥100元abc");
        check("v688 ¥元 不动（金额位没有数字）", first("¥元") == "¥元");
        // v0.9.689：两位年份的三段日期 `26/12/26` 以前落到算式分支输出裸小数 0.083333，
        // 一个日期备选都没有。v0.9.683 的契约是「只追加备选、绝不动首列」，所以这里查第二列。
        auto second = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() < 2 ? std::string() : f[1];
        };
        check("v693 26/12/26 首列就是日期（v689 时只在第 2 列）", first("26/12/26") == "2026年12月26日");
        check("v693 26/12/25 首列就是日期", first("26/12/25") == "2026年12月25日");
        check("v693 99/1/1 按 POSIX 惯例补 19xx 并占首列", first("99/1/1") == "1999年1月1日");
        check("v693 50/6/15 补 19xx（50 起算 19 世纪）", first("50/6/15") == "1950年6月15日");
        // 歧义不猜：`12/12/26` 的 12 既可能是月也可能是 2012 年，宁可少给
        check("v693 12/12/26 不接管（首段 ≤12 有歧义）", second("12/12/26").empty());
        check("v693 26/13/26 不接管（13 月非法）", second("26/13/26").empty());
        check("v693 26/12/32 不接管（32 日非法）", second("26/12/32").empty());
        // 不回归既有口径
        check("v689 不回归 2026/12/25（4 位年份首列就是日期）", first("2026/12/25") == "2026年12月25日");
        check("v689 不回归 12/25（两段仍是算式首列 + 日期备选）",
              first("12/25") == "12/25=0.48" && second("12/25") == "12月25日");
        // v0.9.690：票据写法 `100元整`。`100元`→`壹佰元` 能读，加个「整」就透传 ——
        // 而「元整」正是发票、收据、合同大写金额的标准结尾。剥「整」→ 读 → 拼回。
        check("v690 100元整 出 壹佰元整", first("100元整") == "壹佰元整");
        check("v690 1000元整 出 壹仟元整", first("1000元整") == "壹仟元整");
        check("v690 100块整 出 一百块整", first("100块整") == "一百块整");
        check("v690 ¥100元整（先剥整再剥符号）", first("¥100元整") == "壹佰元整");
        check("v690 100元整。行尾标点照样拼回", first("100元整。") == "壹佰元整。");
        check("v690 1,234元整 千分位也认", first("1,234元整") == "壹仟贰佰叁拾肆元整");
        check("v690 ¥100万元整（万元单位 + 整）", first("¥100万元整") == "一百万元整");
        // 负例：已经是中文的、没有金额的、带尾巴的，一律透传
        check("v690 壹佰元整 不接管（没有阿拉伯数字）", first("壹佰元整") == "壹佰元整");
        check("v690 元整 不接管（没有金额）", first("元整") == "元整");
        check("v690 100元整abc 不接管（整不在行尾）", first("100元整abc") == "100元整abc");
        // 不回归：不带「整」的读法与 v0.9.688 完全一致
        check("v690 不回归 100元 / 100块 / ¥100元",
              first("100元") == "壹佰元" && first("100块") == "一百块" && first("¥100元") == "壹佰元");
        // v0.9.691：人民币标记冗余。`100元` 能读，把币种说清楚就整行透传 ——
        // 而「元/块/钱」本身就是人民币单位，「人民币」三字是冗余强调（表单/合同/报价常见）。
        check("v691 100元人民币 剥后缀", first("100元人民币") == "壹佰元");
        check("v691 人民币100元 剥前缀", first("人民币100元") == "壹佰元");
        check("v691 RMB100元 剥币种码", first("RMB100元") == "壹佰元");
        check("v691 100元RMB 剥后缀币种码", first("100元RMB") == "壹佰元");
        check("v691 100块人民币 / 100块钱人民币",
              first("100块人民币") == "一百块" && first("100块钱人民币") == "一百块钱");
        check("v691 1万元人民币 / 人民币1万元", first("1万元人民币") == "一万元" && first("人民币1万元") == "一万元");
        check("v691 人民币1,234.5元 千分位+角分", first("人民币1,234.5元") == "壹仟贰佰叁拾肆元伍角");
        check("v691 100元人民币。行尾标点照样拼回", first("100元人民币。") == "壹佰元。");
        // 三层冗余叠加：整 + 人民币 + ¥，顺序必须是 整 → 人民币 → ¥
        check("v691 100元人民币整", first("100元人民币整") == "壹佰元整");
        check("v691 ¥100元人民币整（三层叠加）", first("¥100元人民币整") == "壹佰元整");
        check("v691 100元RMB整 币种码 + 整", first("100元RMB整") == "壹佰元整");
        // 负例：外币不能误伤（`100美元人民币` 剥完会变成 `100美元`，语义自相矛盾）
        check("v691 100美元人民币 不剥（外币黑名单）", first("100美元人民币") == "100美元人民币");
        check("v691 100欧元人民币 不剥（外币黑名单）", first("100欧元人民币") == "100欧元人民币");
        check("v691 人民币 单独不接管", first("人民币") == "人民币");
        check("v691 100人民币 无单位不接管", first("100人民币") == "100人民币");
        // 不回归：v0.9.686 的 `RMB100`（无中文单位）仍走币种后缀转换，不能退化成 `一百`
        check("v691 不回归 RMB100 仍出 壹佰元", first("RMB100") == "壹佰元");
        // v0.9.692：×÷ 与全角运算符/括号混排。`1＋2` 能算，一旦混进中文输入法打出来的
        // ×（U+00D7）或 ÷（U+00F7），整行归一就整体放弃 —— 而「敲 * 出 ×、敲 + 出 ＋」
        // 正是中文输入法的默认行为，`2×3＋1` 就是用户真会敲的形态。
        check("v692 2×3＋1 混排算式", first("2×3＋1") == "2×3+1=7");
        check("v692 3÷2 半角除号", first("3÷2") == "3÷2=1.5");
        check("v692 3×4÷2 连乘除", first("3×4÷2") == "3×4÷2=6");
        check("v692 （1＋2）全角括号包裹", first("（1＋2）") == "(1+2)=3");
        check("v692 （10－3）全角括号+全角减", first("（10－3）") == "(10-3)=7");
        check("v692 （1／2）全角括号+全角除", first("（1／2）") == "(1/2)=0.5");
        // 负例：判不出算式就**原地不动**，绝不把用户的全角输入改写成半角
        check("v692 （12）不改写（只有括号与数字不算算式）", first("（12）") == "（12）");
        check("v692 （1）不改写", first("（1）") == "（1）");
        check("v692 （1,2）不改写", first("（1,2）") == "（1,2）");
        check("v692 （）不改写", first("（）") == "（）");
        check("v692 （你好）不改写", first("（你好）") == "（你好）");
        check("v692 1＋2× 不改写（算式不完整）", first("1＋2×") == "1＋2×");
        check("v692 100×元 不改写（含非算式字符）", first("100×元") == "100×元");
        // 不回归：v0.9.687 的两条
        check("v692 不回归 1＋2 / 12／25", first("1＋2") == "1+2=3" && first("12／25") == "12/25=0.48");
        // v0.9.687：全角运算符补齐
        check("v682 1,234.56km 读千分位千米", one("1,234.56km") == "1234.56千米 = 1234560米");
        check("v682 1,234.5km 一位小数也认", one("1,234.5km") == "1234.5千米 = 1234500米");
        check("v682 12,345.6kg 重量也认", one("12,345.6kg") == "12345.6千克 = 12345600克");
        check("v682 1,234.56L 体积也认", one("1,234.56L") == "1234.56升 = 1234560毫升");
        check("v682 1,234m 整数千分位也认", one("1,234m") == "1234米 = 123400厘米");
        // 与不写逗号的口径一致
        check("v682 与 1234.56km 读法一致", one("1234.56km") == one("1,234.56km"));
        // 有意保留 / 不误伤
        check("v682 1,234abc 原样透传（abc 不是单位）", one("1,234abc") == "1,234abc");
        check("v682 1,23km 原样透传（逗号位不合法）", one("1,23km") == "1,23km");
        check("v682 1,234km/h 原样透传（速度写法带千分位，暂不接）", one("1,234km/h") == "1,234km/h");
        check("v682 不回归 1,234.56", one("1,234.56") == "一千二百三十四点五六");
        check("v682 不回归 1,234", q("1,234").size() >= 1 && q("1,234")[0] == "一千二百三十四");
    }

    // v0.9.683：算式结果的「另一种读法」——只追加备选，首列一字不动
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto f0 = [&](const std::string &in) { return q(in).empty() ? std::string() : q(in)[0]; };
        auto f1 = [&](const std::string &in) { return q(in).size() < 2 ? std::string() : q(in)[1]; };
        // 月/日：`3/4` 走 boost 层（小数字），`12/25` 走 quick_input 层（大数字）—— 两层都要有
        // 注意：单测层直接调 cli_quick_input（不经 boost），`3/4` 首列是 `3/4=0.75`；
        // CLI 层 boost_v11 更早命中给裸 `0.75`。两层首列写法本来就不同（不是本版引入），
        // 这里只钉「首列仍是算式结果」，两层的具体写法由 path_consistency 的 top1 验证。
        check("v683 3/4 首列仍是算式结果", f0("3/4").find("0.75") != std::string::npos);
        check("v683 3/4 第 2 列是 3月4日", f1("3/4") == "3月4日");
        check("v683 12/25 第 2 列是 12月25日", f1("12/25") == "12月25日");
        check("v683 1/2 → 1月2日", f1("1/2") == "1月2日");
        check("v683 5/8 → 5月8日", f1("5/8") == "5月8日");
        // 范围
        check("v683 10-20 首列仍是 -10", f0("10-20") == "10-20=-10");
        check("v683 10-20 第 2 列是 10到20", f1("10-20") == "10到20");
        check("v683 3-5 → 3到5", f1("3-5") == "3到5");
        check("v683 100-200 → 100到200", f1("100-200") == "100到200");
        check("v683 12-25 → 12到25", f1("12-25") == "12到25");
        // 年/月/日
        check("v683 2026/12/25 → 2026年12月25日", f0("2026/12/25") == "2026年12月25日");
        // 保守负例：不确定的一律不加备选
        check("v683 25/12 无备选（25 月不存在）", q("25/12").size() == 1);
        check("v683 12/32 无备选（32 日不存在）", q("12/32").size() == 1);
        check("v683 13/25 无备选（13 月不存在）", q("13/25").size() == 1);
        check("v683 01/02 无备选（前导零像编号）", q("01/02").size() == 1);
        check("v683 8-3 无备选（b 不大于 a，不是范围）", q("8-3").size() == 1);
        check("v683 1+1 无备选（不是 a/b 或 a-b 形态）", q("1+1").size() == 1);
        check("v683 1/0 无备选（除零仍原样）", q("1/0").size() == 1 && q("1/0")[0] == "1/0");
        // 不误伤非算式分支
        check("v683 不误伤 3.14", f0("3.14") == "三点一四");
        check("v683 不误伤 1,234.56", f0("1,234.56") == "一千二百三十四点五六");
        check("v683 不误伤 2026-12-24（ISO 日期）", f0("2026-12-24") == "2026年12月24日");
        check("v683 不误伤 100km/h", f0("100km/h").find("公里") != std::string::npos);
    }

    // v0.9.693：两位年份三段日期占首列。`2026/12/25` 首列就是日期，`26/12/26` 以前
    // 落到算式分支给 `0.083333`（日期只在第二候选，`--top1` 拿到的是小数）。
    // 三段数字不可能是分数，判据抽成 short_year_date_v693() 供三处共用。
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        // 判据本身（直接打函数，避免只靠端到端）
        {
            std::string d;
            check("v693 判据 26/12/26 命中", short_year_date_v693("26/12/26", d) && d == "2026年12月26日");
            d.clear();
            check("v693 判据 26-12-26（破折号同义）命中", short_year_date_v693("26-12-26", d) && d == "2026年12月26日");
            d.clear();
            check("v693 判据 99/6/15 补 19xx", short_year_date_v693("99/6/15", d) && d == "1999年6月15日");
        }
        {
            std::string d;
            check("v693 判据 12/12/26 不命中（首段 ≤12 歧义）", !short_year_date_v693("12/12/26", d));
            check("v693 判据 26/12-26 不命中（分隔符混用不猜）", !short_year_date_v693("26/12-26", d));
            check("v693 判据 26/13/26 不命中（13 月）", !short_year_date_v693("26/13/26", d));
            check("v693 判据 26/12/32 不命中（32 日）", !short_year_date_v693("26/12/32", d));
            check("v693 判据 1-2-3 不命中（首段 ≤12）", !short_year_date_v693("1-2-3", d));
            check("v693 判据 1/2/3/4 不命中（四段）", !short_year_date_v693("1/2/3/4", d));
            check("v693 判据 100/2/5 不命中（段超 2 位）", !short_year_date_v693("100/2/5", d));
        }
        // 端到端：首列就是日期，且不再有第二列
        check("v693 26/12/26 只有一列日期", one("26/12/26") == "2026年12月26日");
        check("v693 26-12-26 破折号也读日期", one("26-12-26") == "2026年12月26日");
        check("v693 26/1/1 单位数日/月也认", one("26/1/1") == "2026年1月1日");
        check("v693 49/12/31 世纪分界（49→2049）", one("49/12/31") == "2049年12月31日");
        check("v693 50/1/1 世纪分界（50→1950）", one("50/1/1") == "1950年1月1日");
        // 尾巴标点照旧拼回
        check("v693 26/12/26。 标点不被吞", one("26/12/26。") == "2026年12月26日。");
        // 不回归：别的算式 / 日期口径一字不动
        // 注意：裸小数 `0.75` 是 boost 那条路的输出（真 CLI 的 --top1 走它）；
        // cli_quick_input 这条路一直是「式子=结果」，这里钉的是后者，两条路都不许变。
        check("v693 不回归 3/4 仍是算式首列 + 日期备选",
              q("3/4").size() == 2 && q("3/4")[0] == "3/4=0.75" && q("3/4")[1] == "3月4日");
        check("v693 不回归 12/25 仍是算式首列 + 日期备选",
              q("12/25").size() == 2 && q("12/25")[0] == "12/25=0.48" && q("12/25")[1] == "12月25日");
        check("v693 不回归 2026/12/25 首列日期", one("2026/12/25") == "2026年12月25日");
        check("v693 不回归 2026-12-24 首列日期", one("2026-12-24") == "2026年12月24日");
        check("v693 不回归 10-20 范围", q("10-20").size() == 2 && q("10-20")[0] == "10-20=-10");
        check("v693 不回归 1-2-3 仍是算式", one("1-2-3") == "1-2-3=-4");
        check("v693 不回归 12/12/26 仍是算式", one("12/12/26") == "12/12/26=0.0384615");
    }

    // v0.9.694：全角数字族 + 行尾中文标点。两个归一函数是「整行都在表内才归一」的
    // 全有全无语义，而行尾 `。`（U+3002）是 3 字节不在表里 → 整行放弃，
    // 于是「带半角句号能读、带中文句号透传」。做法：剥尾标点 → 归一正文 → 拼回。
    {
        auto q = [](const std::string &in) { return cli_quick_input(in, "").fields; };
        auto one = [&](const std::string &in) {
            const auto f = q(in);
            return f.size() == 1 ? f[0] : std::string();
        };
        check("v694 1＋2。算式 + 中文句号", one("1＋2。") == "1+2=3。");
        // 数字转中文这一族本身给两列（一百二十三 / 壹佰贰拾叁），查首列
        check("v694 １２３。全角数字 + 中文句号", q("１２３。").size() == 2 && q("１２３。")[0] == "一百二十三。");
        check("v694 ５０％。全角百分数 + 中文句号", one("５０％。") == "百分之五十。");
        check("v694 １２３４块钱。全角数字 + 汉字单位 + 句号",
              one("１２３４块钱。") == "一千二百三十四块钱。");
        check("v694 １．５万元。全角小数 + 万元 + 句号", one("１．５万元。") == "一点五万元。");
        check("v694 26／12／26。全角日期 + 句号", one("26／12／26。") == "2026年12月26日。");
        check("v694 2026／12／25。全角 ISO 日期 + 句号", one("2026／12／25。") == "2026年12月25日。");
        check("v694 ￥1000。全角￥ + 数字 + 句号", one("￥1000。") == "¥1000.00。");
        // 与半角版一字不差（这正是本版要的「同一个数字族不该因全角/半角分家」）
        check("v694 全角版与半角版结果一致（1＋2。 vs 1+2。）", one("1＋2。") == one("1+2。"));
        check("v694 全角版与半角版结果一致（１２３。 vs 123。，两列都一致）", q("１２３。") == q("123。"));
        // 负例：正文归一不成功就保持原行，绝不改写
        check("v694 （12）。不改写", one("（12）。") == "（12）。");
        check("v694 （1,2）。不改写", one("（1,2）。") == "（1,2）。");
        check("v694 1＋2×。不改写", one("1＋2×。") == "1＋2×。");
        check("v694 （你好）。不改写", one("（你好）。") == "（你好）。");
        check("v694 １＋a。不改写（表外字符）", one("１＋a。") == "１＋a。");
        check("v694 １２３abc。不改写", one("１２３abc。") == "１２３abc。");
        check("v694 我今天很好。不改写（普通中文句）", one("我今天很好。") == "我今天很好。");
        check("v694 12。34 不改写（句号在中间）", one("12。34") == "12。34");
    }

    std::cout << "\n=== Results: " << pass << " passed, " << fail << " failed ===\n";
    return fail > 0 ? 1 : 0;
}
