// tests/latency_probe_fake_addon.cpp —— 假 addon（v0.9.560）
//
// 编译成 libpinyinime.so，供探针夹具验证「dlopen 找到已加载 addon → dlsym 拿到真实函数 →
// 调用后仍写 gate.tsv」这条完整链路。符号形状与真 addon 一致（同名 mangled 成员函数），
// 另导出 C 函数 fake_addon_calls() 给夹具断言「探针真的调到了我们」——
// 否则探针在 g_real_note==nullptr 时也会写 gate，夹具会假绿。
#include <cstddef>

namespace {
int gNoteCalls = 0;
int gUpdateCalls = 0;
}  // namespace

namespace fcitx {
class PinyinIMEState {
public:
    void noteProfileKey();
    void updateUI();
};
}  // namespace fcitx

void fcitx::PinyinIMEState::noteProfileKey() { ++gNoteCalls; }
void fcitx::PinyinIMEState::updateUI() { ++gUpdateCalls; }

extern "C" int fake_addon_calls() { return gNoteCalls * 1000 + gUpdateCalls; }
