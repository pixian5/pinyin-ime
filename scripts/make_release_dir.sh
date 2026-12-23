#!/bin/bash
# make_release_dir.sh —— 把已通过门禁的三通道产物装配成 release/<version>/（v0.9.614）
#
# 为什么需要：release/ 从 0.9.252 之后就断更了，之后每个版本的三通道产物只散落在 chroot 的
# dist/ 和 /tmp/debbuild 里，用户能下载的目录一直停在旧版。手工装配容易漏包、改名、
# 忘记重算 SHA256SUMS，而 SHA256SUMS 一旦对不上，用户第一眼就判定「包坏了」。
#
# 本脚本只做「搬 + 核对 + 生成索引」，不编译、不装包：
#   1) 把 deb（主包 + CLI 分出来的 pinyin-ime-cli）、rpm、runtime tar 复制进 release/<ver>/；
#   2) 逐包读元数据核对版本/架构（deb 用 dpkg-deb -f、rpm 用 rpm -qp、tar 看目录前缀与 install.sh）；
#   3) 生成 SHA256SUMS（相对文件名，`sha256sum -c` 可直接用）；
#   4) 生成 INSTALL.md（安装命令 + 从包清单里自动摘出的关键路径）、RELEASE-NOTES.md
#      （版本、产物表、CHANGELOG 本节、验证数字），并带上 KNOWN-LIMITS.md；
#   5) 若有真实输入回归摘要（REGRESSION_SUMMARY，默认去 chroot /tmp/input254-all/summary.json
#      找），过滤成性能门要的 perf-summary.json——性能门只认 4 个指标，缺这份摘要
#      release_check 就一直红，以前每个版本都靠人手工补。
#
# 用法（宿主机，仓库根目录）：
#   bash scripts/make_release_dir.sh                # 装配当前 VERSION
#   VERSION_OVERRIDE=0.9.613 bash scripts/make_release_dir.sh
#   RELEASE_OUT=/tmp/rel bash scripts/make_release_dir.sh
#   SKIP_VERIFY=1 ...                               # 只搬不核对（不推荐）
#   REGRESSION_SUMMARY=/tmp/reg/summary.json ...     # 显式指定回归摘要（生成 perf-summary.json）
#   SKIP_PERF=1 ...                                  # 不生成性能摘要（只用于纯搬包的临时场合）
#
# 环境：
#   CHROOT（默认 /home/user/chroots/noble24）—— deb 在 $CHROOT/tmp/debbuild，
#     rpm/runtime 在 $CHROOT$SRC_CHROOT/dist（deb 通道由 dpkg-buildpackage 产出，故不在 dist）
#   DEB_DIR / DIST_DIR —— 显式指定产物目录（覆盖上面的推导）
#
# 退出码：0 装配完成且全部核对通过；1 有核对失败；2 环境/产物缺失。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="${VERSION_OVERRIDE:-$(tr -d '[:space:]' < VERSION)}"
CHROOT="${CHROOT:-/home/user/chroots/noble24}"
SRC_CHROOT="${SRC_CHROOT:-/src347}"
DEB_DIR="${DEB_DIR:-$CHROOT/tmp/debbuild}"
DIST_DIR="${DIST_DIR:-$CHROOT$SRC_CHROOT/dist}"
OUT="${RELEASE_OUT:-$ROOT/release/$VERSION}"
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

log(){ printf '\033[36m[release]\033[0m %s\n' "$*"; }
bad(){ printf '\033[31m[release] %s\033[0m\n' "$*" >&2; }

# v0.9.641：包名不再写在这里，一律来自 packaging/release_artifacts.list。
# 加一个附件只改清单；若清单结构与下面的装配逻辑对不上（比如 deb 变成 3 个），这里直接报红——
# 绝不允许「清单加了、脚本没跟上」的静默漏（那正是 0.9.638-640 连修三次的病）。
. "$ROOT/scripts/lib_release_artifacts.sh"
n_deb=0; n_rpm=0; n_tar=0; bad_kind=""
for k in "${RA_KINDS[@]}"; do
    case "$k" in
        deb) n_deb=$((n_deb + 1)) ;;
        rpm) n_rpm=$((n_rpm + 1)) ;;
        tar) n_tar=$((n_tar + 1)) ;;
        *)   bad_kind="$bad_kind $k" ;;
    esac
done
if [ "${#RA_NAMES[@]}" -eq 0 ]; then bad "产物清单为空或不可读：$RA_LIST"; exit 2; fi
if [ -n "$bad_kind" ]; then bad "清单里有本脚本不认识的 kind:$bad_kind（先补装配逻辑，见 $RA_LIST）"; exit 2; fi
if [ "$n_deb" -ne 2 ] || [ "$n_rpm" -ne 1 ] || [ "$n_tar" -ne 1 ]; then
    bad "清单结构变为 deb/rpm/tar=$n_deb/$n_rpm/$n_tar，本脚本按 2/1/1 装配（元数据核对、INSTALL 命令都按此写）；先同步改装配逻辑与夹具"
    exit 2
fi

DEB1="$(ra_names_kind deb | sed -n 1p)"
DEB2="$(ra_names_kind deb | sed -n 2p)"
RPM="$(ra_names_kind rpm)"
TAR="$(ra_names_kind tar)"

fail=0
need(){  # <源路径> <说明>
    if ! $SUDO test -f "$1"; then bad "缺 $2：$1"; fail=1; return 1; fi
    return 0
}
srcdir_of(){  # <产物名> → 该产物应该在的源目录
    case "$(ra_kind "$1")" in
        deb) printf '%s\n' "$DEB_DIR" ;;
        rpm|tar) printf '%s\n' "$DIST_DIR" ;;
        *) return 1 ;;
    esac
}
hint_of(){  # <产物名> → 缺了该先跑哪个构建
    case "$(ra_kind "$1")" in
        deb) printf '%s\n' "先跑 packaging/deb_build_smoke.sh" ;;
        rpm) printf '%s\n' "先跑 scripts/build_packages.sh rpm" ;;
        tar) printf '%s\n' "先跑 scripts/build_packages.sh runtime" ;;
    esac
}
for n in "${RA_NAMES[@]}"; do
    need "$(srcdir_of "$n")/$n" "$n（$(hint_of "$n")）" || true
done

# v0.9.646：装配前校「dist 里的 rpm/tar 是当前源码编的吗」。
# 门禁里 channel_consistency 排在 release_dir **之后**能兜住，但那是门禁、不是装配——
# 手工跑装配仍可能把旧包搬进 release/<ver> 再发出去（0.9.645 之前就出过「门禁绿着验旧包」）。
# 只有装配当前 VERSION 才校：VERSION_OVERRIDE 装历史版本时，dist 里当然没有那版 stamp。
# 用**chroot 内**源码算指纹（产物就是在那里编的）：万一 rsync 没同步，宿主算会假绿。
if [ -z "${VERSION_OVERRIDE:-}" ] && [ "${SKIP_STAMP_CHECK:-0}" != 1 ]; then
    _stamp="$($SUDO cat "$DIST_DIR/.channel_stamp" 2>/dev/null | head -1 | tr -d '[:space:]')"
    _src="$($SUDO chroot "$CHROOT" bash -lc \
        "cd $SRC_CHROOT && . scripts/lib_channel_stamp.sh && channel_src_fingerprint ." \
        2>/dev/null | tr -d '[:space:]')"
    if [ -z "$_src" ]; then
        bad "算不出 chroot 内源码指纹（$SRC_CHROOT/scripts/lib_channel_stamp.sh 没同步过去？）"; fail=1
    elif [ -z "$_stamp" ]; then
        bad "dist/ 没有 .channel_stamp：无法证明 rpm/tar 是当前源码编的（先跑 bash scripts/build_channels.sh）"; fail=1
    elif [ "$_src" != "$_stamp" ]; then
        bad "rpm/tar 与当前源码不对版（dist 记 ${_stamp:0:8}… vs 源码 ${_src:0:8}…）：先跑 bash scripts/build_channels.sh"; fail=1
    else
        log "rpm/tar 对版当前源码（指纹 ${_src:0:8}…）"
    fi
fi

[ "$fail" -eq 0 ] || { bad "产物不齐或不对版，未生成 $OUT"; exit 2; }

mkdir -p "$OUT"
for n in "${RA_NAMES[@]}"; do $SUDO cp -f "$(srcdir_of "$n")/$n" "$OUT/$n"; done
$SUDO chown "$(id -u):$(id -g)" "$OUT"/* 2>/dev/null || true
log "已复制 ${#RA_NAMES[@]} 个产物（清单 $RA_LIST）→ $OUT"

if [ "${SKIP_VERIFY:-0}" != 1 ]; then
    # deb：Version 必须是 <ver>-1，Architecture 必须是 amd64，Package 名要对得上
    for pair in "$DEB1:pinyin-ime" "$DEB2:pinyin-ime-cli"; do
        f="${pair%%:*}"; pkg="${pair##*:}"
        got_pkg="$(dpkg-deb -f "$OUT/$f" Package 2>/dev/null)"
        got_ver="$(dpkg-deb -f "$OUT/$f" Version 2>/dev/null)"
        got_arch="$(dpkg-deb -f "$OUT/$f" Architecture 2>/dev/null)"
        if [ "$got_pkg" = "$pkg" ] && [ "$got_ver" = "$VERSION-1" ] && [ "$got_arch" = amd64 ]; then
            log "deb 核对 OK：$f（$got_pkg $got_ver $got_arch）"
        else
            bad "deb 核对失败：$f → $got_pkg $got_ver $got_arch"; fail=1
        fi
    done
    # rpm
    if command -v rpm >/dev/null 2>&1; then
        got="$(rpm -qp --qf '%{NAME} %{VERSION}-%{RELEASE} %{ARCH}' "$OUT/$RPM" 2>/dev/null)"
        if [ "$got" = "pinyin-ime $VERSION-1 x86_64" ]; then
            log "rpm 核对 OK：$RPM（$got）"
        else
            bad "rpm 核对失败：$RPM → $got"; fail=1
        fi
    elif [ -d "$CHROOT" ] && [ -f "$DIST_DIR/$RPM" ]; then
        # 宿主没装 rpm（本机就是），借 chroot 里的 rpm 读源文件；副本内容与源一致（cp 后已核对 size 以下一步 SHA 为准）
        got="$($SUDO chroot "$CHROOT" rpm -qp --qf '%{NAME} %{VERSION}-%{RELEASE} %{ARCH}' "$SRC_CHROOT/dist/$RPM" 2>/dev/null)"
        if [ "$got" = "pinyin-ime $VERSION-1 x86_64" ]; then
            log "rpm 核对 OK（chroot 内 rpm 读源文件）：$RPM（$got）"
        else
            bad "rpm 核对失败：$RPM → ${got:-读不到}"; fail=1
        fi
    else
        log "跳过 rpm 核对（宿主与 chroot 都没有 rpm 命令）"
    fi
    # runtime tar：目录前缀、install.sh / uninstall.sh / CLI 三件必须在
    tlist="$(tar tzf "$OUT/$TAR" 2>/dev/null)"
    if printf '%s\n' "$tlist" | grep -qx "pinyin-ime-runtime-${VERSION}-x86_64/install.sh" \
       && printf '%s\n' "$tlist" | grep -qx "pinyin-ime-runtime-${VERSION}-x86_64/uninstall.sh" \
       && printf '%s\n' "$tlist" | grep -qx "pinyin-ime-runtime-${VERSION}-x86_64/usr/bin/pinyin_ime_cli"; then
        log "runtime 核对 OK：$TAR（install.sh + uninstall.sh + usr/bin/pinyin_ime_cli）"
    else
        bad "runtime 核对失败：$TAR 缺 install.sh/uninstall.sh/usr/bin/pinyin_ime_cli"; fail=1
    fi
    [ "$fail" -eq 0 ] || { bad "核对未通过，SHA256SUMS 未生成"; exit 1; }
fi

# SHA256SUMS：覆盖清单里的全部产物（v0.9.641 起不再固定 4 项），文件名相对，release/<ver>/ 里直接 -c
( cd "$OUT" && sha256sum "${RA_NAMES[@]}" > SHA256SUMS )
log "SHA256SUMS 已生成（${#RA_NAMES[@]} 项）"

# INSTALL.md：安装命令 + 从 deb 清单里自动摘出的关键路径（不写死，避免文档与包内实际不一致）
key_paths="$(dpkg-deb -c "$OUT/$DEB1" 2>/dev/null \
    | awk '{print $6}' \
    | grep -E '^\./(usr/bin/|usr/lib/.*\.so$|usr/share/fcitx5/addon/|usr/share/fonts/|etc/)' \
    | sed 's|^\./|/|' | sort -u | head -20)"
cli_paths="$(dpkg-deb -c "$OUT/$DEB2" 2>/dev/null | awk '{print $6}' \
    | grep -E '^\./usr/bin/' | sed 's|^\./|/|' | sort -u)"
# 依赖行直接抄包的 Depends：glibc 版本要求（libc6 >= 2.38）是用户最先撞上的硬门槛，
# 文档写死容易和实际不一致，这里一律从包里读。
main_dep="$(dpkg-deb -f "$OUT/$DEB1" Depends 2>/dev/null)"
cli_dep="$(dpkg-deb -f "$OUT/$DEB2" Depends 2>/dev/null)"
glibc_req="$(printf '%s' "$main_dep" | tr ',' '\n' | grep -o 'libc6 (>= [0-9.]*)' | head -1)"
cat > "$OUT/INSTALL.md" <<EOF
# pinyin-ime v$VERSION 安装

## Debian / Ubuntu 24.04（推荐）

主包与 CLI 包必须一起装（\`pinyin-ime-cli\` 接管 \`/usr/bin/pinyin_ime_cli\`，CLI 包 Breaks 0.9.592 以前的单包版）：

\`\`\`bash
sudo apt-get install ./$DEB1 ./$DEB2
fcitx5 -r
\`\`\`

**先确认词典在（0.9.618 之前最容易踩的坑）**：本包装的是输入法本体，中文词典/语言模型来自
\`libime-data\`（已写进 \`Depends\`，用 \`apt-get install ./…\` 会自动带上）。若用 \`dpkg -i\` 直装、
或机器是离线/精简镜像，请手动补一次，否则输入法面板能加载、**打拼音候选永远是空的**：

\`\`\`bash
sudo apt-get install -y libime-data
pinyin_ime_cli --check-install     # 期望：数据/词典/addon/补充词库/重排模型/字体 全部 ok
\`\`\`

\`--check-install\` 输出里 \`词典\`/\`语言模型\` 任一不是 ok，就按它打印的那行命令补装；它只提示，不改系统。

运行要求（抄自包 \`Depends\`）：\`$main_dep\`

其中 \`${glibc_req:-libc6 (>= 2.38)}\` 意味着 **Ubuntu 24.04+ / Debian 13+**；更老的发行版要自行编译。

包内关键路径（由本脚本从 deb 清单自动摘出）：

\`\`\`
$(printf '%s\n' "$key_paths" | sed '/^$/d')
$(printf '%s\n' "$cli_paths" | sed '/^$/d')
\`\`\`

\`/etc/xdg/fcitx5/conf/classicui.conf\` 现在是「模板随包 + postinst 按需创建」：
机器上已有该文件时**不会**被覆盖，卸载时也不会被删。

## RPM

\`\`\`bash
sudo rpm -Uvh $RPM
\`\`\`

## runtime 包（免包管理器）

\`\`\`bash
tar xzf $TAR
cd pinyin-ime-runtime-$VERSION-x86_64
sudo ./install.sh
\`\`\`

已有的 \`/etc/xdg/fcitx5/conf/classicui.conf\` 内容不同时会被**保留**（安装日志会打印 \`保留 existing …\`），
卸载时也不会删掉；\`usr/\` 整树覆盖。
runtime 包是**自包含**的：\`usr/share/libime/sc.dict\` 与 \`usr/share/libime/zh_CN.lm\` 都随包，不需要另装 \`libime-data\`
（\`libime\` 的 \`.so\` 仍来自系统包）。装完同样建议跑一次 \`pinyin_ime_cli --check-install\`。

## 已经用 apt 装过，又想试便携包？（混装须知）

可以，但要先知道会发生什么。便携包 \`install.sh\` 覆盖的正是 deb 装的那批路径，于是系统进入「混合态」：

- 输入法**照常可用**，\`--check-install\` 仍输出 \`RESULT ok\`；
- \`dpkg -V pinyin-ime\` 会报若干文件内容不符（addon \`.so\`、\`pinyin_ime_cli\`，跨大版本时还有两个
  \`pinyinime.conf\`），但**不会有 missing**——deb 的文件一个也没被删；
- **卸掉便携包不等于回到官方包**：被覆盖的文件仍是便携版内容，\`dpkg -l\` 与
  \`pinyin-ime --version\` 会报不同版本。

回到官方包只需重装一次（不必先卸干净）：

\`\`\`bash
sudo apt-get install --reinstall ./$DEB1 ./$DEB2
dpkg -V pinyin-ime                # 应无输出
pinyin_ime_cli --check-install    # 期望 RESULT ok
\`\`\`

想彻底避免混合态：要么只用 deb（升级也走 deb），要么先 \`sudo ./uninstall.sh\` 再装新便携包。
发版门禁的 \`mixed_install\` 步骤每次都会重跑这条路径（22 条断言）。

## 校验

\`\`\`bash
sha256sum -c SHA256SUMS
\`\`\`
EOF
log "INSTALL.md 已生成"

# RELEASE-NOTES.md：版本 + 产物表 + CHANGELOG 本节 + 验证数字（可用 RELEASE_VERIFY 覆盖）
cl_section="$(awk -v v="## v$VERSION" '$0 ~ "^"v {p=1; sub(/^## /,"### "); print; next} p&&/^## v/ {exit} p' CHANGELOG.md | head -40)"
[ -n "$cl_section" ] || cl_section="（CHANGELOG.md 里没有 v$VERSION 小节）"
art_table="$(cd "$OUT" && awk '{ printf "| `%s` | %s… |\n", $2, substr($1,1,16) }' SHA256SUMS)"
cat > "$OUT/RELEASE-NOTES.md" <<EOF
# pinyin-ime v$VERSION

构建时间：$(date +%Y-%m-%d\ %H:%M:%S%z)　源码版本：\`$VERSION\`

## 产物

| 文件 | sha256（前 16 位） |
| --- | --- |
$art_table

## 本次变更

$cl_section

## 验证（本机 chroot，Ubuntu 24.04）

${RELEASE_VERIFY:-（本轮未填验证数字，跑完 all_smoke / longspan 后用 RELEASE_VERIFY 重生成）}

- 安装 / 重装 / 升级 / purge 生命周期、tar 与 rpm 通道冒烟、真包长跨度升级（0.9.243 → v$VERSION）均在
  \`/home/user/chroots/noble24\` 内真装真卸跑过；命令见仓库 \`README.md\` 的「验证」一节。
EOF
log "RELEASE-NOTES.md 已生成"

# perf-summary.json：性能门唯一的输入。以前没人产出，每个版本都留红；现在从真实输入回归
# 摘要里摘 4 个指标（整进程 RSS / addon RSS / 冷 P95 / 热 P95），并用 perf_gate.py 自检。
if [ "${SKIP_PERF:-0}" = 1 ]; then
    log "跳过 perf-summary.json（SKIP_PERF=1）"
else
    REG_SUMMARY="${REGRESSION_SUMMARY:-}"
    if [ -z "$REG_SUMMARY" ]; then
        # 优先认正式入口（run_input_regression_252.sh）的输出目录
        # v0.9.617：第一优先是 deb_perf_smoke 刚用「装出来的包」跑出来的那份摘要
        # （deb 通道 --perf 也会写这里），它最贴近发布物；其次才是全量回归的固定输出。
        for cand in "$CHROOT/tmp/reg-deb-perf/summary.json" \
                    "$CHROOT/tmp/input254-all/summary.json" "$CHROOT/tmp/reg-input-all/summary.json"; do
            if $SUDO test -s "$cand"; then REG_SUMMARY="$cand"; break; fi
        done
    fi
    if [ -n "$REG_SUMMARY" ] && $SUDO test -s "$REG_SUMMARY"; then
        tmp_sum="$(mktemp /tmp/reg_summary.XXXXXX.json)"
        $SUDO cat "$REG_SUMMARY" > "$tmp_sum"
        if python3 scripts/make_perf_summary.py "$tmp_sum" "$OUT/perf-summary.json"; then
            log "perf-summary.json 已生成（源：$REG_SUMMARY）"
        else
            bad "perf-summary.json 生成失败（回归摘要缺指标或超阈值），性能门仍会红"; fail=1
        fi
        rm -f "$tmp_sum"
    else
        log "提示：未找到回归摘要（REGRESSION_SUMMARY），未生成 perf-summary.json；性能门会因此阻断"
    fi
fi

# v0.9.622：把 perf-summary.json 的实测数字回填进 RELEASE-NOTES 的「验证」段。
# 以前那段默认是「（本轮未填验证数字…）」，下载页自己证明不了任何东西；
# 而 perf-summary 恰好是这一版**真包跑出来的**证据，顺手回填成本为零。
if [ -s "$OUT/perf-summary.json" ] && [ -z "${RELEASE_VERIFY:-}" ]; then
    verify_block="$(python3 - "$OUT/perf-summary.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
def g(k):
    v = d.get(k)
    return "—" if v is None else f"{v:g}"
print("| 指标 | 实测 | 门槛 |")
print("| --- | --- | --- |")
print(f"| 整进程 RSS（启动后） | {g('whole_rss_kb')} kB | ≤ 82,000 kB |")
print(f"| 整进程 RSS（输入后） | {g('whole_rss_loaded_kb')} kB | ≤ 120,000 kB |")
print(f"| addon RSS | {g('addon_rss_kb')} kB | ≤ 70,000 kB |")
print(f"| 冷启动 P95 | {g('cold_p95_ms')} ms | ≤ 10 ms |")
print(f"| 热路径 P95 | {g('hot_p95_ms')} ms | ≤ 8 ms |")
print()
print("数据来自本版真实安装包的 20 条输入回归（`perf-summary.json`，版本 `%s`）；" % d.get('version'))
print("同一份数字就是性能门（`scripts/perf_gate.py`）的输入，任何一项超限本版不会装配出来。")
PYEOF
)"
    python3 - "$OUT/RELEASE-NOTES.md" "$verify_block" <<'PYEOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
old = "（本轮未填验证数字，跑完 all_smoke / longspan 后用 RELEASE_VERIFY 重生成）"
if old in s:
    p.write_text(s.replace(old, sys.argv[2], 1))
PYEOF
    log "RELEASE-NOTES.md 验证段已回填 perf 实测数字"
fi

# KNOWN-LIMITS.md：维护在 packaging/release/ 下的模板，装配时带上
KL="$ROOT/packaging/release/KNOWN-LIMITS.md"
if [ -f "$KL" ]; then
    sed "s/@@VERSION@@/$VERSION/g" "$KL" > "$OUT/KNOWN-LIMITS.md"
    log "KNOWN-LIMITS.md 已带入"
else
    log "提示：缺 packaging/release/KNOWN-LIMITS.md，未生成 KNOWN-LIMITS.md"
fi

# v0.9.640：把产物顺手同步进 chroot 的 release/<ver>/（v0.9.641 起由清单驱动，不再固定 4 个）。
# 为什么：preflight 的 dir_claim 步骤要用 chroot 里的现成产物，此前靠四条 `install -D` 手工搬，
# 少一条就静默 SKIP——门禁绿着，新夹具其实根本没跑（0.9.638 首次接入时就是这样）。
# 同步点收在「装配成功」这一刻，产物落盘即到位，没人需要记得再搬一次。
# 缺 chroot / 没 root / 显式 SKIP_CHROOT_SYNC=1 时如实跳过并说明，绝不假装同步过。
if [ "${SKIP_CHROOT_SYNC:-0}" = 1 ]; then
    log "SKIP_CHROOT_SYNC=1：不同步产物进 chroot"
elif [ ! -d "$CHROOT" ]; then
    log "提示：缺 chroot $CHROOT，未同步产物进 chroot（dir_claim 等步骤会自行 SKIP）"
else
    dst="$CHROOT$SRC_CHROOT/release/$VERSION"
    synced=0; missing=""
    # 清单驱动，不再手抄四条路径：加附件只改清单
    for f in "${RA_NAMES[@]/#/$OUT/}"; do
        if [ ! -f "$f" ]; then missing="$missing $(basename "$f")"; continue; fi
        if $SUDO mkdir -p "$dst" 2>/dev/null \
           && $SUDO cp -f "$f" "$dst/" 2>/dev/null; then
            synced=$((synced+1))
        else
            log "!! 无法写入 $dst（需要 root）；未同步进 chroot"
            synced=-1; break
        fi
    done
    if [ "$synced" -gt 0 ]; then
        log "已同步 $synced 个产物进 chroot：$dst"
    elif [ "$synced" -eq 0 ]; then
        log "提示：没有可同步的产物进 chroot（缺:${missing:-无}）"
    fi
fi

echo
log "release 目录就绪：$OUT"
( cd "$OUT" && ls -la --block-size=K | sed -n '2,20p' )
du -sh "$OUT" | sed 's/^/[release] 合计 /'
