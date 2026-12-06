// pinyin_corrector_test.cpp — C++ 纠错移植与 Python 口径的对拍自检。
// stdin 每行一段连续全拼 → 输出纠正后的 ' 分隔音节串（与 correction/fix_pinyin.py 同协议）。
// --self-test：默认自动纠错边界回归，供 CI 直接执行。
#include "pinyin_corrector.h"

#include <iostream>
#include <optional>
#include <string>
#include <vector>

namespace {

int expect(const std::string &label, const std::string &got, const std::string &want) {
    if (got == want) {
        std::cout << "PASS " << label << "\n";
        return 0;
    }
    std::cout << "FAIL " << label << " got=[" << got << "] want=[" << want << "]\n";
    return 1;
}

std::string path_string(const std::optional<std::vector<std::string>> &path) {
    if (!path) return "";
    std::string out;
    for (size_t i = 0; i < path->size(); ++i) {
        if (i) out += '\'';
        out += (*path)[i];
    }
    return out;
}

int cache_self_test() {
    int fails = 0;
    const std::string full = "zhejiadianzhendejuile";

    // 全前缀增量：先清空缓存，再逐前缀喂入，最后与冷启动结果对比。
    int mismatches = 0;
    for (size_t i = 0; i <= full.size(); ++i) {
        const std::string prefix = full.substr(0, i);
        pinyin_corrector::clear_prefix_cache();
        const std::string want = path_string(pinyin_corrector::correct(prefix));
        pinyin_corrector::clear_prefix_cache();
        for (size_t j = 0; j < i; ++j) {
            pinyin_corrector::correct(full.substr(0, j));
        }
        const std::string got = path_string(pinyin_corrector::correct(prefix));
        if (got != want) ++mismatches;
    }
    fails += expect("prefix cache incremental equivalence",
                    mismatches == 0 ? "true" : "false", "true");

    // 跨多字符扩展：只缓存短前缀，直接跳到长串，必须与冷启动一致。
    const std::string shortPrefix = full.substr(0, 10);
    pinyin_corrector::clear_prefix_cache();
    pinyin_corrector::correct(shortPrefix);
    const std::string jumpGot = path_string(pinyin_corrector::correct(full));
    pinyin_corrector::clear_prefix_cache();
    const std::string jumpWant = path_string(pinyin_corrector::correct(full));
    fails += expect("prefix cache multi-char extension", jumpGot, jumpWant);

    // 退格：先缓存整串，再查更短前缀，必须与冷启动一致。
    pinyin_corrector::clear_prefix_cache();
    pinyin_corrector::correct(full);
    const std::string back = full.substr(0, 15);
    const std::string backGot = path_string(pinyin_corrector::correct(back));
    pinyin_corrector::clear_prefix_cache();
    const std::string backWant = path_string(pinyin_corrector::correct(back));
    fails += expect("prefix cache backspace", backGot, backWant);

    // maxDist 切换：maxDist=1 的缓存不能污染 maxDist=2。
    pinyin_corrector::clear_prefix_cache();
    pinyin_corrector::correct("zhng", 1);
    const std::string d2Got = path_string(pinyin_corrector::correct("zhng", 2));
    pinyin_corrector::clear_prefix_cache();
    const std::string d2Want = path_string(pinyin_corrector::correct("zhng", 2));
    fails += expect("prefix cache maxDist isolation", d2Got, d2Want);

    return fails;
}

int self_test() {
    int fails = 0;
    fails += cache_self_test();
    fails += expect("long juile→jue",
                    pinyin_corrector::auto_correct_to_string("zhejiadianzhendejuile"),
                    "zhe'jia'dian'zhen'de'jue'le");
    fails += expect("short typo below length gate",
                    pinyin_corrector::auto_correct_to_string("juile"), "");
    fails += expect("valid full pinyin untouched",
                    pinyin_corrector::auto_correct_to_string("zhejiadianzhendejuele"), "");
    fails += expect("abbr untouched",
                    pinyin_corrector::auto_correct_to_string("bjdx"), "");
    fails += expect("english untouched",
                    pinyin_corrector::auto_correct_to_string("hello"), "");
    fails += expect("insert-type typo not auto",
                    pinyin_corrector::auto_correct_to_string("zhng"), "");
    fails += expect("digits untouched",
                    pinyin_corrector::auto_correct_to_string("123"), "");
    fails += expect("digit-mixed untouched",
                    pinyin_corrector::auto_correct_to_string("u1s1"), "");
    fails += expect("should_correct rejects digits",
                    pinyin_corrector::should_correct("2026") ? "true" : "false", "false");
    std::cout << (fails == 0 ? "PINYIN_CORRECTOR_SELF_TEST OK\n"
                             : "PINYIN_CORRECTOR_SELF_TEST FAIL\n");
    return fails == 0 ? 0 : 1;
}

} // namespace

int main(int argc, char **argv) {
    if (argc > 1 && std::string(argv[1]) == "--self-test") {
        return self_test();
    }
    std::string line;
    while (std::getline(std::cin, line)) {
        if (line.empty()) continue;
        std::string r = pinyin_corrector::correct_to_string(line);
        std::cout << (r.empty() ? line : r) << "\n";
    }
    return 0;
}
