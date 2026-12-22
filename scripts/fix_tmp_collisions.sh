#!/bin/bash
# fix_tmp_collisions.sh — 清掉「换身份跑门禁」时 /tmp 固定名文件互相写不进去的阻塞（v0.9.619）
#
# 背景（真实踩过四次）：不少脚本把日志写到 /tmp 的固定文件名（/tmp/rc_out.log、
# /tmp/cpp_unit_build.log、/tmp/perf_gate_case.log、/tmp/dist_clean_negative.log …）。
# 本机跑全量门禁必须用 sudo（要进 chroot），而普通用户跑单步测试只用当前用户：
#   1) 先 sudo 跑：文件归 root → 之后普通用户 `>/tmp/xxx.log` 打不开；
#   2) 先普通用户跑：文件归 user → 之后 root 也打不开。本机 root 缺少 CAP_DAC_OVERRIDE，
#      连「root 想覆盖 user 的文件」都会 Permission denied（实测：sudo echo > 该文件 rc=1，
#      但能在 /tmp 新建别的文件）。
# 两种方向的表现都是「断言突然红」，还会 tail 出上一轮的旧日志——0.9.619 那次
# 「热路径 P95 8.001ms > 8.000ms」就是旧日志，压根没跑。
#
# 本脚本：把我们脚本里引用到的那些 /tmp 路径，属主改成「当前跑门禁的这个身份」。
#   - 不改内容、不删文件、不递归；
#   - 路径清单从脚本自身 grep 出来，不用手维护；
#   - 本机 root 缺 CAP_DAC_OVERRIDE，所以判据用「属主」而不是 test -w；
#   - 改不动时只打印提示，不阻断门禁。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ME_UID="$(id -u)"
ME_GID="$(id -g)"

mapfile -t PATHS < <(
    grep -ohE '/tmp/[A-Za-z0-9_.*$-]+' scripts/*.sh packaging/*.sh 2>/dev/null \
        | grep -vE '/tmp/(\$|\*)' \
        | sort -u
)

fixed=0
blocked=()
for p in "${PATHS[@]}"; do
    [ -e "$p" ] || continue
    # 不能拿 `-w` 判断：本机 root 虽然「-w 返回真」，实际写别人 644 文件仍 Permission denied
    # （缺 CAP_DAC_OVERRIDE）。直接比属主，属主不是自己就改回来。
    [ "$(stat -c %u "$p" 2>/dev/null || echo "$ME_UID")" = "$ME_UID" ] && continue
    # 能直接 chown 就自己改（root 走这条）；普通用户靠 sudo -n 兜底（有密码缓存时才成）
    if chown "$ME_UID:$ME_GID" "$p" 2>/dev/null \
        || sudo -n chown "$ME_UID:$ME_GID" "$p" 2>/dev/null; then
        fixed=$((fixed + 1))
    else
        blocked+=("$p")
    fi
done

# v0.9.621：仓库内产物目录也一样。sudo 跑过 preflight 后 release/<ver>/、dist/ 里的产物归 root，
# 普通用户连 release/0.9.x/RELEASE-NOTES.md 都改不动（本轮实测：想回填发布页验证数字，
# python 直接 PermissionError，而错误看起来像脚本 bug）。这两个目录是 gitignored 的可再生产物，
# 整体交还属主最省事。
for d in release dist cpp/build fcitx5-addon/build; do
    [ -d "$d" ] || continue
    if find "$d" ! -user "$ME_UID" -print -quit 2>/dev/null | grep -q .; then
        if chown -R "$ME_UID:$ME_GID" "$d" 2>/dev/null \
            || sudo -n chown -R "$ME_UID:$ME_GID" "$d" 2>/dev/null; then
            echo "TMP_COLLISION: 已把 $d/ 的属主交还给 uid=$ME_UID（sudo 跑门禁留下的）"
        else
            echo "TMP_COLLISION: $d/ 里有非本用户的文件且改不了属主，需 sudo 修" >&2
        fi
    fi
done

if [ "$fixed" -gt 0 ]; then
    echo "TMP_COLLISION: 已把 $fixed 个 /tmp 路径的属主改回 uid=$ME_UID（原来归别的身份，会让本步误报）"
fi
if [ "${#blocked[@]}" -gt 0 ]; then
    echo "TMP_COLLISION: 以下路径当前身份不可写，会让脚本误报，请用 sudo 跑本脚本修：" >&2
    printf '  %s\n' "${blocked[@]}" >&2
fi
exit 0
