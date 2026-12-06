// pinyin_corrector.h — M3 纠错模块的 C++ 原生移植（前端）。
//
// 与 correction/corrector.py 的 `correct()` 语义一致：输入连续全拼（可能打错），
// 输出「切分 + 纠错」后的正确音节列表。数据固化在 correction_data.h（生成器
// correction/generate_cpp_data.py），运行时无 Python 依赖，替换行模式每行 fork
// Python 的桥接（correction/fix_pinyin.py）。
#pragma once

#include <optional>
#include <string>
#include <vector>

namespace pinyin_corrector {

// 纠正连续全拼，返回最优音节切分（可能含纠错）。无法纠或空输入返回 nullopt。
// v0.9.329：内部按输入前缀缓存 Viterbi 前沿；同线程重复/增量调用结果与全量重算一致。
std::optional<std::vector<std::string>> correct(const std::string &pinyin,
                                                int maxDist = 2);

// 判断是否为「零编辑可完整切分」的全拼输入（简拼/双拼/混合输入返回 false）。
// 供解码前端使用：只有真全拼才值得做纠错，避免把简拼误纠成其他全拼。
bool is_full_pinyin(const std::string &pinyin);

// 判断当前输入是否「值得走纠错」（比 is_full_pinyin 更宽的保守门控）：
//   ① 零编辑可切分（真全拼，含音节内打错如 senme——本就是合法音节串）→ true；
//   ② 全辅音串（删元音型重错）：仅当恰好补 1 个元音（maxDist=1、结果长 n+1）得到
//      **单个合法音节**（zhng→zhong/zheng）才 true；n>=4（多数 3 字简拼仍拦下）。
//   ③ 含元音的「疑似全拼打错」：长度 >= 3、纠正结果与输入等长（纯替换型，不做
//      插入/删除）、替换数 1~2 处、纠正后 <= 2 音节。
// 目的：放开第 7/14 轮声明的边界（zhing→zheng 替换型、zhng 删元音型），同时不误伤
// 简拼（zg/bjdx：无元音且非单音节兜底）、双拼与混合输入（bjdaxue：音节数 > 2 或不等长）。
bool should_correct(const std::string &pinyin);

// 便捷封装：纠正后串成 `'` 分隔字符串（供解码前端）；失败返回空串。
std::string correct_to_string(const std::string &pinyin, int maxDist = 2);

// v0.9.326：默认解码前的保守自动纠错。
// 仅处理「非全拼、等长、1~2 处替换、纠正后仍是合法全拼」的输入；
// 全拼、简拼、英文、混合输入与插入/删除型错误一律返回空串，避免误伤。
std::string auto_correct_to_string(const std::string &pinyin);

// v0.9.329：清空当前线程的纠错前缀缓存（测试/基准隔离用）。
// 生产路径无需调用；缓存按输入前缀增量复用 Viterbi 前沿，结果与全量重算一致。
void clear_prefix_cache();

} // namespace pinyin_corrector
