#!/usr/bin/env bash
# scripts/test_cli_top1_check.sh —— 出字核对器本身的自测（v0.9.601）
#
# 为什么需要：0.9.600 的守卫只保证「用例集有料」，不保证**核对逻辑**没坏。
# cli_top1_check 若哪天把「全部一致」判成失败、或把差异吞掉，门禁仍然全绿——
# 因为门禁只读它返回的 rc 与 GOOD/N 数字。这里用一个**桩 CLI**（不依赖 chroot、不依赖真模型）
# 把三种行为钉死：绿、红、按分组取例。
#
# 桩 CLI 故意极简：它把 in.txt 每行原样回显成 top1。于是「期望=输入本身」时应该全绿，
# 期望写错时应该红——这正是核对器要判的事，不需要真引擎参与。
#
# 退出码：0 全部通过；1 有断言失败；2 环境问题。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/packaging/lib/cli_top1_check.sh"
[ -f "$LIB" ] || { echo "CLI TOP1 SELFTEST | 缺 $LIB" >&2; exit 2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ok_n=0; fail_n=0
ok()  { ok_n=$((ok_n + 1));  printf '  ok   %s\n' "$1"; }
bad() { fail_n=$((fail_n + 1)); printf '  FAIL %s\n' "$1"; }

# 桩 CLI：参数形态与真 CLI 一致（lm dict N --batch in --top-k K --user-data dir），
# 只做一件事——把 in.txt 的每一行当作 top1 输出（Tab 分隔格式由核对器自己对齐）。
cat > "$TMP/stub_cli" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
# 找 --batch 后面的输入文件
prev=""
in=""
for a in "$@"; do
    [ "$prev" = "--batch" ] && in="$a"
    prev="$a"
done
[ -n "$in" ] && [ -f "$in" ] || { echo "stub: 没拿到 --batch 输入" >&2; exit 1; }
# 自测第 3 项要检查「实际喂了哪些用例」，桩把输入文件拷出来留证
[ -n "${STUB_CAPTURE:-}" ] && cp -f "$in" "$STUB_CAPTURE"
# STUB_MODE=wrong 时全部输出一个错值，用来验证核对器会红
while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "${STUB_MODE:-right}" = "wrong" ]; then
        printf '错值\n'
    else
        printf '%s\n' "$line"
    fi
done < "$in"
STUB
chmod +x "$TMP/stub_cli"

# ---------- 1. 全绿：期望 = 输入本身 ----------
printf 'nh\tnh\nwsm\twsm\nzhongguorenmin\tzhongguorenmin\n' > "$TMP/green.tsv"
# shellcheck disable=SC1090
. "$LIB"
if cli_top1_check "$TMP/stub_cli" lm dict 3 "$TMP/green.tsv" > "$TMP/green.log" 2>&1; then
    [ "$CLI_TOP1_GOOD" -eq 3 ] && [ "$CLI_TOP1_N" -eq 3 ] \
        && ok "全一致时返回 0，GOOD/N=3/3" || bad "全一致但计数不对（GOOD=$CLI_TOP1_GOOD N=$CLI_TOP1_N）"
else
    bad "全一致却判红：$(tail -2 "$TMP/green.log" | tr '\n' ' ')"
fi

# ---------- 2. 有差异必须红 ----------
printf 'nh\t你好\nwsm\t我们是\n' > "$TMP/red.tsv"
if STUB_MODE=wrong cli_top1_check "$TMP/stub_cli" lm dict 2 "$TMP/red.tsv" > "$TMP/red.log" 2>&1; then
    bad "期望与实际全不符却判绿（核对器把差异吞了）"
else
    [ "$CLI_TOP1_GOOD" -eq 0 ] \
        && ok "有差异时返回非 0，GOOD=0" || bad "有差异但 GOOD=$CLI_TOP1_GOOD（应为 0）"
fi

# ---------- 3. 分组取例：短码/撇号不会被长词挤掉 ----------
{
    printf 'averylongpinyinline\ta\n'
    printf 'anotherverylongpinyinline\tb\n'
    printf 'athirdverylonginputline\tc\n'
    printf 'nh\t你好\n'
    printf "xi'an\t西安\n"
} > "$TMP/groups.tsv"
# limit=3：纯 head -3 只会取到三条长句；分组取例必须把短码与撇号也捞进来
STUB_CAPTURE="$TMP/in.txt" CLI_TOP1_GROUPS=1 cli_top1_check "$TMP/stub_cli" lm dict 3 "$TMP/groups.tsv" > "$TMP/groups.log" 2>&1
if [ -f "$TMP/in.txt" ]; then
    got="$(cat "$TMP/in.txt" | tr '\n' ' ')"
else
    got=""
fi
if grep -q '^nh$' "$TMP/in.txt" 2>/dev/null; then
    ok "limit=3 时短码仍被选中（$got）"
else
    bad "limit=3 时短码没被选中（实际取例：${got:-空}）"
fi
if grep -q "xi'an" "$TMP/in.txt" 2>/dev/null; then
    ok "limit=3 时撇号用例仍被选中"
else
    bad "limit=3 时撇号用例没被选中（实际取例：${got:-空}）"
fi

printf '\nCLI TOP1 SELFTEST | 汇总：ok=%d fail=%d\n' "$ok_n" "$fail_n"
[ "$fail_n" -eq 0 ] && { echo "CLI TOP1 SELFTEST | OK"; exit 0; }
echo "CLI TOP1 SELFTEST | FAIL"; exit 1
