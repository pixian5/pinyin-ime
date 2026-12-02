#!/bin/bash
# v0.9.238 真实应用矩阵：宿主机入口。
#
# chroot 内没有 /proc、/dev/pts、/dev/tty，xterm/qterminal/VS Code 无法运行。
# 这里用 proot 5.5 把宿主机的这三项绑进 chroot，再用 script(1) 给进程一个
# 控制终端（xterm 打开 /dev/tty 需要）。fcitx5 仍在 chroot 内普通进程里跑，
# 不放在 proot 里，避免 libsystemd sd-event 在 proot 下的断言崩溃。
set -u
ROOT=${REAL_APP_ROOT:-/home/user/chroots/noble24}
if [ ! -x "$ROOT/bin/bash" ]; then
    echo "SKIP: REAL_APP_ROOT=$ROOT 不是可用的 chroot 根目录" >&2
    exit 2
fi

PROOT_BIN=${PROOT_BIN:-}
if [ -z "$PROOT_BIN" ]; then
    for c in proot55 proot; do
        if command -v "$c" >/dev/null 2>&1; then PROOT_BIN=$(command -v "$c"); break; fi
    done
fi
if [ -z "$PROOT_BIN" ]; then
    echo "SKIP: 缺 proot；真实应用矩阵需要 proot 5.5（Electron/Chromium 需要 clone3），" >&2
    echo "      下载 https://github.com/proot-me/proot/releases/download/v5.5.0/proot" >&2
    exit 2
fi
if ! "$PROOT_BIN" --version 2>&1 | grep -q 'v5\.5'; then
    echo "SKIP: $PROOT_BIN 不是 proot 5.5，VS Code/Electron 会因 clone3 失败；" >&2
    echo "      请设置 PROOT_BIN 指向 proot 5.5 静态二进制" >&2
    exit 2
fi
if ! command -v script >/dev/null 2>&1; then
    echo "SKIP: 缺 script(1)（util-linux），无法给 xterm 提供控制终端" >&2
    exit 2
fi

# qterminal 首启会扫描整套 hicolor 图标；先以 root 生成缓存，proot 内的
# user 只读也能直接复用。没有 sudo 时保留已有缓存，矩阵仍会跑，但会记录。
ICON_THEME="$ROOT/usr/share/icons/hicolor"
if [ -d "$ICON_THEME" ]; then
    if gtk-update-icon-cache -f -t "$ICON_THEME" >/tmp/matrix_icon_cache.log 2>&1; then
        echo "icon-cache: regenerated ($(stat -c%s "$ICON_THEME/icon-theme.cache" 2>/dev/null || echo 0) bytes)"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        if sudo chroot "$ROOT" gtk-update-icon-cache -f -t /usr/share/icons/hicolor >>/tmp/matrix_icon_cache.log 2>&1; then
            echo "icon-cache: regenerated via sudo chroot"
        else
            echo "icon-cache: WARN 生成失败，保留已有缓存" >&2
        fi
    elif [ -f "$ICON_THEME/icon-theme.cache" ]; then
        echo "icon-cache: 使用已有缓存（无写权限/无 sudo）"
    else
        echo "icon-cache: WARN 缺缓存且不可写，qterminal 首启可能约 25-30s" >&2
    fi
fi

CMD="$PROOT_BIN -r $ROOT \
 -b /proc:/proc -b /dev/pts:/dev/pts -b /dev/ptmx:/dev/ptmx -b /dev/tty:/dev/tty \
 -b /dev/shm:/dev/shm -b /tmp:/tmp -w /src \
 /bin/bash /src/scripts/test_real_app_matrix.sh"

exec script -qec "$CMD" /dev/null
