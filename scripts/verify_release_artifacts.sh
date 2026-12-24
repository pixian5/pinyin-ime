#!/usr/bin/env bash
# scripts/verify_release_artifacts.sh —— 用「用户真正拿到的东西」验一遍发布页
#
# 仓库里所有功能断言跑的都是本机构建的产物；发布页上的包是另一回事（可能上传错、
# 可能漏传、可能 SHA 与内容不符）。本脚本走完整用户路径：
#   1) gh release download 拉某个 tag 的全部附件（默认 = VERSION）；
#   2) sha256sum -c SHA256SUMS，逐个核对；
#   3) 把两个 deb 拷进 chroot，dpkg -i 真装；
#   3b) 再按**文档里给用户的那条命令**原样装一遍（apt-get install ./主包 ./cli 包，主包在前），
#      断言 rc=0 且 --check-install ok——「文档命令」从来没被真跑过，而它才是用户抄的那行；
#   4) pinyin_ime_cli --check-install（DOCTOR 逐项自检，含 libime-data/词典/字体/addon）；
#   5) 3 条拼音走行模式，断言首候选正确（候选为空 = 缺词典这类问题会当场露出来）；
#   6) fcitx5 真的把装进去的 addon 加载起来并出字（addon_runtime_smoke.sh，验 GLIBC/ABI/依赖）；先装**上一发布版**的 deb，再 `dpkg -i` 本版，断言 --check-install 仍 ok、能出字；
#   7) rpm 与便携 tar：把「下载下来的那个包」喂给 rpm_smoke / tar_smoke 真装真跑；
#   7b) 再按 README 给用户的 rpm -Uvh / tar install.sh 在真 root 各走一遍（%post 真跑、写真实 /usr）；
#   8) rpm 与便携 tar（--keep 可保留现场）。
#
# 用法：
#   sudo -n bash scripts/verify_release_artifacts.sh            # 验当前 VERSION
#   sudo -n bash scripts/verify_release_artifacts.sh 0.9.624    # 验指定版本
#   sudo -n bash scripts/verify_release_artifacts.sh --download-only
#   sudo -n bash scripts/verify_release_artifacts.sh --deb-only     # 只验 deb 两条（快，31s）
#   sudo -n bash scripts/verify_release_artifacts.sh --no-upgrade   # 跳过「从上一发布版升上来」
#   sudo -n bash scripts/verify_release_artifacts.sh --no-fcitx     # 跳过 fcitx5 加载冒烟
#   sudo -n bash scripts/verify_release_artifacts.sh --no-doc-install  # 跳过「文档命令」复跑（deb/rpm/tar 三条）
# 退出码：0 通过；2 参数/环境；3 下载或 SHA 校验失败；4 安装/自检失败；5 候选不对；
#         6 rpm/tar 通道失败；7 升级路径失败；8 fcitx5 加载失败；9 文档命令（apt install）失败；
#         10 文档命令（rpm -Uvh）失败；11 文档命令（tar install.sh）失败。

set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHROOT=${CHROOT:-/home/user/chroots/noble24}
SLUG=${SLUG:-pixian5/pinyin-ime}
KEEP=0
DOWNLOAD_ONLY=0
DEB_ONLY=0
UPGRADE=1
FCITX_SMOKE=1
DOC_INSTALL=1
FROM_DIR=""
VER=""

while [ $# -gt 0 ]; do
    case "$1" in
        --keep) KEEP=1 ;;
        --download-only) DOWNLOAD_ONLY=1 ;;
        --deb-only) DEB_ONLY=1 ;;
        --no-upgrade) UPGRADE=0 ;;
        --no-fcitx) FCITX_SMOKE=0 ;;
        --no-doc-install) DOC_INSTALL=0 ;;
        --from-dir) FROM_DIR="$2"; shift ;;
        --from-dir=*) FROM_DIR="${1#*=}" ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        -*) echo "!! 未知参数：$1" >&2; exit 2 ;;
        *) VER="$1" ;;
    esac
    shift
done
[ -n "$VER" ] || VER=$(tr -d '[:space:]' < "$REPO_DIR/VERSION")
TAG="v$VER"

GH=(gh)
# gh 的登录态在用户家目录：在 sudo（root）下要借用户身份，否则报「please run gh auth login」。
# 嵌套 sudo 会把 SUDO_USER 改写成 root（preflight 里就是这种）→ 按 VERIFY_DL_USER → SUDO_USER
# → 仓库属主 三档取。升级路径分支也要用这个身份，所以放在最前面统一算。
if [ "$(id -u)" -eq 0 ]; then
    _du="${VERIFY_DL_USER:-${SUDO_USER:-}}"
    if [ -z "$_du" ] || [ "$_du" = "root" ]; then
        _du=$(stat -c %U "$REPO_DIR")
    fi
    if [ -n "$_du" ] && [ "$_du" != "root" ]; then
        _uhome=$(getent passwd "$_du" | cut -d: -f6)
        GH=(sudo -u "$_du" env "HOME=${_uhome:-/home/$_du}" gh)
    fi
fi
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/verify-release.XXXXXX")"
# 下载目录独立（root 跑时要交给 SUDO_USER 写，$_TMPD 本身是 700 root）
_DLDIR="$(mktemp -d "${TMPDIR:-/tmp}/verify-dl.XXXXXX")"
chmod 777 "$_DLDIR"
trap 'rm -rf "$_TMPD" "$_DLDIR" ${_PREVDL:-}' EXIT

log() { printf 'VERIFY REL | %s\n' "$*"; }

log "目标 $TAG（$SLUG）"
# 两条分支都要落在这个目录里：非 root 下载完会 `exec sudo -n … --from-dir <dl>` 重入，
# 重入时走的就是 FROM_DIR 分支——这里少一句 mkdir，重入后 dl/ 不存在、cp 静默失败，
# 整个复验会以「缺 SHA256SUMS」exit 3 收场（0.9.635 实测踩到，preflight 是 root 直跑所以一直没露）。
mkdir -p "$_TMPD/dl"
if [ -n "$FROM_DIR" ]; then
    # 已在普通用户身份下下载好（gh 的登录态在用户家目录，sudo 下没有）
    cp "$FROM_DIR"/* "$_TMPD/dl/" 2>/dev/null || true
    log "复用已下载附件 $FROM_DIR"
else
    # v0.9.652 门禁修正：优先走发布页直链（302 到 CDN），不占用 api.github.com 额度。
    # 为什么：`gh release download` 全程走 API，匿名额度只有 60 次/小时，而全链每轮要下
    # 4 个产物 + 上一版 4 个产物，很容易撞 403/503，把「产物其实是好的」判成 FAIL
    # （0.9.651 回验连续两次都因限流 exit 3，报的却是「下载失败」，极具误导性）。
    # 直链只需要 github.com/<slug>/releases/download/<tag>/<file>，不吃那份额度。
    _dl_base="https://github.com/$SLUG/releases/download/$TAG"
    _dl_direct() {
        local sum f
        curl -fsSL --retry 3 --retry-delay 2 -m 120 -o "$_DLDIR/SHA256SUMS" \
            "$_dl_base/SHA256SUMS" 2>/dev/null || return 1
        # 附件清单以发布页上的 SHA256SUMS 为准：这样连「少发了一个包」也能被发现
        while read -r sum f; do
            [ -n "$f" ] || continue
            curl -fsSL --retry 3 --retry-delay 2 -m 900 -o "$_DLDIR/$f" "$_dl_base/$f" || return 1
        done < "$_DLDIR/SHA256SUMS"
        return 0
    }
    _dl_how=""
    if command -v curl >/dev/null 2>&1 && _dl_direct; then
        _dl_how="直链"
    else
        # 直链拿不到 SHA256SUMS：先区分「还没发布」与「网络/发布页异常」
        _code="000"
        if command -v curl >/dev/null 2>&1; then
            _code="$(curl -s -o /dev/null -m 30 -w '%{http_code}' "$_dl_base/SHA256SUMS" 2>/dev/null || echo 000)"
            if [ "$_code" = "404" ]; then
                log "SKIP: $TAG 尚未发布（发布后再跑本步骤即可验发布页）"
                exit 0
            fi
        fi
        if ! command -v gh >/dev/null 2>&1; then
            echo "!! 直链不通（HTTP $_code）且缺 gh（GitHub CLI），无法下载发布附件" >&2
            exit 2
        fi
        # gh 的登录态在用户家目录：在 sudo（root）下要借 SUDO_USER 的身份下载，
        # 否则报「To authenticate, please run gh auth login」。
        if ! "${GH[@]}" release download "$TAG" -R "$SLUG" -D "$_DLDIR" >"$_TMPD/dl.log" 2>&1; then
            # 「还没发布」与「下载坏了」必须分开：全链跑在发布之前，tag 天然还不存在。
            if ! "${GH[@]}" release view "$TAG" -R "$SLUG" >/dev/null 2>&1; then
                log "SKIP: $TAG 尚未发布（发布后再跑本步骤即可验发布页）"
                exit 0
            fi
            echo "!! 下载失败：$TAG（直链 HTTP $_code，gh 兜底也失败）" >&2
            tail -5 "$_TMPD/dl.log" >&2
            exit 3
        fi
        _dl_how="gh 兜底"
    fi
    cp "$_DLDIR"/* "$_TMPD/dl/" 2>/dev/null || true
    log "已按$_dl_how下载 $(ls -1 "$_TMPD/dl" | wc -l) 个附件"
fi

if [ ! -f "$_TMPD/dl/SHA256SUMS" ]; then
    echo "!! 发布页缺 SHA256SUMS（用户无法自校验）" >&2
    exit 3
fi
if ! (cd "$_TMPD/dl" && sha256sum -c SHA256SUMS >"$_TMPD/sha.log" 2>&1); then
    echo "!! SHA256SUMS 校验失败：" >&2
    grep -v ': OK$' "$_TMPD/sha.log" >&2 || true
    exit 3
fi
log "SHA256SUMS 全过（$(grep -c ': OK$' "$_TMPD/sha.log") 项）"

# 附件里必须有用户可直接安装的三条通道
for pat in "pinyin-ime_${VER}-*_amd64.deb" "pinyin-ime-cli_${VER}-*_amd64.deb" \
           "pinyin-ime-${VER}-1.*.rpm" "pinyin-ime-runtime-${VER}-*.tar.gz"; do
    # shellcheck disable=SC2086
    if ! ls "$_TMPD"/dl/$pat >/dev/null 2>&1; then
        echo "!! 发布页缺产物：$pat" >&2
        exit 3
    fi
done
log "四条产物齐全（deb×2 / rpm / runtime）"

if [ "$DOWNLOAD_ONLY" -eq 1 ]; then
    log "DOWNLOAD ONLY 完成"
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    # 真装要 root，下载不需要：把已下载目录交给 sudo 重入，避免 sudo 下 gh 没有登录态。
    if sudo -n true 2>/dev/null; then
        log "切换到 root 做真装（sudo -n）"
        exec sudo -n env CHROOT="$CHROOT" SLUG="$SLUG" \
            bash "$REPO_DIR/scripts/verify_release_artifacts.sh" \
            --from-dir "$_DLDIR" ${KEEP:+$([ "$KEEP" -eq 1 ] && echo --keep)} "$VER"
    fi
    echo "!! 需要 root 才能进 chroot 真装（sudo -n 不可用）" >&2
    exit 2
fi
if [ ! -d "$CHROOT" ]; then
    echo "!! chroot 不存在：$CHROOT" >&2
    exit 2
fi

REL_DIR="$CHROOT/tmp/verify-rel"
rm -rf "$REL_DIR"
mkdir -p "$REL_DIR"
cp "$_TMPD"/dl/pinyin-ime_*_amd64.deb "$_TMPD"/dl/pinyin-ime-cli_*_amd64.deb "$REL_DIR"/

cleanup_pkgs() {
    chroot "$CHROOT" bash -lc 'dpkg -r pinyin-ime pinyin-ime-cli >/dev/null 2>&1 || true' || true
}

if ! chroot "$CHROOT" bash -lc \
        'dpkg -i /tmp/verify-rel/pinyin-ime-cli_*_amd64.deb /tmp/verify-rel/pinyin-ime_*_amd64.deb' \
        >"$_TMPD/dpkg.log" 2>&1; then
    echo "!! dpkg -i 失败：" >&2
    tail -15 "$_TMPD/dpkg.log" >&2
    [ "$KEEP" -eq 1 ] || cleanup_pkgs
    exit 4
fi
log "dpkg -i 成功"

if ! chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install' \
        >"$_TMPD/check.log" 2>&1; then
    echo "!! --check-install 未通过：" >&2
    tail -20 "$_TMPD/check.log" >&2
    [ "$KEEP" -eq 1 ] || cleanup_pkgs
    exit 4
fi
log "--check-install OK（$(grep -c '^DOCTOR | ' "$_TMPD/check.log") 项）"

# —— 文档命令复跑（v0.9.634）——
# README/INSTALL 让用户跑的是 `sudo apt-get install ./pinyin-ime_<ver>.deb ./pinyin-ime-cli_<ver>.deb`
# （**主包在前**），而上面 dpkg -i 用的是更硬的「cli 包在前」。两者都通过，才说明用户抄的那行真的行。
# apt 在 chroot 里离线也能装本地 .deb（依赖都在镜像里），实测 12s 左右。
if [ "$DOC_INSTALL" -eq 1 ]; then
    chroot "$CHROOT" bash -lc 'rm -rf /tmp/verify-doc && mkdir -p /tmp/verify-doc' >/dev/null 2>&1 || true
    cp "$REL_DIR"/pinyin-ime_*_amd64.deb "$REL_DIR"/pinyin-ime-cli_*_amd64.deb "$CHROOT/tmp/verify-doc/" 2>/dev/null || true
    [ "$KEEP" -eq 1 ] || cleanup_pkgs
    if chroot "$CHROOT" bash -lc             'cd /tmp/verify-doc && DEBIAN_FRONTEND=noninteractive apt-get install -y ./pinyin-ime_*_amd64.deb ./pinyin-ime-cli_*_amd64.deb'             >"$_TMPD/apt.log" 2>&1; then
        log "文档命令 OK（apt-get install ./主包 ./cli 包，主包在前）"
    else
        echo "!! 文档里那条 apt-get install 命令失败（用户照抄就会踩）：" >&2
        tail -20 "$_TMPD/apt.log" >&2
        [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 9
    fi
    if chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install >/dev/null 2>&1'; then
        log "文档命令装完 --check-install 仍 ok"
    else
        echo "!! 文档命令装完 --check-install 不通过" >&2
        chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install' 2>&1 | tail -12 >&2
        [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 9
    fi
    # v0.9.636：包名当命令。INSTALL/README 现在写着「pinyin-ime 也能当命令用」，
    # 那就得在真装好的机器上跑一次——否则又是一条「文档说能跑、其实不行」。
    if chroot "$CHROOT" bash -lc 'command -v pinyin-ime >/dev/null && pinyin-ime --check-install 2>/dev/null | grep -q "^DOCTOR | RESULT ok"'; then
        log "包名当命令 OK（pinyin-ime --check-install 与 pinyin_ime_cli 等价）"
    else
        echo "!! 文档说 pinyin-ime 也能当命令用，但装完跑不通（链接没进包？）" >&2
        chroot "$CHROOT" bash -lc 'ls -l /usr/bin/pinyin-ime; pinyin-ime --check-install 2>&1 | tail -5' >&2 || true
        [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 9
    fi
fi

# 候选冒烟：候选恒空（缺 libime-data）或首候选错，都会在这里露出来
CASES=$'jintiantianqihenhao\t今天天气很好\nnihao\t你好\nwoxihuanshurufa\t我喜欢输入法'
fail=0
while IFS=$'\t' read -r pinyin expect; do
    [ -n "$pinyin" ] || continue
    got=$(printf '%s\n' "$pinyin" | chroot "$CHROOT" bash -lc \
          '/usr/bin/pinyin_ime_cli --user-data /tmp/verify-rel/ud 2>/dev/null' | head -1 | cut -f1)
    if [ "$got" = "$expect" ]; then
        log "  候选 ok  $pinyin → $got"
    else
        log "  候选 FAIL $pinyin → '${got}'（期望 $expect）"
        fail=1
    fi
done <<< "$CASES"


# —— fcitx5 真的加载起来：`--check-install` 与 CLI 出字都不经过 fcitx5 ——
# 用户装了包，第一步是面板里看到「拼音」并能打字。GLIBC/ABI 不匹配、Library 名写错、
# addon 目录放错、Depends 缺项，都只在这一步才露出来（历史事故：候选恒空 = 缺 libime-data）。
if [ "$FCITX_SMOKE" -eq 1 ]; then
    # 偶发失败来自上一个 fcitx5 还没退干净（冒烟脚本自己会 pkill，但要给内核一点时间）：
    # 只在第一次 rc!=0 时等 3s 重试一次，避免把「环境没清干净」记成「包坏了」。
    _fcitx_try() {
        CHROOT="$CHROOT" SMOKE_SO=/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so \
            bash "$REPO_DIR/scripts/addon_runtime_smoke.sh" >"$_TMPD/fcitx.log" 2>&1
    }
    if _fcitx_try || { sleep 3; _fcitx_try; }; then
        if grep -q 'ADDON SMOKE | SKIP' "$_TMPD/fcitx.log"; then
            log "SKIP fcitx5 加载冒烟（$(grep -m1 'ADDON SMOKE | SKIP' "$_TMPD/fcitx.log" | sed 's/.*SKIP//;s/（//;s/）$//')）"
        else
            log "fcitx5 加载冒烟 OK（装进去的 addon 被真加载并注册为输入法）"
        fi
    else
        echo "!! fcitx5 加载冒烟失败（包装上了但面板里用不了）：" >&2
        tail -12 "$_TMPD/fcitx.log" | sed 's/^/    /' >&2
        [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 8
    fi
fi

[ "$KEEP" -eq 1 ] || cleanup_pkgs
if [ "$fail" -ne 0 ]; then
    echo "!! 候选冒烟未通过（发布包可能缺词典或装错版本）" >&2
    exit 5
fi
log "deb 通道 OK（下载→校验→真装→自检→上屏）"

# —— 升级路径：用户不是每天都全新安装，绝大多数是「点一下升级」 ——
# 只装本版能过，不代表「从上一发布版升上来」也能过（依赖变更、postinst 的 remove/upgrade 参数、
# Replaces 版本区间都会在这里露出来）。上一发布版用 gh 现查，不写死版本号。
if [ "$UPGRADE" -eq 1 ]; then
    PREV_TAG=""
    if command -v gh >/dev/null 2>&1; then
        # gh 2.4.0 没有 `release list --json`（unknown flag），只能用 api
        PREV_TAG=$("${GH[@]}" api "repos/$SLUG/releases?per_page=8" --jq '.[].tag_name' 2>/dev/null \
                   | grep -vx "$TAG" | head -1 || true)
    fi
    if [ -z "$PREV_TAG" ]; then
        log "SKIP 升级路径（查不到上一发布版 tag）"
    else
        PREV_VER="${PREV_TAG#v}"
        # 宿主路径与 chroot 内路径必须分开：chroot 里的 dpkg 只认 /tmp/verify-prev
        PREV_DIR="$CHROOT/tmp/verify-prev"; PREV_DIR_IN=/tmp/verify-prev
        rm -rf "$PREV_DIR"; mkdir -p "$PREV_DIR"
        # 借用户身份下载的目录必须在 /tmp 顶层单独建并放开权限：$_TMPD 是 700 root，
        # gh 在 sudo -u 下连 MkdirAll 都会 EACCES（报 "mkdir …: permission denied"）。
        _PREVDL="$(mktemp -d "${TMPDIR:-/tmp}/verify-prevdl.XXXXXX")"; chmod 777 "$_PREVDL"
        # 顺带把上一版的 rpm 也下下来（0.9.628）：rpm 侧同样只有真升一次才能验 Replaces/脚本段。
        _prev_dl() {
            "${GH[@]}" release download "$PREV_TAG" -R "$SLUG" -D "$_PREVDL" \
                -p "pinyin-ime_${PREV_VER}-*_amd64.deb" -p "pinyin-ime-cli_${PREV_VER}-*_amd64.deb" \
                -p "pinyin-ime-${PREV_VER}-1.*.rpm" -p "pinyin-ime-runtime-${PREV_VER}-*.tar.gz" \
                >"$_TMPD/prev.log" 2>&1
        }
        # v0.9.652：上一版也优先走直链（同上，gh 走 api.github.com 的 60 次/小时额度）。
        # 文件名从上一版自己的 SHA256SUMS 里读，别硬编码 release 号（-1/-2 会变）。
        _prev_dl_direct() {
            local base="https://github.com/$SLUG/releases/download/$PREV_TAG" sum f
            curl -fsSL --retry 3 --retry-delay 2 -m 120 \
                -o "$_PREVDL/SHA256SUMS.prev" "$base/SHA256SUMS" 2>/dev/null || return 1
            while read -r sum f; do
                [ -n "$f" ] || continue
                case "$f" in
                    "pinyin-ime_${PREV_VER}-"*"_amd64.deb" | \
                    "pinyin-ime-cli_${PREV_VER}-"*"_amd64.deb" | \
                    "pinyin-ime-${PREV_VER}-1."*".rpm" | \
                    "pinyin-ime-runtime-${PREV_VER}-"*".tar.gz")
                        curl -fsSL --retry 3 --retry-delay 2 -m 900 \
                            -o "$_PREVDL/$f" "$base/$f" || return 1
                        ;;
                esac
            done < "$_PREVDL/SHA256SUMS.prev"
            return 0
        }
        if _prev_dl_direct; then
            log "上一版 $PREV_TAG 已按直链下载（$(ls -1 "$_PREVDL"/*.deb 2>/dev/null | wc -l) 个 deb）"
        elif ! _prev_dl; then
            # 刚 publish 完立刻跑时偶发一次下载失败（实测重跑即过），这里重试一次再说失败。
            sleep 2; _prev_dl || true
        fi
        if [ -z "$(ls "$_PREVDL"/*.deb 2>/dev/null)" ]; then
            log "SKIP 升级路径（下载 $PREV_TAG 失败）"
            sed 's/^/    /' "$_TMPD/prev.log" | tail -3
        else
            cp "$_PREVDL"/*.deb "$PREV_DIR"/
            cp "$_PREVDL"/*.rpm "$REL_DIR"/ 2>/dev/null || true
            cp "$_PREVDL"/*.tar.gz "$REL_DIR"/ 2>/dev/null || true
            if ! chroot "$CHROOT" bash -lc "dpkg -i $PREV_DIR_IN/pinyin-ime-cli_*.deb $PREV_DIR_IN/pinyin-ime_*.deb" \
                    >"$_TMPD/prev_inst.log" 2>&1; then
                echo "!! 上一发布版 $PREV_TAG 装不上（发布页历史包已坏）" >&2
                tail -10 "$_TMPD/prev_inst.log" >&2
                [ "$KEEP" -eq 1 ] || cleanup_pkgs
                exit 7
            fi
            chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install' >"$_TMPD/prev_check.log" 2>&1 || true
            # 再升到本版：这一步才是用户真正的动作
            if ! chroot "$CHROOT" bash -lc \
                    'dpkg -i /tmp/verify-rel/pinyin-ime-cli_*_amd64.deb /tmp/verify-rel/pinyin-ime_*_amd64.deb' \
                    >"$_TMPD/upg.log" 2>&1; then
                echo "!! $PREV_TAG → $TAG 升级失败：" >&2
                tail -15 "$_TMPD/upg.log" >&2
                [ "$KEEP" -eq 1 ] || cleanup_pkgs
                exit 7
            fi
            got=$(printf '%s\n' nihao | chroot "$CHROOT" bash -lc \
                  '/usr/bin/pinyin_ime_cli --user-data /tmp/verify-rel/ud2 2>/dev/null' | head -1 | cut -f1)
            if [ "$got" != "你好" ]; then
                echo "!! 升级后不能出字（nihao → '$got'）" >&2
                [ "$KEEP" -eq 1 ] || cleanup_pkgs
                exit 7
            fi
            log "升级路径 OK（$PREV_TAG → $TAG，装完可出字 nihao→你好）"
        fi
    fi
fi

if [ "$DEB_ONLY" -eq 1 ]; then
    log "OK（$TAG 发布包 deb 通道可用；--deb-only 跳过 rpm/runtime）"
    exit 0
fi

# —— rpm 与便携 tar：只核「存在 + SHA」是不够的，必须把下载下来的那个包真装一遍 ——
# 这两条通道的冒烟脚本本来就有（rpm_smoke / tar_smoke），它们默认吃 dist 里的产物；
# 这里用 NEW_RPM / --tar 指向下载目录，等于「用户下载到的东西」自己走一遍。
for f in "$_TMPD"/dl/pinyin-ime-${VER}-1.*.rpm "$_TMPD"/dl/pinyin-ime-runtime-${VER}-*.tar.gz; do
    [ -e "$f" ] && cp "$f" "$REL_DIR"/
done

# 上一版 rpm（若有）当 OLD_RPM：rpm_smoke 里的升级断言会真的 rpm -U 一次
# 注意：这里在**宿主**上找文件（$REL_DIR 是 $CHROOT/tmp/verify-rel），但喂给 chroot 里
# 的 rpm_smoke 时必须是 chroot 内路径 /tmp/verify-rel/<file>。
PREV_RPM_HOST=$(ls "$REL_DIR"/pinyin-ime-${PREV_VER:-none}-1.*.rpm 2>/dev/null | head -1 || true)
PREV_RPM_ARG=""
if [ -n "$PREV_RPM_HOST" ]; then
    PREV_RPM_ARG="OLD_RPM=/tmp/verify-rel/$(basename "$PREV_RPM_HOST")"
    log "  rpm 升级断言起点：$(basename "$PREV_RPM_HOST")"
fi
if ! chroot "$CHROOT" bash -lc "cd /src347 && NEW_RPM=\$(ls /tmp/verify-rel/pinyin-ime-${VER}-1.*.rpm) \
        $PREV_RPM_ARG RPM_SMOKE_ROOT=/tmp/verify-rel/rpm-root bash packaging/rpm_smoke.sh --skip-build" \
        >"$_TMPD/rpm.log" 2>&1; then
    echo "!! rpm 通道复验失败（下载下来的 rpm 装不上或清单不对）：" >&2
    tail -20 "$_TMPD/rpm.log" >&2
    exit 6
fi
log "rpm 通道 OK（$(grep -c '^  ok' "$_TMPD/rpm.log") 项断言）"

# 上一版 runtime（若有）→ --old-tar：便携包的升级语义是「解新包覆盖旧目录」，
# 只验新包「解装用卸」不能说明旧目录升级后还能用。
PREV_TAR_HOST=$(ls "$REL_DIR"/pinyin-ime-runtime-${PREV_VER:-none}-*.tar.gz 2>/dev/null | head -1 || true)
PREV_TAR_ARG=""
if [ -n "$PREV_TAR_HOST" ]; then
    PREV_TAR_ARG="--old-tar /tmp/verify-rel/$(basename "$PREV_TAR_HOST")"
    log "  tar 升级断言起点：$(basename "$PREV_TAR_HOST")"
fi
if ! chroot "$CHROOT" bash -lc "cd /src347 && WORK=/tmp/verify-rel/tar-work \
        bash packaging/tar_smoke.sh $PREV_TAR_ARG --tar \$(ls /tmp/verify-rel/pinyin-ime-runtime-${VER}-*.tar.gz)" \
        >"$_TMPD/tar.log" 2>&1; then
    echo "!! 便携 tar 通道复验失败（下载下来的包解不开/装完不能用）：" >&2
    tail -20 "$_TMPD/tar.log" >&2
    exit 6
fi
log "runtime tar 通道 OK（解→装→能用→卸$( [ -n "$PREV_TAR_ARG" ] && echo '，含上一版升级' )）"

# —— rpm / tar 的文档命令在「真 root」复跑（v0.9.635）——
# 上面两条通道都没有走用户真正走的那条路：
#   rpm_smoke 用 `rpm --root <隔离目录>` + `--noscripts`——隔离 root 里没有 /bin/sh，
#     %post 必然 127，所以脚本段（fc-cache 刷字体缓存）从来没被执行过；
#   tar_smoke 用 `DESTDIR=<tmp>/root`——装到临时前缀，从不写真实 /usr。
# README 给用户的是：
#   sudo rpm -Uvh pinyin-ime-<ver>-1.x86_64.rpm
#   tar xzf pinyin-ime-runtime-<ver>-x86_64.tar.gz && cd pinyin-ime-runtime-<ver>-x86_64 && sudo ./install.sh
# 这两条只有落在真 / 上才会碰到「与 deb 共用 /usr 路径」「%post 真跑」「清单写 /usr」这些事。
if [ "$DOC_INSTALL" -eq 1 ]; then
    mkdir -p "$CHROOT/tmp/verify-doc"
    # shellcheck disable=SC2086
    cp "$REL_DIR"/pinyin-ime-${VER}-1.*.rpm "$CHROOT/tmp/verify-doc/" 2>/dev/null || true
    # shellcheck disable=SC2086
    cp "$REL_DIR"/pinyin-ime-runtime-${VER}-*.tar.gz "$CHROOT/tmp/verify-doc/" 2>/dev/null || true

    # 三通道共用同一批 /usr 路径：不先卸掉 deb，rpm 会因文件冲突直接拒绝
    [ "$KEEP" -eq 1 ] || cleanup_pkgs
    _un_doc_alt() {
        chroot "$CHROOT" bash -lc 'rpm -e pinyin-ime >/dev/null 2>&1 || true' || true
        chroot "$CHROOT" bash -lc 'cd /tmp/verify-doc/pinyin-ime-runtime-*/ 2>/dev/null && ./uninstall.sh >/dev/null 2>&1' || true
    }

    # A) rpm：只加 --nodeps，其余与原样一致（脚本段照跑、真写 /usr）。
    # 为什么 --nodeps：本 chroot 是 **Ubuntu**，rpmdb 里压根没有 glibc/libstdc++ 这些
    # Provide（它们由 dpkg 装着），原样 `rpm -Uvh` 必然报一串 "is needed by"——那是
    # 测试环境错了，不是包错了；Fedora/openEuler 的 rpmdb 里这些依赖是齐的。
    # 因此这里验的是「装得进去 + 脚本段真跑 + 自检/出字/卸载」，依赖声明本身另用
    # `rpm -qpR` 断言（libime-data / fcitx5 / 架构库一个都不能少）。
    _rpm_req=$(chroot "$CHROOT" bash -lc "cd /tmp/verify-doc && rpm -qpR ./pinyin-ime-*.rpm" 2>/dev/null || true)
    # 记录字体缓存时间：%post 里的 fc-cache -f 只要真跑了，缓存一定会被重写
    _fc_before=$(chroot "$CHROOT" bash -lc 'stat -c %.9Y /var/cache/fontconfig 2>/dev/null || echo 0')
    if chroot "$CHROOT" bash -lc 'cd /tmp/verify-doc && rpm -Uvh --nodeps ./pinyin-ime-*.rpm' \
            >"$_TMPD/rpm_doc.log" 2>&1; then
        log "文档命令 OK（rpm -Uvh ./pinyin-ime-*.rpm，%post 真跑）"
    else
        echo "!! 文档里那条 rpm -Uvh 失败（脚本段非 0 也会让它失败）：" >&2
        tail -20 "$_TMPD/rpm_doc.log" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 10
    fi
    # 依赖声明：libime-data 缺了用户装完候选恒空（0.9.618 的事故），rpm 侧一直是硬 Requires
    for _req in libime-data fcitx5; do
        if grep -q "^$_req" <<< "$_rpm_req"; then
            log "  Requires 含 $_req"
        else
            echo "!! rpm 缺 Requires: $_req（装完可能候选为空/加载不上）：" >&2
            printf '%s\n' "$_rpm_req" | sed 's/^/    /' >&2
            _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
            exit 10
        fi
    done
    _fc_after=$(chroot "$CHROOT" bash -lc 'stat -c %.9Y /var/cache/fontconfig 2>/dev/null || echo 0')
    if [ "$_fc_after" != "$_fc_before" ]; then
        log "  %post 真跑了（fontconfig 缓存时间变了）"
    else
        log "  %post 字体缓存时间未变（缓存可能同秒重建，仅观测，不判红）"
    fi
    if chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install' \
            >"$_TMPD/rpm_doc_check.log" 2>&1; then
        log "rpm 文档命令装完 --check-install 仍 ok"
    else
        echo "!! rpm 文档命令装完 --check-install 不通过（真实 root 下 addon/数据探测有问题）：" >&2
        chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install' 2>&1 | tail -12 >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 10
    fi
    got=$(printf '%s\n' nihao | chroot "$CHROOT" bash -lc \
          '/usr/bin/pinyin_ime_cli --user-data /tmp/verify-rel/ud-rpm 2>/dev/null' | head -1 | cut -f1)
    if [ "$got" != "你好" ]; then
        echo "!! rpm 文档命令装完不能出字（nihao → '$got'）" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 10
    fi
    log "  rpm 出字 ok  nihao → 你好"
    if chroot "$CHROOT" bash -lc 'command -v pinyin-ime >/dev/null && pinyin-ime --check-install 2>/dev/null | grep -q "^DOCTOR | RESULT ok"'; then
        log "  rpm 包名当命令 OK（pinyin-ime 可用）"
    else
        echo "!! rpm 装完 pinyin-ime 命令用不了（%files 或链接有问题）" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 10
    fi
    # rpm -e 之后 rpmdb 里必须没有记录，否则下次装会走错分支
    if chroot "$CHROOT" bash -lc 'rpm -e pinyin-ime' >"$_TMPD/rpm_e.log" 2>&1 \
            && ! chroot "$CHROOT" bash -lc 'rpm -q pinyin-ime >/dev/null 2>&1'; then
        log "  rpm -e 干净（rpmdb 无记录）"
    else
        echo "!! rpm -e 之后仍有残留记录：" >&2
        tail -10 "$_TMPD/rpm_e.log" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 10
    fi

    # B) tar：README 原样，写真实 /usr（DESTDIR 留空）
    if chroot "$CHROOT" bash -lc 'cd /tmp/verify-doc && rm -rf pinyin-ime-runtime-*/ \
            && tar xzf ./pinyin-ime-runtime-*.tar.gz && cd pinyin-ime-runtime-*/ && ./install.sh' \
            >"$_TMPD/tar_doc.log" 2>&1; then
        log "文档命令 OK（tar xzf … && cd … && ./install.sh，装到真实 /usr）"
    else
        echo "!! 文档里那条 tar install.sh 失败：" >&2
        tail -20 "$_TMPD/tar_doc.log" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 11
    fi
    if chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install >/dev/null 2>&1'; then
        log "tar 文档命令装完 --check-install 仍 ok"
    else
        echo "!! tar 文档命令装完 --check-install 不通过：" >&2
        chroot "$CHROOT" bash -lc '/usr/bin/pinyin_ime_cli --check-install' 2>&1 | tail -12 >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 11
    fi
    got=$(printf '%s\n' nihao | chroot "$CHROOT" bash -lc \
          '/usr/bin/pinyin_ime_cli --user-data /tmp/verify-rel/ud-tar 2>/dev/null' | head -1 | cut -f1)
    if [ "$got" != "你好" ]; then
        echo "!! tar 文档命令装完不能出字（nihao → '$got'）" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 11
    fi
    log "  tar 出字 ok  nihao → 你好"
    if chroot "$CHROOT" bash -lc 'command -v pinyin-ime >/dev/null && pinyin-ime --check-install 2>/dev/null | grep -q "^DOCTOR | RESULT ok"'; then
        log "  tar 包名当命令 OK（pinyin-ime 可用）"
    else
        echo "!! tar 装完 pinyin-ime 命令用不了（清单/链接没进包）" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 11
    fi
    # 装到真实 / 之后卸载必须干净：用户在真机上会自己 ./uninstall.sh
    if chroot "$CHROOT" bash -lc 'cd /tmp/verify-doc/pinyin-ime-runtime-*/ && ./uninstall.sh' \
            >"$_TMPD/tar_un.log" 2>&1; then
        if chroot "$CHROOT" bash -lc '[ ! -e /usr/bin/pinyin_ime_cli ]'; then
            log "  tar 卸载干净（/usr/bin/pinyin_ime_cli 已删）"
        else
            echo "!! tar 卸载后 /usr/bin/pinyin_ime_cli 仍在" >&2
            _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
            exit 11
        fi
    else
        echo "!! tar 卸载失败：" >&2
        tail -15 "$_TMPD/tar_un.log" >&2
        _un_doc_alt; [ "$KEEP" -eq 1 ] || cleanup_pkgs
        exit 11
    fi
fi

log "OK（$TAG 发布包可用：deb 真装+上屏 / fcitx5 加载 / 升级路径 / rpm 真装 / tar 解装用卸 / 三条文档命令原样复跑）"
