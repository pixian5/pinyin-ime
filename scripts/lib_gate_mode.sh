#!/bin/bash
# lib_gate_mode.sh — 有效门禁模式解析（v0.9.375）
#
# 优先级：显式 PINYIN_IME_GATE_MODE > 配置 ci_mode（只在 env=ci 生效）> 默认 ratio。
#
# 为什么要抽这一层：CI 侧口径想从 ratio 换到 abs（待拍板 B 方案）时，原先只能靠
# .github/workflows/ci.yml 往步骤里注入 PINYIN_IME_GATE_MODE；而当前 PAT 没有
# workflow scope，推不动 workflow，于是「CI 一律 abs 4.0」在纸面上被推荐、实际上
# 落不了地。改成配置驱动后，切口径只是 bench/perf/thresholds.json 里 ci_mode 一行，
# 不需要 workflow 权限，也不需要谁记住某个环境变量名。
#
# 默认 ci_mode 为空 = 完全维持 ratio 现状（本地与 CI 判定零变化）；显式环境变量
# 仍然优先，便于临时对照跑和排障。
gate_effective_mode() {
  local env_label="${1:-local}"
  if [ -n "${PINYIN_IME_GATE_MODE:-}" ]; then
    printf '%s\n' "$PINYIN_IME_GATE_MODE"
    return 0
  fi
  if [ "$env_label" = "ci" ] && [ -n "${CI_MODE:-}" ]; then
    printf '%s\n' "$CI_MODE"
    return 0
  fi
  printf 'ratio\n'
}
