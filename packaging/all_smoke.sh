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

# v0.9.614：产物前置校验。
# 0.9.612 那次 all_smoke 白跑了 620s：版本已 bump 到 0.9.612，但 chroot dist 里还是上一版的
# runtime/rpm，于是 tar/rpm 各 1s 就 FAIL，而 deb 通道仍旧照跑 617s，最后才在汇总里看到红。
# 现在先花 <1s 把本次要跑的 tar/rpm 通道所需产物核一遍；缺就立刻停，并给出确切构建命令。
# ALL_SMOKE_BUILD=1 时自动在 chroot 内重建缺失的 runtime/rpm（deb 通道会自己构建 deb，不在此列）。
AS_V="$($SUDO cat "$CHROOT$SRC_CHROOT/VERSION" 2>/dev/null | tr -d '[:space:]')"
AS_DIST="$CHROOT$SRC_CHROOT/dist"
needs_ch() { local c; for c in "${WANT[@]}"; do [ "$c" = "$1" ] && return 0; done; return 1; }
glob_has() { [ -n "$($SUDO bash -c "ls -1 $1 2>/dev/null" || true)" ]; }

if [ -z "$AS_V" ]; then
    echo "!! 读不到 $CHROOT$SRC_CHROOT/VERSION——源码同步可能没成功" >&2; exit 2
fi

as_check_artifacts() {  # 打印缺失项；返回 0=齐 1=缺
    local miss=0
    if needs_ch tar && ! glob_has "$AS_DIST/pinyin-ime-runtime-$AS_V-*.tar.gz"; then
        echo "  缺 runtime 包：$AS_DIST/pinyin-ime-runtime-$AS_V-*.tar.gz（build_packages.sh runtime）" >&2
        miss=1
    fi
    if needs_ch rpm && ! glob_has "$AS_DIST/pinyin-ime-$AS_V-*.rpm"; then
        echo "  缺 rpm 包：$AS_DIST/pinyin-ime-$AS_V-*.rpm（build_packages.sh rpm）" >&2
        miss=1
    fi
    return $miss
}

# v0.9.645：产物**存在但陈旧**曾经能静默通过——dist/ 里是旧源码编的 rpm/tar，门禁照样绿，
# 二进制就与 deb 不同源。现在把「这套产物是当前源码编的吗」变成必答项：
#   指纹 = scripts/lib_channel_stamp.sh 对 VERSION + cpp/ + fcitx5-addon/ + data/ 算的 md5，
#   build_channels.sh 结束时写进 dist/.channel_stamp。缺失或与当前源码不符 = 陈旧。
as_fingerprint() {  # 输出：chroot 内当前源码的指纹（空=算不出）
    $SUDO chroot "$CHROOT" bash -lc \
        "cd $SRC_CHROOT && . scripts/lib_channel_stamp.sh && channel_src_fingerprint ." \
        2>/dev/null | tr -d '[:space:]'
}
as_stamp_file() {   # 输出：dist/.channel_stamp 里记的指纹（空=没记过）
    $SUDO cat "$AS_DIST/.channel_stamp" 2>/dev/null | head -1 | tr -d '[:space:]'
}

NEED_BUILD=0
STALE=0
REASON=""
if ! as_check_artifacts; then
    NEED_BUILD=1; REASON="产物缺失"
fi
if [ "$NEED_BUILD" = 0 ]; then
    AS_WANT="$(as_fingerprint)"
    AS_GOT="$(as_stamp_file)"
    if [ -z "$AS_WANT" ]; then
        echo "!! 算不出 chroot 内源码指纹（scripts/lib_channel_stamp.sh 没同步过去？）" >&2
        exit 2
    fi
    if [ -z "$AS_GOT" ]; then
        NEED_BUILD=1; STALE=1
        REASON="dist/ 没有 .channel_stamp，无法证明产物是当前源码编的"
    elif [ "$AS_WANT" != "$AS_GOT" ]; then
        NEED_BUILD=1; STALE=1
        REASON="产物陈旧（dist 指纹 ${AS_GOT:0:8}… ≠ 当前源码 ${AS_WANT:0:8}…）"
    else
        echo "[ALL SMOKE] 产物指纹与当前源码一致（${AS_WANT:0:8}…），复用 dist/"
    fi
fi

if [ "$NEED_BUILD" = 1 ]; then
    if [ "${ALL_SMOKE_BUILD:-0}" = 1 ]; then
        echo "[ALL SMOKE] $REASON，ALL_SMOKE_BUILD=1 → 在 chroot 内重建（约 40s）"
        # 注意：build_packages.sh 只认 $1 一个模式（多给会被静默忽略，历史上因此漏建过 rpm），
        # 所以这里必须逐个模式单独调，不能写成 "runtime rpm"。
        # v0.9.644：重建 rpm/tar 时必须走统一载荷（deb 里那份二进制），否则会把
        # build_channels.sh 打好的同源产物覆盖成裸编译版——实测就是这样让 channel_consistency 红的。
        # 同版本 deb 不在时如实退回裸编译（并在日志里留一句）。
        as_pfd() {
            local d1="$CHROOT/tmp/debbuild/pinyin-ime_${AS_V}-1_amd64.deb"
            local d2="$CHROOT/tmp/debbuild/pinyin-ime-cli_${AS_V}-1_amd64.deb"
            if [ -f "$d1" ] && [ -f "$d2" ]; then
                echo "/tmp/debbuild/pinyin-ime_${AS_V}-1_amd64.deb /tmp/debbuild/pinyin-ime-cli_${AS_V}-1_amd64.deb"
            fi
        }
        as_build() {  # <模式>
            local _pfd; _pfd="$(as_pfd)"
            if [ -n "$_pfd" ]; then
                echo "   .. $1：载荷源 deb（$AS_V），保证三通道同源"
            else
                echo "   .. $1：未找到 $AS_V 的 deb，退回裸编译（可能与 deb 通道不同源）"
            fi
            $SUDO chroot "$CHROOT" bash -lc \
                "cd $SRC_CHROOT && PAYLOAD_FROM_DEB='$_pfd' ADDON_SO=/tmp/addon_build_ci/libpinyinime.so \
                 ADDON_CONF=/tmp/addon_build_ci/pinyinime.conf bash scripts/build_packages.sh $1" \
                >> "$LOGDIR/build_artifacts.log" 2>&1
        }
        : > "$LOGDIR/build_artifacts.log"
        # 陈旧时两个模式都要重打：只补一个会留下「rpm 新、tar 旧」的半新半旧态。
        if needs_ch tar && { [ "$STALE" = 1 ] || ! glob_has "$AS_DIST/pinyin-ime-runtime-$AS_V-*.tar.gz"; }; then
            echo "   .. 重建 runtime"
            as_build runtime || { echo "!! 重建 runtime 失败（$LOGDIR/build_artifacts.log）" >&2; exit 2; }
        fi
        if needs_ch rpm && { [ "$STALE" = 1 ] || ! glob_has "$AS_DIST/pinyin-ime-$AS_V-*.rpm"; }; then
            echo "   .. 重建 rpm"
            as_build rpm || { echo "!! 重建 rpm 失败（$LOGDIR/build_artifacts.log）" >&2; exit 2; }
        fi
        if ! as_check_artifacts; then
            echo "!! 重建后仍缺产物（$LOGDIR/build_artifacts.log）" >&2
            tail -5 "$LOGDIR/build_artifacts.log" | sed 's/^/   /' >&2
            exit 2
        fi
        # 重建后把指纹刷新成当前源码，下次不用再打
        if [ -n "${AS_WANT:-}" ]; then
            printf '%s\n' "$AS_WANT" | $SUDO tee "$AS_DIST/.channel_stamp" >/dev/null \
                || { echo "!! 写 $AS_DIST/.channel_stamp 失败" >&2; exit 2; }
            echo "   .. 源码指纹已更新：${AS_WANT:0:8}…"
        fi
    else
        echo "[ALL SMOKE] $REASON，前置校验未通过（VERSION=$AS_V）：" >&2
        echo "  首选：bash scripts/build_channels.sh   # 一次编译三种封装，并记源码指纹" >&2
        echo "  带 ALL_SMOKE_BUILD=1 重跑本脚本可自动在 chroot 内重建（约 40s），或手工：" >&2
        echo "  sudo -n chroot $CHROOT bash -lc 'cd $SRC_CHROOT && \\" >&2
        echo "    ADDON_SO=/tmp/addon_build_ci/libpinyinime.so ADDON_CONF=/tmp/addon_build_ci/pinyinime.conf \\" >&2
        echo "    bash scripts/build_packages.sh runtime'   # rpm 同理，一次只给一个模式" >&2
        exit 2
    fi
fi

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
            # v0.9.617：第一遍只构建 + 核对产物清单（--no-lifecycle）。以前这一遍也跑完整
            # 生命周期，紧接着的第二遍（--clean --reuse）又跑一遍 —— 同一份包烧两次 ~100s，
            # 而且第二遍才是「全新机器首次安装」，信息量更大。现在生命周期只在第二遍跑一次。
            $SUDO bash "$REPO_DIR/packaging/deb_build_smoke.sh" --no-lifecycle > "$LOGDIR/deb.log" 2>&1
            if [ $? -eq 0 ]; then RES[deb]=OK; else RES[deb]=FAIL; fi
            # v0.9.602：上面那次是**升级路径**（机器上已装着上一版）。用户最常见的其实是
            # **首次安装**：先 purge 干净再装，postinst 在无旧文件、无旧 conffile 时才会走到的分支
            # （字体缓存、configure 分支）此前没有任何一条通道覆盖。
            # v0.9.617：这一遍再顺带用**刚装好的这份包**跑 20 条真实输入（--perf），
            # 于是「性能门证据」与「这一轮构建的 deb」严格同源，不用再单独装一次包。
            printf '  ..   验「全新机器首次安装 + 装出来 addon 的性能」\n'
            if $SUDO bash "$REPO_DIR/packaging/deb_build_smoke.sh" --clean --reuse --perf \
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
