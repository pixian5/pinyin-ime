#!/usr/bin/env bash
# packaging/deb_upgrade_smoke.sh —— 老用户升级路径真验（v0.9.572）
#
# 为什么需要：0.9.332 及更早的主包把 /usr/bin/pinyin_ime_cli 放在 pinyin-ime 里，
# CLI 拆成独立包后，升级会撞 "trying to overwrite"。control 里用
#   Replaces: pinyin-ime (<< 0.9.570)
#   Breaks:   pinyin-ime (<< 0.9.570)
# 解决，但这套声明只在「真实的旧包装着」时才起作用 —— 平时 chroot 里装的都是新版，
# 永远测不到。本脚本造一个 0.9.332 形态的假包，把三条路径都跑一遍。
#
# 用法（先跑 packaging/deb_build_smoke.sh 产出当前版本的 deb）：
#   bash packaging/deb_upgrade_smoke.sh
#
# 断言：
#   A. apt install <cli> <main>（本地 deb）        rc=0，文件归 cli 包，自检 ok
#      —— 0.9.573：这是文档推荐命令，apt 会自己 deconfigure 旧包
#   B. dpkg -i --auto-deconfigure <cli> <main>   rc=0，同上
#   C. dpkg -i <main> && dpkg -i <cli>           rc=0，同上
#   D. dpkg -i <cli> <main>（无 --auto-deconfigure）必须失败
#      —— 这是 Breaks 生效的负对照；若居然成功，说明 Breaks 被删了，升级语义已变
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT=${CHROOT:-/home/user/chroots/noble24}
OUT=${OUT:-/tmp/debbuild}
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

VER=$(tr -d '[:space:]' < "$ROOT/VERSION")
ARCH=$($SUDO chroot "$CHROOT" dpkg --print-architecture)
MAIN_DEB="$OUT/pinyin-ime_${VER}-1_${ARCH}.deb"
CLI_DEB="$OUT/pinyin-ime-cli_${VER}-1_${ARCH}.deb"
for d in "$MAIN_DEB" "$CLI_DEB"; do
    [ -f "$CHROOT$d" ] || { echo "UPGRADE SMOKE | 缺 $d，先跑 deb_build_smoke.sh" >&2; exit 2; }
done

in_chroot() { $SUDO chroot "$CHROOT" bash -lc "$1"; }

# 造 0.9.332 形态的旧主包：CLI 睡在 pinyin-ime 里（这正是冲突来源）
make_fake_old() {
    in_chroot 'rm -rf /tmp/fake332 /tmp/fake332.deb; mkdir -p /tmp/fake332/DEBIAN /tmp/fake332/usr/bin
        printf "#!/bin/sh\necho fake-old\n" > /tmp/fake332/usr/bin/pinyin_ime_cli
        chmod 755 /tmp/fake332/usr/bin/pinyin_ime_cli
        printf "Package: pinyin-ime\nVersion: 0.9.332-1\nArchitecture: %s\nMaintainer: smoke <s@s>\nDescription: fake 0.9.332 for upgrade smoke\n" '"$ARCH"' > /tmp/fake332/DEBIAN/control
        dpkg-deb -b /tmp/fake332 /tmp/fake332.deb >/dev/null 2>&1'
}

reset_to_old() {
    in_chroot 'dpkg --purge --force-all pinyin-ime-cli pinyin-ime >/dev/null 2>&1
        rm -rf /usr/share/pinyin-ime /usr/lib/*/fcitx5/libpinyinime.so \
               /usr/share/fcitx5/addon/pinyinime.conf \
               /usr/share/fcitx5/inputmethod/pinyinime.inputmethod
        dpkg -i /tmp/fake332.deb >/dev/null 2>&1'
    if in_chroot 'dpkg -l pinyin-ime 2>/dev/null | grep -q "^ii.*0\.9\.332"'; then
        echo "  ok   已回到 0.9.332 形态（CLI 归主包）"
        return 0
    fi
    echo "  FAIL 无法回到 0.9.332 形态" >&2
    return 1
}

check_after() {
    local tag="$1" bad=0
    local v own chk
    v=$(in_chroot '/usr/bin/pinyin_ime_cli --version 2>&1 | tail -1')
    own=$(in_chroot 'dpkg -S /usr/bin/pinyin_ime_cli 2>/dev/null')
    chk=$(in_chroot '/usr/bin/pinyin_ime_cli --check-install 2>&1 | grep "^DOCTOR | RESULT" | tail -1')
    case "$v" in *"$VER"*) echo "  ok   [$tag] CLI 版本 $v" ;; *) echo "  FAIL [$tag] CLI 版本 '$v' != $VER" >&2; bad=1 ;; esac
    case "$own" in pinyin-ime-cli:*) echo "  ok   [$tag] 文件归属 $own" ;; *) echo "  FAIL [$tag] 文件归属 '$own'" >&2; bad=1 ;; esac
    case "$chk" in *"RESULT ok"*) echo "  ok   [$tag] 自检 $chk" ;; *) echo "  FAIL [$tag] 自检 '${chk:-无输出}'" >&2; bad=1 ;; esac
    return $bad
}

fail=0
echo "UPGRADE SMOKE | 版本 $VER | chroot $CHROOT"
make_fake_old || exit 3

echo "== A. apt install <cli> <main>（本地 deb，文档推荐命令）=="
reset_to_old || fail=1
if in_chroot "cd $(dirname "$CLI_DEB") && apt install -y $CLI_DEB $MAIN_DEB >/tmp/upg_apt.log 2>&1"; then
    echo "  ok   apt rc=0"
    if in_chroot 'grep -q "Setting up pinyin-ime-cli" /tmp/upg_apt.log'; then
        echo "  ok   apt 完成了 cli 包 deconfigure+setup"
    else
        echo "  FAIL apt 日志里没有 Setting up pinyin-ime-cli" >&2; fail=1
    fi
    check_after A || fail=1
else
    echo "  FAIL apt rc!=0，见 chroot:/tmp/upg_apt.log" >&2; fail=1
fi

echo "== B. dpkg -i --auto-deconfigure <cli> <main> =="
reset_to_old || fail=1
if in_chroot "dpkg -i --auto-deconfigure $CLI_DEB $MAIN_DEB >/tmp/upg_a.log 2>&1"; then
    echo "  ok   dpkg rc=0"
    check_after B || fail=1
else
    echo "  FAIL dpkg rc!=0，见 chroot:/tmp/upg_a.log" >&2; fail=1
fi

echo "== C. 先主包后 cli（两条命令）=="
reset_to_old || fail=1
if in_chroot "dpkg -i $MAIN_DEB >/tmp/upg_b1.log 2>&1" && in_chroot "dpkg -i $CLI_DEB >/tmp/upg_b2.log 2>&1"; then
    echo "  ok   dpkg rc=0 x2"
    check_after C || fail=1
else
    echo "  FAIL 先主后 cli 失败，见 chroot:/tmp/upg_b*.log" >&2; fail=1
fi

echo "== D. 负对照：dpkg -i <cli> <main> 不带 --auto-deconfigure 必须失败 =="
reset_to_old || fail=1
if in_chroot "dpkg -i $CLI_DEB $MAIN_DEB >/tmp/upg_c.log 2>&1"; then
    echo "  FAIL 居然成功了 —— Breaks 声明可能被删，升级语义已变" >&2
    fail=1
else
    if in_chroot 'grep -q "would break pinyin-ime" /tmp/upg_c.log'; then
        echo "  ok   按预期被 Breaks 拦住（提示 would break pinyin-ime）"
    else
        echo "  FAIL 失败原因不是 Breaks，见 chroot:/tmp/upg_c.log" >&2
        fail=1
    fi
fi

# 收尾：恢复到正常安装状态，别把 chroot 留在失败态
echo "== 收尾：装回 $VER 正常状态 =="
in_chroot 'dpkg --purge --force-all pinyin-ime-cli pinyin-ime >/dev/null 2>&1' || true
if in_chroot "dpkg -i $CLI_DEB $MAIN_DEB >/tmp/upg_final.log 2>&1"; then
    echo "  ok   已恢复 $VER"
else
    echo "  WARN 收尾安装失败，见 chroot:/tmp/upg_final.log" >&2
fi

[ "$fail" -eq 0 ] || { echo "UPGRADE SMOKE | FAIL" >&2; exit 3; }
echo "UPGRADE SMOKE | OK（四条路径：apt 成功 / --auto-deconfigure 成功 / 先主后 cli 成功 / 无 auto-deconfigure 被拦）"
exit 0
