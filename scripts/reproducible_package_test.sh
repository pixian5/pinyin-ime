#!/bin/bash
# v0.9.241 可复现构建验收：deb/rpm 各在独立干净目录构建两次，逐字节比较。
#
# 用法（在 chroot /src 内运行）:
#   SOURCE_DATE_EPOCH=1700000000 bash scripts/reproducible_package_test.sh
#
# 输入默认取 /src 下已编译产物；也可显式指定：
#   CLI=/path/pinyin_ime_cli ADDON_SO=/path/libpinyinime.so \
#   ADDON_CONF=/path/pinyinime.conf CHAR_LM=/src/data/char_trigram.bin \
#   bash scripts/reproducible_package_test.sh
#
# 目标: DEB_IDENTICAL=1、RPM_IDENTICAL=1；不一致时把两包解包，
# 分别列出文件清单、mtime/mode/uid/gid、md5/digest 差异，而不是只说“差不多”。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
VERSION=$(cat VERSION)
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1700000000}"
export SOURCE_DATE_EPOCH
case "$SOURCE_DATE_EPOCH" in
    ''|*[!0-9]*) echo "!! SOURCE_DATE_EPOCH 必须是整数秒"; exit 2 ;;
esac

CLI="${CLI:-$ROOT/cpp/build/pinyin_ime_cli}"
ADDON_SO="${ADDON_SO:-$ROOT/fcitx5-addon/build/libpinyinime.so}"
ADDON_CONF="${ADDON_CONF:-$ROOT/fcitx5-addon/build/pinyinime.conf}"
CHAR_LM="${CHAR_LM:-$ROOT/data/char_trigram.bin}"
for f in "$CLI" "$ADDON_SO" "$ADDON_CONF" "$CHAR_LM"; do
    [ -f "$f" ] || { echo "!! 缺打包输入: $f"; exit 2; }
done

TMP="${TMPDIR:-/tmp}/pinyin-ime-repro-$VERSION-$(date +%H%M%S)-$$"
rm -rf "$TMP"; mkdir -p "$TMP"
log(){ echo "[repro] $*"; }

prepare_tree() {
    local d="$1"
    mkdir -p "$d/.repro-inputs"
    # 干净目录：不复制 .git/dist/任何 build 目录，只保留源码、脚本、数据。
    tar -C "$ROOT" \
        --exclude=./.git --exclude=./.gitcode --exclude=./.github \
        --exclude=./dist --exclude=./build --exclude=./cpp/build \
        --exclude=./fcitx5-addon/build --exclude=./scripts/__pycache__ \
        -cf - . | tar -C "$d" -xf -
    cp -f "$CLI" "$d/.repro-inputs/pinyin_ime_cli"
    cp -f "$ADDON_SO" "$d/.repro-inputs/libpinyinime.so"
    cp -f "$ADDON_CONF" "$d/.repro-inputs/pinyinime.conf"
    cp -f "$CHAR_LM" "$d/.repro-inputs/char_trigram.bin"
    chmod 755 "$d/.repro-inputs/pinyin_ime_cli"
}

build_one() {
    local d="$1" pkg="$2"
    log "构建 $pkg：$d"
    ( cd "$d" && \
      CLI="$d/.repro-inputs/pinyin_ime_cli" \
      ADDON_SO="$d/.repro-inputs/libpinyinime.so" \
      ADDON_CONF="$d/.repro-inputs/pinyinime.conf" \
      CHAR_LM="$d/.repro-inputs/char_trigram.bin" \
      SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
      bash scripts/build_packages.sh "$pkg" ) >"$d/build-$pkg.log" 2>&1 \
      || { tail -30 "$d/build-$pkg.log"; return 1; }
}

deb_diag() {
    local a="$1" b="$2" out="$3"
    mkdir -p "$out/deb-a" "$out/deb-b"
    dpkg-deb -c "$a" | sed -E 's/^([^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]+) .*/\1/' > "$out/deb-a.list"
    dpkg-deb -c "$b" | sed -E 's/^([^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]+) .*/\1/' > "$out/deb-b.list"
    dpkg-deb -x "$a" "$out/deb-a"; dpkg-deb -x "$b" "$out/deb-b"
    ( cd "$out/deb-a" && find . -printf '%P\t%y\t%m\t%U:%G\t%s\t%T@\n' | sort ) > "$out/deb-a.stat"
    ( cd "$out/deb-b" && find . -printf '%P\t%y\t%m\t%U:%G\t%s\t%T@\n' | sort ) > "$out/deb-b.stat"
    {
        echo "== DEB SHA256 =="; sha256sum "$a" "$b"
        echo "== 包内文件清单/时间戳/权限差异 =="
        diff -u "$out/deb-a.list" "$out/deb-b.list" || true
        diff -u "$out/deb-a.stat" "$out/deb-b.stat" || true
        echo "== 文件内容差异 =="
        diff -qr "$out/deb-a" "$out/deb-b" || true
        echo "== control 差异 =="
        dpkg-deb -e "$a" "$out/deb-a-ctrl"; dpkg-deb -e "$b" "$out/deb-b-ctrl"
        diff -ru "$out/deb-a-ctrl" "$out/deb-b-ctrl" || true
    } > "$out/deb-diff.txt"
}

rpm_diag() {
    local a="$1" b="$2" out="$3"
    mkdir -p "$out/rpm-a" "$out/rpm-b"
    rpm -qp --dump "$a" | sort > "$out/rpm-a.dump"
    rpm -qp --dump "$b" | sort > "$out/rpm-b.dump"
    rpm -qp --info "$a" > "$out/rpm-a.info"
    rpm -qp --info "$b" > "$out/rpm-b.info"
    # rpm2archive 输出 tar.gz；用 tar 解包比较真实文件内容/权限/时间。
    rpm2archive -n < "$a" > "$out/rpm-a.tar" 2>/dev/null || true
    rpm2archive -n < "$b" > "$out/rpm-b.tar" 2>/dev/null || true
    tar xf "$out/rpm-a.tar" -C "$out/rpm-a" 2>/dev/null || true
    tar xf "$out/rpm-b.tar" -C "$out/rpm-b" 2>/dev/null || true
    ( cd "$out/rpm-a" && find . -printf '%P\t%y\t%m\t%U:%G\t%s\t%T@\n' | sort ) > "$out/rpm-a.stat"
    ( cd "$out/rpm-b" && find . -printf '%P\t%y\t%m\t%U:%G\t%s\t%T@\n' | sort ) > "$out/rpm-b.stat"
    {
        echo "== RPM SHA256 =="; sha256sum "$a" "$b"
        echo "== RPM 头/构建信息差异 =="
        diff -u "$out/rpm-a.info" "$out/rpm-b.info" || true
        echo "== rpm -qp --dump（文件 digest/时间/权限）差异 =="
        diff -u "$out/rpm-a.dump" "$out/rpm-b.dump" || true
        echo "== 解包文件 stat 差异 =="
        diff -u "$out/rpm-a.stat" "$out/rpm-b.stat" || true
        echo "== 解包文件内容差异 =="
        diff -qr "$out/rpm-a" "$out/rpm-b" || true
    } > "$out/rpm-diff.txt"
}

prepare_tree "$TMP/build-a"
prepare_tree "$TMP/build-b"
build_one "$TMP/build-a" rpm
build_one "$TMP/build-a" deb
build_one "$TMP/build-b" rpm
build_one "$TMP/build-b" deb

RPM_A=$(ls "$TMP/build-a/dist/pinyin-ime-${VERSION}-1."*.rpm | head -1)
RPM_B=$(ls "$TMP/build-b/dist/pinyin-ime-${VERSION}-1."*.rpm | head -1)
DEB_A=$(ls "$TMP/build-a/dist/pinyin-ime_${VERSION}_"*.deb | head -1)
DEB_B=$(ls "$TMP/build-b/dist/pinyin-ime_${VERSION}_"*.deb | head -1)
RPM_SA=$(sha256sum "$RPM_A" | awk '{print $1}'); RPM_SB=$(sha256sum "$RPM_B" | awk '{print $1}')
DEB_SA=$(sha256sum "$DEB_A" | awk '{print $1}'); DEB_SB=$(sha256sum "$DEB_B" | awk '{print $1}')
RPM_OK=0; DEB_OK=0
[ "$RPM_SA" = "$RPM_SB" ] && RPM_OK=1
[ "$DEB_SA" = "$DEB_SB" ] && DEB_OK=1
[ "$RPM_OK" = 1 ] || rpm_diag "$RPM_A" "$RPM_B" "$TMP"
[ "$DEB_OK" = 1 ] || deb_diag "$DEB_A" "$DEB_B" "$TMP"

echo "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH"
echo "RPM_A=$RPM_A"; echo "RPM_B=$RPM_B"
echo "RPM_SHA256_A=$RPM_SA"; echo "RPM_SHA256_B=$RPM_SB"; echo "RPM_IDENTICAL=$RPM_OK"
echo "DEB_A=$DEB_A"; echo "DEB_B=$DEB_B"
echo "DEB_SHA256_A=$DEB_SA"; echo "DEB_SHA256_B=$DEB_SB"; echo "DEB_IDENTICAL=$DEB_OK"
echo "WORKDIR=$TMP"
[ "$RPM_OK" = 1 ] && [ "$DEB_OK" = 1 ]
