#!/usr/bin/env bash
# packaging/file_matrix.sh —— 四个打包通道的「文件集合」拉平成一张表（v0.9.582）
#
# 为什么需要：
#   0.9.577 只比了 deb A / deb B 两条通道的文件集合，rpm 与 runtime tar 一直在线外。
#   结果就是：0.9.577 之前 tar 与 rpm 少装 3 个用户词典工具、A 通道少 4 个文件，
#   全都没人发现——因为每个脚本只 grep 自己那一段。
#   这里把四方清单归一化后摆成矩阵，任何「某通道少了/多了文件」一眼可见。
#
# 取清单的方式（都在 chroot 内跑，宿主没有 rpm/dpkg-deb）：
#   deb A  dpkg-deb -c 主包 + cli 包（双包结构，A 通道把 CLI 拆了出去）
#   deb B  dpkg-deb -c 单包（stage_rootfs 产出，CLI 在主包里）
#   rpm    rpm -qlp
#   tar    tar -tzf（条目名去掉 pinyin-ime-<ver>/ 前缀）
#
# 归一化：只比较**文件**（不含目录条目），路径统一成相对根、无前导 ./ 或 /
#
# 用法：
#   bash packaging/file_matrix.sh              # 自动按 VERSION 推路径，缺产物 SKIP
#   bash packaging/file_matrix.sh --strict     # 出现「未豁免的不一致」时 exit 1
#   bash packaging/file_matrix.sh --deb-a P --deb-b P --rpm P --tar P
#   bash packaging/file_matrix.sh --tar-b P    # deb A 的第二个包（cli 包）
#
# 退出码：0 一致（或只有已豁免差异）；1 --strict 下有不一致；2 环境/参数问题
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1

CHROOT=${CHROOT:-/home/user/chroots/noble24}
IN_SRC=${IN_SRC:-/src347}
VER=$(tr -d '[:space:]' < VERSION)
ARCH_DEB=${ARCH_DEB:-amd64}
ARCH_RPM=${ARCH_RPM:-x86_64}
STRICT=0

DEB_A=""
DEB_A_CLI=""
DEB_B=""
RPM=""
TAR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --strict) STRICT=1; shift ;;
        --deb-a)  DEB_A="$2"; shift 2 ;;
        --deb-b)  DEB_B="$2"; shift 2 ;;
        --deb-a-cli) DEB_A_CLI="$2"; shift 2 ;;
        --rpm)    RPM="$2"; shift 2 ;;
        --tar)    TAR="$2"; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -d "$CHROOT" ] || { echo "!! 缺 chroot $CHROOT" >&2; exit 2; }

# 未显式给路径时按版本自动推导
DIST="$CHROOT$IN_SRC/dist"   # 宿主视角的路径（/src347 只在 chroot 里存在）
: "${DEB_A:=$CHROOT/tmp/debbuild/pinyin-ime_${VER}-1_${ARCH_DEB}.deb}"
: "${DEB_A_CLI:=$CHROOT/tmp/debbuild/pinyin-ime-cli_${VER}-1_${ARCH_DEB}.deb}"
: "${DEB_B:=$DIST/pinyin-ime_${VER}_${ARCH_DEB}.deb}"
: "${RPM:=$DIST/pinyin-ime-${VER}-1.${ARCH_RPM}.rpm}"
: "${TAR:=$DIST/pinyin-ime-runtime-${VER}-${ARCH_RPM}.tar.gz}"

TMP=$(mktemp -d)
trap cleanup EXIT

# chroot 内的路径：
#   - 已在 $CHROOT 下 → 去掉前缀直接用；
#   - 宿主任意路径（自测/手工传参）→ 拷到 chroot 的 /tmp 再读，退出时清理。
# 早期版本直接去掉前缀，宿主的 /tmp/xxx 在 chroot 里看不到 → 清单为空 →
# 「某通道一个文件都没有」会被当成「该通道不存在」而静默跳过，矩阵照样 OK。
STAGED=()
stage_for_chroot() {
    local f="$1" dst
    case "$f" in
        "$CHROOT"*) echo "${f#"$CHROOT"}"; return 0 ;;
    esac
    dst="/tmp/file_matrix_$$_$(basename "$f")"
    if ! sudo mkdir -p "$CHROOT/tmp" 2>/dev/null; then return 1; fi
    if ! sudo cp "$f" "$CHROOT$dst" 2>/dev/null; then return 1; fi
    STAGED+=("$CHROOT$dst")
    echo "$dst"
}
cleanup() {
    local s
    for s in "${STAGED[@]:-}"; do [ -n "$s" ] && sudo rm -f "$s" 2>/dev/null; done
    rm -rf "$TMP"
}
have() { [ -f "$1" ]; }

# ---------- 取清单 ----------
log() { printf '\n[MATRIX] %s\n' "$1"; }

# deb：dpkg-deb -c 第 6 列起是路径；跳过目录（以 / 结尾）
list_deb() {
    local f="$1"
    [ -f "$f" ] || return 1
    local p; p=$(stage_for_chroot "$f") || return 1
    sudo chroot "$CHROOT" dpkg-deb -c "$p" 2>/dev/null \
        | awk '{ $1=$2=$3=$4=$5=""; sub(/^ +/,""); print }' \
        | sed 's#^\./##; s# -> .*$##' | grep -v '/$' | sort
}

# rpm：rpm -qlp 绝对路径，去前导 /
list_rpm() {
    local f="$1"
    [ -f "$f" ] || return 1
    # rpm -ql 会把 %dir 也列出来（deb 的 -c 不会），必须按 FILEMODES 首字母过滤目录
    local p; p=$(stage_for_chroot "$f") || return 1
    sudo chroot "$CHROOT" rpm -qlp --qf '[%{FILEMODES:perms} %{FILENAMES}\n]' \
        "$p" 2>/dev/null \
        | awk '$1 ~ /^d/{next} {print $2}' \
        | sed 's#^/##' | grep -v '/$' | sort
}

# tar：条目去掉 pinyin-ime-<ver>/ 前缀（兼容无前缀的老包）
list_tar() {
    local f="$1"
    [ -f "$f" ] || return 1
    local p; p=$(stage_for_chroot "$f") || return 1
    sudo chroot "$CHROOT" tar -tzf "$p" 2>/dev/null \
        | awk '/\/$/{next} {sub(/^(\.\/)?pinyin-ime[^\/]*\//,""); print}' \
        | grep -v '^$' | sort
}

log "版本 $VER | chroot $CHROOT"

COLS=()
declare -A SET=()

fill_col() {  # name, file...
    local name="$1"; shift
    local out="$TMP/$name.txt"
    : > "$out"
    for f in "$@"; do
        [ -z "$f" ] && continue
        if ! have "$f"; then continue; fi
        case "$name" in
            debA) list_deb "$f" >> "$out" ;;
            debB) list_deb "$f" >> "$out" ;;
            rpm)  list_rpm "$f" >> "$out" ;;
            tar)  list_tar "$f" >> "$out" ;;
        esac
    done
    sort -u -o "$out" "$out"
    if [ -s "$out" ]; then
        COLS+=("$name")
        SET["$name"]="$out"
    fi
}

fill_col debA "$DEB_A" "$DEB_A_CLI"
fill_col debB "$DEB_B"
fill_col rpm  "$RPM"
fill_col tar  "$TAR"

if [ ${#COLS[@]} -lt 2 ]; then
    echo "!! 可用的通道少于 2 个，无法比较。检查产物是否已构建：" >&2
    echo "   deb A: $DEB_A / $DEB_A_CLI" >&2
    echo "   deb B: $DEB_B" >&2
    echo "   rpm  : $RPM" >&2
    echo "   tar  : $TAR" >&2
    exit 2
fi

printf '通道: %s\n' "${COLS[*]}"

# ---------- 已知豁免 ----------
# 写了理由的差异才算「合规」；没写理由的差异在 --strict 下一律 FAIL。
# 格式：<通道>:<路径前缀>|<理由>
EXEMPT=(
  # ---- 便携包（tar）专有 ----
  "tar:etc/|tar 面向 \$HOME 本地安装，不写系统配置（\$HOME 下也没有 /etc）"
  "tar:usr/lib/systemd/|便携包不注册系统服务"
  "tar:usr/share/doc/|许可证/版权文件由包管理器通道携带，便携包不重复占空间"
  "*:usr/share/libime/|便携包自带 zh_CN.lm/sc.dict（BUILD-INFO 的 data 字段标注），系统包走 libime-data 依赖"
  "*:BUILD-INFO.txt|便携包元数据（版本/数据来源/构建时间），系统包不需要"
  "*:install.sh|便携包安装脚本，系统包由包管理器负责"
  "*:uninstall.sh|便携包卸载脚本，系统包由包管理器负责"
  # ---- 发行版布局差异（天然不可能四方一致）----
  "*:usr/lib64/fcitx5/|Fedora/RHEL 惯例装 /usr/lib64，Debian/tar 走 multiarch"
  "*:usr/lib/x86_64-linux-gnu/fcitx5/|deb 的 multiarch 路径，rpm/Fedora 不使用"
  # ---- 文档布局 ----
  "*:usr/share/doc/|deb 为 .gz 压缩且按包拆分，rpm 走 %doc 未压缩——内容一致、路径不同"
  # ---- deb 的 /etc 由 postinst 现造，不进包（0.9.609 起）----
  # 0.9.609 之前 deb 直接把 classicui.conf 装进 /etc；之后改成「随包只带模板
  # /usr/share/pinyin-ime/classicui.conf，装的时候 postinst 在文件不存在时创建」——
  # 因为 /etc 下的文件会被 dpkg 当 conffile，机器上已有一个同名的非本包文件时**非交互安装直接失败**。
  # 所以 debA 里没有 etc/xdg/fcitx5/conf/classicui.conf 不是漏装，是设计；装完它一定在（由
  # deb_lifecycle_smoke 断言）。这条豁免 0.9.636 才补上——矩阵是手工工具、没进门禁，设计改了没人发现。
  "debA:etc/xdg/fcitx5/conf/classicui.conf|0.9.609 起 deb 只随包带模板，/etc 下这份由 postinst 现造"
  # ---- CLI 拆包结构：A 通道 CLI 在独立 deb 里，矩阵已把 cli 包合并统计 ----
  "debB:usr/bin/pinyin_ime_cli|A/B 双包结构差异，矩阵已合并 cli 包统计"
)

is_exempt() {  # col path -> 0 命中
    local col="$1" path="$2" rule
    for rule in "${EXEMPT[@]}"; do
        local c="${rule%%:*}" p="${rule#*:}"
        p="${p%%|*}"
        # `*:` 表示「与通道无关的布局差异」。只用于发行版路径惯例（/usr/lib64 vs multiarch）、
        # 便携包专有文件这类**天然不可能四方一致**的项；绝不用它掩盖「某通道真漏装」。
        [ "$c" = "*" ] || [ "$c" = "$col" ] || continue
        case "$path" in "$p"*) return 0 ;; esac
    done
    return 1
}

# ---------- 全集 ----------
: > "$TMP/all.txt"
for c in "${COLS[@]}"; do cat "${SET[$c]}" >> "$TMP/all.txt"; done
sort -u -o "$TMP/all.txt" "$TMP/all.txt"

TOTAL=$(grep -c . "$TMP/all.txt" || true)
printf '并集文件数: %s\n' "$TOTAL"

# ---------- 打表 ----------
log "文件集合矩阵（✅ 有 / — 无；括号内为豁免）"
printf '%-58s' "file"
for c in "${COLS[@]}"; do printf ' %-6s' "$c"; done
printf '\n'

MISS_N=0
EXEMPT_N=0
MISS_LINES=""

while read -r path; do
    [ -z "$path" ] && continue
    line=$(printf '%-58s' "$path")
    rowmiss=0
    for c in "${COLS[@]}"; do
        if grep -Fxq "$path" "${SET[$c]}"; then
            line+=" $(printf '%-6s' '✅')"
        else
            if is_exempt "$c" "$path"; then
                line+=" $(printf '%-6s' '(-)')"
                EXEMPT_N=$((EXEMPT_N+1))
            else
                line+=" $(printf '%-6s' '❌')"
                rowmiss=1
            fi
        fi
    done
    if [ "$rowmiss" -eq 1 ]; then
        MISS_N=$((MISS_N+1))
        MISS_LINES+="  $path"$'\n'
    fi
    printf '%s\n' "$line"
done < "$TMP/all.txt"

log "汇总：并集 $TOTAL 个文件 | 未豁免缺失 $MISS_N 项 | 已豁免差异 $EXEMPT_N 项"
if [ "$MISS_N" -ne 0 ]; then
    printf '未豁免缺失明细：\n%s' "$MISS_LINES"
    if [ "$STRICT" -eq 1 ]; then
        echo "FILE MATRIX | FAIL（--strict）"
        exit 1
    fi
    echo "FILE MATRIX | WARN（未加 --strict，仅供参考）"
    exit 0
fi

echo "FILE MATRIX | OK（${COLS[*]} 一致，仅剩已豁免差异）"
exit 0
