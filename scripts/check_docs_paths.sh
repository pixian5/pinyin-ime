#!/bin/bash
# v0.9.632：常设上手文档「说的东西真的存在吗」巡检。
#
# 为什么要有：`docs/` 里的历史文档允许过时（那是当时的记录），但**上手文档**是用户照着抄的。
# 0.9.631 之前 INSTALL.md 让人跑 `pinyin-ime --check-install`——可执行文件叫 `pinyin_ime_cli`
# （下划线），`pinyin-ime` 只是**包名**，用户第一条命令就是 command not found；同一份文档还让人跑
# `scripts/build_native.sh`、`scripts/build_cpp.sh`，这两个文件根本不存在。这类错误不会让任何
# 门禁变红，所以单独做一条检查。
#
# 只扫「上手文档」：INSTALL.md / QUICKSTART.md / TROUBLESHOOTING.md。
# README.md 里大段是历史 changelog（含 0.9.1xx 期的老脚本名），不做路径检查——
# 那是有意保留的档案，不是让人抄的命令。
#
# 检查三件事：
#   1. 文中的仓库内路径（scripts/ packaging/ tests/ cpp/ fcitx5-addon/ docs/ bench/）必须存在；
#   2. 文中 `](相对路径)` 链接必须存在；
#   3. 不许把**包名**当**命令**用：行内出现 `pinyin-ime -x` / `pinyin-ime --xxx` 判红
#      （正确写法是 `pinyin_ime_cli`；`apt install ./pinyin-ime_...`、`pacman -S pinyin-ime`
#      这类「包名正当用法」放行）。
#
# 退出码：0 = 干净；1 = 有失效引用（逐条打印 文件:行号: 问题）；2 = 环境问题。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

DOCS=(INSTALL.md QUICKSTART.md TROUBLESHOOTING.md)
# 自测用：允许替换被扫文档清单（正常调用不会设这个变量）
if [ -n "${DOCS_PATHS_DOCS:-}" ]; then
    read -r -a DOCS <<< "$DOCS_PATHS_DOCS"
fi

# --self-test：造一份带已知错误的上手文档，必须判红；再造一份干净的，必须判绿。
# 没有这条自测的话，「巡检永远绿」和「巡检根本没扫到东西」看起来一模一样。
if [ "${1:-}" = "--self-test" ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    cat > "$tmp/good.md" <<'EOF'
跑 `pinyin_ime_cli --check-install` 看自检；构建见 `scripts/build_full_source.sh`。
EOF
    cat > "$tmp/bad-path.md" <<'EOF'
构建：`bash scripts/build_native.sh`
EOF
    cat > "$tmp/bad-cmd.md" <<'EOF'
第一条命令：`pinyin-ime --check-install`
EOF
    cat > "$tmp/bad-link.md" <<'EOF'
见 [架构](docs/NOT-A-REAL-FILE.md)
EOF
    rc_good=0; rc_bad=0
    DOCS_PATHS_DOCS="$tmp/good.md" bash "$0" >/dev/null 2>&1 || rc_good=$?
    for f in bad-path bad-cmd bad-link; do
        DOCS_PATHS_DOCS="$tmp/$f.md" bash "$0" >/dev/null 2>&1 && rc_bad=$((rc_bad + 1))
    done
    if [ "$rc_good" -eq 0 ] && [ "$rc_bad" -eq 0 ]; then
        echo "DOCS PATHS SELFTEST OK（干净文档放行；坏路径/坏命令名/坏链接三种都判红）"
        exit 0
    fi
    echo "DOCS PATHS SELFTEST FAIL（干净文档 rc=$rc_good 应为 0；三种坏文档里漏判 $rc_bad 个）" >&2
    exit 1
fi

problems=()

# 1) 仓库内路径必须存在
while IFS=$'\t' read -r file lineno path; do
    [ -z "${file:-}" ] && continue
    case "$path" in
        *'<'*|*'>'*|*'x.y.z'*|*'*'*|*'xxx.md') continue ;;   # 占位符行不检查
    esac
    [ -e "$path" ] || problems+=("$file:$lineno 引用不存在的路径：$path")
done < <(grep -HnoE '(scripts|packaging|tests|cpp|fcitx5-addon|docs|bench)/[A-Za-z0-9_./-]+\.(sh|py|cpp|h|md|tsv|json|conf|spec)' \
             "${DOCS[@]}" 2>/dev/null | awk -F: '{print $1"\t"$2"\t"$3}')

# 2) 相对链接必须存在（grep -o 只给 FILE:LINENO:](TARGET)，这里手工拆三段）
while IFS= read -r hit; do
    [ -z "$hit" ] && continue
    file="${hit%%:*}"
    rest="${hit#*:}"
    lineno="${rest%%:*}"
    target="${rest#*:}"
    target="${target#](}"
    target="${target%)}"
    case "$target" in
        http*|'#'*|mailto*) continue ;;
        *'<'*|*'>'*) continue ;;
    esac
    [ -e "$target" ] || problems+=("$file:$lineno 失效链接：$target")
done < <(grep -HnoE '\]\([^)]+\)' "${DOCS[@]}" 2>/dev/null)

# 3) 包名不许当命令用
while IFS=$'\t' read -r file lineno text; do
    [ -z "${file:-}" ] && continue
    problems+=("$file:$lineno 把包名当命令用（可执行文件是 pinyin_ime_cli，不是 pinyin-ime）")
done < <(grep -HnoE '(^|[[:space:]|`])`?pinyin-ime`?[[:space:]]+(-{1,2}[A-Za-z][A-Za-z-]*)' \
             "${DOCS[@]}" 2>/dev/null \
         | grep -vE 'apt install|apt-get install|dnf install|zypper install|pacman -S|rpm -i|dpkg -i' \
         | awk -F: '{l=$1; n=$2; sub(/^[^:]*:[^:]*:/, "", $0); print l"\t"n"\t"$0}')

if [ "${#problems[@]}" -gt 0 ]; then
    printf 'DOCS PATHS FAIL（%d 条）\n' "${#problems[@]}" >&2
    for p in "${problems[@]}"; do printf '  %s\n' "$p" >&2; done
    printf '提示：上手文档必须能被用户照抄执行；历史记录请写进 docs/ 而不是改上手文档。\n' >&2
    exit 1
fi
echo "DOCS PATHS OK（${#DOCS[@]} 份上手文档：路径/链接/命令名全部对得上）"
exit 0
