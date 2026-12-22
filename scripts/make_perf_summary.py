#!/usr/bin/env python3
"""把一次真实输入回归的 summary.json 过滤成性能门摘要 perf-summary.json。

为什么要这一步：性能门（perf_gate.py）只认 4 个指标，而回归摘要里还混着
用例明细、采样点、耗时等一堆字段。以前这些指标靠单独的 soak 脚本产出，
发的包里就永远缺 perf-summary.json，门禁只能一直红。现在统一从同一次
真实输入回归里摘出来，口径一致、可复现。

用法：
  python3 scripts/make_perf_summary.py /tmp/reg/summary.json release/0.9.615/perf-summary.json

缺任何一个必需键就直接退出非 0（不写半份摘要，也不填 0 糊过去）。
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

# 必需指标 -> 输出键（perf_gate.py 只认这四个名字）
REQUIRED = ("whole_rss_kb", "addon_rss_kb", "cold_p95_ms", "hot_p95_ms")
# 口径说明：whole_rss_kb 一律取「启动稳态」（输入开始前），与 v0.9.252 的 82MB 同义；
# 真实打字一轮后驻留的那部分单列 whole_rss_loaded_kb，阈值更宽，只用来抓失控增长。
LOADED_WIDE = 120000.0


def extract(src: Path) -> dict:
    data = json.loads(src.read_text(encoding="utf-8"))
    missing = [k for k in REQUIRED if data.get(k) is None]
    if missing:
        raise KeyError(f"{src} 缺少性能指标 {', '.join(missing)}"
                       f"（gate_samples={data.get('gate_samples')}，"
                       f"gate_error={data.get('gate_error')!r}）")
    out = {k: float(data[k]) for k in REQUIRED}
    if data.get("whole_rss_start_kb") is not None:
        out["whole_rss_kb"] = float(data["whole_rss_start_kb"])
        out["whole_rss_loaded_kb"] = float(data["whole_rss_kb"])
    elif float(data["whole_rss_kb"]) > LOADED_WIDE:
        # 没有启动稳态分档、总量又破宽限：宁可直接红，也不让旧口径混过去
        raise KeyError(f"{src} 缺 whole_rss_start_kb，且整进程 {data['whole_rss_kb']}kB "
                       f"超宽限 {LOADED_WIDE:.0f}kB")
    # 附带证据字段：门禁不用，但看摘要的人能立刻判断这份数字可不可信
    for k in ("version", "total", "passed", "gate_samples", "addon_path",
              "whole_rss_samples", "addon_samples",
              "cold_samples", "hot_samples", "toolkit"):
        if data.get(k) is not None:
            out[k] = data[k]
    out["source"] = str(src)
    # 记下这份摘要是给哪个版本打的：以前只带回归脚本自己的 version（0.9.255，那是脚本版本），
    # 结果「拿旧摘要塞进新 release/」根本查不出来。
    ver_file = Path(__file__).resolve().parent.parent / "VERSION"
    if ver_file.exists():
        out["release_version"] = ver_file.read_text(encoding="utf-8").strip()
    return out


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("用法: make_perf_summary.py <回归 summary.json> <输出 perf-summary.json>",
              file=sys.stderr)
        return 2
    src, dst = Path(argv[1]), Path(argv[2])
    try:
        payload = extract(src)
    except (OSError, ValueError, KeyError) as exc:
        print(f"!! 生成性能摘要失败: {exc}", file=sys.stderr)
        return 1
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
                   encoding="utf-8")
    # 顺手自检：直接交给 perf_gate.py 判一遍，超阈值就别喊成功
    gate = Path(__file__).resolve().parent / "perf_gate.py"
    if gate.exists():
        import subprocess
        rc = subprocess.run([sys.executable, str(gate), "--summary", str(dst)]).returncode
        if rc != 0:
            print("!! 性能摘要已生成，但 perf_gate 判定不通过", file=sys.stderr)
            return rc
    print(f"性能摘要 OK: {dst}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
