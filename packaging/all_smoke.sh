#!/usr/bin/env bash
# all_smoke.sh —— 三通道冒烟统一入口（v0.9.594）
#
# 为什么需要：tar / rpm / deb 三条通道各自的冒烟以前靠手工敲三条命令，且顺序、环境
# （哪条在 chroot 里跑、哪条在宿主跑、deb 要在宿主）容易记错。本脚本把它固化成一条命令，
# 末尾打印汇总表；任一通道失败则整体非 0。
#
# 用法（必须**在宿主**跑，需要能 sudo chroot；deb 通道只能在宿主构建）：
#   sudo -n bash packaging/all_smoke.sh              # 三通道全跑
#   sudo -n bash packaging/all_smoke.sh tar rpm      # 只跑指定通道
#   SMOKE_LOG_DIR=/tmp/allsmoke bash packaging/all_smoke.sh
#
# 环境：
#   CHROOT（默认 /home/user/chroots/noble24）—— tar/rpm 在其中跑（需要 rpm/fcitx5 等）
#   SRC_CHROOT（默认 /src347）—— 仓库同步到 chroot 内的哪个目录
#
# 退出码：0 全通过；1 有通道失败；2 环境缺失。
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT=${CHROOT:-/home/user/chroots/noble24}
SRC_CHROOT=${SRC_CHROOT:-/src347}
LOGDIR=${SMOKE_LOG_DIR:-/tmp/all_smoke}
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

[ -d "$CHROOT" ] || { echo "!! 缺 chroot $CHROOT（tar/rpm 需要）"; exit 2; }
mkdir -p "$LOGDIR" 2>/dev/null || true
# v0.9.596：/tmp/all_smoke 一旦被 root 占住（历史上某次 sudo 跑过），之后非 root 跑就
# 三条通道全 "Permission denied" 全部 FAIL —— 现象像包坏了，其实跟包无关。
# 目录不可写时自动换到当前用户的临时目录，并把实际路径打出来（别让人去猜日志在哪）。
if [ ! -w "$LOGDIR" ]; then
    fallback=$(mktemp -d "${TMPDIR:-/tmp}/all_smoke.XXXXXX") || exit 2
    echo "[ALL SMOKE] 日志目录 $LOGDIR 不可写（多为历史 sudo 残留），改用 $fallback"
    LOGDIR=$fallback
fi

WANT=("$@")
[ ${#WANT[@]} -eq 0 ] && WANT=(tar rpm deb)

sync_src() {
    $SUDO rsync -a --delete \
        --exclude '.git' --exclude 'cpp/build' --exclude 'fcitx5-addon/build' \
        --exclude 'dist' "$REPO_DIR/" "$CHROOT$SRC_CHROOT/" || {
        echo "!! 同步源码到 $CHROOT$SRC_CHROOT 失败"; return 1; }
}

declare -A RES=()
declare -A NUM=()
# v0.9.601：记每通道耗时。以前汇总只有 ok/fail 计数，通道变慢（打包变大、chroot 变脏）
# 完全没有信号，只能靠人盯着「这次怎么久了」。
declare -A SEC=()

run_in_chroot() {  # <通道名> <命令>
    local name="$1"; shift
    $SUDO chroot "$CHROOT" bash -lc "cd $SRC_CHROOT && $*" > "$LOGDIR/$name.log" 2>&1
    return $?
}

pick_num() {  # <日志> <前缀>：取「ok=39 fail=0」这类汇总，没有就给行数
    local log="$1"
    local s
    s="$(grep -oE 'ok=[0-9]+ fail=[0-9]+' "$log" | tail -1)"
    if [ -n "$s" ]; then printf '%s' "$s"; else
        local n; n="$(grep -c '  ok ' "$log" 2>/dev/null || echo 0)"; printf 'ok=%s' "$n"
    fi
}

sync_src || exit 2

for ch in "${WANT[@]}"; do
    _t0=$SECONDS
    case "$ch" in
        tar)
            printf '\n=== tar 通道 ===\n'
            if run_in_chroot tar "bash packaging/tar_smoke.sh"; then RES[tar]=OK; else RES[tar]=FAIL; fi
            NUM[tar]="$(pick_num "$LOGDIR/tar.log")"
            ;;
        rpm)
            printf '\n=== rpm 通道 ===\n'
            if run_in_chroot rpm "bash packaging/rpm_smoke.sh"; then RES[rpm]=OK; else RES[rpm]=FAIL; fi
            NUM[rpm]="$(pick_num "$LOGDIR/rpm.log")"
            ;;
        deb)
            printf '\n=== deb 通道 ===\n'
            # deb 必须在宿主跑：它自己 sudo chroot 做 dpkg -i / purge / fc-match
            $SUDO bash "$REPO_DIR/packaging/deb_build_smoke.sh" > "$LOGDIR/deb.log" 2>&1
            if [ $? -eq 0 ]; then RES[deb]=OK; else RES[deb]=FAIL; fi
            # v0.9.602：上面那次是**升级路径**（机器上已装着上一版）。用户最常见的其实是
            # **首次安装**：先 purge 干净再装，postinst 在无旧文件、无旧 conffile 时才会走到的分支
            # （字体缓存、configure 分支）此前没有任何一条通道覆盖。
            # 用 --reuse 复用刚构建好的包，只多 ~90s；两段结果都记进 deb 通道判定。
            printf '  ..   再验一次「全新机器首次安装」（--clean --reuse）\n'
            if $SUDO bash "$REPO_DIR/packaging/deb_build_smoke.sh" --clean --reuse \
                    > "$LOGDIR/deb_clean.log" 2>&1; then
                printf '  ..   首次安装路径 OK（%s）\n' "$LOGDIR/deb_clean.log"
            else
                RES[deb]=FAIL
                printf '  !!   首次安装路径失败（%s）\n' "$LOGDIR/deb_clean.log"
            fi
            NUM[deb]="$(grep -oE 'ok=[0-9]+ fail=[0-9]+ skip=[0-9]+' "$LOGDIR/deb.log" | tail -1)"
            [ -n "${NUM[deb]}" ] || NUM[deb]="$(pick_num "$LOGDIR/deb.log")"
            ;;
        *)
            echo "!! 未知通道 $ch（可选 tar / rpm / deb）" >&2; exit 2 ;;
    esac
    SEC[$ch]=$((SECONDS - _t0))
    printf '  → %s %s（%ss，日志 %s）\n' "$ch" "${RES[$ch]}" "${SEC[$ch]}" "$LOGDIR/$ch.log"
done

printf '\n[ALL SMOKE] 汇总\n'
fail=0
for ch in "${WANT[@]}"; do
    printf '  %-4s %-4s %-6s %s\n' "$ch" "${RES[$ch]}" "${SEC[$ch]:-?}s" "${NUM[$ch]:-}"
    [ "${RES[$ch]}" = OK ] || fail=1
done
# v0.9.607：把本次耗时落盘，供趋势对比（不判死，只提示）。
# 只认 deb_build_smoke 输出的机器可读行（`DEB SMOKE | STAGE ...`），不去解析人类可读文案——
# 文案一改，趋势表就会静默断掉，比没有趋势更糟。
_perf_row() {
    local ts ver stage deb_s="" tar_s="" rpm_s="" hits=0 miss=0
    ts=$(date +%Y-%m-%dT%H:%M:%S%z); ver=$(tr -d '[:space:]' < "$REPO_DIR/VERSION")
    for ch in "${WANT[@]}"; do
        case "$ch" in
            tar) tar_s="${SEC[$ch]:-}" ;;
            rpm) rpm_s="${SEC[$ch]:-}" ;;
            deb) deb_s="${SEC[$ch]:-}" ;;
        esac
    done
    stage=$(grep -o 'DEB SMOKE | STAGE .*' "$LOGDIR/deb.log" 2>/dev/null | tail -1)
    # 注意：默认值留空而不是 0——skip 的阶段落盘后必须是空列（理由见 _pick 注释）
    local b="" l="" i="" lf=""
    if [ -n "$stage" ]; then
        # 只认纯数字：脚本会把「没跑的阶段」写成 skip，这里必须落成空列，
        # 否则会被当成 0 秒，趋势表里就成了「这个阶段跑了而且很快」。
        _pick() { sed -n "s/.* $1=\([0-9][0-9]*\).*/\1/p" <<<"$stage"; }
        b=$(_pick build); l=$(_pick list); i=$(_pick install); lf=$(_pick lifecycle)
        hits=$(sed -n 's/.*hits=\([0-9]*\).*/\1/p' <<<"$stage")
        miss=$(sed -n 's/.*miss=\([0-9]*\).*/\1/p' <<<"$stage")
    fi
    local out="$REPO_DIR/bench/perf/all_smoke.tsv"
    mkdir -p "$(dirname "$out")"
    [ -f "$out" ] || printf 'timestamp\tversion\tverdict\ttar_s\trpm_s\tdeb_s\tdeb_build_s\tdeb_list_s\tdeb_install_s\tdeb_lifecycle_s\tccache_hits\tccache_miss\n' > "$out"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$ts" "$ver" "$([ "$fail" -eq 0 ] && echo ok || echo fail)" \
        "${tar_s:-}" "${rpm_s:-}" "${deb_s:-}" "${b:-}" "${l:-}" "${i:-}" "${lf:-}" "${hits:-0}" "${miss:-0}" >> "$out"
    echo "  → 耗时已落盘 $out"
}
_perf_row

if [ "$fail" -eq 0 ]; then
    echo "ALL SMOKE | OK"; exit 0
else
    echo "ALL SMOKE | FAIL（看 $LOGDIR/*.log）"; exit 1
fi
