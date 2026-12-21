#!/usr/bin/env bash
# scripts/test_addon_prefix_probe.sh —— addon 探测的「先认自己这一套，再认系统」（v0.9.587）
#
# 为什么：0.9.585 修了「装到非默认前缀时 addon 探测被系统已装包抢走」的真 bug
# （`--check-install` 拿系统那份冒充自己那份，给出假 ok）。但那段逻辑只被
# tar_smoke 间接覆盖，且必须真打一个 tar 才测得到。这里用两个假前缀直接钉住语义：
#
#   1) PINYIN_IME_SHARE_DIR 指 A → addon 必须是 A 里那份（不是系统、也不是 B）
#   2) 改成指 B → 必须跟着变（证明是 env 在决定，不是「第一次命中就缓存」）
#   3) 指一个没有 addon 的空前缀 → 回落系统路径（不能报 addon-missing 假警）
#   4) env 完全不设 → 与 0.9.584 行为一致（走固定前缀表）
#
# --selftest：先跑一条「负对照」，证明第 1 条断言真有判别力——
#   把 share 目录形状写错（多套一层），share_prefix() 解析不出 prefix，必须回落系统路径。
#   如果错形状仍命中前缀内，说明断言 1 恒绿，整个脚本没有意义 → 直接 FAIL。
#   （v0.9.588：这条负对照以前是手工跑的，容易被遗忘。）
#
# 用法（须在 chroot 内跑，因为要执行 x86_64 CLI）：
#   sudo chroot /home/user/chroots/noble24 bash -lc 'cd /src347 && bash scripts/test_addon_prefix_probe.sh [--selftest]'
# 退出码：0 全绿；1 有失败项；2 环境缺失
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1

CLI=${CLI:-$ROOT/cpp/build/pinyin_ime_cli}
LM=${LM:-/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm}
DICT=${DICT:-/usr/share/libime/sc.dict}
MULTIARCH=${MULTIARCH:-x86_64-linux-gnu}
BASE=/tmp/addon_prefix_probe

ok=0; fail=0
pass() { ok=$((ok + 1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }

if [ ! -x "$CLI" ]; then
    printf 'ADDON PREFIX PROBE | 缺可执行 CLI %s\n' "$CLI" >&2
    exit 2
fi
if [ ! -f "$LM" ] || [ ! -f "$DICT" ]; then
    printf 'ADDON PREFIX PROBE | 缺 LM/词典 %s %s\n' "$LM" "$DICT" >&2
    exit 2
fi

# 造两个「有一切但没有真 addon 内容」的假前缀：探测只判文件在不在，内容无所谓。
rm -rf "$BASE"
for p in a b empty; do
    mkdir -p "$BASE/$p/share/pinyin-ime"
    mkdir -p "$BASE/$p/lib/$MULTIARCH/fcitx5"
done
: > "$BASE/a/lib/$MULTIARCH/fcitx5/libpinyinime.so"
: > "$BASE/b/lib/$MULTIARCH/fcitx5/libpinyinime.so"

# 取 --check-install --json 里 addon 项的 path。RESULT 可能是 warn（假前缀缺数据），
# 这里只关心 addon 一项，所以不看退出码。
addon_path() {
    local share=$1
    if [ -n "$share" ]; then
        PINYIN_IME_SHARE_DIR="$share" "$CLI" "$LM" "$DICT" --check-install --json 2>/dev/null
    else
        "$CLI" "$LM" "$DICT" --check-install --json 2>/dev/null
    fi | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    print("JSON-PARSE-ERROR")
    raise SystemExit(0)
for it in data.get("items", []):
    if it.get("item") == "addon":
        print(it.get("path", ""))
        raise SystemExit(0)
print("NO-ADDON-ITEM")
'
}

SELFTEST=0
[ "${1:-}" = "--selftest" ] && SELFTEST=1

printf '[ADDON PREFIX PROBE] 语义核对\n'

if [ "$SELFTEST" -eq 1 ]; then
    # 负对照：形状错 → 不该命中 A。命中就说明断言 1 没有判别力。
    got=$(addon_path "$BASE/a/share/pinyin-ime/extra-layer")
    case "$got" in
        "$BASE/a/"*)
            bad "负对照失效：share 目录形状写错仍命中前缀内（$got），断言 1 可能是恒绿"
            ;;
        *)
            pass "负对照：share 目录形状写错 → 回落系统（断言 1 有判别力）"
            ;;
    esac
fi

got=$(addon_path "$BASE/a/share/pinyin-ime")
if [ "$got" = "$BASE/a/lib/$MULTIARCH/fcitx5/libpinyinime.so" ]; then
    pass "SHARE_DIR=A → 命中 A 里那份（没被系统已装包抢走）"
else
    bad "SHARE_DIR=A 应命中 A，实际：$got"
fi

got=$(addon_path "$BASE/b/share/pinyin-ime")
if [ "$got" = "$BASE/b/lib/$MULTIARCH/fcitx5/libpinyinime.so" ]; then
    pass "SHARE_DIR=B → 跟着变成 B（env 决定，不是命中缓存）"
else
    bad "SHARE_DIR=B 应命中 B，实际：$got"
fi

got=$(addon_path "$BASE/empty/share/pinyin-ime")
case "$got" in
    "$BASE"/*)
        bad "空前缀应回落系统路径，实际仍指向前缀内：$got"
        ;;
    *libpinyinime.so)
        pass "空前缀（无 addon）→ 回落系统路径 $got"
        ;;
    *)
        bad "空前缀回落异常：$got"
        ;;
esac

got=$(addon_path "")
case "$got" in
    "$BASE"/*)
        bad "env 未设却指向前缀内：$got（默认路径行为被改了）"
        ;;
    *libpinyinime.so|NO-ADDON-ITEM)
        pass "env 未设 → 与 0.9.584 一致（固定前缀表）：$got"
        ;;
    *)
        bad "env 未设时结果异常：$got"
        ;;
esac

rm -rf "$BASE"

printf '[ADDON PREFIX PROBE] 汇总：ok=%d fail=%d\n' "$ok" "$fail"
if [ "$fail" -ne 0 ]; then
    printf 'ADDON PREFIX PROBE | FAIL\n'
    exit 1
fi
printf 'ADDON PREFIX PROBE | OK\n'
