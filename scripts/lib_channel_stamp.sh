#!/usr/bin/env bash
# 三通道产物的「源码指纹」——只回答一个问题：
#   「dist/ 里那套 rpm/tar，是不是用**现在这份源码**编出来的？」
#
# 为什么需要它：v0.9.644 全链红过一次，原因是 dist/ 里的 tar 是 22:48 打的、README 之后又改过，
# 而 all_smoke 只在「产物缺失」时重建、**产物陈旧却照用**，于是 gate 静默通过了一套旧包。
# 更危险的是另一半：源码改了但产物没重编，二进制就与 deb 不同源，而门禁照样绿。
#
# 指纹只收「会进二进制/包内容」的输入，**不收 README/docs**——文档改动不该逼着重编 400s；
# 文档不同步由 channel_consistency / rpm_mixed 的 doc 提示单独管。
#
# 用法：. scripts/lib_channel_stamp.sh && channel_src_fingerprint /path/to/repo
# 输出：一行 32 位 md5（空输出 = 算不出来，调用方必须当「不可信」处理）

channel_src_fingerprint() {  # <repo_root>
    local root="${1:-.}"
    if [ ! -f "$root/VERSION" ]; then
        return 1
    fi
    (
        cd "$root" || exit 1
        printf 'version=%s\n' "$(tr -d '[:space:]' < VERSION)"
        # 只列真正决定的输入：C++ 源/头/CMake、addon 的源与模板、data 下的字典与配置。
        # 用 LC_ALL=C sort 保证跨机器顺序一致；md5sum 只求和（内容），不含 mtime。
        if [ -d cpp ] || [ -d fcitx5-addon ] || [ -d data ]; then
            # 必须剪掉 build 目录：里面是 cmake 产物（CMakeCache.txt、*.cmake、config.h…），
            # 宿主有、chroot 里被 rsync 排除了 —— 不剪就会「同一份源码算出两枚指纹」，
            # 第 7 条断言立刻红（v0.9.645 就是这么红的，靠它自己抓出了这个 bug）。
            # 显式 -print 且 prune 单独成组：不然 GNU find 会因「含动作但无 -print」而隐式打印，
            # 把 `cpp/build` 这个**目录名**塞进清单（md5sum 对它报 "Is a directory"），
            # 于是「有 build 目录」和「没 build 目录」的机器算出两枚不同指纹。
            find cpp fcitx5-addon data \
                \( -type d -name build -prune \) -o \
                \( -type f \
                   \( -name '*.cpp' -o -name '*.h' -o -name '*.hpp' -o -name 'CMakeLists.txt' \
                      -o -name '*.cmake' -o -name '*.in' -o -name '*.tsv' -o -name '*.dict' \
                      -o -name '*.conf' -o -name '*.json' -o -name '*.txt' \) \
                   -print \) \
                2>/dev/null \
                | LC_ALL=C sort \
                | while IFS= read -r f; do
                      printf '%s  %s\n' "$f" "$(md5sum "$f" | cut -d' ' -f1)"
                  done
        fi
    ) | md5sum | cut -d' ' -f1
}

# 读取 dist 里记下的指纹（文件不存在时输出空）
channel_stamp_read() {  # <dist_dir>
    local f="${1:-.}/.channel_stamp"
    if [ -f "$f" ]; then
        head -1 "$f" | tr -d '[:space:]'
    fi
}
