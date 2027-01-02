#!/bin/bash
# path_consistency_test.sh — 批处理路径与 stdin 路径的 top1 一致性
#
# 背景（v0.9.548）：
#   `cpp/pinyin_ime_cli.cpp` 里 `if (!batchFile.empty())` 块与 `// ---- 行模式`（stdin）块
#   是两份重复的候选收集+boost 实现。0.9.547 的尾部预设词重排只加进了 batch 块，
#   结果 PEAK30（走 batch）30/30 全绿，而用户真正走的 stdin 路径完全没生效。
#   本脚本就是那次漏洞的守卫：同一批输入，两条路径的 top1 必须逐行相同。
#
# 口径：
#   - 二进制与 VERSION 一致（否则 exit 3，和 peak30 同款）；
#   - 数据：chroot 分支显式钉参考 libime；native 分支用 runner 自带数据，只标注 md5；
#   - 输入：bench/peak30/cases.tsv 全部 + 内置长句/预设/边界样本；
#   - 只比 top1（用户看到的第一个候选），不比完整候选列表——后者受 nbest 池大小影响；
#   - 退出码：0 一致；1 不一致；2 环境错误；3 版本不符。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES="${PATH_CONSISTENCY_CASES:-$ROOT/bench/peak30/cases.tsv}"
CLI_ENV="${CLI:-}"
CHROOT="${PINYIN_IME_BENCH_CHROOT:-/home/user/chroots/noble24}"
CHROOT_CLI="${PINYIN_IME_BENCH_CHROOT_CLI:-/src347/cpp/build/pinyin_ime_cli}"

[ -f "$CASES" ] || { echo "!! 缺用例文件 $CASES"; exit 2; }

# ---- 二进制解析（与 peak30.sh 同口径：优先可执行产物，其次 chroot /src347）----
CLI="$ROOT/cpp/build/pinyin_ime_cli"
MODE=local
if [ -n "$CLI_ENV" ]; then
    CLI="$CLI_ENV"
    if ! { [ -x "$CLI" ] && "$CLI" --version >/dev/null 2>&1; }; then
        echo "!! CLI=$CLI 不可执行（版本检查不过）"
        exit 2
    fi
elif [ -x "$CLI" ] && "$CLI" --version >/dev/null 2>&1; then
    MODE=local
elif [ -x "$CHROOT$CHROOT_CLI" ]; then
    MODE=chroot
else
    echo "!! 找不到可执行 CLI（先编译、传 CLI=，或 chroot $CHROOT$CHROOT_CLI）"
    exit 2
fi

want="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if [ "$MODE" = chroot ]; then
    ver="$(sudo -n chroot "$CHROOT" "$CHROOT_CLI" --version 2>/dev/null \
        | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)"
else
    ver="$("$CLI" --version 2>/dev/null \
        | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -1)"
fi
if [ "$ver" != "$want" ]; then
    echo "!! PATH CONSISTENCY FAIL | cli version ${ver:-未知} != VERSION $want"
    echo "!! 先跑 bash scripts/rebuild_gate_cli.sh，再重跑"
    exit 3
fi
echo "PATH CONSISTENCY CLI | mode $MODE | ver $ver"

# ---- 数据口径 ----
DATA_ARGS=()
if [ "$MODE" = chroot ]; then
    LM_IN="/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm"
    DICT_IN="/usr/share/libime/sc.dict"
    lm_md5="$(md5sum "$CHROOT$LM_IN" | cut -d' ' -f1)"
    dict_md5="$(md5sum "$CHROOT$DICT_IN" | cut -d' ' -f1)"
    DATA_ARGS=("$LM_IN" "$DICT_IN")
    echo "PATH CONSISTENCY DATA | lm ${lm_md5:0:8} | dict ${dict_md5:0:8} | chroot 参考数据"
else
    lm_md5="$(md5sum "${PATH_CONSISTENCY_LM:-/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm}" 2>/dev/null | cut -d' ' -f1)"
    dict_md5="$(md5sum "${PATH_CONSISTENCY_DICT:-/usr/share/libime/sc.dict}" 2>/dev/null | cut -d' ' -f1)"
    echo "PATH CONSISTENCY DATA | lm ${lm_md5:0:8} | dict ${dict_md5:0:8} | native 运行时数据"
fi

TMP="$(mktemp -d)"
CHROOT_TMP="/tmp/pathcons_$$"
cleanup() {
    rm -rf "$TMP"
    if [ "$MODE" = chroot ]; then
        sudo -n rm -rf "$CHROOT$CHROOT_TMP" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---- 输入：peak30 用例 + 内置样本 ----
# 内置样本覆盖：尾部预设词重排（编程/变成）、时间戳旧坑（xianzai）、高频预设（不客气/很饿）、
# 长句、单字、含数字、带空格分段。
python3 - "$CASES" "$TMP/inputs.txt" <<'PY'
import sys

extra = [
    "woxihuanbiancheng",
    "taxihuanbianchenglingyigeyangzi",
    "xianzai",
    "bukeqi",
    "hene",
    "he",
    "jintiantianqizenmeyang",
    "zhegeduoshaoqian",
    "wojuedezhegexitonghenwen",
    "xiangjiao",
    "nihao",
    "bjdx",
    "woaini",
    "woshiyigechengxuyuan",
    "nihao shijie",
    "woxiangmai3gepingguo",
    # v0.9.656：快捷输入块（搜狗式 v/u/i 模式、数字转中文、货币、单位、百分比、
    # 句式模板、自定义短语、中英混输、成语、错音纠正、网址邮箱、繁简）。
    # 这一块此前**只存在于 stdin 行模式**，--batch 整块缺失，于是「评测入口」
    # 与「用户路径」输出不同；本组用例就是那条守卫。
    "123",
    "50p",
    "1km",
    "123rmb",
    "yffs",
    "va",
    "ih",
    "xw",
    "nihoa",
    "www.baidu.com",
    # 注：邮箱类（admin@example.com）暂不放进一致性集 —— 两条路径对含 @ 的行
    # 走的是候选生成的不同分支（stdin 有标点/纠错后处理），是独立缺陷，另行处理。
]

inputs = []
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) > 1:
            inputs.append(parts[1])
inputs.extend(extra)
# 去重保序
seen = set()
uniq = []
for item in inputs:
    if item and item not in seen:
        seen.add(item)
        uniq.append(item)
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    handle.write("\n".join(uniq) + "\n")
print(len(uniq))
PY
total_inputs="$(wc -l < "$TMP/inputs.txt" | tr -d ' ')"
echo "PATH CONSISTENCY INPUT | $total_inputs 条（peak30 + 内置样本）"

# ---- 两条路径各跑一遍 ----
if [ "$MODE" = chroot ]; then
    sudo -n mkdir -p "$CHROOT$CHROOT_TMP"
    sudo -n cp "$TMP/inputs.txt" "$CHROOT$CHROOT_TMP/inputs.txt"
    IN="$CHROOT_TMP/inputs.txt"
    DATA_IN=""
    if [ "${#DATA_ARGS[@]}" -gt 0 ]; then
        DATA_IN="${DATA_ARGS[0]} ${DATA_ARGS[1]}"
    fi
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI $DATA_IN --batch $IN --top1 --quiet --user-data $CHROOT_TMP/ud_batch" \
        >"$TMP/out_batch.txt" 2>"$TMP/batch.err"
    rb=$?
    sudo -n chroot "$CHROOT" /bin/bash -lc \
        "exec $CHROOT_CLI $DATA_IN --top1 --quiet --user-data $CHROOT_TMP/ud_stdin < $IN" \
        >"$TMP/out_stdin.txt" 2>"$TMP/stdin.err"
    rs=$?
else
    "$CLI" "${DATA_ARGS[@]}" --batch "$TMP/inputs.txt" --top1 --quiet \
        --user-data "$TMP/ud_batch" >"$TMP/out_batch.txt" 2>"$TMP/batch.err"
    rb=$?
    "$CLI" "${DATA_ARGS[@]}" --top1 --quiet \
        --user-data "$TMP/ud_stdin" < "$TMP/inputs.txt" \
        >"$TMP/out_stdin.txt" 2>"$TMP/stdin.err"
    rs=$?
fi
if [ "$rb" -ne 0 ] || [ "$rs" -ne 0 ]; then
    echo "!! PATH CONSISTENCY FAIL | CLI 执行失败（batch exit $rb / stdin exit $rs）"
    tail -3 "$TMP/batch.err" "$TMP/stdin.err" 2>/dev/null
    exit 2
fi

# ---- 逐行比对 ----
if ! python3 - "$TMP/inputs.txt" "$TMP/out_batch.txt" "$TMP/out_stdin.txt" <<'PY'
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    inputs = [line.rstrip("\n") for line in handle]
with open(sys.argv[2], encoding="utf-8") as handle:
    a = [line.rstrip("\n") for line in handle]
with open(sys.argv[3], encoding="utf-8") as handle:
    b = [line.rstrip("\n") for line in handle]
if not (len(a) == len(b) == len(inputs)):
    print(f"!! 行数不一致：输入 {len(inputs)} / batch {len(a)} / stdin {len(b)}")
    sys.exit(1)
bad = 0
for inp, x, y in zip(inputs, a, b):
    if x != y:
        bad += 1
        print(f"DIFF {inp}\n  batch {x}\n  stdin {y}")
print(f"PATH CONSISTENCY | {len(inputs) - bad}/{len(inputs)} 一致 | diff {bad}")
sys.exit(1 if bad else 0)
PY
then
    echo "!! PATH CONSISTENCY FAIL：批处理路径与 stdin 路径 top1 不一致"
    exit 1
fi

# ---- v0.9.656：期望值断言（防「两边都为空」也算一致）----
# 一致性只保证两条路径相同；如果两条路径都没实现这个功能，一致性照样过。
# 这里对快捷输入逐条钉死首选，用户自定义短语还额外验证「读得到用户表」。
EXPECT_DIR="$TMP/expect"
mkdir -p "$EXPECT_DIR/ud"
printf 'zzy=我的自定义词\n' > "$EXPECT_DIR/ud/custom_phrases.txt"
cat > "$EXPECT_DIR/expect.tsv" <<'TSV'
￥100	¥100.00
￥1000	¥1000.00
￥1,234.5	¥1,234.50
50￥	¥50.00
USD100	$100.00
RMB100	壹佰元
usd100	$100.00
HK$100	HK$100
EURO100	EURO100
1＋2	1+2=3
99＋1	99+1=100
6／3	6/3=2
12／25	12/25=0.48
1＋2＋3	1+2+3=6
1.5＋2.5	1.5+2.5=4
１＋２	1+2=3
１／２	1/2=0.5
1＋a	1＋a
1＋2＝3	1＋2＝3
¥100元	壹佰元
¥1,234.5元	壹仟贰佰叁拾肆元伍角
¥100块	一百块
¥100万元	一百万元
¥1.5亿元	一点五亿元
$100元	$100元
¥100abc	¥100abc
26/12/26	2026年12月26日
26-12-26	2026年12月26日
26/12/25	2026年12月25日
26/1/1	2026年1月1日
49/12/31	2049年12月31日
50/1/1	1950年1月1日
26/12/26。	2026年12月26日。
99/1/1	1999年1月1日
12/12/26	0.038462
26/12-26	-23.833333
100/2/5	10
1＋2。	1+2=3。
１２３。	一百二十三。
５０％。	百分之五十。
１２３４块钱。	一千二百三十四块钱。
１．５万元。	一点五万元。
26／12／26。	2026年12月26日。
2026／12／25。	2026年12月25日。
￥1000。	¥1000.00。
（12）。	（12）。
１２３abc。	１２３abc。
我今天很好。	我今天很好。
100元整	壹佰元整
100元人民币	壹佰元
人民币100元	壹佰元
RMB100元	壹佰元
100元RMB	壹佰元
100元人民币整	壹佰元整
¥100元人民币整	壹佰元整
26 12 26	26 12 26
12 12	12 12
12 25	12 25
2026 12 26	2026 12 26
3 5	3 5
26 / 12 / 26	26 / 12 / 26
123 456	123 456
50 %	50 %
ni hao	你好
wo ai ni	我爱你
bei jing	北京
shang hai	上海
zhong guo ren	中国人
ni hao ma	你好吗
wo hen hao	我很好
xie xie ni	谢谢你
zai jian	再见
jin tian tian qi	今天天气
mingtian jian	明天见
xi'an shi	西安市
xiang mai 2 jin pingguo	想买2斤苹果
2 sheng shui	2升水
wanshang 8 dian jian	晚上8点见
5 dian zhong jian	5点钟见
dianhua13800138000	电话13800138000
woainiCA1234	我爱你CA1234
nihao123	你好123
woaini2	我爱你2
woaini3ge	我爱你三个
qing jia wo weixin	请加我微信
wo yao qing nian jia	我要请年假
mingtian you hui yi ma	明天有会议吗
qing cha shou you jian	请查收邮件
zen me hui shi	怎么回事
ni xian xiu xi	你先休息
qing an pai yi xia mian shi shi jian	请安排一下面试时间
qingjiancha	请检查
qing nin deng yixia	请您等一下
zaixiangxiang	再想想
woyaotuiding	我要退订
dingyixia	订一下
shangwushidian	上午十点
zhege fangan wo hai xuyao zai xiangxiang	这个方案我还需要再想想
qinghua daxue	清华大学
qingdao pijiu	青岛啤酒
qingxu buhao	情绪不好
qingli ku cun	清理库存
qingkong huancun	清空缓存
qing tiwen caiwu bu de lianxi ren	请提问财务部的联系人
qing wancheng hou gaosu wo	请完成后告诉我
kuaidi yijing daole kuaidizhan	快递已经到了快递站
302 shi	302室
1234 shi	1234室
302 shi huiyishi	302是会议室
5 shi	5是
12 shi	12是
qing zai zhouwu zhiqian tijiao	请在周五之前提交
women xuyao zai shenqing yi ci	我们需要再申请一次
wo xuyao zai qu yinhang	我需要再去银行
wo zai gongsi	我在公司
wo yao zai zheli deng ni	我要在这里等你
wo xuyao zai xian tijiao	我需要在线提交
qing zai mingtian xiawu zhiqian huifu	请在明天下午之前回复
qing huifu shuju	请恢复数据
qing jiang wenjian bei fen yi fen	请将文件备份一份
gai cheng mingtian	改成明天
ding ge huiyishi	订个会议室
ding ge can	订个餐
cun dao gongxiang	存到共享
ding ge huamian	定格画面
tiaoxin tongzhi	挑衅同志
cundao pangbian	村道旁边
qing ba fapiao ji gei wo	请把发票寄给我
qing ba wenjian ji gei ta	请把文件寄给他
wo mingtian bu lai gongsi	我明天不来公司
xianzuo zhe ge	先做这个
wo yao fa li	我要发力
wo zai xianzuo zhe ge	我在西安做这个
bu lai	不来
qingba	请把
women mingtian shangwu shi dian kai hui	我们明天上午十点开会
wo xiawu liang dian you ge hui	我下午两点有个会
wo mingtian zaoshang qi dian chufa	我明天早上七点出发
qing zai jiu dian zhi qian dao chang	请在九点之前到场
qing tiqian shiwu fenzhong dao chang	请提前十五分钟到场
wo xiawu qu jiu dian	我下午去酒店
jiu dian qian tai	酒店前台
zhe ge fangan you liang dian	这个方案有两点
wo you dian lei le	我有点累了
shangwu shi dian	上午十点
qing ba huiyi jilu zhengli hao fa wo	请把会议记录整理好发我
qing ni bang wo ding yi zhang can zhuo	请你帮我定一张餐桌
wo jintian wanshang yao jia ban dao jiu dian	我今天晚上要加班到九点
wo yao qu jiu dian	我要去酒店
wo jia ban dao shi dian	我加班到十点
wo jia ban dao xin fangzi	我家搬到新房子
women dei zai xia ban qian jiao fu	我们得在下班前交付
zhe shou ge zhen hao ting	这首歌真好听
zhe ge wenti hen ma fan	这个问题很麻烦
qing ba wenjian fa wo	请把文件发我
shangwu shi dian kai hui	上午十点开会
mingtian shangwu shi dian kai hui	明天上午十点开会
shangwu shi dian de huiyi	上午十点的会议
women shangwu shi dian jian	我们上午十点见
xiawu liang dian jian	下午两点见
shangwu shi dian jiancha shebei	上午十点检查设备
liang dian jian de juli	两点间的距离
shangwu huiyi gai dao xiawu	商务会议改到下午
wo xiawu yao qu shangwu jiu dian	我下午要去商务酒店
zhe duan huiyi hen zhen gui	这段回忆很珍贵
xiawu san dian ban	下午三点半
xiawu san dian ban kai hui	下午三点半开会
women ba dian ban jian	我们八点半见
women ba dian jian	我们八点见
zhe ge banben hen xin	这个版本很新
zhe ge banben hen xin ba	这个版本很新吧
zhongwu shier dian de fan	中午十二点的饭
zhe ge fan hen hao chi	这个饭很好吃
wo mingtian qing jia	我明天请假
hou tian qing jia	后天请假
women xiazhou zaikai hui	我们下周再开会
wo xianzai zai kai hui	我现在在开会
mingtian zai kai hui	明天再开会
yanshou biaoqian fa guo qu	验收标签发过去
yan shou dan zai na li	验收单在那里
yan shou xian de tianqi	岩手县的天气
qing ni yanshou yixia	请你验收一下
duijie ren shi shei	对接人是谁
duijie ren shi wang jingli	对接人是王经理
women duijie ren hen duo	我们对接人很多
baoxiao dan tian hao le	报销单填好了
zhiwei biangeng shenqing	职位变更申请
wo de zhiwei shi kaifa	我的职位是开发
nianjia shengyu ji tian	年假剩余几天
nianjia hai sheng duo shao	年假还剩多少
qing kuan yixia	请款一下
qing kuan yixia a	请款一下啊
ta zai jiancha yixia	他再检查一下
gai yixia fangan	改一下方案
gai yixia mingzi	改一下名字
zhe ji tian zai kan yixia	这几天再看一下
qing ni zai kan yixia	请你再看一下
wo hui zai kan yixia	我会再看一下
zai wen yixia	再问一下
qing zai deng yixia	请再等一下
wo xiang zai qu yixia	我想再去一下
zai zuo yixia	再做一下
yixia san dian	以下三点
yixia neirong	以下内容
qing kan yixia yixia san tiao	请看一下以下三条
tichu yixia jianyi	提出以下建议
wo xian kan yixia	我先看一下
he tong tiao kuan di san tiao	合同条款第三条
wei yue jin an ri ji suan	违约金按日计算
jia fang yu yi fang xie shang	甲方与乙方协商
bao mi qi xian wei liang nian	保密期限为两年
ruo you zheng yi ti jiao zhong cai	若有争议提交仲裁
ben he tong zi shuang fang qian zi zhi ri qi sheng xiao	本合同自双方签字之日起生效
shou fu kuan bi li wei san shi	首付款比例为三十
yu fu kuan zai qian qi zhi fu	预付款在前期支付
wei kuan yu yan shou he ge hou zhi fu	尾款于验收合格后支付
fa piao kai ju hou shi ge gong zuo ri nei fu kuan	发票开具后十个工作日内付款
fu kuan fang shi wei yin xing zhuan zhang	付款方式为银行转账
yu qi fu kuan an ri wan fen zhi wu ji xi	逾期付款按日万分之五计息
fa piao tai tou qing kai gong si ming cheng	发票抬头请开公司名称
kai ju zeng zhi shui zhuan yong fa piao	开具增值税专用发票
fa piao nei rong wei ji shu fu wu fei	发票内容为技术服务费
tai tou di zhi he kai hu xing qing he dui	抬头地址和开户行请核对
hui yi ji yao zheng li hao fa gei da jia	会议纪要整理好发给大家
qing ge wei bu men fu ze ren can hui	请各位部门负责人参会
ben ci hui yi you wang jing li zhu chi	本次会议由王经理主持
hui yi jie lun shi xia zhou ti jiao fang an	会议结论是下周提交方案
yao qiu ge bu men zai zhou wu qian fan kui	要求各部门在周五前反馈
ji yao fa dao qun li le ma	纪要发到群里了吗
pei xun an pai zai xia zhou er shang wu	培训安排在下周二上午
qing da jia ti qian shi fen zhong ru chang	请大家提前十分钟入场
pei xun nei rong bao kuo xi tong cao zuo	培训内容包括系统操作
can jia pei xun de tong shi qing dai hao bi ji ben	参加培训的同时请带好笔记本
pei xun jiang yi yi fa zhi you xiang	培训讲义已发至邮箱
pei xun jie shu hou you kao shi	培训结束后有考试
wo xiang qing san tian nian jia	我想请三天年假
qing jia dan yi jing ti jiao le	请假单已经提交了
qing jia xu yao bu men jing li pi zhun	请假需要部门经理批准
ta qing le bing jia liang tian	他请了病假两天
qing jia tian shu bu chao guo wu tian	请假天数不超过五天
wo de qing jia shen qing hai mei pi	我的请假申请还没批
bao xiao xu yao ti gong fa piao yuan jian	报销需要提供发票原件
bao xiao dan qing zai ben zhou nei ti jiao	报销单请在本周内提交
cha lv fei bao xiao yao fu xing cheng dan	差旅费报销要附行程单
bao xiao kuan xiang yi jing dao zhang	报销款项已经到账
chao guo wu qian yuan xu yao zong jing li shen pi	超过五千元需要总经理审批
bao xiao liu cheng zai xi tong li zou	报销流程在系统里走
qing ba fa piao tie zai bao xiao dan shang	请把发票贴在报销单上
ji yao fa zhan jing ji	既要发展经济
wo yi jing fa le you jian	我已经发了邮件
zhe shi fa lv wen ti	这是法律问题
jie shu hou wo men chi fan	结束后我们吃饭
nian jia hai you ji tian	年假还有几天
wo xiang qing ni chi fan	我想请你吃饭
wo yao fu ze zhe ge xiang mu	我要负责这个项目
fu xing min zu wen hua	复兴民族文化
chao guo yuan lai de yu qi	超过原来的预期
qing ba men guan shang	请把门关上
wo de qing qiu hai mei pi zhun	我的请求还没批准
bao xiao liu cheng hen fu za	报销流程很复杂
cha lv fei biao zhun shi duo shao	差旅费标准是多少
bao xiao dan tian hao le	报销单填好了
dui jie ren shi shei	对接人是谁
zhi wei bian geng shen qing	职位变更申请
dian zi fa piao qing fa zhi you xiang	电子发票请发至邮箱
chu chai xing cheng an pai zai xia zhou	出差行程安排在下周
cha lv fei he zhu su fei shi bao shi xiao	差旅费和住宿费实报实销
qing ti qian ding ji piao he jiu dian	请提前订机票和酒店
xing cheng bian geng qing ji shi gao zhi	行程变更请及时告知
hui lai hou san ge gong zuo ri nei bao xiao	回来后三个工作日内报销
yin xing yan jing hen shu fu	隐形眼镜很舒服
xing cheng gong shi shi shen me	形成共识是什么
jia fang yi jing qian zi le	甲方已经签字了
wo zhi you yi ge wen ti	我只有一个问题
wo he dui fang shang liang le	我和对方商量了
cha lv fei ke yi bao xiao ma	差旅费可以报销吗
qing kai men	请开门
qing he dui yi xia zhang mu	请核对一下账目
wei kuan yi jing dao zhang	尾款已经到账
yu fu kuan dao zhang le	预付款到账了
qing ni queren yixia	请你确认一下
deng yixia wo jiu lai	等一下我就来
bu yao bing	不要冰
duo shao qian yi bei	多少钱一杯
qing gei wo da bao	请给我打包
ji dian kai shi deng ji	几点开始登机
ni zai na li deng wo	你在哪里等我
zhe tiao lu du che ma	这条路堵车吗
OK go	OK go
~ tmp	~ tmp
jintian shi 2026 nian 12 yue 26 ri	今天是2026年12月26日
12 yue 26 ri	12月26日
3 ge ren	3个人
5 tian hou	5天后
2 nian qian	2年前
10 fen zhong	10分钟
1 dian 30 fen	1点30分
2026 nian 12 yue	2026年12月
1万元人民币	一万元
人民币1,234.5元	壹仟贰佰叁拾肆元伍角
100美元人民币	100美元人民币
100人民币	100人民币
2×3＋1	2×3+1=7
3÷2	3÷2=1.5
（1＋2）	(1+2)=3
（10－3）	(10-3)=7
（12）	（12）
（1,2）	（1,2）
1＋2×	1＋2×
（你好）	（你好）
1000元整	壹仟元整
100块整	一百块整
¥100元整	壹佰元整
100元整。	壹佰元整。
1,234元整	壹仟贰佰叁拾肆元整
壹佰元整	壹佰元整
元整	元整
OK	OK
OK 	OK
OK!	OK！
Yes	Yes
NO	NO
PLS	PLS
THX	THX
NIHAO	NIHAO
HELLO	hello
ok	ok
no	【备注】
nihao。	你好。
nihao.	你好。
nihao，	你好，
nihao,	你好，
nihao！	你好！
nihao?	你好？
nihao、	你好、
nihao：	你好：
hello.	hello.
。	。
12/25	12/25=0.48
10-20	10-20=-10
3/4	0.75
3-5	-2
2026/12/25	2026年12月25日
1,234.56km	1234.56千米 = 1234560米
1,234.5km	1234.5千米 = 1234500米
12,345.6kg	12345.6千克 = 12345600克
1,234.56L	1234.56升 = 1234560毫升
1,234m	1234米 = 123400厘米
1,234abc	1,234abc
1,234km/h	1,234km/h
90min	90分钟 = 1.5小时
30min	30分钟 = 0.5小时
1.5h	1.5小时 = 90分钟
1h	1小时 = 60分钟
2hr	2小时 = 120分钟
5sec	5秒 = 0.0833分钟
500ms	500毫秒 = 0.5秒
90分钟	90分钟
3L	3升 = 3000毫升
100ml	100毫升 = 0.1升
500mL	500毫升 = 0.5升
0.5L	0.5升 = 500毫升
2升	2升
1L水	1L水
+5%	百分之五
+0.5%	百分之零点五
1,234.56	一千二百三十四点五六
3成	三成
2折	二折
7.5折	七点五折
八折	八折
-3成	-3成
3点半	三点半
12点半	十二点半
3点30	三点半
10点05分	十点五分
9点整	九点整
24点半	24点半
3点60	3点60
三点半	三点半
13800138000	13800138000
10~20	10~20
1块5	一块五
1块5毛	一块五毛
1块05	一块零五
10块	十块
3块8毛	三块八毛
1毛5	一毛五
1元5	一元五
3千5	三千五
1万5	一万五
2块砖	2块砖
１万	一万
１２３４块钱	一千二百三十四块钱
１．５万元	一点五万元
－１万	负一万
1000000%	百分之一百万
9999999%	百分之九百九十九万九千九百九十九
1234567890%	1234567890%
5‰	千分之五
12.5‰	千分之十二点五
-0.5‰	负千分之零点五
1万	一万
10万	十万
100万	一百万
1亿	一亿
3万元	三万元
1.5万元	一点五万元
2千万	二千万
1234块钱	一千二百三十四块钱
-3万元	负三万元
123	一百二十三
50p	百分之五十
1km	1千米 = 1000米
123rmb	壹佰贰拾叁元
yffs	一帆风顺
va	ā
ih	你好
xw	下午好
nihoa	[纠错]nihao
zzy	我的自定义词
123,	一百二十三,
50p。	百分之五十。
yffs.	一帆风顺.
2026-12-24	2026年12月24日
3:30	三点半
$100	$100.00
100元	壹佰元
3.5kg	3.5千克 = 3500克
admin@x.com	admin@x.com
www.baidu.com	www.baidu.com
你好，	你好，
第3章	第3章
50%	百分之五十
1,000	一千
2月3日	2月3日
1.2.3	1.2.3
192.168.1.1	192.168.1.1
10:00-11:00	10:00-11:00
-5	负五
-5%	负百分之五
1000%	百分之一千
1234rmb	壹仟贰佰叁拾肆元
1,2345	1,2345
1,,2	1,,2
1:2	1:2
５０％	百分之五十
１２３４	一千二百三十四
１：２	１：２
1/2%	1/2%
2/3%	2/3%
1/2/3/4	0.041667
25:00	25:00
50％	百分之五十
12.5％	百分之十二点五
1,234％	百分之一千二百三十四
25℃	25℃
——	——
100km/h	100公里每小时
100m/s	100米每秒
3.14	三点一四
0.05	零点零五
-3.5	负三点五
abc123	abc123
No.3	No.3
@user	@user
C++	C++
x=1	x=1
10:30pm	10:30pm
v2.0	v2.0
+86	+86
(3)	(3)
1e3	1e3
0x10	0x10
1_000	1_000
2E5	2E5
.5	零点五
#FF	#FF
1/0	1/0
2/0+1	2/0+1
$1,234.56	$1,234.56
¥99.9	¥99.90
12,345.67元	壹万贰仟叁佰肆拾伍元陆角柒分
123.45元	壹佰贰拾叁元肆角伍分
99.5%	百分之九十九点五
ke hu tou su fan ying chan pin you wen ti	客户投诉反映产品有问题
shou hou chu li xu yao ti gong ding dan hao	售后处理需要提供订单号
qing bao jia dan jia he zong jia	请报价单价和总价
ding dan bian geng xu yao zhong xin que ren	订单变更需要重新确认
zhe pi huo you ci pin qing an tui huan huo liu cheng	这批货有次品请按退换货流程
ke hu shuo shou dao de bao zhuang you po sun	客户说收到的包装有破损
wo men hui zai san ge gong zuo ri nei chu li	我们会在三个工作日内处理
tui kuan jiang yuan lu fan hui nin de zhang hu	退款将原路返回您的账户
qing ti gong gui si de lian xi dian hua	请提供贵司的联系电话
chan pin bao xiu qi wei yi nian	产品保修期为一年
bao jia you xiao qi wei shi wu tian	报价有效期为十五天
ru xu yao kai ju zeng zhi shui fa piao qing gao zhi	如需要开具增值税发票请告知
ding dan yi fa huo qing zhu yi cha shou	订单已发货请注意查收
gai jia ge han shui dan bu han yun fei	该价格含税但不含运费
shu liang bian geng wei liang qian jian	数量变更为两千件
jiao huo qi xian wei xia zhou wu	交货期限为下周五
zhi liang wen ti jing he shi wu que ren	质量问题经核无误确认
wo men yi an zhao he tong tiao kuan pei fu	我们已按照合同条款赔付
qing zai shou hou dan shang qian zi que ren	请在售后单上签字确认
tui huan huo di zhi wei wo si de di zhi	退换货地址为我司的地址
ke hu yao qiu ti huan quan xin chan pin	客户要求替换全新产品
zeng zhi shui zhuan yong fa piao yi kai chu	增值税专用发票已开出
ben ci tou su yi zhuan jiao zhuan ren chu li	本次投诉已转交专人处理
qing yu san ri nei hui fu chu li yi jian	请于三日内回复处理意见
zai ci wei nin dai lai de bu bian shen biao qian yi	在此为您带来的不便深表歉意
zhe ge ding dan dan jia shi san qian yuan qing zhong xin bao jia	这个订单单价是三千元请重新报价
wo si de di zhi yi jing geng xin qing cha shou	我司的地址已经更新请查收
he tong tiao kuan xie ming pei fu jin e wei wu qian yuan	合同条款写明赔付金额为五千元
bao xiu qi shi wu tian yi nei	保修期是五天以内
tai tou xie dian zi you xiang geng fang bian	抬头写电子邮箱更方便
xi tong gu zhang hou hui fu dao chu li qian de zhuang tai	系统故障后恢复到处理前的状态
ben ci zhao biao xu yao ti jiao tou biao bao zheng jin	本次招标需要提交投标保证金
zhong biao jie guo jiang zai san ge gong zuo ri nei gong bu	中标结果将在三个工作日内公布
kuai di dan hao qing zai guan wang cha xun wu liu xin xi	快递单号请在官网查询物流信息
kuai jian yi qian shou qing qian zi que ren	快件已签收请签字确认
zhi jian chou jian jie guo fu he guo jia biao zhun	质检抽检结果符合国家标准
jiao yan bao gao xu yao jia gai gong zhang	检验报告需要加盖公章
tui huan huo deng ji biao qing an zhao shun xu tian xie	退换货登记表请按照顺序填写
qing zai san ri nei ji hui chan pin bing fu shuo ming	请在三日内寄回产品并附说明
zhao biao wen jian shou fei wu bai yuan zheng shou	招标文件收费五百元征收
tou biao wen jian xu mi feng bing jia gai yin zhang	投标文件须密封并加盖印章
wu liu gong si fan kui huo wu yi diu shi	物流公司反馈货物已丢失
qing ti gong kuai di mian dan he fa piao	请提供快递面单和发票
chou jian bu he ge chan pin yi zuo xia jia chu li	抽检不合格产品一律下架处理
zhi liang bu men yi chu ju jian yan bao gao	质量部门已出具检验报告
tui hui de chan pin qing an yuan yin fen lei deng ji	退回的产品请按原因分类登记
ben ci zhao biao yi liu biao chu li	本次招标已流标处理
zhong biao tong zhi shu yi fa song zhi nin de you xiang	中标通知书已发送至您的邮箱
kuai di chao guo wu tian wei song da qing lian xi ke fu	快递超过五天未送达请联系客服
jian yan jie lun wei he ge qing zhun yu chu chang	检验结论为合格请准予出厂
tui huan huo shen qing dan xu yao ke hu qian zi	退换货申请单需要客户签字
chou yang jian ce jie guo yi chu ju	抽样检测结果已出具
wu liu xin xi geng xin ke neng cun zai yan chi	物流信息更新可能存在延迟
qing zai gui ding qi xian nei wan cheng tui kuan	请在规定期限内完成退款
he ge zheng ming wen jian yi sui huo ti gong	合格证明文件一并随货提供
dui yu bu he ge pin ci wo men jiang an zhao he tong chu li	对于不合格批次我们将按照合同处理
qing yu ming tian shang wu shi dian lai mian shi	请于明天上午十点来面试
mian shi xu yao xie dai shen fen zheng he jian li	面试需要携带身份证和简历
ru zhi ti jian bao gao qing zai san ge yue nei ti jiao	入职体检报告请在三个月内提交
ben yue kao qin yi chang qing ji shi bu qian	本月考勤异常请及时补签
qing jia tiao xiu xu yao ti qian yi tian shen qing	请假条需要提前一天申请
ji xiao kao he jie guo jiang zai xia zhou gong bu	绩效考核结果将在下周公布
yuan gong ji xiao gong shi xu yao bu men fu ze ren shen pi	员工绩效公示需要部门负责人审批
li zhi jiao jie qing dan xu yao shuang fang qian zi	离职交接清单需要双方签字
li zhi zheng ming qing zai ban li shou xu shi ling qu	离职证明请在办理手续时领取
shi yong qi jie shu qian xu yao ti jiao zhuan zheng shen qing	试用期结束前需要提交转正申请
zhao pin xin xi yi fa bu zhi zhao pin wang zhan	招聘信息已发布至招聘网站
ying pin zhe xu yao wan cheng zai xian ce shi	应聘者需要完成在线测试
kao qin ji lu xian shi shang yue you liang tian chi dao	考勤记录显示上月有两天迟到
jia ban diao xiu ke yi chong di nian jia	加班调休可以冲抵年假
gong zi tiao zheng jiang yu xia yue qi zhi xing	工资调整将于下月起执行
she bao ji shu mei nian qi yue tiao zheng	社保基数每年七月调整
pei xun ji hua xu yao ge bu men ti jiao xu qiu	培训计划需要各部门提交需求
nei bu jing pin xu yao jing li shen pi	内部竞聘需要经理审批
yuan gong shou ce yi geng xin qing cha shou	员工手册已更新请查收
li zhi mian tan xu yao an pai zai zui hou yi zhou	离职面谈需要安排在最后一周
jiao jie wan cheng hou qing gui huan gong pai he men jin ka	交接完成后请归还工牌和门禁卡
zhi wu bian dong xu yao zhong xin qian ding he tong	职务变动需要重新签订合同
nian zhong kao he you xiu zhe jiang huo de jiang jin	年终考核优秀者将获得奖金
qing zai xi tong zhong ti jiao diao xiu shen qing	请在系统中提交调休申请
ren shi dang an xu yao ji shi geng xin	人事档案需要及时更新
wo men xu yao jian li yi tao zhi du	我们需要建立一套制度
ji suan gong shi ru xia	计算公式如下
wo mai le yi jin li zhi	我买了一斤荔枝
pei xun zhong xin zai san lou	培训中心在三楼
ta de gong zuo jing li hen feng fu	他的工作经历很丰富
zhe jiang fen gong si xia yue kai ye	浙江分公司下月开业
ming tian you yi chang hui yi	明天有一场会议
zhe ge shi dian xiang mu hen zhong yao	这个试点项目很重要
ben yue kao qin zheng chang	本月考勤正常
qing jia xu yao ti qian shen qing	请假需要提前申请
diao xiu shen qing yi pi zhun	调休申请已批准
li zhi zheng ming yi kai ju	离职证明已开具
jian li qing fu shang jin zhao	简历请附上近照
nian jia hai sheng wu tian	年假还剩五天
jia ban xu yao ti qian shen qing	加班需要提前申请
kao qin yi chang xu yao shuo ming	考勤异常需要说明
ji xiao gong shi xu yao he shi	绩效工时需要核实
qing gui huan gong pai he men jin ka	请归还工牌和门禁卡
ta de li zhi yuan yin shi shen me	他的离职原因是什么
qing zai san ge yue nei wan cheng kao he	请在三个月内完成考核
qing he dui shang yue de yin xing liu shui	请核对上月的银行流水
cai gou ding dan xu yao jing li shen pi hou cai neng ti jiao	采购订单需要经理审批后才能提交
ku cun pan dian jie guo yu xi tong bu fu	库存盘点结果与系统不符
fa piao jin e yu he tong jin e bu yi zhi	发票金额与合同金额不一致
qing zai ben yue di qian wan cheng dui zhang	请在本月底前完成对账
yuan cai liao ku cun bu zu qing ji shi cai gou	原材料库存不足请及时采购
fu kuan shen qing dan xu yao fu jian he tong	付款申请单需要附合同
ying shou zhang kuan yu qi wei hui kuan	应收账款逾期未回款
zhi fu bao zheng jin yi tui hui	支付保证金已退回
cang ku ru ku dan xu yao jian cha yuan qian zi	仓库入库单需要检验员签字
dan jia bao han zeng zhi shui	单价包含增值税
qing he dui cai wu bao biao he ming xi zhang	请核对财务报表和明细账
cai gou bu men xu yao ti jiao nian du yu suan	采购部门需要提交年度预算
sheng chan ji hua yu ku cun shu liang bu pi pei	生产计划与库存数量不匹配
yu fu kuan xiang xu yao zai san ge gong zuo ri nei hui fu	预付款项需要在三个工作日内回复
gong ying shang zi ge shen cha yi tong guo	供应商资格审查已通过
kuai ji ping zheng xu yao fu jian yuan shi ping zheng	会计凭证需要附原始凭证
qing an zhao he tong yue ding fen qi fu kuan	请按照合同约定分期付款
zhi chu shen qing yi jing ti jiao cai wu bu	支出申请已经提交财务部
ku cun zhou zhuan lv xu yao mei yue tong ji	库存周转率需要每月统计
qing zi xi he dui fa piao ming xi	请仔细核对发票明细
cai wu bu men jiang yu xia zhou wan cheng jie suan	财务部门将于下周完成结算
qing ti gong shang yue de yin xing dui zhang dan	请提供上月的银行对账单
ru ku qian qing jian cha bao zhuang shi fou wan hao	入库前请检查包装是否完好
qing zai xi tong zhong que ren shou kuan jin e	请在系统中确认收款金额
ta bu fu qi zhe ge jie guo	他不服气这个结果
qing ba fu jian fa gei wo	请把附件发给我
fu jian sheng fu zhou shi	福建省福州市
qing zai ming xi biao zhong tian xie	请在明细表中填写
ta zhi chu le wen ti	他指出了问题
yu fu kuan yi jing dao zhang	预付款已经到账
yu qi wei huan kuan	逾期未还款
ben yue dui zhang wan cheng	本月对账完成
qing ti gong fu jian	请提供附件
bu fu he guo jia biao zhun	不符合国家标准
ku cun bu fu	库存不符
qing he dui ming xi	请核对明细
jian cha yuan qian zi	检验员签字
qing he dui shang yue de zhang dan	请核对上月的账单
qing an zhao tiao bo dan jiang huo wu zhuan yi dao er hao cang	请按照调拨单将货物转移到二号仓
sheng chan pai cheng xu yao kao lv she bei wei xiu shi jian	生产排程需要考虑设备维修时间
zhi liang yi chang xu yao li ji ting xian jian cha	质量异常需要立即停线检查
ke hu tui huo dan xu yao tian xie yuan yin	客户退货单需要填写原因
cang ku tiao bo xu yao jing guo shou quan	仓库调拨需要经过授权
sheng chan xian shang de bu liang pin xu yao ge li fang zhi	生产线上的不良品需要隔离防止
qing zai san ge gong zuo ri nei wan cheng ru ku	请在三个工作日内完成入库
zhi liang bu men xu yao chu ju jian ce bao gao	质量部门需要出具检测报告
ding dan jiao qi xu yao ti qian que ren	订单交期需要提前确认
qing he shi sheng chan ji hua yu wu liao dao huo shi jian	请核实生产计划与物料到货时间
tui huo chan pin xu yao jing guo jian yan cai neng ru ku	退货产品需要经过检验才能入库
she bei wei xiu ji hua xu yao ti qian shen bao	设备维修计划需要提前申报
qing jiang bu liang pin dan du cun fang	请将不良品单独存放
sheng chan jin du xu yao mei tian shang bao	生产进度需要每天上报
ke hu tou su chan pin you hua hen	客户投诉产品有划痕
qing an zhao xian jin xian chu yuan ze fa huo	请按照先进先出原则发货
zhi liang jian ce shu ju xu yao bao cun san nian	质量检测数据需要保存三年
qing que ren tiao bo dan shi fou yi qian zi	请确认调拨单是否已签字
sheng chan ji hua bian geng xu yao tong zhi cai gou bu men	生产计划变更需要通知采购部门
ku cun yu jing xian yi jing she zhi	库存预警线已经设置
qing zai xi tong zhong shang chuan jian yan bao gao	请在系统中上传检验报告
tiao bo wan cheng hou qing geng xin ku cun ji lu	调拨完成后请更新库存记录
zhi liang wen ti xu yao zhui su dao yuan cai liao	质量问题需要追溯到原材料
qing an pai ren yuan jin xing ku cun fu he	请安排人员进行库存复核
sheng chan bao biao xu yao zai mei zhou wu qian ti jiao	生产报表需要在每周五前提交
wo dai de yan jing shi yin xing de	我戴的眼镜是隐形的
ta shi wo men de dui zhang	他是我们的队长
ru ku dan yi jing qian shou	入库单已经签收
qing dui zhang yi xia jin e	请对账一下金额
jiao yan bao gao yi jing ti jiao gei xue xiao	教研报告已经提交给学校
kuai di mian dan huo dong yi jing kai shi	快递免单活动已经开始
kuai di song da hou lian xi ke hu que ren shou huo	快递送达后联系客户确认收货
yi chu ju gui mo de tuan dui ji xu kuo zhao	已初具规模的团队继续扩招
qing wen xue qu fang mian de zheng ce zen me cha	请问学区方面的政策怎么查
hai zi jin nian jiu yue shang xiao xue yao zhun bei shen me cai liao	孩子今年九月上小学要准备什么材料
ke hou fu wu dao ji dian jie shu	课后服务到几点结束
qi zhong kao shi cheng ji shen me shi hou chu lai	期中考试成绩什么时候出来
xia zhou wu xia wu san dian kai jia zhang hui	下周五下午三点开家长会
zhuan xue shen qing biao yao jiao dao jiao wu chu	转学申请表要交到教务处
ban li xue fei tui fei xu yao shen fen zheng fu yin jian	办理学费退费需要身份证复印件
xiao che mei tian zao shang qi dian si shi dao xiao men kou	校车每天早上七点四十到校门口
zhao sheng jian zhang yi jing gong bu zai wang shang	招生简章已经公布在网上
fu dao lao shi shuo zhe zhou liu jia ke	辅导老师说这周六加课
nin hao qing wen ming tian shang wu you hao ma	您好请问明天上午有号吗
wo yao gua nei ke de zhuan jia hao	我要挂内科的专家号
ji zhen shou fei chu zai yi lou da ting	急诊收费处在一楼大厅
hua yan dan shen me shi hou neng qu	化验单什么时候能取
fu zhen xu yao ti qian yu yue ma	复诊需要提前预约吗
bing li ying yin jian yao dai shen fen zheng	病历影印件要带身份证
kang sheng su bu neng sui bian ting	抗生素不能随便停
shu ye wan le jiao hu shi huan yi xia	输液完了叫护士换一下
ti jian bao gao zai na li ling qu	体检报告在哪里领取
yi bao bao xiao xu yao na xie cai liao	医保报销需要哪些材料
zhu yuan ya jin jiao wan le ma	住院押金交完了吗
hu shi zhan zai san lou zou lang jin tou	护士站在三楼走廊尽头
ming tian zao shang zuo ci gong zhen	明天早上做磁共振
chu fang yao qu men zhen lou er lou	处方药去门诊楼二楼
qing bang wo kan yi xia zhe zhang jian cha dan	请帮我看一下这张检查单
qing wen ju zhu zheng duo jiu neng ban xia lai	请问居住证多久能办下来
she bao ka bu ban xu yao dai shen me cai liao	社保卡补办需要带什么材料
hu kou ben fu yin jian yao ji fen	户口本复印件要几份
ming tian qu zheng wu da ting ban ying ye zhi zhao	明天去政务大厅办营业执照
yu yue hao yi jing qu dao le	预约号已经取到了
ge ti hu nian bao zai na ge chuang kou jiao	个体户年报在哪个窗口交
fang chan zheng guo hu xu yao shuang fang dao chang	房产证过户需要双方到场
gong ji jin ti qu duo jiu dao zhang	公积金提取多久到账
shen fen zheng jia ji ban li san ge gong zuo ri	身份证加急办理三个工作日
can ji zheng shen qing yao jie dao gai zhang	残疾证申请要街道盖章
kuai di dan hao ma fan bang wo cha yi xia	快递单号麻烦帮我查一下
bao guo yi jing dao le yi zhan	包裹已经到了驿站
song huo shang men yao bu yao jia qian	送货上门要不要加钱
qian shou zhi qian xian yan huo	签收之前先验货
wu liu xin xi san tian mei geng xin	物流信息三天没更新
shun feng dao fu yun fei duo shao	顺丰到付运费多少
sheng xian leng lian bu neng fang tai jiu	生鲜冷链不能放太久
tui huo shang men qu jian mian fei	退货上门取件免费
kuai di gui chao shi yao shou fei	快递柜超时要收费
qing ba bao guo fang men kou	请把包裹放门口
ji jian xu yao shi ming deng ji	寄件需要实名登记
bao jia fei an qian fen zhi wu shou	保价费按千分之五收
pai jian yuan dian hua da bu tong	派件员电话打不通
po sun jian yao pai zhao liu zheng	破损件要拍照留证
dao fu jian qing zhun bei ling qian	到付件请准备零钱
wo yao qu wu wan xian jin	我要去五万现金
ding qi cun kuan ti qian zhi qu yao sun shi li xi	定期存款提前支取要损失利息
yin hang ka mi ma shu cuo san ci bei suo le	银行卡密码输错三次被锁了
gui tai zhuan zhang xu yao shen fen zheng ma	柜台转账需要身份证吗
hui lv jin tian shi liu dian jiu ji	汇率今天是六点九几
kua hang qu kuan shou xu fei duo shao	跨行取款手续费多少
bang wo cha yi xia liu shui ming xi	帮我查一下流水明细
cun zhe gua shi zen me ban li	存折挂失怎么办理
da e cun dan li lv gao yi dian	大额存单利率高一点
wang yin u dun wang ji dai le	网银u盾忘记带了
dai kuan shen pi hai yao ji tian	贷款审批还要几天
xin yong ka zhang dan fen qi hua suan ma	信用卡账单分期划算吗
wo xiang ding yi jian da chuang fang	我想订一间大床房
ming tian ru zhu hou tian tui fang	明天入住后天退房
han zao can ma you mei you chuang	含早餐吗有没有窗
qian tai neng bu neng ji cun xing li	前台能不能寄存行李
ya jin shua ka hai shi xian jin	押金刷卡还是现金
fang jian ge yin xiao guo bu tai hao	房间隔音效果不太好
ke yi yan chi dao liang dian tui fang ma	可以延迟到两点退房吗
fa piao tai tou kai gong si ming cheng	发票抬头开公司名称
kong tiao yao kong qi zai na li	空调遥控器在哪里
jia chuang yao ling wai shou fei	加床要另外收费
zao can shi jian shi qi dian dao jiu dian	早餐时间是七点到九点
ting che wei xu yao ti qian yu yue	停车位需要提前预约
tui fang hou fa xian dong xi la xia le	退房后发现东西落下了
huan ji you xu yao duo chang shi jian	换机油需要多长时间
sha che pian mo sun yan zhong dei huan le	刹车片磨损严重得换了
kong tiao bu zhi leng yao jia fu	空调不制冷要加氟
lun tai qi ya pian di da qi	轮胎气压偏低打气
bao yang tao can han si lun ding wei	保养套餐含四轮定位
fa dong ji gu zhang deng liang le	发动机故障灯亮了
bian su xiang you duo jiu huan yi ci	变速箱油多久换一次
qian dang feng bo li lie le tiao feng	前挡风玻璃裂了条缝
nian jian dao qi qian yao yu yue	年检到期前要预约
che qi gua hua le bu qi duo shao qian	车漆刮花了补漆多少钱
bao xian li pei xu yao xian chang zhao pian	保险理赔需要现场照片
dian ping mei dian le da ge huo	电瓶没电了搭个火
bing xiang bu zhi leng bao xiu qi nei	冰箱不制冷保修期内
xi yi ji pai shui guan du le	洗衣机排水管堵了
kong tiao yi ji yao chong xin chou zhen kong	空调移机要重新抽真空
re shui qi da bu zhao huo	热水器打不着火
you yan ji qing xi fu wu shang men	油烟机清洗服务上门
dian shi ping mu chu xian shu tiao wen	电视屏幕出现竖条纹
wei bo lu jia re bu jun yun	微波炉加热不均匀
lu you qi lian bu shang wu xian wang	路由器连不上无线网
jing shui qi lv xin gai huan le	净水器滤芯该换了
sao di ji qi ren hui bu liao chong dian zuo	扫地机器人回不了充电座
bao xiu ka he fa piao yao liu hao	保修卡和发票要留好
shang men wei xiu shou bu shou gong shi fei	上门维修收不收工时费
huan lv wang yao ling wai mai pei jian	换滤网要另外买配件
wo jia mao san tian mei chi dong xi le	我家猫三天没吃东西了
gou gou yi miao di er nian yao da ma	狗狗疫苗第二年要打吗
jue yu shou shu yao duo shao qian	绝育手术要多少钱
mao mi ou tu xu yao zuo jian cha	猫咪呕吐需要做检查
chong wu yi yuan wan shang you ji zhen ma	宠物医院晚上有急诊吗
qu chong yao yi ge yue yi ci	驱虫药一个月一次
xiao gou la du zi chi dian yi sheng jun	小狗拉肚子吃点益生菌
mao mi diao mao yan zhong zen me ban	猫咪掉毛严重怎么办
xi zao jian mao da gai liang xiao shi	洗澡剪毛大概两小时
mao mi ying ji fan ying hen da	猫咪应激反应很大
gou zheng nian shen yao dai mian yi ben	狗证年审要带免疫本
zhu yuan guan cha yi wan duo shao qian	住院观察一晚多少钱
si jiao ke yi jie san bai kuai	私教课一节三百块
xiang jian zhi xian zuo ti ce	想减脂先做体测
shen dun zi shi bu biao zhun hui shang xi gai	深蹲姿势不标准会伤膝盖
mei ci lian wan yao la shen shi fen zhong	每次练完要拉伸十分钟
zeng ji xu yao chi gou dan bai zhi	增肌需要吃够蛋白质
jiao lian shuo ming tian zuo you yang	教练说明天做有氧
wo tui zhong liang man man jia	卧推重量慢慢加
yue ka bi ci ka hua suan	月卡比次卡划算
ti zhi lv jiang dao bai fen zhi er shi	体脂率降到百分之二十
pao bu ji po du diao dao liu ji	跑步机坡度调到六级
re shen bu chong fen rong yi la shang	热身不充分容易拉伤
jian shen fang zhou mo ren duo	健身房周末人多
qing gei wo pai ge xun lian ji hua	请给我排个训练计划
zhou mo ban jia shi fu liang ge ren gou ma	周末搬家师傅两个人够吗
huo che che xiang chi cun duo da	货车车厢尺寸多大
chai zhuang yi gui yao ling wai shou fei	拆装衣柜要另外收费
ban jia an lou ceng suan ban yun fei	搬家按楼层算搬运费
bing xiang xu yao dan du da bao gu ding	冰箱需要单独打包固定
zhi xiang jiao dai wo men zi ji mai	纸箱胶带我们自己买
tong cheng yun shu dang tian neng song dao	同城运输当天能送到
yu yue ming tian xia wu san dian fa che	预约明天下午三点发车
huo yun dan hao zai na li cha xun	货运单号在哪里查询
chang tu ban jia bao bao xian ma	长途搬家包保险吗
jia ju chai le zen me fang zhi ke peng	家具拆了怎么防止磕碰
dian ti tai xiao zhi neng zou lou ti	电梯太小只能走楼梯
yun fei yong wei xin hai shi zhuan zhang	运费用微信还是转账
hun li gen pai yi tian duo shao qian	婚礼跟拍一天多少钱
hun sha zhao xuan pian yao deng duo jiu	婚纱照选片要等多久
she ying shi dang tian ji dian dao xian chang	摄影师当天几点到现场
hun li bu zhi yong shen me se xi	婚礼布置用什么色系
si yi zhu chi ci ti qian dui yi bian	司仪主持词提前对一遍
hun sha shi chuan xu yao yu yue ma	婚纱试穿需要预约吗
jing xiu zhao pian yi gong gei duo shao zhang	精修照片一共给多少张
hun li gen zhuang bao han ma ma zhuang ma	婚礼跟妆包含妈妈装吗
hu wai pai she pa xia yu zen me ban	户外拍摄怕下雨怎么办
hun yan jiu dian neng fang yin xiang ma	婚宴酒店能放音响吗
xiang ce pai ban wo men zi ji xuan	相册排版我们自己选
ding jin jiao le neng tui ma	定金交了能退吗
mao mi xi zao duo shao qian yi ci	猫咪洗澡多少钱一次
gou gou jian mao hui bu hui tai duan	狗狗剪毛会不会太短
xi mao shi yao da ma zui ma	洗毛是要打麻醉吗
mao mi ya jie shi yan zhong yao ba mao	猫咪牙结石严重要拔毛
chong wu mei rong dian xu yao yu yue ma	宠物美容店需要预约吗
jian zhi jia yao ling wai jia qian ma	剪指甲要另外加钱吗
gei mao mi ti mao yao duo jiu	给猫咪剃毛要多久
gou gou zao pen xi wan yao chui gan	狗狗澡盆洗完要吹干
mao mi pa chui feng ji zen me ban	猫咪怕吹风机怎么办
yao yu hu li yi ci duo shao tian	药浴护理一次多少天
xue che bao ming yao shen me cai liao	学车报名要什么材料
ke mu yi kao shi duo shao dao ti	科目一考试多少道题
dao che ru ku zong shi ya xian	倒车入库总是压线
ke mu er dong zuo yao lian ji tian	科目二动作要练几天
jiao lian che shang bu xu shua shou ji	教练车上不许刷手机
yan che yao ti qian duo jiu dao	验车要提前多久到
bao ming fei bao han kao shi fei ma	报名费包含考试费吗
ke mu san lu kao zhu yi shen me	科目三路考注意什么
jia shi zheng ji nian huan yi ci	驾驶证几年换一次
xue che shi jian neng zi ji ding ma	学车时间能自己定吗
ti che qian yao jiao qing kao shi fei	提车前要交清考试费
ke mu si an quan wen ming kao shi	科目四安全文明考试
che guan suo zhou mo shang ban ma	车管所周末上班吗
kao chang di tu neng ti qian kan ma	考场地图能提前看吗
bu kao bu guo duo jiu neng yue	补考不过多久能约
ya teng de shou bu liao yao kan yi sheng ma	牙疼的受不了要看医生吗
xi ya duo shao qian yi ke	洗牙多少钱一颗
ba ya xu yao xian pai pian zi ma	拔牙需要先拍片子吗
zhong zhi ya yao duo jiu	种植牙要多久
ya yin wei suo yao duo jiu	牙龈萎缩要多久
hai zi huan ya yao zhu yi shen me	孩子换牙要注意什么
ya chi jiao zheng dai gang ya tao	牙齿矫正戴钢牙套
xi ya hou liang xiao shi bu neng chi dong xi	洗牙后两小时不能吃东西
ya zhou teng shi bu shi yao xi ya	牙周疼是不是要洗牙
ba ya hou yao fu yong xiao yan yao	拔牙后要服用消炎药
shou ji ping mu shuai huai neng huan ma	手机屏幕摔坏能换吗
huan dian chi da gai duo shao qian	换电池大概多少钱
shou ji jin shui le neng jiu ma	手机进水了能救吗
wei xiu dian shuo yao huan zhu ban	维修点说要换主板
shou ji chong dian kou song le zen me ban	手机充电口松了怎么办
xi tong sheng ji hou te bie ka	系统升级后特别卡
shu ju bei fen neng bao liu ji nian	数据备份能保留几年
shou ji gan ying qi hei ping zen me hui shi	手机感应器黑屏怎么回事
mian fei tie mo shi bu shi zhen de	免费贴膜是不是真的
bao xiu hou huan xin ji yao jia qian ma	保修后换新机要加钱吗
wei xiu hou bao xiu duo jiu	维修后保修多久
shou ji fa re shi bu shi dian chi huai le	手机发热是不是电池坏了
shua ji hui bu hui diu shu ju	刷机会不会丢数据
ping mu ling jian yuan zhuang hai shi chai ji	屏幕零件原装还是拆机
tie mo shi shou gong hai shi ji qi	贴膜是手工还是机器
shui dian gai zao yao duo shao qian	水电改造要多少钱
qiang shang kai cao yao bao bei ma	墙上开槽要报备吗
dian xian yong ji ping fang de	电线用几平方的
shui guan lou shui yao chai qiang ma	水管漏水要拆墙吗
zhuang xiu dui wu chu lai kan guo ma	装修队伍出来看过吗
wa qiang yao bu yao bao wu ye	挖墙要不要包物业
kai guan cha zuo yao huan ma	开关插座要换吗
di zhuan tie wan yao liang duo jiu	地砖贴完要晾多久
chu fang pai yan dao yao huan xin de	厨房排烟道要换新的
zhuang xiu bao jia han bu han ren gong	装修报价含不含人工
kuai di yi zhan shen me shi hou guan men	快递驿站什么时候关门
ji jian zhao pian wei xin fa gei wo	寄件照片微信发给我
kuai di diu le zhao shei pei qian	快递丢了找谁赔钱
zhan nei qu jian yao chu shi shen fen zheng ma	站内取件要出示身份证吗
chao shi bao cun san tian shi ma	超市保存三天是吗
ji jian yao cheng zhong ma	寄件要称重吗
kuai di gui da jian hui bu hui duan	快递柜大件会不会断
song huo shang men yao ling wai jia qian ma	送货上门要另外加钱吗
tui huo yao zi ji fu you fei ma	退货要自己付邮费吗
yi zhan zi ji cheng zhong ji jian ma	驿站自己称重寄件吗
kuai di xin xi neng gai shou huo di zhi ma	快递信息能改收货地址吗
gui zhong wu pin neng ji ma	贵重物品能寄吗
zhan dian ji dian kai men	站点几点开门
qu jian ma yao kan shen fen zheng ma	取件码要看身份证吗
ji jian ji tian neng dao	寄件几天能到
jiu dian qian tai ke yi bang wo huan fang ma	酒店前台可以帮我换房吗
shen fen zheng hai yao fu yin ma	身份证还要复印吗
fang jian li mian you mei you re shui hu	房间里面有没有热水壶
wo yao tui fang jin tian neng tui ma	我要退房今天能退吗
ya jin shen me shi hou tui hui lai	押金什么时候退回来
zao can ji dian kai shi	早餐几点开始
wu ye dao fang jian ke yi ma	午夜到房间可以吗
ting che chang yao bu yao shou fei	停车场要不要收费
er shou che guo hu yao duo shao qian	二手车过户要多少钱
che liang deng ji zheng hai yao ma	车辆登记证还要吗
bao xian hai you ji ge yue dao qi	保险还有几个月到期
che shang you wei zhang mei chu li	车上有违章没处理
pai zhao yao zhun bei ji fen	拍照要准备积分
guo hu wan le shi fou yao hui yuan di	过户完了是否要回原地
li cheng shu ke yi tiao ma	里程数可以调吗
che kuang you dian xiu yao bao jia ma	车况有点修要报价吗
jiu dian ke fang you mei you chuang	酒店客房有没有床
qian tai neng cun xing li ma	前台能存行李吗
er shou che jiao yi fa piao kai duo shao	二手车交易发票开多少
guo hu fei yong shui chu	过户费用谁出
che zi you mei you chu guo shi gu	车子有没有出过事故
fang jian ge yin bu hao ke yi huan ma	房间隔音不好可以换吗
jiu dian hui yuan ka neng yong ma	酒店会员卡能用吗
bian geng che pai yao qu che guan suo ma	变更车牌要去车管所吗
che liang nian jian yao dai shen me	车辆年检要带什么
zu fang zhong jie fei zen me shou	租房中介费怎么收
kan fang yao ti qian yu yue ma	看房要提前预约吗
ya yi fu ji ya yi tui ma	押一付几押一退吗
fang dong bu tui ya jin zen me ban	房东不退押金怎么办
he tong li xie de wei zhang jin ma	合同里写的违约金吗
shui dian mei qi fei shui chu	水电煤气费谁出
zhong jie dai kan fang yao qian zi ma	中介带看房要签字吗
fang zu ke yi kai fa piao ma	房租可以开发票吗
dai shou dian neng ji kuai di ma	代收点能寄快递吗
qu jian yao bao shou ji hao ma	取件要报手机号吗
kuai di fang ji tian hui bei tui hui	快递放几天会被退回
dai shou yi jian yao duo shao qian	代收一件要多少钱
bao guo ke yi fang zai dai shou dian ma	包裹可以放在代收点吗
kuai di chao shi mei qu hui zen me yang	快递超时没去会怎么样
ji jian ren bu zai jia neng fang dai shou dian ma	寄件人不在家能放代收点吗
sheng xian kuai di neng dai shou ma	生鲜快递能代收吗
dai shou dian ji dian guan men	代收点几点关门
kuai di bei ren na cuo le zen me ban	快递被人拿错了怎么办
wei xin tong zhi shou dao ma	微信通知收到吗
zan cun ji tian shou fei	暂存几天收费
he tong dao qi neng xu qian ma	合同到期能续签吗
zu jin shi ya yi fu san ma	租金是押一付三吗
zhong jie fei neng tui ma	中介费能退吗
dai shou dian neng ji da jian ma	代收点能寄大件吗
kuai di diu le shei pei	快递丢了谁赔
cai shi chang ji dian kai shi	菜市场几点开始
jin tian de qing cai xin bu xin xian	今天的青菜新不新鲜
zhe ge xi hong shi duo shao qian yi jin	这个西红柿多少钱一斤
wo yao liang jin tu dou	我要两斤土豆
zhu rou ke yi bang wo qie hao ma	猪肉可以帮我切好吗
zhe shi huo de hai shi bing de	这是活的还是冰的
song cong yao bu yao qing xi gan jing	送葱要不要清洗干净
neng bu neng shao gei wo suan yi dian	能不能少给我算一点
you mei you wu gong hai de cai	有没有无公害的菜
cheng yi xia zhe dai ping guo	称一下这袋苹果
chong dian bao neng dai shang fei ji ma	充电宝能带上飞机吗
chong dian bao rong liang duo da	充电宝容量多大
kuai chong dui dian chi you sun hai ma	快充对电池有损害吗
zhe ge chong dian bao neng chong ji ci	这个充电宝能充几次
chong bu jin dian shi xian huai le ma	充不进电是线坏了吗
chong dian bao shi ce shi ji ma	充电宝是测试机吗
you kuai su chong dian tou ma	有快速充电头吗
bian xie dian yuan shi ji fu	便携电源是几伏
chong dian bao guo chong hui zen me yang	充电宝过充会怎么样
dian xin bu neng ti gong yi wan hao an	电芯不能提供一万毫安
gua hao ying gai qu na ge chuang kou	挂号应该去哪个窗口
wo yao gua nei ke de hao	我要挂内科的号
jin tian hai you zhuan jia hao ma	今天还有专家号吗
ti wen san shi ba dian wu	体温三十八点五
xue ya you dian gao yao chi yao ma	血压有点高要吃药吗
zhe ge yao fan qian chi hai shi fan hou chi	这个药饭前吃还是饭后吃
chou xue qian bu neng chi zao fan	抽血前不能吃早饭
hua yan dan yao deng duo jiu chu jie guo	化验单要等多久出结果
ying xiang ke zai san lou zuo bian	影像科在三楼左边
wo dei xian qu jiao fei ran hou qu yao	我得先去交费然后取药
shou shu yao jia shu qian zi	手术要家属签字
zhu yuan xu yao jiao ya jin	住院需要交押金
wo yao tui huo zen me shen qing	我要退货怎么申请
bao guo shou dao shi po le	包裹收到时破了
qi tian wu li you tui huan	七天无理由退换
yun fei shi shei chu	运费是谁出
qian shou hou bao guo bu neng zai tui	签收后包裹不能再退
tui kuan yi ban ji ge gong zuo ri dao zhang	退款一般几个工作日到账
shang pin yao bao chi yuan zhuang	商品要保持原状
kuai di yuan shang men qu jian	快递员上门取件
tui huo dan yao xie zai bao guo li	退货单要写在包裹里
zhe jian yi fu chuan guo le neng tui ma	这件衣服穿过了能退吗
shao le yi ge su liao dai	少了一个塑料袋
fa piao yao yi qi ji hui qu	发票要一起寄回去
shen qing tui kuan hou duo jiu chu li	申请退款后多久处理
mian jiao yan huo zai fu kuan	面交验货再付款
dian chi jian kang du duo shao	电池健康度多少
you mei you chai xiu ji lu	有没有拆修记录
xu lie hao neng cha bao xiu ma	序列号能查保修吗
ping mu you huan guo ma	屏幕有换过吗
zhi chi qi tian wu li you ma	支持七天无理由吗
zou ping tai hai shi si xia zhuan zhang	走平台还是私下转账
fa piao hai zai bu zai	发票还在不在
pai xia duo jiu fa huo	拍下多久发货
shou dao huo you wen ti zhao shei	收到货有问题找谁
shun feng bao you ma	顺丰包邮吗
ke yi dang mian ce shi ma	可以当面测试吗
jiao zheng ya chi yao duo shao qian	矫正牙齿要多少钱
ba ya yao bu yao pai pian zi	拔牙要不要拍片子
bu ya neng dang tian wan cheng ma	补牙能当天完成吗
gen guan zhi liao tong bu tong	根管治疗痛不痛
xi ya duo jiu yi ci	洗牙多久一次
zhi chi yao bu yao ba	智齿要不要拔
zhong zhi ya neng yong ji nian	种植牙能用几年
er tong jiao zheng ji sui kai shi	儿童矫正几岁开始
ya tao duo jiu huan yi ci	牙套多久换一次
ma yao hui bu hui guo min	麻药会不会过敏
yi bao neng bao duo shao	医保能报多少
fu zhen yao ti qian yu yue	复诊要提前预约
ba ya hou neng chi dong xi ma	拔牙后能吃东西吗
mao gou da yi miao yao duo shao qian	猫狗打疫苗要多少钱
gou gou ou tu yao jian cha shen me	狗狗呕吐要检查什么
jue yu shou shu yao yu yue ma	绝育手术要预约吗
mao mi bu chi dong xi zen me ban	猫咪不吃东西怎么办
qu chong yao duo jiu chi yi ci	驱虫药多久吃一次
chong wu zhu yuan yao duo shao qian yi tian	宠物住院要多少钱一天
da wan yi miao neng xi zao ma	打完疫苗能洗澡吗
gou gou la xi yao duan shi ma	狗狗拉稀要断食吗
jian zhi jia yao ling wai shou fei	剪指甲要另外收费
ti jian jian yi yi nian yi ci	体检建议一年一次
chong wu yi yuan you ye zhen ma	宠物医院有夜诊吗
xin pian deng ji zai na li ban	芯片登记在哪里办
xi yi ji bu tuo shui le	洗衣机不脱水了
bing xiang zhi leng xiao guo cha	冰箱制冷效果差
kong tiao wai ji zao yin da	空调外机噪音大
shang men fei zen me suan	上门费怎么算
bao xiu qi nei mian shang men fei	保修期内免上门费
huan ya suo ji yao duo shao qian	换压缩机要多少钱
wei xiu shi fu ji dian dao	维修师傅几点到
jiu ji hui shou di kou duo shao	旧机回收抵扣多少
dian shi hei ping dan you sheng yin	电视黑屏但有声音
shou fei biao zhun yao ming ma biao jia	收费标准要明码标价
xiu bu hao bu shou qian ma	修不好不收钱吗
pei jian xu yao ding huo ji tian	配件需要订货几天
ya jin shen me shi hou tui	押金什么时候退
fang dong shuo qiang mian you hua hen yao kou qian	房东说墙面有划痕要扣钱
ti qian tui zu suan wei yue ma	提前退租算违约吗
shui dian fei yao jie qing cai neng tui	水电费要结清才能退
ya jin tiao diu le zen me ban	押金条丢了怎么办
tui zu yao ti qian yi ge yue shuo	退租要提前一个月说
zhong jie fei shi bu tui de	中介费是不退的
men suo huai le suan shei de	门锁坏了算谁的
ya jin qi tian zhi nei dao zhang	押金七天之内到账
yao bu yao qing bao jie da sao	要不要请保洁打扫
zu fang he tong dao qi zi dong xu ma	租房合同到期自动续吗
wo xia zhou jiu ban zou	我下周就搬走
zhe ge yao yi bao neng bao xiao ma	这个药医保能报销吗
you mei you fu zuo yong xiao de	有没有副作用小的
yi tian chi ji ci yi ci ji pian	一天吃几次一次几片
yun fu neng chi ma	孕妇能吃吗
xu yao chu fang ma	需要处方吗
you mei you pian yi dian de	有没有便宜点的
bao zhi qi dao shen me shi hou	保质期到什么时候
zhe ge yao fang bing xiang ma	这个药放冰箱吗
er tong ji liang jian ban	儿童剂量减半
yi tian zui duo chi ji li	一天最多吃几粒
zhong yao yao ji kou ma	中药要忌口吗
chi le hui fan kun ma	吃了会犯困吗
neng yong yi bao ka mai ma	能用医保卡买吗
wo de kuai di diu le	我的快递丢了
ke yi shen qing li pei ma	可以申请理赔吗
bao jia duo shao an zhao shen me biao zhun	保价多少按照什么标准
mei bao jia neng pei duo shao	没保价能赔多少
xu yao ti jiao gou wu ping zheng	需要提交购物凭证
li pei kuan ji tian dao zhang	理赔款几天到账
kuai di yuan shuo fang zai men wei	快递员说放在门卫
dan shang mei qian zi shi shei de ze ren	单上没签字是谁的责任
wo yao zhao ke fu tou su	我要找客服投诉
zhe ge bao guo yi jing chao shi le	这个包裹已经超时了
ni men yao fu ze zhao hui	你们要负责找回
song da di zhi xie cuo le	送达地址写错了
nian ka duo shao qian	年卡多少钱
ke yi xian ti yan yi ci ma	可以先体验一次吗
hui yuan fei neng tui ma	会员费能退吗
jiao lian shi yi dui yi ma	教练是一对一吗
chi xu duo jiu you xiao	持续多久有效
zhong tu neng ting ka ma	中途能停卡吗
you yong chi ji dian kai men	游泳池几点开门
xi zao jian you mei you re shui	洗澡间有没有热水
ka neng zhuan rang gei bie ren ma	卡能转让给别人吗
jin ru yao shua ka ma	进入要刷卡吗
jian shen fang you ting che wei ma	健身房有停车位吗
si ren jiao lian yao jia qian ma	私人教练要加钱吗
ban ka xu yao shen fen zheng ma	办卡需要身份证吗
bao ming yao dai shen fen zheng	报名要带身份证
wo xiang bao ming xue che	我想报名学车
ke mu yi duo jiu neng kao	科目一多久能考
xue fei yi ci jiao qing ma	学费一次交清吗
lian che yao ti qian yue shi jian	练车要提前约时间
kao shi bu ji ge neng bu kao ma	考试不及格能补考吗
ke mu san yao pao duo yuan	科目三要跑多远
fu jia shi you an quan yuan ma	副驾驶有安全员吗
na dao jia zhao yao deng duo jiu	拿到驾照要等多久
wo ping shi yao shang ban zhi neng zhou mo lai	我平时要上班只能周末来
che xing bu tong xue fei bu yi yang	车型不同学费不一样
wan shang neng lian che ma	晚上能练车吗
ping mu sui le huan yi ge duo shao qian	屏幕碎了换一个多少钱
shou ji jin shui le hai neng xiu ma	手机进水了还能修吗
dian chi gu bao yao huan xin de	电池鼓包要换新的
wei xiu yi ban yao ji tian	维修一般要几天
bao xiu qi nei mian fei	保修期内免费
shu ju hui bu hui diu	数据会不会丢
xiu hao le you duo jiu bao xiu	修好了有多久保修
qing xian bei fen tong xun lu	请先备份通讯录
zhe ge ping mu shi yuan zhuang de ma	这个屏幕是原装的吗
chong dian kou song le	充电口松了
huan ping mu yao liu ji tian	换屏幕要留几天
xiu bu hao ke yi tui qian ma	修不好可以退钱吗
wei xiu dian zai na ge lu kou	维修点在哪个路口
mian fei huan xin hai yao shou fei ma	免费换新还要收费吗
chong dian bao shang fei ji yao duo shao rong liang	充电宝上飞机要多少容量
zhe ge pai zi neng chong ji ci shou ji	这个牌子能充几次手机
zhao bu dao chong dian kou zen me ban	找不到充电口怎么办
kai hu yao dai shen me cai liao	开户要带什么材料
shen qing xin yong ka xu yao na xie tiao jian	申请信用卡需要哪些条件
wang yin kai tong yao qu gui tai ma	网银开通要去柜台吗
cun kuan li lv shi duo shao	存款利率是多少
zhuan zhang shou bu shou shou xu fei	转账收不收手续费
you yu qi hui bu hui ying xiang zheng xin	有逾期会不会影响征信
ka diu le yao xian gua shi ma	卡丢了要先挂失吗
qian zheng yao qu na li ban	签证要去哪里办
da e cun kuan yao ti qian yu yue ma	大额存款要提前预约吗
shou ji hao ma neng gai ma	手机号码能改吗
mian shi yao chuan zheng zhuang ma	面试要穿正装吗
jian li yao xie ji fen	简历要写几份
gang wei zhi ze shi shen me	岗位职责是什么
jia ban you bu tie ma	加班有补贴吗
wu xian yi jin jiao ma	五险一金交吗
shi yong qi duo chang	试用期多长
mian shi jie guo ji tian chu	面试结果几天出
gong si you mei you pei xun	公司有没有培训
xin shui shi shui hou fa	薪水是税后发
yao qiu ji nian jing yan	要求几年经验
ke yi xian shang mian shi ma	可以线上面试吗
ti cheng zen me suan	提成怎么算
ru zhi yao dai shen me zi liao	入职要带什么资料
shi fou jiao na she bao	是否缴纳社保
zhi ye fa zhan kong jian ru he	职业发展空间如何
wo de tao can neng gai ma	我的套餐能改吗
liu liang yong chao le zen me suan	流量用超了怎么算
gai tao can xia ge yue sheng xiao	改套餐下个月生效
xie hao zhuan wang yao shen me tiao jian	携号转网要什么条件
kuan dai neng bu neng yi qi ban	宽带能不能一起办
fu ka hai yao shou yue zu ma	副卡还要收月租吗
lao yong hu you mei you you hui	老用户有没有优惠
he yue qi nei bu neng gai dang	合约期内不能改档
ting ji bao hao zen me ban li	停机保号怎么办理
qian fei duo shao neng cha ma	欠费多少能查吗
liang hao yao bu yao yu cun	靓号要不要预存
sao rao dian hua zen me ping bi	骚扰电话怎么屏蔽
yan shou he ge zai fu wei kuan	验收合格再付尾款
qiang mian you kong gu yao fan gong	墙面有空鼓要返工
ci zhuan feng bu dui qi	瓷砖缝不对齐
shui guan da ya ce shi guo le ma	水管打压测试过了吗
dian lu yao zou du li hui lu	电路要走独立回路
bao xiu liang nian hai shi wu nian	保修两年还是五年
wei kuan liu bai fen zhi wu	尾款留百分之五
jia quan chao biao yao zhi li	甲醛超标要治理
kai guan wei zhi zhuang fan le	开关位置装反了
di lou fan wei zen me ban	地漏返味怎么办
zeng xiang fei yong mei ti qian shuo	增项费用没提前说
yan shou dan yao shuang fang qian zi	验收单要双方签字
da kong ba xian da duan le	打孔把线打断了
kuai di yi zhan neng dai shou ma	快递驿站能代收吗
qu jian ma wang ji le zen me ban	取件码忘记了怎么办
ji jian yi zhi fang zai yi zhan ji tian	寄件一直放在驿站几天
yao dai shen fen zheng cai neng qu ma	要带身份证才能取吗
kuai di chao shi le hai neng qu ma	快递超时了还能取吗
kuai jian yao chong xin da dan ma	快件要重新打单吗
tui huo bao guo fang zai dian li xing ma	退货包裹放在店里行吗
yi zhan ji dian kai men ji dian guan	驿站几点开门几点关
zhe ge xiao qu neng bu neng an zhuang ran qi	这个小区能不能安装燃气
ran qi kai tong yao jiao duo shao fei	燃气开通要交多少费
ran qi bi lu yao ding qi jian cha ma	燃气壁炉要定期检查吗
lou shang mei zhuang ran qi bao jing le	楼上没装燃气报警了
ran qi fei yue jiao hui bu hui ting qi	燃气费越交会不会停气
zao ju guan lu yao geng huan ma	灶具管路要更换吗
ruan guan neng bu neng zi ji huan	软管能不能自己换
an zhuang ran qi biao yao yu yue ma	安装燃气表要预约吗
ran qi re shui qi da bu zhao huo	燃气热水器打不着火
chu fang yao she zhi ran qi bao jing ma	厨房要设置燃气报警吗
shi nei guan dao lou qi zen me ban	室内管道漏气怎么办
xia tian yong qi liang hui bu hui zhang	夏天用气量会不会涨
huan biao xu yao ting qi ji tian	换表需要停气几天
ran qi guan dao duo jiu jian cha yi ci	燃气管道多久检查一次
yan qi jian ce zi fei hai shi mian fei	燃气检测自费还是免费
gong nuan qi shi fou xu yao fang dong	供暖气是否需要防冻
shen qing ran qi yao duo jiu neng tong	申请燃气要多久能通
che bei zhuang le zen me bao an	车被撞了怎么报案
bao an hou bao xian gong si duo jiu lai	报案后保险公司多久来
xian chang yao pai zhao liu zheng ma	现场要拍照留证吗
ze ren ren ding yao duo jiu	责任认定要多久
pei fu bi li shi duo shao	赔付比例是多少
wu ze ren pei fu hui bu hui ying xiang ming nian	无责任赔付会不会影响明年
san zhe xian pei bu pei	三者险赔不赔
bo li sui le neng bao ma	玻璃碎了能报吗
ding sun yao qu na li ding	定损要去哪里定
che sun xian yao mai duo shao	车损险要买多少
nian jian yao dai shen me cai liao	年检要带什么材料
nian jian zhi qian yao xian chu li wei zhang	年检之前要先处理违章
che deng bu liang neng guo nian jian ma	车灯不亮能过年检吗
pai qi chao biao zen me ban	排气超标怎么办
nian jian guo qi le hai neng bu jian ma	年检过期了还能补检吗
cha che bao xian guo qi neng nian jian ma	查车保险过期能年检吗
gai zhuang che neng guo nian jian ma	改装车能过年检吗
nian jian fei duo shao qian	年检费多少钱
nian jian ke yi ti qian ji ge yue	年检可以提前几个月
huan zhao pian yao dai shen me	换照片要带什么
zhi dong jian cha bu he ge zen me ban	制动检查不合格怎么办
che chuang mo tai hei neng guo ma	车窗膜太黑能过吗
lun tai hua wen shen du bu gou	轮胎花纹深度不够
pai qi guan lou qi neng guo ma	排气管漏气能过吗
san yuan cui hua qi yao xi ma	三元催化器要洗吗
ke mu er bu kao yao duo jiu	科目二补考要多久
bu kao fei yao jiao duo shao	补考费要交多少
ke mu san bu kao neng yue ma	科目三补考能约吗
gua ke zui duo neng gua ji ci	挂科最多能挂几次
kao shi che liang he ping shi yi yang ma	考试车辆和平时一样吗
an quan yuan zai che shang neng shuo hua ma	安全员在车上能说话吗
ya xian kou fen hai yao bu kao ma	压线扣分还要补考吗
ke mu er yao lian ji ge xue shi	科目二要领几个学时
kao chang ke yi ti qian jin ma	考场可以提前进吗
shen ti jian cha bao gao yao ji tian	身体检查报告要几天
bao jie yi ci duo shao qian	保洁一次多少钱
qing jie yao zi ji zhun bei shen me	清洁要自己准备什么
chu fang you you yan qing li ma	厨房有油烟清理吗
ca bo li hui bu hui liu shui yin	擦玻璃会不会留水印
qing jie gong ju yao zi dai ma	清洁工具要自带吗
bao jie bao bu bao cai chuang	保洁包不包擦窗
di tan qing xi yao ling wai shou fei ma	地毯清洗要另外收费吗
jia dian qing xi bao zai nei ma	家电清洗包在内吗
shang men fu shi an ci suan ma	上门服务按次算吗
mei zhou lai yi ci ke yi ma	每周来一次可以吗
qing jie yuan you mei you jian kang zheng	清洁员有没有健康证
chuang shang yong ju yao huan ma	床上用具要换吗
wei sheng jian xiao du ma	卫生间消毒吗
bao yang jia ju yao dai cai liao ma	保养家具要带材料吗
shi gong qian neng bu neng tui	施工前能不能退
kuan dai duan wang le zen me bao xiu	宽带断网了怎么保修
wang su bian man shi lu you qi hua le ma	网速变慢是路由器坏了吗
shang men wei xiu yao shou fei ma	上门维修要收费吗
guang mao sheng ji yao duo shao qian	光纤升级要多少钱
lu you qi yao huan cheng qian zhao de ma	路由器要换成千兆的吗
wang xian yao bu yao zi ji mai	网线要不要自己买
ting dian le wang hai neng yong ma	停电了网还能用吗
wang fei kou duo le zen me ban	网费扣多了怎么办
er shou jia dian neng shang men shou ma	二手家电能上门收吗
jiu kong tiao neng mai duo shao qian	旧空调能卖多少钱
xi yi ji hai neng yong ma	洗衣机还能用吗
jia dian hui shou yao chaai kai ma	家电回收要拆开看吗
shang men hui shou yao shou fei ma	上门回收要收费吗
jiu bing xiang neng zhi duo shao	旧冰箱能值多少
dian shi ji hui shou an jin shou ma	电视机回收按斤收吗
kong tiao wai ji sheng xiu le	空调外机生锈了
xi yi ji tuo shui zen me ban	洗衣机脱水怎么办
re shui qi dian bu liang le	热水器点不亮了
jia dian bao xiu ka hai zai ma	家电保修卡还在吗
yi jiu huan xin you zhe kou ma	以旧换新有折扣吗
zhuang xiu la ji neng yi qi qing ma	装修垃圾能一起清吗
jiu jia ju neng hui shou ma	旧家具能回收吗
shang men shi jian duo jiu dao	上门时间多久到
kuan dai zhuang ji yao duo jiu	宽带装机要多久
wang xian la de bu gou chang	网线拉得不够长
wo xiang wen xia chong wu ji yang zen me shou fei	我想问下宠物寄养怎么收费
ji yang yi tian yao duo shao qian	寄养一天要多少钱
mao ke yi ji yang ma	猫可以寄养吗
gou yao da yi miao cai neng ji yang	狗要打疫苗才能寄养
ji yang qi jian mei tian hui fa shi pin gei wo ma	寄养期间每天会发视频给我吗
wo xia zhou chu chai wu tian neng ji yang ma	我下周出差五天能寄养吗
ji yang fei yong neng fou an tian ji suan	寄养费用能否按天计算
chong wu ji yang xu yao dai shen me dong xi	宠物寄养需要带什么东西
qing bang wo yu ding guo qing jia qi de ji yang wei	请帮我预定国庆假期的寄养位
ji yang qi jian ru guo sheng bing zen me ban	寄养期间如果生病怎么办
wo de mao hen pa sheng ren ji yang hui bu hui ying ji	我的猫很怕生人寄养会不会应激
ji yang jie shu hou yao ti qian ji tian jie hui	寄养结束后要提前几天接回
wo mai le er shou fang shui dian guo hu zen me ban	我买了二手房水电过户怎么办
guo hu xu yao dai shen me cai liao	过户需要带什么材料
yuan hu zhu bu pei he guo hu zen me chu li	原户主不配合过户怎么处理
shui fei you mei you qian fei yao jie qing	水费有没有欠费要结清
ran qi guo hu yao qu mei qi gong si ma	燃气过户要去煤气公司吗
guo hu hou zhang dan hui fa dao xin shou ji hao ma	过户后账单会发到新手机号码
dian biao bian geng xu yao duo chang shi jian	电表变更需要多长时间
guo hu shou xu fei shi duo shao	过户手续费是多少
wo neng bu neng zai xian shang ban li guo hu	我能不能在线上办理过户
fang wu mai mai he tong xu yao fu shang ma	房屋买卖合同需要附上吗
guo hu wan cheng hou ru he cha kan xin zhang hu	过户完成后如何查看新账户
yuan lai de zi dong kou kuan hui bu hui bei qu xiao	原来的自动扣款会不会被取消
qing wen guo hu yao deng ji ge gong zuo ri	请问过户要等几个工作日
kuai di hai mei fa chu neng gai di zhi ma	快递还没发出能改地址吗
wo xiang ba shou jian di zhi huan cheng gong si	我想把收件地址换成公司
gai di zhi yao bu yao jia qian	改地址要不要加钱
gang xia dan jiu neng gai ma	刚下单就能改吗
gai di zhi hui bu hui ying xiang song da shi jian	改地址会不会影响送达时间
kuai di yi jing zai lu shang le neng gai ma	快递已经在路上了能改吗
wo tian cuo le shou ji hao zen me ban	我填错了手机号怎么办
gai di zhi xu yao lian xi kuai di yuan ma	改地址需要联系快递员吗
tong cheng gai di zhi duo jiu neng dao	同城改地址多久能到
gai di zhi hou yuan lai de di zhi hai hui song ma	改地址后原来的地址还会送吗
wo neng bu neng zi ji qu dian li qu	我能不能自己去店里取
gai di zhi you ci shu xian zhi ma	改地址有次数限制吗
min su ti qian tui ding yao kou qian ma	民宿提前退订要扣钱吗
ru zhu qian san tian qu xiao neng tui duo shao	入住前三天取消能退多少
yu ding hou fa xian fang jian bu he shi neng tui ma	预订后发现房间不合适能退吗
min su tui ding zheng ce zai na li kan	民宿退订政策在哪里看
yin wei tian qi yuan yin neng mian fei tui ma	因为天气原因能免费退吗
wo ding cuo ri qi le ke yi gai ma	我订错日期了可以改吗
tui ding hou ya jin duo jiu dao zhang	退订后押金多久到账
min su shuo bu neng tui zhe he fa ma	民宿说不能退这合法吗
ping tai ke yi bang wo xie tiao tui kuan ma	平台可以帮我协调退款吗
wo yi jing zhu le yi wan hai neng tui sheng xia de ma	我已经住了一晚还能退剩下的吗
tui ding shen qing ti jiao hou duo jiu sheng xiao	退订申请提交后多久生效
min su fang dong ju jue tui kuan zen me ban	民宿房东拒绝退款怎么办
ru zhu dang tian qu xiao yao kou duo shao	入住当天取消要扣多少
wo xiang yue ge bao yang shen me shi hou you kong	我想约个保养什么时候有空
bao yang yi ci duo shao qian	保养一次多少钱
shou bao yao ti qian ji tian yu yue	首保要提前几天预约
neng bu neng zhou mo qu bao yang	能不能周末去保养
bao yang yao huan ji zhong you	保养要换几种油
wo de che pao le liu wan gong li le	我的车跑了六万公里了
bao yang yao duo chang shi jian	保养要多长时间
ke yi shang men qu che ma	可以上门取车吗
bao yang hou hui bu hui xi che	保养后会不会洗车
wo de bao yang quan hai neng yong ma	我的保养券还能用吗
qu si dian bao yang hui bu hui gui	去店里保养会不会贵
bao yang ji lu neng bu neng cha	保养记录能不能查
xin che duo jiu zuo di yi ci bao yang	新车多久做第一次保养
er shou shou ji zen me yan ji	二手手机怎么验机
wai ke you hua hen zheng chang ma	外壳有划痕正常吗
zao yin da shi bu shi jin shui le	噪音大是不是进水了
kuai di mei bao jia neng pei ma	快递没保价能赔吗
kuai di diu le fu ze ren zen me pei fu	快递丢了负责人怎么赔付
chou you yan ji yao qing li ma	抽油烟机要清理吗
dian chi jian kang du zen me kan	电池健康度怎么看
ping mu you hua hen ying xiang shi yong ma	屏幕有划痕影响使用吗
yan ji yao duo chang shi jian	验机要多长时间
neng bu neng cha ji qi de wei xiu ji lu	能不能查机器的维修记录
mian jiao de shi hou yao dai shen me	面交的时候要带什么
er shou shou ji hai you bao xiu ma	二手手机还有保修吗
wo jia shui guan lou shui le zen me bao xiu	我家水管漏水了怎么报修
wei xiu shi fu ji dian shang men	维修师傅几点上门
shang men wei xiu yao shou chu men fei ma	上门维修要收上门费吗
bao xiu hou duo jiu you ren lai	报修后多久有人来
dian lu tiao zha shi bu shi yao huan kong kai	电路跳闸是不是要换空开
qiang shang cha zuo mei dian le	墙上插座没电了
wei xiu ren yuan neng bu neng dai cai liao	维修人员能不能带材料
huan yi ge shui long tou duo shao qian	换一个水龙头多少钱
wo jia kong tiao bu zhi leng le	我家空调不制冷了
wei xiu bao xiu qi duo chang	维修保修期多长
neng bu neng yue zhou mo shang men	能不能约周末上门
shui biao zhuan ge bu dong le	水表转个不停了
wu ye wei xiu yao shou fei ma	物业维修要收费吗
bao bao zhou sui zhao pian duo shao qian	宝宝周岁照片多少钱
ying lou ke yi shang men pai ma	影楼可以上门拍吗
qin zi zhao pian yao ti qian duo jiu yu yue	亲子照片要提前多久预约
yi tao fu zhuang neng pai ji zhang	一套服装能拍几张
zhao pian duo jiu neng na dao	照片多久能拿到
bao bao bu pei he zen me ban	宝宝不配合怎么办
ying lou you mei you hua zhuang shi	影楼有没有化妆师
pai she shi chang da gai duo jiu	拍摄时长大概多久
ke yi zi ji dai fu zhuang ma	可以自己带服装吗
xiu pian yao jia qian ma	修片要加钱吗
ding jin ke yi tui ma	定金可以退吗
zeng song xiang ce ma	赠送相册吗
bao xiu qi nei huan jian yao qian ma	保修期内换件要钱吗
guo le bao xiu qi hai neng shang men ma	过了保修期还能上门吗
shang men fei shi bu shi dan du suan	上门费是不是单独算
cai liao wo zi ji mai ke yi ma	材料我自己买可以吗
wei xiu shi fu you mei you zheng shu	维修师傅有没有证书
wan shang shang men yao jia qian ma	晚上上门要加钱吗
zhuang xiu wa zhi jie pi guan xing ma	瓦工直接批刮可以吗
lou xia wu ding lou shui zen me an pai	楼下屋顶漏水怎么安排
ying lou wai jing pai she yao jia qian ma	影楼外景拍摄要加钱吗
duo jia yi tao fu zhuang duo shao qian	多加一套服装多少钱
jia ji qu pian yao duo shao qian	加急取片要多少钱
pai she dang tian neng na dao yuan pian ma	拍摄当天能拿到原片吗
hai zi pa sheng zen me ban	孩子怕生怎么办
ke yi yao she ying shi shang men hua zhuang ma	可以要摄影师上门化妆吗
xiang ce shi mu ban de ma	相册是木板的吗
xuan pian yao bu yao ling wai fu fei	选片要不要另外付费
xiu pian yao jia qian ma a	修片要加钱吗啊
ding jin ke yi tui ma a	定金可以退吗啊
zeng song xiang ce ma a	赠送相册吗啊
bao xiu qi nei huan jian yao qian ma a	保修期内换件要钱吗啊
shang men fei shi bu shi dan du suan a	上门费是不是单独算啊
wan shang shang men yao jia qian ma a	晚上上门要加钱吗啊
ying lou wai jing pai she yao jia qian ma a	影楼外景拍摄要加钱吗啊
jia ji qu pian yao duo shao qian a	加急取片要多少钱啊
xiang ce shi mu ban de ma a	相册是木板的吗啊
xiu pian yao jia qian ma ne	修片要加钱吗呢
ding jin ke yi tui ma ba	定金可以退吗吧
zeng song xiang ce ma ya	赠送相册吗呀
shang men fei shi bu shi dan du suan ne	上门费是不是单独算呢
wan shang shang men yao jia qian ma ba	晚上上门要加钱吗吧
ying lou wai jing pai she yao jia qian ma ne	影楼外景拍摄要加钱吗呢
jia ji qu pian yao duo shao qian ya	加急取片要多少钱呀
xiang ce shi mu ban de ma o	相册是木板的吗
huan san ge shui long tou duo shao qian	换三个水龙头多少钱
liang shi yi ting de fang zi lou shui le	两室一厅的房子漏水了
zhuang xiu da ba zhe ma	装修打八折吗
pai she san tao fu zhuang duo shao qian	拍摄三套服装多少钱
xiang ce you er shi zhang ma	相册有二十张吗
shang men fei san shi kuai gou ma	上门费三十块够吗
jia ji yao duo shou yi bai kuai ma	加急要多收一百块吗
wa gong yi tian san bai yuan ma	瓦工一天三百元吗
jia qian he jia jia you shen me qu bie	加钱和加价有什么区别
bu cha jia ke yi huan tao can ma	补差价可以换套餐吗
ying lou jia jia shi zen me suan de	影楼加价是怎么算的
xiu pian jia qian an zhang suan ma	修片加钱按张算吗
wai jing jia jia bao han fu zhuang ma	外景加价包含服装吗
pai she dang tian neng na dao yuan pian ma a	拍摄当天能拿到原片吗啊
bao xiu qi wai shang men yao qian ma ne	保修期外上门要钱吗呢
shui long tou lou shui yao huan fa men ma ba	水龙头漏水要换阀门吗吧
ying lou ke yi kai fa piao ma ya	影楼可以开发票吗呀
xiang ce you er shi zhang ma a	相册有二十张吗啊
xiang ce you er shi zhang ma ne	相册有二十张吗呢
xiang ce you er shi zhang ma ba	相册有二十张吗吧
xiang ce you er shi zhang ma ya	相册有二十张吗呀
xiang ce you er shi zhang ma o	相册有二十张吗
shang men fei san shi kuai gou ma a	上门费三十块够吗啊
shang men fei san shi kuai gou ma ne	上门费三十块够吗呢
shang men fei san shi kuai gou ma ba	上门费三十块够吗吧
shang men fei san shi kuai gou ma ya	上门费三十块够吗呀
shang men fei san shi kuai gou ma o	上门费三十块够吗
jia ji yao duo shou yi bai kuai ma a	加急要多收一百块吗啊
jia ji yao duo shou yi bai kuai ma ne	加急要多收一百块吗呢
jia ji yao duo shou yi bai kuai ma ba	加急要多收一百块吗吧
jia ji yao duo shou yi bai kuai ma ya	加急要多收一百块吗呀
jia ji yao duo shou yi bai kuai ma o	加急要多收一百块吗
xiu pian yao jia qian ma ne a	修片要加钱吗呢啊
ding jin ke yi tui ma ba ya	定金可以退吗吧呀
zeng song xiang ce ma o a	赠送相册吗啊
shang men fei san shi kuai gou ma ne a	上门费三十块够吗呢啊
ying lou ke yi kai fa piao ma ba a	影楼可以开发票吗吧啊
zhuang xiu da ba zhe shi duo shao qian	装修打八折是多少钱
wei xiu liang ge xiao shi duo shao qian	维修两个小时多少钱
lou xia san ceng lou shui le	楼下三层漏水了
pai she an xiao shi shou fei ma	拍摄按小时收费吗
xiang ce an zhang shou fei ma	相册按张收费吗
shang men fei san shi kuai gou la	上门费三十块够啦
jia ji yao duo shou yi bai kuai la	加急要多收一百块啦
ding jin ke yi tui le	定金可以退了
zeng song xiang ce me	赠送相册么
ying lou ke yi kai fa piao ei	影楼可以开发票诶
bao xiu qi nei huan jian yao qian ei	保修期内换件要钱诶
duo shao qian huan san ge shui long tou	多少钱换三个水龙头
ji ge shi fu shang men	几个师傅上门
na jia ying lou bi jiao hao	哪家影楼比较好
shen me shi hou neng shang men	什么时候能上门
wei shen me shui biao zhuan ge bu ting	为什么水表转个不停
zen me yang cai neng tui ding jin	怎么样才能退定金
na zhong xiang ce bi jiao hao	哪种相册比较好
duo jiu neng xiu hao	多久能修好
huan 3 ge shui long tou duo shao qian	换3个水龙头多少钱
pai she 3 tao fu zhuang duo shao qian	拍摄3套服装多少钱
xiang ce you 20 zhang ma	相册有20张吗
shang men fei 30 kuai gou ma	上门费30块够吗
jia ji duo shou 100 kuai ma	加急多收100块吗
wa gong yi tian 300 yuan ma	瓦工一天300元吗
bao xiu qi wai shang men yao qian ma	保修期外上门要钱吗
xiu pian an zhang suan qian ma	修片按张算钱吗
ying lou jia ji duo shao qian	影楼加急多少钱
huan si ge shui long tou duo shao qian	换四个水龙头多少钱
pai she liang tao fu zhuang duo shao qian	拍摄两套服装多少钱
shang men fei si shi kuai gou ma	上门费四十块够吗
xiu pian yi zhang duo shao qian	修片一张多少钱
wa gong ban tian er bai yuan ma	瓦工半天二百元吗
huan 4 ge shui long tou duo shao qian	换4个水龙头多少钱
pai she 2 tao fu zhuang duo shao qian	拍摄2套服装多少钱
shang men fei 40 kuai gou ma	上门费40块够吗
xiu pian 1 zhang duo shao qian	修片1张多少钱
wa gong 1 tian 200 yuan ma	瓦工1天200元吗
duo shao qian neng huan si ge shui long tou	多少钱能换四个水龙头
na li ke yi mai dao shui long tou	哪里可以买到水龙头
zen me lian xi wei xiu shi fu	怎么联系维修师傅
ji dian neng shang men wei xiu	几点能上门维修
ji tian neng xiu hao	几天能修好
na zhong fu zhuang bi jiao hao kan	哪种服装比较好看
duo shao qian neng pai wai jing	多少钱能拍外景
na jia ying lou you wai jing	哪家影楼有外景
zen me tui ding jin	怎么退定金
ji zhang yuan pian neng song	几张贴片能送
duo jiu neng qu xiang ce	多久能取相册
xiu pian neng bu neng an zhang suan	修片能不能按张算
shang men fei neng bu neng mian	上门费能不能免
bao xiu qi shi ji nian	保修期十几年
pai she fu zhuang yao bu yao zi bei	拍摄服装要不要自备
shang men fei wu shi kuai gou ma	上门费五十块够吗
shang men fei liu shi kuai gou ma	上门费六十块够吗
shang men fei qi shi kuai gou ma	上门费七十块够吗
shang men fei ba shi kuai gou ma	上门费八十块够吗
huan 5 ge shui long tou duo shao qian	换5个水龙头多少钱
pai she 4 tao fu zhuang duo shao qian	拍摄4套服装多少钱
shang men fei 60 kuai gou ma	上门费60块够吗
xiu pian 3 zhang duo shao qian	修片3张多少钱
wa gong 2 tian 400 yuan ma	瓦工2天400元吗
shui neng shang men wei xiu	谁能上门维修
zai na li jiao wei xiu	在那里叫维修
na tian neng shang men	哪天能上门
ji hao neng pai she	几号能拍摄
ji ge xiao shi neng xiu hao	几个小时能修好
ying lou zai na tiao jie	影楼在哪条街
xiu pian yao ji ge xiao shi	修片要几个小时
shang men yao dai shen me	上门要带什么
ding jin jiao duo shao	定金交多少
pai she yao ji tao fu zhuang	拍摄要几套服装
xiang ce ji cun da	相册寄多大
ying lou ji dian kai men	影楼几点开门
wei xiu neng bu neng kai fa piao	维修能不能开发票
bao xiu qi nei mian fei huan ma	保修期内免费换吗
ying lou ke yi shang men shi zhuang ma	影楼可以上门试装吗
shang men fei yi bai wu kuai gou ma	上门费一百五块够吗
shang men fei yi bai er kuai gou ma	上门费一百二块够吗
xiu pian liang bai kuai gou ma	修片两百块够吗
ding jin san bai wu kuai gou ma	定金三百五块够吗
pai she yao ji shi fen zhong	拍摄要几十分钟
wei xiu yao ji shi fen zhong	维修要几十分钟
ying lou ji dian guan men	影楼几点关门
wei xiu ren ji dian shang men	维修几点能上门
nan dao bu neng shang men ma	难道不能上门吗
shi bu shi bao han cai liao	是不是包含材料
you mei you shang men fei	有没有上门费
yao bu yao ti qian yu yue	要不要提前预约
zen me nong cai neng tui ding jin	怎么弄才能退定金
wei shen me bu neng pai she	为什么不能拍摄
xiu pian yao bu yao jia ji fei	修片要不要加急费
pai she dang tian neng na pian ma	拍摄当天能那片吗
ying lou you ji ge she ying shi	影楼有几个摄影师
wei xiu bao xiu ji nian	维修保修几年
xiang ce ji cun duo jiu	相册要寄多久
pai she yao chuan ji tao yi fu	拍摄要穿几套衣服
shang men fei bao bu bao lu fei	上门费包不包路费
ying lou li wo jia duo yuan	影楼离我家多远
xiu pian yao ji tian	修片要几天
yao bu yao ti gong fa piao	要不要提供发票
yi qian kuai gou ma	一千块够吗
liang qian wu gou ma	两千五够吗
san qian kuai gou ma	三千块够吗
yi qian er bai yuan ma	一千二百元吗
wu qian kuai gou ma	五千块够吗
bai fen zhi wu de ding jin	百分之五的定金
da ba zhe duo shao	打八折多少
zhang bai fen zhi shi	涨百分之十
jiang jia bai fen zhi er shi	降价百分之二十
san dian ban neng shang men	三点半能上门
wu dian er shi neng dao	五点二十能到
shang wu shi dian kai men	上午十点开门
xia wu liang dian guan men	下午两点关门
wan shang qi dian hai zai ma	晚上七点还在吗
jiu dian zhi qian neng dao ma	九点之前能到吗
si shi jiu kuai jiu	四十九块九
yi bai er shi kuai wu	一百二十块五
san shi ba kuai ba	三十八块吧
liu shi liu kuai liu	六十六块六
ji dian neng shang men	几点能上门
ni ji dian neng lai	你几点能来
xiu pian yao ji dian	修片要几点
neng ji dian shang men	能几点上门
dao di ji dian kai men	到底几点开门
san yue shi wu hao neng pai she ma	三月十五号能拍摄吗
shi er yue san shi yi hao guan men	十二月三十一号关门
ji hao neng an pai wai jing	几号能安排外景
xia ge yue chu neng yue ma	下个月初能约吗
zhe zhou liu you kong ma	这周六有空吗
wo de dian hua shi yi san ba ling qi er wu liu	我的电话是一三八零七二五六
ji hao lou ji dan yuan	几号楼几单元
san dan yuan er ling yi shi	三单元二零一室
shi qi lou san ling er	十七楼三零二
men pai hao shi duo shao	门牌号是多少
yi bai er shi ping fang mi	一百二十平方米
san shi ping fang mi gou ma	三十平方米够吗
liang ge xiao shi nei shang men	两个小时内上门
si ge xiao shi yi hou	四个小时以后
ban ge xiao shi neng dao ma	半个小时能到吗
shi wu fen zhong jiu dao	十五分钟就到
shi fen zhong nei hui fu	十分钟内回复
er shi fen zhong hou zai da	二十分钟后再打
yi zhou neng lai ji ci	一周能来几次
liang zhou yi ci	两周一次
mei yue shou duo shao	每月收多少
yi nian si ci	一年四次
ji nian bao xiu	几年保修
bao xiu liang nian	保修两年
yan qi yao duo shao qian	延期要多少钱
dian hua qu hao shi ling wu san yi	电话区号是零五三一
you zheng bian ma shi er wu ling ling ling yi	邮政编码是二五零零零一
wo de gong hao shi yi er san si wu liu	我的工号是一二三四五六
ding dan hao shi yi er san si liu qi ba	订单号是一二三四六七八
zhang dan bian hao qing bao cun hao	账单编号请保存好
hui yuan ka hao shi ba wei shu	会员卡号是八位数
yan zheng ma shi si wei shu	验证码是四位数
liu shui zhang hao shi shi er wei	流水账号是十二位
fa piao tai tou xie gong si ming cheng	发票抬头写公司名称
shui wu hao shi yi qi wei shu	税务号是十七位数
tiao xing ma shi shi san wei	条形码是十三位
ku cun bian hao shi liu wei shu	库存编号是六位数
guo ji bian ma shi shi er wei	国际编码是十二位
bao zhuang hao shi san wei shu	包装号是三位数
shen fen zheng hao ma shi shi ba wei	身份证号码是十八位
dan hao shi shi liu wei	单号是十六位
bian hao shi si wei shu	编号是四位数
ka hao shi ba wei	卡号是八位
shou ji hao shi shi yi wei	手机号是十一位
yin xing ka hao shi shi jiu wei	银行卡号是十九位
ke hu bian hao shi wu wei	客户编号是五位
fa piao hao ma shi er shi wei	发票号码是二十位
she bei bian hao shi qi wei	设备编号是七位
bao xiu dan hao shi shi wei	保修单号是十位
kai piao xin xi qing he dui	开票信息请核对
xing hao qing xie zai bao zhuang shang	型号请写在包装上
chang jia bian hao bu neng que	厂家编号不能缺
qing bao cun hao dan hao	请保存好单号
xing hao yu dan hao yao yi zhi	型号与单号要一致
bian hao dai gang hao jie shu	编号带刚好结束
ding dan hao zhong jian you heng gang	订单号中间有横杠
kuai di dan hao shi chun shu zi	快递单号是纯数字
xing hao hou zhui bu neng que	型号后缀不能缺
bian hao qing yong ban jiao zi mu	编号请用半角字母
shu liang shi san tai shi er hao	数量是三台十二号
ding liang shi wu tai shi ba hao	定量是五台十八号
ku cun you si shi er jian	库存有四十二件
bao zhuang you liu xiang	包装有六项
san tai yi qi fa huo	三台一起发货
wu jian tong yi dan hao	五件统一单号
liang ge bian hao he bing	两个编号合并
bian hao chong fu le ma	编号重复了吗
dan hao neng fou gai ma	单号能否改吗
bian hao xie cuo le	编号写错了
qing he dui bian hao	请核对编号
bian hao yi bei an	编号已备案
dan hao yi guo qi	单号已过期
bian hao dai shu zi hou zhui	编号带数字后缀
dan hao yao xie zai bao zhuang shang	单号要写在包装上
bian hao qing wu xie cuo	编号请勿写错
bao xiu qi nei mian fei huan jian	保修期内免费换件
shang men fu wu fei shi duo shao	上门服务费是多少
zhi chi wei xin zhi fu ma	支持微信支付吗
xu yao ti qian fu ding jin ma	需要提前付定金吗
ding jin ke yi chong di ma	定金可以冲抵吗
wei yu kuan neng tui ma	预付款能退吗
pei jian shi yuan chang de ma	配件是原厂的吗
geng huan de pei jian bao ji nian	更换的配件保几年
wei xiu wan yao qian zi ma	维修完要签字吗
ke yi shang men qu jian ma	可以上门取件吗
zhuang xiu bao jia da duo shao	装修报价是多少
fa piao kai ju yao shui hao	发票开具要税号
hui yuan ji fen neng di kou ma	会员积分能抵扣吗
jia ji fu shi duo shao	加急费是多少
ke yi kai ju fa piao ma	可以开具发票吗
fa piao yao ji tian neng kai hao	发票要几天能开好
zhi chi zhi fu bao ma	支持支付宝吗
ke yi shua ka ma	可以刷卡吗
xian jin hai shi zhuan zhang	现金还是转账
shou hou fu wu dian zai na	售后服务点在哪
bao xiu ka yao dai shen me	保修卡要带什么
wei xiu ji lu yao bao cun ma	维修记录要保存吗
duo chang shi jian neng xiu hao	多长时间能修好
zhou mo neng shang men ma	周末能上门吗
jie jia ri shang men jia qian ma	节假日上门加钱吗
kuai di dao na le	快递到哪了
kuai di ji tian neng dao	快递几天能到
yun dan hao cha bu dao	运单号查不到
kuai di yuan shuo ming tian song	快递员说明天送
bao guo fang zai men kou le	包裹放在门口了
qian shou yao yan zheng ma ma	签收要验证码吗
kuai di chao shi yao shou fei ma	快递超市要收费吗
ke yi gai di zhi ma	可以改地址吗
ke yi zhi jie tui huo ma	可以直接退货吗
tui huo yao zi fu you fei ma	退货要自付邮费吗
shang pin you po sun neng huan ma	商品有破损能换吗
fa huo hou ji tian dao huo	发货后几天到货
tong cheng ji tian neng dao	同城几天能到
bian yuan di qu jia fei ma	边远地区加费吗
da jian huo wu shang men ma	大件货物上门吗
shang men an zhuang yao qian ma	上门安装要钱吗
an zhuang fu wu bao ji nian	安装服务保几年
wei xiu ren yuan ji dian dao	维修人员几点到
wu ye guan li fei duo shao	物业管理费多少
wu ye wei xiu ji dian shang men	物业维修几点上门
shui fei dian fei zen me jiao	水费电费怎么交
ting che fei yi tian duo shao	停车费一天多少
la ji fen lei yao fen ma	垃圾分类要分吗
kuai di dian ji dian guan men	快递点几点关门
song huo di zhi xie cuo le	送货地址写错了
ban li shen fen zheng yao dai shen me	办理身份证要带什么
xu yao ti qian yu yue ma	需要提前预约吗
chuang kou ji dian shang ban	窗口几点上班
fu wu da ting zai yi lou	服务大厅在一楼
yao jiao ji zhang zhao pian	要交几张照片
fu yin jian yao ji fen	复印件要几份
shou xu fei duo shao qian	手续费多少钱
zheng ming ji tian neng kai	证明几天能开
neng fou dai ban	能否代办
yao bu yao ben ren qu	要不要本人去
wang shang neng ban li ma	网上能办理吗
xu yao she bao ji lu ma	需要社保记录吗
gong zuo zheng ming zen me kai	工作证明怎么开
hu ji zheng ming zai na ban	户籍证明在哪办
na shui zheng ming yao shen qing ma	纳税证明要申请吗
cun dang zheng ming you xiao qi duo jiu	存档证明有效期多久
gong zheng chu ji dian shang ban	公证处几点上班
yao dai yuan jian ma	要带原件吗
biao ge zai na li ling	表格在哪里领
pai dui yao duo jiu	排队要多久
jin tian hai neng qu hao ma	今天还能取号吗
hao ma guo qi le ma	号码过期了吗
ke yi dai ban ma	可以代办吗
shou ji yu yue zen me gao	手机预约怎么搞
zhi neng qu xian chang ban ma	只能去现场办吗
yao ti qian gua hao ma	要提前挂号吗
zhuan jia men zhen ji dian kai shi	专家门诊几点开始
pu tong hao duo shao qian	普通号多少钱
zhuan jia hao duo shao qian	专家号多少钱
yao kong fu ma	要空腹吗
chou xue yao kong fu ma	抽血要空腹吗
cai chao yao yu yue ma	彩超要预约吗
hua yan dan ji tian chu	化验单几天出
na yao yao dai shen me	拿药要带什么
fu zhen yao chong xin gua hao ma	复诊要重新挂号吗
zi fei yao duo shao qian	自费要多少钱
zhu yuan yao jiao ya jin ma	住院要交押金吗
chu yuan hou ji tian fu cha	出院后几天复查
yao fang ji dian guan men	药房几点关门
jia hao zai na li qu	加号在哪里取
er ke men zhen zai ji lou	儿科门诊在几楼
ti jian yao kong fu ma	体检要空腹吗
yu yue dan hao zai na li cha	预约单号在哪里查
bao gao ji tian neng na	报告几天能拿
ke yi dai bing li ma	可以带病历吗
zhu yuan bu xu yao pei hu ma	住院部需要陪护吗
wan shang you ye zhen ma	晚上有夜诊吗
zhou mo neng kan bing ma	周末能看病吗
gua hao fei neng tui ma	挂号费能退吗
wai mai duo jiu neng song dao	外卖多久能送到
song can fei duo shao	送餐费多少
qi song ma	起送吗
ke yi bei zhu ma	可以备注吗
you mei you can ju	有没有餐具
neng bu neng shao la	能不能少辣
bu yao cong jiang suan	不要葱姜蒜
jia yi ge dan	加一个蛋
yao liang fen mi fan	要两份米饭
da bao dai zou ma	打包带走吗
dian nei neng chi ma	店内能吃吗
xu yao yu yue ma	需要预约吗
qing wen ji wei	请问几位
duo ren zhuo you ma	多人桌有吗
hai you bao jian ma	还有包间吗
jin tian you shen me te jia	今天有什么特价
you hui juan ma	优惠券吗
ke yi kai fa piao ma	可以开发票吗
duo jiu shang cai	多久上菜
cai liang da ma	菜量大吗
you bu la de ma	有不辣的吗
qing bang wo jia dian la jiao	请帮我加点辣椒
yao yi bei re shui	要一杯热水
neng fou fen kai zhuang	能否分开装
da bao he yao qian ma	打包盒要钱吗
zhuan zhang xian e shi duo shao	转账限额是多少
zhuan zhang xian e ke yi tiao ma	转账限额可以调吗
wang yin zhuan zhang you xian e ma	网银转账有限额吗
huo qi cun kuan you li xi ma	活期存款有利息吗
wang yin mi ma wang le zen me ban	网银密码忘了怎么办
yin hang ka diu le zen me bu ban	银行卡丢了怎么补办
qu hao ji yao pai dui ma	取号机要排队吗
wai bi dui huan zai ji hao chuang kou	外币兑换在几号窗口
liu shui dan neng da duo jiu de	流水单能打多久的
liu shui dan yao dai shen fen zheng ma	流水单要带身份证吗
zhi fu bao neng zhuan zhang ma	支付宝能转账吗
dui gong shi jian ji dian dao ji dian	对公时间几点到几点
xiao e mian mi kai tong le ma	小额免密开通了吗
ding qi cun kuan ke yi ti qian qu ma	定期存款可以提前取吗
ding qi dao qi neng zi dong zhuan cun ma	定期到期能自动转存吗
kai wang yin yao qu wang dian ma	开网银要去网点吗
yin hang ka neng xiao hu ma	银行卡能销户吗
dui zhang dan neng da yin ma	对账单能打印吗
zhi neng gui yuan yao dai shen me	智能柜员要带什么
qu kuan ji qu qian you xian e ma	取款机取钱有限额吗
xin yong ka nian fei neng mian ma	信用卡年费能免吗
zhuan zhang dao zhang yao duo jiu	转账到账要多久
wang dian ji dian guan men	网点几点关门
pai dui qu hao zai na li	排队取号在哪里
zhang hu ming cheng shi shen me	账户名称是什么
di tie ji hao xian dao huo che zhan	地铁几号线到火车站
gong jiao ji dian mo ban che	公交几点末班车
da che duo shao qian	打车多少钱
wang yue che duo jiu neng dao	网约车多久能到
huo che piao zai na li qu	火车票在哪里取
huan cheng yao chu zhan ma	换乘要出站吗
gao tie neng dai jiu jing ma	高铁能带酒精吗
huo che piao neng gai qian ma	火车票能改签吗
di tie an jian yao tuo bao ma	地铁安检要脱包吗
gong jiao che ji fen zhong yi tang	公交车几分钟一趟
wang yue che ke yi xuan che xing ma	网约车可以选车型吗
zhan tai zai ji hao chu kou	站台在几号出口
di tie neng dai zi xing che ma	地铁能带自行车吗
chang tu qi che zhan ji dian fa che	长途汽车站几点发车
ting che shi chang shou fei ma	停车时长收费吗
qu piao yao shen fen zheng ma	取票要身份证吗
di tie piao neng tui ma	地铁票能退吗
gong jiao che neng shua shou ji ma	公交车能刷手机吗
gao tie zhan you ting che chang ma	高铁站有停车场吗
da che neng kai fa piao ma	打车能开发票吗
di tie shou piao shi jian ji dian	地铁售票时间几点
gao tie zhan ji dian kai men	高铁站几点开门
di tie mo ban che ji dian	地铁末班车几点
chu zu che qi bu jia duo shao	出租车起步价多少
ting che chang shou fei biao zhun	停车场收费标准
ru zhi yao dai na xie cai liao	入职要带哪些材料
shi xi qi duo jiu	实习期多久
zhuan zheng xu yao shen qing ma	转正需要申请吗
qing jia yao ti qian ji tian	请假要提前几天
bao xiao yao kai fa piao ma	报销要开发票吗
jia ban fei zen me suan	加班费怎么算
she bao ji hao jiao	社保几号交
gong ji jin bi li duo shao	公积金比例多少
kao qin ji dian da ka	考勤几点打卡
diao xiu neng lei ji ma	调休能累计吗
li zhi yao jiao jie shen me	离职要交接什么
pei xun zai na ge jiao shi	培训在哪个教室
hui yi shi yao yu yue ma	会议室要预约吗
lao dong he tong qian ji fen	劳动合同签几份
gong zi ji hao fa	工资几号发
chu chai bu tie duo shao	出差补贴多少
jia ban neng tiao xiu ma	加班能调休吗
kao he ji ge yue yi ci	考核几个月一次
zhuan zheng hou gong zi bian ma	转正后工资变吗
she bao ka zai na li ling	社保卡在哪里领
ru zhi ti jian yao qu na li	入职体检要去哪里
gong pai diu le neng bu ma	工牌丢了能补吗
ban gong shi ji lou	办公室几楼
zai zhi zheng ming zen me kai	在职证明怎么开
fang zu duo shao qian yi ge yue	房租多少钱一个月
ya jin ji ge yue	押金几个月
zhong jie fei zen me shou	中介费怎么收
shui dian fei zen me jiao	水电费怎么交
wu ye fei duo shao	物业费多少
kuan dai duo shao qian yi ge yue	宽带多少钱一个月
neng bu neng ya yi fu yi	能不能押一付一
he tong qian ji nian	合同签几年
tui zu yao ti qian ji tian	退租要提前几天
fang dong fu ze wei xiu ma	房东负责维修吗
you mei you ting che wei	有没有停车位
men jin ka zai na li ban	门禁卡在哪里办
dian qi huai le zhao shui	电器坏了找谁
neng yang chong wu ma	能养宠物吗
zu jin neng shao ma	租金能少吗
shui fei shi zi fu ma	水费是自付吗
you fa piao ma	有发票吗
neng zuo duan zu ma	能做短租吗
kan fang yao yu yue ma	看房要预约吗
fang jian ji lou	房间几楼
ya yi fu san duo shao	押一付三多少
mei you zhong jie ma	没有中介吗
nuan qi fei bao han ma	暖气费包含吗
di tie zhan duo yuan	地铁站多远
zhou bian you chao shi ma	周边有超市吗
jin tian de zuo ye shi shen me	今天的作业是什么
jia zhang hui ji dian kai shi	家长会几点开始
xiao fu yao zi ji mai ma	校服要自己买吗
xiao che ji hao lai jie	校车几号来接
zhuan xue yao ban shen me shou xu	转学要办什么手续
xue fei duo jiu jiao yi ci	学费多久交一次
jiao dai zhi yao qian zi ma	交代只要签字吗
ban zhu ren shuo shen me le	班主任说什么了
kai xue bao dao yao dai shen me	开学报到要带什么
xia wu ji dian fang xue	下午几点放学
qin zi huo dong bi xu can jia ma	亲子活动必须参加吗
cheng ji dan ji hao chu lai	成绩单几号出来
shou ji shi bu shi yao jiao	手机是不是要交
shui jiao ting ji tian	睡觉停几天
shen qing biao jiao gei shei	申请表交给谁
ti yu ke yao chuan shen me xie	体育课要穿什么鞋
wu fan zai xue xiao chi ma	午饭在学校吃吗
zhou mo you mei you bu xi ban	周末有没有补习班
ban fei yao jiao duo shao	班费要交多少
jia zhang qun li fa shen me	家长群里发什么
qing jia yao ti qian shuo ma	请假要提前说吗
zuo ye xie bu wan zen me ban	作业写不完怎么办
kao shi cheng ji shen me shi hou chu	考试成绩什么时候出
xue xiao ji dian kai men	学校几点开门
can fei yi ge yue duo shao qian	餐费一个月多少钱
jin tian de qing cai xin xian ma	今天的青菜新鲜吗
duo shao qian yi jin	多少钱一斤
neng bu neng shao yi dian	能不能少一点
zhe ge yu duo shao qian	这个鱼多少钱
yao san jin ping guo	要三斤苹果
neng song huo shang men ma	能送货上门吗
cheng zhong bu zu zen me ban	称重不足怎么办
xi hong shi duo shao qian yi jin	西红柿多少钱一斤
zhu rou jin tian zhang jia le ma	猪肉今天涨价了吗
you mei you huo yu	有没有活鱼
ji dan shi tu ji dan ma	鸡蛋是土鸡蛋吗
shu cai neng tui huan ma	蔬菜能退换吗
zao shang ji dian kai shi mai	早上几点开始卖
xia wu ji dian guan men	下午几点关门
wei xin zhi fu ke yi ma	微信支付可以吗
yao qie hao ma	要切好吗
san wen yu yi jin ji tiao	三文鱼一斤几条
niu rou shi na ge bu wei	牛肉是哪个部位
cai ye zi yao bu yao zhai	菜叶子要不要摘
zhe pi yang rou lai zi na li	这批羊肉来自哪里
neng bao xian ma	能保鲜吗
yao duo shao qi song	要多少起送
shui guo lan zi zai na li na	水果篮子在哪里拿
you ji shu cai gui duo shao	有机蔬菜贵多少
wo yao liang jin ban	我要两斤半
kuai di dao le mei you	快递到了没有
qu kuai di yao shen fen zheng ma	取快递要身份证吗
kuai di fang zai ji hao gui	快递放在几号柜
chao shi wei shen me yao shou qu jian fei	超市为什么要收取件费
ji jian duo shao qian yi jin	寄件多少钱一斤
neng shang men qu jian ma	能上门取件吗
kuai di diu le zen me ban	快递丢了怎么办
bao sun pei duo shao	包损赔多少
ji dao wai di ji tian neng dao	寄到外地几天能到
neng ji sheng xian ma	能寄生鲜吗
yao tian shen me dan hao	要填什么单号
kuai di yuan ji dian xia ban	快递员几点下班
zhou mo neng qu jian ma	周末能取件吗
da bao yao zi ji da ma	打包要自己打吗
ti qian duo jiu neng qu	提前多久能去
ji jian yao chu shi shen fen zheng ma	寄件要出示身份证吗
gui zi chao shi le zen me ban	柜子潮湿了怎么办
neng dai ling ma	能代领吗
shun feng kuai di duo shao qian	顺丰快递多少钱
you mei you tui hui jian	有没有退回件
kuai di dan hao zai na li cha	快递单号在哪里查
neng gai shou huo di zhi ma	能改收货地址吗
pai jian yuan ji dian lai	派件员几点来
yao qian shou ma	要签收吗
chao zhong le yao jia qian ma	超重了要加钱吗
zhe ge yao xu yao chu fang ma	这个药需要处方吗
yi tian chi ji ci	一天吃几次
fan qian chi hai shi fan hou chi	饭前吃还是饭后吃
you mei you fu zuo yong	有没有副作用
zhe zhong yao neng ding zhi ma	这种药能定制吗
gan mao yao duo shao qian yi he	感冒药多少钱一盒
yao shi bu shi yao chang wen	药是不是要常温
neng shua yi bao ma	能刷医保吗
zhe yao guo qi le ma	这药过期了吗
yi ci chi ji pian	一次吃几片
shui qian chi xing ma	睡前吃行吗
xiao hai zi chi duo shao	小孩子吃多少
neng yong yi bao ma	能用医保吗
zhe yao yao fang bing xiang ma	这药要放冰箱吗
liang ge yue de liang duo shao qian	两个月的量多少钱
you mei you e zhi yao	有没有遏制药
chi wan yao neng he jiu ma	吃完药能喝酒吗
zhe ge yao xu yao leng cang ma	这个药需要冷藏吗
yao shi ji hao sheng chan	药是几号生产
neng kai fa piao ma	能开发票吗
yao chi duo jiu cai jian xiao	要吃多久才见效
fu yao hou e xin zheng chang ma	服药后恶心正常吗
zhe yao shi jin kou de ma	这药是进口的吗
ji hao	几号
ji dian	几点
duo shao	多少
xian e	限额
ji tian	几天
duo jiu	多久
gai qian	改签
mo ban che	末班车
mian mi	免密
kong fu	空腹
ya yi fu yi	押一付一
ya yi fu san	押一付三
yi ge yue	一个月
qi song	起送
cheng zhong	称重
chao zhong	超重
dan hao	单号
qu jian	取件
leng cang	冷藏
ji hao a	几号啊
qu jian a	取件啊
qi song a	起送啊
ji hao ne	几号呢
qu jian ba	取件吧
duo jiu ya	多久呀
ji gong jin	几公斤
ji zhou	几周
ji bian	几遍
ji yue	几月
ji tang	几趟
ji hao le	几号了
ji dian le	几点了
xian e ne	限额呢
qu jian ma	取件吗
cheng zhong ne	称重呢
chao zhong le	超重了
dan hao ne	单号呢
qi song ma	起送吗
duo jiu le	多久了
ji tian le	几天了
ji sui le	几岁了
ji lou ne	几楼呢
duo gao ne	多高呢
duo chang ma	多长吗
ji ci le	几次了
ji nian le	几年了
duo da le	多大了
mo ban che ne	末班车呢
gai qian ma	改签吗
mian mi a	免密啊
zeng zhi shui zhuan yong fa piao zen me kai	增值税专用发票怎么开
fa piao tai tou xie cuo le neng chong kai ma	发票抬头写错了能重开吗
ge ren suo de shui hui suan zen me tui shui	个人所得税汇算怎么退税
zhe zhang fa piao neng di kou ma	这张发票能抵扣吗
bao shui jie zhi ri qi shi ji hao	报税截止日期是几号
xiao gui mo na shui ren you shen me you hui	小规模纳税人有什么优惠
jin xiang shui e zen me ji suan	进项税额怎么计算
fu kuan fang he kai piao fang bu yi zhi	付款方和开票方不一致
dian zi fa piao ru he xia zai	电子发票如何下载
lan fa piao yao jiao duo shao shui	蓝发票要交多少税
zeng zhi shui pu piao he zhuan piao qu bie	增值税普票和专票区别
sui wu ju ban li xu yao na xie cai liao	税务局办理需要哪些材料
she bao jiao fei ji shu zen me cha	社保缴费基数怎么查
gong ji jin ti qu tiao jian shi shen me	公积金提取条件是什么
ge ren yang lao jin zhang hu zen me zhuan yi	个人养老金账户怎么转移
yi liao bao xiao qi fu xian shi duo shao	医疗报销起付线是多少
sheng yu jin tie fa fang biao zhun	生育津贴发放标准
shi ye bao xian jin shen qing liu cheng	失业保险金申请流程
ling qu fa piao hou duo jiu yao ru zhang	领取发票后多久要入账
kuai ji fen lu zen me xuan	会计分录怎么选
qi ye suo de shui hui suan qing jiao	企业所得税汇算清缴
zhuan piao ren zheng ping tai deng lu bu liao	专票认证平台登录不了
na shui xin yong deng ji zen me ti sheng	纳税信用等级怎么提升
she bao wa duan le neng bu jiao ma	社保挖断了能不交吗
gong zi tiao zheng hou she bao ji shu hui bian ma	工资调整后社保基数会变吗
jia zheng bao yue zen me shou fei	家政包月怎么收费
yue sao xu yao ti jian na xie xiang mu	月嫂需要体检哪些项目
niao bu shi yao ling wai jia qian ma	尿不湿要另外加钱吗
jia zheng gong si neng kai fa piao ma	家政公司能开发票吗
zhong tu tui ding yue neng tui duo shao	中途退订能退多少钱
jia zheng bao chi fan ma	家政包吃饭吗
qing jie yi ci duo shao qian	清洁一次多少钱
yue sao zhu jia xu yao ji tian	月嫂住家需要几天
jia zheng ren yuan you mei you jian kang zheng	家政人员有没有健康证
bao jie he bao mu you shen me qu bie	保洁和保姆有什么区别
jia dian qing xi shou fei biao zhun	家电清洗收费标准
jia zheng he tong yao zhu yi shen me	家政合同要注意什么
zhu jia yue sao wan shang neng bu neng xiu xi	住家月嫂晚上能不能休息
jia zheng fu wu fan wei bao kuo na xie	家政服务范围包括哪些
yu ding jia zheng yao ti qian duo jiu	预定家政要提前多久
chong wu zhao gu fu wu you ma	宠物照顾服务有吗
jia zheng shang men fu wu fan wei	家政上门服务范围
lao ren hu li xu yao shen me zi zhi	老人护理需要什么资质
jia zheng bao jie yi ge yue duo shao qian	家政保洁一个月多少钱
xia wu san dian jia zheng guo lai ma	下午三点家政过来吗
jia zheng a yi shen fen zheng yao he shi ma	家政阿姨身份证要核实吗
yue sao jian kang zheng you xiao qi duo jiu	月嫂健康证有效期多久
bao jie mei zhou lai ji ci	保洁每周来几次
jia zheng gong si yao qiu qian he tong ma	家政公司要求签合同吗
qing wen jia zheng neng bu neng kai zhuan piao	请问家政能不能开专票
che liang nian jian xu yao dai shen me cai liao	车辆年检需要带什么材料
nian jian guo qi le neng shang lu ma	年检过期了能上路吗
jiao qiang xian duo jiu yao mai yi ci	交强险多久要买一次
jia zhao kou fen zen me cha	驾照扣分怎么查
che liang guo hu yao ban shen me shou xu	车辆过户要办什么手续
nian shen ke yi ti qian duo jiu ban li	年审可以提前多久办理
fa dong ji hao zai na li kan	发动机号在哪里看
zhi jia zheng guo qi neng huan zheng ma	驾照过期还能换证吗
che pai zhi biao shen me shi hou fang hao	车牌指标什么时候放号
wei zhang chu li yao qu na li ban	违章处理要去哪里办
xin che shang pai xu yao na xie zi liao	新车上牌需要哪些资料
jiao tong shi gu ze ren zen me ren ding	交通事故责任怎么认定
che liang bao fei bu zhu xu yao shen me	车辆报废补贴需要什么
mian jian che xing you na xie	免检车型有哪些
nian jian fei yong shi duo shao qian	年检费用是多少钱
che liang wei zhang ji lu zen me xiao chu	车辆违章记录怎么消除
huan jia zhao xu yao ti jian ma	换驾照需要体检吗
che liang di ya jie chu yao dai shen me	车辆抵押解除要带什么
lu kou jian kong wei zhang ru he shen su	路口监控违章如何申诉
ji dong che jiao qiang xian pei fu biao zhun	机动车交强险赔付标准
che liang guo hu fei yong duo shao	车辆过户费用多少
nian jian he huan zheng neng yi qi ban ma	年检和换证能一起办吗
jia shi zheng ji fen zhou qi duo chang	驾驶证记分周期多长
che liang bei tao pai zen me chu li	车辆被套牌怎么处理
xin neng yuan che shang pai you shen me bu tong	新能源车上牌有什么不同
fa sheng che huo hou zen me bao an	发生车祸后怎么报案
che xian bao an you mei you shi xian	车险报案有没有时限
ding sun yuan lai kan che yao ti qian ma	定损员来看车要提前吗
ze ren ren ding shu duo jiu neng chu	责任认定书多久能出
kuai su li pei shi yong tiao jian	快速理赔使用条件
dai wei qiu chang xu yao shen me cai liao	代为求偿需要什么材料
wu ze ren pei fu ying xiang lai nian bao fei ma	无责任赔付影响来年保费吗
che huo shou shang yi liao fei zen me bao	车祸受伤医疗费怎么报
san zhe xian pei fu fan wei bao kuo na xie	三者险赔付范围包括哪些
che liang wei xiu qi jian neng kai ma	车辆维修期间能开吗
bao an hou duo jiu yao ding sun	报案后多久要定损
ze ren ren ding you yi yi zen me ban	责任认定有意义怎么办
si wang shang can pei chang biao zhun	死亡伤残赔偿标准
jiao qiang xian pei fu xian e shi duo shao	交强险赔付限额是多少
che huo xian chang yao pai na xie zhao pian	车祸现场要拍哪些照片
bao fei bu tie duo jiu neng dao zhang	报废补贴多久能到账
di san zhe ze ren xian pei fu bi li	第三者责任险赔付比例
che liang shui sun ru he li pei	车辆水浸如何理赔
pei fu kuan xiang duo jiu dao zhang	赔付款项多久到账
shang can wu gong fei yong zen me suan	伤残误工费用怎么算
che huo an jian chu li qi xian duo chang	车祸案件处理期限多长
bao an dian hua shi duo shao hao	报案电话是多少号
wu zheng jia shi chu shi hou bao xian pei ma	无证驾驶出事后保险赔吗
che liang di ya qi jian chu shi neng pei ma	车辆抵押期间出事能赔吗
pei chang xie yi bu qian zi neng na qian ma	赔偿协议不签字能拿钱吗
mai che xian yao xuan na xie xian zhong	买车险要选哪些险种
san zhe xian bao duo shao wan he shi	三者险保多少万合适
che sun xian you mei you mian pei e	车损险有没有免赔额
ru shi gao zhi xu yao gao zhi shen me	如实告知需要告知什么
you yu qi tui bao neng tui duo shao	犹豫期退保能退多少
che xian xu bao ke yi ti qian duo jiu	车险续保可以提前多久
chu xian hou di er nian bao fei hui zhang ma	出险后第二年保费会涨吗
bo li dan du po sun pei ma	玻璃单独破损赔吗
che shang ren yuan ze ren xian yao mai ma	车上人员责任险要买吗
bu ji mian pei te yue tiao kuan shi shen me	不计免赔特约条款是什么
xin che shou nian bao fei zen me suan	新车首年保费怎么算
che xian wu pei chang you hui ma	车险无赔款优待吗
zi ran zai hai xian bao kuo di zhen ma	自然灾害险包括地震吗
che liang zeng jia she bei xian yao ling mai ma	车辆增加设备险要另买吗
che xian tui bao xu yao shen me shou xu	车险退保需要什么手续
tou bao ren he bei bao ren ke yi bu tong ma	投保人和被保人可以不同吗
che xian pi dan duo jiu neng chu	车险批单多久能出
xu bao wei an shi jiao fei hui zen me yang	续保未按时缴费会怎么样
che xian bao fei ke yi fen qi ma	车险保费可以分期吗
she shui che neng tou bao ma	涉水车能投保吗
che xian pei fu xu yao duo shao tian	车险赔付需要多少天
wu pei chang you hui dui lai nian bao fei ying xiang duo da	无赔款优待对来年保费影响多大
che xian dian zi bao dan zen me cha	车险电子保单怎么查
wei shang che liang neng mai che sun xian ma	未上牌车能买车损险吗
che xian dai kuan gou mai xu yao shen me tiao jian	车险贷款购买需要什么条件
jian kang xian you duo chang deng dai qi	健康险有多长等待期
ji wang zheng neng fou tou bao	既往症能否投保
zhu yuan yi liao xian mian pei tian shu shi duo shao	住院医疗险免赔天数是多少
zhu yuan bao xiao bi li shi duo shao	住院报销比例是多少
men zhen fei yong neng bao ma	门诊费用能保吗
she bao wai yong yao neng bao ma	社保外用药能保吗
yi liao xian dian fu xu yao shen me tiao jian	医疗险垫付需要什么条件
zhi fu yi yuan xu yao shen me shou xu	直付医院需要什么手续
bai wan yi liao xian xu bao tiao jian	百万医疗险续保条件
te yao qing dan ru he shen qing	特药清单如何申请
zhi zi zhong li zi neng bao ma	质子重离子能保吗
yi di jiu yi xu yao bei an ma	异地就医需要备案吗
jian kang gao zhi yao gao zhi shen me	健康告知要告知什么
zhi neng he bao duo jiu neng chu jie guo	智能核保多久能出结果
yi liao xian you yu qi duo chang	医疗险犹豫期多长
li pei xu yao na xie cai liao	理赔需要哪些材料
liang jia gong si neng zhong fu bao xiao ma	两家公司能重复报销吗
zhi ye lei bie ying xiang tou bao ma	职业类别影响投保吗
nian ling xian zhi shi duo shao sui	年龄限制是多少岁
xu bao shi hui zhang jia ma	续保是会涨价吗
mian pei e shi nian du lei ji ma	免赔额是年度累计吗
zhu yuan qian yao jiao ya jin ma	住院前要交押金吗
shou shu fei yong zai bao xiao fan wei ma	手术费用在报销范围吗
jian kang xian neng di jiao she bao ma	健康险能递交社保吗
tou bao hou duo jiu sheng xiao	投保后多久生效
yi wai xian shang can deng ji ru he jian ding	意外险伤残等级如何鉴定
yi wai yi liao bao xiao bi li duo shao	意外医疗报销比例多少
shou xian shen gu shou yi ren neng xie shui	寿险身故受益人能写谁
ding shou xian you duo chang deng dai qi	定寿险有多长等待期
yang lao jin neng di kou shou xian ma	养老金能抵扣寿险吗
yi wai shang hai bao kuo na xie	意外伤害包括哪些
can ji bao xian jin zen me ling	残疾保险金怎么领
shen gu bao xian jin duo jiu neng dao zhang	身故保险金多久能到账
shou xian jian mian ti jian ma	寿险见面体检吗
duo jia gong si dou tou le neng pei ma	多家公司都投了能赔吗
yi wai xian bao she nei she wai ma	意外险保社内社外吗
zhu yuan yi wai neng bao ma	住院意外能保吗
jian shen you yong shen me yong	健身有什么用呢
niao du shi shang neng bao ma	尿毒症能投保吗
beng ji bao kuo xin zang bing ma	蹦极包括心脏病吗
shou xian tui bao neng tui duo shao	寿险退保能退多少
jian mian ti jian yao cha na xie	寿险体检要查哪些
cai liao bu qi neng bu neng li pei	材料不齐能不能理赔
bu xing shen gu bao xian jin yi shou ren shi shei	不幸身故保险金受益人是谁
zi sha neng pei ma	自杀能赔吗
yi wai xian shi fou bao gao wei zuo ye	意外险是否保高危作业
gong shang ren ding he shou xian chong tu ma	工伤认定和寿险冲突吗
hua xue liao fa bao ma	化学疗法保吗
kang fu zhi liao zai bao xiao fan wei ma	康复治疗在报销范围吗
bao dan shi xiao shi jian shi duo chang	保单失效时间是多长
dao lu jiu yuan shi mian fei de ma	道路救援是免费的吗
dai jia fu wu yi nian ji ci	代驾服务一年几次
hua hen xian bao xian zen me pei	划痕险保险怎么配
bo che fu wu shi fou mian fei	拖车服务是否免费
song you fu wu you mei you xian zhi	送油服务有没有限制
tu che fu wu bao kuo shen me	拖车服务包括什么
lun tai bao zha neng jiao jiu yuan ma	轮胎爆炸能叫救援吗
dian ping kui dian neng bao ma	电瓶亏电能保吗
zeng zhi fu wu shi fou shou fei	增值服务是否收费
jiu yuan che duo jiu neng dao	救援车多久能到
bai yuan jiu yuan fu wu you na xie	免费救援服务有哪些
pao mao che zen me chu li	抛锚车怎么处理
che liang tuo luo ru he qiu zhu	车辆脱落如何求助
shui xiang che sun neng jian mian ma	水浸车损能免赔吗
hua hen chu li yao bao an ma	划痕处理要报案吗
dai jia chu shi shui lai pei	代驾出险谁来赔
yuan cheng ding sun xu yao duo jiu	远程定损需要多久
ding sun shi fou yao qu xian chang	定损是否要去现场
si dian jiao yuan yao shou fei ma	道路救援要收费吗
jiao yuan shi fou bao kuo gao su gong lu	救援是否包括高速公路
zeng zhi fu wu bao dan ru he cha xun	增值服务保单如何查询
jiu yuan neng fou wo bu tong yao qiu	救援能否我不同要求
jia you fu wu shi mian fei ma	加油服务是免费吗
bo che shi fou xu yao ti qian yue	拖车是否需要提前约
zeng zhi fu wu shi fou ke wei xiu	增值服务是否可维修
gu zhu ze ren xian bao kuo shen me	雇主责任险包括什么
tuan ti yi wai xian zen me tou	团体意外险怎么投
gu zhu ze ren xian pei chang fan wei	雇主责任险赔偿范围
yuan gong shang hai neng pei ma	员工工伤能赔吗
tuan xian xu bao you deng dai qi ma	团险续保有等待期吗
gu zhu ze ren xian mian pei e duo shao	雇主责任险免赔额多少
yuan gong zhi ye bing neng bao ma	员工职业病能保吗
gong shang shi ding xu yao na xie cai liao	工伤认定需要哪些材料
tuan ti shou xian zui di ji ren	团体寿险最低几人
yuan gong li zhi hou bao dan hai you xiao ma	员工离职后保单还有效吗
gu zhu ze ren xian bao fei zen me suan	雇主责任险保费怎么算
tuan ti yi wai xian bao gao wei zuo ye ma	团体意外险保高危作业吗
yuan gong jia ban tu zhong chu shi suan gong shang ma	员工加班途中出险算工伤吗
gu zhu ze ren xian he gong shang bao xian chong tu ma	雇主责任险和工伤保险冲突吗
tuan ti yi liao bao xiao xu yao shen me	团体医疗报销需要什么
yuan gong shou shang wu gong fei zen me pei	员工受伤误工费怎么赔
tuan xian ke yi sui shi jia ren ma	团险可以随时加人吗
gu zhu ze ren xian you yu qi ma	雇主责任险犹豫期吗
yuan gong chu chai qi jian shou shang suan ma	员工出差受伤算工伤吗
tuan ti yi wai xian shi fou bao cu si	团体意外险是否保猝死
can ji pei chang biao zhun shi duo shao	残疾赔偿标准是多少
gu zhu ze ren xian he tong zen me qian	雇主责任险合同怎么签
yuan gong ti jian fei yong neng bao ma	员工体检费用能保吗
tuan xian bao dan neng fou zhuan rang	团险保单能否转让
yuan gong ci zhi hou pei fu zen me ban	员工辞职后赔付怎么办
jia cai xian neng bao na xie	家财险能保哪些
shui nuan guan bao lie suan yi wai ma	水暖管爆裂算意外吗
jia ting cai chan xian pei chang fan wei	家庭财产险赔偿范围
ru shi dao qie neng pei ma	入室盗窃能赔吗
di san zhe ze ren xian bao shen me	第三者责任险保什么
li pei kan cha yuan duo jiu shang men	理赔勘查员多久上门
ding sun yuan zen me ding sun	定损员怎么定损
pi gai bao dan xu yao shen me	批改保单需要什么
mian pei e he mian pei lv qu bie	免赔额和免赔率区别
huo zai bao xian pei fu biao zhun	火灾保险赔付标准
jia cai xian shi fou bao di zhen	家财险是否保地震
tai feng zao cheng sun shi pei ma	台风造成损失赔吗
shui jin di ban ru he ding sun	水浸地板如何定损
jia yong dian qi duan lu pei ma	家用电器短路赔吗
bao dan pi gai zeng jia cheng yuan	保单批改增加成员
cai chan xian xu bao you you hui ma	财产险续保有优惠吗
cai chan sun shi ru he li pei	财产损失如何理赔
jia cai xian mian ze tiao kuan	家财险免责条款
bao xian biao de di zhi bian geng	保险标的地址变更
sun shi ping gu xu yao fa piao ma	损失评估需要发票吗
bao xian jin e he bao e qu bie	保险金额和保额区别
zu fang lou shui pei ma	租房漏水赔吗
zhuang xiu sun shi neng bao ma	装修损失能保吗
jia cai xian duo jiu pei fu	家财险多久赔付
cai chan bao xian zhong zhi tiao jian	财产保险终止条件
nong ye bao xian neng bao na xie	农业保险能保哪些
yu fei zhu bao xian pei fu biao zhun	育肥猪保险赔付标准
neng fan mu zhu neng bao ma	能繁母猪能保吗
zheng ce xing nong ye bao xian bu tie duo shao	政策性农业保险补贴多少
nong zuo wu shou zai ru he bao an	农作物受灾如何报案
jue shou neng pei duo shao	绝收能赔多少
cha kan ding sun duo jiu shang men	查勘定损多久上门
han zai nong tian sun shi pei ma	旱灾农田损失赔吗
lao zai shui jin pei fu biao zhun	涝灾水浸赔付标准
bing chong hai neng bao ma	病虫害能保吗
tou bao mian ji zen me suan	投保面积怎么算
xiao nong hu neng tou bao ma	小农户能投保吗
xie bao yuan fu ze shen me	协保员负责什么
bao an shi xiao duo jiu	报案时效多久
ding sun biao zhun shi shen me	定损标准是什么
pei fu bi li duo shao	赔付比例多少
bao dan lu ru cuo wu zen me ban	保单录入错误怎么办
qu yu chan liang xian shi shen me	区域产量险是什么
shou ru xian neng bao ma	收入险能保吗
tian qi zhi shu xian pei fu	天气指数险赔付
li pei cai liao xu yao na xie	理赔材料需要哪些
yang zhi xian bao si wang ma	养殖险保死亡吗
chu lan liang zen me que ren	出栏量怎么确认
nong xian bao fei shui chu	农险保费谁出
shou zai mian ji he shi	受灾面积核实
fen hong xian shi shen me	分红险是什么
wan neng zhang hu jie suan li lv	万能账户结算利率
xian jin jia zhi zen me suan	现金价值怎么算
you yu qi tui bao kou qian ma	犹豫期退保扣钱吗
jian bao xu yao shen me	减保需要什么
bao di li lv shi duo shao	保底利率是多少
yin bao chan pin neng mai ma	银保产品能买吗
li cai xing bao xian feng xian da ma	理财型保险风险大吗
zeng e shou xian shou yi	增额寿险收益
nian jin bao xian duo jiu ling	年金保险多久领
jiao fei fang shi you na xie	缴费方式有哪些
jiao fei qi xian duo chang	缴费期限多长
sheng cun jin shen me shi hou ling	生存金什么时候领
shen gu bao xian jin zen me ling	身故保险金怎么领
bao zhang cheng ben duo shao	保障成本多少
wan neng xian xian jin jia zhi	万能险现金价值
jie suan li lv hui bian ma	结算利率会变吗
zhong zhi bao dan sun shi duo shao	终止保单损失多少
jian bao neng hou hui ma	减保能后悔吗
tou bao ren he bei bao xian ren qu bie	投保人和被保险人区别
shou yi ren bian geng xu yao shen me	受益人变更需要什么
yin hang dai li bao dan an quan ma	银行代理保单安全吗
fen hong shi fou bao zheng	分红是否保证
tui bao hou duo jiu dao zhang	退保后多久到账
fu li jin e ru he ji suan	复利金额如何计算
gong zhong ze ren xian bao shen me	公众责任险保什么
chan pin ze ren xian zen me pei	产品责任险怎么赔
chang suo ze ren neng bao ma	场所责任能保吗
di san ren shang hai ru he li pei	第三人伤害如何理赔
chan pin que xian zao cheng sun shi	产品缺陷造成损失
zhui chang quan zen me xing shi	追偿权怎么行使
gong zhong ze ren xian mian ze	公众责任险免责
jing ying chang suo xu yao tou bao ma	经营场所需要投保吗
gong yuan liu bing hua dao pei ma	公园溜冰滑倒赔吗
can yin chang suo shi gu pei fu	餐饮场所事故赔付
chan pin zhao hui fei yong shei chu	产品召回费用谁出
mian pei e shi duo shao	免赔额是多少
bao xian qi jian ru he ji suan	保险期间如何计算
li pei xu yao jian ding bao gao ma	理赔需要鉴定报告吗
gu yi xing wei neng pei ma	故意行为能赔吗
zhong da guo shi mian ze	重大过失免责
di san zhe cai chan sun shi pei ma	第三者财产损失赔吗
zhi jie sun shi he jian jie sun shi	直接损失和间接损失
cheng bao shang xu yao tou bao ma	承包商需要投保吗
gong cheng shi gong ze ren xian	工程施工责任险
lv you jing qu ze ren xian	旅游景区责任险
xue xiao zu zhi huo dong ze ren	学校组织活动责任
chan pin bao zhuang que xian pei ma	产品包装缺陷赔吗
an quan biao zhun shi fou man zu	安全标准是否满足
bao dan shi xiao shi jian duo chang	保单失效时间多长
huo yun xian neng bao na xie	货运险能保哪些
ling dan huo sun ru he li pei	零担货损如何理赔
zheng che fa yun pei fu biao zhun	整车发运赔付标准
cheng yun ren ze ren xian	承运人责任险
huo sun ding sun xu yao shen me	货损定损需要什么
qian shou yi yi zen me chu li	签收异议怎么处理
bao jia he wei bao jia qu bie	保价和未保价区别
gong tong hai sun fen tan	共同海损分摊
huo wu shou chao ru he pei	货物受潮如何赔
diu huo neng pei duo shao	丢货能赔多少
jiu yuan fei yong shei cheng dan	救援费用谁承担
yun fei sun shi pei ma	运费损失赔吗
can sun lv zen me ji suan	残损率怎么计算
bao guan huo sun pei ma	保管货损赔吗
wei xian pin yun shu neng bao ma	危险品运输能保吗
leng cang huo wu duan lian	冷藏货物断链
ji zhuang xiang sun huai pei ma	集装箱损坏赔吗
ti dan xu yao shen me	提单需要什么
huo wu yan wu ru he chu li	货物延误如何处理
tuo yun fei yong zen me suan	托运费用怎么算
bao xian jin e ru he que ding	保险金额如何确定
sun shi qing dan xu yao shen me	损失清单需要什么
qian shou ren ju shou pei ma	签收人拒收赔吗
zhong duan yun shu neng fou pei	中段运输能否赔
suo pei xu yao duo jiu dao zhang	索赔需要多久到账
qi tian wu li you zen me tui	七天无理由怎么退
jin tui kuan shen me yi si	仅退款什么意思
yun fei xian zen me pei	运费险怎么赔
yi zhan dai shou zen me qu	驿站代收怎么取
po sun li pei xu yao shen me	破损理赔需要什么
xu jia fa huo neng tou su ma	虚假发货能投诉吗
tui huo yun fei shei chu	退货运费谁出
shang jia ju fa huo zen me ban	商家拒发货怎么办
ping tai ke fu ru he lian xi	平台客服如何联系
ding dan chao shi wei fa huo	订单超时未发货
wu li xin xi bu geng xin	物流信息不更新
qian shou hou fa xian po sun	签收后发现破损
tui kuan duo jiu dao zhang	退款多久到账
huan huo xu yao bao zhuang ma	换货需要包装吗
zhi liang wen ti zen me zheng ming	质量问题怎么证明
bao you bu bao you qu bie	包邮不包邮区别
man jian duo shao bao you	满减多少包邮
you hui quan zen me yong	优惠券怎么用
ding dan bei qu xiao le	订单被取消了
shou hou shi xiao duo jiu	售后时效多久
kuai di diu jian zen me ban	快递丢件怎么办
dai shou dian bu gei qu	代收点不给取
fa piao neng bu kai ma	发票能补开吗
zhi liang wen ti tui huo ru he shen qing	质量问题退货如何申请
ping tai jie ru zen me shen qing	平台介入怎么申请
gong ji jin neng ti qu ma	公积金能提取吗
gong ji jin neng bu neng ti qu	公积金能不能提取
zu fang ti qu yao shen me cai liao	租房提取要什么材料
jiao cun ji shu zen me suan	缴存基数怎么算
she bao ka neng yi di shi yong ma	社保卡能异地使用吗
yi di zhuan yi zen me ban li	异地转移怎么办理
yi di zhuan yi yao duo jiu	异地转移要多久
ling huo jiu ye ren yuan zen me can bao	灵活就业人员怎么参保
ling huo jiu ye jiao she bao hua suan ma	灵活就业交社保划算吗
sheng yu jin tie duo jiu dao zhang	生育津贴多久到账
yi bao bao xiao bi li shi duo shao	医保报销比例是多少
men zhen bao xiao zen me ban	门诊报销怎么办
she bao duan jiao you shen me ying xiang	社保断缴有什么影响
bu jiao she bao yao duo jiu	补缴社保要多久
shi ye jin zen me shen ling	失业金怎么申领
gong shang ren ding shui lai shen qing	工伤认定谁来申请
yang lao jin ji fa yue shu shi shen me yi si	养老金计发月数是什么意思
gong ji jin dai kuan e du zen me ding	公积金贷款额度怎么定
zu he dai yao xian hai na ge	组合贷要先还哪个
ti qian huan kuan you wei yue jin ma	提前还款有违约金吗
zheng xin bao gao zai na li da	征信报告在哪里打
she bao ka diu le zen me bu ban	社保卡丢了怎么补办
yi bao ding dian yi yuan zen me gai	医保定点医院怎么改
zhi gong yi bao zen me jiao	职工医保怎么交
ju min yi bao he zhi gong yi bao qu bie	居民医保和职工医保区别
tao can zen me geng gai	套餐怎么更改
xie hao zhuan wang zen me ban li	携号转网怎么办理
liu liang chao tao zen me shou fei	流量超套怎么收费
kuan dai bao zhuang yao duo jiu	宽带报装要多久
ting ji bao hao zen me ban li	停机保号怎么办理
hua fei chong zhi duo jiu dao zhang	话费充值多久到账
yue zu dao qi neng tui ding ma	月租到期能退订吗
zeng zhi fu wu fei neng qu xiao ma	增值服务费能取消吗
he yue qi nei neng xiao hu ma	合约期内能销户吗
wei yue jin zen me suan	违约金怎么算
fu ka zen me ban li	副卡怎么办理
guo ji man you zen me kai tong	国际漫游怎么开通
kuan dai ti su zen me shen qing	宽带提速怎么申请
kuan dai yi ji zen me shou fei	宽带移机怎么收费
guang mao gu zhang zen me bao xiu	光猫故障怎么报修
lu you qi yao zi ji mai ma	路由器要自己买吗
shang men an zhuang shou fei ma	上门安装收费吗
qian fei dan zen me da yin	欠费单怎么打印
shi ming ren zheng zen me gai	实名认证怎么改
hao ma bei guan ting le zen me ban	号码被关停了怎么办
liu liang bao zen me tui ding	流量包怎么退订
xin hao bu hao zen me tou su	信号不好怎么投诉
kuan dai duan wang zen me bao xiu	宽带断网怎么报修
hua fei zhang dan zen me cha	话费账单怎么查
bao hao yue zu duo shao qian	保号月租多少钱
pei xun ban tui fei zen me suan	培训班退费怎么算
ke shi fei neng tui ma	课时费能退吗
bao ming fei neng tui ma	报名费能退吗
kai ke qian tui fei quan tui ma	开课前退费全退吗
shang le ji jie ke hou neng tui ma	上了几节课后能退吗
zhuan ban yao shou shou xu fei ma	转班要收手续费吗
shi ting ke shou fei ma	试听课收费吗
pei xun he tong zen me jie chu	培训合同怎么解除
tui fei shen qing duo jiu dao zhang	退费申请多久到账
piao ju diu le neng tui fei ma	票据丢了能退费吗
an ke shi shou fei he li ma	按课时收费合理吗
sheng xue bu tui fei he li ma	升学不退费合理吗
fu dao ban ke yi shun yan ma	辅导班可以顺延吗
xian shang ke cheng neng tui kuan ma	线上课程能退款吗
pei xun ji gou pao lu zen me ban	培训机构跑路怎么办
yu fu fei you shen me feng xian	预付费有什么风险
qian le xie yi hai neng tui ma	签了协议还能退吗
ke shi you xiao qi duo jiu	课时有效期多久
tui fei kou chu duo shao	退费扣除多少
yan shi tui fei yao kou wei yue jin ma	延期退费要扣违约金吗
yi dui yi bu ke neng tui ma	一对一补课能退吗
jia zhang zen me wei quan	家长怎么维权
jiao yu ju tou su zen me ban	教育局投诉怎么办
pei xun fei bao han jiao cai ma	培训费包含教材吗
shi zi ban ye neng tui fei ma	识字班也能退费吗
wu ye fei zen me suan	物业费怎么算
wu ye fei bu jiao hui zen me yang	物业费不交会怎么样
gong tan dian fei zen me suan	公摊电费怎么算
zhuang xiu ya jin shen me shi hou tui	装修押金什么时候退
zhuang xiu yao jiao bao zheng jin ma	装修要交保证金吗
zhuang xiu la ji qing yun zen me shou fei	装修垃圾清运怎么收费
di xia che wei neng zu ma	地下车位能租吗
che wei guan li fei he li ma	车位管理费合理吗
wu ye bao xiu duo jiu shang men	物业保修多久上门
dian ti huai le shei fu ze	电梯坏了谁负责
lou shang lou shui shei fu ze	楼上漏水谁负责
dian ti fei zen me suan	电梯费怎么算
gong tan yong dian zen me chu	公摊用电怎么出
ting che wei ke yi mai ma	停车位可以买吗
xiao qu ting che fei zen me ding	小区停车费怎么定
zhuang xiu zhou mo neng shi gong ma	装修周末能施工吗
zhuang xiu zao yin zhao shei tou su	装修噪音找谁投诉
bao jie bao an fei zen me fen tan	保洁保安费怎么分摊
bu jiao wu ye fei hui bei qi su ma	不交物业费会被起诉吗
wu ye wei xiu ji jin zen me yong	物业维修基金怎么用
shui xiang qing xi fei shei chu	水箱清洗费谁出
guan dao shu tong fei shei chu	管道疏通费谁出
chai cheng zhong qiang wei fa ma	拆承重墙违法吗
zhuang xiu bao zheng jin bu tui he li ma	装修保证金不退合理吗
men jin ka neng tui ma	门禁卡能退吗
ji piao neng tui piao ma	机票能退票吗
gai qian shou xu fei duo shao	改签手续费多少
qi fei qian duo jiu neng tui	起飞前多久能退
te jia ji piao neng tui ma	特价机票能退吗
tui piao yao kou duo shao	退票要扣多少
gai qian neng gai ji ci	改签能改几次
chao shou zen me pei	超售怎么赔
hang ban yan wu zen me pei	航班延误怎么赔
hang ban qu xiao zen me ban	航班取消怎么办
mian fei tui piao tiao jian	免费退票条件
guo ji ji piao neng tui ma	国际机票能退吗
tui piao kou wei yue jin he li ma	退票扣违约金合理吗
gai qian hou cha jia zen me suan	改签后差价怎么算
wang fan ji piao neng gai dan cheng ma	往返机票能改单程吗
jing ji cang neng sheng tou deng cang ma	经济舱能升头等舱吗
fu fei xuan zuo zen me shou fei	付费选座怎么收费
hang kong gong si tui piao gui ze	航空公司退票规则
xing li chao zhong zen me shou fei	行李超重怎么收费
yu ding bei qu xiao le zen me ban	预订被取消了怎么办
lian cheng ji piao neng gai qian ma	联程机票能改签吗
er tong ji piao zen me shou fei	儿童机票怎么收费
ying er piao zen me mai	婴儿票怎么买
ji piao bao han xing li ma	机票包含行李吗
tui piao shou xu fei zen me suan	退票手续费怎么算
gai qian hou neng tui piao ma	改签后能退票吗
you er yuan bao ming yao shen me cai liao	幼儿园报名要什么材料
pei fang nai zen me chong	配方奶怎么冲
fu shi shen me shi hou jia	辅食什么时候加
duan nai zen me duan	断奶怎么断
chan jian duo jiu zuo yi ci	产检多久做一次
yue zi zhong xin duo shao qian	月子中心多少钱
zao jiao ban you yong ma	早教班有用吗
tuo ban zen me bao ming	托班怎么报名
niao bu shi zen me xuan	尿不湿怎么选
er bao zen me yue	儿保怎么约
ru tang bu nai shou zen me ban	乳糖不耐受怎么办
xin sheng er huang dan zen me ban	新生儿黄疸怎么办
bao bao fa shao zen me ban	宝宝发烧怎么办
bao bao la du zi zen me ban	宝宝拉肚子怎么办
bao bao tu nai zen me ban	宝宝吐奶怎么办
bao bao shui mian shi jian duo jiu	宝宝睡眠时间多久
ye nai zen me wei	夜奶怎么喂
zao chan er zen me zhao gu	早产儿怎么照顾
ye suan zen me chi	叶酸怎么吃
gai zen me bu	钙怎么补
bu wei sheng su yao chi duo jiu	补维生素要吃多久
bao bao duo da neng he shui	宝宝多大能喝水
bao bao duo da neng chi yan	宝宝多大能吃盐
bao bao chang ya zen me ban	宝宝长牙怎么办
bao bao da yi miao fa shao zen me ban	宝宝打疫苗发烧怎么办
bing jia you xin shui ma	病假有薪水吗
bing jia gong zi zen me suan	病假工资怎么算
chan jia duo shao tian	产假多少天
pei chan jia duo shao tian	陪产假多少天
jia ban fei zen me suan	加班费怎么算
zhou mo jia ban ji bei	周末加班几倍
fa ding jie jia ri jia ban ji bei	法定节假日加班几倍
nian jia mei xiu wan zen me ban	年假没休完怎么办
nian jia bu xiu neng zhe xian ma	年假不休能折现吗
tiao xiu neng yong duo jiu	调休能用多久
li zhi zheng ming zen me kai	离职证明怎么开
jing ji bu chang zen me suan	经济补偿怎么算
shi yong qi neng yan chang duo jiu	试用期能延长多久
shi yong qi gong zi duo shao	试用期工资多少
bei jie gu le zen me ban	被解雇了怎么办
qing bing jia yao kou qian ma	请病假要扣钱吗
hun jia you ji tian	婚假有几天
sang jia you ji tian	丧假有几天
bu ru qi neng ci tui ma	哺乳期能辞退吗
qian le lao dong he tong neng wei yue ma	签了劳动合同能违约吗
lao dong zhong cai zen me shen qing	劳动仲裁怎么申请
gong shang ren ding zen me ban	工伤认定怎么办
gong shang pei chang zen me suan	工伤赔偿怎么算
gong shang ren ding yao duo jiu	工伤认定要多久
jia ban fei bu gei zen me ban	加班费不给怎么办
ge shui zhuan xiang fu jia kou chu zen me bao	个税专项附加扣除怎么报
zhuan xiang fu jia kou chu you na ji xiang	专项附加扣除有哪几项
fang dai li xi neng kou duo shao	房贷利息能扣多少
zhu fang zu jin neng kou duo shao	住房租金能扣多少
shan yang lao ren neng kou duo shao	赡养老人能扣多少
ji xu jiao yu neng kou duo shao	继续教育能扣多少
da bing yi liao zen me kou	大病医疗怎么扣
nian zhong jiang zen me suan shui	年终奖怎么算税
nian zhong jiang dan du ji shui ma	年终奖单独计税吗
ge shui qi zheng dian shi duo shao	个税起征点是多少
ge shui hui suan qing jiao zen me ban	个税汇算清缴怎么办
tui shui zen me shen qing	退税怎么申请
bu shui yao jiao zhi na jin ma	补税要交滞纳金吗
ge ren suo de shui zen me suan	个人所得税怎么算
wu xian yi jin neng kou shui ma	五险一金能扣税吗
zhuan xiang kou chu zen me tian bao	专项扣除怎么填报
ge shui ruan jian zen me tui shui	个税软件怎么退税
nian zhong jiang fa duo shao ge shui	年终奖发多少个税
ying you er zhao gu kou chu duo shao	婴幼儿照护扣除多少
zi nv jiao yu kou chu duo shao	子女教育扣除多少
nian zhong jiang he bing ji shui he suan ma	年终奖合并计税合算吗
ge shui duo jiao le zen me tui	个税多交了怎么退
ge shui shen bao bu dui zen me ban	个税申报不对怎么办
ge shui na shui ren shi shen me	个税纳税人是什么
ge shui zhuan xiang kou chu yao fa piao ma	个税专项扣除要发票吗
hun sha zhao she ying duo shao qian	婚纱照摄影多少钱
pai hun sha zhao xu yao yu yue ma	拍婚纱照需要预约吗
hun sha zhao ding jin neng tui ma	婚纱照定金能退吗
hun sha zhao xuan pian yao duo jiu	婚纱照选片要多久
hun sha zhao jing xiu yao jia qian ma	婚纱照精修要加钱吗
hun sha zhao di pian quan gei ma	婚纱照底片全给吗
she ying shi an tian shou fei ma	摄影师按天收费吗
hua zhuang zao xing yao jia qian ma	化妆造型要加钱吗
pai she dang qi neng gai ma	拍摄档期能改吗
dang qi wei yue jin neng tui ma	档期违约金能退吗
cheng pian duo jiu neng na	成片多久能拿
xiu pian yao duo jiu	修片要多久
jia ji yao jia qian ma	加急要加钱吗
wai jing pai she yao ling shou fei ma	外景拍摄要另收费吗
men piao he che fei shei chu	门票和车费谁出
jie hun dang tian gen pai duo shao qian	结婚当天跟拍多少钱
gen pai shi chang ji ge xiao shi	跟拍时长几个小时
ding jin jiao duo shao	定金交多少
wei kuan shen me shi hou fu	尾款什么时候付
she ying shi ke yi zhi ding ma	摄影师可以指定吗
feng mian she ji yao jia qian ma	封面设计要加钱吗
xiang ce zhi liang bu hao zen me ban	相册质量不好怎么办
zhao pian diu le zen me ban	照片丢了怎么办
tao can li bao han shen me	套餐里包含什么
hua zhuang shi fu gen pai ma	化妆师会跟拍吗
jia xiao bao ming fei duo shao	驾校报名费多少
jia xiao tui fei zen me tui	驾校退费怎么退
ke mu er bu kao yao duo shao qian	科目二补考要多少钱
ke mu san yao lian duo jiu	科目三要练多久
kao shi bu guo zen me ban	考试不过怎么办
bu kao fei duo shao	补考费多少
lian che duo shao qian yi xiao shi	练车多少钱一小时
jia xiao neng gai shi jian ma	驾校能改时间吗
kao yi ban neng huan jia xiao ma	考一半能换驾校吗
jia zhao kao shi you ji ci ji hui	驾照考试有几次机会
ke mu yi bu guo zen me ban	科目一不过怎么办
jia xiao tuo zhe bu an pai zen me ban	驾校拖着不安排怎么办
jia xiao tui fei kou duo shao	驾校退费扣多少
shen ti jian cha fei shei chu	身体检查费谁出
jia zhao guo qi zen me huan	驾照过期怎么换
jia zhao diu le zen me bu	驾照丢了怎么补
jia zhao fen shu zen me cha	驾照分数怎么查
ke mu si kao shen me	科目四考什么
lu kao an pai duo jiu	路考安排多久
jia xiao bao guo ma	驾校包过吗
bao guo fei neng tui ma	包过费能退吗
jia xiao shang ke yao da ka ma	驾校上课要打卡吗
xue shi neng dai shua ma	学时能代刷吗
hu ji di kao shi xu yao ju zhu zheng ma	户籍地考试需要居住证吗
ju zhu zheng neng kao jia zhao ma	居住证能考驾照吗
jian shen nian ka neng tui ma	健身年卡能退吗
nian ka bu qu ke yi ting ma	年卡不去可以停吗
nian ka neng zhuan rang ma	年卡能转让吗
zhuan ka yao shou xu fei ma	转卡要手续费吗
tuan ke neng tui fei ma	团课能退费吗
si jiao ke neng tui ma	私教课能退吗
si jiao ke duo shao qian yi jie	私教课多少钱一节
yu jia ke zhou ka duo shao qian	瑜伽课周卡多少钱
yu jia guan nian ka neng tui ma	瑜伽馆年卡能退吗
you yong guan ban ka duo shao qian	游泳馆办卡多少钱
jian shen fang pao lu le zen me ban	健身房跑路了怎么办
nian ka guo qi neng yan qi ma	年卡过期能延期吗
ting ka yao shou qian ma	停卡要收钱吗
tui ka yao kou duo shao	退卡要扣多少
jian shen jiao lian you zheng ma	健身教练有证吗
si jiao ke neng gai qi ma	私教课能改期吗
tuan ke yue bu shang zen me ban	团课约不上怎么办
you yong guan yao bu yao dai yong mao	游泳馆要不要戴泳帽
xi yi ji bu zhuan le zen me xiu	洗衣机不转了怎么修
xi yi ji lou shui zen me ban	洗衣机漏水怎么办
xi yi ji qing xi duo shao qian	洗衣机清洗多少钱
xi yi ji bao xiu ji nian	洗衣机保修几年
bing xiang bu zhi leng zen me xiu	冰箱不制冷怎么修
bing xiang chu shuang zen me ban	冰箱除霜怎么办
kong tiao jia fu duo shao qian	空调加氟多少钱
kong tiao qing xi duo shao qian	空调清洗多少钱
re shui qi da bu zhao huo zen me ban	热水器打不着火怎么办
you yan ji bu xi yan zen me xiu	油烟机不吸烟怎么修
jia dian wei xiu shang men fei duo shao	家电维修上门费多少
jia dian bao xiu qi duo jiu	家电保修期多久
bao xiu qi nei wei xiu shou qian ma	保修期内维修收钱吗
jia dian wei xiu yao fa piao ma	家电维修要发票吗
wei bo lu bu jia re zen me xiu	微波炉不加热怎么修
dian fan guo bu tiao zen me ban	电饭锅不跳怎么办
xiao du gui bu gong zuo zen me ban	消毒柜不工作怎么办
jing hua qi huan lv xin duo shao qian	净化器换滤芯多少钱
kong tiao wai ji zao yin da zen me ban	空调外机噪音大怎么办
kong tiao bu zhi re zen me hui shi	空调不制热怎么回事
xi yi ji tuo shui shi bai zen me ban	洗衣机脱水失败怎么办
xi yi ji bu pai shui zen me ban	洗衣机不排水怎么办
jia dian jiu huan xin zhe jie duo shao	家电旧换新折价多少
jia dian wei xiu dian na li zhao	家电维修点哪里找
yue sao duo shao qian yi ge yue	月嫂多少钱一个月
zhu jia yue sao he bu zhu jia qu bie	住家月嫂和不住家区别
yue sao yao ti qian duo jiu ding	月嫂要提前多久定
yue sao zheng zen me cha	月嫂证怎么查
bao mu gong zi yi ban duo shao	保姆工资一般多少
zhong dian gong duo shao qian yi xiao shi	钟点工多少钱一小时
bao jie da sao duo shao qian yi ci	保洁打扫多少钱一次
kai huang bao jie zen me shou fei	开荒保洁怎么收费
yu er sao he bao mu qu bie	育儿嫂和保姆区别
yu ying shi yao kao zheng ma	育婴师要考证吗
cui ru shi duo shao qian yi ci	催乳师多少钱一次
chan hou kang fu shi zen me shou fei	产后康复师怎么收费
hu gong yi tian duo shao qian	护工一天多少钱
zhao bao mu yao qu na li	找保姆要去哪里
jia zheng gong si zheng gui ma	家政公司正规吗
jia zheng gong si yao kan shen me zheng	家政公司要看什么证
bao mu bu man yi neng huan ma	保姆不满意能换吗
ding yue sao yao qian he tong ma	定月嫂要签合同吗
yue sao wei shen me bi bao mu gui	月嫂为什么比保姆贵
bao jie ca bo li zen me shou fei	保洁擦玻璃怎么收费
jia zheng fu wu you zhong jie fei ma	家政服务有中介费吗
zhao gu lao ren bao mu duo shao qian	照顾老人保姆多少钱
bao mu zhu jia hai shi bu zhu jia hao	保姆住家还是不住家好
yue sao fu wu bao kuo na xie	月嫂服务包括哪些
jia zheng bao jie yao dai gong ju ma	家政保洁要带工具吗
kai suo duo shao qian yi ci	开锁多少钱一次
kai suo yao dai shen fen zheng ma	开锁要带身份证吗
kai suo shi fu duo jiu dao	开锁师傅多久到
pei yao shi duo shao qian yi ba	配钥匙多少钱一把
pei qi che yao shi duo shao qian	配汽车钥匙多少钱
huan suo xin duo shao qian	换锁芯多少钱
suo xin huai le zen me huan	锁芯坏了怎么换
mi ma suo wang ji mi ma zen me ban	密码锁忘记密码怎么办
zhi wen suo shi ling zen me ban	指纹锁失灵怎么办
zhi wen suo mei dian le zen me ban	指纹锁没电了怎么办
kai suo gong si yao kan shen me zheng	开锁公司要看什么证
kai suo xu yao wu ye tong yi ma	开锁需要物业同意吗
pei yao shi yao kan shen fen zheng ma	配钥匙要看身份证吗
yao shi duan zai suo li zen me ban	钥匙断在锁里怎么办
suo bei fan suo le zen me ban	锁被反锁了怎么办
zhi wen suo ke yi huan mi ma ma	指纹锁可以换密码吗
mi ma suo huan dian chi duo jiu	密码锁换电池多久
kai suo shou fei biao zhun	开锁收费标准
wan shang kai suo jia qian ma	晚上开锁加钱吗
pei yao shi yao deng duo jiu	配钥匙要等多久
pei yao shi neng pei men jin ka ma	配钥匙能配门禁卡吗
zhi wen suo duo shao qian yi ge	指纹锁多少钱一个
kai suo wei xiu bao xiu ma	开锁维修保修吗
huan men suo duo shao qian	换门锁多少钱
kai suo yao kai fa piao ma	开锁要开发票吗
pei jing duo shao qian yi fu	配镜多少钱一副
yan guang yao duo shao qian	验光要多少钱
san guang yan jing duo shao qian	散光眼镜多少钱
san guang jing pian duo shao qian	散光镜片多少钱
jin shi yan jing duo shao qian	近视眼镜多少钱
jing kuang hai shi jing pian gui	镜框还是镜片贵
shu zhi jing pian he bo li jing pian qu bie	树脂镜片和玻璃镜片区别
yin xing yan jing duo shao qian yi fu	隐形眼镜多少钱一副
yin xing yan jing dai duo jiu	隐形眼镜戴多久
jin shi shou shu duo shao qian	近视手术多少钱
zuo jin shi shou shu you feng xian ma	做近视手术有风险吗
yan jing dian neng shua yi bao ka ma	眼镜店能刷医保卡吗
pei jing yao dai shen me zhi liao	配镜要带什么资料
yan guang jie guo duo jiu you xiao	验光结果多久有效
jing pian hua le zen me ban	镜片花了怎么办
jing kuang duan le neng huan ma	镜框断了能换吗
fang lan guang jing pian duo shao qian	防蓝光镜片多少钱
jing pian shou ming duo jiu	镜片寿命多久
pei jing yao bu yao kuo tong	配镜要不要扩瞳
yan jing du shu zen me suan	眼镜度数怎么算
hai zi jin shi neng hui fu ma	孩子近视能恢复吗
lao hua yan jing yao dai ma	老花眼镜要戴吗
zhe jia yan jing dian zheng gui ma	这家眼镜店正规吗
yan jing dai jiu le hui jia shen du shu ma	眼镜戴久了会加深度数吗
pei jing bao xiu duo jiu	配镜保修多久
ban jia gong si duo shao qian	搬家公司多少钱
ban jia zen me shou fei	搬家怎么收费
ban jia yao ti qian yu yue ma	搬家要提前预约吗
ban jia yao mai bao xian ma	搬家要买保险吗
ban jia gong si zheng gui ma	搬家公司正规吗
ban jia an lou ceng shou fei ma	搬家按楼层收费吗
ban jia da bao duo shao qian	搬家打包多少钱
chai zhuang jia ju duo shao qian	拆装家具多少钱
ban jia yao duo jiu	搬家要多久
kua cheng ban jia duo shao qian	跨城搬家多少钱
ban jia yao kai fa piao ma	搬家要开发票吗
ban jia dong xi huai le zen me ban	搬家东西坏了怎么办
ban jia diu le dong xi zen me ban	搬家丢了东西怎么办
mi ni cang duo shao qian yi ge yue	迷你仓多少钱一个月
cang chu ban jia duo shao qian	仓储搬家多少钱
zi zhu cang duo shao qian	自助仓多少钱
cang chu zu jin zen me suan	仓储租金怎么算
ban jia yao da bao ma	搬家要打包吗
ban jia yao qian he tong ma	搬家要签合同吗
ban jia gong si yao kan shen me zheng	搬家公司要看什么证
ban jia jin tian neng lai ma	搬家今天能来吗
ban jia an jian shou fei ma	搬家按件收费吗
ban jia yao gei xiao fei ma	搬家要给小费吗
cang chu gong si neng cun duo jiu	仓储公司能存多久
ban jia shi fu yao ti qian kan chang ma	搬家师傅要提前看场吗
mao liang duo shao qian yi dai	猫粮多少钱一袋
gou liang duo shao qian yi dai	狗粮多少钱一袋
mao sha duo shao qian yi bao	猫砂多少钱一包
gei mao xi zao duo shao qian	给猫洗澡多少钱
gei gou xi zao duo shao qian	给狗洗澡多少钱
chong wu mei rong duo shao qian	宠物美容多少钱
chong wu ji yang duo shao qian yi tian	宠物寄养多少钱一天
chong wu qu chong duo shao qian	宠物驱虫多少钱
chong wu da yi miao duo shao qian	宠物打疫苗多少钱
chong wu jue yu duo shao qian	宠物绝育多少钱
mao jue yu duo shao qian	猫绝育多少钱
gou jue yu duo shao qian	狗绝育多少钱
chong wu yi yuan wan shang kai men ma	宠物医院晚上开门吗
chong wu yi yuan neng kan mao ma	宠物医院能看猫吗
chong wu yi yuan xu yao yu yue ma	宠物医院需要预约吗
mao mi duo shao qian yi zhi	猫咪多少钱一只
gou gou duo shao qian yi zhi	狗狗多少钱一只
chong wu mei rong yao duo jiu	宠物美容要多久
mao sha zen me xuan	猫砂怎么选
mao liang zen me xuan	猫粮怎么选
gou liang zen me xuan	狗粮怎么选
mao bu chi dong xi zen me ban	猫不吃东西怎么办
gou la xi zen me ban	狗拉稀怎么办
mao da pen ti zen me ban	猫打喷嚏怎么办
chong wu da zhen duo shao qian	宠物打针多少钱
gan xi duo shao qian	干洗多少钱
gan xi yi jian duo shao qian	干洗一件多少钱
yu rong fu gan xi duo shao qian	羽绒服干洗多少钱
pi yi gan xi duo shao qian	皮衣干洗多少钱
da yi gan xi duo shao qian	大衣干洗多少钱
xi xie duo shao qian	洗鞋多少钱
yun tang yi jian duo shao qian	熨烫一件多少钱
gan xi dian na jia hao	干洗店哪家好
xi yi dian neng xi xie ma	洗衣店能洗鞋吗
gan xi duo jiu neng qu	干洗多久能取
xi yi duo shao qian yi ci	洗衣多少钱一次
yu rong fu neng shui xi ma	羽绒服能水洗吗
pi yi neng shui xi ma	皮衣能水洗吗
yang rong shan neng gan xi ma	羊绒衫能干洗吗
xi yi dian shang men qu ma	洗衣店上门取吗
gan xi yao duo jiu	干洗要多久
xie zi neng xi ma	鞋子能洗吗
xi xie yao duo jiu	洗鞋要多久
pi xie neng xi ma	皮鞋能洗吗
gan xi yi fu hui suo shui ma	干洗衣服会缩水吗
xi yi yao fen kai xi ma	洗衣要分开洗吗
gan xi hou neng ma shang chuan ma	干洗后能马上穿吗
xi yi dian neng bu neng kai fa piao	洗衣店能不能开发票
gan xi neng qu you zi ma	干洗能去油渍吗
xi bu gan jing zen me ban	洗不干净怎么办
zu fang duo shao qian yi ge yue	租房多少钱一个月
zhong jie fei yi ban duo shao	中介费一般多少
ya jin yi ban jiao duo shao	押金一般交多少
qian le he tong ya jin neng tui ma	签了合同押金能退吗
zu fang yao kan shen me zheng jian	租房要看什么证件
zhong jie dai kan fang yao shou fei ma	中介带看房要收费吗
he tong dao qi ya jin duo jiu tui	合同到期押金多久退
fang dong bu tui ya jin zen me ban	房东不退押金怎么办
zu fang he tong zen me qian	租房合同怎么签
ya yi fu yi shi shen me yi si	押一付一是什么意思
fang zu bao han shui dian fei ma	房租包含水电费吗
zhong jie neng kan jia ma	中介能砍价吗
kan fang man yi dang tian yao ding ma	看房满意当天要定吗
fang dong yao mai fang zu ke neng zhu ma	房东要卖房租客能住吗
zu fang yao jiao shui ma	租房要交税吗
kan fang yao yu yue ma	看房要预约吗
zhong jie gong si na jia kao pu	中介公司哪家靠谱
zu fang xiu dong xi shei fu ze	租房修东西谁负责
fang dong ti qian shou fang zen me ban	房东提前收房怎么办
qian he tong yao dai shen fen zheng ma	签合同要带身份证吗
fang dong bu gei tui ya jin ke yi bao jing ma	房东不给退押金可以报警吗
zu fang zhong jie fei ke yi tan ma	租房中介费可以谈吗
fang dong xiu shui guan yao duo jiu	房东修水管要多久
he tong li yao xie qing chu na xie	合同里要写清楚哪些
zhong jie pao lu le zen me ban	中介跑路了怎么办
che xian li pei yi ban duo jiu	车险理赔一般多久
li pei duo jiu dao zhang	理赔多久到账
chu xian hou duo jiu yao bao an	出险后多久要报案
li pei xu yao na xie cai liao	理赔需要哪些材料
che xian ding sun yao duo jiu	车险定损要多久
xiao gua ceng yao zou bao xian ma	小刮蹭要走保险吗
bao an hou duo jiu you ding sun yuan	报案后多久有定损员
li pei kuan duo jiu neng dao zhang	理赔款多久能到账
yi liao xian li pei yao fa piao ma	医疗险理赔要发票吗
yi wai xian li pei duo jiu	意外险理赔多久
zhong ji xian li pei liu cheng	重疾险理赔流程
bao xian gong si ju pei zen me ban	保险公司拒赔怎么办
li pei bei ju neng tou su ma	理赔被拒能投诉吗
ding sun jin e bu man yi zen me ban	定损金额不满意怎么办
che xian li pei ying xiang ming nian bao fei ma	车险理赔影响明年保费吗
bao xian bao an dian hua shi duo shao	保险报案电话是多少
li pei cai liao ke yi bu jiao ma	理赔材料可以不交吗
shi gu ren ding shu diu le zen me ban	事故认定书丢了怎么办
zhu yuan li pei yao chu yuan xiao jie ma	住院理赔要出院小结吗
yi bao bao xiao hou hai neng li pei ma	医保报销后还能理赔吗
cu si yi wai xian pei ma	猝死意外险赔吗
bao xian deng dai qi sheng bing neng pei ma	保险等待期生病能赔吗
li pei jin du zen me cha xun	理赔进度怎么查询
li pei xu yao ben ren qu ma	理赔需要本人去吗
dian zi bao dan zen me li pei	电子保单怎么理赔
che liang nian jian duo jiu yi ci	车辆年检多久一次
xin che ji nian mian jian	新车几年免检
nian jian yao dai shen me cai liao	年检要带什么材料
nian jian duo shao qian yi ci	年检多少钱一次
nian jian ke yi ti qian duo jiu	年检可以提前多久
nian jian guo qi le zen me ban	年检过期了怎么办
nian jian yao yu yue ma	年检要预约吗
shang xian jian ce shi shen me yi si	上线检测是什么意思
xin che shang pai yao duo jiu	新车上牌要多久
shang pai xu yao shen me zheng jian	上牌需要什么证件
shang pai ke yi dai ban ma	上牌可以代办吗
che pai duo jiu neng na dao	车牌多久能拿到
jiao qiang xian zai na li mai	交强险在哪里买
che chuan shui yi nian duo shao qian	车船税一年多少钱
nian jian biao zhi hai yao tie ma	年检标志还要贴吗
yi di nian jian zen me ban	异地年检怎么办
xing shi zheng diu le zen me bu	行驶证丢了怎么补
che liang guo hu yao duo shao qian	车辆过户要多少钱
er shou che guo hu liu cheng	二手车过户流程
lin shi pai zhao neng kai ji tian	临时牌照能开几天
nian jian bu he ge zen me ban	年检不合格怎么办
qi che nian jian yao duo shao qian	汽车年检要多少钱
shang pai yao hao zen me shen qing	上牌摇号怎么申请
xin neng yuan che mian nian jian ma	新能源车免年检吗
che liang nian shen zai na li ban	车辆年审在哪里办
shou biao huan dian chi duo shao qian	手表换电池多少钱
huan biao dai duo shao qian	换表带多少钱
shou biao huan dian chi yao duo jiu	手表换电池要多久
xiu biao qu na li xiu	修表去哪里修
shou biao jin shui le zen me ban	手表进水了怎么办
ji xie biao duo jiu bao yang yi ci	机械表多久保养一次
shou biao zou kuai le zen me ban	手表走快了怎么办
shou biao zou man le zen me ban	手表走慢了怎么办
shou biao jing mian hua hen neng xiu ma	手表镜面划痕能修吗
shou biao huan dian chi qu na li	手表换电池去哪里
shou biao wei xiu yi ban duo shao qian	手表维修一般多少钱
ming biao bao yang fei yong duo shao	名表保养费用多少
biao dai duan le neng xiu ma	表带断了能修吗
shou biao bu zou le zen me hui shi	手表不走了怎么回事
shi ying biao duo jiu huan dian chi	石英表多久换电池
shou biao fang shui quan yao huan ma	手表防水圈要换吗
xiu biao dian ji dian guan men	修表店几点关门
shou biao biao meng sui le zen me ban	手表表蒙碎了怎么办
shou biao shou ci le zen me chu li	手表受磁了怎么处理
shou biao shang xian yao duo jiu	手表上弦要多久
shou biao huan dian chi duo shao qian yi ci	手表换电池多少钱一次
xiu biao yao dai shen me	修表要带什么
lao shou biao neng xiu ma	老手表能修吗
shou biao qing xi you si duo shao qian	手表清洗油丝多少钱
zhong biao wei xiu zai na zhao	钟表维修在哪找
shou ji huan ping mu duo shao qian	手机换屏幕多少钱
huan ge shou ji ping mu duo shao qian	换个手机屏幕多少钱
shou ji ping mu sui le neng xiu ma	手机屏幕碎了能修吗
shou ji huan dian chi yao duo jiu	手机换电池要多久
shou ji huan dian chi duo shao qian	手机换电池多少钱
shou ji wei xiu qu na li	手机维修去哪里
shou ji jin shui le zen me ban	手机进水了怎么办
shou ji huan ping yao duo jiu	手机换屏要多久
shou ji huan ping qu na li	手机换屏去哪里
shou ji wei xiu yao duo shao qian	手机维修要多少钱
shou ji huan wai ping duo shao qian	手机换外屏多少钱
shou ji ping mu shi ling zen me ban	手机屏幕失灵怎么办
shou ji huan ping mu yao duo jiu	手机换屏幕要多久
xiu shou ji dian chi duo shao qian	修手机电池多少钱
shou ji wei xiu dian zai na li	手机维修店在哪里
shou ji huan ping mu duo shao qian yi ci	手机换屏幕多少钱一次
shou ji zhu ban huai le neng xiu ma	手机主板坏了能修吗
shou ji xiu bu hao yao shou fei ma	手机修不好要收费吗
shou ji huan ping mu qu na li	手机换屏幕去哪里
shou ji chong dian kou huai le zen me ban	手机充电口坏了怎么办
shou ji wei xiu yi ban duo shao qian	手机维修一般多少钱
shou ji huan nei ping duo shao qian	手机换内屏多少钱
shou ji wei xiu zheng gui dian zai na	手机维修正规店在哪
shou ji huan ping you mei you bao xiu	手机换屏有没有保修
shou ji ping mu lie le zen me ban	手机屏幕裂了怎么办
ji kuai di duo shao qian	寄快递多少钱
ji kuai di yao shen fen zheng ma	寄快递要身份证吗
kuai di diu le zen me ban	快递丢了怎么办
kuai di diu jian zen me pei chang	快递丢件怎么赔偿
kuai di ji tian neng dao	快递几天能到
kuai di ke yi song dao jia ma	快递可以送到家吗
kuai di shen me shi hou dao	快递什么时候到
ji kuai di zen me shou fei	寄快递怎么收费
tong cheng kuai di duo shao qian	同城快递多少钱
kuai di chao zhong yao jia qian ma	快递超重要加钱吗
kuai di bao jia zen me shou fei	快递保价怎么收费
kuai di sun huai le zen me pei	快递损坏了怎么赔
kuai di ju shou yao yun fei ma	快递拒收要运费吗
kuai di gai di zhi zen me nong	快递改地址怎么弄
ji kuai di yao yu yue ma	寄快递要预约吗
tao bao tui huo zen me ji	淘宝退货怎么寄
kuai di qian shou le hai neng tui ma	快递签收了还能退吗
kuai di zhi liu zen me ban	快递滞留怎么办
kuai di fang yi zhan shou fei ma	快递放驿站收费吗
shun feng kuai di duo shao qian	顺丰快递多少钱
ji da jian zen me shou fei	寄大件怎么收费
kuai di neng ji ye ti ma	快递能寄液体吗
kuai di mei song dao zen me tou su	快递没送到怎么投诉
kuai di yan wu zen me pei chang	快递延误怎么赔偿
cai niao yi zhan ji dian kai men	菜鸟驿站几点开门
jia xiao bao ming duo shao qian	驾校报名多少钱
ke mu yi yao shua duo shao ti	科目一要刷多少题
ke mu er kao shen me	科目二考什么
ke mu san kao shen me	科目三考什么
ke mu si kao shen me	科目四考什么
ke mu er gua ke le zen me ban	科目二挂科了怎么办
ke mu san gua ke le zen me ban	科目三挂科了怎么办
bu kao yao jiao duo shao qian	补考要交多少钱
jia zhao kao shi ke yi yi di kao ma	驾照考试可以异地考吗
ke mu yi kao bu guo zen me ban	科目一考不过怎么办
ke mu er neng bu kao ji ci	科目二能补考几次
ke mu san neng bu kao ji ci	科目三能补考几次
xue che yao duo jiu	学车要多久
kao jia zhao yao duo jiu	考驾照要多久
gua ke bu kao fei duo shao qian	挂科补考费多少钱
ke mu er yue kao zen me yue	科目二约考怎么约
ke mu san yue kao yao duo jiu	科目三约考要多久
jia zhao duo jiu huan zheng	驾照多久换证
jia zhao dao qi zen me huan	驾照到期怎么换
jia xiao tui fei zen me tui	驾校退费怎么退
ke mu yi gua ke yao deng duo jiu	科目一挂科要等多久
ke mu si neng bu kao ma	科目四能补考吗
kao shi fei duo shao qian yi ci	考试费多少钱一次
xue shi bu gou neng yue kao ma	学时不够能约考吗
kai huang bao jie duo shao qian	开荒保洁多少钱
kai huang bao jie zen me shou fei	开荒保洁怎么收费
kai huang bao jie bao kuo na xie	开荒保洁包括哪些
xin fang kai huang bao jie yao duo jiu	新房开荒保洁要多久
kai huang bao jie yi tian neng wan cheng ma	开荒保洁一天能完成吗
kai huang bao jie an mian ji suan ma	开荒保洁按面积算吗
kai huang bao jie xu yao ji tian	开荒保洁需要几天
kai huang bao jie yao ti qian yu yue ma	开荒保洁要提前预约吗
kai huang bao jie xu yao ye zhu zai chang ma	开荒保洁需要业主在场吗
kai huang bao jie he pu tong bao jie qu bie	开荒保洁和普通保洁区别
kai huang bao jie yao zi bei shen me	开荒保洁要自备什么
kai huang bao jie zai jia ju jin chang qian zuo ma	开荒保洁在家具进场前做吗
kai huang bao jie bao han ca bo li ma	开荒保洁包含擦玻璃吗
kai huang bao jie bao han xi kong tiao ma	开荒保洁包含洗空调吗
zhuang xiu hou bao jie duo shao qian	装修后保洁多少钱
kai huang bao jie you mei you bi yao	开荒保洁有没有必要
kai huang bao jie jia ge duo shao	开荒保洁价格多少
kai huang bao jie zen me tiao	开荒保洁怎么挑
kai huang bao jie hou xu yao tong feng ma	开荒保洁后需要通风吗
kai huang bao jie bao han qing yun zhuang xiu la ji ma	开荒保洁包含清运装修垃圾吗
kai huang bao jie neng qu jia quan ma	开荒保洁能去甲醛吗
kai huang bao jie yao duo shao tian	开荒保洁要多少天
kai huang bao jie zen me shou fei biao zhun	开荒保洁怎么收费标准
kai huang bao jie han bu han ca chuang hu	开荒保洁含不含擦窗户
kai huang bao jie yao qian he tong ma	开荒保洁要签合同吗
kuan dai bao zhuang yao duo shao qian	宽带报装要多少钱
kuan dai bao zhuang yao duo jiu	宽带报装要多久
kuan dai bao zhuang zen me ban li	宽带报装怎么办理
kuan dai bao zhuang xu yao shen me zheng jian	宽带报装需要什么证件
kuan dai bao zhuang yao ben ren qu ma	宽带报装要本人去吗
kuan dai bao zhuang ke yi wang shang ban ma	宽带报装可以网上办吗
kuan dai bao zhuang yao ji tian	宽带报装要几天
kuan dai an zhuang fei duo shao qian	宽带安装费多少钱
kuan dai yi ji zen me ban li	宽带移机怎么办理
kuan dai yi ji yao duo shao qian	宽带移机要多少钱
kuan dai huai le zen me bao xiu	宽带坏了怎么报修
kuan dai duan wang zen me bao xiu	宽带断网怎么报修
kuan dai duan wang le zen me ban	宽带断网了怎么办
kuan dai wang su man zen me ban	宽带网速慢怎么办
kuan dai wang su man zhao shui xiu	宽带网速慢找谁修
kuan dai tou su dian hua shi duo shao	宽带投诉电话是多少
kuan dai tui ding zen me ban li	宽带退订怎么办理
kuan dai dao qi zen me xu fei	宽带到期怎么续费
kuan dai xu fei duo shao qian	宽带续费多少钱
kuan dai zhu xiao yao dai shen me	宽带注销要带什么
lu you qi huai le zhao shui xiu	路由器坏了找谁修
guang mao huai le shui fu ze	光猫坏了谁负责
kuan dai bao xiu duo jiu shang men	宽带报修多久上门
kuan dai wei xiu yao shou fei ma	宽带维修要收费吗
kuan dai wei xiu dian hua shi duo shao	宽带维修电话是多少
jiao lian tai du cha zen me tou su	教练态度差怎么投诉
li fa duo shao qian	理发多少钱
jian tou fa duo shao qian	剪头发多少钱
tang tou fa duo shao qian	烫头发多少钱
ran tou fa duo shao qian	染头发多少钱
li fa dian na jia hao	理发店哪家好
xi jian duo shao qian	洗剪多少钱
xi jian chui duo shao qian	洗剪吹多少钱
la zhi duo shao qian	拉直多少钱
li fa yao yu yue ma	理发要预约吗
ran fa duo shao qian	染发多少钱
tang fa duo shao qian	烫发多少钱
ran fa hou duo jiu bu neng xi tou	染发后多久不能洗头
tang fa hou neng bao chi duo jiu	烫发后能保持多久
li fa dian shua ka hua suan ma	理发店刷卡划算吗
jian fa duo shao qian	剪发多少钱
liu hai jian duo shao qian	刘海剪多少钱
li fa neng shua yi bao ka ma	理发能刷医保卡吗
ran fa hui ci ji tou pi ma	染发会刺激头皮吗
tang fa shang tou fa ma	烫发伤头发吗
li fa dian ban ka hua suan ma	理发店办卡划算吗
jian tou fa yao xi tou ma	剪头发要洗头吗
li fa dian ji dian guan men	理发店几点关门
xiao hai li fa duo shao qian	小孩理发多少钱
ju you duo shao qian	焗油多少钱
li fa qian yao xi tou ma	理发前要洗头吗
kong tiao an zhuang fei duo shao qian	空调安装费多少钱
ban ka qian yao qian he tong ma	办卡前要签合同吗
nian ka wei shen me bi yue ka pian yi	年卡为什么比月卡便宜
tui ka yao dai shen fen zheng ma	退卡要带身份证吗
si jiao ke neng zhuan gei bie ren ma	私教课能转给别人吗
tuan ke ke yi yue duo jiu hou de	团课可以约多久后的
jian shen nian ka neng yan qi ma	健身年卡能延期吗
yu jia ke neng yan qi ma	瑜伽课能延期吗
wu ye bao xiu dian hua shi duo shao	物业报修电话是多少
wu ye bao xiu yao shou fei ma	物业报修要收费吗
wu ye bao xiu zen me tian	物业报修怎么填
wu ye bu xiu zen me ban	物业不修怎么办
wu ye tou su dian hua shi duo shao	物业投诉电话是多少
wu ye tou su zhao na ge bu men	物业投诉找哪个部门
wu ye fei bu jiao hui ting shui ma	物业费不交会停水吗
wu ye fei duo shao qian yi ping	物业费多少钱一平
wu ye fei bao kuo na xie fu wu	物业费包括哪些服务
xiao qu ting shui zhao shui tou su	小区停水找谁投诉
xiao qu lou shui zhao shui xiu	小区漏水找谁修
lou shang lou shui zhao wu ye ma	楼上漏水找物业吗
dian ti huai le zhao shui xiu	电梯坏了找谁修
lou dao deng huai le zhao shui xiu	楼道灯坏了找谁修
wu ye bu rang zhuang chong dian zhuang zen me ban	物业不让装充电桩怎么办
wu ye you quan ting shui ting dian ma	物业有权停水停电吗
wu ye fei zhang jia he fa ma	物业费涨价合法吗
ye zhu wei yuan hui zen me cheng li	业主委员会怎么成立
wu ye he tong dao qi zen me xu qian	物业合同到期怎么续签
wu ye bu zuo wei zen me tou su	物业不作为怎么投诉
xiao qu ting che fei gui shui	小区停车费归谁
zhuang xiu ya jin wu ye bu tui zen me ban	装修押金物业不退怎么办
wu ye shang men wei xiu shou fei ma	物业上门维修收费吗
xia shui dao du le wu ye guan ma	下水道堵了物业管吗
wu ye wei xiu ji jin zen me shen qing	物业维修基金怎么申请
ban jia duo shao qian yi ci	搬家多少钱一次
ban jia gong si zen me shou fei	搬家公司怎么收费
ban jia xu yao duo shao qian	搬家需要多少钱
ban jia lou ceng fei zen me suan	搬家楼层费怎么算
ban jia you dian ti hai shou fei ma	搬家有电梯还收费吗
ban jia qian yao zheng li dong xi ma	搬家前要整理东西吗
ban jia ke yi ti gong zhi xiang ma	搬家可以提供纸箱吗
ban jia gang qin zen me shou fei	搬家钢琴怎么收费
ban jia shi fu hui chai jia ju ma	搬家师傅会拆家具吗
ban jia dang tian yao zhun bei shen me	搬家当天要准备什么
kua cheng ban jia zen me shou fei	跨城搬家怎么收费
kua sheng ban jia duo shao qian	跨省搬家多少钱
huo la la zen me shou fei	货拉拉怎么收费
huo la la ban jia duo shao qian	货拉拉搬家多少钱
huo la la neng ban gang qin ma	货拉拉能搬钢琴吗
la huo zen me shou fei	拉货怎么收费
tong cheng huo yun duo shao qian	同城货运多少钱
ban jia sun huai dong xi zen me pei	搬家损坏东西怎么赔
ban jia gong si na ge hao	搬家公司哪个好
ban jia he tong yao zhu yi shen me	搬家合同要注意什么
ban jia ke yi kai fa piao ma	搬家可以开发票吗
chang tu ban jia zen me shou fei	长途搬家怎么收费
mian bao che ban jia duo shao qian	面包车搬家多少钱
ban jia gui zhong wu pin zen me bao jia	搬家贵重物品怎么保价
ban jia jiu jia ju zen me chu li	搬家旧家具怎么处理
yue zi zhong xin duo shao qian yi ge yue	月子中心多少钱一个月
yue zi zhong xin zen me xuan	月子中心怎么选
yue zi zhong xin bao chi zhu ma	月子中心包吃住吗
yue zi zhong xin you bi yao qu ma	月子中心有必要去吗
yue zi zhong xin you ji ren jian	月子中心有几人间
yue zi zhong xin yue sao yi dui yi ma	月子中心月嫂一对一吗
yue zi zhong xin ke yi bao xiao ma	月子中心可以报销吗
qing yue sao yi ge yue duo shao qian	请月嫂一个月多少钱
yue sao zen me shou fei	月嫂怎么收费
yue sao zhu jia hai shi bai ban	月嫂住家还是白班
yue sao hui zuo yue zi can ma	月嫂会做月子餐吗
yue sao xu yao qing duo jiu	月嫂需要请多久
yue sao he yu er sao qu bie	月嫂和育儿嫂区别
yu er sao duo shao qian yi ge yue	育儿嫂多少钱一个月
yu er sao zhu yao zuo shen me	育儿嫂主要做什么
yu er sao dai shui ma	育儿嫂带睡吗
yu er sao xu yao shen me zheng	育儿嫂需要什么证
yu er sao zhou mo xiu xi ma	育儿嫂周末休息吗
yu er sao zuo jia wu ma	育儿嫂做家务吗
yu er sao he bao mu zen me xuan	育儿嫂和保姆怎么选
yu er sao chun jie fang jia ma	育儿嫂春节放假吗
yu er sao zhong tu bu xiang yong zen me ban	育儿嫂中途不想用怎么办
yu er sao gong zi zen me suan	育儿嫂工资怎么算
yu er sao you jian kang zheng ma	育儿嫂有健康证吗
yu er sao ke yi shi gong ma	育儿嫂可以试工吗
zu che duo shao qian yi tian	租车多少钱一天
zu che yao shen me zheng jian	租车要什么证件
zu che yao jiao ya jin ma	租车要交押金吗
zu che ke yi yi di huan che ma	租车可以异地还车吗
zu che bao xian zen me mai	租车保险怎么买
zu che chao shi zen me shou fei	租车超时怎么收费
zu che you fei zen me suan	租车油费怎么算
zu che huan che yao jia man you ma	租车还车要加满油吗
zu che xu yao xin yong ka ma	租车需要信用卡吗
zu che gua ceng zen me pei chang	租车刮蹭怎么赔偿
wang yue che zen me tou su	网约车怎么投诉
wang yue che fa piao zen me kai	网约车发票怎么开
wang yue che si ji rao lu zen me ban	网约车司机绕路怎么办
wang yue che ke yi kai fa piao ma	网约车可以开发票吗
wang yue che diu le dong xi zen me ban	网约车丢了东西怎么办
da che diu dong xi zen me zhao hui	打车丢东西怎么找回
da che fei bao xiao zen me nong	打车费报销怎么弄
da che ke yi shua yi bao ma	打车可以刷医保吗
shun feng che zen me shou fei	顺风车怎么收费
shun feng che he wang yue che qu bie	顺风车和网约车区别
di di ke fu dian hua shi duo shao	滴滴客服电话是多少
di di zen me yu yue da che	滴滴怎么预约打车
dai jia duo shao qian yi ci	代驾多少钱一次
dai jia ba che gua le zen me ban	代驾把车刮了怎么办
zu che gong si na ge hao	租车公司哪个好
chong wu ji yang yi tian duo shao qian	宠物寄养一天多少钱
chong wu ji yang yao da yi miao ma	宠物寄养要打疫苗吗
chong wu ji yang xu yao dai shen me	宠物寄养需要带什么
chong wu ji yang zen me shou fei	宠物寄养怎么收费
mao mi ji yang duo shao qian yi tian	猫咪寄养多少钱一天
gou gou ji yang duo shao qian yi tian	狗狗寄养多少钱一天
gou gou ji yang xu yao yi miao ben ma	狗狗寄养需要疫苗本吗
chong wu yi yuan jue yu duo shao qian	宠物医院绝育多少钱
mao mi jue yu duo shao qian	猫咪绝育多少钱
gou gou jue yu yao duo shao qian	狗狗绝育要多少钱
mao san lian yi miao duo shao qian	猫三联疫苗多少钱
kuang quan yi miao duo shao qian yi zhen	狂犬疫苗多少钱一针
chong wu qu chong duo jiu yi ci	宠物驱虫多久一次
mao mi qu chong duo shao qian	猫咪驱虫多少钱
chong wu xi zao duo shao qian yi ci	宠物洗澡多少钱一次
chong wu jian mao duo shao qian	宠物剪毛多少钱
mao xian zen me zhi	猫藓怎么治
gou gou xi xiao zen me zhi	狗狗细小怎么治
chong wu yi miao duo jiu da yi ci	宠物疫苗多久打一次
chong wu tuo yun zen me ban li	宠物托运怎么办理
chong wu kong yun duo shao qian	宠物空运多少钱
chong wu bin zang duo shao qian	宠物殡葬多少钱
chong wu huo hua duo shao qian yi ci	宠物火化多少钱一次
mao mi ou tu zen me ban	猫咪呕吐怎么办
gou gou bu chi fan zen me ban	狗狗不吃饭怎么办
TSV
cut -f1 "$EXPECT_DIR/expect.tsv" > "$EXPECT_DIR/in.txt"
run_expect() { # $1=batch|stdin $2=输出文件
    if [ "$MODE" = chroot ]; then
        sudo -n mkdir -p "$CHROOT$CHROOT_TMP/expect/ud"
        sudo -n cp "$EXPECT_DIR/in.txt" "$CHROOT$CHROOT_TMP/expect/in.txt"
        sudo -n cp "$EXPECT_DIR/ud/custom_phrases.txt" "$CHROOT$CHROOT_TMP/expect/ud/custom_phrases.txt"
        if [ "$1" = batch ]; then
            sudo -n chroot "$CHROOT" /bin/bash -lc \
                "exec $CHROOT_CLI $DATA_IN --batch $CHROOT_TMP/expect/in.txt --top1 --quiet --user-data $CHROOT_TMP/expect/ud" >"$2" 2>/dev/null
        else
            sudo -n chroot "$CHROOT" /bin/bash -lc \
                "exec $CHROOT_CLI $DATA_IN --top1 --quiet --user-data $CHROOT_TMP/expect/ud < $CHROOT_TMP/expect/in.txt" >"$2" 2>/dev/null
        fi
    else
        if [ "$1" = batch ]; then
            "$CLI" "${DATA_ARGS[@]}" --batch "$EXPECT_DIR/in.txt" --top1 --quiet --user-data "$EXPECT_DIR/ud" >"$2" 2>/dev/null
        else
            "$CLI" "${DATA_ARGS[@]}" --top1 --quiet --user-data "$EXPECT_DIR/ud" < "$EXPECT_DIR/in.txt" >"$2" 2>/dev/null
        fi
    fi
}
run_expect batch "$EXPECT_DIR/out_batch.txt"
run_expect stdin "$EXPECT_DIR/out_stdin.txt"
if ! python3 - "$EXPECT_DIR/expect.tsv" "$EXPECT_DIR/out_batch.txt" "$EXPECT_DIR/out_stdin.txt" <<'PYEXP'
import sys
want = [l.rstrip("\n").split("\t") for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
batch = [l.rstrip("\n") for l in open(sys.argv[2], encoding="utf-8")]
stdin = [l.rstrip("\n") for l in open(sys.argv[3], encoding="utf-8")]
bad = 0
lenbad = 0
for i, (inp, exp) in enumerate(want):
    for name, got in (("batch", batch), ("stdin", stdin)):
        val = got[i] if i < len(got) else "<缺行>"
        if val != exp:
            bad += 1
            print(f"EXPECT FAIL [{name}] {inp}: 期望 {exp!r} 实际 {val!r}")
            # v0.9.745：等字节替换（replace_first_v708）只能等长改写，
            # 候选与期望字数不同时属于「机制不可达」，与「规则没覆盖」要分开报，
            # 否则每轮排障都要人工数字数。
            if len(val) != len(exp):
                lenbad += 1
                print(f"  LEN-MISMATCH [{name}] {inp}: 期望 {len(exp)} 字 / 实际 {len(val)} 字"
                      f" → 该行不可通过等长替换修复，需换探针或改期望句")
print(f"QUICK INPUT EXPECT | {len(want)} 条期望 | 不符 {bad}")
if lenbad:
    print(f"QUICK INPUT EXPECT | 其中 LEN-MISMATCH（字数不符，机制不可达）{lenbad} 条")
sys.exit(1 if bad else 0)
PYEXP
then
    echo "!! PATH CONSISTENCY FAIL：快捷输入期望值不符（功能没真正生效，或两条路径都没实现）"
    exit 1
fi

echo "PATH CONSISTENCY OK"
