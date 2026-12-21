#!/usr/bin/env bash
# scripts/test_latency_probe.sh —— 探针端到端夹具（v0.9.560，C 方案第 3 项）
#
# 验证链条：假 addon（同名 mangled 符号）已加载 → 探针 dlopen 找到它 → dlsym 拿到真实函数
# → 调用后写 gate.tsv 一行 4 列，且耗时合理、假 addon 计数为 note=1/update=1。
# 这条链路以前没有任何测试：符号名写错、路径不对都只会表现为「门禁没数据」。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

CXX=${CXX:-g++}
$CXX -std=c++17 -shared -fPIC -O2 -Wall -Wextra \
    -o "$TMP/libpinyinime.so" "$ROOT/tests/latency_probe_fake_addon.cpp" || {
    echo "PROBE FIXTURE | 编译假 addon 失败" >&2; exit 2; }
bash "$ROOT/scripts/build_latency_probe.sh" "$TMP/liblatency_probe.so" >/dev/null || {
    echo "PROBE FIXTURE | 编译探针失败" >&2; exit 2; }
$CXX -std=c++17 -O2 -Wall -Wextra -o "$TMP/fixture" \
    "$ROOT/tests/latency_probe_fixture.cpp" -ldl -pthread || {
    echo "PROBE FIXTURE | 编译夹具失败" >&2; exit 2; }

# 探针只认 soname：把假 addon 目录塞进 LD_LIBRARY_PATH，让 RTLD_NOLOAD 命中
LD_LIBRARY_PATH="$TMP${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$TMP/fixture" "$TMP/liblatency_probe.so" "$TMP/gate.tsv" "$TMP/libpinyinime.so"
RC=$?
if [ "$RC" -ne 0 ]; then
    echo "PROBE FIXTURE | 失败 rc=$RC" >&2
    exit 3
fi
echo "PROBE FIXTURE | OK"
