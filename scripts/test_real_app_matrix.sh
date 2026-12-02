#!/bin/bash
# v0.9.237 真实应用矩阵入口。会话（Xvfb/openbox/fcitx5）由 Python 启动，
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
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
  exec dbus-run-session -- "$0" "$@"
fi
exec python3 "$(dirname "$0")/real_app_matrix.py"
