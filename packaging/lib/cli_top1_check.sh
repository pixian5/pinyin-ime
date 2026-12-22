#!/usr/bin/env bash
# cli_top1_check.sh —— 共用：装出来的 CLI「真的出对字」核对（v0.9.594）
#
# 为什么需要：三条通道（tar / rpm / deb）的安装后核对以前只验「文件在不在、路径对不对」。
# 自检（--check-install）也只看文件。于是包里若打进**一个错的二进制**（旧版残留、编到一半、
# 数据路径写死），三条通道全会绿，用户一打字就发现坏 —— 这类问题只能靠「喂真输入、比 top1」发现。
#
# 用法（在调用方脚本里 source 后使用）：
#   cli_top1_check <cli 路径> <lm 路径> <dict 路径> <例数> <期望文件>
#     <期望文件>：bench/snapshots/cli_expected.tsv（`拼音<TAB>期望 top1`，# 开头为注释）
#   调用后读 CLI_TOP1_GOOD / CLI_TOP1_N 拿到数字，用来打印「$GOOD/$N 例一致」。
#   设 CLI_TOP1_GROUPS=1 时按「长句 / 撇号多音 / 短码」分组轮流取例（v0.9.599），
#   避免只取文件开头那几条中长词、短码与切音路径永远没被验证。
#
# 返回：0 = 全部一致；1 = 有差异 / rc≠0 / 行数不符；2 = 环境或文件缺失。
#
# 踩过的坑：
#   - 必须走 batch 模式（--batch + --top-k），与 bench/eval.py 同一入口。用 stdin 交互模式
#     拿到的是带编号的交互输出，不是 Tab 分隔候选，会把对的判成错的（0.9.593 实测）。
#   - --user-data 必须指到临时目录，否则自学习会污染比对（同一输入两次结果不同）。
#   - 跨 chroot 场景（deb 生命周期在宿主跑、包装在 chroot 里）：设 CLI_TOP1_JAIL=<chroot 路径>，
#     此时 <cli>/<lm>/<dict> 一律按 **chroot 内路径**给（如 /usr/bin/pinyin_ime_cli），
#     临时文件建在 <chroot>/tmp 下，比对仍在宿主做。
#     注意不能直接在宿主执行 chroot 里的二进制：宿主 glibc 往往比 chroot 旧
#     （实测 `GLIBC_2.38 not found`），必须在 chroot 里跑。
cli_top1_check() {
    local cli="$1" lm="$2" dict="$3" limit="${4:-10}" exp="${5:-}"
    local jail="${CLI_TOP1_JAIL:-}"
    local run_prefix=()
    if [ -n "$jail" ]; then
        run_prefix=(sudo -n chroot "$jail")
        case "$exp" in "$jail"/*) exp="${exp#"$jail"}" ;; esac
    fi
    _ct_run() { if [ ${#run_prefix[@]} -gt 0 ]; then "${run_prefix[@]}" "$@"; else "$@"; fi; }
    CLI_TOP1_GOOD=0
    CLI_TOP1_N=0
    if [ -n "$jail" ] && [ ! -x "$jail$cli" ]; then
        echo "  ..   CLI 不可执行：$jail$cli"
        return 2
    elif [ -z "$jail" ] && [ ! -x "$cli" ]; then
        echo "  ..   CLI 不可执行：$cli"
        return 2
    fi
    if [ -z "$exp" ] || [ ! -f "$exp" ]; then
        echo "  ..   缺期望文件：${exp:-<未指定>}"
        return 2
    fi
    local tmpd tmpbase="/tmp"
    [ -n "$jail" ] && tmpbase="$jail/tmp"
    tmpd="$(mktemp -d "$tmpbase/cli-top1.XXXXXX")" || return 2
    # 交给被调 CLI 的路径：jail 模式下要剥掉 chroot 前缀
    local cli_arg="$cli" lm_arg="$lm" dict_arg="$dict" dir_in="$tmpd"
    if [ -n "$jail" ]; then dir_in="${tmpd#"$jail"}"; fi
    # 取用例（跳过注释与空行），格式 `拼音<TAB>期望`
    grep -v '^#' "$exp" | grep -v '^[[:space:]]*$' > "$tmpd/all.tsv"
    if [ "${CLI_TOP1_GROUPS:-0}" = "1" ]; then
        # v0.9.599：以前是 `head -n limit`——取的正好是文件开头那 10 条，**全是中长词**。
        # 于是「短码（nh/zg/cpu）」「带撇号的多音节（xi'an/qi'an）」永远没被装出来的 CLI 验过：
        # 前者走的是完全不同的前缀解析路径，后者走的是切音路径，坏法完全不同。
        # 这里按客观特征分组轮流取：长句（>=12）/ 撇号多音 / 短码（<=3），取不满再按原序补齐。
        # 分组只用输入字符串本身的客观特征，不写「哪些词算多音字」这种会过时的词表。
        python3 - "$tmpd/all.tsv" "$limit" > "$tmpd/exp.tsv" <<'PYGRP'
import sys

rows = [line.rstrip("\n") for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
limit = int(sys.argv[2])
pins = [row.split("\t")[0] for row in rows]
long_ = [i for i, p in enumerate(pins) if len(p) >= 12]
poly = [i for i, p in enumerate(pins) if "'" in p]
short = [i for i, p in enumerate(pins) if len(p) <= 3]
groups = [g for g in (long_, poly, short) if g]
picked, seen = [], set()
while len(picked) < limit and any(groups):
    for g in groups:
        if not g or len(picked) >= limit:
            continue
        i = g.pop(0)
        if i in seen:
            continue
        seen.add(i)
        picked.append(i)
for i in range(len(rows)):          # 分组填不满时按原序补齐，保证例数稳定
    if len(picked) >= limit:
        break
    if i not in seen:
        seen.add(i)
        picked.append(i)
for i in picked:
    print(rows[i])
PYGRP
    else
        head -n "$limit" "$tmpd/all.tsv" > "$tmpd/exp.tsv"
    fi
    CLI_TOP1_N="$(wc -l < "$tmpd/exp.tsv")"
    if [ "$CLI_TOP1_N" -eq 0 ]; then
        echo "  ..   期望文件里没有用例：$exp"
        rm -rf "$tmpd"
        return 2
    fi
    cut -f1 "$tmpd/exp.tsv" > "$tmpd/in.txt"
    _ct_run "$cli_arg" "$lm_arg" "$dict_arg" 10 --batch "$dir_in/in.txt" --top-k 10 \
        --user-data "$dir_in/user" > "$tmpd/out.tab" 2> "$tmpd/err.log"
    local rc=$?
    local got_n=0
    [ -f "$tmpd/out.tab" ] && got_n="$(wc -l < "$tmpd/out.tab")"
    if [ "$rc" -ne 0 ] || [ "$got_n" -ne "$CLI_TOP1_N" ]; then
        echo "  ..   CLI rc=$rc，输出 $got_n 行 / 期望 $CLI_TOP1_N 行"
        sed -n '1,3p' "$tmpd/err.log" | sed 's/^/  ..   stderr | /'
        rm -rf "$tmpd"
        return 1
    fi
    local i=0 pin want got
    while IFS=$'\t' read -r pin want; do
        i=$((i + 1))
        got="$(sed -n "${i}p" "$tmpd/out.tab" | cut -f1)"
        if [ "$got" = "$want" ]; then
            CLI_TOP1_GOOD=$((CLI_TOP1_GOOD + 1))
        else
            echo "  ..   $pin 期望 top1=$want 实际=${got:-空}"
        fi
    done < "$tmpd/exp.tsv"
    rm -rf "$tmpd"
    [ "$CLI_TOP1_GOOD" -eq "$CLI_TOP1_N" ] && return 0
    return 1
}
