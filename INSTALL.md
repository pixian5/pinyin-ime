# pinyin-ime 安装指南

## 装完先自检（推荐第一条命令）

```bash
pinyin_ime_cli --check-install
```

> 命令名是 **`pinyin_ime_cli`**（下划线，无连字符）。**0.9.636 起 `pinyin-ime` 也能用**——包内装了一个
> 指向 `pinyin_ime_cli` 的符号链接，所以「包名当命令」（`pinyin-ime --check-install`）同样成立。
> 0.9.632～0.9.635 之间这条命令只能用 `pinyin_ime_cli`（那时还没有链接，写包名会 command not found）。

八项一起看（每项一行 `DOCTOR | <名字> <路径> size= mtime=`，最后一行 `DOCTOR | RESULT ...`）：
`lm` 语言模型、`dict` 词典（大小、日期，数据过旧会标 `AGE=old`）、`addon` 是否在 fcitx5 addondir、
`lexicon.txt` 补充词库、`char_trigram.bin` 字符重排、`font` / `font_match` 候选窗字体与匹配结果、
`user_dict.py` 用户词库脚本。

- `RESULT ok` → 装齐了，退出码 0；
- `RESULT warn data-old,…` → 数据是旧版（实测旧数据比参考数据低约 11pp），建议升级 libime-data；
- `RESULT warn addon-missing` → addon 没装进 fcitx5 目录（自编译用户常见）；
- `RESULT warn lexicon-missing / charlm-missing` → 包不完整（deb 曾漏装这两个文件，见 CHANGELOG 0.9.563）；
- 退出码 2 → 数据文件缺失，输入法无法工作。

## 从 deb 安装（Debian / Ubuntu）

主包 `pinyin-ime` 含 fcitx5 addon 与数据，`pinyin-ime-cli` 只含命令行程序（无 fcitx5 依赖，服务器/脚本可用）。

```bash
sudo apt install ./pinyin-ime_<ver>-1_amd64.deb ./pinyin-ime-cli_<ver>-1_amd64.deb
pinyin_ime_cli --check-install     # 应输出 RESULT ok
fcitx5 -r                          # 重载，然后在输入法列表里加 pinyin-ime
```

用 `apt` 而不是裸 `dpkg -i`，apt 会自己处理两包之间的 breaks 顺序。

### 老用户升级（0.9.332 及更早）

那些版本把 `/usr/bin/pinyin_ime_cli` 放在主包里。CLI 拆成独立包后靠
`Replaces` + `Breaks: pinyin-ime (<< 0.9.570)` 让 cli 包接管该文件。**三条路径只有两条能一次成功**：

```bash
# ✅ 推荐：apt 自己算顺序
sudo apt install ./pinyin-ime_<ver>-1_amd64.deb ./pinyin-ime-cli_<ver>-1_amd64.deb

# ✅ 裸 dpkg：加 --auto-deconfigure，或先主包后 cli
sudo dpkg -i --auto-deconfigure ./pinyin-ime-cli_<ver>-1_amd64.deb ./pinyin-ime_<ver>-1_amd64.deb
sudo dpkg -i ./pinyin-ime_<ver>-1_amd64.deb && sudo dpkg -i ./pinyin-ime-cli_<ver>-1_amd64.deb

# ❌ 会失败（dpkg 不做 deconfigure）
# sudo dpkg -i ./pinyin-ime-cli_<ver>-1_amd64.deb ./pinyin-ime_<ver>-1_amd64.deb
#   → installing pinyin-ime-cli would break pinyin-ime, and deconfiguration is not permitted
```

升级已装 0.9.570 及更新版本的用户不受影响（新主包不再含 CLI）。

四条路径可用 `bash packaging/deb_upgrade_smoke.sh` 在任何 chroot 里复跑（脚本会造一个 0.9.332 形态的假包，
逐条断言 apt / `--auto-deconfigure` / 先主后 cli 三条成功路径，以及「无 `--auto-deconfigure` 时必须被 Breaks 拦住」的负对照）。

## 已经用 apt 装过，又想试便携包？（混装须知）

可以，但请先知道会发生什么——这是最常见的路径，也是唯一会留下「包记录与文件内容不一致」的操作。

```bash
tar xzf pinyin-ime-runtime-<ver>-x86_64.tar.gz
cd pinyin-ime-runtime-<ver>-x86_64
sudo ./install.sh      # 覆盖到 /usr，与 deb 装的是同一批路径
fcitx5 -r
```

这时系统进入「混合态」。实测行为（`bash packaging/mixed_install_smoke.sh` 每次发版都重跑，
22 条断言）：

| 现象 | 实测结果 |
| --- | --- |
| 输入法还能不能用 | 能：`--check-install` 仍 ok，`nihao` 照常出「你好」 |
| `dpkg -V pinyin-ime` | 报 2~4 个文件内容不符（`libpinyinime.so`、`pinyin_ime_cli`；跨大版本时还有两个 `pinyinime.conf`），但**没有 missing**——deb 的文件一个没被删 |
| 卸掉便携包（`sudo ./uninstall.sh`）| 不会误删 deb 的文件（实测 19 个路径一个不少），但**被覆盖的那几个文件仍是便携版内容**：`dpkg -l` 说旧版、`pinyin-ime --version` 说便携版 |

也就是说：**卸掉便携包不等于回到官方包**。要真正回到官方包，重装一次即可（不必先卸干净）：

```bash
sudo apt install --reinstall ./pinyin-ime_<ver>-1_amd64.deb ./pinyin-ime-cli_<ver>-1_amd64.deb
# 或：sudo dpkg -i ./pinyin-ime_<ver>-1_amd64.deb ./pinyin-ime-cli_<ver>-1_amd64.deb

pinyin_ime_cli --check-install     # RESULT ok
dpkg -V pinyin-ime                 # 应无输出（干净）
```

想彻底避免混合态：要么只用 deb、升级也走 deb（能 `apt` 装新 deb 就直接覆盖），要么只用便携包、
先 `sudo ./uninstall.sh` 再装新便携包。

## 历史通道（S3，0.9.77 期，openEuler 22.03 aarch64）

> **这不是当前版本的分发方式。** 当前版本只走上面三种通道：deb（Debian/Ubuntu）、rpm、便携 tar，
> 产物在 GitHub Release `v0.9.6xx` 页，并用 `scripts/verify_release_artifacts.sh` 逐版真装复验。
> 下面这一节保留给「当年那台 openEuler aarch64 机器」的人，内容和命令都停在 0.9.77，不再更新；
> `scripts/download_from_s3.sh` / `scripts/upload_to_s3.sh` 也仍在（未删），但默认路径里没有新版本。


> 适用于 openEuler 22.03 aarch64，已预构建好的二进制可直接下载使用。
> 最新版本：**v0.9.77**（含 fcitx5 桌面集成 + Web 演示 + 纠错模块）

### 1. 安装 rclone

```bash
curl -O https://downloads.rclone.org/rclone-current-linux-arm64.zip
unzip rclone-current-linux-arm64.zip
cp rclone-*-linux-arm64/rclone /usr/local/bin/
```

### 2. 配置 S3

```bash
mkdir -p ~/.config/rclone
cat > ~/.config/rclone/rclone.conf << 'CONF'
[cst]
type = s3
endpoint = https://s3.cstcloud.cn
access_key_id = <your-access-key-id>
secret_access_key = <your-secret-access-key>
force_path_style = true
acl = private
provider = Other
CONF
```

### 3. 下载构建产物

```bash
# 下载全部文件（源码包 + 二进制包 + CLI + addon + fcitx5 + LM + dict + SHA256）
rclone copy cst:xbz/pinyin-ime/v0.9.77/ ./pinyin-ime/ \
    --user-agent "rclone/1.75.1 pinyin-ime"

# 或使用一键下载脚本
bash scripts/download_from_s3.sh cst v0.9.77
```

### 4. 校验完整性

```bash
cd pinyin-ime
sha256sum -c SHA256SUMS_v0.9.77
```

### 5. 运行

```bash
# 方式一：CLI 命令行（需要 libime 运行时库）
export LD_LIBRARY_PATH=/path/to/libime/lib:/path/to/fcitx5/lib
echo "nihao" | pinyin_ime_cli_v0.9.77 zh_CN.lm sc.dict
# 输出: 你好

# 方式二：解压二进制发行包（含 CLI + addon + LM + dict）
tar xzf pinyin-ime-0.9.77-bin.tar.gz
cd pinyin-ime-0.9.77-bin
echo "zhongguo" | bin/pinyin_ime_cli share/libime/zh_CN.lm share/libime/sc.dict
# 输出: 中国

# 方式三：fcitx5 桌面输入法（需要 fcitx5 运行时 + X11 环境）
# 将 addon 放入 fcitx5 addon 目录，配置 DataDir 指向 LM/dict 所在路径
cp libpinyinime_v0.9.77.so ~/.local/share/fcitx5/addon/  # 或系统 addon 目录
# 在 fcitx5 配置中添加 pinyinime 输入法

# 方式四：Web 演示
tar xzf pinyin-ime-0.9.77.tar.gz
cd pinyin-ime
python3 scripts/web_demo_v2.py --port 8080
# 浏览器访问 http://localhost:8080
```

### 产物清单（v0.9.77）

| 文件 | 大小 | 说明 |
|------|------|------|
| pinyin-ime-0.9.77.tar.gz | 64MB | 源码 tarball（297 文件） |
| pinyin-ime-0.9.77-bin.tar.gz | 33MB | 二进制发行包（CLI + addon + LM + dict） |
| pinyin_ime_cli_v0.9.77 | 750KB | CLI 前端二进制 |
| libpinyinime_v0.9.77.so | 831KB | fcitx5 输入法 addon |
| fcitx5_v0.9.77 | 439KB | fcitx5 服务（X11+DBus+Server 全功能） |
| zh_CN.lm | 34MB | 4-gram 语言模型 |
| sc.dict | 4.3MB | 拼音词典 |
| SHA256SUMS_v0.9.77 | 595B | SHA256 校验文件 |

### S3 路径结构

```
cst:xbz/pinyin-ime/
  ├── v0.9.49/    （历史版本）
  ├── v0.9.65/
  ├── v0.9.66/
  ├── v0.9.68/
  ├── v0.9.71/
  └── v0.9.77/    （最新版本）
      ├── pinyin-ime-0.9.77.tar.gz        # 源码包
      ├── pinyin-ime-0.9.77-bin.tar.gz    # 二进制包
      ├── pinyin_ime_cli_v0.9.77          # CLI
      ├── libpinyinime_v0.9.77.so         # fcitx5 addon
      ├── fcitx5_v0.9.77                  # fcitx5 服务
      ├── zh_CN.lm                        # 语言模型
      ├── sc.dict                         # 词典
      └── SHA256SUMS_v0.9.77             # 校验文件
```

### 上传新版本到 S3

```bash
# 构建完成后上传
bash scripts/upload_to_s3.sh 0.9.77
```

---

## 从源码构建


## 环境要求

- Linux (x86_64 / aarch64)
- C++20 编译器 (GCC 12+ / Clang 15+)
- CMake 3.16+
- Ninja
- conda-forge / micromamba (用于构建 fcitx5 + libime)

## 快速开始

### 1. 克隆仓库

```bash
git clone https://gitcode.com/laotongtian/pinyin-ime.git
cd pinyin-ime
```

### 2. 环境设置

```bash
source ./setup_env.sh
```

### 3. 构建

```bash
# 构建 fcitx5 + libime (首次，约30分钟；conda-forge 工具链，x86_64)
bash scripts/build_native_x86_64.sh

# 只要 CLI + addon（依赖系统已装 fcitx5/libime 开发包）
bash scripts/addon_build_test.sh && bash scripts/rebuild_gate_cli.sh
```

> 0.9.632 前的本文档写的是 build_native.sh / build_cpp.sh（无 `scripts/` 前缀），这两个文件**不存在**。
> 另有 `scripts/build_full_source.sh` 是不依赖 conda 的从零编译路径（早期 aarch64 期用过，现状见其文件头注释）。

### 4. 预热学习数据

```bash
bash scripts/warmup.sh
```

### 5. 验证

```bash
# 运行演示
bash scripts/demo.sh

# 运行全部测试
bash scripts/ci_test.sh
```

## 使用方法

### CLI 行模式

```bash
# 基本用法
echo "nihao" | ./run.sh
# 输出: 你好

# 多候选
echo "nihao" | "$PINYIN_IME_CLI" --quiet "$PINYIN_IME_LM" "$PINYIN_IME_DICT" 5
# 输出: 你好	你号	你毫	拟好	你耗

# 模糊音
echo "cifan" | "$PINYIN_IME_CLI" --quiet --top1 --fuzzy "$PINYIN_IME_LM" "$PINYIN_IME_DICT"
# 输出: 吃饭

# 纠错
echo "senme" | "$PINYIN_IME_CLI" --quiet --top1 --correct "$PINYIN_IME_LM" "$PINYIN_IME_DICT"
# 输出: 什么

# 双拼（小鹤方案）
echo "nihc" | "$PINYIN_IME_CLI" --quiet --top1 --shuangpin --sp-scheme xiaohe "$PINYIN_IME_LM" "$PINYIN_IME_DICT"
# 输出: 你好

# JSON 输出
echo "nihao" | "$PINYIN_IME_CLI" --json "$PINYIN_IME_LM" "$PINYIN_IME_DICT"
# 输出: ["你好","你号",...]

# 批量学习
echo -e "woaixuexi\t我爱学习" > learn.txt
echo "dummy" | "$PINYIN_IME_CLI" --learn-file learn.txt "$PINYIN_IME_LM" "$PINYIN_IME_DICT"
```

### CLI 交互模式

```bash
./run.sh
# 逐键输入，数字键选候选，空格/回车上屏
# Ctrl-E: 表情选择
# Ctrl-Z: 撤回上屏
# [/]: 翻页
# Home/End: 候选光标跳首/尾
```

### fcitx5 集成

```bash
# 构建 E2E 测试
bash scripts/build_e2e_test.sh

# 运行 E2E 测试
# (需要 fcitx5 server with testfrontend)
```

## 配置

### CLI 配置文件

位置: `~/.config/pinyin-ime/config`

```ini
lm_path=/path/to/zh_CN.lm
dict_path=/path/to/sc.dict
nbest=5
user_data=/home/user/.local/share/pinyin-ime
```

### 用户学习数据

位置: `~/.local/share/pinyin-ime/`

| 文件 | 说明 |
|------|------|
| user.history | 用户语言模型历史 |
| user.dict | 用户词典 |

CLI 和 fcitx5 addon 共享同一份数据。

## 故障排除

### 找不到语言模型

```
pinyin_ime_cli: 找不到语言模型（zh_CN.lm / sc.lm）
```

解决: 确认 `setup_env.sh` 正确设置路径，或手动指定:
```bash
echo "nihao" | "$PINYIN_IME_CLI" --top1 /path/to/zh_CN.lm /path/to/sc.dict
```

### pypinyin 未安装

```bash
pip install pypinyin
```

### 构建失败

```bash
# 检查工具链
which gcc cmake ninja micromamba

# 重新构建
bash scripts/build_native_x86_64.sh 2>&1 | tee build.log
```

## 性能

- 吞吐量: 166+ 句/秒
- P50 延迟: 33ms/键
- P99 延迟: 38ms/键
- 内存: ~50MB (含34MB语言模型)
