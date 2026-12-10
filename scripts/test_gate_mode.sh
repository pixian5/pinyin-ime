#!/bin/bash
# test_gate_mode.sh — 有效门禁模式解析自测（v0.9.375）
#
# 只锁优先级，不锁阈值：显式 PINYIN_IME_GATE_MODE > 配置 ci_mode（仅 env=ci）> ratio。
# 为什么值得单测：这是「CI 口径能不能不改 workflow 就切换」的唯一开关，
# 一旦优先级反了（比如 ci_mode 盖掉显式变量），临时对照跑和排障就会读到假口径。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

PASS=0
FAIL=0
ok() { echo "  ✅ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ❌ $1 ${2:+($2)}"; FAIL=$((FAIL + 1)); }

echo "=== 1. 语法 ==="
if bash -n scripts/lib_gate_mode.sh 2>/dev/null; then ok "bash -n"; else bad "bash -n"; fi

# 子 shell 里 source，避免污染本进程环境。
mode_of() {
  local env_label="$1"
  bash -c '. scripts/lib_gate_mode.sh; gate_effective_mode "$1"' _ "$env_label"
}

echo "=== 2. 默认 ratio ==="
OUT="$(env -u PINYIN_IME_GATE_MODE -u CI_MODE bash -c '. scripts/lib_gate_mode.sh; gate_effective_mode local')"
if [ "$OUT" = "ratio" ]; then ok "无变量无配置 → ratio"; else bad "默认 ratio" "got=$OUT"; fi

echo "=== 3. ci_mode 只在 env=ci 生效 ==="
OUT="$(CI_MODE=abs env -u PINYIN_IME_GATE_MODE bash -c '. scripts/lib_gate_mode.sh; gate_effective_mode ci')"
if [ "$OUT" = "abs" ]; then ok "env=ci + ci_mode=abs → abs"; else bad "ci 生效" "got=$OUT"; fi
OUT="$(CI_MODE=abs env -u PINYIN_IME_GATE_MODE bash -c '. scripts/lib_gate_mode.sh; gate_effective_mode local')"
if [ "$OUT" = "ratio" ]; then ok "env=local 忽略 ci_mode → ratio"; else bad "local 忽略 ci_mode" "got=$OUT"; fi

echo "=== 4. 显式环境变量最高优先 ==="
OUT="$(CI_MODE=abs PINYIN_IME_GATE_MODE=relative bash -c '. scripts/lib_gate_mode.sh; gate_effective_mode ci')"
if [ "$OUT" = "relative" ]; then ok "显式 relative 盖住 ci_mode=abs"; else bad "显式优先" "got=$OUT"; fi

echo "=== 5. ci_mode 为空 = 现状 ==="
OUT="$(CI_MODE= env -u PINYIN_IME_GATE_MODE bash -c '. scripts/lib_gate_mode.sh; gate_effective_mode ci')"
if [ "$OUT" = "ratio" ]; then ok "ci_mode 空 → ratio"; else bad "空 ci_mode" "got=$OUT"; fi

echo "=== 6. 三个入口都接了解析函数 ==="
for f in scripts/gate-stable.sh scripts/gate-decode.sh scripts/gate-status.sh; do
  if grep -q 'gate_effective_mode' "$f"; then ok "$f 调用 gate_effective_mode"; else bad "$f 未接入"; fi
done

echo ""
if [ "$FAIL" = "0" ]; then
  echo "GATE_MODE_TEST OK ($PASS/$PASS)"
  exit 0
fi
echo "GATE_MODE_TEST FAIL ($PASS pass / $FAIL fail)"
exit 1
