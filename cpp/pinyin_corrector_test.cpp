// pinyin_corrector_test.cpp — C++ 纠错移植与 Python 口径的对拍自检。
// stdin 每行一段连续全拼 → 输出纠正后的 ' 分隔音节串（与 correction/fix_pinyin.py 同协议）。
// --self-test：默认自动纠错边界回归，供 CI 直接执行。
#include "pinyin_corrector.h"

#include <iostream>
#include <string>

namespace {

int expect(const std::string &label, const std::string &got, const std::string &want) {
    if (got == want) {
        std::cout << "PASS " << label << "\n";
        return 0;
    }
    std::cout << "FAIL " << label << " got=[" << got << "] want=[" << want << "]\n";
    return 1;
}

int self_test() {
    int fails = 0;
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
