#!/bin/bash
# v0.9.238 真实应用矩阵：宿主机入口。
#
# chroot 内没有 /proc、/dev/pts、/dev/tty，xterm/qterminal/VS Code 无法运行。
# 这里用 proot 5.5 把宿主机的这三项绑进 chroot，再用 script(1) 给进程一个
# 控制终端（xterm 打开 /dev/tty 需要）。fcitx5 仍在 chroot 内普通进程里跑，
# 不放在 proot 里，避免 libsystemd sd-event 在 proot 下的断言崩溃。
set -u
# v0.9.619：矩阵 `/tmp/ram_home` 若上次是别的身份建的（sudo 跑门禁 vs 普通用户单跑）就写不进去，
# 表现是四个客户端「窗口未出现」。跑之前先把属主交还给当前身份（失败不阻断，脚本自身也会自愈）。
_h="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
[ -x "$_h/scripts/fix_tmp_collisions.sh" ] && bash "$_h/scripts/fix_tmp_collisions.sh" >&2 || true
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

# qterminal 首启会扫描整套 hicolor 图标。缓存有三种生成路径：
#   ICON_CACHE_MODE=auto（默认）：已有缓存直接复用；否则 root/sudo 生成；
#                                 都不能写时复制主题到 /tmp 并用 proot 绑定。
#   sudo：强制走 root/sudo 生成（用于“有 sudo”对照）。
#   portable：完全不调用 sudo，复制主题到用户可写的 /tmp 再生成缓存并绑定。
#   off：不改图标缓存。
# 复制主题只影响测试进程的图标查找，不改安装包、不改输入法。
ICON_CACHE_MODE=${ICON_CACHE_MODE:-auto}
ICON_THEME="$ROOT/usr/share/icons/hicolor"
PORTABLE_THEME="${TMPDIR:-/tmp}/pinyin-ime-icon-theme/hicolor"
EXTRA_BINDS=""
CACHE_STAMP="$ROOT/var/lib/pinyin-ime-test-cache.stamp"
PREBUILT_FONT="$ROOT/var/cache/pinyin-ime-test/fontconfig"

make_portable_icon_cache() {
    local src="$1"
    rm -rf "$(dirname "$PORTABLE_THEME")"
    mkdir -p "$(dirname "$PORTABLE_THEME")" || return 1
    cp -a "$src" "$PORTABLE_THEME" || return 1
    gtk-update-icon-cache -f -t "$PORTABLE_THEME" >/tmp/matrix_icon_cache_portable.log 2>&1
}

prepare_icon_cache() {
    [ -d "$ICON_THEME" ] || return 0
    if ! command -v gtk-update-icon-cache >/dev/null 2>&1; then
        echo "icon-cache: WARN 缺 gtk-update-icon-cache，无法生成" >&2
        return 1
    fi
    if [ "$ICON_CACHE_MODE" = "auto" ] \
       && [ "${REAL_APP_CACHE_SOURCE:-auto}" != "refresh" ] \
       && [ -s "$ICON_THEME/icon-theme.cache" ] && [ -f "$CACHE_STAMP" ]; then
        echo "icon-cache: prebuilt stamp，跳过每轮刷新（$(stat -c%s "$ICON_THEME/icon-theme.cache") bytes）"
        return 0
    fi
    case "$ICON_CACHE_MODE" in
        off)
            echo "icon-cache: disabled"; return 0 ;;
        portable)
            if make_portable_icon_cache "$ICON_THEME"; then
                EXTRA_BINDS="-b $PORTABLE_THEME:/usr/share/icons/hicolor"
                echo "icon-cache: portable（无 sudo，用户可写主题：$PORTABLE_THEME）"
                return 0
            fi
            echo "icon-cache: WARN portable 复制/生成失败" >&2
            return 1 ;;
        sudo)
            if gtk-update-icon-cache -f -t "$ICON_THEME" >/tmp/matrix_icon_cache.log 2>&1; then
                echo "icon-cache: regenerated (direct, $(stat -c%s "$ICON_THEME/icon-theme.cache" 2>/dev/null || echo 0) bytes)"
                return 0
            fi
            if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null \
               && sudo chroot "$ROOT" gtk-update-icon-cache -f -t /usr/share/icons/hicolor >>/tmp/matrix_icon_cache.log 2>&1; then
                echo "icon-cache: regenerated via sudo chroot"
                return 0
            fi
            echo "icon-cache: WARN sudo 路径不可用，保留已有缓存" >&2
            return 1 ;;
        auto)
            # 0.9.239：仅“文件存在且非空”不足以证明缓存有效；GTK 仍可能
            # 重新扫描 25-40s。auto 每次优先刷新，失败再走 sudo/portable。
            if gtk-update-icon-cache -f -t "$ICON_THEME" >/tmp/matrix_icon_cache.log 2>&1; then
                echo "icon-cache: regenerated (direct)"
                return 0
            fi
            if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null \
               && sudo chroot "$ROOT" gtk-update-icon-cache -f -t /usr/share/icons/hicolor >>/tmp/matrix_icon_cache.log 2>&1; then
                echo "icon-cache: regenerated via sudo chroot"
                return 0
            fi
            if make_portable_icon_cache "$ICON_THEME"; then
                EXTRA_BINDS="-b $PORTABLE_THEME:/usr/share/icons/hicolor"
                echo "icon-cache: portable fallback（无 sudo，用户可写主题：$PORTABLE_THEME）"
                return 0
            fi
            echo "icon-cache: WARN 缺缓存且三条路径都失败，qterminal 首启可能约 25-30s" >&2
            return 1 ;;
        *)
            echo "icon-cache: WARN 未知 ICON_CACHE_MODE=$ICON_CACHE_MODE，按 auto 处理" >&2
            ICON_CACHE_MODE=auto; prepare_icon_cache ;;
    esac
}

CACHE_PREP_T0=$(date +%s%3N)
prepare_icon_cache || true

# 同理，fontconfig 首次扫描也会让 qterminal 慢 30s 左右。优先用 chroot 内
# root 的系统缓存；没有 sudo 时由 proot 里的用户 fc-cache 写 ~/.cache。
prepare_font_cache() {
    command -v fc-cache >/dev/null 2>&1 || return 0
    if [ "${REAL_APP_CACHE_SOURCE:-auto}" != "refresh" ] \
       && [ -d "$PREBUILT_FONT" ] && [ -f "$CACHE_STAMP" ]; then
        echo "font-cache: prebuilt stamp，跳过每轮 fc-cache"
        return 0
    fi
    if [ "$ICON_CACHE_MODE" = "portable" ]; then
        echo "font-cache: portable 模式不调用 sudo，由 proot 内用户缓存"
        return 0
    fi
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null \
       && sudo chroot "$ROOT" fc-cache >/tmp/matrix_fc_cache.log 2>&1; then
        echo "font-cache: regenerated via sudo chroot"
    else
        echo "font-cache: 无 sudo，交给 proot 内用户缓存（test_real_app_matrix.sh）"
    fi
}
prepare_font_cache || true
echo "cache-prep: $(( $(date +%s%3N) - CACHE_PREP_T0 ))ms source=${REAL_APP_CACHE_SOURCE:-auto}"

CMD="$PROOT_BIN -r $ROOT \
 -b /proc:/proc -b /dev/pts:/dev/pts -b /dev/ptmx:/dev/ptmx -b /dev/tty:/dev/tty \
 -b /dev/shm:/dev/shm -b /tmp:/tmp $EXTRA_BINDS -w /src \
 /bin/bash /src/scripts/test_real_app_matrix.sh"


# v0.9.637：矩阵跑完却退不出去，整条门禁静默挂死（实测第 23 步卡了 20+ 分钟，
# 日志停在「=== [23/23] real app matrix ===」，看不出是在跑还是死了）。
# 根因：`script -qec` 要等**所有占用这个 pts 的进程**都退出才返回，而矩阵留下的
# 客户端进程（gedit / gtk4-demo / nedit / xterm 这些「窗口未出现」的）还挂在 pty 上，
# 于是一直等。矩阵本体早在 111s 时就把 JSON 写完了，之后全是空等。
# 修法：setsid + 看门狗——到点先 TERM 再 KILL 整个进程组；只要矩阵本轮真的产出了
# JSON，就按矩阵自己的结论（它一向返回 0，2/7 属既有已知项）判定，不让「退不出去」
# 冒充「没跑完」。
MATRIX_JSON=/tmp/real_app_matrix.json
MATRIX_TIMEOUT=${REAL_APP_TIMEOUT:-600}
MATRIX_KILLED=""
MATRIX_START=$(date +%s)

# 先删旧结果：否则「文件存在」会被上次跑的 JSON 骗过去（同 0.9.5xx 踩过的陈旧文件坑）
rm -f "$MATRIX_JSON" 2>/dev/null || true

setsid script -qec "$CMD" /dev/null &
MATRIX_PID=$!
kill_group() {   # $1=原因
    echo "watchdog: $1，强杀进程组（残留客户端占着 pts）" >&2
    kill -TERM -- "-$MATRIX_PID" 2>/dev/null || kill -TERM "$MATRIX_PID" 2>/dev/null
    sleep 5
    kill -KILL -- "-$MATRIX_PID" 2>/dev/null || kill -KILL "$MATRIX_PID" 2>/dev/null
    echo "$1" > /tmp/real_app_matrix.watchdog
}
(
    waited=0
    while kill -0 "$MATRIX_PID" 2>/dev/null; do
        sleep 2; waited=$((waited + 2))
        # 结果文件一落就说明矩阵本体跑完了，剩下的只是「退不出去」——立刻收尾，
        # 不必干等到超时（第一版只看超时，实测白等 600s，矩阵本身只要 110s）。
        if [ -s "$MATRIX_JSON" ] && [ "$(stat -c %Y "$MATRIX_JSON" 2>/dev/null || echo 0)" -ge "$MATRIX_START" ]; then
            sleep 3   # 让 stdout 把最后一行 JSON 刷完
            kill_group "矩阵已落 JSON、${waited}s 仍未退出"
            break
        fi
        if [ "$waited" -ge "$MATRIX_TIMEOUT" ]; then
            kill_group "${MATRIX_TIMEOUT}s 到点还没退出"
            break
        fi
    done
) &
WATCHDOG_PID=$!
wait "$MATRIX_PID"; MATRIX_RC=$?
kill "$WATCHDOG_PID" 2>/dev/null || true
wait "$WATCHDOG_PID" 2>/dev/null || true
MATRIX_KILLED=""
if [ -s /tmp/real_app_matrix.watchdog ]; then
    MATRIX_KILLED="$(cat /tmp/real_app_matrix.watchdog)"
fi
rm -f /tmp/real_app_matrix.watchdog 2>/dev/null || true

# 本轮有结果文件 = 矩阵跑完过；kill 只影响了「退场」，不改结论。
if [ -s "$MATRIX_JSON" ] && [ "$(stat -c %Y "$MATRIX_JSON" 2>/dev/null || echo 0)" -ge "$MATRIX_START" ]; then
    if [ -n "$MATRIX_KILLED" ]; then
        echo "real_app_matrix: 矩阵本体已跑完并落了 JSON，但进程没自己退出（看门狗：$MATRIX_KILLED）；按矩阵结论判定" >&2
    fi
    rc=0
    # 把结果摘要再打一遍，方便日志里一眼看到几过几（JSON 是单行，可能很长）
    python3 - "$MATRIX_JSON" <<'PYEOF' 2>/dev/null || true
import json, sys
d = json.load(open(sys.argv[1]))
print(f"real_app_matrix 汇总：passed {d.get('passed')}/{d.get('total')} "
      f"duration {d.get('duration_s')}s ready={d.get('ready_methods')}", file=sys.stderr)
PYEOF
    exit "$rc"
fi

echo "real_app_matrix: 没拿到本轮结果（rc=$MATRIX_RC，JSON 缺失或过期）" >&2
exit "${MATRIX_RC:-1}"
