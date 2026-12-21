// tests/latency_probe_fixture.cpp —— 探针的生产形状夹具（v0.9.560，C 方案）
//
// 为什么需要：liblatency_probe.so 靠 mangled 名（`_ZN5fcitx14PinyinIMEState14noteProfileKeyEv`
// 等）dlsym 找 addon 符号。名字写错、addon 改名、dlopen 路径不对，探针就**静默不写 gate.tsv**，
// 门禁那边只能看到「没数据」，看不出是探针坏了还是 addon 没加载。
//
// 夹具做两件事：
//   1) 作为「假 addon」提供同名的两个成员函数（真实 fcitx 类型不需要，符号形状即可）；
//   2) 作为宿主：先 RTLD_GLOBAL 加载假 addon，再加载探针，直接调被 hook 的两个符号，
//      跑一段真实耗时，最后断言 gate.tsv 恰好一行、列数 4、前缀 gate、耗时 > 0。
//
// 用法：需要真 fcitx5 环境太贵，本夹具用 libdl 即可，任何 x86/arm Linux 都能跑。
// 构建与运行见 scripts/test_latency_probe.sh。
#include <dlfcn.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>

namespace fcitx {
// 形状与真 addon 一致：无参成员函数（thiscall 即 self 指针一个参数）
class PinyinIMEState {
public:
    void noteProfileKey();
    void updateUI();
};
}  // namespace fcitx

int main(int argc, char **argv) {
    if (argc < 3) {
        std::fprintf(stderr,
                     "usage: %s <probe.so> <gate.tsv> <fake_libpinyinime.so>\n",
                     argv[0]);
        return 2;
    }
    const std::string probe = argv[1];
    const std::string gate = argv[2];

    // 清掉旧文件，确保「有一行」是这次跑出来的
    std::remove(gate.c_str());
    setenv("GATE_LOG", gate.c_str(), 1);

    // 先把「假 addon」以 GLOBAL 方式加载，模拟 fcitx5 已加载 addon 的真实状态。
    // 探针随后用 dlopen("libpinyinime.so", RTLD_NOLOAD) 命中它，这条路径必须被覆盖。
    const std::string fakeAddon = argc > 3 ? argv[3] : "";
    void *fakeHandle = fakeAddon.empty()
                           ? nullptr
                           : dlopen(fakeAddon.c_str(), RTLD_NOW | RTLD_GLOBAL);
    if (!fakeHandle) {
        std::fprintf(stderr, "fixture: 加载假 addon 失败: %s\n", dlerror());
        return 2;
    }
    void *probeHandle = dlopen(probe.c_str(), RTLD_NOW | RTLD_GLOBAL);
    if (!probeHandle) {
        std::fprintf(stderr, "fixture: 加载探针失败: %s\n", dlerror());
        return 2;
    }

    // 探针导出的符号名就是被 hook 的 mangled 名
    auto note = reinterpret_cast<void (*)(void *)>(
        dlsym(probeHandle, "_ZN5fcitx14PinyinIMEState14noteProfileKeyEv"));
    auto update = reinterpret_cast<void (*)(void *)>(
        dlsym(probeHandle, "_ZN5fcitx14PinyinIMEState8updateUIEv"));
    if (!note || !update) {
        std::fprintf(stderr,
                     "fixture: 探针没导出 hook 符号（note=%p update=%p）: %s\n",
                     reinterpret_cast<void *>(note),
                     reinterpret_cast<void *>(update), dlerror());
        return 3;
    }

    fcitx::PinyinIMEState state;
    note(&state);
    // 制造可测耗时，避免 0.000 行的误判
    std::this_thread::sleep_for(std::chrono::milliseconds(7));
    update(&state);

    // ---- 断言 ----
    std::FILE *f = std::fopen(gate.c_str(), "r");
    if (!f) {
        std::fprintf(stderr, "fixture: gate.tsv 未生成 —— 探针没写盘\n");
        return 3;
    }
    char line[256] = {0};
    const bool gotLine = std::fgets(line, sizeof(line), f) != nullptr;
    char extra[256] = {0};
    const bool extraLine = std::fgets(extra, sizeof(extra), f) != nullptr;
    std::fclose(f);

    if (!gotLine) {
        std::fprintf(stderr, "fixture: gate.tsv 为空\n");
        return 3;
    }
    if (extraLine) {
        std::fprintf(stderr, "fixture: 一次 note→update 写出了多行: %s", extra);
        return 3;
    }

    // 期望格式：gate\t<start_ns>\t<end_ns>\t<耗时微秒>（注意不是毫秒）
    long long start = 0, end = 0;
    double us = -1.0;
    char tag[16] = {0};
    if (std::sscanf(line, "%15[^\t]\t%lld\t%lld\t%lf", tag, &start, &end, &us) != 4) {
        std::fprintf(stderr, "fixture: 行格式不对（应有 4 列）: %s", line);
        return 3;
    }
    if (std::string(tag) != "gate") {
        std::fprintf(stderr, "fixture: 首列应为 gate，实际 %s\n", tag);
        return 3;
    }
    // 夹具里 sleep 了 7ms：微秒口径应落在 2000~50000，纳秒/毫秒口径都会落到区间外
    if (!(us > 2000.0) || us > 50000.0) {
        std::fprintf(stderr,
                     "fixture: 耗时列 %.3f 不在 2000~50000 微秒（口径写错？应写微秒）\n",
                     us);
        return 3;
    }
    const double ms = us / 1000.0;
    // 关键：探针必须真的调到了假 addon（g_real_* 非空），否则「写 gate 成功」是假的
    auto calls = reinterpret_cast<int (*)()>(dlsym(fakeHandle, "fake_addon_calls"));
    if (!calls) {
        std::fprintf(stderr, "fixture: 假 addon 缺 fake_addon_calls 导出\n");
        return 3;
    }
    const int seen = calls();
    if (seen != 1001) {
        std::fprintf(stderr,
                     "fixture: 探针没调到假 addon（期望 note=1 update=1，实际 %d）\n",
                     seen);
        return 3;
    }

    std::printf("FIXTURE OK | gate.tsv 1 行 4 列 | ms=%.3f | addon calls=%d\n", ms,
                seen);
    return 0;
}
