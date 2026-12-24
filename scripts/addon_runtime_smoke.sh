#!/usr/bin/env bash
# scripts/addon_runtime_smoke.sh —— 在 chroot 里真的把 fcitx5 起起来，验 addon 能加载（v0.9.568）
#
# 为什么：addon_build_test.sh 只证明「编得出」。用户最常见的失败是「编出来了但 fcitx5 加载失败」
# （GLIBC/libime ABI 不匹配、Library 名写错、addon 目录放错、依赖 core: 版本不满足），
# 这类问题静态检查一律看不见。这里起一个无头 fcitx5（Xvfb + dbus），用日志断言：
#   1) `loadAddon() with pinyinime ... returns 0`   —— 依赖检查通过
#   2) `Loaded addon pinyinime`                     —— dlopen + 注册成功
#   3) `pinyinime: loaded lm=... dict=...`          —— 我们的 addon 代码真的跑起来了
#   4) `pinyinime: DATA | lm ... size=... mtime=...` —— 数据指纹日志（0.9.557+ 才有）
#   5) `Found 1 input method(s) in addon pinyinime` —— 输入法注册进 fcitx5
#
# 默认用「当前源码刚编出的 .so」（/tmp/addon_build_ci/libpinyinime.so）临时替换 chroot 内的 addon，
# 跑完恢复；否则验的是 chroot 里几个月前的旧二进制。SMOKE_SO 可指向别的 chroot 内路径做负路径。
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、BOOT_SECS（默认 9）、SMOKE_SO（chroot 内路径）
# 缺 Xvfb / dbus-run-session / fcitx5 时输出 SKIP 并 rc=0（不阻断别的机器）。
# 退出码：0 通过或跳过；2 环境问题；3 日志断言不满足。
#
# 踩过的坑（改动前务必看）：
#   - 不要用 xvfb-run + `fcitx5 -d`：daemon 化的 fcitx5 会 fork 出 `fcitx5 --replace` 看护进程，
#     pkill 后立刻重生，dbus-run-session 永远等不到 bus 释放；addon 坏掉时整个脚本会挂死（实测）。
#     本脚本改为自己起 Xvfb + 前台跑 fcitx5，由 timeout 收尸。
#   - 不要在宿主用 `pkill -f <模式>`：模式会匹配到执行本脚本的那条命令行，把 shell 一起杀掉（实测两次）。
set -uo pipefail

CHROOT=${CHROOT:-/home/user/chroots/noble24}
BOOT_SECS=${BOOT_SECS:-9}
LOG=/tmp/addon_smoke.log
ADDON_DIR=/usr/lib/x86_64-linux-gnu/fcitx5
ADDON_SO=$ADDON_DIR/libpinyinime.so
BUILT_SO=${SMOKE_SO:-/tmp/addon_build_ci/libpinyinime.so}

if [ ! -d "$CHROOT" ]; then
    echo "ADDON SMOKE | 缺 chroot $CHROOT" >&2
    exit 2
fi
SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n"; fi

for b in Xvfb dbus-run-session fcitx5; do
    if ! $SUDO chroot "$CHROOT" which "$b" >/dev/null 2>&1; then
        echo "ADDON SMOKE | SKIP（chroot 内无 $b）"
        exit 0
    fi
done

# v0.9.596：本步骤曾隐式依赖「chroot 里已装 pinyin-ime」——只要上一位跑过 install_selftest
# 或 longspan 的收尾把它 purge 掉了，下一次 preflight 就必挂在第 7 步：addon 读不到
# /usr/share/pinyin-ime/lexicon.txt 与 char_trigram.bin，「补充词库/重排模型」两条断言空转失败。
# 这与 addon 代码无关，纯属 chroot 状态残留顺序依赖。改为自备数据文件：
# 缺哪个就从源码 data/ 复制哪个，跑完删掉（不改变 chroot 的持久状态）。
SRC_ROOT=${SRC_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}
DATA_DST=/usr/share/pinyin-ime
PREPARED=()
prepare_bundled_data() {
    local f
    for f in lexicon.txt char_trigram.bin; do
        [ -f "$CHROOT$DATA_DST/$f" ] && continue
        if [ ! -f "$SRC_ROOT/data/$f" ]; then
            echo "ADDON SMOKE | SKIP（chroot 无 $DATA_DST/$f，源码也没有 data/$f）"
            exit 0
        fi
        $SUDO mkdir -p "$CHROOT$DATA_DST"
        $SUDO cp -f "$SRC_ROOT/data/$f" "$CHROOT$DATA_DST/$f"
        PREPARED+=("$CHROOT$DATA_DST/$f")
    done
    if [ "${#PREPARED[@]}" -gt 0 ]; then
        echo "ADDON SMOKE | chroot 缺数据文件，已按源码 data/ 临时补入 ${#PREPARED[@]} 个（跑完删除）"
    fi
}
cleanup_prepared() {
    local f
    for f in "${PREPARED[@]:-}"; do
        [ -n "$f" ] && $SUDO rm -f "$f" 2>/dev/null || true
    done
}
prepare_bundled_data

# 用当前源码产物替换 chroot 内 addon；备份 *.smoke.bak，退出时恢复
SWAPPED=0
restore_addon() {
    if [ "$SWAPPED" -eq 1 ] && $SUDO test -f "$CHROOT$ADDON_SO.smoke.bak"; then
        $SUDO mv -f "$CHROOT$ADDON_SO.smoke.bak" "$CHROOT$ADDON_SO" 2>/dev/null || true
        SWAPPED=0
    fi
}
# 一个 EXIT trap 收两件事：恢复被替换的 addon、删掉临时补入的数据文件
on_exit() {
    restore_addon
    cleanup_prepared
}
trap on_exit EXIT
if [ "$BUILT_SO" = "$ADDON_SO" ]; then
    # v0.9.571：SMOKE_SO 指向的就是已装 addon（例如验 deb 包内文件）时不必自我复制，
    # 否则 cp 会报 "are the same file" 并留下无意义的 .smoke.bak。
    echo "ADDON SMOKE | SMOKE_SO 即已装 addon（$ADDON_SO），直接冒烟，不替换"
elif $SUDO test -f "$CHROOT$BUILT_SO"; then
    if $SUDO test -f "$CHROOT$ADDON_SO"; then
        $SUDO cp -f "$CHROOT$ADDON_SO" "$CHROOT$ADDON_SO.smoke.bak"
    fi
    $SUDO cp -f "$CHROOT$BUILT_SO" "$CHROOT$ADDON_SO"
    SWAPPED=1
    echo "ADDON SMOKE | 已用 $BUILT_SO 替换 chroot 内 addon（跑完恢复）"
else
    echo "ADDON SMOKE | 未找到 $BUILT_SO，用 chroot 现有 addon（先跑 addon_build_test.sh 才是当前源码）"
fi

# 干净起点（-x 精确匹配进程名，避免 pkill -f 匹配到本脚本命令行把自己杀掉）
$SUDO chroot "$CHROOT" pkill -9 -x fcitx5 >/dev/null 2>&1 || true
$SUDO chroot "$CHROOT" pkill -9 -x Xvfb >/dev/null 2>&1 || true
sleep 1

DISP=":9$((RANDOM % 9))"
# v0.9.608：用「空 HOME」跑，把「全新机器首装（还不存在 ~/.config）」这条真实路径压进冒烟。
# 此前 HOME 是 chroot 里 root 的家目录，那里早就被历次运行写满 ~/.config/fcitx5/…：
# 配置目录已存在、profile 已存在，于是「首次启动要自建配置」这段代码从来没被这条冒烟走到过
# （用户在真机上首装崩掉时，这里照样全绿）。空 HOME 让 fcitx5 必须自己建配置，
# 三条核心断言仍须成立，等价于把首装路径纳入门禁；额外代价为 0（还是同一次启动）。
# v0.9.613：启动器单独落成 chroot 内的小脚本——要在 dbus-run-session 里同时
# 「起 fcitx5 + 盯日志 + 收尸」，用嵌套 bash -c 会被外层单引号里的变量插值搞乱。
BOOT_SH=/tmp/addon_smoke_boot.sh
$SUDO tee "$CHROOT$BOOT_SH" >/dev/null <<'BOOTEOF'
#!/bin/bash
# 由 addon_runtime_smoke.sh 生成：起 fcitx5、等最后一条必需日志、收尸
LOG=${SMOKE_LOG:-/tmp/addon_smoke.log}
LIMIT=${SMOKE_BOOT_SECS:-9}
: > "$LOG"
stdbuf -oL -eL fcitx5 --verbose "*=5" > "$LOG" 2>&1 &
FPID=$!
ready=0
end=$((SECONDS + LIMIT))
while [ "$SECONDS" -lt "$end" ]; do
    if grep -q 'input method(s) in addon pinyinime' "$LOG" 2>/dev/null; then
        ready=1
        break
    fi
    kill -0 "$FPID" 2>/dev/null || break
    sleep 0.1
done
if [ "$ready" = 1 ]; then
    sleep 1            # 让 fcitx5 把 ~/.config 与剩余日志落盘
    # v0.9.652：真跑一次「改配置 → 重载 → 热更新」。三个「目录/词库」项以前改完保存
    # 毫无反应（只在 ensureDataLoaded 里读一次），所以这条路径必须被冒烟走到，否则
    # reloadConfig 里的快照对比永远没被执行过。
    # 指向不存在的文件是刻意的：不需要真词库，只要 reloadConfig 真的比到变化并走了
    # applyExtraTextChange（日志会打 hot reload；随后 extra text dict failed 也属预期）。
    if [ -n "$SMOKE_EXTRA" ]; then
        _conf="$HOME/.config/fcitx5/conf/pinyinime.conf"
        mkdir -p "$(dirname "$_conf")"
        printf 'ExtraDictText=%s\n' "$SMOKE_EXTRA" > "$_conf"
        # 触发重载：fcitx5-remote -r 与 dbus 直调都试（5.1.7 上实测 -r 不一定把
        # addon 的 conf 重新读一遍），两条都把输出留到 flag 文件，失败时一眼能看出卡在哪。
        {
            echo "PATH=$_conf"
            fcitx5-remote -r 2>&1; echo "fcitx5-remote rc=$?"
            # ReloadConfig 只重载 instance 级（profile/global），不重读 addon 的 conf；
            # addon 要按名字重载，才是 fcitx5 的 reloadAddonConfig(AddonName) 这条。
            for _m in ReloadAddonConfig; do
                dbus-send --session --print-reply --dest=org.fcitx.Fcitx5 \
                    /controller "org.fcitx.Fcitx.Controller1.$_m" string:pinyinime 2>&1 | tail -2
                echo "$_m rc=$?"
            done
        } > /tmp/addon_smoke_reload_flag 2>&1
        for _ in $(seq 1 30); do
            grep -q 'ExtraDictText changed, hot reload' "$LOG" 2>/dev/null && break
            sleep 0.1
        done
    fi
fi
kill -TERM "$FPID" 2>/dev/null
for _ in $(seq 1 30); do
    kill -0 "$FPID" 2>/dev/null || break
    sleep 0.1
done
kill -KILL "$FPID" 2>/dev/null
wait "$FPID" 2>/dev/null
echo "ready=$ready elapsed=${SECONDS}s limit=${LIMIT}s" > /tmp/addon_smoke_boot_flag
exit 0
BOOTEOF
$SUDO chmod 755 "$CHROOT$BOOT_SH"

SMOKE_HOME=/tmp/addon_smoke_home
# v0.9.652：热重载用例用的「故意不存在」的词库路径（见 boot 脚本里的说明）
SMOKE_EXTRA=/tmp/addon_smoke_hot_reload_missing.txt
$SUDO timeout -k 5 $((BOOT_SECS + 40)) chroot "$CHROOT" /bin/bash -c '
    ulimit -c 0 2>/dev/null || true
    export LC_ALL=C.UTF-8
    export XDG_RUNTIME_DIR=/tmp/xdg_addon_smoke
    mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
    # 首装场景：HOME 下面是空的，既没有 ~/.config，也没有 XDG_CONFIG_HOME
    export HOME='"$SMOKE_HOME"'
    # v0.9.651：让 addon 加载完就落盘一次，才好断言「写 .tmp → rename 覆盖」这条路径
    # （无头冒烟不会选词，不设这个钩子时 userDataDirty_ 永远 false，原子写代码跑不到）
    export PINYINIME_SELFTEST_SAVE=1
    rm -rf "$HOME"; mkdir -p "$HOME"
    # v0.9.653：预置「坏用户词库 + 上次异常退出的 .tmp 残留」，验 addon 不会把它们静默丢掉。
    # 以前这两者共用一个 try + 只打一行 WARN：坏文件留在原地、下次启动照样失败，用户的词库
    # 永久丢失且屏幕上没有任何提示。现在必须：① 识别并改名成 user.dict.corrupt-<时间> 保留；
    # ② 明确告警并打出备份路径；③ 清掉 .tmp 残留；④ 以空词库正常启动（后续还能写出新文件）。
    mkdir -p "$HOME/.local/share/pinyin-ime"
    printf 'GARBAGE-NOT-A-LIBIME-DICT\n' > "$HOME/.local/share/pinyin-ime/user.dict"
    printf 'GARBAGE-NOT-A-HISTORY\n' > "$HOME/.local/share/pinyin-ime/user.history"
    printf 'leftover-from-kill9\n' > "$HOME/.local/share/pinyin-ime/user.dict.tmp"
    unset XDG_CONFIG_HOME
    Xvfb '"$DISP"' -screen 0 1280x1024x24 -nolisten tcp >/dev/null 2>&1 &
    XPID=$!
    sleep 2
    # v0.9.613：不再固定死等 BOOT_SECS。实测 fcitx5 在 ~0.6s 就把「输入法注册」打完，
    # 剩下 8s 是纯等待（两次冒烟/每轮门禁白烧约 16s）。改成盯日志：出现最后一条必需断言
    # `input method(s) in addon pinyinime` 就再等 1s（让配置/日志落盘）后优雅收尸；
    # 一直不出现则退化成原来的满 BOOT_SECS 等待，判据与失败信息完全不变与不丢。
    # stdbuf 必须加：否则日志块缓冲，被 kill 时最后几行会丢，断言会假红。
    DISPLAY='"$DISP"' timeout -k 5 $((BOOT_SECS + 20)) dbus-run-session -- \
        env SMOKE_LOG='"$LOG"' SMOKE_BOOT_SECS='"$BOOT_SECS"' \
            SMOKE_EXTRA='"$SMOKE_EXTRA"' bash /tmp/addon_smoke_boot.sh || true
    kill -9 $XPID 2>/dev/null || true
    pkill -9 -x fcitx5 2>/dev/null || true
    # 把「首装后配置是否真的被自建出来」留在现场，供下面的断言与排查使用
    ls -d "$HOME/.config/fcitx5" >/dev/null 2>&1 && echo "CONFIG_CREATED=1" > /tmp/addon_smoke_home_flag || echo "CONFIG_CREATED=0" > /tmp/addon_smoke_home_flag
' >/dev/null 2>&1

# v0.9.654：第二个用例 —— 用户数据目录不可写时，落盘必须「失败得看得见」。
# 真实场景：磁盘满、HOME 被内核 remount 成只读（ext4 出错后的默认行为）、
# UserDataDir 被配到一个普通文件上。以前这种情形输入法一切看起来正常，
# 用户攒一个月的自造词一个都没存下来，日志里的 WARN 也没人看。
# 这里把 UserDataDir 指向一个普通文件（create_directories 必然失败），
# 再用 PINYINIME_SELFTEST_SAVE 逼它立刻落盘一次。
SMOKE_HOME2=/tmp/addon_smoke_home_badud
SMOKE_LOG2=/tmp/addon_smoke_badud.log
$SUDO timeout -k 5 $((BOOT_SECS + 30)) chroot "$CHROOT" /bin/bash -c '
    ulimit -c 0 2>/dev/null || true
    export LC_ALL=C.UTF-8
    export XDG_RUNTIME_DIR=/tmp/xdg_addon_smoke2
    mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
    export HOME='"$SMOKE_HOME2"'
    export PINYINIME_SELFTEST_SAVE=1
    rm -rf "$HOME"; mkdir -p "$HOME/.config/fcitx5/conf"
    # 普通文件当目录用：create_directories 必然失败，之后每次落盘也必然失败
    printf "not a directory\n" > "$HOME/notadir"
    printf "UserDataDir=%s\n" "$HOME/notadir" > "$HOME/.config/fcitx5/conf/pinyinime.conf"
    unset XDG_CONFIG_HOME
    Xvfb '"$DISP"' -screen 0 1280x1024x24 -nolisten tcp >/dev/null 2>&1 &
    XPID=$!
    sleep 2
    DISPLAY='"$DISP"' timeout -k 5 $((BOOT_SECS + 15)) dbus-run-session -- \
        env SMOKE_LOG='"$SMOKE_LOG2"' SMOKE_BOOT_SECS='"$BOOT_SECS"' \
            bash /tmp/addon_smoke_boot.sh || true
    kill -9 $XPID 2>/dev/null || true
    pkill -9 -x fcitx5 2>/dev/null || true
' >/dev/null 2>&1

# v0.9.662：fsync 失败必须按「写失败」处理（不 rename、保留脏标记），且失败要跨会话可见。
# 两次启动同一个 HOME：
#   A）PINYINIME_SELFTEST_FSYNC_FAIL=1 逼 fsync 失败 → 不许出现 user.dict/user.history，
#      必须留下 .save-failed 标记；
#   B）不注入 → 启动时必须读到标记并告警，随后这次保存成功 → 标记被清、文件落地。
SMOKE_HOME3=/tmp/addon_smoke_home_fsync
SMOKE_LOG3=/tmp/addon_smoke_fsync_fail.log
SMOKE_LOG4=/tmp/addon_smoke_fsync_recover.log
run_fsync_case() { # $1=注入(1/0) $2=日志文件名
    $SUDO timeout -k 5 $((BOOT_SECS + 30)) chroot "$CHROOT" /bin/bash -c '
        ulimit -c 0 2>/dev/null || true
        export LC_ALL=C.UTF-8
        export XDG_RUNTIME_DIR=/tmp/xdg_addon_fsync
        mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
        export HOME='"$SMOKE_HOME3"'
        export PINYINIME_SELFTEST_SAVE=1
        if [ "'"$1"'" = "1" ]; then export PINYINIME_SELFTEST_FSYNC_FAIL=1; fi
        unset XDG_CONFIG_HOME
        Xvfb '"$DISP"' -screen 0 1280x1024x24 -nolisten tcp >/dev/null 2>&1 &
        XPID=$!
        sleep 2
        DISPLAY='"$DISP"' timeout -k 5 $((BOOT_SECS + 15)) dbus-run-session --             env SMOKE_LOG='"$2"' SMOKE_BOOT_SECS='"$BOOT_SECS"'                 bash /tmp/addon_smoke_boot.sh || true
        kill -9 $XPID 2>/dev/null || true
        pkill -9 -x fcitx5 2>/dev/null || true
    ' >/dev/null 2>&1
}
$SUDO rm -rf "$CHROOT$SMOKE_HOME3" 2>/dev/null || true
run_fsync_case 1 "$SMOKE_LOG3"   # A：fsync 必然失败
# A 之后必须立刻把现场取出来：接着跑的 B 会成功保存、把标记清掉、把文件写出来，
# 到最后统一断言时 A 的状态已经不在了（第一版就踩了这个坑，「没写文件/有标记」两条假红）。
$SUDO chroot "$CHROOT" /bin/bash -c '
    UD='"$SMOKE_HOME3"'/.local/share/pinyin-ime
    {
        echo "HAS_DICT=$([ -e "$UD/user.dict" ] && echo 1 || echo 0)"
        echo "HAS_HIST=$([ -e "$UD/user.history" ] && echo 1 || echo 0)"
        echo "HAS_TMP=$(ls "$UD"/*.tmp 2>/dev/null | wc -l)"
        echo "MARKER=$([ -s "$UD/.save-failed" ] && echo 1 || echo 0)"
        echo "MARKER_TEXT=$(cat "$UD/.save-failed" 2>/dev/null | tr "\t" " ")"
    } > /tmp/addon_smoke_fsync_flag
' >/dev/null 2>&1
run_fsync_case 0 "$SMOKE_LOG4"   # B：同一 HOME 再启动一次（不注入）

# v0.9.664：坏文件备份要有上限。造一个坏 user.history + 7 份历史备份（mtime 各不相同），
# 启动必须：① 把坏文件改名保留 ② 只保留最近 5 份备份（删 3 份旧的）③ 不碰别的文件。
SMOKE_HOME4=/tmp/addon_smoke_home_corrupt
SMOKE_LOG5=/tmp/addon_smoke_corrupt.log
$SUDO rm -rf "$CHROOT$SMOKE_HOME4" 2>/dev/null || true
$SUDO chroot "$CHROOT" /bin/bash -c '
    UD='"$SMOKE_HOME4"'/.local/share/pinyin-ime
    mkdir -p "$UD"
    # 坏历史：libime 的 text 历史读不成「拼音<TAB>词」这种行，必然抛异常
    printf "NOT_A_VALID_HISTORY\x01\x02garbage\n" > "$UD/user.history"
    for i in 1 2 3 4 5 6 7; do
        f="$UD/user.history.corrupt-20260101-00000$i"
        printf "old\n" > "$f"
        touch -d "2026-01-01 00:00:0$i" "$f"
    done
    # 干扰项：不同前缀的备份、本体文件，都必须原样保留
    printf "keep\n" > "$UD/other.dict.corrupt-20260101-000001"
' >/dev/null 2>&1
$SUDO timeout -k 5 $((BOOT_SECS + 30)) chroot "$CHROOT" /bin/bash -c '
    ulimit -c 0 2>/dev/null || true
    export LC_ALL=C.UTF-8
    export XDG_RUNTIME_DIR=/tmp/xdg_addon_corrupt
    mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
    export HOME='"$SMOKE_HOME4"'
    unset XDG_CONFIG_HOME
    Xvfb '"$DISP"' -screen 0 1280x1024x24 -nolisten tcp >/dev/null 2>&1 &
    XPID=$!
    sleep 2
    DISPLAY='"$DISP"' timeout -k 5 $((BOOT_SECS + 15)) dbus-run-session --         env SMOKE_LOG='"$SMOKE_LOG5"' SMOKE_BOOT_SECS='"$BOOT_SECS"'             bash /tmp/addon_smoke_boot.sh || true
    kill -9 $XPID 2>/dev/null || true
    pkill -9 -x fcitx5 2>/dev/null || true
' >/dev/null 2>&1
$SUDO chroot "$CHROOT" /bin/bash -c '
    UD='"$SMOKE_HOME4"'/.local/share/pinyin-ime
    {
        echo "BACKUPS=$(ls "$UD"/user.history.corrupt-* 2>/dev/null | wc -l)"
        echo "NEWEST_IS_NEW=$([ -e "$UD/user.history" ] && echo 0 || echo 1)"
        echo "OTHER_KEPT=$([ -e "$UD/other.dict.corrupt-20260101-000001" ] && echo 1 || echo 0)"
        echo "OLDEST_GONE=$([ -e "$UD/user.history.corrupt-20260101-000001" ] && echo 0 || echo 1)"
    } > /tmp/addon_smoke_corrupt_flag
' >/dev/null 2>&1

# 首装自我举证：配置目录是 fcitx5 自己在空 HOME 里建的（不是我们事先塞进去的）
HOME_FLAG="$($SUDO cat "$CHROOT/tmp/addon_smoke_home_flag" 2>/dev/null || echo CONFIG_CREATED=?)"
echo "ADDON SMOKE | 空 HOME 首装：$SMOKE_HOME（$HOME_FLAG，预期 1 = 配置目录由本次启动自建）"

line() { $SUDO grep -i -- "$1" "$CHROOT$LOG" 2>/dev/null | head -1; }

fail=0
# v0.9.651：落盘路径的真行为断言（原子写的核心价值是「不会留下半截文件」）
UD="$CHROOT$SMOKE_HOME/.local/share/pinyin-ime"
if $SUDO test -s "$UD/user.history" && $SUDO test -s "$UD/user.dict"; then
    echo "  ok   自检落盘真的写出了 user.history + user.dict"
    echo "       history=$($SUDO stat -c %s "$UD/user.history")B dict=$($SUDO stat -c %s "$UD/user.dict")B"
else
    echo "  FAIL 自检落盘没写出 user.history / user.dict（$UD）" >&2
    fail=1
fi
TMP_LEFT=$($SUDO sh -c "ls '$UD'/*.tmp 2>/dev/null | wc -l" || echo 0)
if [ "${TMP_LEFT:-0}" = "0" ]; then
    echo "  ok   落盘后没有 .tmp 残留（说明 rename 成功）"
else
    echo "  FAIL 落盘后残留 $TMP_LEFT 个 .tmp 文件（rename 没成功？）" >&2
    fail=1
fi

chk() {
    local pat="$1" name="$2" got
    got=$(line "$pat")
    if [ -n "$got" ]; then
        echo "  ok   $name"
        echo "       $(printf '%s' "$got" | cut -c1-160)"
    else
        echo "  FAIL $name（日志里没有 /$pat/）" >&2
        fail=1
    fi
}

echo "ADDON SMOKE | fcitx5 无头启动 ${BOOT_SECS}s（$($SUDO wc -l < "$CHROOT$LOG" 2>/dev/null || echo 0) 行日志）"
chk "loadAddon() with pinyinime" "依赖检查通过（addonmanager 尝试加载 pinyinime）"
chk "Loaded addon pinyinime" "addon dlopen 成功"
chk "pinyinime: loaded lm=" "addon 代码跑起来且解析到数据"
if [ "$SWAPPED" -eq 1 ]; then
    chk "pinyinime: DATA | lm" "数据指纹日志（当前源码必须打这行）"
else
    if [ -n "$(line 'pinyinime: DATA | lm')" ]; then
        echo "  ok   数据指纹日志（chroot 旧 addon 也有）"
    else
        echo "  --   数据指纹日志：chroot 旧 addon 无此行（非失败）"
    fi
fi
# v0.9.569：这两条把「装了但没生效」再往下压一层——
# install_selftest 只能证明 lexicon.txt / char_trigram.bin「在磁盘上」，不能证明 addon 真读了它们。
chk "bundled lexicon loaded words=" "补充词库真的被 addon 读入"
chk "char rerank model=" "字符重排模型真的被 addon 读入"
# v0.9.653：坏用户词库不许静默丢弃（真触发：启动前已预置坏文件，见上方 chroot 内的准备段）
chk "user.dict 加载失败" "坏 user.dict 被识别（不是静默 continue）"
chk "user.history 加载失败" "坏 user.history 被识别（两者各自 catch）"
chk "坏文件已保留为" "坏文件被改名保留（用户还能找回）"
chk "已清理上次异常退出留下的残留" "启动时清掉 .tmp 残留"
CORRUPT_N=$($SUDO sh -c "ls '$UD'/*.corrupt-* 2>/dev/null | wc -l" || echo 0)
if [ "${CORRUPT_N:-0}" -ge 2 ]; then
    echo "  ok   两份坏文件都留下了备份（实测 $CORRUPT_N 份）"
    echo "       $($SUDO sh -c "ls '$UD'/*.corrupt-* 2>/dev/null | tr '\n' ' '")"
    if $SUDO sh -c "grep -q 'GARBAGE-NOT-A-LIBIME-DICT' '$UD'/user.dict.corrupt-* 2>/dev/null"; then
        echo "  ok   备份内容就是原始坏文件（没被新数据覆盖）"
    else
        echo "  FAIL 备份内容对不上（不是把原文件改了名，而是另写了东西）" >&2
        fail=1
    fi
else
    echo "  FAIL 坏文件备份份数不足：$CORRUPT_N（预期 >= 2：user.dict + user.history）" >&2
    fail=1
fi

chk "SELFTEST_SAVE 落盘完成" "自检落盘走了一次（写 .tmp → rename）"
chk "ExtraDictText changed, hot reload" "改了用户可见配置真的热更新（不是静默无效）"
RELOAD_FLAG="$($SUDO cat "$CHROOT/tmp/addon_smoke_reload_flag" 2>/dev/null || echo none)"
echo "ADDON SMOKE | 重载触发情况：$(printf '%s' "$RELOAD_FLAG" | tr '\n' ' ' | cut -c1-220)"
chk "input method(s) in addon pinyinime" "输入法注册成功"

# v0.9.608：首装路径的自我举证。空 HOME 下若三条核心断言仍过，说明「配置目录不存在」
# 不再是隐性前提；这条只观测配置目录有没有被自建出来（不判死：fcitx5 可能被 timeout 杀掉
# 而来不及落盘，判死会把冒烟变成噪声源）。
case "$HOME_FLAG" in
    *1) echo "  ok   空 HOME 首装：~/.config/fcitx5 由本次启动自建" ;;
    *)  echo "  --   空 HOME 首装：未见配置落盘（$HOME_FLAG），不判死" ;;
esac

# v0.9.654：不可写目录用例的断言（第二个 chroot 启动，见上方准备段）
line2() { $SUDO grep -i -- "$1" "$CHROOT$SMOKE_LOG2" 2>/dev/null | head -1; }
echo "ADDON SMOKE | 不可写 UserDataDir 用例：$SMOKE_HOME2（$($SUDO wc -l < "$CHROOT$SMOKE_LOG2" 2>/dev/null || echo 0) 行日志）"
if [ -n "$(line2 '用户数据目录不可用')" ]; then
    echo "  ok   启动时就说清「用户数据目录不可用」"
    echo "       $(line2 '用户数据目录不可用' | cut -c1-170)"
else
    echo "  FAIL 启动时没有告警「用户数据目录不可用」（用户会以为一切正常）" >&2
    fail=1
fi
if [ -n "$(line2 '本次学习数据暂未保存')" ]; then
    echo "  ok   落盘失败时明确告警并说明会自动重试"
    echo "       $(line2 '本次学习数据暂未保存' | cut -c1-170)"
else
    echo "  FAIL 落盘失败没有任何告警（这批学习数据被悄悄放弃）" >&2
    fail=1
fi
if $SUDO test ! -e "$CHROOT$SMOKE_HOME2/notadir/user.dict"; then
    echo "  ok   确实没写出 user.dict（失败是真的，不是假告警）"
else
    echo "  FAIL 不可写路径下居然写出了 user.dict（用例没造对）" >&2
    fail=1
fi

# v0.9.662：fsync 失败 / 跨会话失败标记
line3() { $SUDO grep -i -- "$1" "$CHROOT$SMOKE_LOG3" 2>/dev/null | head -1; }
line4() { $SUDO grep -i -- "$1" "$CHROOT$SMOKE_LOG4" 2>/dev/null | head -1; }
UD3="$CHROOT$SMOKE_HOME3/.local/share/pinyin-ime"
echo "ADDON SMOKE | fsync 失败用例：$SMOKE_HOME3（A $($SUDO wc -l < "$CHROOT$SMOKE_LOG3" 2>/dev/null || echo 0) 行 / B $($SUDO wc -l < "$CHROOT$SMOKE_LOG4" 2>/dev/null || echo 0) 行日志）"
if [ -n "$(line3 'fsync 失败')" ]; then
    echo "  ok   fsync 失败被明确告警（不是静默 rename）"
    echo "       $(line3 'fsync 失败' | cut -c1-170)"
else
    echo "  FAIL 注入 fsync 失败后日志里没有告警（fsync 返回值被忽略）" >&2
    fail=1
fi
FLAG3="$($SUDO cat "$CHROOT/tmp/addon_smoke_fsync_flag" 2>/dev/null || echo "HAS_DICT=?")"
flag3() { printf '%s\n' "$FLAG3" | sed -n "s/^$1=//p" | head -1; }
if [ "$(flag3 HAS_DICT)" = "0" ] && [ "$(flag3 HAS_HIST)" = "0" ]; then
    echo "  ok   fsync 失败时没有 rename（旧文件/无文件状态保留，不会留半截或空文件）"
else
    echo "  FAIL fsync 失败居然还是把文件换上去了（HAS_DICT=$(flag3 HAS_DICT) HAS_HIST=$(flag3 HAS_HIST)）" >&2
    fail=1
fi
if [ "$(flag3 HAS_TMP)" = "0" ]; then
    echo "  ok   fsync 失败的 .tmp 被清掉（不占盘、不留残骸）"
else
    echo "  FAIL fsync 失败留下了 $(flag3 HAS_TMP) 个 .tmp" >&2
    fail=1
fi
if [ "$(flag3 MARKER)" = "1" ]; then
    echo "  ok   失败标记 .save-failed 已落盘（内容：$(flag3 MARKER_TEXT | cut -c1-90)）"
else
    echo "  FAIL 失败标记 .save-failed 没写出来（跨会话提示会失效）" >&2
    fail=1
fi
if [ -n "$(line4 '上次运行有学习数据没保存成功')" ]; then
    echo "  ok   下次启动读到上次的失败标记并告警（跨会话可见）"
    echo "       $(line4 '上次运行有学习数据没保存成功' | cut -c1-170)"
else
    echo "  FAIL 重启后没有提示上次保存失败（用户以为词都在）" >&2
    fail=1
fi
if $SUDO test -s "$UD3/user.dict" && $SUDO test -s "$UD3/user.history"; then
    echo "  ok   恢复后这次保存真的写出了两个文件"
else
    echo "  FAIL 不注入时保存仍然失败（fsync 恢复路径有问题）" >&2
    fail=1
fi
if $SUDO test ! -e "$UD3/.save-failed"; then
    echo "  ok   成功保存后失败标记被清掉"
else
    echo "  FAIL 成功保存后 .save-failed 还在（下次启动会误报）" >&2
    fail=1
fi

# v0.9.664：坏文件备份上限
line5() { $SUDO grep -i -- "$1" "$CHROOT$SMOKE_LOG5" 2>/dev/null | head -1; }
echo "ADDON SMOKE | 坏文件备份上限用例：$SMOKE_HOME4（$($SUDO wc -l < "$CHROOT$SMOKE_LOG5" 2>/dev/null || echo 0) 行日志）"
FLAG5="$($SUDO cat "$CHROOT/tmp/addon_smoke_corrupt_flag" 2>/dev/null || echo "BACKUPS=?")"
flag5() { printf '%s\n' "$FLAG5" | sed -n "s/^$1=//p" | head -1; }
if [ -n "$(line5 '坏文件已保留为')" ]; then
    echo "  ok   坏的 user.history 被改名保留（不是静默丢掉）"
    echo "       $(line5 '坏文件已保留为' | cut -c1-170)"
else
    echo "  FAIL 坏 user.history 没被隔离（下次启动还会失败）" >&2
    fail=1
fi
if [ -n "$(line5 '旧坏文件备份已清理')" ]; then
    echo "  ok   超出上限的旧备份被清理（$(line5 '旧坏文件备份已清理' | cut -c1-120)）"
else
    echo "  FAIL 日志里没有备份清理记录（备份仍在无限攒）" >&2
    fail=1
fi
if [ "$(flag5 BACKUPS)" = "5" ]; then
    echo "  ok   备份只剩 5 份（含本次新增）"
else
    echo "  FAIL 备份份数为 $(flag5 BACKUPS)（预期 5）" >&2
    fail=1
fi
if [ "$(flag5 OLDEST_GONE)" = "1" ]; then
    echo "  ok   最旧的一份已删（删的是旧的，不是新的）"
else
    echo "  FAIL 最旧的一份还在（可能删错了方向）" >&2
    fail=1
fi
if [ "$(flag5 OTHER_KEPT)" = "1" ]; then
    echo "  ok   别的前缀备份没被误删"
else
    echo "  FAIL 误删了 other.dict 的备份（修剪范围过宽）" >&2
    fail=1
fi

# 数值合理性：词表规模为 0 说明读到的是空文件/坏文件（文件存在但内容无效，静态检查看不见）
lex_line=$(line "bundled lexicon loaded words=")
if [ -n "$lex_line" ]; then
    lex_words=$(printf '%s' "$lex_line" | sed -n 's/.*words=\([0-9]*\).*/\1/p')
    if [ -z "$lex_words" ] || [ "$lex_words" -lt 1 ]; then
        echo "  FAIL 补充词库词数非法：${lex_words:-空}" >&2
        fail=1
    else
        echo "  ok   补充词库词数=$lex_words（>=1）"
    fi
fi
rer_line=$(line "char rerank model=")
if [ -n "$rer_line" ]; then
    rer_vocab=$(printf '%s' "$rer_line" | sed -n 's/.*vocab=\([0-9]*\).*/\1/p')
    if [ -z "$rer_vocab" ] || [ "$rer_vocab" -lt 1000 ]; then
        echo "  FAIL 字符重排词表过小：${rer_vocab:-空}（期望 >=1000）" >&2
        fail=1
    else
        echo "  ok   字符重排词表=$rer_vocab（>=1000）"
    fi
fi

# 启动预热耗时只做实打实的观测（不做阈值判定：container 抖动大，判定会变噪声）
warm_line=$(line "startup warmup type(z)")
if [ -n "$warm_line" ]; then
    echo "  info $(printf '%s' "$warm_line" | sed -n 's/.*startup warmup \(.*\)$/启动预热 \1/p')"
fi

# 清理：残留进程会污染下次冒烟
$SUDO chroot "$CHROOT" pkill -9 -x fcitx5 >/dev/null 2>&1 || true
$SUDO chroot "$CHROOT" pkill -9 -x Xvfb >/dev/null 2>&1 || true
$SUDO rm -rf "$CHROOT/tmp/xdg_addon_smoke" 2>/dev/null || true
restore_addon

if [ "$fail" -ne 0 ]; then
    echo "ADDON SMOKE | 未通过，完整日志：$CHROOT$LOG" >&2
    exit 3
fi
echo "ADDON SMOKE | OK（fcitx5 真加载了 pinyinime addon）"
exit 0
