#!/bin/bash
# v0.9.240 真实应用矩阵入口。会话（Xvfb/openbox/fcitx5）由 Python 启动，
# 本脚本只负责注入 dbus 会话和测试环境。
set -u
export HOME=${RAM_HOME:-/tmp/ram_home}
export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
export XDG_CACHE_HOME="$HOME/.cache" XDG_RUNTIME_DIR="$HOME/run"
export GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx
export LC_ALL=C.UTF-8 LANG=zh_CN.UTF-8
export PINYINIME_PROFILE_INPUT_LAG=/tmp/real_app_lag.tsv
export PINYINIME_PROFILE_CLIENT=1
mkdir -p "$XDG_CONFIG_HOME/fcitx5" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
# v0.9.240：优先复用测试镜像构建阶段预生成的 fontconfig 缓存；只有
# REAL_APP_CACHE_SOURCE=refresh 或镜像没有缓存时才现场扫描。
PREBUILT_FONT=/var/cache/pinyin-ime-test/fontconfig
if [ "${REAL_APP_CACHE_SOURCE:-auto}" != "refresh" ] && [ -d "$PREBUILT_FONT" ]; then
    rm -rf "$XDG_CACHE_HOME/fontconfig"
    cp -a "$PREBUILT_FONT" "$XDG_CACHE_HOME/fontconfig"
    echo "font-cache: prebuilt copy ($PREBUILT_FONT)" >/tmp/real_app_fc_cache.log
elif command -v fc-cache >/dev/null 2>&1; then
    fc-cache >/tmp/real_app_fc_cache.log 2>&1 || true
fi
# 必须用私有 DBus：宿主桌面已有 fcitx5 时，矩阵若复用宿主会话总线，
# 新 fcitx5 会和桌面实例抢同一个名字，Electron 客户端偶发收不到按键。
# 用 marker 防止 dbus-run-session 里再次 exec 自己。
if [ "${REAL_APP_DBUS_SESSION:-0}" != "1" ]; then
  export REAL_APP_DBUS_SESSION=1
  unset DBUS_SESSION_BUS_ADDRESS
  exec dbus-run-session -- "$0" "$@"
fi
exec python3 "$(dirname "$0")/real_app_matrix.py"
