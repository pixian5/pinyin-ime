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

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}
cp -a usr %{buildroot}/usr
[ -d etc ] && cp -a etc %{buildroot}/etc

%files
%defattr(-,root,root,-)
%config(noreplace) /etc/xdg/fcitx5/conf/classicui.conf
/usr/bin/pinyin_ime_cli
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
/usr/share/pinyin-ime/lexicon.txt

%changelog
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.353：门禁默认改 ratio：同宿主 history p95 中位 ×1.15，无同宿主回退同 CPU+核数分组、再回退全局；4.0ms cap 兜底
- v0.9.352：门禁诊断区分 over-thr 与 4.0ms cap，趋势列保留 over_cap
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.351：gate fail 样本不写 history，重复门禁失败回滚
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.350：relative 阈值加 3.9ms 软护栏，保留 4.0ms 硬 cap
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.349：decode 门禁阈值 key 加入 host_name，宿主样本不足回退 abs，禁止跨宿主借样本
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.348：decode 门禁阈值收敛到 bench/perf/thresholds.json，CI 5.1 改为 4.0 cap
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.347：门禁采样前机型校验，拒绝静态 /proc 与机型指纹矛盾样本
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.346：新增样本过滤脚本，按 0<thr<=4.0、margin>=0、host 完整等条件过滤 history
* Tue Dec 08 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.345：新增文档索引完整性校验脚本，检查 docs 覆盖率/断链/重复并接入 ci_static
* Mon Dec 07 2026 pinyin-ime team <pinyin-ime@gitcode.com> - @VERSION@-1
- v0.9.344：CI Decode gate 同 job 重复 4 次补同宿样本，artifact 导出全部新增 history 行
- v0.9.343：CI 趋势加分组开关 PINYIN_IME_TREND_GROUP=0 时只记 thr=4.0
- v0.9.340：门禁加 GATE TAIL 与趋势表 over_cap 列，尾部计数随本机/CI 行归档
- v0.9.341：门禁宿主匹配区分 same 与 same-key，host_name 参与同宿优先选样，避免同类宿主冒充同机
- v0.9.342：CI 趋势不再只收 thr=4.0，任意 thr 行写入 CI 表，比较按 thr_ms 分组
- v0.9.339：CI 趋势单独导出并通过 history-sync 合并，本机表不混 CI 3 次采样
- v0.9.338：门禁稳定中位自动追加 perf-trend.tsv，含去重/校验与自测
- v0.9.337：CLI 快照新增 #8 少糖的冰美式 top1（54→55），锁随包 lexicon
- v0.9.336：事件名词 + 改期动词相邻搭配分，修复 #6 会议/回忆
- v0.9.335：门禁去掉 3 样本 early-fail，改 10 次中位稳定判定
- v0.9.334：时间词 + jidian 语境加分，修复 #3 积淀/几点排序
- v0.9.333：长句相邻单字词对轻罚，修复 #10 菜和/才喝排序
- v0.9.332：随包补充词典 lexicon.txt，addon 逐条合并进 UserDict
- 冰美式 bing'mei'shi 代价 0→1，bingmeishi 首选由第4升到第1
- v0.9.331：单音节 NBest45 只重排前20条，修复 zhong→狆 等生僻字首选
- v0.9.330：纠错前移到统一候选预览，空格/数字/点击共享纠错结果
- v0.9.329：纠错线程内前缀缓存，21 字母增量扩展 0.593ms
- v0.9.328：纠错过滤英文单词/技术缩写，cpu/test/github 恢复原样
- v0.9.327：纠错跳过数字输入，123/2026 恢复空输出，u1s1 恢复“有一说一”
- 打包 fcitx5 addon + CLI + 配置模板 + 输入法描述（数据依赖 libime-data）
- 修复 addon 配置：Library=libpinyinime、依赖 core 版本与运行时一致
