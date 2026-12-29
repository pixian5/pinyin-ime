# v@@VERSION@@ 已知边界

本文件是**维护在仓库里的模板**（`packaging/release/KNOWN-LIMITS.md`），装配发布目录时由
`scripts/make_release_dir.sh` 替换 `@@VERSION@@` 带进 `release/@@VERSION@@/`。
改边界就改这里，不要只改某个 release 目录里的副本。

## 测试镜像与真实系统的差异

- 测试镜像 `/etc/dpkg/dpkg.cfg.d/excludes` 有 `path-exclude=/usr/share/doc/*`，只留 `copyright`。
  因此包内的 `COPYRIGHT-wqy-microhei.txt` / `LICENSE-wqy-microhei.txt` / `LICENSE` 在裁剪镜像里
  看不见，`dpkg -V` 也会稳定误报 doc 文件 missing——这是镜像策略，不是包缺文件。
- 字体回归截图来自 chroot 内私有 Xvfb，DPI 由 `Xvfb -dpi` 模拟，不等同真实 HiDPI 屏幕的缩放/合成器路径。
- 冒烟全部在 Ubuntu 24.04（glibc 2.39）里跑。deb 的 `Depends` 里写着 `libc6 (>= 2.38)`，
  也就是 **Ubuntu 24.04+ / Debian 13+ 才能装**（22.04 的 glibc 2.35 会直接依赖不满足，这不是 bug）。
  RPM 通道在隔离 root 里核对过文件集合与 `rpm -V`，但没有在真机 Fedora/openSUSE 上做过输入实测。

## 与发行版 libime 的共存

- 包内**不带** `zh_CN.lm` / `sc.dict`，直接吃发行版 `libime-data`。系统若没装 `libime-data`，
  输入法面板能加载但候选为空——请先 `apt-get install libime-data`。
- 不能同时装自带 `sc.dict` 的第三方包（dpkg 会因文件冲突拒绝安装，这是有意的护栏）。

## 字体

- 缺字回退依赖系统装有 Noto CJK。只删包内 WQY、系统又没有 CJK fallback 时会出现方框。
- `/etc/xdg/fcitx5/conf/classicui.conf` 由 postinst 在**不存在时**创建默认值；用户已有该文件则
  完全不动（包括字体很小、主题不匹配这类「看起来像 bug」的情况）。

## 性能门（RSS / 冷热 P95）怎么测、门槛是多少

v0.9.615 起性能门是**真在跑的**，v0.9.616 起连「装进系统的 addon」也要跑，v0.9.617 起这些数字
与当轮构建的 deb 同源。以前那套「本环境测不了、所以本版不给性能数字」的说法已经作废。

- 入口：`packaging/deb_perf_smoke.sh`（装两枚 deb → 用包里的 `.so` 跑 20 条真实输入 → 断言
  样本数、功能、指标 → 默认卸包）；`preflight --with-packages` 的 `all_smoke` 也会在
  「全新首装」那一遍里跑同样的 20 条，两者断言完全相同。
- 探针注入依赖两条前提，缺一条就会「功能全对、延迟 0 样本」：
  ① 打包链接选项里**不能**有 `-Wl,-Bsymbolic-functions`（`packaging/debian/rules` 里用
  `DEB_LDFLAGS_STRIP` 摘掉，脚本会先断言这一点）；② 回归要在能读到 `/proc` 的环境里跑
  （本机 chroot 没有 `/proc` 挂载，用 `unshare -m` + `mount --rbind /proc` 临时挂）。
- 阈值（十进制）：启动稳态 `whole_rss_kb ≤ 82000`、真实输入后 `whole_rss_loaded_kb ≤ 120000`、
  addon 映射 `addon_rss_kb ≤ 70000`、冷 P95 `≤ 10ms`、热 P95 `≤ 8ms`。
- 两个 RSS 口径不可混用：`whole_rss_kb` 是「刚开始输入前的稳态」（与 0.9.252 soak 同义），
  `whole_rss_loaded_kb` 是「打完一轮之后」。实测 3 轮 69.5MB → 107.1MB → 107.1MB，后两轮零增长，
  属于一次性驻留（词典/候选缓存），不是泄漏。
- 0.9.617 实测：启动 69,648kB、输入后 107,024kB、addon 684kB、冷 5.647ms、热 4.624ms、gate 229 样本。

## 与官方包混装（便携包覆盖 deb）

先 `apt install` 官方包、再用 runtime tar 的 `install.sh` 覆盖装到 `/usr`，会进入「混合态」：
两个二进制（`libpinyinime.so`、`pinyin_ime_cli`）与（跨大版本时）两个 `pinyinime.conf` 的内容
被换成本版本，`dpkg -V pinyin-ime` 会报这几项内容不符，但**没有 missing**；卸载便携包**不会**
把内容还原成 deb 版，于是 `dpkg -l` 与 `pinyin-ime --version` 会报不同版本。
回到官方包只需重装一次官方 deb（`apt install --reinstall` 或 `dpkg -i`），详见 `INSTALL.md`。
发版门禁 `mixed_install` 步骤（22 条断言）覆盖这条路径，`bash packaging/mixed_install_smoke.sh` 可单跑。

## 改完配置怎么让它生效

`~/.config/fcitx5/conf/pinyinime.conf` 是**平铺 `key=value`（没有段头）**，与
`~/.config/fcitx5/conf/` 下其它 addon 的写法一致；文件不存在时用内置默认值。

改完之后，**注意 `fcitx5-remote -r` 不够**：它发的是 `ReloadConfig`，只重载 instance 级
配置（profile / 全局），**不会重载某个 addon 的配置**。要让 addon 重新读自己的 conf：

```bash
dbus-send --session --print-reply --dest=org.fcitx.Fcitx5 /controller \
    org.fcitx.Fcitx.Controller1.ReloadAddonConfig string:pinyinime
```

（或者直接重启 fcitx5：`fcitx5 -r -d`。）

重载后哪些项立即生效、哪些必须重启：

| 配置项 | 生效方式 |
|---|---|
| `NBest` / 模糊音 / 双拼 / 云拼音端点与密钥 | 重载即生效 |
| `ExtraDictText`（补充词库路径） | 重载即生效（真热换：旧词库引用计数归零后才释放，进行中的查找不被打断） |
| `DataDir` / `UserDataDir` | **必须重启 fcitx5**。重载时会在日志里明确告警并打出当前仍在用的旧路径 |

`DataDir` / `UserDataDir` 不做热切换是刻意的：换目录要重新加载系统词典与用户词典，
而 libime 的 `load` 是「追加」还是「替换」没有明确语义 —— 若是替换，当场就清空本次会话学到的
词；若是追加，两个目录的词会不断混在一起。换语言模型更要重建整个解码器，而它被连发线程与
多个输入上下文同时持有。这种数据风险不值得为了「少重启一次」去冒。

## 门禁覆盖不到的地方

- 没有任何一条自动化用例覆盖真实输入法客户端的**长时输入**（连续输入数小时的内存增长）。
- 7 客户端矩阵（GTK3 gedit / GTK4 gtk4-demo / Qt5 QTextEdit / Qt5 qterminal / X11 nedit / X11 xterm /
  Electron VS Code）**已在 v0.9.618 重跑并通过（7/7**，preedit / cursor / page / commit / idle 五项全过；
  首次重跑时是 3/7，四条原因都在测试环境与判定竞态，已修，见 `docs/20261223-0245-真实应用矩阵首次重跑3到7-豆包.md`）。
  复跑方式：`sudo -n bash scripts/preflight.sh --only real_app_matrix`（需要 proot 5.5 静态二进制，
  `PROOT_BIN` 可指定；chroot 里 2018 年版 proot 不行，Electron 需要 clone3）。
- 矩阵里的 qterminal 现在给了一份「不含 icons 的 `XDG_DATA_DIRS`」（`/tmp/ram_qterm_data`，符号链接
  `/usr/share` 里除 `icons` 之外的全部条目）：proot 下扫图标主题要 ~38s，去掉后同环境 38.7s → 3.2s，
  矩阵总耗时 136s → 96s。**这处环境差异只影响 qterminal 一个客户端**，其余客户端环境不变；
  矩阵验的是输入路径（preedit/cursor/page/commit/idle），不是图标主题。真机上 qterminal 有主题资源，
  启动是正常速度。xterm/nedit 走像素兜底而非 AT-SPI，属设计如此（X11 无 AT-SPI 桥接）。
- `xvfb_smoke.sh` 依赖本机已不存在的 `native-build` 构建树，当前不在门禁里。

## 拉丁字母与数字混输（v0.9.764 实测）

输入里带拉丁字母（`型号是a b一二三`、`快递单号是s f一二三四五六七八`、`车牌号是京A12345`）时，
三种门禁口径的表现并不一致：

- wrapper 两口径（`PINYIN_IME_GATE_DATA=chroot|host`）能保留拉丁串，只错中文部分；
- preflight 直连二进制口径会把**整句崩成异体字**（`产品型号`→`馋颦姓浩`、`快递单号`→`巜递蛋浩`、
  `一二三四五六七八`→`依饵馓撕勿硫期爸`）。这些字形无法穷举，白名单（`swap_all`）也就无从覆盖。

所以本项目的**编号类白名单只对纯中文句负责**，带拉丁字母的句子属于已知限制，不做白名单。
真要修这一族，得从输入侧做「字母段 + 中文段」分段解码，而不是在输出后补白名单。
