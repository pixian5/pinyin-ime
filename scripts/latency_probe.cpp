// v0.9.254：性能门外部计时探针。
// 不依赖 addon 的 input_lag.tsv：在 fcitx5 进程里 hook
// PinyinIMEState::noteProfileKey() 和 updateUI()，记录 note→updateUI 返回的毫秒数。
// 用法：LD_PRELOAD=liblatency_probe.so GATE_LOG=/path/gate.tsv fcitx5 ...
// 依赖 addon 已导出 noteProfileKey/updateUI；找不到时 gate.tsv 不产生，门禁应报错。
#include <dlfcn.h>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <string>

namespace {

long long ns() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<long long>(ts.tv_sec) * 1000000000LL + ts.tv_nsec;
}

// v0.9.560（C 方案）：addon 路径候选集中一处。原实现只认 /usr/lib/x86_64-linux-gnu，
// 在 arm64 / 非 Debian multiarch 机器上 dlopen 失败后探针静默不写 gate.tsv（门禁误判「无数据」）。
// PINYIN_ADDON_DIR 可覆盖，便于 chroot / 自编译目录。
const char *kAddonDirs[] = {
    "/usr/lib/x86_64-linux-gnu/fcitx5", "/usr/lib/aarch64-linux-gnu/fcitx5",
    "/usr/lib/fcitx5", "/usr/local/lib/fcitx5"};

void *g_addon = nullptr;
void (*g_real_note)(void *) = nullptr;
void (*g_real_update)(void *) = nullptr;
bool g_inited = false;
bool g_pending = false;
long long g_start = 0;
int g_logfd = -1;

void initProbe() {
    if (g_inited) return;
    g_inited = true;
    // 先把 gate 日志打开：原实现把 open 放在「找到 addon」之后，addon 没加载时
    // 连日志都不建，门禁只能看到「无数据」，分不清探针没跑 vs addon 没加载（v0.9.560）。
    const char *path = std::getenv("GATE_LOG");
    if (path && *path) {
        g_logfd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    g_addon = dlopen("libpinyinime.so", RTLD_NOW | RTLD_NOLOAD);
    const char *dirEnv = std::getenv("PINYIN_ADDON_DIR");
    for (const char *dir : kAddonDirs) {
        if (g_addon) break;
        const char *use = (dirEnv && *dirEnv) ? dirEnv : dir;
        std::string path = std::string(use) + "/libpinyinime.so";
        g_addon = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    }
    if (!g_addon) return;
    g_real_note = reinterpret_cast<void (*)(void *)>(
        dlsym(g_addon, "_ZN5fcitx14PinyinIMEState14noteProfileKeyEv"));
    g_real_update = reinterpret_cast<void (*)(void *)>(
        dlsym(g_addon, "_ZN5fcitx14PinyinIMEState8updateUIEv"));
    if (!g_real_note || !g_real_update) {
        static bool warned = false;
        if (!warned) {
            warned = true;
            std::fprintf(stderr, "latency_probe: addon 未加载，gate 计时不含 addon 内部耗时\n");
        }
    }
}

void writeGate(long long start, long long end) {
    if (g_logfd < 0) return;
    char buf[160];
    // 列契约：gate \t start_ns \t end_ns \t 耗时**微秒**（.3f）。
    // 消费端 scripts/input_regression_252.py::read_gate_since 按微秒读再 /1000 得毫秒，
    // 这里必须写微秒，写纳秒会让所有延迟读数放大 1000 倍。
    int n = std::snprintf(buf, sizeof(buf), "gate\t%lld\t%lld\t%.3f\n",
                          start, end, static_cast<double>(end - start) / 1000.0);
    if (n >= static_cast<int>(sizeof(buf))) {
        // snprintf 截断时补上换行，避免半行污染 gate.tsv 的列数
        buf[sizeof(buf) - 2] = '\n';
        buf[sizeof(buf) - 1] = '\0';
        n = static_cast<int>(sizeof(buf) - 1);
    }
    for (int off = 0; n > 0 && off < n;) {
        // write 允许短写：循环写完，否则 gate.tsv 会出现半行（判分端按列 parse 会整行丢弃）
        ssize_t w = write(g_logfd, buf + off, static_cast<size_t>(n - off));
        if (w <= 0) break;
        off += static_cast<int>(w);
    }
}

}  // namespace

extern "C" void probeNote(void *) asm("_ZN5fcitx14PinyinIMEState14noteProfileKeyEv");
extern "C" void probeNote(void *self) {
    initProbe();
    if (g_real_note) g_real_note(self);
    g_start = ns();
    g_pending = true;
}

extern "C" void probeUpdate(void *) asm("_ZN5fcitx14PinyinIMEState8updateUIEv");
extern "C" void probeUpdate(void *self) {
    initProbe();
    if (g_real_update) g_real_update(self);
    if (g_pending) {
        g_pending = false;
        writeGate(g_start, ns());
    }
}
