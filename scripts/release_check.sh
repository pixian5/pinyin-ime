#!/bin/bash
# release_check.sh — 发布前门禁（v0.9.243）
#
# 把「发版前要人工确认的六处一致性」变成一条命令：
#   VERSION ↔ CLI 二进制 / addon 配置 / CHANGELOG / README / 文档索引 / 准确率基线
# 再加静态检查、单元测试、CLI 快照。任何一项失败即拒绝通过。
#
# 用法:
#   bash scripts/release_check.sh            # 常规门禁（不需要编译产物齐全）
#   bash scripts/release_check.sh --full     # 追加：安装矩阵 + chroot 准确率评测
#
# 退出码: 0=可发布, 1=有阻断项
set -uo pipefail
# v0.9.621：本脚本原先那批固定名 /tmp 日志改成本次运行私有目录。/tmp 带 sticky 位，且本机 root 缺
# CAP_DAC_OVERRIDE——sudo 跑过门禁后普通用户写不进（反向亦然），重定向失败会被记成断言失败，
# 还会 tail 出上一轮旧日志（0.9.619 就因此出现过假的性能回归）。
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/release-check.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
VERSION=$(cat VERSION)
FULL=0
[ "${1:-}" = "--full" ] && FULL=1

PASS=0; FAIL=0; WARN=0; BLOCKERS=()
ok(){ PASS=$((PASS+1)); echo "  ✅ $*"; }
ng(){ FAIL=$((FAIL+1)); BLOCKERS+=("$*"); echo "  ❌ $*"; }
warn(){ WARN=$((WARN+1)); echo "  ⚠ $*"; }
# check 名字 命令...；命令必须自行返回 0/非 0
check(){ local name="$1"; shift; if "$@" >$_TMPD/out.log 2>&1; then ok "$name"; else ng "$name"; sed -n '1,4p' $_TMPD/out.log | sed 's/^/     /'; fi; }

echo "=== 版本一致性（VERSION=$VERSION）==="
check "VERSION 格式为 x.y.z" bash -c "echo '$VERSION' | grep -Eq '^[0-9]+\\.[0-9]+\\.[0-9]+$'"
check "CHANGELOG 含 v$VERSION 小节" grep -q "^## v$VERSION" CHANGELOG.md
check "README 声明当前源码版本=$VERSION" grep -q "\`$VERSION\`" README.md
check "文档索引含 v$VERSION 条目" grep -q "v$VERSION" 文档索引.md
if [ -x cpp/build/pinyin_ime_cli ]; then
    check "CLI 二进制版本=$VERSION" bash -c "[ \"\$(cpp/build/pinyin_ime_cli --version 2>/dev/null)\" = \"pinyin_ime_cli $VERSION\" ]"
else
    warn "未找到 cpp/build/pinyin_ime_cli，跳过二进制版本校验"
fi
if [ -f fcitx5-addon/build/pinyinime.conf ]; then
    check "addon 配置版本=$VERSION" grep -qx "Version=$VERSION" fcitx5-addon/build/pinyinime.conf
else
    warn "未找到 fcitx5-addon/build/pinyinime.conf，跳过 addon 版本校验"
fi
base_ver=$(python3 -c "import json;print(json.load(open('bench/baseline.json'))['version'])" 2>/dev/null || echo "")
base_frozen=$(python3 -c "import json;print(json.load(open('bench/baseline.json')).get('_冻结基线版本',''))" 2>/dev/null || echo "")
if [ -n "$base_ver" ]; then
    if [ "$base_ver" = "$VERSION" ]; then
        ok "准确率基线版本=$VERSION"
    elif [ -n "$base_frozen" ] && [ "$base_ver" = "$base_frozen" ] && grep -q '冻结基线' docs/RELEASE_GATE.md; then
        ok "准确率基线版本=$base_ver（冻结基线，见 docs/RELEASE_GATE.md）"
    else
        warn "基线版本为 $base_ver（未随版本前移，确认是否有意）"
    fi
else
    warn "读不到 bench/baseline.json 的 version"
fi

echo "=== 性能门（v0.9.255）==="
PERF_SUMMARY="${PERF_GATE_SUMMARY:-release/$VERSION/perf-summary.json}"
if [ -s "$PERF_SUMMARY" ]; then
    check "整进程≤82MB / addon≤70MB / 冷P95≤10ms / 热P95≤8ms" bash scripts/perf_gate_check.sh "$PERF_SUMMARY"
    # 摘要必须是给这个版本打的：旧版本摘要（或忘带 release_version 的老摘要）混进来时，
    # 数字看着全绿，实际测的是上一个包 —— 这比缺摘要更危险。
    pv=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('release_version',''))" "$PERF_SUMMARY" 2>/dev/null)
    # v0.9.617：摘要里那个 `version` 字段以前写死 0.9.255（回归脚本诞生时的版本），
    # 于是同一份摘要里出现 version=0.9.255 与 release_version=<本版> 两个互相打脸的版本号。
    # 现在回归脚本读仓库 VERSION 写入，这里一并断言，两个字段必须同时与本版一致。
    hv=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('version',''))" "$PERF_SUMMARY" 2>/dev/null)
    if [ -n "$hv" ] && [ "$hv" != "$VERSION" ]; then
        ng "性能摘要 version=$hv 与 VERSION=$VERSION 不一致（回归脚本未读仓库 VERSION？）"
    fi
    # v0.9.617：性能数字必须来自「装进系统的那份 addon」，不是仓库自编译产物。
    # 只有从 dpkg 装出来的 .so 才能代表用户实际拿到的包；仓库产物测出来再绿也不算发布证据。
    ap=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('addon_path','') or '')" "$PERF_SUMMARY" 2>/dev/null)
    case "$ap" in
        /usr/lib/*) ok "性能证据来自已装 addon：$ap" ;;
        "")         warn "性能摘要缺 addon_path（老摘要），无法确认被测 addon 来自安装包" ;;
        *)          ng "性能摘要 addon_path=$ap 不在 /usr/lib 下（测的是仓库产物，不是发布包）" ;;
    esac
    if [ "$pv" = "$VERSION" ]; then
        ok "性能摘要版本=$pv（与本版一致，version 字段同为 $pv）"
    elif [ -z "$pv" ]; then
        warn "性能摘要缺 release_version（老摘要），无法确认是给 $VERSION 打的"
    else
        ng "性能摘要版本=$pv 与 VERSION=$VERSION 不一致（旧摘要混入？重跑 deb_perf 生成）"
    fi
else
    ng "性能门缺少摘要 $PERF_SUMMARY（正式发布必须提供真实测量值）"
fi

echo "=== 门禁文档 ==="
check "门禁清单 docs/RELEASE_GATE.md 存在" test -f docs/RELEASE_GATE.md
check "门禁清单含 nedit shim 边界" grep -q 'nedit_xim_shim' docs/RELEASE_GATE.md
check "门禁清单含真实应用矩阵说明" grep -q '真实应用矩阵' docs/RELEASE_GATE.md
check "门禁清单含冻结基线说明" grep -q '冻结基线' docs/RELEASE_GATE.md

echo "=== 静态检查 ==="
check "ci_static.sh" bash scripts/ci_static.sh

echo "=== 单元测试 ==="
CXX="${CXX:-g++}"
if command -v "$CXX" >/dev/null 2>&1; then
    if "$CXX" -std=c++20 -O1 -Icpp cpp/quick_input_test.cpp -o $_TMPD/qt >$_TMPD/qt.log 2>&1; then
        if $_TMPD/qt >$_TMPD/qt_run.log 2>&1; then ok "quick_input_test 全通过（$(grep -o '[0-9]* passed' $_TMPD/qt_run.log | head -1)）"; else ng "quick_input_test 有失败"; tail -3 $_TMPD/qt_run.log | sed 's/^/     /'; fi
    else
        ng "quick_input_test 编译失败"; sed -n 1,3p $_TMPD/qt.log | sed 's/^/     /'
    fi
else
    warn "无 $CXX，跳过单元测试"
fi

echo "=== 编译警告 ==="
check "无 -Wall -Wextra 警告（单测）" bash scripts/warnings_check.sh

echo "=== CLI 功能（快捷词）==="
if [ -x cpp/build/pinyin_ime_cli ]; then
    check "phrase-add/del/list 行为" bash scripts/cli_features_test.sh
else
    warn "缺 CLI，跳过快捷词行为测试"
fi

echo "=== 覆盖率 / Sanitizer（单测）==="
check "单测覆盖率 ≥90%" bash scripts/coverage.sh --unit
check "ASan/UBSan 单测" bash scripts/sanitizer_test.sh
check "模糊测试（500 次）" bash scripts/fuzz_test.sh 500

echo "=== CLI 快照 ==="
if [ -x cpp/build/pinyin_ime_cli ] && [ -f /usr/share/libime/zh_CN.lm ]; then
    check "快照逐条一致" bash scripts/cli_snapshot_test.sh
else
    warn "缺 CLI 或系统 LM，跳过快照测试"
fi

if [ "$FULL" = 1 ]; then
    echo "=== 安装矩阵 ==="
    check "三条安装路径" bash scripts/test_install.sh --skip-build
    echo "=== 升级矩阵（deb）==="
    check "旧版→当前→回滚→卸载" bash scripts/test_upgrade_matrix.sh
    echo "=== fcitx5 运行时 ==="
    if bash scripts/test_runtime_fcitx5.sh >$_TMPD/runtime.log 2>&1; then
        if grep -q "[SKIP]" $_TMPD/runtime.log; then
            warn "运行时测试跳过（$(head -1 $_TMPD/runtime.log)）"
        else
            ok "addon 在真实 fcitx5 中加载/注册（$(grep -o '[0-9]* 通过' $_TMPD/runtime.log | tail -1)）"
        fi
    else
        ng "fcitx5 运行时冒烟失败"
        tail -4 $_TMPD/runtime.log | sed 's/^/     /'
    fi
    echo "=== 准确率评测 ==="
    check "准确率不低于基线" bash scripts/eval_chroot.sh
fi

echo
echo "===== 发布门禁：通过 $PASS / 阻断 $FAIL / 提醒 $WARN ====="
if [ "$FAIL" -gt 0 ]; then
    printf '阻断项:\n'; printf '  - %s\n' "${BLOCKERS[@]}"
    exit 1
fi
echo "可以发布 ✅"
