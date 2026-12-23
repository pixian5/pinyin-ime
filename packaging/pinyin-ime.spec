# pinyin-ime RPM 规格文件（由 scripts/build_packages.sh 使用）
%global __requires_exclude .*CURL_OPENSSL_4.*
#
# 构建方式（沙箱或普通 openEuler/Fedora 机器均可）:
#   bash scripts/build_packages.sh rpm
#
# 说明:
#   - Source0 由 build_packages.sh 现场打包（安装树 rootfs: usr/bin、usr/lib64、
#     usr/share/...），spec 本身不含构建步骤，只做装配。
#   - v0.9.190：数据文件不再随包（自带副本会与 libime-data 撞
#     /usr/share/libime/sc.dict），改由 Requires: libime-data 提供；
#     自定义数据可用 ~/.config/fcitx5/conf/pinyinime.conf 的 DataDir 覆盖。
#   - @VERSION@ 由 build_packages.sh 用 VERSION 文件内容替换。
Name:           pinyin-ime
Version:        @VERSION@
Release:        1
Summary:        Pinyin input method for fcitx5 based on libime
License:        LGPL-2.1-or-later
URL:            https://gitcode.com/laotongtian/pinyin-ime
Source0:        %{name}-%{version}.tar.gz

BuildArch:      @ARCH@

# Debian 构建机上的 libcurl 带 CURL_OPENSSL_4 版本符号，Fedora 41 的
# libcurl 只提供无版本符号；排除这条自动依赖，保留显式 Requires: libcurl。

Requires:       fcitx5 >= 5.1
Requires:       libime
Requires:       libime-data
Requires:       libcurl
Requires:       libstdc++
Requires:       libgcc

%description
pinyin-ime 是基于 libime 引擎的 Linux 拼音输入法，以 fcitx5 addon 形式提供：

- 全拼 / 简拼 / 整句解码（libime 语言模型）
- 拼写纠错（M3）、模糊音按对开关、双拼（8 种方案）
- 用户词典与自学习、联想预测、中文标点自动转换
- 字符 trigram 重排序（整句候选，提升首选准确率）

本包安装：fcitx5 addon（libpinyinime.so）、输入法描述、配置模板、
CLI 测试工具 pinyin_ime_cli。语言模型与词典由 libime-data 提供。

addon 默认从 /usr/share/libime 加载数据；也可在
~/.config/fcitx5/conf/pinyinime.conf 中用 DataDir 覆盖。

%prep
%setup -q

%post
# 与 deb 的 postinst 同理：字体装进 /usr/share/fonts 后必须刷新 fontconfig 缓存，
# 否则 classicui.conf 里的 "WenQuanYi Micro Hei" 在缓存刷新前被静默回退。
if command -v fc-cache >/dev/null 2>&1; then
    fc-cache -f >/dev/null 2>&1 || :
fi

%postun
if command -v fc-cache >/dev/null 2>&1; then
    fc-cache -f >/dev/null 2>&1 || :
fi

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}
cp -a usr %{buildroot}/usr
[ -d etc ] && cp -a etc %{buildroot}/etc

%files
%defattr(-,root,root,-)
%config(noreplace) /etc/xdg/fcitx5/conf/classicui.conf
/usr/bin/pinyin_ime_cli
# v0.9.636：包名当命令（指向 pinyin_ime_cli 的符号链接）
/usr/bin/pinyin-ime
/usr/lib64/fcitx5/libpinyinime.so
/usr/share/fcitx5/addon/pinyinime.conf
/usr/share/fcitx5/conf/pinyinime.conf
/usr/share/fcitx5/inputmethod/pinyinime.inputmethod
%dir /usr/share/doc/pinyin-ime
/usr/share/doc/pinyin-ime/README.md
/usr/share/doc/pinyin-ime/LICENSE-wqy-microhei.txt
/usr/share/doc/pinyin-ime/COPYRIGHT-wqy-microhei.txt
/usr/share/doc/pinyin-ime/copyright
/usr/share/doc/pinyin-ime/LICENSE
/usr/share/fonts/truetype/pinyin-ime/wqy-microhei.ttc
%dir /usr/share/pinyin-ime
/usr/share/pinyin-ime/char_trigram.bin
/usr/share/pinyin-ime/classicui.conf
/usr/share/pinyin-ime/lexicon.txt
# v0.9.577：README 宣传的用户词典工具，随包提供
%dir /usr/share/pinyin-ime/scripts
/usr/share/pinyin-ime/scripts/benchmark.py
/usr/share/pinyin-ime/scripts/user_dict.py
/usr/share/pinyin-ime/scripts/user_dict_import.py

# v0.9.576：%changelog 只保留「当前版本」一条。此前堆了十几条历史条目，
# 而 build_packages.sh 会把每条的 @VERSION@ 都替换成同一个版本号，
# 导致 `rpm -q --changelog` 输出十几条同版本记录、完全无意义。
# 逐版本变更看仓库根 CHANGELOG.md（deb 侧对应 packaging/debian/changelog）。
# 注意：%changelog 段内不能出现 # 注释行，注释只能写在它前面。
%changelog
* Mon Dec 22 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- 详见仓库 CHANGELOG.md（当前版本 @VERSION@）
