# 0.9.618：修「装完候选永远为空」——deb 少了 libime-data，而静态守卫只盯着另一条打包路径

日期：2026-12-23 01:40 · 模型：豆包（Doubao）

## 一、问题是怎么暴露的

起因是核对发布目录里那份 `KNOWN-LIMITS.md`：它还写着「性能门在当前测试环境无法复现、本版不给性能数字」，
而 0.9.615 起性能门早就真在跑了。顺着这条线把「边界文件里说的每一件事」都对一遍时，翻到这一句：

> 包内**不带** `zh_CN.lm` / `sc.dict`，直接吃发行版 `libime-data`。系统若没装 `libime-data`，
> 输入法面板能加载但候选为空——请先 `apt-get install libime-data`。

于是去查 deb 到底有没有声明这个依赖：

```
$ grep '^Depends:' packaging/debian/control
Depends: libimecore0, libimepinyin0, fcitx5, ${shlibs:Depends}          ← 主包：没有 libime-data
Depends: libimecore0, libimepinyin0, ${shlibs:Depends}                  ← CLI 包：也没有
```

而 rpm 侧一直是硬 `Requires: libime-data`（`packaging/pinyin-ime.spec:29`）。
也就是说：**用户 `apt install ./pinyin-ime_0.9.617-1_amd64.deb`，apt 不会顺手装词典，装完输入法能加载、打拼音候选永远是空的。**
这正是「输入法坏了」最难自查的一种形态——功能全绿、面板正常、就是不出字。

## 二、为什么 361 个版本都没被门禁发现

`scripts/ci_static.sh` 里确实有守卫（v0.9.190 加的）：

```
check "deb 依赖 libime-data" grep -q 'libime-data' scripts/build_packages.sh
check "deb 依赖 libime 实现库" grep -q 'libimecore0, libimepinyin0' scripts/build_packages.sh
```

它们查的是 **`scripts/build_packages.sh`**（早期单包 deb 的打包脚本）。而真正发布的 deb 是
`dpkg-buildpackage` 按 **`packaging/debian/control`** 建出来的（0.9.571 起）。守卫盯着一条已经不当家的路，
另一条路上缺依赖没有任何人拦——而且 chroot 测试机里恰好已经装着 `libime-data`（编译 `libime*-dev` 时带的），
所以「装完 `--check-install` ok、addon 冒烟通过」全都正常，缺的只在新机器上才会显形。

## 三、改了什么

1. `packaging/debian/control`：主包与 CLI 包的 `Depends` 都补上 `libime-data`（与 rpm 的 `Requires` 对齐）。
2. `scripts/ci_static.sh` 新增三条守卫，直接查真正当家的那两个文件：
   - `debian/control` 主包 `Depends` 含 `libime-data`；
   - `debian/control` CLI 包 `Depends` 含 `libime-data`；
   - `debian/pinyin-ime.postinst` 里要有缺数据时的安装提示。
   负对照：把 control 里那一段 `libime-data, ` 删掉，awk 取行 + grep 立刻 rc=1（抓得到）。
3. `packaging/debian/pinyin-ime.postinst`：装完自查 `$(PINYIN_IME_LIBIME_DATA_DIR:-/usr/share/libime)` 下
   有没有 `sc.dict` / `zh_CN.lm`；都没有就打印三行可复制的修法（`apt-get install -y libime-data` →
   `pinyin_ime_cli --check-install` 复查）。**只提示、绝不失败**：`dpkg -i --force-depends`、
   手工解包、裁剪镜像这几种路子仍会落到这个状态，不能让安装红。
4. `packaging/deb_build_smoke.sh` 新增两条真装断言：
   - 装好后 `dpkg -s pinyin-ime` 的 `Depends` 必须含 `libime-data`（防依赖被删）；
   - 把 `PINYIN_IME_LIBIME_DATA_DIR` 指到空目录直接跑已装的 postinst，必须「输出含 libime-data + 返回 0」（负对照）。

## 四、实测

- `all_smoke` 0.9.618：tar 31s / rpm 37s / **deb 542s**，`ALL SMOKE | OK`。
- deb 通道第二遍（全新首装 + 性能）日志里出现：
  `ok 包声明的依赖含 libime-data`、`ok 缺解码数据时 postinst 给提示且不失败（负对照）`、
  `DEB PERF SMOKE | ok=11 fail=0`、`STAGE install=131 lifecycle=103`。
- `release/0.9.618`：4 产物 + `SHA256SUMS` `sha256sum -c` 4/4 OK + 三份说明 +
  `perf-summary.json`（`version=release_version=0.9.618`、启动 69,920kB、输入后 106,860kB、冷 4.975ms、热 4.359ms）。
- `ci_static.sh`：三条新守卫全绿，静态检查全部通过（负对照见第三节）。
- `release_check.sh` / `longspan_upgrade.sh` 结果见 `docs/20261223-0140-当前开发进度-豆包.md`。

## 五、顺手修的文档说谎

`packaging/release/KNOWN-LIMITS.md` 的「性能门无法复现」整节重写为「性能门怎么测、门槛是多少、
0.9.617 实测数字」，并写清两条前提（不能带 `-Wl,-Bsymbolic-functions`、要在能读 `/proc` 的环境里跑）。
这份模板会被装配进每个 `release/<ver>/`，说错等于每版都在给用户传错话。

## 六、经验

- **守卫要盯着真正出货的那条路**。同一个「依赖声明」有两处（`build_packages.sh` 与 `debian/control`），
  只守旧的那处，等于没守。加守卫时先问一句：这个文件今天还参与发布吗？
- **测试机装了某个包，会让「缺依赖」这类 bug 完全隐身**。断言要落在「包声明的元数据」上，
  不能只看「装完功能正常」。
- 提示类输出要有**可复制的修法**（一条命令 + 一条复查命令），否则等于让用户去翻文档。
