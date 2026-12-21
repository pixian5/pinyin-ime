#!/usr/bin/env bash
# packaging/check_install_parity.sh —— 三种打包后端的数据文件安装一致性（v0.9.563）
#
# 为什么需要：addon 只在 /usr/share/pinyin-ime/ 下找 lexicon.txt 与 char_trigram.bin。
# 后端有三套（rpm spec / debian rules / build_packages.sh 的 tar），历史上 deb 漏装这两个文件：
# 表现是「deb 装完能打字，但补充词库不生效、字符重排模型不加载」，日志里只有一条 WARN，
# 用户完全看不出是包的问题。这个脚本把三套安装集对齐，缺一个就红。
#
# 退出码：0 一致；1 有后端缺文件。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

FILES=(
    "usr/share/pinyin-ime/lexicon.txt"
    "usr/share/pinyin-ime/char_trigram.bin"
)
BACKENDS=(
    "rpm spec:packaging/pinyin-ime.spec"
    "debian:packaging/debian/rules"
    "tar:scripts/build_packages.sh"
)

fail=0
# 源文件必须是真实非空文件：surface 上「路径写对但装了个空文件」同样会让 addon 不加载
for src in data/lexicon.txt data/char_trigram.bin; do
    if [ -s "$src" ]; then
        echo "PARITY OK   | source | $src ($(stat -c %s "$src") bytes)"
    else
        echo "PARITY MISS | source | $src 缺失或为空"
        fail=1
    fi
done

for backend in "${BACKENDS[@]}"; do
    name="${backend%%:*}"
    file="${backend#*:}"
    if [ ! -f "$file" ]; then
        echo "PARITY | $name 缺文件 $file"
        fail=1
        continue
    fi
    for f in "${FILES[@]}"; do
        # 三种后端写法不同（绝对路径 / $root 前缀 / %files 条目），统一只匹配相对片段
        if grep -q "usr/share/pinyin-ime/$(basename "$f")" "$file"; then
            echo "PARITY OK   | $name | $(basename "$f")"
        else
            echo "PARITY MISS | $name | $(basename "$f") <- 该后端没装这个文件"
            fail=1
        fi
    done
done

if [ "$fail" -ne 0 ]; then
    echo "PARITY | 失败：有后端缺数据文件" >&2
    exit 1
fi
echo "PARITY | 三后端数据文件一致"
