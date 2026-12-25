#!/usr/bin/env bash
# scripts/install_selftest.sh —— chroot 内跑 --check-install 并断言「装齐了」（v0.9.565）
#
# 为什么：--check-install 是给用户的入口，但门禁里没人跑它。chroot 若哪天被清掉
# lexicon.txt / char_trigram.bin 或 addon，所有测试仍然绿（CLI 侧根本不读这些文件），
# 只有真的部署到用户机器才会露馅。这一步把「干净环境装齐」变成门禁项，成本 ~1s。
#
# 环境：CHROOT（默认 /home/user/chroots/noble24）、IN_SRC（默认 /src347）、
#       CH_CHECK_LM / CH_CHECK_DICT（可覆盖，用于负路径自测）。
# 退出码：0 装齐；2 环境问题；3 自检非 ok（缺文件/数据过旧）。
set -uo pipefail
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/install-selftest.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

# v0.9.612：脚本自己也要能找到同目录下的 addon_runtime_smoke.sh（串联「已装 addon 真加载」用）
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

CHROOT=${CHROOT:-/home/user/chroots/noble24}
IN_SRC=${IN_SRC:-/src347}
CLI="$IN_SRC/cpp/build/pinyin_ime_cli"
LM=${CH_CHECK_LM:-/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm}
DICT=${CH_CHECK_DICT:-/usr/share/libime/sc.dict}

if [ ! -d "$CHROOT" ]; then
    echo "INSTALL SELFTEST | 缺 chroot $CHROOT" >&2
    exit 2
fi
if [ ! -x "$CHROOT$CLI" ]; then
    echo "INSTALL SELFTEST | chroot 内没有可执行 CLI：$CLI（先跑 rebuild_gate_cli.sh）" >&2
    exit 2
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo -n"
fi

# v0.9.596：本步骤此前隐式依赖「chroot 恰好还是装好的状态」。只要上一位（install 自测、
# all_smoke、longspan 收尾）把它 purge 干净，下一次 preflight 就必挂在这里，报
# lexicon-missing,charlm-missing —— 而包本身是好的（dpkg -c 里文件都在），纯属顺序依赖。
# 改为自愈：chroot 缺部署产物时，用当前版的 runtime tar 把 usr/ 补回去（只解 usr，
# 不落 install.sh 到 /），让这个步骤永远在「装齐的机器」上做断言。
ensure_deployed() {
    local ver tar f missing=""
    for f in /usr/share/pinyin-ime/lexicon.txt /usr/share/pinyin-ime/char_trigram.bin; do
        $SUDO test -f "$CHROOT$f" || missing="$missing $f"
    done
    if [ -z "$missing" ]; then
        return 0
    fi
    ver=$(tr -d '[:space:]' < "$CHROOT$IN_SRC/VERSION" 2>/dev/null || true)
    tar="$IN_SRC/dist/pinyin-ime-runtime-${ver}-x86_64.tar.gz"
    if [ -z "$ver" ] || ! $SUDO test -f "$CHROOT$tar"; then
        echo "INSTALL SELFTEST | chroot 缺部署产物（$missing），且没有 $tar 可补（先 bash scripts/build_packages.sh runtime）" >&2
        exit 2
    fi
    echo "INSTALL SELFTEST | chroot 缺部署产物（$missing），按 $tar 补装 usr/"
    if ! $SUDO chroot "$CHROOT" tar -xzf "$tar" -C / --strip-components=1 --wildcards '*/usr/*' >/dev/null 2>&1; then
        echo "INSTALL SELFTEST | 补装失败：$tar" >&2
        exit 2
    fi
}
ensure_deployed

OUT=$($SUDO chroot "$CHROOT" "$CLI" "$LM" "$DICT" --check-install 2>&1)
RC=$?

# 逐项打印，便于失败时直接看出是哪一项
printf '%s\n' "$OUT" | grep '^DOCTOR |' || true

RESULT=$(printf '%s\n' "$OUT" | grep '^DOCTOR | RESULT' | tail -1)
if [ -z "$RESULT" ]; then
    echo "INSTALL SELFTEST | 没拿到 RESULT 行（rc=$RC）" >&2
    exit 3
fi
if [ "$RC" -ne 0 ]; then
    echo "INSTALL SELFTEST | 自检未通过（rc=$RC）：$RESULT" >&2
    exit 3
fi
case "$RESULT" in
    *"RESULT ok"*) ;;
    *)
        echo "INSTALL SELFTEST | 自检有警告（chroot 应装齐）：$RESULT" >&2
        echo "  提示：lexicon.txt / char_trigram.bin 需在 /usr/share/pinyin-ime/，addon 需在 fcitx5 addondir" >&2
        exit 3
        ;;
esac
# v0.9.579：字体与用户词典工具是「可选件」，不进 warns、不影响退出码，
# 所以 RESULT ok 并不代表它们在。门禁场景是「装了当前 deb 的机器」，这两样必须真的在，
# 否则就是包内容又漂了（0.9.577 之前 A 通道就一直缺它们）。
for opt in font user_dict.py; do
    if printf '%s\n' "$OUT" | grep -qE "^DOCTOR \| $opt .*size=[0-9]+"; then
        echo "  ok   可选件 $opt 已就位"
    else
        echo "INSTALL SELFTEST | 可选件 $opt 缺失（$OUT 里没有 size= 行）" >&2
        exit 3
    fi
done
# v0.9.583：字体文件在 ≠ fontconfig 认。门禁机器上这两样都必须成立：
#   font_match 行存在，且解析到的路径里含 wqy-microhei（或 pinyin-ime）。
# 若该行写「跳过（本机无 fc-match）」，说明 chroot 里 fontconfig 被卸了 —— 也算失败。
if printf '%s\n' "$OUT" | grep -qE "^DOCTOR \| font_match .*(wqy-microhei|pinyin-ime)"; then
    echo "  ok   fontconfig 真认到随包字体"
else
    echo "INSTALL SELFTEST | font_match 未命中随包字体（字体装了但 fontconfig 没认）" >&2
    printf '%s\n' "$OUT" | grep -E "^DOCTOR \| font_match" >&2 || true
    exit 3
fi

# v0.9.567：机器可读路径（--check-install --json）与文本路径共用同一份探测，但输出分支不同，
# 这里一并验，避免 JSON 分支回归（装机脚本依赖它）。
JOUT=$($SUDO chroot "$CHROOT" "$CLI" "$LM" "$DICT" --check-install --json 2>&1)
if ! printf '%s' "$JOUT" | grep -q '"result":"ok"'; then
    echo "INSTALL SELFTEST | --json 分支未给出 result=ok：$JOUT" >&2
    exit 3
fi
# v0.9.666：混装与「用户数据目录不可写」两条负例必须真的被自检抓出来。
# 这两类问题用户自己极难发现：混装时 fcitx5 只加载其中一份（改了配置没反应），
# 目录不可写时输入法一切正常但自造词每次启动都白学。只写代码不验 = 等于没做。
MIX_LIB=/usr/local/lib/fcitx5/libpinyinime.so
# 这一段跑在 ADDON_SO 赋值之前，自己解析一次已装 addon 路径（别依赖后面的变量）
MIX_SRC=${ADDON_SO:-$($SUDO chroot "$CHROOT" dpkg -L pinyin-ime 2>/dev/null | grep -m1 '/libpinyinime\.so$' || true)}
MIX_SRC=${MIX_SRC:-/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so}
if ! $SUDO test -f "$CHROOT$MIX_SRC"; then
    echo "INSTALL SELFTEST | 混装负例需要已装 addon，但找不到 $MIX_SRC" >&2
    exit 3
fi
$SUDO mkdir -p "$CHROOT/usr/local/lib/fcitx5" 2>/dev/null || true
$SUDO cp -f "$CHROOT$MIX_SRC" "$CHROOT$MIX_LIB" 2>/dev/null || true
MIX_OUT=$($SUDO chroot "$CHROOT" "$CLI" "$LM" "$DICT" --check-install 2>&1)
MIX_RC=$?
$SUDO rm -f "$CHROOT$MIX_LIB" 2>/dev/null || true
$SUDO rmdir "$CHROOT/usr/local/lib/fcitx5" 2>/dev/null || true
if [ "$MIX_RC" -eq 1 ] && printf '%s\n' "$MIX_OUT" | grep -q '^DOCTOR | RESULT warn .*mixed-install'; then
    echo "  ok   混装（系统包 + /usr/local 一份）被自检标成 mixed-install（rc=1）"
else
    echo "INSTALL SELFTEST | 混装没被抓出来（rc=$MIX_RC）：$(printf '%s\n' "$MIX_OUT" | grep '^DOCTOR | RESULT' | tail -1)" >&2
    exit 3
fi
if printf '%s\n' "$MIX_OUT" | grep -q '^DOCTOR | addon_all .*|.*libpinyinime\.so'; then
    echo "  ok   addon_all 列出了两份路径（用户能照着删）"
else
    echo "INSTALL SELFTEST | addon_all 没列出两份路径" >&2
    printf '%s\n' "$MIX_OUT" | grep '^DOCTOR | addon_all' >&2 || true
    exit 3
fi
# 用户数据目录不可写：把 HOME 指到一个「路径被同名普通文件占住」的地方
$SUDO chroot "$CHROOT" bash -lc 'rm -rf /tmp/ud_bad; mkdir -p /tmp/ud_bad/.local/share; : > /tmp/ud_bad/.local/share/pinyin-ime' >/dev/null 2>&1
UD_OUT=$($SUDO chroot "$CHROOT" bash -lc "HOME=/tmp/ud_bad $CLI $LM $DICT --check-install" 2>&1)
UD_RC=$?
$SUDO chroot "$CHROOT" rm -rf /tmp/ud_bad >/dev/null 2>&1
if [ "$UD_RC" -eq 1 ] && printf '%s\n' "$UD_OUT" | grep -q '^DOCTOR | RESULT warn .*userdata-unwritable'; then
    echo "  ok   用户数据目录被文件占住时自检报 userdata-unwritable（rc=1）"
else
    echo "INSTALL SELFTEST | 数据目录不可写没被抓出来（rc=$UD_RC）：$(printf '%s\n' "$UD_OUT" | grep '^DOCTOR | RESULT' | tail -1)" >&2
    exit 3
fi

# v0.9.667：用户数据目录的来源要按 addon 的真实口径 —— addon 用 config().userDataDir，
# 可以在 ~/.config/fcitx5/conf/pinyinime.conf 里改。以前自检只看 $HOME，改过目录的用户
# 报 ok 但真正那个目录可能是坏的。这里把 conf 指到一个**普通文件**上（root 也建不出目录），
# 断言：必须报 userdata-unwritable，且 detail 里点名那份 conf，用户才知道是被哪一行指坏的。
$SUDO chroot "$CHROOT" bash -lc 'rm -rf /tmp/ud_conf; mkdir -p /tmp/ud_conf/.config/fcitx5/conf; : > /tmp/ud_conf/notadir' >/dev/null 2>&1
$SUDO chroot "$CHROOT" bash -lc 'printf "UserDataDir=/tmp/ud_conf/notadir\n" > /tmp/ud_conf/.config/fcitx5/conf/pinyinime.conf' >/dev/null 2>&1
UDF_OUT=$($SUDO chroot "$CHROOT" bash -lc "HOME=/tmp/ud_conf $CLI $LM $DICT --check-install" 2>&1)
UDF_RC=$?
$SUDO chroot "$CHROOT" rm -rf /tmp/ud_conf >/dev/null 2>&1
if [ "$UDF_RC" -eq 1 ] &&
   printf '%s\n' "$UDF_OUT" | grep -q '^DOCTOR | RESULT warn .*userdata-unwritable' &&
   printf '%s\n' "$UDF_OUT" | grep -q 'pinyinime\.conf 的 UserDataDir'; then
    echo "  ok   fcitx5 conf 改了 UserDataDir 也按那份目录判（点名来源 conf）"
else
    echo "INSTALL SELFTEST | conf 里的 UserDataDir 没被自检按上（rc=$UDF_RC）：$(printf '%s\n' "$UDF_OUT" | grep -E '^DOCTOR \| (user_data_dir|RESULT)' | tr '\n' ' ')" >&2
    exit 3
fi

# v0.9.669：ExtraDictText 配错时 addon 只留一行 INFO 日志（用户看不到），候选里一个补充词都没有。
# 这里把 conf 的 ExtraDictText 指到一个**空文件**（open 一定 failed），断言自检报 extra-dict-missing 并点名来源。
$SUDO chroot "$CHROOT" bash -lc 'rm -rf /tmp/ed_bad; mkdir -p /tmp/ed_bad/.config/fcitx5/conf; : > /tmp/ed_bad/empty.txt' >/dev/null 2>&1
$SUDO chroot "$CHROOT" bash -lc 'printf "ExtraDictText=/tmp/ed_bad/empty.txt\n" > /tmp/ed_bad/.config/fcitx5/conf/pinyinime.conf' >/dev/null 2>&1
ED_OUT=$($SUDO chroot "$CHROOT" bash -lc "HOME=/tmp/ed_bad $CLI $LM $DICT --check-install" 2>&1)
ED_RC=$?
$SUDO chroot "$CHROOT" rm -rf /tmp/ed_bad >/dev/null 2>&1
if [ "$ED_RC" -eq 1 ] &&
   printf '%s\n' "$ED_OUT" | grep -q '^DOCTOR | RESULT warn .*extra-dict-missing' &&
   printf '%s\n' "$ED_OUT" | grep -q '^DOCTOR | extra_dict .*pinyinime\.conf' &&
   printf '%s\n' "$ED_OUT" | grep -q '空'; then
    echo "  ok   空补充词库被自检标成 extra-dict-missing（点名 conf 与原因）"
else
    echo "INSTALL SELFTEST | 空 ExtraDictText 没被抓出来（rc=$ED_RC）：$(printf '%s\n' "$ED_OUT" | grep -E '^DOCTOR \| (extra_dict|RESULT)' | tr '\n' ' ')" >&2
    exit 3
fi

# v0.9.612：前面这些断言看的都是「文件在不在」，addon 能不能被 fcitx5 真正加载从来没在这一步串过。
# addon_runtime_smoke.sh 一直支持 SMOKE_SO=已装路径（不替换、直接冒烟），但门禁里只拿它跑
# 「刚编出来的 .so」。于是存在一个空档：包里的 .so 因为我们打包/落位的问题坏掉时，两步各自全绿。
# 这里用 chroot 内**已装**的 .so 再冒烟一次，把「首装后能真的加载并注册输入法」压进本步。
# 环境缺 Xvfb/dbus/fcitx5 时 addon_runtime_smoke 自己 SKIP 且 rc=0，不阻断别的机器。
if [ "${INSTALL_SELFTEST_LOAD_ADDON:-1}" = "1" ]; then
    ADDON_SO=${ADDON_SO:-$($SUDO chroot "$CHROOT" dpkg -L pinyin-ime 2>/dev/null | grep -m1 '/libpinyinime\.so$' || true)}
    ADDON_SO=${ADDON_SO:-/usr/lib/x86_64-linux-gnu/fcitx5/libpinyinime.so}
    if ! $SUDO test -f "$CHROOT$ADDON_SO"; then
        echo "INSTALL SELFTEST | chroot 内找不到已装 addon：$ADDON_SO" >&2
        exit 3
    fi
    echo "  ..   用已装 addon 冒烟：$ADDON_SO"
    if SMOKE_SO="$ADDON_SO" CHROOT="$CHROOT" bash "$ROOT/scripts/addon_runtime_smoke.sh" >"$_TMPD/install_selftest_addon.log" 2>&1; then
        if grep -q 'ADDON SMOKE | SKIP' /tmp/install_selftest_addon.log; then
            echo "  --   已装 addon 加载冒烟 SKIP（chroot 缺 Xvfb/dbus/fcitx5，见 /tmp/install_selftest_addon.log）"
        else
            echo "  ok   已装 addon 能被 fcitx5 加载并注册输入法"
        fi
    else
        echo "INSTALL SELFTEST | 已装 addon 加载失败（log=/tmp/install_selftest_addon.log）" >&2
        tail -8 /tmp/install_selftest_addon.log >&2
        exit 3
    fi
else
    echo "  --   已装 addon 加载冒烟被 INSTALL_SELFTEST_LOAD_ADDON=0 关闭"
fi

echo "INSTALL SELFTEST | OK（chroot 内数据/词典/addon/补充词库/重排模型齐全；json result=ok）"
exit 0
