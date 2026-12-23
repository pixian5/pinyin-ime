#!/usr/bin/env bash
# v0.9.641：发布产物清单的唯一读取入口。
#
# 用法（被 source，不单独执行）：
#   VERSION=<版本>            # 可选；不给就读仓库根的 VERSION
#   source scripts/lib_release_artifacts.sh
#   printf '%s\n' "${RA_NAMES[@]}"      # 全部产物名（@VERSION@ 已展开）
#   ra_kind pinyin-ime-cli_0.9.641-1_amd64.deb   # → deb（决定来源目录）
#
# 为什么不把清单直接写进各脚本：那份知识重复过六次，改一处不会红。
# 现在清单只有 packaging/release_artifacts.list 一份，任何脚本都不许再写包名字面量
# （scripts/ci_static.sh 有反向断言盯着）。
#
# 刻意不设 -e / -o pipefail：被 source 时不该改变调用方的错误处理策略。

RA_LIB_PATH="${BASH_SOURCE[0]}"
RA_LIB_DIR="$(cd "$(dirname "$RA_LIB_PATH")" && pwd)"
RA_ROOT="$(cd "$RA_LIB_DIR/.." && pwd)"
RA_LIST="${RA_LIST:-$RA_ROOT/packaging/release_artifacts.list}"

# 版本：调用方的 VERSION 变量优先（VERSION_OVERRIDE 由调用方自己合并），否则读仓库 VERSION 文件
ra_version="${VERSION:-}"
if [ -z "$ra_version" ] && [ -r "$RA_ROOT/VERSION" ]; then
    ra_version="$(tr -d '[:space:]' < "$RA_ROOT/VERSION" 2>/dev/null || true)"
fi
RA_VERSION_RESOLVED="$ra_version"

RA_NAMES=()
RA_KINDS=()
RA_DESCS=()
if [ -r "$RA_LIST" ]; then
    while IFS='|' read -r _tpl _kind _desc || [ -n "$_tpl" ]; do
        # 去掉可能的 \r（清单在其他编辑器里存过也不至于把 kind 变成 deb\r）
        _tpl="${_tpl%$'\r'}"; _kind="${_kind%$'\r'}"; _desc="${_desc%$'\r'}"
        # 去首尾空白
        _tpl="$(printf '%s' "$_tpl" | tr -d '[:space:]')"
        _kind="$(printf '%s' "$_kind" | tr -d '[:space:]')"
        case "$_tpl" in ''|'#'*) continue ;; esac
        [ -n "$_kind" ] || continue
        RA_NAMES+=("${_tpl//@VERSION@/$RA_VERSION_RESOLVED}")
        RA_KINDS+=("$_kind")
        RA_DESCS+=("$_desc")
    done < "$RA_LIST"
fi

# 某个产物名对应的 kind（deb / rpm / tar）；未知返回 1
ra_kind() {
    local i
    for i in "${!RA_NAMES[@]}"; do
        if [ "${RA_NAMES[$i]}" = "$1" ]; then
            printf '%s\n' "${RA_KINDS[$i]}"
            return 0
        fi
    done
    return 1
}

# 按 kind 过滤后的名字列表：ra_names_kind deb tar → 只要这两类
ra_names_kind() {
    local i k want
    for i in "${!RA_NAMES[@]}"; do
        for want in "$@"; do
            k="${RA_KINDS[$i]}"
            if [ "$k" = "$want" ]; then
                printf '%s\n' "${RA_NAMES[$i]}"
                break
            fi
        done
    done
}

# 在给定目录集合里按名单找源文件：ra_locate <名字> <目录1> <目录2> ...
ra_locate() {
    local _n="$1"; shift
    local _d
    for _d in "$@"; do
        [ -n "$_d" ] || continue
        if [ -f "$_d/$_n" ]; then
            printf '%s\n' "$_d/$_n"
            return 0
        fi
    done
    return 1
}
