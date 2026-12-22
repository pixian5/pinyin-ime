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

## 性能门（RSS / 冷热 P95）在当前测试环境无法复现

- `scripts/release_check.sh` 会阻断「缺 `release/<ver>/perf-summary.json`」这一项，本版**确实没有**该文件。
- 原因不是没测，而是测不了：`scripts/run_input_regression_252.sh` 的计时依赖 LD_PRELOAD 探针
  （`latency_probe.cpp`）在 fcitx5 进程里 hook addon 的 `noteProfileKey`/`updateUI`；在本机 chroot
  （`/home/user/chroots/noble24`）里跑单条用例，功能判定 `PASS L01`，但 `gate.tsv` 不产生样本，
  汇总只能报「未捕获 gate 样本」。RSS 侧同理：chroot 内无法 `mount -t proc`（`permission denied`），
  读不到 `/proc/<pid>/smaps`。
- 结论：本版**不给性能数字**，也不用臆造数字放行。要在发布前补上这一门，需要一个能挂 `/proc` 的
  容器/虚拟机，或本机装上 GTK3 python 绑定后在宿主直接跑（宿主当前缺 `gi`，且没有装 addon）。

## 门禁覆盖不到的地方

- 没有任何一条自动化用例覆盖真实输入法客户端的**长时输入**（连续输入数小时的内存增长）。
- 7 客户端矩阵（终端 / 浏览器 / Electron 等）在 0.9.243 之后没有重跑，本版未复核。
- `xvfb_smoke.sh` 依赖本机已不存在的 `native-build` 构建树，当前不在门禁里。
