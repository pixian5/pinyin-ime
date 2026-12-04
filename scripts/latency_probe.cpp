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

namespace {

long long ns() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<long long>(ts.tv_sec) * 1000000000LL + ts.tv_nsec;
}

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
    g_addon = dlopen("libpinyinime.so", RTLD_NOW | RTLD_NOLOAD);
    if (!g_addon) {
        g_addon = dlopen("/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so",
                         RTLD_NOW | RTLD_NOLOAD);
    }
    if (!g_addon) return;
    g_real_note = reinterpret_cast<void (*)(void *)>(
        dlsym(g_addon, "_ZN5fcitx14PinyinIMEState14noteProfileKeyEv"));
    g_real_update = reinterpret_cast<void (*)(void *)>(
        dlsym(g_addon, "_ZN5fcitx14PinyinIMEState8updateUIEv"));
    const char *path = std::getenv("GATE_LOG");
    if (path && *path) {
        g_logfd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
}

void writeGate(long long start, long long end) {
    if (g_logfd < 0) return;
    char buf[160];
    int n = std::snprintf(buf, sizeof(buf), "gate\t%lld\t%lld\t%.3f\n",
                          start, end, static_cast<double>(end - start) / 1000.0);
    if (n > 0) {
        ssize_t unused = write(g_logfd, buf, static_cast<size_t>(n));
        (void)unused;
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
