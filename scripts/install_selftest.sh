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
echo "INSTALL SELFTEST | OK（chroot 内数据/词典/addon/补充词库/重排模型齐全；json result=ok）"
exit 0
