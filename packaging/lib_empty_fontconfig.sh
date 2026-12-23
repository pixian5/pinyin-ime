#!/usr/bin/env bash
# packaging/lib_empty_fontconfig.sh —— 让门禁夹具里的 `fc-cache -f` 变快（2026-12-24）
#
# 为什么要这个：
#   deb 的 %post/%postrm 与 rpm 的 %post/%postun 都会跑 `fc-cache -f`（刷新字体缓存，产品行为，
#   不改）。但在本机（云电脑容器盘）单次实测 **14.0s** —— 只有 43 个字体也这么慢，瓶颈是 I/O
#   不是字体数量。dir_claim / mixed_install 四个夹具各要装/卸十几次，光刷字体缓存就 300s+，
#   占全链（2467s）的 12% 以上，而**没有一条断言与字体缓存有关**：它们验的是「谁的目录/文件
#   不许删」「混装后 dpkg -V 差异几条」。
#
#   字体缓存本身的正确性由别的门禁单独覆盖（lifecycle 测试，含「postinst 里 fc-cache 失败时
#   安装不许变红」的负例）——所以这里换空配置不会让任何人失去覆盖，只是不再重复付 I/O。
#
#   实测：同一 `dpkg -i pinyin-ime_0.9.647`，默认配置 23.1s → 空配置 **7.3s**；
#   `fc-cache -f` 14.0s → **0.4s**。
#
# 用法（夹具里 source 后调一次即可）：
#   source "$(dirname "${BASH_SOURCE[0]}")/lib_empty_fontconfig.sh"
#   pinyin_ime_speedup_fc_cache
#
# 逃生口：`PINYIN_IME_REAL_FC_CACHE=1` 时什么都不做（想复现真实字体缓存开销时用）。

pinyin_ime_speedup_fc_cache() {
    if [ "${PINYIN_IME_REAL_FC_CACHE:-0}" = "1" ]; then
        echo "[fc-cache] 按 PINYIN_IME_REAL_FC_CACHE=1 走真实配置（会慢，单次约 14s）" >&2
        return 0
    fi
    local conf="${PINYIN_IME_EMPTY_FONTCONFIG:-/tmp/pinyin-ime-empty-fonts.conf}"
    # 只写一次；空 <fontconfig/> 让 fc-cache 没有字体可扫。
    if [ ! -s "$conf" ]; then
        {
            echo '<?xml version="1.0"?>'
            echo '<!DOCTYPE fontconfig SYSTEM "fonts.dtd">'
            echo '<fontconfig>'
            echo '</fontconfig>'
        } > "$conf" 2>/dev/null || { echo "[fc-cache] 写不了 $conf，放弃提速" >&2; return 0; }
    fi
    # dpkg/rpm 执行 %post 时继承调用者环境，所以这里 export 就够了。
    export FONTCONFIG_FILE="$conf"
    echo "[fc-cache] FONTCONFIG_FILE=$conf（本夹具不验字体缓存，详见 lib 注释）" >&2
}
