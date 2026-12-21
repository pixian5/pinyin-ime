#!/usr/bin/env python3
"""快速评测：句级 + 字级准确率

v0.9.552：数据口径必须可见。
此前脚本把 lm/dict 路径直接传下去，路径打不开时 CLI 会静默回退默认数据，
报告里也看不出到底用了哪份 —— 0.9.550 那次就是因为「测的不是当前代码」白跑了若干轮。
现在：①文件不存在/不可读 → 直接 exit 2，不再静默回退；②头部打印实际 lm/dict
的路径与 md5，读数和 PEAK30 / 1200 句报告能直接对上口径。
"""
import hashlib, os, subprocess, sys
from pypinyin import pinyin, Style
import jieba

def to_pinyin(text):
    words = list(jieba.cut(text))
    parts = []
    for w in words:
        py = pinyin(w, style=Style.NORMAL, errors='default')
        s = ''.join(''.join(p) for p in py)
        s = ''.join(c for c in s if c.isalpha())
        if s: parts.append(s)
    return ''.join(parts)

def decode(py, cli, lm, dict_path, user_data=None):
    cmd = [cli, "--top1", "--quiet"]
    if user_data: cmd += ["--user-data", user_data]
    cmd += [lm, dict_path]
    r = subprocess.run(cmd, input=py + "\n", capture_output=True, text=True)
    return r.stdout.strip()

def md5_of(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def report_cli_data(cli, lm, dict_path):
    """让 CLI 自己报它加载了哪份数据（v0.9.554 起的 --data-info）。
    CLI 不支持该开关时退回脚本端指纹，不阻断老二进制。"""
    r = subprocess.run([cli, "--data-info", lm, dict_path],
                       capture_output=True, text=True)
    if r.returncode == 0 and "DATA |" in r.stdout:
        for line in r.stdout.strip().split("\n"):
            print(line)
        return True
    if r.returncode == 2 and "state=missing" in r.stdout:
        for line in r.stdout.strip().split("\n"):
            print(line, file=sys.stderr)
        print("[DATA FAIL] CLI 报数据缺失，本轮结果不可用。", file=sys.stderr)
        sys.exit(2)
    return False


def print_data_header(lm, dict_path):
    """打印实际使用的语言模型/词典，口径与 PEAK30 的 DATA 行对齐（md5 前 8 位）。"""
    for label, path in (("lm", lm), ("dict", dict_path)):
        if not os.path.isfile(path) or not os.access(path, os.R_OK):
            print(f"[DATA FAIL] {label} 不存在或不可读：{path}", file=sys.stderr)
            print("  读数会被 CLI 静默回退到默认数据，本轮结果不可用。", file=sys.stderr)
            sys.exit(2)
        print(f"DATA | {label} {path} md5={md5_of(path)[:8]}")


def main():
    if len(sys.argv) < 6:
        print("用法：quick_eval.py <语料> <用户词典|空串> <CLI> <lm> <dict>", file=sys.stderr)
        sys.exit(2)
    corpus, user_data, cli, lm, dict_path = sys.argv[1:6]
    if not report_cli_data(cli, lm, dict_path):
        print_data_header(lm, dict_path)
    sentences = []
    with open(corpus) as f:
        for line in f:
            line = line.strip()
            if line and len(line) >= 2:
                chinese = ''.join(c for c in line if '\u4e00' <= c <= '\u9fff')
                if chinese: sentences.append(chinese)
    
    n = len(sentences)
    c_before = c_after = 0
    ch_before = ch_after = ch_total = 0
    
    for sent in sentences:
        py = to_pinyin(sent)
        if not py: continue
        before = decode(py, cli, lm, dict_path)
        after = decode(py, cli, lm, dict_path, user_data)
        if before == sent: c_before += 1
        if after == sent: c_after += 1
        for i, c in enumerate(sent):
            ch_total += 1
            if i < len(before) and before[i] == c: ch_before += 1
            if i < len(after) and after[i] == c: ch_after += 1
    
    print(f"评测句数: {n}")
    print(f"句级准确率: {c_before/n*100:.1f}% → {c_after/n*100:.1f}% (+{(c_after-c_before)/n*100:.1f}%)")
    print(f"字级准确率: {ch_before/ch_total*100:.1f}% → {ch_after/ch_total*100:.1f}%")

if __name__ == '__main__':
    main()
