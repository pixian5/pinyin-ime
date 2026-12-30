#!/bin/bash
# collect_3way.sh — 三口径统一采集（v0.9.772）
#
# 背景：从 v0.9.762 起每版探针都要手工跑三次（preflight 直连口径 / chroot wrapper / host wrapper），
# 再 paste 三次逐行比对。手工做法有三个已发生的失败模式：
#   1) 漏跑某个口径（v0.9.765 三口径错行集合几乎不相交，漏一个就漏一整片）；
#   2) grep -v '^\[分词\]' 忘记加，输出错位一行，误判成「整片不一致」；
#   3) 记不住某句在哪个口径错，回头只能再跑一遍。
# 本脚本把「跑三次 + 对齐 + 标注错形来源」做成一条命令，只读不改任何源码。
#
# 用法：
#   bash scripts/collect_3way.sh -i <输入文件> [-e <期望文件>] [-o <输出目录>]
#   输入文件：每行一个拼音句（纯中文无拉丁字母，带拉丁的句子三口径行为不同，另行处理）
#   期望文件：与输入逐行对应的期望句；给了就额外输出错行清单
# 产物（默认输出目录 /tmp/collect3way.<时间戳>）：
#   in.txt / pf.txt / chroot.txt / host.txt / aligned.tsv / summary.txt
# 退出码：0 采集完成（不代表三口径一致）；2 环境缺失；3 版本不符
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"
WRAPPER="${PINYIN_IME_CLI:-/tmp/pinyin_ime_cli.sh}"
LM_IN="/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm"
DICT_IN="/usr/share/libime/sc.dict"

IN=""; EXP=""; OUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        -i) IN="$2"; shift 2 ;;
        -e) EXP="$2"; shift 2 ;;
        -o) OUT="$2"; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "!! 未知参数 $1"; exit 2 ;;
    esac
done
[ -n "$IN" ] && [ -f "$IN" ] || { echo "!! 用法：collect_3way.sh -i <输入文件> [-e 期望文件] [-o 输出目录]"; exit 2; }
[ -x "$CHROOT$CHROOT_CLI" ] || { echo "!! chroot CLI 不存在：$CHROOT$CHROOT_CLI（先 sudo bash scripts/rebuild_gate_cli.sh --force）"; exit 2; }
[ -x "$WRAPPER" ] || { echo "!! wrapper 不存在：$WRAPPER（先 sudo bash scripts/rebuild_gate_cli.sh --force）"; exit 2; }

VER="$(cat "$ROOT/VERSION" 2>/dev/null | tr -d '[:space:]')"
got="$(sudo -n chroot "$CHROOT" "$CHROOT_CLI" --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
if [ -n "$VER" ] && [ -n "$got" ] && [ "$VER" != "$got" ]; then
    echo "!! cli version $got != VERSION $VER（先 sudo bash scripts/rebuild_gate_cli.sh --force）"
    exit 3
fi

OUT="${OUT:-/tmp/collect3way.$(date +%H%M%S)}"
mkdir -p "$OUT" || exit 2
cp "$IN" "$OUT/in.txt"
[ -n "$EXP" ] && cp "$EXP" "$OUT/expect.txt"

# 1) preflight 直连口径：chroot 内跑 chroot 内编译的二进制 + 参考数据
CTMP="/tmp/collect3way.$$"
sudo -n mkdir -p "$CHROOT$CTMP" || exit 2
sudo -n cp "$OUT/in.txt" "$CHROOT$CTMP/in.txt" || exit 2
sudo -n chroot "$CHROOT" "$CHROOT_CLI" "$LM_IN" "$DICT_IN" --batch "$CTMP/in.txt" --top1 --quiet 2>/dev/null \
    | grep -v '^\[分词\]' > "$OUT/pf.txt"
# 2) chroot wrapper 口径（出货数据路径）
PINYIN_IME_GATE_DATA=chroot "$WRAPPER" --batch "$OUT/in.txt" --top1 --quiet 2>/dev/null \
    | grep -v '^\[分词\]' > "$OUT/chroot.txt"
# 3) host wrapper 口径（本机数据）
PINYIN_IME_GATE_DATA=host "$WRAPPER" --batch "$OUT/in.txt" --top1 --quiet 2>/dev/null \
    | grep -v '^\[分词\]' > "$OUT/host.txt"
sudo -n rm -rf "$CHROOT$CTMP" 2>/dev/null || true

python3 - "$OUT" <<'PY'
import sys, pathlib
out = pathlib.Path(sys.argv[1])
def rd(n):
    p = out / n
    return [l for l in p.read_text(encoding="utf-8").splitlines() if l] if p.exists() else []
ins, pf, ch, ho = rd("in.txt"), rd("pf.txt"), rd("chroot.txt"), rd("host.txt")
exp = rd("expect.txt")
n = len(ins)
rows, diff_lines = [], 0
for i in range(n):
    vals = [pf[i] if i < len(pf) else "<缺行>", ch[i] if i < len(ch) else "<缺行>", ho[i] if i < len(ho) else "<缺行>"]
    tag = "=" if len(set(vals)) == 1 else "*"
    if tag == "*":
        diff_lines += 1
    rows.append(f"{i+1}\t{ins[i]}\t{vals[0]}\t{vals[1]}\t{vals[2]}\t{tag}")
(out / "aligned.tsv").write_text("\n".join(rows) + "\n", encoding="utf-8")
lines = [f"COLLECT 3WAY | {n} 行 | 三口径有差异 {diff_lines} 行"]
# v0.9.784：给期望时额外统计「三口径一致但与期望不同」的行（一致错，差异计数抓不到，只能人读）
consensus_bad = []
if exp:
    for i in range(min(n, len(exp))):
        cols = rows[i].split("\t")
        if cols[5] == "=" and cols[2] != exp[i]:
            consensus_bad.append((i + 1, exp[i], cols[2]))
    lines.append(f"  三口径一致但≠期望 {len(consensus_bad)} 行")
    for no, want, got in consensus_bad[:20]:
        lines.append(f"    {no} {want!r} <- {got!r}（三口径一致错）")
for name, col in (("pf", 0), ("chroot", 1), ("host", 2)):
    if exp:
        bad = sum(1 for i in range(min(n, len(exp))) if rows and (rows[i].split("\t")[2 + col] != exp[i]))
        lines.append(f"  对比期望 [{name}] 错 {bad} 行")
        for i in range(min(n, len(exp))):
            got = rows[i].split("\t")[2 + col]
            if got != exp[i]:
                lines.append(f"    {i+1} {exp[i]!r} <- {got!r}")
    else:
        lines.append(f"  [{name}] 输出 {len(pf if col==0 else (ch if col==1 else ho))} 行")
(out / "summary.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
print("\n".join(lines[:1]))
print(f"产物：{out}/aligned.tsv")
PY
echo "COLLECT 3WAY | 明细见 $OUT/summary.txt"
exit 0
