# USERDICT GUARD：空 user.dict 不再覆盖 extra-dict（0.9.317）

## 结论

`#8` 的真正丢点不在候选池、rerank、长度过滤或去重，而在 CLI 加载用户数据的顺序：

1. `cpp/pinyin_ime_cli.cpp:1690` 先把 `--extra-dict` 加载进 `UserDict`（`冰美式` 在这里）；
2. `cpp/pinyin_ime_cli.cpp:2348` 随后加载 `--user-data/user.dict`；
3. 空 `user.dict`（339B，正常序列化的空词典）调用 `PinyinDictionary::load(UserDict, Binary)` 时清空了已有 `UserDict`，`冰美式` 随之消失；
4. 原始 nbest 里没有正确整句，后序 rerank/filter/dedupe 根本看不到它。

## 修复

只改加载保护，不改候选算法、不改排序、不改池子：

- 在 `:2348` 前先把 `user.dict` 解析到临时 `PinyinDictionary`；
- 用 `trie(UserDict)->empty()` 判断条目数；
- 文件不存在、解析异常、条目为 0：跳过，不覆盖现有 `UserDict`；
- 条目非 0：按原逻辑加载；
- 新增明确日志：`用户词典为空，跳过（不覆盖 --extra-dict）`。

## 验证

环境：chroot `/home/user/chroots/noble24`，CLI `pinyin_ime_cli.new`（0.9.317），LM `zh_CN.lm`，DICT `sc.dict`，charLM `char_trigram.bin`，词库 `data/lexicon.txt`，真实空词典样本 339B。

### 真实空 user.dict + 既有 history

- 目录：`/tmp/u_fresh_emptyhist`（`user.dict` 339B + `user.history` 3886B）；
- 守卫日志：`用户词典为空，跳过（不覆盖 --extra-dict）`；
- 命令：`--top-k 10 --extra-dict data/lexicon.txt --user-data <dir> <lm> <dict> 40`；
- `#8` 正确句 **rank 2**，进 top10；
- 10 条长句：top1 **8/10**，top10 **10/10**；
- 30 条旧词：top1 **27/30**，相对旧快照 regress **0**。

### 非空 user.dict 不误伤

- 377B `user.dict` 目录：日志为 `已加载用户数据`，未走跳过分支；
- `#8` 仍 rank 2，说明守卫只拦空词典，不拦正常用户词库。

### 边界

- 纯空目录（无 `user.history`）不是本轮“真实用户”口径，未用于结论；真实用户目录保留 history。
- 默认 `nbest=5` 的短输入池仍只收 10 条，#8 在默认产品输出中不会因本修复凭空进 top10；本轮 top10 数据统一使用 `nbest=40`，与上一轮 `POOL IMPACT` 同口径。
- 未改 `collect_candidates` 的 10 条短池、`--top-k`、rerank 或 charLM。

## 复现

```bash
# 构造 339B 空词典
rm -rf /tmp/u_newempty && mkdir /tmp/u_newempty
printf 'nihao\n' | pinyin_ime_cli --quiet --user-data /tmp/u_newempty \
  /usr/lib/x86_64-linux-gnu/libime/zh_CN.lm /usr/share/libime/sc.dict 5 >/dev/null
cp /tmp/u_newempty/user.dict /tmp/empty339.dict

# 保留真实 history，替换为空词典
rm -rf /tmp/u_fresh_emptyhist && mkdir /tmp/u_fresh_emptyhist
cp /tmp/u_fresh/user.history /tmp/u_fresh_emptyhist/
cp /tmp/empty339.dict /tmp/u_fresh_emptyhist/user.dict

# #8 单条
printf 'bangwodianyibeishaotangdebingmeishi\n' | \
  PINYINIME_CHAR_LM=data/char_trigram.bin pinyin_ime_cli \
  --top-k 10 --extra-dict data/lexicon.txt --user-data /tmp/u_fresh_emptyhist \
  /usr/lib/x86_64-linux-gnu/libime/zh_CN.lm /usr/share/libime/sc.dict 40
```

## 版本与提交

- 版本：`0.9.317`
- 代码：`cpp/pinyin_ime_cli.cpp`
- 未改算法；本轮提交只含修复、版本镜像与文档。
