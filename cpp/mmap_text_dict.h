// v0.9.248: 文本大词库的只读 mmap 分片索引，CLI 与 fcitx5 addon 共用。
//
// 设计目标：
//   - open() 只 mmap 文本并扫一遍行偏移，不解析全量词条、不建 libime trie；
//   - 一级按拼音首字母分 26 桶，二级按拼音前两字母分 676 桶；
//   - 查询只扫命中桶，支持完整拼音、前缀、简拼；
//   - 文本文件本身即索引源，改词后不需要重新生成二进制索引。
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <string_view>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_set>
#include <utility>
#include <vector>

class MmapTextDict {
public:
    MmapTextDict() = default;
    ~MmapTextDict() { close(); }
    MmapTextDict(const MmapTextDict &) = delete;
    MmapTextDict &operator=(const MmapTextDict &) = delete;

    bool open(const std::string &path) {
        close();
        fd_ = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd_ < 0) return false;
        struct stat st {};
        if (fstat(fd_, &st) != 0 || st.st_size <= 0) { close(); return false; }
        size_ = static_cast<size_t>(st.st_size);
        void *m = mmap(nullptr, size_, PROT_READ, MAP_PRIVATE, fd_, 0);
        if (m == MAP_FAILED) { close(); return false; }
        map_ = m;
        for (auto &v : first_) v.reserve(size_ / 26 / 16 + 16);
        for (auto &v : two_) v.reserve(size_ / 676 / 16 + 16);
        const char *b = static_cast<const char *>(map_);
        size_t pos = 0;
        while (pos < size_) {
            const char *line = b + pos;
            const char *end = static_cast<const char *>(
                std::memchr(line, '\n', size_ - pos));
            if (!end) end = b + size_;
            std::string_view word;
            std::string_view pinyin;
            if (parseLineView(line, end, word, pinyin) && !word.empty() &&
                !pinyin.empty()) {
                char c1 = 0, c2 = 0;
                firstTwoLetters(pinyin, c1, c2);
                if (c1 >= 'a' && c1 <= 'z') {
                    first_[static_cast<size_t>(c1 - 'a')].push_back(
                        static_cast<uint32_t>(pos));
                    if (c2 >= 'a' && c2 <= 'z') {
                        const size_t idx =
                            static_cast<size_t>(c1 - 'a') * 26 +
                            static_cast<size_t>(c2 - 'a');
                        two_[idx].push_back(static_cast<uint32_t>(pos));
                    }
                }
            }
            pos = static_cast<size_t>(end - b) + 1;
        }
        return true;
    }

    bool valid() const { return map_ != nullptr; }

    // 返回命中词，顺序：完整拼音 > 前缀 > 简拼；同类默认按词长升序、文件顺序。
    // longest=true 时同类按词长降序（v0.9.249 addon 前缀/简拼优先更具体的长词）；
    // 这只是排序偏好，不保证某个业务目标词一定第一。
    std::vector<std::string> lookup(const std::string &input,
                                    size_t limit = 10,
                                    bool longest = false) const {
        std::vector<std::string> out;
        if (!map_ || limit == 0) return out;
        const std::string key = normalize(input);
        if (key.empty()) return out;
        const unsigned char first = static_cast<unsigned char>(key[0]);
        if (first < 'a' || first > 'z') return out;

        struct Match {
            std::string word;
            std::string compact;
            int kind = 9;  // 0=exact, 1=prefix, 2=abbrev
            size_t order = 0;
        };
        std::vector<Match> matches;
        std::unordered_set<std::string> seen;
        const size_t maxCollect = std::max<size_t>(64, limit * 8);
        const char *b = static_cast<const char *>(map_);

        auto scan = [&](const std::vector<uint32_t> &bucket) {
            for (uint32_t off : bucket) {
                if (matches.size() >= maxCollect) return;
                if (off >= size_) continue;
                const char *line = b + off;
                const char *end = static_cast<const char *>(
                    std::memchr(line, '\n', size_ - off));
                if (!end) end = b + size_;
                std::string_view word;
                std::string_view pin;
                if (!parseLineView(line, end, word, pin) || word.empty() ||
                    pin.empty())
                    continue;
                std::string compact;
                std::string initials;
                parsePinyin(pin, compact, initials);
                int kind = 9;
                if (compact == key) {
                    kind = 0;
                } else if (compact.size() > key.size() &&
                           compact.compare(0, key.size(), key) == 0) {
                    kind = 1;
                } else if (key.size() >= 2 && initials.size() >= key.size() &&
                           initials.compare(0, key.size(), key) == 0) {
                    kind = 2;
                }
                if (kind == 9) continue;
                std::string w(word);
                if (!seen.insert(w).second) continue;
                matches.push_back({std::move(w), std::move(compact), kind,
                                   matches.size()});
            }
        };

        const bool maybeAbbrev = looksLikeAbbrev(key);
        if (key.size() < 2 || maybeAbbrev) {
            scan(first_[static_cast<size_t>(first - 'a')]);
        } else {
            const unsigned char second = static_cast<unsigned char>(key[1]);
            if (second >= 'a' && second <= 'z') {
                const size_t idx =
                    static_cast<size_t>(first - 'a') * 26 +
                    static_cast<size_t>(second - 'a');
                scan(two_[idx]);
            }
            // 简拼可能带元音（如 ae），二级桶按完整拼音前两字母时不在同桶；
            // 只有二级桶没命中才回退一级桶，避免每个全拼都扫 2 万行。
            if (matches.empty()) scan(first_[static_cast<size_t>(first - 'a')]);
        }

        std::stable_sort(matches.begin(), matches.end(),
                         [longest](const Match &a, const Match &b) {
                             if (a.kind != b.kind) return a.kind < b.kind;
                             if (a.compact.size() != b.compact.size()) {
                                 if (longest)
                                     return a.compact.size() > b.compact.size();
                                 return a.compact.size() < b.compact.size();
                             }
                             return a.order < b.order;
                         });
        for (auto &m : matches) {
            if (out.size() >= limit) break;
            out.push_back(std::move(m.word));
        }
        return out;
    }

    // 只返回完整拼音精确命中；前缀/简拼由调用方在确认不会劫持正常全拼后使用。
    std::vector<std::string> lookupExact(const std::string &input,
                                         size_t limit = 10) const {
        std::vector<std::string> out;
        if (!map_ || limit == 0) return out;
        const std::string key = normalize(input);
        if (key.size() < 2) return out;
        const unsigned char first = static_cast<unsigned char>(key[0]);
        const unsigned char second = static_cast<unsigned char>(key[1]);
        if (first < 'a' || first > 'z' || second < 'a' || second > 'z')
            return out;
        const auto &bucket =
            two_[static_cast<size_t>(first - 'a') * 26 +
                static_cast<size_t>(second - 'a')];
        const char *b = static_cast<const char *>(map_);
        std::unordered_set<std::string> seen;
        for (uint32_t off : bucket) {
            if (off >= size_) continue;
            const char *line = b + off;
            const char *end = static_cast<const char *>(
                std::memchr(line, '\n', size_ - off));
            if (!end) end = b + size_;
            std::string_view word;
            std::string_view pin;
            if (!parseLineView(line, end, word, pin) || word.empty() ||
                pin.empty())
                continue;
            std::string compact;
            std::string initials;
            parsePinyin(pin, compact, initials);
            if (compact != key) continue;
            std::string w(word);
            if (seen.insert(w).second) {
                out.push_back(std::move(w));
                if (out.size() >= limit) break;
            }
        }
        return out;
    }

    void prepend(const std::string &input, std::vector<std::string> &cands,
                 size_t limit = 10) const {
        // 默认只补完整拼音精确命中；前缀/简拼若在正常全拼路径直接插首位，
        // 会把「nihao」这类合法全拼劫持成随机前缀词（v0.9.248 实测）。
        const auto words = lookupExact(input, limit);
        size_t added = 0;
        for (const auto &w : words) {
            if (std::find(cands.begin(), cands.end(), w) != cands.end())
                continue;
            cands.insert(cands.begin() + static_cast<std::ptrdiff_t>(added), w);
            ++added;
            if (cands.size() > limit) cands.resize(limit);
            if (added >= limit) break;
        }
    }

private:
    static bool isLetter(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    }
    static char lower(char c) {
        return (c >= 'A' && c <= 'Z') ? static_cast<char>(c + 32) : c;
    }
    static std::string normalize(const std::string &input) {
        std::string key;
        key.reserve(input.size());
        for (unsigned char c : input)
            if (c >= 'a' && c <= 'z') key.push_back(static_cast<char>(c));
            else if (c >= 'A' && c <= 'Z')
                key.push_back(static_cast<char>(c + 32));
        return key;
    }
    static bool looksLikeAbbrev(const std::string &key) {
        if (key.size() < 2 || key.size() > 6) return false;
        for (char c : key)
            if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' ||
                c == 'v')
                return false;
        return true;
    }
    static bool parseLineView(const char *line, const char *end,
                              std::string_view &word,
                              std::string_view &pinyin) {
        const char *p = line;
        while (p < end && (*p == ' ' || *p == '\t' || *p == '\r')) ++p;
        const char *w = p;
        while (p < end && *p != ' ' && *p != '\t' && *p != '\r') ++p;
        if (p == w) return false;
        word = std::string_view(w, static_cast<size_t>(p - w));
        while (p < end && (*p == ' ' || *p == '\t')) ++p;
        const char *py = p;
        while (p < end && *p != ' ' && *p != '\t' && *p != '\r') ++p;
        if (p == py) return false;
        pinyin = std::string_view(py, static_cast<size_t>(p - py));
        return true;
    }
    static void firstTwoLetters(std::string_view pinyin, char &c1, char &c2) {
        c1 = 0;
        c2 = 0;
        for (char raw : pinyin) {
            const char c = lower(raw);
            if (c < 'a' || c > 'z') continue;
            if (!c1) c1 = c;
            else if (!c2) {
                c2 = c;
                break;
            }
        }
    }
    static void parsePinyin(std::string_view pinyin, std::string &compact,
                            std::string &initials) {
        compact.clear();
        initials.clear();
        bool syllableStart = true;
        for (char raw : pinyin) {
            const char c = lower(raw);
            if (c >= 'a' && c <= 'z') {
                compact.push_back(c);
                if (syllableStart) {
                    initials.push_back(c);
                    syllableStart = false;
                }
            } else if (c == '\'' || c == ' ') {
                syllableStart = true;
            }
        }
    }
    void close() {
        if (map_) { munmap(map_, size_); map_ = nullptr; }
        if (fd_ >= 0) { ::close(fd_); fd_ = -1; }
        size_ = 0;
        for (auto &v : first_) v.clear();
        for (auto &v : two_) v.clear();
    }

    int fd_ = -1;
    void *map_ = nullptr;
    size_t size_ = 0;
    std::array<std::vector<uint32_t>, 26> first_;
    std::array<std::vector<uint32_t>, 676> two_;
};
