#!/bin/bash
# v0.9.632：常设上手文档「说的东西真的存在吗」巡检。
#
# 为什么要有：`docs/` 里的历史文档允许过时（那是当时的记录），但**上手文档**是用户照着抄的。
# 0.9.631 之前 INSTALL.md 让人跑 `pinyin-ime --check-install`——可执行文件叫 `pinyin_ime_cli`
# （下划线），`pinyin-ime` 只是**包名**，用户第一条命令就是 command not found；同一份文档还让人跑
# `scripts/build_native.sh`、`scripts/build_cpp.sh`，这两个文件根本不存在。这类错误不会让任何
# 门禁变红，所以单独做一条检查。
#
# 扫「上手文档」：INSTALL.md / QUICKSTART.md / TROUBLESHOOTING.md，外加 README.md 里
# `<!-- docs-check:begin -->` 与 `<!-- docs-check:end -->` **之间**那一段（v0.9.633）。
# README 后面几屏是历史 changelog（含 0.9.1xx 期的老脚本名），那是有意保留的档案、不扫；
# 用显式锚点而不是「前 N 行」，行号才不会随文档增长漂掉。
#
# 检查三件事：
#   1. 文中的仓库内路径（scripts/ packaging/ tests/ cpp/ fcitx5-addon/ docs/ bench/）必须存在；
#   2. 文中 `](相对路径)` 链接必须存在；
#   3. 不许把**包名**当**命令**用：行内出现 `pinyin-ime -x` / `pinyin-ime --xxx` 判红
#      （`apt install ./pinyin-ime_...`、`pacman -S pinyin-ime` 这类「包名正当用法」放行）。
#      v0.9.636 起这条规则**跟着事实走**：三条通道真的装了 /usr/bin/pinyin-ime（指向
#      pinyin_ime_cli 的符号链接），所以「包名当命令」现在确实能跑，文档这么写不算错；
#      一旦包里的链接被删（ALIAS_SHIPPED=0），同样写法立刻回到判红——规则不许比事实更松。
#      自测用 DOCS_PATHS_NO_ALIAS=1 可以强制「没有别名」的世界，验证这条规则还有判别力。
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

# v0.9.636：/usr/bin/pinyin-ime 这个别名到底有没有真的进包？判据就看打包定义本身：
# rpm 的 %files 有没有它、stage 树有没有真的建链接。两处都在才算「包名能当命令」。
ALIAS_SHIPPED=0
if grep -qxF '/usr/bin/pinyin-ime' packaging/pinyin-ime.spec 2>/dev/null \
   && grep -qF 'ln -sfn pinyin_ime_cli "$root/usr/bin/pinyin-ime"' scripts/build_packages.sh 2>/dev/null; then
    ALIAS_SHIPPED=1
fi
[ "${DOCS_PATHS_NO_ALIAS:-0}" = "1" ] && ALIAS_SHIPPED=0   # 自测用：模拟「包里没有别名」

# README 上手段的行号范围（两个锚点之间）；没有锚点就整体不扫 README，并在末尾说明。
README_MD="${DOCS_PATHS_README:-README.md}"   # 自测用：允许指向临时文件
RM_A=""
RM_B=""
if [ -f "$README_MD" ]; then
    RM_A=$(grep -nF 'docs-check:begin' "$README_MD" | head -1 | cut -d: -f1)
    RM_B=$(grep -nF 'docs-check:end'   "$README_MD" | head -1 | cut -d: -f1)
    [ -n "$RM_A" ] && [ -n "$RM_B" ] && [ "$RM_A" -lt "$RM_B" ] || { RM_A=""; RM_B=""; }
fi

# scan <ERE>：输出 FILE:LINENO:MATCH（README 只在上手段范围内扫）
scan() {
    local re="$1" f
    for f in "${DOCS[@]}"; do
        grep -HnoE "$re" "$f" 2>/dev/null
    done
    if [ -n "$RM_A" ]; then
        grep -HnoE "$re" "$README_MD" 2>/dev/null | awk -F: -v a="$RM_A" -v b="$RM_B" '$2+0>=a && $2+0<=b'
    fi
}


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
        # bad-cmd 要钉两件事：①「没有别名」时必须判红（规则还有判别力）；
        # ②「别名真的在包里」时必须放过（否则文档里写着能跑的命令被规则冤判）。
        DOCS_PATHS_NO_ALIAS=1 DOCS_PATHS_DOCS="$tmp/$f.md" bash "$0" >/dev/null 2>&1 \
            && rc_bad=$((rc_bad + 1))
    done
    # 别名存在时同一条命令必须变绿：这是 0.9.636 之后的正确状态
    rc_alias=0
    if [ "$ALIAS_SHIPPED" = "1" ]; then
        DOCS_PATHS_DOCS="$tmp/bad-cmd.md" bash "$0" >/dev/null 2>&1 || rc_alias=1
    fi
    # README 锚点范围负对照：锚点内注入坏路径必须被抓，锚点外注入必须放过。
    rc_range=0
    ( cd "$(mktemp -d)" && : ) >/dev/null 2>&1 || true
    if [ -f "$ROOT/README.md" ] && [ -n "$RM_A" ]; then
        cp "$ROOT/README.md" "$tmp/README.md"
        {
            printf '# fake\n\n<!-- docs-check:begin -->\n'
            printf '坏路径：`bash scripts/definitely_missing.sh`\n'
            printf '<!-- docs-check:end -->\n\n'
            printf '历史区（不该被扫）：`bash scripts/also_missing.sh`\n'
        } > "$tmp/README.md"
        # 在临时目录里跑：README 与 DOCS 都用临时文件，避免碰真仓库
        if DOCS_PATHS_DOCS="$tmp/good.md" DOCS_PATHS_README="$tmp/README.md" \
                bash "$ROOT/scripts/check_docs_paths.sh" >"$tmp/range.out" 2>&1; then
            echo "  （README 范围负对照没抓到坏路径）" >&2
            rc_range=1
        fi
        grep -q 'definitely_missing.sh' "$tmp/range.out" || { echo "  （报错里没提锚点内的坏路径）" >&2; rc_range=1; }
        grep -q 'also_missing.sh' "$tmp/range.out" && { echo "  （锚点外的历史区被误扫了）" >&2; rc_range=1; }
    fi
    if [ "$rc_good" -eq 0 ] && [ "$rc_bad" -eq 0 ] && [ "$rc_range" -eq 0 ] && [ "$rc_alias" -eq 0 ]; then
        echo "DOCS PATHS SELFTEST OK（干净文档放行；坏路径/坏命令名/坏链接在「没有别名」时全判红；别名真在包里时放行；README 锚点范围只扫锚点内）"
        exit 0
    fi
    echo "DOCS PATHS SELFTEST FAIL（干净文档 rc=$rc_good 应为 0；三种坏文档里漏判 $rc_bad 个；README 范围对照 rc=$rc_range；别名放行 rc=$rc_alias）" >&2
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
done < <(scan '(scripts|packaging|tests|cpp|fcitx5-addon|docs|bench)/[A-Za-z0-9_./-]+\.(sh|py|cpp|h|md|tsv|json|conf|spec)' \
             | awk -F: '{print $1"\t"$2"\t"$3}')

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
done < <(scan '\]\([^)]+\)')

# 3) 包名不许当命令用
while IFS=$'\t' read -r file lineno text; do
    [ -z "${file:-}" ] && continue
    # 包里真有别名（0.9.636+）时，`pinyin-ime --xxx` 是能跑的命令，不算错
    [ "$ALIAS_SHIPPED" = "1" ] && continue
    problems+=("$file:$lineno 把包名当命令用（可执行文件是 pinyin_ime_cli，不是 pinyin-ime）")
done < <(scan '(^|[[:space:]|`])`?pinyin-ime`?[[:space:]]+(-{1,2}[A-Za-z][A-Za-z-]*)' \
         | grep -vE 'apt install|apt-get install|dnf install|zypper install|pacman -S|rpm -i|dpkg -i' \
         | awk -F: '{l=$1; n=$2; sub(/^[^:]*:[^:]*:/, "", $0); print l"\t"n"\t"$0}')

if [ "${#problems[@]}" -gt 0 ]; then
    printf 'DOCS PATHS FAIL（%d 条）\n' "${#problems[@]}" >&2
    for p in "${problems[@]}"; do printf '  %s\n' "$p" >&2; done
    printf '提示：上手文档必须能被用户照抄执行；历史记录请写进 docs/ 而不是改上手文档。\n' >&2
    exit 1
fi
if [ -n "$RM_A" ]; then
    echo "DOCS PATHS OK（${#DOCS[@]} 份上手文档 + README 第 ${RM_A}-${RM_B} 行：路径/链接/命令名全部对得上）"
else
    echo "DOCS PATHS OK（${#DOCS[@]} 份上手文档：路径/链接/命令名全部对得上；README 无锚点，未扫）"
fi
exit 0
