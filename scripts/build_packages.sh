#!/bin/bash
# build_packages.sh — 构建 pinyin-ime 的 .rpm / .deb 安装包
#
# 用法:
#   bash scripts/build_packages.sh          # 构建 rpm + deb 并校验
#   bash scripts/build_packages.sh rpm      # 只构建 rpm
#   bash scripts/build_packages.sh deb      # 只构建 deb
#   bash scripts/build_packages.sh runtime  # 只构建便携运行时 tar.gz（安装到 /usr 的目录树）
#   bash scripts/build_packages.sh all      # rpm + deb + runtime（默认）
#   ARCH_RPM=x86_64 ARCH_DEB=amd64 FCITX5_LIBDIR=/usr/lib/x86_64-linux-gnu/fcitx5 bash scripts/build_packages.sh
#                                           # 覆盖架构/安装目录（默认按 uname -m 自动判断）
#
# 产物（dist/ 目录，不入库）:
#   pinyin-ime-<version>-1.aarch64.rpm
#   pinyin-ime_<version>_arm64.deb
#
# 打包内容（rpm/deb）:
#   /usr/bin/pinyin_ime_cli                  CLI 测试工具
#   /usr/lib64/fcitx5/libpinyinime.so        fcitx5 addon（deb 布局为 /usr/lib/aarch64-linux-gnu/fcitx5/）
#   /usr/share/fcitx5/addon/pinyinime.conf   addon 描述（版本与 VERSION 同步）
#   /usr/share/fcitx5/conf/pinyinime.conf    用户配置模板
#   /usr/share/pinyin-ime/char_trigram.bin  字符 trigram 重排模型（3.4MB）
#   /usr/share/pinyin-ime/lexicon.txt        小型补充词典（addon 启动时逐条合并）
#   /usr/share/doc/pinyin-ime/README.md      说明文档
#
# 说明:
#   - v0.9.190 起 rpm/deb **不再自带** zh_CN.lm/sc.dict（改由 Depends/Requires
#     libime-data 提供）：自带副本会与发行版 libime-data 撞 /usr/share/libime/sc.dict，
#     正常 dpkg -i 直接被拒。体积从 22.7MB 降到约 1.4MB，且数据版本与系统一致。
#   - runtime 包仍保持自包含（BUILD-INFO 的 data 字段标注），用于没有 libime-data
#     的容器/云桌面；需要强制自包含 rpm/deb 时设 BUNDLE_DATA=1。
#   - 沙箱适配：/usr 只读无法安装 rpm-build 时，自动使用 $NB/rpmtools 下解出的
#     rpmbuild + rpm 脚本资源（scripts/setup_rpmtools.sh 准备）。
#   - deb 由 scripts/make_deb.py（纯 Python）组装；沙箱无 dpkg 也可构建/自检。
set -euo pipefail

MODE="${1:-all}"
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"

NB="${NB:-/workspace/native-build}"
VERSION=$(cat VERSION)
# v0.9.241：可复现构建。默认固定 epoch，所有 stage 文件、RPM tar、RPM 头
# 和 deb ar/gzip 头都用同一时间，保证同一输入打两次逐字节一致。
# 需要临时做“非固定时间”的对照包时可显式 SOURCE_DATE_EPOCH=0。
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1700000000}"
case "$SOURCE_DATE_EPOCH" in
    ''|*[!0-9]*) echo "!! SOURCE_DATE_EPOCH 必须是整数秒: $SOURCE_DATE_EPOCH"; exit 2 ;;
esac
export SOURCE_DATE_EPOCH
# v0.9.187：架构自适应。以前写死 aarch64/arm64，导致 x86_64 机器上打出来的包名
# 与 addon 安装目录全错（deb 会把 .so 放进 aarch64-linux-gnu，fcitx5 根本找不到）。
# 需要交叉打包时用环境变量覆盖：ARCH_RPM=... ARCH_DEB=... FCITX5_LIBDIR=...
case "$(uname -m)" in
    x86_64|amd64)  DEFAULT_RPM_ARCH=x86_64; DEFAULT_DEB_ARCH=amd64; DEFAULT_FCITX5_LIBDIR=/usr/lib/x86_64-linux-gnu/fcitx5 ;;
    aarch64|arm64) DEFAULT_RPM_ARCH=aarch64; DEFAULT_DEB_ARCH=arm64; DEFAULT_FCITX5_LIBDIR=/usr/lib/aarch64-linux-gnu/fcitx5 ;;
    *)             DEFAULT_RPM_ARCH=$(uname -m); DEFAULT_DEB_ARCH=$(uname -m); DEFAULT_FCITX5_LIBDIR="/usr/lib/$(uname -m)-linux-gnu/fcitx5" ;;
esac
ARCH_RPM="${ARCH_RPM:-$DEFAULT_RPM_ARCH}"
ARCH_DEB="${ARCH_DEB:-$DEFAULT_DEB_ARCH}"
FCITX5_LIBDIR="${FCITX5_LIBDIR:-$DEFAULT_FCITX5_LIBDIR}"
RELEASE=1
DIST="$PROJECT_ROOT/dist"
WORK="$PROJECT_ROOT/build/packages"

log(){ echo -e "\033[36m[package]\033[0m $*"; }

# v0.9.187：构建产物与数据文件路径都可覆盖，支持 out-of-tree 构建（如 chroot /tmp/build）。
ADDON_SO="${ADDON_SO:-fcitx5-addon/build/libpinyinime.so}"
ADDON_CONF="${ADDON_CONF:-fcitx5-addon/build/pinyinime.conf}"
CONF_TPL="fcitx5-addon/conf/pinyinime.conf"
INPUTMETHOD="fcitx5-addon/pinyinime.inputmethod"
CLI="${CLI:-cpp/build/pinyin_ime_cli}"
README_FILE="README.md"
CHAR_LM="${CHAR_LM:-data/char_trigram.bin}"
LEXICON="${LEXICON:-data/lexicon.txt}"
CLASSICUI_CONF="packaging/classicui.conf"
FONT_FILE="packaging/fonts/wqy-microhei.ttc"
FONT_LICENSE="packaging/fonts/LICENSE-wqy-microhei.txt"
FONT_COPYRIGHT="packaging/fonts/COPYRIGHT-wqy-microhei.txt"
PACKAGE_COPYRIGHT="packaging/fonts/copyright"
PROJECT_LICENSE="LICENSE"

# 数据文件（zh_CN.lm / sc.dict）：优先 DATA_DIR，其次系统 libime 安装路径。
# 以前默认指向仓外快照 pinyin-ime-s3/v0.9.116，换机器就必然缺文件。
if [ -n "${DATA_DIR:-}" ]; then
    LM="${LM:-$DATA_DIR/zh_CN.lm}"
    DICT="${DICT:-$DATA_DIR/sc.dict}"
else
    LM="${LM:-}"
    DICT="${DICT:-/usr/share/libime/sc.dict}"
fi
if [ -z "$LM" ]; then
    for cand in /usr/share/libime/zh_CN.lm /usr/lib/*/libime/zh_CN.lm; do
        [ -f "$cand" ] && { LM="$cand"; break; }
    done
fi

# v0.9.644：一次编译、三种封装。此前三条通道是**两套编译**：deb 由 dpkg-buildpackage 构建
# （debian/rules 里 hardening=+all 会带 -D_FORTIFY_SOURCE、-fstack-protector-strong、-Wl,-z,relro/now，
# 并摘掉 Ubuntu 默认的 -Wl,-Bsymbolic-functions 以便性能探针能抢占符号），
# 而 rpm/tar 走裸 `cmake -DCMAKE_BUILD_TYPE=Release`——于是同一版本三种包的二进制**必然不同**：
# 实测 0.9.643 的 libpinyinime.so，deb 1216768B（stripped）vs rpm/tar 1468296B（not stripped），
# 且两边的 .text 差 61KB、.plt 差 2.6KB——这不是 strip 能抹平的，是**编译参数不同**。
# 后果有两个用户看得见：① 同版本混装 `dpkg -V`/`rpm -V` 会报 md5 不符；② 从 tar/rpm 装的用户
# **拿不到 FORTIFY/stack-protector**（安全基线比 deb 用户低）。
# 修法不是「给 rpm/tar 补一套同样的 flags」（那仍是两份知识、早晚漂移），而是让 rpm/tar
# **直接复用 deb 构建出的二进制**：传 PAYLOAD_FROM_DEB="<主包deb> <cli包deb>" 即可，
# 从包里解出 pinyin_ime_cli / libpinyinime.so / addon 描述，版本不符直接报错。
# 不传时行为与以前完全一致（向后兼容；单独打 tar 仍可用本机裸编译产物）。
PFD_DEFAULT_SO="$ADDON_SO"
PFD_DEFAULT_CONF="$ADDON_CONF"
PFD_DEFAULT_CLI="$CLI"
PFD_DIR=""
if [ -n "${PAYLOAD_FROM_DEB:-}" ]; then
    PFD_DIR="$(mktemp -d)"
    trap 'rm -rf "$PFD_DIR"' EXIT
    for _pfd in $PAYLOAD_FROM_DEB; do
        [ -f "$_pfd" ] || { echo "!! PAYLOAD_FROM_DEB 里的包不存在：$_pfd" >&2; exit 1; }
        _pfd_v="$(dpkg-deb -f "$_pfd" Version 2>/dev/null)"
        [ -n "$_pfd_v" ] || { echo "!! PAYLOAD_FROM_DEB 读不出 Version（不是 deb？）：$_pfd" >&2; exit 1; }
        case "$_pfd_v" in
            "$VERSION"-*|"$VERSION") : ;;
            *) echo "!! PAYLOAD_FROM_DEB 的 $_pfd 版本是 $_pfd_v，与 VERSION=$VERSION 不一致（先重打 deb）" >&2; exit 1 ;;
        esac
        dpkg-deb -x "$_pfd" "$PFD_DIR" || { echo "!! 解不开 $_pfd" >&2; exit 1; }
    done
    _pfd_so="$(find "$PFD_DIR" -name libpinyinime.so -print -quit 2>/dev/null)"
    _pfd_cli="$(find "$PFD_DIR" -path '*/bin/pinyin_ime_cli' -print -quit 2>/dev/null)"
    _pfd_conf="$(find "$PFD_DIR" -path '*/fcitx5/addon/pinyinime.conf' -print -quit 2>/dev/null)"
    # PAYLOAD_FROM_DEB 就是「统一来源」的意思，优先级最高（显式传的 ADDON_SO/CLI 让位）。
    # 用 if 而不是 `[ -n ] && VAR=` ——后者在 set -e 下遇到空值会直接把脚本退出。
    if [ -n "$_pfd_so" ]; then ADDON_SO="$_pfd_so"; fi
    if [ -n "$_pfd_cli" ]; then CLI="$_pfd_cli"; fi
    if [ -n "$_pfd_conf" ]; then ADDON_CONF="$_pfd_conf"; fi
    echo "  PAYLOAD_FROM_DEB：载荷取自 deb（一次编译、三种封装）"
    echo "    so   $(basename "$ADDON_SO")  $(stat -c%s "$ADDON_SO" 2>/dev/null)B"
    echo "    cli  $(basename "$CLI")  $(stat -c%s "$CLI" 2>/dev/null)B"
fi

for f in "$ADDON_SO" "$ADDON_CONF" "$CONF_TPL" "$INPUTMETHOD" "$CLI" "$README_FILE" "$CHAR_LM" "$LEXICON" "$CLASSICUI_CONF" "$FONT_FILE" "$FONT_LICENSE" "$FONT_COPYRIGHT" "$PACKAGE_COPYRIGHT" "$PROJECT_LICENSE"; do
    [ -f "$f" ] || { echo "!! 缺文件: $f（先编译 addon/CLI；数据文件用 DATA_DIR 或 LM/DICT 指定）"; exit 1; }
done
# v0.9.644：PAYLOAD_FROM_DEB 必须真的换掉了二进制，否则「以为一致其实没换」——静默失败的老病。
# 以路径是否变化为准，不看内容（宏展开、cwd 写法都可能让字符串比较骗人）。
if [ -n "${PAYLOAD_FROM_DEB:-}" ]; then
    if [ "$ADDON_SO" = "$PFD_DEFAULT_SO" ] || [ "$CLI" = "$PFD_DEFAULT_CLI" ]; then
        echo "!! PAYLOAD_FROM_DEB 已给出，但载荷仍是裸编译产物（so=$ADDON_SO / cli=$CLI）" >&2
        echo "   说明 deb 里没找到 libpinyinime.so 或 pinyin_ime_cli——检查是不是传错了包（要主包 + cli 包两个）" >&2
        exit 1
    fi
fi
# v0.9.190：数据文件仅在「自带数据」的模式（runtime，或 BUNDLE_DATA=1）下必需。
# rpm/deb 改为依赖发行版 libime-data，避免与 /usr/share/libime/sc.dict 撞文件。
BUNDLE_RPM_DEB="${BUNDLE_DATA:-0}"
need_data() { [ "$1" = 1 ]; }
if need_data "$BUNDLE_RPM_DEB"; then
    for f in "$LM" "$DICT"; do
        [ -f "$f" ] || { echo "!! 缺数据文件: $f（BUNDLE_DATA=1 时需要 LM/DICT）"; exit 1; }
    done
fi
mkdir -p "$DIST"

# 发布前硬校验：v0.9.118 的 RPM 曾把 Library 写成 libpinyinime.so，fcitx5 会再追加
# 一次后缀导致 addon 加载失败。这里直接拒绝错误产物，避免再次发布坏包。
# v0.9.190：CLI 二进制版本必须与 VERSION 一致。曾出现改了 VERSION 但没重编 CLI，
# 装完 --version 仍报旧版本（包新、二进制旧）。交叉打包（二进制跑不起来）时跳过。
validate_cli_version() {
    local out
    if ! out=$("$CLI" --version 2>/dev/null | head -1); then
        log "跳过 CLI 版本校验（二进制无法在当前机器执行，可能是交叉打包）"
        return 0
    fi
    case "$out" in
        *"$VERSION"*) : ;;
        *) echo "!! $CLI 版本为 \"$out\"，与 VERSION=$VERSION 不一致：先跑 bash scripts/rebuild_gate_cli.sh（宿主仓库根目录，1 条命令同步+增量编译+生成包装）"; exit 1 ;;
    esac
}
validate_addon_conf() {
    grep -qx 'Library=libpinyinime' "$ADDON_CONF" ||
        { echo "!! $ADDON_CONF 的 Library 必须是 libpinyinime（不能带 .so）"; exit 1; }
    grep -q '^0=core:' "$ADDON_CONF" ||
        { echo "!! $ADDON_CONF 缺少 [Addon/Dependencies] core 版本"; exit 1; }
    grep -qx "Version=$VERSION" "$ADDON_CONF" ||
        { echo "!! $ADDON_CONF 的 Version 与 VERSION=$VERSION 不一致"; exit 1; }
}
validate_addon_conf
validate_cli_version

# 组装安装树 rootfs：$1=目标目录 $2=addon 安装目录（rpm/deb 布局不同）
# $3=是否自带数据文件（1=自带，0=依赖 libime-data）
stage_rootfs() {
    local root="$1" addon_dir="$2" with_data="${3:-0}"
    rm -rf "$root"
    install -D -m755 "$ADDON_SO"   "$root$addon_dir/libpinyinime.so"
    install -D -m644 "$ADDON_CONF" "$root/usr/share/fcitx5/addon/pinyinime.conf"
    install -D -m644 "$CONF_TPL"   "$root/usr/share/fcitx5/conf/pinyinime.conf"
    install -D -m644 "$INPUTMETHOD" "$root/usr/share/fcitx5/inputmethod/pinyinime.inputmethod"
    if [ "$with_data" = 1 ]; then
        install -D -m644 "$LM"     "$root/usr/share/libime/zh_CN.lm"
        install -D -m644 "$DICT"   "$root/usr/share/libime/sc.dict"
    fi
    # v0.9.577：README 把 scripts/user_dict.py 当用户词典管理工具宣传（增删查导入导出），
    # 但 B 通道（rpm / make_deb / runtime tar）一直没装这三个脚本，只有 A 通道（debian/rules）装了。
    # 结果：用 B 通道装的用户按 README 去敲 scripts/user_dict.py，文件根本不存在。
    for tool in benchmark.py user_dict.py user_dict_import.py; do
        install -D -m755 "scripts/$tool" "$root/usr/share/pinyin-ime/scripts/$tool"
    done
    install -D -m644 "$CHAR_LM" "$root/usr/share/pinyin-ime/char_trigram.bin"
    install -D -m644 "$LEXICON" "$root/usr/share/pinyin-ime/lexicon.txt"
    install -D -m644 "$README_FILE" "$root/usr/share/doc/pinyin-ime/README.md"
    install -D -m644 "$FONT_LICENSE" "$root/usr/share/doc/pinyin-ime/LICENSE-wqy-microhei.txt"
    install -D -m644 "$FONT_COPYRIGHT" "$root/usr/share/doc/pinyin-ime/COPYRIGHT-wqy-microhei.txt"
    install -D -m644 "$PACKAGE_COPYRIGHT" "$root/usr/share/doc/pinyin-ime/copyright"
    install -D -m644 "$PROJECT_LICENSE" "$root/usr/share/doc/pinyin-ime/LICENSE"
    # v0.9.609：与 A 通道（packaging/debian）对齐——classicui.conf 只作为模板随包，
    # 不直接落 /etc。原因见 docs/20261223-1010-已有全局classicui导致装不上-豆包.md：
    # /etc 下的文件会被 dpkg 当 conffile，机器上已有同名非本包文件时非交互安装直接失败。
    # 落 /etc 由各通道自己的钩子做（deb: postinst/prerm；rpm: %post/%preun；tar: install.sh）。
    install -D -m644 "$CLASSICUI_CONF" "$root/usr/share/pinyin-ime/classicui.conf"
    install -D -m644 "$FONT_FILE" "$root/usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc"
    install -D -m755 "$CLI"        "$root/usr/bin/pinyin_ime_cli"
    # v0.9.636：包名 = 命令。用户拿到 `pinyin-ime` 这个包，第一反应就是敲 `pinyin-ime --check-install`
    # （0.9.632 之前的手册正是这么写的，照抄得到 command not found）。加一个符号链接，
    # 让「包名当命令」也能用；`pinyin_ime_cli` 仍是正式名，两者等价。
    ln -sfn pinyin_ime_cli "$root/usr/bin/pinyin-ime"
    # 打包输入统一时间戳；否则 install/cp 的当前时间会进 RPM/DEB 元数据。
    find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
}

build_rpm() {
    log "构建 RPM v$VERSION ..."
    local top="$WORK/rpmbuild"
    rm -rf "$top"; mkdir -p "$top"/{SPECS,SOURCES,BUILD,RPMS,SRPMS,BUILDROOT}
    local stage="$WORK/stage-rpm/pinyin-ime-$VERSION"
    stage_rootfs "$stage" "/usr/lib64/fcitx5" "$BUNDLE_RPM_DEB"
    # v0.9.609：stage_rootfs 现在只放模板（/usr/share/pinyin-ime/classicui.conf），
    # 因为 deb 通道改由 postinst 按需创建。rpm / tar 通道维持原行为（%config(noreplace) 直接落 /etc，
    # rpm 不会安装失败，tar 是整树覆盖），所以这里显式补一份，避免这两条通道悄悄丢配置。
    install -D -m644 "$CLASSICUI_CONF" "$stage/etc/xdg/fcitx5/conf/classicui.conf"
    # v0.9.241：GNU tar 固定排序/owner/mtime，gzip -n 去掉头时间；
    # 不再用 `tar czf`（不同 tar/gzip 版本会写当前时间）。
    tar --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 \
        --numeric-owner -cf - -C "$WORK/stage-rpm" "pinyin-ime-$VERSION" \
        | gzip -n -9 > "$top/SOURCES/pinyin-ime-$VERSION.tar.gz"
    # v0.9.187：spec 里的架构改成占位符，按本机（或 ARCH_RPM 覆盖）替换。
    # 旧 spec 写死 BuildArch: aarch64，x86_64 上 rpmbuild 直接报
    # "No compatible architectures found for build"。
    sed -e "s/@VERSION@/$VERSION/g" -e "s/@ARCH@/$ARCH_RPM/g" \
        packaging/pinyin-ime.spec > "$top/SPECS/pinyin-ime.spec"

    local RB
    # 通用构建参数：不分发 debuginfo、不 strip——保证包内二进制与 S3 发布产物
    # 字节一致（便于 md5/哈希校验）；如需发行版风格 strip 可去掉这几行。
    RBFLAGS=(
        --define "debug_package %{nil}"
        --define "__brp_strip %{nil}"
        --define "__brp_strip_comment_note %{nil}"
        --define "__brp_strip_static_archive %{nil}"
        # v0.9.241：RPM 头/文件时间固定，构建主机名固定；不生成 build-id
        # 链接，避免链接 mtime 或路径差异进包。
        --define "_buildhost reproducible"
        --define "use_source_date_epoch_as_buildtime 1"
        --define "clamp_mtime_to_source_date_epoch 1"
        --define "_binary_payload w9.gzdio"
        --define "_build_id_links none"
    )
    if command -v rpmbuild >/dev/null 2>&1; then
        RB="$(command -v rpmbuild)"
        log "使用系统 rpmbuild: $RB"
    else
        RB="$NB/rpmtools/usr/bin/rpmbuild"
        [ -x "$RB" ] || { echo "!! 无 rpmbuild；请先运行 scripts/setup_rpmtools.sh"; exit 1; }
        local MRG="$NB/rpmtools/usr/lib/rpm"
        log "使用沙箱 rpmbuild: $RB"
        RBFLAGS+=(
            --define "_rpmconfigdir $MRG"
            --define "_use_internal_dependency_generator 0"
            --define "__arch_install_post $MRG/check-buildroot"
            --define "__brp_ldconfig %{nil}"
            --define "__brp_compress $MRG/brp-compress"
            --define "__brp_python_bytecompile $MRG/brp-python-bytecompile %{__python}"
            --define "__brp_python_hardlink $MRG/brp-python-hardlink"
        )
    fi
    "$RB" "${RBFLAGS[@]}" --define "_topdir $top" --target "$ARCH_RPM" \
        -bb "$top/SPECS/pinyin-ime.spec" \
        > "$WORK/rpmbuild.log" 2>&1 || { tail -25 "$WORK/rpmbuild.log"; exit 1; }
    local rpm_out
    rpm_out="$(find "$top/RPMS" -name '*.rpm' | head -1)"
    cp -f "$rpm_out" "$DIST/pinyin-ime-${VERSION}-${RELEASE}.${ARCH_RPM}.rpm"
}

build_deb() {
    log "构建 DEB v$VERSION ..."
    local stage="$WORK/stage-deb"
    stage_rootfs "$stage" "$FCITX5_LIBDIR" "$BUNDLE_RPM_DEB"
    # v0.9.574：deb 不再装 /usr/bin/pinyin_ime_cli。
    # 仓库里有两条 deb 通道：本脚本（make_deb.py 纯 Python 单包）与 packaging/debian
    # （dpkg-buildpackage 双包，CLI 在独立的 pinyin-ime-cli 包）。两条通道都在装同一个
    # /usr/bin/pinyin_ime_cli，跨通道升级实测会报
    # `trying to overwrite '/usr/bin/pinyin_ime_cli', which is also in package pinyin-ime 0.9.573`。
    # CLI 统一由 pinyin-ime-cli 提供；rpm 仍是单包，保留 CLI。
    rm -f "$stage/usr/bin/pinyin_ime_cli"
    python3 scripts/make_deb.py \
        --rootfs "$stage" \
        --output "$DIST/pinyin-ime_${VERSION}_${ARCH_DEB}.deb" \
        --name pinyin-ime --version "$VERSION" --arch "$ARCH_DEB" \
        --depends "fcitx5, libimecore0, libimepinyin0, libime-data, libcurl4 | libcurl4t64" \
        --maintainer "laotongtian <laotongtian@gitcode.com>" \
        --short-desc "Pinyin input method for Linux based on libime (fcitx5 addon)" \
        --postinst packaging/debian/pinyin-ime.postinst \
        --prerm packaging/debian/pinyin-ime.prerm \
        --long-desc "pinyin-ime 是基于 libime 引擎的 Linux 拼音输入法（fcitx5 addon）。
 功能：全拼/简拼/整句解码、拼写纠错、模糊音按对开关、双拼、用户词典与自学习。
 语言模型与词典由依赖 libime-data 提供（不随包重复安装，避免文件冲突）。
 CLI 由独立包 pinyin-ime-cli 提供（本包只装 fcitx5 addon 与数据）。"
}

# v0.9.189：便携运行时包。给「不能装 rpm/deb，但能解压到 /usr 或 $prefix」的场景
# （容器、云桌面、只读 rootfs 外挂）用。内容与 deb 完全同一棵安装树，附带 install.sh。
build_runtime() {
    log "构建 runtime tar.gz v$VERSION ..."
    local name="pinyin-ime-runtime-$VERSION-$ARCH_RPM"
    local root="$WORK/runtime/$name"
    for f in "$LM" "$DICT"; do
        [ -f "$f" ] || { echo "!! runtime 包需要自带数据: 缺 $f"; exit 1; }
    done
    stage_rootfs "$root" "$FCITX5_LIBDIR" 1
    # v0.9.609：与 rpm 同理——tar 通道保持「随包直落 /etc」
    install -D -m644 "$CLASSICUI_CONF" "$root/etc/xdg/fcitx5/conf/classicui.conf"

    cat > "$root/install.sh" <<'EOF'
#!/bin/sh
# 把本目录的 usr/ 树覆盖安装到 ${DESTDIR:-/}（默认即 /usr，需要 root）。
# 卸载用同目录的 uninstall.sh。
#
# v0.9.585：支持 DESTDIR —— 标准打包装法，也是「便携包到底能不能用」可被自动验证的前提
# （装到临时目录再跑 --check-install，不必污染系统 /usr）。
set -e
cd "$(dirname "$0")"
DEST="${DESTDIR:-}"
DEST="${DEST%/}"          # 去掉结尾斜杠；空串表示真的装到 /
if [ -z "$DEST" ] && [ "$(id -u)" != 0 ]; then
    echo "请用 root 运行：sudo sh install.sh   （或 DESTDIR=<目录> 装到指定前缀，无需 root）" >&2
    exit 1
fi
# v0.9.595：DEST 为空表示「真装到 /」，此时 `mkdir -p ""` 会报 cannot create directory
# 并因 set -e 直接退出——即「不带 DESTDIR 的默认安装」整条路是坏的（此前冒烟全都带 DESTDIR，没人发现）。
mkdir -p "${DEST:-/}"
# usr/ 树整棵覆盖（程序文件，用户不该改；覆盖升级本来就该换新）。
tar cf - usr | tar xf - -C "${DEST:-/}"
# v0.9.610：etc/ 下的配置文件**不覆盖用户已有的不同内容**。
# 0.9.609 只修了 deb（模板 + postinst 按需创建），tar 还是「整树覆盖」——
# 而 tar 恰恰是风险最高的一条：它不打招呼就把用户手写的
# /etc/xdg/fcitx5/conf/classicui.conf（字体/主题）换成随包版本，用户只会看到
# 「候选窗字体突然变丑」。这里改成逐文件比对：
#   目标不存在        → 装（并在清单登记，卸载时删我们自己的那份）
#   目标存在且内容相同 → 什么都不做（等价覆盖，但仍登记，因为它确实是我们装的）
#   目标存在且内容不同 → 保留用户的，**不登记**（登记了卸载就会删掉用户配置）
# 只有 /etc 一层需要这么小心；usr 树与 libime 数据不动。
if [ -d etc ]; then
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        rel="/${f#./}"
        if [ -e "$DEST$rel" ] && ! cmp -s "$f" "$DEST$rel"; then
            echo "保留 existing $rel（与本包内容不同，未覆盖；如需本包默认值请先删掉它再装）"
            KEPT_ETC="${KEPT_ETC:-} $rel"
            continue
        fi
        mkdir -p "$(dirname "$DEST$rel")"
        cp -p "$f" "$DEST$rel"
    done <<LIST_EOF
$(find etc -type f 2>/dev/null)
LIST_EOF
fi
# 记录本次安装的文件（相对路径，不带 DEST 前缀），供 uninstall.sh 精确删除。
# 记相对路径的好处：同一个包换个 DESTDIR 也能卸载，不用改清单。
LIST="$DEST/usr/share/doc/pinyin-ime/installed-files.txt"
mkdir -p "$DEST/usr/share/doc/pinyin-ime"
NEWLIST=$(mktemp)
# v0.9.595：包里有 usr **和 etc**（classicui.conf），清单却只收 usr ——
# 结果是 /etc 下的文件卸载时永远删不掉，而「零残留」断言只核清单里的条目，测不出来。
# v0.9.636：清单必须连**符号链接**一起收。此前只收 `-type f`，而我们刚加的
# /usr/bin/pinyin-ime 是链接——它会被 tar 拷进去、却永远不在清单里，于是卸载后留一个
# 指向不存在文件的悬空链接（0.9.595「etc 没进清单」是同一个坑的另一种形状）。
find usr etc \( -type f -o -type l \) 2>/dev/null | sed 's#^#/#' > "$NEWLIST"
# v0.9.610：上面「保留用户的 etc 配置」时那几行不能留在清单里，否则 uninstall 会删用户的文件。
if [ -n "${KEPT_ETC:-}" ]; then
    for rel in $KEPT_ETC; do
        grep -vxF "$rel" "$NEWLIST" > "$NEWLIST.tmp" 2>/dev/null || true
        mv "$NEWLIST.tmp" "$NEWLIST"
    done
fi
# v0.9.592：覆盖升级时清掉「旧版有、新版没有」的文件。
# 不做的话这些文件永远留着：uninstall 只按**当前**清单删，旧清单早被覆盖，
# 于是升级过的机器越用越脏（deb/rpm 由包管理器处理，tar 只能自己来）。
# 白名单：libime 共享数据（0.9.197 既定行为）、etc/ 下的配置文件（用户可能改过）。
if [ -s "$LIST" ]; then
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        case "$rel" in
            /usr/share/libime/*) continue ;;
            /etc/*) continue ;;
        esac
        if ! grep -qxF "$rel" "$NEWLIST"; then
            rm -f "$DEST$rel" 2>/dev/null || true
        fi
    done < "$LIST"
fi
mv "$NEWLIST" "$LIST"
if [ -z "$DEST" ]; then
    # v0.9.194：headless（容器/CI）里没有 DISPLAY 时 fcitx5 -r 会挂住，不能无条件调用
    if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        # v0.9.637：必须带 `-k`。fcitx5 -r 在 dbus 半死时会把 SIGTERM 收下然后卡住不退，
        # 而 `timeout 5` 只发 TERM 就一直等——门禁里实测卡了 22 分钟，日志一行不动。
        # `-k 5` 在 TERM 后 5s 补 SIGKILL，才真的是「最多等 10s」。
        timeout -k 5 5 fcitx5 -r >/dev/null 2>&1 || true
    fi
    echo "安装完成。若 fcitx5 正在运行，请重启输入法（fcitx5 -r）后添加 pinyin-ime。"
else
    echo "已安装到 $DEST（DESTDIR 模式：未刷新 fontconfig 缓存、未重启输入法）"
fi
EOF
    chmod +x "$root/install.sh"

    # v0.9.190：便携包此前只能覆盖安装、卸载靠手工删。这里生成带清单的卸载脚本。
    cat > "$root/uninstall.sh" <<'EOF'
#!/bin/sh
# 按 install.sh 记录的清单反向删除，再清掉空目录。
# v0.9.585：支持 DESTDIR，与 install.sh 对齐（同一份包装到哪就卸哪）。
set -e
DEST="${DESTDIR:-}"
DEST="${DEST%/}"
if [ -z "$DEST" ] && [ "$(id -u)" != 0 ]; then
    echo "请用 root 运行：sudo sh uninstall.sh   （或 DESTDIR=<目录>）" >&2
    exit 1
fi
LIST="$DEST/usr/share/doc/pinyin-ime/installed-files.txt"
[ -f "$LIST" ] || { echo "找不到安装清单 $LIST，可能未用本包安装"; exit 1; }
# 先删文件再删清单本身（清单也在 usr/ 树里，但 find 时还未生成，故单独处理）
skipped=0
while read -r f; do
    t="$DEST$f"
    # v0.9.636：符号链接要用 -L 判（[ -f ] 会跟随链接；指向已消失的目标时判 false，
    # 悬空链接就永远删不掉）。
    [ -f "$t" ] || [ -L "$t" ] || continue
    # libime 的 LM/词典是发行版共享数据，runtime 即使在无 libime-data 的系统里
    # 装过，也不能在卸载时删掉（v0.9.197 安装矩阵实测：chroot 里 dpkg/rpm 不认领，
    # 旧逻辑会把 sc.dict 删除）。统一视为共享数据，永远保留。
    case "$f" in
        /usr/share/libime/*)
            skipped=$((skipped+1)); continue ;;
    esac
    # 装到真 / 时，被 dpkg/rpm 系统包占用的文件（如发行版自带的 pinyin-ime）都不动：
    # 便携包卸载绝不能让系统文件消失。DESTDIR 模式不查（那里没有包数据库）。
    if [ -z "$DEST" ]; then
        if command -v dpkg >/dev/null 2>&1 && dpkg -S "$f" >/dev/null 2>&1; then
            skipped=$((skipped+1)); continue
        fi
        if command -v rpm >/dev/null 2>&1 && rpm -qf "$f" >/dev/null 2>&1; then
            skipped=$((skipped+1)); continue
        fi
    fi
    rm -f "$t"
done < "$LIST"
[ "$skipped" -gt 0 ] && echo "跳过 $skipped 个由系统包管理的文件（未删除）"
# v0.9.637：目录也要清干净。
# 此前只 rmdir 一串**硬编码**路径，而那串是 0.9.x 早期布局（usr/share/fcitx5/addon、
# usr/share/libime…），与现在的安装树（usr/share/pinyin-ime/scripts、
# usr/share/fonts/truetype/pinyin-ime、usr/lib/<triplet>/fcitx5）根本对不上：
# 结果文件删干净了、**目录整片留着**，而「零残留」断言只核文件，天然看不见。
# 改成从清单反推：清单里每个文件的各级 dirname = 我们可能建过的目录，深的先删、只删空的。
# 注意：必须在 `rm -f "$LIST"` **之前**读清单——第一版写在后面，清单已删，
# 派生出的目录列表为空，rmdir 一次都没跑，冒烟却几乎全绿（新加的目录断言里
# 那条「停止表之外没有空目录残留」也因为 shell 拿不到 /dev/fd 而假绿）。
is_stop_dir() {
    case "$1" in
        # 停止表 = 发行版/系统自己的目录（fcitx5、字体、libime 共享数据），只该由包管理器管。
        # 显式列、不靠猜：多删一层就可能把别人的 addon 目录带走。
        /|/usr|/usr/bin|/usr/sbin|/usr/lib|/usr/lib64|/usr/share|/usr/share/doc) return 0 ;;
        /usr/share/fcitx5|/usr/share/fcitx5/addon|/usr/share/fcitx5/conf) return 0 ;;
        /usr/share/fcitx5/inputmethod|/usr/share/fonts|/usr/share/fonts/truetype) return 0 ;;
        /usr/share/libime|/etc|/etc/xdg|/etc/xdg/fcitx5|/etc/xdg/fcitx5/conf) return 0 ;;
        /usr/lib/*/fcitx5|/usr/lib64/fcitx5) return 0 ;;   # multiarch / lib64 下的 addon 目录
        *) return 1 ;;
    esac
}
DIRS=$(mktemp)
{
    while read -r f; do
        d=$(dirname "$f")
        while [ -n "$d" ] && [ "$d" != "/" ] && [ "$d" != "." ]; do
            printf '%s\n' "$d"
            d=$(dirname "$d")
        done
    done < "$LIST"
} | sort -u | awk '{n=gsub(/\//,"/"); print n" "$0}' | sort -k1,1nr -k2,2 | cut -d' ' -f2- > "$DIRS"
rm -f "$LIST"
rmoved=0
while IFS= read -r d; do
    [ -n "$d" ] || continue
    is_stop_dir "$d" && continue
    if [ -z "$DEST" ]; then
        # 真装到 / 时，被系统包占用的目录一律不动（与上面文件的处理一致）
        command -v dpkg >/dev/null 2>&1 && dpkg -S "$d" >/dev/null 2>&1 && continue
        command -v rpm >/dev/null 2>&1 && rpm -qf "$d" >/dev/null 2>&1 && continue
    fi
    # rmdir 对非空目录本来就失败：用户留着文件、或系统包也往里装东西，都不会被误删。
    if rmdir "$DEST$d" 2>/dev/null; then rmoved=$((rmoved+1)); fi
done < "$DIRS"
rm -f "$DIRS"
if [ "$rmoved" -gt 0 ]; then echo "已清掉 $rmoved 个空目录"; fi
# 同样避免 headless 下 fcitx5 -r 挂住（DESTDIR 模式不重启系统输入法）
if [ -z "$DEST" ] && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
    timeout -k 5 5 fcitx5 -r >/dev/null 2>&1 || true   # v0.9.637：同 install.sh，缺 -k 会挂死
fi
echo "已卸载 pinyin-ime（runtime 包安装的文件）。"
EOF
    chmod +x "$root/uninstall.sh"

    cat > "$root/BUILD-INFO.txt" <<EOF
version=$VERSION
arch=$ARCH_RPM
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
addon_dir=$FCITX5_LIBDIR
font=usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc
data=usr/share/libime/{zh_CN.lm,sc.dict} (self-contained)
char_lm=usr/share/pinyin-ime/char_trigram.bin
lexicon=usr/share/pinyin-ime/lexicon.txt
uninstall=uninstall.sh
EOF

    tar czf "$DIST/$name.tar.gz" -C "$WORK/runtime" "$name"
}

# ---------- 校验 ----------
verify_rpm() {
    local f="$DIST/pinyin-ime-${VERSION}-${RELEASE}.${ARCH_RPM}.rpm"
    log "校验 RPM: $(basename "$f")"
    rpm -qp --info "$f" | sed -n '1,8p'
    echo "--- 文件列表:"; rpm -qpl "$f"
    echo "--- 自动依赖:"; rpm -qp --requires "$f" | grep -v "^rpmlib" || true
}

verify_deb() {
    local f="$DIST/pinyin-ime_${VERSION}_${ARCH_DEB}.deb"
    log "校验 DEB: $(basename "$f")"
    python3 - "$f" <<'PYEOF'
import sys, io, tarfile, hashlib
path = sys.argv[1]
data = open(path, 'rb').read()
assert data[:8] == b'!<arch>\n', "不是 ar 归档"
off, members = 8, {}
while off + 60 <= len(data):
    name = data[off:off+16].decode().rstrip()
    size = int(data[off+48:off+58].decode().rstrip())
    members[name] = data[off+60:off+60+size]
    off += 60 + size + (size % 2)
print("ar 成员:", list(members), "| debian-binary =", members['debian-binary'])
ctrl = tarfile.open(fileobj=io.BytesIO(members['control.tar.gz']), mode='r:gz')
print("control.tar.gz 成员:", ctrl.getnames())
print("---- control ----"); print(ctrl.extractfile('./control').read().decode())
dt = tarfile.open(fileobj=io.BytesIO(members['data.tar.gz']), mode='r:gz')
for n in dt.getnames(): print("  条目:", n)
# md5sums 与实际内容抽验
md5f = ctrl.extractfile('./md5sums').read().decode().splitlines()
print(f"md5sums 行数: {len(md5f)}")
import tarfile as _tf
for line in md5f:
    want, rel = line.split(None, 1)
    m = dt.extractfile('./' + rel)
    got = hashlib.md5(m.read()).hexdigest()
    assert got == want, f"md5 不一致: {rel}"
print("所有文件 md5sums 校验通过 ✓")
PYEOF
}

# v0.9.188：产物校验清单。发布时用户需要能核对下载物，不能只靠文件名。
# 只覆盖本次真正打出来的包，旧版本残留不进清单。
write_checksums() {
    local out="$DIST/SHA256SUMS_v$VERSION"
    local names=()
    local rpmf="$DIST/pinyin-ime-${VERSION}-${RELEASE}.${ARCH_RPM}.rpm"
    local debf="$DIST/pinyin-ime_${VERSION}_${ARCH_DEB}.deb"
    # 只要本次版本对应的产物存在就纳入清单；分多次执行 rpm/deb/runtime
    # 时，最后一次会把前两次的产物一起写进去，避免 SHA256SUMS 只剩一行。
    if [ -f "$rpmf" ]; then names+=("$(basename "$rpmf")"); fi
    if [ -f "$debf" ]; then names+=("$(basename "$debf")"); fi
    local rtf="$DIST/pinyin-ime-runtime-$VERSION-$ARCH_RPM.tar.gz"
    if [ -f "$rtf" ]; then names+=("$(basename "$rtf")"); fi
    if [ "${#names[@]}" -eq 0 ]; then
        log "!! 没有可写校验清单的产物"; return 1
    fi
    ( cd "$DIST" && sha256sum "${names[@]}" > "$(basename "$out")" )
    log "校验清单: $(basename "$out")"
    cat "$out"
}

case "$MODE" in
    rpm)     build_rpm; verify_rpm; write_checksums ;;
    deb)     build_deb; verify_deb; write_checksums ;;
    runtime) build_runtime; write_checksums ;;
    all)     build_rpm; build_deb; verify_rpm; verify_deb; build_runtime; write_checksums ;;
    *)       echo "用法: bash scripts/build_packages.sh [all|rpm|deb|runtime]"; exit 2 ;;
esac

log "完成。产物："
ls -la "$DIST"
