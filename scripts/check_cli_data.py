#!/usr/bin/env python3
"""校验门禁 CLI 实际加载的 libime 数据是不是参照环境那一份（v0.9.386）。

为什么需要：门禁跑的是 chroot 里编译出来的 CLI，但它是用本机 ld-linux 起的
（chroot 里缺 GLIBCXX），于是 /usr/share/libime 与 /usr/lib/.../libime 解析到
**宿主机**的数据。宿主机的 sc.dict / zh_CN.lm 是 2022 年的旧版，而快照期望值、
CI runner 用的都是 2024 版（lm_md5 14a15a0c… / dict_md5 1535ac90…）。两边数据不
一样，质量与性能都不是同一件事：

  - 质量：同样的源码，宿主数据下 57 条快照里 6 条对不上（xingqi/zhang/jrsm/
    冰美式长句等），看起来像回归，其实只是换了词典；
  - 性能：数据大小差 5MB（lm 17MB vs 22MB），解码路径的候选规模跟着变，
    门禁采样测的不是 CI/生产那一份数据。

所以这里把「CLI 自己报告加载了哪个文件」→「md5」→「与快照头记录比对」做成一条
可解析输出，只报警不阻断：本机换发行版、用户自带 libime 都是合法场景，不能因为
数据不同就拒绝采样；但必须让人一眼看到「这次样本是在哪份数据上测的」。

输出（单行，空格分隔，`|` 分段）：
  CLI DATA | lm <path> <md5> | dict <path> <md5> | expect lm <md5> dict <md5> | state ok|mismatch|unknown
--strict 时 mismatch 退出 3（默认 0，只报警）。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_EXPECT = ROOT / "bench" / "snapshots" / "cli_expected.tsv"


def md5_of(path: str | None) -> str:
    if not path:
        return "-"
    try:
        h = hashlib.md5()
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return "-"


def cli_stats(cli: str) -> dict[str, str] | None:
    """跑 `--stats` 取 CLI 自己报告的 lm_path/dict_path（JSON 夹在普通行之间）。"""
    try:
        out = subprocess.run(
            [cli, "--stats"], capture_output=True, text=True, timeout=120
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    start = out.find("{")
    end = out.rfind("}")
    if start < 0 or end <= start:
        return None
    try:
        payload = json.loads(out[start : end + 1])
    except json.JSONDecodeError:
        return None
    return payload if isinstance(payload, dict) else None


def expected_fp(expect: Path) -> dict[str, str]:
    """从快照头读 `# lm_md5=… dict_md5=…`；读不到就给空。"""
    try:
        head = expect.read_text(encoding="utf-8", errors="replace").splitlines()[:5]
    except OSError:
        return {}
    for line in head:
        if not line.startswith("#"):
            continue
        lm = re.search(r"lm_md5=([0-9a-f]{32})", line)
        dt = re.search(r"dict_md5=([0-9a-f]{32})", line)
        if lm or dt:
            return {
                "lm": lm.group(1) if lm else "-",
                "dict": dt.group(1) if dt else "-",
            }
    return {}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--cli",
        default=os.environ.get("PINYIN_IME_CLI", str(ROOT / "cpp" / "build" / "pinyin_ime_cli")),
    )
    ap.add_argument("--expect", default=str(DEFAULT_EXPECT))
    ap.add_argument("--strict", action="store_true")
    args = ap.parse_args()

    stats = cli_stats(args.cli)
    want = expected_fp(Path(args.expect))
    lm_path = (stats or {}).get("lm_path") or ""
    dict_path = (stats or {}).get("dict_path") or ""
    lm = md5_of(lm_path)
    dt = md5_of(dict_path)

    if not stats:
        state = "unknown"
        # v0.9.574：CLI 路径常是 /tmp/pinyin_ime_cli.sh（rebuild_gate_cli.sh 生成的 wrapper）。
        # /tmp 被系统清理后这里会整片假红，且原文案看不出该做什么——补一句可执行出路。
        note = "note 取不到 --stats（CLI 不可执行或输出无法解析；wrapper 缺失时先跑 bash scripts/rebuild_gate_cli.sh）"
    elif not want:
        state = "unknown"
        note = "note 期望文件没有 lm/dict 指纹"
    elif lm == "-" or dt == "-":
        state = "unknown"
        note = "note 数据文件读不到 md5"
    elif lm == want.get("lm") and dt == want.get("dict"):
        state = "ok"
        note = "note 与参考环境同数据"
    else:
        state = "mismatch"
        note = "note 与参考环境不同数据：质量/性能都不可直接对比"

    print(
        f"CLI DATA | lm {lm_path or '-'} {lm} | dict {dict_path or '-'} {dt} | "
        f"expect lm {want.get('lm', '-')} dict {want.get('dict', '-')} | "
        f"state {state} {note}"
    )
    if state == "mismatch" and args.strict:
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
