// v0.9.250: 文本大词库的只读 mmap 分片索引，CLI 与 fcitx5 addon 共用。
//
// 设计目标：
//   - open() 分片 mmap 扫描行偏移，扫完立即 munmap，不常驻整文件；
//   - 查询只 mmap 命中行/小窗口，解析后立即 munmap；
//   - 二级按拼音前两字母分 676 桶，首字母查询遍历对应 26 个桶；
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
#if defined(__GLIBC__)
#include <malloc.h>
#endif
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
        if (fstat(fd_, &st) != 0 || st.st_size <= 0) {
            close();
            return false;
        }
        size_ = static_cast<size_t>(st.st_size);

        // v0.9.250: 分两遍 2MB 窗口扫描：
        //   第一遍只数每个二级桶的行数，不保存任何 offset；
        //   第二遍按精确前缀和写入一条连续的 offsets_，不再维护 676 个
        //   vector。这样既没有 vector 翻倍空洞，也没有 allocator arena
        //   残留；扫完一窗立即 munmap。
        auto scan = [&](auto &&onLine) -> bool {
            size_t pos = 0;
            size_t chunk = 2 * 1024 * 1024;
            while (pos < size_) {
                const size_t page =
                    static_cast<size_t>(::sysconf(_SC_PAGESIZE));
                const size_t start = pos - (pos % page);
                const size_t delta = pos - start;
                const size_t want = std::min(chunk + delta, size_ - start);
                void *m = mmap(nullptr, want, PROT_READ, MAP_PRIVATE, fd_,
                               static_cast<off_t>(start));
                if (m == MAP_FAILED) return false;
                const char *base = static_cast<const char *>(m);
                const char *line = base + delta;
                const size_t avail = want - delta;
                size_t i = 0;
                while (i < avail) {
                    const char *nl = static_cast<const char *>(
                        std::memchr(line + i, '\n', avail - i));
                    size_t line_len = 0;
                    bool complete = false;
                    if (nl) {
                        line_len = static_cast<size_t>(nl - (line + i));
                        complete = true;
                    } else if (pos + avail >= size_) {
                        line_len = avail - i;  // 文件末尾无换行的最后一行
                        complete = true;
                    }
                    if (!complete) break;

                    std::string_view word;
                    std::string_view pinyin;
                    if (parseLineView(line + i, line + i + line_len, word,
                                      pinyin) &&
                        !word.empty() && !pinyin.empty()) {
                        char c1 = 0, c2 = 0;
                        firstTwoLetters(pinyin, c1, c2);
                        if (c1 >= 'a' && c1 <= 'z') {
                            size_t idx = static_cast<size_t>(c1 - 'a') * 26;
                            if (c2 >= 'a' && c2 <= 'z')
                                idx += static_cast<size_t>(c2 - 'a');
                            onLine(static_cast<uint32_t>(pos + i), idx);
                        }
                    }
                    i += line_len + (nl ? 1 : 0);
                }
                munmap(m, want);
                if (i == 0) {
                    // 当前窗口没有完整行（超长行），扩大窗口后从原位置重试。
                    if (chunk >= size_) break;
                    chunk = std::min(size_, chunk * 2);
                } else {
                    pos += i;
                    chunk = 2 * 1024 * 1024;
                }
            }
            return true;
        };

        std::array<uint32_t, 676> counts{};
        if (!scan([&](uint32_t, size_t idx) { ++counts[idx]; })) {
            close();
            return false;
        }
        uint32_t total = 0;
        for (size_t i = 0; i < counts.size(); ++i) {
            bucketStart_[i] = total;
            total += counts[i];
        }
        bucketStart_[676] = total;
        offsets_.resize(total);

        std::array<uint32_t, 677> cursor = bucketStart_;
        if (!scan([&](uint32_t off, size_t idx) {
                offsets_[cursor[idx]++] = off;
            })) {
            close();
            return false;
        }
#if defined(__GLIBC__)
        // 只保留精确容量的 offsets_；把扫描/临时分配产生的空洞还给内核。
        malloc_trim(0);
#endif
        return fd_ >= 0;
    }

    bool valid() const { return fd_ >= 0 && size_ > 0; }

    // 返回命中词，顺序：完整拼音 > 前缀 > 简拼；同类默认按词长升序、文件顺序。
    // longest=true 时同类按词长降序（v0.9.249 addon 前缀/简拼优先更具体的长词）；
    // 这只是排序偏好，不保证某个业务目标词一定第一。
    std::vector<std::string> lookup(const std::string &input,
                                    size_t limit = 10,
                                    bool longest = false) const {
        std::vector<std::string> out;
        if (!valid() || limit == 0) return out;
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

        auto scanBucket = [&](size_t idx) {
            scanOffsets(bucketStart_[idx], bucketStart_[idx + 1],
                        [&](std::string_view word_view,
                            std::string_view pin_view) {
                if (matches.size() >= maxCollect) return;
                std::string word(word_view);
                std::string pin(pin_view);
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
                if (kind == 9) return;
                if (!seen.insert(word).second) return;
                matches.push_back({std::move(word), std::move(compact), kind,
                                   matches.size()});
            });
        };
        auto scanFirstLetter = [&](char c1) {
            const size_t base = static_cast<size_t>(c1 - 'a') * 26;
            for (size_t j = 0; j < 26; ++j) scanBucket(base + j);
        };

        const bool maybeAbbrev = looksLikeAbbrev(key);
        if (key.size() < 2 || maybeAbbrev) {
            scanFirstLetter(static_cast<char>(first));
        } else {
            const unsigned char second = static_cast<unsigned char>(key[1]);
            if (second >= 'a' && second <= 'z') {
                const size_t idx =
                    static_cast<size_t>(first - 'a') * 26 +
                    static_cast<size_t>(second - 'a');
                scanBucket(idx);
            }
            // 简拼可能带元音（如 ae），二级桶按完整拼音前两字母时不在同桶；
            // 只有二级桶没命中才回退一级桶，避免每个全拼都扫 2 万行。
            if (matches.empty()) scanFirstLetter(static_cast<char>(first));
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
        if (!valid() || limit == 0) return out;
        const std::string key = normalize(input);
        if (key.size() < 2) return out;
        const unsigned char first = static_cast<unsigned char>(key[0]);
        const unsigned char second = static_cast<unsigned char>(key[1]);
        if (first < 'a' || first > 'z' || second < 'a' || second > 'z')
            return out;
        const size_t bucket =
            static_cast<size_t>(first - 'a') * 26 +
            static_cast<size_t>(second - 'a');
        std::unordered_set<std::string> seen;
        scanOffsets(bucketStart_[bucket], bucketStart_[bucket + 1],
                    [&](std::string_view word_view,
                        std::string_view pin_view) {
            if (out.size() >= limit) return;
            std::string word(word_view);
            std::string pin(pin_view);
            if (word.empty() || pin.empty()) return;
            std::string compact;
            std::string initials;
            parsePinyin(pin, compact, initials);
            if (compact != key) return;
            if (seen.insert(word).second) out.push_back(std::move(word));
        });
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

    // v0.9.250: 把同一桶的连续 offset 按 512KB 窗口分组映射；一窗内
    // 直接解析多条命中行，避免每条词一次 mmap/munmap（30 分钟长稳实测
    // 单行 mmap 会让首字 P95 到 790ms）。窗口扫完立即 munmap；跨窗行
    // 才回退 readLineAt，保证不截断。
    template <typename F>
    void scanOffsets(size_t begin, size_t end, F &&fn) const {
        if (!valid() || begin >= end || end > offsets_.size()) return;
        const size_t page = static_cast<size_t>(::sysconf(_SC_PAGESIZE));
        constexpr size_t kLookupWindow = 512 * 1024;
        size_t i = begin;
        while (i < end) {
            const size_t first_off = offsets_[i];
            const size_t start = first_off - (first_off % page);
            const size_t want = std::min(
                kLookupWindow + (first_off - start), size_ - start);
            void *m = mmap(nullptr, want, PROT_READ, MAP_PRIVATE, fd_,
                           static_cast<off_t>(start));
            if (m == MAP_FAILED) return;
            const char *base = static_cast<const char *>(m);
            size_t j = i;
            while (j < end) {
                const size_t off = offsets_[j];
                if (off >= start + want) break;
                const char *line = base + (off - start);
                const size_t avail = start + want - off;
                const char *nl = static_cast<const char *>(
                    std::memchr(line, '\n', avail));
                if (!nl && start + want < size_) {
                    std::string word;
                    std::string pin;
                    if (readLineAt(static_cast<uint32_t>(off), word, pin))
                        fn(std::string_view(word), std::string_view(pin));
                } else {
                    const size_t line_len =
                        nl ? static_cast<size_t>(nl - line) : avail;
                    std::string_view word;
                    std::string_view pin;
                    if (parseLineView(line, line + line_len, word, pin))
                        fn(word, pin);
                }
                ++j;
            }
            munmap(m, want);
            i = j;
        }
    }

    // v0.9.250: 按需 mmap 一行（按页对齐），解析后立即 munmap。
    // 常规词条 < 8KB；超长行自动扩窗，避免截断。
    bool readLineAt(uint32_t off, std::string &word,
                    std::string &pinyin) const {
        if (fd_ < 0 || off >= size_) return false;
        const size_t page = static_cast<size_t>(::sysconf(_SC_PAGESIZE));
        const size_t start = static_cast<size_t>(off) -
                             (static_cast<size_t>(off) % page);
        const size_t delta = static_cast<size_t>(off) - start;
        size_t want = std::min<size_t>(page * 2, size_ - start);
        while (true) {
            void *m = mmap(nullptr, want, PROT_READ, MAP_PRIVATE, fd_,
                           static_cast<off_t>(start));
            if (m == MAP_FAILED) return false;
            const char *base = static_cast<const char *>(m);
            const char *line = base + delta;
            const size_t avail = want > delta ? want - delta : 0;
            const char *nl = avail
                                 ? static_cast<const char *>(
                                       std::memchr(line, '\n', avail))
                                 : nullptr;
            if (nl || start + want >= size_) {
                const size_t line_len =
                    nl ? static_cast<size_t>(nl - line) : avail;
                std::string_view w;
                std::string_view p;
                const bool ok = parseLineView(line, line + line_len, w, p);
                if (ok) {
                    word.assign(w.data(), w.size());
                    pinyin.assign(p.data(), p.size());
                }
                munmap(m, want);
                return ok;
            }
            munmap(m, want);
            if (start + want >= size_) return false;
            want = std::min<size_t>(want * 2, size_ - start);
        }
    }

    void close() {
        if (fd_ >= 0) {
            ::close(fd_);
            fd_ = -1;
        }
        size_ = 0;
        offsets_.clear();
        offsets_.shrink_to_fit();
        bucketStart_.fill(0);
    }

    int fd_ = -1;
    size_t size_ = 0;
    std::vector<uint32_t> offsets_;
    std::array<uint32_t, 677> bucketStart_{};
};
