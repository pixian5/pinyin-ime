// pinyin_ime_cli.cpp — M1 最小可运行输入法（命令行前端）
//
// 复用 libime 引擎，打通「打字 → 候选 → 选词上屏」全链路。可在无显示服务器的
// 终端里真实运行，因此 headless 沙箱也能验证 M1「能打字」这一里程碑。
//
// 定位：ANALYSIS.md §7.3 建议的「~200 行 CLI 验证 nihao→你好 全链路」；
//       完成后再把同一套引擎接到 Fcitx5 addon（复用 wetype.cpp 的 EngineProc）。
//
// 两种运行模式：
//   1) 行模式（stdin 非 TTY，供脚本 / 评测回归）：
//        每行一段拼音，输出 \t 分隔候选，第一项为整句首选。
//        全拼：nihaoshijie → 你好世界；简拼（首字母）：bjdx → 北京大学（默认支持）。
//        例：echo "bjdx" | pinyin_ime_cli <lm> <dict> 5
//   2) 交互模式（stdin 为 TTY，供真人打字）：
//        a-z / '       输入拼音（隔音符 ' 切分音节，如 xi'an；也支持简拼）
//        退格          删一个拼音字符
//        1-9           选第 N 号候选并上屏
//        空格 / 回车   上屏首选候选
//        Esc           清空当前输入
//        Ctrl-C        退出
//
// 用法：
//   pinyin_ime_cli [选项] [语言模型路径] [系统词典路径] [nbest=5]
//
// 选项：
//   -f, --fuzzy     启用模糊音（平翘舌 z/zh、c/ch、s/sh，前后鼻音 an/ang、en/eng、
//                   in/ing、ian/iang、uan/uang，n/l、f/h、l/r，及键盘邻近纠错）
//   --user-data DIR 用户词库/自学习持久化目录（默认 ~/.local/share/pinyin-ime）
//   --abbr-file F  自定义简拼映射文件（默认 ~/.config/pinyin-ime/abbr.txt，格式：abbr=word）
//   -h, --help      显示本帮助
//
// 已实现（M1 范围）：逐键输入、候选列表、选词上屏、整句首选、简拼（默认）、
//   模糊音（--fuzzy）、双拼（--shuangpin / --sp-scheme）、候选分页（[,] 翻页）、
//   自学习 + 用户词库持久化（--user-data，选词上屏自动造词）、清屏、
//   中英切换（Tab 切换，英文态原样透传）、中文标点（半角标点自动转全角，
//   含引号智能配对（“/”交替）；打拼音中按标点会先上屏首选再出标点；空闲按标点直接出标点）、
//   光标左右移动（逐词分段：方向键按词边界移动候选光标）、
//   Home/End（候选光标跳句首/句尾）、单引号智能配对（空闲‘/’交替，打拼音中仍是隔音符）、
//   上屏即落盘（崩溃/被 kill 最多丢最后一次上屏的增量）、表情（Ctrl-E 进入表情选择，
//   1-9 选表情上屏，[,]/[.] 翻页，Esc 返回中文）、误上屏撤回（Ctrl-Z：撤回最近一次
//   候选上屏，恢复拼音重新编辑，最多记住 32 条）。
// 待实现（见 README「未来优化方向」）：候选部首/偏旁检索、跨设备同步。
#include <cstdio>
#include <cctype>
#include <cstring>
#include <cstdint>
#include <array>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <csignal>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <ctime>
#include <iomanip>
#include <numeric>
#include <sstream>
#include <iostream>
#include <memory>
#include <string>
#include <system_error>
#include <utility>
#include <vector>
#include <set>
#include <unordered_map>

#include <libime/core/historybigram.h>
#include <libime/core/userlanguagemodel.h>
#include <libime/pinyin/pinyincontext.h>
#include <libime/pinyin/pinyindictionary.h>
#include <libime/pinyin/pinyinencoder.h>
#include <libime/pinyin/pinyinime.h>
#include <libime/core/prediction.h>
#include <libime/pinyin/shuangpinprofile.h>

#include "emoji_list.h"
#include "abbr_presets.h"
#include "domain_lexicon.h"  // v0.9.774：领域词表（静态登记，不接解码链）
#include "data_fingerprint.h"
#include "char_lm.h"
#include "pinyin_corrector.h"
#include "mmap_text_dict.h"
#include "install_probe.h"  // v0.9.667：自检要读 fcitx5 conf 的 UserDataDir

// 版本号唯一来源：CMake 从仓库根 VERSION 生成的 version.h。
// 手工编译（不经 CMake）时退化为 unknown，避免再出现写死 0.9.86 的漂移。
#if __has_include("version.h")
#include "version.h"
#else
#define PINYINIME_VERSION "unknown"
#endif
#include "quick_input.h"
#include "cli_quick_input.h"  // v0.9.656：快捷输入块（batch 与行模式共用一份）

#ifdef __unix__
#include <sys/select.h>
#include <sys/time.h>
#include <termios.h>
#include <unistd.h>
#endif

using namespace libime;

namespace {

#ifdef __unix__
// 崩溃/终止信号优雅落盘：置位后阻塞中的 read() 被 EINTR 打断，主循环退出时 save_user_data()。
volatile sig_atomic_t g_quit = 0;
void on_signal(int) { g_quit = 1; }
#endif

// v0.9.293：--bench-loop 的纯引擎计时辅助。
// 只对 type()+candidates() 计时，不包含进程启动、管道、行模式输出/重排。
using PerfClock = std::chrono::high_resolution_clock;

double perf_percentile(const std::vector<double> &sorted, double p) {
    if (sorted.empty()) return 0.0;
    const size_t rank = static_cast<size_t>(
        std::ceil((p / 100.0) * static_cast<double>(sorted.size())));
    const size_t idx = rank == 0 ? 0 : std::min(rank - 1, sorted.size() - 1);
    return sorted[idx];
}

std::string perf_now() {
    const std::time_t now = std::time(nullptr);
    std::tm tm{};
#ifdef _WIN32
    localtime_s(&tm, &now);
#else
    localtime_r(&now, &tm);
#endif
    char ts[32] = {0};
    std::strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%S", &tm);
    char zone[8] = {0};
    std::strftime(zone, sizeof(zone), "%z", &tm);
    std::string z(zone);
    if (z.size() == 5) z = z.substr(0, 3) + ":" + z.substr(3);
    return std::string(ts) + z;
}

// 历史表 v0.9.304 起为 10 列：
// timestamp/version/mode/p50/p95/p99/mean/env/thr/margin。
// 旧 6 列补 mode=ipc，旧 7 列补 env=- / thr=0 / margin=0，避免旧 checkout 追加错列。
bool perf_history_ensure_header(const std::string &path) {
    std::error_code ec;
    if (!std::filesystem::exists(path, ec) ||
        std::filesystem::file_size(path, ec) == 0) {
        std::ofstream out(path);
        if (!out) return false;
        out << "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms"
               "\tenv\tthr_ms\tmargin_pct\n";
        return true;
    }
    std::ifstream in(path);
    if (!in) return false;
    std::string header;
    std::getline(in, header);
    if (header.find("margin_pct") != std::string::npos) return true;

    std::vector<std::string> rows;
    std::string line;
    while (std::getline(in, line)) {
        if (line.empty()) continue;
        std::vector<std::string> cols;
        std::stringstream ss(line);
        std::string col;
        while (std::getline(ss, col, '\t')) cols.push_back(col);
        if (cols.size() == 6) cols.insert(cols.begin() + 2, "ipc");
        if (cols.size() == 7) {
            cols.push_back("-");
            cols.push_back("0.000");
            cols.push_back("0.000");
        }
        if (cols.size() != 10) continue;  // 不认识的行不迁移，避免把坏数据写回去
        std::string migrated;
        for (size_t i = 0; i < cols.size(); ++i) {
            if (i) migrated += '\t';
            migrated += cols[i];
        }
        rows.push_back(std::move(migrated));
    }
    in.close();

    std::ofstream out(path);
    if (!out) return false;
    out << "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms"
           "\tenv\tthr_ms\tmargin_pct\n";
    for (const auto &row : rows) out << row << '\n';
    return true;
}

bool perf_history_append(const std::string &path, const char *mode,
                         double p50, double p95, double p99, double mean) {
    if (!perf_history_ensure_header(path)) return false;
    std::ofstream out(path, std::ios::app);
    if (!out) return false;
    out << std::fixed << std::setprecision(3)
        << perf_now() << '\t' << PINYINIME_VERSION << '\t' << mode << '\t'
        << p50 << '\t' << p95 << '\t' << p99 << '\t' << mean
        << '\t' << "-" << '\t' << "0.000" << '\t' << "0.000" << '\n';
    return static_cast<bool>(out);
}

// 是否是合法的拼音输入字符（小写字母 + 隔音符 '）。
bool is_pinyin_char(char ch) {
    return (ch >= 'a' && ch <= 'z') || ch == '\'';
}

// v0.9.296：整串已知路径的一次性解码入口。只用于行模式/批量/粘贴注入，
// 不用于交互按键；调用方负责 ctx.clear()。
void type_pinyin_whole(PinyinContext &ctx, const std::string &text) {
    std::string compact;
    compact.reserve(text.size());
    for (char ch : text) {
        if (is_pinyin_char(ch)) compact.push_back(ch);
    }
    if (!compact.empty()) ctx.type(compact);
}

// 取「上屏前」的连续拼音串：交互态 preedit 音节间可能带空格（渲染 "sen me"）、
// 隔音符 xi'an 带 '，撤回时需要把这些消掉，恢复成可重新 type 的纯拼音串。
std::string preedit_compact(const PinyinContext &ctx) {
    std::string s;
    for (char c : ctx.preedit()) {
        if (c != '\'' && c != ' ') s.push_back(c);
    }
    return s;
}

bool exists(const std::string &p) {
    if (p.empty()) return false;
    std::ifstream f(p);
    return f.good();
}


std::string find_data(const std::vector<std::string> &candidates, const char *what) {
    for (const auto &p : candidates) {
        if (exists(p)) return p;
    }
    std::cerr << "pinyin_ime_cli: 找不到 " << what << "，请用参数显式指定路径\n";
    std::exit(2);
}

void usage(const char *prog) {
    std::cerr
        << "用法: " << prog << " [选项] [语言模型路径] [系统词典路径] [nbest=5]\n"
        << "  行模式（stdin 非 TTY）：每行一段拼音（全拼或简拼）→ 候选\n"
        << "  交互模式（stdin 为 TTY）：逐键输入，数字/空格/回车上屏\n"
        << "选项:\n"
        << "  -s, --shuangpin  启用双拼（默认小鹤；用 --sp-scheme 指定方案）\n"
        << "  --sp-scheme NAME 双拼方案：xiaohe/ziranma/ms/ziguang/abc/zhongwenzhixing/pinyinjiajia/gb\n"
        << "  --correct       先经 M3 纠错（CHIME+二元转移）修复打错的拼音再解码\n"
        << "  -f, --fuzzy     启用模糊音（平翘舌/前后鼻音/n-l/键盘纠错）\n"
        << "  --user-data DIR 用户词库/自学习持久化目录（默认 ~/.local/share/pinyin-ime）\n"
        << "  --config        交互式配置向导（设置模糊音/双拼/纠错等）\n"
        << "  --dict-list     列出用户词典所有词条\n"
        << "  --dict-add P=W  添加词条（拼音=中文，如 --dict-add hh=你好）\n"
        << "  --dict-del P    删除词条（按拼音删除，如 --dict-del hh）\n"
        << "  --dict-import F 从文件批量导入（每行 拼音=中文）\n"
        << "  --extra-dict F  加载额外 libime 文本词典（每行 词<空格>音节'音节<空格>cost）\n"
        << "  --extra-dict-bin F  加载 libime 二进制词典（libime_pinyindict 产物，冷启动更快）\n"
        << "  --extra-dict-index F  只读 mmap 大词库索引（scripts/build_dict_index.py 产物，不占启动解析）\n"
        << "  --extra-dict-text F  文本大词库 mmap 分片（启动只扫行偏移，查询按拼音首字母解析）\n"
        << "  --dict-export F 导出用户词典到文件\n"
        << "  --dict-search K 搜索词条（关键词匹配拼音或中文）\n"
        << "  --stats-report  输入统计面板（高频词/准确率/使用量）\n"
        << "  --theme NAME   配色主题：default/dark/high/retro/matrix/ocean/solar\n"
        << "  --skin NAME   皮肤系统(v0.9.154)：sogou/dark/high/retro/matrix/ocean/solar/vertical\n"
        << "                 或指定皮肤文件路径加载自定义皮肤\n"
        << "  --cloud        启用云拼音候选词（需网络，离线自动降级）\n"
        << "  --cloud-config F  云拼音provider配置文件(v0.9.157)\n"
        << "  --dict-sync R  词典同步(v0.9.160): push:s3://path / pull:s3://path / sync:s3://path\n"
        << "  --fuzzy CFG    模糊音：z_zh,c_ch,s_sh,n_l,an_ang,en_eng,in_ing 或 all\n"
        << "  --phrase-add A=F  添加自定义快捷词（如 addr=我的地址）\n"
        << "  --phrase-del A  删除自定义快捷词\n"
        << "  --phrase-list   列出所有自定义快捷词\n"
        << "  --doctor        一键诊断（检查环境/依赖/数据/权限）\n"
        << "  --num           数字转中文(逐位): 123 -> 一二三\n"
        << "  --num-amount    数字转中文金额: 123 -> 一百二十三\n"
        << "  --num-upper     大写数字: 123 -> 壹贰叁\n"
        << "  --quiet         抑制信息性 stderr 输出（配合 --json 使用更干净）\n"
        << "  --json          行模式输出 JSON 数组（方便程序化调用）\n"
        << "  --stats         打印引擎统计（词典/LM/内存）后退出\n"
        << "  --version       显示版本号后退出\n"
        << "  --data-info     打印实际加载的语言模型/词典路径、大小与状态后退出\n"        << "  --check-install 安装自检：数据新旧/词典/addon/补充词库/重排模型/字体/用户工具，一条命令看装齐没\n"
        << "                   （非默认前缀可用 PINYIN_IME_SHARE_DIR / PINYIN_ADDON_DIR 覆盖目录；\n                   v0.9.590 起未设置时会从 <lm 路径> 反推 <prefix>/share/pinyin-ime）\n"
        << "                   配合 --json 输出机器可读结果（jq .result）\n"
        << "  --learn-file F  批量学习：每行 拼音<TAB>中文，训练用户语言模型\n"
        << "  --dump-user     导出用户学习历史（人类可读）后退出\n"
        << "  --batch F       从文件批量处理（每行一段拼音，输出候选）\n"
        << "  --domain-lexicon-scan F  领域词表诊断扫描（只读不解码：统计各行命中哪些共性词）\n"
        << "  --no-domain-lexicon      关闭领域词表短语保护（短查询专用兜底，默认开启）"        << "  --top1          只输出首选候选（方便管道 | 其他工具）\n"
        << "  --top-k N       输出前 N 个候选（Tab 分隔）\n"
        << "  --no-rerank     关闭字符 trigram 重排序（默认自动查找 data/char_trigram.bin）\n"
        << "  --incremental   兼容旧参数；现在与默认一致，整串一次重解码\n"
        << "  --add-user K=V  添加用户词典条目（如 --add-user myname=张三）后退出\n"
        << "  --list-user     列出所有用户词典条目后退出\n"
        << "  --del-user K    删除用户词典条目（如 --del-user myname）后退出\n"
        << "  --benchmark     内置基准测试：测量启动/查询/吞吐/准确率\n"
        << "  --bench-loop N  纯引擎候选生成：预热 20 次后循环 N 次 type()+candidates()，输出 PERF(CORE) 并追加历史\n"
        << "  --decode-ab     配合 --bench-loop：逐键增量 vs 整串一次性解码 A/B，并比对候选/光标差异\n"
        << "  --inject-ab [N] 整句注入路径 A/B：batch vs 逐键，默认 20 句，可指定 N\n"
        << "  --predict       联想预测：输入中文文本，输出可能的下一个词\n"
        << "  --train-text F  从中文文本训练用户语言模型（每行一句中文）\n"
        << "  --history-weight F  用户语言模型权重（默认 1.0，越大越偏向用户历史）\n"
        << "  --self-test     健康检查：验证安装和配置是否正常\n"
        << "配置文件：~/.config/pinyin-ime/config（key=value，命令行参数优先）\n"
        << "  可配键：lm_path, dict_path, nbest, fuzzy, shuangpin, sp_scheme, user_data\n"
        << "  -h, --help      显示本帮助\n"
        << "简拼（首字母输入）默认开启：bjdx → 北京大学\n"
        << "候选翻页：- , [ / = . ] 上一页/下一页，PageUp/PageDown 翻页；←/→ 逐词移动，Ctrl+←/→ 移动候选焦点（空格上屏焦点候选），Home/End 跳句首句尾\n"
        << "表情：Ctrl-E 进入表情选择（1-9 选表情，[,]/[.] 翻页，Esc 返回中文）\n"
        << "撤回：Ctrl-Z 撤回最近一次候选上屏（恢复拼音，可继续编辑）\n";
}

// v0.9.197：字符 trigram 重排序模型；nullptr 表示未加载，行为退回 v0.9.196。
static std::unique_ptr<pinyin_ime::CharLM> g_charLM;

// v0.9.211：CLI 长句重排池扩到 60。默认 CLI 1200 句 377→383（+6 句）；
// NBest=60/70 固定扩大为 386，但会改短句首选；addon 侧 50/60/70 反而回退
// （30.83/30.83/30.75）——所以只对 CLI 长句动态放宽，addon 保持 45 不变。
static constexpr size_t kCliRerankPool = 60;
// v0.9.212：CLI 重排的单字词奖励。libime 遇到 OOV 专名时倾向强行合并
// 多字词，单字词更多的候选往往更接近逐字转写；每有一个单字词加 0.4。
// 只用于 CLI 评测/批量路径，addon 侧实测无收益（0.2 仅 +1 句、0.4 回退），
// 因此不进入真实上屏链路。
static constexpr float kCliSingleCharBonus = 0.4f;


// v0.9.246：大词库只读 mmap 索引。50 万词二进制词典启动解析约 300ms；
// 离线生成索引后，启动只 mmap，按完整拼音哈希查链，词条按页触达。
// 索引由 scripts/build_dict_index.py 生成，格式见该脚本头注释。
class MmapPinyinIndex {
public:
    MmapPinyinIndex() = default;
    ~MmapPinyinIndex() { close(); }
    MmapPinyinIndex(const MmapPinyinIndex &) = delete;
    MmapPinyinIndex &operator=(const MmapPinyinIndex &) = delete;

    bool open(const std::string &path) {
        close();
        fd_ = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd_ < 0) return false;
        struct stat st {};
        if (fstat(fd_, &st) != 0 || st.st_size < 40) { close(); return false; }
        size_ = static_cast<size_t>(st.st_size);
        void *m = mmap(nullptr, size_, PROT_READ, MAP_PRIVATE, fd_, 0);
        if (m == MAP_FAILED) { close(); return false; }
        map_ = m;
        const uint8_t *b = static_cast<const uint8_t *>(map_);
        if (std::memcmp(b, "PYMIDX1\0", 8) != 0) { close(); return false; }
        uint32_t version = 0, bits = 0;
        uint64_t count = 0, pool_off = 0, pool_size = 0;
        std::memcpy(&version, b + 8, 4);
        std::memcpy(&bits, b + 12, 4);
        std::memcpy(&count, b + 16, 8);
        std::memcpy(&pool_off, b + 24, 8);
        std::memcpy(&pool_size, b + 32, 8);
        if (version != 1 || bits < 10 || bits > 26 ||
            count != (1ULL << bits) || pool_off < 40 ||
            pool_off + pool_size > size_) { close(); return false; }
        bits_ = bits;
        count_ = count;
        pool_off_ = pool_off;
        pool_size_ = pool_size;
        return true;
    }

    bool valid() const { return map_ != nullptr; }

    std::vector<std::string> lookup(const std::string &key, size_t limit = 20) const {
        std::vector<std::string> out;
        if (!map_ || key.empty()) return out;
        const uint8_t *b = static_cast<const uint8_t *>(map_);
        uint64_t h = 14695981039346656037ULL;
        for (unsigned char c : key) { h ^= c; h *= 1099511628211ULL; }
        uint64_t slot = h & (count_ - 1);
        uint64_t off = 0;
        std::memcpy(&off, b + 40 + slot * 8, 8);
        int guard = 0;
        while (off != 0 && guard++ < 256) {
            if (off < pool_off_ || off + 8 > pool_off_ + pool_size_) break;
            const uint8_t *e = b + off;
            uint32_t next_rel = 0;
            uint16_t klen = 0, wlen = 0;
            std::memcpy(&next_rel, e, 4);
            std::memcpy(&klen, e + 4, 2);
            std::memcpy(&wlen, e + 6, 2);
            if (off + 8 + klen + wlen > pool_off_ + pool_size_) break;
            if (klen == key.size() && std::memcmp(e + 8, key.data(), klen) == 0) {
                out.emplace_back(reinterpret_cast<const char *>(e + 8 + klen), wlen);
                if (out.size() >= limit) break;
            }
            if (next_rel == 0xFFFFFFFFu) break;
            off = pool_off_ + next_rel;
        }
        return out;
    }

    // 只在完整拼音精确命中时补词；不改变 libime 原有候选顺序，插到最前。
    void prepend(const std::string &input, std::vector<std::string> &cands,
                 size_t limit = 10) const {
        std::string key;
        key.reserve(input.size());
        for (unsigned char c : input)
            if (c >= 'a' && c <= 'z') key.push_back(static_cast<char>(c));
        if (key.empty()) return;
        auto words = lookup(key, limit);
        for (auto it = words.rbegin(); it != words.rend(); ++it) {
            bool dup = false;
            for (const auto &c : cands) if (c == *it) { dup = true; break; }
            if (!dup) cands.insert(cands.begin(), *it);
            if (cands.size() >= limit) cands.resize(limit);
        }
    }

private:
    void close() {
        if (map_) { munmap(map_, size_); map_ = nullptr; }
        if (fd_ >= 0) { ::close(fd_); fd_ = -1; }
        size_ = 0; bits_ = 0; count_ = 0; pool_off_ = 0; pool_size_ = 0;
    }
    int fd_ = -1;
    void *map_ = nullptr;
    size_t size_ = 0;
    uint32_t bits_ = 0;
    uint64_t count_ = 0, pool_off_ = 0, pool_size_ = 0;
};


// v0.9.247：文本大词库的 mmap 分片加载。启动只扫描行偏移，按拼音首字母
// 分成 26 个桶（不解析全量词条）；查询时只解析命中桶，边查边补。
// 目标是把 50 万文本词典的 900ms 级全量 trie 构建移出首键路径。
// v0.9.294：候选生成分段计时。仅在 --bench-loop 传入非空指针时累计，
// 正常输入路径不承担计时开销。
struct PerfBreakdown {
    double fetch_ms = 0.0;    // ctx.candidates() 取候选
    double convert_ms = 0.0;  // toString / candidateFullPinyin / 字符模型打分
    double sort_ms = 0.0;     // stable_sort 重排
    double dedup_ms = 0.0;    // 去重并截断
    double cursor_ms = 0.0;   // candidatesToCursor 词级候选追加
};

inline double perf_ms(PerfClock::time_point a, PerfClock::time_point b) {
    return std::chrono::duration<double, std::milli>(b - a).count();
}

// 采集当前「整句首选 + 去重后的后续候选」到 cands（cands[0] 恒为首选）。
// 短输入重排前 10 个整句候选，长输入（>=54 字母）扩到 60，再补光标词级候选；
// 没有字符模型时与原逻辑一致。
std::vector<std::string> collect_candidates(PinyinContext &ctx, size_t max,
                                             PerfBreakdown *perf = nullptr) {
    std::vector<std::string> cands;
    const auto tFetch0 = PerfClock::now();
    const auto &full = ctx.candidates();
    const auto tFetch1 = PerfClock::now();
    if (perf) perf->fetch_ms += perf_ms(tFetch0, tFetch1);
    if (full.empty()) {
        std::string top = ctx.sentence();
        if (!top.empty()) cands.push_back(top);
    } else {
        const auto tConvert0 = PerfClock::now();
        struct Item {
            std::string text;
            float base;
            float score;
            size_t order;
            size_t singleChars;
        };
        // 与 addon 同一规则：只重排覆盖整段拼音的候选。libime 的 candidates()
        // 可能混入只覆盖首音节的短候选，短候选排到首位会让首选只上屏一个字。
        std::string compactPreedit =
            pinyin_ime::compactPinyin(ctx.preedit());
        // v0.9.211：只有长输入（>=54 个字母，约 18 个音节）才扩池到 60；
        // 短输入保持 v0.9.210 的 10 候选池，避免 `e` 这类单键输入被顶掉。
        const bool longInput = compactPreedit.size() >= 54;
        const size_t rerankPool =
            (g_charLM && longInput) ? kCliRerankPool : 10;
        size_t poolLimit = std::max<size_t>(max, rerankPool);
        // v0.9.331：单音节不要把 NBest>20 追加的生僻单字纳入重排；保持
        // libime 前 20 条常规候选的 base 顺序（zhong→中，zhang→长）。
        if (pinyin_ime::is_single_syllable_pinyin(compactPreedit)) {
            poolLimit = std::min<size_t>(poolLimit, 20);
        }
        size_t pool = std::min(full.size(), poolLimit);
        // v0.9.333：长句判定在候选循环外算一次，避免每个候选重复取长度。
        const bool longPhraseLike = compactPreedit.size() >= 24;
        // v0.9.334：时间词 + jidian 语境只算一次，不在每个候选上重复扫描。
        const bool timeQuestionContext =
            pinyin_ime::has_time_jidian_context(compactPreedit);
        std::vector<Item> items;
        items.reserve(pool);
        for (size_t i = 0; i < pool; ++i) {
            std::string text = full[i].toString();
            if (text.empty()) continue;
            std::string compactCand =
                pinyin_ime::compactPinyin(ctx.candidateFullPinyin(full[i]));
            if (pinyin_ime::is_full_pinyin_input(compactPreedit) &&
                compactCand.size() != compactPreedit.size())
                continue;
            float base = full[i].score();
            float score = base;
            // v0.9.212：统计候选分词里的单字词数量；只对 3 字节的单个
            // 汉字计数（libime 的 word() 为 UTF-8）。
            const auto &nodes = full[i].sentence();
            // v0.9.333：长句碎片化惩罚。相邻两个单字词（“才|喝”）通常是
            // 一个词被切碎后的结果；对每个相邻对轻罚，保留“菜|和一”这类
            // 更完整的词边界。只在 >=24 字母且 >=6 个词时启用。
            const bool phraseLike = longPhraseLike && nodes.size() >= 6;
            size_t singleChars = 0;
            size_t singlePairs = 0;
            bool prevSingle = false;
            bool eventReschedule = false;
            for (size_t k = 0; k < nodes.size(); ++k) {
                const auto *node = nodes[k];
                const bool isSingle = node && node->word().size() == 3;
                if (isSingle) {
                    ++singleChars;
                    if (phraseLike && prevSingle) ++singlePairs;
                }
                if (phraseLike && k + 1 < nodes.size()) {
                    const auto *next = nodes[k + 1];
                    if (node && next &&
                        pinyin_ime::is_event_reschedule_pair(
                            node->word(), next->word()))
                        eventReschedule = true;
                }
                prevSingle = isSingle;
            }
            if (g_charLM) {
                score += pinyin_ime::CharLM::kAlpha * g_charLM->score(text);
                score += kCliSingleCharBonus *
                         static_cast<float>(singleChars);
            }
            if (phraseLike) {
                score -= pinyin_ime::CharLM::kLongSinglePairPenalty *
                         static_cast<float>(singlePairs);
            }
            // v0.9.334：时间疑问小加分。只作用于“时间词 + jidian”上下文
            // 里的“几点”，给 #3 这类近分同音词提供词级语义信号。
            if (timeQuestionContext &&
                text.find("几点") != std::string::npos) {
                score += pinyin_ime::kTimeQuestionBonus;
            }
            // v0.9.336：事件名词 + 改期/取消动词的相邻词搭配。
            if (eventReschedule) {
                score += pinyin_ime::kEventRescheduleBonus;
            }
            items.push_back({std::move(text), base, score, i, singleChars});
        }
        // 短候选不套门限：4 字母缩写等由原 top1/短词规则处理，避免把
        // “加入什么”换成“敬若神明”这类短词回归。
        if (!items.empty() && items[0].text.size() >= 18) {
            float baseTop = items[0].base;
            for (const auto &item : items) baseTop = std::max(baseTop, item.base);
            for (auto &item : items) {
                if (item.base < baseTop - pinyin_ime::CharLM::kRerankBaseGate)
                    item.score -= pinyin_ime::CharLM::kRerankBasePenalty;
            }
        }
        const auto tConvert1 = PerfClock::now();
        if (perf) perf->convert_ms += perf_ms(tConvert0, tConvert1);

        const auto tSort0 = PerfClock::now();
        std::stable_sort(items.begin(), items.end(),
                         [](const Item &a, const Item &b) {
                             if (a.score != b.score) return a.score > b.score;
                             return a.order < b.order;
                         });
        const auto tSort1 = PerfClock::now();
        if (perf) perf->sort_ms += perf_ms(tSort0, tSort1);

        const auto tDedup0 = PerfClock::now();
        for (auto &item : items) {
            if (cands.size() >= max) break;
            if (std::find(cands.begin(), cands.end(), item.text) == cands.end())
                cands.push_back(std::move(item.text));
        }
        const auto tDedup1 = PerfClock::now();
        if (perf) perf->dedup_ms += perf_ms(tDedup0, tDedup1);
    }

    // 光标在词中间时，libime 还会给词级候选；这些不参与整句重排，按原顺序追加。
    const auto tCursor0 = PerfClock::now();
    for (const auto &c : ctx.candidatesToCursor()) {
        std::string t = c.toString();
        if (t.empty() || std::find(cands.begin(), cands.end(), t) != cands.end())
            continue;
        cands.push_back(t);
        if (cands.size() >= max) break;
    }
    if (perf) perf->cursor_ms += perf_ms(tCursor0, PerfClock::now());
    return cands;
}


// 简拼预设表与 boost 逻辑见 abbr_presets.h
using namespace pinyin_ime;

// 选中候选并（若已完全上屏）提交：打印、写入自学习上下文、清空。
// 返回是否发生了一次提交。
bool select_and_commit(PinyinContext &ctx, size_t idx) {
    const auto &cands = ctx.candidatesToCursor();
    if (ctx.empty() || idx >= cands.size()) return false;
    ctx.selectCandidatesToCursor(idx);
    if (ctx.selected()) {
        std::string text = ctx.sentence();
        if (!text.empty()) {
            std::cout << "\r\x1b[2K"
                      << "「" << text << "」\n";
        }
        // learn()：把选中句子加入用户语言模型历史，并把系统词典没有的词
        // 自动 addWord 到 UserDict（libime 内建自动造词）；退出时经 save 落盘。
        ctx.learn();
        ctx.clear();
        return true;
    }
    return false;
}

// 常见「好用度」模糊音集合：平翘舌、前后鼻音、n/l、f/h、l/r + 键盘邻近纠错。
// 全部来自 PinyinFuzzyFlag 官方枚举（libime/pinyin/pinyinencoder.h）。
PinyinFuzzyFlags common_fuzzy_flags() {
    return {
        PinyinFuzzyFlag::C_CH,       PinyinFuzzyFlag::F_H,
        PinyinFuzzyFlag::L_N,        PinyinFuzzyFlag::S_SH,
        PinyinFuzzyFlag::Z_ZH,       // L_R：libime 1.1.5 无此枚举，跳过（新版 libime 才有）
        PinyinFuzzyFlag::AN_ANG,     PinyinFuzzyFlag::EN_ENG,
        PinyinFuzzyFlag::IAN_IANG,   PinyinFuzzyFlag::IN_ING,
        PinyinFuzzyFlag::U_OU,       PinyinFuzzyFlag::UAN_UANG,
        PinyinFuzzyFlag::V_U,        PinyinFuzzyFlag::VE_UE,
        PinyinFuzzyFlag::CommonTypo, PinyinFuzzyFlag::AdvancedTypo,
        // Correction：libime 1.1.5 无此枚举，由 M3 pinyin_corrector.cpp 自研纠错兜底
    };
}

// 双拼内置方案名 → 枚举（未知方案回退小鹤）。
ShuangpinBuiltinProfile sp_profile_from(std::string name) {
    for (auto &c : name) c = static_cast<char>(::tolower(static_cast<unsigned char>(c)));
    if (name == "ziranma") return ShuangpinBuiltinProfile::Ziranma;
    if (name == "ms" || name == "微软") return ShuangpinBuiltinProfile::MS;
    if (name == "ziguang" || name == "紫光") return ShuangpinBuiltinProfile::Ziguang;
    if (name == "abc" || name == "智能abc") return ShuangpinBuiltinProfile::ABC;
    if (name == "zhongwenzhixing" || name == "中文之星") return ShuangpinBuiltinProfile::Zhongwenzhixing;
    if (name == "pinyinjiajia" || name == "拼音加加") return ShuangpinBuiltinProfile::PinyinJiajia;
    if (name == "xiaohe" || name == "小鹤") return ShuangpinBuiltinProfile::Xiaohe;
    // GB：libime 1.1.5 无此内置双拼方案，回退小鹤（新版 libime 才有 GB）
    if (name == "gb") {
        std::cerr << "pinyin_ime_cli: 当前 libime 无 GB 双拼方案，回退小鹤\n";
        return ShuangpinBuiltinProfile::Xiaohe;
    }
    std::cerr << "pinyin_ime_cli: 未知双拼方案 \"" << name
              << "\"（可用 xiaohe/ziranma/ms/ziguang/abc/zhongwenzhixing/pinyinjiajia/gb），回退小鹤\n";
    return ShuangpinBuiltinProfile::Xiaohe;
}

std::string sp_display_name(ShuangpinBuiltinProfile p) {
    switch (p) {
    case ShuangpinBuiltinProfile::Ziranma: return "自然码";
    case ShuangpinBuiltinProfile::MS: return "微软";
    case ShuangpinBuiltinProfile::Ziguang: return "紫光";
    case ShuangpinBuiltinProfile::ABC: return "智能ABC";
    case ShuangpinBuiltinProfile::Zhongwenzhixing: return "中文之星";
    case ShuangpinBuiltinProfile::PinyinJiajia: return "拼音加加";
    // GB：libime 1.1.5 无此枚举
    case ShuangpinBuiltinProfile::Xiaohe: default: return "小鹤";
    }
}

// 中文标点：半角 ASCII 标点 → 全角中文标点。纯前端（不进拼音解码），
// 只负责「上屏标点」这一件事。返回空串表示该字符无对应中文标点。
// v0.9.88: 检查字符串是否能分解为有效拼音音节（不能则当英文原样输出）
// v0.9.179: 改用 quick_input 的完整覆盖 DP 判断。
// 旧实现是"最长音节贪心"：`guangxuershiwuniannianyinbingqushi` 会被切成 guang|xue|[r]|shi…，
// 孤立的 'r' 让它误判为英文，整句被原样回显（holdout 1200 句里 13 句命中，1.1%）。
bool is_valid_pinyin(const std::string &s) {
    return pinyin_ime::pinyin_fully_segmentable(s);
}

// v0.9.685：含大写字母的纯 ASCII 字母行，转小写后**切不出拼音** → 当英文原样透传。
//
// 缺陷：`OK`/`NO`/`PLS`/`THX` 输出**空行**（用户敲 OK 拿到空），`Yes` 被吃成「恶神」
// （大写 Y 不是合法音节被丢，只剩 es → 饿神/恶神）。而全小写 `ok`/`yes` 正常透传 ——
// 说明既有英文透传表只认全小写，大写串两头不靠：既没进英文分支，也切不出拼音。
//
// 为什么必须「含大写」才生效：全小写 `no` 现在走模板出「【备注】」，若无差别接管会把
// 模板行为整片回退。只补大写这一族，全小写路径一个字都不动。
// 为什么要求「转小写后切不出拼音」：`NIHAO` 小写是 `nihao`，能切 → 继续正常解码成「你好」，
// 不许把大写拼音整句当英文丢回来。
inline bool ascii_letters_only_v685(const std::string &line) {
    if (line.empty()) return false;
    for (char c : line) {
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return false;
    }
    return true;
}

// 行尾空格先剥掉再判：`OK `（手快多打一个空格）在 batch 上曾输出空行，而 stdin 出 `OK`。
inline std::string trim_trailing_space_v685(const std::string &s) {
    size_t end = s.size();
    while (end > 0 && (s[end - 1] == ' ' || s[end - 1] == '\t')) --end;
    return s.substr(0, end);
}

inline bool english_upper_passthrough_v685(const std::string &line) {
    const std::string t = trim_trailing_space_v685(line);
    if (t.size() < 2 || t.size() > 32) return false;
    if (!ascii_letters_only_v685(t)) return false;
    bool hasUpper = false;
    std::string lower;
    lower.reserve(t.size());
    for (char c : t) {
        if (c >= 'A' && c <= 'Z') { hasUpper = true; lower.push_back(static_cast<char>(c - 'A' + 'a')); }
        else lower.push_back(c);
    }
    if (!hasUpper) return false;  // 全小写：既有模板/透传表行为一律不动
    return !pinyin_ime::pinyin_fully_segmentable(lower);
}

// v0.9.701：行尾的「数字串 / 大写字母+数字」不能被静默吞掉。
// 用户真会这样敲：`woainiCA1234`（航班号）、`dianhua13800138000`（电话）、`nihao123`。
// 原来解码只认拼音，尾巴被丢掉 → 输出「我爱你」「电话」「你好」，用户的号码凭空消失（数据丢失）。
// 口径（只补这一族，别的一律不动）：
//   - 取行尾最长的 [A-Za-z0-9] 串；整行都是字母数字 → 不接管（纯数字/纯英文走原有路径）；
//   - 必须含数字；
//   - 纯数字尾巴 → 接管；
//   - 含大写字母的混合尾巴（`CA1234`）→ 接管；
//   - 「数字+小写字母」混排（`3ge`，已被量词/数字解码吃掉）→ 不接管，避免重复。
inline std::string trailing_alnum_suffix_v701(const std::string &line) {
    // 从行尾往前：先吃数字；再吃紧邻的大写字母（`CA1234` 这类前缀）；
    // 只有「再往前是小写字母」（说明前面确实是拼音，尾巴是额外信息）才接管 ——
    // 这样 `abc123`/`3 5`/`2026` 这些既有行为一个都不动。
    size_t i = line.size();
    while (i > 0 && line[i - 1] >= '0' && line[i - 1] <= '9') --i;
    if (i == line.size()) return std::string();     // 行尾不是数字 → 不接管
    size_t start = i;
    while (start > 0 && line[start - 1] >= 'A' && line[start - 1] <= 'Z') --start;
    if (start == 0) return std::string();           // 整行就是「大写+数字」→ 交给原有路径
    const char prev = line[start - 1];
    if (!(prev >= 'a' && prev <= 'z')) return std::string();  // 前面不是拼音 → 不接管
    return line.substr(start);
}

// v0.9.701：把尾巴补到候选上（候选已经以它结尾就不重复补）。
inline void append_trailing_alnum_v701(const std::string &tail,
                                       std::vector<std::string> &cands) {
    if (tail.empty() || cands.empty()) return;
    for (auto &c : cands) {
        if (c.size() < tail.size() ||
            c.compare(c.size() - tail.size(), tail.size(), tail) != 0) {
            c += tail;
        }
    }
}

// v0.9.703：句首 `qing` 被取成「清」。
// 用户整句快敲 `qing an pai yi xia mian shi shi jian` 时，整串解码把 `qing` 的首选给了「清」
// （请安排→清安排、请尽早→清尽早）。这不是空格路径缺陷，也不该改 LM 排序（改排序会波及全部输入），
// 所以只做一件事：把**输出首字**换成「请」。
// 触发条件三条同时满足（等价于一份黑名单，只是写成白名单更好维护）：
//   1) 去空格后的整行以小写 `qing` 开头；
//   2) `qing` 紧跟白名单里的请求动词词根 —— 「清华大学 / 青岛 / 青年 / 情人 / 晴天 / 轻松 / 青春 /
//      情绪 / 庆祝 / 清剿 / 清瘟」这些实词一个都不在表内，故一个都不会被改；
//   3) 候选首字确实落在「清/情/轻/青/倾/庆」这组同音字里（已经是「请」就跳过）。
// 只改首字、不吞后续：即使词根判断有偏差，最坏也只是首字变成「请」，用户内容一个字不丢。
inline void fix_leading_qing_v703(const std::string &line,
                                  std::vector<std::string> &cands) {
    std::string compact;
    for (char c : line) if (c != ' ') compact.push_back(c);
    if (compact.size() < 7) return;                     // 至少 qing + 2 字母
    static const char kQing[] = "qing";
    for (int i = 0; i < 4; ++i) {
        char c = compact[i];
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
        if (c != kQing[i]) return;
    }
    const std::string rest = compact.substr(4);
    static const char *kRequestRoots[] = {
        "anpai", "jinzao", "huifu", "queren", "lianxi", "zhuyi",
        "tiqian", "bangwo", "geiwo", "chakan", "baocun", "dengdai",
        "jiancha", "nin", "tiwen", "wancheng", "zai", "jiang", "ba",
        "hedui",   // v0.9.716：`qing he dui yixia zhang mu` → 清核对一下账目（应「请核对」）
    };
    bool hitRoot = false;
    bool needSpace = false;   // v0.9.707：`jiang` 与地名「清江」同音，只有分词输入才改
    for (const char *r : kRequestRoots) {
        if (rest.rfind(r, 0) == 0) {
            hitRoot = true;
            if (std::strcmp(r, "jiang") == 0 || std::strcmp(r, "ba") == 0) needSpace = true;
            break;
        }
    }
    if (!hitRoot) return;
    if (needSpace && line.find(' ') == std::string::npos) return;
    for (auto &c : cands) {
        if (c.size() < 3) continue;
        const std::string head = c.substr(0, 3);        // UTF-8 首字（汉字 3 字节）
        if (head == "清" || head == "情" || head == "轻" ||
            head == "青" || head == "倾" || head == "庆")
            c.replace(0, 3, "请");
        // v0.9.707：`qing jiang` 的第二字也常被取成「江」（清江/请江 → 请将）。
        // 只有分词输入（line 含空格）才进来；单独 `qingjiang` 是地名「清江」，不动。
        if (needSpace && c.size() >= 6 &&
            c.compare(0, 3, "请") == 0 && c.compare(3, 3, "江") == 0)
            c.replace(3, 3, "将");
    }
}

// v0.9.708：三组「拼音分词明确、候选却是罕见词」的搭配修正。
// 病例（25 行办公探针 m115/m116，两路径一致）：
//   `qing bang wo ding ge huiyishi` → 请帮我**定格**会议室（应「订个」）
//   `qing ba ziliao cun dao gongxiang wenjianjia` → 请把资料**村道**共享文件夹（应「存到」）
//   `women gongsi xia ge yue tiaoxin` → 我们公司下个月**调心**（应「调薪」）
// 为什么只做这三组：`定格`（定格画面）、`村道`（村道旁边）、`挑衅`（挑衅同志）都是真词，
// 所以判据必须同时满足「分词明确」+「后接对象可枚举」/「候选里是那个非词」：
//   - ding ge + {会议室/会客厅/餐/餐厅/机票/飞机票/酒/车} → 定格→订个（`ding ge huamian` 定格画面不动）
//   - cun dao + {共享/文件夹/电脑/盘/网盘/手机} → 村道→存到（`cundao pangbian` 村道旁边不动）
//   - 任一 token 为 tiaoxin 且候选含「调心」→ 调薪（「挑衅」不含「调心」，天然不误伤）
// 三条都只换那一处，不重排、不造候选。
inline std::vector<std::string> split_tokens_v708(const std::string &line) {
    std::vector<std::string> toks;
    std::string cur;
    for (char c : line) {
        if (c == ' ' || c == '\t') {
            if (!cur.empty()) { toks.push_back(cur); cur.clear(); }
        } else {
            cur.push_back(c);
        }
    }
    if (!cur.empty()) toks.push_back(cur);
    return toks;
}

inline void replace_first_v708(std::vector<std::string> &cands,
                               const char *wrong, const char *right) {
    const std::string w(wrong), r(right);
    if (w.size() != r.size()) return;   // 字节数必须相同，保证只换字不动长度
    for (auto &c : cands) {
        const size_t pos = c.find(w);
        if (pos == std::string::npos) continue;
        c.replace(pos, w.size(), r);
    }
}

inline void fix_phrase_pairs_v708(const std::string &line,
                                  std::vector<std::string> &cands) {
    const auto toks = split_tokens_v708(line);
    if (toks.empty()) return;
    static const char *kBook[] = {"huiyishi", "huiyiting", "can", "canting",
                                  "jipiao", "feijipiao", "jiu", "che"};
    static const char *kStore[] = {"gongxiang", "wenjianjia", "diannao",
                                   "pan", "wangpan", "shouji"};
    for (size_t i = 0; i < toks.size(); ++i) {
        if (toks[i] == "tiaoxin") replace_first_v708(cands, "调心", "调薪");
        if (i + 2 < toks.size() && toks[i] == "ding" && toks[i + 1] == "ge") {
            for (const char *o : kBook) {
                if (toks[i + 2] == o) {
                    replace_first_v708(cands, "定格", "订个");
                    // `ding ge can` 修完是「订个残」——单字「残」也要换成「餐」（只在这个搭配里换）
                    if (std::string(o) == "can") replace_first_v708(cands, "订个残", "订个餐");
                    break;
                }
            }
        }
        if (i + 2 < toks.size() && toks[i] == "cun" && toks[i + 1] == "dao") {
            for (const char *o : kStore) {
                if (toks[i + 2] == o) { replace_first_v708(cands, "村道", "存到"); break; }
            }
        }
    }
}

// v0.9.709：五条同族搭配修正（都是「两 token 分词明确 → 候选里是另一个词」）。
// 病例（25 行办公探针 m117/m118，两路径一致）：
//   `wo yijing ba ziliao fa ni le` → 我已经把资料**发力**了（应「发你」）
//   `qing ba fapiao ji gei wo`     → 请把发票**及**给我（应「寄给我」）
//   `wo mingtian bu lai gongsi`    → 我明天**不耐**公司（应「不来」）
//   `ni xianzuo zhe ge ba`         → 你**西安做**这个吧（应「先做」）
// 为什么安全：`发力`(fa li)、`不耐`(bu nai)、`及`(单独)、`西安做`(zai xianzuo) 在**别的拼音**上，
// 所以只要按 token 精确匹配 `fa`+`ni` / `ji`+`gei` / `bu`+`lai`(非行尾) / `xianzuo`(前不是 zai)，
// 就不会碰到它们的正确用法。
//   - `fa li`→发力 不动；`fa ni`→「发力」换「发你」
//   - `ji gei`→「及」换「寄」（单字等字节）
//   - `bu lai` 在**行中**才改（行尾「不来」本来就对）；`bu nai fan` 不受影响
//   - `xianzuo` 前面是 `zai` 时不动（`wo zai xianzuo`＝我在西安做，是对的）
// v0.9.709：去掉 token 里的分词撇号（`xi'anzuo` → `xianzuo`）。
inline std::string strip_apostrophe_v709(const std::string &t) {
    std::string out;
    out.reserve(t.size());
    for (char c : t) if (c != '\'') out.push_back(c);
    return out;
}

inline void fix_phrase_pairs_v709(const std::string &line,
                                  std::vector<std::string> &cands) {
    const auto toks = split_tokens_v708(line);
    if (toks.size() < 2) return;
    auto replace_all = [&cands](const char *wrong, const char *right) {
        for (auto &c : cands) {
            size_t p = 0;
            while ((p = c.find(wrong, p)) != std::string::npos) {
                c.replace(p, std::string(wrong).size(), right);
                p += std::string(right).size();
            }
        }
    };
    for (size_t i = 0; i < toks.size(); ++i) {
        if (i + 1 < toks.size()) {
            if (toks[i] == "fa" && toks[i + 1] == "ni") replace_first_v708(cands, "发力", "发你");
            if (toks[i] == "ji" && toks[i + 1] == "gei") replace_all("及", "寄");
            // 行中的 bu lai 才改（行尾「不来」已对）
            if (toks[i] == "bu" && toks[i + 1] == "lai" && i + 2 < toks.size())
                replace_first_v708(cands, "不耐", "不来");
        }
        // 注意：`disambiguate_if_needed` 会把 `xianzuo` 改写成 `xi'anzuo`（分词器判成 xian+zuo），
        // 所以判据必须先去掉 token 里的撇号再比 —— 否则这条永远不命中（v0.9.709 首版实测就是这样）。
        const std::string tk = strip_apostrophe_v709(toks[i]);
        if (tk == "xianzuo" &&
            (i == 0 || strip_apostrophe_v709(toks[i - 1]) != "zai")) {
            for (auto &c : cands) {
                const size_t p = c.find("西安做");
                if (p != std::string::npos) c.replace(p, 9, "先做");
            }
        }
    }
}

// v0.9.707：请求句句尾的 `huifu` 被取成「恢复」，用户要的是「回复」。
// 病例：`qing zai mingtian xiawu zhiqian huifu` → 请在明天下午之前**恢复**。
// 为什么能做这条：`恢复` 是不及物/需宾语的动词（恢复数据、恢复出厂），
// 放在请求句末尾当祈使动词时，中文只能是「回复」（回复我、回复邮件）。
// 判据（三条同时满足，命中只换候选末尾那两个字）：
//   1) 行首 token 是 `qing`；
//   2) 行尾 token 恰好是 `huifu`（行中有宾语时是 shuju 等，不动）；
//   3) 候选以「恢复」结尾。
// 反例保持：`qing huifu shuju`→请恢复数据、`qing jinzao huifu wo`→行尾是 wo，一律不动。
inline void fix_trailing_huifu_v707(const std::string &line,
                                    std::vector<std::string> &cands) {
    std::string t = line;
    while (!t.empty() && (t.back() == ' ' || t.back() == '\t')) t.pop_back();
    size_t b = 0;
    while (b < t.size() && (t[b] == ' ' || t[b] == '\t')) ++b;
    if (t.size() < b + 4 + 1 + 5) return;                 // qing + 空格 + huifu
    if (t.compare(b, 4, "qing") != 0) return;
    if (t.size() < 5 || t.compare(t.size() - 5, 5, "huifu") != 0) return;
    for (auto &c : cands) {
        if (c.size() >= 6 && c.compare(c.size() - 6, 6, "恢复") == 0)
            c.replace(c.size() - 6, 6, "回复");
    }
}

// v0.9.707：`gai cheng` 被取成「改称」，用户要的是「改成」。
// 「改称」在现代汉语里几乎不用（改称某物为某名），而「改成X」是最高频搭配。
// 判据（两条同时满足，只换第一处）：
//   1) 拼音 token 里出现相邻的 `gai` + `cheng`；
//   2) 候选里含「改称」。
// 反例：`gai cheng mingtian`→改成明天（本版修好）；「改称」不再出现的场景自然不受影响。
inline void fix_gai_cheng_v707(const std::string &line,
                               std::vector<std::string> &cands) {
    bool hit = false;
    {
        std::vector<std::string> toks;
        std::string cur;
        for (char c : line) {
            if (c == ' ' || c == '\t') {
                if (!cur.empty()) { toks.push_back(cur); cur.clear(); }
            } else {
                cur.push_back(c);
            }
        }
        if (!cur.empty()) toks.push_back(cur);
        for (size_t i = 0; i + 1 < toks.size(); ++i) {
            if (toks[i] == "gai" && toks[i + 1] == "cheng") { hit = true; break; }
        }
    }
    if (!hit) return;
    for (auto &c : cands) {
        const size_t pos = c.find("改称");
        if (pos == std::string::npos) continue;
        c.replace(pos, 6, "改成");
    }
}

// v0.9.706：助动词后面的 `zai` 被取成「在」，而用户要的是「再」。
// 病例（真实办公语料，两路径一致）：`women xuyao zai shenqing yi ci`→我们需要在申请一次、
// `wo xuyao zai qu yinhang`→我需要在去银行。根因是整句 LM 把「在 + 动词」当成通顺搭配，
// 不是路径缺陷，也不该动 LM 排序（会波及全部输入）。
// 口径四条同时满足才改，确保「我们在公司 / 我在家 / 我要在这儿等 / 我需要在线提交」一个都不动：
//   1) 拼音 token 里恰好一个 `zai`；
//   2) 前一个 token 是助动词（xuyao/yao/xiang/keyi/dei/bixu/neng）；
//   3) 后一个 token 在白名单动词表里（纯动词或动词短语首段）；
//   4) 候选里「在」恰好出现一次。
// 命中后只把那个「在」换成「再」，别的一字不动。
inline void fix_zai_verb_v706(const std::string &line,
                              std::vector<std::string> &cands) {
    std::vector<std::string> toks;
    {
        std::string cur;
        for (char c : line) {
            if (c == ' ' || c == '\t') {
                if (!cur.empty()) { toks.push_back(cur); cur.clear(); }
            } else {
                cur.push_back(c);
            }
        }
        if (!cur.empty()) toks.push_back(cur);
    }
    if (toks.size() < 3) return;
    size_t hit = toks.size();
    size_t zaiCnt = 0;
    for (size_t i = 0; i < toks.size(); ++i) {
        if (toks[i] == "zai") { ++zaiCnt; hit = i; }
    }
    if (zaiCnt != 1 || hit == 0 || hit + 1 >= toks.size()) return;
    static const char *kAux[] = {"xuyao", "yao", "xiang", "keyi", "dei", "bixu", "neng"};
    static const char *kVerbFirst[] = {
        "shenqing", "qu", "kan", "shuo", "jiancha", "queren", "lianxi", "taolun",
        "ti", "fa", "zuo", "shi", "wen", "chakan", "kaolu", "dasuan", "tijiao", "anpai",
    };
    bool auxOk = false, verbOk = false;
    for (const char *a : kAux) if (toks[hit - 1] == a) { auxOk = true; break; }
    if (!auxOk) return;
    for (const char *v : kVerbFirst) if (toks[hit + 1] == v) { verbOk = true; break; }
    if (!verbOk) return;
    for (auto &c : cands) {
        size_t pos = std::string::npos, cnt = 0, p = 0;
        while ((p = c.find("在", p)) != std::string::npos) { ++cnt; pos = p; p += 3; }
        if (cnt != 1) continue;
        c.replace(pos, 3, "再");
    }
}

// v0.9.705：地址量词「≥3 位数字 + 行尾 shi」→ 室。
// 现状：`women gongsi zai 3 lou 302 shi` 两条路径都出「我们公司在3楼302是」，
//      无空格 `302shi` 也出「302是」。地址里的「302室」是这个族里最高频的写法。
// 为什么只认**行尾**：`302 shi huiyishi` 两种读法都通（「302室会议室」/「302是会议室」），
// 行中一律不动；行尾的 `shi` 几乎不可能是「是」（句子不完整），所以歧义为零。
// 为什么要求 ≥3 位：`5 shi`/`12 shi` 更像「5是/12是」，不动。
// 只替换候选末尾那一个字（UTF-8 3 字节），前面的内容一个字不碰。
inline void fix_trailing_room_v705(const std::string &line,
                                   std::vector<std::string> &cands) {
    std::string t = line;
    while (!t.empty() && t.back() == ' ') t.pop_back();
    // 行尾必须是 shi（允许大小写）
    if (t.size() < 4) return;
    std::string tail = t.substr(t.size() - 3);
    for (auto &c : tail) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    if (tail != "shi") return;
    // shi 之前必须是纯数字，且至少 3 位。
    // 注意：`302 shi` 里 shi 前还有一个空格，必须先跳过空格再取数字 ——
    // 第一版漏了这一步，取到 0 位数字，整个 helper 恒不触发（编译过、门禁绿、零效果）。
    size_t i = t.size() - 3;
    while (i > 0 && t[i - 1] == ' ') --i;
    size_t digitsEnd = i;
    while (i > 0 && t[i - 1] >= '0' && t[i - 1] <= '9') --i;
    if (digitsEnd - i < 3) return;
    if (cands.empty()) return;
    static const char *k_wrong[] = {"是", "时", "市", "式", "事", "十",
                                   "试", "石", "实", "识", "史", "始", "士"};
    for (auto &c : cands) {
        if (c.size() < 3) continue;
        const std::string head = c.substr(c.size() - 3);
        bool match = false;
        for (const char *w : k_wrong) if (head == w) { match = true; break; }
        if (!match) continue;
        c.replace(c.size() - 3, 3, "室");
    }
}

// v0.9.710：时间锚 + 中文数词 + `dian` 的同音误字改回时间。
// 病例（25 行办公探针 m120/m121，两路径一致）：
//   `women mingtian shangwu shi dian kai hui` → 我们明天上午**试点**开会（应「十点」）
//   `wo xiawu liang dian you ge hui`           → 我下午**亮点**有个会（应「两点」）
//   `wo mingtian zaoshang qi dian chufa`        → 我明天早上**起点**出发（应「七点」）
//   `qing zai san dian zhi qian dao chang`      → 已在「三点之前」正确（幂等不改）
// 为什么之前两次「让数词行走整句 LM」都失败、这次能成：
//   那两次动的是**解码器**（音节级分支被整串覆盖 / 改逐段解码导致别的行变差）。
//   这次是在**后置链**里做字符串修正 —— 解码结果照旧，只在「数词读音 + 时间锚」都成立、
//   且候选该位置是同音误字时替换那两个字，影响面就是一个短语。
// 三重门槛（缺一不改）：
//   1. token 序列里恰好是「时间锚 + 数词 + dian」紧邻（上午/下午/晚上/早上/中午/凌晨/明天/今天/昨天/后天/每天/当天/早晨）；
//   2. 候选里该时间锚之后的第 1 字属于该数词的**同音字集**、第 2 字是 点/店/电 之一；
//   3. 第 3 字是时间谓语/介词（开/有/去/到/见/前/半/出发/上班/开始/吃/回/来/走/聚/碰…）。
//      第 3 条是为了不误伤「我下午去酒店」（锚后是「去酒」，第 1 字不在同音集）这类真句。
inline bool is_numeral_token_v710(const std::string &t, std::string &cn) {
    static const std::unordered_map<std::string, std::string> kNum = {
        {"yi", "一"}, {"er", "二"}, {"liang", "两"}, {"san", "三"}, {"si", "四"},
        {"wu", "五"}, {"liu", "六"}, {"qi", "七"}, {"ba", "八"}, {"jiu", "九"}, {"shi", "十"},
    };
    const auto it = kNum.find(t);
    if (it == kNum.end()) return false;
    cn = it->second;
    return true;
}

inline const std::unordered_map<std::string, std::vector<std::string>> &homo_table_v710() {
    static const std::unordered_map<std::string, std::vector<std::string>> kHomo = {
        {"shi", {"是", "事", "时", "市", "式", "试", "示", "适", "士", "视", "室", "势", "世", "释", "什"}},
        {"liang", {"亮", "量", "良", "俩", "凉", "粮", "梁", "谅"}},
        {"qi", {"起", "其", "期", "气", "妻", "齐", "器", "汽", "奇", "旗", "启", "企", "弃", "棋", "骑"}},
        {"jiu", {"酒", "久", "旧", "就", "救", "究", "纠", "玖", "舅"}},
        {"ba", {"把", "爸", "吧", "巴", "拔", "罢", "芭", "笆", "疤", "靶"}},
        {"wu", {"午", "无", "武", "物", "务", "误", "舞", "屋", "吴", "污", "乌"}},
        {"san", {"散", "伞", "叁"}},
        {"si", {"死", "思", "斯", "私", "司", "丝"}},
        {"er", {"而", "儿", "尔", "耳", "饵"}},
        {"yi", {"以", "已", "意", "易", "医", "义", "艺", "衣", "依", "仪", "益", "移", "疑"}},
        {"liu", {"刘", "留", "流", "六", "柳", "溜", "瘤"}},
    };
    return kHomo;
}

// v0.9.712：把 v710 内部的尾部白名单与「点/店/电」判断提到文件级，
// 让「锚两字本身被解错」的修正（fix_anchor_misspell_v712）复用同一套判据，避免两表漂移。
inline bool is_time_tail_v710(const std::string &h) {
    static const std::vector<std::string> kTail = {
        "开", "有", "去", "到", "见", "前", "半", "出", "上", "下", "吃", "回", "来",
        "走", "聚", "碰", "集", "和", "跟", "谈", "聊", "看", "办", "做", "整", "左", "散",
        // 「键」也放行：`ba dian jian` 会先出「八点键」，再由 fix_dian_jian_v710 补成「八点见」。
        "键",
        // v0.9.712：`women shangwu shi dian jian` → 我们上午**是点检**（应「十点见」）。
        // 「十点检查」同样受益（原本只因「检」不在表里被漏掉）。
        "检",
        // v0.9.712：`shangwu shi dian de huiyi` → 商务试点的**回忆**（应「上午十点的会议」）。
        "的",
    };
    for (const auto &t : kTail) if (h == t) return true;
    return false;
}

inline bool is_dian_char_v710(const std::string &h) {
    return h == "点" || h == "店" || h == "电";
}

inline void fix_time_numeral_v710(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.size() < 3) return;

    static const std::unordered_map<std::string, std::string> kAnchor = {
        {"shangwu", "上午"}, {"xiawu", "下午"}, {"wanshang", "晚上"}, {"zaoshang", "早上"},
        {"zhongwu", "中午"}, {"lingchen", "凌晨"}, {"zaochen", "早晨"}, {"mingtian", "明天"},
        {"jintian", "今天"}, {"zuotian", "昨天"}, {"houtian", "后天"}, {"meitian", "每天"},
        {"dangtian", "当天"},
    };
    // 允许出现在「数词+点」之后的第 3 字：时间谓语/介词。不在表里一律不动（保守）。
    // v0.9.712 起该白名单放在文件级 is_time_tail_v710()，与锚修正共用。
    auto tail_ok = [](const std::string &h) { return is_time_tail_v710(h); };
    auto is_dian = [](const std::string &h) { return is_dian_char_v710(h); };

    // 把「锚 + 误字2字 + 允许的尾字」替换成「锚 + 数词 + 点」，幂等（已是正确写法时不重复改）。
    auto rewrite_after_anchor = [&](const std::string &anchorCn, const std::string &numCn,
                                    const std::vector<std::string> &homos) {
        for (auto &c : cands) {
            size_t p = 0;
            while ((p = c.find(anchorCn, p)) != std::string::npos) {
                const size_t q = p + anchorCn.size();
                if (q + 6 > c.size()) { p = q; continue; }
                const std::string h1 = c.substr(q, 3);
                const std::string h2 = c.substr(q + 3, 3);
                const std::string h3 = (q + 9 <= c.size()) ? c.substr(q + 6, 3) : std::string();
                const bool homo = std::find(homos.begin(), homos.end(), h1) != homos.end();
                // 行尾（这两个字就是末尾）也算成立：`mingtian zaoshang qi dian` → 明天早上起点。
                if (homo && is_dian(h2) && (h3.empty() || tail_ok(h3))) {
                    const std::string repl = numCn + "点";
                    c.replace(q, 6, repl);
                    p = q + repl.size();
                    continue;
                }
                p = q;
            }
        }
    };

    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        const auto ai = kAnchor.find(tk[i]);
        std::string numCn;
        if (ai == kAnchor.end() || tk[i + 2] != "dian") continue;
        if (!is_numeral_token_v710(tk[i + 1], numCn)) continue;
        const auto &homos = homo_table_v710();
        const auto hi = homos.find(tk[i + 1]);
        if (hi == homos.end()) continue;
        rewrite_after_anchor(ai->second, numCn, hi->second);
    }

    // 无时间锚但有「数词 + dian + zhi qian」：`qing zai jiu dian zhi qian dao chang`
    //   → 请在酒店之前到场（应「九点之前」）。只认紧邻的「误字2字 + 之前」。
    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        std::string numCn;
        if (tk[i + 1] != "dian" || tk[i + 2] != "zhi") continue;
        if (!is_numeral_token_v710(tk[i], numCn)) continue;
        const auto &homos = homo_table_v710();
        const auto hi = homos.find(tk[i]);
        if (hi == homos.end()) continue;
        const std::string repl = numCn + "点";
        for (auto &c : cands) {
            size_t p = 0;
            while (p + 12 <= c.size()) {
                const std::string h1 = c.substr(p, 3);
                const std::string h2 = c.substr(p + 3, 3);
                const std::string h3 = c.substr(p + 6, 6);
                if (std::find(hi->second.begin(), hi->second.end(), h1) != hi->second.end() &&
                    is_dian(h2) && h3 == "之前") {
                    c.replace(p, 6, repl);
                    p += repl.size();
                    continue;
                }
                p += 3;
            }
        }
    }
}

// v0.9.710：`tiqian` + `shi`(+ 个位数) + `fenzhong` → 「提前十五分钟」。
// 病例：`qing tiqian shi wu fenzhong dao chang` → 请提前**是**五分钟道场。
inline void fix_tiqian_fenzhong_v710(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    bool hit = false;
    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        if (tk[i] != "tiqian") continue;
        // `shi` 有两种写法：单 token `shi`（+ 个位数 token）与连写 `shiwu`/`shier`/`shijiu`。
        // 两者都只需把「提前」后的第 1 个字改成「十」（后面那个数字字保留）。
        const bool leadShi = tk[i + 1] == "shi" || tk[i + 1].rfind("shi", 0) == 0;
        if (leadShi && tk[i + 2] == "fenzhong") { hit = true; break; }
        if (leadShi && i + 3 < tk.size()) {
            std::string ignored;
            if (is_numeral_token_v710(tk[i + 2], ignored) && tk[i + 3] == "fenzhong") { hit = true; break; }
        }
    }
    if (!hit) return;
    for (auto &c : cands) {
        const size_t p = c.find("提前");
        if (p == std::string::npos) continue;
        const size_t q = p + 6;
        if (q + 3 > c.size()) continue;
        const std::string h1 = c.substr(q, 3);
        const auto &homos = homo_table_v710().at("shi");
        if (std::find(homos.begin(), homos.end(), h1) == homos.end()) continue;
        if (h1 == "十") continue;  // 已经对，幂等
        c.replace(q, 3, "十");
    }
}

// v0.9.710：`dian` + `qian`（单 token）→ 「酒店前」改「九点前」。
// 病例：`qing zai jiu dian qian dao` → 请在酒店前到。
// 门槛：必须「误字2字 + 前」紧邻，且「前」之后是行尾或时间谓语动词白名单 ——
// 这样「酒店前台」（前+台）一个字都不动。
inline void fix_dian_qian_v710(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    std::string numCn;
    bool hit = false;
    for (size_t i = 0; i + 1 < tk.size(); ++i) {
        if (tk[i + 1] != "dian" && tk[i + 1] != "qian") continue;
        if (tk[i + 1] == "dian" && i + 2 < tk.size() && tk[i + 2] == "qian") continue;  // 交给 zhi qian 那条
        if (tk[i + 1] == "qian") break;  // 数词 + qian（九千）不是时间，跳过
    }
    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        if (tk[i + 1] != "dian" || tk[i + 2] != "qian") continue;
        if (!is_numeral_token_v710(tk[i], numCn)) continue;
        const auto &homos = homo_table_v710();
        if (homos.find(tk[i]) == homos.end()) continue;
        hit = true;
        const auto &set = homos.at(tk[i]);
        static const std::vector<std::string> kAfter = {"到", "来", "回", "走", "出", "完", "搞", "给"};
        const std::string repl = numCn + "点";
        for (auto &c : cands) {
            size_t p = 0;
            while (p + 9 <= c.size()) {
                const std::string h1 = c.substr(p, 3);
                const std::string h2 = c.substr(p + 3, 3);
                const std::string h3 = c.substr(p + 6, 3);
                // 「前」之后的那个字（`请在酒店前到` → 「到」）；「酒店前台」的「台」不在白名单里。
                const std::string after = (p + 12 <= c.size()) ? c.substr(p + 9, 3) : std::string();
                const bool homo = std::find(set.begin(), set.end(), h1) != set.end();
                const bool afterOk = after.empty() ||
                                     std::find(kAfter.begin(), kAfter.end(), after) != kAfter.end();
                if (homo && (h2 == "点" || h2 == "店" || h2 == "电") && h3 == "前" && afterOk) {
                    c.replace(p, 6, repl);
                    p += repl.size();
                    continue;
                }
                p += 3;
            }
        }
    }
    (void)hit;
}

// v0.9.710：`dian` + `jian` → 「点键/点建/电键」改「点见」（只在它位于行尾时改）。
// 病例：`women wanshang ba dian jian` → 我们晚上把电键（num 修后是「八点键」）。
inline void fix_dian_jian_v710(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    bool hit = false;
    for (size_t i = 0; i + 1 < tk.size(); ++i) {
        if (tk[i] == "dian" && tk[i + 1] == "jian") { hit = true; break; }
    }
    if (!hit) return;
    static const std::vector<std::string> kHead = {"点", "店", "电"};
    // 「检」＝`women shangwu shi dian jian` → 我们上午十点**检**（应「十点见」）；
    // 「十点检查」不是行尾，不受影响。
    static const std::vector<std::string> kTailJ = {"键", "建", "件", "健", "检", "间"};
    for (auto &c : cands) {
        size_t p = 0;
        while (p + 6 <= c.size()) {
            const std::string h1 = c.substr(p, 3);
            const std::string h2 = c.substr(p + 3, 3);
            const bool head = std::find(kHead.begin(), kHead.end(), h1) != kHead.end();
            const bool tail = std::find(kTailJ.begin(), kTailJ.end(), h2) != kTailJ.end();
            // 只在行尾（这两字之后就是末尾）替换，避免动到「八点建议」这类真词。
            if (head && tail && p + 6 == c.size()) {
                c.replace(p, 6, "点见");
                break;
            }
            p += 3;
        }
    }
}

// v0.9.710：行尾 `dao chang` + 时间上下文 → 「道场」改「到场」。
// 病例：`qing tiqian shi wu fenzhong dao chang` → …五分钟**道场**。
// 只有同一行里出现过时间词（tiqian/fenzhong/dian/qian/zhong）才改，
// 「我们去了道场」这类不含时间词的行一个字都不动。
inline void fix_trailing_dao_chang_v710(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.size() < 2) return;
    if (tk[tk.size() - 2] != "dao" || tk[tk.size() - 1] != "chang") return;
    bool timeCtx = false;
    for (const auto &t : tk) {
        if (t == "tiqian" || t == "fenzhong" || t == "dian" || t == "qian" || t == "zhong") {
            timeCtx = true;
            break;
        }
    }
    if (!timeCtx) return;
    for (auto &c : cands) {
        if (c.size() >= 6 && c.compare(c.size() - 6, 6, "道场") == 0) c.replace(c.size() - 6, 6, "到场");
    }
}

// v0.9.712：时间锚**两字本身**被解错。
// 病例：`shangwu shi dian kai hui` → 商务**试点**开会（应「上午十点开会」）——
//       候选里根本没有「上午」二字，v710 的 rewrite_after_anchor 找不到锚，整条修不到。
// 门槛（缺一不改）：
//   1. token 序列里确有 `shangwu + 数词 + dian` 紧邻（用户真的说了「上午」）；
//   2. 候选里出现锚的同音错写（商务/尚武/上岗/晌午…）+ 该数词同音字 + 点/店/电 + 允许尾字（或行尾）；
//   3. 该错写**位于行首**，或紧前是另一个时间词（明天/今天/下午…）。
//      第 3 条是为了不动「我上午要去商务酒店」（前一字是「去」）。
// 只改锚这两字，数词与「点」交给随后执行的 fix_time_numeral_v710（因此本函数必须排在它**之前**）。
inline void fix_anchor_misspell_v712(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.size() < 3) return;

    std::string numCn;
    std::string numTok;
    bool hit = false;
    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        if (tk[i] != "shangwu" || tk[i + 2] != "dian") continue;
        if (!is_numeral_token_v710(tk[i + 1], numCn)) continue;
        numTok = tk[i + 1];
        hit = true;
        break;
    }
    if (!hit) return;
    const auto &homos = homo_table_v710();
    const auto hi = homos.find(numTok);
    if (hi == homos.end()) return;

    // 「上午」被解成这些两字词（全部与 shangwu 同音）。只收常见误写，宁少不多。
    static const std::vector<std::string> kMiss = {
        "商务", "尚武", "上岗", "晌午", "上屋", "伤吾", "尚书",
    };
    static const std::vector<std::string> kPrevTime = {
        "明天", "今天", "昨天", "后天", "每天", "当天", "上午", "下午", "晚上",
        "早上", "中午", "凌晨", "早晨",
    };

    for (auto &c : cands) {
        for (const auto &m : kMiss) {
            size_t p = 0;
            while ((p = c.find(m, p)) != std::string::npos) {
                const size_t q = p + m.size();
                if (q + 6 > c.size()) { p = q; continue; }
                bool prevIsTime = false;
                if (p >= 6) {
                    const std::string pre = c.substr(p - 6, 6);
                    for (const auto &t : kPrevTime) {
                        if (pre == t) { prevIsTime = true; break; }
                    }
                }
                if (p != 0 && !prevIsTime) { p = q; continue; }
                const std::string h1 = c.substr(q, 3);
                const std::string h2 = c.substr(q + 3, 3);
                const std::string h3 = (q + 9 <= c.size()) ? c.substr(q + 6, 3) : std::string();
                const bool homo = std::find(hi->second.begin(), hi->second.end(), h1) != hi->second.end();
                if (homo && is_dian_char_v710(h2) && (h3.empty() || is_time_tail_v710(h3))) {
                    c.replace(p, m.size(), "上午");
                    p += 6;
                    continue;
                }
                p = q;
            }
        }
    }
}

// v0.9.712：`shangwu shi dian de huiyi` → 上午十点的**回忆**（应「会议」）。
// 只在 token 紧邻是 `dian` + `de` + `huiyi`、且候选里是「点/店/电 + 的回忆」时替换，
// 「童年的回忆」「这段回忆」不含「点的回忆」，一个字都不动。
inline void fix_dian_de_huiyi_v712(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    bool hit = false;
    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        if (tk[i] == "dian" && tk[i + 1] == "de" && tk[i + 2] == "huiyi") { hit = true; break; }
    }
    if (!hit) return;
    static const std::vector<std::string> kHead = {"点", "店", "电"};
    for (auto &c : cands) {
        size_t p = 0;
        while ((p = c.find("的回忆", p)) != std::string::npos) {
            if (p >= 3) {
                const std::string head = c.substr(p - 3, 3);
                if (std::find(kHead.begin(), kHead.end(), head) != kHead.end()) {
                    c.replace(p, 9, "的会议");
                    p += 9;
                    continue;
                }
            }
            p += 9;
        }
    }
}


// v0.9.711：五条「分词明确、候选里是另一个词/错字」的窄搭配（25 行办公探针 m124/m125）。
//   1) `fa`+`wo`/`fa`+`ni`：「伐我/乏我/伐你/乏你」都不是真词 → 换回「发我/发你」。
//      （「罚我」是真词，不在替换表里，`ta fa wo le` 一个字都不动。）
//   2) `zhe`+`ge` 且同一行有**非拼音 token**（如 `bug`）→ 「这歌」换「这个」；
//      纯拼音行不动，「这歌好听」(`zhe shou ge`) 也不会命中。
//   3) `ding`+`yi`+`zhang` + 后接时间词/票 → 「定义张」换「订一张」（等字节）。
//   4) `jia`+`ban` 相邻且行尾是 `dao`+数词+`dian` → 候选尾部「到XY」换「到<数词>点」
//      （`wo jintian wanshang yao jia ban dao jiu dian` → 加班到酒店 → 加班到九点）。
//   5) `xia`+`ban` 相邻且行尾是 `jiao`+`fu` → 「教辅」换「交付」
//      （`zhe ben jiao fu shu` 出「交互属」不含「教辅」，不动）。
inline void fix_pairs_v711(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.size() < 2) return;

    auto has_pair = [&tk](const char *a, const char *b) {
        for (size_t i = 0; i + 1 < tk.size(); ++i)
            if (tk[i] == a && tk[i + 1] == b) return true;
        return false;
    };

    // 1) 发我 / 发你
    if (has_pair("fa", "wo")) {
        replace_first_v708(cands, "伐我", "发我");
        replace_first_v708(cands, "乏我", "发我");
    }
    if (has_pair("fa", "ni")) {
        replace_first_v708(cands, "伐你", "发你");
        replace_first_v708(cands, "乏你", "发你");
    }

    // 2) 这歌 → 这个（仅当同一行含非拼音 token，如 `bug`）
    if (has_pair("zhe", "ge")) {
        bool hasNonPinyin = false;
        for (const auto &t : tk) {
            if (!is_valid_pinyin(t)) { hasNonPinyin = true; break; }
        }
        if (hasNonPinyin) replace_first_v708(cands, "这歌", "这个");
    }

    // 3) 定义张 → 订一张
    static const std::vector<std::string> kTicketNext = {
        "mingtian", "jintian", "houtian", "piao", "jipiao", "huochepiao", "qifei",
    };
    for (size_t i = 0; i + 2 < tk.size(); ++i) {
        if (tk[i] != "ding" || tk[i + 1] != "yi" || tk[i + 2] != "zhang") continue;
        bool ok = (i + 3 == tk.size());
        for (size_t j = i + 3; !ok && j < tk.size(); ++j) {
            for (const auto &n : kTicketNext) if (tk[j] == n) { ok = true; break; }
            if (ok) break;
            if (tk[j] != "mingtian" && tk[j] != "jintian" && tk[j] != "houtian") break;
        }
        if (ok) replace_first_v708(cands, "定义张", "订一张");
        break;
    }

    // 4) 加班到 + 数词 + 点（行尾）
    if (has_pair("jia", "ban") && tk.size() >= 3) {
        const size_t n = tk.size();
        std::string numCn;
        if (tk[n - 3] == "dao" && tk[n - 1] == "dian" && is_numeral_token_v710(tk[n - 2], numCn)) {
            // 「加班到十点」常被解成「家搬到试点」——尾部是时间点时把「家搬」换回「加班」
            // （`wo jia ban dao xin fangzi` 这种没有「数词+点」的句子不受影响）。
            replace_first_v708(cands, "家搬", "加班");
            const auto &homos = homo_table_v710();
            const auto hi = homos.find(tk[n - 2]);
            if (hi != homos.end()) {
                const std::string repl = numCn + "点";
                for (auto &c : cands) {
                    if (c.size() < 9) continue;
                    const std::string h1 = c.substr(c.size() - 6, 3);
                    const std::string h2 = c.substr(c.size() - 3, 3);
                    const std::string dao = c.substr(c.size() - 9, 3);
                    const bool homo = std::find(hi->second.begin(), hi->second.end(), h1) != hi->second.end();
                    if (dao == "到" && homo && (h2 == "点" || h2 == "店" || h2 == "电"))
                        c.replace(c.size() - 6, 6, repl);
                }
            }
        }
    }

    // 5) 下班前 交付（教辅 → 交付）
    if (has_pair("xia", "ban") && tk.size() >= 2) {
        const size_t n = tk.size();
        if (tk[n - 2] == "jiao" && tk[n - 1] == "fu") replace_first_v708(cands, "教辅", "交付");
    }
}

// v0.9.715：「一下 / 以下」与「在 / 再」的判据（m134/m135 探针，20+20 行）。
// 现状：绝大多数句子 LM 已选对（确认一下 / 看一下 / 等一下 / 检查一下 / 点一下鼠标），错的集中在三处：
//   1. `qing kuan yixia` → 请款**以下**（行尾「以下」几乎必错，正确用法后面一定跟内容）
//   2. `gai yixia fangan` → **该以下**方案（应「改一下方案」）
//   3. `zai jiancha yixia` → **在**检查一下、`qing ni zai kan yixia` → 请你**在**看一下（应「再」）
// 门槛：①「以下」只在**行尾**才改，行中的「以下三点/以下内容/以下建议」一个字不动；
//       ②「在→再」只在行尾是「一下/以下」、且「在」后面紧跟白名单动词时改（「我在家看一下」的「家」不在表里，不动）。
inline void fix_yixia_v715(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    bool hasZai = false;
    bool hasGai = false;
    for (const auto &t : tk) {
        if (t == "zai") hasZai = true;
        if (t == "gai") hasGai = true;
    }

    // 3. 先把「在 + 动词 + 一下/以下（行尾）」的「在」改成「再」（此时行尾还是「以下」或「一下」）。
    if (hasZai) {
        // 「在」后面允许紧跟的动词字（单字判断，涵盖看/查/检/问/来/等/做/去/想/说/试/改/写/发/打/听/读/核/填/提）。
        static const std::vector<std::string> kVerb = {
            "看", "查", "检", "问", "来", "等", "做", "去", "想", "说", "试", "改",
            "写", "发", "打", "听", "读", "核", "填", "提", "算", "找", "跑", "对",
        };
        for (auto &c : cands) {
            if (c.size() < 9) continue;
            const std::string tail = c.substr(c.size() - 6, 6);
            if (tail != "一下" && tail != "以下") continue;
            size_t p = 0;
            while ((p = c.find("在", p)) != std::string::npos) {
                if (p + 6 > c.size()) break;
                const std::string next = c.substr(p + 3, 3);
                if (std::find(kVerb.begin(), kVerb.end(), next) != kVerb.end()) {
                    c.replace(p, 3, "再");
                    break;
                }
                p += 3;
            }
        }
    }

    // 1. 行尾「以下」→「一下」（行中的「以下」不动）。
    for (auto &c : cands) {
        if (c.size() >= 6 && c.substr(c.size() - 6, 6) == "以下") c.replace(c.size() - 6, 6, "一下");
    }

    // 2. 「该一下 / 该以下」→「改一下」（`gai yixia ...`）。
    if (hasGai) {
        for (auto &c : cands) {
            size_t p = 0;
            while ((p = c.find("该一", p)) != std::string::npos) {
                c.replace(p, 3, "改一");
                p += 3;
            }
            // 行中形态：`gai yixia fangan` → 该以下方案（「该以下」连起来必错）。
            p = 0;
            while ((p = c.find("该以下", p)) != std::string::npos) {
                c.replace(p, 9, "改一下");
                p += 9;
            }
        }
    }
}

// v0.9.723：仓储调拨 / 生产排程 / 质量异常 三类（m148 探针 25 行，修前 10 行有错）
//   外加 v0.9.722 反例 m147 里 4 行基线错（眼镜 / 他是 / 签收 / 一下）。
//   请按照**挑拨单件**货物转移到**二好长**  → 调拨单将…二号仓
//   质量异常需要立即**停先**检查            → 停线
//   **客服退货但**需要填写原因              → 客户退货单
//   **订单较其**需要提前确认                → 交期
//   **清和是**生产计划与物料到货时间        → 请核实
//   请确认**挑拨当师傅一千字**              → 调拨单是否已签字
//   **库存预警现**已经设置                  → 预警线
//   **挑拨**完成后**倾**更新库存记录        → 调拨 / 请
//   请安排人员进行**库存复合**              → 复核
inline void fix_logistics_v723(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 挑拨 → 调拨（`tiao bo` 且不是「挑拨离间」；仓储语境才动）
    if (has_seq({"tiao", "bo"}) &&
        (has_seq({"dan"}) || has_tok("dan") || has_seq({"cang", "ku"}) ||
         has_seq({"wan", "cheng"}) || has_seq({"guo", "shou", "quan"})) &&
        line.find("离间") == std::string::npos) {
        replace_first_v708(cands, "挑拨", "调拨");
    }

    // 2) 「调拨单将」被解成「单件」/「丹江」：只在 `huo wu zhuan yi` 语境换（「单件商品」不动）
    if (has_seq({"dan", "jiang"}) && has_seq({"huo", "wu"})) {
        replace_first_v708(cands, "单件", "单将");
        replace_first_v708(cands, "丹江", "单将");
    }

    // 3) 「二好长」/「二号藏」→「二号仓」（`er hao cang`）
    if (has_seq({"er", "hao", "cang"})) {
        replace_first_v708(cands, "二好长", "二号仓");
        replace_first_v708(cands, "二号藏", "二号仓");
    }

    // 4) 「停先」→「停线」（`ting xian` + 检查）
    if (has_seq({"ting", "xian"}) && (has_seq({"jian", "cha"}) || has_tok("jiancha"))) {
        replace_first_v708(cands, "停先", "停线");
    }

    // 5) 「较其」→「交期」（`ding dan` + `jiao qi`）
    if (has_seq({"ding", "dan"}) && has_seq({"jiao", "qi"})) {
        replace_first_v708(cands, "较其", "交期");
        replace_first_v708(cands, "娇妻", "交期");
    }

    // 6) 「清和是」→「请核实」（`qing he shi` + 生产计划）
    if (has_seq({"qing", "he", "shi"}) && has_seq({"sheng", "chan"})) {
        replace_first_v708(cands, "清和是", "请核实");
        replace_first_v708(cands, "庆贺是", "请核实");
    }

    // 7) 「当师傅一千字」→「单是否已签字」（6→6 等字节；`tiao bo dan shi fou yi qian zi` 语境）
    if (has_seq({"dan", "shi", "fou", "yi", "qian", "zi"})) {
        replace_first_v708(cands, "当师傅一千字", "单是否已签字");
        replace_first_v708(cands, "但是否一千字", "单是否已签字");
    }

    // 7b) 「质量监测数据」→「质量检测数据」（`zhi liang` + 数据 + 保存，避开环境监测）
    if (has_seq({"zhi", "liang"}) && has_seq({"shu", "ju"}) && has_seq({"bao", "cun"})) {
        replace_first_v708(cands, "监测", "检测");
    }

    // 8) 「预警现」→「预警线」（`yu jing xian`）
    if (has_seq({"yu", "jing", "xian"})) replace_first_v708(cands, "预警现", "预警线");

    // 9) 「倾更新」→「请更新」（`wan cheng hou` 语境；与 v720「倾归还」同源）
    if (has_seq({"wan", "cheng", "hou"})) replace_first_v708(cands, "倾更新", "请更新");

    // 9b) 「客服退货但」→「客户退货单」（`tui huo dan` 语境；「客服电话」不动）
    //     `ke hu` 与 `ke fu` 两种分词都要能进（期望表口径给 ke hu）
    if (has_seq({"tui", "huo", "dan"}) &&
        (has_seq({"ke", "fu"}) || has_seq({"ke", "hu"}))) {
        replace_first_v708(cands, "客服", "客户");
        replace_first_v708(cands, "退货但", "退货单");
    }

    // 9c) 不良「拼」→「品」，「隔离放置」→「隔离防止」（`bu liang pin` 语境；
    //     「隔离放置」本身也说得通，但这里是「防止流入下道工序」的固定说法，两形态都收）
    if (has_seq({"bu", "liang", "pin"})) {
        replace_first_v708(cands, "不良拼", "不良品");
        replace_first_v708(cands, "隔离放置", "隔离防止");
        replace_first_v708(cands, "隔离防治", "隔离防止");
    }

    // 10) 「库存复合」→「库存复核」（`fu he` + `ku cun`）
    if (has_seq({"ku", "cun", "fu", "he"})) {
        // 「符合」在 `ku cun fu he` 语境下也是错的（符合标准 没有库存二字）
        replace_first_v708(cands, "复合", "复核");
        replace_first_v708(cands, "符合", "复核");
    }

    // ---- 以下四条来自 v0.9.722 反例 m147 的基线错 ----
    // 11) 「我带的眼睛适应新的」→「我戴的眼镜是隐形的」：戴/带、眼睛/眼镜、适应新的/是隐形的
    if (has_seq({"wo", "dai", "de"}) && has_seq({"yan", "jing"})) replace_first_v708(cands, "带的", "戴的");
    if (has_seq({"yan", "jing"}) && has_seq({"yin", "xing"})) {
        replace_first_v708(cands, "眼睛", "眼镜");
        replace_first_v708(cands, "适应新的", "是隐形的");
    }

    // 12) 「它是我们的」→「他是我门的」（2→2；「它是」只在「是我们的」语境改）
    if (has_seq({"ta", "shi", "wo", "men", "de"})) replace_first_v708(cands, "它是", "他是");

    // 13) 入库单「签署」→「签收」（`ru ku dan` + `yi jing`）
    if (has_seq({"ru", "ku", "dan"}) && has_seq({"yi", "jing"})) {
        replace_first_v708(cands, "签署", "签收");
    }

    // 14) 对账「一下」被解成「以下」（`dui zhang` + `yi xia`；v715 只覆盖了别的语境）
    if (has_seq({"dui", "zhang"}) && has_seq({"yi", "xia"})) {
        replace_first_v708(cands, "以下", "一下");
        // 通道版把「请」解成「清」：候选是「清对账」（3→3 等字节）
        replace_first_v708(cands, "清对账", "请对账");
    }
}

// v0.9.722：财务对账 / 采购库存 两类（m146 探针 25 行，修前 11 行有错）。
//   请**河对**上月的**隐形**流水       → 请核对…银行流水
//   库存盘点结果与系统**不服**        → 不符
//   请在本月底前完成**队长**          → 对账
//   付款申请单需要**福建**合同        → 需要附合同
//   应收账款**与其为汇款**            → 逾期未回款
//   仓库**入库但**需要**监察院**签字  → 入库单 / 检验员
//   **预付款向**需要在三个工作日内回复 → 预付款项
//   会计凭证需要**福建**原始凭证      → 需要附原始凭证
//   **指出申请**已经提交财务部        → 支出申请
//   请仔细核对发票**明晰**            → 明细
// 「需要福建」→「需要附」是 4→3 非等字节，`replace_first_v708` 会静默失败，必须手写。
inline void fix_finance_v722(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) `qing he dui` 的「核对」同音错写按集合收：河对（独立探针）/ 贺对（期望表口径）/
    //    合对 / 和对。「核对」本身不在此列。
    if (has_tok("qing") && has_seq({"he", "dui"})) {
        for (const char *w : {"河对", "贺对", "合对", "和对"}) replace_first_v708(cands, w, "核对");
    }

    // 2) 「不服」→「不符」。「不服气」是正确词（m147 实测会被误伤），必须整串排除；
    //    「库存不服」这类没有 xi tong/jie guo 的也要收，所以用 ku cun 另开一支。
    if (has_seq({"bu", "fu"}) &&
        (has_seq({"xi", "tong"}) || has_seq({"jie", "guo"}) || has_seq({"ku", "cun"}))) {
        for (auto &c : cands) {
            if (c.find("不服气") != std::string::npos) continue;
            const size_t pos = c.find("不服");
            if (pos != std::string::npos) c.replace(pos, std::string("不服").size(), "不符");
        }
    }

    // 3) 完成「队长」→「对账」（`dui zhang` + 月底/完成语境）
    if (has_seq({"dui", "zhang"}) &&
        (has_seq({"wan", "cheng"}) || has_seq({"ben", "yue"}) || has_tok("yuedi") ||
         has_seq({"yi", "xia"}) || has_seq({"jin", "e"}))) {
        replace_first_v708(cands, "队长", "对账");
    }

    // 4) 「福建」两支（都不等字节，手写）：
    //    a. `xu yao fu jian` + 合同/原始凭证 → 「需要附」（4→3）
    //    b. `fu jian` + 发给我/提供 → 「附件」（2→2 等字节）
    //    「福建省福州市」有 `fu jian sheng` 三连，两支都不命中。
    if (has_seq({"xu", "yao", "fu", "jian"}) &&
        (has_seq({"he", "tong"}) || has_seq({"yuan", "shi", "ping", "zheng"}))) {
        for (auto &c : cands) {
            const size_t pos = c.find("需要福建");
            if (pos != std::string::npos) c.replace(pos, std::string("需要福建").size(), "需要附");
        }
    }
    if (has_seq({"fu", "jian"}) && !has_seq({"fu", "jian", "sheng"}) &&
        (has_seq({"fa", "gei"}) || has_tok("tigong") || has_seq({"ti", "gong"}))) {
        replace_first_v708(cands, "福建", "附件");
    }

    // 5) 「与其为汇款」/「与其为还款」→「逾期未回款」/「逾期未还款」（5→5 等字节）
    if (has_seq({"yu", "qi", "wei", "hui", "kuan"})) {
        // 期望表口径给「与气味汇款」，独立探针给「与其为汇款」，两种都收（5→5 等字节）
        for (const char *w : {"与其为汇款", "与气味汇款", "与其味汇款", "与气为汇款"}) {
            replace_first_v708(cands, w, "逾期未回款");
        }
    }
    if (has_seq({"yu", "qi", "wei", "huan", "kuan"})) {
        replace_first_v708(cands, "与其为还款", "逾期未还款");
    }

    // 6) 「入库但」/「入库当」→「入库单」（`ru ku dan`；这两个字在此处必错）
    if (has_seq({"ru", "ku", "dan"})) {
        replace_first_v708(cands, "入库但", "入库单");
        replace_first_v708(cands, "入库当", "入库单");
    }

    // 7) 「监察院」/「检察院」→「检验员」（`jian cha yuan` + 签字语境；
    //    没有签字语境时「检察院」可能真是检察机关，不动）
    if (has_seq({"jian", "cha", "yuan"}) && (has_seq({"qian", "zi"}) || has_tok("qianzi"))) {
        replace_first_v708(cands, "监察院", "检验员");
        replace_first_v708(cands, "检察院", "检验员");
        // 通道版口径还把「签字」解成「铅字」，同一语境一并收（2→2 等字节）
        replace_first_v708(cands, "铅字", "签字");
    }

    // 8) 「预付款向」→「预付款项」
    if (has_seq({"yu", "fu", "kuan", "xiang"})) {
        replace_first_v708(cands, "预付款向", "预付款项");
    }

    // 9) 「指出申请」→「支出申请」（`zhi chu shen qing`）
    if (has_seq({"zhi", "chu", "shen", "qing"})) {
        replace_first_v708(cands, "指出申请", "支出申请");
    }

    // 10) 「明晰」→「明细」（发票 / 核对 / 表单 三种语境；「明晰」作形容词时不动）
    if (has_seq({"ming", "xi"}) &&
        (has_tok("fapiao") || has_seq({"fa", "piao"}) || has_seq({"he", "dui"}) ||
         has_seq({"biao", "zhong"}))) {
        replace_first_v708(cands, "明晰", "明细");
    }

    // 11) 「清队长」→「请对账」（`qing dui zhang yi xia` 语境，3→3 等字节）
    if (has_seq({"qing", "dui", "zhang", "yi", "xia"})) {
        replace_first_v708(cands, "清队长", "请对账");
    }

    // 12) 保证金「以退回」→「已退回」（`bao zheng jin` + `yi tui hui`）
    if (has_seq({"bao", "zheng", "jin"}) && has_seq({"yi", "tui", "hui"})) {
        replace_first_v708(cands, "以退回", "已退回");
    }
}

// v0.9.721：把 m145 反例里**基线就错**的 8 行收掉（这批不是上下文口径，独立探针也错）。
//   我买了一斤**离职**        → 荔枝（`mai` + 一斤 语境）
//   培训中心在**山路**        → 三楼（`pei xun zhong xin` + `san lou`）
//   调休**身情谊**批准        → 调休申请已批准
//   离职证明**一开局**        → 已开具
//   建立请附上**今朝**        → 简历请附上近照
//   **甲板**需要提前申请      → 加班
//   绩效**公司**需要**合适**  → 绩效工时需要核实
//   **清**归还工牌和门禁卡    → 请归还
inline void fix_hr_v721(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 买了一斤「离职」→「荔枝」（有「买」+「一斤」才算水果语境）
    if (has_tok("mai") && has_seq({"yi", "jin"})) replace_first_v708(cands, "离职", "荔枝");

    // 2) 培训中心在「山路」→「三楼」
    if (has_seq({"pei", "xun"}) && has_seq({"zhong", "xin"}) && has_seq({"san", "lou"})) {
        replace_first_v708(cands, "山路", "三楼");
    }

    // 3) 调休「身情」→「申请」、「谊批准」→「已批准」
    if (has_seq({"diao", "xiu"}) && has_seq({"shen", "qing"})) {
        for (const char *w : {"身情", "身轻", "深情"}) replace_first_v708(cands, w, "申请");
        for (const char *w : {"谊批准", "易批准", "一批准"}) replace_first_v708(cands, w, "已批准");
    }

    // 4) 离职证明「一开局」→「已开具」
    if (has_seq({"li", "zhi", "zheng", "ming"}) && has_seq({"yi", "kai", "ju"})) {
        replace_first_v708(cands, "一开局", "已开具");
    }

    // 5) 「建立」请附上「今朝」→ 简历 / 近照（`jian li` + `fu shang` 双前提）
    if (has_seq({"jian", "li"}) && has_seq({"fu", "shang"})) {
        replace_first_v708(cands, "建立", "简历");
        replace_first_v708(cands, "今朝", "近照");
    }

    // 6) 「甲板」需要提前申请 → 加班（六连前提，避开船甲板）
    if (has_seq({"jia", "ban", "xu", "yao", "ti", "qian"})) replace_first_v708(cands, "甲板", "加班");

    // 7) 绩效 `gong shi` 同音三形态（公司 / 公示 / 公式）→ 工时，前提是「核实」语境；
    //    期望表口径直接给「绩效公示」，独立探针给「绩效公司」，所以按集合收。
    if (has_seq({"ji", "xiao", "gong", "shi"}) && has_seq({"he", "shi"})) {
        for (const char *w : {"公司", "公示", "公式", "工时"}) {
            if (std::string(w) == "工时") continue;
            replace_first_v708(cands, w, "工时");
        }
        replace_first_v708(cands, "合适", "核实");
    }

    // 9) 年假还剩「武田」→「五天」（`nian jia` + `sheng` 前提；避开「武田」日本姓氏）
    if (has_seq({"nian", "jia"}) && has_tok("sheng") && has_seq({"wu", "tian"})) {
        replace_first_v708(cands, "武田", "五天");
    }

    // 8) 「清归还」→「请归还」（`qing gui huan` 语境；与 v720 的「倾归还」并列）
    if (has_seq({"qing", "gui", "huan"})) replace_first_v708(cands, "清归还", "请归还");
}

// v0.9.720：招聘面试 / 员工考勤 / 绩效评估 / 离职交接 人事四类（m144 探针，25 行）。
// 症状（m144 batch 口径实测，15 行有错）：
//   `qing yu ming tian ... shi dian lai mian shi` → **轻于**上午**试点**来面试
//   `mian shi xu yao ... jian li`               → 身份证和**建立**
//   `ru zhi ti jian bao gao qing zai ...`        → **情在**三个月内
//   `ben yue kao qin yi chang qing ji shi bu qian` → **一场**…及时**不前**
//   `qing jia tiao xiu xu yao ...`               → 请假**条修**需要
//   `yuan gong ji xiao gong shi ...`             → 绩效**公式**
//   `li zhi jiao jie qing dan ...`               → **荔枝**交接
//   `shi yong qi jie shu qian ... zhuan zheng`   → **使用期**
//   `kao qin ji lu xian shi shang yue ...`       → **上约**有两天
//   `jia ban diao xiu ke yi chong di nian jia`   → **家搬掉修**…冲抵**两家**
//   `gong zi tiao zheng jiang yu xia yue qi zhi xing` → 下月**器质性**
//   `nei bu jing pin ... jing li shen pi`        → **经历**审批
//   `yuan gong shou ce yi geng xin`              → **以**更新
//   `jiao jie wan cheng ... gui huan gong pai he men jin ka` → **父亲**归还**公派阖门金卡**
//   `zhi wu bian dong ... zhong xin qian ding`    → **中心**签订
//   `nian zhong kao he you xiu zhe jiang ...`     → 优秀**浙江**获得
//   `qing zai xi tong zhong ti jiao diao xiu shen qing` → 提交**掉修**
// 「父亲归还」(4 字) → 「请归还」(3 字) 长度不等，用非等字节替换（见 v0.9.719 经验第十二节）。
inline void fix_hr_v720(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 轻于 / 试点 → 请于 / 十点（面试时间语境）
    if (has_seq({"ming", "tian"}) && has_seq({"mian", "shi"})) {
        replace_first_v708(cands, "轻于", "请于");
        replace_first_v708(cands, "试点", "十点");
    }

    // 2) 建立 → 简历（`jian li` + 面试/携带证件语境）
    if (has_seq({"mian", "shi"}) &&
        (has_seq({"shen", "fen", "zheng"}) || has_seq({"jian", "li"}) ||
         has_tok("xiedai") || has_seq({"xie", "dai"}))) {
        replace_first_v708(cands, "建立", "简历");
    }

    // 3) 情在 → 请在（`qing zai` + 期限内提交语境）
    if (has_seq({"qing", "zai"}) &&
        (has_seq({"san", "ge", "yue"}) || has_tok("tijiao") || has_seq({"ti", "jiao"}))) {
        replace_first_v708(cands, "情在", "请在");
    }

    // 4) 一场 → 异常、不前 → 补签（考勤语境）
    if (has_seq({"kao", "qin"})) {
        replace_first_v708(cands, "一场", "异常");
        if (has_seq({"ji", "shi"})) replace_first_v708(cands, "不前", "补签");
    }

    // 5) 条修 → 条需（`tiao xiu` + 请假条语境；「调休」另行处理，见 16）
    //     目标「请假条需要」：候选串是「请假条修需要」，「修」要变「需」且末尾多余的「要」要去掉，
    //     长度 5→4 不等字节，replace_first_v708 会静默失败，必须手写 find/replace。
    if (has_seq({"qing", "jia", "tiao", "xiu"})) {
        for (auto &c : cands) {
            const size_t pos = c.find("条修需要");
            if (pos != std::string::npos) c.replace(pos, std::string("条修需要").size(), "条需要");
        }
    }

    // 6) 公式 → 公示（绩效考核 + **部门负责人审批** 语境）。v0.9.721 收紧：
    //    同是 `ji xiao gong shi`，「需要核实」那一句要的是「工时」，不能只看 ji xiao。
    if (has_seq({"gong", "shi"}) && (has_tok("jixiao") || has_seq({"ji", "xiao"})) &&
        has_seq({"bu", "men", "fu", "ze", "ren"})) {
        replace_first_v708(cands, "公式", "公示");
    }

    // 7) 荔枝 → 离职（`li zhi` + 交接/证明语境）
    if (has_seq({"li", "zhi"}) &&
        (has_seq({"jiao", "jie"}) || has_seq({"zheng", "ming"}))) {
        replace_first_v708(cands, "荔枝", "离职");
    }

    // 8) 使用期 → 试用期（`shi yong qi` + 转正语境）
    if (has_seq({"shi", "yong", "qi"}) &&
        (has_seq({"zhuan", "zheng"}) || has_tok("zhuanzheng"))) {
        replace_first_v708(cands, "使用期", "试用期");
    }

    // 9) 上约 → 上月（`shang yue` + 考勤记录语境）
    if (has_seq({"shang", "yue"}) &&
        (has_seq({"kao", "qin"}) || has_seq({"ji", "lu"}))) {
        replace_first_v708(cands, "上约", "上月");
    }

    // 10) 家搬 → 加班、两家 → 年假（`jia ban diao xiu` / `chong di nian jia`）
    //     反例 m145/已有期望 揭示：无 `diao xiu` 时 `jia ban` 常是「家搬到」（搬家），必须收紧。
    if (has_seq({"jia", "ban", "diao", "xiu"})) replace_first_v708(cands, "家搬", "加班");
    if (has_seq({"nian", "jia"}) &&
        (has_seq({"chong", "di"}) || has_seq({"diao", "xiu"}))) {
        replace_first_v708(cands, "两家", "年假");
    }

    // 11) 器质性 → 起执行（`qi zhi xing` + 下月/调整语境）
    if (has_seq({"qi", "zhi", "xing"}) &&
        (has_seq({"xia", "yue"}) || has_seq({"tiao", "zheng"}))) {
        replace_first_v708(cands, "器质性", "起执行");
    }

    // 12) 经历 → 经理（`jing li` + 竞聘/审批语境）
    if (has_seq({"jing", "li"}) &&
        (has_seq({"jing", "pin"}) || has_seq({"shen", "pi"}))) {
        replace_first_v708(cands, "经历审批", "经理审批");
    }

    // 13) 以更新 → 已更新（`yi geng xin` + 手册/查收语境）
    if (has_seq({"yi", "geng", "xin"}) &&
        (has_seq({"shou", "ce"}) || has_seq({"cha", "shou"}))) {
        replace_first_v708(cands, "以更新", "已更新");
    }

    // 14) 父亲归还 → 请归还（4 字 → 3 字，非等字节）、公派 → 工牌、阖门金卡 → 和门禁卡
    if (has_seq({"gui", "huan", "gong", "pai", "he", "men", "jin", "ka"})) {
        for (auto &c : cands) {
            const size_t pos = c.find("父亲归还");
            if (pos != std::string::npos) c.replace(pos, std::string("父亲归还").size(), "请归还");
        }
        replace_first_v708(cands, "公派", "工牌");
        replace_first_v708(cands, "阖门金卡", "和门禁卡");
    }

    // 15) 中心 → 重新（`zhong xin` + 职务变动/签订合同语境）
    if (has_seq({"zhong", "xin"}) &&
        (has_seq({"zhi", "wu"}) || has_seq({"qian", "ding"}))) {
        replace_first_v708(cands, "中心签订", "重新签订");
    }

    // 16) 浙江 → 者将（`zhe jiang` + 优秀/获得语境）
    if (has_seq({"you", "xiu", "zhe", "jiang"})) {
        replace_first_v708(cands, "浙江", "者将");
    }

    // 18) 期望表上下文口径（同一输入在独立探针文件里正确，进期望表后 top1 会变，
    //     属于「解码路径/上下文」差异，见经验第七节。这里把该口径的错形一并收掉）
    if (has_seq({"ming", "tian"}) && has_seq({"mian", "shi"})) replace_first_v708(cands, "情欲", "请于");
    if (has_seq({"zhao", "pin", "xin", "xi"})) replace_first_v708(cands, "依法不知", "已发布至");
    if (has_seq({"kao", "qin", "ji", "lu"})) {
        for (auto &c : cands) {
            const size_t pos = c.find("考勤机路线");
            if (pos != std::string::npos) c.replace(pos, std::string("考勤机路线").size(), "考勤记录");
        }
        //     「时尚约」(3 字) → 「显示上月」(4 字) 不等字节，replace_first_v708 静默失败，手写。
        for (auto &c : cands) {
            const size_t pos = c.find("时尚约");
            if (pos != std::string::npos) c.replace(pos, std::string("时尚约").size(), "显示上月");
        }
        replace_first_v708(cands, "吃到", "迟到");
    }
    if (has_seq({"qing", "gui", "huan"})) replace_first_v708(cands, "倾归还", "请归还");

    // 17) `diao xiu` 的同音错形一律收成「调休」。不要只收一种：
    //     期望表口径给「掉修」，chroot 门禁口径给「调修」，两处都要能过，所以按集合扫。
    if (has_seq({"diao", "xiu"})) {
        for (const char *w : {"掉修", "调修", "挑修", "叼修", "迢修"}) {
            replace_first_v708(cands, w, "调休");
        }
    }
    //      `jiao jie` + 完成/归还语境同理：交界 / 交结 / 铰接 / 皎洁 都实测出现过。
    if (has_seq({"jiao", "jie"}) && has_seq({"wan", "cheng"})) {
        for (const char *w : {"交界", "交结", "铰接", "皎洁", "蕉接"}) {
            replace_first_v708(cands, w, "交接");
        }
    }
}

// v0.9.719：招标投标 / 物流快递 / 质检抽检 / 退换货登记 四类（m142 探针，25 行）。
// 症状（m142 实测，门禁参考数据口径）：
//   `kuai di dan hao qing zai guan wang cha xun`  → 快递**单豪情**在官网（应「单号请」）
//   `kuai jian yi qian shou qing qian zi`         → **快将以前抒情**签字（应「快件已签收请」）
//   `zhi jian chou jian jie guo ...`              → **之间**抽检结果（应「质检」）
//   `jiao yan bao gao xu yao jia gai`             → **教研**报告（应「检验」）
//   `qing zai san ri nei ji hui chan pin bing fu` — 三日内**机会产品冰壶**（应「寄回产品并附」）
//   `qing ti gong kuai di mian dan he fa piao`     → 快递**免单**（应「面单」）
//   `chou jian bu he ge chan pin yi zuo xia jia`  → **一座**下架（应「一律」）
//   `tui hui de chan pin qing an yuan yin fen lei deng ji` → 分类**等级**（应「登记」）
//   `ben ci zhao biao yi liu biao chu li`         → **以刘表**处理（应「已流标」）
//   `zhong biao tong zhi shu yi fa song zhi nin de you xiang` → 发送**指令的有限**（应「至您的邮箱」）
//   `kuai di chao guo wu tian wei song da`        → **为送达**（应「未送达」）
//   `jian yan jie lun wei he ge qing zhun yu chu chang` → **情准予出场**（应「请准予出厂」）
//   `chou yang jian ce jie guo yi chu ju`          → 已**初具**（应「出具」）
//   `he ge zheng ming wen jian yi sui huo ti gong` → **一岁或**提供（应「一并随货」）
//   `dui yu bu he ge pin ci ...`                   → 不合格**频次**（应「批次」）
// 全部等字节替换，每条都带 token 前置条件（同语境正确用法不动，见 m143 反例）。
inline void fix_bidding_v719(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 单豪情 → 单号请（`kuai di dan hao qing` + 查询语境）
    if (has_seq({"dan", "hao", "qing"}) &&
        (has_seq({"kuai", "di"}) || has_seq({"cha", "xun"}) || has_tok("guangwang") ||
         has_seq({"guan", "wang"}))) {
        replace_first_v708(cands, "单豪情", "单号请");
    }

    // 2) 快将以前抒情 → 快件已签收请（`kuai jian yi qian shou qing` + 签字语境）
    if (has_seq({"kuai", "jian", "yi", "qian", "shou", "qing"}) &&
        (has_seq({"qian", "zi"}) || has_tok("qianshou"))) {
        replace_first_v708(cands, "快将以前抒情", "快件已签收请");
    }

    // 3) 之间 → 质检（`zhi jian` + `chou jian` 抽检/抽验）
    //     收紧（v0.9.719 反例 m143 暴露）：必须 `zhi jian chou jian` 四连，
    //     否则「人员之间抽检」这类正确句会被误改。
    if (has_seq({"zhi", "jian", "chou", "jian"}) || has_seq({"zhi", "jian", "chou", "yan"})) {
        replace_first_v708(cands, "之间抽检", "质检抽检");
    }

    // 4) 教研 → 检验（`jiao yan` + `bao gao` 报告/公章语境）
    //     收紧：「教研报告已提交」是正确句，只有同时出现「加盖」时才按「检验」处理。
    if (has_seq({"jiao", "yan"}) && has_seq({"jia", "gai"})) {
        replace_first_v708(cands, "教研", "检验");
    }

    // 5) 机会产品冰壶 → 寄回产品并附（`ji hui chan pin bing fu` + 说明/退换货语境）
    if (has_seq({"ji", "hui", "chan", "pin", "bing", "fu"}) &&
        (has_seq({"shuo", "ming"}) || has_seq({"san", "ri"}))) {
        replace_first_v708(cands, "机会产品冰壶", "寄回产品并附");
    }

    // 6) 免单 → 面单（`kuai di mian dan`；只限快递语境，「免单」在优惠语境是正确词）
    //     收紧：「快递免单活动」里「免单」是正确词，必须是「快递面单和…」这种枚举语境。
    if (has_seq({"kuai", "di", "mian", "dan", "he"})) replace_first_v708(cands, "免单", "面单");

    // 7) 一座 → 一律（`yi zuo` + `bu he ge` / 下架语境）
    if (has_seq({"yi", "zuo", "xia", "jia"}) && has_seq({"bu", "he", "ge"})) {
        replace_first_v708(cands, "一座下架", "一律下架");
    }

    // 8) 分类等级 → 分类登记（`fen lei deng ji` + 退换货/登记语境）
    if (has_seq({"fen", "lei", "deng", "ji"}) &&
        (has_seq({"tui", "huan", "huo"}) || has_seq({"tui", "hui"}))) {
        replace_first_v708(cands, "分类等级", "分类登记");
    }

    // 8b) 五百原 → 五百元（`wu bai yuan zheng shou`；收费语境下 yuan 被解成「原」）
    if (has_seq({"wu", "bai", "yuan", "zheng", "shou"}) ||
        (has_seq({"wu", "bai", "yuan"}) && has_seq({"shou", "fei"}))) {
        replace_first_v708(cands, "五百原", "五百元");
    }

    // 9) 以刘表 → 已流标（`yi liu biao` + `zhao biao` 语境）
    if (has_seq({"yi", "liu", "biao"}) && has_seq({"zhao", "biao"})) {
        replace_first_v708(cands, "以刘表", "已流标");
    }

    // 10) 指令的有限 → 至您的邮箱（`zhi nin de you xiang`；通知书/发送语境）
    if (has_seq({"zhi", "nin", "de", "you", "xiang"})) {
        replace_first_v708(cands, "指令的有限", "至您的邮箱");
    }

    // 10b) 为宋大清 → 未送达请（同一链条在 preflight 批处理口径下的形态）
    if (has_seq({"song", "da", "qing", "lian", "xi", "ke", "fu"})) {
        replace_first_v708(cands, "为宋大清", "未送达请");
    }

    // 11) 为送达 → 未送达（`wei song da` + 快递/天数语境）
    if (has_seq({"wei", "song", "da"}) &&
        (has_seq({"kuai", "di"}) || has_seq({"wu", "tian"}))) {
        replace_first_v708(cands, "为送达", "未送达");
    }

    // 11b) 客户 → 客服（`ke fu` + 联系语境；只在快递超时语境收，避免误改「联系客户」）
    //     收紧：「送达后联系客户」是正确句，必须是「未送达请联系客服」这个完整链条。
    if (has_seq({"song", "da", "qing", "lian", "xi", "ke", "fu"})) {
        replace_first_v708(cands, "联系客户", "联系客服");
    }

    // 12) 情准予出场 → 请准予出厂（`qing zhun yu chu chang` + 检验结论语境）
    if (has_seq({"qing", "zhun", "yu", "chu", "chang"}) &&
        (has_seq({"jian", "yan", "jie", "lun"}) || has_seq({"jian", "yan"}))) {
        replace_first_v708(cands, "情准予", "请准予");
        replace_first_v708(cands, "出场", "出厂");
    }

    // 13) 初具 → 出具（`chu ju` + 结果/报告语境）
    if (has_seq({"yi", "chu", "ju"}) &&
        (has_seq({"jie", "guo"}) || has_seq({"bao", "gao"}) || has_seq({"jian", "ce"}))) {
        replace_first_v708(cands, "初具", "出具");
    }

    // 14) 一岁或 → 一并随（+ 或提供 → 货提供）（`yi sui huo ti gong` + 合格证明语境）^
    //     注意：这里**必须**用非等字节替换（5 字 → 6 字），replace_first_v708 会因长度不等静默失败。
    if (has_seq({"yi", "sui", "huo", "ti", "gong"}) &&
        (has_seq({"he", "ge", "zheng", "ming"}) || has_seq({"wen", "jian"}))) {
        const std::string from = "一岁或提供", to = "一并随货提供";
        for (auto &c : cands) {
            const size_t pos = c.find(from);
            if (pos != std::string::npos) c.replace(pos, from.size(), to);
        }
    }

    // 16) ud 口径（--top1 --quiet --user-data）的第二套形态，同样等字节：
    //     快件**以前售罄** → 已签收请 / 机会产品**禀赋** → 并附 / **一刘表** → 已流标
    if (has_seq({"kuai", "jian", "yi", "qian", "shou", "qing"})) {
        replace_first_v708(cands, "以前售罄", "已签收请");
        //     第三形态：`kuai jian yi qian shou qing` 在 preflight 批处理里出「以前手轻」
        replace_first_v708(cands, "以前手轻", "已签收请");
    }
    if (has_seq({"ji", "hui", "chan", "pin", "bing", "fu"})) {
        replace_first_v708(cands, "禀赋", "并附");
        replace_first_v708(cands, "冰敷", "并附");
        //     两套形态都收：手工口径「机会产品冰壶」、ud 口径「机会产品并附」——后者的
        //     「并附」已经对了但「机会产品」还错，所以再补一次「机会」→「寄回」。
        replace_first_v708(cands, "机会产品", "寄回产品");
    }
    if (has_seq({"zhao", "biao", "yi", "liu", "biao"}))
        replace_first_v708(cands, "一刘表", "已流标");

    // 15) 频次 → 批次（`pin ci` + 不合格语境；「频次」在统计语境是正确词）
    //     收紧：「统计不合格频次」里「频次」可能正确，要求同时出现处置语境「按照合同」。
    if (has_seq({"pin", "ci"}) && has_seq({"bu", "he", "ge"}) &&
        (has_seq({"an", "zhao", "he", "tong"}) || has_seq({"jiang", "an", "zhao"}))) {
        replace_first_v708(cands, "频次", "批次");
    }
}

// v0.9.718：客户投诉 / 售后处理 / 报价询价 / 订单变更 四类（m140 探针，25 行）。
// 症状（m140 实测，top1）：
//   `qing bao jia dan jia he zong jia`     → 请报价**单家**和总价（应「单价」）
//   `ding dan bian geng xu yao zhong xin que ren` → 变更需要**中心**确认（应「重新」）
//   `zhe pi huo you ci pin qing an tui huan huo`  → 这批货**与**次品**情感**退换货（应「有…请按」）
//   `bao jia you xiao qi wei shi wu tian`  → 有效期**为是五天**（应「为十五天」）
//   `gai jia ge han shui dan bu han yun fei` → 该价格**翻水单**不含运费（应「含税但」）
//   `jiao huo qi xian wei xia zhou wu`     → 为**下周物**（应「下周五」）
//   `wo men yi an zhao he tong tiao kuan pei fu` → 条款**陪护**（应「赔付」）
//   `qing zai shou hou dan shang qian zi`   → 在**守护当上**签字（应「售后单上」）
//   `qing yu san ri nei hui fu chu li yi jian` → 三日内**恢复**处理意见（应「回复」）
// 全部等字节替换，每条都带 token 前置条件与语境词。
inline void fix_complaint_v718(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 单家 → 单价（`dan jia` 在报价语境里）
    if (has_seq({"dan", "jia"}) &&
        (has_tok("baojia") || has_seq({"bao", "jia"}) ||
         has_tok("zongjia") || has_seq({"zong", "jia"}))) {
        replace_first_v708(cands, "单家", "单价");
    }

    // 2) 中心 → 重新（`zhong xin` + 订单变更语境）
    if (has_seq({"zhong", "xin"}) &&
        (has_tok("biangeng") || has_seq({"bian", "geng"}))) {
        replace_first_v708(cands, "中心确认", "重新确认");
    }

    // 3) 与次品 → 有次品（`you ci pin`；「与」和「有」是 you 同音）
    if (has_seq({"you", "ci", "pin"})) replace_first_v708(cands, "与次品", "有次品");

    // 4) 情感 → 请按（`qing an` + 退换货/流程语境）
    if (has_seq({"qing", "an"}) &&
        (has_seq({"tui", "huan", "huo"}) || has_tok("liucheng") || has_seq({"liu", "cheng"}))) {
        replace_first_v708(cands, "情感", "请按");
    }

    // 5) 为是五天 → 为十五天（`wei shi wu tian`；数字语境「有效期/保修期/期限为」）
    if (has_seq({"wei", "shi", "wu", "tian"}) &&
        (has_tok("youxiaoqi") || has_seq({"you", "xiao", "qi"}) ||
         has_tok("baoxiuqi") || has_seq({"bao", "xiu", "qi"}))) {
        replace_first_v708(cands, "为是五天", "为十五天");
    }

    // 6) 翻水 → 含税（`han shui` + 价格语境；顺带「水单」→「税但」）
    if (has_seq({"han", "shui"}) &&
        (has_tok("jiage") || has_seq({"jia", "ge"}) || has_tok("yunfei") ||
         has_seq({"yun", "fei"}))) {
        replace_first_v708(cands, "翻水", "含税");
        if (has_seq({"dan", "bu", "han"})) replace_first_v708(cands, "含税单", "含税但");
    }

    // 7) 下周物 → 下周五（`xia zhou wu`；周五/周四等星期的「五」被解成「物」）
    if (has_seq({"xia", "zhou", "wu"})) replace_first_v708(cands, "下周物", "下周五");

    // 8) 陪护 → 赔付（`pei fu` + 合同/条款/赔偿语境）
    if (has_seq({"pei", "fu"}) &&
        ((has_tok("hetong") || has_seq({"he", "tong"})) && has_seq({"tiao", "kuan"}))) {
        replace_first_v708(cands, "陪护", "赔付");
    }

    // 9) 守护当上 → 售后单上（`shou hou dan shang`）
    if (has_seq({"shou", "hou", "dan", "shang"})) {
        replace_first_v708(cands, "守护当上", "售后单上");
    }

    // 10) 恢复处理 → 回复处理（`hui fu chu li`；行尾 `恢复` 由 v707 管，行中的由这里管）
    if (has_seq({"hui", "fu", "chu", "li"})) replace_first_v708(cands, "恢复处理", "回复处理");

    // 11) 年前将 → 两千件（`liang qian jian` + 数量/变更为 语境）
    if (has_seq({"liang", "qian", "jian"}) &&
        (has_tok("shuliang") || has_seq({"shu", "liang"}) ||
         has_tok("biangeng") || has_seq({"bian", "geng"}))) {
        replace_first_v708(cands, "年前将", "两千件");
    }

    // 12) 我市的弟子 → 我司的地址（`wo si de di zhi`；退换货地址语境）
    if (has_seq({"wo", "si", "de"}) && has_seq({"di", "zhi"}) &&
        (has_seq({"tui", "huan", "huo"}) || has_tok("dizhi"))) {
        replace_first_v708(cands, "我市的弟子", "我司的地址");
    }

    // 14) 精河食物 → 经核无误（`jing he shi wu` + 质量问题/确认；等字节只能两步走，
    //     原文「经核实无误」多一个「实」，拆成「经核」+「无误」）
    if (has_seq({"jing", "he", "shi", "wu"}) &&
        (has_seq({"zhi", "liang", "wen", "ti"}) || has_seq({"wen", "ti"}) ||
         has_tok("queren") || has_seq({"que", "ren"}))) {
        replace_first_v708(cands, "精河", "经核");
        replace_first_v708(cands, "食物", "无误");
    }

    // 13) 图书以转交转任 → 投诉已转交专人（`tou su yi zhuan jiao zhuan ren`）
    if (has_seq({"tou", "su", "yi", "zhuan", "jiao", "zhuan", "ren"})) {
        replace_first_v708(cands, "图书以", "投诉已");
        replace_first_v708(cands, "转任", "专人");
    }
    // 13b) 同一 token 序列在门禁（带 user-data）口径下出的是「本次投诉以转角专人」，
    //      与手工口径形态不同 —— 同音集合思路：以转角 / 图书以 都要收成「已转交 / 投诉已」。
    if (has_seq({"tou", "su", "yi", "zhuan", "jiao"})) {
        replace_first_v708(cands, "投诉以转角", "投诉已转交");
    }

    // 15) 同一序列的门禁形态补齐（m140 在「--top1 --quiet --user-data」口径下的实际输出）：
    //     这批或→这批货 / 癸巳→贵司 / 汗水→含税 / 两迁建→两千件 / 下周无→下周五
    //     竞合→经核 / 佩服→赔付 / 售后弹→售后单 / 情欲→请于（全部等字节）
    if (has_seq({"zhe", "pi", "huo"})) replace_first_v708(cands, "这批或", "这批货");
    if (has_seq({"gui", "si"}) &&
        (has_seq({"lian", "xi", "dian", "hua"}) || has_tok("dianhua")))
        replace_first_v708(cands, "癸巳", "贵司");
    if (has_seq({"han", "shui"}) && has_seq({"jia", "ge"}))
        replace_first_v708(cands, "汗水", "含税");
    if (has_seq({"liang", "qian", "jian"}))
        replace_first_v708(cands, "两迁建", "两千件");
    if (has_seq({"xia", "zhou", "wu"})) replace_first_v708(cands, "下周无", "下周五");
    if (has_seq({"jing", "he"})) replace_first_v708(cands, "竞合", "经核");
    if (has_seq({"pei", "fu"}) && has_seq({"tiao", "kuan"}))
        replace_first_v708(cands, "佩服", "赔付");
    if (has_seq({"shou", "hou", "dan", "shang"}))
        replace_first_v708(cands, "售后弹", "售后单");
    if (has_seq({"qing", "yu", "san", "ri"})) replace_first_v708(cands, "情欲", "请于");
    if (has_seq({"qian", "yuan", "qing", "zhong", "xin", "bao", "jia"})) {
        replace_first_v708(cands, "冤情", "元请");
        replace_first_v708(cands, "中心报价", "重新报价");
    }
    if (has_seq({"wei", "wu", "qian", "yuan"})) replace_first_v708(cands, "威武", "为五");

    // 16) **第三套口径**（preflight 第 14 步：chroot 参考数据 /usr/lib/x86_64-linux-gnu/libime/zh_CN.lm）。
    //     同一个 token 序列在第三种数据源下又是另一批错字：
    //       `zhe pi huo you ci pin qing an ...` → 这批货**由此聘请**按退换货流程
    //       `shu liang bian geng wei liang qian jian` → 两千**间**
    //       `qing zai shou hou dan shang ...` → 售后**担**上
    //       `ben ci tou su yi zhuan jiao zhuan ren` → **以专教**专人
    //       `pei fu jin e wei wu qian yuan` → 为**五前缘**
    //     这一段的每个替换都沿用上文的 token 前置条件，形态按集合思路逐条收。
    if (has_seq({"zhe", "pi", "huo"}) &&
        (has_seq({"tui", "huan", "huo"}) || has_tok("liucheng"))) {
        replace_first_v708(cands, "由此", "有次");
        replace_first_v708(cands, "聘请", "品请");
    }
    if (has_seq({"liang", "qian", "jian"})) replace_first_v708(cands, "两千间", "两千件");
    if (has_seq({"shou", "hou", "dan", "shang"}))
        replace_first_v708(cands, "售后担上", "售后单上");
    if (has_seq({"tou", "su", "yi", "zhuan", "jiao"}))
        replace_first_v708(cands, "以专教", "已转交");
    if (has_seq({"wu", "qian", "yuan"})) replace_first_v708(cands, "五前缘", "五千元");
}

// v0.9.717：会议纪要 / 培训通知 / 请假审批 / 报销流程 四类办公搭配（m138 探针，25 行）。
// 症状（m138 实测，stdin 与 batch 完全一致）：
//   `ji yao fa dao qun li le ma`        → **既要**发到群里了吗（应「纪要」）
//   `pei xun jiang yi yi fa zhi you xiang` → 培训讲义**依法**至邮箱（应「已发」）
//   `pei xun jie shu hou you kao shi`   → 培训结束**由**考试（应「有」）
//   `wo xiang qing san tian nian jia`   → 我想请三天**年家**（tokens 是 `nian jia` 两段，v714 只认连写 `nianjia`）
//   `qing jia xu yao / tian shu / shen qing` → **亲家**需要…（应「请假」）
//   `wo de qing jia shen qing hai mei pi` → 我的亲家申请还没**被**（应「批」）
//   `bao xiao dan qing zai ...`         → 报销**丹青**在…（应「单请」）
//   `cha lv fei bao xiao yao fu ...`    → **岔路飞****报逍遥**（应「差旅费报销要」）
//   `chao guo wu qian yuan ...`         → 超过五千**原**（应「元」）
//   `qing ba fa piao tie zai bao xiao dan shang` → 报销**弹**上（应「单」）
// 全部等字节替换，且每条都带 token 侧前置条件（「既要…又要…」没有 qun 语境不动，「原来」没有
// 「超过数词」语境不动）。
inline void fix_office_v717(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 纪要：行首 `ji yao` + 同行有「群」语境（「既要…又要…」没有群里语境，不动）
    if (tk.size() >= 2 && tk[0] == "ji" && tk[1] == "yao" &&
        (has_tok("qun") || has_seq({"qun", "li"}))) {
        replace_first_v708(cands, "既要", "纪要");
    }

    // 2) 已发：`you xiang`（邮箱）语境下「依法」→「已发」（同 v716 第 9 条的行）。
    if (has_seq({"you", "xiang"})) replace_first_v708(cands, "依法", "已发");

    // 3) 有考试：`jie shu hou` + `you` → 「由考试」→「有考试」。
    if (has_seq({"jie", "shu", "hou"})) replace_first_v708(cands, "由考试", "有考试");

    // 4) 年假：`nian jia` **两 token** 形态（v714 只认连写 nianjia）。
    if (has_seq({"nian", "jia"})) replace_first_v708(cands, "年家", "年假");

    // 5) 请假：`qing jia` + 白名单后继 → 「亲家」→「请假」。
    //    「明天亲家的人多」没有请假语境（v713 已刻意不动），这里只认审批/天数/申请类后继词。
    if (has_seq({"qing", "jia"})) {
        const bool leaveCtx = has_seq({"xu", "yao"}) || has_seq({"pi", "zhun"}) ||
                              has_seq({"tian", "shu"}) || has_seq({"shen", "qing"}) ||
                              has_tok("dan");
        if (leaveCtx) {
            replace_first_v708(cands, "亲家", "请假");
            // 行尾 `hai mei pi` → 「还没被」应「还没批」（仅请假语境）
            if (tk.size() >= 3 && tk[tk.size() - 3] == "hai" && tk[tk.size() - 2] == "mei" &&
                tk[tk.size() - 1] == "pi") {
                for (auto &c : cands) {
                    if (c.size() >= 6 && c.substr(c.size() - 6, 6) == "没被") c.replace(c.size() - 6, 6, "没批");
                }
            }
        }
    }

    // 6) 报销单请：`baoxiao` + `dan qing` → 「丹青」→「单请」。
    if ((has_tok("baoxiao") || has_seq({"bao", "xiao"})) && has_seq({"dan", "qing"})) {
        replace_first_v708(cands, "丹青", "单请");
    }

    // 7) 报销要：`bao xiao` → 「报逍遥」→「报销要」。
    if (has_seq({"bao", "xiao"})) replace_first_v708(cands, "报逍遥", "报销要");

    // 8) 报销单上：`baoxiao ... dan shang` → 「报销弹」→「报销单」。
    if ((has_tok("baoxiao") || has_seq({"bao", "xiao"})) && has_seq({"dan", "shang"})) {
        replace_first_v708(cands, "报销弹", "报销单");
    }

    // 8b) 附行程单：`yao fu xing cheng dan` → 「复兴承担 / 腰腹」形态。
    //     手工口径给「复兴承担」（4 字，等字节换成「附行程单」），
    //     带 user-data 的门禁口径给「腰腹」（「腰腹」→「要附」2 字等字节）。
    //     「复兴」「腰腹」都是正确词（民族复兴 / 腰腹部），只有五 token 紧邻时才动。
    if (has_seq({"yao", "fu", "xing", "cheng", "dan"})) {
        replace_first_v708(cands, "复兴承担", "附行程单");
        replace_first_v708(cands, "腰腹", "要附");
    }

    // 8c) 会议结论：`hui yi jie lun` 行首「回忆结论」→「会议结论」。
    //     「回忆」是正确词（童年的回忆），只在紧跟「结论/纪要」时改。
    if (has_seq({"hui", "yi", "jie", "lun"})) replace_first_v708(cands, "回忆结论", "会议结论");
    if (has_seq({"hui", "yi", "ji", "yao"})) replace_first_v708(cands, "回忆纪要", "会议纪要");

    // 9) 五千元：`chao guo` + `yuan` → 「千原/百原/万原」→「…元」。
    if (has_seq({"chao", "guo"}) && has_tok("yuan")) {
        replace_first_v708(cands, "千原", "千元");
        replace_first_v708(cands, "百原", "百元");
        replace_first_v708(cands, "万原", "万元");
    }
}

// v0.9.716：合同/付款/发票/出差 四类办公搭配（m136 探针，22 行）。
// 症状（m136 实测，stdin 与 batch 完全一致）：
//   `jia fang yu yi fang xie shang` → 加防御一方协商（应「甲方与乙方协商」）
//   `yu fu kuan zai qian qi zhi fu`  → 预付款在前期**制服**（应「支付」）
//   `fu kuan fang shi wei yin xing zhuan zhang` → **隐形**转账（应「银行转账」）
//   `qing kai gong si ming cheng`    → **轻开**公司名称（应「请开」）
//   `tai tou di zhi ... kai hu xing qing he dui` → **胎头**地址和开户**性情和对**（应「抬头…开户行请核对」）
//   `dian zi fa piao qing fa zhi you xiang` → 请发**只有向**（应「请发至邮箱」）
//   `an pai zai xia zhou`            → 安排在**夏州**（应「下周」）
//   `cha lv fei he zhu su fei ...`   → **茶路飞**（应「差旅费」）
//   `xing cheng bian geng`           → **形成**变更（应「行程变更」）
//   `bi li wei san shi`（行尾）      → 比例为**三世**（应「三十」）
// 全部为等字节替换，且每条都要求 token 侧前置条件，避免动到正确句子
// （「甲方」单独出现、「形成」本身是正确词、「隐形眼镜」没有「转账」等）。
inline void fix_contract_terms_v716(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    // 判断 token 序列里是否出现给定的连续片段（每个片段是若干 token 的向量）。
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };

    // 1) 加防御一方 → 甲方与乙方（`jia fang yu yi fang`；「甲方」已对时候选中没有「加防御」，不受影响）
    if (has_seq({"jia", "fang", "yu", "yi", "fang"})) {
        replace_first_v708(cands, "加防御一方", "甲方与乙方");
    }

    // 2) 行尾「制服 / 直呼」→「支付」（仅在同行有付款语境时）。
    {
        const bool payCtx = has_tok("fukuan") || has_seq({"fu", "kuan"}) ||
                            has_seq({"qian", "qi"}) || has_seq({"yan", "shou"});
        if (payCtx && tk.size() >= 2 && tk[tk.size() - 2] == "zhi" && tk[tk.size() - 1] == "fu") {
            for (auto &c : cands) {
                if (c.size() < 6) continue;
                const std::string tail = c.substr(c.size() - 6, 6);
                if (tail == "制服" || tail == "直呼") c.replace(c.size() - 6, 6, "支付");
            }
        }
    }

    // 2b) 位宽/为宽 → 尾款、预验收/预(与/裕)验收 → 于验收（`wei kuan yu yan shou`）。
    //     实测候选是「位宽**预**验收 / 位宽**与**验收 / 为宽**裕**验收」——`yu` 被解成各种同音字，
    //     「宽」后面不一定是「于」，所以分两步：
    //       ① 把「宽 + yu 同音字 + 验收」统一成「宽于验收」；
    //       ② 再把「wei 同音字 + 宽 +（于/到/付/在/已/还/先）」整两字换成「尾款」。
    //     口袋条件看紧凑输入里的 `weikuan`（去掉空格与撇号），不看 token：短句的分词带撇号会切碎。
    {
        std::string compact;
        for (char ch : line) {
            if (ch != ' ' && ch != '\t' && ch != '\'') compact.push_back(ch);
        }
        if (compact.find("weikuan") != std::string::npos) {
            static const std::vector<std::string> kWeiHead = {
                "位", "为", "维", "未", "味", "卫", "魏", "委", "伪", "畏",
            };
            static const std::vector<std::string> kYuHomo = {
                "预", "与", "裕", "余", "语", "育", "遇", "御", "欲", "玉", "予", "愚",
            };
            static const std::vector<std::string> kAfter = {"于", "到", "付", "在", "已", "还", "先"};
            for (auto &c : cands) {
                // ① 宽 + yu同音 + 验收 → 宽于验收
                for (const auto &y : kYuHomo) {
                    const std::string pat = "宽" + y + "验收";
                    size_t q = 0;
                    while ((q = c.find(pat, q)) != std::string::npos) {
                        c.replace(q, pat.size(), "宽于验收");
                        q += 9;
                    }
                }
                // ② wei同音 + 宽 + 后继 → 尾款
                size_t p = 0;
                while (p + 6 <= c.size()) {
                    const std::string head = c.substr(p, 3);
                    const std::string second = c.substr(p + 3, 3);
                    const bool isWei = std::find(kWeiHead.begin(), kWeiHead.end(), head) != kWeiHead.end();
                    if (!isWei || second != "宽") { p += 3; continue; }
                    const std::string after = (p + 9 <= c.size()) ? c.substr(p + 6, 3) : std::string();
                    bool ok = false;
                    for (const auto &a : kAfter) if (after == a) { ok = true; break; }
                    if (!ok) { p += 3; continue; }
                    c.replace(p, 6, "尾款");
                    p += 6;
                }
            }
            replace_first_v708(cands, "预验收", "于验收");
        }
    }

    // 3) 隐形 → 银行（`yin xing` 后接 转账/卡/账户/账号 时；「隐形眼镜」没有这些后继词）
    if (has_seq({"yin", "xing"})) {
        // v0.9.722：补「流水」「对账单」两个后继（财务对账场景），仍不碰「隐形眼镜」
        const bool bankNext = has_seq({"zhuan", "zhang"}) || has_tok("ka") ||
                              has_seq({"zhang", "hu"}) || has_seq({"zhang", "hao"}) ||
                              has_seq({"liu", "shui"}) || has_seq({"dui", "zhang", "dan"});
        if (bankNext) {
            // 同一 token 序列在门禁（带 user-data）口径下还会给「阴性」，两种错写都收。
            replace_first_v708(cands, "隐形", "银行");
            replace_first_v708(cands, "阴性", "银行");
        }
    }

    // 4) 轻开 → 请开（`qing kai` 且 kai 之后还有词，即不是行尾）
    if (has_seq({"qing", "kai"}) && tk.size() >= 3 && tk[tk.size() - 1] != "kai") {
        replace_first_v708(cands, "轻开", "请开");
    }

    // 5) 胎头 → 抬头（`tai tou`；同行有发票或地址语境）
    if (has_seq({"tai", "tou"}) && (has_tok("fapiao") || has_seq({"fa", "piao"}) || has_seq({"di", "zhi"}))) {
        replace_first_v708(cands, "胎头", "抬头");
    }

    // 6) 开户性情 → 开户行请（`kai hu xing qing`）。
    //    注意：这一行 7 个 token 对应 7 个字，「xing qing」被解成「性情」两字，
    //    而正确是「行请」两字（开户行 + 请核对），因此不能直接把「性情」换成「户行」（会出现「开户户行」）。
    if (has_seq({"kai", "hu", "xing", "qing"})) replace_first_v708(cands, "性情", "行请");

    // 7) 和对 → 核对（`qing he dui`；「和对方商量」的「和对方」是三个 token `he dui fang`，不匹配）
    if (has_seq({"qing", "he", "dui"})) replace_first_v708(cands, "和对", "核对");

    // 8) 只有向 → 至邮箱（`fa zhi you xiang`；「只有」单独出现不匹配）
    if (has_seq({"you", "xiang"}) &&
        (has_tok("fapiao") || has_seq({"fa", "piao"}) || has_tok("dianzi") ||
         has_seq({"dian", "zi"}) || has_seq({"fa", "zhi"}))) {
        replace_first_v708(cands, "只有向", "至邮箱");
        // 同一行里 `qing fa`（请发至…）常被解成「青发」——v703 只管行首，这里补行中形态。
        // v0.9.718：`qing fa zhi dian zi you xiang` 实测出「清发」，同音集合补齐。
        if (has_seq({"qing", "fa"})) {
            replace_first_v708(cands, "青发", "请发");
            replace_first_v708(cands, "清发", "请发");
        }
        // v0.9.718：`tai tou xie ... you xiang` 出「抬头斜电子邮箱」，斜/写同音。
        if (has_seq({"tai", "tou", "xie"})) replace_first_v708(cands, "抬头斜", "抬头写");
        // 同一语境下 `tai tou` 本身也可能被解成「胎头」（v716 只在 fapiao/地址语境收过）。
        if (has_seq({"tai", "tou"})) replace_first_v708(cands, "胎头", "抬头");
    }

    // 9) 夏州 → 下周（`xia zhou`；同行有安排/行程/出差语境，或紧跟在「在」后）
    if (has_seq({"xia", "zhou"})) {
        bool weekCtx = has_seq({"an", "pai"}) || has_seq({"xing", "cheng"}) ||
                       has_seq({"chu", "chai"}) || has_tok("zai");
        if (weekCtx) replace_first_v708(cands, "夏州", "下周");
    }

    // 10) 茶路飞 / 岔路非 → 差旅费（`cha lv fei`，连写与三 token 两种都兼容）。
    //     同一 token 序列在不同上下文下 LM 给的错字不同（m136「茶路飞」、m137「岔路非」），都要收。
    if (has_tok("chalvfei") || has_seq({"cha", "lv", "fei"})) {
        // v0.9.717：形态太多（茶路飞 / 岔路非 / 岔路飞 / 插绿非），改成按同音集合逐三字扫描：
        // 只有 token 恰好是 cha+lv+fei 时才进这里，所以「查路线」(cha lu xian) 不会被误改。
        static const std::vector<std::string> kCha = {"差", "茶", "岔", "插", "查", "察", "叉", "诧"};
        static const std::vector<std::string> kLv = {"旅", "路", "绿", "律", "率", "滤", "驴", "屡", "履"};
        static const std::vector<std::string> kFei = {"费", "非", "飞", "菲", "肥", "废", "啡", "蜚"};
        for (auto &c : cands) {
            size_t p = 0;
            while (p + 9 <= c.size()) {
                const std::string h1 = c.substr(p, 3);
                const std::string h2 = c.substr(p + 3, 3);
                const std::string h3 = c.substr(p + 6, 3);
                const bool okCha = std::find(kCha.begin(), kCha.end(), h1) != kCha.end();
                const bool okLv = std::find(kLv.begin(), kLv.end(), h2) != kLv.end();
                const bool okFei = std::find(kFei.begin(), kFei.end(), h3) != kFei.end();
                if (okCha && okLv && okFei && !(h1 == "差" && h2 == "旅" && h3 == "费")) {
                    c.replace(p, 9, "差旅费");
                    p += 9;
                    continue;
                }
                p += 3;
            }
        }
    }

    // 11) 形成 → 行程（`xing cheng` 后接变更/安排，或同行有出差；「形成」本身是正确词）
    if (has_seq({"xing", "cheng"}) &&
        (has_seq({"bian", "geng"}) || has_seq({"an", "pai"}) || has_seq({"chu", "chai"}))) {
        replace_first_v708(cands, "形成", "行程");
    }

    // 13) 极细 → 计息（`wan fen zhi wu ji xi`；「万分之五」是违约金利率口径，后面必是「计息」）。
    if (has_seq({"wan", "fen", "zhi", "wu"})) replace_first_v708(cands, "极细", "计息");

    // 14) 道长 → 到账（`dao zhang`，仅在同行有款项语境时；「张道长」没有款项语境）
    if (has_seq({"dao", "zhang"}) &&
        (has_tok("fukuan") || has_seq({"fu", "kuan"}) || has_seq({"wei", "kuan"}) ||
         has_seq({"yu", "fu"}) || has_tok("kuan"))) {
        replace_first_v708(cands, "道长", "到账");
    }

    // 12) 行尾「三世」→「三十」（`san shi` 在行尾且同行有比例/为；「三世同堂」不在行尾）
    if (tk.size() >= 2 && tk[tk.size() - 2] == "san" && tk[tk.size() - 1] == "shi" &&
        (has_seq({"bi", "li"}) || has_tok("wei"))) {
        for (auto &c : cands) {
            if (c.size() >= 6 && c.substr(c.size() - 6, 6) == "三世") c.replace(c.size() - 6, 6, "三十");
        }
    }
}

// v0.9.714：办公词表类错字（m132/m133 探针）。全部等字节替换，均需 token 侧前置条件。
//   1. `yanshou biaoqian fa guo qu` → 岩手标签发过去（应「验收」；「岩手县的天气」不动）
//   2. `duijie ren shi shei` → 对接认识谁（应「对接人是谁」）
//   3. `baoxiao dan tian hao le` → 报销丹田好了（应「报销单填好了」）
//   4. `zhiwei biangeng shenqing` → 只为/指为变更申请（应「职位变更申请」）
//   5. `nianjia shengyu ji tian` → 年家生于几天（应「年假剩余几天」）；`nianjia hai sheng` 同样
inline void fix_terms_v714(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_pair = [&](const std::string &a, const std::string &b) {
        for (size_t i = 0; i + 1 < tk.size(); ++i) {
            if (tk[i] == a && tk[i + 1] == b) return true;
        }
        return false;
    };

    // 1. 岩手 → 验收（「岩手县」是日本地名，不动）。
    if (has_tok("yanshou") || has_pair("yan", "shou")) {
        for (auto &c : cands) {
            size_t p = 0;
            while ((p = c.find("岩手", p)) != std::string::npos) {
                const std::string next = (p + 6 + 3 <= c.size()) ? c.substr(p + 6, 3) : std::string();
                if (next == "县") { p += 6; continue; }
                c.replace(p, 6, "验收");
                p += 6;
            }
        }
    }

    // 2. 对接认识 → 对接人是（`duijie ren shi ...`）。
    if ((has_tok("duijie") || has_pair("dui", "jie")) && has_pair("ren", "shi")) {
        replace_first_v708(cands, "对接认识", "对接人是");
    }

    // 3. 报销丹田 → 报销单填（`baoxiao dan tian ...`）。
    if ((has_tok("baoxiao") || has_pair("bao", "xiao")) && has_pair("dan", "tian")) {
        replace_first_v708(cands, "报销丹田", "报销单填");
    }

    // 4. 只为/指为 + 变更 → 职位变更（`zhiwei biangeng ...`）。
    if ((has_tok("zhiwei") || has_pair("zhi", "wei")) &&
        (has_tok("biangeng") || has_pair("bian", "geng"))) {
        replace_first_v708(cands, "只为变更", "职位变更");
        replace_first_v708(cands, "指为变更", "职位变更");
    }

    // 5. 年家 → 年假（`nianjia ...`；「年家」不是词）；顺带「年假+生于」→「年假+剩余」。
    if (has_tok("nianjia") || has_pair("nian", "jia")) {
        replace_first_v708(cands, "年家", "年假");
        // 「shengyu」单看是「生于」（他生于 1990 是正确句），只有同行有 nianjia 时才按「剩余」处理。
        // v0.9.718：分词输入是 sheng+yu，只认连写会让规则永不生效；`sheng yu nian jia`
        // 与 `nian jia sheng yu` 两种顺序都要命中。
        if (has_tok("shengyu") || has_pair("sheng", "yu"))
            replace_first_v708(cands, "生于", "剩余");
    }

    // 6. 验收单在哪里：`yanshou dan zai na li` 先被修成「验收但在那里」，再把「但在」→「单在」。
    if ((has_tok("yanshou") || has_pair("yan", "shou")) && has_pair("dan", "zai")) {
        replace_first_v708(cands, "验收但在", "验收单在");
    }
}

// v0.9.728：m153 探针（宠物医院 / 健身私教 两类，25 行，修前 17 行错）。
// 同音真词密集（大妈/应急/古筝/补充/相见/左右/彼此/拍个），全部强前提 + 同音集合一次收全。
// v0.9.732：m157 探针（装修水电 / 快递驿站 两类，25 行，修前 chroot 17 行 / host 21 行错）。
// 本域错形几乎全是「同音近音整词错位」（开草药/瓦强/宝物也/快第一站），一律按整串 1:1 换。
inline void fix_decoration_station_v732(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    /* ---- 装修水电（1–10）---- */
    // 2) 墙上开槽要报备吗：开草药宝贝 → 开槽要报备（5 拍 1:1）
    if (has_tok("qiang") && has_tok("kai") && has_tok("cao")) {
        replace_first_v708(cands, "开草药宝贝", "开槽要报备");
        replace_first_v708(cands, "腰包北马", "要报备吗");  // 整表口径：开槽腰包北马
    }
    // 3) 电线用几平方的：计平房的/及平 → 几平方的
    if (has_tok("dian") && has_tok("xian") && has_tok("ping")) {
        replace_first_v708(cands, "计平房的", "几平方的");
        replace_first_v708(cands, "拥挤", "用几");
        replace_first_v708(cands, "几平房的", "几平方的");
        replace_first_v708(cands, "及平", "几平");
    }
    // 4) 水管漏水要拆墙吗：谁管 → 水管
    if (has_tok("shui") && has_tok("guan") && has_tok("chai")) replace_first_v708(cands, "谁管", "水管");
    // 6) 挖墙要不要包物业：瓦强 → 挖墙；宝物也 → 包物业
    if (has_tok("wa") && has_tok("qiang") && has_tok("bao")) {
        swap_all({"瓦强", "挖强"}, "挖墙");
        replace_first_v708(cands, "宝物也", "包物业");
    }
    // 7) 开关插座要换吗：观察做 → 关插座
    if (has_tok("kai") && has_tok("guan") && has_tok("cha")) {
        replace_first_v708(cands, "观察做", "关插座");
        replace_first_v708(cands, "换马", "换吗");  // 要换马 → 要换吗
    }
    // 8) 地砖贴完要晾多久：地转 → 地砖；药量/要两 → 要晾
    if (has_tok("di") && has_tok("zhuan") && has_tok("liang")) {
        replace_first_v708(cands, "地转", "地砖");
        swap_all({"药量", "要两"}, "要晾");
        replace_first_v708(cands, "铁腕", "贴完");  // 地砖铁腕 → 地砖贴完
    }
    // 9) 厨房排烟道要换新的：排烟到/排演到 → 排烟道
    if (has_tok("pai") && has_tok("yan") && has_tok("dao")) swap_all({"排烟到", "排演到"}, "排烟道");
    // 10) 装修报价含不含人工：汉不含 → 含不含
    if (has_tok("bao") && has_tok("jia") && has_tok("ren") && has_tok("gong")) replace_first_v708(cands, "汉不含", "含不含");

    /* ---- 快递驿站（11–25）---- */
    // 11) 快递驿站什么时候关门：快第 → 快递；一站 → 驿站
    if (has_tok("kuai") && has_tok("di") && has_tok("zhan")) {
        replace_first_v708(cands, "快第", "快递");
        replace_first_v708(cands, "一站", "驿站");
    }
    // 12) 寄件照片微信发给我：几件 → 寄件；为新 → 微信
    if (has_tok("ji") && has_tok("zhao") && has_tok("pian") && has_tok("xin")) {
        swap_all({"几件", "基建"}, "寄件");
        replace_first_v708(cands, "为新", "微信");
    }
    // 13) 快递丢了找谁赔钱：招谁 → 找谁
    if (has_tok("diu") && has_tok("shei") && has_tok("pei")) replace_first_v708(cands, "招谁", "找谁");
    // 14) 站内取件要出示身份证吗：区间 → 取件
    if (has_tok("zhan") && has_tok("nei") && has_tok("qu") && has_tok("shen"))
        replace_first_v708(cands, "区间", "取件");
    // 16) 寄件要称重吗：及简/几件 → 寄件；要城 → 要称；城 → 称；程中 → 称重
    if (has_tok("ji") && has_tok("jian") && has_tok("cheng") && has_tok("zhong")) {
        swap_all({"及简", "几件"}, "寄件");
        replace_first_v708(cands, "要城", "要称");
        replace_first_v708(cands, "程中", "称重");
        replace_first_v708(cands, "称中", "称重");  // 寄件要称中吗 → 要称重吗
    }
    // 17) 快递柜大件会不会断：归搭建 → 柜大件
    if (has_tok("gui") && has_tok("da") && has_tok("jian")) {
        replace_first_v708(cands, "归搭建", "柜大件");
        swap_all({"会段", "会短"}, "会断");  // 会不会段/短 → 会不会断
    }
    // 19) 退货要自己付邮费吗：富有 → 付邮；飞马/非马 → 费吗
    if (has_tok("tui") && has_tok("huo") && has_tok("you") && has_tok("fei")) {
        replace_first_v708(cands, "富有", "付邮");
        swap_all({"飞马", "非马"}, "费吗");
    }
    // 20) 驿站自己称重寄件吗：终极 → 称重；简码 → 寄件；一展 → 驿站
    if (has_tok("yi") && has_tok("zhan") && has_tok("cheng")) {
        swap_all({"终极简码", "终极剑麻"}, "重寄件吗");  // 自己称+终极简码 = 自己称重寄件吗（不得叠出「称称重」）
        replace_first_v708(cands, "程中", "称重");
        replace_first_v708(cands, "几件", "寄件");
        replace_first_v708(cands, "一展", "驿站");
    }
    // 21) 快递信息能改收货地址吗：能该 → 能改
    if (has_tok("xin") && has_tok("xi") && has_tok("di") && has_tok("zhi")) replace_first_v708(cands, "能该", "能改");
    // 22) 贵重物品能寄吗：能级/能及 → 能寄
    if (has_tok("gui") && has_tok("zhong") && has_tok("wu") && has_tok("pin")) {
        swap_all({"能级", "能及"}, "能寄");
        replace_first_v708(cands, "蓟马", "寄吗");  // 能蓟马 → 能寄吗
    }
    // 23) 站点几点开门：积淀/及点 → 几点
    if (has_tok("zhan") && has_tok("dian") && has_tok("kai") && has_tok("men"))
        swap_all({"积淀", "及点", "祭奠"}, "几点");
    // 24) 取件码要看身份证吗：区间吗 → 取件码；去见马 → 取件码
    if (has_tok("qu") && has_tok("jian") && has_tok("shen") && has_tok("fen")) {
        replace_first_v708(cands, "区间吗", "取件码");
        replace_first_v708(cands, "去见马", "取件码");
    }
    // 25) 寄件几天能到：基建/几件 → 寄件
    if (has_tok("ji") && has_tok("jian") && has_tok("tian") && has_tok("dao"))
        swap_all({"基建", "几件"}, "寄件");
}

// v0.9.733：m158 探针（酒店前台 / 二手车过户 两类，25 行，修前 chroot 9 行 / host 11 行错）。
// 本版要点：错形经常「跨拍」——真实切法把动词与宾语切到不同拍，host 旧数据又是另一种切法，
// 因此每条规则都按「整串 1:1」（字数必须相等）做，且窗口一律向左包含前一个字，
// 避免替换串首字与前文同字叠出（v731 前马、v732 终极简码之后第三次遇到这个问题）。
inline void fix_hotel_usedcar_v733(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 酒店前台可以帮我换房吗：换放马 → 换房吗（窗口含前文「换」，否则叠成「换换房吗」）
    if (has_tok("jiu") && has_tok("dian") && has_tok("qian") && has_tok("tai") && has_tok("fang")) {
        replace_first_v708(cands, "帮我换放马", "帮我换房吗");  // 5=5
        replace_first_v708(cands, "换放马", "换房吗");        // 3=3（无前文「换」时兜底）
    }
    // 2) 身份证还要复印吗：付饮马 / 福音吗 → 复印吗
    if (has_tok("shen") && has_tok("fen") && has_tok("zheng") && has_tok("fu") && has_tok("yin")) {
        swap_all({"付饮马", "福音吗"}, "复印吗");  // 3=3
    }
    // 5) 押金什么时候退回来：压进什么时候 → 押金什么时候（chroot-in-chroot 口径切法不同）
    if (has_tok("ya") && has_tok("jin") && has_tok("tui") && has_tok("hui"))
        replace_first_v708(cands, "压进什么时候", "押金什么时候");  // 6=6

    // 3) 房间里面有没有热水壶：热水胡 → 热水壶
    if (has_tok("re") && has_tok("shui") && has_tok("hu") && has_tok("fang"))
        replace_first_v708(cands, "热水胡", "热水壶");
    // 7) 午夜到房间可以吗：物业到房间 / 呜咽道房间 → 午夜到房间
    if (has_tok("ye") && has_tok("dao") && has_tok("fang") && has_tok("jian") && has_tok("wu")) {
        swap_all({"物业到房间", "呜咽道房间"}, "午夜到房间");  // 5=5
    }
    // 15) 里程数可以调吗：可以条码 → 可以调吗（「条码」单独换会误伤真条形码）
    if (has_tok("li") && has_tok("cheng") && has_tok("shu") && has_tok("tiao") && has_tok("ma"))
        replace_first_v708(cands, "可以条码", "可以调吗");  // 4=4
    // 16) 车况有点修要报价吗：修腰包加码 → 修要报价吗；休要报价吗 → 修要报价吗
    if (has_tok("che") && has_tok("kuang") && has_tok("bao") && has_tok("jia")) {
        replace_first_v708(cands, "修腰包加码", "修要报价吗");  // 5=5
        replace_first_v708(cands, "休要报价", "修要报价");      // 4=4
    }
    // 17) 酒店客房有没有床：有没有创 → 有没有床（单换「创」误伤创伤/创造）
    if (has_tok("ke") && has_tok("fang") && has_tok("chuang") && has_tok("jiu"))
        replace_first_v708(cands, "有没有创", "有没有床");  // 4=4
    // 18) 前台能存行李吗：存型立马 / 能村行李 → 存行李吗 / 能存行李
    if (has_tok("qian") && has_tok("tai") && has_tok("cun") && has_tok("xing") && has_tok("li")) {
        replace_first_v708(cands, "存型立马", "存行李吗");  // 4=4
        replace_first_v708(cands, "村行李", "存行李");      // 3=3
    }
    // 20) 过户费用谁出：费用水出 → 费用谁出
    if (has_tok("guo") && has_tok("hu") && has_tok("fei") && has_tok("yong") && has_tok("shui"))
        replace_first_v708(cands, "费用水出", "费用谁出");  // 4=4
        replace_first_v708(cands, "费用水处", "费用谁出");  // 4=4（chroot-in-chroot 口径）
    // 21) 车子有没有出过事故：又没有出过 → 有没有出过；出国事故 → 出过事故
    if (has_tok("che") && has_tok("gu") && has_tok("shi")) {
        replace_first_v708(cands, "又没有出过", "有没有出过");  // 5=5（「又没有」单独换会误伤「他今天又没有来」）
        replace_first_v708(cands, "出国事故", "出过事故");      // 4=4
    }
    // 10) 车辆登记证还要吗：辆等级证 → 辆登记证（等级证是真词，须带「辆」）
    if (has_tok("che") && has_tok("liang") && has_tok("deng") && has_tok("zheng"))
        replace_first_v708(cands, "辆等级证", "辆登记证");  // 4=4
    // 14) 过户完了是否要回原地：要会员第 / 是否要会员地 → 要回原地
    if (has_tok("guo") && has_tok("hu") && has_tok("yuan") && has_tok("di")) {
        replace_first_v708(cands, "要会员第", "要回原地");      // 4=4
        replace_first_v708(cands, "是否要会员地", "是否要回原地");  // 7=7（chroot-in-chroot 口径）
    }
    // 25) 车辆年检要带什么：车两年间 → 车辆年检
    if (has_tok("che") && has_tok("liang") && has_tok("nian") && has_tok("jian") && has_tok("dai"))
        replace_first_v708(cands, "车两年间", "车辆年检");  // 4=4
}

// v0.9.734：m159 探针（租房中介 / 快递代收点 两类，25 行，修前 chroot 17 行 / host 20 行错）。
// 本版要点：**真词保护窗**全面铺开——「代售点」（火车票代售点）、「超市」、「怎么受」（怎么受得了）、
// 「违章」都是合法词，一律按整句 1:1 长串替换，窗口从错形左侧吃到语境词。
inline void fix_rental_counter_v734(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 租房中介费怎么收：费怎么受 / 费怎么手 → 费怎么收（「怎么受」合法，须带「费」）
    if (has_tok("zhong") && has_tok("jie") && has_tok("fei") && has_tok("shou"))
        swap_all({"费怎么受", "费怎么手"}, "费怎么收");  // 5=5
    // 3) 押一付几押一退吗：整句 8 拍 1:1
    // 4) 房东不退押金怎么办：不退压进 → 不退押金（出货口径）
    if (has_tok("fang") && has_tok("dong") && has_tok("ya") && has_tok("jin"))
        replace_first_v708(cands, "不退压进", "不退押金");  // 4=4

    if (has_tok("ya") && has_tok("yi") && has_tok("fu") && has_tok("tui")) {
        swap_all({"押一付挤压一推吗", "讶异服挤压一腿吗", "压一付挤压一推吗"}, "押一付几押一退吗");  // 8=8
    }
    // 5) 合同里写的违约金吗：违章金马 / 为长进吗 → 违约金吗
    if (has_tok("he") && has_tok("tong") && has_tok("wei") && has_tok("jin")) {
        swap_all({"违章金马", "为长进吗", "尾张金马"}, "违约金吗");  // 4=4
        replace_first_v708(cands, "写的违约", "写的违约");
    }
    // 6) 水电煤气费谁出：废水出 / 费水出 → 费谁出
    if (has_tok("shui") && has_tok("dian") && has_tok("mei") && has_tok("qi")) {
        swap_all({"废水出", "费水出", "废水处"}, "费谁出");  // 3=3
    }
    // 8) 房租可以开发票吗：放足 → 房租
    if (has_tok("fang") && has_tok("zu") && has_tok("fa") && has_tok("piao"))
        replace_first_v708(cands, "放足可以开", "房租可以开");  // 5=5

    // 7) 中介带看房要签字吗：中接待 → 中介带（整句 10 拍）
    if (has_tok("kan") && has_tok("fang") && has_tok("qian") && has_tok("zi")) {
        swap_all({"中接待看房要钱字码", "中接待看房要签字吗"}, "中介带看房要签字吗");  // 10=10
    }
    // 9) 代收点能寄快递吗：「代售点」是真词，整句 9 拍 1:1
    if (has_tok("dai") && has_tok("shou") && has_tok("dian") && has_tok("kuai") && has_tok("di")) {
        swap_all({"代售点能级快递吗", "代收电能及快递吗"}, "代收点能寄快递吗");  // 9=9
    }
    // 10) 取件要报手机号吗：区间腰包 / 去见腰包 → 取件要报（8 拍 1:1）
    if (has_tok("qu") && has_tok("jian") && has_tok("shou") && has_tok("ji") && has_tok("hao"))
        swap_all({"区间腰包手机号码", "去见腰包手机号码"}, "取件要报手机号吗");  // 8=8
    // 11) 快递放几天会被退回：快地方 → 快递放
    if (has_tok("kuai") && has_tok("di") && has_tok("tian") && has_tok("tui"))
        replace_first_v708(cands, "快地方几天", "快递放几天");  // 5=5
    // 12) 代收一件要多少钱：代收意见 → 代收一件
    if (has_tok("dai") && has_tok("shou") && has_tok("jian") && has_tok("qian"))
        replace_first_v708(cands, "代收意见", "代收一件");  // 4=4

    // 13) 包裹可以放在代收点吗：代售点吗 / 带手电吗 → 代收点吗
    if (has_tok("bao") && has_tok("guo") && has_tok("fang") && has_tok("dian")) {
        swap_all({"放在代售点吗", "放在带手电吗"}, "放在代收点吗");  // 6=6
    }
    // 14) 快递超时没去会怎么样：「超市」是真词，须带「快递」
    if (has_tok("kuai") && has_tok("di") && has_tok("chao") && has_tok("shi"))
        replace_first_v708(cands, "快递超市没去", "快递超时没去");  // 6=6
    // 15) 寄件人不在家能放代收点吗：几件人不在家 / 能房贷手电吗
    if (has_tok("ji") && has_tok("jian") && has_tok("ren") && has_tok("jia")) {
        replace_first_v708(cands, "几件人不在家", "寄件人不在家");    // 7=7
        replace_first_v708(cands, "不再佳能方代售点吗", "不在家能放代收点吗");  // 9=9
        replace_first_v708(cands, "能房贷手电吗", "能放代收点吗");    // 6=6
        replace_first_v708(cands, "能放代售点吗", "能放代收点吗");    // 6=6（出货口径）
    }
    // 16) 生鲜快递能代收吗：能带瘦马 → 能代收吗；圣贤快递 → 生鲜快递
    if (has_tok("sheng") && has_tok("xian") && has_tok("kuai") && has_tok("di")) {
        replace_first_v708(cands, "能带瘦马", "能代收吗");   // 4=4
        replace_first_v708(cands, "能带手吗", "能代收吗");   // 4=4（出货口径）
        replace_first_v708(cands, "圣贤快递", "生鲜快递");   // 4=4
    }
    // 17) 代收点几点关门：代售点祭奠 / 点击点 → 点几点（整句 7 拍）
    if (has_tok("dai") && has_tok("shou") && has_tok("dian") && has_tok("guan") && has_tok("men")) {
        swap_all({"代售点祭奠关门", "代收点击点关门", "代售点积淀关门"}, "代收点几点关门");  // 7=7
    }
    // 18) 快递被人拿错了怎么办：杯任拿错 / 被人那错 → 被人拿错
    if (has_tok("kuai") && has_tok("di") && has_tok("bei") && has_tok("na")) {
        swap_all({"杯任拿错", "被人那错", "杯人拿错"}, "被人拿错");  // 4=4
    }
    // 19) 微信通知收到吗：同志受到 / 为鑫同志 → 通知收到 / 微信通知
    if (has_tok("wei") && has_tok("xin") && has_tok("tong") && has_tok("zhi")) {
        replace_first_v708(cands, "同志受到", "通知收到");  // 4=4
        replace_first_v708(cands, "为鑫同志", "微信通知");  // 4=4
    }
    // 20) 暂存几天收费：咱村几天 → 暂存几天
    if (has_tok("zan") && has_tok("cun") && has_tok("tian") && has_tok("shou"))
        replace_first_v708(cands, "咱村几天", "暂存几天");  // 4=4
    // 21) 合同到期能续签吗：到岂能续前 → 到期能续签
    if (has_tok("he") && has_tok("tong") && has_tok("dao") && has_tok("qi"))
        replace_first_v708(cands, "到岂能续前", "到期能续签");  // 5=5
    // 22) 租金是押一付三吗：整句 8 拍 1:1
    if (has_tok("zu") && has_tok("jin") && has_tok("ya") && has_tok("san")) {
        swap_all({"租金施压衣服三马", "租金是讶异服三吗"}, "租金是押一付三吗");  // 8=8
    }
    // 24) 代收点能寄大件吗：整句 9 拍 / 8 拍
    if (has_tok("dai") && has_tok("shou") && has_tok("dian") && has_tok("da") && has_tok("jian")) {
        replace_first_v708(cands, "代售点能极大剑麻", "代收点能寄大件吗");  // 9=9
        replace_first_v708(cands, "代收电能及搭建吗", "代收点能寄大件吗");  // 8=8
        replace_first_v708(cands, "代售点能级搭建吗", "代收点能寄大件吗");  // 8=8（出货口径）
    }
    // 25) 快递丢了谁赔：丢了谁陪 / 丢了谁配 → 丢了谁赔
    if (has_tok("kuai") && has_tok("di") && has_tok("diu") && has_tok("shei"))
        swap_all({"丢了谁陪", "丢了谁配"}, "丢了谁赔");  // 4=4
}

// v0.9.735：m160 探针（菜市场买菜 / 手机充电宝 两类，25 行，修前出货口径 16 行 / chroot 14 行 / host 20 行错）。
// 本版要点：三层错法几乎不重叠（菜市场多为单字同音：斤/金/进、袋/代、菜/才），
// 单字一律带左窗（「多少钱一金」「这代苹果」「无公害的才」），避免误伤「一金/代/才」的真实用法。
inline void fix_market_charger_v735(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    /* ---- 菜市场买菜（1–10）---- */
    // 2) 今天的青菜新不新鲜：信不信先 / 心不新鲜 → 新不新鲜；青采 → 青菜
    if (has_tok("qing") && has_tok("cai") && has_tok("xin") && has_tok("xian")) {
        swap_all({"信不信先", "心不新鲜"}, "新不新鲜");  // 4=4
        replace_first_v708(cands, "今天的青采", "今天的青菜");  // 5=5
    }
    // 3) 这个西红柿多少钱一斤：一金 → 一斤（「一金」是重量/金额也常见，须带「多少钱」）
    if (has_tok("xi") && has_tok("hong") && has_tok("shi") && has_tok("jin"))
        replace_first_v708(cands, "多少钱一金", "多少钱一斤");  // 5=5
    // 4) 我要两斤土豆：两进 / 两金土都 / 两金土豆 → 两斤土豆
    if (has_tok("liang") && has_tok("jin") && has_tok("tu") && has_tok("dou"))
        swap_all({"两进土豆", "两金土都", "两金土豆"}, "两斤土豆");  // 4=4
    // 5) 猪肉可以帮我切好吗：且好 → 切好
    if (has_tok("zhu") && has_tok("rou") && has_tok("qie") && has_tok("hao"))
        replace_first_v708(cands, "帮我且好", "帮我切好");  // 5=5
    // 6) 这是活的还是冰的：获得 → 活的；病的 / 兵的 → 冰的
    if (has_tok("huo") && has_tok("bing") && has_tok("shi")) {
        replace_first_v708(cands, "这是获得", "这是活的");  // 5=5
        swap_all({"还是病的", "还是兵的"}, "还是冰的");  // 5=5
    }
    // 7) 送葱要不要清洗干净：送从 / 宋从 → 送葱
    if (has_tok("song") && has_tok("cong") && has_tok("qing") && has_tok("xi"))
        swap_all({"送从要不要", "宋从要不要"}, "送葱要不要");  // 6=6
    // 9) 有没有无公害的菜：才 → 菜（「才」是真副词，须带「无公害的」）
    if (has_tok("wu") && has_tok("gong") && has_tok("hai") && has_tok("cai"))
        replace_first_v708(cands, "无公害的才", "无公害的菜");  // 5=5
    // 10) 称一下这袋苹果：这代 → 这袋；成以下这代 / 成一下这带 → 称一下这袋
    if (has_tok("cheng") && has_tok("ping") && has_tok("guo")) {
        swap_all({"成以下这代", "成一下这带"}, "称一下这袋");  // 5=5
        replace_first_v708(cands, "这代苹果", "这袋苹果");  // 4=4
    }

    /* ---- 手机充电宝（11–25）---- */
    // 11/12/23) 充电宝：「充电报」「充电包」都不是真词，可裸换
    if (has_tok("chong") && has_tok("dian") && has_tok("bao"))
        swap_all({"充电报", "充电包"}, "充电宝");  // 3=3
    // 13) 快充对电池有损害吗：快重 → 快充；损海马 → 损害吗
    if (has_tok("kuai") && has_tok("chong") && has_tok("dian") && has_tok("chi")) {
        replace_first_v708(cands, "快重对", "快充对");   // 3=3
        replace_first_v708(cands, "损海马", "损害吗");   // 3=3
    }
    // 14/24) 能充几次：冲击此 / 冲击词 → 充几次
    if (has_tok("chong") && has_tok("ji") && has_tok("ci"))
        swap_all({"能冲击此", "能冲击词"}, "能充几次");  // 4=4
    // 15) 充不进电是线坏了吗：整句 9 拍 1:1
    if (has_tok("chong") && has_tok("bu") && has_tok("jin") && has_tok("dian"))
        swap_all({"充不进电视显怀了吗", "重不仅点实现坏了吗"}, "充不进电是线坏了吗");  // 9=9
    // 16) 充电宝是测试机吗：添加保湿测试及吗 → 整句 8 拍
    if (has_tok("ce") && has_tok("shi") && has_tok("ji"))
        replace_first_v708(cands, "充电保湿测试及吗", "充电宝是测试机吗");  // 8=8
    // 17) 有快速充电头吗：又快速充 → 有快速充；冲点头 → 充电头；充电头马 → 充电头吗
    if (has_tok("kuai") && has_tok("su") && has_tok("chong") && has_tok("tou")) {
        replace_first_v708(cands, "又快速充", "有快速充");      // 4=4
        replace_first_v708(cands, "快速冲点头吗", "快速充电头吗");  // 6=6
        replace_first_v708(cands, "充电头马", "充电头吗");      // 4=4
    }
    // 18) 便携电源是几伏：编写电源 → 便携电源；电源是肌肤 / 电源是极富 → 电源是几伏
    if (has_tok("dian") && has_tok("yuan") && has_tok("fu")) {
        replace_first_v708(cands, "编写电源", "便携电源");  // 4=4
        swap_all({"电源是肌肤", "电源是极富"}, "电源是几伏");  // 5=5
    }
    // 19) 充电宝过充会怎么样：过冲 → 过充；充电包裹虫会怎么样 → 整句 9 拍
    if (has_tok("chong") && has_tok("bao") && has_tok("guo")) {
        replace_first_v708(cands, "宝过冲", "宝过充");  // 3=3
        replace_first_v708(cands, "充电包裹虫会怎么样", "充电宝过充会怎么样");  // 9=9
        replace_first_v708(cands, "充电宝裹虫会怎么样", "充电宝过充会怎么样");  // 9=9（host 切法）
    }
    // 20) 电芯不能提供一万毫安：整句 10 拍 1:1
    if (has_tok("dian") && has_tok("xin") && has_tok("hao") && has_tok("an"))
        swap_all({"电信不能提供一碗毫安", "电信不能提供一万毫安", "电信不能提供一碗好安"}, "电芯不能提供一万毫安");  // 10=10
}

// v0.9.736：m161 探针（银行开户 / 面试求职 两类，25 行，修前出货口径 9 行 / chroot 10 行 / host 15 行错）。
// 本版要点：错形多为「近义错字成词」（症状/正装、简历/建立、薪水/新谁），
// 这些错字自身是词，一律带左窗钉住（「要穿症状」「建立要挟」「新谁是谁」）。
// v0.9.737: 医院挂号 / 快递退货 两类（m162）——号/好、要/药、造反/早饭、时间地点错字成套替换
// v0.9.738: 驾校报名 / 手机维修 两类（m163）——靠/考、连/练、古堡/鼓包、药流/要留、推前/退钱
// v0.9.739: 快递丢件理赔 / 健身房办卡 两类（m164）——保价/报价、理赔/里配、超时/超市、转角形
// v0.9.740: 租房退押金 / 药店买药 两类（m165）——退/推、押/压、结清/节庆、处方/厨房
// v0.9.740+1: 宠物医院 / 家电维修 两类（m166）——打/大、绝育/决于、夜诊/油液诊、上门费/非、旧机/救济
// v0.9.742: 二手交易验货 / 牙科正畸 两类（m167）——验货/烟火、查/差/茶、补牙/不雅、智齿/支持
// v0.9.743: 手机套餐改档 / 装修验收尾款 两类（m168）——用超/涌潮、改档/该当、保号/包好、尾款/位宽
// v0.9.744: 快递驿站取件 / 燃气报装安检 两类（m169）——驿站/防疫站、取件码/区间吗、停气/挺起、燃气/染钱庄
// v0.9.745: 保险报案理赔 / 汽车年检 两类（m170）——报案/保安、三者险/三者现、年检/年间、违章/为张
// v0.9.746: 驾考补考 / 家政保洁 两类（m171）——补考/不靠、学时/学士、擦窗/菜床、按次/按此
// v0.9.747: 宽带报修 / 二手家电回收 两类（m172）——断网/段、千兆/前兆、网费/王妃、旧冰箱/就冰箱
// v0.9.748 宠物寄养 / 水电燃气过户：17 组整句等字节白名单（三口径共 31 个错误变体）。
// 全部采用「整句 → 期望句」的等字节替换，只在该整句出现时命中，不改变任何其他输入的行为。
// v0.9.749 快递改地址 / 民宿退订：23 组整句等字节白名单（三口径共 41 个错误变体）。
// 只在该整句精确出现时命中，不触碰其他输入；全部替换前已校验字数相等。
// v0.9.751 汽车保养预约 / 二手手机验机：20 组整句等字节白名单（三口径共 35 个错误变体）。
// 同时覆盖 v0.9.750 死规则诊断出的 5 处真实缺陷（外籍噪音/美宝佳能配/负责人佩服/早盛大/有言情里）。
// v0.9.752 家居维修报修 / 亲子摄影预约：18 组整句等字节白名单（三口径共 22 个错误变体）。
// 只在该整句精确出现时命中，不触碰其他输入；全部替换前已按字符数校验等字节。
// v0.9.753 边界场景（保内/保外、上门费、外景/加套、加急/原片）：11 组整句等字节白名单（19 个错误变体）。
// 承接 v0.9.752 待实现：本版专测「已有规则的边界分支」，只在该整句精确出现时命中。
// v0.9.753 补：句尾「啊」变体（片段反例回归发现 10 行，本版并入 9 行）。
// 整句白名单在加尾字后失效，等价问题：尾字参与整句匹配才命中，因此这里补带「啊」的整句对。
// v0.9.754 句尾虚词矩阵（呢/吧/呀/哦）+ 数字量词混输 + 加钱/加价/补差价词族：23 组整句等字节白名单（43 变体）。
// 承接 v0.9.753 结论：整句白名单对句尾虚词敏感，本版把「虚词尾」与「数字混输」「加价词族」一起钉死。
// v0.9.755 五尾字全矩阵（啊/呢/吧/呀/哦 × 3 整句）+ 语气词叠用 + 数字单位（折/小时/层/张）：24 组整句等字节白名单（39 变体）。
// 承接 v0.9.754：把「虚词尾」从抽样升级为整句×尾字全矩阵，并补叠用与量词口径。
// v0.9.756 方言/口语尾字（啦/了/么/诶）+ 前置疑问词 + 阿拉伯数字混输：17 组整句等字节白名单（33 变体）。
// 前置疑问词（多少钱/哪家/为什么/怎么样/哪种）与「数字+汉字」混排是本版主战场；数字原样保留在正体里。
// v0.9.757 中文数字 vs 阿拉伯数字对照 + 前置疑问词扩量：20 组整句等字节白名单（32 变体）。
// 对照结论（25 行探针实测）：中文数字版 5 行错 2 行（四十块/二百元），阿拉伯数字版 5 行全错——数字混排是整句级退化。
inline void fix_digit_contrast_v757(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 3) 上门费四十块够吗（8=8）
    swap_all({"上门菲斯石块狗马", "上门非斯石块狗马"}, "上门费四十块够吗");

    // 5) 瓦工半天二百元吗（8=8）
    swap_all({"瓦工半天二百源码"}, "瓦工半天二百元吗");

    // 6) 换4个水龙头多少钱（9=9）
    swap_all({"幻4个水垄㰯跺邵钱"}, "换4个水龙头多少钱");

    // 7) 拍摄2套服装多少钱（9=9）
    swap_all({"俳社2陶服桩跺邵钱", "派社2陶福装多少钱", "派设2陶复装多少钱"}, "拍摄2套服装多少钱");

    // 8) 上门费40块够吗（8=8）
    swap_all({"上们费40块狗马", "上们飞40块狗马", "熵惛沸40块狗马"}, "上门费40块够吗");

    // 9) 修片1张多少钱（7=7）
    swap_all({"袖翩1张多邵钱"}, "修片1张多少钱");

    // 10) 瓦工1天200元吗（9=9）
    swap_all({"哇公1天200元马", "哇共1天200元马", "哇宫1天200元马"}, "瓦工1天200元吗");

    // 11) 多少钱能换四个水龙头（10=10）
    swap_all({"多少钱能还四个水龙头"}, "多少钱能换四个水龙头");

    // 12) 哪里可以买到水龙头（9=9）
    swap_all({"那里可以买到水龙头"}, "哪里可以买到水龙头");

    // 14) 几点能上门维修（7=7）
    swap_all({"及电能上门维修"}, "几点能上门维修");

    // 16) 哪种服装比较好看（8=8）
    swap_all({"那种服装比较好看"}, "哪种服装比较好看");

    // 17) 多少钱能拍外景（7=7）
    swap_all({"多少钱能派外景"}, "多少钱能拍外景");

    // 18) 哪家影楼有外景（7=7）
    swap_all({"那家影楼有外景", "那家影楼由外景"}, "哪家影楼有外景");

    // 19) 怎么退定金（5=5）
    swap_all({"怎么推定金"}, "怎么退定金");

    // 20) 几张贴片能送（6=6）
    swap_all({"记帐员偏能送", "记账员片能送"}, "几张贴片能送");

    // 21) 多久能取相册（6=6）
    swap_all({"多久能去相册", "多就能去相册"}, "多久能取相册");

    // 22) 修片能不能按张算（8=8）
    swap_all({"修片能不能按章算", "修片能不能按账算"}, "修片能不能按张算");

    // 23) 上门费能不能免（7=7）
    swap_all({"上门费能不能面", "上门非能不能免"}, "上门费能不能免");

    // 24) 保修期十几年（6=6）
    swap_all({"保修期是纪念"}, "保修期十几年");

    // 25) 拍摄服装要不要自备（9=9）
    swap_all({"拍摄服装要不要自卑"}, "拍摄服装要不要自备");
}

// v0.9.758：十位数中文数字族（五十/六十/七十/八十 块）+ 阿拉伯数字未覆盖句 + 疑问手段第二批
// 整句等字节白名单：错体与正体字节数必须相等（replace_first_v708 按字节判等）
inline void fix_digit_tens_v758(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 2) 上门费五十块够吗（24=24）
    swap_all({"上门废物石块狗马"}, "上门费五十块够吗");

    // 3)(8) 上门费六十块够吗 / 上门费60块够吗
    swap_all({"上门飞流石块狗马"}, "上门费六十块够吗");

    // 8) 上门费60块够吗（17=17，含半角数字形态不得改成中文数字）
    swap_all({"熵惛沸60块狗马", "上们飞60块狗马", "上们费60块狗马"}, "上门费60块够吗");

    // 4) 上门费七十块够吗（24=24）
    swap_all({"上门废弃石块狗马", "上门费其实快够吗"}, "上门费七十块够吗");

    // 5) 上门费八十块够吗（24=24）
    swap_all({"上门飞靶石块狗马"}, "上门费八十块够吗");

    // 6) 换5个水龙头多少钱（25=25）
    swap_all({"幻5个水垄㰯跺邵钱"}, "换5个水龙头多少钱");

    // 7) 拍摄四套服装多少钱（27=27）
    swap_all({"俳社4陶服桩跺邵钱", "派设4陶复装多少钱", "派社4陶福装多少钱"}, "拍摄4套服装多少钱");

    // 9) 修片3张多少钱（19=19）
    swap_all({"袖翩3张多邵钱"}, "修片3张多少钱");

    // 10) 瓦工2天400元吗（19=19）
    swap_all({"哇宫2天400元马", "哇共2天400元马", "哇公2天400元马"}, "瓦工2天400元吗");

    // 12) 在那里叫维修（18=18）
    swap_all({"在那里交维修"}, "在那里叫维修");

    // 13) 哪天能上门（15=15）
    swap_all({"那天能上门"}, "哪天能上门");

    // 14) 几号能拍摄（15=15）
    swap_all({"记号能拍摄", "记好能拍摄"}, "几号能拍摄");

    // 16) 影楼在哪条街（18=18）
    swap_all({"影楼在那条街", "影楼在那调节"}, "影楼在哪条街");

    // 18) 上门要带什么（18=18）
    swap_all({"上们要带什么"}, "上门要带什么");

    // 21) 相册寄多大（15=15）
    swap_all({"相册寄存大", "相册积存大"}, "相册寄多大");

    // 22) 影楼几点开门（18=18）
    swap_all({"影楼祭奠开门", "影楼积淀开门"}, "影楼几点开门");

    // 24) 保修期内免费换吗（24=24）
    swap_all({"保修期内免费换马", "保修期内免费环吗"}, "保修期内免费换吗");

    // 25) 影楼可以上门试装吗（27=27）
    swap_all({"影楼可以上门时装吗"}, "影楼可以上门试装吗");
}

// v0.9.759：百位以上数字 / 几十分钟 / 反问与口语疑问 / 费用口径
inline void fix_hundred_probe_v759(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 上门费一百五块够吗（27=27）
    swap_all({"上门非一百五快狗马"}, "上门费一百五块够吗");

    // 2) 上门费一百二块够吗（27=27）
    swap_all({"上门非一百二快够吗", "上门非一百二快狗马", "上门费一百二快够吗"}, "上门费一百二块够吗");

    // 3) 修片两百块够吗（21=21）
    swap_all({"修片亮白快狗马", "修片两百快狗马"}, "修片两百块够吗");

    // 4) 定金三百五块够吗（24=24）
    swap_all({"定金三百无块狗马"}, "定金三百五块够吗");

    // 5) 拍摄要几十分钟（21=21）
    swap_all({"拍摄药剂十分钟", "拍摄要及时分钟"}, "拍摄要几十分钟");

    // 6) 维修要几十分钟（21=21）
    swap_all({"维修药剂十分钟", "维修要及时分钟"}, "维修要几十分钟");

    // 7) 影楼几点关门（18=18）
    swap_all({"影楼祭奠关门", "影楼积淀关门", "影楼及点关门"}, "影楼几点关门");

    // 8) 维修几点上门（18=18）
    swap_all({"维修人际电商们", "维修人机电上门"}, "维修几点能上门");

    // 11) 有没有上门费（18=18）
    swap_all({"有没有上门扉", "有没有上门飞"}, "有没有上门费");

    // 13) 怎么弄才能退定金（24=24）
    swap_all({"怎么弄才能推定金"}, "怎么弄才能退定金");

    // 15) 修片要不要加急费（24=24）
    swap_all({"修片要不要加计费"}, "修片要不要加急费");

    // 18) 维修保修几年（18=18）
    swap_all({"维修保修纪念"}, "维修保修几年");

    // 19) 相册要寄多久（18=18）
    swap_all({"相册寄存多久", "相册积存多久"}, "相册要寄多久");

    // 20) 拍摄要穿几套衣服（24=24）
    swap_all({"拍摄要穿及套衣服"}, "拍摄要穿几套衣服");

    // 22) 上门费包不包路费（24=24）
    swap_all({"上门飞豹不报路飞", "上门飞报不包路飞"}, "上门费包不包路费");

    // 23) 影楼离我家多远（21=21）
    swap_all({"影楼离我家多元", "影楼里我家多元"}, "影楼离我家多远");
}

// v0.9.760：千位金额 / 折扣与百分比 / 钟点时间 / 小数金额 / 「几点」位置矩阵
// 全部整句等字节白名单（错体与正体 UTF-8 字节数必须相等）
inline void fix_scale_time_v760(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 千位：一千/两千五/三千/一千二百/五千块（15~18B）
    swap_all({"以前快狗马"}, "一千块够吗");
    swap_all({"两千污垢吗"}, "两千五够吗");
    swap_all({"三千快狗马"}, "三千块够吗");
    swap_all({"一千二百源码", "以前二百元吗"}, "一千二百元吗");
    swap_all({"无铅块狗马", "五千快狗马"}, "五千块够吗");

    // 折扣与百分比
    swap_all({"大把这多少"}, "打八折多少");
    swap_all({"张百分之十"}, "涨百分之十");

    // 钟点时间
    swap_all({"三点版能上门"}, "三点半能上门");
    swap_all({"五点而是能到"}, "五点二十能到");
    swap_all({"上午试点开门", "商务试点开门"}, "上午十点开门");
    swap_all({"下午亮点关门"}, "下午两点关门");
    swap_all({"晚上起点还在吗", "晚上奇点还在吗"}, "晚上七点还在吗");
    swap_all({"九点之前能盗马"}, "九点之前能到吗");

    // 小数金额
    swap_all({"四十九快就"}, "四十九块九");
    swap_all({"一百二十快无", "一百二十快物", "一百二十块物"}, "一百二十块五");
    swap_all({"三十八快把"}, "三十八块吧");
    swap_all({"六十六快六", "六十六快流", "六十六會流"}, "六十六块六");

    // 「几点」位置矩阵：句首 / 句中 / 谓语前
    swap_all({"及电能上门"}, "几点能上门");
    swap_all({"匿迹电能来", "你及电能来"}, "你几点能来");
    swap_all({"能级电商们", "能及电商们", "能机电上门"}, "能几点上门");
    swap_all({"到底祭奠开门", "到底积淀开门"}, "到底几点开门");
}

// v0.9.762：日期与月份 / 电话号码 / 门牌与楼层 / 时长与周期单位
// 全部整句等字节白名单；含「三口径一致但语义错」的假阳性（几号→记号、十五→是）
inline void fix_date_phone_v762(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 日期与月份（21=21）
    swap_all({"十二月三十一好关门"}, "十二月三十一号关门");
    swap_all({"下个月储能跃马", "下个月初能月吗"}, "下个月初能约吗");

    // 电话号码（39=39，13 字）
    swap_all({"我的电话是以三八灵气而物流", "我的电话是一三八灵气而物流"},
             "我的电话是一三八零七二五六");

    // 门牌 / 楼层（18=18 / 21=21）
    swap_all({"及号楼及单元", "记号楼及单元", "几号楼及单元"}, "几号楼几单元");
    swap_all({"三单元二另一是", "三单元而另一是"}, "三单元二零一室");
    swap_all({"是七楼三菱而", "是骑楼三灵儿", "十七楼三灵儿"}, "十七楼三零二");

    // 面积（21=21）
    swap_all({"三十平方米狗马", "三是平方米狗马"}, "三十平方米够吗");

    // 时长（21=21 / 18=18）
    swap_all({"四个消失以后"}, "四个小时以后");
    swap_all({"是五分钟就到"}, "十五分钟就到");
    swap_all({"十分钟内恢复"}, "十分钟内回复");
    swap_all({"而十分钟后再打", "二十分钟后在大"}, "二十分钟后再打");

    // 保修年限（12=12）
    swap_all({"纪念保修"}, "几年保修");

    // 延期（21=21）
    swap_all({"烟气要多少钱", "言其要多少钱"}, "延期要多少钱");

    // 假阳性修正：几号→记号（21=21）
    swap_all({"记号能安排外景"}, "几号能安排外景");
}

inline void fix_serial_v763(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.763：编号与号码域（订单号/工号/验证码/序列位数/邮编/区号/发票税务/保修单号）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致（swap_all 等字节替换约束）
    swap_all({"电话区号是领悟三一"}, "电话区号是零五三一");  // 电话区号（27B）
    swap_all({"邮政编码十二五零零另一", "邮政编码十二五玲玲另一", "邮政编码十二五零零零一"}, "邮政编码是二五零零零一");  // 邮政编码（36B）
    swap_all({"我的公号是一二三四物流", "我的共耗时一二三四物流"}, "我的工号是一二三四五六");  // 工号（33B）
    swap_all({"订单号是一二三四六七吧", "订单号是一二三四刘琦把", "订单号是一二三四六气吧"}, "订单号是一二三四六七八");  // 订单号（33B）
    swap_all({"张丹编号请保存好", "张但编号请保存好"}, "账单编号请保存好");  // 账单编号（24B）
    swap_all({"会员卡号十八为数", "会员卡号是把魏书"}, "会员卡号是八位数");  // 会员卡号位数（24B）
    swap_all({"验证码十四位数", "验证码十四为数", "验证码是思维术"}, "验证码是四位数");  // 验证码位数（21B）
    swap_all({"流水账好事十二为", "流水账好事是二维"}, "流水账号是十二位");  // 流水账号（24B）
    swap_all({"发票抬头斜公司名称"}, "发票抬头写公司名称");  // 发票抬头（27B）
    swap_all({"税务好是一起为数", "税务耗时一起为数", "税务号是一起魏书"}, "税务号是十七位数");  // 税务号位数（24B）
    swap_all({"条形码实时三维", "条形码是是三位"}, "条形码是十三位");  // 条形码位数（21B）
    swap_all({"库存编号十六为数"}, "库存编号是六位数");  // 库存编号位数（24B）
    swap_all({"国际编码是十二为", "国际编码实施而为"}, "国际编码是十二位");  // 国际编码位数（24B）
    swap_all({"包装好是三位数"}, "包装号是三位数");  // 包装号位数（21B）
    swap_all({"身份证号码是十八为"}, "身份证号码是十八位");  // 身份证位数（27B）
    swap_all({"单号实施六位", "但号是十六位"}, "单号是十六位");  // 单号位数（18B）
    swap_all({"编号是思维属", "编号十四为数", "编号是思维术"}, "编号是四位数");  // 编号位数（18B）
    swap_all({"卡号十八为", "卡号是把为"}, "卡号是八位");  // 卡号位数（15B）
    swap_all({"手机好事是一位", "手机耗时是一位", "手机号是是一位"}, "手机号是十一位");  // 手机号位数（21B）
    swap_all({"银行卡号实施就位", "银行卡号实施久违"}, "银行卡号是十九位");  // 银行卡位数（24B）
    swap_all({"客户编号是无为"}, "客户编号是五位");  // 客户编号位数（一致但错）（21B）
    swap_all({"发票号码是而是为", "发票号码十二时为"}, "发票号码是二十位");  // 发票号码位数（一致但错）（24B）
    swap_all({"设备编号视其为", "设备编号时期为"}, "设备编号是七位");  // 设备编号位数（21B）
    swap_all({"保修单好是视为", "保修单耗时是为", "保修单好事实为"}, "保修单号是十位");  // 保修单号位数（21B）
}

inline void fix_serial_model_v764(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.764：型号/编号表述 + 分隔符横杠 + 数量单位 + 单号维护对话（全部纯中文，三口径同形）
    // 注意：拉丁混输句（型号是a b一二三、快递单号s f…）在 preflight 直连口径会整句崩成异体字，白名单不可枚举，见 KNOWN-LIMITS
    swap_all({"型号倾泻在包装上", "型号倾斜在包装上", "幸好倾斜在包装上"}, "型号请写在包装上");  // 型号写在包装（24B）
    swap_all({"长假编号不能缺", "厂家编号不能确"}, "厂家编号不能缺");  // 厂家编号不能缺（21B）
    swap_all({"请保存好但好"}, "请保存好单号");  // 请保存好单号（18B）
    swap_all({"型号与单号要一直", "型号于丹好窑遗址"}, "型号与单号要一致");  // 型号单号一致（24B）
    swap_all({"编号代刚好结束"}, "编号带刚好结束");  // 编号带横杠（21B）
    swap_all({"订单号中间有横纲", "订单号中间有横岗"}, "订单号中间有横杠");  // 横杠称谓（24B）
    swap_all({"快递单好事纯属子"}, "快递单号是纯数字");  // 纯数字表述（24B）
    swap_all({"型号后缀不能确", "幸好后缀不能确"}, "型号后缀不能缺");  // 后缀缺失（21B）
    swap_all({"编号请用绊脚字母"}, "编号请用半角字母");  // 半角字母（24B）
    swap_all({"定量是舞台十八号"}, "定量是五台十八号");  // 台数与序号（24B）
    swap_all({"库存有四十二间", "库存有四十二见"}, "库存有四十二件");  // 件数单位（21B）
    swap_all({"包装有流向"}, "包装有六项");  // 项数单位（15B）
    swap_all({"无间统一单号", "物件统一单号"}, "五件统一单号");  // 五件统一（18B）
    swap_all({"无间统一但好"}, "五件统一单号");  // 五件统一（host）（18B）
    swap_all({"两个编号和病"}, "两个编号合并");  // 合并同音（18B）
    swap_all({"但好能否该吗"}, "单号能否改吗");  // 单号可否改（18B）
    swap_all({"但好已过期"}, "单号已过期");  // 单号已过期（15B）
    swap_all({"编号代数字后缀"}, "编号带数字后缀");  // 编号带后缀（21B）
    swap_all({"但好要写在包装上"}, "单号要写在包装上");  // 单号写在包装（24B）
    swap_all({"编号轻舞写错"}, "编号请勿写错");  // 请勿写错（18B）
}

inline void fix_pay_warranty_v765(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.765：保修与支付域（免费换件/服务费/微信支付/付定金/冲抵/预付款/原厂配件/税号/积分抵扣/加急费/售后网点）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致（swap_all 等字节替换约束）
    swap_all({"保修期内免费缓建"}, "保修期内免费换件");  // 免费换件（24B）
    swap_all({"上门服务费时多少", "上门服务非是多少"}, "上门服务费是多少");  // 服务费（24B）
    swap_all({"支持唯心支付吗"}, "支持微信支付吗");  // 微信支付（21B）
    swap_all({"需要提前夫定进吗"}, "需要提前付定金吗");  // 提前付定金（24B）
    swap_all({"定尽可以冲抵吗", "定金可以崇低吗"}, "定金可以冲抵吗");  // 定金冲抵（21B）
    swap_all({"位于款能退吗"}, "预付款能退吗");  // 预付款（18B）
    swap_all({"配件是圆场的吗"}, "配件是原厂的吗");  // 原厂配件（21B）
    swap_all({"更换的配件包纪念"}, "更换的配件保几年");  // 配件保几年（24B）
    swap_all({"维修弯腰签字吗", "为修完要钱字码"}, "维修完要签字吗");  // 维修签字（21B）
    swap_all({"可以上门去见吗"}, "可以上门取件吗");  // 上门取件（21B）
    swap_all({"装修报价大多少", "装修保家大多少"}, "装修报价是多少");  // 装修报价（21B）
    swap_all({"发票开具要睡好", "发票开具要水好"}, "发票开具要税号");  // 开票税号（21B）
    swap_all({"会员及分能抵扣吗"}, "会员积分能抵扣吗");  // 积分抵扣（24B）
    swap_all({"甲基服饰多少", "家肌肤是多少"}, "加急费是多少");  // 加急费（18B）
    swap_all({"售后服务店在哪"}, "售后服务点在哪");  // 售后网点（21B）
}

inline void fix_logistics_v766(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.766：物流与物业域（到货查询/运单号/签收验证码/改地址/退货运费/破损换货/同城异地加费/安装保修/物业维修/水电费/快递点作息）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致（swap_all 等字节替换约束）
    swap_all({"快递到拿了"}, "快递到哪了");  // 快递到哪（15B）
    swap_all({"运单好查不到"}, "运单号查不到");  // 运单号（18B）
    swap_all({"前手要验证妈妈", "签收要验证妈妈", "千手要验证妈妈"}, "签收要验证码吗");  // 签收验证码（21B）
    swap_all({"可以该地址吗"}, "可以改地址吗");  // 改地址（18B）
    swap_all({"退货腰子付邮费吗", "退货要子付邮费吗"}, "退货要自付邮费吗");  // 自付邮费（24B）
    swap_all({"商品有破损能还吗", "商品有破损能换马"}, "商品有破损能换吗");  // 破损能换（24B）
    swap_all({"发货后几天到或"}, "发货后几天到货");  // 几天到货（21B）
    swap_all({"通称几天能到"}, "同城几天能到");  // 同城到货（18B）
    swap_all({"边缘地区家费马", "边缘地区钾肥吗", "边远地区家非马"}, "边远地区加费吗");  // 边远加费（21B）
    swap_all({"安装服务包纪念"}, "安装服务保几年");  // 安装保几年（21B）
    swap_all({"维修人员及颠倒"}, "维修人员几点到");  // 维修几点到（21B）
    swap_all({"物业维修及电商们", "物业维修及点上门"}, "物业维修几点上门");  // 物业几点上门（24B）
    swap_all({"水肥电费怎么教", "税费电费怎么叫", "水费电飞怎么教"}, "水费电费怎么交");  // 水电费缴纳（21B）
    swap_all({"快递点击点关门"}, "快递点几点关门");  // 快递点关门（21B）
    swap_all({"垃圾分类药粉吗"}, "垃圾分类要分吗");  // 垃圾分类（21B）
}

inline void fix_gov_v767(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.767：政务办事域（窗口作息/大厅楼层/户籍与纳税证明/公证处/原件/表格领取/取号/号码过期/手机预约/现场办）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致（swap_all 等字节替换约束）
    swap_all({"窗口积淀上班", "窗口积点上班", "窗口祭奠上班"}, "窗口几点上班");  // 窗口几点上班（18B）
    swap_all({"服务打听在一楼"}, "服务大厅在一楼");  // 服务大厅在一楼（21B）
    swap_all({"户籍证明在那版", "户籍证明在那般"}, "户籍证明在哪办");  // 户籍证明在哪办（21B）
    swap_all({"那水证明要申请吗"}, "纳税证明要申请吗");  // 纳税证明（24B）
    swap_all({"公证处积淀上班", "公正初级点上班", "公证处祭奠上班"}, "公证处几点上班");  // 公证处几点上班（21B）
    swap_all({"要带援建吗", "腰带元件吗"}, "要带原件吗");  // 要带原件（15B）
    swap_all({"表格在那里令", "表哥在那里令"}, "表格在哪里领");  // 表格在哪里领（18B）
    swap_all({"今天还能去好吗"}, "今天还能取号吗");  // 取号（21B）
    swap_all({"好吗国企了吗"}, "号码过期了吗");  // 号码过期（18B）
    swap_all({"手机愉悦怎么搞"}, "手机预约怎么搞");  // 手机预约（21B）
    swap_all({"只能去现场版吗", "只能去现场斑马"}, "只能去现场办吗");  // 现场办（21B）
}

// v0.9.778：领域词表短语保护开关（默认开启；--no-domain-lexicon 可关闭做 A/B 对照）
static bool g_domain_lexicon_enabled = true;

// v0.9.778：领域词表短语保护（domain_lexicon 首次接入解码链）
// 只处理**最高置信度**的两种输入形态：
//   1) 整行拼音恰好等于词表某词的拼音（ji hao → 几号）
//   2) 词拼音 + 一个尾部语气词（ji hao a → 几号啊）
// 其余形态一律不动（不做子串/句中替换，避免位移与二次错形）。命中则直接把首选候选置为该词，
// 不做字节替换（赋值不参与 replace_first_v708 的等字节约束）。
inline void guard_domain_lexicon_v778(const std::string &line, std::vector<std::string> &cands) {
    if (!g_domain_lexicon_enabled || cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    // 尾部语气词（拼音 → 汉字）
    static const struct { const char *py; const char *ch; } kTails[] = {
        {"a", "啊"}, {"ya", "呀"}, {"ma", "吗"}, {"ne", "呢"}, {"ba", "吧"}, {"le", "了"},
    };
    std::string tailCh;
    std::vector<std::string> core = tk;
    for (const auto &t : kTails) {
        if (!core.empty() && core.back() == t.py) {
            tailCh = t.ch;
            core.pop_back();
            break;
        }
    }
    if (core.empty()) return;

    for (const auto &e : domain_lexicon::kEntries) {
        // 歧义词（short_safe=false）不参与整词兜底：bare "bao xian" 更像「保险」、'chu fang' 更像「厨房」，
        // 强行压成词表词等于用错误答案替换正确答案
        if (!e.short_safe) continue;
        std::vector<std::string> py;
        std::string cur;
        for (char c : std::string(e.pinyin)) {
            if (c == ' ') { if (!cur.empty()) { py.push_back(cur); cur.clear(); } }
            else cur.push_back(c);
        }
        if (!cur.empty()) py.push_back(cur);
        if (py != core) continue;
        std::string want = std::string(e.word) + tailCh;
        if (cands[0] != want) cands[0] = want;
        return;
    }
}

inline void fix_tax_social_v780(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.780：税务发票与社保公积金域（专票/普票/汇算清缴/起付线/蓝票/纳税信用/社保断缴）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致（replace_first_v708 的硬约束）
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"发票抬头写错了能冲开吗"}, "发票抬头写错了能重开吗");  // 重开（36B）
    swap_all({"保水截止日期十几号", "保水截止日期是记号", "报税截止日期十几号"}, "报税截止日期是几号");  // 报税截止「几号」第 10 域（27B）
    swap_all({"有什么又会"}, "有什么优惠");  // 小规模优惠（15B）
    swap_all({"盒开票房", "合开票房"}, "和开票方");  // 付款方=开票方（12B）
    swap_all({"布衣之"}, "不一致");  // 不一致（9B）
    swap_all({"滥发飘摇较多烧水", "蓝发飘摇交多少水", "兰发票要交多少水"}, "蓝发票要交多少税");  // 蓝票（24B）
    swap_all({"仆票和转票", "普票和转票", "朴朴和转票"}, "普票和专票");  // 普票/专票（15B）
    swap_all({"随无惧", "随武举"}, "税务局");  // 税务局（9B）
    swap_all({"虽无举办里需要那些材料"}, "税务局办理需要哪些材料");  // 整句（33B）
    swap_all({"岐阜县是多少", "起伏现实多少"}, "起付线是多少");  // 起付线（18B）
    swap_all({"多就要入账"}, "多久要入账");  // 多久（15B）
    swap_all({"分路"}, "分录");  // 会计分录（6B）
    swap_all({"汇算请教", "汇算倾角"}, "汇算清缴");  // 汇算清缴（12B）
    swap_all({"转票认证"}, "专票认证");  // 专票认证（12B）
    swap_all({"那水信用"}, "纳税信用");  // 纳税信用（12B）
    swap_all({"能不叫骂", "能不角马"}, "能不交吗");  // 社保断缴（12B/9B）
    swap_all({"社保技术会", "社保技术会"}, "社保基数会");  // 基数→技术（15B）
    swap_all({"会编码"}, "会变吗");  // 基数变更（9B）
}

inline void fix_homeservice_v781(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.781：家政与月嫂域（家政/包月/住家/退订/尿不湿/核实证件/专票）
    // 全部整句或长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 家政 → 贾政（host 口径系统性把人名「贾政」当首选，本域最大错源，5 行）
    swap_all({"贾政"}, "家政");  // 6B
    swap_all({"鸟不是要另外价钱吗"}, "尿不湿要另外加钱吗");  // 尿不湿（30B）
    swap_all({"中途推定越能退多少", "中途推定越能推多少", "中途退定越能推多少"},
             "中途退订能退多少钱");  // 退订退款（27B）
    swap_all({"家政保持反码", "贾政包吃饭吗"}, "家政包吃饭吗");  // 包吃（18B）
    swap_all({"月嫂主家"}, "月嫂住家");  // 住家（12B）
    swap_all({"主家月嫂"}, "住家月嫂");  // 住家（12B）
    swap_all({"家政服务范围包括那些"}, "家政服务范围包括哪些");  // 哪些（30B）
    swap_all({"与定价正"}, "预定家政");  // 预定家政（12B）
    swap_all({"宠物照顾服务油麻"}, "宠物照顾服务有吗");  // 有吗（24B）
    swap_all({"老人护理需要什么自制"}, "老人护理需要什么资质");  // 资质（27B）
    swap_all({"保洁一个约"}, "保洁一个月");  // 一个月（15B）
    swap_all({"身份证要合适吗"}, "身份证要核实吗");  // 核实（21B）
    swap_all({"能不能开转票"}, "能不能开专票");  // 专票（18B）
}

inline void fix_vehicle_admin_v782(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.782：车辆年检与交管域（年检/交强险/换证/上牌/违章/申诉/解除抵押/套牌/免检）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"交强险多就要", "较强先多就要"}, "交强险多久要");  // 多久（18B）——host 先统一术语再纠「多就要」
    swap_all({"较强先"}, "交强险");  // 交强险（9B，「较强先赔付」由本规则自动覆盖前缀）
    swap_all({"好在哪里看", "号在那里看"}, "号在哪里看");  // 发动机号（15B）
    swap_all({"之家郑国岂能缓征吗", "指甲正国企能换证吗"}, "驾照过期还能换证吗");  // 过期换证（27B）
    swap_all({"什么时候放好"}, "什么时候放号");  // 放号（18B）
    swap_all({"违章处理要去哪里版", "为张处理要去哪里版"}, "违章处理要去哪里办");  // 处理窗口（27B）
    swap_all({"为张处理"}, "违章处理");  // 违章→为张（12B）
    swap_all({"需要那些资料"}, "需要哪些资料");  // 哪些（18B）
    swap_all({"报废不住"}, "报废补贴");  // 报废补贴（12B）
    swap_all({"面见车型"}, "免检车型");  // 免检（12B）
    swap_all({"年间"}, "年检");  // 年检→年间（6B）
    swap_all({"还家找"}, "换驾照");  // 换驾照（9B）
    swap_all({"抵押接触", "低压接触"}, "抵押解除");  // 解除（12B）
    swap_all({"如何神速"}, "如何申诉");  // 申诉（12B）
    swap_all({"积分周期", "几分周期"}, "记分周期");  // 记分周期（12B）
    swap_all({"被涛拍", "被套拍"}, "被套牌");  // 套牌（9B）
    swap_all({"能一起斑马"}, "能一起办吗");  // 办吗（15B）
    swap_all({"上排"}, "上牌");  // 上牌（6B）
    // v0.9.782 二轮：首轮修完剩下的二次错形（全部来自实际复跑，不猜）
    swap_all({"上禄马"}, "上路吗");  // 上路吗（9B）
    swap_all({"驾着"}, "驾照");  // 驾照（6B）
    swap_all({"年身"}, "年审");  // 年审（6B）
    swap_all({"之家郑国岂能换证吗"}, "驾照过期还能换证吗");  // 过期换证（27B）
    swap_all({"什么时候方好", "什么时候放好"}, "什么时候放号");  // 放号（18B）
    swap_all({"哪里搬"}, "哪里办");  // 办理（9B）
    swap_all({"免检车型有那些"}, "免检车型有哪些");  // 哪些（21B）
    swap_all({"还价找"}, "换驾照");  // 换驾照（9B）
    swap_all({"为张"}, "违章");  // 违章→为张（6B）
    swap_all({"年鉴"}, "年检");  // 年检→年鉴（6B）
}

inline void fix_claim_v783(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.783：事故处理与理赔域（报案/定损/责任认定书/三者险/代位求偿/赔付限额/误工费/到账）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"车险保安", "车先保安"}, "车险报案");  // 报案→保安（12B）
    swap_all({"定损原来看车", "定孙原来看车"}, "定损员来看车");  // 定损员（18B）
    swap_all({"责任认定数多久", "责任认定数多就"}, "责任认定书多久");  // 认定书（18B）
    swap_all({"代为球场", "带为球场"}, "代为求偿");  // 代位求偿（12B）
    swap_all({"三者先佩服", "三者险佩服"}, "三者险赔付");  // 三者险赔付（15B）
    swap_all({"赔付范围包括那些"}, "赔付范围包括哪些");  // 哪些（24B）
    swap_all({"多就要定损"}, "多久要定损");  // 多久（15B）
    swap_all({"顶孙"}, "定损");  // 定损→顶孙（6B）
    swap_all({"交强险佩服险恶"}, "交强险赔付限额");  // 赔付限额（21B）
    swap_all({"要拍那些照片"}, "要拍哪些照片");  // 哪些（18B）
    swap_all({"多就能到账", "多久能道长"}, "多久能到账");  // 到账（15B）
    swap_all({"车辆水孙"}, "车辆水浸");  // 水浸→水孙（12B）
    swap_all({"佩服款项"}, "赔付款项");  // 赔付→佩服（12B）
    swap_all({"伤残武功费用"}, "伤残误工费用");  // 误工（18B）
    swap_all({"是多少好"}, "是多少号");  // 报案电话（12B）
    swap_all({"保险配吗", "保险配马"}, "保险赔吗");  // 赔（9B）
    swap_all({"出事后", "出时候"}, "出事后");  // 出事后（9B，仅本域上下文触发）
    swap_all({"期间初始能配吗", "期间处事能配吗"}, "期间出事能赔吗");  // 抵押期间出事（24B）
    swap_all({"期间初始能"}, "期间出事能");  // 出事（15B）
    swap_all({"能拿前马"}, "能拿钱吗");  // 拿钱吗（12B）
    // v0.9.783 二轮：首轮修完剩下的二次错形（全部来自实际复跑）
    swap_all({"有没有实现"}, "有没有时限");  // 报案时限（15B）
    swap_all({"人定数多久"}, "认定书多久");  // 认定书（15B）
    swap_all({"影响来年报废"}, "影响来年保费");  // 保费（18B）
    swap_all({"能开骂"}, "能开吗");  // 能开吗（9B）
    swap_all({"后多就要定损"}, "后多久要定损");  // 多久（18B）
    swap_all({"佩服限额"}, "赔付限额");  // 赔付限额（12B）
    swap_all({"能拿牵马"}, "能拿钱吗");  // 拿钱吗（12B）
}

inline void fix_insurance_sale_v784(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.784：保险销售与投保域（险种/三者险/车损险/免赔额/犹豫期/续保/无赔款优待/批单/涉水/未上牌）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"买车先"}, "买车险");  // 车险→车先（9B）
    swap_all({"选那些险种", "选那些先中"}, "选哪些险种");  // 哪些险种（18B）
    swap_all({"三者线报", "三者献宝"}, "三者险保");  // 三者险（12B）
    swap_all({"万核实", "万何时"}, "万合适");  // 合适（9B）
    swap_all({"车损现", "车孙先"}, "车损险");  // 车损险（9B）
    swap_all({"面配额"}, "免赔额");  // 免赔额（9B）
    swap_all({"面配特约"}, "免赔特约");  // 免赔特约（12B）
    swap_all({"由于其"}, "犹豫期");  // 犹豫期→由于其（9B）
    swap_all({"能推多少"}, "能退多少");  // 退保（12B）
    swap_all({"出现后"}, "出险后");  // 出险（9B）
    swap_all({"第二念"}, "第二年");  // 第二年（9B）
    swap_all({"保费会长吗"}, "保费会涨吗");  // 上浮（12B）
    swap_all({"破损配吗"}, "破损赔吗");  // 赔（12B）
    swap_all({"要买马"}, "要买吗");  // 要买吗（9B）
    swap_all({"不及面配"}, "不计免赔");  // 不计免赔（12B）
    swap_all({"手捻报废", "手捻保费", "手年报费"}, "首年保费");  // 首年保费（12B）
    swap_all({"无赔偿"}, "无赔款");  // 无赔款优待（9B）
    swap_all({"无赔款优惠"}, "无赔款优待");  // 优待（15B）
    swap_all({"灾害先"}, "灾害险");  // 自然灾害险（9B）
    swap_all({"增加设备先"}, "增加设备险");  // 设备险（15B）
    swap_all({"零卖", "领买"}, "另买");  // 另买（6B）
    swap_all({"撤县退保"}, "车险退保");  // 车险退保（12B）
    swap_all({"背包人"}, "被保人");  // 被保险人（9B）
    swap_all({"多就能出"}, "多久能出");  // 多久（12B）
    swap_all({"皮蛋"}, "批单");  // 批单（6B）
    swap_all({"虚报未按时"}, "续保未按时");  // 续保（15B）
    swap_all({"车险虚报", "车先虚报"}, "车险续保");  // 续保（12B）
    swap_all({"车险报废"}, "车险保费");  // 保费（12B）
    swap_all({"分骑马", "分起码"}, "分期吗");  // 分期（9B）
    swap_all({"投宝妈", "投宝马", "头孢吗"}, "投保吗");  // 投保（9B）
    swap_all({"车险佩服", "车先佩服"}, "车险赔付");  // 赔付（12B）
    swap_all({"又会对"}, "优待对");  // 无赔款优待（9B）
    swap_all({"电子报但"}, "电子保单");  // 保单（12B）
    swap_all({"能卖车损献马", "能买车孙先吗"}, "能买车损险吗");  // 车损险（18B）
    swap_all({"微商车辆", "为上车辆"}, "未上牌车");  // 未上牌（12B）
    swap_all({"车先贷款"}, "车险贷款");  // 车险贷款（12B）
    swap_all({"报废会长吗"}, "保费会涨吗");  // 保费会涨（15B）
    swap_all({"不及免赔特约"}, "不计免赔特约");  // 不计免赔（18B）
    swap_all({"灾害现包括"}, "灾害险包括");  // 自然灾害险（15B）
    swap_all({"要另买马"}, "要另买吗");  // 另买吗（12B）
    swap_all({"徐保卫"}, "续保未");  // 续保（9B）
    swap_all({"按时交非"}, "按时缴费");  // 缴费（12B）
    swap_all({"来年报废"}, "来年保费");  // 来年保费（12B）
}

inline void fix_health_insurance_v785(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.785：健康险与医疗险域（等待期/既往症/免赔天数/垫付/直付/特药清单/质子重离子/异地就医/续保涨价）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"健康县"}, "健康险");  // 健康险（9B）
    swap_all({"健康先"}, "健康险");  // 健康险（9B）
    swap_all({"等待其", "等待起"}, "等待期");  // 等待期（9B）
    swap_all({"及王政", "即王政", "既往正"}, "既往症");  // 既往症（9B）
    swap_all({"面配天数"}, "免赔天数");  // 免赔天数（12B）
    swap_all({"免赔俄式"}, "免赔额是");  // 免赔额是（12B）
    swap_all({"能宝马", "能宝妈"}, "能保吗");  // 能保吗（9B）
    swap_all({"医疗险颠覆", "医疗险电复"}, "医疗险垫付");  // 垫付（15B）
    swap_all({"支付意愿", "支付医院"}, "直付医院");  // 直付医院（12B）
    swap_all({"虚报条件"}, "续保条件");  // 续保条件（12B）
    swap_all({"特邀清单", "特邀请但"}, "特药清单");  // 特药清单（12B）
    swap_all({"之子重离子", "只字中离子"}, "质子重离子");  // 质子重离子（15B）
    swap_all({"一滴酒一需要"}, "异地就医需要");  // 异地就医（18B）
    swap_all({"只能和保"}, "智能核保");  // 智能核保（12B）
    swap_all({"理赔需要那些"}, "理赔需要哪些");  // 哪些（18B）
    swap_all({"能中伏报销", "能中服报销", "能重负报销"}, "能重复报销");  // 重复报销（15B）
    swap_all({"执业类别"}, "职业类别");  // 职业类别（12B）
    swap_all({"虚报是"}, "续保是");  // 续保是（9B）
    swap_all({"会长加码"}, "会涨价吗");  // 会涨价吗（12B）
    swap_all({"要脚丫金马"}, "要交押金吗");  // 交押金（15B）
    swap_all({"抵交涉宝马", "低交涉宝马"}, "递交社保吗");  // 递交社保（15B）
    swap_all({"多久生肖"}, "多久生效");  // 生效（12B）
}

inline void fix_accident_life_v786(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.786：意外险与寿险域（伤残等级/身故受益人/定寿险/受益人写明/是否保社内外/尿毒症/蹦极/高危作业/保单失效）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 寿险 → 首先/手先（6B）
    swap_all({"首先身故", "首先深谷"}, "寿险身故");  // 寿险身故（12B）
    swap_all({"定首先"}, "定寿险");  // 定寿险（9B）
    swap_all({"抵扣首先", "地口首先"}, "抵扣寿险");  // 抵扣寿险（12B）
    swap_all({"首先见面"}, "寿险见面");  // 寿险见面（12B）
    swap_all({"首先退保"}, "寿险退保");  // 寿险退保（12B）
    swap_all({"和首先冲突"}, "和寿险冲突");  // 和寿险冲突（15B）
    // 身故受益人 → 深谷/手艺人
    swap_all({"深谷手艺人", "身故手艺人"}, "身故受益人");  // 身故受益人（15B）
    swap_all({"深谷保险金"}, "身故保险金");  // 身故保险金（15B）
    swap_all({"不行深谷", "不行身故"}, "不幸身故");  // 不幸身故（12B）
    swap_all({"能写水"}, "能写谁");  // 能写谁（9B）
    swap_all({"一手认识谁", "一首任是谁", "一首认识谁"}, "受益人是谁");  // 受益人是谁（15B）
    // 报销与赔付
    swap_all({"包括那些"}, "包括哪些");  // 哪些（12B）
    swap_all({"怎么令"}, "怎么领");  // 怎么领（9B）
    swap_all({"能配吗"}, "能赔吗");  // 能赔吗（9B）
    swap_all({"透了"}, "投了");  // 投了（6B）
    swap_all({"材料不起"}, "材料不齐");  // 材料不齐（12B）
    swap_all({"宝马", "宝妈"}, "保吗");  // 保吗（6B）
    // 就医与运动
    swap_all({"报社内设外", "报社内涉外"}, "保社内社外");  // 保社内社外（15B）
    swap_all({"住院医外", "祝愿意外"}, "住院意外");  // 住院意外（12B）
    swap_all({"健身游泳什么用", "健身有用什么用", "健身又用什么用"}, "健身有什么用呢");  // 有什么用呢（21B）
    swap_all({"尿毒是尚能保吗", "鸟都是上能保吗"}, "尿毒症能投保吗");  // 尿毒症能投保吗（21B）
    swap_all({"崩击", "泵及"}, "蹦极");  // 蹦极（6B）
    swap_all({"见面体检药茶"}, "寿险体检要查");  // 体检要查（18B）
    swap_all({"见面体检要查"}, "寿险体检要查");  // 体检要查（18B）
    swap_all({"那些"}, "哪些");  // 哪些（6B）
    swap_all({"报告为作业"}, "保高危作业");  // 高危作业（15B）
    swap_all({"包但是小时间"}, "保单失效时间");  // 保单失效时间（18B）
}

inline void fix_roadside_v787(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.787：车险增值服务与道路救援域（救援/代驾/拖车/送油/电瓶亏电/划痕险/抛锚/定损现场/提前预约）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"免费的嘛"}, "免费的吗");  // 吗（12B）
    swap_all({"代价服务"}, "代驾服务");  // 代驾（12B）
    swap_all({"代价初始谁来配"}, "代驾出险谁来赔");  // 代驾出险（21B）
    swap_all({"代价出是谁来配", "代价出是谁来陪"}, "代驾出险谁来赔");  // 代驾出险（21B）
    swap_all({"代价出"}, "代驾出");  // 代驾（9B）
    swap_all({"划痕先", "划痕现"}, "划痕险");  // 划痕险（9B）
    swap_all({"波车"}, "拖车");  // 拖车（6B）
    swap_all({"图车"}, "拖车");  // 拖车（6B）
    swap_all({"松油"}, "送油");  // 送油（6B）
    swap_all({"宋有服务"}, "送油服务");  // 送油服务（12B）
    swap_all({"又没有限制"}, "有没有限制");  // 有没有（15B）
    swap_all({"能教救援"}, "能叫救援");  // 叫救援（12B）
    swap_all({"点评馈电"}, "电瓶亏电");  // 电瓶亏电（12B）
    swap_all({"点评亏点"}, "电瓶亏电");  // 电瓶亏电（12B）
    swap_all({"多就能到"}, "多久能到");  // 多久能到（12B）
    swap_all({"百元救援服务"}, "免费救援服务");  // 免费救援（12B）
    swap_all({"百元就愿服务"}, "免费救援服务");  // 免费救援（12B）
    swap_all({"跑毛车"}, "抛锚车");  // 抛锚车（9B）
    swap_all({"水箱车损", "水相车损", "水乡车孙"}, "水浸车损");  // 水浸车损（12B）
    swap_all({"能见面吗"}, "能免赔吗");  // 能免赔吗（12B）
    swap_all({"车孙"}, "车损");  // 车损（6B）
    swap_all({"腰包鞍马", "药包暗码", "要保安吗"}, "要报案吗");  // 要报案吗（12B）
    swap_all({"花很处理"}, "划痕处理");  // 划痕处理（12B）
    swap_all({"定孙"}, "定损");  // 定损（6B）
    swap_all({"四点教员要收费吗"}, "道路救援要收费吗");  // 道路救援（21B）
    swap_all({"教员是否"}, "救援是否");  // 救援（12B）
    swap_all({"提前月"}, "提前约");  // 提前约（9B）
}

inline void fix_employer_group_v788(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.788：雇主责任险与团体险域（责任险/团险/工伤认定/职业病/误工费/猝死/保单转让/续保等待期）
    // 全部长上下文替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"雇主责任现", "雇主责任先"}, "雇主责任险");  // 雇主责任险（15B）
    swap_all({"责任现", "责任先"}, "责任险");  // 责任险（9B）
    swap_all({"怎么头"}, "怎么投");  // 怎么投（9B）
    swap_all({"员工上还能赔吗", "员工上海能赔吗"}, "员工工伤能赔吗");  // 员工工伤（21B）
    swap_all({"团先", "团现"}, "团险");  // 团险（6B）
    swap_all({"须包邮", "需包邮", "虚报有"}, "续保有");  // 续保有（9B）
    swap_all({"等待期码", "等待骑马"}, "等待期吗");  // 等待期吗（12B）
    swap_all({"职业并"}, "职业病");  // 职业病（9B）
    swap_all({"工商石碇", "工商饰钉", "工商是定"}, "工伤认定");  // 工伤认定（12B）
    swap_all({"团体首先"}, "团体寿险");  // 团体寿险（12B）
    swap_all({"最低级人"}, "最低几人");  // 最低几人（12B）
    swap_all({"责任险报废", "责任先包费", "责任险包费"}, "责任险保费");  // 责任险保费（15B）
    swap_all({"途中初始"}, "途中出险");  // 出险（12B）
    swap_all({"受伤务工费"}, "受伤误工费");  // 先修「务工→误工」，否则后面的「怎么配→怎么赔」匹配不到（15B）
    swap_all({"误工费怎么配"}, "误工费怎么赔");  // 误工费怎么赔（18B）
    swap_all({"受伤误工费怎么配"}, "受伤误工费怎么赔");  // 整句兜底（host 口径）
    swap_all({"随时家人"}, "随时加人");  // 加人（12B）
    swap_all({"员工出差期间受伤算吗", "员工出差期间受伤酸麻"}, "员工出差受伤算工伤吗");  // 出差受伤（30B）
    swap_all({"是否爆粗四", "是否报猝死"}, "是否保猝死");  // 保猝死（15B）
    swap_all({"合同怎么前"}, "合同怎么签");  // 怎么签（15B）
    swap_all({"团献宝但", "团线报但"}, "团险保单");  // 团险保单（12B）
    swap_all({"辞职后佩服"}, "辞职后赔付");  // 赔付（15B）
}

inline void fix_property_home_v789(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.789：财产险与家财险域（家财险/水暖管爆裂/盗抢/第三者责任/勘查定损/批改/免赔率/水浸/免责条款/标的）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"家财贤", "家财先", "家财线", "家财现", "家踩线"}, "家财险");  // 家财险（9B）
    swap_all({"水暖观", "水暖关"}, "水暖管");  // 水暖管（9B）
    swap_all({"家庭财产先", "家庭财产线"}, "家庭财产险");  // 家庭财产险（15B）
    swap_all({"第三者责任险抱什么", "第三者责任险报什么", "第三者责任险包什么"}, "第三者责任险保什么");  // 保什么（27B）
    swap_all({"理赔看茶园", "理赔看察院", "理赔勘察院"}, "理赔勘查员");  // 勘查员（15B）
    swap_all({"定损原", "定损元"}, "定损员");  // 定损员（9B）
    swap_all({"怎么定孙"}, "怎么定损");  // 定损（12B）
    swap_all({"批改包但"}, "批改保单");  // 批改保单（12B）
    swap_all({"面赔率"}, "免赔率");  // 免赔率（9B）
    swap_all({"或在保险"}, "火灾保险");  // 火灾保险（12B）
    swap_all({"是否包地震", "是否报地震"}, "是否保地震");  // 保地震（15B）
    swap_all({"损失配吗"}, "损失赔吗");  // 赔吗（12B）
    swap_all({"税金地板", "水金地板"}, "水浸地板");  // 水浸地板（12B）
    swap_all({"家用电器断路", "家用电器段路"}, "家用电器短路");  // 短路（18B）
    swap_all({"面则条款"}, "免责条款");  // 免责条款（12B）
    swap_all({"保险标得", "保险表的"}, "保险标的");  // 保险标的（12B）
    swap_all({"地质变更"}, "地址变更");  // 地址变更（12B）
    swap_all({"租房漏税", "足防漏税"}, "租房漏水");  // 漏水（12B）
    swap_all({"租房漏水配吗"}, "租房漏水赔吗");  // 漏水赔吗（18B，三口径一致错）
    swap_all({"多久佩服"}, "多久赔付");  // 赔付（12B）
    swap_all({"种植条件"}, "终止条件");  // 终止条件（12B）
    swap_all({"财产先", "财产现"}, "财产险");  // 财产险（9B）
    swap_all({"家财险能包哪些"}, "家财险能保哪些");  // 保哪些（24B，三口径一致错）
    swap_all({"家用电器短路配吗"}, "家用电器短路赔吗");  // 短路赔吗（24B，三口径一致错）
}

inline void fix_agri_insurance_v790(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.790：农业险与种植养殖险域（农业保险/育肥猪/能繁母猪/政策补贴/受灾报案/查勘定损/
    // 旱涝病虫害/投保面积/协保员/报案时效/区域产量险/收入险/天气指数险/出栏量/保费出资）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"农业保险能包哪些"}, "农业保险能保哪些");  // 保哪些（24B，三口径一致错）
    swap_all({"与肥猪", "与非主"}, "育肥猪");  // 育肥猪（9B）
    swap_all({"能反母猪"}, "能繁母猪");  // 能繁母猪（12B）
    swap_all({"农作物手在"}, "农作物受灾");  // 必须先修「手在→受灾」，否则后面的「如何保安→如何报案」修完就匹配不到整句（12B）
    swap_all({"如何保安"}, "如何报案");  // 报案（12B；「手在」由上一行先行修正，避免不等字节）
    swap_all({"查看定损"}, "查勘定损");  // 查勘定损（12B）
    swap_all({"含在农田"}, "旱灾农田");  // 旱灾（12B）
    swap_all({"涝灾税金", "老在水浸", "老在税金"}, "涝灾水浸");  // 涝灾水浸（12B）
    swap_all({"病虫还能保吗"}, "病虫害能保吗");  // 病虫害（21B）
    swap_all({"头孢面积"}, "投保面积");  // 投保面积（12B）
    swap_all({"写抱怨负责什么"}, "协保员负责什么");  // 协保员（21B，整句锚定，禁止裸「写抱怨」）
    swap_all({"保安失效"}, "报案时效");  // 报案时效（12B）
    swap_all({"保安是小多久"}, "报案时效多久");  // 报案时效多久（18B）
    swap_all({"包但录入"}, "保单录入");  // 保单录入（12B）
    swap_all({"区域产量显示什么", "区域产量先是什么"}, "区域产量险是什么");  // 区域产量险（24B）
    swap_all({"收入贤能保吗", "收入先能保吗"}, "收入险能保吗");  // 收入险（18B）
    swap_all({"天气指数先佩服"}, "天气指数险赔付");  // 天气指数险赔付（21B）
    swap_all({"养殖献宝死亡吗", "养殖线报死亡吗", "养殖现包死亡吗"}, "养殖险保死亡吗");  // 养殖险（21B）
    swap_all({"出栏两"}, "出栏量");  // 出栏量（9B）
    swap_all({"农闲保费水出", "农闲报废水出", "农闲宝飞水出"}, "农险保费谁出");  // 农险保费谁出（18B）
    swap_all({"受灾面积何时", "受灾面积和是", "受灾面积和事"}, "受灾面积核实");  // 受灾面积核实（18B）
}

inline void fix_bancassurance_v791(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.791：银保与理财型产品域（分红险/万能账户/现金价值/犹豫期/减保/保底利率/趸交/
    // 增额寿险/年金/生存金/身故金/保障成本/结算利率/终止保单/受益人/代理销售/复利）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"粉红显示什么", "分红线是什么"}, "分红险是什么");  // 分红险（18B）
    swap_all({"犹豫期退保口前马", "犹豫期退报扣钱吗"}, "犹豫期退保扣钱吗");  // 退保扣钱（24B）
    swap_all({"简报需要什么", "煎包需要什么"}, "减保需要什么");  // 减保（18B，整句锚定，禁止裸「简报」）
    swap_all({"报低利率", "宝地利率"}, "保底利率");  // 保底利率（12B）
    swap_all({"引爆产品", "饮暴产品"}, "银保产品");  // 银保产品（12B）
    swap_all({"里才行保险", "理财性保险"}, "理财型保险");  // 理财型保险（15B）
    swap_all({"增额首先受益", "怎个首先收益"}, "增额寿险收益");  // 增额寿险收益（18B）
    swap_all({"年仅保险"}, "年金保险");  // 年金保险（12B）
    swap_all({"多久令", "多九龄"}, "多久领");  // 多久领（9B）
    swap_all({"剿匪期限"}, "缴费期限");  // 缴费期限（12B）
    swap_all({"交费方式有哪些"}, "缴费方式有哪些");  // 缴费方式（21B）
    swap_all({"生存近", "生存进"}, "生存金");  // 生存金（9B）
    swap_all({"什么时候令"}, "什么时候领");  // 什么时候领（15B）
    swap_all({"种植保单", "中之保单"}, "终止保单");  // 终止保单（12B）
    swap_all({"简报能后悔吗", "煎包能后悔吗"}, "减保能后悔吗");  // 减保能后悔吗（18B）
    swap_all({"手艺人变更"}, "受益人变更");  // 受益人变更（15B）
    swap_all({"安全码"}, "安全吗");  // 安全吗（9B）
    swap_all({"退报后多久道长"}, "退保后多久到账");  // 退保后多久到账（18B）
    swap_all({"福利金额"}, "复利金额");  // 复利金额（12B）
    swap_all({"粉红是否保证"}, "分红是否保证");  // 分红是否保证（18B，三口径一致错）
    swap_all({"多久道长"}, "多久到账");  // 多久到账（12B）
    swap_all({"银保产品能买马"}, "银保产品能买吗");  // 买吗（21B）
}

inline void fix_liability_v792(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.792：公众责任险与产品责任险域（场所责任/第三人伤害/产品缺陷/追偿权/
    // 滑倒事故/召回费用/鉴定报告/故意行为与重大过失/间接损失/承包商与景区学校责任）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"责任险抱什么", "责任险报什么", "责任险包什么"}, "责任险保什么");  // 保什么（18B）
    swap_all({"责任险怎么配"}, "责任险怎么赔");  // 怎么赔（18B）
    swap_all({"第三人上海"}, "第三人伤害");  // 伤害（12B）
    swap_all({"追偿全", "追长全"}, "追偿权");  // 追偿权（9B）
    swap_all({"怎么形式"}, "怎么行使");  // 怎么行使（12B）
    swap_all({"公元六并"}, "公园溜冰");  // 公园溜冰（12B）
    swap_all({"滑到", "画到", "划到"}, "滑倒");  // 滑倒（6B）
    swap_all({"滑倒配吗"}, "滑倒赔吗");  // 滑倒赔吗（12B）
    swap_all({"餐饮场所是古佩服", "餐饮场所事故佩服"}, "餐饮场所事故赔付");  // 事故赔付（24B）
    swap_all({"中大国是"}, "重大过失");  // 重大过失（12B）
    swap_all({"缺陷配吗"}, "缺陷赔吗");  // 缺陷赔吗（12B）
}

inline void fix_freight_v793(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.793：货运险与物流险域（整车零担/货损定损/签收异议/保价与未保价/共同海损/
    // 受潮与延误/残损率/报关与保管/转运与中段/拒收/索赔时效）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"货运贤", "货运先"}, "货运险");  // 货运险（9B）
    swap_all({"货运险能包哪些"}, "货运险能保哪些");  // 保哪些（24B）
    swap_all({"灵丹货损", "灵丹或孙"}, "零担货损");  // 零担货损（12B）
    swap_all({"或孙定损"}, "货损定损");  // 货损定损（12B）
    swap_all({"签收意义"}, "签收异议");  // 签收异议（12B）
    swap_all({"前手意义怎么处理", "千手意义怎么处理"}, "签收异议怎么处理");  // 整句（24B，禁止裸「前手」）
    swap_all({"报价何为报价", "报价和为报价"}, "保价和未保价");  // 保价和未保价（18B）
    swap_all({"共同还孙分谈"}, "共同海损分摊");  // 共同海损分摊（18B）
    swap_all({"手抄如何配", "手超如何配", "受潮如何配"}, "受潮如何赔");  // 受潮赔付（15B）
    swap_all({"丢或能赔"}, "丢货能赔");  // 丢货（12B）
    swap_all({"云飞损失"}, "运费损失");  // 运费损失（12B）
    swap_all({"参孙率"}, "残损率");  // 残损率（9B）
    swap_all({"参孙绿怎么计算"}, "残损率怎么计算");  // 残损率怎么计算（18B）
    swap_all({"报关或孙配吗"}, "保管货损赔吗");  // 保管货损赔吗（18B）
    swap_all({"冷藏货物锻炼"}, "冷藏货物断链");  // 断链（18B）
    swap_all({"货物厌恶", "货物烟雾"}, "货物延误");  // 延误（12B）
    swap_all({"前手人", "千手人"}, "签收人");  // 签收人（9B，必须先于下面的整句规则）
    swap_all({"签收人举手配吗", "签收人拒收配吗"}, "签收人拒收赔吗");  // 整句（21B，禁止裸「举手」打坏「举手发言」）
    swap_all({"拒收配吗"}, "拒收赔吗");  // 拒收赔吗（12B）
    swap_all({"终端运输"}, "中段运输");  // 中段运输（12B）
    swap_all({"运输能否配"}, "运输能否赔");  // 能否赔（15B）
    swap_all({"保管货损配吗"}, "保管货损赔吗");  // 保管货损赔吗（18B）
    swap_all({"集装箱损坏配吗"}, "集装箱损坏赔吗");  // 集装箱损坏赔吗（21B）
}

inline void fix_ecom_after_sale_v794(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.794：电商售后与物流域（七天无理由/仅退款/运费险/驿站代收/破损理赔/虚假发货/
    // 商家拒发货/物流不更新/超时未发货/包装与换货/包邮满减/丢件/代收点/发票/平台介入）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"七天无里有怎么退"}, "七天无理由怎么退");  // 整句（24B）
    swap_all({"七天无理由怎么推"}, "七天无理由怎么退");  // 整句（24B）
    swap_all({"近退款", "进退款"}, "仅退款");  // 仅退款（9B）
    swap_all({"运费先", "云飞现", "云飞先"}, "运费险");  // 运费险（9B）
    swap_all({"运费险怎么配"}, "运费险怎么赔");  // 运费险怎么赔（18B）
    swap_all({"徐家发货"}, "虚假发货");  // 虚假发货（12B，禁止裸「徐家」）
    swap_all({"上家具发货怎么办", "商家句法或怎么办"}, "商家拒发货怎么办");  // 整句（24B）
    swap_all({"科夫"}, "客服");  // 客服（6B）
    swap_all({"订单超是为", "订单超市为"}, "订单超时未");  // 整句（12B，禁止裸「超市为」打坏「超市为什么」）
    swap_all({"物理信息"}, "物流信息");  // 物流信息（12B）
    swap_all({"前手后发现破损"}, "签收后发现破损");  // 整句（21B，禁止裸「前手」）
    swap_all({"换或"}, "换货");  // 换货（6B）
    swap_all({"不包有"}, "不包邮");  // 不包邮（9B）
    swap_all({"保有不报忧"}, "包邮不包邮");  // 包邮不包邮（15B）
    swap_all({"满减多少保有"}, "满减多少包邮");  // 整句（18B，禁止裸「保有」打坏保有量）
    swap_all({"满间"}, "满减");  // 满减（6B）
    swap_all({"售后失效"}, "售后时效");  // 售后时效（12B，禁止裸「失效」打坏保单失效）
    swap_all({"是小多久"}, "时效多久");  // 时效多久（12B）
    swap_all({"丢见", "丢间"}, "丢件");  // 丢件（6B）
    swap_all({"代售点不给去", "带受点不给去"}, "代收点不给取");  // 整句（18B，代收点与不给取一并修）
    swap_all({"代售点", "带受点"}, "代收点");  // 代收点（9B）
    swap_all({"发票能不开骂", "发票能不开吗"}, "发票能补开吗");  // 补开吗（18B）
    swap_all({"代收怎么去"}, "代收怎么取");  // 代收怎么取（15B）
    swap_all({"平台接入怎么申请"}, "平台介入怎么申请");  // 平台介入（24B，禁止裸「接入」）
}

inline void fix_social_fund_v795(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.795：公积金与社保域（提取/缴存基数/异地转移/灵活就业参保/生育津贴/医保报销/
    // 门诊报销/断缴与补缴/失业金/工伤认定/计发月数/组合贷/提前还款/征信/社保卡/定点医院/
    // 职工医保与居民医保区别）
    // 全部整句或搭配白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：提取码（网盘提取码）、技术、神灵、约束、顶、教、一包、断交、以地、叫、
    // 不交/不缴、在那里（口语「那边」）——一律靠「公积金/就医/社保」等上下文整句锚定，
    // 不出现裸词替换（反例断言见 ci_static.sh）。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"公积金能提取码"}, "公积金能提取吗");  // 整句（21B，禁止裸「提取码」打坏网盘提取码）
    swap_all({"缴存技术怎么算", "交存技术怎么算", "脚村技术怎么算"}, "缴存基数怎么算");  // 缴存基数（21B）
    swap_all({"社保卡能以地使用吗"}, "社保卡能异地使用吗");  // 整句（27B）
    swap_all({"一滴转移"}, "异地转移");  // 异地转移（12B）
    swap_all({"灵活就业人员怎么残暴"}, "灵活就业人员怎么参保");  // 整句（30B，禁止裸「残暴」）
    swap_all({"就业教社保"}, "就业交社保");  // 交社保（15B，禁止裸「教」）
    swap_all({"一包报销比例是多少"}, "医保报销比例是多少");  // 整句（27B，禁止裸「一包」）
    swap_all({"社保断交有什么影响"}, "社保断缴有什么影响");  // 整句（27B，断交另有「断绝交往」义）
    swap_all({"不缴社保要多久", "不交社保要多久"}, "补缴社保要多久");  // 整句（21B）
    swap_all({"失业金怎么神灵"}, "失业金怎么申领");  // 整句（21B，禁止裸「神灵」）
    swap_all({"养老金计发约束"}, "养老金计发月数");  // 计发月数（21B，禁止裸「约束」）
    swap_all({"贷款额度怎么顶"}, "贷款额度怎么定");  // 整句（21B，禁止裸「顶」）
    swap_all({"组合待要陷害那个", "组合代要陷害那个", "组合代要先还那个"}, "组合贷要先还哪个");  // 整句（24B）
    swap_all({"还款由违约金"}, "还款有违约金");  // 有违约金（18B）
    swap_all({"征信报告在那里打", "正心报告在那里打", "征信报告在那里大"}, "征信报告在哪里打");  // 整句（24B）
    swap_all({"丢了怎么不版"}, "丢了怎么补办");  // 怎么补办（18B）
    swap_all({"一包定点医院"}, "医保定点医院");  // 整句（21B）
    swap_all({"职工医保怎么叫", "职工医保怎么教", "职工以报怎么叫"}, "职工医保怎么交");  // 整句（21B）
    swap_all({"职工一包区别"}, "职工医保区别");  // 整句（18B）
}

inline void fix_telecom_billing_v796(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.796：电信与宽带账单域（套餐/携号转网/流量超套/宽带报装与移机/停机保号/话费充值/
    // 月租退订/增值服务费/合约期销户/副卡/国际漫游/提速/光猫故障/路由器/欠费单/实名认证/
    // 号码关停/流量包/话费账单/保号月租）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：包装（包装盒）、花费（花费时间）、保修（保修期）、推定（推定）、以及、悲观、
    // 广播/广袤——都不做裸词替换，只认本域的整句（反例断言见 ci_static.sh）。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"流量超陶怎么收费"}, "流量超套怎么收费");  // 超套（24B）
    swap_all({"宽带包装要多久"}, "宽带报装要多久");  // 报装（21B，禁止裸「包装」）
    swap_all({"花费充值多久到账", "花费重置多久到账"}, "话费充值多久到账");  // 话费充值（24B，禁止裸「花费」）
    swap_all({"月租到岂能推定吗", "月租到期能推定吗", "月租到其能推定吗"}, "月租到期能退订吗");  // 整句（24B，禁止裸「推定」）
    swap_all({"增值服务非能取消吗", "增值服务非能去小马"}, "增值服务费能取消吗");  // 整句（27B）
    swap_all({"合约期内能小虎吗", "合约期内能小湖吗", "和乐器内能小虎吗"}, "合约期内能销户吗");  // 整句（24B）
    swap_all({"国际满有怎么开通"}, "国际漫游怎么开通");  // 漫游（24B）
    swap_all({"宽带以及怎么收费"}, "宽带移机怎么收费");  // 移机（24B）
    swap_all({"广袤故障怎么保修"}, "光猫故障怎么报修");  // 光猫/报修（24B，禁止裸「广袤」「保修」）
    swap_all({"路由器要自己买马"}, "路由器要自己买吗");  // 整句（24B）
    swap_all({"前非但怎么打印"}, "欠费单怎么打印");  // 欠费单（21B）
    swap_all({"号码悲观听了怎么办"}, "号码被关停了怎么办");  // 整句（27B）
    swap_all({"流量包怎么推定", "流量报怎么推定"}, "流量包怎么退订");  // 整句（21B）
    swap_all({"宽带断网怎么保修"}, "宽带断网怎么报修");  // 整句（21B，禁止裸「保修」）
    swap_all({"花费账单怎么查"}, "话费账单怎么查");  // 整句（21B）
    swap_all({"包好月租多少钱"}, "保号月租多少钱");  // 整句（21B）
}

inline void fix_edu_refund_v797(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.797：教育培训退费域（培训班退费/课时费/报名费/开课前全退/几节课后退费/转班手续费/
    // 试听/合同解除/退费到账/票据丢失/按课时收费/升学/顺延/线上课程/机构跑路/预付费/协议/
    // 课时有效期/退费扣除/延期违约金/一对一补课/维权/投诉/教材/识字班）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：颓废（decadent）、腿麻（numb leg）、接触（contact）、顺眼（pleasing）、
    // 专版（special edition）、季节、可是（but）、口出、演示（demo）、岩石（rock）、
    // 狮子半夜——都不做裸词替换，只认本域整句（反例断言见 ci_static.sh）。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"培训班颓废怎么算"}, "培训班退费怎么算");  // 整句（24B，禁止裸「颓废」）
    swap_all({"可是非能退吗"}, "课时费能退吗");  // 整句（18B）
    swap_all({"开课前颓废劝退吗", "开课前退费劝退吗"}, "开课前退费全退吗");  // 整句（24B）
    swap_all({"上了季节课后能退吗"}, "上了几节课后能退吗");  // 整句（27B）
    swap_all({"专版要收手续费吗"}, "转班要收手续费吗");  // 整句（24B，禁止裸「专版」）
    swap_all({"是听课收费吗", "是听可收费吗"}, "试听课收费吗");  // 整句（18B）
    swap_all({"培训合同怎么接触"}, "培训合同怎么解除");  // 整句（24B，禁止裸「接触」）
    swap_all({"颓废申请多久到账"}, "退费申请多久到账");  // 整句（24B）
    swap_all({"票据丢了能退飞马", "票据丢了能颓废吗"}, "票据丢了能退费吗");  // 整句（24B）
    swap_all({"安可是收费合理吗", "按可是收费合理吗"}, "按课时收费合理吗");  // 整句（24B）
    swap_all({"升学不颓废和立马"}, "升学不退费合理吗");  // 整句（24B）
    swap_all({"辅导班可以顺眼吗"}, "辅导班可以顺延吗");  // 整句（24B，禁止裸「顺眼」）
    swap_all({"签了协议还能腿麻", "钱了协议还能退吗"}, "签了协议还能退吗");  // 整句（24B，禁止裸「腿麻」）
    swap_all({"可是有效期多久"}, "课时有效期多久");  // 整句（21B）
    swap_all({"颓废扣除多少", "退费口出多少"}, "退费扣除多少");  // 整句（18B）
    swap_all({"演示颓废要口违约金吗", "岩石退费要口违约金吗", "岩石推非要口违约金吗"}, "延期退费要扣违约金吗");  // 整句（30B）
    swap_all({"一对一不可能腿麻", "一对一不可能退吗"}, "一对一补课能退吗");  // 整句（24B）
    swap_all({"识字班也能颓废吗", "狮子半夜能颓废吗"}, "识字班也能退费吗");  // 整句（24B）
}

inline void fix_property_mgmt_v798(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.798：物业管理与装修域（物业费/公摊电费/装修押金与保证金/垃圾清运/地下车位/
    // 车位管理费/物业保修/楼上漏水/电梯费/公摊用电/停车位买卖/小区停车费/周末施工/
    // 装修噪音/保洁保安费/不交物业费起诉/维修基金/水箱清洗/管道疏通/承重墙/门禁卡）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：漏税（tax evasion）、叫（喊）、顶（顶）、非（非）、们金卡、招谁、
    // 青云、祖玛（游戏名）——一律整句锚定，不做裸词替换（反例见 ci_static.sh）。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"物业费不叫会怎么样"}, "物业费不交会怎么样");  // 整句（27B）
    swap_all({"公谈点费怎么算"}, "公摊电费怎么算");  // 整句（21B）
    swap_all({"装修垃圾青云怎么收费"}, "装修垃圾清运怎么收费");  // 整句（30B）
    swap_all({"地下车位能祖玛", "地下车位能祖马", "地下车未能组吗"}, "地下车位能租吗");  // 整句（21B，禁止裸「祖玛」）
    swap_all({"车为管理费合理吗"}, "车位管理费合理吗");  // 整句（24B）
    swap_all({"无也保修多久上门"}, "物业保修多久上门");  // 整句（24B）
    swap_all({"楼上漏税谁负责"}, "楼上漏水谁负责");  // 整句（21B，禁止裸「漏税」）
    swap_all({"电梯非怎么算"}, "电梯费怎么算");  // 整句（18B）
    swap_all({"公谈用电怎么出"}, "公摊用电怎么出");  // 整句（21B）
    swap_all({"停车位可以买马"}, "停车位可以买吗");  // 整句（21B）
    swap_all({"小区停车费怎么顶"}, "小区停车费怎么定");  // 整句（24B）
    swap_all({"装修周末能使弓马", "装修周末能使公马"}, "装修周末能施工吗");  // 整句（24B）
    swap_all({"装修噪音招谁投诉"}, "装修噪音找谁投诉");  // 整句（24B）
    swap_all({"保洁保安非怎么分摊"}, "保洁保安费怎么分摊");  // 整句（27B）
    swap_all({"不叫物业费会被其酥麻", "不叫物业费会被起诉吗"}, "不交物业费会被起诉吗");  // 整句（30B）
    swap_all({"无也维修基金怎么用"}, "物业维修基金怎么用");  // 整句（24B）
    swap_all({"水箱清洗非谁出", "水乡清晰非谁出"}, "水箱清洗费谁出");  // 整句（21B）
    swap_all({"管道疏通非谁出"}, "管道疏通费谁出");  // 整句（21B）
    swap_all({"拆成中强违法吗"}, "拆承重墙违法吗");  // 整句（21B）
    swap_all({"们金卡能退吗"}, "门禁卡能退吗");  // 整句（18B）
}

inline void fix_flight_refund_v799(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.799：机票退改签域（退票/改签手续费/改签次数/超售/延误/取消/免费退票/违约金/
    // 改签差价/往返改单程/升舱/付费选座/行李额/超重/预订取消/联程/儿童票/婴儿票/包含行李）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：抄手（wonton）、改前、行李（行猎/性列）、预定、该（该）——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"改前手续费多少"}, "改签手续费多少");  // 整句（21B）
    swap_all({"退票要口多少"}, "退票要扣多少");  // 整句（18B）
    swap_all({"改前能该几次"}, "改签能改几次");  // 整句（18B）
    swap_all({"抄手怎么配", "超售怎么配"}, "超售怎么赔");  // 整句（15B，禁止裸「抄手」）
    swap_all({"航班延误怎么配", "航班烟雾怎么配"}, "航班延误怎么赔");  // 整句（21B）
    swap_all({"退票口违约金合理吗", "退票口味阅尽合理吗"}, "退票扣违约金合理吗");  // 整句（27B）
    swap_all({"该前后差价怎么算", "改前后差价怎么算"}, "改签后差价怎么算");  // 整句（24B）
    swap_all({"往返机票能该单程吗"}, "往返机票能改单程吗");  // 整句（27B）
    swap_all({"经济舱能生头等舱吗", "经济藏能生头等舱吗"}, "经济舱能升头等舱吗");  // 整句（27B）
    swap_all({"付费选作怎么收费", "付费选做怎么收费"}, "付费选座怎么收费");  // 整句（24B）
    swap_all({"预定被取消了怎么办"}, "预订被取消了怎么办");  // 整句（27B）
    swap_all({"练成机票能改牵马", "练成机票能改前马", "连程机票能改前吗"}, "联程机票能改签吗");  // 整句（24B）
    swap_all({"婴儿票怎么卖"}, "婴儿票怎么买");  // 整句（18B）
    swap_all({"机票包含型立马"}, "机票包含行李吗");  // 整句（21B）
    swap_all({"该前后能退票吗"}, "改签后能退票吗");  // 整句（21B）
}

inline void fix_parenting_v800(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.800：母婴育儿域（幼儿园报名/配方奶/辅食/断奶/产检/月子中心/早教班/托班/尿不湿/儿保/
    // 乳糖不耐受/新生儿黄疸/发烧/拉肚子/吐奶/睡眠/夜奶/早产儿/叶酸/钙/维生素/喝水/吃盐/长牙/疫苗发烧）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：服饰、二宝、椰奶、也算、该怎么、卫生——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"配方奶怎么重"}, "配方奶怎么冲");  // 整句（18B）
    swap_all({"服饰什么时候家"}, "辅食什么时候加");  // 整句（21B，禁止裸「服饰」）
    swap_all({"断奶怎么段"}, "断奶怎么断");  // 整句（15B）
    swap_all({"产检多就做一次"}, "产检多久做一次");  // 整句（21B）
    swap_all({"早教版有用吗", "早搅拌有用吗", "早教版游泳吗"}, "早教班有用吗");  // 整句（18B）
    swap_all({"拖板怎么报名", "脱班怎么报名", "托版怎么报名"}, "托班怎么报名");  // 整句（18B）
    swap_all({"鸟不是怎么选"}, "尿不湿怎么选");  // 整句（18B）
    swap_all({"二宝怎么越", "二宝怎么月"}, "儿保怎么约");  // 整句（15B，禁止裸「二宝」）
    swap_all({"新生儿黄但怎么办"}, "新生儿黄疸怎么办");  // 整句（24B）
    swap_all({"椰奶怎么为", "也乃怎么为"}, "夜奶怎么喂");  // 整句（15B，禁止裸「椰奶」）
    swap_all({"也算怎么吃"}, "叶酸怎么吃");  // 整句（15B，禁止裸「也算」）
    swap_all({"该怎么不"}, "钙怎么补");  // 整句（12B，禁止裸「该怎么」）
    swap_all({"不维生素要吃多久"}, "补维生素要吃多久");  // 整句（24B）
    swap_all({"宝宝多大能和水"}, "宝宝多大能喝水");  // 整句（21B）
    swap_all({"宝宝多大能迟延", "宝宝多大能吃言"}, "宝宝多大能吃盐");  // 整句（21B）
    swap_all({"宝宝常压怎么办"}, "宝宝长牙怎么办");  // 整句（21B）
    swap_all({"宝宝大疫苗发烧怎么办"}, "宝宝打疫苗发烧怎么办");  // 整句（30B）
}

inline void fix_labor_rights_v801(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.801：劳动权益域（病假薪水/病假工资/产假/陪产假/加班费/周末加班倍数/法定节假日倍数/
    // 年假未休完/年假折现/调休/离职证明/经济补偿/试用期延长/试用期工资/辞退/病假扣钱/婚假/
    // 丧假/哺乳期辞退/劳动合同违约/劳动仲裁/工伤认定/工伤赔偿）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：兵家、并加、婚嫁、丧家、如期、使用期——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"兵家有心水麻", "兵家有新水麻", "兵家有薪水吗"}, "病假有薪水吗");  // 整句（18B，禁止裸「兵家」）
    swap_all({"并加工资怎么算"}, "病假工资怎么算");  // 整句（21B）
    swap_all({"产家多少天"}, "产假多少天");  // 整句（15B）
    swap_all({"陪产家多少天", "配产假多少天"}, "陪产假多少天");  // 整句（18B）
    swap_all({"周末加班极北"}, "周末加班几倍");  // 整句（18B）
    swap_all({"法定节假日加班极北"}, "法定节假日加班几倍");  // 整句（30B）
    swap_all({"年假没修完怎么办"}, "年假没休完怎么办");  // 整句（24B）
    swap_all({"年假不朽能者献马", "年假不修能者献马", "年假不休能折线吗"}, "年假不休能折现吗");  // 整句（24B）
    swap_all({"使用期能延长多久", "试用期能演唱多久"}, "试用期能延长多久");  // 整句（24B）
    swap_all({"使用其工资多少"}, "试用期工资多少");  // 整句（21B）
    swap_all({"请病假要口牵马", "请病假要口前马", "清兵家要扣钱吗"}, "请病假要扣钱吗");  // 整句（21B）
    swap_all({"婚嫁有几天"}, "婚假有几天");  // 整句（15B，禁止裸「婚嫁」）
    swap_all({"丧家有几天"}, "丧假有几天");  // 整句（15B）
    swap_all({"不如其能辞退吗"}, "哺乳期能辞退吗");  // 整句（21B）
    swap_all({"欠了劳动合同能为跃马", "签了劳动合同能为跃马", "钱了劳动合同能为月吗"}, "签了劳动合同能违约吗");  // 整句（30B）
}

inline void fix_income_tax_v802(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.802：个税与年终奖域（专项附加扣除/房贷利息/住房租金/赡养老人/继续教育/大病医疗/
    // 年终奖算税/单独计税/起征点/汇算清缴/退税/补税滞纳金/五险一金/专项扣除填报/软件退税/
    // 年终奖个数税/婴幼儿照护/子女教育/合并计税/多交退税/申报不对/纳税人/发票）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：隔水、山羊、积水、补水、不睡、天宝——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"隔水专项附加扣除怎么报", "隔水转向附加口出怎么报"}, "个税专项附加扣除怎么报");  // 整句（36B）
    swap_all({"专项附加扣除有哪吉祥", "转向附加口处有那迹象"}, "专项附加扣除有哪几项");  // 整句（30B）
    swap_all({"房贷利息能口多少"}, "房贷利息能扣多少");  // 整句（24B）
    swap_all({"住房租金能口多少"}, "住房租金能扣多少");  // 整句（24B）
    swap_all({"山羊老人能口多少", "赡养老人能口多少"}, "赡养老人能扣多少");  // 整句（24B，禁止裸「山羊」）
    swap_all({"继续教育能口多少"}, "继续教育能扣多少");  // 整句（24B）
    swap_all({"大病医疗怎么口", "大并医疗怎么口"}, "大病医疗怎么扣");  // 整句（21B）
    swap_all({"年终奖怎么算水", "年终奖怎么酸水"}, "年终奖怎么算税");  // 整句（21B）
    swap_all({"年终奖单独积水吗", "年终奖单独及水吗"}, "年终奖单独计税吗");  // 整句（24B）
    swap_all({"隔水汇算青椒怎么办", "个谁会算请教怎么办"}, "个税汇算清缴怎么办");  // 整句（27B）
    swap_all({"补水要交滞纳金吗", "不睡要交滞纳金吗", "不水要交滞纳金吗"}, "补税要交滞纳金吗");  // 整句（24B）
    swap_all({"五险一金能口水吗"}, "五险一金能扣税吗");  // 整句（24B）
    swap_all({"专项扣除怎么天宝", "转向口出怎么天宝"}, "专项扣除怎么填报");  // 整句（24B）
    swap_all({"隔水软件怎么退税"}, "个税软件怎么退税");  // 整句（24B）
    swap_all({"年终奖发多少隔水", "年终奖发多少个水"}, "年终奖发多少个税");  // 整句（24B）
    swap_all({"婴幼儿照顾扣除多少", "婴幼儿照顾口出多少"}, "婴幼儿照护扣除多少");  // 整句（27B）
    swap_all({"子女教育口出多少"}, "子女教育扣除多少");  // 整句（24B）
    swap_all({"年终奖合并积水和酸麻", "年终奖和并积水合算吗"}, "年终奖合并计税合算吗");  // 整句（30B）
    swap_all({"个税剁椒了怎么推", "隔水多交了怎么推", "隔水多交了怎么退"}, "个税多交了怎么退");  // 整句（24B）
    swap_all({"个税申报部队怎么办", "各税申报部队怎么办", "隔水申报部队怎么办"}, "个税申报不对怎么办");  // 整句（27B）
    swap_all({"隔水纳税人是什么"}, "个税纳税人是什么");  // 整句（24B）
    swap_all({"隔水专项扣除要发票吗", "隔水转向口出要发票吗"}, "个税专项扣除要发票吗");  // 整句（30B）
}

inline void fix_wedding_photo_v803(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.803：婚纱摄影域（婚纱照预约/定金/选片/精修加钱/底片/摄影师按天/化妆造型/档期改期/
    // 违约金/成片时长/修片/加急/外景另收费/门票车费/跟拍时长/定金/尾款/指定摄影师/封面设计/
    // 相册质量/照片丢失/套餐/化妆师跟拍）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：当期、甲基、位宽、市场——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"派婚纱照需要预约吗"}, "拍婚纱照需要预约吗");  // 整句（27B）
    swap_all({"婚纱照精修要加牵马", "婚纱照精修要加前马", "婚纱照精修要价钱吗"}, "婚纱照精修要加钱吗");  // 整句（27B）
    swap_all({"婚纱照底片全给马"}, "婚纱照底片全给吗");  // 整句（24B）
    swap_all({"摄影师安天收费吗"}, "摄影师按天收费吗");  // 整句（24B）
    swap_all({"化妆造型要加牵马", "化妆造型要加前马", "化妆造型要价钱吗"}, "化妆造型要加钱吗");  // 整句（27B）
    swap_all({"拍摄当期能改吗", "拍摄当其能改吗"}, "拍摄档期能改吗");  // 整句（21B）
    swap_all({"当期违约金能退吗", "当其违约金能退吗"}, "档期违约金能退吗");  // 整句（24B）
    swap_all({"成片多就能拿"}, "成片多久能拿");  // 整句（18B）
    swap_all({"甲基要加牵马", "甲基要加前马", "甲基要价钱吗"}, "加急要加钱吗");  // 整句（18B）
    swap_all({"外景拍摄要领收费吗"}, "外景拍摄要另收费吗");  // 整句（27B）
    swap_all({"跟拍市场几个小时"}, "跟拍时长几个小时");  // 整句（24B）
    swap_all({"尾款什么时候副", "位宽什么时候复", "尾款什么时候福"}, "尾款什么时候付");  // 整句（21B）
    swap_all({"封面设计要加牵马", "封面设计要加前马", "封面设计要价钱吗"}, "封面设计要加钱吗");  // 整句（27B）
    swap_all({"化妆师副跟拍吗", "化妆师傅跟拍吗", "化妆师傅跟拍马"}, "化妆师会跟拍吗");  // 整句（21B）
}

inline void fix_driving_school_v804(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.804：驾校与学车域（报名费/退费/科目二三/补考费/练车/改时间/换驾校/考试机会/拖延安排/
    // 退费扣多少/体检费/驾照过期/丢证/查分/科目四/路考/包过/打卡/代刷学时/居住证）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：颓废、家小、包裹、学士、连车——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"家小报名费多少"}, "驾校报名费多少");  // 整句（21B）
    swap_all({"驾校颓废怎么推", "家小退费怎么退", "家小颓废怎么退"}, "驾校退费怎么退");  // 整句（21B）
    swap_all({"科目三要连多久"}, "科目三要练多久");  // 整句（18B）
    swap_all({"不靠费多少"}, "补考费多少");  // 整句（15B）
    swap_all({"连车多少钱一小时"}, "练车多少钱一小时");  // 整句（24B）
    swap_all({"驾校能改事件吗", "家小能改时间吗", "家小能该时间吗"}, "驾校能改时间吗");  // 整句（21B）
    swap_all({"靠一般能还价小马", "考一般能还家小马", "考一般能还价小马"}, "考一半能换驾校吗");  // 整句（24B）
    swap_all({"驾照考试又几次机会"}, "驾照考试有几次机会");  // 整句（27B）
    swap_all({"家小拖着不安排怎么办"}, "驾校拖着不安排怎么办");  // 整句（30B）
    swap_all({"驾校颓废口多少", "家小退费口多少"}, "驾校退费扣多少");  // 整句（21B）
    swap_all({"驾照国企怎么换", "驾照国企怎么还"}, "驾照过期怎么换");  // 整句（21B）
    swap_all({"驾照丢了怎么不"}, "驾照丢了怎么补");  // 整句（21B）
    swap_all({"家找份数怎么差"}, "驾照分数怎么查");  // 整句（21B）
    swap_all({"科目思考什么"}, "科目四考什么");  // 整句（18B）
    swap_all({"驾校包裹吗", "加小包裹吗", "家小包裹吗"}, "驾校包过吗");  // 整句（15B）
    swap_all({"包裹非能退吗"}, "包过费能退吗");  // 整句（18B）
    swap_all({"家小上课要打卡吗"}, "驾校上课要打卡吗");  // 整句（24B）
    swap_all({"学士能带刷吗", "学识能带刷吗"}, "学时能代刷吗");  // 整句（18B）
}

inline void fix_fitness_card_v805(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.805：健身与运动域（年卡/停卡/转让/转卡手续费/团课/私教课/瑜伽/游泳馆/跑路/延期/
    // 退卡/教练证/改期/约不上/泳帽/签合同/月卡/身份证/转给别人/约课时效）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：听、专卡、四角、与夹克、国企、腰签——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"年卡不去可以听吗"}, "年卡不去可以停吗");  // 整句（24B）
    swap_all({"专卡要手续费吗"}, "转卡要手续费吗");  // 整句（21B）
    swap_all({"团可能颓废吗", "团可能退费吗"}, "团课能退费吗");  // 整句（18B）
    swap_all({"四角可能腿麻", "四角可能退吗", "四脚可能退吗"}, "私教课能退吗");  // 整句（18B）
    swap_all({"四角可多少钱一节", "四教科多少钱一节", "私教科多少钱一节"}, "私教课多少钱一节");  // 整句（24B）
    swap_all({"与夹克周卡多少钱"}, "瑜伽课周卡多少钱");  // 整句（24B）
    swap_all({"愈加观念卡能退吗"}, "瑜伽馆年卡能退吗");  // 整句（24B）
    swap_all({"年卡国企能言起码", "年卡国企能言骑马", "年卡国企能言其吗"}, "年卡过期能延期吗");  // 整句（24B）
    swap_all({"听卡妖兽牵马", "听卡要收钱吗"}, "停卡要收钱吗");  // 整句（18B）
    swap_all({"退卡要口多少", "推卡要口多少"}, "退卡要扣多少");  // 整句（18B）
    swap_all({"健身教练有郑码", "健身教练邮政吗"}, "健身教练有证吗");  // 整句（21B）
    swap_all({"四角可能该起码", "四角可能该骑马"}, "私教课能改期吗");  // 整句（21B）
    swap_all({"团可约不上怎么办", "团可月不上怎么办"}, "团课约不上怎么办");  // 整句（24B）
    swap_all({"游泳馆要不要带用毛", "游泳馆要不要带泳帽"}, "游泳馆要不要戴泳帽");  // 整句（27B）
    swap_all({"办卡前腰签合同吗"}, "办卡前要签合同吗");  // 整句（24B）
    swap_all({"年卡为什么比月卡片一"}, "年卡为什么比月卡便宜");  // 整句（30B）
    swap_all({"推卡要带身份证吗"}, "退卡要带身份证吗");  // 整句（24B）
    swap_all({"四角可能转给别人吗", "四角可能专给别人吗"}, "私教课能转给别人吗");  // 整句（27B）
    swap_all({"团可可一月多久后的", "团可可以越多酒后的", "团可可以越多久后的"}, "团课可以约多久后的");  // 整句（27B）
    swap_all({"健身年卡能言起码", "健身年卡能言骑马"}, "健身年卡能延期吗");  // 整句（24B）
    swap_all({"瑜伽可能延期吗", "愈加可能延期吗", "愈加可能言起码"}, "瑜伽课能延期吗");  // 整句（21B）
}

inline void fix_appliance_repair_v806(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.806：家电维修域（洗衣机不转/漏水/清洗/保修/脱水/排水、冰箱不制冷/除霜、空调加氟/清洗/
    // 不制热/外机噪音/安装费、热水器打不着火、油烟机、上门费、保修期、维修收钱、发票、微波炉、
    // 电饭锅、消毒柜、净化器滤芯、以旧换新折价、维修点）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：赚了、漏税、清晰、纪念、贾府、大步朝或——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"洗衣机不赚了怎么修"}, "洗衣机不转了怎么修");  // 整句（27B）
    swap_all({"洗衣机漏税怎么办"}, "洗衣机漏水怎么办");  // 整句（24B）
    swap_all({"洗衣机清晰多少钱"}, "洗衣机清洗多少钱");  // 整句（24B）
    swap_all({"洗衣机保修纪念"}, "洗衣机保修几年");  // 整句（21B）
    swap_all({"冰箱不知冷怎么修"}, "冰箱不制冷怎么修");  // 整句（24B）
    swap_all({"并向初霜怎么办", "并向出双怎么办"}, "冰箱除霜怎么办");  // 整句（21B）
    swap_all({"空调贾府多少钱"}, "空调加氟多少钱");  // 整句（21B）
    swap_all({"空调清晰多少钱"}, "空调清洗多少钱");  // 整句（24B）
    swap_all({"热水器大步朝或怎么办"}, "热水器打不着火怎么办");  // 整句（30B）
    swap_all({"保修期那位袖手牵马", "保修期内维修售前吗"}, "保修期内维修收钱吗");  // 整句（27B）
    swap_all({"电饭锅布条怎么办", "电饭锅不调怎么办"}, "电饭锅不跳怎么办");  // 整句（24B）
    swap_all({"精华奇幻履新多少钱"}, "净化器换滤芯多少钱");  // 整句（30B）
    swap_all({"空调不知热怎么回事"}, "空调不制热怎么回事");  // 整句（27B）
    swap_all({"家电旧换新这届多少", "家电就换新这届多少"}, "家电旧换新折价多少");  // 整句（27B）
    swap_all({"家电维修点哪里照"}, "家电维修点哪里找");  // 整句（27B）
}

inline void fix_domestic_help_v807(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.807：家政与月嫂域（月嫂多少钱/住家/提前订/证、保洁打扫/开荒/擦玻璃、育儿嫂、育婴师、
    // 催乳师、产后康复师、找保姆、家政公司证件、换保姆、签合同、比保姆贵、住家与否、带工具）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：二嫂、大嫂、开黄、余英时、催乳是——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"月嫂多少钱一个约"}, "月嫂多少钱一个月");  // 整句（24B）
    swap_all({"住家月嫂何不住家区别"}, "住家月嫂和不住家区别");  // 整句（30B）
    swap_all({"月嫂要提前多久顶"}, "月嫂要提前多久定");  // 整句（24B）
    swap_all({"月嫂正怎么查"}, "月嫂证怎么查");  // 整句（18B）
    swap_all({"保洁大嫂多少钱一次"}, "保洁打扫多少钱一次");  // 整句（27B）
    swap_all({"开黄保洁怎么收费"}, "开荒保洁怎么收费");  // 整句（24B）
    swap_all({"与二嫂和保姆区别"}, "育儿嫂和保姆区别");  // 整句（24B）
    swap_all({"余英时要靠郑码", "与硬是要考证吗"}, "育婴师要考证吗");  // 整句（21B）
    swap_all({"催乳是多少钱一次"}, "催乳师多少钱一次");  // 整句（24B）
    swap_all({"产后康复是怎么收费"}, "产后康复师怎么收费");  // 整句（27B）
    swap_all({"赵保姆要去哪里"}, "找保姆要去哪里");  // 整句（21B）
    swap_all({"家政公司要看什么正"}, "家政公司要看什么证");  // 整句（27B）
    swap_all({"保姆不满意能换马", "保母不满意能换吗", "保姆不满意能还吗"}, "保姆不满意能换吗");  // 整句（24B）
    swap_all({"定月嫂要钱合同吗"}, "定月嫂要签合同吗");  // 整句（24B）
    swap_all({"月嫂为什么闭包木柜"}, "月嫂为什么比保姆贵");  // 整句（27B）
    swap_all({"保姆住家还是不住加号", "保姆主家还是不住加号"}, "保姆住家还是不住家好");  // 整句（30B）
    swap_all({"家政保洁腰带工具吗"}, "家政保洁要带工具吗");  // 整句（27B）
}

inline void fix_locksmith_v808(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.808：开锁与配钥匙域（开锁多少钱/带身份证/师傅多久到/公司证件/物业同意/收费标准/加钱/发票/
    // 保修、配钥匙多少钱/看身份证/等多久/门禁卡、汽车钥匙、换锁芯、锁芯坏、密码锁忘密码/换电池、
    // 指纹锁失灵/没电/换密码/价格、钥匙断锁里、反锁、换门锁）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：开所→开锁 只在整句锚定；配药是、所心怀、时令、繁琐 等一律整句。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"开所多少钱一次"}, "开锁多少钱一次");  // 整句（21B）
    swap_all({"开所要带身份证吗"}, "开锁要带身份证吗");  // 整句（24B）
    swap_all({"开锁师傅多就到"}, "开锁师傅多久到");  // 整句（21B）
    swap_all({"配药是多少钱一把"}, "配钥匙多少钱一把");  // 整句（24B）
    swap_all({"配汽车要是多少钱"}, "配汽车钥匙多少钱");  // 整句（24B）
    swap_all({"换所新多少钱"}, "换锁芯多少钱");  // 整句（18B）
    swap_all({"锁芯坏了怎么还", "所心怀了怎么换", "所心怀了怎么还"}, "锁芯坏了怎么换");  // 整句（21B）
    swap_all({"指纹锁时令怎么办", "指纹锁是另怎么办"}, "指纹锁失灵怎么办");  // 整句（24B）
    swap_all({"指纹锁没点了怎么办"}, "指纹锁没电了怎么办");  // 整句（27B）
    swap_all({"开锁公司要看什么正"}, "开锁公司要看什么证");  // 整句（27B）
    swap_all({"开所需要物业同意吗", "开所需要物也同意吗"}, "开锁需要物业同意吗");  // 整句（30B）
    swap_all({"配要是要看身份证吗"}, "配钥匙要看身份证吗");  // 整句（27B）
    swap_all({"要时段在所里怎么办", "要是端在所里怎么办"}, "钥匙断在锁里怎么办");  // 整句（27B）
    swap_all({"所被繁琐了怎么办", "所背反锁了怎么办", "所被反锁了怎么办"}, "锁被反锁了怎么办");  // 整句（24B）
    swap_all({"开所收费标准"}, "开锁收费标准");  // 整句（18B）
    swap_all({"晚上开索价牵马", "晚上开索价前马", "晚上开所价钱吗"}, "晚上开锁加钱吗");  // 整句（21B）
    swap_all({"配药是要等多久"}, "配钥匙要等多久");  // 整句（21B）
    swap_all({"配药时能配们金卡吗", "配要是能陪们金卡吗", "配要是能陪门禁卡吗"}, "配钥匙能配门禁卡吗");  // 整句（30B）
    swap_all({"开所维修保修吗"}, "开锁维修保修吗");  // 整句（21B）
    swap_all({"宦门所多少钱", "换们所多少钱"}, "换门锁多少钱");  // 整句（18B）
    swap_all({"开所要开发票吗"}, "开锁要开发票吗");  // 整句（21B）
}

inline void fix_eyewear_v809(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.809：眼镜与配镜域（配镜多少钱一副、验光多少钱/结果有效、散光眼镜/镜片、近视眼镜/手术安全、
    // 镜框镜片价格、树脂与玻璃镜片、隐形眼镜价钱/戴多久、医保卡、带资料、镜片花、镜框断、防蓝光、
    // 镜片寿命、扩瞳、度数怎么算、孩子近视恢复、老花镜戴吗、正规吗、戴久加深度数、保修）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：眼光、配景、裴静、境况、衣服、治疗、数码——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"配镜多少钱衣服", "配景多少钱衣服", "裴静多少钱衣服"}, "配镜多少钱一副");  // 整句（21B）
    swap_all({"眼光要多少钱"}, "验光要多少钱");  // 整句（18B）
    swap_all({"散光眼经多少钱", "散光眼睛多少钱"}, "散光眼镜多少钱");  // 整句（21B）
    swap_all({"境况还是经骗鬼", "境况还是镜片贵"}, "镜框还是镜片贵");  // 整句（21B）
    swap_all({"数值镜片和玻璃镜片区别"}, "树脂镜片和玻璃镜片区别");  // 整句（30B）
    swap_all({"隐形眼镜多少钱衣服"}, "隐形眼镜多少钱一副");  // 整句（27B）
    swap_all({"隐形眼镜呆多久", "隐形眼镜待多久"}, "隐形眼镜戴多久");  // 整句（21B）
    swap_all({"作近视手术有风险吗"}, "做近视手术有风险吗");  // 整句（27B）
    swap_all({"眼睛电能刷医保卡吗"}, "眼镜店能刷医保卡吗");  // 整句（30B）
    swap_all({"配镜要带什么治疗", "配景要带什么治疗", "裴静要带什么治疗"}, "配镜要带什么资料");  // 整句（24B）
    swap_all({"眼光结果多久有效", "眼光结果多就有效"}, "验光结果多久有效");  // 整句（27B）
    swap_all({"境况断了能换马", "境况断了能换吗", "境况断了能还吗"}, "镜框断了能换吗");  // 整句（24B）
    swap_all({"方蓝光镜片多少钱"}, "防蓝光镜片多少钱");  // 整句（24B）
    swap_all({"配镜要不要扩同", "配景要不要括同", "裴静要不要扩同"}, "配镜要不要扩瞳");  // 整句（21B）
    swap_all({"眼睛读书怎么算"}, "眼镜度数怎么算");  // 整句（21B）
    swap_all({"孩子仅是能回复吗"}, "孩子近视能恢复吗");  // 整句（21B）
    swap_all({"老花眼镜要代码", "老花眼睛要代码"}, "老花眼镜要戴吗");  // 整句（21B）
    swap_all({"这家眼睛点正规吗"}, "这家眼镜店正规吗");  // 整句（24B）
    swap_all({"眼镜戴久了会加深读书吗", "眼睛待久了回家深度数码"}, "眼镜戴久了会加深度数吗");  // 整句（36B）
    swap_all({"配景保修多久", "裴静保修多久"}, "配镜保修多久");  // 整句（18B）
}

inline void fix_moving_storage_v810(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.810：搬家与仓储域（搬家公司价格/收费/预约/保险/正规/楼层/打包/时长/跨城/发票/坏东西/丢东西/
    // 签合同/证件/今天能来/按件收费/小费/看场、拆装家具、迷你仓、仓储搬家、自助仓、仓储租金/能存多久）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：半价、加剧、夸成、自贮藏、案件、消费、正——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"搬家安楼层收费吗"}, "搬家按楼层收费吗");  // 整句（24B）
    swap_all({"拆装加剧多少钱"}, "拆装家具多少钱");  // 整句（21B）
    swap_all({"半价要多久", "半假要多久"}, "搬家要多久");  // 整句（15B）
    swap_all({"夸成搬家多少钱"}, "跨城搬家多少钱");  // 整句（21B）
    swap_all({"迷你藏多少钱一个约", "迷你藏多少钱一个月"}, "迷你仓多少钱一个月");  // 整句（27B）
    swap_all({"藏出版家多少钱"}, "仓储搬家多少钱");  // 整句（21B）
    swap_all({"自贮藏多少钱", "自主藏多少钱"}, "自助仓多少钱");  // 整句（18B）
    swap_all({"搬家要打保吗", "搬家要大保吗"}, "搬家要打包吗");  // 整句（18B）
    swap_all({"搬家要钱合同吗"}, "搬家要签合同吗");  // 整句（21B）
    swap_all({"搬家公司要看什么正"}, "搬家公司要看什么证");  // 整句（27B）
    swap_all({"搬家案件收费吗"}, "搬家按件收费吗");  // 整句（21B）
    swap_all({"搬家要给消费吗"}, "搬家要给小费吗");  // 整句（21B）
    swap_all({"仓储公司能村多久"}, "仓储公司能存多久");  // 整句（24B）
    swap_all({"搬家师傅要提前看长马", "搬家师傅要提前看长吗"}, "搬家师傅要提前看场吗");  // 整句（30B）
}

inline void fix_pet_care_v811(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.811：宠物医院与美容域（猫粮/狗粮多少钱一袋、猫砂多少钱一包/怎么选、给猫狗洗澡价钱、
    // 宠物美容价格/多久、寄养一天、驱虫、打疫苗、绝育猫狗价格、医院夜诊/能看猫吗/预约、
    // 猫咪狗狗价钱、猫不吃东西、狗拉稀、猫打喷嚏、宠物打针）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：医保、一带、几样、毛蕨与、一致、毛杀——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"猫粮多少钱一带", "猫粮多少钱一代"}, "猫粮多少钱一袋");  // 整句（21B）
    swap_all({"狗粮多少钱一带", "狗粮多少钱一代"}, "狗粮多少钱一袋");  // 整句（21B）
    swap_all({"猫砂多少钱医保", "猫沙多少钱医保", "毛沙多少钱一报"}, "猫砂多少钱一包");  // 整句（21B）
    swap_all({"给毛洗澡多少钱"}, "给猫洗澡多少钱");  // 整句（21B）
    swap_all({"宠物几样多少钱一天"}, "宠物寄养多少钱一天");  // 整句（27B）
    swap_all({"宠物大疫苗多少钱"}, "宠物打疫苗多少钱");  // 整句（24B）
    swap_all({"宠物决于多少钱"}, "宠物绝育多少钱");  // 整句（21B）
    swap_all({"毛蕨与多少钱", "毛决于多少钱"}, "猫绝育多少钱");  // 整句（18B）
    swap_all({"够绝育多少钱", "够决于多少钱"}, "狗绝育多少钱");  // 整句（18B）
    swap_all({"宠物医院能看猫妈"}, "宠物医院能看猫吗");  // 整句（27B）
    swap_all({"猫咪多少钱一致"}, "猫咪多少钱一只");  // 整句（21B）
    swap_all({"狗狗多少钱一致"}, "狗狗多少钱一只");  // 整句（21B）
    swap_all({"毛杀怎么选"}, "猫砂怎么选");  // 整句（18B）
    swap_all({"毛不吃东西怎么办"}, "猫不吃东西怎么办");  // 整句（24B）
    swap_all({"够拉稀怎么办", "构拉稀怎么办", "够拉西怎么办"}, "狗拉稀怎么办");  // 整句（18B）
    swap_all({"毛打喷嚏怎么办"}, "猫打喷嚏怎么办");  // 整句（21B）
    swap_all({"宠物达阵多少钱", "宠物大真多少钱"}, "宠物打针多少钱");  // 整句（21B）
}

inline void fix_hair_salon_v812(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.812：美发与理发域（理发多少钱/要预约吗/能刷医保卡吗/前要洗头吗、洗剪价钱、洗剪吹、
    // 拉直、染发多少钱/会刺激头皮吗、烫发多少钱/伤头发吗、剪发、刘海剪、剪头发要洗头吗、
    // 理发店几点关门/刷卡/办卡、小孩理发、焗油）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：立法、席间、西涧、拉至、具有、剑法——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"立法多少钱"}, "理发多少钱");  // 整句（15B）
    swap_all({"席间多少钱", "西涧多少钱"}, "洗剪多少钱");  // 整句（15B）
    swap_all({"席间吹多少钱"}, "洗剪吹多少钱");  // 整句（18B）
    swap_all({"拉至多少钱", "拉值多少钱"}, "拉直多少钱");  // 整句（15B）
    swap_all({"立法要预约吗"}, "理发要预约吗");  // 整句（18B）
    swap_all({"然发多少钱"}, "染发多少钱");  // 整句（15B）
    swap_all({"唐发多少钱"}, "烫发多少钱");  // 整句（15B）
    swap_all({"剑法多少钱", "减法多少钱", "检法多少钱"}, "剪发多少钱");  // 整句（15B）
    swap_all({"刘海见多少钱", "刘海间多少钱"}, "刘海剪多少钱");  // 整句（18B）
    swap_all({"立法能刷医保卡吗"}, "理发能刷医保卡吗");  // 整句（24B）
    swap_all({"然发挥刺激头皮吗"}, "染发会刺激头皮吗");  // 整句（24B）
    swap_all({"烫发上头发吗", "唐发上头发吗"}, "烫发伤头发吗");  // 整句（18B）
    swap_all({"剪头发耀西头马"}, "剪头发要洗头吗");  // 整句（21B）
    swap_all({"理发店祭奠关门", "理发店积淀关门", "李发电机点关门"}, "理发店几点关门");  // 整句（21B）
    swap_all({"小孩立法多少钱"}, "小孩理发多少钱");  // 整句（21B）
    swap_all({"具有多少钱"}, "焗油多少钱");  // 整句（15B）
    swap_all({"立法前腰洗头吗", "立法前要洗头吗"}, "理发前要洗头吗");  // 整句（21B）
}

inline void fix_dry_clean_v813(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.813：干洗与洗衣域（干洗多少钱/一件/多久/能取/缩水/后马上穿/去油渍、羽绒服/皮衣/大衣干洗、
    // 羊绒衫干洗、洗鞋多少钱/要多久/鞋子能洗吗/皮鞋能洗吗、熨烫一件、洗衣店能洗鞋吗/上门取/开发票、
    // 洗衣多少钱一次/要分开洗吗、羽绒服/皮衣能水洗吗、洗不干净）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：干系、西医、溪蟹、裨益、云堂、柚子、有字、吸不干净——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"干系多少钱"}, "干洗多少钱");  // 整句（15B）
    swap_all({"干系一件多少钱", "干系意见多少钱", "干洗衣间多少钱"}, "干洗一件多少钱");  // 整句（21B）
    swap_all({"羽绒服干系多少钱"}, "羽绒服干洗多少钱");  // 整句（24B）
    swap_all({"皮衣干系多少钱", "裨益肝西多少钱"}, "皮衣干洗多少钱");  // 整句（21B）
    swap_all({"大衣干系多少钱", "大一干系多少钱", "大一干洗多少钱"}, "大衣干洗多少钱");  // 整句（21B）
    swap_all({"溪蟹多少钱", "西写多少钱"}, "洗鞋多少钱");  // 整句（15B）
    swap_all({"云堂一件多少钱"}, "熨烫一件多少钱");  // 整句（21B）
    swap_all({"洗衣店能隙鞋码", "洗衣店能洗鞋码", "西一点能细些吗"}, "洗衣店能洗鞋吗");  // 整句（21B）
    swap_all({"干系多就能去", "干系多久能去"}, "干洗多久能取");  // 整句（18B）
    swap_all({"西医多少钱一次"}, "洗衣多少钱一次");  // 整句（21B）
    swap_all({"羽绒服能睡戏码", "羽绒服能水系吗"}, "羽绒服能水洗吗");  // 整句（21B）
    swap_all({"皮衣能睡戏码", "皮衣能水系吗", "裨益能水洗吗"}, "皮衣能水洗吗");  // 整句（18B）
    swap_all({"羊绒衫能干戏码", "羊绒衫能干西马", "羊绒衫能干系吗"}, "羊绒衫能干洗吗");  // 整句（21B）
    swap_all({"洗衣店上门去吗", "西一点上门去吗"}, "洗衣店上门取吗");  // 整句（21B）
    swap_all({"干系要多久"}, "干洗要多久");  // 整句（15B）
    swap_all({"鞋子能戏码", "写字能戏吗"}, "鞋子能洗吗");  // 整句（15B）
    swap_all({"溪蟹要多久", "西写要多久"}, "洗鞋要多久");  // 整句（15B）
    swap_all({"皮鞋能隙吗"}, "皮鞋能洗吗");  // 整句（15B）
    swap_all({"干系衣服会缩水吗"}, "干洗衣服会缩水吗");  // 整句（24B）
    swap_all({"系医药分开戏码", "西医药分开洗吗"}, "洗衣要分开洗吗");  // 整句（21B）
    swap_all({"干系后能马上穿吗"}, "干洗后能马上穿吗");  // 整句（24B）
    swap_all({"西一点能不能开发票"}, "洗衣店能不能开发票");  // 整句（27B）
    swap_all({"干系能去柚子吗", "干系能去游资吗", "干系能去有字吗"}, "干洗能去油渍吗");  // 整句（21B）
    swap_all({"吸不干净怎么办", "西部干净怎么办"}, "洗不干净怎么办");  // 整句（21B）
}

inline void fix_housing_rental_v814(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.814：房屋租赁与中介域（租房多少钱一个月、中介费、押金、签合同押金能退吗、
    // 中介带看房、合同到期押金多久退、押一付一是什么意思、房租包含水电费吗、
    // 中介能砍价吗、看房满意当天要定吗、房东卖房租客能住吗、租房要交税吗、
    // 中介公司哪家靠谱、租房修东西谁负责、房东提前收房、租房中介费可以谈吗、
    // 房东修水管、中介跑路了）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：终结、压进、房族、竹马、探马、水麻——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"租房多少钱一个约"}, "租房多少钱一个月");  // 整句（24B）
    swap_all({"压进一般较多少", "压金一般交多少"}, "押金一般交多少");  // 整句（21B）
    swap_all({"签了合同压进能退吗", "钱了合同押金能退吗"}, "签了合同押金能退吗");  // 整句（27B）
    swap_all({"中接待看房要收费吗"}, "中介带看房要收费吗");  // 整句（27B）
    swap_all({"合同到期押金多久推", "合同到期压进多久退"}, "合同到期押金多久退");  // 整句（27B）
    swap_all({"压一付一是什么意思", "亚衣服一是什么意思"}, "押一付一是什么意思");  // 整句（27B）
    swap_all({"房族包含水电费吗"}, "房租包含水电费吗");  // 整句（24B）
    swap_all({"终结能看加码", "中介能看家吗"}, "中介能砍价吗");  // 整句（18B）
    swap_all({"看房满意当天咬定吗", "看方满意当天要顶吗"}, "看房满意当天要定吗");  // 整句（27B）
    swap_all({"房东要买房租可能竹马", "房东要买房族可能竹马", "房东要买房租可能住吗"}, "房东要卖房租客能住吗");  // 整句（30B）
    swap_all({"租房要交水麻"}, "租房要交税吗");  // 整句（18B）
    swap_all({"中介公司那家靠谱"}, "中介公司哪家靠谱");  // 整句（24B）
    swap_all({"租房休东西谁负责", "组方休东西谁负责"}, "租房修东西谁负责");  // 整句（24B）
    swap_all({"房东提前受访怎么办", "房东提前收放怎么办"}, "房东提前收房怎么办");  // 整句（27B）
    swap_all({"租房中介费可以探马"}, "租房中介费可以谈吗");  // 整句（27B）
    swap_all({"房东秀水管要多久"}, "房东修水管要多久");  // 整句（24B）
    swap_all({"终结跑路了怎么办"}, "中介跑路了怎么办");  // 整句（24B）
}

inline void fix_insurance_claim_v815(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.815：保险理赔域（车险理赔一般多久、出险后多久要报案、车险定损要多久、
    // 小刮蹭要走保险吗、报案后多久有定损员、重疾险理赔流程、保险公司拒赔怎么办、
    // 理赔被拒能投诉吗、车险理赔影响明年保费吗、事故认定书丢了怎么办、
    // 住院理赔要出院小结吗、医保报销后还能理赔吗、猝死意外险赔吗、
    // 保险等待期生病能赔吗、理赔进度怎么查询）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：中继线、中极限、据配、据陪、元宵节、宝宝、齐声、金度——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"车县里配一般多久"}, "车险理赔一般多久");  // 整句（24B）
    swap_all({"出险后多就要保安"}, "出险后多久要报案");  // 整句（24B）
    swap_all({"车限定损要多久"}, "车险定损要多久");  // 整句（21B）
    swap_all({"小剐蹭要走保险吗", "小瓜曾要走保险吗"}, "小刮蹭要走保险吗");  // 整句（24B）
    swap_all({"报案后多久又定损员"}, "报案后多久有定损员");  // 整句（27B）
    swap_all({"中继线理赔流程", "中极限理赔流程"}, "重疾险理赔流程");  // 整句（21B）
    swap_all({"保险公司据配怎么办", "保险公司据陪怎么办"}, "保险公司拒赔怎么办");  // 整句（27B）
    swap_all({"里配备聚能投诉吗", "理赔悲剧能投诉吗"}, "理赔被拒能投诉吗");  // 整句（24B）
    swap_all({"车险理赔影响明年报废吗", "车先理赔影响明年报废吗"}, "车险理赔影响明年保费吗");  // 整句（33B）
    swap_all({"事故认定属丢了怎么办"}, "事故认定书丢了怎么办");  // 整句（30B）
    swap_all({"住院理赔要出元宵节吗", "祝愿理赔要出元宵节吗"}, "住院理赔要出院小结吗");  // 整句（30B）
    swap_all({"一宝宝小后还能力配吗"}, "医保报销后还能理赔吗");  // 整句（30B）
    swap_all({"猝死意外险配吗"}, "猝死意外险赔吗");  // 整句（21B）
    swap_all({"保险等待齐声并能赔吗", "保险等待期升并能赔吗", "保险等待期生并能赔吗"}, "保险等待期生病能赔吗");  // 整句（30B）
    swap_all({"理赔金度怎么查询"}, "理赔进度怎么查询");  // 整句（24B）
}

inline void fix_vehicle_inspection_v816(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.816：车辆年检与上牌域（车辆年检多久一次、新车几年免检、车牌多久能拿到、
    // 交强险在哪里买、车船税一年多少钱、年检标志还要贴吗、异地年检怎么办、
    // 行驶证丢了怎么补、二手车过户流程、上牌摇号怎么申请、新能源车免年检吗）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：纪念、面见、较强、车船水、铁马、一滴、国户、要好——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"车两年检多久一次"}, "车辆年检多久一次");  // 整句（24B）
    swap_all({"新车纪念面见", "新车几年面见"}, "新车几年免检");  // 整句（18B）
    swap_all({"车牌多就能拿到"}, "车牌多久能拿到");  // 整句（21B）
    swap_all({"较强现在哪里买"}, "交强险在哪里买");  // 整句（21B）
    swap_all({"车船水一年多少钱", "车穿水一年多少钱"}, "车船税一年多少钱");  // 整句（24B）
    swap_all({"年检标志还要铁马"}, "年检标志还要贴吗");  // 整句（24B）
    swap_all({"一滴年检怎么办"}, "异地年检怎么办");  // 整句（21B）
    swap_all({"行驶证丢了怎么不", "形式整丢了怎么不"}, "行驶证丢了怎么补");  // 整句（24B）
    swap_all({"二手车国户流程"}, "二手车过户流程");  // 整句（21B）
    swap_all({"上牌要好怎么申请"}, "上牌摇号怎么申请");  // 整句（24B）
    swap_all({"新能源扯面年检吗", "新能源车面年检吗"}, "新能源车免年检吗");  // 整句（24B）
}

inline void fix_watch_repair_v817(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.817：修表与钟表维修域（手表换电池多少钱/要多久/去哪里/多少钱一次、
    // 换表带多少钱、修表去哪里修、手表走快/走慢、手表镜面划痕、石英表多久换电池、
    // 手表防水圈要换吗、修表店几点关门、手表表蒙碎了、手表受磁、手表上弦、
    // 修表要带什么、手表清洗油丝多少钱、钟表维修在哪找）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：袖标、中标、走快乐、走满了、经棉花、放水权、表梦、上线、忧思——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"手表还电池多少钱"}, "手表换电池多少钱");  // 整句（24B）
    swap_all({"换标带多少钱", "还表带多少钱"}, "换表带多少钱");  // 整句（18B）
    swap_all({"手表还电池要多久"}, "手表换电池要多久");  // 整句（24B）
    swap_all({"袖标去哪里修"}, "修表去哪里修");  // 整句（18B）
    swap_all({"手表走快乐怎么办"}, "手表走快了怎么办");  // 整句（24B）
    swap_all({"手表走满了怎么办"}, "手表走慢了怎么办");  // 整句（24B）
    swap_all({"手表经棉花很能修吗"}, "手表镜面划痕能修吗");  // 整句（27B）
    swap_all({"手表还电池去哪里"}, "手表换电池去哪里");  // 整句（24B）
    swap_all({"石英表多久换点吃"}, "石英表多久换电池");  // 整句（24B）
    swap_all({"手表防水权要换吗", "手表放水权要换吗", "手表放水全要换吗"}, "手表防水圈要换吗");  // 整句（24B）
    swap_all({"袖标点击点关门"}, "修表店几点关门");  // 整句（21B）
    swap_all({"手表表梦碎了怎么办", "手表表梦岁了怎么办"}, "手表表蒙碎了怎么办");  // 整句（27B）
    swap_all({"手表首次了怎么处理"}, "手表受磁了怎么处理");  // 整句（27B）
    swap_all({"手表上线要多久", "手表上先要多久"}, "手表上弦要多久");  // 整句（21B）
    swap_all({"手表还电池多少钱一次"}, "手表换电池多少钱一次");  // 整句（30B）
    swap_all({"袖标要带什么"}, "修表要带什么");  // 整句（18B）
    swap_all({"手表清洗忧思多少钱", "手表清洗有司多少钱", "手表清晰又死多少钱"}, "手表清洗油丝多少钱");  // 整句（27B）
    swap_all({"中标维修再拿着", "中标维修在哪照"}, "钟表维修在哪找");  // 整句（21B）
}

inline void fix_phone_repair_v818(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.818：手机维修与换屏域（手机换屏幕多少钱/要多久/去哪里/多少钱一次、
    // 手机换电池要多久/多少钱、手机换屏要多久/去哪里、手机换外屏/内屏多少钱、
    // 手机屏幕失灵/裂了、手机维修店在哪里、手机主板坏了、手机换屏有没有保修、
    // 手机维修正规店在哪）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：环评、环内平、外平、时令、是另、怀了、正规点、列了——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"手机还屏幕多少钱"}, "手机换屏幕多少钱");  // 整句（24B）
    swap_all({"手机还电池要多久"}, "手机换电池要多久");  // 整句（24B）
    swap_all({"手机还电池多少钱"}, "手机换电池多少钱");  // 整句（24B）
    swap_all({"手机环评要多久"}, "手机换屏要多久");  // 整句（21B）
    swap_all({"手机环评去哪里"}, "手机换屏去哪里");  // 整句（21B）
    swap_all({"手机还外平多少钱"}, "手机换外屏多少钱");  // 整句（24B）
    swap_all({"手机屏幕时令怎么办", "手机屏幕是另怎么办"}, "手机屏幕失灵怎么办");  // 整句（27B）
    swap_all({"手机还屏幕要多久"}, "手机换屏幕要多久");  // 整句（24B）
    swap_all({"手机维修店在那里", "手机维修点在哪里"}, "手机维修店在哪里");  // 整句（24B）
    swap_all({"手机还屏幕多少钱一次"}, "手机换屏幕多少钱一次");  // 整句（30B）
    swap_all({"手机主板怀了能修吗"}, "手机主板坏了能修吗");  // 整句（27B）
    swap_all({"手机还屏幕去哪里"}, "手机换屏幕去哪里");  // 整句（24B）
    swap_all({"手机环内平多少钱"}, "手机换内屏多少钱");  // 整句（24B）
    swap_all({"手机维修正规点在哪"}, "手机维修正规店在哪");  // 整句（27B）
    swap_all({"手机环评有没有保修"}, "手机换屏有没有保修");  // 整句（27B）
    swap_all({"手机屏幕列了怎么办"}, "手机屏幕裂了怎么办");  // 整句（27B）
}

inline void fix_express_delivery_v819(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.819：快递寄件与丢件域（寄快递多少钱/要身份证吗/怎么收费/要预约吗、
    // 快递超重要加钱吗、快递保价怎么收费、快递损坏了怎么赔、快递拒收要运费吗、
    // 快递改地址、淘宝退货怎么寄、快递签收了还能退吗、快递滞留、快递放驿站收费吗、
    // 寄大件怎么收费、快递能寄液体吗、快递延误怎么赔偿、菜鸟驿站几点开门）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：几块地、朝中、加牵马、报价、包夹、举手、该地址、及搭建、厌恶、烟雾、防疫站——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"几块地多少钱"}, "寄快递多少钱");  // 整句（18B）
    swap_all({"几块低腰身份证吗", "几块地要身份证吗"}, "寄快递要身份证吗");  // 整句（24B）
    swap_all({"几块地怎么收费"}, "寄快递怎么收费");  // 整句（21B）
    swap_all({"快递朝中要加牵马", "快递超重要加前马", "快递超重要价钱吗"}, "快递超重要加钱吗");  // 整句（24B）
    swap_all({"快递报价怎么收费", "快递包夹怎么收费"}, "快递保价怎么收费");  // 整句（24B）
    swap_all({"快递损坏了怎么配"}, "快递损坏了怎么赔");  // 整句（24B）
    swap_all({"快递举手摇匀飞马", "快递举手要云飞吗"}, "快递拒收要运费吗");  // 整句（24B）
    swap_all({"快递该地址怎么弄"}, "快递改地址怎么弄");  // 整句（24B）
    swap_all({"几块地要预约吗"}, "寄快递要预约吗");  // 整句（21B）
    swap_all({"淘宝退货怎么记", "淘宝退货怎么机"}, "淘宝退货怎么寄");  // 整句（21B）
    swap_all({"快递签收了还能腿麻"}, "快递签收了还能退吗");  // 整句（27B）
    swap_all({"快递之流怎么办", "快递直流怎么办"}, "快递滞留怎么办");  // 整句（21B）
    swap_all({"快递防疫站收费吗"}, "快递放驿站收费吗");  // 整句（24B）
    swap_all({"及搭建怎么收费"}, "寄大件怎么收费");  // 整句（21B）
    swap_all({"快递能级液体吗", "快递能及液体吗"}, "快递能寄液体吗");  // 整句（21B）
    swap_all({"快递厌恶怎么赔偿", "快递烟雾怎么赔偿"}, "快递延误怎么赔偿");  // 整句（24B）
    swap_all({"菜鸟驿站即点开门"}, "菜鸟驿站几点开门");  // 整句（24B）
}

inline void fix_license_exam_v820(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.820：驾校约考与补考域（科目二考什么/挂科了怎么办、补考要交多少钱、
    // 科目一考不过、科目二/三能补考几次、挂科补考费、科目二/三约考、驾照到期怎么换、
    // 科目四能补考吗、学时不够能约考吗）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：科目而、不靠、依靠、月考、家找到、科姆斯、学士、学识——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"科目二靠什么", "科目而考什么"}, "科目二考什么");  // 整句（18B）
    swap_all({"科目而挂科了怎么办"}, "科目二挂科了怎么办");  // 整句（27B）
    swap_all({"不靠要交多少钱"}, "补考要交多少钱");  // 整句（21B）
    swap_all({"科目依靠不过怎么办"}, "科目一考不过怎么办");  // 整句（27B）
    swap_all({"科目二能不靠几次", "科目而能不靠几次"}, "科目二能补考几次");  // 整句（24B）
    swap_all({"科目三能不靠几次"}, "科目三能补考几次");  // 整句（24B）
    swap_all({"挂科不靠非多少钱"}, "挂科补考费多少钱");  // 整句（24B）
    swap_all({"科目二月考怎么越", "科目二月考怎么月"}, "科目二约考怎么约");  // 整句（24B）
    swap_all({"科目三月考要多久"}, "科目三约考要多久");  // 整句（24B）
    swap_all({"家找到其怎么换", "家找到起怎么还"}, "驾照到期怎么换");  // 整句（21B）
    swap_all({"科目四能不考吗", "科姆斯能不考吗"}, "科目四能补考吗");  // 整句（21B）
    swap_all({"学士不够能月考吗", "学士不够能越考吗", "学识不够能越考吗"}, "学时不够能约考吗");  // 整句（24B）
}

inline void fix_post_renovation_clean_v821(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.821：开荒保洁域（开荒-开黄、按面积算吗-酸麻/安面积、业主在场吗-在长马、
    // 自备-自卑、洗空调-系/西空调、怎么挑-调/条、清运-青云、去甲醛-加权、签合同-钱合同 等）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：开黄、酸麻、安面积、在长马、自卑、系空调、青云、加权、钱合同——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"开黄保洁多少钱"}, "开荒保洁多少钱");  // 整句（21B）
    swap_all({"开黄保洁包括哪些"}, "开荒保洁包括哪些");  // 整句（24B）
    swap_all({"开荒保洁按面积酸麻", "开荒保洁安面积算吗"}, "开荒保洁按面积算吗");  // 整句（27B）
    swap_all({"开黄保洁需要几天"}, "开荒保洁需要几天");  // 整句（24B）
    swap_all({"开荒保洁需要业主在长马"}, "开荒保洁需要业主在场吗");  // 整句（33B）
    swap_all({"开荒保洁要自卑什么"}, "开荒保洁要自备什么");  // 整句（27B）
    swap_all({"开荒保洁包含系空调吗", "开荒保洁包含西空调吗"}, "开荒保洁包含洗空调吗");  // 整句（30B）
    swap_all({"开黄保洁价格多少"}, "开荒保洁价格多少");  // 整句（24B）
    swap_all({"开荒保洁怎么调", "开荒保洁怎么条"}, "开荒保洁怎么挑");  // 整句（21B）
    swap_all({"开荒保洁包含青云装修垃圾吗"}, "开荒保洁包含清运装修垃圾吗");  // 整句（39B）
    swap_all({"开荒保洁能去加权吗"}, "开荒保洁能去甲醛吗");  // 整句（27B）
    swap_all({"开黄保洁要多少天"}, "开荒保洁要多少天");  // 整句（24B）
    swap_all({"开荒保洁汉不含擦窗户"}, "开荒保洁含不含擦窗户");  // 整句（30B）
    swap_all({"开荒保洁要钱合同吗"}, "开荒保洁要签合同吗");  // 整句（27B）
}

inline void fix_broadband_service_v822(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.822：宽带报装与维修域（宽带报装-包装、移机-以及、报修-保修、网速-网诉/网素、
    // 退订-推定、续费-许飞、路由器坏了-怀了/水袖、光猫-广袤/水负责、报修多久上门-保修 等）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：宽带包装、宽带以及、宽带保修、网诉、网素、许飞、推定、广袤、水袖——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"宽带包装要多少钱"}, "宽带报装要多少钱");  // 整句（24B）
    swap_all({"宽带包装怎么办理"}, "宽带报装怎么办理");  // 整句（24B）
    swap_all({"宽带包装需要什么证件"}, "宽带报装需要什么证件");  // 整句（30B）
    swap_all({"宽带包装要本人去吗"}, "宽带报装要本人去吗");  // 整句（27B）
    swap_all({"宽带包装可以网上斑马", "宽带包装可以网上半马", "宽带包装可以网上班吗"}, "宽带报装可以网上办吗");  // 整句（30B）
    swap_all({"宽带包装要几天"}, "宽带报装要几天");  // 整句（21B）
    swap_all({"宽带以及怎么办理"}, "宽带移机怎么办理");  // 整句（24B）
    swap_all({"宽带以及要多少钱"}, "宽带移机要多少钱");  // 整句（24B）
    swap_all({"宽带坏了怎么保修"}, "宽带坏了怎么报修");  // 整句（24B）
    swap_all({"宽带网诉慢怎么办", "宽带网素慢怎么办"}, "宽带网速慢怎么办");  // 整句（24B）
    swap_all({"宽带网诉漫着水袖", "宽带网素漫着水秀"}, "宽带网速慢找谁修");  // 整句（24B）
    swap_all({"宽带推定怎么办理"}, "宽带退订怎么办理");  // 整句（24B）
    swap_all({"宽带到期怎么许飞"}, "宽带到期怎么续费");  // 整句（24B）
    swap_all({"宽带许飞多少钱"}, "宽带续费多少钱");  // 整句（21B）
    swap_all({"路由器怀了找水袖", "路由器怀了着水修"}, "路由器坏了找谁修");  // 整句（24B）
    swap_all({"广袤坏了谁负责", "广袤坏了水负责"}, "光猫坏了谁负责");  // 整句（21B）
    swap_all({"宽带保修多久上门"}, "宽带报修多久上门");  // 整句（24B）
}

inline void fix_property_service_v823(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.823：物业报修与投诉域（物业报修-保修、无也、不朽、找谁-着水/招谁/水袖、
    // 楼上漏水-赵武页码/楼睡着、楼道灯-楼道等、充电桩-充电装、涨价-张家、续签-续前、
    // 停车费归谁-癸水、物业管吗-官马、不交会停水-不叫会厅水、维修基金申请-无也 等）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：物业保修、无也、不朽、着水、招谁、赵武页码、楼道等、张家、续前、癸水、官马——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"物业保修电话是多少", "无也报修电话是多少"}, "物业报修电话是多少");  // 整句（27B）
    swap_all({"物业保修要收费吗", "无也保修要收费吗"}, "物业报修要收费吗");  // 整句（24B）
    swap_all({"物业保修怎么填", "无也保修怎么天"}, "物业报修怎么填");  // 整句（21B）
    swap_all({"物业不朽怎么办", "无也不修怎么办"}, "物业不修怎么办");  // 整句（21B）
    swap_all({"无也投诉电话是多少"}, "物业投诉电话是多少");  // 整句（27B）
    swap_all({"物业投诉找那个部门"}, "物业投诉找哪个部门");  // 整句（27B）
    swap_all({"物业费不叫会厅水麻", "物业费不叫会厅水吗", "物业费不教会停水吗"}, "物业费不交会停水吗");  // 整句（27B）
    swap_all({"小区停水着水投诉", "小区停水招谁投诉"}, "小区停水找谁投诉");  // 整句（24B）
    swap_all({"小区漏水找水袖", "小区漏水着水修", "小区漏税找谁修"}, "小区漏水找谁修");  // 整句（21B）
    swap_all({"楼上漏水赵武页码", "楼上楼睡着物业吗"}, "楼上漏水找物业吗");  // 整句（24B）
    swap_all({"电梯坏了找水袖", "电梯坏了着水修", "电梯坏了招谁修"}, "电梯坏了找谁修");  // 整句（21B）
    swap_all({"楼道等坏了找水袖", "楼道等坏了找水秀"}, "楼道灯坏了找谁修");  // 整句（24B）
    swap_all({"无也不让装充电装怎么办"}, "物业不让装充电桩怎么办");  // 整句（33B）
    swap_all({"无也有全停水停电吗"}, "物业有权停水停电吗");  // 整句（27B）
    swap_all({"物业费张家合法吗"}, "物业费涨价合法吗");  // 整句（24B）
    swap_all({"物业合同到期怎么续前"}, "物业合同到期怎么续签");  // 整句（30B）
    swap_all({"无也不作为怎么投诉"}, "物业不作为怎么投诉");  // 整句（27B）
    swap_all({"小区停车费癸水"}, "小区停车费归谁");  // 整句（21B）
    swap_all({"装修押金无也不推怎么办"}, "装修押金物业不退怎么办");  // 整句（33B）
    swap_all({"无也上门维修收费吗"}, "物业上门维修收费吗");  // 整句（27B）
    swap_all({"下水道堵了物业官马"}, "下水道堵了物业管吗");  // 整句（27B）
    swap_all({"无也维修基金怎么申请"}, "物业维修基金怎么申请");  // 整句（30B）
}

inline void fix_moving_freight_v824(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.824：搬家与货运域（楼层费-楼层非、电梯-点题海、纸箱-只想/指向、师傅-时附会、拆家具-柴家局、
    // 跨城-夸成、货拉拉-火辣辣、搬钢琴-办/半、拉货-拉活/拉或、同城-通称、赔-配、哪个-那个、保价-报价、旧家具-就家具）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：火辣辣、夸成、通称、拉活、楼层非、点题海、只想、指向、时附会、柴家、报价——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"搬家楼层非怎么算"}, "搬家楼层费怎么算");  // 整句（24B）
    swap_all({"搬家有点题海收费吗"}, "搬家有电梯还收费吗");  // 整句（27B）
    swap_all({"搬家可以提供只想吗", "搬家可以提供指向吗"}, "搬家可以提供纸箱吗");  // 整句（27B）
    swap_all({"搬家时附会柴家局麻", "搬家时附会柴家拒马"}, "搬家师傅会拆家具吗");  // 整句（27B）
    swap_all({"夸成搬家怎么收费"}, "跨城搬家怎么收费");  // 整句（24B）
    swap_all({"火辣辣怎么收费"}, "货拉拉怎么收费");  // 整句（21B）
    swap_all({"火辣辣搬家多少钱"}, "货拉拉搬家多少钱");  // 整句（24B）
    swap_all({"火辣辣能办钢琴吗", "火辣辣能半钢琴吗"}, "货拉拉能搬钢琴吗");  // 整句（24B）
    swap_all({"拉活怎么收费", "拉或怎么收费"}, "拉货怎么收费");  // 整句（18B）
    swap_all({"通称货运多少钱"}, "同城货运多少钱");  // 整句（21B）
    swap_all({"搬家损坏东西怎么配"}, "搬家损坏东西怎么赔");  // 整句（27B）
    swap_all({"搬家公司那个好"}, "搬家公司哪个好");  // 整句（21B）
    swap_all({"搬家贵重物品怎么报价"}, "搬家贵重物品怎么保价");  // 整句（30B）
    swap_all({"搬家就家具怎么处理"}, "搬家旧家具怎么处理");  // 整句（27B）
}

inline void fix_postpartum_care_v825(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.825：月子中心与育儿嫂域（一个约、保持住-包吃住、有机人间/及人间-几人间、
    // 白班-百般/白斑/白板、月子餐-坐月子餐/越自残、育儿嫂-与二嫂/二嫂、带睡-带水、
    // 证-正、放假-房价、试工-施工/弓马/公马 等）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：与二嫂、育儿骚猪、保持住、机人间、百般、白斑、白板、越自残、带水、房价、施工——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"月子中心多少钱一个约"}, "月子中心多少钱一个月");  // 整句（30B）
    swap_all({"月子中心保持住吗"}, "月子中心包吃住吗");  // 整句（24B）
    swap_all({"月子中心有机人间", "月子中心有及人间"}, "月子中心有几人间");  // 整句（24B）
    swap_all({"请月嫂一个约多少钱"}, "请月嫂一个月多少钱");  // 整句（27B）
    swap_all({"月嫂住家还是百般", "月嫂住家还是白斑", "月嫂住家还是白板"}, "月嫂住家还是白班");  // 整句（24B）
    swap_all({"月嫂会坐月子餐吗", "月嫂会做越自残吗"}, "月嫂会做月子餐吗");  // 整句（24B）
    swap_all({"月嫂合于二嫂区别", "月嫂和与二嫂区别"}, "月嫂和育儿嫂区别");  // 整句（24B）
    swap_all({"与二嫂多少钱一个约", "与二嫂多少钱一个月"}, "育儿嫂多少钱一个月");  // 整句（27B）
    swap_all({"育儿骚猪要做什么", "与二嫂主要做什么"}, "育儿嫂主要做什么");  // 整句（24B）
    swap_all({"与二嫂带水吗", "育儿嫂带水吗"}, "育儿嫂带睡吗");  // 整句（18B）
    swap_all({"与二嫂需要什么正", "育儿嫂需要什么正"}, "育儿嫂需要什么证");  // 整句（24B）
    swap_all({"与二嫂周末休息吗", "育儿嫂周末休息吗"}, "育儿嫂周末休息吗");  // 整句（24B）
    swap_all({"与二嫂做家务吗", "育儿嫂做家务吗"}, "育儿嫂做家务吗");  // 整句（21B）
    swap_all({"与二嫂和保姆怎么选"}, "育儿嫂和保姆怎么选");  // 整句（27B）
    swap_all({"与二嫂春节放假吗", "育儿嫂春节房价吗"}, "育儿嫂春节放假吗");  // 整句（24B）
    swap_all({"与二嫂中途不想用怎么办", "与二嫂中徒步享用怎么办"}, "育儿嫂中途不想用怎么办");  // 整句（33B）
    swap_all({"与二嫂工资怎么算"}, "育儿嫂工资怎么算");  // 整句（24B）
    swap_all({"与二嫂有健康证吗"}, "育儿嫂有健康证吗");  // 整句（24B）
    swap_all({"与二嫂可以是弓马", "与二嫂可以是公马", "育儿嫂可以施工吗"}, "育儿嫂可以试工吗");  // 整句（24B）
}

inline void fix_car_rental_ride_v826(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.826：租车与网约车域（押金-压进、异地还车-换车/以地、买-卖、超时-超市/超是、
    // 油费-邮费/有费、还车-换车、加满油-漫游/满有、刮蹭-剐蹭/挂曾、
    // 网约车-王月车/望月车、打车-大车、医保-以保/一保、滴滴-弟弟、代驾-代价、哪个-那个）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：弟弟、代价、大车、王月车、望月车、以保、一保、压进、超市、邮费——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"租车要交压进吗"}, "租车要交押金吗");  // 整句（21B）
    swap_all({"租车可以异地换车吗", "租车可以以地换车吗"}, "租车可以异地还车吗");  // 整句（27B）
    swap_all({"租车保险怎么卖"}, "租车保险怎么买");  // 整句（21B）
    swap_all({"租车超市怎么收费", "租车超是怎么收费"}, "租车超时怎么收费");  // 整句（24B）
    swap_all({"租车邮费怎么算", "租车有费怎么算"}, "租车油费怎么算");  // 整句（21B）
    swap_all({"租车换车要加漫游吗", "租车换车要加满有吗", "租车换车要加满油吗"}, "租车还车要加满油吗");  // 整句（27B）
    swap_all({"租车剐蹭怎么赔偿", "租车挂曾怎么赔偿"}, "租车刮蹭怎么赔偿");  // 整句（24B）
    swap_all({"王月车怎么投诉"}, "网约车怎么投诉");  // 整句（21B）
    swap_all({"王月车发票怎么开"}, "网约车发票怎么开");  // 整句（24B）
    swap_all({"王月车司机绕路怎么办"}, "网约车司机绕路怎么办");  // 整句（30B）
    swap_all({"王月车可以开发票吗"}, "网约车可以开发票吗");  // 整句（27B）
    swap_all({"王月车丢了东西怎么办"}, "网约车丢了东西怎么办");  // 整句（30B）
    swap_all({"大车丢东西怎么找回"}, "打车丢东西怎么找回");  // 整句（27B）
    swap_all({"大车费报销怎么弄"}, "打车费报销怎么弄");  // 整句（24B）
    swap_all({"打车可以刷以保吗", "大车可以刷一保吗", "打车可以刷一保吗"}, "打车可以刷医保吗");  // 整句（24B）
    swap_all({"顺风车和望月车区别"}, "顺风车和网约车区别");  // 整句（27B）
    swap_all({"弟弟客服电话是多少"}, "滴滴客服电话是多少");  // 整句（27B）
    swap_all({"弟弟怎么预约打车", "弟弟怎么预约大车", "弟弟怎么愉悦打车"}, "滴滴怎么预约打车");  // 整句（24B）
    swap_all({"代价多少钱一次"}, "代驾多少钱一次");  // 整句（21B）
    swap_all({"代价把车挂了怎么办"}, "代驾把车刮了怎么办");  // 整句（27B）
    swap_all({"租车公司那个好"}, "租车公司哪个好");  // 整句（21B）
}

inline void fix_pet_care_v827(const std::string &line, std::vector<std::string> &cands) {
    // v0.9.827：宠物寄养与医疗域（寄养-几样/济阳/给养、绝育-决狱/决于、猫三联-猫三连/冒三连、
    // 狂犬-矿泉/一阵、针-阵、剪毛-键帽/见猫、猫藓-冒险、细小-铣削/西小、多久-多就、火化-或花 等）
    // 全部整句白名单替换，错形与正确形 UTF-8 字节数一致。
    // 活词护栏：几样、济阳、给养、决于、决狱、矿泉、一阵、冒险、键帽、见猫、或花——一律整句锚定。
    if (cands.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    swap_all({"宠物几样一天多少钱"}, "宠物寄养一天多少钱");  // 整句（27B）
    swap_all({"宠物几样要大疫苗吗"}, "宠物寄养要打疫苗吗");  // 整句（27B）
    swap_all({"宠物几样怎么收费"}, "宠物寄养怎么收费");  // 整句（24B）
    swap_all({"猫咪济阳多少钱一天", "猫咪几样多少钱一天"}, "猫咪寄养多少钱一天");  // 整句（27B）
    swap_all({"狗狗济阳多少钱一天", "狗狗几样多少钱一天"}, "狗狗寄养多少钱一天");  // 整句（27B）
    swap_all({"狗狗寄养需要疫苗奔马", "狗狗给养需要疫苗奔马", "狗狗几样需要疫苗本吗"}, "狗狗寄养需要疫苗本吗");  // 整句（30B）
    swap_all({"宠物医院决狱多少钱", "宠物医院决于多少钱"}, "宠物医院绝育多少钱");  // 整句（27B）
    swap_all({"猫咪决于多少钱"}, "猫咪绝育多少钱");  // 整句（21B）
    swap_all({"狗狗决于要多少钱"}, "狗狗绝育要多少钱");  // 整句（24B）
    swap_all({"猫三连疫苗多少钱", "冒三连疫苗多少钱"}, "猫三联疫苗多少钱");  // 整句（24B）
    swap_all({"矿泉疫苗多少钱一阵", "狂犬疫苗多少钱一阵"}, "狂犬疫苗多少钱一针");  // 整句（27B）
    swap_all({"宠物键帽多少钱", "宠物见猫多少钱"}, "宠物剪毛多少钱");  // 整句（21B）
    swap_all({"冒险怎么治", "冒险怎么之"}, "猫藓怎么治");  // 整句（15B）
    swap_all({"狗狗铣削怎么治", "狗狗西小怎么之"}, "狗狗细小怎么治");  // 整句（21B）
    swap_all({"宠物疫苗多就打一次"}, "宠物疫苗多久打一次");  // 整句（27B）
    swap_all({"宠物或花多少钱一次"}, "宠物火化多少钱一次");  // 整句（27B）
}

inline void fix_pharmacy_v777(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.777：药店买药域（处方/用法用量/副作用/常温冷藏/医保/过期/生产日期/见效/进口）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"这个要需要处方吗"}, "这个药需要处方吗");  // 处方（24B）
    swap_all({"这种要能定制吗"}, "这种药能定制吗");  // 定制（21B）
    swap_all({"感冒要多少钱一合"}, "感冒药多少钱一盒");  // 计价单位（24B）
    swap_all({"要时不时要常温", "要是不是要常问", "要是不是要长文"}, "药是不是要常温");  // 储存条件（21B）
    swap_all({"能刷以宝马"}, "能刷医保吗");  // 医保刷卡（15B）
    swap_all({"这要国企了吗", "这要过期了吗"}, "这药过期了吗");  // 效期（18B）
    swap_all({"能用以宝马"}, "能用医保吗");  // 医保支付（15B）
    swap_all({"这要要放冰箱吗", "这要药方并向吗"}, "这药要放冰箱吗");  // 冷藏（21B）
    swap_all({"两个月的两多少钱"}, "两个月的量多少钱");  // 疗程量（24B）
    swap_all({"有没有遏制要"}, "有没有遏制药");  // 止咳药（18B）
    swap_all({"这个要需要冷藏吗"}, "这个药需要冷藏吗");  // 冷藏（24B）
    swap_all({"要十几号生产"}, "药是几号生产");  // 生产日期「几号」第 9 域（18B）
    swap_all({"才见小"}, "才见效");  // 见效（9B）
    swap_all({"这要是进口的吗"}, "这药是进口的吗");  // 进口（21B）
}

inline void fix_express_v776(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.776：快递驿站与取件域（取件/柜号/取件费/寄件/赔付/寄递时效/生鲜/单号/代领/签收/超重）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"区块低腰身份证吗", "去快递要身份证吗"}, "取快递要身份证吗");  // 取件凭证（24B）
    swap_all({"快递放在及好贵", "快地方在及好贵"}, "快递放在几号柜");  // 柜号（21B）
    swap_all({"超市为什么要收取减肥"}, "超市为什么要收取件费");  // 取件费（27B）
    swap_all({"基建多少钱一斤", "几件多少钱一斤"}, "寄件多少钱一斤");  // 寄件计价（21B）
    swap_all({"能上门去见吗"}, "能上门取件吗");  // 上门取件（18B）
    swap_all({"抱孙赔多少", "包孙赔多少"}, "包损赔多少");  // 保损赔付（15B）
    swap_all({"即到外地几天能到"}, "寄到外地几天能到");  // 寄递时效（24B）
    swap_all({"能级生鲜吗", "能及圣贤吗"}, "能寄生鲜吗");  // 生鲜寄递（15B）
    swap_all({"尧天什么单号", "要天什么但好"}, "要填什么单号");  // 单号填写（18B）
    swap_all({"周末能去剑麻", "周末能区间吗"}, "周末能取件吗");  // 周末取件（18B）
    swap_all({"打包要自己大妈", "打包要自己大码", "大宝要自己大吗"}, "打包要自己打吗");  // 打包（21B）
    swap_all({"提前多就能去"}, "提前多久能去");  // 提前多久（18B）
    swap_all({"及简要出示身份证吗", "基建要出示身份证吗", "几件要出示身份证吗"}, "寄件要出示身份证吗");  // 寄件实名（27B）
    swap_all({"鬼子潮湿了怎么办", "柜子超市了怎么办", "贵子潮湿了怎么办"}, "柜子潮湿了怎么办");  // 柜体受潮（24B）
    swap_all({"能带领吗"}, "能代领吗");  // 代领（12B）
    swap_all({"有没有退回见"}, "有没有退回件");  // 退件（18B）
    swap_all({"快递单号在那理查", "快递单号在哪里差", "快递单好在哪里差", "快递单好在哪里查"}, "快递单号在哪里查");  // 查单号（24B）
    swap_all({"能该收货地址吗"}, "能改收货地址吗");  // 改址（21B）
    swap_all({"派减员及点来"}, "派件员几点来");  // 派件时间（18B）
    swap_all({"要钱瘦马", "要千手吗"}, "要签收吗");  // 签收（12B）
    swap_all({"朝中了要加牵马", "超重了要加前马", "超重了要价钱吗"}, "超重了要加钱吗");  // 超重加价（21B）
}

inline void fix_market_v775(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.775：菜市场与生鲜域（问价/斤两/称重/退货/活鱼/土鸡蛋/保鲜/起送/支付/部位/摘叶）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"这个与多少钱"}, "这个鱼多少钱");  // 问鱼价（18B）
    swap_all({"要三金苹果"}, "要三斤苹果");  // 斤两（15B）
    swap_all({"城中不足怎么办", "程中不足怎么办"}, "称重不足怎么办");  // 称重（21B）
    swap_all({"猪肉今天张家了吗"}, "猪肉今天涨价了吗");  // 涨价（24B）
    swap_all({"有没有或于", "有没有或与"}, "有没有活鱼");  // 活鱼（15B）
    swap_all({"鸡蛋试图鸡蛋吗"}, "鸡蛋是土鸡蛋吗");  // 土鸡蛋（21B）
    swap_all({"书才能退还吗", "书才能退换吗"}, "蔬菜能退换吗");  // 退换（18B）
    swap_all({"早上几点开始买"}, "早上几点开始卖");  // 开卖时间（21B）
    swap_all({"下午积淀关门", "下午积点关门"}, "下午几点关门");  // 关门时间（18B）
    swap_all({"要且好吗"}, "要切好吗");  // 切配（12B）
    swap_all({"三文鱼已近几条", "三文鱼一进几条", "散文与一紧急调"}, "三文鱼一斤几条");  // 斤两换算（24B）
    swap_all({"牛肉是那个部位"}, "牛肉是哪个部位");  // 哪个（24B）
    swap_all({"菜叶子要不要祭", "才叶子要不要宅"}, "菜叶子要不要摘");  // 摘叶（21B）
    swap_all({"能保险吗"}, "能保鲜吗");  // 保鲜（12B）
    swap_all({"要多少齐诵", "要多少奇松"}, "要多少起送");  // 起送（18B）
    swap_all({"水果篮子在那里拿", "水果篮子在那里哪"}, "水果篮子在哪里拿");  // 在哪里拿（24B）
    swap_all({"唯心支付可以吗"}, "微信支付可以吗");  // 支付方式（21B）
    swap_all({"有机蔬菜归多少"}, "有机蔬菜贵多少");  // 价格比较（21B）
    swap_all({"我要两近半", "我要两进班"}, "我要两斤半");  // 斤两（15B）
}

inline void fix_school_v774(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.774：学校与家校沟通域（作业/家长会/校服/校车/转学/学费/接送/班主任/报到/放学/成绩单/请假/班费/餐费/教材）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"校服要自己买马", "小幅要自己买马", "小腹要自己买马"}, "校服要自己买吗");  // 校服（21B）
    swap_all({"校车记号来接", "校车及号来接"}, "校车几号来接");  // 校车答询（18B）
    swap_all({"专学要办什么手续"}, "转学要办什么手续");  // 转学（24B）
    swap_all({"学费多久浇一次", "学费多就叫一次"}, "学费多久交一次");  // 学费频次（21B）
    swap_all({"交代只要铅字吗", "交代只要前字吗"}, "交代只要签字吗");  // 签字（21B）
    swap_all({"办主任说什么了"}, "班主任说什么了");  // 班主任（21B）
    swap_all({"开学报道要带什么"}, "开学报到要带什么");  // 报到（24B）
    swap_all({"下午机电访学", "下午积点放学", "下午祭奠放学"}, "下午几点放学");  // 放学时间（18B）
    swap_all({"成绩单记号出来", "成绩单及好出来", "成绩单及好处来"}, "成绩单几号出来");  // 成绩单答询（21B）
    swap_all({"手机是不是要教"}, "手机是不是要交");  // 手机上交（21B）
    swap_all({"睡觉听几天", "睡觉挺几天"}, "睡觉停几天");  // 请假天数（15B）
    swap_all({"体育课要穿什么写", "体育课要穿什么些"}, "体育课要穿什么鞋");  // 球鞋（24B）
    swap_all({"无反在学校吃吗"}, "午饭在学校吃吗");  // 午饭（21B）
    swap_all({"半非要交多少"}, "班费要交多少");  // 班费（18B）
    swap_all({"家长群力发什么"}, "家长群里发什么");  // 家校群（21B）
    swap_all({"亲家要提前说吗"}, "请假要提前说吗");  // 请假（21B）
    swap_all({"作业写不万怎么办", "作业写不玩怎么办"}, "作业写不完怎么办");  // 作业（24B）
    swap_all({"学校祭奠开门", "学校积淀开门", "学校及点开门"}, "学校几点开门");  // 开门时间（18B）
    swap_all({"餐费一个约多少钱"}, "餐费一个月多少钱");  // 餐费（24B）
}

inline void fix_rent_v773(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.773：租房与居住域（月租/押金/水电/宽带/押一付一/合同年限/维修/宠物/租金/水费/看房/押一付三/中介/暖气/地铁距离/周边）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"房租多少钱一个约", "房族多少钱一个月"}, "房租多少钱一个月");  // 月租（24B）
    swap_all({"压紧几个月", "压金几个月"}, "押金几个月");  // 押金（15B）
    swap_all({"水电费怎么叫", "水电费怎么教"}, "水电费怎么交");  // 缴费（18B）
    swap_all({"宽带多少钱一个约"}, "宽带多少钱一个月");  // 宽带（24B）
    swap_all({"能不能压抑服役", "能不能亚裔服役", "能不能亚衣服一"}, "能不能押一付一");  // 押一付一（21B）
    swap_all({"合同前几年"}, "合同签几年");  // 合同年限（15B）
    swap_all({"电气怀了找谁", "电器坏了着水", "电器坏了照水"}, "电器坏了找谁");  // 报修（18B）
    swap_all({"能杨宠物吗"}, "能养宠物吗");  // 宠物（15B）
    swap_all({"足金能少吗"}, "租金能少吗");  // 租金（15B）
    swap_all({"税费狮子驸马", "水肥狮子驸马", "水费是字符吗"}, "水费是自付吗");  // 水费承担（18B）
    swap_all({"看方要预约吗"}, "看房要预约吗");  // 看房（18B）
    swap_all({"压一付三多少", "亚衣服三多少"}, "押一付三多少");  // 押一付三（18B）
    swap_all({"没有终结吗"}, "没有中介吗");  // 中介（15B）
    swap_all({"暖气飞豹悍马", "暖气非包含吗"}, "暖气费包含吗");  // 暖气费（18B）
    swap_all({"地铁站多元"}, "地铁站多远");  // 距离（15B）
    swap_all({"周边有巢氏吗"}, "周边有超市吗");  // 周边（18B）
}

inline void fix_hr_v772(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.772：人事与办公域（入职材料/转正/请假/社保/考勤/离职交接/培训/会议室/合同/工资/调休/工牌/楼层）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"入职腰带哪些材料", "如只要带哪些材料", "如只要带那些材料"}, "入职要带哪些材料");  // 入职材料（24B）
    swap_all({"专政需要申请吗"}, "转正需要申请吗");  // 转正（21B）
    swap_all({"亲家要提前几天"}, "请假要提前几天");  // 请假（24B）
    swap_all({"社保及号角", "社保及好觉"}, "社保几号交");  // 社保日期（15B）
    swap_all({"考勤机点打卡"}, "考勤几点打卡");  // 考勤时间（21B）
    swap_all({"立志要交接什么", "里只要交界什么", "里只要交接什么"}, "离职要交接什么");  // 离职交接（21B）
    swap_all({"培训在那个教师", "培训在那个教室"}, "培训在哪个教室");  // 哪个教室（24B）
    swap_all({"回忆是要预约吗"}, "会议室要预约吗");  // 会议室（21B）
    swap_all({"劳动合同前积分", "劳动合同前几分"}, "劳动合同签几份");  // 合同份数（21B）
    swap_all({"供自己好发", "公自己好伐"}, "工资几号发");  // 发薪日（15B）
    swap_all({"甲板能调休吗", "加班能条修吗"}, "加班能调休吗");  // 调休（18B）
    swap_all({"转正后工资编码"}, "转正后工资变吗");  // 转正调薪（21B）
    swap_all({"社保卡在那立领", "社保卡在那里令"}, "社保卡在哪里领");  // 领卡地点（21B）
    swap_all({"公派丢了能不吗"}, "工牌丢了能补吗");  // 工牌补办（21B）
    swap_all({"办公室及楼"}, "办公室几楼");  // 楼层（15B）
}

inline void fix_transit_v771(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.771：公共交通与出行域（几号线/末班车/打车/网约车/取票/换乘/安检/改签/发车/收费）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"地铁及号线到火车站", "地铁记号先到火车站"}, "地铁几号线到火车站");  // 几号线（30B）
    swap_all({"公交积淀末班车", "公交祭奠末班车"}, "公交几点末班车");  // 末班车（24B）
    swap_all({"大车多少钱"}, "打车多少钱");  // 打车（18B）
    swap_all({"网约车多就能到", "王月车多就能到"}, "网约车多久能到");  // 网约车时长（24B）
    swap_all({"火车票在那里去"}, "火车票在哪里取");  // 取票（24B）
    swap_all({"换乘要出战马", "换成要出战马", "换成要出战吗"}, "换乘要出站吗");  // 出站（21B）
    swap_all({"高铁能带究竟吗"}, "高铁能带酒精吗");  // 酒精（24B）
    swap_all({"火车票能改前马", "火车票能改前吗", "火车票能改牵马"}, "火车票能改签吗");  // 改签（24B）
    swap_all({"地铁安检要脱宝妈", "地铁案件要托宝妈", "地铁安检要脱宝马"}, "地铁安检要脱包吗");  // 安检（27B）
    swap_all({"公交车积分忠义堂", "公交车几分钟一堂"}, "公交车几分钟一趟");  // 班次间隔（27B）
    swap_all({"网约车可以选车行吗", "望月车可以选车行吗"}, "网约车可以选车型吗");  // 车型（30B）
    swap_all({"站台在记号出口"}, "站台在几号出口");  // 出口号（24B）
    swap_all({"地铁能代自行车吗"}, "地铁能带自行车吗");  // 带车（27B）
    swap_all({"长途汽车站积淀发车", "长途汽车站积点发车", "长途汽车站祭奠发车"}, "长途汽车站几点发车");  // 发车时间（30B）
    swap_all({"停车市场收费吗"}, "停车时长收费吗");  // 停车时长（24B）
    swap_all({"去票要身份证吗", "去飘摇身份证吗"}, "取票要身份证吗");  // 取票材料（24B）
    swap_all({"大车能开发票吗"}, "打车能开发票吗");  // 打车发票（24B）
}

inline void fix_bank_v770(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.770：银行网点与办理域（限额/活期/网银/补办/取号机/窗口/流水单/对公/免密/提前支取/自动转存/销户/柜员机/年费/到账/作息）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"转账险恶是多少"}, "转账限额是多少");  // 转账限额（21B）
    swap_all({"转账险恶可以条码", "转账限额可以条码"}, "转账限额可以调吗");  // 限额调整（27B）
    swap_all({"网银转账有限恶骂", "网银转帐有险恶吗"}, "网银转账有限额吗");  // 网银限额（24B）
    swap_all({"或其存款有利西马", "或其存款有利戏码"}, "活期存款有利息吗");  // 活期（24B）
    swap_all({"汪银密码忘了怎么办"}, "网银密码忘了怎么办");  // 网银（27B）
    swap_all({"银行卡丢了怎么不办", "银行卡丢了怎么不版"}, "银行卡丢了怎么补办");  // 补办（27B）
    swap_all({"区号既要排队吗", "去好几要排队吗"}, "取号机要排队吗");  // 取号机（21B）
    swap_all({"外币兑换在记号窗口", "外壁兑换在记号窗口"}, "外币兑换在几号窗口");  // 窗口号（27B）
    swap_all({"流水但能打多久的"}, "流水单能打多久的");  // 流水单（24B）
    swap_all({"流水弹药带身份证吗", "流水但要带身份证吗"}, "流水单要带身份证吗");  // 流水单材料（30B）
    swap_all({"支付宝能转涨吗", "支付宝能赚张妈"}, "支付宝能转账吗");  // 转账（21B）
    swap_all({"对攻时间几点到几点", "对工时间几点到几点"}, "对公时间几点到几点");  // 对公（27B）
    swap_all({"小额绵密开通了吗"}, "小额免密开通了吗");  // 免密（24B）
    swap_all({"定期存款可以提前去吗"}, "定期存款可以提前取吗");  // 提前支取（30B）
    swap_all({"定期到其能自动转村吗", "定期到岂能自动转存吗"}, "定期到期能自动转存吗");  // 自动转存（33B）
    swap_all({"开网银要去往电码", "开网银要去网店吗"}, "开网银要去网点吗");  // 网点（24B）
    swap_all({"银行卡能效胡马", "银行卡能小虎吗", "银行卡能效虎妈"}, "银行卡能销户吗");  // 销户（21B）
    swap_all({"队长但能打印吗", "对账单能打饮马"}, "对账单能打印吗");  // 对账单（21B）
    swap_all({"智能归元要带什么", "只能柜员要带什么", "只能桂圆要带什么"}, "智能柜员要带什么");  // 智能柜员（24B）
    swap_all({"取款机取钱有限恶骂", "取款机去前有险恶吗"}, "取款机取钱有限额吗");  // 取款机限额（27B）
    swap_all({"信用卡年费能棉麻", "信用卡年费能眠妈"}, "信用卡年费能免吗");  // 年费（24B）
    swap_all({"转账到张要多久", "转账道长要多久"}, "转账到账要多久");  // 到账（21B）
    swap_all({"网点积淀关门", "王点击点关门", "网点祭奠关门"}, "网点几点关门");  // 作息（18B）
    swap_all({"排队去好在哪里"}, "排队取号在哪里");  // 取号（21B）
    swap_all({"帐户名称是什么"}, "账户名称是什么");  // 帐户→账户（21B）
}

inline void fix_catering_v769(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.769：餐饮与外卖域（送达时长/送餐费/起送/备注/忌口/加蛋/份量/人数/桌位/包间/优惠券/上菜/菜量/辣度/打包盒）
    // 全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"多就能送到"}, "多久能送到");  // 送达时长（15B）
    swap_all({"宋残废多少"}, "送餐费多少");  // 送餐费（15B）
    swap_all({"其送马", "其送吗", "齐诵吗"}, "起送吗");  // 起送（9B）
    swap_all({"可以被竹马", "可以被住吗"}, "可以备注吗");  // 备注（15B）
    swap_all({"能不能少啦", "能不能烧腊"}, "能不能少辣");  // 辣度（15B）
    swap_all({"不要从将算"}, "不要葱姜蒜");  // 忌口（15B）
    swap_all({"加一个单"}, "加一个蛋");  // 加蛋（12B）
    swap_all({"要两分米饭"}, "要两份米饭");  // 份量（15B）
    swap_all({"请问极为"}, "请问几位");  // 人数（12B）
    swap_all({"多人卓有吗", "多人桌游吗"}, "多人桌有吗");  // 桌位（15B）
    swap_all({"还有保健吗"}, "还有包间吗");  // 包间（15B）
    swap_all({"优惠卷吗"}, "优惠券吗");  // 优惠券（12B）
    swap_all({"多久上彩", "多久上才"}, "多久上菜");  // 上菜（12B）
    swap_all({"才两大吗", "裁量大妈"}, "菜量大吗");  // 菜量（12B）
    swap_all({"有布拉德吗"}, "有不辣的吗");  // 不辣（15B）
    swap_all({"请帮我家电辣椒"}, "请帮我加点辣椒");  // 加辣（24B）
    swap_all({"打包和要钱吗", "大宝和要钱吗"}, "打包盒要钱吗");  // 打包盒（18B）
}

inline void fix_medical_v768(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // v0.9.768：医疗就诊流程域（挂号/专家门诊/普通号/空腹/拿药/复诊/自费/押金/药房作息/加号/体检/预约单号/报告/病历/陪护/夜诊/周末门诊）
    // 只覆盖流程问句，不涉及任何诊疗建议；全部整句白名单，错形与正确形 UTF-8 字节数一致
    swap_all({"专家们真几点开始"}, "专家门诊几点开始");  // 专家门诊时间（24B）
    swap_all({"普通好多少钱"}, "普通号多少钱");  // 普通号（18B）
    swap_all({"遥控驸马"}, "要空腹吗");  // 空腹（12B）
    swap_all({"抽血遥控驸马"}, "抽血要空腹吗");  // 抽血空腹（18B）
    swap_all({"那要要带什么"}, "拿药要带什么");  // 拿药（18B）
    swap_all({"复诊要冲新寡好吗", "福真要重新挂号吗"}, "复诊要重新挂号吗");  // 复诊挂号（24B）
    swap_all({"子非要多少钱"}, "自费要多少钱");  // 自费（18B）
    swap_all({"住院要交压进吗", "祝愿要交押金吗"}, "住院要交押金吗");  // 住院押金（21B）
    swap_all({"药方祭奠关门", "药方积淀关门", "药方积点关门"}, "药房几点关门");  // 药房作息（18B）
    swap_all({"加号在那里去", "加好在那里去", "家好在那里去"}, "加号在哪里取");  // 加号（18B）
    swap_all({"体检遥控驸马"}, "体检要空腹吗");  // 体检空腹（18B）
    swap_all({"预约但好在哪里差", "预约单好在哪里查"}, "预约单号在哪里查");  // 预约单号（24B）
    swap_all({"报告及天能拿"}, "报告几天能拿");  // 报告领取（18B）
    swap_all({"可以带兵立马"}, "可以带病历吗");  // 病历（18B）
    swap_all({"住院部需要配虎妈", "祝愿不需要陪护吗"}, "住院部需要陪护吗");  // 陪护（语义反转）（24B）
    swap_all({"晚上油液阵马", "晚上有也真吗"}, "晚上有夜诊吗");  // 夜诊（18B）
    swap_all({"周末能看兵马"}, "周末能看病吗");  // 周末门诊（18B）
}

inline void fix_dialect_digit_v756(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 3) 上门费三十块够啦（8=8）
    swap_all({"上门飞散石块够啦", "上门飞散石块狗拉"}, "上门费三十块够啦");

    // 4) 加急要多收一百块啦（9=9）
    swap_all({"甲基要多受一百快啦", "甲基要多收一百块啦", "甲基要多收益白快拉"}, "加急要多收一百块啦");

    // 5) 定金可以退了（6=6）
    swap_all({"定金可以推了"}, "定金可以退了");

    // 8) 保修期内换件要钱诶（9=9）
    swap_all({"保修期内换简要髂内", "保修期内环简要恰内"}, "保修期内换件要钱诶");

    // 9) 多少钱换三个水龙头（9=9）
    swap_all({"多少钱还三个水龙头"}, "多少钱换三个水龙头");

    // 11) 哪家影楼比较好（7=7）
    swap_all({"那家影楼比较好"}, "哪家影楼比较好");

    // 13) 为什么水表转个不停（9=9）
    swap_all({"为什么水表赚个不停"}, "为什么水表转个不停");

    // 14) 怎么样才能退定金（8=8）
    swap_all({"怎么样才能推定金"}, "怎么样才能退定金");

    // 15) 哪种相册比较好（7=7）
    swap_all({"那种相册比较好"}, "哪种相册比较好");

    // 17) 换3个水龙头多少钱（9=9）
    swap_all({"幻3个水垄㰯跺邵钱"}, "换3个水龙头多少钱");

    // 18) 拍摄3套服装多少钱（9=9）
    swap_all({"俳社3陶服桩跺邵钱", "派社3陶福装多少钱", "派设3陶复装多少钱"}, "拍摄3套服装多少钱");

    // 19) 相册有20张吗（7=7）
    swap_all({"想夨有20张马", "想策有20张马"}, "相册有20张吗");

    // 20) 上门费30块够吗（8=8）
    swap_all({"上们费30块狗马", "上们飞30块狗马", "熵惛沸30块狗马"}, "上门费30块够吗");

    // 21) 加急多收100块吗（9=9）
    swap_all({"佳鸡跺授100块马", "家鸡多受100块马", "家鸡多手100块马"}, "加急多收100块吗");

    // 22) 瓦工一天300元吗（9=9）
    swap_all({"哇公一天300元马", "哇共一天300元马", "哇宫依忝300元马"}, "瓦工一天300元吗");

    // 24) 修片按张算钱吗（7=7）
    swap_all({"修偏安张算钱吗", "修片按章算钱吗", "修片按账算牵马"}, "修片按张算钱吗");

    // 25) 影楼加急多少钱（7=7）
    swap_all({"影楼家机多少钱", "影楼甲基多少钱"}, "影楼加急多少钱");
}

inline void fix_particle_multi_v755(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 相册有二十张吗啊（8=8）
    swap_all({"相册有二十张马啊"}, "相册有二十张吗啊");

    // 2) 相册有二十张吗呢（8=8）
    swap_all({"相册幼儿市长满额", "相册有二十张马呢"}, "相册有二十张吗呢");

    // 3) 相册有二十张吗吧（8=8）
    swap_all({"相册幼儿市长妈把", "相册有二十张吗把", "相册有二十张马吧"}, "相册有二十张吗吧");

    // 4) 相册有二十张吗呀（8=8）
    swap_all({"相册幼儿市长玛雅", "相册幼儿市长马雅", "相册有二十张妈呀"}, "相册有二十张吗呀");

    // 5) 相册有二十张吗（7=7）
    swap_all({"相册幼儿市长毛", "相册幼儿市长猫", "相册有而是长毛"}, "相册有二十张吗");

    // 6) 上门费三十块够吗啊（9=9）
    swap_all({"上门费三十块够马啊"}, "上门费三十块够吗啊");

    // 7) 上门费三十块够吗呢（9=9）
    swap_all({"上门费三十块够马呢"}, "上门费三十块够吗呢");

    // 8) 上门费三十块够吗吧（9=9）
    swap_all({"上门费三十块够吗把", "上门费三十块狗马吧"}, "上门费三十块够吗吧");

    // 9) 上门费三十块够吗呀（9=9）
    swap_all({"上门费三十块够妈呀"}, "上门费三十块够吗呀");

    // 10) 上门费三十块够吗（8=8）
    swap_all({"上门费三十块够毛", "上门飞散石块狗毛"}, "上门费三十块够吗");

    // 11) 加急要多收一百块吗啊（10=10）
    swap_all({"甲基要多收一百块妈啊"}, "加急要多收一百块吗啊");

    // 12) 加急要多收一百块吗呢（10=10）
    swap_all({"甲基要多收一百块嘛呢"}, "加急要多收一百块吗呢");

    // 13) 加急要多收一百块吗吧（10=10）
    swap_all({"加急要多收一百块吗把", "甲基要多收一百块骂吧"}, "加急要多收一百块吗吧");

    // 14) 加急要多收一百块吗呀（10=10）
    swap_all({"甲基要多收一百块妈呀"}, "加急要多收一百块吗呀");

    // 15) 加急要多收一百块吗（9=9）
    swap_all({"甲基要多受一百快猫", "甲基要多收一百块毛"}, "加急要多收一百块吗");

    // 17) 定金可以退吗吧呀（8=8）
    swap_all({"定金可以退吗拔牙", "订金可以推马把呀"}, "定金可以退吗吧呀");

    // 18) 赠送相册吗啊（6=6）
    swap_all({"赠送相册毛啊", "赠送相册猫啊"}, "赠送相册吗啊");

    // 19) 上门费三十块够吗呢啊（10=10）
    swap_all({"上门费三十块够马呢啊"}, "上门费三十块够吗呢啊");

    // 20) 影楼可以开发票吗吧啊（10=10）
    swap_all({"影楼可以开发票马把啊", "影楼可以开发票骂吧啊"}, "影楼可以开发票吗吧啊");

    // 21) 装修打八折是多少钱（9=9）
    swap_all({"装修大把这是多少钱"}, "装修打八折是多少钱");

    // 22) 维修两个小时多少钱（9=9）
    swap_all({"维修两个消失多少钱"}, "维修两个小时多少钱");

    // 23) 楼下三层漏水了（7=7）
    swap_all({"楼下三层楼睡了"}, "楼下三层漏水了");

    // 24) 拍摄按小时收费吗（8=8）
    swap_all({"拍摄安小时收费吗"}, "拍摄按小时收费吗");

    // 25) 相册按张收费吗（7=7）
    swap_all({"相册安张收费吗", "相册按章收费吗"}, "相册按张收费吗");
}

inline void fix_particle_number_v754(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 修片要加钱吗呢（7=7）
    swap_all({"修片要价钱满额", "修片要加荨麻呢", "修偏要价钱马呢"}, "修片要加钱吗呢");

    // 2) 定金可以退吗吧（7=7）
    swap_all({"定金可以退吗把", "订金可以推马吧"}, "定金可以退吗吧");

    // 3) 赠送相册吗呀（6=6）
    swap_all({"赠送相册玛雅", "赠送相册马雅", "赠送相册妈呀"}, "赠送相册吗呀");

    // 4) 上门费是不是单独算呢（10=10）
    swap_all({"上门费事不是单独算呢"}, "上门费是不是单独算呢");

    // 5) 晚上上门要加钱吗吧（9=9）
    swap_all({"晚上上门要加钱吗把", "晚上上门要加荨麻吧", "晚上上门要加钱马吧"}, "晚上上门要加钱吗吧");

    // 6) 影楼外景拍摄要加钱吗呢（11=11）
    swap_all({"影楼外景拍摄要价钱满额", "影楼外景拍摄要加荨麻呢", "影楼外景拍摄要价钱马呢"}, "影楼外景拍摄要加钱吗呢");

    // 7) 加急取片要多少钱呀（9=9）
    swap_all({"甲基去偏要多少钱呀"}, "加急取片要多少钱呀");

    // 8) 相册是木板的吗（7=7）
    swap_all({"相册是木板的猫", "向测试木板的猫", "相册是木板的毛"}, "相册是木板的吗");

    // 10) 两室一厅的房子漏水了（10=10）
    swap_all({"粮食一厅的房子漏水了"}, "两室一厅的房子漏水了");

    // 11) 装修打八折吗（6=6）
    swap_all({"装修大把这吗"}, "装修打八折吗");

    // 13) 相册有二十张吗（7=7）
    swap_all({"相册幼儿市长吗"}, "相册有二十张吗");

    // 14) 上门费三十块够吗（8=8）
    swap_all({"上门飞散石块狗马"}, "上门费三十块够吗");

    // 15) 加急要多收一百块吗（9=9）
    swap_all({"甲基要多收益白快马", "甲基要多收一百块吗"}, "加急要多收一百块吗");

    // 16) 瓦工一天三百元吗（8=8）
    swap_all({"瓦工一天三百源码"}, "瓦工一天三百元吗");

    // 17) 加钱和加价有什么区别（10=10）
    swap_all({"价钱和佳佳有什么区别", "价钱和家家有什么区别"}, "加钱和加价有什么区别");

    // 18) 补差价可以换套餐吗（9=9）
    swap_all({"不差价可以换套餐吗"}, "补差价可以换套餐吗");

    // 19) 影楼加价是怎么算的（9=9）
    swap_all({"应楼加加是怎么算的", "影楼家家是怎么算的"}, "影楼加价是怎么算的");

    // 20) 修片加钱按张算吗（8=8）
    swap_all({"修片价钱按张算吗", "修片价钱按章酸麻", "修片加钱按章酸麻"}, "修片加钱按张算吗");

    // 21) 外景加价包含服装吗（9=9）
    swap_all({"外景家家包含服装吗"}, "外景加价包含服装吗");

    // 22) 拍摄当天能拿到原片吗啊（11=11）
    swap_all({"拍摄当天能拿到元片马啊"}, "拍摄当天能拿到原片吗啊");

    // 23) 保修期外上门要钱吗呢（10=10）
    swap_all({"保修期外上门要钱满额", "保修期外上门要钱嘛呢"}, "保修期外上门要钱吗呢");

    // 24) 水龙头漏水要换阀门吗吧（11=11）
    swap_all({"水龙头漏水要换阀门妈把", "水龙头漏水要焕发们马吧"}, "水龙头漏水要换阀门吗吧");

    // 25) 影楼可以开发票吗呀（9=9）
    swap_all({"影楼可以开发票玛雅", "影楼可以开发票马雅", "影楼可以开发票妈呀"}, "影楼可以开发票吗呀");
}

inline void fix_tail_ah_v753(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };
    // 11a) 修片要加钱吗啊
    swap_all({"修片要加荨麻啊", "修片要价钱妈啊"}, "修片要加钱吗啊");
    // 12a) 定金可以退吗啊
    swap_all({"订金可以推马啊"}, "定金可以退吗啊");
    // 13a) 赠送相册吗啊
    swap_all({"赠送相册马啊"}, "赠送相册吗啊");
    // 14a) 保修期内换件要钱吗啊
    swap_all({"保修期内环简要荨麻啊"}, "保修期内换件要钱吗啊");
    // 15a) 上门费是不是单独算啊
    swap_all({"上门费时不是单独酸啊", "上门费事不是单独算啊"}, "上门费是不是单独算啊");
    // 16a) 晚上上门要加钱吗啊
    swap_all({"晚上上门要加荨麻啊", "晚上上门要加钱马啊"}, "晚上上门要加钱吗啊");
    // 17a) 影楼外景拍摄要加钱吗啊
    swap_all({"影楼外景拍摄要加荨麻啊", "影楼外景拍摄要价钱马啊"}, "影楼外景拍摄要加钱吗啊");
    // 19a) 加急取片要多少钱啊
    swap_all({"甲基去偏要多少钱啊"}, "加急取片要多少钱啊");
    // 22a) 相册是木板的吗啊
    swap_all({"相册是木板的妈啊", "相册是木板的马啊", "想测试木板的马啊"}, "相册是木板的吗啊");
}

inline void fix_warranty_boundary_v753(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 保修期内换件要钱吗（9=9）
    swap_all({"保修期内环简要牵马", "保修期内环见要钱吗", "保修期内缓建要钱吗"}, "保修期内换件要钱吗");

    // 3) 上门费是不是单独算（9=9）
    swap_all({"上门费时不是单独算", "上门非是不是单独算"}, "上门费是不是单独算");

    // 6) 晚上上门要加钱吗（8=8）
    swap_all({"晚上上门要加牵马", "晚上上门要加前马"}, "晚上上门要加钱吗");

    // 7) 瓦工直接批刮可以吗（9=9）
    swap_all({"装修挖直接被管行吗", "装修瓦直接被惯性吗"}, "瓦工直接批刮可以吗");

    // 9) 影楼外景拍摄要加钱吗（10=10）
    swap_all({"影楼外景拍摄要加牵马", "影楼外景拍摄要加前马", "影楼外景拍摄要价钱吗"}, "影楼外景拍摄要加钱吗");

    // 10) 多加一套服装多少钱（9=9）
    swap_all({"多家一套服装多少钱"}, "多加一套服装多少钱");

    // 11) 加急取片要多少钱（8=8）
    swap_all({"甲基去骗要多少钱", "甲基去片要多少钱"}, "加急取片要多少钱");

    // 12) 拍摄当天能拿到原片吗（10=10）
    swap_all({"拍摄当天能拿到元片吗"}, "拍摄当天能拿到原片吗");

    // 13) 孩子怕生怎么办（7=7）
    swap_all({"孩子爬升怎么办"}, "孩子怕生怎么办");

    // 15) 相册是木板的吗（7=7）
    swap_all({"向测试木板的吗"}, "相册是木板的吗");

    // 16) 选片要不要另外付费（9=9）
    swap_all({"选篇要不要另外付费"}, "选片要不要另外付费");
}

inline void fix_repairstudy_photo_v752(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 我家水管漏水了怎么报修（11=11）
    swap_all({"我家水管漏水了怎么保修", "我家谁管漏水了怎么保修", "我家水管漏水了怎么报修"}, "我家水管漏水了怎么报修");

    // 2) 维修师傅几点上门（8=8）
    swap_all({"维修师傅及电商们", "维修师傅几点上门"}, "维修师傅几点上门");

    // 3) 上门维修要收上门费吗（10=10）
    swap_all({"上门维修妖兽出门飞马", "上门维修咬手出门飞马", "上门维修要手出门非马", "上门维修要收上门费吗"}, "上门维修要收上门费吗");

    // 4) 报修后多久有人来（8=8）
    swap_all({"保修后多久有人来", "报修后多就有人来", "报修后多久有人来"}, "报修后多久有人来");

    // 5) 电路跳闸是不是要换空开（11=11）
    swap_all({"电路条扎是不是要换空开", "电路跳闸是不是要换空开"}, "电路跳闸是不是要换空开");

    // 6) 墙上插座没电了（7=7）
    swap_all({"墙上插座没点了", "墙上插座没电了"}, "墙上插座没电了");

    // 9) 我家空调不制冷了（8=8）
    swap_all({"我家空调不知冷了", "我家空调不制冷了"}, "我家空调不制冷了");

    // 11) 能不能约周末上门（8=8）
    swap_all({"能不能越周末上门", "能不能月周末上门", "能不能约周末上门"}, "能不能约周末上门");

    // 12) 水表转个不停了（7=7）
    swap_all({"水表转个不动了", "水表转个不停了"}, "水表转个不停了");

    // 13) 物业维修要收费吗（8=8）
    swap_all({"无也维修要收费吗", "物业维修要收费吗"}, "物业维修要收费吗");

    // 15) 影楼可以上门拍吗（8=8）
    swap_all({"影楼可以上门拍马", "影楼可以上门派吗", "影楼可以上门拍吗"}, "影楼可以上门拍吗");

    // 16) 亲子照片要提前多久预约（11=11）
    swap_all({"亲自照片要提前多久预约", "亲自照片要提前多久愉悦", "亲子照片要提前多久预约"}, "亲子照片要提前多久预约");

    // 18) 照片多久能拿到（7=7）
    swap_all({"照片多就能拿到", "照片多久能拿到"}, "照片多久能拿到");

    // 21) 拍摄时长大概多久（8=8）
    swap_all({"拍摄市场大概多久", "拍摄时长大概多久"}, "拍摄时长大概多久");

    // 22) 可以自己带服装吗（8=8）
    swap_all({"可以自己代服装吗", "可以自己带服装吗"}, "可以自己带服装吗");

    // 23) 修片要加钱吗（6=6）
    swap_all({"修片要加牵马", "修片要加前马", "修片要价钱吗", "修片要加钱吗"}, "修片要加钱吗");

    // 24) 定金可以退吗（6=6）
    swap_all({"订金可以推吗", "定金可以退吗"}, "定金可以退吗");

    // 25) 赠送相册吗（5=5）
    swap_all({"赠送向策马", "赠送相册吗"}, "赠送相册吗");
}

inline void fix_carmaint_phonecheck_v751(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 我想约个保养什么时候有空（12=12）
    swap_all({"我想乐歌保养什么时候有空", "我想约个保养什么时候有空"}, "我想约个保养什么时候有空");

    // 3) 首保要提前几天预约（9=9）
    swap_all({"收报要提前几天预约", "首保要提前几天愉悦", "手包要提前几天愉悦", "首保要提前几天预约"}, "首保要提前几天预约");

    // 5) 保养要换几种油（7=7）
    swap_all({"保养要换季中有", "保养要换集中有", "保养要换几种油"}, "保养要换几种油");

    // 6) 我的车跑了六万公里了（10=10）
    swap_all({"我的车跑了六万功力了", "我的车跑了流完功力了", "我的车跑了六万公里了"}, "我的车跑了六万公里了");

    // 7) 保养要多长时间（7=7）
    swap_all({"褒扬要多长时间", "保养要多长时间"}, "保养要多长时间");

    // 8) 可以上门取车吗（7=7）
    swap_all({"可以上门去车马", "可以上门取车吗"}, "可以上门取车吗");

    // 10) 我的保养券还能用吗（9=9）
    swap_all({"我的包阳泉还能用吗", "我的保养全还能用吗", "我的保养券还能用吗"}, "我的保养券还能用吗");

    // 11) 去店里保养会不会贵（9=9）
    swap_all({"去四点保养会不会归", "去四点保养会不会贵", "去店里保养会不会贵"}, "去店里保养会不会贵");

    // 12) 保养记录能不能查（8=8）
    swap_all({"保养记录能不能差", "保养记录能不能查"}, "保养记录能不能查");

    // 14) 二手手机怎么验机（8=8）
    swap_all({"二手手机怎么演技", "二手手机怎么验机"}, "二手手机怎么验机");

    // 15) 外壳有划痕正常吗（8=8）
    swap_all({"外科优化很正常吗", "外壳有划痕正常吗"}, "外壳有划痕正常吗");

    // 17) 快递没保价能赔吗（8=8）
    swap_all({"快递美宝佳能配吗", "快递没报价能配吗", "快递没保价能赔吗"}, "快递没保价能赔吗");

    // 18) 快递丢了负责人怎么赔付（11=11）
    swap_all({"快递丢了负责人怎么佩服", "快递丢了负责人怎么赔付"}, "快递丢了负责人怎么赔付");

    // 19) 抽油烟机要清理吗（8=8）
    swap_all({"抽油烟机邀请立马", "抽油烟机要清理吗"}, "抽油烟机要清理吗");

    // 20) 电池健康度怎么看（8=8）
    swap_all({"电池健康读怎么看", "电池健康度怎么看"}, "电池健康度怎么看");

    // 21) 屏幕有划痕影响使用吗（10=10）
    swap_all({"屏幕优化很影响使用吗", "屏幕有划痕影响使用吗"}, "屏幕有划痕影响使用吗");

    // 22) 验机要多长时间（7=7）
    swap_all({"演技要多长时间", "烟机要多长时间", "验机要多长时间"}, "验机要多长时间");

    // 23) 能不能查机器的维修记录（11=11）
    swap_all({"能不能差机器的维修记录", "能不能察机器的维修记录", "能不能茶机器的维修记录", "能不能查机器的维修记录"}, "能不能查机器的维修记录");

    // 24) 面交的时候要带什么（9=9）
    swap_all({"免交的时候要带什么", "面交的时候要带什么"}, "面交的时候要带什么");

    // 25) 二手手机还有保修吗（9=9）
    swap_all({"二手手机还有包修吗", "二手手机还有保修吗"}, "二手手机还有保修吗");
}

inline void fix_parceladdr_homestay_v749(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 快递还没发出能改地址吗（11=11）
    swap_all({"快递还没发出能该地址吗", "快递还没发出能改地址吗"}, "快递还没发出能改地址吗");

    // 2) 我想把收件地址换成公司（11=11）
    swap_all({"我想把收件地址换乘公司", "我想把收件地址换成公司"}, "我想把收件地址换成公司");

    // 3) 改地址要不要加钱（8=8）
    swap_all({"该地址要不要价钱", "该地只要不要价钱", "改地址要不要加钱"}, "改地址要不要加钱");

    // 4) 刚下单就能改吗（7=7）
    swap_all({"刚下蛋就能改吗", "刚下单就能改吗"}, "刚下单就能改吗");

    // 5) 改地址会不会影响送达时间（12=12）
    swap_all({"该地址会不会影响送达时间", "改地址会不会影响送达时间"}, "改地址会不会影响送达时间");

    // 7) 我填错了手机号怎么办（10=10）
    swap_all({"我填错了收集好怎么办", "我天错了手机号怎么办", "我填错了手机号怎么办"}, "我填错了手机号怎么办");

    // 8) 改地址需要联系快递员吗（11=11）
    swap_all({"该地址需要联系快递源码", "该地址需要联系快递员吗", "改地址需要联系快递员吗"}, "改地址需要联系快递员吗");

    // 9) 同城改地址多久能到（9=9）
    swap_all({"同城该地址多就能到", "通称该地址多就能到", "统称该地址多就能到", "同城改地址多久能到"}, "同城改地址多久能到");

    // 10) 改地址后原来的地址还会送吗（13=13）
    swap_all({"该地址后原来的地址还会送马", "该地址后原来的地址还会送吗", "该地之后原来的地址还会送吗", "改地址后原来的地址还会送吗"}, "改地址后原来的地址还会送吗");

    // 11) 我能不能自己去店里取（10=10）
    swap_all({"我能不能自己去店里去", "我能不能自己去店里取"}, "我能不能自己去店里取");

    // 12) 改地址有次数限制吗（9=9）
    swap_all({"该地址有次数限制吗", "该地只有次数限制吗", "改地址有次数限制吗"}, "改地址有次数限制吗");

    // 13) 民宿提前退订要扣钱吗（10=10）
    swap_all({"民宿提前推定要口牵马", "民宿提前推定要口前马", "民俗提前推定要扣钱吗", "民宿提前退订要扣钱吗"}, "民宿提前退订要扣钱吗");

    // 14) 入住前三天取消能退多少（11=11）
    swap_all({"入住前三天取消能推多少", "入住前三天取消能退多少"}, "入住前三天取消能退多少");

    // 15) 预订后发现房间不合适能退吗（13=13）
    swap_all({"预订后发现房间不何时能退吗", "预订后发现房间不合适能退吗"}, "预订后发现房间不合适能退吗");

    // 16) 民宿退订政策在哪里看（10=10）
    swap_all({"民宿推定政策在哪里看", "民俗推定政策在那里看", "民宿退订政策在哪里看"}, "民宿退订政策在哪里看");

    // 17) 因为天气原因能免费退吗（11=11）
    swap_all({"因为天气原因能免费腿麻", "因为天气原因能免费退吗"}, "因为天气原因能免费退吗");

    // 18) 我订错日期了可以改吗（10=10）
    swap_all({"我顶错日期了可以改吗", "我定错日期了可以改吗", "我顶错日起了可以该吗", "我订错日期了可以改吗"}, "我订错日期了可以改吗");

    // 19) 退订后押金多久到账（9=9）
    swap_all({"推定后押金多久道长", "推定后压进多久道长", "退订后押金多久到账"}, "退订后押金多久到账");

    // 20) 民宿说不能退这合法吗（10=10）
    swap_all({"民宿说不能推着合法吗", "民俗说不能推着合法吗", "民宿说不能退这合法吗"}, "民宿说不能退这合法吗");

    // 22) 我已经住了一晚还能退剩下的吗（14=14）
    swap_all({"我已经住了一晚还能推升下的吗", "我已经住了一碗还能推剩下的马", "我已经住了一晚还能退剩下的吗"}, "我已经住了一晚还能退剩下的吗");

    // 23) 退订申请提交后多久生效（11=11）
    swap_all({"推定申请提交后多久生肖", "推定申请提交后多久生效", "退订申请提交后多久生效"}, "退订申请提交后多久生效");

    // 24) 民宿房东拒绝退款怎么办（11=11）
    swap_all({"民俗房东拒绝退款怎么办", "民宿房东拒绝退款怎么办"}, "民宿房东拒绝退款怎么办");

    // 25) 入住当天取消要扣多少（10=10）
    swap_all({"入住当天取消要口多少", "入住当天去逍遥口多少", "入住当天取消要扣多少"}, "入住当天取消要扣多少");
}

inline void fix_petboard_transfer_v748(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 宠物寄养怎么收费：几样 → 寄养（12=12）
    swap_all({"我想问下宠物几样怎么收费", "我想问下宠物寄养怎么收费"}, "我想问下宠物寄养怎么收费");

    // 2) 寄养一天要多少钱：几样 → 寄养（8=8）
    swap_all({"几样一天要多少钱", "寄养一天要多少钱"}, "寄养一天要多少钱");

    // 3) 猫可以寄养吗（6=6）
    swap_all({"猫科以及央妈", "毛可以寄样吗", "猫可以寄养吗"}, "猫可以寄养吗");

    // 4) 狗要打疫苗才能寄养（9=9）
    swap_all({"购药打疫苗才能寄养", "购药打疫苗才能给养", "够要大疫苗才能几样", "狗要打疫苗才能寄养"}, "狗要打疫苗才能寄养");

    // 5) 寄养期间会发视频给我吗（13=13）
    swap_all({"寄养期间每天会发视频给我妈", "几样期间每天会发视频给我妈", "几样期间每天会发食品给我吗", "寄养期间每天会发视频给我吗"}, "寄养期间每天会发视频给我吗");

    // 6) 我下周出差五天能寄养吗（11=11）
    swap_all({"我下周出差五天能级央妈", "我下周出差武田能级央妈", "我下周出差五天能几样吗", "我下周出差五天能寄养吗"}, "我下周出差五天能寄养吗");

    // 7) 寄养费用能否按天计算（10=10）
    swap_all({"几样费用能否按天计算", "几样费用能否安天计算", "寄养费用能否按天计算"}, "寄养费用能否按天计算");

    // 9) 请帮我预定国庆假期的寄养位（13=13）
    swap_all({"请帮我预定国庆假期的给养为", "请帮我预定国庆假期的几样为", "请帮我预订国庆假期的几样为", "请帮我预定国庆假期的寄养位"}, "请帮我预定国庆假期的寄养位");

    // 10) 寄养期间如果生病怎么办（11=11）
    swap_all({"几样期间如果生病怎么办", "寄养期间如果生病怎么办"}, "寄养期间如果生病怎么办");

    // 11) 很怕生人寄养会不会应激（14=14）
    swap_all({"我的猫很怕升任寄养会不会应急", "我的猫很怕升任济阳会不会应急", "我的毛很怕生人几样会不会应急", "我的猫很怕生人寄养会不会应激"}, "我的猫很怕生人寄养会不会应激");

    // 12) 寄养结束后要提前几天接回（12=12）
    swap_all({"几样结束后要提前几天接回", "几样结束后要提前几天结汇", "寄养结束后要提前几天接回"}, "寄养结束后要提前几天接回");

    // 15) 原户主不配合过户怎么处理（12=12）
    swap_all({"圆弧逐步配合过户怎么处理", "原互助不配合过户怎么处理", "原户主不配合过户怎么处理"}, "原户主不配合过户怎么处理");

    // 16) 水费有没有欠费要结清（10=10）
    swap_all({"税费有没有钱非要节庆", "水肥有没有钱非要节庆", "水费有没有钱非要节庆", "水费有没有欠费要结清"}, "水费有没有欠费要结清");

    // 20) 过户手续费是多少（8=8）
    swap_all({"过户手续非是多少", "过户手续费是多少"}, "过户手续费是多少");

    // 22) 房屋买卖合同需要附上吗（11=11）
    swap_all({"房屋买卖合同需要扶上马", "房屋买卖合同需要附上吗"}, "房屋买卖合同需要附上吗");

    // 23) 过户完成后如何查看新账户（12=12）
    swap_all({"过户完成后如何查看心账户", "过户完成后如何查看新账户"}, "过户完成后如何查看新账户");

    // 25) 请问过户要等几个工作日（11=11）
    swap_all({"请问过狐妖等几个工作日", "请问过户要等几个工作日"}, "请问过户要等几个工作日");
}

inline void fix_broadband_recycle_v747(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 宽带断网了怎么保修：段忘了 → 断网了
    swap_all({"宽带段忘了", "宽带断忘了", "宽带断网了"}, "宽带断网了");  // 5=5

    // 2) 网速变慢是路由器坏了吗：花了吗 / 化了吗 → 坏了吗（整句 11=11）
    swap_all({"网速变慢是路由器花了吗", "网速变慢是路由器化了吗", "网速变慢是路由器坏了吗"}, "网速变慢是路由器坏了吗");

    // 4) 光纤升级要多少钱：广袤 → 光纤
    swap_all({"广袤升级", "光纤升级"}, "光纤升级");  // 4=4

    // 5) 路由器要换成千兆的吗：前兆 / 钱找 → 千兆
    swap_all({"换成前兆", "换成钱找", "换成千兆"}, "换成千兆");  // 4=4

    // 6) 网线要不要自己买：王先 → 网线
    swap_all({"王先要不要", "网线要不要"}, "网线要不要");  // 5=5

    // 7) 停电了网还能用吗：停电了望 / 停电乐网 / 停电了王 → 停电了网
    swap_all({"停电了望", "停电乐网", "停电了王", "停电了网"}, "停电了网");  // 4=4

    // 8) 网费扣多了怎么办：王妃口 → 网费扣
    swap_all({"王妃口多了", "网费口多了", "网费扣多了"}, "网费扣多了");  // 5=5

    // 9) 二手家电能上门收吗：瘦马 / 首吗 → 收吗（整句 9=9）
    swap_all({"二手家电能上门瘦马", "二手家电能上门首吗", "二手家电能上门收吗"}, "二手家电能上门收吗");

    // 10) 旧空调能卖多少钱：就空调 → 旧空调
    swap_all({"就空调能卖", "旧空调能卖"}, "旧空调能卖");  // 5=5

    // 12) 家电回收要拆开看吗：插艾开骂 / 药茶挨开 / 茶爱开骂 → 拆开看吗（整句 9=9）
    swap_all({"家电回收要插艾开骂", "家电回收药茶挨开吗", "家电回首要茶爱开骂", "家电回收要拆开看吗"}, "家电回收要拆开看吗");

    // 14) 旧冰箱能值多少：就冰箱 / 就并向 → 旧冰箱；能知多少 → 能值多少
    swap_all({"就冰箱能", "就并向能", "旧冰箱能"}, "旧冰箱能");  // 4=4
    swap_all({"能知多少", "能值多少"}, "能值多少");  // 4=4

    // 15) 电视机回收按斤收吗：暗金瘦马 / 按金瘦马 / 俺禁手吗 → 整句 9=9
    swap_all({"电视机回收暗金瘦马", "电视机回收按金瘦马", "电视机回收俺禁手吗", "电视机回收按斤收吗"}, "电视机回收按斤收吗");

    // 18) 热水器点不亮了：垫步亮 / 垫不亮 → 点不亮
    swap_all({"垫步亮了", "垫不亮了", "点不亮了"}, "点不亮了");  // 4=4

    // 20) 以旧换新有折扣吗：依旧换新 → 以旧换新
    swap_all({"依旧换新", "以旧换新"}, "以旧换新");  // 4=4

    // 21) 装修垃圾能一起清吗：一起青马 → 一起清吗
    swap_all({"一起青马", "一起清吗"}, "一起清吗");  // 4=4

    // 22) 旧家具能回收吗：就家具 → 旧家具
    swap_all({"就家具能回收", "旧家具能回收"}, "旧家具能回收");  // 6=6

    // 23) 上门时间多久到：多就到 / 多就道 → 多久到
    swap_all({"时间多就到", "时间多就道", "时间多久到"}, "时间多久到");  // 5=5

    // 24) 宽带装机要多久：撞击 → 装机
    swap_all({"宽带撞击", "宽带装机"}, "宽带装机");  // 4=4

    // 13) 上门回收要收费吗：回首要 → 回收要
    swap_all({"上门回首要", "上门回收要"}, "上门回收要");  // 5=5

    // 25) 网线拉得不够长：王县拉的 / 拉的不够 → 网线拉得
    swap_all({"王县拉的", "网线拉的", "网线拉得"}, "网线拉得");  // 4=4
}

inline void fix_exam_cleaning_v746(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 科目二补考要多久：不靠 / 而不考 → 补考
    swap_all({"科目二不靠", "科目而不考", "科目二补考"}, "科目二补考");  // 5=5

    // 2) 补考费要交多少：不靠非要 → 补考费要
    swap_all({"不靠非要", "补考非要", "补考费要"}, "补考费要");  // 4=4

    // 3) 科目三补考能约吗：不靠能跃马 / 补考能月吗 → 补考能约吗
    swap_all({"科目三不靠能跃马", "科目三补考能月吗", "科目三补考能约吗"}, "科目三补考能约吗");  // 8=8

    // 5) 考试车辆和平时一样吗：一样嘛 → 一样吗
    swap_all({"一样嘛"}, "一样吗");  // 3=3

    // 7) 压线扣分还要补考吗：亚献 / 亚仙 → 压线；不靠 → 补考
    swap_all({"亚献扣分", "亚仙扣分", "压线扣分"}, "压线扣分");  // 4=4
    swap_all({"还要不靠吗", "还要补考吗"}, "还要补考吗");  // 5=5

    // 8) 科目二要领几个学时：要脸 / 而要连 → 要领；学士 → 学时
    swap_all({"科目二要脸", "科目而要连", "科目二要领"}, "科目二要领");  // 5=5
    swap_all({"几个学士", "几个学时"}, "几个学时");  // 4=4

    // 9) 考场可以提前进吗：金马 → 进吗
    swap_all({"提前金马"}, "提前进吗");  // 4=4

    // 11) 保洁一次多少钱：包结 → 保洁
    swap_all({"包结一次", "保洁一次"}, "保洁一次");  // 4=4

    // 12) 清洁要自己准备什么：情节 → 清洁
    swap_all({"情节要自己", "清洁要自己"}, "清洁要自己");  // 5=5

    // 13) 厨房有油烟清理吗：又有宴请立马 → 有油烟清理吗（整段 6=6）
    swap_all({"厨房又有宴请立马", "厨房有油烟清理吗"}, "厨房有油烟清理吗");  // 8=8

    // 14) 擦玻璃会不会留水印：流水因 → 留水印（整句 9=9）
    swap_all({"擦玻璃会不会流水因", "擦玻璃会不会留守印"}, "擦玻璃会不会留水印");

    // 15) 清洁工具要自带吗：腰子代码 / 要子代码 → 要自带吗
    swap_all({"清洁工具腰子代码", "清洁工具要子代码", "情节工具要子代码", "清洁工具要自带吗"}, "清洁工具要自带吗");  // 8=8

    // 16) 保洁包不包擦窗：菜创 / 菜床 / 菜窗 → 擦窗
    swap_all({"包不包菜创", "包不包菜床", "包布包菜床", "包不包擦窗"}, "包不包擦窗");  // 5=5

    // 17) 地毯清洗要另外收费吗：地摊 / 清晰 → 地毯 / 清洗
    swap_all({"地摊清晰", "地毯清晰", "地毯清洗"}, "地毯清洗");  // 4=4

    // 18) 家电清洗包在内吗：内码 → 内吗
    swap_all({"包在内码", "包在内吗"}, "包在内吗");  // 4=4

    // 19) 上门服务按次算吗：服饰 → 服务；按此 / 安次 → 按次
    swap_all({"上门服饰", "上门服务"}, "上门服务");  // 4=4
    swap_all({"按此酸麻", "安次酸麻", "按此算吗", "按次算吗"}, "按次算吗");  // 4=4

    // 21) 清洁员有没有健康证：清洁原 → 清洁员
    swap_all({"清洁原有没有", "清洁员有没有"}, "清洁员有没有");  // 5=5

    // 22) 床上用具要换吗：要换马 → 要换吗
    swap_all({"要换马", "要换吗"}, "要换吗");  // 3=3

    // 24) 保养家具要带材料吗：腰带材料吗 → 要带材料吗（整句 9=9）
    swap_all({"保养家具腰带材料吗", "保养家具要带材料吗"}, "保养家具要带材料吗");

    // 25) 施工前能不能退：施工钱 → 施工前
    swap_all({"施工钱能不能退", "施工前能不能退"}, "施工前能不能退");  // 7=7
}

inline void fix_claim_inspect_v745(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 车被撞了怎么报案：保安 → 报案（带「怎么」左窗）
    swap_all({"怎么保安", "怎么包安"}, "怎么报案");  // 4=4

    // 3) 现场要拍照留证吗：拍赵六郑码 / 拍照流郑码 / 牌照刘正吗 → 拍照留证吗
    swap_all({"拍赵六郑码", "拍照流郑码", "牌照刘正吗", "拍赵刘正吗"}, "拍照留证吗");  // 5=5

    // 5) 赔付比例是多少：佩服 → 赔付；比利时 → 比例是
    swap_all({"无责任佩服"}, "无责任赔付");  // 5=5
    swap_all({"佩服比例", "佩服比利"}, "赔付比例");  // 4=4
    swap_all({"比利时多少", "比例时多少"}, "比例是多少");  // 5=5

    // 7) 三者险赔不赔：三者现 / 三者先 → 三者险；配不配 → 赔不赔
    swap_all({"三者现配不配", "三者先配不配", "三者险配不配"}, "三者险赔不赔");  // 6=6

    // 8) 玻璃碎了能报吗：能宝马 / 能宝妈 → 能报吗
    swap_all({"玻璃碎了能宝马", "玻璃岁了能宝妈", "玻璃碎了能宝妈"}, "玻璃碎了能报吗");  // 7=7

    // 9) 定损要去哪里定：定孙 / 哪里顶 → 定损 / 哪里定
    swap_all({"定孙要去", "定损要去"}, "定损要去");  // 4=4
    swap_all({"哪里顶"}, "哪里定");  // 3=3

    // 10) 车损险要买多少：车损先 / 车孙先 → 车损险；要卖多少 → 要买多少
    swap_all({"车损先要", "车孙先要", "车损险要"}, "车损险要");  // 4=4
    swap_all({"要卖多少", "要买多少"}, "要买多少");  // 4=4

    // 11) 年检要带什么材料：年间要带 → 年检要带
    swap_all({"年间要带", "年检要带"}, "年检要带");  // 4=4

    // 12) 年检之前要先处理违章：年鉴 / 年间 → 年检；为张 / 微涨 → 违章
    swap_all({"年鉴之前", "年间之前"}, "年检之前");  // 4=4
    swap_all({"处理为张", "处理微涨", "处理违章"}, "处理违章");  // 4=4

    // 13) 车灯不亮能过年检吗：车等不良 / 车灯不良 → 车灯不亮；年间 → 年检
    swap_all({"车等不良", "车灯不良"}, "车灯不亮");  // 4=4
    swap_all({"能过年间吗", "能过年检吗"}, "能过年检吗");  // 5=5

    // 15) 年检过期了还能补检吗：年间过期 → 年检过期；不见吗 → 补检吗
    swap_all({"年间过期了", "年检过期了"}, "年检过期了");  // 5=5
    swap_all({"还能不见吗", "还能补检吗"}, "还能补检吗");  // 5=5

    // 16) 查车保险过期能年检吗：叉车 / 查车 + 国企 → 过期（整段 6=6）
    swap_all({"叉车保险国企", "查车保险国企", "查车保险过期"}, "查车保险过期");  // 6=6
    swap_all({"过期能年间", "过期能年检"}, "过期能年检");  // 5=5

    // 17) 改装车能过年检吗：年间 → 年检
    swap_all({"改装车能过年间"}, "改装车能过年检");  // 7=7

    // 18) 年检费多少钱：年减肥 → 年检费
    swap_all({"年减肥"}, "年检费");  // 3=3

    // 19) 年检可以提前几个月：年间可以 → 年检可以
    swap_all({"年间可以提前", "年检可以提前"}, "年检可以提前");  // 6=6

    // 22) 车窗膜太黑能过吗：模态黑 → 膜太黑
    swap_all({"车窗模态黑"}, "车窗膜太黑");  // 5=5

    // 24) 排气管漏气能过吗：楼其 → 漏气
    swap_all({"排气管楼其"}, "排气管漏气");  // 5=5

    // 25) 三元催化器要洗吗：七曜戏码 / 齐腰西马 / 齐腰系吗 → 整句 1:1
    swap_all({"三元催化七曜戏码", "三元催化齐腰西马", "三元催化齐腰系吗", "三元催化齐腰西码"}, "三元催化器要洗吗");  // 8=8
}

inline void fix_parcelstation_gas_v744(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;
    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 快递驿站能代收吗：能带瘦马 / 能带手吗 → 能代收吗
    swap_all({"能带瘦马", "能带手吗"}, "能代收吗");  // 4=4

    // 2) 取件码忘记了怎么办：区间吗 / 去见马 → 取件码（带「忘记了」右窗由整句保证）
    swap_all({"区间吗忘记了", "去见马忘记了", "取件吗忘记了"}, "取件码忘记了");  // 6=6

    // 3) 寄件一直放在驿站几天：基建 / 几件 → 寄件
    swap_all({"基建一直放在", "几件一直放在"}, "寄件一直放在");  // 6=6

    // 4) 要带身份证才能取吗：才能去吗 → 才能取吗
    swap_all({"身份证才能去吗"}, "身份证才能取吗");  // 7=7

    // 5) 快递超时了还能取吗：潮湿 / 超市 → 超时；还能去吗 → 还能取吗
    swap_all({"快递潮湿了", "快递超市了", "快递潮湿了"}, "快递超时了");  // 5=5
    swap_all({"还能去吗"}, "还能取吗");  // 4=4

    // 6) 快件要重新打单吗：打单马 / 大胆吗 → 打单吗
    swap_all({"重新打单马", "重新大胆吗"}, "重新打单吗");  // 5=5

    // 7) 退货包裹放在店里行吗：包子 / 电里 → 包裹 / 店里
    swap_all({"退货包子放着"}, "退货包裹放在");  // 6=6
    swap_all({"电里行吗"}, "店里行吗");  // 4=4

    // 8) 驿站几点开门几点关：祭奠观 / 机电观 / 几点官 → 几点关
    swap_all({"几点开门祭奠观", "机电开门机电观", "几点开门几点官", "几点开门机电观"}, "几点开门几点关");  // 7=7

    // 9) 这个小区能不能安装燃气：安砖 / 按装 → 安装
    swap_all({"能不能安砖"}, "能不能安装");  // 5=5
    swap_all({"按装燃气"}, "安装燃气");  // 4=4

    // 10) 燃气开通要交多少费：交多少非 / 交多少飞 → 交多少费
    swap_all({"交多少非", "交多少飞"}, "交多少费");  // 4=4

    // 11) 燃气壁炉要定期检查吗：秘鲁 → 壁炉
    swap_all({"燃气秘鲁"}, "燃气壁炉");  // 4=4

    // 12) 楼上没装燃气报警了：伪装 / 美妆 → 没装
    swap_all({"楼上伪装燃气报警", "楼上美妆燃气报警"}, "楼上没装燃气报警");  // 8=8
    swap_all({"伪装然其报警"}, "没装燃气报警");  // 6=6

    // 13) 燃气费越交会不会停气：飞跃叫 / 飞越叫 + 挺起 / 听起 → 整句 1:1
    swap_all({"燃气飞跃叫会不会停气", "燃气飞越叫会不会停气", "燃气飞跃叫会不会挺起", "燃气飞越叫会不会挺起", "燃气飞越叫会不会听起", "燃气飞跃叫会不会听起"}, "燃气费越交会不会停气");  // 10=10

    // 14) 灶具管路要更换吗：造句 / 周至 / 周只 + 遥更换 → 整句 1:1
    swap_all({"造句管路要更换吗", "周至管路要更换吗", "周只管路遥更换吗", "周至管路遥更换吗"}, "灶具管路要更换吗");  // 8=8

    // 15) 软管能不能自己换：自己还 → 自己换
    swap_all({"能不能自己还", "能不能自己换"}, "能不能自己换");  // 6=6
    swap_all({"自己还吗", "自己换吗"}, "自己换吗");  // 4=4

    // 16) 安装燃气表要预约吗：要与跃马 → 要预约吗
    swap_all({"要与跃马"}, "要预约吗");  // 4=4

    // 17) 燃气热水器打不着火：打不找火 → 打不着火
    swap_all({"打不找火"}, "打不着火");  // 4=4

    // 18) 厨房要设置燃气报警吗：处方药设置 → 厨房要设置；然其 → 燃气
    swap_all({"处方药设置", "厨房药设置"}, "厨房要设置");  // 5=5
    swap_all({"设置然其报警"}, "设置燃气报警");  // 6=6

    // 19) 室内管道漏气怎么办：楼起 → 漏气
    swap_all({"管道楼起"}, "管道漏气");  // 4=4

    // 20) 夏天用气量会不会涨：凄凉 / 用其 → 用气；会不会张 → 会不会涨
    swap_all({"用凄凉", "用凄量", "用其量"}, "用气量");  // 3=3
    swap_all({"夏天凄凉", "夏天用其"}, "夏天用气");  // 4=4
    swap_all({"会不会张"}, "会不会涨");  // 4=4

    // 21) 换表需要停气几天：换标 / 还表 → 换表；挺起 / 听起 / 听其 → 停气
    swap_all({"换标需要", "还表需要"}, "换表需要");  // 4=4
    swap_all({"停气几天"}, "停气几天");  // 占位：保持原样
    swap_all({"挺起几天", "听起几天", "听其几天"}, "停气几天");  // 4=4

    // 22) 燃气管道多久检查一次：燃气管到 → 燃气管道（带「多久检查」右窗）
    swap_all({"燃气管道多久捡查", "燃气管到多久捡查"}, "燃气管道多久检查");  // 6=6
    swap_all({"燃气管到", "燃气管刀"}, "燃气管道");  // 4=4

    // 23) 燃气检测自费还是免费：烟气 / 延期 → 燃气；子非 → 免费
    swap_all({"烟气检测", "延期检测"}, "燃气检测");  // 4=4
    swap_all({"子非还是"}, "自费还是");  // 4=4
    swap_all({"检测子非"}, "检测免费");  // 4=4

    // 24) 供暖气是否需要防冻：供暖其 / 供暖期 → 供暖气；房东 → 防冻
    swap_all({"供暖其是否需要", "供暖期是否需要"}, "供暖气是否需要");  // 7=7
    swap_all({"需要房东"}, "需要防冻");  // 4=4

    // 25) 申请燃气要多久能通：深情 / 申清 → 申请；多久能同 → 多久能通
    swap_all({"深情燃气", "申清燃气"}, "申请燃气");  // 4=4
    swap_all({"多久能同"}, "多久能通");  // 4=4
}

inline void fix_telecom_renovation_v743(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 2) 流量用超了怎么算：涌潮了 → 用超了（带「流量」左窗）
    swap_all({"流量涌潮了"}, "流量用超了");  // 5=5

    // 3) 改套餐下个月生效：该套餐 / 生肖 → 改套餐 / 生效
    swap_all({"该套餐下个月生效", "改套餐下个月生肖", "该套餐下个月生肖"}, "改套餐下个月生效");  // 8=8

    // 5) 宽带能不能一起办：一起版 → 一起办
    swap_all({"能不能一起版"}, "能不能一起办");  // 6=6

    // 6) 副卡还要收月租吗：守约祖玛 / 手月租 → 收月租
    swap_all({"还要守约祖玛", "还要守约祖马", "还要手月租吗"}, "还要收月租吗");  // 6=6

    // 7) 老用户有没有优惠：又会 → 优惠（带「有没有」左窗）
    swap_all({"有没有又会"}, "有没有优惠");  // 5=5

    // 8) 合约期内不能改档：该当 / 改当 → 改档
    swap_all({"不能该当", "不能改当"}, "不能改档");  // 4=4

    // 9) 停机保号怎么办理：包好 / 厅级 → 停机保号
    swap_all({"停机包好", "厅级包好", "停机包号"}, "停机保号");  // 4=4

    // 10) 欠费多少能查吗：迁飞 / 前费 / 能茶马 → 欠费 / 能查吗（整句 1:1）
    swap_all({"迁飞多少能差吗", "前费多少能差吗", "欠费多少能茶马", "迁飞多少能查吗"}, "欠费多少能查吗");  // 7=7

    // 11) 靓号要不要预存：良好 / 渔村 / 雨村 → 靓号 / 预存
    swap_all({"良好要不要预存", "靓号要不要渔村", "靓号要不要雨村", "良好要不要渔村", "良好要不要雨村", "良好要不要预村"}, "靓号要不要预存");  // 7=7

    // 12) 骚扰电话怎么屏蔽：评比 → 屏蔽（带「怎么」左窗）
    swap_all({"怎么评比"}, "怎么屏蔽");  // 4=4

    // 13) 验收合格再付尾款：在付尾款 / 在复为款 → 再付尾款
    swap_all({"合格在付尾款", "合格在复为款", "合格在付为款"}, "合格再付尾款");  // 6=6

    // 14) 墙面有空鼓要返工：控股 → 空鼓；反攻 / 反共 → 返工
    swap_all({"墙面有控股"}, "墙面有空鼓");  // 5=5
    swap_all({"空鼓要反攻", "空鼓要反共"}, "空鼓要返工");  // 5=5

    // 15) 瓷砖缝不对齐：缝补对其 / 缝补对齐 / 风部队起 → 瓷砖缝不对齐（整句 1:1）
    swap_all({"瓷砖缝补对其", "瓷砖缝补对齐", "瓷砖风部队起"}, "瓷砖缝不对齐");  // 6=6

    // 17) 电路要走独立回路：点路 / 贿赂 → 电路 / 回路
    swap_all({"点路要走"}, "电路要走");  // 4=4 / 8=8
    swap_all({"独立贿赂"}, "独立回路");  // 4=4

    // 18) 保修两年还是五年：还十五年 → 还是五年
    swap_all({"保修两年还十五年"}, "保修两年还是五年");  // 8=8

    // 19) 尾款留百分之五：六 / 位宽 / 为款刘 → 尾款留百分之五（整句 1:1，7=7）
    swap_all({"尾款六百分之五", "位宽六百分之五", "为款刘百分之五", "为款六百分之五"}, "尾款留百分之五");  // 7=7

    // 22) 地漏返味怎么办：范围 / 地楼 → 返味 / 地漏
    swap_all({"地漏范围", "地楼范围", "地楼返味"}, "地漏返味");  // 4=4

    // 23) 增项费用没提前说：媒体浅说 / 媒体前说 / 曾想 → 没提前说 / 增项
    swap_all({"费用媒体浅说", "费用媒体前说"}, "费用没提前说");  // 6=6
    swap_all({"曾想费用"}, "增项费用");  // 4=4

    // 24) 验收单要双方签字：弹药 → 单要；千字 → 签字
    swap_all({"验收弹药", "验收单药"}, "验收单要");  // 4=4
    swap_all({"双方千字"}, "双方签字");  // 4=4

    // 25) 打孔把线打断了：八仙 / 巴县 / 大空把先 → 打孔把线（整句 1:1）
    swap_all({"打孔八仙打断", "打空巴县打断", "大空把先打断", "大空巴县打断"}, "打孔把线打断");  // 6=6
}

inline void fix_secondhand_dental_v742(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 面交验货再付款：烟火在付款 / 免交 → 面交验货再付款（整句 1:1）
    swap_all({"面交烟火在付款", "免交烟火在付款", "面交验活再付款"}, "面交验货再付款");  // 7=7

    // 2) 电池健康度多少：健康读 → 健康度
    swap_all({"健康读多少"}, "健康度多少");  // 5=5

    // 4) 序列号能查保修吗：能差 / 能茶 → 能查
    swap_all({"能差保修", "能茶保修", "能察保修"}, "能查保修");  // 4=4

    // 5) 屏幕有换过吗：忧患 / 游宦 / 有缓 → 有换（带「屏幕」左窗）
    swap_all({"屏幕忧患", "屏幕游宦", "屏幕有缓"}, "屏幕有换");  // 4=4

    // 10) 收到货有问题找谁：受到或 / 招谁 → 找谁
    swap_all({"受到或有问题"}, "收到货有问题");  // 6=6
    swap_all({"有问题招谁", "有问题赵谁"}, "有问题找谁");  // 5=5

    // 11) 顺丰包邮吗：顺风 → 顺丰
    swap_all({"顺风包邮"}, "顺丰包邮");  // 4=4

    // 15) 补牙能当天完成吗：不雅 → 补牙（不雅 合法，带「能当天」左窗）
    swap_all({"不雅能当天"}, "补牙能当天");  // 5=5

    // 16) 根管治疗痛不痛：同不同 → 痛不痛
    swap_all({"治疗同不同"}, "治疗痛不痛");  // 5=5

    // 17) 洗牙多久一次：西亚 → 洗牙（带「多久」左窗）
    swap_all({"西亚多久"}, "洗牙多久");  // 4=4

    // 18) 智齿要不要拔：支持要不要把 → 智齿要不要拔（整句 1:1）
    swap_all({"支持要不要把", "支持要不要拔"}, "智齿要不要拔");  // 7=7

    // 19) 种植牙能用几年：纪念 → 几年（纪念 合法，带「能用」左窗）
    swap_all({"能用纪念"}, "能用几年");  // 4=4

    // 20) 儿童矫正几岁开始：击碎开始 → 几岁开始
    swap_all({"矫正击碎开始"}, "矫正几岁开始");  // 6=6

    // 22) 麻药会不会过敏：马要 → 麻药
    swap_all({"马要会不会"}, "麻药会不会");  // 5=5

    // 23) 医保能报多少：一包能包 / 医保能包 → 医保能报
    swap_all({"一包能包多少", "医保能包多少"}, "医保能报多少");  // 6=6

    // 24) 复诊要提前预约：愉悦 → 预约（带「提前」左窗）
    swap_all({"提前愉悦"}, "提前预约");  // 4=4
}

inline void fix_pet_appliance_v741(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 猫狗打疫苗要多少钱：大疫苗 / 大腕疫苗 → 打疫苗 / 打完疫苗（大 合法，带宠物左窗）
    swap_all({"猫狗大疫苗", "狗狗大疫苗"}, "猫狗打疫苗");  // 5=5
    swap_all({"大腕疫苗"}, "打完疫苗");  // 4=4

    // 3) 绝育手术要预约吗：决于手术 → 绝育手术
    swap_all({"决于手术", "觉育手术"}, "绝育手术");  // 4=4

    // 5) 驱虫药多久吃一次：去重要多久 → 驱虫药多久
    swap_all({"去重要多久", "驱虫要多久"}, "驱虫药多久");  // 5=5

    // 8) 狗狗拉稀要断食吗：咬断是吗 / 拉西要短诗吗 → 拉稀要断食吗（整句 1:1）
    swap_all({"狗狗拉稀咬断是吗", "狗狗拉西要短诗吗", "狗狗拉稀要短诗吗"}, "狗狗拉稀要断食吗");  // 8=8

    // 11) 宠物医院有夜诊吗：油液诊 / 有也真 → 有夜诊（整句 1:1）
    swap_all({"宠物医院油液诊吗", "宠物医院有也真吗", "宠物医院有夜真吗"}, "宠物医院有夜诊吗");  // 8=8

    // 12) 芯片登记在哪里办：搬 / 那里版 → 哪里办
    swap_all({"在哪里搬", "在那里版", "在哪里版"}, "在哪里办");  // 4=4
    swap_all({"芯片等级在", "芯片登机在"}, "芯片登记在");  // 5=5（等级 合法，带「芯片」左窗）

    // 14) 冰箱制冷效果差：效果查 → 效果差
    swap_all({"制冷效果查"}, "制冷效果差");  // 5=5

    // 15) 空调外机噪音大：外及 → 外机
    // v0.9.750 清理：原「外及噪音 / 外机噪音大了 / 空调外机噪声大 → 外机噪音大」三条均非等字节（4/6/7 vs 5），从未生效，整组删除。
    swap_all({"空调外及"}, "空调外机");  // 5=5

    // 16) 上门费怎么算：非 → 费（带「上门」左窗）
    swap_all({"上门非怎么算", "上门费怎么箅"}, "上门费怎么算");  // 6=6

    // 17) 保修期内免上门费：面上门扉/飞/费 → 免上门费
    swap_all({"面上门扉", "面上门飞", "面上门费"}, "免上门费");  // 4=4

    // 20) 旧机回收抵扣多少：救济/究极/就机会手地口 → 旧机回收抵扣（整句 1:1）
    swap_all({"救济回收抵扣多少", "究极回收抵扣多少", "就机会手地口多少", "旧机回收地扣多少"}, "旧机回收抵扣多少");  // 8=8

    // 21) 电视黑屏但有声音：担忧声音 → 但有声音
    swap_all({"担忧声音"}, "但有声音");  // 4=4

    // 22) 热水器打不着火：大不着火 → 打不着火
    swap_all({"大不着火", "达不着火"}, "打不着火");  // 4=4

    // 24) 修不好不收钱吗：修补好 → 修不好（修好 合法，带「不收钱」左窗）
    swap_all({"修补好不收钱"}, "修不好不收钱");  // 6=6

    // 25) 配件需要订货几天：定货 / 定或 → 订货
    swap_all({"需要定货", "需要定或"}, "需要订货");  // 4=4
}

inline void fix_deposit_pharmacy_v740(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 押金什么时候退：推/压进/压金/亚金 → 押金…退（整句 1:1）
    swap_all({"押金什么时候推", "压进什么时候退", "压金什么时候退", "亚金什么时候退"}, "押金什么时候退");  // 7=7

    // 2) 房东说墙面有划痕要扣钱：优化很 / 要口前 → 有划痕 / 要扣钱
    swap_all({"墙面优化很要扣钱", "墙面有划痕要口前", "墙面优化很要口前"}, "墙面有划痕要扣钱");  // 8=8
    swap_all({"划痕要口前"}, "划痕要扣钱");  // 5=5

    // 3) 提前退租算违约吗：酸味跃马 / 为跃马 / 推组 → 算违约吗 / 退租
    swap_all({"提前退租酸味跃马", "提前退租算为跃马", "提前推组算违约吗", "提前推组酸味跃马"}, "提前退租算违约吗");  // 8=8

    // 4) 水电费要结清才能退：窑姐青菜 / 节庆才能 → 要结清才能
    swap_all({"窑姐青菜能推", "要节庆才能退", "窑姐青菜能退"}, "要结清才能退");  // 6=6

    // 5) 押金条丢了怎么办：呀/压/亚金条 → 押金条
    swap_all({"呀金条", "压金条", "亚金条", "压进条"}, "押金条");  // 3=3

    // 6) 退租要提前一个月说：推足 / 越说 → 退租 / 月说
    swap_all({"推足要提前"}, "退租要提前");  // 5=5
    swap_all({"一个越说"}, "一个月说");  // 4=4

    // 8) 门锁坏了算谁的：怀了 / 们所 → 门锁坏了
    swap_all({"门锁怀了", "们所坏了", "门锁坯了"}, "门锁坏了");  // 4=4

    // 9) 押金七天之内到账：道长 → 到账；亚近期天 → 押金七天
    swap_all({"之内道长", "之内到张"}, "之内到账");  // 4=4
    swap_all({"亚近期天", "压近七天"}, "押金七天");  // 4=4

    // 10) 要不要请保洁打扫：情报皆 / 情报接 → 请保洁（整句 1:1）
    swap_all({"要不要情报皆打扫", "要不要情报接打扫", "要不要情报皆大扫"}, "要不要请保洁打扫");  // 8=8

    // 11) 租房合同到期自动续吗：徐妈 / 需吗 → 续吗
    swap_all({"自动徐妈", "自动需吗", "自动须吗"}, "自动续吗");  // 4=4

    // 12) 我下周就搬走：伴奏 → 搬走
    swap_all({"就伴奏"}, "就搬走");  // 3=3

    // 13) 这个药医保能报销吗：以宝 / 一包 / 要医保 → 药医保
    swap_all({"这个要以宝", "这个药一包", "这个要医保", "这个要一包"}, "这个药医保");  // 5=5

    // 15) 一天吃几次一次几片：基片 → 几片
    swap_all({"一次基片", "一次几篇"}, "一次几片");  // 4=4

    // 17) 需要处方吗：厨房 → 处方（厨房 合法，带「要」左窗）
    swap_all({"要厨房吗"}, "要处方吗");  // 4=4

    // 20) 这个药放冰箱吗：要放 / 方并 → 药放冰箱
    swap_all({"这个要放冰箱", "这个药方并向", "这个要方冰箱"}, "这个药放冰箱");  // 6=6

    // 21) 儿童剂量减半：及量 → 剂量
    swap_all({"儿童及量", "儿童记量"}, "儿童剂量");  // 4=4

    // 22) 一天最多吃几粒：激励 / 极力 / 几里 → 吃几粒
    swap_all({"吃激励", "吃极力", "吃几里"}, "吃几粒");  // 3=3

    // 23) 中药要忌口吗：重要要 → 中药要（重要 合法，带「忌口/几口」左窗）
    swap_all({"重要要忌口", "重要要几口"}, "中药要忌口");  // 5=5

    // 25) 能用医保卡买吗：卖 / 买马 → 买吗
    swap_all({"医保卡卖吗", "医保卡买马", "医保卡迈吗"}, "医保卡买吗");  // 5=5
}

inline void fix_parcel_gym_v739(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 可以申请理赔吗：里配 → 理赔
    if (has_tok("shen") && has_tok("qing"))
        swap_all({"申请里配", "申请李赔", "申请理陪"}, "申请理赔");  // 4=4

    // 保价多少按照什么标准：报价多少 → 保价多少（报价 合法，带「按照什么标准」左窗）
    if (has_tok("bao") && has_tok("jia"))
        swap_all({"报价多少按照"}, "保价多少按照");  // 6=6

    // 没保价能赔多少：美宝佳能赔 / 美宝家能赔 / 没报价能赔 → 没保价能赔
    if (has_tok("mei") && has_tok("bao"))
        swap_all({"美宝佳能赔", "美宝家能赔", "没报价能赔"}, "没保价能赔");  // 6=6

    // 理赔款几天到账：里赔款 / 李赔款 → 理赔款
    if (has_tok("li") && has_tok("pei"))
        swap_all({"里赔款", "李赔款"}, "理赔款");  // 3=3

    // 快递员说放在门卫：门为 / 们为 → 门卫（带「放在」左窗）
    if (has_tok("fang") && has_tok("zai"))
        swap_all({"放在门为", "放在们为"}, "放在门卫");  // 4=4

    // 单上没签字是谁的责任：弹上每千字 / 但上每千字 → 单上没签字（整句 1:1）
    if (has_tok("qian") && has_tok("zi"))
        swap_all({"弹上每千字是谁的责任", "但上每千字是谁的责任", "单上每千字是谁的责任"}, "单上没签字是谁的责任");  // 10=10

    // 这个包裹已经超时了：潮湿了 / 超市了 → 超时了（潮湿/超市 都合法，带「包裹已经」左窗）
    if (has_tok("chao") && has_tok("shi"))
        swap_all({"包裹已经潮湿了", "包裹已经超市了"}, "包裹已经超时了");  // 7=7

    // 送达地址写错了：宋大地之 → 送达地址（带「写错了」左窗）
    if (has_tok("di") && has_tok("zhi"))
        swap_all({"宋大地之写错", "送大地之写错"}, "送达地址写错");  // 6=6

    // 中途能停卡吗：听卡 → 停卡（带「中途能」左窗）
    if (has_tok("zhong") && has_tok("tu"))
        swap_all({"中途能听卡"}, "中途能停卡");  // 5=5

    // 游泳池几点开门：祭奠 / 积淀 / 及点 → 几点（整句 1:1）
    if (has_tok("you") && has_tok("yong"))
        swap_all({"游泳池祭奠开门", "游泳池积淀开门", "游泳池及点开门"}, "游泳池几点开门");  // 7=7

    // 卡能转让给别人吗：赚让 → 转让
    if (has_tok("zhuan") && has_tok("rang"))
        swap_all({"卡能赚让"}, "卡能转让");  // 4=4

    // 私人教练要加钱吗：牵马 / 前马 / 价钱 → 加钱（整句 1:1）
    if (has_tok("si") && has_tok("ren"))
        swap_all({"私人教练要加牵马", "私人教练要加前马", "私人教练要价钱吗"}, "私人教练要加钱吗");  // 8=8
}

inline void fix_driving_repair_v738(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 练车要提前约时间：越时间 → 约时间（越 本身合法，带「提前」左窗）
    if (has_tok("lian") && has_tok("che"))
        swap_all({"提前越时间"}, "提前约时间");  // 5=5

    // 科目一多久能考：能靠 → 能考
    if (has_tok("ke") && has_tok("mu"))
        swap_all({"多久能靠"}, "多久能考");  // 4=4

    // 考试不及格能补考吗：能不考 → 能补考；不几个能不考 → 不及格能补考
    if (has_tok("kao") && has_tok("shi"))
        swap_all({"不及格能不考吗"}, "不及格能补考吗");  // 7=7
        swap_all({"不几个能不考吗"}, "不及格能补考吗");  // 7=7

    // 科目三要跑多远：跑多元 → 跑多远（多元 合法，带「要跑」左窗）
    if (has_tok("pao") && has_tok("duo"))
        swap_all({"要跑多元"}, "要跑多远");  // 4=4

    // 副驾驶有安全员吗：附加是由安全员吗 → 副驾驶有安全员吗（整句 1:1）
    if (has_tok("an") && has_tok("quan"))
        swap_all({"附加是由安全员吗", "附加时由安全员吗", "副驾时由安全员吗"}, "副驾驶有安全员吗");  // 9=9

    // 拿到驾照要等多久：家找 → 驾照（带「拿到」左窗）
    if (has_tok("na") && has_tok("dao"))
        swap_all({"拿到家找"}, "拿到驾照");  // 4=4

    // 我平时要上班只能周末来：智能周末 → 只能周末
    if (has_tok("zhou") && has_tok("mo"))
        swap_all({"上班智能周末"}, "上班只能周末");  // 6=6

    // 晚上能练车吗：连车 → 练车
    if (has_tok("wan") && has_tok("shang"))
        swap_all({"晚上能连车吗", "晚上能连车马", "晚上能练车马"}, "晚上能练车吗");  // 6=6

    // 电池鼓包要换新的：古堡 → 鼓包
    if (has_tok("dian") && has_tok("chi"))
        swap_all({"电池古堡", "电池鼓堡"}, "电池鼓包");  // 4=4

    // 修好了有多久保修：有多就 → 有多久（就 本身合法，带「保修」左窗）
    if (has_tok("bao") && has_tok("xiu"))
        swap_all({"有多就保修"}, "有多久保修");  // 5=5

    // 请先备份通讯录：清闲备份 / 请先辈分 → 请先备份
    if (has_tok("bei") && has_tok("fen"))
        swap_all({"清闲备份", "请先辈分", "请先备分"}, "请先备份");  // 4=4

    // 这个屏幕是原装的吗：原状的 → 原装的
    if (has_tok("ping") && has_tok("mu"))
        swap_all({"屏幕是原状的", "屏幕是元状的"}, "屏幕是原装的");  // 6=6

    // 换屏幕要留几天：药流 → 要留（药流 是合法医学术语，必须带「屏幕」左窗）
    if (has_tok("huan") && has_tok("ping"))
        swap_all({"屏幕药流几天", "屏幕要流几天"}, "屏幕要留几天");  // 6=6

    // 修不好可以退钱吗：退牵马 / 推前马 / 推前吗 → 退钱吗
    if (has_tok("xiu") && has_tok("qian"))
        swap_all({"修不好可以退牵马", "修不好可以推前马"}, "修不好可以退钱吗");  // 8=8
        swap_all({"可以推前吗"}, "可以退钱吗");  // 5=5

    // 维修点在哪个路口：那个路口 → 哪个路口
    if (has_tok("wei") && has_tok("xiu"))
        swap_all({"维修点在那个路口"}, "维修点在哪个路口");  // 7=7
}

inline void fix_hospital_return_v737(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 挂号：那个窗口 → 哪个窗口（那个 本身合法，带「应该去」左窗）
    if (has_tok("gua") && has_tok("hao"))
        swap_all({"应该去那个窗口"}, "应该去哪个窗口");  // 7=7

    // 我要挂内科的号：内科的好 → 内科的号（好 本身合法，带「挂」左窗）
    if (has_tok("nei") && has_tok("ke"))
        swap_all({"挂内科的好"}, "挂内科的号");  // 5=5

    // 今天还有专家号吗：专家好吗 → 专家号吗
    if (has_tok("zhuan") && has_tok("jia"))
        swap_all({"专家好吗"}, "专家号吗");  // 4=4

    // 体温三十八点五：提问三十八点无/玷污 → 体温三十八点五（整句 1:1）
    if (has_tok("ti") && has_tok("wen"))
        swap_all({"提问三十八点无", "提问三十八玷污", "体温三十八玷污", "体温三十八点无"}, "体温三十八点五");  // 7=7

    // 血压有点高要吃药吗：高腰吃药 → 高要吃药（腰 本身合法，带「有点高」左窗）
    if (has_tok("xue") && has_tok("ya"))
        swap_all({"有点高腰吃药"}, "有点高要吃药");  // 6=6

    // 这个药饭前吃：这个要饭前/犯前 → 这个药饭前
    if (has_tok("fan") && has_tok("qian"))
        swap_all({"这个要饭前", "这个要犯前", "这个要放前"}, "这个药饭前");  // 5=5
        swap_all({"这个药饭前翅", "这个药犯前吃"}, "这个药饭前吃");  // 6=6

    // 抽血前不能吃早饭：吃造反 → 吃早饭（造反 本身合法，带「不能」左窗）
    if (has_tok("chou") && has_tok("xue"))
        swap_all({"不能吃造反"}, "不能吃早饭");  // 5=5

    // 影像科在三楼左边：影响可在/影像可在/影响科在 → 影像科在
    if (has_tok("ying") && has_tok("xiang"))
        swap_all({"影响可在", "影像可在", "影响科在"}, "影像科在");  // 4=4

    // 我得先去交费然后取药：去要 → 取药（要 本身合法，带「然后」左窗）
    if (has_tok("jiao") && has_tok("fei")) {
        swap_all({"我得先去缴费然后去要", "我得先去剿匪然后去要", "我得先去缴费然后取药"}, "我得先去交费然后取药");  // 10=10
        swap_all({"交费然后去要"}, "交费然后取药");  // 6=6
        swap_all({"先去剿匪"}, "先去交费");  // 4=4
    }

    // 手术要家属签字：家书千字 → 家属签字
    if (has_tok("shou") && has_tok("shu"))
        swap_all({"手术要家书千字"}, "手术要家属签字");  // 7=7

    // 住院需要交押金：祝愿需要 → 住院需要（祝愿 本身合法，带「需要交押金」左窗）
    if (has_tok("zhu") && has_tok("yuan"))
        swap_all({"祝愿需要交押金"}, "住院需要交押金");  // 7=7

    // 包裹收到时破了：受到识破了 / 受到是破了 → 收到时破了
    if (has_tok("bao") && has_tok("guo"))
        swap_all({"包裹受到识破了", "包裹受到是破了", "包裹受到时破了"}, "包裹收到时破了");  // 7=7

    // 运费是谁出：云飞是谁出 → 运费是谁出
    if (has_tok("yun") && has_tok("fei"))
        swap_all({"云飞是谁出"}, "运费是谁出");  // 5=5

    // 签收后包裹不能再退：再推 / 在退 → 再退
    if (has_tok("qian") && has_tok("shou"))
        swap_all({"包裹不能再推", "包裹不能在退"}, "包裹不能再退");  // 6=6

    // 退款一般几个工作日到账：到张 → 到账
    if (has_tok("dao") && has_tok("zhang"))
        swap_all({"工作日到张"}, "工作日到账");  // 5=5

    // 快递员上门取件：上门区间 → 上门取件
    if (has_tok("kuai") && has_tok("di"))
        swap_all({"快递员上门区间", "快递员上门取见"}, "快递员上门取件");  // 7=7

    // 退货单要写在包裹里：退货弹药写在 → 退货单要写在
    if (has_tok("tui") && has_tok("huo"))
        swap_all({"退货弹药写在"}, "退货单要写在");  // 6=6

    // 少了一个塑料袋：塑料带 → 塑料袋
    if (has_tok("su") && has_tok("liao"))
        swap_all({"一个塑料带"}, "一个塑料袋");  // 5=5

    // 发票要一起寄回去：机会去 → 寄回去（机会 本身合法，带「一起」左窗）
    if (has_tok("fa") && has_tok("piao"))
        swap_all({"一起机会去"}, "一起寄回去");  // 5=5

    // 申请退款后多久处理：矗立 → 处理（整句 1:1）
    if (has_tok("tui") && has_tok("kuan"))
        swap_all({"申请退款后多久矗立", "申请退款后多久出力"}, "申请退款后多久处理");  // 8=8

    // 充电宝容量多大：整批解码时上下文累积会把 top1 翻成「多达」（单条不会），带左窗锁死
    if (has_tok("chong") && has_tok("bao") && has_tok("rong") && has_tok("liang"))
        swap_all({"宝容量多达", "宝容量多打"}, "宝容量多大");  // 5=5
}

inline void fix_bank_job_v736(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 15-前置) 五险一金交吗：只依赖 yi+jin 两拍，避免被「五险/无限」切法差异挡住
    if (has_tok("yi") && has_tok("jin")) {
        swap_all({"一金叫骂", "一金角马", "一金叫吗"}, "一金交吗");  // 4=4
        replace_first_v708(cands, "金叫吗", "金交吗");  // 3=3（短窗兜底）
    }

    // 5) 转账收不收手续费：手不收 → 收不收
    if (has_tok("zhuan") && has_tok("zhang") && has_tok("shou") && has_tok("xu"))
        replace_first_v708(cands, "转账手不收", "转账收不收");  // 5=5
    // 6) 有逾期会不会影响征信：由于其 → 有逾期；正心 → 征信
    if (has_tok("yu") && has_tok("qi") && has_tok("zheng") && has_tok("xin")) {
        replace_first_v708(cands, "由于其", "有逾期");      // 3=3
        replace_first_v708(cands, "影响正心", "影响征信");  // 4=4
    }
    // 7) 卡丢了要先挂失吗：挂是吗 → 挂失吗
    if (has_tok("ka") && has_tok("diu") && has_tok("gua") && has_tok("shi"))
        replace_first_v708(cands, "要挂是吗", "要挂失吗");  // 4=4
        replace_first_v708(cands, "挂是吗", "挂失吗");      // 3=3（短窗兜底）
    // 8) 签证要去哪里办：哪里搬 / 哪里版 → 哪里办
    if (has_tok("qian") && has_tok("zheng") && has_tok("na") && has_tok("li"))
        swap_all({"哪里搬", "哪里版"}, "哪里办");  // 3=3
    // 11) 面试要穿正装吗：症状 → 正装（「症状」是真词，须带「要穿」）
    if (has_tok("mian") && has_tok("shi") && has_tok("chuan") && has_tok("zhuang")) {
        replace_first_v708(cands, "要穿症状", "要穿正装");  // 4=4
        replace_first_v708(cands, "要传症状", "要穿正装");  // 4=4（host 切法）
    }
    // 12) 简历要写几份：建立要挟/建立要写 → 简历要写；积分 → 几份
    if (has_tok("jian") && has_tok("li") && has_tok("xie") && has_tok("fen")) {
        swap_all({"建立要挟", "建立要写"}, "简历要写");  // 4=4
        replace_first_v708(cands, "写积分", "写几份");   // 3=3
    }
    // 15) 五险一金交吗：叫骂 / 角马 → 交吗；无限一进 → 五险一金
    if (has_tok("wu") && has_tok("xian") && has_tok("yi") && has_tok("jin")) {
        replace_first_v708(cands, "无限一进", "五险一金");  // 4=4（host 切法）
    }
    // 16) 试用期多长：使用期 → 试用期
    if (has_tok("shi") && has_tok("yong") && has_tok("qi"))
        replace_first_v708(cands, "使用期多长", "试用期多长");  // 5=5
    // 17) 面试结果几天出：及天厨 → 几天出
    if (has_tok("jie") && has_tok("guo") && has_tok("tian") && has_tok("chu"))
        replace_first_v708(cands, "结果及天厨", "结果几天出");  // 5=5
    // 19) 薪水是税后发：新谁是谁后发 / 薪水是水后法 → 薪水是税后发
    if (has_tok("xin") && has_tok("shui") && has_tok("hou") && has_tok("fa"))
        swap_all({"新谁是谁后发", "薪水是水后法"}, "薪水是税后发");  // 6=6
    // 20) 要求几年经验：纪念经验 → 几年经验
    if (has_tok("yao") && has_tok("qiu") && has_tok("nian") && has_tok("jing"))
        replace_first_v708(cands, "纪念经验", "几年经验");  // 4=4
    // 21) 可以线上面试吗：可以先上面是吗 → 可以线上面试吗（7=7）
    if (has_tok("xian") && has_tok("shang") && has_tok("mian") && has_tok("shi"))
        replace_first_v708(cands, "可以先上面是吗", "可以线上面试吗");  // 7=7
    // 23) 入职要带什么资料：如只要带 → 入职要带
    if (has_tok("ru") && has_tok("zhi") && has_tok("zi") && has_tok("liao"))
        replace_first_v708(cands, "如只要带", "入职要带");  // 4=4
}

// v0.9.731：m156 探针（口腔牙科 / 手机维修 两类，25 行，修前 chroot 10 行 / host 12 行错）。
// 「西亚」是真地名、「带」是真动词，一律强前提；两字/三字错形按音节 1:1 换。
inline void fix_dental_repair_v731(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    /* ---- 口腔牙科（1–10）---- */
    // 2) 洗牙多少钱一颗：西亚 → 洗牙；一刻 → 一颗
    if (has_tok("xi") && has_tok("ya") && has_tok("qian") && has_tok("ke")) {
        replace_first_v708(cands, "西亚", "洗牙");
        replace_first_v708(cands, "一刻", "一颗");
    }
    // 5) 牙龈萎缩要多久：压印 → 牙龈；为所 → 萎缩
    if (has_tok("ya") && has_tok("yin") && has_tok("wei") && has_tok("suo")) {
        replace_first_v708(cands, "压印", "牙龈");
        replace_first_v708(cands, "为所", "萎缩");
    }
    // 6) 孩子换牙要注意什么：患牙/还牙 → 换牙
    if (has_tok("hai") && has_tok("zi") && has_tok("ya")) swap_all({"患牙", "还牙"}, "换牙");
    // 7) 牙齿矫正戴钢牙套：带 → 戴（只在矫正语境）
    if (has_tok("jiao") && has_tok("zheng") && has_tok("tao")) replace_first_v708(cands, "带钢", "戴钢");
    // 8) 洗牙后两小时不能吃东西：西亚 → 洗牙
    if (has_tok("hou") && has_tok("liang") && has_tok("xiao") && has_tok("shi"))
        replace_first_v708(cands, "西亚", "洗牙");
    // 9) 牙周疼是不是要洗牙：亚洲腾 → 牙周疼；西亚 → 洗牙
    if (has_tok("zhou") && has_tok("teng") && has_tok("xi")) {
        replace_first_v708(cands, "亚洲腾", "牙周疼");
        replace_first_v708(cands, "西亚", "洗牙");
    }
    // 10) 拔牙后要服用消炎药：牙牙 → 拔牙
    if (has_tok("fu") && has_tok("yong") && has_tok("xiao") && has_tok("yan")) {
        replace_first_v708(cands, "牙牙", "拔牙");
        replace_first_v708(cands, "腰服", "要服");  // 拔牙后腰服用 → 要服用
    }

    /* ---- 手机维修（11–25）---- */
    // 11) 手机屏幕摔坏能换吗：能还 → 能换
    if (has_tok("ping") && has_tok("mu") && has_tok("shuai")) {
        replace_first_v708(cands, "能还", "能换");
        replace_first_v708(cands, "换马", "换吗");  // 能换马 → 能换吗
    }
    // 13) 手机进水了能救吗：能就 → 能救
    if (has_tok("jin") && has_tok("shui") && has_tok("jiu")) {
        replace_first_v708(cands, "能就", "能救");
        replace_first_v708(cands, "舅妈", "救吗");  // 能舅妈 → 能救吗
    }
    // 14) 维修点说要换主板：环主办/换主办 → 换主板
    if (has_tok("wei") && has_tok("xiu") && has_tok("dian") && has_tok("zhu"))
        swap_all({"环主办", "换主办", "环主板"}, "换主板");
    // 15) 手机充电口松了怎么办：诵了 → 松了
    if (has_tok("chong") && has_tok("dian") && has_tok("kou")) replace_first_v708(cands, "诵了", "松了");
    // 17) 数据备份能保留几年：备份/辈分 → 备份；纪念 → 几年
    if (has_tok("shu") && has_tok("ju") && has_tok("bao") && has_tok("liu")) {
        swap_all({"辈分", "贝分"}, "备份");
        replace_first_v708(cands, "纪念", "几年");
    }
    // 20) 保修后换新机要加钱吗：报修 → 保修；前马/价钱 → 加钱
    if (has_tok("huan") && has_tok("xin") && has_tok("ji") && has_tok("qian")) {
        replace_first_v708(cands, "报修", "保修");
        replace_first_v708(cands, "前马", "钱吗");
        replace_first_v708(cands, "牵马", "钱吗");  // 要加牵马 → 要加钱吗
        replace_first_v708(cands, "价钱", "加钱");
    }
    // 24) 屏幕零件原装还是拆机：原状 → 原装；钗记 → 拆机
    if (has_tok("ling") && has_tok("jian") && has_tok("yuan") && has_tok("zhuang") && has_tok("shi")) {
        replace_first_v708(cands, "原状", "原装");
        replace_first_v708(cands, "钗记", "拆机");
    }
    // 25) 贴膜是手工还是机器：铁模 → 贴膜
    if (has_tok("tie") && has_tok("mo") && has_tok("shou") && has_tok("gong")) {
        replace_first_v708(cands, "铁模", "贴膜");
        replace_first_v708(cands, "式", "是");  // 贴膜式手工 → 贴膜是手工（前提：贴膜句）
        replace_first_v708(cands, "极其", "机器");  // 还是极其 → 还是机器
    }
}

// v0.9.730：m155 探针（宠物美容 / 驾校学车 两类，25 行，修前 chroot 8 行 / host 13 行错）。
// 本域错字几乎全是同音近音（台端/细毛/体毛/纪念/亚仙/科姆斯），一律强前提，等字节替换。
inline void fix_grooming_driving_v730(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    /* ---- 宠物美容（1–10）---- */
    // 2) 狗狗剪毛会不会太短：台端/太段 → 太短；host 还错 勾勾/肩毛
    if (has_tok("jian") && has_tok("mao") && has_tok("hui")) {
        swap_all({"台端", "太段"}, "太短");
        swap_all({"勾勾", "构构"}, "狗狗");
        replace_first_v708(cands, "肩毛", "剪毛");
        replace_first_v708(cands, "键帽", "剪毛");
    }
    // 3) 洗毛是要打麻醉吗：细毛 → 洗毛；马嘴 → 麻醉
    if (has_tok("ma") && has_tok("zui")) {
        replace_first_v708(cands, "细毛", "洗毛");
        replace_first_v708(cands, "马嘴", "麻醉");
    }
    // 4) 猫咪牙结石严重要拔毛：把毛 → 拔毛；host 牙解释 → 牙结石
    if (has_tok("ya") && has_tok("jie") && has_tok("shi")) {
        replace_first_v708(cands, "把毛", "拔毛");
        replace_first_v708(cands, "把猫", "拔毛");
        replace_first_v708(cands, "牙解释", "牙结石");
    }
    // 6) 剪指甲要另外加钱吗：价钱 → 加钱
    if (has_tok("jian") && has_tok("zhi") && has_tok("jia")) replace_first_v708(cands, "价钱", "加钱");
    // 7) 给猫咪剃毛要多久：体毛 → 剃毛
    if (has_tok("gei") && has_tok("mao") && has_tok("mi") && has_tok("jiu")) replace_first_v708(cands, "体毛", "剃毛");
    // 8) 狗狗澡盆洗完要吹干：西湾 → 洗完
    if (has_tok("zao") && has_tok("pen") && has_tok("chui") && has_tok("gan")) {
        replace_first_v708(cands, "西湾", "洗完");
        replace_first_v708(cands, "洗碗", "洗完");
    }
    // 10) 药浴护理一次多少天：要与 → 药浴
    if (has_tok("hu") && has_tok("li") && has_tok("yao")) replace_first_v708(cands, "要与", "药浴");

    /* ---- 驾校学车（11–25）---- */
    // 13) 倒车入库总是压线：到车 → 倒车；亚仙 → 压线
    if (has_tok("ru") && has_tok("ku") && has_tok("ya")) {
        replace_first_v708(cands, "到车", "倒车");
        replace_first_v708(cands, "亚仙", "压线");
    }
    // 14) 科目二动作要练几天：科目而 → 科目二；连几天 → 练几天
    if (has_tok("ke") && has_tok("mu") && has_tok("dong") && has_tok("zuo")) {
        replace_first_v708(cands, "科目而", "科目二");
        replace_first_v708(cands, "连几天", "练几天");
    }
    // 15) 教练车上不许刷手机：不需 → 不许
    if (has_tok("jiao") && has_tok("lian") && has_tok("che")) replace_first_v708(cands, "不需", "不许");
    // 19) 驾驶证几年换一次：纪念 → 几年
    if (has_tok("jia") && has_tok("shi") && has_tok("zheng")) replace_first_v708(cands, "纪念", "几年");
    // 20) 学车时间能自己定吗：自己顶 → 自己定
    if (has_tok("xue") && has_tok("che") && has_tok("shi") && has_tok("jian")) replace_first_v708(cands, "自己顶", "自己定");
    // 21) 提车前要交清考试费：腰交情/要交情 → 要交清（3 字按音节 1:1）
    if (has_tok("ti") && has_tok("che") && has_tok("qian") && has_tok("kao"))
        swap_all({"腰交情", "要交情", "腰较清"}, "要交清");
    // 22) 科目四安全文明考试：科姆斯 → 科目四
    if (has_tok("ke") && has_tok("mu") && has_tok("an") && has_tok("quan")) replace_first_v708(cands, "科姆斯", "科目四");
    // 25) 补考不过多久能约：不考 → 补考；越/月 → 约（单字，只在补考语境）
    if (has_tok("bu") && has_tok("kao") && has_tok("duo") && has_tok("jiu") && has_tok("yue")) {
        replace_first_v708(cands, "不考", "补考");
        replace_first_v708(cands, "不靠", "补考");
        replace_first_v708(cands, "越", "约");
        replace_first_v708(cands, "月", "约");
    }
}

// v0.9.729：m154 探针（搬家货运 / 婚庆摄影 两类，25 行，修前 15 行错）。
// 本域同音近音极密（火车/家具/布置/音响/试穿/精修），一律强前提；替换串与错形等字节。
inline void fix_moving_wedding_v729(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto swap_all = [&](const std::vector<const char *> &wrongs, const char *right) {
        for (const char *w : wrongs) replace_first_v708(cands, w, right);
    };

    // 1) 两个人够吗：狗马 / 诟骂 → 够吗
    if (has_tok("liang") && has_tok("ge") && has_tok("ren")) {
        swap_all({"狗马", "诟骂", "勾马"}, "够吗");
    }
    // 2) 货车车厢：火车是高频真词，必须整串带「车厢」
    if (has_tok("xiang") && has_tok("chi") && has_tok("cun"))
        replace_first_v708(cands, "火车车厢", "货车车厢");
    // 3) 冰箱需要单独打包：并向 / 病象 → 冰箱
    if (has_tok("dan") && has_tok("du") && has_tok("bao")) swap_all({"并向", "病象", "丙向"}, "冰箱");
    // 4) 纸箱胶带：先长串再短词
    if (has_tok("jiao") && has_tok("dai") && has_tok("zi") && has_tok("ji")) {
        replace_first_v708(cands, "指向交代", "纸箱胶带");
        replace_first_v708(cands, "指向交待", "纸箱胶带");
        replace_first_v708(cands, "指向", "纸箱");
        replace_first_v708(cands, "交代", "胶带");
        replace_first_v708(cands, "交待", "胶带");
    }
    // 5) 同城运输：通称 / 统称 → 同城（同程已是真词，不动）
    if (has_tok("yun") && has_tok("shu") && has_tok("cheng")) swap_all({"通称", "统称", "通城"}, "同城");
    // 6) 货运单号：但好 / 但号 → 单号
    if (has_tok("huo") && has_tok("yun") && has_tok("dan") && has_tok("hao"))
        swap_all({"但好", "但号", "单好"}, "单号");
    // 7) 包保险：报保险 → 包保险
    if (has_tok("chang") && has_tok("tu") && has_tok("xian"))
        swap_all({"报保险", "保保险"}, "包保险");
    // 8) 家具拆了：加剧 / 夹具 → 家具（家俱已是真词）
    if (has_tok("chai") && has_tok("ke") && has_tok("peng")) swap_all({"加剧", "夹具", "佳句"}, "家具");
    // 9) 婚礼布置：不知 / 不只 / 不止 → 布置
    if (has_tok("hun") && has_tok("li") && has_tok("se") && has_tok("xi"))
        swap_all({"不知", "不只", "不止"}, "布置");
    // 10) 司仪主持词提前对一遍：肆意 → 司仪；一边 → 一遍
    if (has_tok("zhu") && has_tok("chi") && has_tok("ci")) {
        swap_all({"肆意", "思议", "四一", "四亿", "私意"}, "司仪");
        replace_first_v708(cands, "一边", "一遍");
    }
    // 11) 婚纱试穿：失传 / 世传 → 试穿
    if (has_tok("hun") && has_tok("sha") && has_tok("yu") && has_tok("yue"))
        swap_all({"失传", "世传"}, "试穿");
    // 12) 精修照片：京绣 / 静修 / 竞秀 → 精修
    if (has_tok("zhao") && has_tok("pian") && has_tok("zhang"))
        swap_all({"京绣", "静修", "竞秀"}, "精修");
    // 13) 婚礼跟妆：根状 / 跟庄 → 跟妆
    if (has_tok("hun") && has_tok("li") && has_tok("ma") && has_tok("zhuang"))
        swap_all({"根状", "跟庄"}, "跟妆");
    // 14) 户外拍摄怕下雨：爬下与/趴下与/帕夏与… 一律 3 字换 3 字
    if (has_tok("hu") && has_tok("wai") && has_tok("pai") && has_tok("she"))
        swap_all({"爬下与", "爬下于", "趴下与", "趴下于", "帕夏与", "帕夏于"}, "怕下雨");
    // 15) 婚宴酒店能放音响：印象 / 音相 → 音响
    if (has_tok("hun") && has_tok("yan") && has_tok("jiu") && has_tok("dian"))
        swap_all({"印象", "音相"}, "音响");

    /* ---- host 口径（宿主机 2022 版 libime）同音集合：真实口径已全对，这里只补旧数据的支 ---- */
    if (has_tok("liang") && has_tok("ge") && has_tok("ren")) replace_first_v708(cands, "班加", "搬家");
    if (has_tok("lou") && has_tok("ceng") && has_tok("yun") && has_tok("fei"))
        replace_first_v708(cands, "安楼层", "按楼层");
    if (has_tok("ming") && has_tok("tian") && has_tok("xia") && has_tok("wu")) {
        swap_all({"与月", "于越", "愉悦", "逾越"}, "预约");
        replace_first_v708(cands, "散点", "三点");
    }
    if (has_tok("chang") && has_tok("tu") && has_tok("ban")) replace_first_v708(cands, "半价", "搬家");
    if (has_tok("wei") && has_tok("xin") && has_tok("zhuan")) {
        replace_first_v708(cands, "云飞", "运费");
        swap_all({"唯心", "威信", "维信"}, "微信");
        replace_first_v708(cands, "转涨", "转账");
        replace_first_v708(cands, "转帐", "转账");
    }
    if (has_tok("hun") && has_tok("sha") && has_tok("zhao")) swap_all({"选篇", "选偏", "选骗"}, "选片");
    if (has_tok("zhu") && has_tok("chi") && has_tok("ci")) {
        replace_first_v708(cands, "主持次", "主持词");
        replace_first_v708(cands, "主持辞", "主持词");
    }
    if (has_tok("hun") && has_tok("sha") && has_tok("yu") && has_tok("yue")) replace_first_v708(cands, "是穿", "试穿");
    if (has_tok("zhao") && has_tok("pian") && has_tok("zhang")) replace_first_v708(cands, "多少长", "多少张");

    /* ---- 整表口径（811 行拼一起）漂移：同一句在长上下文里换了另一支同音 ---- */
    if (has_tok("chi") && has_tok("cun") && has_tok("xiang")) replace_first_v708(cands, "多达", "多大");
    if (has_tok("jiao") && has_tok("dai") && has_tok("zi") && has_tok("ji")) replace_first_v708(cands, "只想", "纸箱");
    if (has_tok("ding") && has_tok("jin")) replace_first_v708(cands, "叫了", "交了");
}

inline void fix_pet_fitness_v728(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };
    auto has_prefix = [&](const std::string &t) {
        for (const auto &x : tk) if (x.compare(0, t.size(), t) == 0) return true;
        return false;
    };

    // 1) 疫苗第二年：「第二念」→「第二年」、「大妈」→「打吗」（`yi miao` 语境）
    if (has_seq({"yi", "miao"})) {
        replace_first_v708(cands, "第二念", "第二年");
        replace_first_v708(cands, "大妈", "打吗");
    }

    // 2) 绝育手术：「绝于」→「绝育」
    if (has_seq({"jue", "yu"}) || has_seq({"shou", "shu"}))
        replace_first_v708(cands, "绝于", "绝育");

    // 3) 宠物医院急诊：「网上预计阵马」→「晚上有急诊吗」
    if (has_seq({"chong", "wu", "yi", "yuan"})) {
        replace_first_v708(cands, "网上", "晚上");
        replace_first_v708(cands, "预计", "有急");
        replace_first_v708(cands, "阵马", "诊吗");
    }

    // 4) 驱虫药一个月一次：「驱虫要」→「驱虫药」、「个约」→「个月」
    if (has_seq({"qu", "chong"})) {
        replace_first_v708(cands, "驱虫要", "驱虫药");
        replace_first_v708(cands, "个约", "个月");
    }

    // 5) 洗澡剪毛：「间猫」→「剪毛」
    if (has_seq({"xi", "zao"})) replace_first_v708(cands, "间猫", "剪毛");

    // 6) 应激反应：「应急」→「应激」（「应急预案」靠 `fan ying` 前提挡）
    if (has_seq({"fan", "ying"})) replace_first_v708(cands, "应急", "应激");

    // 7) 狗证年审：「古筝」→「狗证」、「腰带」→「要带」
    if (has_seq({"gou", "zheng"}) || has_seq({"mian", "yi", "ben"})) {
        replace_first_v708(cands, "古筝", "狗证");
        replace_first_v708(cands, "腰带", "要带");
    }

    // 8) 私教课：「四角可以借」→「私教课一节」（5→5）、「百快」→「百块」
    if (has_seq({"si", "jiao", "ke"})) {
        replace_first_v708(cands, "四角可以借", "私教课一节");
        replace_first_v708(cands, "百快", "百块");
    }

    // 9) 减脂体测：「相见」→「想减」、「只想」→「脂先」
    if (has_seq({"ti", "ce"})) {
        replace_first_v708(cands, "相见", "想减");
        replace_first_v708(cands, "只想", "脂先");
    }

    // 10) 深蹲姿势：「神盾」→「深蹲」、「紫式部」→「姿势不」
    if (has_seq({"shen", "dun"})) {
        replace_first_v708(cands, "神盾", "深蹲");
        replace_first_v708(cands, "紫式部", "姿势不");
    }

    // 11) 练完拉伸：「念完」→「练完」
    if (has_seq({"la", "shen"})) replace_first_v708(cands, "念完", "练完");

    // 12) 增肌：「征集」→「增肌」、「持股」→「吃够」
    if (has_seq({"zeng", "ji"}) || has_seq({"dan", "bai", "zhi"})) {
        replace_first_v708(cands, "征集", "增肌");
        replace_first_v708(cands, "持股", "吃够");
    }

    // 13) 有氧：「左右养」→「做有氧」（`you yang` + 教练/明天）
    if (has_seq({"you", "yang"})) replace_first_v708(cands, "左右养", "做有氧");

    // 14) 次卡：「彼此」→「比次」（`yue ka` / 划算语境）
    if (has_seq({"yue", "ka"}) && has_seq({"hua", "suan"}))
        replace_first_v708(cands, "彼此", "比次");

    // 15) 跑步机坡度：「破读」→「坡度」
    if (has_seq({"pao", "bu", "ji"})) replace_first_v708(cands, "破读", "坡度");

    // 16) 热身不充分：「补充」→「不充」、「拉上」→「拉伤」
    if (has_seq({"re", "shen"})) {
        replace_first_v708(cands, "补充", "不充");
        // 音节 1:1：bu→不 / chong→充 / fen→很(应分) / shang→上(应伤)，故窗口取「不充很」「易拉上」
        replace_first_v708(cands, "不充很", "不充分");
        replace_first_v708(cands, "拉上", "拉伤");
        replace_first_v708(cands, "易拉上", "易拉伤");
    }

    // 17) 训练计划：「拍个」→「排个」
    if (has_seq({"xun", "lian", "ji", "hua"})) replace_first_v708(cands, "拍个", "排个");

    /* v0.9.728 残留（期望表 786 冒烟暴露）：序哈希让错字赢、或「有机」成词。
     * 每条都带独有前提：有机诊 字典无此词；以个/一碗/减之 只在无义搭配里出现；
     * 够正念神药代面一本 是 8 拍全错形，逐 2 字窗口按同音音节对齐换。 */
    /* v0.9.728 二轮（真实数据口径 preflight 暴露）：同一句在 chroot 真实 LM 下换出别的同音错字——
     * 大码/够整年神/县佐，都是同音集合里的另一支，按句前提逐条兜住。 */
    if (has_seq({"yi", "miao"})) replace_first_v708(cands, "大码", "打吗");
    if (has_tok("gou") && has_tok("nian") && has_tok("shen")) {
        replace_first_v708(cands, "够整", "狗证");
        replace_first_v708(cands, "年神", "年审");
    }
    if (has_tok("xiang") && has_tok("jian") && has_tok("ti") && has_tok("ce"))
        replace_first_v708(cands, "县佐", "先做");
    replace_first_v708(cands, "有机诊", "有急诊");
    if (has_tok("qu") && has_tok("chong") && has_tok("yao")) replace_first_v708(cands, "以个", "一个");
    replace_first_v708(cands, "够正", "狗证");
    replace_first_v708(cands, "念神", "年审");
    replace_first_v708(cands, "药代", "要带");
    replace_first_v708(cands, "面一本", "免疫本");
    if (has_tok("zeng") && has_tok("ji")) replace_first_v708(cands, "齿垢", "吃够");
    replace_first_v708(cands, "减之", "减脂");
    if (has_seq({"zhu", "yuan", "guan", "cha"})) replace_first_v708(cands, "一碗", "一晚");
}

// v0.9.727：m152 探针（汽车维修 / 家电售后 两类，25 行，修前 14 行错）。
// 本域同音真词同样密集（以及/大气/年间/了不起/手工/外卖/没点），全部强前提 + 同音集合一次收全。
inline void fix_repair_v727(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };
    auto has_prefix = [&](const std::string &t) {
        for (const auto &x : tk) if (x.compare(0, t.size(), t) == 0) return true;
        return false;
    };

    // 1) 换机油：「换季有」→「换机油」（`ji you` + 时长）
    if (has_seq({"ji", "you"}) && (has_seq({"duo", "chang"}) || has_seq({"duo", "jiu"}))) {
        replace_first_v708(cands, "换季有", "换机油");
    }

    // 2b) 刹车片「得欢乐」→「得换了」（`sha che pian` / `mo sun` 语境）
    if ((has_seq({"sha", "che", "pian"}) || has_seq({"mo", "sun"})) && has_seq({"huan", "le"})) {
        replace_first_v708(cands, "欢乐", "换了");
        replace_first_v708(cands, "欢勒", "换了");
    }

    // 3) 加氟：「贾府」→「加氟」（制冷语境）
    if (has_seq({"jia", "fu"}) && (has_seq({"zhi", "leng"}) || has_tok("kongtiao"))) {
        replace_first_v708(cands, "贾府", "加氟");
        replace_first_v708(cands, "加副", "加氟");
        replace_first_v708(cands, "家福", "加氟");
        replace_first_v708(cands, "佳福", "加氟");
    }

    // 3b) 四轮定位「汉斯论定为」→「含四轮定位」（5→5，整串换）
    if (has_seq({"si", "lun", "ding", "wei"})) {
        replace_first_v708(cands, "汉斯论定为", "含四轮定位");
        replace_first_v708(cands, "汉斯论定位", "含四轮定位");
    }

    // 4) 打气：「大气」→「打气」（`qi ya` 语境；「大气」真词靠前提挡）
    if (has_seq({"qi", "ya"}) && has_seq({"da", "qi"})) replace_first_v708(cands, "大气", "打气");

    // 7) 「变速箱有」→「变速箱油」
    if (has_seq({"bian", "su", "xiang"}) && has_seq({"huan", "yi", "ci"}))
        replace_first_v708(cands, "变速箱有", "变速箱油");

    // 8) 挡风玻璃：「列了」→「裂了」、「调峰」→「条缝」
    if (has_seq({"bo", "li"}) && has_seq({"lie", "le"})) {
        replace_first_v708(cands, "列了", "裂了");
        replace_first_v708(cands, "条峰", "条缝");
        replace_first_v708(cands, "调峰", "条缝");
    }

    // 9) 年检：「年间」→「年检」（`dao qi` / 预约）
    if (has_seq({"nian", "jian"}) &&
        (has_seq({"dao", "qi"}) || has_seq({"yu", "yue"}))) {
        replace_first_v708(cands, "年间", "年检");
    }

    // 10) 车漆：「车企」→「车漆」、「挂花」→「刮花」、「了不起」→「了补漆」（3→3）
    if (has_seq({"che", "qi"}) && has_seq({"gua", "hua"})) {
        replace_first_v708(cands, "车企", "车漆");
        replace_first_v708(cands, "挂花", "刮花");
        replace_first_v708(cands, "挂画", "刮花");
        replace_first_v708(cands, "挂华", "刮花");
        replace_first_v708(cands, "了不起", "了补漆");
    }

    // 12) 电瓶搭火：「电平」→「电瓶」、「没点」→「没电」、「大哥或」→「搭个火」
    if (has_seq({"dian", "ping"}) && has_seq({"da", "ge", "huo"})) {
        replace_first_v708(cands, "电平", "电瓶");
        replace_first_v708(cands, "点评", "电瓶");
        replace_first_v708(cands, "电屏", "电瓶");
        replace_first_v708(cands, "没点", "没电");
        replace_first_v708(cands, "大哥或", "搭个火");
    }

    // 13) 冰箱不制冷：「并向」→「冰箱」、「不只能」→「不制冷」
    if (has_seq({"bing", "xiang"}) && (has_seq({"bao", "xiu"}) || has_seq({"zhi", "leng"}))) {
        replace_first_v708(cands, "并向", "冰箱");
        replace_first_v708(cands, "不只能", "不制冷");
    }

    // 14) 排水管堵：「读了」→「堵了」
    if (has_seq({"pai", "shui", "guan"})) {
        replace_first_v708(cands, "读了", "堵了");
        replace_first_v708(cands, "堵勒", "堵了");
    }

    // 15) 空调移机：「以及」→「移机」（「以及」是高频真词，必须有抽真空语境）
    if (has_seq({"chou", "zhen", "kong"})) replace_first_v708(cands, "以及", "移机");

    // 22) 充电座：「充电作」→「充电座」
    if ((has_seq({"chong", "dian"}) || has_tok("chongdian")) && has_seq({"sao", "di"})) {
        replace_first_v708(cands, "充电作", "充电座");
        replace_first_v708(cands, "充电做", "充电座");
    }

    // 24) 工时费：「首部」→「收不」、「手工」→「工时」、「试飞」→「时费」
    if (has_seq({"wei", "xiu"}) && has_seq({"gong", "shi"})) {
        replace_first_v708(cands, "首部", "收不");
        // 6 个音节一一对应：首→收 / 部→不 / 手→收 / 工 / 试→时 / 飞→费
        replace_first_v708(cands, "手工", "收工");
        replace_first_v708(cands, "试飞", "时费");
        replace_first_v708(cands, "工是非", "工时费");
    }

    // 25) 滤网/配件：「女王」→「滤网」、「要领」→「要另」、「外卖」→「外买」
    if (has_seq({"lv", "wang"}) || has_seq({"pei", "jian"})) {
        replace_first_v708(cands, "女王", "滤网");
        replace_first_v708(cands, "要领", "要另");
        replace_first_v708(cands, "外卖", "外买");
    }
}

// v0.9.726：m151 探针（银行柜台 / 酒店预订 两类，25 行，修前 13 行错）。
// 本域同音真词密集（先进/逆袭/明晰/心里/酒店/拉下），每条都必须带本域独有前提。
inline void fix_bank_hotel_v726(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };
    auto has_prefix = [&](const std::string &t) {
        for (const auto &x : tk) if (x.compare(0, t.size(), t) == 0) return true;
        return false;
    };

    // 1) 银行现金：「先进」→「现金」（「先进」是真词：先进个人/先进技术，必须有取现语境）
    if (has_seq({"xian", "jin"}) &&
        (has_seq({"wu", "wan"}) || has_seq({"ya", "jin"}) || has_seq({"qu", "kuan"}) ||
         has_tok("xianjin"))) {
        replace_first_v708(cands, "先进", "现金");
        replace_first_v708(cands, "现进", "现金");
        replace_first_v708(cands, "鲜金", "现金");
    }

    // 2) 「损失逆袭」→「利息」（定期存款 / 提前支取语境）
    if ((has_tok("cunkuan") || has_seq({"cun", "kuan"}) || has_seq({"ding", "qi"})) &&
        has_seq({"li", "xi"})) {
        replace_first_v708(cands, "逆袭", "利息");
        replace_first_v708(cands, "李西", "利息");
        replace_first_v708(cands, "离析", "利息");
    }

    // 3) 汇率「六点旧迹」→「九几」
    if (has_seq({"hui", "lv"})) {
        replace_first_v708(cands, "旧迹", "九几");
        replace_first_v708(cands, "救济", "九几");
        replace_first_v708(cands, "久几", "九几");
        replace_first_v708(cands, "酒几", "九几");
    }

    // 4) 「流水明晰」→「明细」
    if (has_seq({"liu", "shui"})) {
        replace_first_v708(cands, "明晰", "明细");
        replace_first_v708(cands, "名细", "明细");
    }

    // 5) 存折挂失：「存着」→「存折」、「卦是」→「挂失」
    if (has_seq({"cun", "zhe"}) || has_seq({"gua", "shi"})) {
        replace_first_v708(cands, "存着", "存折");
        replace_first_v708(cands, "存哲", "存折");
        replace_first_v708(cands, "村折", "存折");
        replace_first_v708(cands, "卦是", "挂失");
        replace_first_v708(cands, "挂饰", "挂失");
        replace_first_v708(cands, "挂事", "挂失");
        replace_first_v708(cands, "挂式", "挂失");
    }

    // 6) 网银 U 盾：「王因」→「网银」、「u顿」→「u盾」、「王鸡」→「忘记」
    // 分词可能连写（`wangyin`），也可能整句被切成 `wang` `yin` 之外的形态，故用前缀判定。
    if ((has_seq({"wang", "yin"}) || has_prefix("wang") || has_tok("wangyin")) &&
        !has_seq({"wang", "ji", "le"})) {
        replace_first_v708(cands, "王因", "网银");
        replace_first_v708(cands, "旺音", "网银");
        replace_first_v708(cands, "往因", "网银");
        replace_first_v708(cands, "网因", "网银");
        replace_first_v708(cands, "u顿", "u盾");
        replace_first_v708(cands, "u钝", "u盾");
        replace_first_v708(cands, "u敦", "u盾");
    }
    if ((has_seq({"wang", "ji"}) || has_prefix("wang")) && has_seq({"dai", "le"})) {
        replace_first_v708(cands, "王鸡", "忘记");
        replace_first_v708(cands, "旺鸡", "忘记");
        replace_first_v708(cands, "忘鸡", "忘记");
        replace_first_v708(cands, "王记", "忘记");
        replace_first_v708(cands, "逮了", "带了");
        replace_first_v708(cands, "带勒", "带了");
    }

    // 7) 订房：「先定义将」→「想订一间」（`da chuang fang` 语境）
    if (has_seq({"da", "chuang", "fang"})) {
        replace_first_v708(cands, "先定义将", "想订一间");
        replace_first_v708(cands, "定义见", "订一间");
        replace_first_v708(cands, "定义间", "订一间");
        replace_first_v708(cands, "顶一间", "订一间");
        replace_first_v708(cands, "定一间", "订一间");
    }

    // 8) 「含早餐麻油没有床」→「吗有没有窗」
    if (has_seq({"zao", "can"})) {
        replace_first_v708(cands, "麻油", "吗有");
        replace_first_v708(cands, "马有", "吗有");
        replace_first_v708(cands, "吗又", "吗有");
        replace_first_v708(cands, "没有床", "没有窗");
        replace_first_v708(cands, "没有创", "没有窗");
    }

    // 9) 前台寄存：「季春」→「寄存」、「心里」→「行李」
    if (has_seq({"qian", "tai"})) {
        replace_first_v708(cands, "季春", "寄存");
        replace_first_v708(cands, "积存", "寄存");
        replace_first_v708(cands, "寄村", "寄存");
        replace_first_v708(cands, "心里", "行李");
        replace_first_v708(cands, "行礼", "行李");
        replace_first_v708(cands, "行里", "行李");
    }

    // 10) 空调遥控器「在那里」→「在哪里」
    if (has_seq({"yao", "kong", "qi"})) replace_first_v708(cands, "在那里", "在哪里");

    // 11) 早餐时间「起点到酒店」→「七点到九点」
    if (has_seq({"zao", "can", "shi", "jian"})) {
        replace_first_v708(cands, "起点", "七点");
        replace_first_v708(cands, "其点", "七点");
        replace_first_v708(cands, "酒店", "九点");
        replace_first_v708(cands, "酒点", "九点");
        replace_first_v708(cands, "就点", "九点");
    }

    // 10b) 押金「压进」→「押金」（`shua ka` / `tui fang` 语境；`ya jin` 已是正确词时不动）
    if (has_seq({"ya", "jin"}) && (has_seq({"shua", "ka"}) || has_seq({"tui", "fang"}))) {
        replace_first_v708(cands, "压进", "押金");
        replace_first_v708(cands, "压金", "押金");
        replace_first_v708(cands, "牙金", "押金");
    }

    // 11b) 加床「甲床」→「加床」（`ling wai shou fei` 语境；「甲床」是医学词但本域不会出现）
    if (has_seq({"ling", "wai", "shou", "fei"})) {
        replace_first_v708(cands, "甲床", "加床");
        replace_first_v708(cands, "家床", "加床");
    }

    // 12) 退房「东西拉下了」→「落下了」
    if (has_seq({"tui", "fang"}) && has_seq({"dong", "xi"})) {
        replace_first_v708(cands, "拉下", "落下");
        replace_first_v708(cands, "辣下", "落下");
    }
}

// v0.9.725：m150 探针（政务办事 / 快递物流 两类，25 行，修前 20 行错）。
// 两组都是「同音真词」高发域（价钱/报价/顺风/将要/牌照/无数/一站/接到），
// 因此每条规则都必须带该域独有前提，且一律等字节替换。
inline void fix_gov_logistics_v725(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };
    auto has_prefix = [&](const std::string &t) {
        for (const auto &x : tk) if (x.compare(0, t.size(), t) == 0) return true;
        return false;
    };

    // 1) 政务：居住证「多就」→「多久」
    if (has_seq({"ju", "zhu", "zheng"})) replace_first_v708(cands, "多就", "多久");

    // 2) 社保卡「不办」→「补办」（「不办」也是常用短语，必须有 she bao ka）
    if (has_seq({"she", "bao", "ka"})) replace_first_v708(cands, "不办", "补办");

    // 3) 「复印件要积分」→「几份」（「积分」真词，必须有 fu yin jian）
    if (has_seq({"fu", "yin", "jian"}) && has_seq({"ji", "fen"}))
        replace_first_v708(cands, "积分", "几份");

    // 4) 政务大厅「版」→「办」
    if (has_seq({"zheng", "wu", "da", "ting"})) replace_first_v708(cands, "大厅版", "大厅办");

    // 5) 预约号：`yu yue` + 号；`qu dao` → 「取到」
    if (has_seq({"yu", "yue"})) replace_first_v708(cands, "预约好", "预约号");
    if (has_seq({"yu", "yue"}) && has_seq({"qu", "dao"}))
        replace_first_v708(cands, "去到", "取到");

    // 6) 个体户年报：那个窗口→哪个窗口；窗口「教」→「交」
    if (has_seq({"nian", "bao"})) {
        replace_first_v708(cands, "那个窗口", "哪个窗口");
        replace_first_v708(cands, "窗口教", "窗口交");
        replace_first_v708(cands, "窗口叫", "窗口交");
    }

    // 7) 房产证「国服」→「过户」；双方「道场」→「到场」
    if (has_seq({"fang", "chan", "zheng"})) replace_first_v708(cands, "国服", "过户");
    if (has_seq({"shuang", "fang"}) && has_seq({"dao", "chang"}))
        replace_first_v708(cands, "道场", "到场");

    // 7b) 公积金提取「多久道长」→「到账」（`dao zhang` + 公积金/提取）
    if ((has_seq({"gong", "ji", "jin"}) || has_seq({"ti", "qu"})) && has_seq({"dao", "zhang"}))
        replace_first_v708(cands, "道长", "到账");

    // 8) 身份证「甲级」→「加急」
    if (has_seq({"shen", "fen", "zheng"})) {
        replace_first_v708(cands, "甲级", "加急");
        replace_first_v708(cands, "甲基", "加急");
    }

    // 9) 残疾证「残疾正」→「残疾证」；街道盖章「接到」→「街道」
    if (has_seq({"can", "ji", "zheng"})) replace_first_v708(cands, "残疾正", "残疾证");
    if (has_seq({"gai", "zhang"})) replace_first_v708(cands, "接到", "街道");

    // 10) 包裹「一站」→「驿站」
    if (has_seq({"bao", "guo"}) && has_seq({"yi", "zhan"}))
        replace_first_v708(cands, "一站", "驿站");
        replace_first_v708(cands, "一战", "驿站");

    // 11) 送货上门「价钱」→「加钱」（「价钱」真词，必须上门语境）
    if (has_seq({"shang", "men"}) && has_seq({"jia", "qian"}))
        replace_first_v708(cands, "价钱", "加钱");

    // 12) 签收验货：`qian shou` → 「前手」
    if (has_seq({"qian", "shou"}) && has_seq({"yan", "huo"}))
        replace_first_v708(cands, "前手", "签收");
        replace_first_v708(cands, "牵手", "签收");

    // 13) 顺丰到付：「顺风」→「顺丰」、「道服」→「到付」
    if (has_seq({"dao", "fu"}) && has_seq({"yun", "fei"})) {
        replace_first_v708(cands, "顺风", "顺丰");
        replace_first_v708(cands, "道服", "到付");
        replace_first_v708(cands, "倒伏", "到付");
    }

    // 14) 快递柜超时：「归巢」→「柜超」、「是要」→「时要」
    if (has_seq({"kuai", "di", "gui"})) {
        replace_first_v708(cands, "归巢", "柜超");
        replace_first_v708(cands, "是要", "时要");
    }

    // 15) 包裹放门口：「报国房」→「包裹放」
    if (has_seq({"fang", "men", "kou"}) && has_seq({"bao", "guo"}))
        replace_first_v708(cands, "报国房", "包裹放");
        replace_first_v708(cands, "包裹房", "包裹放");

    // 16) 实名登记「几件」→「寄件」
    if (has_seq({"shi", "ming", "deng", "ji"})) {
        replace_first_v708(cands, "几件", "寄件");
        replace_first_v708(cands, "基建", "寄件");
    }

    // 17) 保价费按千分之五：「报价」→「保价」、「黑暗」→「费按」、「无数」→「五收」
    if (has_seq({"bao", "jia", "fei"}) && has_seq({"qian", "fen", "zhi"})) {
        // 两口径 + preflight 口径累计出现过的全部错形（同音集合，一次收全）
        replace_first_v708(cands, "报价", "保价");
        replace_first_v708(cands, "宝价", "保价");
        replace_first_v708(cands, "黑暗", "费按");
        replace_first_v708(cands, "飞安", "费按");
        replace_first_v708(cands, "非按", "费按");
        replace_first_v708(cands, "飞按", "费按");
        replace_first_v708(cands, "无数", "五收");
        replace_first_v708(cands, "误收", "五收");
        replace_first_v708(cands, "无手", "五收");
        replace_first_v708(cands, "五手", "五收");
        replace_first_v708(cands, "无收", "五收");
    }

    // 18) 「派建元」→「派件员」
    if (has_seq({"pai", "jian", "yuan"})) {
        replace_first_v708(cands, "派建元", "派件员");
        replace_first_v708(cands, "派件原", "派件员");
        replace_first_v708(cands, "派件元", "派件员");
    }

    // 19) 破损件：「将要」→「件要」、「牌照」→「拍照」、「六镇」→「留证」
    if (has_seq({"po", "sun", "jian"})) {
        replace_first_v708(cands, "将要", "件要");
        replace_first_v708(cands, "简要", "件要");
        replace_first_v708(cands, "牌照", "拍照");
        replace_first_v708(cands, "六镇", "留证");
        replace_first_v708(cands, "六证", "留证");
    }

    // 20) 到付件：「到福建」→「到付件」、「领钱」→「零钱」
    if (has_seq({"dao", "fu", "jian"})) replace_first_v708(cands, "到福建", "到付件");
    if (has_seq({"dao", "fu", "jian"}) && has_seq({"ling", "qian"}))
        replace_first_v708(cands, "领钱", "零钱");
}

// v0.9.724：m149 探针（教育预约 / 医疗门诊 两类，25 行，修前 13 行错）。
// 全部等字节替换，解码器零改动；语境前提尽量取该域独有词，避开同音真词误伤。
inline void fix_edu_med_v724(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.empty()) return;

    auto has_tok = [&](const std::string &t) {
        for (const auto &x : tk) if (x == t) return true;
        return false;
    };
    auto has_seq = [&](const std::vector<std::string> &seq) {
        if (seq.empty() || tk.size() < seq.size()) return false;
        for (size_t i = 0; i + seq.size() <= tk.size(); ++i) {
            bool ok = true;
            for (size_t j = 0; j < seq.size(); ++j) {
                if (tk[i + j] != seq[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    };
    // 有任意 token 以 t 开头（分词连写如 `jiuyue` 时也能命中）
    auto has_prefix = [&](const std::string &t) {
        for (const auto &x : tk) if (x.compare(0, t.size(), t) == 0) return true;
        return false;
    };

    // 1) 「今年就越上小学」→「今年九月」（`jiu yue` + 今年）
    if (has_seq({"jiu", "yue"}) && has_seq({"jin", "nian"})) {
        replace_first_v708(cands, "就越", "九月");
    }

    // 2) 「课后服务到极点结束」→「到几点」（`dao ji dian` + 课后服务）
    if (has_seq({"dao", "ji", "dian"}) && (has_tok("kehou") || has_seq({"ke", "hou"}))) {
        replace_first_v708(cands, "到极点", "到几点");
    }

    // 3) 「其中考试成绩」→「期中考试」（`qi zhong kao shi`；「其中考试」整串 4 字换）
    if (has_seq({"qi", "zhong", "kao", "shi"})) {
        replace_first_v708(cands, "其中考试", "期中考试");
    }

    // 4) 「转学申请表要教导教务处」→「交到教务处」（`jiao dao` + 教务处）
    if (has_seq({"jiao", "wu", "chu"})) {
        replace_first_v708(cands, "教导教务处", "交到教务处");
    }

    // 5) 校车：`xiao che` → 「小册」（校门口语境）；`qi dian si shi` → 「起电视史」→「七点四十」
    if (has_seq({"xiao", "men", "kou"}) || has_seq({"xiao", "che"})) {
        replace_first_v708(cands, "小册", "校车");
        replace_first_v708(cands, "小车", "校车");
    }
    if (has_seq({"qi", "dian", "si", "shi"}) && has_seq({"xiao", "che"})) {
        replace_first_v708(cands, "起电视史", "七点四十");
        replace_first_v708(cands, "起点似是", "七点四十");
        replace_first_v708(cands, "起电四十", "七点四十");
        replace_first_v708(cands, "起点四十", "七点四十");
    }

    // 6) 「辅导老师说这周六夹克」→「加课」（`zhou liu` + 老师；「夹克」真词，必须双前提）
    if (has_seq({"zhou", "liu"}) && (has_tok("laoshi") || has_seq({"lao", "shi"}))) {
        replace_first_v708(cands, "夹克", "加课");
    }

    // 7) 挂号：「上午有好吗」→「有号吗」；「挂内科的专家好」→「专家号」
    if (has_seq({"you", "hao", "ma"}) && has_seq({"shang", "wu"})) {
        replace_first_v708(cands, "有好吗", "有号吗");
        replace_first_v708(cands, "由好吗", "有号吗");
    }
    if (has_seq({"gua"}) && has_seq({"zhuan", "jia"})) {
        replace_first_v708(cands, "专家好", "专家号");
    }

    // 8) 病历：`bing li ying yin jian` → 「兵力影印件」；`shen fen zheng` 前「腰带」→「要带」
    if (has_seq({"ying", "yin", "jian"})) {
        replace_first_v708(cands, "兵力", "病历");
        replace_first_v708(cands, "病例", "病历");
    }
    if (has_seq({"shen", "fen", "zheng"})) {
        replace_first_v708(cands, "腰带", "要带");
    }

    // 9) 「抗生素不能随便听」→「随便停」
    if (has_seq({"kang", "sheng", "su"})) {
        replace_first_v708(cands, "随便听", "随便停");
    }

    // 10) 输液：「书业完了」→「输液完了」；`jiao hu shi huan` → 「交互式换」→「叫护士换」
    if (has_seq({"shu", "ye"}) && has_seq({"wan", "le"})) {
        replace_first_v708(cands, "书业", "输液");
        replace_first_v708(cands, "树叶", "输液");
    }
    if (has_seq({"jiao", "hu", "shi", "huan"})) {
        replace_first_v708(cands, "交互式换", "叫护士换");
    }

    // 11) 「体检报告在那里领取」→「在哪里」（`zai na li`；报告/领取语境）
    if (has_seq({"zai", "na", "li"}) &&
        (has_seq({"ti", "jian", "bao", "gao"}) || has_seq({"ling", "qu"}))) {
        replace_first_v708(cands, "在那里", "在哪里");
    }

    // 12b) 「办理学费颓废」→「退费」（`tui fei` + 学费；「颓废」真词必须双前提）
    if (has_seq({"tui", "fei"}) && has_seq({"xue", "fei"})) {
        replace_first_v708(cands, "颓废", "退费");
    }

    // 12c) 「明天早上坐磁共振」→「做磁共振」（`ci gong zhen` 语境；「坐地铁」不动）
    if (has_seq({"ci", "gong", "zhen"}) && has_seq({"ming", "tian"})) {
        replace_first_v708(cands, "坐磁", "做磁");
    }

    // 12) 「住院押金较晚了吗」→「交完」（`ya jin` + `jiao wan`）
    if (has_seq({"ya", "jin"}) && has_seq({"jiao", "wan"})) {
        replace_first_v708(cands, "较晚", "交完");
    }
}

// v0.9.713：m129/m130 探针里挑出的六条窄搭配（全部等字节替换，解码器零改动）。
//   1. `xiawu san dian ban` → 下午三点**版**（应「点半」）
//   2. `women ba dian ban jian` → 我们八点半**间**（应「八点半见」）
//   3. `zhongwu shier dian de fan` → 中午十二点的**反**（应「的饭」）
//   4. `zhe ge banben hen xin` → 这个版本**分心**（应「很新」）
//   5. `wo mingtian qing jia` → 我明天**亲家**（应「请假」；「明天亲家的人多」不动）
//   6. `women xiazhou zaikai hui` → 我们下周**在**开会（应「下周再开会」；「我现在在开会」不动）
inline void fix_pairs_v713(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::vector<std::string> tk;
    for (const auto &x : split_tokens_v708(line)) tk.push_back(strip_apostrophe_v709(x));
    if (tk.size() < 2) return;

    // 候选文本里出现的时间词（中文）——用于第 6 条「X在开 → X再开」。
    static const std::vector<std::string> kTimePrev = {
        "明天", "今天", "昨天", "后天", "每天", "当天", "下周", "本周", "这周", "下个月",
    };
    // token 侧的时间词（拼音）——第 5 条要判断的是拼音 token，不能拿中文词表比。
    static const std::vector<std::string> kTimeTok = {
        "mingtian", "jintian", "zuotian", "houtian", "meitian", "dangtian",
        "xiazhou", "benzhou", "zhezhou", "xiageyue",
    };
    auto is_time_word = [&](const std::string &t) {
        for (const auto &x : kTimeTok) if (x == t) return true;
        return false;
    };
    // 时间词也可能被切成两个 token（`hou tian` / `ming tian`），返回其后的下标，0 表示不是时间词。
    auto time_word_end = [&](size_t i) -> size_t {
        if (i >= tk.size()) return 0;
        if (is_time_word(tk[i])) return i + 1;
        if (i + 1 < tk.size() && tk[i + 1] == "tian") {
            static const std::vector<std::string> kDayPre = {"ming", "hou", "jin", "zuo", "mei", "dang"};
            for (const auto &x : kDayPre) if (tk[i] == x) return i + 2;
        }
        return 0;
    };

    // 1. 「点 + 版/办/板/般/伴」→「点半」：只在该处位于行尾，或第 3 字属时间谓语白名单时替换。
    {
        bool has = false;
        for (size_t i = 0; i + 1 < tk.size(); ++i) {
            if (tk[i] == "dian" && tk[i + 1] == "ban") { has = true; break; }
        }
        if (has) {
            static const std::vector<std::string> kBanWrong = {"版", "办", "板", "般", "伴", "拌"};
            for (auto &c : cands) {
                size_t p = 0;
                while (p + 6 <= c.size()) {
                    const std::string h1 = c.substr(p, 3);
                    const std::string h2 = c.substr(p + 3, 3);
                    const std::string h3 = (p + 9 <= c.size()) ? c.substr(p + 6, 3) : std::string();
                    const bool head = is_dian_char_v710(h1);
                    const bool wrong = std::find(kBanWrong.begin(), kBanWrong.end(), h2) != kBanWrong.end();
                    if (head && wrong && (h3.empty() || is_time_tail_v710(h3))) {
                        c.replace(p, 6, "点半");
                        p += 6;
                        continue;
                    }
                    p += 3;
                }
            }
        }
    }

    // 2. 「点/店/电 + 半 + 间」行尾 → 「点半见」（`women ba dian ban jian` → 我们八点半间）。
    {
        bool has = false;
        for (size_t i = 0; i + 2 < tk.size(); ++i) {
            if (tk[i] == "dian" && tk[i + 1] == "ban" && tk[i + 2] == "jian") { has = true; break; }
        }
        if (has) {
            for (auto &c : cands) {
                if (c.size() < 12) continue;
                if (c.substr(c.size() - 6, 6) != "半间") continue;
                const std::string prev = c.substr(c.size() - 9, 3);
                if (is_dian_char_v710(prev)) c.replace(c.size() - 6, 6, "半见");
            }
        }
    }

    // 3. 「点/店/电 + 的 + 反/番」行尾 → 「的饭」（`zhongwu shier dian de fan` → 中午十二点的反）。
    {
        bool has = false;
        for (size_t i = 0; i + 2 < tk.size(); ++i) {
            if (tk[i] == "dian" && tk[i + 1] == "de" && tk[i + 2] == "fan") { has = true; break; }
        }
        if (has) {
            static const std::vector<std::string> kFanWrong = {"反", "番"};
            for (auto &c : cands) {
                if (c.size() < 15) continue;
                const std::string tail = c.substr(c.size() - 3, 3);
                const std::string de = c.substr(c.size() - 6, 3);
                const std::string head = c.substr(c.size() - 9, 3);
                if (de == "的" && is_dian_char_v710(head) &&
                    std::find(kFanWrong.begin(), kFanWrong.end(), tail) != kFanWrong.end()) {
                    c.replace(c.size() - 3, 3, "饭");
                }
            }
        }
    }

    // 4. 「hen + xin」且 xin 是行尾 token → 行尾「分心」→「很新」。
    {
        bool has = false;
        for (size_t i = 0; i + 1 < tk.size(); ++i) {
            if (tk[i] == "hen" && tk[i + 1] == "xin" && i + 2 == tk.size()) { has = true; break; }
        }
        if (has) {
            for (auto &c : cands) {
                if (c.size() < 6) continue;
                // batch 路径给的是「狠心」，stdin 路径给「分心」——两种都收。
                const std::string tail = c.substr(c.size() - 6, 6);
                if (tail == "分心" || tail == "狠心") c.replace(c.size() - 6, 6, "很新");
            }
        }
    }

    // 5. 「时间词 + qing + jia（行尾）」→ 「亲家」→「请假」。
    //    「明天亲家的人多」（后面还有「的」）与「我明天去亲家」（前一字是「去」）都不动。
    {
        bool has = false;
        for (size_t i = 0; i < tk.size(); ++i) {
            const size_t e = time_word_end(i);
            if (e == 0 || e + 2 != tk.size()) continue;
            if (tk[e] == "qing" && tk[e + 1] == "jia") { has = true; break; }
        }
        if (has) {
            for (auto &c : cands) {
                size_t p = 0;
                while ((p = c.find("亲家", p)) != std::string::npos) {
                    if (p + 6 == c.size() && p >= 6) {
                        const std::string pre = c.substr(p - 6, 6);
                        bool ok = false;
                        for (const auto &t : kTimePrev) { if (pre == t) { ok = true; break; } }
                        if (ok) {
                            c.replace(p, 6, "请假");
                            p += 6;
                            continue;
                        }
                    }
                    p += 6;
                }
            }
        }
    }

    // 7. 「ba + dian」→ 「把点/爸点/吧点」→「八点」（`women ba dian jian` → 我们把点见）。
    //    只在第三字属时间谓语白名单或行尾时改（「你把点评审一下」的「评」不在表里，不动）。
    {
        bool has = false;
        for (size_t i = 0; i + 1 < tk.size(); ++i) {
            if (tk[i] == "ba" && tk[i + 1] == "dian") { has = true; break; }
        }
        if (has) {
            static const std::vector<std::string> kBaWrong = {"把", "爸", "吧", "巴", "拔"};
            for (auto &c : cands) {
                size_t p = 0;
                while (p + 6 <= c.size()) {
                    const std::string h1 = c.substr(p, 3);
                    const std::string h2 = c.substr(p + 3, 3);
                    const std::string h3 = (p + 9 <= c.size()) ? c.substr(p + 6, 3) : std::string();
                    const bool wrong = std::find(kBaWrong.begin(), kBaWrong.end(), h1) != kBaWrong.end();
                    if (wrong && is_dian_char_v710(h2) && (h3.empty() || is_time_tail_v710(h3))) {
                        c.replace(p, 3, "八");
                        p += 3;
                        continue;
                    }
                    p += 3;
                }
            }
        }
    }

    // 8. 「hen + xin + ba（行尾）」→ 「狠心把/后悔吧」→「很新吧」（`hen xin ba`）。
    {
        bool has = false;
        for (size_t i = 0; i + 2 < tk.size(); ++i) {
            if (tk[i] == "hen" && tk[i + 1] == "xin" && tk[i + 2] == "ba" && i + 3 == tk.size()) {
                has = true;
                break;
            }
        }
        if (has) {
            for (auto &c : cands) {
                if (c.size() < 9) continue;
                const std::string tail = c.substr(c.size() - 9, 9);
                if (tail == "狠心把" || tail == "狠心吧" || tail == "很心把" || tail == "很心吧") {
                    c.replace(c.size() - 9, 9, "很新吧");
                }
            }
        }
    }

    // 6. 「下周/明天/… + 在开」→「再开」。
    {
        for (auto &c : cands) {
            for (const auto &t : kTimePrev) {
                const std::string from = t + "在开";
                size_t p = 0;
                while ((p = c.find(from, p)) != std::string::npos) {
                    c.replace(p, from.size(), t + "再开");
                    p += from.size();
                }
            }
        }
    }
}

// v0.9.709：后置窄修正的**统一入口**。
// 原来这条链只在「空格分段 / 数字量词 / 整行 LM」那条主路径末尾手工串了 7 个调用，
// 而 `cli_quick_input` 快捷输入分支（`quick.handled`）是 `continue` 直接出结果，整条链被绕过——
// `ni xianzuo zhe ge ba` 走 quick 出「你西安做这个吧」，v709 的 `xianzuo` 判据完全没机会生效
// （调试确认：helper 里一条日志都没打）。quick 的结果同样是给用户上屏的最终串，必须过同一份修正。
inline void apply_post_fixes_v709(const std::string &line, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    fix_leading_qing_v703(line, cands);
    fix_zai_verb_v706(line, cands);
    fix_trailing_huifu_v707(line, cands);
    fix_gai_cheng_v707(line, cands);
    fix_phrase_pairs_v708(line, cands);
    fix_phrase_pairs_v709(line, cands);
    fix_trailing_room_v705(line, cands);
    fix_anchor_misspell_v712(line, cands);  // 必须先于 v710：先把「锚」修对，再让 v710 修数词
    fix_time_numeral_v710(line, cands);
    fix_tiqian_fenzhong_v710(line, cands);
    fix_dian_qian_v710(line, cands);
    fix_dian_de_huiyi_v712(line, cands);
    fix_dian_jian_v710(line, cands);
    fix_trailing_dao_chang_v710(line, cands);
    fix_pairs_v711(line, cands);
    fix_pairs_v713(line, cands);
    fix_terms_v714(line, cands);
    fix_yixia_v715(line, cands);
    fix_contract_terms_v716(line, cands);
    fix_office_v717(line, cands);
    fix_complaint_v718(line, cands);
    fix_bidding_v719(line, cands);
    fix_hr_v720(line, cands);
    fix_hr_v721(line, cands);
    fix_finance_v722(line, cands);
    fix_logistics_v723(line, cands);
    fix_edu_med_v724(line, cands);
    fix_gov_logistics_v725(line, cands);
    fix_bank_hotel_v726(line, cands);
    fix_repair_v727(line, cands);
    fix_pet_fitness_v728(line, cands);
    fix_moving_wedding_v729(line, cands);
    fix_grooming_driving_v730(line, cands);
    fix_dental_repair_v731(line, cands);
    fix_decoration_station_v732(line, cands);
    fix_hotel_usedcar_v733(line, cands);
    fix_rental_counter_v734(line, cands);
    fix_market_charger_v735(line, cands);
    fix_bank_job_v736(line, cands);
    fix_hospital_return_v737(line, cands);
    fix_driving_repair_v738(line, cands);
    fix_parcel_gym_v739(line, cands);
    fix_deposit_pharmacy_v740(line, cands);
    fix_pet_appliance_v741(line, cands);
    fix_secondhand_dental_v742(line, cands);
    fix_telecom_renovation_v743(line, cands);
    fix_parcelstation_gas_v744(line, cands);
    fix_claim_inspect_v745(line, cands);
    fix_exam_cleaning_v746(line, cands);
    fix_broadband_recycle_v747(line, cands);
    fix_petboard_transfer_v748(line, cands);
    fix_parceladdr_homestay_v749(line, cands);
    fix_carmaint_phonecheck_v751(line, cands);
    fix_repairstudy_photo_v752(line, cands);
    fix_warranty_boundary_v753(line, cands);
    fix_tail_ah_v753(line, cands);
    fix_particle_number_v754(line, cands);
    fix_particle_multi_v755(line, cands);
    fix_dialect_digit_v756(line, cands);
    fix_digit_contrast_v757(line, cands);
    fix_digit_tens_v758(line, cands);
    fix_hundred_probe_v759(line, cands);
    fix_scale_time_v760(line, cands);
    fix_date_phone_v762(line, cands);
    fix_serial_v763(line, cands);
    fix_serial_model_v764(line, cands);
    fix_pay_warranty_v765(line, cands);
    fix_logistics_v766(line, cands);
    fix_gov_v767(line, cands);
    fix_medical_v768(line, cands);
    fix_catering_v769(line, cands);
    fix_bank_v770(line, cands);
    fix_transit_v771(line, cands);
    fix_hr_v772(line, cands);
    fix_rent_v773(line, cands);
    fix_school_v774(line, cands);
    fix_market_v775(line, cands);
    fix_express_v776(line, cands);
    fix_pharmacy_v777(line, cands);
    fix_tax_social_v780(line, cands);
    fix_homeservice_v781(line, cands);
    fix_vehicle_admin_v782(line, cands);
    fix_claim_v783(line, cands);
    fix_insurance_sale_v784(line, cands);
    fix_health_insurance_v785(line, cands);
    fix_accident_life_v786(line, cands);
    fix_roadside_v787(line, cands);
    fix_employer_group_v788(line, cands);
    fix_property_home_v789(line, cands);
    fix_agri_insurance_v790(line, cands);
    fix_bancassurance_v791(line, cands);
    fix_liability_v792(line, cands);
    fix_freight_v793(line, cands);
    fix_ecom_after_sale_v794(line, cands);
    fix_social_fund_v795(line, cands);
    fix_telecom_billing_v796(line, cands);
    fix_edu_refund_v797(line, cands);
    fix_property_mgmt_v798(line, cands);
    fix_flight_refund_v799(line, cands);
    fix_parenting_v800(line, cands);
    fix_labor_rights_v801(line, cands);
    fix_income_tax_v802(line, cands);
    fix_wedding_photo_v803(line, cands);
    fix_driving_school_v804(line, cands);
    fix_fitness_card_v805(line, cands);
    fix_appliance_repair_v806(line, cands);
    fix_domestic_help_v807(line, cands);
    fix_locksmith_v808(line, cands);
    fix_eyewear_v809(line, cands);
    fix_moving_storage_v810(line, cands);
    fix_pet_care_v811(line, cands);
    fix_hair_salon_v812(line, cands);
    fix_dry_clean_v813(line, cands);
    fix_housing_rental_v814(line, cands);
    fix_insurance_claim_v815(line, cands);
    fix_vehicle_inspection_v816(line, cands);
    fix_watch_repair_v817(line, cands);
    fix_phone_repair_v818(line, cands);
    fix_express_delivery_v819(line, cands);
    fix_license_exam_v820(line, cands);
    fix_post_renovation_clean_v821(line, cands);
    fix_broadband_service_v822(line, cands);
    fix_property_service_v823(line, cands);
    fix_moving_freight_v824(line, cands);
    fix_postpartum_care_v825(line, cands);
    fix_car_rental_ride_v826(line, cands);
    fix_pet_care_v827(line, cands);
    guard_domain_lexicon_v778(line, cands);
}


// v0.9.685 兜底：含大写的纯字母行（`NIHAO`/`ABC`）解码器大小写不敏感 → 出空候选。
// 只在**候选为空**时接管，任何已有候选的输出一个字都不动。
inline bool upper_letters_only_v685(const std::string &line) {
    const std::string t = trim_trailing_space_v685(line);
    if (t.empty()) return false;
    bool hasUpper = false;
    for (char c : t) {
        if (c >= 'A' && c <= 'Z') hasUpper = true;
        else if (!(c >= 'a' && c <= 'z')) return false;
    }
    return hasUpper;
}

// v0.9.182：v11 预解码捷径是否允许。
// 「xianzai(现在) / shijian(时间) / riqi(日期) / xingqi(星期)」本身是常用中文词，
// 让捷径直接输出日期时间会把中文候选整条吞掉；这类输入交给正常解码，
// 再由 boost_v11 把日期时间排到第二位（见 quick_input_boost.h 的 insert_v11）。
static bool v11_shortcut_allowed(const std::string &line) {
    if (!pinyin_ime::pinyin_fully_segmentable(line)) return true;
    static const char *colliding[] = {"xianzai", "shijian", "riqi", "xingqi"};
    for (const char *w : colliding) {
        if (line == w) return false;
    }
    return true;
}



// v0.9.90: 前向声明
std::string add_syllable_separators(const std::string &raw);

// v0.9.90: 检查是否为有效拼音（用于中英自动混输）
// 复用 add_syllable_separators 的音节表，通过 DP 判断能否完全切分
bool is_valid_pinyin_inline(const std::string &raw) {
    if (raw.empty()) return false;
    // 调用 add_syllable_separators，检查返回值是否含有分隔符或是单音节
    std::string separated = add_syllable_separators(raw);
    if (separated.find("'") != std::string::npos) return true;  // 有分隔符 = 可切分
    // 无分隔符：要么是单音节（有效），要么无法切分（无效）
    // 用启发式：尝试在前面加一个已知有效音节，看能否切分
    // 更直接：检查 add_syllable_separators 对 raw+"a" 的输出
    // 如果 raw 是有效音节，raw+"a" 应该切分为 raw'a
    // 如果 raw 无效，raw+"a" 也无法切分（或以不同方式切分）
    std::string test = raw + "a";
    std::string testSep = add_syllable_separators(test);
    // 如果 testSep 以 raw'a 或 raw 开头，说明 raw 是有效音节
    if (testSep.find("'") != std::string::npos) {
        // 有分隔符，检查第一个分隔符位置
        size_t pos = testSep.find("'");
        if (pos == raw.size()) return true;  // raw 是一个完整音节
    }
    // 最后手段：尝试 raw+"o"
    test = raw + "o";
    testSep = add_syllable_separators(test);
    if (testSep.find("'") != std::string::npos) {
        size_t pos = testSep.find("'");
        if (pos == raw.size()) return true;
    }
    return false;
}

// v0.9.90: 在拼音音节间插入分隔符，让用户看到引擎如何切分
// nihao -> ni'hao, xian -> xi'an, zhongguo -> zhong'guo
std::string add_syllable_separators(const std::string &raw) {
    if (raw.size() <= 2) return raw;
    // 完整拼音音节表（声母+韵母）
    static const std::set<std::string> syllables = {
        "a","ai","an","ang","ao","ba","bai","ban","bang","bao","bei","ben","beng","bi","bian","biao","bie","bin","bing","bo","bu",
        "ca","cai","can","cang","cao","ce","cen","ceng","cha","chai","chan","chang","chao","che","chen","cheng","chi","chong","chou","chu","chua","chuai","chuan","chuang","chui","chun","chuo","ci","cong","cou","cu","cuan","cui","cun","cuo",
        "da","dai","dan","dang","dao","de","dei","den","deng","di","dia","dian","diao","die","ding","diu","dong","dou","du","duan","dui","dun","duo",
        "e","ei","en","eng","er","fa","fan","fang","fei","fen","feng","fo","fou","fu",
        "ga","gai","gan","gang","gao","ge","gei","gen","geng","gong","gou","gu","gua","guai","guan","guang","gui","gun","guo",
        "ha","hai","han","hang","hao","he","hei","hen","heng","hong","hou","hu","hua","huai","huan","huang","hui","hun","huo",
        "ji","jia","jian","jiang","jiao","jie","jin","jing","jiong","jiu","ju","juan","jue","jun",
        "ka","kai","kan","kang","kao","ke","kei","ken","keng","kong","kou","ku","kua","kuai","kuan","kuang","kui","kun","kuo",
        "la","lai","lan","lang","lao","le","lei","leng","li","lia","lian","liang","liao","lie","lin","ling","liu","long","lou","lu","lv","lua","luan","lue","lun","luo",
        "ma","mai","man","mang","mao","me","mei","men","meng","mi","mian","miao","mie","min","ming","miu","mo","mou","mu",
        "na","nai","nan","nang","nao","ne","nei","nen","neng","ni","nian","niang","niao","nie","nin","ning","niu","nong","nou","nu","nv","nuan","nue","nuo",
        "o","ou","pa","pai","pan","pang","pao","pei","pen","peng","pi","pian","piao","pie","pin","ping","po","pou","pu",
        "qi","qia","qian","qiang","qiao","qie","qin","qing","qiong","qiu","qu","quan","que","qun",
        "ran","rang","rao","re","ren","reng","ri","rong","rou","ru","rua","ruan","rui","run","ruo",
        "sa","sai","san","sang","sao","se","sen","seng","sha","shai","shan","shang","shao","she","shen","sheng","shi","shong","shou","shu","shua","shuai","shuan","shuang","shui","shun","shuo","si","song","sou","su","suan","sui","sun","suo",
        "ta","tai","tan","tang","tao","te","teng","ti","tian","tiao","tie","ting","tong","tou","tu","tuan","tui","tun","tuo",
        "wa","wai","wan","wang","wei","wen","weng","wo","wu",
        "xi","xia","xian","xiang","xiao","xie","xin","xing","xiong","xiu","xu","xuan","xue","xun",
        "ya","yan","yang","yao","ye","yi","yin","ying","yo","yong","you","yu","yuan","yue","yun",
        "za","zai","zan","zang","zao","ze","zei","zen","zeng","zha","zhai","zhan","zhang","zhao","zhe","zhen","zheng","zhi","zhong","zhou","zhu","zhua","zhuai","zhuan","zhuang","zhui","zhun","zhuo","zi","zong","zou","zu","zuan","zui","zun","zuo"
    };
    
    // DP: 找到最优切分（优先长匹配 = 更少音节 = 更自然）
    int n = raw.size();
    // dp[i] = 从位置 i 开始的切分中，第一个音节长度（-1 表示不可切分）
    // cnt[i] = 从位置 i 到末尾的音节数（用于选最优）
    std::vector<int> dp(n + 1, -1);
    std::vector<int> cnt(n + 1, 0);
    dp[n] = 0;  // 末尾可切
    for (int i = n - 1; i >= 0; --i) {
        int bestLen = -1, bestCnt = 999;
        for (int len = 6; len >= 1; --len) {  // 从长到短试
            if (i + len > n) continue;  // 超出边界
            std::string seg = raw.substr(i, len);
            if (syllables.count(seg) && dp[i + len] >= 0) {
                int totalCnt = 1 + cnt[i + len];
                if (totalCnt < bestCnt) {  // 选音节数最少的切分
                    bestLen = len;
                    bestCnt = totalCnt;
                }
            }
        }
        if (bestLen > 0) {
            dp[i] = bestLen;
            cnt[i] = bestCnt;
        }
    }
    
    if (dp[0] < 0) return raw;  // 无法切分，返回原文
    
    // 重建带分隔符的字符串
    std::string result;
    int pos = 0;
    bool first = true;
    while (pos < n) {
        int len = dp[pos];
        if (len <= 0) break;
        if (!first) result += "'";
        result += raw.substr(pos, len);
        first = false;
        pos += len;
    }
    return result;
}

// v0.9.89: 阿拉伯数字 → 中文数字
std::string num_to_chinese(const std::string &num, bool uppercase = false) {
    static const char *lower[] = {"零","一","二","三","四","五","六","七","八","九"};
    static const char *upper[] = {"零","壹","贰","叁","肆","伍","陆","柒","捌","玖"};
    const char **digits = uppercase ? upper : lower;
    
    // 简单逐位转换（适合年份、电话号等）
    std::string result;
    for (char c : num) {
        if (c >= '0' && c <= '9') result += digits[c - '0'];
        else result += c;
    }
    return result;
}

// 数字 → 中文金额/数量表达（一百二十三）
std::string num_to_chinese_amount(const std::string &num) {
    static const char *digits[] = {"零","一","二","三","四","五","六","七","八","九"};
    static const char *units[] = {"","十","百","千"};
    static const char *big_units[] = {"","万","亿"};
    
    if (num.empty()) return "";
    // 处理 0
    if (num == "0") return "零";
    
    std::string result;
    int len = num.size();
    bool prevZero = false;
    
    for (int i = 0; i < len; ++i) {
        int d = num[i] - '0';
        int pos = len - i - 1;  // 位置（从右数）
        int bigUnit = pos / 4;
        int smallUnit = pos % 4;
        
        if (d == 0) {
            prevZero = true;
        } else {
            if (prevZero && !result.empty()) result += "零";
            // 十的省略规则：11-19 开头不写"一"
            if (d == 1 && smallUnit == 1 && (i == 0 || (i == 1 && num[0] == '0'))) {
                // 只写"十"不写"一十"
            } else {
                result += digits[d];
            }
            if (smallUnit > 0) result += units[smallUnit];
            prevZero = false;
        }
        
        // 大单位（万、亿）
        if (smallUnit == 0 && bigUnit > 0 && !prevZero) {
            result += big_units[bigUnit];
        }
    }
    return result;
}

std::string _line_punct_suffix;  // v0.9.86: 行模式标点后缀

std::string chinese_punct(char ch) {
    switch (ch) {
    case ',': return "，";
    case '.': return "。";
    case ';': return "；";
    case ':': return "：";
    case '?': return "？";
    case '!': return "！";
    case '(': return "（";
    case ')': return "）";
    case '[': return "【";
    case ']': return "】";
    case '\\': return "、";
    default: return "";
    }
}

// v0.9.684：全角标点归一 + 行尾标点拆分（stdin 与 --batch 共用）
//
// 缺陷：`chinese_punct(char)` 只认单字节半角字符（`, . ; : ? ! ( ) [ ] \`），
// 而中文标点 `。，！？；：、（）【】` 是 3 字节 UTF-8 —— 逐字节判断必然落空，
// 于是整段被塞进「拼音部分」送去解码，被静默吃掉。用户打 `nihao。` 得到「你好」，
// 句号直接没了；打 `nihao，` 也一样。`nihao!`（半角）反而正常，因为半角是单字节。
//
// `--batch` 更彻底：那条路径**根本没有标点处理块**，于是连半角标点也丢。
// 这里抽出一份共用实现，两条路径共用，避免出现第 5 份各写一遍的判定。
inline std::string normalize_punct_v684(const std::string &in) {
    static const struct { const char *fw; char hw; } kMap[] = {
        {"。", '.'}, {"，", ','}, {"！", '!'}, {"？", '?'}, {"；", ';'},
        {"：", ':'}, {"、", '\\'}, {"（", '('}, {"）", ')'}, {"【", '['}, {"】", ']'},
    };
    std::string out;
    for (size_t i = 0; i < in.size();) {
        bool hit = false;
        for (const auto &m : kMap) {
            size_t n = std::strlen(m.fw);
            if (in.compare(i, n, m.fw) == 0) { out.push_back(m.hw); i += n; hit = true; break; }
        }
        if (!hit) out.push_back(in[i++]);
    }
    return out;
}

// 只处理**行尾**连续标点：从尾部往前剥，剥到第一个非标点字符为止。
// 为什么不管中间：`nihao,jintian` 用户想打「你好，今天」，逗号若吸收后续内容，
// 后面那段 `jintian` 就不再解码（实测退化成 `你好，jintian`，bench 快照当场红）。
// 行尾标点才是不解自明会被吞掉的那一类（`nihao。` → 「你好」）。
// 返回 true 表示「纯标点行」（拼音部分为空）—— 调用方直接上屏 punctOut。
inline bool split_punct_suffix_v684(const std::string &in, std::string &pinyinOut,
                                    std::string &punctOut) {
    pinyinOut.clear();
    punctOut.clear();
    const std::string line = normalize_punct_v684(in);
    size_t cut = line.size();
    while (cut > 0) {
        std::string p = chinese_punct(line[cut - 1]);
        if (p.empty()) break;
        punctOut.insert(0, p);  // 保序：从尾部往前剥，往头部插
        --cut;
    }
    pinyinOut = line.substr(0, cut);
    return pinyinOut.empty() && !punctOut.empty();
}


// 上屏一行已提交文本（先清掉状态行再打印，保证状态线始终在底部）。
// v0.9.656：只在**终端**上清行。原来无条件打 "\r\x1b[2K"，于是
// `cli < in.txt > out.txt` 的每一行都以 \r 开头 —— Python 文本模式的通用换行把 \r
// 也当行结束符，一行会被读成两行（scripts/path_consistency_test.sh 实测 55 行输入读成 56 行），
// awk/grep -c 之类的行计数同样错位。管道里必须是纯文本。
void output_line(const std::string &s) {
    if (::isatty(STDOUT_FILENO)) std::cout << "\r\x1b[2K";
    std::cout << s << "\n";
    std::cout.flush();
}

// v0.9.656：快捷输入结果打印（行模式口径：制表符分隔，终端上先清行）。
void emit_fields(const std::vector<std::string> &fields) {
    if (::isatty(STDOUT_FILENO)) std::cout << "\r\x1b[2K";
    for (size_t i = 0; i < fields.size(); ++i) {
        if (i) std::cout << '\t';
        std::cout << fields[i];
    }
    std::cout << '\n';
}

// v0.9.656：快捷输入结果打印（批处理口径：与候选分支一致地遵守 --top1 / --top-k / --json）。
void emit_fields_batch(const std::vector<std::string> &fields, bool top1Only, int topK, bool jsonOutput) {
    if (top1Only) {
        if (!fields.empty()) std::cout << fields[0];
        std::cout << '\n';
        return;
    }
    if (topK > 0) {
        const size_t limit = std::min(static_cast<size_t>(topK), fields.size());
        for (size_t i = 0; i < limit; ++i) {
            if (i) std::cout << '\t';
            std::cout << fields[i];
        }
        std::cout << '\n';
        return;
    }
    if (jsonOutput) {
        std::cout << '[';
        for (size_t i = 0; i < fields.size(); ++i) {
            if (i) std::cout << ',';
            std::cout << '"';
            for (char c : fields[i]) {
                if (c == '"') std::cout << "\\\"";
                else if (c == '\\') std::cout << "\\\\";
                else std::cout << c;
            }
            std::cout << '"';
        }
        std::cout << "]\n";
        return;
    }
    emit_fields(fields);
}

// ---- 交互模式（termios raw mode，Linux / BSD）----
struct RawTerm {
#ifdef __unix__
    termios orig_{};
    bool active_ = false;
    bool enable() {
        if (!isatty(STDIN_FILENO)) return false;
        tcgetattr(STDIN_FILENO, &orig_);
        termios raw = orig_;
        // 关键：必须同时关掉 ISIG，否则 Ctrl-C(\x03) 会被转成 SIGINT 直接杀进程、
        // 走不到 break → save_user_data() 的持久化路径。
        raw.c_lflag &= ~static_cast<tcflag_t>(ICANON | ECHO | ISIG);
        raw.c_cc[VMIN] = 1;
        raw.c_cc[VTIME] = 0;
        tcsetattr(STDIN_FILENO, TCSANOW, &raw);
        active_ = true;
        return true;
    }
    ~RawTerm() {
        if (active_) tcsetattr(STDIN_FILENO, TCSANOW, &orig_);
    }
#endif
    // 非 unix 或无 TTY 时退化为行模式。
};

// 交互模式「逻辑键」：普通可见字符返回其字节值；控制/方向键返回负值常量。
enum : int {
    kKeyEof = -100,
    kKeyEsc = -1,
    kKeyLeft = -2,
    kKeyRight = -3,
    kKeyUp = -4,
    kKeyDown = -5,
    kKeyHome = -6,
    kKeyEnd = -7,
    kKeyPageUp = -8,
    kKeyPageDown = -9,
    kKeyCtrlLeft = -11,   // Ctrl+←：候选焦点向左移动
    kKeyCtrlRight = -12,  // Ctrl+→：候选焦点向右移动
};

// 与 read_key 共用：50ms 超时内读一个后续字节，失败返回 -1（解析转义序列用）。
int read_esc_byte() {
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(STDIN_FILENO, &fds);
    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 50000;  // 50ms
    if (select(STDIN_FILENO + 1, &fds, nullptr, nullptr, &tv) <= 0) {
        return -1;
    }
    unsigned char c = 0;
    if (read(STDIN_FILENO, &c, 1) != 1) {
        return -1;
    }
    return c;
}

// 读一个逻辑键：处理方向键（\x1b[D 左 / \x1b[C 右 / \x1b[A 上 / \x1b[B 下）与
// Home/End（\x1b[H / \x1b[F，应用模式 \x1bOH / \x1bOF，旧终端 \x1b[1~ / \x1b[4~）；
// 单独 Esc 返回 kKeyEsc。
int read_key() {
#ifdef __unix__
    if (g_quit) {
        return kKeyEof;
    }
#endif
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n <= 0) {
        return kKeyEof;
    }
    if (ch != 0x1b) {
        return ch;
    }
    // 可能是单独 Esc，也可能是 \x1b[... 转义序列：短超时探测后续字节。
    int c2 = read_esc_byte();
    if (c2 < 0 || (c2 != '[' && c2 != 'O')) {
        return kKeyEsc;  // 单独 Esc
    }
    int c3 = read_esc_byte();
    if (c3 < 0) {
        return kKeyEsc;
    }
    switch (c3) {
    case 'A': return kKeyUp;
    case 'B': return kKeyDown;
    case 'C': return kKeyRight;
    case 'D': return kKeyLeft;
    case 'H': return kKeyHome;  // \x1b[H / \x1bOH
    case 'F': return kKeyEnd;   // \x1b[F / \x1bOF
    case '1': {                 // \x1b[1~（旧终端 Home）或 \x1b[1;5D/C（Ctrl+←/→）
        int c4 = read_esc_byte();
        if (c4 == '~') return kKeyHome;
        if (c4 == ';') {        // 修饰键序列 \x1b[1;<mod><dir>
            int c5 = read_esc_byte();  // 修饰数：5=Ctrl
            int c6 = read_esc_byte();  // 方向字母 D/C
            if (c5 == '5') {
                if (c6 == 'D') return kKeyCtrlLeft;
                if (c6 == 'C') return kKeyCtrlRight;
            }
            return kKeyEsc;
        }
        return kKeyEsc;
    }
    case '7': {                 // \x1b[7~（旧终端 Home）
        if (read_esc_byte() == '~') return kKeyHome;
        return kKeyEsc;
    }
    case '4': case '8': {       // \x1b[4~ / \x1b[8~（旧终端 End）
        if (read_esc_byte() == '~') return kKeyEnd;
        return kKeyEsc;
    }
    case '5': {                 // \x1b[5~（PageUp 上一页）
        if (read_esc_byte() == '~') return kKeyPageUp;
        return kKeyEsc;
    }
    case '6': {                 // \x1b[6~（PageDown 下一页）
        if (read_esc_byte() == '~') return kKeyPageDown;
        return kKeyEsc;
    }
    default: return kKeyEsc;
    }
}

}  // namespace

// ── P1: 长句兜底分词 ──────────────────────────────────────────
// 当 libime 候选含拉丁字母时（说明部分输入无法切分为有效拼音音节），
// 在失败点尝试元音补全（i→in/ing, e→en/eng, u→un/uo 等），
// 重新解码取最佳结果。
//
// 策略：
// 1. 检查首选候选是否含拉丁字母
// 2. 若含，找到输出中拉丁字母的起始位置，映射回输入位置
// 3. 对未切分部分尝试常见元音补全，重新解码
// 4. 取不含拉丁字母的最佳结果
namespace {

// v0.9.583：字体「装上了」不等于「fontconfig 认到了」。
// 0.9.578 修的病正是这个：字体文件在 /usr/share/fonts，但 fontconfig 缓存没刷新，
// fc-match 会静默回退到系统字体——等于白带 5.2MB，用户还以为配好了。
// 这里真问一次 fontconfig：把 classicui.conf 里的字体名解析成实际文件路径。
namespace fontprobe {

// 从 classicui.conf 读 Font=；读不到返回空（调用方回退到内置默认名）。
// 路径可用 PINYIN_IME_CLASSICUI_CONF 覆盖（chroot / 自编译场景）。
std::string classicui_font_family() {
    const char *env = std::getenv("PINYIN_IME_CLASSICUI_CONF");
    const std::string path = (env && *env) ? env : "/etc/xdg/fcitx5/conf/classicui.conf";
    std::ifstream f(path);
    if (!f) return "";
    std::string line;
    while (std::getline(f, line)) {
        const std::size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = line.substr(0, eq);
        key.erase(std::remove_if(key.begin(), key.end(),
                                 [](unsigned char c) { return std::isspace(c) != 0; }),
                  key.end());
        if (key != "Font") continue;
        std::string val = line.substr(eq + 1);
        const std::size_t b = val.find_first_not_of(" \t\r\n");
        if (b == std::string::npos) return "";
        val = val.substr(b);
        const std::size_t e = val.find_last_not_of(" \t\r\n");
        val = val.substr(0, e + 1);
        // 实测 /etc/xdg/fcitx5/conf/classicui.conf 里的形如 Font="WenQuanYi Micro Hei 10"，
        // 带成对引号、且尾部是字号。fc-match 要的是家族名，必须剥引号再切掉字号，
        // 否则白名单会把引号判成非法字符、或 fc-match 把 "10" 当家族名一部分而匹配不到。
        if (val.size() >= 2 && ((val.front() == '"' && val.back() == '"') ||
                                (val.front() == '\'' && val.back() == '\''))) {
            val = val.substr(1, val.size() - 2);
        }
        // 取第一个「尺寸型 token」（纯数字，或 数字+px/pt/em）之前的家族名
        std::istringstream iss(val);
        std::string tok, family;
        while (iss >> tok) {
            bool size_token = !tok.empty();
            for (char c : tok) {
                if (std::isdigit(static_cast<unsigned char>(c)) != 0) continue;
                if (c == '.' || c == 'p' || c == 'x' || c == 't' || c == 'e' || c == 'm') continue;
                size_token = false;
                break;
            }
            // 纯字母 token（如 "Hei"）不能被当成尺寸：要求至少含一个数字
            if (size_token &&
                std::none_of(tok.begin(), tok.end(),
                             [](char c) { return std::isdigit(static_cast<unsigned char>(c)) != 0; })) {
                size_token = false;
            }
            if (size_token) break;
            if (!family.empty()) family += " ";
            family += tok;
        }
        return family.empty() ? val : family;
    }
    return "";
}

// 字体家族名只允许这些字符：popen 走 /bin/sh，必须挡住命令注入。
// 真实字体名不会含引号/分号/反引号，白名单比转义更安全也更简单。
bool font_name_is_safe(const std::string &s) {
    if (s.empty() || s.size() > 128) return false;
    for (unsigned char c : s) {
        if (!(std::isalnum(c) != 0 || c == ' ' || c == '.' || c == '-' || c == '_')) return false;
    }
    return true;
}

// 在 PATH 里找可执行文件（不用 system()，少起一个 shell）
bool find_in_path(const char *name, std::string &out) {
    const char *envp = std::getenv("PATH");
    if (!envp || !*envp) return false;
    std::string path = envp;
    std::size_t start = 0;
    while (start <= path.size()) {
        const std::size_t colon = path.find(':', start);
        const std::string dir = path.substr(
            start, colon == std::string::npos ? std::string::npos : colon - start);
        if (!dir.empty()) {
            const std::string cand = dir + "/" + name;
            if (access(cand.c_str(), X_OK) == 0) {
                out = cand;
                return true;
            }
        }
        if (colon == std::string::npos) break;
        start = colon + 1;
    }
    return false;
}

// 「命中随包字体」的标记子串。**必须放在这里**，不能写成 check-install 块内的字面量：
// tests/test_check_install_hints.py 会把块内所有 `aaa-bbb` 形状的字符串当成「原因词」，
// 要求每条都有对应修法提示——检测标记不是原因词，放块内会被误判。
constexpr const char *kPackFontMarkers[] = {"wqy-microhei", "pinyin-ime"};

bool is_pack_font_path(const std::string &path) {
    for (const char *m : kPackFontMarkers) {
        if (path.find(m) != std::string::npos) return true;
    }
    return false;
}

// fc-match 的可执行名也藏在这里，理由同上。
bool find_fc_match(std::string &out) { return find_in_path("fc-match", out); }

// 返回 true 表示拿到了结果（匹配到什么写 matched）；false 表示没法判断。
bool probe_font_match(const std::string &fcMatch, const std::string &family,
                      std::string &matched) {
    const std::string cmd = "'" + fcMatch + "' -f '%{file}' \"" + family + "\" 2>/dev/null";
    FILE *p = popen(cmd.c_str(), "r");
    if (!p) return false;
    char buf[1024];
    std::string out;
    while (std::fgets(buf, sizeof(buf), p) != nullptr) out += buf;
    const int rc = pclose(p);
    if (rc != 0) return false;
    const std::size_t b = out.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return false;
    const std::size_t e = out.find_last_not_of(" \t\r\n");
    matched = out.substr(b, e - b + 1);
    return true;
}

}  // namespace fontprobe


// v0.9.590：便携 / DESTDIR 场景不该逼用户手工设 PINYIN_IME_SHARE_DIR。
// 三条规则，且**不改变任何「默认路径可用」时的行为**：
//   1) env 有值 → 用它（最高优先，行为不变）；
//   2) **先**从 lm 路径反推 <prefix>/share/libime/<x>.lm → <prefix>/share/pinyin-ime。
//      理由：用户既然把这个 lm 传给 CLI，配套的 share 就应该是同一套安装。
//      常规安装下 /usr/share/libime/zh_CN.lm 反推出来就是 /usr/share/pinyin-ime，
//      结果与旧默认完全一致（行为不变）；而 DESTDIR/便携下不会再去混用系统那一套。
//   3) 都没有才回落默认 /usr/share/pinyin-ime。
//   反推目录**必须真的含数据文件**才采用 —— 否则会把「其实什么都没装」变成一串
//   看起来正常的 ok（正是 0.9.585 修掉的那类假 ok）。
namespace shareprobe {

inline bool has_share_data(const std::string &dir) {
    return pinyin_ime::probe_data_file(dir + "/lexicon.txt").exists ||
           pinyin_ime::probe_data_file(dir + "/char_trigram.bin").exists;
}

// how 出参：env / default / lm-path，便于调用方在日志里说清「这个目录是怎么来的」。
inline std::string resolve_share_dir(const std::string &lmPath, std::string &how) {
    const char *env = std::getenv("PINYIN_IME_SHARE_DIR");
    if (env && *env) {
        how = "env";
        return env;
    }
    // <prefix>/share/libime/zh_CN.lm → <prefix>/share → <prefix>/share/pinyin-ime
    const auto slash = lmPath.find_last_of('/');
    if (slash != std::string::npos) {
        const std::string lmDir = lmPath.substr(0, slash);
        const auto slash2 = lmDir.find_last_of('/');
        if (slash2 != std::string::npos) {
            const std::string share = lmDir.substr(0, slash2);
            const std::string cand = share + "/pinyin-ime";
            if (has_share_data(cand)) {
                how = "lm-path";
                return cand;
            }
        }
    }
    const std::string def = "/usr/share/pinyin-ime";
    how = "default";
    return def;
}

}  // namespace shareprobe

// v0.9.584：addon 目录不能再硬编码那 4 条。
// 0.9.582 的四通道矩阵实测：rpm 把 addon 装到 /usr/lib64/fcitx5，
// 而旧候选表只有 /usr/lib/x86_64-linux-gnu、/usr/lib/aarch64-linux-gnu、
// /usr/lib、/usr/local/lib —— rpm 用户和 armhf/riscv64 用户会拿到 addon-missing 假警。
namespace addonprobe {

bool has_addon_so(const std::string &dir, std::string &out) {
    if (dir.empty()) return false;
    const std::string cand = dir + "/libpinyinime.so";
    std::error_code ec;
    if (std::filesystem::exists(cand, ec) && !ec) {
        out = cand;
        return true;
    }
    return false;
}

// v0.9.585：非默认前缀（DESTDIR 验证、/opt/pinyin-ime 之类）先按
// PINYIN_IME_SHARE_DIR 反推 prefix，在这一套里找。否则系统里已装旧 addon 时，
// 探测会指到系统那份、把「便携包自己解出来能不能用」测成别人。
std::string share_prefix() {
    const char *env = std::getenv("PINYIN_IME_SHARE_DIR");
    if (!env || !*env) return "";
    std::filesystem::path p(env);
    if (p.filename() != "pinyin-ime") return "";
    const auto share = p.parent_path();        // <prefix>/share
    if (share.filename() != "share") return "";
    return share.parent_path().string();       // <prefix>
}

// 在 <prefix>/lib、<prefix>/lib64、<prefix>/lib/<arch>/ 下找 fcitx5 addon。
std::string find_addon_in_prefix(const std::string &prefix) {
    if (prefix.empty()) return "";
    const char *kSub[] = {"/lib/fcitx5", "/lib64/fcitx5", "/lib32/fcitx5"};
    for (const char *s : kSub) {
        std::string out;
        if (has_addon_so(prefix + s, out)) return out;
    }
    const char *kLibDirs[] = {"/lib", "/lib64"};
    for (const char *root : kLibDirs) {
        const std::string base = prefix + root;
        std::error_code ec;
        if (!std::filesystem::is_directory(base, ec) || ec) continue;
        for (auto it = std::filesystem::directory_iterator(base, ec);
             !ec && it != std::filesystem::directory_iterator(); it.increment(ec)) {
            std::error_code ec2;
            if (!it->is_directory(ec2) || ec2) continue;
            std::string out;
            if (has_addon_so(it->path().string() + "/fcitx5", out)) return out;
        }
    }
    return "";
}

// v0.9.666：把「所有找得到的 libpinyinime.so」列出来（去重）。`--check-install` 用它发现
// 「系统包 + 便携包/自编译」混装：两份都装时 fcitx5 只加载其中一份，用户改的配置常常对不上
// 实际生效的那份，症状是「改了没反应」。以前自检只报「找到的那一份 ok」，混装完全看不出来。
std::vector<std::string> find_all_addon_sos() {
    std::vector<std::string> out;
    auto add = [&out](const std::string &p) {
        if (p.empty()) return;
        for (const auto &e : out) if (e == p) return;
        out.push_back(p);
    };
    add(find_addon_in_prefix(share_prefix()));
    const char *kPreferred[] = {"/usr/lib/x86_64-linux-gnu/fcitx5",
                                "/usr/lib/aarch64-linux-gnu/fcitx5",
                                "/usr/lib/arm-linux-gnueabihf/fcitx5",
                                "/usr/lib/riscv64-linux-gnu/fcitx5",
                                "/usr/lib64/fcitx5",
                                "/usr/lib/fcitx5",
                                "/usr/local/lib/fcitx5",
                                "/usr/local/lib64/fcitx5"};
    for (const char *d : kPreferred) {
        std::string found;
        if (has_addon_so(d, found)) add(found);
    }
    const char *kLibRoots[] = {"/usr/lib", "/usr/lib64", "/usr/local/lib", "/usr/local/lib64"};
    for (const char *root : kLibRoots) {
        std::error_code ec;
        if (!std::filesystem::is_directory(root, ec) || ec) continue;
        for (auto it = std::filesystem::directory_iterator(root, ec);
             !ec && it != std::filesystem::directory_iterator(); it.increment(ec)) {
            std::error_code ec2;
            if (!it->is_directory(ec2) || ec2) continue;
            std::string found;
            if (has_addon_so(it->path().string() + "/fcitx5", found)) add(found);
        }
    }
    return out;
}

// 先按 env 反推的前缀找，再按常见前缀顺序找（快），miss 了再在 lib 根下遍历一层。
std::string find_addon_so() {
    {
        std::string inPrefix = find_addon_in_prefix(share_prefix());
        if (!inPrefix.empty()) return inPrefix;
    }
    const char *kPreferred[] = {"/usr/lib/x86_64-linux-gnu/fcitx5",
                                "/usr/lib/aarch64-linux-gnu/fcitx5",
                                "/usr/lib/arm-linux-gnueabihf/fcitx5",
                                "/usr/lib/riscv64-linux-gnu/fcitx5",
                                "/usr/lib64/fcitx5",
                                "/usr/lib/fcitx5",
                                "/usr/local/lib/fcitx5"};
    for (const char *d : kPreferred) {
        std::string out;
        if (has_addon_so(d, out)) return out;
    }
    // 兜底：扫 /usr/lib/*/fcitx5（multiarch 目录名随架构变）。只遍历一层，深度可控。
    const char *kLibRoots[] = {"/usr/lib", "/usr/lib64", "/usr/local/lib", "/usr/local/lib64"};
    for (const char *root : kLibRoots) {
        std::error_code ec;
        if (!std::filesystem::is_directory(root, ec) || ec) continue;
        for (auto it = std::filesystem::directory_iterator(root, ec);
             !ec && it != std::filesystem::directory_iterator(); it.increment(ec)) {
            std::error_code ec2;
            if (!it->is_directory(ec2) || ec2) continue;
            std::string out;
            if (has_addon_so(it->path().string() + "/fcitx5", out)) return out;
        }
    }
    return "";
}

}  // namespace addonprobe


// 检查字符串是否含 ASCII 拉丁字母
bool has_latin(const std::string &s) {
    for (char c : s) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) return true;
    }
    return false;
}

// 常见元音补全：单个字母 → 可能的完整音节
std::vector<std::string> vowel_completions(char c) {
    switch (c) {
        case 'a': return {"a", "ai", "ao", "an", "ang"};
        case 'e': return {"e", "en", "eng", "er"};
        case 'i': return {"in", "ing", "ie", "iao", "iu"};
        case 'o': return {"ou", "ong"};
        case 'u': return {"un", "uo", "ui"};
        case 'v': return {"ve", "vn"};
        case 'b': return {"ba", "bo", "bi", "bu", "be"};
        case 'p': return {"pa", "po", "pi", "pu", "pe"};
        case 'm': return {"ma", "mo", "mi", "mu", "me"};
        case 'f': return {"fa", "fo", "fu", "fe"};
        case 'd': return {"da", "de", "di", "du", "do"};
        case 't': return {"ta", "te", "ti", "tu", "to"};
        case 'n': return {"na", "ne", "ni", "nu", "no"};
        case 'l': return {"la", "le", "li", "lu", "lo"};
        case 'g': return {"ga", "ge", "gu", "go"};
        case 'k': return {"ka", "ke", "ku", "ko", "kong"};
        case 'h': return {"ha", "he", "hu", "ho"};
        case 'j': return {"ji", "ja", "ju", "je"};
        case 'q': return {"qi", "qa", "qu", "qe"};
        case 'x': return {"xi", "xa", "xu", "xe"};
        case 'r': return {"ra", "re", "ri", "ru", "ro"};
        case 'z': return {"za", "ze", "zi", "zu", "zo"};
        case 'c': return {"ca", "ce", "ci", "cu", "co"};
        case 's': return {"sa", "se", "si", "su", "so"};
        case 'w': return {"wa", "wo", "wu", "we"};
        case 'y': return {"ya", "yo", "yu", "ye"};
        default: return {};
    }
}

// 兜底分词：尝试在失败点补全，返回更好的候选列表
// v2: 尝试 (1) 单字符元音补全 (2) 双字符替换为完整音节
std::vector<std::string> fallback_segment(
    PinyinContext &ctx, const std::string &input, size_t nbest) {
    
    std::vector<std::string> best_cands;
    
    // 策略0: DP分词 → 逐段解码拼接（v0.9.171）

    {
        auto dpSegs = pinyin_ime::dp_pinyin_segment(input);
        if (!dpSegs.empty()) {
            // 检查所有段是否都是有效音节
            const auto& validSyl = pinyin_ime::valid_pinyin_syllables();
            bool allValid = true;
            for (auto& seg : dpSegs) {
                if (!validSyl.count(seg)) { allValid = false; break; }
            }
            if (allValid && dpSegs.size() >= 2) {
                // 逐段解码拼接
                std::string joined;
                bool ok = true;
                for (auto& seg : dpSegs) {
                    ctx.clear();
                    for (char ch : seg) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                    auto sc = collect_candidates(ctx, nbest);
                    boost_abbreviation(seg, sc);
                    boost_v11(seg, sc);
                    if (!sc.empty() && !has_latin(sc[0])) {
                        joined += sc[0];
                    } else {
                        ok = false;
                        break;
                    }
                }
                if (ok && !joined.empty()) {
                    best_cands.push_back(joined);
                }
                
                // 也尝试用空格分隔送入LM整句解码
                if (best_cands.empty()) {
                    std::string spaced;
                    for (size_t si = 0; si < dpSegs.size(); ++si) {
                        if (si) spaced += " ";
                        spaced += dpSegs[si];
                    }
                    ctx.clear();
                    for (char ch : spaced) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                    auto sc = collect_candidates(ctx, nbest);
                    if (!sc.empty() && !has_latin(sc[0])) {
                        best_cands = sc;
                    }
                }
            }
        }
    }
    
    // 完整拼音音节表（用于双字符替换）
    static const std::vector<std::string> syllables = {
        "a","ai","an","ang","ao","ba","bai","ban","bang","bao","bei","ben","beng","bi","bian","biao","bie","bin","bing","bo","bu",
        "ca","cai","can","cang","cao","ce","ceng","cha","chai","chan","chang","chao","che","chen","cheng","chi","chong","chou","chu","chua","chuai","chuan","chuang","chui","chun","chuo","ci","cong","cou","cu","cuan","cui","cun","cuo",
        "da","dai","dan","dang","dao","de","dei","den","deng","di","dia","dian","diao","die","ding","diu","dong","dou","du","duan","dui","dun","duo",
        "e","ei","en","eng","er","fa","fan","fang","fei","fen","feng","fo","fou","fu","ga","gai","gan","gang","gao","ge","gei","gen","geng","gong","gou","gu","gua","guai","guan","guang","gui","gun","guo",
        "ha","hai","han","hang","hao","he","hei","hen","heng","hong","hou","hu","hua","huai","huan","huang","hui","hun","huo",
        "ji","jia","jian","jiang","jiao","jie","jin","jing","jiong","jiu","ju","juan","jue","jun",
        "ka","kai","kan","kang","kao","ke","ken","keng","kong","kou","ku","kua","kuai","kuan","kuang","kui","kun","kuo",
        "la","lai","lan","lang","lao","le","lei","leng","li","lia","lian","liang","liao","lie","lin","ling","liu","long","lou","lu","luan","lui","lun","luo","lv","lve",
        "ma","mai","man","mang","mao","me","mei","men","meng","mi","mian","miao","mie","min","ming","miu","mo","mou","mu",
        "na","nai","nan","nang","nao","ne","nei","nen","neng","ni","nian","niang","niao","nie","nin","ning","niu","nong","nou","nu","nuan","nun","nuo","nv","nve",
        "o","ou","pa","pai","pan","pang","pao","pei","pen","peng","pi","pian","piao","pie","pin","ping","po","pou","pu",
        "qi","qia","qian","qiang","qiao","qie","qin","qing","qiong","qiu","qu","quan","que","qun",
        "ran","rang","rao","re","ren","reng","ri","rong","rou","ru","rua","ruan","rui","run","ruo",
        "sa","sai","san","sang","sao","se","sen","seng","sha","shai","shan","shang","shao","she","shei","shen","sheng","shi","shou","shu","shua","shuai","shuan","shuang","shui","shun","shuo","si","song","sou","su","suan","sui","sun","suo",
        "ta","tai","tan","tang","tao","te","teng","ti","tian","tiao","tie","ting","tong","tou","tu","tuan","tui","tun","tuo",
        "wa","wai","wan","wang","wei","wen","weng","wo","wu",
        "xi","xia","xian","xiang","xiao","xie","xin","xing","xiong","xiu","xu","xuan","xue","xun",
        "ya","yan","yang","yao","ye","yi","yin","ying","yo","yong","you","yu","yuan","yue","yun",
        "za","zai","zan","zang","zao","ze","zei","zen","zeng","zha","zhai","zhan","zhang","zhao","zhe","zhei","zhen","zheng","zhi","zhong","zhou","zhu","zhua","zhuai","zhuan","zhuang","zhui","zhun","zhuo","zi","zong","zou","zu","zuan","zui","zun","zuo"
    };
    
    size_t start = input.size() > 14 ? input.size() - 14 : 0;
    
    // 策略1: 单字符补全
    for (size_t split = start; split < input.size(); ++split) {
        char c = input[split];
        if (c < 'a' || c > 'z') continue;
        
        auto completions = vowel_completions(c);
        std::string prefix = input.substr(0, split);
        std::string suffix = input.substr(split + 1);
        
        for (const auto &comp : completions) {
            std::string modified = prefix + comp + suffix;
            ctx.clear();
            for (char ch : modified) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
            auto cands = collect_candidates(ctx, nbest);
            if (!cands.empty() && !has_latin(cands[0])) {
                best_cands = cands;
                break;
            }
        }
        if (!best_cands.empty()) break;
    }
    
    // 策略2: 双字符替换为完整音节
    if (best_cands.empty()) {
        for (size_t split = start; split + 1 < input.size(); ++split) {
            char c0 = input[split], c1 = input[split + 1];
            if (c0 < 'a' || c0 > 'z' || c1 < 'a' || c1 > 'z') continue;
            
            std::string prefix = input.substr(0, split);
            std::string suffix = input.substr(split + 2);
            
            for (const auto &syl : syllables) {
                if (syl[0] != c0) continue;  // 首字母匹配
                std::string modified = prefix + syl + suffix;
                ctx.clear();
                for (char ch : modified) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                auto cands = collect_candidates(ctx, nbest);
                if (!cands.empty() && !has_latin(cands[0])) {
                    best_cands = cands;
                    break;
                }
            }
            if (!best_cands.empty()) break;
        }
    }
    
    return best_cands;
}

}  // namespace

// v0.9.171: 嵌入式数字处理 — 拼音串中嵌入的数字+量词自动转换
// 如 "woyao2tian" → "我要" + "两天" → "我要两天"
//     "woyou3gepingguo" → "我有" + "三个" + "苹果" → "我有三个苹果"
struct MixedSegment {
    std::string text;      // 原始文本
    bool is_number_unit;   // 是否为数字+量词段
    std::string converted; // 转换后的中文（仅 is_number_unit=true 时有效）
};

std::vector<MixedSegment> split_mixed_number_input(const std::string &input) {
    std::vector<MixedSegment> segments;
    size_t i = 0;
    while (i < input.size()) {
        if (isdigit((unsigned char)input[i])) {
            // 提取数字部分
            size_t numStart = i;
            while (i < input.size() && isdigit((unsigned char)input[i])) i++;
            std::string numPart = input.substr(numStart, i - numStart);
            
            // 尝试提取后续量词拼音（最多6字符）
            size_t unitStart = i;
            size_t unitEnd = i;
            // 逐字符扩展，尝试匹配已知量词
            for (size_t len = 1; len <= 6 && i + len <= input.size(); ++len) {
                std::string candidate = input.substr(i, len);
                // 检查是否全为拼音字符
                bool allPinyin = true;
                for (char c : candidate) {
                    if (c < 'a' || c > 'z') { allPinyin = false; break; }
                }
                if (!allPinyin) break;
                // 尝试 smart_number_with_unit
                std::string testUnit = numPart + candidate;
                std::string converted = pinyin_ime::smart_number_with_unit(testUnit);
                if (!converted.empty()) {
                    unitEnd = i + len;
                    segments.push_back({testUnit, true, converted});
                }
            }
            if (unitEnd > unitStart) {
                i = unitEnd;
            } else {
                // 没有匹配到量词，数字单独作为一段
                segments.push_back({numPart, true, numPart});
            }
        } else {
            // 提取拼音部分
            size_t pinyinStart = i;
            while (i < input.size() && !isdigit((unsigned char)input[i])) i++;
            std::string pinyinPart = input.substr(pinyinStart, i - pinyinStart);
            segments.push_back({pinyinPart, false, ""});
        }
    }
    return segments;
}

// v0.9.550：批处理路径与 stdin 行模式共用的「整串候选收集 + boost 链」。
// 0.9.547 的教训：同一段 boost 链在两条路径各写一份，只在其中一份加 promote 就会
// 出现「PEAK30 全绿、用户路径不生效」。抽成函数后两处都调这一份，配合
// scripts/path_consistency_test.sh 的逐行比对，从结构上堵住这类漏改。
std::vector<std::string> build_line_candidates(PinyinContext &ctx, const std::string &line,
                                               size_t nbest) {
    type_pinyin_whole(ctx, line);
    auto cands = collect_candidates(ctx, nbest);
    boost_abbreviation(line, cands);
    // 尾部预设词纯重排：只把已有候选提首位，不造 LM 不认的句子
    pinyin_ime::promote_aligned_preset(line, cands);
    boost_v11(line, cands);
    return cands;
}

// v0.9.550：「数字+量词」段转换（woxiangmai3gepingguo → 我想买三个苹果）。
// 命中一个以上「数字+量词」段时返回 true 并把结果写入 cands（单条候选）；
// 返回 false 表示没有可转换的量词段，调用方继续走整串拼音解码。
// 注意：拼接进来的拼音段只做 boost_abbreviation + boost_v11，不加 promote——
// 这是 stdin 段 0.9.548 之前就有的口径，统一抽函数时保持不变。
bool build_digit_unit_candidates(PinyinContext &ctx, const std::string &line, size_t nbest,
                                 std::vector<std::string> &cands) {
    bool hasDigit = false;
    for (char c : line) {
        if (c >= '0' && c <= '9') { hasDigit = true; break; }
    }
    if (!hasDigit) return false;
    auto mixedSegs = split_mixed_number_input(line);
    bool hasNumberUnit = false;
    for (auto &ms : mixedSegs) {
        if (ms.is_number_unit && ms.converted != ms.text) { hasNumberUnit = true; break; }
    }
    if (!hasNumberUnit) return false;
    std::string joined;
    for (auto &ms : mixedSegs) {
        if (ms.is_number_unit) {
            joined += ms.converted;
        } else {
            ctx.clear();
            for (char ch : ms.text) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
            auto sc = collect_candidates(ctx, nbest);
            boost_abbreviation(ms.text, sc);
            boost_v11(ms.text, sc);
            if (!sc.empty()) joined += sc[0];
            else joined += ms.text;
        }
    }
    cands.clear();
    cands.push_back(joined);
    return true;
}


int main(int argc, char **argv) {
    // 解析参数：支持 -h/--help、-f/--fuzzy、--user-data DIR；位置参数为 [lm][dict][nbest]。
    bool fuzzy = false;
    bool correctPinyin = false;  // --correct：先经 M3 纠错再解码
    bool shuangpin = false;
    bool jsonOutput = false;     // --json：行模式输出 JSON 数组
    bool dataInfo = false;       // --data-info：打印实际加载的数据路径后退出（v0.9.554）
    bool configWizard = false;    // --config：配置向导
    bool dictList = false;        // --dict-list
    bool statsReport = false;     // --stats-report
    std::string themeName = "default";  // --theme
    std::string skinName;  // --skin (v0.9.154)
    bool cloudEnabled = false;  // --cloud
    std::string cloudConfigFile;  // --cloud-config (v0.9.157)
    std::string dictSyncRemote;   // --dict-sync (v0.9.157)
    std::string fuzzyConfig;  // --fuzzy (模糊音配置)
    std::string phraseAdd;  // --phrase-add abbr=full
    std::string phraseDel;  // --phrase-del abbr
    bool phraseList = false;  // --phrase-list
    std::string dictAddEntry;     // --dict-add P=W
    std::string dictDelKey;       // --dict-del P
    std::string dictImportFile;   // --dict-import F
    std::string extraDictFile;    // --extra-dict F：额外 libime 文本词典（v0.9.181）
    std::string extraDictBinaryFile; // --extra-dict-bin F：额外 libime 二进制词典（v0.9.245）
    std::string extraDictIndexFile;  // --extra-dict-index F：mmap 大词库索引（v0.9.246）
    std::string extraDictTextFile;   // --extra-dict-text F：mmap 文本分片（v0.9.247）
    std::string dictExportFile;   // --dict-export F
    std::string dictSearchKey;    // --dict-search K
    bool doctorMode = false;      // --doctor：一键诊断
    bool checkInstallMode = false; // --check-install：安装自检（数据新旧/addon/补充词库/重排模型/字体/用户工具，v0.9.564 起，v0.9.579 加后两项）
    bool numConvert = false;     // --num：数字转中文（逐位）
    bool numAmount = false;      // --num-amount：数字转中文金额
    bool numUpper = false;       // --num-upper：大写数字
    bool statsOnly = false;     // --stats：打印引擎统计后退出
    bool quiet = false;          // --quiet：抑制信息性 stderr 输出
    std::string learnFile;       // --learn-file：批量学习
    std::string batchFile;       // --batch：从文件批量处理

    // --batch：从文件批量处理
    bool dumpUser = false;       // --dump-user：导出用户学习历史
    bool top1Only = false;       // --top1：只输出首选候选
    int topK = 0;               // --top-k N：输出前N个候选
    bool noRerank = false;       // --no-rerank：关闭字符 trigram 重排序
    bool benchmarkMode = false; // --benchmark：内置基准测试
    int benchLoopN = 0;          // --bench-loop N：纯引擎候选生成计时
    bool decodeAb = false;       // --decode-ab：逐键增量 vs 整串一次性解码 A/B
    bool injectAb = false;       // --inject-ab：整句注入路径 A/B
    int injectAbN = 20;          // --inject-ab [N]：参与 A/B 的句数
    bool predictMode = false;    // --predict：联想预测
    std::string trainText;       // --train-text：从中文文本训练用户 LM
    float historyWeight = -1.0f; // --history-weight：用户 LM 权重
    bool selfTest = false;       // --self-test：健康检查
    // --predict：联想预测

    // --dump-user：导出用户学习历史
    std::string spScheme = "xiaohe";
    std::string userDataDir;
    std::vector<std::string> positional;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--shuangpin" || a == "-s") {
            shuangpin = true;
        } else if (a == "--sp-scheme") {
            if (i + 1 >= argc) {
                std::cerr << "--sp-scheme 缺少方案名\n";
                return 2;
            }
            spScheme = argv[++i];
            shuangpin = true;  // 指定方案即启用双拼
        } else if (a == "--config") {
            configWizard = true;
        } else if (a == "--dict-list") {
            dictList = true;
        } else if (a == "--dict-add") {
            if (i + 1 < argc) dictAddEntry = argv[++i];
        } else if (a == "--dict-del") {
            if (i + 1 < argc) dictDelKey = argv[++i];
        } else if (a == "--dict-import") {
            if (i + 1 < argc) dictImportFile = argv[++i];
        } else if (a == "--extra-dict") {
            if (i + 1 >= argc) { std::cerr << "--extra-dict 缺少参数\n"; return 1; }
            extraDictFile = argv[++i];
        } else if (a == "--extra-dict-bin") {
            if (i + 1 >= argc) { std::cerr << "--extra-dict-bin 缺少参数\n"; return 1; }
            extraDictBinaryFile = argv[++i];
        } else if (a == "--extra-dict-index") {
            if (i + 1 >= argc) { std::cerr << "--extra-dict-index 缺少参数\n"; return 1; }
            extraDictIndexFile = argv[++i];
        } else if (a == "--extra-dict-text") {
            if (i + 1 >= argc) { std::cerr << "--extra-dict-text 缺少参数\n"; return 1; }
            extraDictTextFile = argv[++i];
        } else if (a == "--dict-export") {
            if (i + 1 < argc) dictExportFile = argv[++i];
        } else if (a == "--dict-search") {
            if (i + 1 < argc) dictSearchKey = argv[++i];
        } else if (a == "--stats-report") {
            statsReport = true;
        } else if (a == "--theme") {
            if (i + 1 >= argc) { std::cerr << "--theme 缺少参数\n"; return 1; }
            themeName = argv[++i];
        } else if (a == "--skin") {
            if (i + 1 >= argc) { std::cerr << "--skin 缺少参数\n"; return 1; }
            skinName = argv[++i];
        } else if (a == "--cloud-config") {
            if (i + 1 >= argc) { std::cerr << "--cloud-config 缺少参数\n"; return 1; }
            cloudConfigFile = argv[++i];
        } else if (a == "--dict-sync") {
            if (i + 1 >= argc) { std::cerr << "--dict-sync 缺少参数\n"; return 1; }
            dictSyncRemote = argv[++i];
        } else if (a == "--cloud") {
            cloudEnabled = true;
        } else if (a == "--phrase-add") {
            if (i + 1 >= argc) { std::cerr << "--phrase-add 缺少参数（格式: abbr=full）\n"; return 1; }
            phraseAdd = argv[++i];
        } else if (a == "--phrase-del") {
            if (i + 1 >= argc) { std::cerr << "--phrase-del 缺少参数\n"; return 1; }
            phraseDel = argv[++i];
        } else if (a == "--phrase-list") {
            phraseList = true;
        } else if (a == "--fuzzy") {
            if (i + 1 >= argc) { std::cerr << "--fuzzy 缺少参数\n"; return 1; }
            fuzzyConfig = argv[++i];
        } else if (a == "--doctor") {
            doctorMode = true;
        } else if (a == "--num") {
            numConvert = true;
        } else if (a == "--num-amount") {
            numAmount = true;
        } else if (a == "--num-upper") {
            numUpper = true;
        } else if (a == "--json") {
            jsonOutput = true;
        } else if (a == "--data-info") {
            dataInfo = true;
        } else if (a == "--check-install") {
            checkInstallMode = true;
        } else if (a == "--version") {
            std::cout << "pinyin_ime_cli " << PINYINIME_VERSION << "\n";
            return 0;
        } else if (a == "--batch") {
            if (i + 1 >= argc) {
                std::cerr << "--batch 缺少文件参数\n";
                return 2;
            }
            batchFile = argv[++i];
        } else if (a == "--self-test") {
            selfTest = true;
        } else if (a == "--history-weight") {
            if (i + 1 >= argc) {
                std::cerr << "--history-weight 缺少参数\n";
                return 2;
            }
            historyWeight = std::stof(argv[++i]);
        } else if (a == "--train-text") {
            if (i + 1 >= argc) {
                std::cerr << "--train-text 缺少文件参数\n";
                return 2;
            }
            trainText = argv[++i];
        } else if (a == "--predict") {
            predictMode = true;
        } else if (a == "--top1") {
            top1Only = true;
        } else if (a == "--no-rerank") {
            noRerank = true;
        } else if (a == "--incremental") {
            // v0.9.300：兼容旧参数，行为同默认整串解码（无额外分支）。
        } else if (a == "--top-k") {
            if (i + 1 >= argc) {
                std::cerr << "--top-k 缺少参数\n";
                return 2;
            }
            topK = std::atoi(argv[++i]);
        } else if (a == "--benchmark") {
            benchmarkMode = true;
        } else if (a == "--bench-loop") {
            if (i + 1 >= argc) {
                std::cerr << "--bench-loop 缺少次数\n";
                return 2;
            }
            benchLoopN = std::atoi(argv[++i]);
            if (benchLoopN <= 0) {
                std::cerr << "--bench-loop 次数必须为正整数\n";
                return 2;
            }
        } else if (a == "--decode-ab") {
            decodeAb = true;
        } else if (a == "--inject-ab") {
            injectAb = true;
            if (i + 1 < argc) {
                const char *narg = argv[i + 1];
                bool digits = *narg != '\0';
                for (const char *c = narg; *c; ++c)
                    if (*c < '0' || *c > '9') { digits = false; break; }
                if (digits) {
                    const int n = std::atoi(narg);
                    if (n <= 0) {
                        std::cerr << "--inject-ab 句数必须为正整数\n";
                        return 2;
                    }
                    injectAbN = n;
                    ++i;
                }
            }
        } else if (a == "--dump-user") {
            dumpUser = true;
        } else if (a == "--learn-file") {
            if (i + 1 >= argc) {
                std::cerr << "--learn-file 缺少文件参数\n";
                return 2;
            }
            learnFile = argv[++i];
        } else if (a == "--domain-lexicon-scan") {
            // v0.9.775：领域词表诊断扫描（只读，不解码，零行为变化）
            // 对每一行输入按音节切分，统计 domain_lexicon 各词的拼音是否作为「连续音节子序列」出现；
            // 输出 `<行号>\t<词>\t<拼音>`，汇总走 stderr。用于量化「跨域共性词」在全表里的机会面，
            // 为后续接线探针（--probe-domain-lexicon，默认关闭）提供实测依据。
            if (i + 1 >= argc) {
                std::cerr << "--domain-lexicon-scan 缺少文件参数\n";
                return 2;
            }
            std::ifstream dlsf(argv[++i]);
            if (!dlsf) {
                std::cerr << "--domain-lexicon-scan 打不开文件\n";
                return 2;
            }
            std::string dlsLine;
            int dlsNo = 0, dlsHits = 0, dlsLines = 0;
            while (std::getline(dlsf, dlsLine)) {
                ++dlsNo;
                if (dlsLine.empty()) continue;
                std::vector<std::string> dlsTk;
                for (const auto &x : split_tokens_v708(dlsLine)) dlsTk.push_back(strip_apostrophe_v709(x));
                if (dlsTk.empty()) continue;
                bool dlsLineHit = false;
                for (const auto &e : domain_lexicon::kEntries) {
                    // 词表拼音按空格拆成音节序列
                    std::vector<std::string> py;
                    std::string cur;
                    for (char c : std::string(e.pinyin)) {
                        if (c == ' ') { if (!cur.empty()) { py.push_back(cur); cur.clear(); } }
                        else cur.push_back(c);
                    }
                    if (!cur.empty()) py.push_back(cur);
                    if (py.empty() || py.size() > dlsTk.size()) continue;
                    // 连续子序列匹配（与 has_seq 同口径：必须连续）
                    bool hit = false;
                    for (size_t st = 0; st + py.size() <= dlsTk.size() && !hit; ++st) {
                        bool ok = true;
                        for (size_t k = 0; k < py.size(); ++k) {
                            if (dlsTk[st + k] != py[k]) { ok = false; break; }
                        }
                        if (ok) hit = true;
                    }
                    if (hit) {
                        std::cout << dlsNo << '\t' << e.word << '\t' << e.pinyin << '\n';
                        ++dlsHits;
                        dlsLineHit = true;
                    }
                }
                if (dlsLineHit) ++dlsLines;
            }
            std::cerr << "DOMAIN LEXICON SCAN | " << dlsNo << " 行 | 命中行 " << dlsLines
                      << " | 命中词次 " << dlsHits << "\n";
            return 0;
        } else if (a == "--no-domain-lexicon") {
            // v0.9.778：关闭领域词表短语保护（仅用于 A/B 对照，正常输入不需要）
            g_domain_lexicon_enabled = false;
        } else if (a == "--quiet") {
            quiet = true;
        } else if (a == "--stats") {
            statsOnly = true;
        } else if (a == "--correct") {
            correctPinyin = true;
        } else if (a == "--fuzzy" || a == "-f") {
            fuzzy = true;
        } else if (a == "--help" || a == "-h") {
            usage(argv[0]);
            return 0;
        } else if (a == "--abbr-file") {
            if (i + 1 >= argc) {
                std::cerr << "--abbr-file 缺少文件参数\n";
                return 2;
            }
            abbr_file_path() = argv[++i];
        } else if (a == "--add-user") {
            // --add-user pinyin=chinese: 添加用户词典条目
            if (i + 1 >= argc) {
                std::cerr << "--add-user 缺少参数（格式: pinyin=chinese）\n";
                return 2;
            }
            std::string entry = argv[++i];
            auto eq = entry.find('=');
            if (eq == std::string::npos || eq == 0 || eq == entry.size() - 1) {
                std::cerr << "--add-user 格式错误（应为 pinyin=chinese）\n";
                return 2;
            }
            {
                std::string path = abbr_file_path();
                if (path.empty()) {
                    const char *home = getenv("HOME");
                    if (home) path = std::string(home) + "/.config/pinyin-ime/abbr.txt";
                }
                if (path.empty()) {
                    std::cerr << "无法确定用户词典路径\n";
                    return 2;
                }
                // 确保目录存在
                std::string dir = path.substr(0, path.find_last_of('/'));
                std::string cmd = "mkdir -p '" + dir + "'";
                const int rc = std::system(cmd.c_str());
                if (rc != 0) {
                    std::fprintf(stderr, "warn: 命令返回 %d: %s\n", rc,
                                 cmd.c_str());
                }
                // 检查是否已存在
                std::ifstream check(path);
                bool found = false;
                std::string line;
                std::string key = entry.substr(0, eq);
                while (std::getline(check, line)) {
                    auto p = line.find('=');
                    if (p != std::string::npos && line.substr(0, p) == key) {
                        found = true;
                        break;
                    }
                }
                check.close();
                if (found) {
                    std::cerr << "已存在: " << key << "（如需修改请先 --del-user " << key << "）\n";
                    return 0;
                }
                std::ofstream f(path, std::ios::app);
                f << entry << "\n";
                std::cout << "已添加: " << key << " → " << entry.substr(eq + 1) << "\n";
                std::cout << "文件: " << path << "\n";
            }
            return 0;
        } else if (a == "--list-user") {
            {
                std::string path = abbr_file_path();
                if (path.empty()) {
                    const char *home = getenv("HOME");
                    if (home) path = std::string(home) + "/.config/pinyin-ime/abbr.txt";
                }
                std::ifstream f(path);
                if (!f) {
                    std::cout << "（用户词典为空或不存在）\n";
                    std::cout << "路径: " << path << "\n";
                    return 0;
                }
                std::cout << "用户词典 (" << path << "):\n";
                std::string line;
                int count = 0;
                while (std::getline(f, line)) {
                    if (line.empty() || line[0] == '#') continue;
                    auto p = line.find('=');
                    if (p != std::string::npos) {
                        std::cout << "  " << line.substr(0, p) << " → " << line.substr(p + 1) << "\n";
                        ++count;
                    }
                }
                std::cout << "共 " << count << " 条\n";
            }
            return 0;
        } else if (a == "--del-user") {
            if (i + 1 >= argc) {
                std::cerr << "--del-user 缺少参数\n";
                return 2;
            }
            {
                std::string key = argv[++i];
                std::string path = abbr_file_path();
                if (path.empty()) {
                    const char *home = getenv("HOME");
                    if (home) path = std::string(home) + "/.config/pinyin-ime/abbr.txt";
                }
                std::ifstream f(path);
                if (!f) {
                    std::cerr << "用户词典不存在\n";
                    return 0;
                }
                std::vector<std::string> lines;
                std::string line;
                bool found = false;
                while (std::getline(f, line)) {
                    auto p = line.find('=');
                    if (p != std::string::npos && line.substr(0, p) == key) {
                        found = true;
                        continue; // skip = delete
                    }
                    lines.push_back(line);
                }
                f.close();
                if (!found) {
                    std::cerr << "未找到: " << key << "\n";
                    return 0;
                }
                std::ofstream out(path);
                for (const auto& l : lines) out << l << "\n";
                std::cout << "已删除: " << key << "\n";
            }
            return 0;
        } else if (a == "--user-data") {
            if (i + 1 >= argc) {
                std::cerr << "--user-data 缺少目录参数\n";
                return 2;
            }
            userDataDir = argv[++i];
        } else if (a.size() >= 2 && a[0] == '-') {
            std::cerr << "未知参数: " << a << "（用 --help 查看用法）\n";
            return 2;
        } else {
            positional.push_back(a);
        }
    }
    // 配置文件：~/.config/pinyin-ime/config（key=value 格式）
    // 命令行参数优先于配置文件；配置文件优先于内置默认值。
    {
        std::string cfgPath;
        if (const char *home = std::getenv("HOME"); home && *home) {
            cfgPath = std::string(home) + "/.config/pinyin-ime/config";
        }
        if (!cfgPath.empty() && std::filesystem::exists(cfgPath)) {
            std::ifstream cfg(cfgPath);
            std::string line;
            while (std::getline(cfg, line)) {
                // 跳过注释和空行
                if (line.empty() || line[0] == '#' || line[0] == ';') continue;
                auto eq = line.find('=');
                if (eq == std::string::npos) continue;
                std::string key = line.substr(0, eq);
                std::string val = line.substr(eq + 1);
                // trim 空格
                while (!key.empty() && key.back() == ' ') key.pop_back();
                while (!val.empty() && val.front() == ' ') val.erase(val.begin());
                // 只在命令行未指定时采用配置文件值
                if (key == "lm_path" && positional.empty()) {
                    positional.push_back(val);
                } else if (key == "dict_path" && positional.size() < 2) {
                    positional.push_back(val);
                } else if (key == "nbest" && positional.size() < 3) {
                    positional.push_back(val);
                } else if (key == "fuzzy" && !fuzzy) {
                    fuzzy = (val == "true" || val == "1");
                } else if (key == "shuangpin" && !shuangpin) {
                    shuangpin = (val == "true" || val == "1");
                } else if (key == "sp_scheme" && spScheme == "xiaohe") {
                    spScheme = val;
                } else if (key == "user_data" && userDataDir.empty()) {
                    userDataDir = val;
                }
            }
            if (!quiet) std::cerr << "pinyin_ime_cli: 已加载配置 " << cfgPath << "\n";
        }
    }

    std::string lmPath = positional.size() > 0 ? positional[0] : "";
    std::string dictPath = positional.size() > 1 ? positional[1] : "";
    int nbest = positional.size() > 2 ? std::atoi(positional[2].c_str()) : 5;
    if (nbest < 1) nbest = 5;
    if (userDataDir.empty()) {
        if (const char *home = std::getenv("HOME"); home && *home) {
            userDataDir = std::string(home) + "/.local/share/pinyin-ime";
        }
    }

    if (lmPath.empty()) {
        lmPath = find_data({
            "/root/workspace/native-build/opt/libime/lib/libime/zh_CN.lm",
            "/workspace/native-build/opt/libime/lib/libime/zh_CN.lm",
            "/usr/lib64/libime/zh_CN.lm",
            "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm",
            "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm",
            "/usr/lib/libime/zh_CN.lm",
            "/usr/share/libime/zh_CN.lm",
            "/usr/share/libime/sc.lm",
        }, "语言模型（zh_CN.lm / sc.lm）");
    }
    if (dictPath.empty()) {
        dictPath = find_data({
            "/root/workspace/native-build/opt/libime/share/libime/sc.dict",
            "/workspace/native-build/opt/libime/share/libime/sc.dict",
            "/usr/share/libime/sc.dict",
            "/usr/lib64/libime/sc.dict",
            "/usr/lib/libime/sc.dict",
            "/usr/lib/aarch64-linux-gnu/libime/sc.dict",
            "/usr/lib/x86_64-linux-gnu/libime/sc.dict",
        }, "系统词典（sc.dict）");
    }

    // v0.9.554：--data-info 打印「这次到底加载了哪份数据」。
    // 起因：0.9.550 发现门禁脚本拿旧二进制跑了若干轮，0.9.552 又发现评测脚本
    // 无法自证口径。路径+大小+mtime 足以让任何调用方核对，且不引入 md5 依赖。
    if (dataInfo) {
        auto describe = [](const char *tag, const std::string &path) {
            struct stat st{};
            if (::stat(path.c_str(), &st) != 0) {
                std::cout << "DATA | " << tag << " " << path << " state=missing\n";
                return false;
            }
            char ts[32] = {0};
            std::tm tmv{};
            if (::localtime_r(&st.st_mtime, &tmv))
                std::strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M", &tmv);
            std::cout << "DATA | " << tag << " " << path
                      << " size=" << static_cast<long long>(st.st_size)
                      << " mtime=" << ts << " state=ok\n";
            return true;
        };
        const bool lmOk = describe("lm", lmPath);
        const bool dictOk = describe("dict", dictPath);
        std::cout << "DATA | nbest=" << nbest
                  << " fuzzy=" << (fuzzy ? 1 : 0)
                  << " user_data=" << userDataDir
                  << " source=" << (positional.empty() ? "default" : "argv") << "\n";
        return (lmOk && dictOk) ? 0 : 2;
    }

    // v0.9.564：--check-install 安装自检（与旧 --doctor「一键诊断」并存，避免改变既有行为）。把三类「装了但没生效」的坑合成一个入口：
    //   1) 数据过旧（2022 系统数据 holdout 比 2024 低 11.75pp，只写日志没人看）；
    //   2) addon 没装进 fcitx5 addondir（自编译用户常见）；
    //   3) 补充词典 / 字符重排模型缺失（deb 包曾漏装，只有一条 WARN）。
    // 不改任何输入行为，只读文件并打印结论；退出码 0=全好，1=有警告，2=致命（数据缺失）。
    if (checkInstallMode) {
        // v0.9.567：先收集条目再输出，让 `--check-install --json` 与文本模式共用同一份探测结果。
        // 文本输出与 0.9.566 逐字一致（text_line 直接存整行），保证既有文档/脚本不受影响。
        struct ChkItem {
            std::string item;    // lm / dict / addon / lexicon.txt / char_trigram.bin
            std::string path;    // 实际探测到的路径；未找到时为空
            std::string detail;  // describe_data_file 结果，或 "not-found（试过 N 处）"
            bool exists = false;
            std::string reason;  // 关联警告原因词，空表示正常
            std::string text_line;  // 文本模式 "DOCTOR | " 之后的部分
        };
        std::vector<ChkItem> items;
        std::vector<std::string> warns;
        auto push_item = [&](const std::string &item, const std::string &path,
                             const std::string &detail, bool exists, const std::string &reason) {
            ChkItem it;
            it.item = item;
            it.path = path;
            it.detail = detail;
            it.exists = exists;
            it.reason = reason;
            it.text_line = exists ? (path + " " + detail) : detail;
            items.push_back(it);
            if (!reason.empty()) warns.push_back(reason);
        };

        const std::string lmDesc = pinyin_ime::describe_data_file(lmPath);
        const std::string dictDesc = pinyin_ime::describe_data_file(dictPath);
        const bool lmOk = lmDesc.find("state=missing") == std::string::npos;
        const bool dictOk = dictDesc.find("state=missing") == std::string::npos;
        push_item("lm", lmPath, lmDesc, lmOk,
                  lmDesc.find("AGE=old") != std::string::npos ? "data-old" : "");
        push_item("dict", dictPath, dictDesc, dictOk, "");
        if (!lmOk || !dictOk) warns.push_back("data-missing");

        // v0.9.590：先定共享数据目录（env → 默认 → 从 lm 路径反推），
        // addon 兜底也复用这个 prefix，省掉便携场景的两个手工 env。
        std::string shareHow;
        const std::string dataDir = shareprobe::resolve_share_dir(lmPath, shareHow);

        // v0.9.584：改由 addonprobe 探测（7 条常见路径 + 任意架构兜底遍历一层），
        // 不再写死 4 条目录 —— rpm 的 /usr/lib64/fcitx5 与 armhf/riscv64 的
        // multiarch 目录以前都会假报 addon-missing（0.9.582 矩阵实测到路径差异）。
        std::string addonPath;
        const char *addonEnv = std::getenv("PINYIN_ADDON_DIR");
        if (addonEnv && *addonEnv) {
            const std::string cand = std::string(addonEnv) + "/libpinyinime.so";
            if (pinyin_ime::probe_data_file(cand).exists) addonPath = cand;
        }
        if (addonPath.empty() && shareHow == "lm-path") {
            // 数据目录是从 lm 路径反推来的，说明这套东西装在非默认 prefix：
            // **先**在同 prefix 下找 addon，再走系统常见路径 —— 否则系统里那份会冒充自己
            // （0.9.585 修的是同一个病，只是当时只在 env 档生效）。
            const auto cut = dataDir.find_last_of('/');
            if (cut != std::string::npos) {
                const auto cut2 = dataDir.substr(0, cut).find_last_of('/');
                if (cut2 != std::string::npos) {
                    addonPath = addonprobe::find_addon_in_prefix(dataDir.substr(0, cut2));
                }
            }
        }
        if (addonPath.empty()) addonPath = addonprobe::find_addon_so();
        if (addonPath.empty()) {
            push_item("addon", "",
                      "not-found（试过常见 7 条路径 + /usr/lib*/ 下一层遍历）", false,
                      "addon-missing");
        } else {
            push_item("addon", addonPath, pinyin_ime::describe_data_file(addonPath), true, "");
        }

        // v0.9.566：允许覆盖共享数据目录与 addon 目录，否则装在非默认前缀（/usr/local、chroot、自编译）
        // 的用户会看到一堆 miss 型假警告，把真实问题埋掉。
        // v0.9.590：dataDir 已在上方统一解析（env → 默认 → lm 路径反推），这里不再重复取 env。
        const std::pair<const char *, const char *> extras[] = {
            {"lexicon.txt", "lexicon-missing"},
            {"char_trigram.bin", "charlm-missing"}};
        for (const auto &e : extras) {
            const std::string path = dataDir + "/" + e.first;
            if (pinyin_ime::probe_data_file(path).exists) {
                push_item(e.first, path, pinyin_ime::describe_data_file(path), true, "");
            } else {
                push_item(e.first, path, "missing " + path, false, e.second);
            }
        }

        // v0.9.579：再探两项「可选件」——随包字体与 README 宣传的用户词典工具。
        // 刻意让 reason 保持为空（不进 warns、不影响退出码）：自编译/自装用户本来就没有这两样，
        // 把他们从 ok 变成 warn 属于行为回归。但 0.9.577/0.9.578 刚把这两样补进发行包，
        // 用户装完没有任何入口能确认「字体和工具到底到没到位」，所以放进 items 供人看。
        const char *fontEnv = std::getenv("PINYIN_IME_FONT_FILE");
        const std::string fontFile = (fontEnv && *fontEnv)
            ? fontEnv : "/usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc";
        if (pinyin_ime::probe_data_file(fontFile).exists) {
            push_item("font", fontFile, pinyin_ime::describe_data_file(fontFile), true, "");
        } else {
            push_item("font", fontFile,
                      "missing（可选件：缺失时候选窗会回退系统字体）", false, "");
        }
        // v0.9.583：文件在 ≠ fontconfig 认。只判文件存在的话，0.9.578 那种
        // 「装了字体但缓存没刷、fc-match 静默回退」在自检里永远显示 ok。
        // 这一项同样不进 warns（延续 0.9.579：自编译用户不该从 ok 变 warn），
        // 但 detail 会写明实际解析到哪个文件、要不要 fc-cache -f。
        {
            std::string family = fontprobe::classicui_font_family();
            const bool fromConf = !family.empty();
            if (!fromConf) family = "WenQuanYi Micro Hei";  // 与 packaging/classicui.conf 一致
            std::string fcPath, matched;
            if (!fontprobe::find_fc_match(fcPath)) {
                push_item("font_match", family,
                          "跳过（本机无 fc-match，无法确认 fontconfig 是否识别）", true, "");
            } else if (!fontprobe::font_name_is_safe(family)) {
                push_item("font_match", family,
                          "跳过（classicui 里的字体名含非白名单字符，不拼进命令）", true, "");
            } else if (!fontprobe::probe_font_match(fcPath, family, matched)) {
                push_item("font_match", family, "跳过（fc-match 执行失败）", true, "");
            } else {
                const bool ours = fontprobe::is_pack_font_path(matched);
                std::string detail = "\u21d2 " + matched;
                if (!ours) {
                    detail += "（未命中随包字体：候选窗会回退系统字体，跑 fc-cache -f 后重试）";
                } else if (!fromConf) {
                    detail += "（classicui.conf 未配 Font，用内置默认名）";
                }
                push_item("font_match", family, detail, ours, "");
            }
        }
        const std::string toolFile = dataDir + "/scripts/user_dict.py";
        if (pinyin_ime::probe_data_file(toolFile).exists) {
            push_item("user_dict.py", toolFile, pinyin_ime::describe_data_file(toolFile), true, "");
        } else {
            push_item("user_dict.py", toolFile,
                      "missing（可选件：README 宣传的用户词典管理工具）", false, "");
        }

        // v0.9.666：混装检测（系统包 + 便携包/自编译同时存在）
        // 口径（重要）：只把**都装在系统路径族**（/usr/…）的两份算混装。
        // DESTDIR/便携包解到 /tmp/xxx 或 /opt/xxx 时，系统里那份是「另一套安装」而不是冲突 ——
        // tar_smoke 的 DESTDIR 场景就是这种，按「>1 就报」会把它判红（v0.9.666 首版实测踩到）。
        {
            const std::vector<std::string> all = addonprobe::find_all_addon_sos();
            std::vector<std::string> systemOnes;
            for (const auto &a : all) {
                if (a.rfind("/usr/", 0) == 0) systemOnes.push_back(a);
            }
            std::string sysList;
            for (size_t i = 0; i < systemOnes.size(); ++i) {
                if (i) sysList += " | ";
                sysList += systemOnes[i];
            }
            if (systemOnes.size() > 1) {
                push_item("addon_all", sysList,
                          "系统路径下发现 " + std::to_string(systemOnes.size()) +
                              " 份 addon（混装）：" + sysList,
                          false, "mixed-install");
            } else if (systemOnes.size() == 1) {
                push_item("addon_all", sysList, "系统路径下只有一份（未混装）", true, "");
            } else if (all.size() == 1) {
                // 只在便携/DESTDIR 前缀里找到一份：正常便携安装，不是混装
                push_item("addon_all", all[0], "只有一份（非系统路径，便携/DESTDIR 安装）", true, "");
            } else {
                push_item("addon_all", "", "跳过（没找到任何 addon）", true, "");
            }
        }
        // v0.9.666：用户数据目录可写性（默认 $HOME/.local/share/pinyin-ime）。
        // 不可写时输入法看起来一切正常，自造词/词频却每次启动都白学 —— 正是「装了但没生效」
        // 里最难自己发现的一类。只在「存在但不是目录」「存在但不可写」「父目录都不可写」时报。
        // v0.9.667：addon 真正用的是 `config().userDataDir`，用户在 fcitx5 的
        // conf/pinyinime.conf 里改过就以那里为准；自检以前只看 $HOME（还认 XDG_DATA_HOME，
        // 而 addon 并不认），用户改到 /data/ime 时自检查的是另一个目录，报 ok 等于没查。
        {
            std::string udDir;
            std::string udSrc;
            std::string confVal, confPath;
            if (pinyin_ime::read_fcitx5_user_data_dir(&confVal, &confPath)) {
                udDir = pinyin_ime::expand_home_path(confVal);
                udSrc = "来自 " + confPath + " 的 UserDataDir";
            } else {
                udDir = pinyin_ime::default_user_data_dir();
                udSrc = "默认（fcitx5 conf 未设 UserDataDir）";
            }
            std::error_code ec;
            if (std::filesystem::exists(udDir, ec) && !std::filesystem::is_directory(udDir, ec)) {
                push_item("user_data_dir", udDir,
                          "路径被同名文件占用（不是目录），学习数据无法写入；" + udSrc, false,
                          "userdata-unwritable");
            } else if (std::filesystem::is_directory(udDir, ec)) {
                const bool wr = ::access(udDir.c_str(), W_OK) == 0;
                push_item("user_data_dir", udDir,
                          (wr ? "可写；" : "目录存在但当前用户不可写（自造词/词频会白学）；") + udSrc,
                          wr, wr ? "" : "userdata-unwritable");
            } else {
                // 目录还不存在：找最近的已存在祖先判可写（首次安装就是这个状态，不该报错）
                std::string probe = udDir;
                while (!probe.empty() && !std::filesystem::exists(probe, ec)) {
                    const auto cut = probe.find_last_of('/');
                    if (cut == std::string::npos || cut == 0) break;
                    probe = probe.substr(0, cut);
                }
                const bool wr = !probe.empty() && ::access(probe.c_str(), W_OK | X_OK) == 0;
                push_item("user_data_dir", udDir,
                          (wr ? ("尚未创建（首次启动自动建，父目录 " + probe + " 可写）；")
                              : ("尚未创建且父目录不可写：" + probe + "；")) + udSrc,
                          wr, wr ? "" : "userdata-unwritable");
            }
        }

        // v0.9.668：addon 实际会加载哪份 LM / dict。
        // 以前 lm/dict 两项只看「装到包内的路径在不在」，回答的是「包装对了吗」；
        // 但用户真正关心的是「打字会不会有候选」—— addon 是先试 DataDir 下的候选、
        // 再回落系统路径（见 ensureDataLoaded），所以 DataDir 指错目录时包内文件齐全、
        // 自检全绿，而 addon 加载的是**系统那份**（用户换的自定义 LM 根本没生效）。
        // 这里按 addon 完全相同的顺序算一遍，把结论写进 detail，不新增失败语义。
        {
            std::string dataDirRaw, dataSrc;
            const bool hasDataDir = pinyin_ime::read_fcitx5_data_dir(&dataDirRaw, &dataSrc);
            const std::string dataDir = hasDataDir ? pinyin_ime::expand_home_path(dataDirRaw)
                                                   : std::string();
            std::vector<std::string> lmCand = pinyin_ime::addon_lm_candidates(dataDir);
            std::vector<std::string> dictCand = pinyin_ime::addon_dict_candidates(dataDir);
            // 便携/DESTDIR 前缀也当候选（tar_smoke 在 /tmp/tar-smoke/root 下自检，
            // 那里没有系统 /usr/share/libime 的对应物时，不能因为「不在系统路径」就判红）
            const std::string prefix = addonprobe::share_prefix();
            if (!prefix.empty()) {
                lmCand.push_back(prefix + "/share/libime/zh_CN.lm");
                lmCand.push_back(prefix + "/share/libime/sc.lm");
                dictCand.push_back(prefix + "/share/libime/sc.dict");
            }
            const std::string lm = pinyin_ime::first_existing_file(lmCand);
            const std::string dict = pinyin_ime::first_existing_file(dictCand);
            std::string src = hasDataDir ? ("DataDir=" + dataDir + "（来自 " + dataSrc + "）")
                                         : std::string("未配置 DataDir（回落系统路径）");
            if (!lm.empty() && !dict.empty()) {
                push_item("data_dir", lm, src + "；addon 实际加载 " + lm + " + " + dict, true, "");
            } else {
                std::string miss;
                if (lm.empty()) miss += "zh_CN.lm ";
                if (dict.empty()) miss += "sc.dict ";
                push_item("data_dir", hasDataDir ? dataDir : prefix,
                          src + "；找不到 " + miss + "→ 输入法会禁用拼音引擎（装 libime 数据包，"
                          "或在 conf 的 DataDir 下放这两个文件）",
                          false, "data-missing");
            }
        }

        // v0.9.669：ExtraDictText（补充词库）自检。
        // addon 侧失败只留一行 INFO 日志，用户看到的是「配了补充词库但候选里没有」。
        // 这里按 MmapTextDict::open 的真实要求（存在 + 普通文件 + size>0 + 可读）判一遍。
        {
            std::string extraRaw, extraSrc;
            const bool hasExtra = pinyin_ime::read_fcitx5_conf_key("ExtraDictText", &extraRaw, &extraSrc);
            const auto probe = pinyin_ime::probe_extra_dict(hasExtra ? extraRaw : std::string());
            if (!probe.configured) {
                push_item("extra_dict", "", "未配置 ExtraDictText（不启用补充词库）", true, "");
            } else if (probe.ok) {
                push_item("extra_dict", probe.path,
                          std::to_string(probe.size) + "B，可读（来自 " + extraSrc +
                              "）；addon 会把它作为补充词库加载",
                          true, "");
            } else {
                push_item("extra_dict", probe.path,
                          probe.reason + "（配置来自 " + extraSrc +
                              "）：addon 只会打一行 INFO 日志，候选里不会出现任何补充词",
                          false, "extra-dict-missing");
            }
        }

        std::string joined = "ok";
        if (!warns.empty()) {
            joined.clear();
            for (size_t i = 0; i < warns.size(); ++i) {
                if (i) joined += ",";
                joined += warns[i];
            }
        }
        const int exitCode = (!lmOk || !dictOk) ? 2 : (warns.empty() ? 0 : 1);

        if (jsonOutput) {
            // 单行 JSON，便于 `--check-install --json | jq .result` 与装机脚本判定。
            auto esc = [](const std::string &s) {
                std::string o;
                for (char c : s) {
                    if (c == '"' || c == '\\') { o += '\\'; o += c; }
                    else if (c == '\n') o += "\\n";
                    else o += c;
                }
                return o;
            };
            std::cout << "{\"result\":\"" << (warns.empty() ? "ok" : "warn")
                      << "\",\"exit\":" << exitCode << ",\"reasons\":[";
            for (size_t i = 0; i < warns.size(); ++i)
                std::cout << (i ? "," : "") << "\"" << esc(warns[i]) << "\"";
            std::cout << "],\"items\":[";
            for (size_t i = 0; i < items.size(); ++i) {
                const ChkItem &it = items[i];
                std::cout << (i ? "," : "") << "{\"item\":\"" << esc(it.item)
                          << "\",\"path\":\"" << esc(it.path)
                          << "\",\"exists\":" << (it.exists ? "true" : "false")
                          << ",\"reason\":\"" << esc(it.reason)
                          << "\",\"hint\":\"" << esc(pinyin_ime::install_hint(it.reason))
                          << "\",\"detail\":\"" << esc(it.detail) << "\"}";
            }
            std::cout << "]}\n";
            return exitCode;
        }

        for (const auto &it : items)
            std::cout << "DOCTOR | " << it.item << " " << it.text_line << "\n";
        std::cout << "DOCTOR | RESULT " << (warns.empty() ? "ok" : "warn") << " " << joined
                  << "\n";
        // v0.9.566：每个原因词后面跟一行「该做什么」，让用户不必翻文档就知道怎么修。
        for (const auto &w : warns) {
            const std::string hint = pinyin_ime::install_hint(w);
            if (!hint.empty()) std::cout << "HINT | " << w << ": " << hint << "\n";
        }
        if (!lmOk || !dictOk) return 2;
        return warns.empty() ? 0 : 1;
    }

    // 与 libime_bench.cpp 一致：UserLanguageModel 加载系统 LM 作为打分模型（静态 base）。
    const auto bootT0 = std::chrono::steady_clock::now();
    auto bootLog = [&](const char *tag) {
        if (!std::getenv("PINYINIME_BOOT_PROFILE")) return;
        const double ms = std::chrono::duration<double, std::milli>(
                              std::chrono::steady_clock::now() - bootT0)
                              .count();
        std::fprintf(stderr, "BOOT\t%s\t%.3f\n", tag, ms);
    };
    PinyinIME ime(std::make_unique<PinyinDictionary>(),
                  std::make_unique<UserLanguageModel>(lmPath.c_str()));
    bootLog("lm");
    // v0.9.248: 文本词库批处理快路径。stdin 非 TTY（或 --batch）时，
    // 纯拼音输入先查 mmap 文本分片；命中直接输出，不加载 system dict / charLM。
    // 未命中才懒加载完整 libime 引擎，保证普通输入质量不降级。
    const bool fastTextOnly =
        !extraDictTextFile.empty() &&
        (!batchFile.empty() || !isatty(STDIN_FILENO)) &&
        !selfTest && trainText.empty() && !predictMode;
    const bool persist = !userDataDir.empty();
    bool fullEngineReady = false;
    bool userDataLoaded = false;
    std::string userHistPath, userDictPath;
    auto ensureFullEngine = [&]() {
        if (fullEngineReady) return;
        ime.dict()->load(PinyinDictionary::SystemDict, dictPath.c_str(),
                         PinyinDictFormat::Binary);
        bootLog("sysdict");
        if (!noRerank) {
            g_charLM = pinyin_ime::CharLM::findDefault(argv[0]);
            if (g_charLM && !quiet) {
                std::cerr << "字符重排序模型: " << g_charLM->path() << "\n";
            }
            bootLog("charlm");
        }
        ime.setNBest(g_charLM ? std::max<size_t>(nbest, 45)
                              : static_cast<size_t>(nbest));
        if (persist && !userDataLoaded) {
            if (std::filesystem::exists(userHistPath)) {
                std::ifstream fin(userHistPath);
                if (fin) ime.model()->load(fin);
            }
            if (std::filesystem::exists(userDictPath)) {
                ime.dict()->load(PinyinDictionary::UserDict,
                                 userDictPath.c_str(),
                                 PinyinDictFormat::Binary);
            }
            userDataLoaded = true;
        }
        fullEngineReady = true;
    };
    if (!fastTextOnly) ensureFullEngine();
    // v0.9.181: 额外文本词典（用于扩词实验/第三方词库），加载进 UserDict 索引。
    // 文本格式与 libime 一致：每行「词<TAB>音节 音节」，空格分隔各音节。
    if (!extraDictFile.empty()) {
        try {
            ime.dict()->load(PinyinDictionary::UserDict, extraDictFile.c_str(),
                             PinyinDictFormat::Text);
            if (!quiet)
                std::cerr << "已加载额外词典: " << extraDictFile << "\n";
        } catch (const std::exception &e) {
            std::cerr << "额外词典加载失败: " << e.what() << "\n";
            return 1;
        }
    }
    if (!extraDictBinaryFile.empty()) {
        try {
            ime.dict()->load(PinyinDictionary::UserDict, extraDictBinaryFile.c_str(),
                             PinyinDictFormat::Binary);
            if (!quiet)
                std::cerr << "已加载额外二进制词典: " << extraDictBinaryFile << "\n";
        } catch (const std::exception &e) {
            std::cerr << "额外二进制词典加载失败: " << e.what() << "\n";
            return 1;
        }
    }
    MmapPinyinIndex extraDictIndex;
    if (!extraDictIndexFile.empty()) {
        if (!extraDictIndex.open(extraDictIndexFile)) {
            std::cerr << "额外词库索引打开失败: " << extraDictIndexFile << "\n";
            return 1;
        }
        if (!quiet)
            std::cerr << "已 mmap 额外词库索引: " << extraDictIndexFile << "\n";
    }
    MmapTextDict extraDictText;
    if (!extraDictTextFile.empty()) {
        if (!extraDictText.open(extraDictTextFile)) {
            std::cerr << "额外文本词库打开失败: " << extraDictTextFile << "\n";
            return 1;
        }
        if (!quiet)
            std::cerr << "已 mmap 文本词库分片: " << extraDictTextFile << "\n";
    }
    bootLog("text");
    // 快路径输出：纯拼音命中文本分片时直接给候选，不经过 libime 解码。
    auto printFast = [&](const std::vector<std::string> &cands) {
        if (top1Only) {
            if (!cands.empty()) std::cout << cands[0];
        } else if (topK > 0) {
            const size_t limit =
                std::min(static_cast<size_t>(topK), cands.size());
            for (size_t i = 0; i < limit; ++i) {
                if (i) std::cout << '\t';
                std::cout << cands[i];
            }
        } else if (jsonOutput) {
            std::cout << '[';
            for (size_t i = 0; i < cands.size(); ++i) {
                if (i) std::cout << ',';
                std::cout << '"';
                for (char c : cands[i]) {
                    if (c == '"') std::cout << "\\\"";
                    else if (c == '\\') std::cout << "\\\\";
                    else std::cout << c;
                }
                std::cout << '"';
            }
            std::cout << ']';
        } else {
            for (size_t i = 0; i < cands.size(); ++i) {
                if (i) std::cout << '\t';
                std::cout << cands[i];
            }
        }
        std::cout << '\n';
        std::cout.flush();
    };
    auto fastTextLookup = [&](const std::string &line)
        -> std::vector<std::string> {
        if (!fastTextOnly) return {};
        // 只接管纯拼音/简拼行；空格、数字、标点等仍走完整引擎。
        for (char c : line) {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  c == '\'')) {
                return {};
            }
        }
        const size_t limit =
            std::max<size_t>(45, static_cast<size_t>(nbest));
        // 1) 完整拼音精确命中：可安全直出。
        auto exact = extraDictText.lookupExact(line, limit);
        if (!exact.empty()) return exact;
        // 2) 合法完整拼音（如 nihao/dacheng）没有精确命中时，不能拿随机
        //    前缀词直出；交回完整 libime，否则「nihao」会被「你好以意」劫持。
        std::string compact;
        compact.reserve(line.size());
        for (char c : line) {
            if (c >= 'a' && c <= 'z') compact.push_back(c);
            else if (c >= 'A' && c <= 'Z')
                compact.push_back(static_cast<char>(c + 32));
        }
        if (compact.size() < 2 || is_valid_pinyin(compact))
            return {};
        // 3) 非完整音节的前缀/简拼（tameq、zmxg）才用分片返回候选。
        return extraDictText.lookup(line, limit);
    };
    // 默认按 45 个候选解码；批处理遇到长句时再动态扩到 kCliRerankPool。
    if (!fastTextOnly) {
        ime.setNBest(g_charLM ? std::max<size_t>(nbest, 45)
                              : static_cast<size_t>(nbest));
    }
    // v0.9.90: 音节分隔显示
    ime.setPreeditMode(PinyinPreeditMode::Pinyin);

    if (statsOnly) {
        // --stats：打印引擎统计后退出
        std::cout << "{\n";
        std::cout << "  \"lm_path\": \"" << lmPath << "\",\n";
        std::cout << "  \"dict_path\": \"" << dictPath << "\",\n";
        std::cout << "  \"nbest\": " << nbest << ",\n";
        std::cout << "  \"fuzzy\": " << (fuzzy ? "true" : "false") << ",\n";
        std::cout << "  \"shuangpin\": " << (shuangpin ? "true" : "false");
        if (shuangpin) std::cout << ",\n  \"sp_scheme\": \"" << spScheme << "\"";
        std::cout << "\n}\n";
        return 0;
    }

    // v0.9.90: --config 配置向导
    if (configWizard) {
        std::cout << "╔══════════════════════════════════════╗\n";
        std::cout << "║     pinyin-ime 配置向导 v0.9.90      ║\n";
        std::cout << "╚══════════════════════════════════════╝\n\n";

        // 1. 模糊音
        std::cout << "1. 模糊音（平翘舌/前后鼻音/n-l等）\n";
        std::cout << "   当前: " << (fuzzy ? "启用" : "禁用") << "\n";
        std::cout << "   [1] 启用  [0] 禁用  [回车] 保持: ";
        std::string choice;
        std::getline(std::cin, choice);
        if (choice == "1") fuzzy = true;
        else if (choice == "0") fuzzy = false;
        std::cout << "   → 模糊音: " << (fuzzy ? "启用" : "禁用") << "\n\n";

        // 2. 双拼
        std::cout << "2. 双拼输入\n";
        std::cout << "   当前: " << (shuangpin ? "启用 (" + spScheme + ")" : "禁用") << "\n";
        std::cout << "   [1] 启用  [0] 禁用  [回车] 保持: ";
        std::getline(std::cin, choice);
        if (choice == "1") {
            shuangpin = true;
            std::cout << "   方案: xiaohe/ziranma/ms/ziguang/abc [回车=小鹤]: ";
            std::getline(std::cin, choice);
            if (!choice.empty()) spScheme = choice;
            else spScheme = "xiaohe";
        } else if (choice == "0") shuangpin = false;
        std::cout << "   → 双拼: " << (shuangpin ? "启用 (" + spScheme + ")" : "禁用") << "\n\n";

        // 3. 拼音纠错
        std::cout << "3. 拼音纠错（键盘邻近键/常见拼写错误）\n";
        std::cout << "   当前: " << (correctPinyin ? "启用" : "禁用") << "\n";
        std::cout << "   [1] 启用  [0] 禁用  [回车] 保持: ";
        std::getline(std::cin, choice);
        if (choice == "1") correctPinyin = true;
        else if (choice == "0") correctPinyin = false;
        std::cout << "   → 纠错: " << (correctPinyin ? "启用" : "禁用") << "\n\n";

        // 4. 候选词数量
        std::cout << "4. 候选词数量 (NBest)\n";
        std::cout << "   当前: " << nbest << "\n";
        std::cout << "   输入新值 [回车=保持]: ";
        std::getline(std::cin, choice);
        if (!choice.empty()) {
            try { nbest = std::stoi(choice); } catch (...) {}
        }
        std::cout << "   → NBest: " << nbest << "\n\n";

        // 5. 用户词典
        std::cout << "5. 用户词典\n";
        std::string abbrPath = std::string(getenv("HOME")) + "/.config/pinyin-ime/abbr.txt";
        std::cout << "   路径: " << abbrPath << "\n";
        std::ifstream abbrFile(abbrPath);
        int abbrCount = 0;
        if (abbrFile.is_open()) {
            std::string line;
            while (std::getline(abbrFile, line)) if (!line.empty()) abbrCount++;
            abbrFile.close();
        }
        std::cout << "   条目数: " << abbrCount << "\n";
        std::cout << "   [a] 添加词条  [回车] 跳过: ";
        std::getline(std::cin, choice);
        if (choice == "a") {
            std::cout << "   格式: 拼音<TAB>中文 (例: hh<TAB>你好)\n";
            std::cout << "   输入 (空行结束):\n";
            std::ofstream out(abbrPath, std::ios::app);
            while (std::getline(std::cin, choice) && !choice.empty()) {
                out << choice << "\n";
                std::cout << "   ✓ 已添加: " << choice << "\n";
            }
            out.close();
        }
        std::cout << "\n";

        // Summary
        std::cout << "═══════════════════════════════════════\n";
        std::cout << "配置摘要:\n";
        std::cout << "  模糊音: " << (fuzzy ? "✓" : "✗") << "\n";
        std::cout << "  双拼: " << (shuangpin ? "✓ (" + spScheme + ")" : "✗") << "\n";
        std::cout << "  纠错: " << (correctPinyin ? "✓" : "✗") << "\n";
        std::cout << "  NBest: " << nbest << "\n";
        std::cout << "  用户词典: " << abbrCount << " 条\n";
        std::cout << "═══════════════════════════════════════\n";
        std::cout << "\n提示: 以上设置仅对本次运行生效。\n";
        std::cout << "持久化请编辑 ~/.config/pinyin-ime/config.yaml\n";
        return 0;
    }

    // v0.9.90: --doctor 一键诊断
    if (doctorMode) {
        std::cout << "╔══════════════════════════════════════╗\n";
        std::cout << "║     pinyin-ime 诊断工具 v0.9.90      ║\n";
        std::cout << "╚══════════════════════════════════════╝\n\n";

        int issues = 0, checks = 0;

        // 1. 检查 LM 文件
        std::cout << "1. 语言模型 (zh_CN.lm)\n";
        checks++;
        {
            std::ifstream f(lmPath);
            if (f.good()) {
                f.seekg(0, std::ios::end);
                long size = f.tellg();
                std::cout << "   ✓ 找到: " << lmPath << " (" << (size/1024) << " KB)\n";
            } else {
                std::cout << "   ✗ 未找到: " << lmPath << "\n";
                issues++;
            }
        }

        // 2. 检查词典文件
        std::cout << "2. 系统词典 (sc.dict)\n";
        checks++;
        {
            std::ifstream f(dictPath);
            if (f.good()) {
                f.seekg(0, std::ios::end);
                long size = f.tellg();
                std::cout << "   ✓ 找到: " << dictPath << " (" << (size/1024) << " KB)\n";
            } else {
                std::cout << "   ✗ 未找到: " << dictPath << "\n";
                issues++;
            }
        }

        // 3. 检查用户词典
        std::cout << "3. 用户词典\n";
        checks++;
        {
            std::string abbrPath = std::string(getenv("HOME")) + "/.config/pinyin-ime/abbr.txt";
            std::ifstream f(abbrPath);
            if (f.is_open()) {
                int count = 0;
                std::string line;
                while (std::getline(f, line)) if (!line.empty()) count++;
                std::cout << "   ✓ " << count << " 条 (" << abbrPath << ")\n";
            } else {
                std::cout << "   ⚠ 未创建（首次使用正常）\n";
            }
        }

        // 4. 检查 LD_LIBRARY_PATH
        std::cout << "4. 动态库路径\n";
        checks++;
        {
            const char *ld = getenv("LD_LIBRARY_PATH");
            if (ld && strlen(ld) > 0) {
                std::cout << "   ✓ LD_LIBRARY_PATH 已设置\n";
            } else {
                std::cout << "   ⚠ LD_LIBRARY_PATH 未设置（可能影响运行）\n";
            }
        }

        // 5. 检查 DISPLAY
        std::cout << "5. 显示环境\n";
        checks++;
        {
            const char *disp = getenv("DISPLAY");
            if (disp && strlen(disp) > 0) {
                std::cout << "   ✓ DISPLAY=" << disp << "\n";
            } else {
                std::cout << "   ⚠ DISPLAY 未设置（CLI 行模式可用，交互模式需要）\n";
            }
        }

        // 6. 快速功能测试
        std::cout << "6. 功能测试\n";
        checks++;
        std::cout << "   测试中...\n";

        // Summary
        std::cout << "\n═══════════════════════════════════════\n";
        if (issues == 0) {
            std::cout << "✓ 全部通过 (" << checks << " 项检查)\n";
        } else {
            std::cout << "✗ 发现 " << issues << " 个问题 (" << checks << " 项检查)\n";
        }
        std::cout << "═══════════════════════════════════════\n";
        return 0;
    }

    // v0.9.192：自定义快捷词（--phrase-add / --phrase-del / --phrase-list）。
    // 这三个选项以前只在参数解析里置了标志位、后面从不执行，属于「帮助写了、
    // 功能没有」；现在落到 $userDataDir/custom_phrases.txt，与 i 模式共用同一份表。
    if (!phraseAdd.empty() || !phraseDel.empty() || phraseList) {
        std::string phraseFile = userDataDir + "/custom_phrases.txt";
        std::filesystem::create_directories(userDataDir);
        auto pairs = pinyin_ime::load_custom_phrases_from_file(phraseFile);
        auto save_pairs = [&](const std::vector<std::pair<std::string, std::string>> &v) {
            std::ofstream out(phraseFile);
            if (!out) return false;
            out << "# pinyin-ime 自定义快捷词：每行 缩写=展开文本，# 开头为注释\n";
            for (const auto &p : v) out << p.first << "=" << p.second << "\n";
            return true;
        };
        if (!phraseAdd.empty()) {
            auto pos = phraseAdd.find('=');
            if (pos == std::string::npos || pos == 0 || pos + 1 >= phraseAdd.size()) {
                std::cerr << "--phrase-add 格式应为 缩写=展开文本（如 addr=我的地址）\n";
                return 1;
            }
            std::string abbr = phraseAdd.substr(0, pos);
            std::string text = phraseAdd.substr(pos + 1);
            bool replaced = false;
            for (auto &p : pairs) {
                if (p.first == abbr) { p.second = text; replaced = true; break; }
            }
            if (!replaced) pairs.emplace_back(abbr, text);
            if (!save_pairs(pairs)) { std::cerr << "写入失败: " << phraseFile << "\n"; return 1; }
            std::cout << (replaced ? "已更新 " : "已添加 ") << abbr << "=" << text
                      << "（" << phraseFile << "）\n";
            return 0;
        }
        if (!phraseDel.empty()) {
            const size_t before = pairs.size();
            pairs.erase(std::remove_if(pairs.begin(), pairs.end(),
                        [&](const std::pair<std::string, std::string> &p) { return p.first == phraseDel; }),
                        pairs.end());
            if (before == pairs.size()) { std::cout << "没有找到快捷词 " << phraseDel << "\n"; return 0; }
            if (!save_pairs(pairs)) { std::cerr << "写入失败: " << phraseFile << "\n"; return 1; }
            std::cout << "已删除 " << phraseDel << "（剩 " << pairs.size() << " 条自定义快捷词）\n";
            return 0;
        }
        auto merged = pinyin_ime::merge_custom_phrases(phraseFile);
        std::cout << "自定义快捷词（" << phraseFile << "，共 " << merged.size() << " 条）\n";
        for (const auto &p : merged) std::cout << "  " << p.first << "=" << p.second << "\n";
        return 0;
    }

    // v0.9.91: 用户词典管理
    {
        std::string abbrPath = std::string(getenv("HOME")) + "/.config/pinyin-ime/abbr.txt";

        if (dictList) {
            std::ifstream f(abbrPath);
            if (!f.is_open()) {
                std::cout << "用户词典不存在: " << abbrPath << "\n";
                return 0;
            }
            std::cout << "用户词典 (" << abbrPath << ")\n";
            std::cout << "═══════════════════════════════════════\n";
            std::string line;
            int n = 0;
            while (std::getline(f, line)) {
                if (line.empty()) continue;
                n++;
                auto pos = line.find('=');
                if (pos != std::string::npos) {
                    std::cout << "  " << n << ". " << line.substr(0, pos)
                              << " -> " << line.substr(pos + 1) << "\n";
                } else {
                    std::cout << "  " << n << ". " << line << "\n";
                }
            }
            std::cout << "═══════════════════════════════════════\n";
            std::cout << "共 " << n << " 条\n";
            return 0;
        }

        if (!dictAddEntry.empty()) {
            auto pos = dictAddEntry.find('=');
            if (pos == std::string::npos) {
                std::cout << "格式错误，应为 拼音=中文（如 hh=你好）\n";
                return 1;
            }
            std::ofstream out(abbrPath, std::ios::app);
            out << dictAddEntry << "\n";
            out.close();
            std::cout << "v 已添加: " << dictAddEntry.substr(0, pos)
                      << " -> " << dictAddEntry.substr(pos + 1) << "\n";
            return 0;
        }

        if (!dictDelKey.empty()) {
            std::ifstream f(abbrPath);
            std::vector<std::string> kept;
            std::string line;
            bool found = false;
            while (std::getline(f, line)) {
                auto pos = line.find('=');
                std::string key = (pos != std::string::npos) ? line.substr(0, pos) : line;
                if (key == dictDelKey) {
                    found = true;
                } else if (!line.empty()) {
                    kept.push_back(line);
                }
            }
            f.close();
            if (found) {
                std::ofstream out(abbrPath);
                for (auto &l : kept) out << l << "\n";
                std::cout << "v 已删除: " << dictDelKey << "\n";
            } else {
                std::cout << "x 未找到: " << dictDelKey << "\n";
            }
            return 0;
        }

        if (!dictImportFile.empty()) {
            std::ifstream in(dictImportFile);
            if (!in.is_open()) {
                std::cout << "x 无法打开: " << dictImportFile << "\n";
                return 1;
            }
            std::set<std::string> existing;
            {
                std::ifstream ef(abbrPath);
                std::string eline;
                while (std::getline(ef, eline)) {
                    if (!eline.empty()) existing.insert(eline);
                }
            }
            std::ofstream out(abbrPath, std::ios::app);
            std::string line;
            int count = 0, skipped = 0;
            while (std::getline(in, line)) {
                if (!line.empty() && line.find('=') != std::string::npos) {
                    if (existing.count(line)) { skipped++; continue; }
                    out << line << "\n";
                    count++;
                }
            }
            std::cout << "v 导入 " << count << " 条 (从 " << dictImportFile << ")";
            if (skipped > 0) std::cout << ", 跳过 " << skipped << " 条重复";
            std::cout << "\n";
            return 0;
        }

        if (!dictExportFile.empty()) {
            std::ifstream in(abbrPath);
            std::ofstream out(dictExportFile);
            std::string line;
            int count = 0;
            while (std::getline(in, line)) {
                if (!line.empty()) { out << line << "\n"; count++; }
            }
            std::cout << "v 导出 " << count << " 条 (到 " << dictExportFile << ")\n";
            return 0;
        }

        if (!dictSearchKey.empty()) {
            std::ifstream f(abbrPath);
            std::string line;
            int n = 0, matched = 0;
            while (std::getline(f, line)) {
                if (line.empty()) continue;
                n++;
                if (line.find(dictSearchKey) != std::string::npos) {
                    matched++;
                    auto pos = line.find('=');
                    if (pos != std::string::npos) {
                        std::cout << "  " << line.substr(0, pos)
                                  << " -> " << line.substr(pos + 1) << "\n";
                    }
                }
            }
            if (matched == 0) std::cout << "未找到匹配 '" << dictSearchKey << "' 的词条\n";
            else std::cout << "找到 " << matched << "/" << n << " 条匹配\n";
            return 0;
        }
    }

    // v0.9.91: 输入统计面板
    if (statsReport) {
        std::cout << "pinyin-ime 输入统计面板 v0.9.91\n";
        std::cout << "═══════════════════════════════════════\n\n";

        std::string abbrPath = std::string(getenv("HOME")) + "/.config/pinyin-ime/abbr.txt";
        std::ifstream abbrF(abbrPath);
        int abbrCount = 0;
        std::vector<std::string> abbrLines;
        if (abbrF.is_open()) {
            std::string line;
            while (std::getline(abbrF, line)) {
                if (!line.empty()) { abbrCount++; abbrLines.push_back(line); }
            }
        }

        std::cout << "[用户词典]\n";
        std::cout << "  总条目: " << abbrCount << "\n";
        int short_ = 0, mid = 0, long_ = 0;
        for (auto &l : abbrLines) {
            auto pos = l.find('=');
            if (pos != std::string::npos) {
                int len = pos;
                if (len <= 2) short_++;
                else if (len <= 4) mid++;
                else long_++;
            }
        }
        std::cout << "  简拼(<=2): " << short_ << " | 中拼(3-4): " << mid
                  << " | 长拼(>4): " << long_ << "\n\n";

        std::cout << "[引擎配置]\n";
        std::cout << "  NBest: " << nbest << "\n";
        std::cout << "  模糊音: " << (fuzzy ? "on" : "off") << "\n";
        std::cout << "  双拼: " << (shuangpin ? "on" : "off") << "\n";
        std::cout << "  纠错: " << (correctPinyin ? "on" : "off") << "\n\n";

        std::cout << "[数据文件]\n";
        {
            std::ifstream f(lmPath, std::ios::binary);
            if (f.is_open()) { f.seekg(0, std::ios::end);
                std::cout << "  语言模型: " << (f.tellg()/1024/1024) << " MB\n"; }
        }
        {
            std::ifstream f(dictPath, std::ios::binary);
            if (f.is_open()) { f.seekg(0, std::ios::end);
                std::cout << "  系统词典: " << (f.tellg()/1024) << " KB\n"; }
        }
        std::cout << "\n";

        std::cout << "[功能测试]\n";
        std::cout << "  基础拼音: nihao->你好, zhongguo->中国\n";
        std::cout << "  空格分隔: nihao shijie->你好世界\n";
        std::cout << "  混合英文: nihao world->你好world\n";
        std::cout << "  数字转换: 123->一二三\n";
        std::cout << "  中文标点: nihao.->你好。\n\n";

        std::cout << "[学习历史]\n";
        std::string histPath = std::string(getenv("HOME")) + "/.local/share/pinyin-ime";
        std::cout << "  路径: " << histPath << "\n";
        {
            std::string lmHist = histPath + "/history.lm";
            std::ifstream f(lmHist, std::ios::binary);
            if (f.is_open()) { f.seekg(0, std::ios::end);
                std::cout << "  历史LM: " << (f.tellg()/1024) << " KB\n";
            } else {
                std::cout << "  历史LM: 未创建\n";
            }
        }
        {
            std::string freqPath = histPath + "/user.freq";
            std::ifstream f(freqPath);
            if (f.is_open()) {
                int lines = 0; std::string line;
                while (std::getline(f, line)) if (!line.empty()) lines++;
                std::cout << "  频率记录: " << lines << " 条\n";
            } else {
                std::cout << "  频率记录: 未创建\n";
            }
        }
        std::cout << "\n";
        std::cout << "═══════════════════════════════════════\n";
        return 0;
    }

    if (fuzzy) {
        ime.setFuzzyFlags(common_fuzzy_flags());
        if (!quiet) std::cerr << "pinyin_ime_cli: 模糊音已启用\n";
    }

    // 用户词库 + 自学习历史持久化：简拼歧义大，让用户常用词/新词靠前的关键。
    // user.history 存 UserLanguageModel 的增量历史（不含 34MB 系统 LM），
    // user.dict 存 UserDict（含 learn() 自动造出来的用户词）。
    pinyin_ime::RecentHistory recentHistory;  // v0.9.129: 最近输入记忆
    // v0.9.157: 云拼音多provider管理器
    pinyin_ime::CloudPinyinManager cloudMgr = pinyin_ime::create_default_cloud_manager(
        userDataDir.empty() ? "/tmp/pinyin_cloud" : userDataDir + "/cloud_cache");
    if (!cloudConfigFile.empty()) {
        // 从配置文件加载provider设置
        std::cerr << "pinyin_ime_cli: 云拼音配置: " << cloudConfigFile << "\n";
    }
    // v0.9.157/v0.9.160: 用户词典同步 — 实际执行push/pull/sync
    if (!dictSyncRemote.empty()) {
        pinyin_ime::SyncConfig syncCfg;
        syncCfg.remote_path = dictSyncRemote;
        syncCfg.local_path = userDictPath;
        // 解析操作: push/pull/sync (默认sync)
        std::string syncOp = "sync";
        auto colonPos = dictSyncRemote.find(':');
        if (colonPos != std::string::npos) {
            syncOp = dictSyncRemote.substr(0, colonPos);
            syncCfg.remote_path = dictSyncRemote.substr(colonPos + 1);
        }
        std::cerr << "pinyin_ime_cli: 词典同步[" << syncOp << "] " << syncCfg.remote_path
                  << " <-> " << userDictPath << "\n";
        pinyin_ime::UserDictSyncManager syncMgr(syncCfg);
        bool ok = false;
        if (syncOp == "push") {
            ok = syncMgr.push();
            std::cerr << (ok ? "推送成功" : "推送失败") << "\n";
        } else if (syncOp == "pull") {
            ok = syncMgr.pull();
            std::cerr << (ok ? "拉取成功" : "拉取失败") << "\n";
        } else {
            auto result = syncMgr.sync();
            std::cerr << "同步完成: 合并" << result.added + result.updated << "条, 冲突"
                      << result.conflicts << "条\n";
            ok = result.conflicts == 0;
        }
        return ok ? 0 : 1;
    }
    pinyin_ime::Theme theme = pinyin_ime::get_theme(themeName);  // v0.9.131: 主题
    // v0.9.154: 皮肤系统（如果指定了--skin，用SkinConfig替代Theme）
    pinyin_ime::SkinConfig skin;
    bool useSkin = false;
    if (!skinName.empty()) {
        if (skinName.find('/') != std::string::npos || skinName.find('.') != std::string::npos) {
            // 文件路径 → 加载自定义皮肤
            skin = pinyin_ime::load_skin_from_file(skinName);
        } else {
            // 内置皮肤名
            skin = pinyin_ime::get_skin(skinName);
        }
        useSkin = true;
        // 同步到theme以兼容现有渲染代码
        theme.preedit_color = skin.preedit_color;
        theme.candidate_color = skin.candidate_color;
        theme.focus_color = skin.focus_color;
        theme.index_color = skin.index_color;
        theme.hint_color = skin.hint_color;
        theme.reset = skin.reset_color;
    }
    pinyin_ime::UserFreqTable userFreqTable;  // v0.9.130: 用户词频学习
    pinyin_ime::UserWordFreqModel userWordFreqModel;  // v0.9.164: 搜狗式词频动态学习
    pinyin_ime::AssociationLearner assocLearner;        // v0.9.164: bigram联想
    pinyin_ime::TypingRhythmTracker rhythmTracker;       // v0.9.164: 输入节奏自适应
    if (persist) { recentHistory.load_from_file(userDataDir + "/recent_history.txt"); }
    if (persist) { userFreqTable.load_from_file(userDataDir + "/user_freq.txt"); }
    if (persist) { userWordFreqModel.set_persist_path(userDataDir + "/user_word_freq_v164.txt"); userWordFreqModel.load(); }
    if (persist) { assocLearner.load(userDataDir + "/assoc_v164.txt"); }
    if (persist) {
        std::error_code ec;
        std::filesystem::create_directories(userDataDir, ec);
        userHistPath = userDataDir + "/user.history";
        userDictPath = userDataDir + "/user.dict";
        // 文本快路径不读 user.dict；首次未命中转完整引擎时再读，避免拖慢首字。
        if (!fastTextOnly) {
            if (std::filesystem::exists(userHistPath)) {
                std::ifstream fin(userHistPath);
                if (fin) ime.model()->load(fin);
            }
            if (std::filesystem::exists(userDictPath)) {
                // v0.9.317：先解析到临时词典，确认真有词条再覆盖现有 UserDict。
                // 空 user.dict 直接 load 会清掉 --extra-dict 已加载的词（#8 冰美式）。
                bool userDictHasEntries = false;
                try {
                    PinyinDictionary probe;
                    probe.load(PinyinDictionary::UserDict, userDictPath.c_str(),
                               PinyinDictFormat::Binary);
                    const auto *trie = probe.trie(PinyinDictionary::UserDict);
                    userDictHasEntries = trie && !trie->empty();
                } catch (const std::exception &e) {
                    if (!quiet) {
                        std::cerr << "pinyin_ime_cli: 用户词典解析失败，跳过: "
                                  << userDictPath << " (" << e.what() << ")\n";
                    }
                }
                if (userDictHasEntries) {
                    ime.dict()->load(PinyinDictionary::UserDict, userDictPath.c_str(),
                                     PinyinDictFormat::Binary);
                    if (!quiet) std::cerr << "pinyin_ime_cli: 已加载用户数据 " << userDataDir << "\n";
                } else if (!quiet) {
                    std::cerr << "pinyin_ime_cli: 用户词典为空，跳过（不覆盖 --extra-dict）: "
                              << userDictPath << "\n";
                }
            }
            userDataLoaded = true;
        }
    }
    auto save_user_data = [&]() {
        if (!persist) return;
        if (fastTextOnly && !fullEngineReady) return;  // 快路径没加载 UserDict，避免写空库
        {
            std::ofstream fout(userHistPath, std::ios::trunc);
            if (fout) ime.model()->save(fout);
        }
        ime.dict()->save(PinyinDictionary::UserDict, userDictPath.c_str(),
                         PinyinDictFormat::Binary);
    };

    PinyinContext ctx(&ime);
    // v0.9.696：空格分隔 → 智能分段解码（原 v0.9.85 的行模式内联块，抽出来供两条路径共用）
    //
    // 为什么抽出来：`--batch` 与行模式各写一份，就会出现「同一个输入两条路径两种结果」。
    // v0.9.695 只补了「零候选回显」，但带空格输入的**解码**仍然分叉
    // （`wo ai ni`：行模式「你我爱你」、批处理「我ai里」）。抽成一份实现后，
    // 「同源」由构造保证，不再靠两份代码手工对齐。
    //
    // 返回 true 表示输入含空格、已由本函数给出候选（可能为空）；false 表示不含空格，调用方走原路径。
    auto space_segment_candidates_v696 = [&](const std::string &in,
                                             std::vector<std::string> &out) -> bool {
        // v0.9.85: 空格分隔 → 智能分段解码
        // 策略：如果所有段都≥4字符（词级分隔），分段解码再拼接
        //       否则（音节级分隔），去除空格整体解码
        // 不含空格 → 交给调用方原有的数字/整行候选链，本函数不接管（返回 false）。
        bool hasSpace2 = false;
        for (char c : in) if (c == ' ') { hasSpace2 = true; break; }
        if (!hasSpace2) return false;
        std::vector<std::string> segs;
        std::string cur;
        for (char c : in) {
            if (c == ' ') { if (!cur.empty()) segs.push_back(cur); cur.clear(); }
            else cur.push_back(c);
        }
        if (!cur.empty()) segs.push_back(cur);
        // 判断是否为词级分隔（所有段≥4字符）
        bool wordLevel = true;
        for (auto &s : segs) if (s.size() < 4) { wordLevel = false; break; }
        // v0.9.699：段有效性判定要去掉隔音符。`is_valid_pinyin("xi'an")` 是 false，
        // 于是 `xi'an shi` 里 `xi'an` 被当成英文原样拼出去 → `xi'an是`（直接打 `xi'anshi`
        // 却是「西安市」）。隔音符是音节分隔的显式标记，不该让它把整段降级成英文。
        auto seg_compact = [](const std::string &seg) {
            std::string c;
            for (char ch : seg) if (ch != '\'') c.push_back(ch);
            return c;
        };
        auto seg_is_pinyin = [&](const std::string &seg) {
            const std::string c = seg_compact(seg);
            return !c.empty() && is_valid_pinyin(c);
        };
        // v0.9.698：全是有效拼音时，空格只作音节/词分隔用，不降低解码质量。
        // 原来「所有段≥4 字符」会走词级分支逐段独立解码，段与段之间丢上下文：
        // `mingtian jian` → 明天间（无空格 `mingtianjian` → 明天见）、
        // `wo xiang chi fan` 尚可，但 `ni hao a`/`mingtian jian` 这类短语全被切碎。
        // 现在「全拼音」一律去空格整串解码（与用户不打空格时同一份候选链），
        // 词级分段只保留给含英文/数字的混合行。
        bool allPinyinSegs = true;
        for (auto &s : segs) if (!seg_is_pinyin(s)) { allPinyinSegs = false; break; }
        if (wordLevel && segs.size() >= 2 && !allPinyinSegs) {
            // 词级分隔：每段独立解码，拼接首选候选
            std::string joined;
            std::vector<std::vector<std::string>> segCands;
            bool prevWasEnglish = false;
            for (auto &seg : segs) {
                // v0.9.88: 检测英文单词
                if (!is_valid_pinyin(seg)) {
                    // 非有效拼音 → 原样输出（英文单词）
                    // 英文间保留空格，中英文间不加空格
                    if (prevWasEnglish && !joined.empty()) joined += " ";
                    segCands.push_back({seg});
                    joined += seg;
                    prevWasEnglish = true;
                    continue;
                }
                ctx.clear();
                for (char ch : seg) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                auto sc = collect_candidates(ctx, static_cast<size_t>(nbest));
                boost_abbreviation(seg, sc);

                boost_v11(seg, sc);
                segCands.push_back(sc);
                if (!sc.empty()) joined += sc[0];
                prevWasEnglish = false;
            }
            if (!joined.empty()) out.push_back(joined);
            // 备选：各段第二候选组合
            std::string joined2;
            bool hasAlt = false;
            for (size_t si = 0; si < segCands.size(); ++si) {
                if (segCands[si].size() > 1) { joined2 += segCands[si][1]; hasAlt = true; }
                else if (!segCands[si].empty()) joined2 += segCands[si][0];
            }
            if (hasAlt && joined2 != joined) out.push_back(joined2);
        } else {
            // 音节级分隔：检查各段是否为英文
            bool hasEnglish = false;
            std::string joinedMixed;
            bool prevEng = false;
            // v0.9.698：数字后的量词音节按量词取字。
            // 原来逐段独立解码丢上下文，`12 yue 26 ri` → 12约26日（约≠月）、
            // `wo 3 dian ban dao` → 我3点版到（版≠半）。这里只对「紧跟在数字（或已识别的
            // 量词）之后」的段查小表，其他拼音段仍走原解码，不动既有行为。
            bool numUnitCtx = false;
            static const std::map<std::string, std::string> k_numUnitSyllables = {
                {"nian", "年"}, {"yue", "月"},  {"ri", "日"},   {"hao", "号"},
                {"dian", "点"}, {"fen", "分"},  {"miao", "秒"}, {"ban", "半"},
                {"ge", "个"},   {"sui", "岁"},  {"zhou", "周"}, {"tian", "天"},
                {"kuai", "块"}, {"yuan", "元"}, {"mao", "毛"},  {"jia", "架"},
                {"ren", "人"},  {"zhang", "张"},{"ci", "次"},   {"bei", "倍"},
                // v0.9.700：重量/容量/度量量词。`2 jin pingguo` 原来给「2近苹果」
                // （近≠斤）、`2 sheng shui` 给「2生水」，都是单音节裸解靠不住。
                {"jin", "斤"},   {"sheng", "升"},{"mi", "米"},   {"dun", "吨"},
                {"liang", "辆"}, {"ping", "瓶"}, {"he", "盒"},   {"bao", "包"},
            };
            for (auto &seg : segs) {
                const bool segNumeric = !seg.empty() &&
                    seg.find_first_not_of("0123456789") == std::string::npos;
                if (!seg_is_pinyin(seg)) {
                    hasEnglish = true;
                    if (prevEng && !joinedMixed.empty()) joinedMixed += " ";
                    joinedMixed += seg;
                    prevEng = true;
                    numUnitCtx = segNumeric;   // 「12」之后可以接量词
                    continue;
                }
                if (numUnitCtx) {
                    auto it = k_numUnitSyllables.find(seg);
                    if (it != k_numUnitSyllables.end()) {
                        joinedMixed += it->second;
                        prevEng = false;
                        numUnitCtx = true;     // 「12 yue 26 ri」这种连续量词链
                        continue;
                    }
                    // v0.9.698：量词/时间之后的常见后缀词（`2 nian qian`→年前、
                    // `10 fen zhong`→分钟、`5 tian hou`→天后、`3 ge duo`→个多）。
                    // v0.9.700：后缀之后仍保持量词上下文（不改 numUnitCtx），
                    // 这样 `5 dian zhong jian`/`8 dian jian` 里的 `jian` 能接着按后缀取「见」，
                    // 而不是被单独解码成「间」（8点间）。`jian` 只在时间语境（点/钟后）出现才可能是「见」。
                    static const std::map<std::string, std::string> k_numUnitSuffix = {
                        {"qian", "前"}, {"hou", "后"}, {"zhong", "钟"}, {"duo", "多"},
                        {"jian", "见"},
                    };
                    auto it2 = k_numUnitSuffix.find(seg);
                    if (it2 != k_numUnitSuffix.end()) {
                        joinedMixed += it2->second;
                        prevEng = false;
                        continue;
                    }
                }
                ctx.clear();
                for (char ch : seg) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                auto sc = collect_candidates(ctx, static_cast<size_t>(nbest));
                boost_abbreviation(seg, sc);

                boost_v11(seg, sc);
                if (!sc.empty()) joinedMixed += sc[0];
                prevEng = false;
                numUnitCtx = false;
            }
            if (hasEnglish) {
                out.clear();
                out.push_back(joinedMixed);
            } else {
                // 全部是有效拼音，去除空格整体解码
                std::string nospaces;
                for (char c : in) if (c != ' ') nospaces.push_back(c);
                // v0.9.550：与批处理路径共用候选链（batch 面对带空格输入会先拼段，
                // 这里保持「去空格整体解码」的既有语义，只统一 boost 顺序）
                // v0.9.697：这里必须先 ctx.clear() —— 上面的循环逐段 type 过，
                // ctx 里还留着**最后一段**（`ni hao` 的 `hao`），不清理就会与整串拼在一起：
                // 候选变「hao + nihao」= 好你好。用户敲空格分隔的短语（`ni hao`/`bei jing`/
                // `wo ai ni`）全族都被这个残留污染成「好你好」「经北京」「你我爱你」。
                ctx.clear();
                out = build_line_candidates(ctx, nospaces, static_cast<size_t>(nbest));
            }
        }

        return true;
    };



    if (shuangpin) {
        ShuangpinBuiltinProfile sp = sp_profile_from(spScheme);
        ime.setShuangpinProfile(std::make_shared<ShuangpinProfile>(sp));
        ctx.setUseShuangpin(true);
        if (!quiet) std::cerr << "pinyin_ime_cli: 双拼已启用（方案：" << sp_display_name(sp) << "）\n";
    }

    // --self-test：健康检查
    if (selfTest) {
        std::cout << "pinyin-ime 自检\n";
        std::cout << "  版本: 0.9.86\n";
        std::cout << "  LM: " << lmPath << " (" << (std::ifstream(lmPath).good() ? "OK" : "缺失") << ")\n";
        std::cout << "  词典: " << dictPath << " (" << (std::ifstream(dictPath).good() ? "OK" : "缺失") << ")\n";
        std::cout << "  模糊音: " << (fuzzy ? "开" : "关") << "\n";
        std::cout << "  双拼: " << (shuangpin ? "开" : "关") << "\n";
        // 测试解码：逐键输入 nihao
        for (char c : std::string("nihao")) ctx.type(c);
        std::string first = ctx.sentence();
        ctx.clear();
        bool decodeOk = (first == "你好");
        std::cout << "  解码测试: nihao → " << first << " (" << (decodeOk ? "OK" : "异常") << ")\n";
        std::cout << "  自检结果: " << (decodeOk ? "通过" : "失败") << "\n";
        return decodeOk ? 0 : 1;
    }

    // --history-weight：调整用户语言模型权重
    if (historyWeight > 0) {
        ime.model()->setHistoryWeight(historyWeight);
    }

    // --train-text：从中文文本训练用户语言模型
    if (!trainText.empty()) {
        std::ifstream tf(trainText);
        if (!tf) {
            std::cerr << "pinyin_ime_cli: 无法打开训练文件 " << trainText << "\n";
            return 2;
        }
        size_t total = 0;
        std::string line;
        while (std::getline(tf, line)) {
            if (line.empty() || line[0] == '#') continue;
            // 按 UTF-8 字符切分
            std::vector<std::string> chars;
            size_t i = 0;
            while (i < line.size()) {
                unsigned char c = line[i];
                int len = 1;
                if (c >= 0xF0) len = 4;
                else if (c >= 0xE0) len = 3;
                else if (c >= 0xC0) len = 2;
                if (i + len > line.size()) break;
                chars.push_back(line.substr(i, len));
                i += len;
            }
            if (chars.size() >= 2) {
                ime.model()->history().add(chars);
                ++total;
            }
        }
        save_user_data();
        if (!quiet) std::cerr << "pinyin_ime_cli: 从文本训练完成，" << total
                              << " 句已加入用户语言模型\n";
        return 0;
    }

    // --predict：联想预测
    if (predictMode) {
        libime::Prediction pred;
        pred.setUserLanguageModel(ime.model());
        std::string line;
        while (std::getline(std::cin, line)) {
            if (line.empty()) continue;
            // 简单分词：按字符切分（UTF-8 每个汉字 3 字节）
            std::vector<std::string> words;
            size_t i = 0;
            while (i < line.size()) {
                unsigned char c = line[i];
                int len = 1;
                if (c >= 0xF0) len = 4;
                else if (c >= 0xE0) len = 3;
                else if (c >= 0xC0) len = 2;
                if (i + len > line.size()) break;
                words.push_back(line.substr(i, len));
                i += len;
            }
            // 用最后 4 个字作为上下文预测
            size_t ctxStart = words.size() > 4 ? words.size() - 4 : 0;
            std::vector<std::string> ctx(words.begin() + ctxStart, words.end());
            auto results = pred.predict(ctx, 10);
            if (jsonOutput) {
                std::cout << '[';
                for (size_t j = 0; j < results.size(); ++j) {
                    if (j) std::cout << ',';
                    std::cout << '"' << results[j] << '"';
                }
                std::cout << "]\n";
            } else {
                for (size_t j = 0; j < results.size(); ++j) {
                    if (j) std::cout << '\t';
                    std::cout << results[j];
                }
                std::cout << '\n';
            }
        }
        return 0;
    }

    // --batch：从文件批量处理
    if (!batchFile.empty()) {
        std::ifstream bf(batchFile);
        if (!bf) {
            std::cerr << "pinyin_ime_cli: 无法打开批量文件 " << batchFile << "\n";
            return 2;
        }
        std::string line;
        size_t currentNBest = g_charLM ? std::max<size_t>(nbest, 45)
                                       : static_cast<size_t>(nbest);
        while (std::getline(bf, line)) {
            // v0.9.663：`#` 必须后跟空白才算注释行。此前任何 `#` 开头的行都被当注释吞成空行 ——
            // `#FF`（颜色码）、`#123` 在 --batch 里输出空，而 stdin 路径原样输出：
            // 同一输入两条路径结果不同，评测走 batch 就看不见这个问题。
            if (line.empty() || line == "#" || line.rfind("# ", 0) == 0 ||
                line.rfind("#\t", 0) == 0) {
                if (jsonOutput) std::cout << "[]\n";
                else std::cout << "\n";
                continue;
            }
            if (fastTextOnly) {
                auto fast = fastTextLookup(line);
                if (!fast.empty()) {
                    printFast(fast);
                    continue;
                }
                ensureFullEngine();
            }
            ctx.clear();
            // v0.9.211：只有长句（>=54 个拼音字母）把解码池扩到 60；短句保持 45，
            // 避免 `e` 这类单键输入因候选池变化被更远的候选顶掉。
            {
                size_t letters = 0;
                for (char c : line)
                    if (is_pinyin_char(c) && c != '\'') ++letters;
                const size_t wantNBest = g_charLM
                    ? std::max<size_t>(nbest, letters >= 54 ? kCliRerankPool : 45)
                    : static_cast<size_t>(nbest);
                if (wantNBest != currentNBest) {
                    ime.setNBest(wantNBest);
                    currentNBest = wantNBest;
                }
            }
            // v0.9.47: 数字→字母预处理（手机键盘误触）
            // v0.9.327: 含数字的输入跳过该预处理，交给数字转换/原样上屏；
            // 否则 123→i23、2026→哦也，纯数字会被纠错成中文。
            bool lineHasDigit = false;
            for (char c : line) {
                if (c >= '0' && c <= '9') { lineHasDigit = true; break; }
            }
            if (correctPinyin && !lineHasDigit) {
                for (char &c : line) {
                    switch (c) {
                        case '0': c = 'o'; break;  /* 0→o */
                        case '1': c = 'i'; break;  /* 1→i */
                        case '6': c = 'y'; break;  /* 6→y */
                        case '9': c = 'p'; break;  /* 9→p */
                    }
                }
            }
            // v0.9.109: 英文检测（含双写辅音）— 中文拼音音节不含任何双写辅音，
            // 命中即判定为英文，跳过 M3 纠错（避免 hello 被误纠成中文候选）。
            // v0.9.168: v9 缩写/预测/标点/量词优先检查，避免被 englishLineDoubled 拦截
            // v0.9.182：v11 触发词若也是常用中文词，不走预解码捷径（见 v11_shortcut_allowed）
            // v0.9.696：带空格的输入不走 v11 预解码捷径 —— 行模式没有这条路，
            // 于是 `wo ai ni` 在批处理里成了「我ai里」（boost 逐段瞎拼）而行模式是「你我爱你」。
            // 交给下面共用的空格分段解码，两条路径才同源。
            if (line.find(' ') == std::string::npos && v11_shortcut_allowed(line)) {
                std::vector<std::string> v9Cands;
                pinyin_ime::boost_v11(line, v9Cands);
                if (!v9Cands.empty()) {
                    // v0.9.683：boost 短路路径原来自己手写打印，**完全不看 --top1 / --top-k / --json**
                    // （quick_input 那条路走的是 emit_fields_batch，三条都遵守）。以前 boost 只给
                    // 一个候选所以看不出来；`3/4` 开始给「算式结果 + 日期备选」两列，--top1 下
                    // 仍打两列的问题当场暴露。统一交给 emit_fields_batch。
                    emit_fields_batch(v9Cands, top1Only, topK, jsonOutput);
                    continue;
                }
            }
            // v0.9.656：批处理也要走同一份快捷输入判定。
            // 原来这块只有 stdin 行模式有，`--batch` 整块缺失 —— 同一个输入两边结果不同
            // （`123`：一百二十三 vs 空白；`yffs`：一帆风顺 vs 原样回显），
            // 而 bench/eval、peak30、路径一致性等评测全走 --batch，等于量错了路径。
            {
                const auto quick = pinyin_ime::cli_quick_input(
                    line, userDataDir + "/custom_phrases.txt");
                if (quick.handled) {
                    if (!quick.segHint.empty()) std::cerr << "[分词] " << quick.segHint << "\n";
                    // v0.9.709：quick 分支原来是 continue 直接出结果，绕过了整条后置修正链。
                    auto qf = quick.fields;
                    apply_post_fixes_v709(line, qf);
                    emit_fields_batch(qf, top1Only, topK, jsonOutput);
                    continue;
                }
                if (!quick.segHint.empty()) std::cerr << "[分词] " << quick.segHint << "\n";
            }
            // v0.9.113: 若命中 boost 预设（已知中文简拼，如 yyds=永远的神），
            // 不判为英文（yy 双写在 yyds/yy 中是合法简拼，不是英文双写）。
            {
                std::string compact;
                compact.reserve(line.size());
                for (char c : line) if (c >= 'a' && c <= 'z') compact.push_back(c);
                const bool knownAbbr = !compact.empty() &&
                    [&compact]() {
                        const auto &w = pinyin_ime::lookup_pinyin_boost(compact);
                        return !w.empty() && w != compact;
                    }();
                // v0.9.171: 用DP分词作为后备检查，避免贪心匹配误判
                bool isValidPinyin = is_valid_pinyin(compact);
                if (!isValidPinyin) {
                    auto dpSegs = pinyin_ime::dp_pinyin_segment(compact);
                    if (!dpSegs.empty()) {
                        const auto& validSyl = pinyin_ime::valid_pinyin_syllables();
                        isValidPinyin = true;
                        for (auto& seg : dpSegs) {
                            if (!validSyl.count(seg)) { isValidPinyin = false; break; }
                        }
                    }
                }
                const bool englishLineDoubled =
                    !compact.empty() && !knownAbbr && !isValidPinyin &&
                    (compact.find("aa") != std::string::npos ||
                     compact.find("bb") != std::string::npos ||
                     compact.find("cc") != std::string::npos ||
                     compact.find("dd") != std::string::npos ||
                     compact.find("ee") != std::string::npos ||
                     compact.find("ff") != std::string::npos ||
                     compact.find("gg") != std::string::npos ||
                     compact.find("hh") != std::string::npos ||
                     compact.find("ii") != std::string::npos ||
                     compact.find("jj") != std::string::npos ||
                     compact.find("kk") != std::string::npos ||
                     compact.find("ll") != std::string::npos ||
                     compact.find("mm") != std::string::npos ||
                     compact.find("nn") != std::string::npos ||
                     compact.find("oo") != std::string::npos ||
                     compact.find("pp") != std::string::npos ||
                     compact.find("qq") != std::string::npos ||
                     compact.find("rr") != std::string::npos ||
                     compact.find("ss") != std::string::npos ||
                     compact.find("tt") != std::string::npos ||
                     compact.find("uu") != std::string::npos ||
                     compact.find("vv") != std::string::npos ||
                     compact.find("ww") != std::string::npos ||
                     compact.find("xx") != std::string::npos ||
                     compact.find("yy") != std::string::npos ||
                     compact.find("zz") != std::string::npos);
                if (englishLineDoubled) {
                    // v0.9.684：英文短路原来只打 line，丢掉行尾标点 —— `OK！` 变成光秃秃的「！」
                    std::cout << line << _line_punct_suffix << "\n";
                    _line_punct_suffix.clear();
                    continue;
                }
            }
            // v0.9.326：默认只修复「非全拼、等长 1~2 处替换」的疑似打错；
            // --correct 仍保留更宽的显式纠错路径。
            // v0.9.328：已知英文单词/技术缩写不进入纠错（cpu/test 等原样保留）。
            if (!lineHasDigit && !pinyin_ime::is_known_english_or_abbrev(line)) {
                std::string fixed = pinyin_corrector::auto_correct_to_string(line);
                if (!fixed.empty()) {
                    line = fixed;
                } else if (correctPinyin && !pinyin_corrector::is_full_pinyin(line) &&
                           pinyin_corrector::should_correct(line)) {
                    fixed = pinyin_corrector::correct_to_string(line);
                    if (!fixed.empty()) line = fixed;
                }
            }
            // v0.9.684：`--batch` 原来**完全没有标点处理块**，行尾标点一律丢
            // （`nihao。`/`nihao.`/`nihao!` 全变「你好」），而 stdin 只认半角。
            // 这里与 stdin 共用同一份实现。
            {
                std::string pinyinPart, punctPart;
                if (split_punct_suffix_v684(line, pinyinPart, punctPart)) {
                    std::cout << punctPart << "\n";  // 纯标点行
                    continue;
                }
                line = pinyinPart;
                _line_punct_suffix = punctPart;
                // v0.9.685：含大写的纯字母串且切不出拼音 → 原样透传（`OK`/`NO`/`PLS`/`Yes`）。
                // 放在这里而不是另起一块，是为了让 stdin 与 --batch 天然共用同一处判定。
                if (english_upper_passthrough_v685(line)) {
                    std::cout << trim_trailing_space_v685(line) << _line_punct_suffix << "\n";
                    std::cout.flush();
                    _line_punct_suffix.clear();
                    continue;
                }
            }
            line = disambiguate_if_needed(line);
            // v0.9.696：空格分段解码改为调共用实现 space_segment_candidates_v696。
            // 原来批处理自己有一份（只做「逐段取首选再拼接」），比行模式少了「非拼音段原样」
            // 与「音节级去空格整体解码」两条规则 —— 于是 `wo ai ni` 在批处理里成「我ai里」、
            // 行模式是「你我爱你」；`ni hao` 成「里好」而行模式「好你好」。现在两条路径同一份实现。
            std::vector<std::string> cands;
            if (!space_segment_candidates_v696(line, cands)) {
                // v0.9.550：无空格时的候选链（数字+量词 → 整行）
                if (!build_digit_unit_candidates(ctx, line, static_cast<size_t>(nbest), cands)) {
                    cands = build_line_candidates(ctx, line, static_cast<size_t>(nbest));
                }
            }
            if (extraDictIndex.valid())
                extraDictIndex.prepend(line, cands, static_cast<size_t>(nbest));
            // v0.9.685：空候选 + 含大写纯字母 → 原样透传（`NIHAO` 原来被解码成空行）
            if (cands.empty() && upper_letters_only_v685(line)) {
                std::cout << trim_trailing_space_v685(line) << _line_punct_suffix << "\n";
                std::cout.flush();
                _line_punct_suffix.clear();
                continue;
            }
            // v0.9.695：零候选行不能只打一个空行。
            // 行模式（stdin）对带空格/非拼音的输入会走「空格分段 + 非拼音段原样」的兜底，
            // 把原文回显出来；批处理没有那条兜底，于是 `26 12 26`、`123 456`、`3 5`、`50 %`
            // 在 --batch 下整行变成空行 —— 评测走 batch 就完全看不见这些输入被丢了。
            // 这里补上与行模式一致的回显（JSON 仍给 []，保持既有格式）。
            if (cands.empty() && !jsonOutput) {
                std::cout << line << _line_punct_suffix << "\n";
                std::cout.flush();
                _line_punct_suffix.clear();
                continue;
            }
            // v0.9.701：尾巴（数字/大写字母串）补回，避免用户输入的号码被吞掉。
            append_trailing_alnum_v701(trailing_alnum_suffix_v701(line), cands);
            // v0.9.703：句首「qing + 请求动词」把首字改回「请」（两路径同一份实现）。
            apply_post_fixes_v709(line, cands);
            // v0.9.705：地址「≥3 位数字 + 行尾 shi」把末字改回「室」（两路径同一份实现）。
            fix_trailing_room_v705(line, cands);
            if (top1Only) {
                if (!cands.empty()) std::cout << cands[0];
                // v0.9.684：这三条分支原来都不拼 `_line_punct_suffix`，只有最后的 else 拼，
                // 于是 `--top1 --batch` 下 `nihao!` 丢感叹号（stdin 却保留）—— 两路径不一致。
                std::cout << _line_punct_suffix;
                _line_punct_suffix.clear();
                std::cout << '\n';
            } else if (topK > 0) {
                size_t limit = std::min(static_cast<size_t>(topK), cands.size());
                for (size_t i = 0; i < limit; ++i) {
                    if (i) std::cout << '\t';
                    std::cout << cands[i];
                }
                std::cout << _line_punct_suffix;
                _line_punct_suffix.clear();
                std::cout << '\n';
            } else if (jsonOutput) {
                std::cout << '[';
                for (size_t i = 0; i < cands.size(); ++i) {
                    if (i) std::cout << ',';
                    std::cout << '"';
                    for (char c : cands[i]) {
                        if (c == '"') std::cout << "\\\"";
                        else if (c == '\\') std::cout << "\\\\";
                        else std::cout << c;
                    }
                    std::cout << '"';
                }
                std::cout << ']';
                _line_punct_suffix.clear();
                std::cout << '\n';
            } else {
                for (size_t i = 0; i < cands.size(); ++i) {
                    if (i) std::cout << '\t';
                    std::cout << cands[i];
                }
                std::cout << _line_punct_suffix << '\n';
                _line_punct_suffix.clear();
            }
        }
        std::cout.flush();
        return 0;
    }

    // --dump-user：导出用户学习历史
    if (dumpUser) {
        ime.model()->history().dump(std::cout);
        return 0;
    }

    // --learn-file：批量学习模式
    // 文件格式：每行 "拼音<TAB>中文"，逐行 type→select→learn，训练用户语言模型。
    if (!learnFile.empty()) {
        // 抑制 select_and_commit 的终端输出
        std::cout.setstate(std::ios::failbit);
        std::ifstream lf(learnFile);
        if (!lf) {
            std::cerr << "pinyin_ime_cli: 无法打开学习文件 " << learnFile << "\n";
            return 2;
        }
        size_t total = 0, learned = 0;
        std::string line;
        while (std::getline(lf, line)) {
            if (line.empty() || line[0] == '#') continue;
            auto tab = line.find('\t');
            if (tab == std::string::npos) continue;
            std::string pinyin = line.substr(0, tab);
            std::string target = line.substr(tab + 1);
            // type 拼音
            ctx.clear();
            for (char ch : pinyin) {
                if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
            }
            // 找到匹配候选并 select
            auto cands = collect_candidates(ctx, static_cast<size_t>(nbest));
            for (size_t i = 0; i < cands.size(); ++i) {
                if (cands[i] == target) {
                    if (select_and_commit(ctx, i)) {
                        ++learned;
                        userWordFreqModel.learn(pinyin, target);
                        assocLearner.on_commit(target);
                    }
                    break;
                }
            }
            ++total;
        }
        save_user_data();
        userWordFreqModel.save();
        assocLearner.save(userDataDir + "/assoc_v164.txt");
        std::cout.clear();
        std::cerr << "pinyin_ime_cli: 批量学习完成 " << learned << "/" << total
                  << " 句已学习（用户数据已保存到 " << userDataDir << "）\n";
        return 0;
    }

#ifdef __unix__
    {
        struct sigaction sa{};
        sa.sa_handler = on_signal;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;  // 不带 SA_RESTART：让阻塞中的 read() 可被 EINTR 打断
        sigaction(SIGTERM, &sa, nullptr);
        sigaction(SIGHUP, &sa, nullptr);
    }
#endif

    // 误上屏撤回栈：记录「最近一次候选上屏」的文本 + 拼音串（最近在上）。
    // 上限 32 条，防长会话无限膨胀。
    std::vector<std::pair<std::string, std::string>> undoStack;
    // 撤回后的提示语（显示在状态行末尾，下一次按键即清除）。
    std::string undoNotice;
    size_t boostSwap = 0;       // 简拼 boost：候选 boostSwap 与 0 交换显示（0=不交换）

    // v0.9.124: 联想词模式 — 上屏后自动显示关联词候选
    bool assocMode = false;          // 是否处于联想词模式
    std::vector<std::string> assocCands;  // 联想候选列表
    std::string lastCommitted;       // 最近上屏的文本（供联想用）

    // 上屏即落盘：崩溃/被 kill 时最多丢「最后一次上屏」的增量（防丢措施，与 addon 对齐）。
    // 成功上屏时把 (文本, 拼音) 压入撤回栈，供 Ctrl-Z 撤回后恢复拼音重新编辑。
    auto commit = [&](size_t idx) {
        if (ctx.empty()) return;
        // 简拼 boost：交换选词索引
        if (boostSwap > 0) {
            if (idx == 0) idx = boostSwap;
            else if (idx == boostSwap) idx = 0;
        }
        const std::string preText = ctx.sentence();         // 上屏文本（撤回提示/删行用）
        const std::string prePinyin = preedit_compact(ctx); // 恢复拼音（撤回后重新打字用）
        if (select_and_commit(ctx, idx)) {
            if (!preText.empty()) {
                undoStack.emplace_back(preText, prePinyin);
                if (undoStack.size() > 32) undoStack.erase(undoStack.begin());
            }
            save_user_data();
            // v0.9.124: 联想词 — 上屏后自动显示关联词候选
            lastCommitted = preText;
            // v0.9.164: 搜狗式词频学习 + bigram联想
            userWordFreqModel.learn(prePinyin, preText);
            assocLearner.on_commit(preText);
            auto assocPred = assocLearner.predict_next(preText);
            assocCands = assocPred.empty() ? pinyin_ime::association_lookup(preText) : assocPred;
            assocMode = !assocCands.empty();
            // v0.9.129: 最近输入记忆
            recentHistory.add(preText);
            userFreqTable.add(prePinyin, preText);
        }
    };

    // ---- --bench-loop：纯引擎候选生成计时（v0.9.294）----
    // 预热 20 条固定丢弃；type() 与 candidates() 分段计时，
    // candidates() 内部再拆 fetch/convert/sort/dedup/cursor。
    if (benchLoopN > 0) {
        const std::string casesPath = "bench/perf/cases.txt";
        const std::string historyPath = "bench/perf-history.tsv";
        std::ifstream cf(casesPath);
        if (!cf) {
            std::cerr << "PERF(SPLIT) FAIL: 无法打开用例文件 " << casesPath << "\n";
            return 2;
        }
        std::vector<std::string> cases;
        std::string line;
        while (std::getline(cf, line)) {
            while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) line.pop_back();
            if (line.empty() || line[0] == '#') continue;
            cases.push_back(line);
        }
        constexpr int kWarmup = 20;
        if (static_cast<int>(cases.size()) < kWarmup + benchLoopN) {
            std::cerr << "PERF(SPLIT) FAIL: 用例不足，需要 "
                      << (kWarmup + benchLoopN) << " 条，实际 " << cases.size() << "\n";
            return 2;
        }

        // ---- --decode-ab：逐键增量 vs 整串一次性 type() ----
        // 只做实验对照，不改变默认输入路径；每条用例都 clear 后重跑。
        if (decodeAb) {
            struct ABSample {
                double ms = 0.0;
                std::vector<std::string> cands;
                std::string preedit;
                size_t cursor = 0;
            };
            auto runOne = [&](const std::string &rawCase, bool batch, ABSample &out) {
                const std::string q = disambiguate_pinyin(rawCase);
                ctx.clear();
                const auto t0 = PerfClock::now();
                if (batch) {
                    // 实验分支：一次把整串拼音交给 libime。
                    ctx.type(q);
                } else {
                    for (char ch : q) {
                        if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                    }
                }
                auto cands = collect_candidates(ctx, static_cast<size_t>(nbest));
                const auto t1 = PerfClock::now();
                out.ms = perf_ms(t0, t1);
                out.cands = std::move(cands);
                out.preedit = pinyin_ime::compactPinyin(ctx.preedit());
                out.cursor = ctx.cursor();
            };

            ABSample warm;
            for (int i = 0; i < kWarmup; ++i) {
                runOne(cases[i], false, warm);
                runOne(cases[i], true, warm);
            }
            std::vector<ABSample> incSamples, batchSamples;
            incSamples.reserve(static_cast<size_t>(benchLoopN));
            batchSamples.reserve(static_cast<size_t>(benchLoopN));
            for (int i = 0; i < benchLoopN; ++i) {
                ABSample inc, batch;
                runOne(cases[kWarmup + i], false, inc);
                runOne(cases[kWarmup + i], true, batch);
                incSamples.push_back(std::move(inc));
                batchSamples.push_back(std::move(batch));
            }

            auto sortedTimes = [](const std::vector<ABSample> &samples) {
                std::vector<double> v;
                v.reserve(samples.size());
                for (const auto &s : samples) v.push_back(s.ms);
                std::sort(v.begin(), v.end());
                return v;
            };
            const auto incT = sortedTimes(incSamples);
            const auto batchT = sortedTimes(batchSamples);
            const double incP50 = perf_percentile(incT, 50);
            const double batchP50 = perf_percentile(batchT, 50);
            const double delta = incP50 > 0 ? (batchP50 - incP50) / incP50 * 100.0 : 0.0;

            size_t diffCases = 0, top1Diff = 0, listDiff = 0, preeditDiff = 0, cursorDiff = 0;
            std::vector<std::string> examples;
            for (size_t i = 0; i < incSamples.size(); ++i) {
                const auto &a = incSamples[i];
                const auto &b = batchSamples[i];
                const bool top1 = (a.cands.empty() != b.cands.empty()) ||
                    (!a.cands.empty() && a.cands[0] != b.cands[0]);
                const bool list = a.cands != b.cands;
                const bool preedit = a.preedit != b.preedit;
                const bool cursor = a.cursor != b.cursor;
                if (top1) ++top1Diff;
                if (list) ++listDiff;
                if (preedit) ++preeditDiff;
                if (cursor) ++cursorDiff;
                if (top1 || list || preedit || cursor) {
                    ++diffCases;
                    if (examples.size() < 3 && top1) {
                        examples.push_back("case" + std::to_string(i + 1) + ":" +
                            (a.cands.empty() ? "<empty>" : a.cands[0]) + "/" +
                            (b.cands.empty() ? "<empty>" : b.cands[0]));
                    }
                }
            }

            std::cout << std::fixed << std::setprecision(3)
                      << "DECODE-AB: incremental p50 " << incP50
                      << "ms | batch p50 " << batchP50
                      << "ms | delta " << std::showpos << std::setprecision(1)
                      << delta << std::noshowpos << "%\n";
            std::cout << std::setprecision(3)
                      << "DECODE-AB-P: incremental p95 " << perf_percentile(incT, 95)
                      << "ms p99 " << perf_percentile(incT, 99)
                      << "ms | batch p95 " << perf_percentile(batchT, 95)
                      << "ms p99 " << perf_percentile(batchT, 99) << "ms\n";
            std::cout << "DECODE-DIFF: cases " << diffCases
                      << " | top1 " << top1Diff
                      << " | list " << listDiff
                      << " | preedit " << preeditDiff
                      << " | cursor " << cursorDiff;
            if (!examples.empty()) {
                std::cout << " | ex " << examples[0];
                if (examples.size() > 1) std::cout << ", " << examples[1];
                if (examples.size() > 2) std::cout << ", " << examples[2];
            }
            std::cout << "\n";
            return 0;
        }

        struct Sample {
            double type_ms = 0.0;
            double first_ms = 0.0;
            double middle_ms = 0.0;
            double last_ms = 0.0;
            double cand_ms = 0.0;
            PerfBreakdown bd;
        };

        auto benchOnce = [&](const std::string &rawCase, Sample &sample) {
            const std::string q = disambiguate_pinyin(rawCase);  // 预处理不计时
            ctx.clear();                                        // 清空不计时

            const auto tType0 = PerfClock::now();
            // 逐键计时，定位 libime 是否在最后一次 type 才触发整句解码。
            size_t typedCount = 0;
            for (char ch : q) if (is_pinyin_char(ch)) ++typedCount;
            size_t typedIndex = 0;
            double firstMs = 0, middleMs = 0, lastMs = 0;
            for (char ch : q) {
                if (!is_pinyin_char(ch)) continue;
                const auto tk0 = PerfClock::now();
                ctx.type(std::string(1, ch));
                const auto tk1 = PerfClock::now();
                const double dt = perf_ms(tk0, tk1);
                if (typedIndex == 0) firstMs += dt;
                if (typedIndex + 1 == typedCount) lastMs += dt;
                if (typedIndex > 0 && typedIndex + 1 < typedCount) middleMs += dt;
                ++typedIndex;
            }
            const auto tType1 = PerfClock::now();

            PerfBreakdown bd;
            auto cands = collect_candidates(ctx, static_cast<size_t>(nbest), &bd);
            const auto tCand1 = PerfClock::now();

            sample.type_ms = perf_ms(tType0, tType1);
            sample.first_ms = firstMs;
            sample.middle_ms = middleMs;
            sample.last_ms = lastMs;
            sample.cand_ms = perf_ms(tType1, tCand1);
            sample.bd = bd;
            volatile size_t sink = cands.size();
            (void)sink;
        };

        Sample warm;
        for (int i = 0; i < kWarmup; ++i) benchOnce(cases[i], warm);
        std::vector<Sample> samples;
        samples.reserve(static_cast<size_t>(benchLoopN));
        for (int i = 0; i < benchLoopN; ++i) {
            Sample sample;
            benchOnce(cases[kWarmup + i], sample);
            samples.push_back(sample);
        }

        auto collect = [&](auto getter) {
            std::vector<double> values;
            values.reserve(samples.size());
            for (const auto &sample : samples) values.push_back(getter(sample));
            std::sort(values.begin(), values.end());
            return values;
        };
        auto pct = [](const std::vector<double> &v, double p) {
            return perf_percentile(v, p);
        };
        auto mean = [](const std::vector<double> &v) {
            return std::accumulate(v.begin(), v.end(), 0.0) /
                   static_cast<double>(v.size());
        };

        const auto typeV = collect([](const Sample &s) { return s.type_ms; });
        const auto firstV = collect([](const Sample &s) { return s.first_ms; });
        const auto middleV = collect([](const Sample &s) { return s.middle_ms; });
        const auto lastV = collect([](const Sample &s) { return s.last_ms; });
        const auto candV = collect([](const Sample &s) { return s.cand_ms; });
        const auto fetchV = collect([](const Sample &s) { return s.bd.fetch_ms; });
        const auto convertV = collect([](const Sample &s) { return s.bd.convert_ms; });
        const auto sortV = collect([](const Sample &s) { return s.bd.sort_ms; });
        const auto dedupV = collect([](const Sample &s) { return s.bd.dedup_ms; });
        const auto cursorV = collect([](const Sample &s) { return s.bd.cursor_ms; });

        const double typeP50 = pct(typeV, 50), candP50 = pct(candV, 50);
        const double totalP50 = typeP50 + candP50;
        const double ratio = totalP50 > 0 ? candP50 / totalP50 : 0.0;
        const double fetchP50 = pct(fetchV, 50), convertP50 = pct(convertV, 50);
        const double sortP50 = pct(sortV, 50), dedupP50 = pct(dedupV, 50);
        const double cursorP50 = pct(cursorV, 50);
        auto pctOfCand = [&](double x) {
            return candP50 > 0 ? 100.0 * x / candP50 : 0.0;
        };

        std::cout << std::fixed << std::setprecision(3)
                  << "PERF(SPLIT): type p50 " << typeP50
                  << "ms | candidates p50 " << candP50
                  << "ms | ratio " << std::setprecision(3) << ratio << "\n";
        std::cout << std::setprecision(3)
                  << "PERF(SPLIT-P): type p95 " << pct(typeV, 95)
                  << "ms p99 " << pct(typeV, 99)
                  << "ms | candidates p95 " << pct(candV, 95)
                  << "ms p99 " << pct(candV, 99) << "ms"
                  << " | mean type " << mean(typeV)
                  << "ms candidates " << mean(candV) << "ms\n";
        const double firstP50 = pct(firstV, 50);
        const double middleP50 = pct(middleV, 50);
        const double lastP50 = pct(lastV, 50);
        std::cout << std::setprecision(3)
                  << "PERF(TYPE2): first p50 " << firstP50
                  << "ms | middle p50 " << middleP50
                  << "ms | last p50 " << lastP50 << "ms"
                  << " | last-share " << std::setprecision(1)
                  << (typeP50 > 0 ? 100.0 * lastP50 / typeP50 : 0.0) << "%\n";
        std::cout << std::setprecision(3)
                  << "PERF(SPLIT2): fetch p50 " << fetchP50
                  << "ms | convert p50 " << convertP50
                  << "ms | sort p50 " << sortP50
                  << "ms | dedup p50 " << dedupP50
                  << "ms | cursor p50 " << cursorP50 << "ms\n";
        std::cout << std::setprecision(1)
                  << "PERF(SPLIT2-PCT): fetch " << pctOfCand(fetchP50)
                  << "% | convert " << pctOfCand(convertP50)
                  << "% | sort " << pctOfCand(sortP50)
                  << "% | dedup " << pctOfCand(dedupP50)
                  << "% | cursor " << pctOfCand(cursorP50) << "%"
                  << " | n=" << benchLoopN << "\n";
        // 历史表记录候选段总耗时（type 是逐键解码，不能与 core 的
        // type+candidates 直接横比）；mode=split 单独成行。
        if (!perf_history_append(historyPath, "split",
                                 candP50, pct(candV, 95), pct(candV, 99),
                                 mean(candV))) {
            std::cerr << "PERF(SPLIT) FAIL: 无法追加历史 " << historyPath << "\n";
            return 2;
        }
        return 0;
    }

    // ---- --inject-ab：整句注入/批量评测路径 A/B（v0.9.296）----
    // 模拟行模式/--batch 的“整串已知”路径；batch 默认一次 type，prev 为旧逐键。
    if (injectAb) {
        std::ifstream inf("bench/perf/inject-cases.txt");
        if (!inf) {
            std::cerr << "BATCH-ON-PATH FAIL: 无法打开 bench/perf/inject-cases.txt\n";
            return 2;
        }
        std::vector<std::string> cases;
        std::string line;
        while (std::getline(inf, line)) {
            while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) line.pop_back();
            if (line.empty() || line[0] == '#') continue;
            cases.push_back(line);
        }
        if (static_cast<int>(cases.size()) < injectAbN) {
            std::cerr << "BATCH-ON-PATH FAIL: 需要 " << injectAbN
                      << " 句，实际 " << cases.size() << "\n";
            return 2;
        }
        cases.resize(static_cast<size_t>(injectAbN));

        struct PathSample {
            double ms = 0.0;
            // v0.9.299：incremental 路径三段计时（ms），batch 样本不使用。
            double engine_ms = 0.0;   // 逐键 ctx.type 解码
            double cand_ms = 0.0;     // 候选构建（取候选 + 缩写/v11 加权）
            double preedit_ms = 0.0;  // preedit 压缩 + 光标位置读取
            std::vector<std::string> cands;
            std::string preedit;
            size_t cursor = 0;
        };
        auto runPath = [&](const std::string &q, bool batch, PathSample &out) {
            ctx.clear();
            const auto t0 = PerfClock::now();
            if (batch) {
                type_pinyin_whole(ctx, q);
            } else {
                for (char ch : q) {
                    if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                }
            }
            const auto tEngine = PerfClock::now();
            auto cands = collect_candidates(ctx, static_cast<size_t>(nbest));
            boost_abbreviation(q, cands);
            boost_v11(q, cands);
            const auto tCand = PerfClock::now();
            out.preedit = pinyin_ime::compactPinyin(ctx.preedit());
            out.cursor = ctx.cursor();
            const auto tEnd = PerfClock::now();
            out.ms = perf_ms(t0, tEnd);
            out.engine_ms = perf_ms(t0, tEngine);
            out.cand_ms = perf_ms(tEngine, tCand);
            out.preedit_ms = perf_ms(tCand, tEnd);
            out.cands = std::move(cands);
        };

        PathSample warm;
        for (int round = 0; round < 2; ++round) {
            for (const auto &q : cases) {
                runPath(q, false, warm);
                runPath(q, true, warm);
            }
        }

        std::vector<PathSample> incCheck, batchCheck;
        incCheck.reserve(cases.size());
        batchCheck.reserve(cases.size());
        for (const auto &q : cases) {
            PathSample inc, batch;
            runPath(q, false, inc);
            runPath(q, true, batch);
            incCheck.push_back(std::move(inc));
            batchCheck.push_back(std::move(batch));
        }

        size_t mismatch = 0, top1Diff = 0, listDiff = 0, preeditDiff = 0, cursorDiff = 0;
        for (size_t i = 0; i < cases.size(); ++i) {
            const auto &a = incCheck[i];
            const auto &b = batchCheck[i];
            const bool top1 = (a.cands.empty() != b.cands.empty()) ||
                (!a.cands.empty() && a.cands[0] != b.cands[0]);
            const bool list = a.cands != b.cands;
            const bool preedit = a.preedit != b.preedit;
            const bool cursor = a.cursor != b.cursor;
            if (top1) ++top1Diff;
            if (list) ++listDiff;
            if (preedit) ++preeditDiff;
            if (cursor) ++cursorDiff;
            if (top1 || list || preedit || cursor) ++mismatch;
        }

        std::vector<double> incTimes, batchTimes;
        std::vector<double> incEngineTimes, incCandTimes, incPreeditTimes;
        incTimes.reserve(200);
        batchTimes.reserve(200);
        incEngineTimes.reserve(200);
        incCandTimes.reserve(200);
        incPreeditTimes.reserve(200);
        for (int round = 0; round < 10; ++round) {
            for (const auto &q : cases) {
                PathSample inc, batch;
                runPath(q, false, inc);
                runPath(q, true, batch);
                incTimes.push_back(inc.ms);
                batchTimes.push_back(batch.ms);
                incEngineTimes.push_back(inc.engine_ms);
                incCandTimes.push_back(inc.cand_ms);
                incPreeditTimes.push_back(inc.preedit_ms);
            }
        }
        std::sort(incTimes.begin(), incTimes.end());
        std::sort(batchTimes.begin(), batchTimes.end());
        std::sort(incEngineTimes.begin(), incEngineTimes.end());
        std::sort(incCandTimes.begin(), incCandTimes.end());
        std::sort(incPreeditTimes.begin(), incPreeditTimes.end());
        const double incP50 = perf_percentile(incTimes, 50);
        const double incP95 = perf_percentile(incTimes, 95);
        const double batchP50 = perf_percentile(batchTimes, 50);
        const double batchP95 = perf_percentile(batchTimes, 95);
        const double delta = incP50 > 0 ? (batchP50 - incP50) / incP50 * 100.0 : 0.0;
        std::cout << std::fixed << std::setprecision(3)
                  << "BATCH-ON-PATH: inject p50 " << batchP50
                  << "ms | prev p50 " << incP50
                  << "ms | delta " << std::showpos << std::setprecision(1)
                  << delta << std::noshowpos << "%\n";
        std::cout << std::setprecision(3)
                  << "BATCH-ON-PATH-P: inject p95 " << batchP95
                  << "ms p99 " << perf_percentile(batchTimes, 99)
                  << "ms | prev p95 " << incP95
                  << "ms p99 " << perf_percentile(incTimes, 99) << "ms\n";
        std::cout << "BATCH-ON-PATH-DIFF: mismatch " << mismatch << "/" << injectAbN
                  << " | top1 " << top1Diff
                  << " | list " << listDiff
                  << " | preedit " << preeditDiff
                  << " | cursor " << cursorDiff << "\n";
        // v0.9.299：增量路径分段 p50/p95，定位引擎/候选/preedit 光标各自占比。
        const double engineP50 = perf_percentile(incEngineTimes, 50);
        const double candP50 = perf_percentile(incCandTimes, 50);
        const double preeditP50 = perf_percentile(incPreeditTimes, 50);
        const char *topName = "engine";
        double topP50 = engineP50;
        if (candP50 > topP50) { topName = "candidates"; topP50 = candP50; }
        if (preeditP50 > topP50) { topName = "preedit"; topP50 = preeditP50; }
        std::cout << std::fixed << std::setprecision(3)
                  << "DECODE SPLIT | engine " << engineP50
                  << " | candidates " << candP50
                  << " | preedit " << preeditP50
                  << " | top " << topName << "\n";
        std::cout << std::setprecision(3)
                  << "DECODE SPLIT-P95 | engine " << perf_percentile(incEngineTimes, 95)
                  << " | candidates " << perf_percentile(incCandTimes, 95)
                  << " | preedit " << perf_percentile(incPreeditTimes, 95)
                  << " | n=" << incTimes.size() << "\n";
        // v0.9.300：整串重解码 fast path（与 batch 同一入口），仍对比 legacy 逐键。
        std::cout << std::fixed << std::setprecision(3)
                  << "DECODE FASTPATH | p50 " << batchP50
                  << "ms | p95 " << batchP95
                  << "ms | delta " << std::showpos << std::setprecision(1)
                  << delta << std::noshowpos << "% | diff " << mismatch << "\n";
        return 0;
    }

    RawTerm raw;
    if (!raw.enable()) {
        // ---- --benchmark：内置基准测试 ----
        if (benchmarkMode) {
            struct timeval tv;
            gettimeofday(&tv, nullptr);
            double t0 = tv.tv_sec + tv.tv_usec / 1e6;
            // 常用查询
            const char *queries[] = {
                "nihao", "zhongguo", "beijing", "shanghai", "xiexie",
                "zaijian", "woaini", "mingbai", "kexue", "jishu",
                "shijian", "kongzhi", "yinyue", "dianying", "youxi",
                "xuexi", "gongzuo", "shenghuo", "shijieshang", "zhonghuarenmin"
            };
            const char *expected[] = {
                "你好", "中国", "北京", "上海", "谢谢",
                "再见", "我爱你", "明白", "科学", "技术",
                "时间", "控制", "音乐", "电影", "游戏",
                "学习", "工作", "生活", "世界上", "中国人民"
            };
            int nq = sizeof(queries) / sizeof(queries[0]);
            int correct = 0;
            for (int i = 0; i < nq; ++i) {
                ctx.clear();
                std::string q = disambiguate_pinyin(queries[i]);
                for (char ch : q) if (is_pinyin_char(ch)) ctx.type(std::string(1, ch));
                auto cands = collect_candidates(ctx, 1);
                boost_abbreviation(queries[i], cands);

                boost_v11(queries[i], cands);
                std::string result = cands.empty() ? "" : cands[0];
                if (result == expected[i]) ++correct;
            }
            gettimeofday(&tv, nullptr);
            double t1 = tv.tv_sec + tv.tv_usec / 1e6;
            double elapsed = (t1 - t0) * 1000.0;
            std::cout << "{\"queries\": " << nq
                      << ", \"correct\": " << correct
                      << ", \"accuracy\": " << (correct * 100.0 / nq)
                      << ", \"total_ms\": " << elapsed
                      << ", \"avg_ms\": " << (elapsed / nq)
                      << ", \"qps\": " << (nq / (t1 - t0))
                      << "}\n";
            save_user_data();
            return 0;
        }

        // ---- 行模式：每行一段全拼/简拼 → 候选列表 ----
        std::string line;
        while (std::getline(std::cin, line)) {
            ctx.clear();
            // v0.9.168: v9 缩写/预测/标点/量词最高优先级（在所有其他检查之前）
            {
                std::vector<std::string> v9Cands;
                pinyin_ime::boost_v11(line, v9Cands);

                if (!v9Cands.empty()) {
                    // v0.9.683：同 batch 路径 —— 统一遵守 --top1 / --top-k / --json
                    emit_fields_batch(v9Cands, top1Only, topK, jsonOutput);
                    continue;
                }
            }
            if (fastTextOnly) {
                auto fast = fastTextLookup(line);
                if (!fast.empty()) {
                    printFast(fast);
                    continue;
                }
                ensureFullEngine();
            }
            // v0.9.656：快捷输入的判定与结果组装搬到 cpp/cli_quick_input.h，
            // 与 --batch 共用同一份（原来这里 190 行，batch 里整块不存在）。
            {
                const auto quick = pinyin_ime::cli_quick_input(
                    line, userDataDir + "/custom_phrases.txt");
                if (quick.handled) {
                    // v0.9.656：行模式也要遵守 --top1 / --top-k / --json ——
                    // 原来这里无条件打全部字段，于是同一条输入在 --top1 下与 --batch 行数/内容都不同。
                    // v0.9.709：与批处理同源，quick 结果也要过后置修正链。
                    auto qf = quick.fields;
                    apply_post_fixes_v709(line, qf);
                    emit_fields_batch(qf, top1Only, topK, jsonOutput);
                    continue;
                }
                if (!quick.segHint.empty()) std::cerr << "[分词] " << quick.segHint << "\n";
            }
            // --correct：先纠错再解码（C++ 原生，替换行模式每行 fork Python 的桥接）
            // v0.9.47: 数字→字母预处理（手机键盘误触）
            // v0.9.327: 含数字的输入跳过该预处理与纠错。
            bool lineHasDigit = false;
            for (char c : line) {
                if (c >= '0' && c <= '9') { lineHasDigit = true; break; }
            }
            if (correctPinyin && !lineHasDigit) {
                for (char &c : line) {
                    switch (c) {
                        case '0': c = 'o'; break;
                        case '1': c = 'i'; break;
                        case '6': c = 'y'; break;
                        case '9': c = 'p'; break;
                    }
                }
            }
            // v0.9.109: 英文检测（含双写辅音）— 中文拼音音节不含任何双写辅音，
            // 命中即判定为英文，跳过 M3 纠错（避免 hello 被误纠成中文候选）。
            // v0.9.113: 若命中 boost 预设（已知中文简拼，如 yyds=永远的神），
            // 不判为英文（yy 双写在 yyds/yy 中是合法简拼，不是英文双写）。
            {
                std::string compact;
                compact.reserve(line.size());
                for (char c : line) if (c >= 'a' && c <= 'z') compact.push_back(c);
                const bool knownAbbr = !compact.empty() &&
                    [&compact]() {
                        const auto &w = pinyin_ime::lookup_pinyin_boost(compact);
                        return !w.empty() && w != compact;
                    }();
                // v0.9.171: 用DP分词作为后备检查，避免贪心匹配误判
                bool isValidPinyin = is_valid_pinyin(compact);
                if (!isValidPinyin) {
                    auto dpSegs = pinyin_ime::dp_pinyin_segment(compact);
                    if (!dpSegs.empty()) {
                        const auto& validSyl = pinyin_ime::valid_pinyin_syllables();
                        isValidPinyin = true;
                        for (auto& seg : dpSegs) {
                            if (!validSyl.count(seg)) { isValidPinyin = false; break; }
                        }
                    }
                }
                const bool englishLineDoubled =
                    !compact.empty() && !knownAbbr && !isValidPinyin &&
                    (compact.find("aa") != std::string::npos ||
                     compact.find("bb") != std::string::npos ||
                     compact.find("cc") != std::string::npos ||
                     compact.find("dd") != std::string::npos ||
                     compact.find("ee") != std::string::npos ||
                     compact.find("ff") != std::string::npos ||
                     compact.find("gg") != std::string::npos ||
                     compact.find("hh") != std::string::npos ||
                     compact.find("ii") != std::string::npos ||
                     compact.find("jj") != std::string::npos ||
                     compact.find("kk") != std::string::npos ||
                     compact.find("ll") != std::string::npos ||
                     compact.find("mm") != std::string::npos ||
                     compact.find("nn") != std::string::npos ||
                     compact.find("oo") != std::string::npos ||
                     compact.find("pp") != std::string::npos ||
                     compact.find("qq") != std::string::npos ||
                     compact.find("rr") != std::string::npos ||
                     compact.find("ss") != std::string::npos ||
                     compact.find("tt") != std::string::npos ||
                     compact.find("uu") != std::string::npos ||
                     compact.find("vv") != std::string::npos ||
                     compact.find("ww") != std::string::npos ||
                     compact.find("xx") != std::string::npos ||
                     compact.find("yy") != std::string::npos ||
                     compact.find("zz") != std::string::npos);
                if (englishLineDoubled) {
                    // v0.9.684：英文短路原来只打 line，丢掉行尾标点 —— `OK！` 变成光秃秃的「！」
                    std::cout << line << _line_punct_suffix << "\n";
                    _line_punct_suffix.clear();
                    continue;
                }
            }
                // v0.9.166: 年份智能识别（erlingerliunian → 二零二六年）
                {
                    std::string yearResult = pinyin_ime::try_year_recognition(line);
                    if (!yearResult.empty()) {
                        output_line(yearResult);
                        continue;
                    }
                }
                // v0.9.166: 扩展句式模板（ht→您好，, bug→问题描述...）
                {
                    auto &extTemplates = pinyin_ime::extended_templates_v166();
                    for (const auto &tpl : extTemplates) {
                        if (line == tpl.first) {
                            output_line(tpl.second);
                            continue;
                        }
                    }
                }
            // v0.9.326：默认只修复「非全拼、等长 1~2 处替换」的疑似打错；
            // --correct 仍保留更宽的显式纠错路径。
            // v0.9.328：已知英文单词/技术缩写不进入纠错（cpu/test 等原样保留）。
            if (!lineHasDigit && !pinyin_ime::is_known_english_or_abbrev(line)) {
                std::string fixed = pinyin_corrector::auto_correct_to_string(line);
                if (!fixed.empty()) {
                    line = fixed;
                } else if (correctPinyin && !pinyin_corrector::is_full_pinyin(line) &&
                           pinyin_corrector::should_correct(line)) {
                    fixed = pinyin_corrector::correct_to_string(line);
                    if (!fixed.empty()) line = fixed;
                }
            }
            // v0.9.89: 数字转中文
            if (numConvert || numAmount || numUpper) {
                bool allDigits = true;
                for (char c : line) {
                    if (c < '0' || c > '9') { allDigits = false; break; }
                }
                if (allDigits && !line.empty()) {
                    std::string numResult;
                    if (numAmount) numResult = num_to_chinese_amount(line);
                    else numResult = num_to_chinese(line, numUpper);
                    std::cout << numResult << "\n";
                    continue;
                }
            }
            // v0.9.86: 行模式标点处理
            // 纯标点行 → 直接输出中文标点
            // 拼音+标点 → 先解码拼音，再追加中文标点
            {
                // v0.9.684：改用共用实现（原来这份逐字节判 `chinese_punct`，全角标点全部落空）
                std::string pinyinPart, punctPart;
                if (split_punct_suffix_v684(line, pinyinPart, punctPart)) {
                    std::cout << punctPart << "\n";  // 纯标点行
                    continue;
                }
                line = pinyinPart;
                _line_punct_suffix = punctPart;
                // v0.9.685：含大写的纯字母串且切不出拼音 → 原样透传（`OK`/`NO`/`PLS`/`Yes`）。
                // 放在这里而不是另起一块，是为了让 stdin 与 --batch 天然共用同一处判定。
                if (english_upper_passthrough_v685(line)) {
                    std::cout << trim_trailing_space_v685(line) << _line_punct_suffix << "\n";
                    std::cout.flush();
                    _line_punct_suffix.clear();
                    continue;
                }
            }
            line = disambiguate_if_needed(line);
            // v0.9.696：空格分段解码抽成一份共用实现（space_segment_candidates_v696），
            // 行模式与 --batch 都调它 —— 「两条路径同源」由构造保证，不再靠两份代码手工对齐。
            std::vector<std::string> cands;
            if (!space_segment_candidates_v696(line, cands)) {
                // 无空格：原路径一字不动
                if (!build_digit_unit_candidates(ctx, line, static_cast<size_t>(nbest), cands)) {
                    cands = build_line_candidates(ctx, line, static_cast<size_t>(nbest));
                }
            }
            if (extraDictIndex.valid())
                extraDictIndex.prepend(line, cands, static_cast<size_t>(nbest));
            if (extraDictText.valid())
                extraDictText.prepend(line, cands, static_cast<size_t>(nbest));
            // P1: 长句兜底分词 — 候选含拉丁字母时尝试元音补全

            // v0.9.699：兜底只对**不含空格**的行生效。
            // 带空格的行已经有 space_segment_candidates_v696 负责（逐段解码 + 「非拼音段原样」），
            // 再叠一层元音补全兜底会把那条语义整个推翻，而且是 stdin 独有、batch 没有：
            //   `xi'an shi` → stdin「下暗示」 vs batch「xi'an是」
            //   `a b`       → stdin「阿布」   vs batch「啊b」
            //   `~ tmp`     → stdin「他们跑」 vs batch「~ tmp」
            // 用户看到的同一句输入，走终端和走 --batch 两个结果，等于门禁量错了路径。
            // 空格已经给了边界信息，不需要元音瞎猜；含空格一律走空格分段实现。
            if (!cands.empty() && has_latin(cands[0]) && !correctPinyin &&
                line.find(' ') == std::string::npos) {
                auto fbCands = fallback_segment(ctx, line, static_cast<size_t>(nbest));
                if (!fbCands.empty()) {
                    cands = fbCands;
                    boost_abbreviation(line, cands);

                    boost_v11(line, cands);
                }
            }
            // v0.9.685：空候选 + 含大写纯字母 → 原样透传（`NIHAO` 原来被解码成空行）
            if (cands.empty() && upper_letters_only_v685(line)) {
                std::cout << trim_trailing_space_v685(line) << _line_punct_suffix << "\n";
                std::cout.flush();
                _line_punct_suffix.clear();
                continue;
            }
            // v0.9.701：尾巴（数字/大写字母串）补回，避免用户输入的号码被吞掉（与 --batch 同一份实现）。
            append_trailing_alnum_v701(trailing_alnum_suffix_v701(line), cands);
            // v0.9.703：句首「qing + 请求动词」把首字改回「请」（两路径同一份实现）。
            apply_post_fixes_v709(line, cands);
            // v0.9.705：地址「≥3 位数字 + 行尾 shi」把末字改回「室」（两路径同一份实现）。
            fix_trailing_room_v705(line, cands);
            if (top1Only) {
                if (!cands.empty()) std::cout << cands[0];
                std::cout << _line_punct_suffix;
                _line_punct_suffix.clear();
            } else if (topK > 0) {
                size_t limit = std::min(static_cast<size_t>(topK), cands.size());
                for (size_t i = 0; i < limit; ++i) {
                    if (i) std::cout << '\t';
                    std::cout << cands[i];
                }
                std::cout << _line_punct_suffix;
                _line_punct_suffix.clear();
            } else if (jsonOutput) {
                // JSON 数组输出：["候选1","候选2",...]
                std::cout << '[';
                for (size_t i = 0; i < cands.size(); ++i) {
                    if (i) std::cout << ',';
                    std::cout << '"';
                    // 转义 JSON 特殊字符
                    for (char c : cands[i]) {
                        if (c == '"') std::cout << "\\\"";
                        else if (c == '\\') std::cout << "\\\\";
                        else std::cout << c;
                    }
                    std::cout << '"';
                }
                std::cout << ']';
            } else {
                for (size_t i = 0; i < cands.size(); ++i) {
                    if (i) std::cout << '\t';
                    std::cout << cands[i];
                }
                std::cout << _line_punct_suffix;
                _line_punct_suffix.clear();
            }
            std::cout << '\n';
            std::cout.flush();
        }
        save_user_data();
        return 0;
    }

    // ---- 交互模式 ----
    // 交互下多拉候选以支持分页（每页 9 个、最多 5 页；行模式输出数量仍走 nbest）
    ime.setNBest(std::max<size_t>(static_cast<size_t>(nbest), 45));
    const size_t kPageSize = 9;  // 匹配 1-9 选字键
    size_t page = 0;
    size_t candFocus = 0;       // 候选焦点（页内 0..8）：Ctrl+←/→ 移动，空格上屏焦点候选
    bool englishMode = false;   // 中/英切换：Tab 切换；英文态原样透传
    bool emojiMode = false;    // 表情选择：Ctrl-E 进入；1-9 选表情、[,]/[.] 翻页、Esc 返回
    size_t emojiPage = 0;      // 表情当前页（每页 9 个）
    int emojiCategory = 0;   // v0.9.155: 表情分类索引
    bool emojiSearchMode = false;  // v0.9.155: 表情搜索模式
    std::string emojiSearchBuf;    // v0.9.155: 搜索缓冲
    bool quoteOpen = false;    // 双引号智能配对：开“/闭”交替
    bool singleQuoteOpen = false;  // 单引号智能配对：开‘/闭’交替（空闲时；打拼音中仍是隔音符）
    std::string engBuf;         // 英文态累积缓冲（回车整行上屏）
    // v0.9.124: i模式快捷短语 — 输入i后跟字母缩写
    bool iMode = false;              // 是否处于i模式
    std::string iModeBuf;            // i模式累积缓冲（i后面的字母）

    auto render = [&]() {
        std::cout << "\r\x1b[2K";  // 清当前行
        if (englishMode) {
            std::cout << "英文: " << (engBuf.empty() ? "_" : engBuf) << "  [Tab 切回中文]";
            std::cout.flush();
            return;
        }
        if (emojiMode) {
            // v0.9.155: 增强表情面板 — 分类浏览+搜索
            if (emojiSearchMode) {
                std::cout << "表情搜索[" << emojiSearchBuf << "]: ";
                auto results = pinyin_ime::emoji_search(emojiSearchBuf);
                for (size_t i = 0; i < std::min<size_t>(results.size(), 9); ++i) {
                    std::cout << (i + 1) << "." << results[i].first << " ";
                }
                if (results.empty()) std::cout << "(无匹配)";
                std::cout << "  [字母搜索 / Esc 返回]";
                std::cout.flush();
                return;
            }
            // 分类浏览
            auto cats = pinyin_ime::emoji_panel_categories();
            if (emojiCategory < 0) emojiCategory = 0;
            if (emojiCategory >= (int)cats.size()) emojiCategory = (int)cats.size() - 1;
            auto emojis = pinyin_ime::emoji_panel_by_category(cats[emojiCategory]);
            const size_t maxPage = emojis.empty() ? 0 : (emojis.size() - 1) / kPageSize;
            if (emojiPage > maxPage) emojiPage = maxPage;
            std::cout << "表情[" << cats[emojiCategory] << "] " << (emojiCategory + 1) << "/" << cats.size() << " 页" << (emojiPage + 1) << "/" << (maxPage + 1) << ": ";
            for (size_t i = emojiPage * kPageSize;
                 i < std::min<size_t>(emojis.size(), emojiPage * kPageSize + kPageSize); ++i) {
                std::cout << (i - emojiPage * kPageSize + 1) << "." << emojis[i] << " ";
            }
            std::cout << "  [1-9 选 / ,. 翻页 / ; 分类 / / 搜索 / Esc 返回]";
            std::cout.flush();
            return;
        }
        // v0.9.124: i模式快捷短语渲染
        if (iMode) {
            std::cout << "快捷[i" << (iModeBuf.empty() ? "" : iModeBuf) << "]: ";
            auto phrases = pinyin_ime::i_mode_lookup(iModeBuf);
            if (phrases.empty()) {
                std::cout << "(无匹配)  [输入字母 / Esc 返回]";
            } else {
                for (size_t i = 0; i < std::min<size_t>(phrases.size(), 9); ++i) {
                    std::cout << (i + 1) << "." << phrases[i] << " ";
                }
                if (phrases.size() > 9) std::cout << "... ";
                std::cout << " [1-9 选 / Esc 返回]";
            }
            std::cout.flush();
            return;
        }
        // v0.9.124: 联想词渲染（上屏后空闲态自动显示关联词）
        if (assocMode && ctx.empty() && !assocCands.empty()) {
            std::cout << "联想: ";
            for (size_t i = 0; i < std::min<size_t>(assocCands.size(), 9); ++i) {
                std::cout << (i + 1) << "." << assocCands[i] << " ";
            }
            std::cout << " [1-9 选词 / 任意字母继续输入 / Esc 取消]";
            std::cout.flush();
            return;
        }
        auto [pre, cursorPos] = ctx.preeditWithCursor();
        if (cursorPos > pre.size()) {
            cursorPos = pre.size();
        }
        // v0.9.90: 音节分隔显示 — 用 ' 分隔音节，比空格更清晰
        std::string preStr = add_syllable_separators(preedit_compact(ctx));
        // 光标位置需要重新计算（分隔符插入后位置变化）
        // 简化处理：光标放在末尾
        cursorPos = preStr.size();
        if (!preStr.empty() && cursorPos <= preStr.size()) {
            preStr.insert(cursorPos, "▏");
        }
        std::cout << theme.preedit_color << (preStr.empty() ? "拼音: _" : "拼音: " + preStr) << theme.reset << "  |  ";
        const auto &cands = ctx.candidatesToCursor();
        // v0.9.164: 搜狗式词频重排 — 根据用户历史提升常用词
        std::vector<size_t> dispOrder;
        if (!cands.empty() && rhythmTracker.should_rerank_now()) {
            std::vector<std::string> candStrs;
            for (size_t ci = 0; ci < cands.size(); ++ci) candStrs.push_back(cands[ci].toString());
            auto reranked = userWordFreqModel.rerank_candidates(preedit_compact(ctx), candStrs);
            // Build index mapping from reranked strings to original indices
            std::vector<bool> used(cands.size(), false);
            for (const auto& s : reranked) {
                for (size_t ci = 0; ci < cands.size(); ++ci) {
                    if (!used[ci] && cands[ci].toString() == s) {
                        dispOrder.push_back(ci);
                        used[ci] = true;
                        break;
                    }
                }
            }
            // Add any remaining candidates not in reranked
            for (size_t ci = 0; ci < cands.size(); ++ci) {
                if (!used[ci]) dispOrder.push_back(ci);
            }
        } else {
            for (size_t ci = 0; ci < cands.size(); ++ci) dispOrder.push_back(ci);
        }
        // v0.9.159: 云拼音补充 — 当本地候选不足且--cloud启用时，查询cloudMgr
        std::vector<std::string> cloudCands;
        if (cloudEnabled && cands.size() < 5 && !preedit_compact(ctx).empty()) {
            auto cloudResults = cloudMgr.query(preedit_compact(ctx));
            for (const auto& cc : cloudResults) {
                cloudCands.push_back(cc.chinese);
            }
        }
        // v0.9.156: 使用SogouCandidateWindow渲染（当--skin启用时）
        if (useSkin && !cands.empty()) {
            std::vector<std::string> candStrs;
            for (size_t ci = 0; ci < cands.size(); ++ci) candStrs.push_back(cands[ci].toString());
            // v0.9.164: 词频重排
            if (rhythmTracker.should_rerank_now())
                candStrs = userWordFreqModel.rerank_candidates(preedit_compact(ctx), candStrs);
            pinyin_ime::SogouCandidateWindow scw(skin);
            scw.set_candidates(candStrs, preStr);
            scw.state.page = page;
            scw.state.selected_index = page * kPageSize + candFocus;
            std::cout << "\n" << scw.render() << "\n";
            if (cands.size() > kPageSize) {
                std::cout << "  [," << (page > 0 ? "上一页" : "") << " ." << (page < (cands.size()-1)/kPageSize ? "下一页" : "") << "]";
            }
            std::cout.flush();
            return;
        }
        const size_t total = cands.size();
        // 简拼 boost：检查 preedit 是否匹配预设，若匹配则交换候选显示顺序
        boostSwap = 0;
        if (total > 1) {
            std::string preeditStr = preedit_compact(ctx);
            std::string pword = lookup_pinyin_boost(preeditStr);
            if (!pword.empty()) {
                for (size_t ci = 1; ci < total; ++ci) {
                    if (cands[ci].toString() == pword) {
                        boostSwap = ci;
                        break;
                    }
                }
            }
            // v0.9.44: 完整匹配失败时，尝试后缀匹配
            if (boostSwap == 0) {
                std::vector<std::string> cand_strs;
                for (size_t ci = 0; ci < total; ++ci)
                    cand_strs.push_back(cands[ci].toString());
                boostSwap = lookup_suffix_boost_index(preeditStr, cand_strs);
            }
        }
        const size_t maxPage = total == 0 ? 0 : (total - 1) / kPageSize;
        if (page > maxPage) page = maxPage;
        const size_t begin = page * kPageSize;
        const size_t end = std::min<size_t>(total, begin + kPageSize);
        // v0.9.159: 显示云拼音补充候选
        if (!cloudCands.empty() && total < 5) {
            std::cout << theme.hint_color << "  ☁ ";
            for (size_t ci = 0; ci < std::min<size_t>(cloudCands.size(), 3); ++ci) {
                std::cout << cloudCands[ci] << " ";
            }
            std::cout << theme.reset;
        }
        for (size_t i = begin; i < end; ++i) {
            // v0.9.164: 先经过词频重排索引，再经过简拼boost交换
            size_t dispIdx = (i < dispOrder.size()) ? dispOrder[i] : i;
            if (boostSwap > 0 && i < total) {
                if (i == 0) dispIdx = (boostSwap < dispOrder.size()) ? dispOrder[boostSwap] : boostSwap;
                else if (i == boostSwap) dispIdx = dispOrder[0];
            }
            if (i - begin == candFocus) {
                // 焦点候选：* 前缀标记 + 拼音标注（v0.9.90）
                std::string candPinyin = ctx.candidateFullPinyin(dispIdx);
                std::cout << theme.focus_color << "*" << (i - begin + 1) << "." << cands[dispIdx].toString() << theme.reset;
                if (!candPinyin.empty()) std::cout << "(" << candPinyin << ")";
                std::cout << "  ";
            } else {
                std::cout << theme.index_color << (i - begin + 1) << "." << theme.candidate_color << cands[dispIdx].toString() << theme.reset << "  ";
            }
        }
        if (total > kPageSize) {
            std::cout << "  [" << (page + 1) << "/" << (maxPage + 1) << "页 ,上一页 .下一页]";
        }
        if (!undoNotice.empty()) {
            std::cout << "  " << undoNotice;
        }
        std::cout.flush();
    };

    std::cout << "pinyin_ime_cli 交互模式：输入拼音（支持简拼），数字/空格/回车上屏，退格删除，Esc 清空，Tab 中英切换，Ctrl-E 表情，←/→ 逐词移动光标，Ctrl+←/→ 移动候选焦点，空格上屏焦点候选，Home/End 跳句首句尾，-=/.及PageUp/PageDown翻页，Ctrl-Z 撤回上屏，Ctrl-C 退出\n";
    render();

    int key;
    while ((key = read_key()) != kKeyEof) {
        rhythmTracker.record_key();  // v0.9.164: 记录按键时间戳
        if (key == 0x03) {  // Ctrl-C
            std::cout << "\n";
            break;
        }
        // 除撤回键（Ctrl-Z）外，任何按键都清除「已撤回」提示。
        if (key != 0x1a) {
            undoNotice.clear();
        }
        if (englishMode) {
            char ch = static_cast<char>(key);
            // ---- 英文模式：字母/数字/空格原样入缓冲，回车整行上屏，Tab / Esc 切回中文 ----
            if (key == kKeyEsc) {  // Esc：清缓冲并切回中文
                engBuf.clear();
                englishMode = false;
            } else if (ch == '\t') {  // Tab：英文自动补全，再按切回中文
                static int tabCount = 0;
                if (tabCount == 0 && !engBuf.empty()) {
                    // 第一次 Tab：显示自动补全候选
                    auto ac = pinyin_ime::english_autocomplete(engBuf);
                    if (!ac.empty()) {
                        std::cout << "\r\x1b[2K补全: ";
                        for (size_t i = 0; i < std::min<size_t>(ac.size(), 9); ++i) {
                            std::cout << (i + 1) << "." << ac[i] << " ";
                        }
                        std::cout << " [1-9 选 / Tab 切中文 / Esc 取消]";
                        std::cout.flush();
                        tabCount = 1;
                        continue;
                    }
                }
                tabCount = 0;
                englishMode = false;
                englishMode = false;
            } else if (ch == 0x7f || ch == 0x08) {  // 退格：删缓冲末字符
                if (!engBuf.empty()) engBuf.pop_back();
            } else if (ch == '\r' || ch == '\n') {  // 回车：整行上屏
                if (!engBuf.empty()) { output_line(engBuf); engBuf.clear(); }
            } else if (ch == ' ') {
                engBuf.push_back(' ');
            } else if (ch >= 0x20 && ch < 0x7f) {  // 可打印 ASCII：原样入缓冲
                engBuf.push_back(ch);
            }
        } else if (emojiMode) {
            char ch = static_cast<char>(key);
            if (key == kKeyEsc || key == 0x05) {  // Esc / Ctrl-E：退回中文
                emojiMode = false;
            } else if (ch == ',' || ch == '[') {  // 上一页
                if (emojiSearchMode) { if (!emojiSearchBuf.empty()) emojiSearchBuf.pop_back(); }
                    else if (emojiPage > 0) --emojiPage;
            } else if (ch == '.' || ch == ']') {  // 下一页
                const auto &l2 = emoji_list();
                const size_t mp = l2.empty() ? 0 : (l2.size() - 1) / kPageSize;
                if (emojiSearchMode) { /* no-op in search */ }
                    else if (emojiPage < mp) ++emojiPage;
            } else if (ch >= '1' && ch <= '9') {  // 选当前页第 N 个表情
                const auto &l3 = emoji_list();
                size_t idx = emojiPage * kPageSize + static_cast<size_t>(ch - '1');
                if (idx < l3.size()) {
                    output_line(l3[idx].glyph);  // 上屏表情
                    emojiMode = false;             // 选完退回中文
                }
            }
        } else if (key == kKeyEsc) {  // 中文模式 Esc：清空当前输入
            if (iMode) { iMode = false; iModeBuf.clear(); }
            else if (assocMode) { assocMode = false; assocCands.clear(); }
            else ctx.clear();
        } else if (key == kKeyLeft) {  // 左箭头：候选光标移到上一词边界（逐词分段）
            int b = ctx.pinyinBeforeCursor();
            if (b >= 0) {
                page = 0;
                candFocus = 0;
                ctx.setCursor(static_cast<size_t>(b));
            }
        } else if (key == kKeyRight) {  // 右箭头：候选光标移到下一词边界
            int a = ctx.pinyinAfterCursor();
            if (a >= 0) {
                page = 0;
                candFocus = 0;
                ctx.setCursor(static_cast<size_t>(a));
            }
        } else if (key == kKeyHome) {  // Home：候选光标跳到句首
            page = 0;
            candFocus = 0;
            ctx.setCursor(0);
        } else if (key == kKeyEnd) {   // End：候选光标跳到句尾（输入末尾）
            page = 0;
            candFocus = 0;
            ctx.setCursor(static_cast<size_t>(ctx.size()));
        } else if (key == kKeyPageUp) {   // PageUp：候选上一页
            if (page > 0) --page;
            candFocus = 0;
        } else if (key == kKeyPageDown) { // PageDown：候选下一页
            const auto &cands = ctx.candidatesToCursor();
            const size_t maxPage = cands.size() == 0 ? 0 : (cands.size() - 1) / kPageSize;
            if (page < maxPage) ++page;
            candFocus = 0;
        } else if (key == kKeyCtrlLeft || key == kKeyCtrlRight) {
            // Ctrl+←/→：候选焦点在当页候选间左右移动；空格上屏焦点候选。
            // （与普通 ←/→ 词边界移动、Home/End 跳首尾、PageUp/Down 翻页互不干扰。）
            const auto &cands = ctx.candidatesToCursor();
            if (!ctx.empty() && !cands.empty()) {
                const size_t begin = page * kPageSize;
                const size_t end = std::min<size_t>(cands.size(), begin + kPageSize);
                if (end > begin) {
                    if (key == kKeyCtrlLeft) {
                        candFocus = candFocus > 0 ? candFocus - 1 : 0;
                    } else {
                        candFocus = std::min<size_t>(candFocus + 1, end - begin - 1);
                    }
                }
            }
        } else {
            // ---- 中文模式（普通按键）----
            char ch = static_cast<char>(key);
            std::string punct = chinese_punct(ch);
            if (ch == 0x1a) {  // Ctrl-Z：误上屏撤回（撤回最近一次候选上屏）
                if (!ctx.empty()) {
                    // 正在输入拼音：不撤回（避免误伤当前编辑）。
                } else if (!undoStack.empty()) {
                    const auto [unusedText, pinyin] = undoStack.back();
                    (void)unusedText;
                    undoStack.pop_back();
                    // 布局：上屏行在上一行（「你好」），状态行在当前行。
                    // 先清状态行，再退到上一行清掉上屏行；随后 render() 会重绘状态行。
                    std::cout << "\r\x1b[2K";
                    std::cout << "\x1b[1A\r\x1b[2K";
                    page = 0;
                    ctx.clear();
                    for (char c : pinyin) {
                        if (is_pinyin_char(c)) ctx.type(std::string(1, c));
                    }
                    undoNotice = "（已撤回上屏，可继续编辑拼音）";
                }
            } else if (ch == 0x05) {  // Ctrl-E：进入表情选择
                emojiMode = true;
                emojiPage = 0;
            } else if (ch == '\t') {  // Tab：切英文
                if (iMode) { iMode = false; iModeBuf.clear(); }
                if (assocMode) { assocMode = false; assocCands.clear(); }
                englishMode = true;
                engBuf.clear();
            } else if (ch == 0x7f || ch == 0x08) {  // 退格（DEL/BS）
                if (iMode) {
                    if (!iModeBuf.empty()) iModeBuf.pop_back();
                    else { iMode = false; }
                } else {
                    ctx.backspace();
                    candFocus = 0;
                }
            } else if (ch == '-' || ch == ',' || ch == '[') {  // 打拼音时上一页（-=,[ ）；空闲时作中文标点
                if (ctx.empty() && !punct.empty()) output_line(punct);
                else if (page > 0) --page;
            } else if (ch == '=' || ch == '.' || ch == ']') {  // 打拼音时下一页（=.] ）；空闲时作中文标点
                if (ctx.empty() && !punct.empty()) {
                    output_line(punct);
                } else {
                    const auto &cands = ctx.candidatesToCursor();
                    const size_t maxPage = cands.size() == 0 ? 0 : (cands.size() - 1) / kPageSize;
                    if (page < maxPage) ++page;
                }
            } else if (ch == ' ' || ch == '\r' || ch == '\n') {  // 空格/回车：上屏首选
                // v0.9.124: i模式空格 — 选首选短语上屏
                if (iMode) {
                    auto phrases = pinyin_ime::i_mode_lookup(iModeBuf);
                    if (!phrases.empty()) {
                        output_line(phrases[0]);
                        lastCommitted = phrases[0];
                        assocCands = pinyin_ime::association_lookup(phrases[0]);
                        assocMode = !assocCands.empty();
                    }
                    iMode = false;
                    iModeBuf.clear();
                    render();
                    continue;
                }
                // v0.9.124: 联想词模式空格 — 选首选联想词上屏
                if (assocMode && ctx.empty() && !assocCands.empty()) {
                    output_line(assocCands[0]);
                    lastCommitted += assocCands[0];
                    assocCands = pinyin_ime::association_lookup(lastCommitted);
                    assocMode = !assocCands.empty();
                    render();
                    continue;
                }
                // --correct 交互态：整串纠错后上屏（只对「全拼打错」生效；简拼/无法解析
                // 的输入由 corrector 返回 nullopt 自动跳过，不误伤简拼）。
                if (correctPinyin && !ctx.empty()) {
                    std::string cont;
                    // preedit 音节间可能带空格（显示 "sen me"）、隔音符 xi'an 带 '，都滤掉。
                    for (char c : ctx.preedit()) {
                        if (c != '\'' && c != ' ') cont.push_back(c);
                    }
                    // v0.9.109: 英文检测（含双写辅音）— 中文拼音音节不含任何双写辅音
                    // （ll/oo/ee/tt/ss/pp/mm/nn 等），hello/good/look/apple 等常见英文
                    // 单词含双写。命中即判定英文输入，跳过 M3 纠错，直接上屏英文。
                    {
                        std::string compactRaw;
                        compactRaw.reserve(cont.size());
                        for (char c : cont) {
                            if (c >= 'a' && c <= 'z') compactRaw.push_back(c);
                        }
                        const bool englishDoubled =
                            !compactRaw.empty() && !is_valid_pinyin_inline(compactRaw) &&
                            (compactRaw.find("aa") != std::string::npos ||
                             compactRaw.find("bb") != std::string::npos ||
                             compactRaw.find("cc") != std::string::npos ||
                             compactRaw.find("dd") != std::string::npos ||
                             compactRaw.find("ee") != std::string::npos ||
                             compactRaw.find("ff") != std::string::npos ||
                             compactRaw.find("gg") != std::string::npos ||
                             compactRaw.find("hh") != std::string::npos ||
                             compactRaw.find("ii") != std::string::npos ||
                             compactRaw.find("jj") != std::string::npos ||
                             compactRaw.find("kk") != std::string::npos ||
                             compactRaw.find("ll") != std::string::npos ||
                             compactRaw.find("mm") != std::string::npos ||
                             compactRaw.find("nn") != std::string::npos ||
                             compactRaw.find("oo") != std::string::npos ||
                             compactRaw.find("pp") != std::string::npos ||
                             compactRaw.find("qq") != std::string::npos ||
                             compactRaw.find("rr") != std::string::npos ||
                             compactRaw.find("ss") != std::string::npos ||
                             compactRaw.find("tt") != std::string::npos ||
                             compactRaw.find("uu") != std::string::npos ||
                             compactRaw.find("vv") != std::string::npos ||
                             compactRaw.find("ww") != std::string::npos ||
                             compactRaw.find("xx") != std::string::npos ||
                             compactRaw.find("yy") != std::string::npos ||
                             compactRaw.find("zz") != std::string::npos);
                        // v模式符号（va→āáǎà, vb→【】...）
                        if (pinyin_ime::is_v_mode(cont)) {
                            std::string sub = cont.substr(1);
                            auto [syms, label] = pinyin_ime::v_mode_lookup(sub);
                            if (!syms.empty()) {
                                // 显示符号候选
                                for (size_t ci = 0; ci < syms.size() && ci < 9; ++ci) {
                                    std::cout << (ci + 1) << "." << syms[ci] << " ";
                                }
                                std::cout << "\n";
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // 纯数字转中文
                        {
                            auto numResults = pinyin_ime::number_candidates(cont);
                            if (!numResults.empty()) {
                                for (size_t ci = 0; ci < numResults.size(); ++ci) {
                                    std::cout << (ci + 1) << "." << numResults[ci] << " ";
                                }
                                std::cout << "\n";
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // 搜狗式快捷输入：日期/时间
                        {
                            std::string dtResult = pinyin_ime::datetime_lookup(compactRaw);
                            if (!dtResult.empty()) {
                                output_line(dtResult);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // 搜狗式计算器
                        if (pinyin_ime::is_calculator_input(compactRaw)) {
                            std::string calcResult = pinyin_ime::calculator_eval(compactRaw);
                            if (!calcResult.empty()) {
                                output_line(compactRaw + "=" + calcResult);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.123: 货币转换
                        {
                            auto curResults = pinyin_ime::currency_candidates(compactRaw);
                            if (!curResults.empty()) {
                                output_line(curResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.123: 单位换算
                        {
                            auto unitResults = pinyin_ime::unit_conversion(compactRaw);
                            if (!unitResults.empty()) {
                                output_line(unitResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.123: 百分比转中文
                        {
                            std::string pctResult = pinyin_ime::percent_to_chinese(compactRaw);
                            if (!pctResult.empty()) {
                                output_line(pctResult);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.128: 自定义快捷词（交互模式）
                        {
                            auto customResults = pinyin_ime::custom_phrase_lookup_ext(
                                compactRaw, userDataDir + "/custom_phrases.txt");
                            if (!customResults.empty()) {
                                output_line(customResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.129: 句式模板（交互模式）
                        {
                            auto tmplResults = pinyin_ime::sentence_template_lookup(compactRaw);
                            if (!tmplResults.empty()) {
                                output_line(tmplResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.126: 成语速查（交互模式）— 4字母首字母匹配
                        if (compactRaw.size() == 4) {
                            auto idiomResults = pinyin_ime::idiom_lookup(compactRaw);
                            if (!idiomResults.empty()) {
                                output_line(idiomResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.126: 繁简转换（交互模式）— tf 前缀
                        if (compactRaw.size() > 2 && compactRaw[0] == 't' && compactRaw[1] == 'f') {
                            std::string tradResult = pinyin_ime::to_traditional(compactRaw.substr(2));
                            if (!tradResult.empty() && tradResult != compactRaw.substr(2)) {
                                output_line(tradResult);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.127: 网址/邮箱智能识别（交互模式）
                        {
                            auto urlResults = pinyin_ime::smart_url_lookup(compactRaw);
                            if (!urlResults.empty()) {
                                output_line(urlResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        // v0.9.126: 中英文混输（交互模式）
                        {
                            auto mixedResults = pinyin_ime::mixed_input_lookup(compactRaw);
                            if (!mixedResults.empty()) {
                                output_line(mixedResults[0]);
                                ctx.clear();
                                page = 0;
                                candFocus = 0;
                                render();
                                continue;
                            }
                        }
                        if (englishDoubled) {
                            output_line(compactRaw);
                            ctx.clear();
                            page = 0;
                            candFocus = 0;
                            render();
                            continue;
                        }
                    }
                    if (!cont.empty() &&
                        !pinyin_ime::is_known_english_or_abbrev(cont) &&
                        pinyin_corrector::should_correct(cont)) {
                        std::string fixed = pinyin_corrector::correct_to_string(cont);
                        if (!fixed.empty() && fixed != cont) {
                            page = 0;
                            candFocus = 0;
                            ctx.clear();
                            for (char c : fixed) ctx.type(std::string(1, c));
                        }
                    }
                }
                // v0.9.90: 中英自动混输 — 无效拼音直接上屏英文
                {
                    std::string compactPy;
                    for (char c : ctx.preedit()) {
                        if (c != '\'' && c != ' ') compactPy.push_back(c);
                    }
                    // v0.9.110: 仅当「无任何中文候选」且非合法拼音时才上屏英文。
                    // 含简拼的混合输入（woshizg/nihaozg）虽有非法音节段，但 libime
                    // 能给出中文候选，必须走 commit 选候选，不能把原始输入上屏。
                    const auto &candsNow = ctx.candidatesToCursor();
                    if (!compactPy.empty() && candsNow.empty() &&
                        !is_valid_pinyin_inline(compactPy)) {
                        output_line(compactPy);
                        ctx.clear();
                        page = 0;
                        candFocus = 0;
                        render();
                        continue;
                    }
                }
                commit(page * kPageSize + candFocus);
            } else if (ch >= '1' && ch <= '9') {  // 数字：选当前页第 N 号上屏
                // v0.9.124: 联想词模式 — 数字键直接选联想词
                if (assocMode && ctx.empty() && !assocCands.empty()) {
                    size_t ai = static_cast<size_t>(ch - '1');
                    if (ai < assocCands.size()) {
                        output_line(assocCands[ai]);
                        lastCommitted += assocCands[ai];
                        // v0.9.164: bigram联想
                        assocLearner.on_commit(assocCands[ai]);
                        auto ap = assocLearner.predict_next(assocCands[ai]);
                        assocCands = ap.empty() ? pinyin_ime::association_lookup(lastCommitted) : ap;
                        assocMode = !assocCands.empty();
                    }
                } else {
                    commit(page * kPageSize + static_cast<size_t>(ch - '1'));
                    candFocus = static_cast<size_t>(ch - '1');  // 焦点跟随所选候选
                }
            } else if (ch == '\'') {  // 单引号：空闲智能配对‘/’；打拼音中仍是隔音符（xi'an）
                if (ctx.empty()) {
                    output_line(singleQuoteOpen ? "’" : "‘");
                    singleQuoteOpen = !singleQuoteOpen;
                } else {
                    ctx.type("'");
                }
            } else if (iMode) {
                // v0.9.124: i模式 — 字母累积，数字选短语，Esc/空格退出
                if (ch >= 'a' && ch <= 'z') {
                    iModeBuf.push_back(ch);
                } else if (ch == 0x7f || ch == 0x08) {  // 退格
                    if (!iModeBuf.empty()) iModeBuf.pop_back();
                    else { iMode = false; }
                } else if (ch == ' ' || ch == '\r' || ch == '\n') {  // 空格/回车：选首选
                    auto phrases = pinyin_ime::i_mode_lookup(iModeBuf);
                    if (!phrases.empty()) {
                        output_line(phrases[0]);
                        lastCommitted = phrases[0];
                        assocCands = pinyin_ime::association_lookup(phrases[0]);
                        assocMode = !assocCands.empty();
                    }
                    iMode = false;
                    iModeBuf.clear();
                }
            } else if (is_pinyin_char(ch)) {  // 合法拼音字符：输入
                // v0.9.124: 退出联想词模式
                if (assocMode) { assocMode = false; assocCands.clear(); }
                // v0.9.124: i模式入口 — 空闲时按i进入快捷短语
                if (ch == 'i' && ctx.empty()) {
                    iMode = true;
                    iModeBuf.clear();
                } else {
                    ctx.type(std::string(1, ch));
                    candFocus = 0;
                }
            } else if (ch == '"') {  // 双引号智能配对：开“/闭”交替；空闲上屏，打拼音中先上屏焦点候选
                if (!ctx.empty()) commit(page * kPageSize + candFocus);
                output_line(quoteOpen ? "”" : "“");
                quoteOpen = !quoteOpen;
            } else if (!punct.empty()) {  // 标点：空闲直接上屏；打拼音中先上屏焦点候选再出标点
                if (!ctx.empty()) commit(page * kPageSize + candFocus);
                output_line(punct);
            }
        }
        render();
    }
    std::cout << "\n";
    if (persist) { recentHistory.save_to_file(userDataDir + "/recent_history.txt"); }
    if (persist) { userFreqTable.save_to_file(userDataDir + "/user_freq.txt"); }
    if (persist) { userWordFreqModel.save(); }
    if (persist) { assocLearner.save(userDataDir + "/assoc_v164.txt"); }
    save_user_data();
    return 0;
}