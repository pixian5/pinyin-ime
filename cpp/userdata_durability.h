// userdata_durability.h — 用户数据落盘的「耐久性」帮手（fcitx5 addon 与门禁共用）
//
// v0.9.662 背景：v0.9.651 起的原子写（写 .tmp → rename）只保证「不会留下半截文件」，
// 不保证「内容真的落到盘上」：rename 之后立即断电/内核崩，数据可能还在页缓存里，
// 盘上留下的可能是 0 长度文件或旧文件 —— 用户攒的学习数据最后一次落盘白丢。
// 这里补两件事：
//   1) fsync：写 .tmp 后 fsync 文件（失败就不 rename），两个文件都落地后 fsync 目录
//      （保证目录项/文件名本身也落盘，否则 rename 可能不生效）。
//   2) 失败标记跨会话：落盘失败时写 .save-failed（时间 + 哪个文件失败），下次启动读出来告警。
//      以前这个状态只活在内存里，重启后用户完全不知道上次那批词没存下来。
//
// 全部是纯函数、只依赖 POSIX，便于单测（含故障注入钩子）。
#pragma once

#include <cerrno>
#include <utility>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fstream>
#include <algorithm>
#include <string>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace pinyin_ime {

// v0.9.662：故障注入钩子 —— 门禁/单测用 PINYINIME_SELFTEST_FSYNC_FAIL=1 逼 fsync 失败，
// 验证「fsync 失败必须按写失败处理（不 rename、保留脏标记）」，而不是只看代码里有没有 fsync。
inline bool fsyncFailInjected() {
    const char *v = std::getenv("PINYINIME_SELFTEST_FSYNC_FAIL");
    return v && v[0] == '1';
}

// 对文件本身 fsync。返回 true=已落盘；false=打开/fsync 失败（调用方按写失败处理）。
inline bool fsync_file_durable(const std::string &path) {
    if (fsyncFailInjected()) {
        errno = EIO;
        return false;
    }
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    const bool ok = (::fsync(fd) == 0);
    const int savedErrno = errno;
    ::close(fd);
    errno = savedErrno;
    return ok;
}

// 对「文件所在目录」fsync —— rename 的目录项要落盘才算真的换过去了。
inline bool fsync_dir_of(const std::string &filePath) {
    if (fsyncFailInjected()) {
        errno = EIO;
        return false;
    }
    std::string dir = ".";
    const size_t slash = filePath.find_last_of('/');
    if (slash != std::string::npos) dir = slash == 0 ? "/" : filePath.substr(0, slash);
    const int fd = ::open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return false;
    const bool ok = (::fsync(fd) == 0);
    const int savedErrno = errno;
    ::close(fd);
    errno = savedErrno;
    return ok;
}

// ── 失败标记（跨会话） ────────────────────────────────────────
// 文件：<UserDataDir>/.save-failed，内容一行：
//   <本地时间>\t<hist=ok|fail>\t<dict=ok|fail>\t<连续失败次数>
// 成功落盘后删掉；失败时覆盖写（同一批失败只留最后一条，不刷屏也不占地）。
inline std::string saveFailedMarkerPath(const std::string &userDataDir) {
    return userDataDir + "/.save-failed";
}

inline bool write_save_failed_marker(const std::string &userDataDir,
                                     const std::string &histState,
                                     const std::string &dictState,
                                     int streak) {
    const std::string path = saveFailedMarkerPath(userDataDir);
    std::ofstream fout(path, std::ios::trunc);
    if (!fout) return false;
    const std::time_t now = std::time(nullptr);
    std::tm tmv{};
    localtime_r(&now, &tmv);
    char stamp[32] = {0};
    std::strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tmv);
    fout << stamp << "\t" << "hist=" << histState << "\t" << "dict=" << dictState
         << "\t" << "streak=" << streak << "\n";
    fout.close();
    return !fout.fail();
}

// 读上次会话留下的失败标记（存在才返回内容，不删除：清理只发生在成功落盘后）。
inline std::string read_save_failed_marker(const std::string &userDataDir) {
    std::ifstream fin(saveFailedMarkerPath(userDataDir));
    if (!fin) return {};
    std::string line;
    std::getline(fin, line);
    return line;
}


// v0.9.664：坏文件备份要有上限。v0.9.653 起了「加载失败就改名成 <原名>.corrupt-<时间戳>」
// 的做法（保留是为了让用户还能救数据），但没管数量：如果词库反复坏（磁盘满、并发写、
// 老版本残留格式），每次启动都会多一份，一年多下来能攒上百份同名同前缀的文件，
// 既占盘又让人分不清哪份最新。
// 这里只保留最近 keep 份（按 mtime，同 mtime 按文件名，都降序），更旧的删掉。
// 只动「<baseName>.corrupt-」开头且是普通文件的条目；目录、符号链接、其他文件一律不碰。
// 返回删除个数（删失败也算进「尝试过」的计数，失败不抛异常）。
inline size_t prune_corrupt_backups(const std::string &dir, const std::string &baseName,
                                    size_t keep) {
    if (dir.empty() || baseName.empty()) return 0;
    const std::string prefix = baseName + ".corrupt-";
    std::vector<std::pair<long long, std::string>> found;  // (mtime 秒, 路径)
    DIR *d = ::opendir(dir.c_str());
    if (d == nullptr) return 0;
    while (struct dirent *ent = ::readdir(d)) {
        const std::string name = ent->d_name;
        if (name.size() <= prefix.size() || name.compare(0, prefix.size(), prefix) != 0) {
            continue;
        }
        const std::string full = dir + "/" + name;
        struct stat st {};
        if (::stat(full.c_str(), &st) != 0) continue;
        if (!S_ISREG(st.st_mode)) continue;  // 只清普通文件
        found.emplace_back(static_cast<long long>(st.st_mtime), full);
    }
    ::closedir(d);
    if (found.size() <= keep) return 0;
    std::sort(found.begin(), found.end(), [](const auto &a, const auto &b) {
        if (a.first != b.first) return a.first > b.first;  // 新的在前
        return a.second > b.second;                        // 同秒按名字，稳定可复现
    });
    size_t removed = 0;
    for (size_t i = keep; i < found.size(); ++i) {
        if (::unlink(found[i].second.c_str()) == 0) ++removed;
    }
    return removed;
}

inline void clear_save_failed_marker(const std::string &userDataDir) {
    const std::string path = saveFailedMarkerPath(userDataDir);
    if (::access(path.c_str(), F_OK) == 0) ::unlink(path.c_str());
}

}  // namespace pinyin_ime
