# CLI 安装自检 `--check-install`：一条命令看「装齐没」（0.9.564）

时间：2026-12-21 20:27（Asia/Shanghai）
版本：0.9.563 → 0.9.564
类型：新增只读子命令（不改任何输入行为）

## 一、为什么要这个

最近六版查出来的问题，全都属于「装了但没生效」，而且**都不报错**：

| 缺陷 | 用户看到的现象 | 真实原因 |
| --- | --- | --- |
| 0.9.556 | 打字不准，覆盖率明显低 | 用的是 2022 系统数据（比参考数据低 11.75pp） |
| 0.9.557 | 无现象（只写日志） | `AGE=old` 只在日志里，没人看 |
| 0.9.563 | 补充词库不生效、字符重排不加载 | deb 包漏装两个数据文件 |
| 0.9.562 | 自编译 addon 延迟数字偏乐观 | 探针找不到 addon 目录 |

这四类的共同点是「用户无法自助归因」。所以需要一个**用户可自己跑**的入口，而不是让他去翻日志。

## 二、实现

`pinyin-ime --check-install`（只读，不初始化引擎、不改任何文件）：

```
DOCTOR | lm /usr/lib/x86_64-linux-gnu/libime/zh_CN.lm size=17459134 mtime=2022-02-10 AGE=old
DOCTOR | dict /usr/share/libime/sc.dict size=2804625 mtime=2022-02-10 AGE=old
DOCTOR | addon not-found（试过 4 个 fcitx5 addondir）
DOCTOR | lexicon.txt missing /usr/share/pinyin-ime/lexicon.txt
DOCTOR | char_trigram.bin missing /usr/share/pinyin-ime/char_trigram.bin
DOCTOR | RESULT warn data-old,addon-missing,lexicon-missing,charlm-missing
```

- 五项检查：LM / 词典（大小、mtime、`AGE=old`）、addon（四处 fcitx5 addondir）、
  `lexicon.txt`、`char_trigram.bin`。
- 退出码契约：`0` 全好；`1` 有警告（仍能打字）；`2` 致命（数据缺失）。
- 复用 `cpp/data_fingerprint.h`，与 addon 启动日志、`--data-info` 同一套字段名（`size=` / `mtime=` / `AGE=old`）。

**命名避开 `--doctor`**：CLI 里已有一个 v0.9.90 的 `--doctor`「一键诊断」（检查环境/依赖/显示/功能测试）。
本次没有改它，也没有合并——新增独立 `--check-install`，零行为变化。
（一开始我误用了 `--doctor` 名字，编译报变量重定义才发现在，已改名。）

## 三、三种环境的实测

| 环境 | 结果 | 退出码 |
| --- | --- | --- |
| 宿主（2022 系统数据、未装 addon、无共享数据） | `RESULT warn data-old,addon-missing,lexicon-missing,charlm-missing` | **1** |
| chroot（2024 参考数据、addon 已装、数据齐） | `RESULT ok ok`，逐项 size/mtime 齐全 | **0** |
| 传不存在的 lm/dict（`/nope/...`） | `RESULT warn data-missing,...` | **2** |

chroot 那次同时证明了三件事：数据是 2024-01-17 那份（22138741 字节）、addon 在 `fcitx5/` 下、
`lexicon.txt` 与 `char_trigram.bin` 都装到了 `/usr/share/pinyin-ime/`。

旧 `--doctor` 仍正常输出「pinyin-ime 诊断工具 v0.9.90 / 全部通过 (6 项检查)」，未被影响。

`ci_static` +4 守卫（`--check-install` 存在、help 列出、`RESULT` 行、旧 `--doctor` 只出现一次）。

## 四、经验

- **「装了但没生效」需要用户可自证的入口**：日志只有开发会看；一条 `--check-install` 能让用户把问题
  归到「数据旧 / 缺文件 / addon 没装」三类之一，省掉一轮来回。
- **加子命令前先 grep 同名**：项目 344 个版本里已有 `--doctor`，我按直觉起名撞了；
  编译报错才发现，但更糟的情况是「同名不同义、静默走旧分支」。改名后两者并存，互不影响。
- **自检必须只读**：不 `ensureFullEngine()`、不写 user-data，才能在任何环境（含 CI 容器）随时跑。
