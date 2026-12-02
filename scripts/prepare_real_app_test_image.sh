#!/bin/bash
# v0.9.240 真实应用测试镜像预热。
#
# 把 qterminal 首启最贵的两件事从每轮矩阵挪到镜像构建阶段：
#   1) hicolor icon-theme.cache
#   2) fontconfig 缓存（放到 /var/cache/pinyin-ime-test，矩阵内复制到用户 HOME）
# 同时确保测试镜像有 CDP 用的 python3-websocket。只动测试机/镜像，不动输入法。
#
# 用法：sudo bash scripts/prepare_real_app_test_image.sh
# 无 sudo 时不做系统级预热，矩阵仍可用 ICON_CACHE_MODE=portable 的用户缓存路径。
set -euo pipefail

ROOT=${REAL_APP_ROOT:-/home/user/chroots/noble24}
if [ ! -x "$ROOT/bin/bash" ]; then
    echo "SKIP: REAL_APP_ROOT=$ROOT 不是可用 chroot" >&2
    exit 2
fi
if ! command -v sudo >/dev/null 2>&1 || ! sudo -n true 2>/dev/null; then
    echo "SKIP: 无免密 sudo；请用 ICON_CACHE_MODE=portable 的用户可写路径" >&2
    exit 2
fi

echo "== 1. 测试镜像依赖 =="
if ! sudo chroot "$ROOT" python3 -c 'import websocket' >/dev/null 2>&1; then
    sudo chroot "$ROOT" env DEBIAN_FRONTEND=noninteractive \
        apt-get install -y python3-websocket >/tmp/pinyin-ime-test-apt.log 2>&1
    sudo chroot "$ROOT" python3 -c 'import websocket; print("python3-websocket", websocket.__version__)'
else
    sudo chroot "$ROOT" python3 -c 'import websocket; print("python3-websocket", websocket.__version__)'
fi

echo "== 2. hicolor 图标缓存 =="
T0=$(date +%s%3N)
sudo chroot "$ROOT" gtk-update-icon-cache -f -t /usr/share/icons/hicolor
T1=$(date +%s%3N)
echo "icon-cache: $(stat -c%s "$ROOT/usr/share/icons/hicolor/icon-theme.cache") bytes, $((T1-T0))ms"

echo "== 3. fontconfig 缓存 =="
sudo chroot "$ROOT" bash -lc '
  rm -rf /var/cache/pinyin-ime-test
  install -d -o user -g user /var/cache/pinyin-ime-test
'
# 必须用测试用户跑 fc-cache，root 的 fontconfig 会写到 /var/cache/fontconfig，
# 不是矩阵用户 HOME 下的缓存。
sudo chroot --userspec=user:user "$ROOT" env \
    HOME=/var/cache/pinyin-ime-test XDG_CACHE_HOME=/var/cache/pinyin-ime-test \
    fc-cache -f >/tmp/pinyin-ime-test-fc.log 2>&1
sudo chroot "$ROOT" chmod -R a+rX /var/cache/pinyin-ime-test
FC_DIR="$ROOT/var/cache/pinyin-ime-test/fontconfig"
[ -d "$FC_DIR" ] || { echo "FAIL: fontconfig 缓存未生成: $FC_DIR" >&2; exit 1; }
touch "$ROOT/var/lib/pinyin-ime-test-cache.stamp"
echo "font-cache: $FC_DIR ($(du -sh "$FC_DIR" | cut -f1))"
echo "PASS: 测试镜像缓存已固化；矩阵默认复用，REAL_APP_CACHE_SOURCE=refresh 可强制重建"
