#!/usr/bin/env bash
# packaging/deb_build_smoke.sh —— 真编 .deb 并核对包内容（v0.9.571）
#
# 为什么单独成脚本：deb 构建 3-5 分钟，不适合放进默认 12 步 preflight；
# 但它能发现静态检查完全看不见的问题（本仓库已因此挖出 6 个真 bug）：
#   - debian/compat 内容写成了 rules 开头            （dh: compat must contain a positive number）
#   - control 缺 debhelper 依赖                      （干净环境直接失败）
#   - dh_auto_install 调上游 make install            （install.sh 只接受子命令，且绕过 DESTDIR）
#   - CMake 生成器冲突（Ninja vs Unix Makefiles）
#   - addon 用 --prefix 装不进包（绝对路径，实测写进构建机 /usr）
#   - pinyin-ime-cli 是空包 + 测试二进制被打进主包   （缺 .install 白名单）
#
# 用法：
#   bash packaging/deb_build_smoke.sh              # 只构建 + 核对包内容
#   bash packaging/deb_build_smoke.sh --install    # 额外在 chroot 内真装，并跑 --check-install + addon 冒烟
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、WORK（chroot 内构建目录，默认 /tmp/debbuild/src）
# 退出码：0 通过；2 环境缺失（chroot / debhelper / rsync）；3 构建或断言失败。
set -uo pipefail
# v0.9.619：deb 冒烟在 /tmp 用不少固定文件名，且本机 root 缺 CAP_DAC_OVERRIDE（改身份跑就写不进去）。
# 先把属主交还给当前身份，免得断言因为 Permission denied 假红。
[ -x "$(dirname "$0")/../scripts/fix_tmp_collisions.sh" ] && bash "$(dirname "$0")/../scripts/fix_tmp_collisions.sh" >&2 || true

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT=${CHROOT:-/home/user/chroots/noble24}
WORK=${WORK:-/tmp/debbuild/src}
OUT=${OUT:-/tmp/debbuild}
DO_INSTALL=0
SKIP_LIFE=${SKIP_LIFE:-0}   # --no-lifecycle：只构建/装，不跑生命周期（给 all_smoke 串联两段用）
DO_PERF=${DO_PERF:-0}       # --perf：装完就用这份包装出来的 addon 跑 20 条真实输入
# v0.9.602：`REUSE=1 bash ...` 此前**无效**——这里无条件赋 0，把环境变量覆盖掉了，
# 于是「只想重跑核对」的人等了满额的构建时间还以为脚本慢。改成从环境继承。
REUSE=${REUSE:-0}
CLEAN=0
for a in "$@"; do
    case "$a" in
        --install) DO_INSTALL=1 ;;
        --reuse)   REUSE=1 ;;   # 复用 $OUT 里已构建的 deb，只重跑核对（调试断言本身时用）
        --clean)   CLEAN=1; DO_INSTALL=1 ;;  # 先 purge 已装包，验证「全新机器首次安装」
        --no-lifecycle) SKIP_LIFE=1 ;;       # 由调用方串联，避免同一份包跑两遍生命周期
        --perf)    DO_PERF=1; DO_INSTALL=1 ;; # 装完顺手跑 20 条真实输入（见 deb_perf_smoke.sh）
    esac
done

SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n"; fi

# v0.9.603：宿主侧日志必须放**本次运行自己新建**的目录里。
# 踩过的坑：原先固定写 /tmp/deb_smoke_addon.log，本机 /tmp 带 sticky + fs.protected_regular，
# root 无法覆盖「别的用户建的同名文件」，于是首次安装那一遍在「装完 addon 冒烟」处直接
# `Permission denied` 判红——看起来像 addon 坏了，其实是日志路径撞了。用 mktemp 后每次都是自己的文件。
RUNDIR=${RUNDIR:-$(mktemp -d "${TMPDIR:-/tmp}/debsmoke.XXXXXX")}
RUNID=$(basename "$RUNDIR")
ADDON_LOG="$RUNDIR/addon.log"
INSTALL_LOG="/tmp/debsmoke-$RUNID/install.log"   # chroot 内的路径（与宿主 /tmp 不是同一个）

# v0.9.602：整体与阶段计时（详见下面各 _sec 打点）
_T0=$SECONDS
_el() { echo "$((SECONDS - _T0))s"; }

[ -d "$CHROOT" ] || { echo "DEB SMOKE | 缺 chroot $CHROOT" >&2; exit 2; }
command -v rsync >/dev/null 2>&1 || { echo "DEB SMOKE | 宿主缺 rsync" >&2; exit 2; }
for b in dpkg-buildpackage dh; do
    $SUDO chroot "$CHROOT" which "$b" >/dev/null 2>&1 || {
        echo "DEB SMOKE | chroot 内无 $b（apt-get update && apt-get install -y debhelper）" >&2
        exit 2
    }
done

VER=$(tr -d '[:space:]' < "$ROOT/VERSION")
ARCH=$($SUDO chroot "$CHROOT" dpkg --print-architecture)
echo "DEB SMOKE | 版本 $VER | chroot $CHROOT | 架构 $ARCH"

if [ "$REUSE" -eq 0 ]; then
# 1) 同步源码（不含 .git 与构建缓存），debian/ 以 symlink 指向 packaging/debian
$SUDO rm -rf "$CHROOT$WORK" "$CHROOT$OUT"
$SUDO mkdir -p "$CHROOT$WORK" "$CHROOT$OUT"
# v0.9.758：必须排除 release/ 与 dist/。历史安装包累计 5.2G，不排除时每次构建前
# 都要白拷 5G+ 进 chroot（实测 rsync 卡 3 分钟以上，用户感知为「构建很慢」）。
$SUDO rsync -a --exclude='.git' --exclude='cpp/build' --exclude='fcitx5-addon/build' \
    --exclude='release' --exclude='dist' --exclude='*.deb' --exclude='*.rpm' --exclude='*.tar.gz' \
    "$ROOT/" "$CHROOT$WORK/"
$SUDO bash -c "cd '$CHROOT$WORK' && ln -sfn packaging/debian debian && chmod +x debian/rules"

# 2) 构建
echo "DEB SMOKE | 构建中（首次约 3-5 分钟）…"
# v0.9.604：构建缓存。构建段（~380s）是本通道最大头，chroot 只有 2 核改不动并行度，
# 只能靠 ccache 复用编译产物。缓存目录放在 chroot 里**不被 rm -rf** 的位置，
# 跨轮存活；没装 ccache 时 rules 里不带 launcher，行为回到原点。
CCACHE_DIR_CH=${CCACHE_DIR_CH:-/tmp/ccache-debsmoke}
#   CCACHE_LOGFILE=/tmp/cc.log —— 可选，透传给 chroot 里的 ccache，排查「为什么没命中」时用。
# v0.9.606：命中率要报**本次增量**，不能报 ccache 的累计值。
# 之前直接 `ccache -s`，看到的是缓存自建立起的总账：一次冷启动留下的 66 个 miss 会永远挂在那里，
# 于是「同版本重跑仍是 66 miss」被误读成「每轮都有 66 个单元必然 miss」，白查了一轮。
# 用 `ccache --print-stats` 的机器可读键，别去 grep 人类可读输出——
# 这里踩过：grep 'Hits' 会命中 `Hits` 行里的两个不同数字段，算出「每轮 15 命中 / 15 未命中」的假信号，
# 而 ccache 自己的 LOGFILE 显示同一轮是 60 次调用、0 miss。
_cc_sum() { [ "$1" = hits ] && keys='direct_cache_hit|preprocessed_cache_hit' || keys='cache_miss'
    $SUDO chroot "$CHROOT" bash -lc "CCACHE_DIR=$CCACHE_DIR_CH ccache --print-stats 2>/dev/null" \
        | awk -F'\t' -v pat="$keys" '$1 ~ "^("pat")$" {s+=$2} END {print s+0}'; }
CC_H0=$(_cc_sum hits); CC_M0=$(_cc_sum miss)
CC_DH=0; CC_DM=0
$SUDO chroot "$CHROOT" bash -lc "command -v ccache >/dev/null 2>&1 && mkdir -p $CCACHE_DIR_CH" || true
$SUDO timeout 1800 chroot "$CHROOT" bash -lc \
    "cd $WORK && CCACHE_DIR=$CCACHE_DIR_CH CCACHE_MAXSIZE=2G CCACHE_COMPILERCHECK=content \
     ${CCACHE_LOGFILE:+CCACHE_LOGFILE=$CCACHE_LOGFILE} \
     DEB_BUILD_OPTIONS=nocheck dpkg-buildpackage -b -us -uc -d > /tmp/deb_smoke_build.log 2>&1"
BUILD_RC=$?
if [ "$BUILD_RC" -ne 0 ]; then
    echo "DEB SMOKE | 构建失败（rc=$BUILD_RC），末尾日志：" >&2
    $SUDO tail -15 "$CHROOT/tmp/deb_smoke_build.log" >&2
    exit 3
fi

fi

_S_BUILD=$((SECONDS - _T0))
echo "DEB SMOKE | 构建耗时 ${_S_BUILD}s（REUSE=$REUSE；复用已有产物时为 0–1 秒）"
if [ "$REUSE" -eq 0 ] && $SUDO chroot "$CHROOT" test -d "$CCACHE_DIR_CH"; then
    # 本次增量：命中/未命中各几个，再给累计（便于判断缓存是不是真的在长）
    CC_H1=$(_cc_sum hits); CC_M1=$(_cc_sum miss)
    CC_DH=$((CC_H1-CC_H0)); CC_DM=$((CC_M1-CC_M0))
    echo "DEB SMOKE | ccache 本次：命中 $CC_DH / 未命中 $CC_DM（累计 命中 ${CC_H1:-?} / 未命中 ${CC_M1:-?}）"
fi

MAIN_DEB="$CHROOT$OUT/pinyin-ime_${VER}-1_${ARCH}.deb"
CLI_DEB="$CHROOT$OUT/pinyin-ime-cli_${VER}-1_${ARCH}.deb"
for d in "$MAIN_DEB" "$CLI_DEB"; do
    [ -f "$d" ] || { echo "DEB SMOKE | 缺产物 $d" >&2; exit 3; }
done

# v0.9.602：阶段计时。以前 all_smoke 只看到 deb 通道一个总数（~490s），
# 「构建慢还是生命周期慢」没有信号，只能靠猜（我猜错过一次）。
_t_stage=$SECONDS
_sec() { echo "$((SECONDS - _t_stage))s"; }
# v0.9.607：没跑的阶段一律记 `skip`，不要留 0 或上一次的值——
# 0 在趋势表里会变成「这个阶段瞬时完成」，读表的人会以为它跑了且很快。
_S_BUILD=${_S_BUILD:-skip}; _S_LIST=skip; _S_INSTALL=skip; _S_LIFE=skip

fail=0
$SUDO chroot "$CHROOT" dpkg-deb -c "${MAIN_DEB#$CHROOT}" > "$CHROOT/tmp/deb_main.list" 2>/dev/null
$SUDO chroot "$CHROOT" dpkg-deb -c "${CLI_DEB#$CHROOT}"  > "$CHROOT/tmp/deb_cli.list" 2>/dev/null
$SUDO cp "$CHROOT/tmp/deb_main.list" /tmp/deb_main.list 2>/dev/null
$SUDO cp "$CHROOT/tmp/deb_cli.list"  /tmp/deb_cli.list  2>/dev/null
want_main=(
    "usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so"
    "usr/share/fcitx5/addon/pinyinime.conf"
    "usr/share/fcitx5/inputmethod/pinyinime.inputmethod"
    "usr/share/pinyin-ime/lexicon.txt"
    "usr/share/pinyin-ime/char_trigram.bin"
    # v0.9.577：与 B 通道对齐的四项（此前 A 通道缺，同版本两条通道效果不同）
    "usr/share/fcitx5/conf/pinyinime.conf"
    "usr/share/pinyin-ime/classicui.conf"
    "usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc"
    "usr/share/doc/pinyin-ime/LICENSE"
)
for f in "${want_main[@]}"; do
    if grep -qF "./$f" /tmp/deb_main.list; then
        echo "  ok   主包含 $f"
    else
        echo "  FAIL 主包缺 $f" >&2
        fail=1
    fi
done
if grep -qF "./usr/bin/pinyin_ime_cli" /tmp/deb_cli.list; then
    echo "  ok   cli 包含 usr/bin/pinyin_ime_cli"
else
    echo "  FAIL cli 包缺 usr/bin/pinyin_ime_cli（空包）" >&2
    fail=1
fi
# 测试/基准二进制不应进发行包
for bad in quick_input_test libime_bench cloud_pinyin_test pinyin_corrector_test; do
    if grep -qE "usr/bin/$bad\$" /tmp/deb_main.list; then
        echo "  FAIL 主包混入开发期二进制 $bad" >&2
        fail=1
    fi
done
[ "$fail" -eq 0 ] && echo "  ok   主包不含开发期测试二进制"

# addon 版本号必须与 VERSION 一致（0.9.571 前 conf 一直停在 0.9.332）
$SUDO chroot "$CHROOT" bash -lc "rm -rf /tmp/debsmoke_x && mkdir -p /tmp/debsmoke_x && \
    dpkg -x ${MAIN_DEB#$CHROOT} /tmp/debsmoke_x" >/dev/null 2>&1
CONF_VER=$($SUDO grep -m1 '^Version=' "$CHROOT/tmp/debsmoke_x/usr/share/fcitx5/addon/pinyinime.conf" 2>/dev/null | cut -d= -f2)
if [ "$CONF_VER" = "$VER" ]; then
    echo "  ok   addon conf 版本 $CONF_VER 与 VERSION 一致"
else
    echo "  FAIL addon conf 版本 '${CONF_VER:-空}' != VERSION $VER" >&2
    fail=1
fi
# 控制脚本必须进包：postinst 负责装完立刻 fc-cache -f，
# 否则随包字体在 fontconfig 缓存刷新前被静默回退（v0.9.578）
$SUDO chroot "$CHROOT" bash -lc "rm -rf /tmp/debsmoke_ctrl && mkdir -p /tmp/debsmoke_ctrl && \
    dpkg-deb -e ${MAIN_DEB#$CHROOT} /tmp/debsmoke_ctrl" >/dev/null 2>&1
for ctrl in postinst postrm; do
    if $SUDO test -f "$CHROOT/tmp/debsmoke_ctrl/$ctrl"; then
        if $SUDO grep -q "fc-cache -f" "$CHROOT/tmp/debsmoke_ctrl/$ctrl" 2>/dev/null; then
            echo "  ok   控制脚本 $ctrl 含 fc-cache -f"
        else
            echo "  FAIL 控制脚本 $ctrl 缺 fc-cache -f" >&2
            fail=1
        fi
    else
        echo "  FAIL 主包缺控制脚本 $ctrl" >&2
        fail=1
    fi
done

# 依赖必须可解析（缺库会在用户机器上表现为「装完不能跑」）
MISSING=$($SUDO chroot "$CHROOT" ldd /tmp/debsmoke_x/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so 2>/dev/null | grep -c "not found")
if [ "${MISSING:-1}" -eq 0 ]; then
    echo "  ok   addon 依赖全部可解析"
else
    echo "  FAIL addon 有 $MISSING 个依赖未满足" >&2
    fail=1
fi

if [ "$DO_INSTALL" -eq 0 ]; then
    # v0.9.603：以前这种情况什么都不打，汇总里只看到「清单核对 Xs」跳到生命周期，
    # 容易误以为 dpkg -i / addon 冒烟都跑过且很快。明确写出来。
    echo "DEB SMOKE | 未加 --install：跳过 dpkg -i 自检与 addon 冒烟（生命周期脚本内部会自己装包）"
fi
if [ "$DO_INSTALL" -eq 1 ]; then
    _S_LIST=$((SECONDS - _t_stage))
    echo "DEB SMOKE | 产物清单核对耗时 ${_S_LIST}s"; _t_stage=$SECONDS
    if [ "$CLEAN" -eq 1 ]; then
        # 全新机器场景：先彻底卸掉已装包（含残留文件），否则永远在验「升级」而不是「首装」
        echo "DEB SMOKE | --clean：先 purge 已装的 pinyin-ime / pinyin-ime-cli…"
        $SUDO chroot "$CHROOT" bash -lc \
            "dpkg --purge --force-all pinyin-ime-cli pinyin-ime >/dev/null 2>&1; \
             rm -rf /usr/share/pinyin-ime /usr/lib/*/fcitx5/libpinyinime.so \
                    /usr/share/fcitx5/addon/pinyinime.conf \
                    /usr/share/fcitx5/inputmethod/pinyinime.inputmethod; true"
        if $SUDO chroot "$CHROOT" dpkg -l pinyin-ime 2>/dev/null | grep -q '^ii'; then
            echo "  FAIL purge 后 pinyin-ime 仍是 installed" >&2; fail=1
        else
            echo "  ok   已清空（验证的是首次安装而非升级）"
        fi
    fi
    echo "DEB SMOKE | 在 chroot 内真装…"
    # v0.9.574：必须带 --auto-deconfigure。若机器上装的是旧主包（如 build_packages.sh 产出的
    # 单包 pinyin-ime 0.9.573），cli 包的 `Breaks: pinyin-ime (<< <VERSION>)` 会命中它，
    # 裸 dpkg -i 报 `deconfiguration is not permitted`。apt 会自动做这一步，裸 dpkg 需要显式给。
    $SUDO chroot "$CHROOT" bash -lc \
        "mkdir -p /tmp/debsmoke-$RUNID && dpkg -i --auto-deconfigure ${CLI_DEB#$CHROOT} ${MAIN_DEB#$CHROOT} > $INSTALL_LOG 2>&1"
    if [ $? -ne 0 ]; then
        echo "  FAIL dpkg -i 失败：" >&2
        $SUDO tail -8 "$CHROOT$INSTALL_LOG" >&2
        fail=1
    else
        echo "  ok   dpkg -i 成功（含 pinyin-ime-cli 接管 /usr/bin/pinyin_ime_cli）"
        # v0.9.618：解码数据必须随依赖装上。0.9.617 及以前的 deb 漏了 libime-data，
        # 装完「能加载、候选永远为空」而这里只断言 DOCTOR RESULT ok —— 数据缺失在 chroot 里
        # 恰好因为手工装过 libime-data 而被掩盖。现在两条都断言：包声明的 Depends 与装后实际状态。
        DEP_LINE=$($SUDO chroot "$CHROOT" dpkg -s pinyin-ime 2>/dev/null | grep '^Depends:' | head -1)
        case "$DEP_LINE" in
            *libime-data*) echo "  ok   包声明的依赖含 libime-data" ;;
            *) echo "  FAIL 包声明的依赖缺 libime-data（装完会候选为空）：${DEP_LINE:-无 Depends 行}" >&2; fail=1 ;;
        esac
        RES=$($SUDO chroot "$CHROOT" /usr/bin/pinyin_ime_cli --check-install 2>&1 | grep '^DOCTOR | RESULT' | tail -1)
        case "$RES" in
            *"RESULT ok"*) echo "  ok   装完 --check-install: $RES" ;;
            *) echo "  FAIL 装完自检未 ok: ${RES:-无输出}" >&2; fail=1 ;;
        esac
        # 负对照：把解码数据目录指到一个空目录，postinst 必须「提示 + 仍然返回 0」。
        # 这条保护的是「缺数据时用户能看懂怎么修」，而不是让安装失败。
        $SUDO chroot "$CHROOT" mkdir -p /tmp/pinyin-ime-empty-data >/dev/null 2>&1 || true
        HINT_OUT=$($SUDO chroot "$CHROOT" env PINYIN_IME_LIBIME_DATA_DIR=/tmp/pinyin-ime-empty-data \
            sh /var/lib/dpkg/info/pinyin-ime.postinst configure 2>&1); HINT_RC=$?
        if [ "$HINT_RC" -eq 0 ] && printf '%s' "$HINT_OUT" | grep -q 'libime-data'; then
            echo "  ok   缺解码数据时 postinst 给提示且不失败（负对照）"
        else
            echo "  FAIL 缺解码数据时 postinst 未按预期提示/返回非 0（rc=$HINT_RC）：$HINT_OUT" >&2
            fail=1
        fi
        if bash "$ROOT/scripts/addon_runtime_smoke.sh" >"$ADDON_LOG" 2>&1; then
            echo "  ok   装完 addon 冒烟通过（fcitx5 真加载）"
        else
            echo "  FAIL 装完 addon 冒烟失败，见 $ADDON_LOG" >&2
            fail=1
        fi
    fi
fi

# 性能：用刚装好的这份包跑 20 条真实输入。放在这里而不是另起一次装包，是为了
# 让「被测的 .so」与「这一轮构建的 deb」严格同一份（deb_perf_smoke.sh 会断言 addon_path 在 /usr/lib 下）。
if [ "$fail" -eq 0 ] && [ "$DO_PERF" -eq 1 ]; then
    _t_perf=$SECONDS
    echo "DEB SMOKE | 用已装包跑 20 条真实输入（性能门同源证据）…"
    if CHROOT="$CHROOT" bash "$ROOT/packaging/deb_perf_smoke.sh" --skip-install --no-uninstall; then
        echo "DEB SMOKE | 性能回归耗时 $((SECONDS - _t_perf))s"
    else
        echo "  FAIL 装出来的 addon 性能回归失败（探针未注入或指标超限）" >&2
        fail=1
    fi
fi

if [ "$fail" -ne 0 ]; then
    echo "DEB SMOKE | FAIL（产物在 $CHROOT$OUT）" >&2
    exit 3
fi
# v0.9.580：装完之后紧接着验「升级不丢配置 / 卸载不留垃圾 / 字体真被 fontconfig 认识」。
# 这三件事 deb_build_smoke 本身不覆盖，以前只有人手工跑 lifecycle 脚本；
# 挂在这里 = 每次装包都顺带验一遍（--quick 跳过双通道集合对比，避免再编一次 addon）。
if [ "$SKIP_LIFE" -eq 1 ]; then
    # 给 all_smoke 用：它会先「只构建」，再用 --reuse --clean --perf 跑一遍
    # 「全新安装 + 性能」，生命周期只在那一段跑一次。以前两段各跑一遍，白烧 ~100s。
    echo "DEB SMOKE | --no-lifecycle：跳过生命周期（由调用方串联）"
elif [ -x packaging/deb_lifecycle_smoke.sh ]; then
    # v0.9.607：这行以前不管有没有 --install 都打印，于是「未加 --install」时会写「安装…耗时 3s」，
    # 而实际上一秒都没装在包上（装包是下面的 lifecycle 脚本自己做的）。跑没跑要如实说。
    if [ "$DO_INSTALL" -eq 1 ]; then
        _S_INSTALL=$((SECONDS - _t_stage))
        echo "DEB SMOKE | 安装+自检+addon 冒烟耗时 ${_S_INSTALL}s（addon 日志 $ADDON_LOG）"
    fi
    _t_stage=$SECONDS
    echo "DEB SMOKE | 接着跑安装生命周期（--quick）…"
    if ! CHROOT="$CHROOT" OUT="$OUT" bash packaging/deb_lifecycle_smoke.sh --quick; then
        echo "DEB SMOKE | 生命周期检查失败（见上面的 LIFECYCLE 输出）" >&2
        exit 4
    fi
fi

_S_LIFE=$((SECONDS - _t_stage))
echo "DEB SMOKE | 生命周期耗时 ${_S_LIFE}s"
# v0.9.607：机器可读的一行，供 all_smoke 落盘到 bench/perf/all_smoke.tsv。
# 人类可读那几行会随文案改，解析它们的历史趋势表迟早会因为措辞调整而断掉。
echo "DEB SMOKE | STAGE build=$_S_BUILD list=$_S_LIST install=$_S_INSTALL lifecycle=$_S_LIFE hits=${CC_DH:-0} miss=${CC_DM:-0}"
echo "DEB SMOKE | OK（$MAIN_DEB / $CLI_DEB）"
exit 0
