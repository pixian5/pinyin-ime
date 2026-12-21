#!/usr/bin/env python3
"""scripts/err_profile.py —— 1200 句 holdout 的错误画像（v0.9.556）

用途：把「句级准确率 32%」拆成可执行的类别，回答「剩下的错到底错在哪」。
    正确            首位与 gold 完全一致
    尾一字错        只差最后一个字
    倒数第二字错    只差倒数第二个字
    首字错          只差第一个字
    中间一字错      只差中间某一个字
    尾两字错        只差最后两个字
    两处错          差两处（不都在尾部）
    多处错N字       差 3 个字以上（N 封顶 5）
    长度不符        输出与 gold 字数不同

必须显式给 lm/dict：默认数据与参考数据不是同一份，句级读数能差 10pp 以上
（2026-12-21 实测：宿主 2022 系统数据 20.42%，chroot 2024 参考数据 32.17%）。
不给就直接报错，避免「以为在测产品、其实在测系统旧数据」。

用法：
  python3 scripts/err_profile.py --cli /tmp/pinyin_ime_cli.sh \\
      --lm $CH/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm \\
      --dict $CH/usr/share/libime/sc.dict
  # 额外对比「不传 lm/dict 的默认数据」：
  python3 scripts/err_profile.py --cli ... --lm ... --dict ... --compare-default

退出码：0 正常；2 参数/环境错误。
"""
import argparse
import collections
import os
import subprocess
import sys
import tempfile


def load_holdout(directory):
    rows = []
    for name in ("baike", "news", "recent", "wiki"):
        path = os.path.join(directory, f"{name}.tsv")
        if not os.path.isfile(path):
            print(f"[ERR] 找不到 {path}", file=sys.stderr)
            sys.exit(2)
        with open(path, encoding="utf-8") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 2:
                    rows.append((name, parts[0], parts[1]))
    return rows


def run_cli(cli, rows, lm=None, dict_path=None, user_data=None):
    """批量跑 top1。lm/dict 为 None 时走 CLI 默认数据（用于对照）。"""
    cmd = [cli]
    if lm and dict_path:
        cmd += [lm, dict_path, "5"]
    tmpdir = tempfile.mkdtemp(prefix="errprofile-batch-")
    batch = os.path.join(tmpdir, "input.txt")
    with open(batch, "w", encoding="utf-8") as f:
        f.write("\n".join(r[1] for r in rows) + "\n")
    cmd += ["--batch", batch, "--top1", "--quiet"]
    if user_data:
        cmd += ["--user-data", user_data]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"[ERR] CLI 退出码 {proc.returncode}: {proc.stderr[-400:]}", file=sys.stderr)
        sys.exit(2)
    out = proc.stdout.rstrip("\n").split("\n")
    if len(out) != len(rows):
        print(f"[ERR] CLI 输出 {len(out)} 行，输入 {len(rows)} 行", file=sys.stderr)
        sys.exit(2)
    return out


def classify(gold, got):
    if got == gold:
        return "正确", []
    if len(gold) != len(got):
        return "长度不符", []
    diff = [i for i in range(len(gold)) if gold[i] != got[i]]
    n, last = len(diff), len(gold) - 1
    if n == 1:
        i = diff[0]
        if i == last:
            return "尾一字错", diff
        if i == last - 1:
            return "倒数第二字错", diff
        if i == 0:
            return "首字错", diff
        return "中间一字错", diff
    if n == 2 and diff[-1] == last:
        return "尾两字错", diff
    if n <= 2:
        return "两处错", diff
    return f"多处错{min(n, 5)}字", diff


ORDER = ["尾一字错", "倒数第二字错", "首字错", "中间一字错",
         "尾两字错", "两处错", "多处错3字", "多处错4字", "多处错5字", "长度不符"]


def profile(rows, outs):
    cat = collections.Counter()
    samples = collections.defaultdict(list)
    for (dom, py, gold), got in zip(rows, outs):
        c, _ = classify(gold, got)
        cat[c] += 1
        if c != "正确" and len(samples[c]) < 2:
            samples[c].append((dom, py, gold, got))
    return cat, samples


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True)
    ap.add_argument("--lm", required=True)
    ap.add_argument("--dict", required=True)
    ap.add_argument("--holdout-dir", default="bench/holdout")
    ap.add_argument("--user-data", default=None,
                    help="默认用临时空目录（自学习历史会显著改变读数）")
    ap.add_argument("--compare-default", action="store_true",
                    help="额外跑一次「不传 lm/dict 的默认数据」并对比句级")
    args = ap.parse_args()

    rows = load_holdout(args.holdout_dir)
    tmp_user = args.user_data or tempfile.mkdtemp(prefix="errprofile-user-")

    outs = run_cli(args.cli, rows, args.lm, args.dict, tmp_user)
    cat, samples = profile(rows, outs)
    total = len(rows)
    ok = cat["正确"]
    print(f"数据口径 | lm={args.lm}\n         | dict={args.dict}\n         | user_data={tmp_user}")
    print(f"\n总计 {total} 句，首位正确 {ok} ({ok / total * 100:.2f}%)")
    for c in ORDER:
        v = cat.get(c, 0)
        if v:
            print(f"  {c:14s} {v:4d}  {v / total * 100:5.2f}%")
    others = {k: v for k, v in cat.items() if k not in ORDER and k != "正确"}
    for k, v in sorted(others.items(), key=lambda x: -x[1]):
        print(f"  {k:14s} {v:4d}  {v / total * 100:5.2f}%")

    one_char = sum(cat.get(k, 0) for k in
                   ("尾一字错", "倒数第二字错", "首字错", "中间一字错"))
    print(f"\n只差一个字：{one_char} 句（{one_char / total * 100:.2f}%）"
          f" —— 同音字选择，性价比最高的改进目标")

    for c in ORDER:
        for dom, py, gold, got in samples.get(c, [])[:1]:
            print(f"\n[{c}] {dom} {py}\n  gold={gold}\n  got ={got}")

    if args.compare_default:
        print("\n=== 默认数据对照（不传 lm/dict）===")
        outs2 = run_cli(args.cli, rows, None, None, tmp_user)
        ok2 = sum(1 for (_, _, g), o in zip(rows, outs2) if g == o)
        print(f"默认数据句级 {ok2} ({ok2 / total * 100:.2f}%) | "
              f"指定数据 {ok} ({ok / total * 100:.2f}%) | 差 {ok - ok2:+d} 句")
        print("提示：差值为正说明系统默认数据比指定数据差，产品应关注数据分发。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
