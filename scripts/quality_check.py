#!/usr/bin/env python3
"""quality_check.py —— 在参考数据（chroot 2024 版 libime）下跑 CLI 快照，结果对仓库 HEAD 可复现。

为什么需要（v0.9.387）：
1) 0.9.386 查明 `/tmp/pinyin_ime_cli.sh` 用 ld-linux 起 chroot 二进制时，动态库来自 chroot、
   但 libime 数据文件解析到宿主机（2022-02 版：zh_CN.lm 17MB / sc.dict 2.8MB），
   用它判断「我的改动是不是弄坏了质量」会得到整片假回归。质量评测必须真进 chroot。
2) 这条「真进 chroot」的命令此前只写在交接文档里，没人会在开工时手动敲；更要命的是
   chroot 里的 `$SRC` 副本只在真正编译时同步（`rebuild_gate_cli.sh` 版本一致就早退），
   实测它落后于仓库：用例 57 条 vs 仓库 55 条、lexicon 里还留着已撤销的「会议室」词条。
   于是「参考数据评测」既不顺手、也不可信——评测结论对不上仓库 HEAD。

本脚本把「同步用例/期望/补充词典 → 校验二进制版本与数据指纹 → chroot 内跑 --batch → 逐条比对」
固定成一条命令，并打印机器可读的 QUALITY 行。

用法：
    python3 scripts/quality_check.py                # 同步 + 真 chroot 评测（需要免密 sudo chroot）
    python3 scripts/quality_check.py --no-sync      # 不同步，直接评测 chroot 里现有文件
    python3 scripts/quality_check.py --results OUT  # 只比对已有输出（测试/离线用，不碰 chroot）
    CHROOT=/path SRC=/path python3 scripts/quality_check.py

输出：
    QUALITY SYNC | cases <state> | expected <state> | lexicon <state>
    QUALITY CLI | version <v> | expect <v> | ok|mismatch
    QUALITY | n <N> pass <P> fail <F> | lm <md5> dict <md5> | data reference|mismatch|unknown | state ok|fail

退出码：0 = 全部一致；1 = 有差异；2 = 环境/文件/版本/数据口径不满足（结果不可用）。
"""

from __future__ import annotations

import argparse
import hashlib
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_CHROOT = Path("/home/user/chroots/noble24")
DEFAULT_SRC = "src347"  # 相对 chroot 的源码树


def md5_stream(fh) -> str:
    h = hashlib.md5()
    for chunk in iter(lambda: fh.read(1 << 20), b""):
        h.update(chunk)
    return h.hexdigest()


def md5_host(path: Path) -> str:
    try:
        with path.open("rb") as fh:
            return md5_stream(fh)
    except OSError:
        return ""


# v0.9.561：libime 数据路径候选集中一处。原实现硬编码 /usr/lib/x86_64-linux-gnu/libime，
# 在 aarch64 / openEuler（/usr/lib64）/ 非 multiarch 环境下 md5 直接取空 → data_state=unknown，
# 门禁静默「不校验口径」，结论看似通过实际没比对过参考数据。
LIBIME_LM_CANDIDATES = (
    "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm",
    "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm",
    "/usr/lib/libime/zh_CN.lm",
    "/usr/lib64/libime/zh_CN.lm",
    "/usr/share/libime/zh_CN.lm",
    "/usr/share/libime/sc.lm",
)
LIBIME_DICT_CANDIDATES = (
    "/usr/share/libime/sc.dict",
    "/usr/lib/x86_64-linux-gnu/libime/sc.dict",
    "/usr/lib/aarch64-linux-gnu/libime/sc.dict",
    "/usr/lib/libime/sc.dict",
    "/usr/lib64/libime/sc.dict",
)


def pick_existing(root: Path, candidates) -> str:
    """按候选顺序返回 root 下第一个存在的文件（root 为宿主视角的 chroot 根）。"""
    for rel in candidates:
        if (root / rel.lstrip("/")).is_file():
            return rel
    return ""


def sudo_md5(chroot: Path, in_path: str) -> str:
    """在 chroot 内取 md5（宿主看不到 chroot 的挂载视角差异，必须进去算）。"""
    try:
        out = subprocess.run(
            ["sudo", "-n", "chroot", str(chroot), "md5sum", in_path],
            capture_output=True, text=True, timeout=120,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if out.returncode != 0:
        return ""
    return out.stdout.split()[0] if out.stdout.split() else ""


def sudo_install(chroot: Path, host_file: Path, in_path: str) -> bool:
    """把仓库文件放进 chroot（内容不同才写），用于让评测用上 HEAD 的用例与词典。"""
    parent = os.path.dirname(in_path)
    try:
        subprocess.run(["sudo", "-n", "mkdir", "-p", str(chroot / parent.lstrip("/"))],
                       check=True, capture_output=True)
        subprocess.run(["sudo", "-n", "install", "-m", "644", str(host_file),
                        str(chroot / in_path.lstrip("/"))],
                       check=True, capture_output=True)
    except (OSError, subprocess.CalledProcessError):
        return False
    return True


def read_cases(path: Path) -> list[str]:
    return [ln.rstrip("\n") for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip()]


def read_expected(path: Path) -> tuple[dict[str, str], dict[str, str]]:
    """返回 (指纹, {case: 期望 top1})。指纹来自 `# lm_md5=… dict_md5=…` 头。"""
    prints: dict[str, str] = {}
    table: dict[str, str] = {}
    for ln in path.read_text(encoding="utf-8").splitlines():
        if not ln.strip():
            continue
        if ln.startswith("#"):
            for key in ("lm_md5", "dict_md5"):
                if f"{key}=" in ln:
                    prints[key] = ln.split(f"{key}=", 1)[1].split()[0]
            continue
        case, _, want = ln.partition("\t")
        table[case] = want
    return prints, table


def compare(cases: list[str], got: list[str], table: dict[str, str], limit: int = 10) -> tuple[int, int]:
    fails = 0
    for i, case in enumerate(cases):
        actual = got[i] if i < len(got) else "<缺行>"
        want = table.get(case, "<无期望>")
        if actual != want:
            fails += 1
            if fails <= limit:
                print(f"  ❌ {case!r}: 期望 {want!r} 实际 {actual!r}")
    if fails > limit:
        print(f"  … 另有 {fails - limit} 例差异未展开")
    return len(cases), fails


def summarize(n: int, fails: int, lm_md5: str, dict_md5: str, data_state: str) -> str:
    data = data_state
    if data_state == "reference":
        data = f"reference lm {lm_md5[:8]}… dict {dict_md5[:8]}…"
    elif data_state == "mismatch":
        data = f"mismatch lm {lm_md5[:8] or '-'}… dict {dict_md5[:8] or '-'}…"
    state = "ok" if fails == 0 else "fail"
    return (f"QUALITY | n {n} pass {n - fails} fail {fails} | lm {lm_md5 or '-'} dict {dict_md5 or '-'} "
            f"| data {data} | state {state}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(add_help=True, description="参考数据下的 CLI 快照评测")
    ap.add_argument("--cases", default=str(REPO / "bench/snapshots/cli_cases.txt"))
    ap.add_argument("--expected", "--expect", dest="expected",
                    default=str(REPO / "bench/snapshots/cli_expected.tsv"))
    ap.add_argument("--lexicon", default=str(REPO / "data/lexicon.txt"))
    ap.add_argument("--chroot", default=os.environ.get("PINYIN_IME_CHROOT", str(DEFAULT_CHROOT)))
    ap.add_argument("--src", default=os.environ.get("PINYIN_IME_SRC", DEFAULT_SRC),
                    help="chroot 内源码树（相对 chroot 或绝对路径）")
    ap.add_argument("--cli", default="", help="chroot 内 CLI 路径，默认 <src>/cpp/build/pinyin_ime_cli")
    ap.add_argument("--results", default="", help="已有 CLI 输出文件：只比对，不跑 chroot")
    ap.add_argument("--no-sync", action="store_true", help="不把仓库用例/词典同步进 chroot")
    args = ap.parse_args(argv)

    cases_path = Path(args.cases)
    expected_path = Path(args.expected)
    lex_path = Path(args.lexicon)

    for p in (cases_path, expected_path):
        if not p.is_file():
            print(f"!! 缺文件 {p}", file=sys.stderr)
            return 2

    cases = read_cases(cases_path)
    prints, table = read_expected(expected_path)
    if not cases:
        print(f"!! 用例为空 {cases_path}", file=sys.stderr)
        return 2
    want_lm = prints.get("lm_md5", "")
    want_dict = prints.get("dict_md5", "")

    # 离线比对：只验证比对逻辑，不碰 chroot（测试与回放用）
    if args.results:
        res_path = Path(args.results)
        if not res_path.is_file():
            print(f"!! 缺结果文件 {res_path}", file=sys.stderr)
            return 2
        if not table:
            print(f"!! 期望表为空 {expected_path}", file=sys.stderr)
            return 2
        got = res_path.read_text(encoding="utf-8").splitlines()
        n, fails = compare(cases, got, table)
        # 离线模式没有数据可比：有指纹标 skip（未校验），无指纹标 unknown
        print(summarize(n, fails, want_lm, want_dict, "skip" if (want_lm and want_dict) else "unknown"))
        return 0 if fails == 0 else 1

    chroot = Path(args.chroot)
    src = args.src if args.src.startswith("/") else f"/{args.src}"
    src_host = chroot / src.lstrip("/")
    if not (chroot / "usr").is_dir() or not src_host.is_dir():
        print(f"!! 找不到 chroot {chroot} 或源码树 {chroot}{src}", file=sys.stderr)
        return 2

    # 1) 同步：chroot 副本只在编译时更新，版本一致就早退，必须显式对齐 HEAD
    if not args.no_sync:
        states = []
        for host_file, in_path, label in (
            (cases_path, f"{src}/bench/snapshots/cli_cases.txt", "cases"),
            (expected_path, f"{src}/bench/snapshots/cli_expected.tsv", "expected"),
            (lex_path, f"{src}/data/lexicon.txt", "lexicon"),
        ):
            if not host_file.is_file():
                states.append(f"{label} missing")
                continue
            h_md5 = md5_host(host_file)
            c_md5 = sudo_md5(chroot, in_path)
            if h_md5 and h_md5 == c_md5:
                states.append(f"{label} same")
                continue
            if not sudo_install(chroot, host_file, in_path):
                print(f"!! 无法把 {host_file} 同步进 chroot（sudo -n 不可用？）", file=sys.stderr)
                return 2
            states.append(f"{label} updated")
        print("QUALITY SYNC | " + " | ".join(states))

    # 2) 二进制版本：chroot 树里的源码可能落后于仓库，版本不一致时结果不可信
    cli_in = args.cli or f"{src}/cpp/build/pinyin_ime_cli"
    try:
        ver = subprocess.run(["sudo", "-n", "chroot", str(chroot), cli_in, "--version"],
                             capture_output=True, text=True, timeout=120)
        cur = ""
        for tok in ver.stdout.split():
            if tok.count(".") == 2 and tok[0].isdigit():
                cur = tok
        if ver.returncode != 0 or not cur:
            print(f"!! chroot 内 CLI 不可执行或版本无法解析：{cli_in}", file=sys.stderr)
            return 2
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"!! 调用 chroot 失败：{exc}", file=sys.stderr)
        return 2
    want_ver = (REPO / "VERSION").read_text(encoding="utf-8").strip()
    print(f"QUALITY CLI | version {cur} | expect {want_ver} | "
          f"{'ok' if cur == want_ver else 'mismatch'}")
    if cur != want_ver:
        print("!! 二进制落后于仓库，先跑 bash scripts/rebuild_gate_cli.sh --force", file=sys.stderr)
        return 2

    # 3) 数据口径：宿主机与 chroot 的 libime 版本不同，指纹不符时结论不可与 CI/生产相比
    lm_rel = pick_existing(chroot, LIBIME_LM_CANDIDATES)
    dict_rel = pick_existing(chroot, LIBIME_DICT_CANDIDATES)
    if not lm_rel or not dict_rel:
        print(f"!! chroot 内没找到 libime 数据（已试 {len(LIBIME_LM_CANDIDATES)} 个 lm 路径 / "
              f"{len(LIBIME_DICT_CANDIDATES)} 个 dict 路径），数据口径无法校验："
              f"lm={lm_rel or '-'} dict={dict_rel or '-'}", file=sys.stderr)
    lm_md5 = sudo_md5(chroot, lm_rel) if lm_rel else ""
    dict_md5 = sudo_md5(chroot, dict_rel) if dict_rel else ""
    if not want_lm or not want_dict or not lm_md5 or not dict_md5:
        data_state = "unknown"
    elif lm_md5 == want_lm and dict_md5 == want_dict:
        data_state = "reference"
    else:
        data_state = "mismatch"

    # 4) 跑评测
    ud = f"/tmp/qc-ud-{os.getpid()}"
    subprocess.run(["sudo", "-n", "chroot", str(chroot), "rm", "-rf", ud], capture_output=True)
    subprocess.run(["sudo", "-n", "chroot", str(chroot), "mkdir", "-p", ud], capture_output=True)
    cmd = ["sudo", "-n", "chroot", str(chroot), cli_in, "--batch", f"{src}/bench/snapshots/cli_cases.txt",
           "--top1", "--quiet", "--user-data", ud]
    if lex_path.is_file():
        cmd += ["--extra-dict", f"{src}/data/lexicon.txt"]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    subprocess.run(["sudo", "-n", "chroot", str(chroot), "rm", "-rf", ud], capture_output=True)
    if proc.returncode != 0:
        print("!! CLI 执行失败：", file=sys.stderr)
        print("\n".join(proc.stderr.splitlines()[-5:]), file=sys.stderr)
        return 2

    got = proc.stdout.splitlines()
    n, fails = compare(cases, got, table)
    print(summarize(n, fails, lm_md5, dict_md5, data_state))
    if data_state == "mismatch":
        print("!! chroot 内的 libime 不是快照记录的那份，结论不可与 CI/生产对比", file=sys.stderr)
        return 2
    return 0 if fails == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
