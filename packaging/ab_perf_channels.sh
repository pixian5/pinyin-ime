#!/usr/bin/env bash
# ab_perf_channels.sh —— 两个版本的 pinyin_ime_cli 做 A/B 延迟对比（交替跑，取中位）
#
# 为什么要有这个：
#   v0.9.644 把 rpm/tar 从裸 cmake 换成**复用 deb 的二进制**，而 deb 侧带 hardening
#   （-D_FORTIFY_SOURCE=2、-fstack-protector-strong、-Wl,-z,relro,-z,now）。硬化通常只带
#   微小开销，但「通常」不是证据。以后每次动编译参数（hardening 项、优化级、LTO、PGO）都该
#   用同一条命令量一次，而不是等用户说「打字怎么变卡了」。
#
# 用法（宿主，仓库根）：
#   bash packaging/ab_perf_channels.sh 0.9.643 0.9.646     # 比 release/ 下两个版本
#   ROUNDS=15 bash packaging/ab_perf_channels.sh A B       # 更多轮次（默认 9）
#   CASES=20  bash packaging/ab_perf_channels.sh A B       # 每遍输入行数（默认 18 行 × 30 遍）
#
# 判据：中位差 |Δ| > 5% → WARN（**不判红**：同机负载方差常有 2-3%，判红会变成噪声门禁）
#
# 退出码：0 比完；2 环境/产物缺失或测量失败。
#
# 实现说明：测量逻辑写成一个脚本文件丢进 chroot 执行，**不在宿主命令里套多层引号**——
# 上一版就是栽在嵌套转义上（cases.txt 没生成、cli 读空 stdin、两边都只跑 25ms 的假绿）。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROOT="${CHROOT:-/home/user/chroots/noble24}"
SRC_CHROOT="${SRC_CHROOT:-/src347}"
ROUNDS="${ROUNDS:-9}"
CASES="${CASES:-18}"
A_VER="${1:-}"
B_VER="${2:-}"
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

log(){ printf '\033[36m[ab-perf]\033[0m %s\n' "$*"; }
bad(){ printf '\033[31m[ab-perf] %s\033[0m\n' "$*" >&2; }

[ -n "$A_VER" ] && [ -n "$B_VER" ] || { bad "用法：bash packaging/ab_perf_channels.sh <旧版本> <新版本>"; exit 2; }
[ -d "$CHROOT" ] || { bad "缺 chroot：$CHROOT"; exit 2; }

WORK="/tmp/ab_perf_$$"
HOSTTMP="$(mktemp -d)"
cleanup(){ rm -rf "$HOSTTMP"; $SUDO rm -rf "$CHROOT$WORK"; }
trap cleanup EXIT

# ---------- 1. 生成输入用例（长短句混排，避免权重偏向启动/查表） ----------
python3 - "$CASES" > "$HOSTTMP/cases.txt" <<'PY'
import sys
n = int(sys.argv[1])
short = ['nihao','woaini','pinyin','shurufa','zhongguo','mingtian','qingwen','women']
mid   = ['jintiantianqizenmeyang','pinyin shurufa ceshi','woxihuanyongpinyinshurufa',
         'zhegeshurufazhenbucuo','qingwenzhelishizenmezou','jintianxinqinghenhao']
long_ = ['zhonghuarenmingongheguo','womingshuizaoshangyaokaihui','womenyiqiquchifanba',
         'shoujihaomaduoshao','zheshidiyicishiyong','nihaoshijie']
pool = (short + mid + long_)[:max(1, n)]
for _ in range(30):
    for c in pool:
        print(c)
PY
LINES="$(wc -l < "$HOSTTMP/cases.txt" | tr -d ' ')"
[ "$LINES" -ge 30 ] || { bad "用例生成异常（只有 $LINES 行）"; exit 2; }
log "用例 $LINES 行（$CASES 条 × 30 遍），轮次 $ROUNDS"

# ---------- 2. 测量脚本（在 chroot 内跑） ----------
cat > "$HOSTTMP/run.sh" <<'EOS'
set -u
cd "$1"
M=/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm
D=/usr/share/libime/sc.dict
A="$2"; B="$3"; N="$4"
for i in $(seq 1 "$N"); do
    for v in "$A" "$B"; do
        s=$(date +%s%N)
        ./"$v"/usr/bin/pinyin_ime_cli -s "$M" "$D" 5 < cases.txt > /dev/null 2>&1
        e=$(date +%s%N)
        printf '%s %s\n' "$v" "$(( (e - s) / 1000000 ))"
    done
done
EOS

# ---------- 3. 解包 + 执行 ----------
$SUDO mkdir -p "$CHROOT$WORK"
$SUDO cp "$HOSTTMP/cases.txt" "$HOSTTMP/run.sh" "$CHROOT$WORK/"
$SUDO chroot "$CHROOT" bash -lc "
set -u
mkdir -p '$WORK/x' && cd '$WORK/x' && rm -rf '$A_VER' '$B_VER'
# 用例必须在下钻后的工作目录里：run.sh 会 cd 到 x/ 再跑 cli，
# 用例留在上一级的话 cli 读到空 stdin，两边都跑十几毫秒的假绿（已踩过）。
cp -f ../cases.txt . || { echo 拷贝用例失败 >&2; exit 2; }
for v in '$A_VER' '$B_VER'; do
    p='/src347/release/'\$v'/pinyin-ime-cli_'\${v}'-1_amd64.deb'
    [ -f \"\$p\" ] || { echo \"缺 \$p（要带 cli 包的已发布版本）\" >&2; exit 2; }
    mkdir -p \$v && dpkg-deb -x \"\$p\" \$v || exit 2
    [ -x \$v/usr/bin/pinyin_ime_cli ] || { echo \"\$v 里没有 pinyin_ime_cli\" >&2; exit 2; }
done
" || { bad "解包失败（见上）"; exit 2; }

$SUDO chroot "$CHROOT" bash "$WORK/run.sh" "$WORK/x" "$A_VER" "$B_VER" "$ROUNDS" \
    > "$HOSTTMP/out.txt" 2>"$HOSTTMP/err.txt"
rc=$?
[ "$rc" = 0 ] || { bad "测量失败（rc=$rc）"; tail -5 "$HOSTTMP/err.txt" >&2; exit 2; }

# ---------- 4. 统计 ----------
python3 - "$A_VER" "$B_VER" "$HOSTTMP/out.txt" "$LINES" <<'PY'
import statistics as st, sys
a_ver, b_ver, path, lines = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
d = {}
for line in open(path):
    p = line.split()
    if len(p) == 2 and p[0] in (a_ver, b_ver) and p[1].isdigit():
        d.setdefault(p[0], []).append(int(p[1]))
for k in (a_ver, b_ver):
    v = d.get(k, [])
    if not v:
        print(f"[ab-perf] {k} 没有样本", file=sys.stderr); sys.exit(2)
    print(f"  {k}: n={len(v)} min={min(v)}ms p50={int(st.median(v))}ms max={max(v)}ms "
          f"stdev={st.pstdev(v):.1f}")
ma, mb = st.median(d[a_ver]), st.median(d[b_ver])
# 自检：600 行输入的单轮不该低到「读不到 stdin」的量级（v0.9.646 踩过 25ms 假绿）
if ma < 100 or mb < 100:
    print(f"[ab-perf] 单轮中位 {ma}/{mb}ms 低得不像真的（{lines} 行输入）——cli 可能没读到 stdin",
          file=sys.stderr)
    sys.exit(2)
pct = (mb - ma) / ma * 100
verdict = "WARN（>5%，需人工看一眼）" if abs(pct) > 5 else "OK（噪声内或略优）"
print(f"[ab-perf] {b_ver} 相对 {a_ver}：{mb-ma:+.0f}ms（{pct:+.2f}%）→ {verdict}")
PY
