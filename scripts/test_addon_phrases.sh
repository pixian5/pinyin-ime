#!/bin/bash
# 多短语 addon 真实上屏验收（v0.9.200）
#
# 复用 test_runtime_fcitx5.sh：每个短语启动一次私有 Xvfb + fcitx5 + GTK3，
# 用 xdotool 真实敲键，检查「拼音 + 空格」提交的整句是否等于期望值。
# 目的不是跑全量 holdout，而是防止 addon 候选窗/索引映射在真实桌面里回归。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# v0.9.443：重试判定抽到独立库，便于单测覆盖。
. "$ROOT/scripts/addon_retry_lib.sh"
# v0.9.450：日志标记抽到共享库，生产端/校验端共用一份，避免改文案后断言漂移。
. "$ROOT/scripts/addon_log_lib.sh"

# 只放已经验证过、能稳定复现的短语；新增用例先在本地跑通再加入。
CASES=(
    "nihao|你好"
    # v0.9.331：单音节 NBest=45 的重排池回归；旧版本会被追加的生僻单字顶掉。
    "zhong|中"
    "zhang|长"
    "wang|王"
    "ta|他"
    "shijian|时间"
    "zhongguo|中国"
    "beifang|北方"
    "xianzai|现在"
    # v0.9.332：随包 data/lexicon.txt 的补充词必须能被 addon 读到并参与首选。
    "bingmeishi|冰美式"
    # v0.9.332：长句 #8 锁回归——补词 + CharLM 重排必须把「少糖的冰美式」顶到 top1。
    "bangwodianyibeishaotangdebingmeishi|帮我点一杯少糖的冰美式"
    # v0.9.333：长句 #10 锁切分重排——相邻单字词惩罚把「菜和」顶到「才喝」前面。
    "zhezhuozaijialianggecaiheyiwanmifan|这桌再加两个菜和一碗米饭"
    # v0.9.334：时间词 + jidian 语境把「几点」顶到「积淀」前面。
    "nimingtianzaoshangjidianchumen|你明天早上几点出门"
    # v0.9.336：事件名词 + 改期动词的相邻词搭配把「会议」顶到「回忆」前面。
    "xiazhouyidehuiyigaidaoxiawusandian|下周一的会议改到下午三点"
    "zhongguorenmin|中国人民"
    "jintiantianqihenhao|今天天气很好"
    "qinghuadaxue|清华大学"
    # v0.9.213：>=54 字母走 shadow 独立候选空间（长句真实上屏回归）。
    "wangjuchuanzaijiaoxueshijianzhongtongguojiangjiebangzhuxueshengzhangwogaidongzuojichu|王据传在教学实践中通过讲解帮助学生掌握该动作基础"
)
# v0.9.444：长句重试分支端到端自测。只跑这条长句，并在第一次成功时人为注入失败，
# 强制走「打印 ↻ + 原样重跑」路径，第二次必须真实通过。正常验收不设该开关。
LONG_CASE="${CASES[-1]}"
if [ "${ADDON_RETRY_SELFTEST:-0}" = 1 ]; then
    CASES=( "$LONG_CASE" )
    ADDON_FORCE_LONG_FAIL_ONCE=1
fi

# v0.9.330：P0 统一提交路径回归。字段：输入|期望|选词键|开纠错。
# 覆盖空格、数字选词、标点自动选首选、长句纠错；依赖 addon 的 EnableCorrect。
CORRECT_CASES=(
    "zhing|中|space|1"
    "zhing|重|2|1"
    "zhing!|中！ |space|1"
    "zhejiadianzhendejuile|这家店真的绝了|space|1"
)

PASS=0
FAIL=0
SKIP=0
for item in "${CASES[@]}"; do
    input="${item%%|*}"
    expect="${item#*|}"
    echo "--- $input → $expect ---"
    attempt=1
    while :; do
        # v0.9.523：自测注入改成「首轮不真实敲键」，直接宣告注入失败并进入重试。
        # 0.9.522 CI（run 50689368980）实证：首轮真实跑通后紧接着再跑第二遍，会出现
        # 只捕获到尾部「owgngaidongzuojichu」的抢焦点抖动，于是把「重试分支自测」本身判红。
        # 注入的目的只是让重试分支被走到并验证第二遍能真实上屏，首轮真假跑没有信息量，
        # 去掉它既省一半时间，也消掉这条双跑竞态。
        if [ "$attempt" = 1 ] && [ "${ADDON_FORCE_LONG_FAIL_ONCE:-0}" = 1 ]; then
            echo "  ${ADDON_LOG_INJECT}：首轮跳过真实敲键，直接验证重试分支"
            echo "  ${ADDON_LOG_RETRY}（排除一次性时序抖动）"
            ADDON_FORCE_LONG_FAIL_ONCE=0
            attempt=2
            continue
        fi
        log="$(mktemp /tmp/pinyin-addon-case.XXXXXX)"
        if PINYINIME_TEST_INPUT="$input" PINYINIME_TEST_EXPECT="$expect" \
           bash scripts/test_runtime_fcitx5.sh >"$log" 2>&1; then
            if grep -q "运行时冒烟：6 通过，0 失败，0 跳过" "$log"; then
                # v0.9.523：原先「首轮跑通后伪装失败」的注入块已上移到循环入口（不再真跑首轮），
                # 这里只负责正常判定通过。
                echo "  ${ADDON_LOG_PASS}$input + 空格 → $expect"
                PASS=$((PASS + 1))
                rm -f "$log"
                break
            fi
            echo "  ❌ 未完成真实上屏（可能缺 fcitx5/Xvfb/GTK 依赖）"
            tail -8 "$log" | sed 's/^/     /'
            SKIP=$((SKIP + 1))
            rm -f "$log"
            break
        fi
        # v0.9.442：长句（>=54 字母）在 CI 上偶发只捕获尾部（xdotool/GTK 时序），
        # 失败后原样重试一次；两次都失败才判 FAIL，仍能抓住真实候选回归。
        if addon_should_retry_long_sentence "${#input}" "$attempt"; then
            # v0.9.445：重试会删掉本轮日志，但首轮失败证据必须留下；
            # 落到 RUNNER_TEMP（本地 /tmp），CI 用 always() artifact 保留 7 天。
            EVID_DIR="${ADDON_RETRY_EVIDENCE_DIR:-${RUNNER_TEMP:-/tmp}/addon-retry-evidence}"
            mkdir -p "$EVID_DIR" 2>/dev/null || EVID_DIR="/tmp"
            EV_FILE="$EVID_DIR/addon-retry-first-fail-$(date +%s)-a${attempt}-${input:0:24}.log"
            if cp "$log" "$EV_FILE" 2>/dev/null; then
                FIRST_TEXT="$(grep -oE 'TEXT=\[[^]]*\]' "$log" | tail -1)"
                echo "  ${ADDON_LOG_EVIDENCE}：$EV_FILE | ${FIRST_TEXT:-无 TEXT}"
            else
                echo "  ${ADDON_LOG_EVIDENCE_FAIL}（继续重试，不改变判定）"
            fi
            echo "  ${ADDON_LOG_RETRY}（排除一次性时序抖动）"
            rm -f "$log"
            attempt=2
            continue
        fi
        echo "  ❌ $input 真实上屏失败"
        grep -E "FAIL|未得到|未加载|未注册" "$log" | tail -4 | sed 's/^/     /'
        FAIL=$((FAIL + 1))
        rm -f "$log"
        break
    done
done

# P0：纠错开启后的真实上屏矩阵（空格/数字/标点/长句）。
# v0.9.444：重试自测只跑长句，跳过纠错矩阵，避免把 4 条无关用例拖进来。
if [ "${ADDON_RETRY_SELFTEST:-0}" != 1 ]; then
for item in "${CORRECT_CASES[@]}"; do
    IFS='|' read -r input expect select_key enable_correct <<< "$item"
    echo "--- [correct] $input + $select_key → $expect ---"
    log="$(mktemp /tmp/pinyin-addon-correct.XXXXXX)"
    if PINYINIME_TEST_INPUT="$input" PINYINIME_TEST_EXPECT="$expect" \
       PINYINIME_TEST_SELECT_KEY="$select_key" \
       PINYINIME_TEST_ENABLE_CORRECT="$enable_correct" \
       bash scripts/test_runtime_fcitx5.sh >"$log" 2>&1; then
        if grep -q "运行时冒烟：6 通过，0 失败，0 跳过" "$log"; then
            echo "  ${ADDON_LOG_PASS}[correct] $input + $select_key → $expect"
            PASS=$((PASS + 1))
        else
            echo "  ❌ [correct] 未完成真实上屏"
            tail -8 "$log" | sed 's/^/     /'
            SKIP=$((SKIP + 1))
        fi
    else
        echo "  ❌ [correct] $input 真实上屏失败"
        grep -E "FAIL|未得到|未加载|未注册" "$log" | tail -4 | sed 's/^/     /'
        FAIL=$((FAIL + 1))
    fi
    rm -f "$log"
done
fi

echo ""
addon_log_summary_line "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
if [ "$SKIP" -ne 0 ]; then
    echo "缺少运行时依赖，未形成有效验收（CI 里应安装 fcitx5/Xvfb/xdotool/GTK3）"
    exit 1
fi
echo "$ADDON_LOG_ALL_PASS"
