// v0.9.557：数据指纹描述（CLI 与 fcitx5 addon 共用同一格式）
//
// 背景：同一版二进制，宿主 2022 系统数据在 1200 句 holdout 上是 20.42%，
// chroot 2024 参考数据是 32.17%，差 141 句 / 11.75pp —— 比代码侧十个版本
// 的收益之和还大。所以「用户机器上装的是哪份数据」必须在日志里可见，
// 并且在数据明显过旧时给出可执行的提示，而不是只写一个路径。
//
// 本文件只做一件事：把「路径 + 大小 + 修改日期 + 是否过旧」拼成一行字符串，
// 纯函数、不抛异常，便于 quick_input_test 直接单测。
#pragma once

#include <chrono>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <string>

namespace pinyin_ime {

// 数据文件「过旧」判定年份：早于该年（含）的 LM 视为词表偏旧。
// 2022 系统数据 → AGE=old；2024 参考数据 → 不标记。
constexpr int kDataOldYear = 2023;

struct DataFileInfo {
    bool exists = false;
    std::uintmax_t size = 0;
    bool hasMtime = false;
    int year = 0;      // 本地时间年（取不到为 0）
    int month = 0;
    int day = 0;
};

inline DataFileInfo probe_data_file(const std::string &path) {
    DataFileInfo info;
    if (path.empty()) {
        return info;
    }
    std::error_code ec;
    info.exists = std::filesystem::is_regular_file(path, ec);
    if (!info.exists) {
        return info;
    }
    const auto size = std::filesystem::file_size(path, ec);
    if (!ec) {
        info.size = size;
    }
    ec.clear();
    const auto ft = std::filesystem::last_write_time(path, ec);
    if (ec) {
        return info;
    }
    // file_time_type 与 system_clock 的纪元不同；C++17 没有 clock_cast，
    // 用「当前时刻」做锚点换算（误差在秒级以内，对年月日判定足够）。
    const auto now_ft = std::filesystem::file_time_type::clock::now();
    const auto now_sc = std::chrono::system_clock::now();
    const auto tp = std::chrono::time_point_cast<std::chrono::system_clock::duration>(
        ft - now_ft + now_sc);
    const std::time_t t = std::chrono::system_clock::to_time_t(tp);
    std::tm tm{};
#if defined(_WIN32)
    if (localtime_s(&tm, &t) != 0) {
        return info;
    }
#else
    if (localtime_r(&t, &tm) == nullptr) {
        return info;
    }
#endif
    info.hasMtime = true;
    info.year = tm.tm_year + 1900;
    info.month = tm.tm_mon + 1;
    info.day = tm.tm_mday;
    return info;
}

// 拼成 "size=<n> mtime=YYYY-MM-DD[ AGE=old]"，缺失项整段省略。
// 与 CLI `--data-info` 的 "DATA | lm <path> size=… mtime=…" 保持同字段名，
// 方便两边日志用同一个 grep 捞。
inline std::string describe_data_file(const std::string &path,
                                      int old_year = kDataOldYear) {
    const DataFileInfo info = probe_data_file(path);
    std::string out;
    if (!info.exists) {
        out = "state=missing";
        return out;
    }
    out = "size=" + std::to_string(info.size);
    if (info.hasMtime) {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d", info.year, info.month,
                      info.day);
        out += std::string(" mtime=") + buf;
        if (info.year < old_year) {
            out += " AGE=old";
        }
    }
    return out;
}

// 数据过旧时的唯一提示语（addon 与文档引用同一句，避免两边写歪）。
inline std::string data_old_hint() {
    return "语言模型早于 2023 年，词表偏旧（实测旧数据句级低约 11pp）；"
           "建议升级 libime-data 或在 conf 中把 DataDir 指向较新数据。";
}

// v0.9.566：安装自检的 warn 原因 → 用户该做的事。只用于 README/CLI 提示文案，不改任何行为。
// 原因词与 cpp/pinyin_ime_cli.cpp 的 --check-install 输出保持一致（tests/test_check_install_hints.py 守着）。
inline std::string install_hint(const std::string &reason) {
    if (reason == "data-old")
        return "libime 语言模型早于 2023 年（旧数据句级低约 11pp）："
               "sudo apt install --reinstall libime-data（dnf 用 dnf reinstall libime-data）；"
               "或把 conf 中 DataDir 指向较新数据";
    if (reason == "data-missing")
        return "语言模型/词典缺失，输入法无法工作：安装 libime-data，或用 pinyin-ime --data-info 确认路径";
    if (reason == "addon-missing")
        return "addon 不在 fcitx5 addondir：确认装了 pinyin-ime 的 fcitx5 包；"
               "自编译用户把 libpinyinime.so 复制到 /usr/lib/<triplet>/fcitx5/ 后 fcitx5 -r";
    if (reason == "lexicon-missing")
        return "补充词库缺失：0.9.563 之前的 deb 会漏装，升级包即可；"
               "手工装请把仓库 data/lexicon.txt 复制到 /usr/share/pinyin-ime/";
    // v0.9.666：两种「装了但让人莫名其妙」的真实场景
    if (reason == "mixed-install")
        return "同时装了两份 pinyin-ime（系统包 + 便携包/自编译）：fcitx5 只会加载其中一份，"
               "用户改的配置也对不上。用 dpkg -S libpinyinime.so 找出这两处安装，只留一份"
               "（另一份卸载或删掉 addon）后 fcitx5 -r";
    if (reason == "userdata-unwritable")
        return "用户数据目录不可写：自造词/词频每次都白学。用 df -h 看磁盘是否满，"
               "再用 ls -ld 看目录属主与权限，chown 回自己的账号（或删掉挡路的同名普通文件），"
               "也可在 ~/.config/fcitx5/conf/pinyinime.conf 里改 UserDataDir 指向可写目录";
    if (reason == "extra-dict-missing")
        return "补充词库（ExtraDictText）指向的文件不存在、不是普通文件、是空文件或不可读："
               "addon 加载失败时只打一行 INFO 日志，候选里不会出现任何补充词。"
               "用 ls -l 看那一行配置的路径与大小，把 conf 里的 ExtraDictText 改成真实存在的"
               "词库文件（或 chmod +r 让它可读），然后 fcitx5 -r";
    if (reason == "charlm-missing")
        return "字符重排模型缺失（同 deb 漏装问题）：升级包，或把 data/char_trigram.bin 复制到 /usr/share/pinyin-ime/";
    return "";
}

}  // namespace pinyin_ime
