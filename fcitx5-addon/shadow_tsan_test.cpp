// v0.9.222：shadow 常驻工作线程的并发自测（ThreadSanitizer 专用）。
//
// 这个可执行文件不加载 fcitx5 addon，而是直接构造 PinyinIMEEngine 和
// PinyinIMEState；测试夹具通过 PINYINIME_ENABLE_TEST_HOOKS 访问请求槽、
// 快照和 worker 解码探针。产品构建不会定义该宏，因此不会暴露这些接口。
#include "pinyinime.h"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string>
#include <thread>
#include <vector>

namespace fcitx {

class PinyinIMEEngineTester {
public:
    static bool load(PinyinIMEEngine *engine) {
        return engine->ensureDataLoaded();
    }
    static bool shadow(PinyinIMEEngine *engine) {
        return engine->ensureShadowIME();
    }
};

class PinyinIMEStateTester {
public:
    static void enterLong(PinyinIMEState *state, const std::string &prefix,
                          const std::string &full) {
        state->context_.clear();
        state->context_.type(prefix);
        state->longMode_ = true;
        state->longRaw_ = full;
    }
    static void setShort(PinyinIMEState *state, const std::string &shortRaw) {
        state->longRaw_ = shortRaw;
        state->longMode_ = false;
        state->context_.clear();
    }
    static void request(PinyinIMEState *state, const std::string &compact) {
        // 模拟一次真实按键：先更新长态原文，再投递 shadow 请求；
        // waitForShadowCurrent() 的 activeCompact() 读的是 longRaw_。
        state->longRaw_ = compact;
        state->longMode_ = true;
        state->requestShadowBuild(compact);
    }
    static bool wait(PinyinIMEState *state, size_t ms) {
        return state->waitForShadowCurrent(ms);
    }
    static void invalidate(PinyinIMEState *state) {
        state->invalidateShadow();
    }
    static void resetNoUi(PinyinIMEState *state) { state->resetState(); }
    static bool inDecode(PinyinIMEState *state) {
        return state->testInDecode_.load(std::memory_order_acquire);
    }
    static size_t typeCount(PinyinIMEState *state) {
        return state->testTypeCount_.load(std::memory_order_relaxed);
    }
    static std::shared_ptr<const ShadowSnapshot>
    snapshot(PinyinIMEState *state) {
        std::lock_guard<std::mutex> lk(state->shadowSnapshotMutex_);
        return state->shadowSnapshot_;
    }
    static bool shadowActive(PinyinIMEState *state) {
        return state->shadowActive_;
    }
    static size_t shadowCandsSize(PinyinIMEState *state) {
        return state->shadowCands_.size();
    }
    static uint64_t generation(PinyinIMEState *state) {
        return state->shadowGeneration_.load();
    }
    static bool longMode(PinyinIMEState *state) { return state->longMode_; }
    static void select(PinyinIMEState *state, size_t idx) {
        state->selectCandidate(idx);
    }
};

} // namespace fcitx

namespace {

class TestInputContext : public fcitx::InputContext {
public:
    explicit TestInputContext(fcitx::InputContextManager &manager)
        : InputContext(manager, "shadow-tsan-test") {
        created();
    }
    ~TestInputContext() override { destroy(); }
    const char *frontend() const override { return "tsan"; }
    std::atomic<int> commits{0};

protected:
    void commitStringImpl(const std::string &) override {
        commits.fetch_add(1, std::memory_order_relaxed);
    }
    void deleteSurroundingTextImpl(int, unsigned int) override {}
    void forwardKeyImpl(const fcitx::ForwardKeyEvent &) override {}
    void updatePreeditImpl() override {}
};

const std::string kFull =
    "jintiantianqihenhaowomenyiqiqugongyuanwanbahehaopengyou";
const std::string kPrefix = kFull.substr(0, 30);

struct RunState {
    std::unique_ptr<fcitx::PinyinIMEState> state;
    std::unique_ptr<TestInputContext> ic;
};

RunState makeState(fcitx::PinyinIMEEngine *engine,
                   fcitx::InputContextManager *manager) {
    RunState r;
    r.ic = std::make_unique<TestInputContext>(*manager);
    r.state = std::make_unique<fcitx::PinyinIMEState>(engine, r.ic.get());
    return r;
}

bool waitDecode(fcitx::PinyinIMEState *state, size_t timeoutMs = 2000) {
    const auto deadline =
        std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (std::chrono::steady_clock::now() < deadline) {
        if (fcitx::PinyinIMEStateTester::inDecode(state)) return true;
        std::this_thread::sleep_for(std::chrono::microseconds(200));
    }
    // 短字符串可能 worker 还没进入 type 就完成了；只要 type 次数 >0 也算跑过。
    return fcitx::PinyinIMEStateTester::typeCount(state) > 0;
}

bool check(bool ok, const char *name) {
    std::fprintf(stderr, "%s %s\n", ok ? "✅" : "❌", name);
    return ok;
}

} // namespace

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    std::atomic<bool> finished{false};
    std::thread watchdog([&finished]() {
        for (int i = 0; i < 240; ++i) {
            if (finished.load(std::memory_order_acquire)) return;
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
        }
        std::fprintf(stderr, "❌ 并发自测超时（join 挂死或死锁）\n");
        std::_Exit(124);
    });

    bool ok = true;
    int argc2 = 1;
    char arg0[] = "shadow_tsan_test";
    char *argv2[] = {arg0, nullptr};
    fcitx::Instance instance(argc2, argv2);
    fcitx::PinyinIMEEngine engine(&instance);
    if (!fcitx::PinyinIMEEngineTester::load(&engine)) {
        std::fprintf(stderr, "❌ 无法加载 libime 数据\n");
        finished = true;
        watchdog.join();
        return 1;
    }
    if (!fcitx::PinyinIMEEngineTester::shadow(&engine)) {
        std::fprintf(stderr, "❌ 无法创建 shadow 解码器\n");
        finished = true;
        watchdog.join();
        return 1;
    }
    fcitx::InputContextManager manager;

    // 0. 预热：TSan 下首次 shadow 解码/CharLM 打分非常慢（冷缓存），
    //    先跑一次不计入断言，避免把冷启动超时误报成快照丢失。
    {
        auto warm = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(warm.state.get(), kPrefix,
                                               kFull);
        fcitx::PinyinIMEStateTester::request(warm.state.get(), kFull);
        const auto t0 = std::chrono::steady_clock::now();
        const bool warmed = fcitx::PinyinIMEStateTester::wait(warm.state.get(),
                                                              30000);
        const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                            std::chrono::steady_clock::now() - t0)
                            .count();
        std::fprintf(stderr, "TSAN warmup: %s in %lldms\n",
                     warmed ? "ok" : "timeout", static_cast<long long>(ms));
    }

    // 1. 快速连续按键：请求槽只保留最新一条，最终快照必须是最后一串。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        std::string last = kFull + "nihao";
        for (int i = 0; i < 24; ++i) {
            fcitx::PinyinIMEStateTester::request(r.state.get(),
                                                 kFull + std::string(
                                                             static_cast<size_t>(i % 3), 'a'));
        }
        fcitx::PinyinIMEStateTester::request(r.state.get(), last);
        ok &= check(fcitx::PinyinIMEStateTester::wait(r.state.get(), 3000),
                    "快速连续按键后等待当前快照");
        auto snap = fcitx::PinyinIMEStateTester::snapshot(r.state.get());
        ok &= check(snap && snap->key == last,
                    "快速连续按键：最终快照等于最后一串");
    }

    // 2. 6ms 请求合并：第二串在 2ms 内到达，第一串不应先解码。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        fcitx::PinyinIMEStateTester::request(r.state.get(), kFull);
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
        const std::string latest = kFull + "nihao";
        fcitx::PinyinIMEStateTester::request(r.state.get(), latest);
        ok &= check(fcitx::PinyinIMEStateTester::wait(r.state.get(), 3000),
                    "6ms 合并后等待当前快照");
        auto snap = fcitx::PinyinIMEStateTester::snapshot(r.state.get());
        ok &= check(snap && snap->key == latest,
                    "6ms 合并：快照为后到的一串");
        ok &= check(fcitx::PinyinIMEStateTester::typeCount(r.state.get()) <= 2,
                    "6ms 合并：没有逐请求重复解码");
    }

    // 3. 长态退格跌回 30 以下：作废旧代数，不发布旧快照。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        fcitx::PinyinIMEStateTester::request(r.state.get(), kFull);
        ok &= check(waitDecode(r.state.get()), "退格用例：worker 已进入解码");
        const uint64_t before = fcitx::PinyinIMEStateTester::generation(r.state.get());
        fcitx::PinyinIMEStateTester::setShort(r.state.get(), "nihao");
        fcitx::PinyinIMEStateTester::invalidate(r.state.get());
        std::this_thread::sleep_for(std::chrono::milliseconds(80));
        ok &= check(fcitx::PinyinIMEStateTester::generation(r.state.get()) > before,
                    "退格跌回 30 以下：代数已前进");
        ok &= check(!fcitx::PinyinIMEStateTester::snapshot(r.state.get()),
                    "退格跌回 30 以下：旧快照已作废");
        ok &= check(!fcitx::PinyinIMEStateTester::longMode(r.state.get()),
                    "退格跌回 30 以下：已退出长态");
    }

    // 4. reset 与 worker 解码并发：reset 期间不读半成品，worker 可正常退出。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        fcitx::PinyinIMEStateTester::request(r.state.get(), kFull);
        ok &= check(waitDecode(r.state.get()), "reset 用例：worker 已进入解码");
        fcitx::PinyinIMEStateTester::resetNoUi(r.state.get());
        std::this_thread::sleep_for(std::chrono::milliseconds(80));
        ok &= check(!fcitx::PinyinIMEStateTester::snapshot(r.state.get()),
                    "reset：快照为空");
        ok &= check(!fcitx::PinyinIMEStateTester::longMode(r.state.get()),
                    "reset：长态已退出");
    }

    // 5. 空格提交：当前快照可用时选中候选并 commit。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        fcitx::PinyinIMEStateTester::request(r.state.get(), kFull);
        ok &= check(fcitx::PinyinIMEStateTester::wait(r.state.get(), 500),
                    "空格提交：拿到当前快照");
        ok &= check(fcitx::PinyinIMEStateTester::shadowActive(r.state.get()) &&
                        fcitx::PinyinIMEStateTester::shadowCandsSize(r.state.get()) > 0,
                    "空格提交：shadow 候选非空");
        fcitx::PinyinIMEStateTester::select(r.state.get(), 0);
        ok &= check(r.ic->commits.load(std::memory_order_relaxed) > 0,
                    "空格提交：已上屏");
    }

    // 6. 数字键提交：候选未同步时 select 内部先 wait 20ms，不能拿旧串上屏。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        fcitx::PinyinIMEStateTester::request(r.state.get(), kFull + "nihao");
        // 故意不 wait：模拟用户刚敲完数字键，UI 快照还没到。
        fcitx::PinyinIMEStateTester::select(r.state.get(), 1);
        ok &= check(r.ic->commits.load(std::memory_order_relaxed) > 0,
                    "数字键提交：等待后已上屏");
    }

    // 7. 析构时 worker 正在解码：析构必须 join，不能读悬垂 shadow context。
    {
        auto r = makeState(&engine, &manager);
        fcitx::PinyinIMEStateTester::enterLong(r.state.get(), kPrefix, kFull);
        fcitx::PinyinIMEStateTester::request(r.state.get(), kFull);
        ok &= check(waitDecode(r.state.get()), "析构用例：worker 已进入解码");
        const auto t0 = std::chrono::steady_clock::now();
        r.state.reset();
        const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                            std::chrono::steady_clock::now() - t0)
                            .count();
        ok &= check(ms < 5000, "析构时 worker 正在解码：join 在 5s 内返回");
    }

    // 8. 两端交替强杀/重建输入上下文：共享一个 engine，反复构造/作废/析构。
    {
        std::atomic<int> errors{0};
        // 注意：fcitx 的 InputContext/InputContextManager 只在主线程构造；
        // 两端并发的是 PinyinIMEState（输入上下文属性）的创建/作废/析构，
        // 共享同一个已创建的 TestInputContext，避免把 fcitx 自身的非线程
        // 安全构造误报成产品竞争。
        TestInputContext sharedIc(manager);
        // v0.9.309：真实 fcitx 只有一个 PinyinIMEEngine，主线程串行创建/销毁
        // PinyinIMEState 及其 PinyinContext；这里只让 shadow worker 并发，
        // 主上下文操作仍按产品契约串行。共享同一个 libime 字典并发 type()
        // 会写坏字典缓存/信号表，最后在 engine 析构处炸成 SEGV（0x18）。
        // 注意：不能用每线程独立 engine 代替——那会改变“单 engine 多 IC”的
        // 真实形态，并掩盖共享 shadowIme_ 的并发问题。
        std::mutex mainContextGate;
        auto worker = [&engine, &sharedIc, &errors, &mainContextGate](int seed) {
            for (int i = 0; i < 40; ++i) {
                std::unique_ptr<fcitx::PinyinIMEState> st;
                {
                    std::lock_guard<std::mutex> lk(mainContextGate);
                    st = std::make_unique<fcitx::PinyinIMEState>(&engine,
                                                                  &sharedIc);
                    fcitx::PinyinIMEStateTester::enterLong(st.get(), kPrefix,
                                                           kFull);
                }
                fcitx::PinyinIMEStateTester::request(
                    st.get(), kFull + std::string(static_cast<size_t>(i % 5), 'a'));
                if ((i + seed) % 3 == 0) {
                    std::this_thread::sleep_for(std::chrono::microseconds(100));
                }
                if ((i + seed) % 4 == 0) {
                    std::lock_guard<std::mutex> lk(mainContextGate);
                    fcitx::PinyinIMEStateTester::resetNoUi(st.get());
                } else {
                    fcitx::PinyinIMEStateTester::invalidate(st.get());
                }
                std::lock_guard<std::mutex> lk(mainContextGate);
                st.reset();
            }
        };
        std::thread a(worker, 0);
        std::thread b(worker, 1);
        a.join();
        b.join();
        ok &= check(errors.load() == 0, "两端交替强杀/重建：完成且无挂死");
    }

    finished.store(true, std::memory_order_release);
    watchdog.join();
    std::fprintf(stderr, "%s\n", ok ? "TSan 并发自测通过 ✅"
                                    : "TSan 并发自测失败 ❌");
    return ok ? 0 : 1;
}
