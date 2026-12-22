#!/usr/bin/env bash
# deb_perf_smoke.sh — 「装出来的 addon」也要能测到性能（v0.9.616）
#
# 为什么需要：0.9.615 修的是 deb 打包链接选项 `-Wl,-Bsymbolic-functions` 打死 LD_PRELOAD 探针，
# 症状是「功能 20/20 全对、延迟永远 0 样本」。当时是靠人工装包 + 手工挂 /proc 才发现的。
# 只要有人改 `packaging/debian/rules`（或换了 dpkg 版本重新带回该选项），这个坑就会静默复发，
# 而所有功能型冒烟仍然全绿 —— 所以必须有一条「用装出来的 .so 跑真实输入并断言有样本」的自动门。
#
# 做的事（宿主运行）：
#   1) 同步仓库到 chroot，dpkg -i 装本版两枚 deb（默认会先卸同版本再装，避免跑旧 .so）；
#   2) 在 chroot 里编探针，然后在 mount namespace 内挂 /proc 跑 20 条真实输入回归；
#   3) 断言：功能 20/20、gate_samples > 0、perf-summary 四键齐全且 perf_gate 通过；
#   4) 默认卸包复原（--keep 可保留，便于手工复现）。
#
# 用法：
#   bash packaging/deb_perf_smoke.sh                # 装 → 跑 → 断言 → 卸
#   bash packaging/deb_perf_smoke.sh --keep         # 跑完保留安装状态
#   bash packaging/deb_perf_smoke.sh --skip-install  # 复用已装的包，只跑回归
#   bash packaging/deb_perf_smoke.sh --skip-install --no-uninstall  # 跑完保留安装（被别的脚本串联时用）
#   DEB_DIR=/tmp/debbuild REG_TIMEOUT=1200 ...      # 覆盖产物目录与超时
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、SRC_CHROOT（默认 /src347）、
#       DEB_DIR（默认 $CHROOT/tmp/debbuild）、ARCH_DEB（默认 amd64）
# 退出码：0 全通过；1 断言失败（含「0 样本」）；2 环境/产物缺失。
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 2

CHROOT=${CHROOT:-/home/user/chroots/noble24}
SRC_CHROOT=${SRC_CHROOT:-/src347}
DEB_DIR=${DEB_DIR:-$CHROOT/tmp/debbuild}
VER=$(tr -d '[:space:]' < VERSION)
ARCH=${ARCH_DEB:-amd64}
REG_TIMEOUT=${REG_TIMEOUT:-1200}
REG_OUT=${REG_OUT:-/tmp/input254-deb-perf}

KEEP=0
SKIP_INSTALL=0
NO_UNINSTALL=0   # --no-uninstall：调用方（deb_build_smoke --perf）装完还要接着用，别卸
for a in "$@"; do
    case "$a" in
        --keep) KEEP=1 ;;
        --skip-install) SKIP_INSTALL=1 ;;
        --no-uninstall) NO_UNINSTALL=1 ;;
        *) echo "未知参数: $a" >&2; exit 2 ;;
    esac
done

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

MAIN="$DEB_DIR/pinyin-ime_${VER}-1_${ARCH}.deb"
CLI="$DEB_DIR/pinyin-ime-cli_${VER}-1_${ARCH}.deb"
# 宿主路径 vs chroot 内路径不是一回事：DEB_DIR 默认是 "$CHROOT/tmp/debbuild"，
# 在 chroot 里执行 dpkg 时得去掉 $CHROOT 前缀（踩过：chroot 内报 cannot access
# /home/user/chroots/noble24/tmp/debbuild/... No such file）。
MAIN_IN=${MAIN#"$CHROOT"}
CLI_IN=${CLI#"$CHROOT"}
ADDON=/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so

ok_n=0; fail_n=0; skip_n=0
ok()   { ok_n=$((ok_n+1));   printf '  ok   %s\n' "$1"; }
bad()  { fail_n=$((fail_n+1)); printf '  FAIL %s\n' "$1"; }
skip() { skip_n=$((skip_n+1)); printf '  SKIP %s\n' "$1"; }
log()  { printf '\n[DEB PERF] %s\n' "$1"; }

in_chroot() { $SUDO chroot "$CHROOT" bash -lc "$1"; }

echo "DEB PERF SMOKE | 版本 $VER | chroot $CHROOT | 回归超时 ${REG_TIMEOUT}s"

[ -d "$CHROOT" ] || { echo "!! 缺 chroot $CHROOT" >&2; exit 2; }
[ -s "$MAIN" ] || { echo "!! 缺 $MAIN（先跑 packaging/deb_build_smoke.sh）" >&2; exit 2; }
[ -s "$CLI" ]  || { echo "!! 缺 $CLI" >&2; exit 2; }

PERF_TMP=$(mktemp -d /tmp/deb-perf-smoke.XXXXXX) || { echo "!! mktemp 失败" >&2; exit 2; }
# 保留模式下手动排障要看日志；否则收尸
trap '[ "$KEEP" = 1 ] || rm -rf "$PERF_TMP"' EXIT
L_INSTALL="$PERF_TMP/install.log"; L_REG="$PERF_TMP/regression.log"

# ① 同步源码（chroot 里的 regression 脚本/探针源码必须与本版一致，否则测的是旧脚本）
if [ "$SKIP_INSTALL" = 1 ]; then
    log "跳过安装（--skip-install），沿用 chroot 里已装的包"
else
    log "同步源码并安装 deb"
    t0=$(date +%s)
    $SUDO rsync -a --exclude .git --exclude 'cpp/build' --exclude 'cpp/build-*' \
        --exclude 'fcitx5-addon/build' --exclude 'fcitx5-addon/build-*' \
        --exclude 'dist' --exclude 'release' \
        "$ROOT/" "$CHROOT$SRC_CHROOT/" || { echo "!! rsync 失败" >&2; exit 2; }
    # 同版本重装必须显式 -i：apt 认为「已是最新」时不会覆盖 .so，就会拿旧二进制测性能（历史踩过）
    if in_chroot "DEBIAN_FRONTEND=noninteractive dpkg -i --auto-deconfigure --force-confold $MAIN_IN $CLI_IN" \
            >"$L_INSTALL" 2>&1; then
        ok "$(( $(date +%s) - t0 ))s 装包成功（dpkg -i 两枚 deb）"
    elif grep -q 'dpkg frontend lock was locked' "$L_INSTALL"; then
        # 常见于 all_smoke / longspan 同时在跑：两个进程抢 chroot 的 dpkg 锁。
        # 明确说出来，别让人以为是包坏了。
        bad "装包失败：chroot dpkg 锁被其它进程占用（all_smoke/longspan 正在跑？）"
        grep -o 'locked by another process with pid [0-9]*' "$L_INSTALL" | head -1 | sed 's/^/     /'
        printf 'DEB PERF SMOKE | 失败（dpkg 锁冲突，稍后重跑）\n'; exit 2
    else
        bad "装包失败，见 $L_INSTALL"; tail -5 "$L_INSTALL" | sed 's/^/     /'
        printf 'DEB PERF SMOKE | 失败（装包）\n'; exit 1
    fi
fi

# ② 装的确实是本版：addon 在位 + conf 版本对得上（拿错 .so 测出来的数字没有意义）
log "核对已装的 addon"
if in_chroot "test -s $ADDON"; then
    size=$(in_chroot "stat -c %s $ADDON 2>/dev/null")
    ok "addon 在位 $ADDON（${size}B）"
else
    bad "缺 $ADDON"
fi
conf_ver=$(in_chroot "grep -h '^Version=' /usr/share/fcitx5/addon/pinyinime.conf 2>/dev/null | tr -d '[:space:]' | cut -d= -f2")
if [ "$conf_ver" = "$VER" ]; then
    ok "addon conf Version=$conf_ver 与 VERSION 一致"
else
    bad "addon conf Version='$conf_ver' 与 VERSION=$VER 不一致"
fi
# 打包链接选项自检：带 -Bsymbolic-functions 的 .so 会让探针永远 0 样本，
# 这里先看结论（构建时是否被 strip 掉），比跑完 6 分钟再发现要快得多。
rules_strip=$(grep -c 'DEB_LDFLAGS_STRIP' packaging/debian/rules 2>/dev/null || echo 0)
if [ "$rules_strip" -gt 0 ]; then
    ok "packaging/debian/rules 仍带 DEB_LDFLAGS_STRIP（探针注入前提）"
else
    bad "packaging/debian/rules 缺 DEB_LDFLAGS_STRIP —— addon 会被 -Bsymbolic-functions 打死探针"
fi

# ③ 编探针 + 挂 /proc 跑 20 条真实输入
log "编译探针并跑 20 条真实输入（约 5-7 分钟）"
if ! in_chroot "cd $SRC_CHROOT && bash scripts/build_latency_probe.sh /tmp/probe_debperf.so" \
        >"$PERF_TMP/probe_build.log" 2>&1; then
    bad "探针编译失败，见 $PERF_TMP/probe_build.log"
    tail -5 "$PERF_TMP/probe_build.log" | sed 's/^/     /'
    printf 'DEB PERF SMOKE | 失败（探针编译）\n'; exit 1
fi
ok "探针已编译 /tmp/probe_debperf.so（chroot 内）"

t1=$(date +%s)
# chroot 默认没有 /proc 挂载；只能在 mount namespace 里 --rbind，退出即恢复。
# PINYIN_ADDON_DIR 必须清掉：指错会让 dlopen(RTLD_NOLOAD) 找不到已装的 .so。
$SUDO unshare -m bash -c "mount --rbind /proc $CHROOT/proc; chroot $CHROOT bash -lc \
    'cd $SRC_CHROOT && unset PINYIN_ADDON_DIR && PINYIN_GATE_PROBE=/tmp/probe_debperf.so \
     timeout $REG_TIMEOUT bash scripts/run_input_regression_252.sh $REG_OUT'" \
    >"$L_REG" 2>&1
reg_rc=$?
reg_s=$(( $(date +%s) - t1 ))
echo "     回归退出码 $reg_rc，耗时 ${reg_s}s，日志 $L_REG"
if [ "$reg_rc" -eq 0 ]; then
    ok "真实输入回归通过（${reg_s}s）"
else
    bad "真实输入回归失败（rc=$reg_rc）；grep FAIL 见下"
    grep -E '^FAIL|^\[.*rc=' "$L_REG" | head -8 | sed 's/^/     /'
fi

# ④ 断言「有样本」——这才是本脚本存在的理由：功能全对但 0 样本必须红
log "断言 gate 样本与性能指标"
# REG_OUT 是 chroot 内路径（/tmp/...），宿主必须带 $CHROOT 前缀才读得到
SUMMARY="$CHROOT$REG_OUT/summary.json"
summary_json=$($SUDO cat "$SUMMARY" 2>/dev/null)
if [ -z "$summary_json" ]; then
    bad "缺 $SUMMARY（回归没跑完或没写摘要）"
else
    echo "$summary_json" > "$PERF_TMP/summary.json"
    read -r total passed gate cold hot added_on added_off addon_path < <(python3 - "$PERF_TMP/summary.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(d.get("total", 0), d.get("passed", 0), d.get("gate_samples", 0),
      d.get("cold_samples", 0), d.get("hot_samples", 0),
      d.get("addon_rss_kb") or "-", d.get("whole_rss_kb") or "-",
      (d.get("addon_path") or "-"))
PY
)
    if [ "${gate:-0}" -gt 0 ]; then
        ok "gate 样本 ${gate}（冷 ${cold} / 热 ${hot}）——探针注入成功"
    else
        bad "gate 样本 0：探针没注入到装出来的 addon（多半是 -Bsymbolic-functions 回来了）"
    fi
    # 必须证明测的是「包里的 .so」，而不是仓库自编译产物——两者数字一样但结论完全不同
    case "${addon_path:-}" in
        /usr/lib/*|/usr/lib64/*) ok "被测 addon 来自已装包：$addon_path" ;;
        -) skip "摘要没记 addon_path（老脚本），无法证明测的是包里的 .so" ;;
        *) bad "被测 addon 不是已装包里的：$addon_path" ;;
    esac
    if [ "${total:-0}" -eq 20 ] && [ "${passed:-0}" -eq 20 ]; then
        ok "功能 20/20 通过"
    else
        bad "功能 ${passed:-0}/${total:-0}，非 20/20"
    fi
    if [ "$added_off" = "-" ] || [ "$added_on" = "-" ]; then
        skip "内存字段缺失（/proc 未挂上时会出现），性能摘要不生成"
    else
        ok "内存：整进程 ${added_off}kB（启动稳态另见摘要）/ addon ${added_on}kB"
        if python3 scripts/make_perf_summary.py "$PERF_TMP/summary.json" \
                "$PERF_TMP/perf-summary.json" >"$PERF_TMP/perf_gate.log" 2>&1; then
            ok "perf_gate 通过（摘要 $PERF_TMP/perf-summary.json）"
            # v0.9.617：把「刚跑出来的」回归摘要留一份到固定位置。以前它躺在 mktemp 目录里，
            # 跑完即弃；而 make_release_dir.sh 要去固定路径找摘要才能生成 release/<ver>/perf-summary.json，
            # 于是「什么都跑绿了，发布目录里就是没有性能摘要」。落盘一份，装配时直接取。
            if $SUDO mkdir -p "$CHROOT/tmp/reg-deb-perf" 2>/dev/null; then
                if $SUDO cp "$SUMMARY" "$CHROOT/tmp/reg-deb-perf/summary.json" 2>/dev/null; then
                    ok "回归摘要已留存 $CHROOT/tmp/reg-deb-perf/summary.json（供发布目录装配）"
                else
                    skip "回归摘要留存失败（不影响判定）"
                fi
            fi
        else
            bad "perf_gate 未通过，见 $PERF_TMP/perf_gate.log"
            tail -6 "$PERF_TMP/perf_gate.log" | sed 's/^/     /'
        fi
    fi
fi

# ⑤ 复原（默认卸包；--keep 留给手工复现）
if [ "$SKIP_INSTALL" = 0 ] && [ "$KEEP" = 0 ] && [ "$NO_UNINSTALL" = 0 ]; then
    log "卸包复原"
    if in_chroot "DEBIAN_FRONTEND=noninteractive dpkg -r pinyin-ime pinyin-ime-cli" \
            >"$PERF_TMP/uninstall.log" 2>&1; then
        ok "已卸载 pinyin-ime / pinyin-ime-cli"
    else
        skip "卸包未成功（chroot 状态可手工处理），见 $PERF_TMP/uninstall.log"
    fi
fi

echo
printf 'DEB PERF SMOKE | ok=%d fail=%d skip=%d | %s\n' "$ok_n" "$fail_n" "$skip_n" \
    "$([ "$fail_n" -eq 0 ] && echo OK || echo FAIL)"
[ "$fail_n" -eq 0 ]
