#!/usr/bin/env bash
# scripts/rebuild_gate_cli.sh —— 把 chroot 里的门禁 CLI 重建到当前 VERSION，并生成 ld-linux 包装脚本
#
# 背景：宿主 glibc 低于 Ubuntu 24.04 构建产物所需，门禁只能调用 chroot 内的 CLI，
# 且必须用 chroot 的 ld-linux + --library-path 包装；这套流程此前只在交接文档里口口相传：
#   rsync 源码到 $CHROOT/src347 → chroot 内 cmake/make → 写 /tmp/pinyin_ime_cli.sh。
# 每次发版后 CLI 落后于 VERSION，会被 scripts/check_cli_version.sh 以 exit 3 拒绝采样，
# 而 /tmp 又会随会话清空。本脚本把「同步 → 增量编译 → 生成包装 → 校验版本」固定成一条命令。
#
# 用法：
#   bash scripts/rebuild_gate_cli.sh                # 版本已一致则秒退；否则同步+增量编译
#   bash scripts/rebuild_gate_cli.sh --force        # 强制同步+编译
#   bash scripts/rebuild_gate_cli.sh --skip-build   # 只同步源码/重建包装，不编译
#   CHROOT=/path/to/rootfs SRC=/path/to/src347 bash scripts/rebuild_gate_cli.sh
#
# 退出码：0 = 可用且版本一致；2 = 环境/参数错误；3 = 编译后版本仍不一致；1 = 编译失败。

set -euo pipefail
# v0.9.621：本脚本会写 /tmp/pinyin_ime_cli.sh（wrapper）。sudo 跑过门禁后该文件归 root，
# 普通用户 `mv` 上去会 Operation not permitted——和 0.9.619 修的 /tmp 固定名日志同一类问题
# （本机 root 缺 CAP_DAC_OVERRIDE，两个方向都换不了别人的文件）。先把属主交还给当前身份。
_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -x "$_root/scripts/fix_tmp_collisions.sh" ] && bash "$_root/scripts/fix_tmp_collisions.sh" >&2 || true

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHROOT=${CHROOT:-/home/user/chroots/noble24}
SRC=${SRC:-"$CHROOT/src347"}
WRAPPER=${WRAPPER:-/tmp/pinyin_ime_cli.sh}
# v0.9.575：wrapper 同时落一份到仓库内 build/。/tmp 会被系统/会话清理，清掉后所有 chroot
# 口径检查会整片假红（deps: gate-status / check_cli_data / gate-calib / gate_data_ab 的默认路径），
# 而 build/ 与仓库同生命周期。门禁脚本的默认值改为「先 build/ 再 /tmp」。
PERSIST_WRAPPER=${PERSIST_WRAPPER:-$REPO_DIR/build/pinyin_ime_cli.sh}
FORCE=0
SKIP_BUILD=0
SKIP_SYNC=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1 ;;
        --skip-build) SKIP_BUILD=1 ;;
        --skip-sync) SKIP_SYNC=1 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "未知参数：$1（-h 查看用法）" >&2; exit 2 ;;
    esac
    shift
done

die() { echo "REBUILD CLI | fail $*" >&2; exit 2; }

[ -d "$CHROOT" ] || die "找不到 chroot：$CHROOT（用 CHROOT=/path 指定）"
[ -d "$SRC" ] || die "找不到源码树：$SRC（用 SRC=/path 指定，须与 chroot 内路径对应）"
# SRC 必须位于 CHROOT 内，才能换算出 chroot 内绝对路径
case "$SRC" in
    "$CHROOT"/*) IN_SRC="/${SRC#"$CHROOT"/}" ;;
    *) die "SRC 必须位于 CHROOT 之内：SRC=$SRC CHROOT=$CHROOT" ;;
esac

VERSION=$(tr -d '[:space:]' < "$REPO_DIR/VERSION")
[ -n "$VERSION" ] || die "VERSION 为空"

# sudo -n：沙箱内已配免密；失败直接报环境错误，不静默降级
sudo -n chroot "$CHROOT" /bin/true 2>/dev/null || die "需要免密 sudo chroot（sudo -n chroot $CHROOT true 失败）"

# 1) 包装脚本：/tmp 每会话会清空，所以每次都重写（幂等、极快）
write_wrapper() {
    local target dir tmp content
    # 同一份内容写两处（/tmp 兼容旧引用 + 仓库内 build/ 持久化）
    content="$(write_wrapper_body)"
    for target in "$WRAPPER" "$PERSIST_WRAPPER"; do
        [ -n "$target" ] || continue
        dir=$(dirname "$target")
        mkdir -p "$dir" 2>/dev/null || true
        tmp="${target}.tmp.$$"
        printf '%s\n' "$content" > "$tmp" || continue
        chmod +x "$tmp" && mv -f "$tmp" "$target"
    done
}

write_wrapper_body() {
    cat <<EOF
#!/bin/bash
# 由 scripts/rebuild_gate_cli.sh 生成：chroot 内 CLI 需要本机 ld-linux 才能跑
CH=$CHROOT
# v0.9.388：数据口径可切换。默认 host = 沿用宿主机 libime（2022 版），与 CI/生产不同源；
# PINYIN_IME_GATE_DATA=chroot 时把 chroot 里的 zh_CN.lm/sc.dict 当位置参数 [lm][dict] 传进去。
# 位置参数是 CLI 的正式入参（见 cpp/pinyin_ime_cli.cpp：positional 为 [lm][dict][nbest]），
# 因此不需要改产品代码，也不影响 --batch/--top1 等开关。
if [ "\${PINYIN_IME_GATE_DATA:-host}" = "chroot" ]; then
    set -- "\$CH/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm" "\$CH/usr/share/libime/sc.dict" "\$@"
fi
exec \$CH/lib64/ld-linux-x86-64.so.2 --library-path "\$CH/lib/x86_64-linux-gnu:\$CH/usr/lib/x86_64-linux-gnu:\$CH/usr/local/lib" \$CH$IN_SRC/cpp/build/pinyin_ime_cli "\$@"
EOF
}
write_wrapper

cli_version() {
    "$WRAPPER" --version 2>/dev/null \
        | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' \
        | head -1 || true
}

CUR=$(cli_version)
if [ "$FORCE" -eq 0 ] && [ "$CUR" = "$VERSION" ]; then
    echo "REBUILD CLI | up-to-date | $CUR | src $IN_SRC | wrapper $WRAPPER"
    # v0.9.387：这条早退不 rsync，$SRC 里的用例/期望/补充词典会停在最后一次编译时的样子
    # （实测落后于仓库：用例 57 vs 55、lexicon 还留着已撤的词条），做质量评测别直接读它。
    echo "REBUILD CLI | note 本条早退不同步快照/词典；参考数据评测用 bash scripts/quality_check.py（会自己对齐 HEAD）"
    echo "PINYIN_IME_CLI=$WRAPPER"
    exit 0
fi

# 2) 同步源码。--delete 保持树一致；排除 .git / 采样输出 / 构建目录（保留增量缓存）。
# 已知：bench/perf-runs 属 root 时 rsync 会报 chmod 失败并以 rc=23 结束，源码本身已到位，按警告处理。
if [ "$SKIP_SYNC" -eq 0 ]; then
    echo "REBUILD CLI | sync $REPO_DIR → $SRC"
    rc=0
    sudo rsync -a --delete \
        --exclude '.git' --exclude 'bench/perf-runs' --exclude 'bench/results' \
        --exclude 'cpp/build' --exclude '__pycache__' \
        --exclude 'dist' --exclude 'build/packages' \
        "$REPO_DIR/" "$SRC/" || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 23 ]; then
        echo "REBUILD CLI | fail rsync rc=$rc" >&2
        exit 2
    fi
    [ "$rc" -eq 23 ] && echo "REBUILD CLI | warn rsync rc=23（权限告警，源码已同步）" >&2
fi

# 3) chroot 内增量编译（cmake 缓存已指向 $IN_SRC，无需重配前缀）
if [ "$SKIP_BUILD" -eq 0 ]; then
    echo "REBUILD CLI | build pinyin_ime_cli @ $IN_SRC"
    LOG=$(mktemp /tmp/rebuild_gate_cli.XXXXXX.log)
    if ! sudo chroot "$CHROOT" /bin/bash -c "
        set -e
        cmake -S $IN_SRC/cpp -B $IN_SRC/cpp/build -DCMAKE_BUILD_TYPE=Release >/dev/null
        make -C $IN_SRC/cpp/build pinyin_ime_cli -j\$(nproc)
    " >"$LOG" 2>&1; then
        echo "REBUILD CLI | fail build，日志尾部：" >&2
        tail -30 "$LOG" >&2
        echo "REBUILD CLI | 完整日志 $LOG" >&2
        exit 1
    fi
    tail -2 "$LOG" | sed 's/^/REBUILD CLI | build /' >&2
    rm -f "$LOG"
fi

# 4) 校验：版本必须等于 VERSION，否则样本会被记错版本
NEW=$(cli_version)
if [ -z "$NEW" ]; then
    echo "REBUILD CLI | fail 取不到 CLI --version（包装 $WRAPPER）" >&2
    exit 3
fi
if [ "$NEW" != "$VERSION" ]; then
    echo "REBUILD CLI | fail cli $NEW != VERSION $VERSION（试试 --force）" >&2
    exit 3
fi
echo "REBUILD CLI | rebuilt | $NEW | src $IN_SRC | wrapper $WRAPPER"
echo "PINYIN_IME_CLI=$WRAPPER"
