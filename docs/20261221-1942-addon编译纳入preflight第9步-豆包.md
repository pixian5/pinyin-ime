# addon 编译纳入 preflight 第 9 步（0.9.559）

时间：2026-12-21 19:42（Asia/Shanghai）
版本：0.9.558 → 0.9.559
类型：测试基础设施（不改产品行为）

## 一、问题

0.9.557 给 addon 加了数据指纹日志，当时只能这样「验证」：

- `ci_static` 里 grep 一下 `DATA | lm` 字面量在不在；
- chroot 里手工 `cmake … && make` 看一眼。

grep 能确认字符串在文件里，确认不了能不能编过；手工验证不会每次跑。
而 preflight 的 8 步里**没有任何一步碰 addon**（宿主没有 fcitx5 开发头，`pkg-config --exists Fcitx5Core` 为假）。

## 二、修法

新增 `scripts/addon_build_test.sh`（63 行）：

1. rsync 源码进 chroot（与 `rebuild_gate_cli.sh` 同参数，排除 `cpp/build`）；
2. chroot 内 out-of-tree 构建：`cmake /src347/fcitx5-addon -DCMAKE_BUILD_TYPE=Release && make -j4`，
   build 目录固定 `/tmp/addon_build_ci`（chroot 内持久，第二次走增量）；
3. 断言产物 `libpinyinime.so` 存在且非空，打印 `size=`。

接入 preflight 第 6 步（`addon_build`），9 步门禁：
`ci_static → changelog → version_mirrors → classifier(Py) → cpp_unit → addon_build → bench_snapshot → peak30 → path_consistency`。

## 三、验证

```
$ bash scripts/addon_build_test.sh
ADDON BUILD | OK libpinyinime.so size=1468296        rc=0   （首次 51s）

# 负路径：往 pinyinime.cpp 注入一行语法错误
$ bash scripts/addon_build_test.sh
ADDON BUILD | cmake/make 失败，末尾：
... error: expected ';' ... Error 1
rc=3                                                  ← 按预期失败
$ git checkout fcitx5-addon/pinyinime.cpp             ← 恢复，工作区无残留
```

`ci_static` 另加 3 条守卫（addon_build 在 STEP_NAMES、脚本可执行、脚本断言 `.so`）。

## 四、经验

- **「能 grep」不等于「能编」**：字符串守卫适合防删代码，不适合验语法/链接。addon 这种只有 chroot 才能编的模块，必须真编。
- **负路径要用真实失败验**：注入一行语法错误比读代码更能证明 exit 3 生效。
- **门禁步骤要能单独跑**：`preflight.sh --only addon_build` 让这步 51s 的成本可以随时单独承担。
