// install_probe.h — v0.9.667 安装自检共用的路径探测
//
// 为什么单独抽出来：
//   v0.9.666 的 `--check-install` 只看 `$HOME`（以及 `XDG_DATA_HOME`）判用户数据目录，
//   但 addon 真正用的是 `config().userDataDir` —— 默认 `~/.local/share/pinyin-ime`，
//   用户可以在 `~/.config/fcitx5/conf/pinyinime.conf` 里改成别的目录。
//   结果是：用户把 UserDataDir 改到 /data/ime 后，自检还在报「~/.local/share/pinyin-ime 可写」，
//   真正那个目录只读却查不出来 —— 自检说 ok，自造词照样每次启动白学。
//   另一个方向的问题：addon 只展开开头的 `~`（不认 XDG_DATA_HOME），而自检以前认，
//   两边口径不一致就会报错目录。
//
// 口径（与 fcitx5-addon/pinyinime.cpp 对齐，这是唯一正确的对照物）：
//   1) 读 `$XDG_CONFIG_HOME/fcitx5/conf/pinyinime.conf`，没有再读 `$HOME/.config/fcitx5/conf/pinyinime.conf`；
//   2) 该文件里 `UserDataDir=...` 生效（只取第一条，`#` 开头是注释），开头的 `~` 展开成 $HOME；
//   3) 没有该键 / 没有该文件 → addon 的默认值 `~/.local/share/pinyin-ime`（**不看 XDG_DATA_HOME**）。
//
// 这里只放「纯函数 + 文件读取」，便于 quick_input_test 单测；不涉及任何状态。
#pragma once

#include <cstdlib>
#include <fstream>
#include <string>
#include <system_error>
#include <filesystem>
#include <vector>
#include <unistd.h>   // access(R_OK)

namespace pinyin_ime {

// 把路径开头的 `~`（单独一个 `~` 或 `~/...`）展开成 $HOME。
// 与 addon 的 expandHome 保持完全一致：只认开头、只认 `~` 或 `~/`，
// `~user/` 这种不处理（fcitx5 侧也不处理，宁可原样返回让用户自己发现）。
inline std::string expand_home_path(const std::string &path) {
    if (!path.empty() && path[0] == '~' &&
        (path.size() == 1 || path[1] == '/')) {
        if (const char *home = std::getenv("HOME"); home && *home) {
            return std::string(home) + path.substr(1);
        }
    }
    return path;
}

// addon 的默认用户数据目录（`PinyinIMEConfig::userDataDir` 的默认值）。
inline std::string default_user_data_dir() {
    return expand_home_path("~/.local/share/pinyin-ime");
}

// 从 fcitx5 用户配置文本里取 UserDataDir。
// 规则：逐行；去掉行首尾空白；空行、`#`/`;` 开头、`[` 开头的段名一律跳过；
// 取第一个 `=` 前后切开，键名（去空白）等于 `UserDataDir` 就算命中。
// 值的处理：去首尾空白；成对的 `"`/`'` 去掉（手工编辑时常带引号）；`~` 交给调用方展开。
// 找不到返回 false，`*out` 不动。
inline bool parse_fcitx5_conf_user_data_dir(const std::string &text,
                                           std::string *out) {
    size_t pos = 0;
    while (pos <= text.size()) {
        size_t nl = text.find('\n', pos);
        if (nl == std::string::npos) nl = text.size();
        std::string line = text.substr(pos, nl - pos);
        pos = nl + 1;
        // 去掉行尾 \r（Windows 上编辑过的 conf）
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' ||
                                 line.back() == '\t')) {
            line.pop_back();
        }
        size_t b = 0;
        while (b < line.size() && (line[b] == ' ' || line[b] == '\t')) ++b;
        line = line.substr(b);
        if (line.empty() || line[0] == '#' || line[0] == ';' || line[0] == '[') {
            continue;
        }
        const size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = line.substr(0, eq);
        while (!key.empty() && (key.back() == ' ' || key.back() == '\t')) key.pop_back();
        if (key != "UserDataDir") continue;
        std::string val = line.substr(eq + 1);
        size_t vb = 0;
        while (vb < val.size() && (val[vb] == ' ' || val[vb] == '\t')) ++vb;
        val = val.substr(vb);
        // fcitx5 落盘是裸值；用户手改时可能带引号，这里只去「成对」的引号
        if (val.size() >= 2 && (val.front() == '"' || val.front() == '\'') &&
            val.back() == val.front()) {
            val = val.substr(1, val.size() - 2);
        }
        if (val.empty()) continue;  // `UserDataDir=` 空值视为没配（addon 会得到空目录，不替它猜）
        if (out) *out = val;
        return true;
    }
    return false;
}

// fcitx5 系统级配置（便携包会装这一份；只算路径，不保证存在）。
// 覆盖顺序与 fcitx5 一致：用户 conf 有该键就以用户为准，没有才看系统 conf。
inline std::string fcitx5_system_conf_path() {
    return "/etc/xdg/fcitx5/conf/pinyinime.conf";
}

// fcitx5 用户配置文件路径（只算路径，不保证存在）：
// `$XDG_CONFIG_HOME/fcitx5/conf/pinyinime.conf`，否则 `$HOME/.config/fcitx5/conf/pinyinime.conf`。
inline std::string fcitx5_user_conf_path() {
    const char *xdg = std::getenv("XDG_CONFIG_HOME");
    if (xdg && *xdg) return std::string(xdg) + "/fcitx5/conf/pinyinime.conf";
    const char *home = std::getenv("HOME");
    return std::string(home && *home ? home : "/root") +
           "/.config/fcitx5/conf/pinyinime.conf";
}

// 从单个 conf 文件里取任意键的值（内部用）。
inline bool read_conf_key_from_file(const std::string &path, const std::string &key,
                                    std::string *out) {
    std::error_code ec;
    if (!std::filesystem::is_regular_file(path, ec)) return false;
    std::ifstream in(path);
    if (!in) return false;
    std::string text((std::istreambuf_iterator<char>(in)),
                     std::istreambuf_iterator<char>());
    // 复用同一个解析器：把 key 名替换掉即可（解析器按 "UserDataDir" 硬判，这里单独实现一遍更直观）
    size_t pos = 0;
    while (pos <= text.size()) {
        size_t nl = text.find('\n', pos);
        if (nl == std::string::npos) nl = text.size();
        std::string line = text.substr(pos, nl - pos);
        pos = nl + 1;
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' ||
                                 line.back() == '\t')) {
            line.pop_back();
        }
        size_t b = 0;
        while (b < line.size() && (line[b] == ' ' || line[b] == '\t')) ++b;
        line = line.substr(b);
        if (line.empty() || line[0] == '#' || line[0] == ';' || line[0] == '[') continue;
        const size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = line.substr(0, eq);
        while (!k.empty() && (k.back() == ' ' || k.back() == '\t')) k.pop_back();
        if (k != key) continue;
        std::string val = line.substr(eq + 1);
        size_t vb = 0;
        while (vb < val.size() && (val[vb] == ' ' || val[vb] == '\t')) ++vb;
        val = val.substr(vb);
        if (val.size() >= 2 && (val.front() == '"' || val.front() == '\'') &&
            val.back() == val.front()) {
            val = val.substr(1, val.size() - 2);
        }
        if (val.empty()) continue;
        if (out) *out = val;
        return true;
    }
    return false;
}

// 按 fcitx5 的覆盖顺序读某个键：用户 conf 优先，其次系统 conf（/etc/xdg）。
// 命中返回 true，`*out` 是**未展开 ~** 的原始值，`*srcPath` 是命中的文件。
inline bool read_fcitx5_conf_key(const std::string &key, std::string *out,
                                 std::string *srcPath) {
    const std::string paths[2] = {fcitx5_user_conf_path(), fcitx5_system_conf_path()};
    for (const auto &p : paths) {
        std::string val;
        if (read_conf_key_from_file(p, key, &val)) {
            if (out) *out = val;
            if (srcPath) *srcPath = p;
            return true;
        }
    }
    return false;
}

// 读 conf 取 UserDataDir（用户 conf 优先，其次系统 conf）。命中返回 true 并写 `*out`
// （**未展开 ~**）、`*confPath` 写来源文件；没有文件 / 没有键返回 false（调用方回落默认）。
inline bool read_fcitx5_user_data_dir(std::string *out, std::string *confPath) {
    return read_fcitx5_conf_key("UserDataDir", out, confPath);
}

// 读 conf 取 DataDir（addon 用它找 zh_CN.lm / sc.dict，找不到再回落系统路径）。
inline bool read_fcitx5_data_dir(std::string *out, std::string *confPath) {
    return read_fcitx5_conf_key("DataDir", out, confPath);
}

// addon 找 LM / dict 的候选路径（与 fcitx5-addon/pinyinime.cpp 的 ensureDataLoaded 同序同源）。
// 自检要回答「它实际会加载哪个文件」，就不能另编一套顺序。
inline std::vector<std::string> addon_lm_candidates(const std::string &dataDir) {
    return {dataDir + "/libime/zh_CN.lm", dataDir + "/zh_CN.lm",
            "/usr/lib/libime/zh_CN.lm", "/usr/lib64/libime/zh_CN.lm",
            "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm",
            "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm",
            "/usr/share/libime/zh_CN.lm", "/usr/share/libime/sc.lm"};
}
inline std::vector<std::string> addon_dict_candidates(const std::string &dataDir) {
    return {dataDir + "/sc.dict", dataDir + "/libime/sc.dict",
            "/usr/share/libime/sc.dict", "/usr/lib/libime/sc.dict",
            "/usr/lib64/libime/sc.dict",
            "/usr/lib/x86_64-linux-gnu/libime/sc.dict",
            "/usr/lib/aarch64-linux-gnu/libime/sc.dict"};
}

// 按候选顺序返回第一个「存在的普通文件」；都没有返回空串。
inline std::string first_existing_file(const std::vector<std::string> &paths) {
    std::error_code ec;
    for (const auto &p : paths) {
        if (!p.empty() && std::filesystem::is_regular_file(p, ec)) return p;
    }
    return std::string();
}

// ExtraDictText（addon 的「补充词库」附加文本词典）探测结果。
// 为什么需要：addon 侧是 startExtraTextLoad → MmapTextDict::open，失败时只打一行
// `extra text dict failed` 的 INFO 日志（fcitx5 默认日志级别下用户看不到），
// 表现为「配了补充词库但候选里一个都没有」，没有任何可自查的线索。
struct ExtraDictProbe {
    bool configured = false;   // conf 里是否配了 ExtraDictText（空值 = 没配）
    std::string path;          // 展开 ~ 之后的路径
    long long size = 0;        // 字节数（不存在/不是普通文件时为 0）
    bool ok = false;           // addon 会不会真的加载成功（存在+普通文件+非空+可读）
    std::string reason;        // ok=false 时的原因短语（中文，直接进 detail）
};

// 按 addon 的 MmapTextDict::open 的实际要求判定：能 open、是普通文件、size>0。
// 这里再补一条「当前用户可读」——open 失败最常见的原因就是权限（比如 root 建的文件 600）。
inline ExtraDictProbe probe_extra_dict(const std::string &rawValue) {
    ExtraDictProbe r;
    if (rawValue.empty()) return r;
    r.configured = true;
    r.path = expand_home_path(rawValue);
    std::error_code ec;
    if (!std::filesystem::exists(r.path, ec)) {
        r.reason = "文件不存在";
        return r;
    }
    if (!std::filesystem::is_regular_file(r.path, ec)) {
        r.reason = "不是普通文件（目录/管道/设备都不行）";
        return r;
    }
    const auto sz = std::filesystem::file_size(r.path, ec);
    if (ec) {
        r.reason = "读不到文件大小（权限不足？）";
        return r;
    }
    r.size = static_cast<long long>(sz);
    if (r.size <= 0) {
        r.reason = "文件是空的（addon 的 mmap 直接判 failed）";
        return r;
    }
    if (::access(r.path.c_str(), R_OK) != 0) {
        r.reason = "文件不可读（权限不足）";
        return r;
    }
    r.ok = true;
    return r;
}

}  // namespace pinyin_ime
