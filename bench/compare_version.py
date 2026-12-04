#!/usr/bin/env python3
"""同机重建 A/B：在临时 worktree 各构建一个 ref，跑独立 fcitx5 进程。

由 bench/compare-version.sh 调用，不修改当前工作区源码。默认要求
CHROOT 指向测试 chroot（宿主机通常没有 fcitx5 开发依赖）；不设 CHROOT
时退回宿主机本地构建，仅适合已装齐依赖的机器。

每轮都是独立进程：私有 Xvfb + dbus + fcitx5 + GTK Entry，只敲一个 z。
主指标是 addon 内首键处理（ctx.type + refreshUI）的墙钟耗时；启动指标
从 fcitx5 日志时间戳提取。这个口径与 0.9.255/0.9.256 历史
4.479/5.021ms 的 trace 相同。
"""
from __future__ import annotations

import argparse
import json
import math
import os
import platform
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
THIS = Path(__file__).resolve()
SUDO = [] if os.geteuid() == 0 else ["sudo"]
TRACE_HELPER = r'''
#include <chrono>
#include <cstdio>

static void traceGate(const char *phase,
                      std::chrono::steady_clock::time_point start,
                      std::chrono::steady_clock::time_point end) {
    const char *path = std::getenv("PINYINIME_GATE_TRACE");
    if (!path || !*path) return;
    FILE *f = std::fopen(path, "a");
    if (!f) return;
    const auto startNs = std::chrono::duration_cast<std::chrono::nanoseconds>(
                             start.time_since_epoch()).count();
    const auto endNs = std::chrono::duration_cast<std::chrono::nanoseconds>(
                           end.time_since_epoch()).count();
    std::fprintf(f, "%s\t%lld\t%lld\t%lld\n", phase,
                 static_cast<long long>(startNs),
                 static_cast<long long>(endNs),
                 static_cast<long long>(endNs - startNs));
    std::fclose(f);
}

'''
TRACE_START_OLD = '''        if (!ch.empty()) {
            if (state->longMode_) {'''
TRACE_START_NEW = '''        if (!ch.empty()) {
            const auto traceStart = std::chrono::steady_clock::now();
            if (state->longMode_) {'''
TRACE_END_OLD = '''            state->refreshUI();
            // v0.9.175: 每次字母输入后触发一次后台云查询（有缓存/已请求则跳过）'''
TRACE_END_NEW = '''            state->refreshUI();
            traceGate("type", traceStart, std::chrono::steady_clock::now());
            // v0.9.175: 每次字母输入后触发一次后台云查询（有缓存/已请求则跳过）'''


class Abort(RuntimeError):
    pass


class BaselineNotFound(RuntimeError):
    """--baseline 的名字/路径找不到对应档位。"""


def run(cmd: list[str], *, cwd: Path | None = None, check: bool = True,
        capture: bool = False, timeout: float | None = None) -> subprocess.CompletedProcess:
    print("+", " ".join(shlex.quote(str(x)) for x in cmd), flush=True)
    p = subprocess.run(
        [str(x) for x in cmd],
        cwd=str(cwd) if cwd else None,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
        timeout=timeout,
    )
    if check and p.returncode != 0:
        if capture and p.stdout:
            print(p.stdout[-4000:], file=sys.stderr)
        raise Abort(f"命令失败 rc={p.returncode}: {' '.join(map(str, cmd))}")
    return p


def chroot_run(chroot: Path, cmd: str, *, check: bool = True,
               capture: bool = False, timeout: float | None = None) -> subprocess.CompletedProcess:
    full = SUDO + ["chroot", str(chroot), "/bin/bash", "-c", cmd]
    return run(full, check=check, capture=capture, timeout=timeout)


def q(value: str | Path) -> str:
    return shlex.quote(str(value))


def sha256(path: Path) -> str:
    import hashlib
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def patch_trace(source: Path) -> None:
    text = source.read_text(encoding="utf-8")
    if "PINYINIME_GATE_TRACE" in text:
        return
    marker = "\nnamespace fcitx {\n"
    if marker not in text:
        raise Abort(f"{source}: 找不到 namespace fcitx，无法注入 trace")
    text = text.replace(marker, TRACE_HELPER + marker, 1)
    if text.count(TRACE_START_OLD) != 1 or text.count(TRACE_END_OLD) != 1:
        raise Abort(f"{source}: 字母键分支位置数不是 1，拒绝打点")
    text = text.replace(TRACE_START_OLD, TRACE_START_NEW, 1)
    text = text.replace(TRACE_END_OLD, TRACE_END_NEW, 1)
    source.write_text(text, encoding="utf-8")


def resolve_ref(ref: str) -> str:
    """解析 commit；没有 tag 的版本号（如 0.9.256）按 VERSION 历史反查。"""
    p = run(["git", "-C", str(ROOT), "rev-parse", "--verify", f"{ref}^{{commit}}"],
            check=False, capture=True)
    if p.returncode == 0:
        return p.stdout.strip()
    if re.fullmatch(r"v?\d+(?:\.\d+)+", ref):
        version = ref[1:] if ref.startswith("v") else ref
        log = run(["git", "-C", str(ROOT), "log", "--all", "--format=%H",
                   "-S", version, "--", "VERSION"], check=False, capture=True)
        candidates = (log.stdout or "").splitlines()
        # 同一版本号可能在 GitHub 无 workflow 同步提交里再次出现；优先
        # 当前分支可达的提交，避免 0.9.256 随机解析到远端镜像提交。
        local: list[str] = []
        for sha in candidates:
            reachable = run(
                ["git", "-C", str(ROOT), "merge-base", "--is-ancestor", sha, "HEAD"],
                check=False, capture=True)
            if reachable.returncode == 0:
                local.append(sha)
        for sha in local or candidates:
            show = run(["git", "-C", str(ROOT), "show", f"{sha}:VERSION"],
                       check=False, capture=True)
            if show.returncode == 0 and show.stdout.strip() == version:
                return sha
    raise Abort(f"无法解析 ref {ref!r}；请传 commit/tag，或确认 VERSION 里出现过该版本号")


def addon_dir(chroot: Path | None) -> str:
    if chroot is None:
        p = run(["pkg-config", "--variable=libdir", "Fcitx5Core"],
                check=False, capture=True)
    else:
        p = chroot_run(chroot, "pkg-config --variable=libdir Fcitx5Core",
                       check=False, capture=True)
    text = (p.stdout or "").strip().splitlines()
    libdir = text[-1].strip() if text else ""
    return f"{libdir or '/usr/lib/x86_64-linux-gnu'}/fcitx5/libpinyinime.so"


def build_one(label: str, ref: str, worktree_root: Path,
              chroot: Path | None, chroot_tmp: Path | None) -> Path:
    wt = worktree_root / f"src-{label}"
    run(["git", "-C", str(ROOT), "worktree", "add", "--detach", str(wt), ref])
    patch_trace(wt / "fcitx5-addon" / "pinyinime.cpp")

    if chroot is None:
        build = wt / "fcitx5-addon" / "build"
        run(["cmake", "-S", str(wt / "fcitx5-addon"), "-B", str(build),
             "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release"], capture=True)
        run(["cmake", "--build", str(build), "-j", "2"], capture=True)
        return build / "libpinyinime.so"

    assert chroot_tmp is not None
    csrc = chroot_tmp / f"src-{label}"
    cbuild = csrc / "fcitx5-addon" / "build"
    chroot_run(chroot, f"rm -rf {q(csrc)}")
    run(SUDO + ["cp", "-a", str(wt), str(chroot) + str(csrc)])
    cmd = (
        f"rm -rf {q(cbuild)} && "
        f"cmake -S {q(csrc / 'fcitx5-addon')} -B {q(cbuild)} "
        f"-G Ninja -DCMAKE_BUILD_TYPE=Release && "
        f"cmake --build {q(cbuild)} -j 2"
    )
    chroot_run(chroot, cmd, capture=True)
    return Path(str(chroot) + str(cbuild / "libpinyinime.so"))


def install_addon(chroot: Path | None, so: Path, addon: str) -> None:
    if chroot is None:
        run(SUDO + ["install", "-m", "755", str(so), addon])
    else:
        chroot_run(chroot, f"mkdir -p {q(Path(addon).parent)}")
        run(SUDO + ["cp", "-a", str(so), str(chroot) + addon])
        chroot_run(chroot, f"chmod 755 {q(addon)}")


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    vals = sorted(values)
    idx = min(len(vals) - 1, max(0, int(round((p / 100.0) * (len(vals) - 1)))))
    return round(vals[idx], 3)


def stats(values: list[float]) -> dict:
    return {
        "n": len(values),
        "p50": percentile(values, 50),
        "p95": percentile(values, 95),
        "min": round(min(values), 3) if values else 0.0,
        "max": round(max(values), 3) if values else 0.0,
        "samples": [round(v, 3) for v in values],
    }


def collect(runs_root: Path) -> tuple[dict[str, list[float]], list[str]]:
    metrics: dict[str, list[float]] = {
        "ctx_type": [],
        "first_to_pinyin": [],
        "loaded_lm_to_pinyin": [],
        "warmup": [],
    }
    errors: list[str] = []
    for path in sorted(runs_root.glob("*/result.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{path.name}: {exc}")
            continue
        if not data.get("ok"):
            errors.append(f"{path.name}: {data.get('error', 'not ok')}")
        ctx = data.get("ctx_type_ms")
        if isinstance(ctx, (int, float)):
            metrics["ctx_type"].append(float(ctx))
        startup = data.get("startup") or {}
        for key, field in (
            ("first_to_pinyin", "first_log_to_pinyin_ms"),
            ("loaded_lm_to_pinyin", "loaded_lm_to_pinyin_ms"),
            ("warmup", "warmup_ms"),
        ):
            value = startup.get(field)
            if isinstance(value, (int, float)):
                metrics[key].append(float(value))
    return metrics, errors


def metric_stats(metrics: dict[str, list[float]]) -> dict:
    return {
        key: {
            "stats": {k: v for k, v in stats(values).items() if k != "samples"},
            "samples": [round(v, 3) for v in values],
        }
        for key, values in metrics.items()
    }


def delta_stats(a: dict, b: dict) -> dict:
    out = {}
    for key in ("ctx_type", "first_to_pinyin", "loaded_lm_to_pinyin", "warmup"):
        sa, sb = a[key]["stats"], b[key]["stats"]
        d50 = round(sb["p50"] - sa["p50"], 3)
        d95 = round(sb["p95"] - sa["p95"], 3)
        out[key] = {
            "p50": d50,
            "p95": d95,
            "p50_pct": round(d50 / sa["p50"] * 100.0, 2) if sa["p50"] else None,
            "p95_pct": round(d95 / sa["p95"] * 100.0, 2) if sa["p95"] else None,
        }
    return out


def print_table(a: dict, b: dict, delta: dict, label_a: str, label_b: str) -> None:
    names = {
        "ctx_type": "ctx.type",
        "first_to_pinyin": "first log→pinyin",
        "loaded_lm_to_pinyin": "loaded lm→pinyin",
        "warmup": "warmup",
    }
    print()
    print(f"{'metric':<22} {label_a:>15} {label_b:>15} {'ΔP50':>9} {'ΔP95':>9}")
    print("-" * 78)
    for key, name in names.items():
        sa, sb = a[key]["stats"], b[key]["stats"]
        left = f"{sa['p50']:.3f}/{sa['p95']:.3f}"
        right = f"{sb['p50']:.3f}/{sb['p95']:.3f}"
        d = delta[key]
        print(f"{name:<22} {left:>15} {right:>15} "
              f"{d['p50']:>+9.3f} {d['p95']:>+9.3f}")
    print("（每格为 P50/P95，单位 ms；Δ = B - A）")
    print()


GATE_METRICS = {
    "ctx_type": "ctx.type",
    "first_to_pinyin": "first log→pinyin",
    "loaded_lm_to_pinyin": "loaded lm→pinyin",
}
GATE_STATS = ("p50", "p95")
DEFAULT_THRESHOLDS_PATH = Path("bench/baseline/thresholds.json")
DEFAULT_THRESHOLD_PCT = 10.0
BASELINE_DIR = ROOT / "bench" / "baseline"
FALLBACK_BASELINE_STEM = "0.9.260-amd-epyc"
# 兼容旧代码/脚本的常量名；实际默认档由 default_baseline_info() 按宿主选择。
DEFAULT_BASELINE_STEM = FALLBACK_BASELINE_STEM
OBSERVE_BASELINE_STEM = "0.9.265-amd-epyc-slow"
MIN_RECALC_REASON_CHARS = 8


def _threshold_pct(value, label: str) -> float:
    try:
        pct = float(value)
    except (TypeError, ValueError) as exc:
        raise Abort(f"阈值 {label} 不是数字: {value!r}") from exc
    if not math.isfinite(pct):
        raise Abort(f"阈值 {label} 必须是有限数字: {value!r}")
    return pct


def default_thresholds(path: Path) -> dict:
    return {
        "source": "default",
        "display_path": str(path),
        "unit": "percent",
        "stats": list(GATE_STATS),
        "default_pct": DEFAULT_THRESHOLD_PCT,
        "metrics": {
            key: {"p50_pct": DEFAULT_THRESHOLD_PCT,
                  "p95_pct": DEFAULT_THRESHOLD_PCT}
            for key in GATE_METRICS
        },
        "missing": True,
    }


def load_thresholds(path: Path) -> dict:
    """读取阈值文件；文件缺失时退回内置 10%，并保留来源标记。"""
    if not path.is_file():
        return default_thresholds(path)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        raise Abort(f"阈值 JSON 解析失败 {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise Abort(f"阈值文件顶层必须是对象: {path}")

    unit = str(data.get("unit", "percent")).strip().lower()
    if unit != "percent":
        raise Abort(f"阈值 unit 必须是 percent，实际为 {unit!r}: {path}")
    stats = data.get("stats", list(GATE_STATS))
    if not isinstance(stats, list) or set(stats) != set(GATE_STATS):
        raise Abort(f"阈值 stats 必须同时包含 p50 和 p95: {path}")
    default_pct = _threshold_pct(
        data.get("default_pct", DEFAULT_THRESHOLD_PCT), "default_pct")
    raw_metrics = data.get("metrics", {})
    if not isinstance(raw_metrics, dict):
        raise Abort(f"阈值 metrics 必须是对象: {path}")

    metrics: dict[str, dict] = {}
    for key in GATE_METRICS:
        raw = raw_metrics.get(key, {})
        if raw is None:
            raw = {}
        if not isinstance(raw, dict):
            raise Abort(f"阈值 metrics.{key} 必须是对象: {path}")
        # 支持按指标统一设置 pct，也支持 P50/P95 分别设置。
        common = raw.get("pct", default_pct)
        metrics[key] = {
            "p50_pct": _threshold_pct(
                raw.get("p50_pct", common), f"{key}.p50_pct"),
            "p95_pct": _threshold_pct(
                raw.get("p95_pct", common), f"{key}.p95_pct"),
        }
    return {
        "source": "file",
        "display_path": str(path),
        "unit": "percent",
        "stats": list(GATE_STATS),
        "default_pct": default_pct,
        "metrics": metrics,
        "missing": False,
    }


def threshold_source_label(thresholds: dict) -> str:
    if thresholds["source"] == "file":
        return f"文件 {thresholds['display_path']}"
    return (f"默认口径（内置 {thresholds['default_pct']:g}%；"
            f"文件缺失: {thresholds['display_path']}）")


def threshold_for(thresholds: dict, key: str, stat: str) -> float:
    return float(thresholds["metrics"][key][f"{stat}_pct"])


def _profile_version_key(stem: str) -> tuple[int, ...]:
    """从 0.9.266-intel-8457c / 0.9.256 这类档名提取版本，用于选最新正式档。"""
    m = re.match(r"^(\d+(?:\.\d+)+)(?:-|$)", stem)
    if not m:
        return ()
    return tuple(int(part) for part in m.group(1).split("."))


def select_default_baseline(host: dict | None = None) -> tuple[Path, str, bool]:
    """按当前宿主选择默认正式档。

    规则：
    - 同 host（model_name + nproc）、无 role 的正式档中，取版本最高者；
      同版本再取 created_at 最新者。
    - 同 hostslug 的观察档（role=host-drift-observe）不参与默认选择。
    - 当前宿主没有正式档时，回退 FALLBACK_BASELINE_STEM，并返回 fallback=True。

    返回 (path, reason, fallback)；不打印，由调用方决定是否提示。
    """
    host = host or current_host()
    slug = host_slug(host)
    candidates: list[tuple[tuple[int, ...], str, Path]] = []
    if BASELINE_DIR.is_dir():
        for path in BASELINE_DIR.glob("*.json"):
            if path.name == DEFAULT_THRESHOLDS_PATH.name:
                continue
            try:
                data = load_baseline(path)
            except Abort:
                continue
            if data.get("role"):
                continue
            if data["_host"] != host:
                continue
            candidates.append((
                _profile_version_key(path.stem),
                str(data.get("created_at", "")),
                path,
            ))
    if candidates:
        candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
        chosen = candidates[0][2]
        return chosen, f"默认档（当前宿主 {slug} 最高版本正式档）", False
    fallback = BASELINE_DIR / f"{FALLBACK_BASELINE_STEM}.json"
    return fallback, f"当前宿主 {slug} 无正式档，回退 {FALLBACK_BASELINE_STEM}", True


def default_baseline_info(host: dict | None = None) -> tuple[Path, str]:
    """默认档 + 可打印原因；回退时在 stderr 打一行原因。"""
    host = host or current_host()
    path, reason, fallback = select_default_baseline(host)
    if fallback:
        print(f"默认档回退：当前宿主 {host_slug(host)} 无同宿主正式档，"
              f"回退 {FALLBACK_BASELINE_STEM}（跨宿主会按 host 门禁退出 2）",
              file=sys.stderr)
    return path, reason


def default_baseline_path(host: dict | None = None) -> Path:
    """默认正式档：不带 --baseline 时自动加载。"""
    return select_default_baseline(host)[0]


def baseline_profiles() -> list[Path]:
    """返回 bench/baseline/ 下的档位，排除阈值配置。默认档排最前。"""
    if not BASELINE_DIR.is_dir():
        return []
    default_stem = default_baseline_path().stem
    return sorted(
        (p for p in BASELINE_DIR.glob("*.json")
         if p.name != DEFAULT_THRESHOLDS_PATH.name),
        key=lambda p: (p.stem != default_stem, p.stem),
    )


def profile_alias(path: Path) -> str | None:
    """0.9.256-intel-8457c -> intel-8457c；默认档位没有别名。"""
    m = re.match(r"^\d+(?:\.\d+)+-(.+)$", path.stem)
    return m.group(1) if m else None


def print_baseline_profiles() -> None:
    print("可用基线档位（bench/baseline/）：")
    profiles = baseline_profiles()
    if not profiles:
        print("  （目录为空）")
        return
    default_stem = default_baseline_path().stem
    for profile in profiles:
        notes = []
        if profile.stem == default_stem:
            notes.append("默认")
        alias = profile_alias(profile)
        if alias:
            notes.append(f"别名 {alias}")
        suffix = f"（{'，'.join(notes)}）" if notes else ""
        print(f"  - {profile.stem}{suffix}")
    print("用法：--baseline <档位名|路径>，例如 --baseline intel-8457c")


def resolve_baseline_info(value: str) -> tuple[Path, str]:
    """解析 --baseline，并返回选中原因（供 --print-baseline 展示）。"""
    raw = Path(value).expanduser()
    if raw.is_file():
        return raw.resolve(), "`--baseline` 指定（路径）"
    if not raw.is_absolute():
        rooted = ROOT / raw
        if rooted.is_file():
            return rooted.resolve(), "`--baseline` 指定（路径）"

    profiles = baseline_profiles()
    exact = [p for p in profiles if p.name == value or p.stem == value]
    if len(exact) == 1:
        return exact[0], "`--baseline` 指定"

    aliases = []
    for profile in profiles:
        alias = profile_alias(profile)
        if alias == value or profile.stem.endswith(f"-{value}"):
            aliases.append(profile)
    if len(aliases) == 1:
        return aliases[0], f"hostslug 别名命中（{value}）"
    if len(aliases) > 1:
        # 同一 hostslug 会有多个历史版本；按别名选时优先当前默认档，否则取最新。
        default_stem = default_baseline_path().stem
        defaults = [p for p in aliases if p.stem == default_stem]
        if len(defaults) == 1:
            chosen = defaults[0]
            extra = "同别名多档，优先默认档"
        else:
            aliases.sort(key=lambda p: p.stat().st_mtime, reverse=True)
            chosen = aliases[0]
            extra = "同别名多档，取最新"
        return chosen, f"hostslug 别名命中（{value}；{extra}）"
    raise BaselineNotFound(value)


def resolve_baseline(value: str) -> Path:
    """把 --baseline 的路径或档位名解析成实际 JSON 文件。"""
    return resolve_baseline_info(value)[0]


def load_baseline(path: Path) -> dict:
    if not path.is_file():
        raise Abort(f"基线文件不存在: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        raise Abort(f"基线 JSON 解析失败 {path}: {exc}") from exc
    metrics = data.get("metrics")
    if not isinstance(metrics, dict):
        raise Abort(f"基线缺少 metrics: {path}")
    for key in GATE_METRICS:
        item = metrics.get(key)
        if not isinstance(item, dict):
            raise Abort(f"基线缺少 metrics.{key}: {path}")
        for stat in GATE_STATS:
            try:
                value = float(item[stat])
            except (KeyError, TypeError, ValueError) as exc:
                raise Abort(f"基线 metrics.{key}.{stat} 不是数字: {path}") from exc
            if value <= 0:
                raise Abort(f"基线 metrics.{key}.{stat} 必须 > 0: {path}")
            if stat == "p95" and "p95_gate" in item:
                try:
                    gate_value = float(item["p95_gate"])
                except (TypeError, ValueError) as exc:
                    raise Abort(f"基线 metrics.{key}.p95_gate 不是数字: {path}") from exc
                if gate_value <= 0:
                    raise Abort(f"基线 metrics.{key}.p95_gate 必须 > 0: {path}")
    data["_host"] = normalize_host(data.get("host"), path)
    runs_raw = data.get("runs")
    if runs_raw is None:
        env = data.get("environment")
        runs_raw = env.get("runs") if isinstance(env, dict) else None
    if runs_raw is None:
        runs_int = 0
    else:
        try:
            runs_int = int(runs_raw)
        except (TypeError, ValueError) as exc:
            raise Abort(f"基线 runs 不是整数: {runs_raw!r} ({path})") from exc
        if runs_int < 0:
            raise Abort(f"基线 runs 不能为负数: {path}")
    data["_runs"] = runs_int
    return data



def product_version() -> str:
    try:
        value = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    except OSError:
        return "unknown"
    return value or "unknown"


def host_slug(host: dict) -> str:
    """CPU 型号归一化成档位后缀，例如 intel-8457c / amd-epyc。"""
    model = str(host.get("model_name", "")).lower()
    if "amd" in model and "epyc" in model:
        return "amd-epyc"
    if "intel" in model:
        # 8457C / 6986P-C 都取四位数字+可选字母，去掉 -C 之类尾缀。
        m = re.search(r"(?<!\d)(\d{4}[a-z]?)(?!\d)", model)
        if m:
            return f"intel-{m.group(1)}"
    slug = re.sub(r"[^a-z0-9]+", "-", model).strip("-")
    return slug or "unknown"


def baseline_target(version: str, host: dict) -> Path:
    safe_version = re.sub(r"[^A-Za-z0-9_.-]+", "_", version) or "unknown"
    return BASELINE_DIR / f"{safe_version}-{host_slug(host)}.json"


def display_baseline_path(path: Path) -> str:
    """把正式档路径显示成仓库相对路径，写进 p95_gate_src 更易读。"""
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)


def find_formal_baseline(host: dict) -> tuple[Path, dict] | None:
    """找当前宿主的现网正式档：最高版本的同宿主正式档；否则回退默认 AMD 档。"""
    path, _, _ = select_default_baseline(host)
    try:
        return path, load_baseline(path)
    except Abort as exc:
        print(f"警告：正式档无法读取，跳过 {path}: {exc}", file=sys.stderr)
        return None


def print_baseline_report(path: Path, data: dict, reason: str,
                          current: dict, *, ref_a: str | None = None,
                          ref_b: str | None = None, runs: int | None = None,
                          allow_host_mismatch: bool = False) -> int:
    """--print-baseline：只报选中的档，不启动构建/采样。

    返回 0（host 匹配）或 2（host 不匹配，保持原有跨宿主退出语义）。
    不匹配时列出同目录所有档，并给出同 hostslug 的建议命令。
    """
    baseline_slug = host_slug(data["_host"])
    current_slug = host_slug(current)
    default_stem = default_baseline_path().stem
    print("基线选择：")
    print(f"  档文件名: {path.name}")
    print(f"  路径: {display_baseline_path(path)}")
    print(f"  version: {data.get('version', 'unknown')}")
    if data.get("role"):
        print(f"  role: {data['role']}")
    if data.get("drift_vs"):
        print(f"  drift_vs: {data['drift_vs']}")
    print(f"  hostslug: {baseline_slug}")
    print(f"  host: {format_host(data['_host'])}")
    print(f"  runs: {data.get('_runs', 0)}")
    print(f"  当前宿主 hostslug: {current_slug}")
    print(f"  选中原因: {reason}")
    print("  三组 P95 / gate：")
    for key, name in GATE_METRICS.items():
        item = data["metrics"][key]
        gate = item.get("p95_gate")
        gate_text = f"{float(gate):.3f}" if gate is not None else "N/A（无 gate，按 P95 判定）"
        print(f"    {name:<20} P95 {float(item['p95']):.3f}  gate {gate_text}")

    if data["_host"] == current:
        print("  宿主匹配: OK")
        return 0

    print()
    print(f"宿主不匹配：当前 {current_slug}，选中档 {baseline_slug}；"
          "跨宿主门禁仍会退出 2。")
    print("同目录可用档（档名 + hostslug + runs）：")
    candidates: list[tuple[Path, dict, str]] = []
    for profile in baseline_profiles():
        try:
            profile_data = load_baseline(profile)
        except Abort as exc:
            print(f"  {profile.name}  hostslug=?  runs=?  （无法读取：{exc}）")
            continue
        profile_slug = host_slug(profile_data["_host"])
        profile_runs = profile_data.get("_runs", 0)
        marker = "  [默认]" if profile.stem == default_stem else ""
        print(f"  {profile.name}  hostslug={profile_slug}  runs={profile_runs}{marker}")
        candidates.append((profile, profile_data, profile_slug))

    compatible = [item for item in candidates if item[2] == current_slug]
    command_ref_a = ref_a or "HEAD"
    command_ref_b = ref_b or "HEAD"
    command_runs = runs if runs is not None else 20
    if compatible:
        # 优先默认档；否则取 created_at 最新，再按 mtime 兜底。
        compatible.sort(
            key=lambda item: (str(item[1].get("created_at", "")),
                              item[0].stat().st_mtime),
            reverse=True,
        )
        defaults = [item for item in compatible if item[0].stem == default_stem]
        recommended = defaults[0] if defaults else compatible[0]
        print(f"建议命令：bench/compare-version.sh {command_ref_a} {command_ref_b} "
              f"{command_runs} --baseline {recommended[0].stem}")
    else:
        print("建议：当前 hostslug 无可用档，先重采：")
        print(f"  bench/compare-version.sh {command_ref_a} {command_ref_b} 30 --update-baseline")
    if allow_host_mismatch:
        print("  --allow-host-mismatch 已指定：仅打印，退出码按允许处理。")
        return 0
    return 2


def p95_gates_for_stats(stats: dict, official: tuple[Path, dict] | None,
                        thresholds: dict, *, apply_cap: bool = True) -> dict:
    """生成 P95 抗噪门，并用正式档 gate / 阈值设防漂移上限。

    原式：max(本次实测 P95, 正式档同名 P95) × 1.10。
    上限：正式档有 p95_gate 时取 gate × 1.05；没有 gate 时按
    thresholds.json 的 p95_pct 取正式档 P95 × (1 + pct%)。
    最终 gate 取原式与上限的较小值，避免每轮更新把门越抬越松。
    apply_cap=False 仅供显式 --recalibrate-host 使用，仍写 cap 审计说明。
    """
    gates: dict[str, dict] = {}
    for key in GATE_METRICS:
        actual = float(stats[key]["stats"]["p95"])
        official_p95 = None
        official_gate = None
        official_name = ""
        if official is not None:
            official_path, official_data = official
            official_p95 = float(official_data["metrics"][key]["p95"])
            official_name = display_baseline_path(official_path)
            raw_gate = official_data["metrics"][key].get("p95_gate")
            if raw_gate is not None:
                official_gate = float(raw_gate)

        base = max(actual, official_p95) if official_p95 is not None else actual
        raw_gate_value = base * 1.10

        cap = None
        cap_source = ""
        if official_gate is not None:
            cap = round(official_gate * 1.05, 3)
            cap_source = f"正式档 p95_gate {official_gate:.3f} × 1.05"
        elif official_p95 is not None:
            pct = threshold_for(thresholds, key, "p95")
            cap = round(official_p95 * (1.0 + pct / 100.0), 3)
            cap_source = (
                f"正式档无 p95_gate，按 thresholds.json {key}.p95_pct "
                f"{pct:g}%：正式档 P95 {official_p95:.3f} × (1+{pct:g}%)"
            )

        if not apply_cap:
            gate = round(raw_gate_value, 3)
            cap_note = "宿主重校准（--recalibrate-host）：显式跳过 1.05 上限"
        elif cap is None:
            gate = round(raw_gate_value, 3)
            cap_note = "未设上限（未找到正式档）"
        else:
            capped = raw_gate_value > cap
            gate = round(min(raw_gate_value, cap), 3)
            cap_note = (
                f"{cap_source} = {cap:.3f}；"
                f"{'截住' if capped else '未截住'}原式 {raw_gate_value:.3f}，取 {gate:.3f}"
            )

        if official_p95 is None:
            source = (f"max(本次实测 P95 {actual:.3f}) × 1.10 = "
                      f"{raw_gate_value:.3f}；未找到正式档")
        else:
            source = (f"max(本次实测 P95 {actual:.3f}, 正式档 {official_name} "
                      f"P95 {official_p95:.3f}) × 1.10 = {raw_gate_value:.3f}")
            if apply_cap and cap is not None and raw_gate_value > cap:
                source += f"；经上限 {cap:.3f}，取 {gate:.3f}"
        gates[key] = {
            "p95_gate": gate,
            "p95_gate_src": source,
            "p95_gate_cap": cap_note,
        }
    return gates


def check_baseline_target(path: Path, host: dict) -> int:
    """更新前的同名档位检查：同 host 可覆盖，异 host 返回 5。"""
    if not path.exists():
        return 0
    try:
        existing = load_baseline(path)
    except Abort as exc:
        print(f"同名档位无法读取，拒绝覆盖（退出码 5）: {exc}", file=sys.stderr)
        print(f"  当前 host: {format_host(host)}")
        return 5
    if existing["_host"] != host:
        print("同名档位 host 不一致，拒绝覆盖（退出码 5）")
        print(f"  已有 host: {format_host(existing['_host'])}")
        print(f"  当前 host: {format_host(host)}")
        return 5
    return 0


def write_baseline(path: Path, version: str, host: dict, runs: int,
                   stats: dict, environment: dict, ref: str,
                   thresholds: dict,
                   official: tuple[Path, dict] | None = None,
                   *, recalibrate: bool = False,
                   recalc_reason: str | None = None) -> int:
    """把 B（候选）的 P50/P95 写成可再次门禁的档位；同时补 P95 抗噪门。

    recalibrate=True 仅供 --recalibrate-host 使用：跳过 1.05 gate 上限，
    并把旧 gate、新 P95、新 gate 与 P50 漂移写入审计字段。
    """
    rc = check_baseline_target(path, host)
    if rc:
        return rc
    if recalibrate:
        reason = (recalc_reason or "").strip()
        if len(reason) < MIN_RECALC_REASON_CHARS:
            print(f"--recalibrate-host 必须提供至少 "
                  f"{MIN_RECALC_REASON_CHARS} 个字符的 reason（退出码 1）",
                  file=sys.stderr)
            return 1
    else:
        reason = None
    if path.exists():
        backup = path.with_name(path.name + ".bak")
        shutil.copy2(path, backup)
        print(f"已保留旧档: {backup}")
    if official is None:
        official = find_formal_baseline(host)
    gate_info = p95_gates_for_stats(stats, official, thresholds,
                                    apply_cap=not recalibrate)
    metrics = {
        key: {
            "p50": round(float(stats[key]["stats"]["p50"]), 3),
            "p95": round(float(stats[key]["stats"]["p95"]), 3),
            "p95_gate": gate_info[key]["p95_gate"],
            "p95_gate_src": gate_info[key]["p95_gate_src"],
            "p95_gate_cap": gate_info[key]["p95_gate_cap"],
        }
        for key in GATE_METRICS
    }
    now = datetime.now().astimezone().isoformat(timespec="seconds")
    data = {
        "version": version,
        "host": {
            "model_name": host["model_name"],
            "nproc": host["nproc"],
        },
        "runs": runs,
        "created_at": now,
        "metrics": metrics,
        "environment": environment,
        "source": {
            "tool": "bench/compare_version.py",
            "ref": ref,
            "option": "--update-baseline" + (" + --recalibrate-host"
                                              if recalibrate else ""),
        },
    }
    if recalibrate:
        official_data = official[1] if official is not None else None
        prev_p95_gate: dict[str, float | None] = {}
        new_p95: dict[str, float] = {}
        new_p95_gate: dict[str, float] = {}
        host_drift_pct: dict[str, float | None] = {}
        for key in GATE_METRICS:
            old_metric = (official_data["metrics"].get(key, {})
                          if official_data is not None else {})
            old_gate = old_metric.get("p95_gate")
            prev_p95_gate[key] = (round(float(old_gate), 3)
                                  if old_gate is not None else None)
            new_p95[key] = round(float(stats[key]["stats"]["p95"]), 3)
            new_p95_gate[key] = round(float(gate_info[key]["p95_gate"]), 3)
            old_p50 = old_metric.get("p50")
            new_p50 = float(stats[key]["stats"]["p50"])
            if old_p50 is None or float(old_p50) == 0:
                host_drift_pct[key] = None
            else:
                host_drift_pct[key] = round(
                    (new_p50 / float(old_p50) - 1.0) * 100.0, 2)
        data.update({
            "recalc_at": now,
            "recalc_reason": reason,
            "prev_p95_gate": prev_p95_gate,
            "new_p95": new_p95,
            "new_p95_gate": new_p95_gate,
            "host_drift_pct": host_drift_pct,
        })
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n",
                   encoding="utf-8")
    os.replace(tmp, path)
    print(f"已写入基线: {path}（host={format_host(host)}；runs={runs}）")
    if recalibrate:
        print(f"  宿主重校准: reason={reason!r}；已写 recalc_at/审计字段")
    return 0


def cpu_model() -> str:
    """读取 /proc/cpuinfo 的型号；云主机迁移后 CPU 代际会变，基线不可直接比。"""
    try:
        text = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return platform.processor() or "unknown"
    for line in text.splitlines():
        if line.lower().startswith("model name"):
            return line.split(":", 1)[1].strip()
    return platform.processor() or "unknown"


def cpu_cores() -> int:
    """按 /proc/cpuinfo 的 processor 行数取核数，取不到再退回 os.cpu_count。"""
    try:
        text = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return os.cpu_count() or 1
    count = sum(1 for line in text.splitlines()
                if line.strip().lower().startswith("processor"))
    return count or os.cpu_count() or 1


def current_host() -> dict:
    """基线 host 的当前指纹：CPU model name + 核数，不含 hostname。"""
    return {"model_name": cpu_model(), "nproc": cpu_cores()}


def normalize_host(value, path: Path | None = None) -> dict:
    """校验并归一化基线 host；兼容 model_name/cpu_model/cpu 与 nproc/cores。"""
    if not isinstance(value, dict):
        raise Abort(f"基线 host 必须是对象，包含 model_name 与 nproc: {path}")
    model = value.get("model_name", value.get("cpu_model", value.get("cpu")))
    nproc = value.get("nproc", value.get("cores"))
    if model is None or nproc is None:
        raise Abort(f"基线 host 必须包含 model_name 与 nproc: {path}")
    model_text = " ".join(str(model).split())
    if not model_text:
        raise Abort(f"基线 host.model_name 不能为空: {path}")
    try:
        nproc_int = int(nproc)
    except (TypeError, ValueError) as exc:
        raise Abort(f"基线 host.nproc 不是整数: {value!r} ({path})") from exc
    if nproc_int <= 0:
        raise Abort(f"基线 host.nproc 必须 > 0: {path}")
    return {"model_name": model_text, "nproc": nproc_int}


def format_host(host: dict) -> str:
    return f"{host['model_name']} / {host['nproc']} 核"


def current_environment(chroot: Path | None) -> dict:
    return {
        "host": socket.gethostname(),
        "kernel": f"{platform.system()} {platform.release()} {platform.machine()}",
        "cpu": cpu_model(),
        "nproc": cpu_cores(),
        "chroot": str(chroot) if chroot else None,
    }


def environment_warning(baseline: dict, current: dict) -> str | None:
    """CPU/核数不同意味着基线绝对耗时失效，只提示不阻断（可能是有意换机）。"""
    base_env = baseline.get("environment") or {}
    diffs = []
    for key, label in (("cpu", "CPU"), ("nproc", "核数")):
        old = base_env.get(key)
        new = current.get(key)
        if old is not None and new is not None and str(old) != str(new):
            diffs.append(f"{label} 基线 {old} / 当前 {new}")
    if not diffs:
        return None
    return ("⚠ 基线环境与当前不一致：" + "；".join(diffs)
            + "。绝对 P50/P95 不可直接比较，建议重新固化基线。")


def item_gate(base: dict, stat: str) -> float:
    if stat == "p95" and "p95_gate" in base:
        return float(base["p95_gate"])
    return float(base[stat])


def evaluate_baseline(candidate: dict, baseline: dict, thresholds: dict,
                      *, host_mismatch: bool = False) -> dict:
    rows: dict[str, dict] = {}
    regressions: list[str] = []
    sample_size = int(baseline.get("_runs", 0))
    for key in GATE_METRICS:
        base = baseline["metrics"][key]
        cand = candidate[key]["stats"]
        rows[key] = {}
        for stat in GATE_STATS:
            # 基线样本不足 20 时 P95 不可信；输出 N/A 并跳过，不影响 P50 判定。
            if stat == "p95" and sample_size < 20:
                rows[key][stat] = {
                    "skipped": True,
                    "sample_size": sample_size,
                    "reason": f"样本 {sample_size} < 20",
                }
                continue
            observed = float(base[stat])
            b = float(item_gate(base, stat))
            c = float(cand[stat])
            limit = threshold_for(thresholds, key, stat)
            change = (c - b) / b * 100.0
            margin = limit - change
            bad = change > limit
            row = {
                "baseline": round(b, 3),
                "candidate": round(c, 3),
                "limit_pct": round(limit, 2),
                "change_pct": round(change, 2),
                "margin_pct": round(margin, 2),
                "regression": bad,
            }
            if abs(b - observed) > 1e-9:
                row["observed_p95"] = round(observed, 3)
            rows[key][stat] = row
            if bad:
                regressions.append(f"{key}.{stat}")
    return {
        "ok": not regressions,
        "status": "NOT_COMPARABLE_HOST" if host_mismatch else (
            "OK" if not regressions else "REGRESSION"
        ),
        "host_mismatch": host_mismatch,
        "rows": rows,
        "regressions": regressions,
        "sample_size": sample_size,
    }


def print_gate(label: str, gate: dict, baseline_path: Path,
               thresholds: dict) -> None:
    source = threshold_source_label(thresholds)
    print(f"基线门禁（阈值来自：{source}；单位：%；"
          f"判定：P50/P95 分项，任一 > 阈值即 REGRESSION；"
          f"P95 样本 < 20 时跳过）")
    print(f"  基线文件：{baseline_path}（runs={gate['sample_size']}）")
    if gate.get("host_mismatch"):
        print("  警告：host 不匹配，已允许继续；本结果标 NOT_COMPARABLE_HOST，指标仅参考")
    for key, name in GATE_METRICS.items():
        for stat in GATE_STATS:
            row = gate["rows"][key][stat]
            if row.get("skipped"):
                print(
                    f"  {label:<14} {name:<20} {stat.upper():<3} "
                    f"N/A（{row['reason']}）"
                )
                continue
            flag = "REGRESSION" if row["regression"] else "OK"
            base_note = ""
            if "observed_p95" in row:
                base_note = f"（基线留档 P95 {row['observed_p95']:.3f}，抗噪门用 {row['baseline']:.3f}）"
            print(
                f"  {label:<14} {name:<20} {stat.upper():<3} "
                f"{row['candidate']:.3f} vs {row['baseline']:.3f} "
                f"（阈值 {row['limit_pct']:+.2f}%）"
                f"({row['change_pct']:+.2f}%), 余量 {row['margin_pct']:.2f}pp  "
                f"{flag}{base_note}"
            )
    print(f"  {label} 结果: {gate.get('status', 'OK' if gate['ok'] else 'REGRESSION')}")
    print(f"  阈值来源: {source}")
    print()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("ref_a", nargs="?")
    ap.add_argument("ref_b", nargs="?")
    ap.add_argument("runs", nargs="?", type=int, default=None)
    ap.add_argument("--runs", dest="runs_opt", type=int, default=None,
                    help="候选样本数；<20 直接退出 3（P95 没有意义）")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--json-out", type=Path, default=None)
    ap.add_argument("--print-baseline", action="store_true",
                    help="只解析并打印最终选中的基线档（文件、version、hostslug、"
                         "runs、三组 P95/gate、选中原因），不构建不采样；"
                         "host 不匹配时列出同目录所有档并给建议命令，仍退出 2")
    ap.add_argument("--baseline", metavar="<path|name>", default=None,
                    help="基线 JSON 路径或档位名（如 intel-8457c、amd-epyc）；"
                         "缺省读 bench/baseline/0.9.260-amd-epyc.json；"
                         "找不到档位退出 4 并列出可用档位")
    ap.add_argument("--allow-host-mismatch", action="store_true",
                    help="允许 host 不匹配继续跑；打印警告，结果标 NOT_COMPARABLE_HOST")
    ap.add_argument("--recalibrate-host", action="store_true",
                    help="显式宿主重校准：与 --update-baseline、--reason 同用；"
                         "跳过 P95 gate 的 1.05 上限，并在档位写审计字段")
    ap.add_argument("--reason", metavar="<text>", default=None,
                    help="宿主重校准原因，至少 8 个字符；必须与 --recalibrate-host 同用")
    ap.add_argument("--update-baseline", action="store_true",
                    help="跑完后把 B 侧 P50/P95 写入 bench/baseline/<version>-<hostslug>.json，"
                         "并按正式档 P95 生成 p95_gate/p95_gate_src/p95_gate_cap；"
                         "P95 gate 另受正式档 gate×1.05（无 gate 时按 thresholds 的 p95_pct）封顶；"
                         "同 host 覆盖并留 .bak，异 host 拒绝并退出 5")
    ap.add_argument("--thresholds", type=Path, default=None,
                    help="阈值 JSON；缺省读 bench/baseline/thresholds.json，"
                         "缺失则用内置 10%%")
    ap.add_argument("--keep", action="store_true")
    args = ap.parse_args()

    recalc_reason = None
    if args.recalibrate_host or args.reason is not None:
        if not args.recalibrate_host:
            print("--reason 必须与 --recalibrate-host 同用（退出码 1）", file=sys.stderr)
            return 1
        if args.reason is None:
            print("--recalibrate-host 必须同时提供 --reason（退出码 1）",
                  file=sys.stderr)
            return 1
        recalc_reason = args.reason.strip()
        if len(recalc_reason) < MIN_RECALC_REASON_CHARS:
            print(f"--reason 至少 {MIN_RECALC_REASON_CHARS} 个字符（退出码 1）",
                  file=sys.stderr)
            return 1
        if not args.update_baseline:
            print("--recalibrate-host 必须与 --update-baseline 同用（退出码 1）",
                  file=sys.stderr)
            return 1

    if args.print_baseline:
        if args.baseline is not None:
            try:
                baseline_path, reason = resolve_baseline_info(args.baseline)
            except BaselineNotFound:
                print(f"找不到基线档位: {args.baseline}", file=sys.stderr)
                print_baseline_profiles()
                return 4
        else:
            baseline_path, reason = default_baseline_info()
            if not baseline_path.is_file():
                print(f"默认基线档不存在: {baseline_path}", file=sys.stderr)
                print_baseline_profiles()
                return 4
        baseline = load_baseline(baseline_path)
        return print_baseline_report(
            baseline_path, baseline, reason, current_host(),
            ref_a=args.ref_a, ref_b=args.ref_b,
            runs=args.runs_opt if args.runs_opt is not None else args.runs,
            allow_host_mismatch=args.allow_host_mismatch,
        )

    if args.ref_a is None or args.ref_b is None:
        ap.error("ref_a 和 ref_b 必填（除非使用 --print-baseline）")
    if args.runs is not None and args.runs_opt is not None and args.runs != args.runs_opt:
        print("样本数冲突：位置参数与 --runs 不一致，退出 3")
        return 3
    requested = args.runs_opt if args.runs_opt is not None else args.runs
    if requested is None:
        requested = 30
    if requested < 20:
        print(f"样本数 {requested} < 20：P95 不可用，门禁拒绝运行（退出码 3）")
        return 3
    if requested > 100:
        print(f"样本数 {requested} > 100，超出允许范围（退出码 3）")
        return 3
    baseline_path = None
    if args.baseline is not None:
        try:
            baseline_path = resolve_baseline(args.baseline)
        except BaselineNotFound:
            print(f"找不到基线档位: {args.baseline}", file=sys.stderr)
            print_baseline_profiles()
            return 4
    else:
        baseline_path, _default_reason = default_baseline_info()
        if not baseline_path.is_file():
            print(f"默认基线档不存在: {baseline_path}", file=sys.stderr)
            print_baseline_profiles()
            return 4
    runs = requested

    chroot_env = os.environ.get("CHROOT", "").strip()
    chroot = Path(chroot_env).resolve() if chroot_env else None
    if chroot is not None and not (chroot / "bin" / "bash").exists():
        raise SystemExit(f"CHROOT 不存在或不是 chroot: {chroot}")

    baseline = load_baseline(baseline_path) if baseline_path else None
    host_now = current_host()
    host_mismatch = baseline is not None and baseline["_host"] != host_now
    if host_mismatch:
        if not args.allow_host_mismatch:
            print("宿主已变更，基线不可比")
            print(f"  基线 host: {format_host(baseline['_host'])}")
            print(f"  当前 host: {format_host(host_now)}")
            print("  请重新采集基线，或恢复到基线记录的同型号 CPU/核数宿主后再跑门禁。")
            return 2
        print("警告：宿主已变更，基线不可比；--allow-host-mismatch 已允许继续")
        print("  结果标 NOT_COMPARABLE_HOST，指标仅参考")
        print(f"  基线 host: {format_host(baseline['_host'])}")
        print(f"  当前 host: {format_host(host_now)}")

    update_target = None
    update_version = product_version()
    update_official = None
    if args.update_baseline:
        update_target = baseline_target(update_version, host_now)
        rc = check_baseline_target(update_target, host_now)
        if rc:
            return rc
        if baseline is not None:
            update_official = (baseline_path, baseline)
        else:
            update_official = find_formal_baseline(host_now)
            if update_official is None:
                print("警告：未找到正式档，p95_gate 只按本次实测 P95 × 1.10")
            else:
                print(f"P95 抗噪门参照正式档: {display_baseline_path(update_official[0])}")
                if update_official[1]["_host"] != host_now:
                    print("警告：参照正式档 host 与当前不一致；p95_gate 仅按数值计算")

    resolved = {
        "a": resolve_ref(args.ref_a),
        "b": resolve_ref(args.ref_b),
    }
    current_env = current_environment(chroot)
    if baseline is not None:
        warn = environment_warning(baseline, current_env)
        if warn:
            print(warn, file=sys.stderr, flush=True)
    thresholds = None
    if baseline is not None or args.update_baseline:
        threshold_arg = args.thresholds or DEFAULT_THRESHOLDS_PATH
        threshold_path = (threshold_arg if threshold_arg.is_absolute()
                          else ROOT / threshold_arg)
        thresholds = load_thresholds(threshold_path)
    same_ref = resolved["a"] == resolved["b"]

    tag = f"{os.getpid()}-{int(time.time())}"
    host_tmp = Path(tempfile.mkdtemp(prefix=f"pinyin-compare-{tag}."))
    worktree_root = host_tmp / "worktrees"
    worktree_root.mkdir()
    chroot_tmp = Path(f"/tmp/pinyin-compare-{tag}") if chroot else None
    runs_root = host_tmp / "runs"
    runs_root.mkdir()

    addon = addon_dir(chroot)
    had_addon = Path(str(chroot) + addon).exists() if chroot else Path(addon).exists()
    backup = host_tmp / "addon.orig.so"
    installed: Path | None = None
    built: dict[str, Path] = {}
    results: dict[str, dict] = {}
    errors: dict[str, list[str]] = {}
    ok = False

    def restore() -> None:
        nonlocal installed
        try:
            if had_addon and backup.exists():
                if chroot:
                    run(SUDO + ["cp", "-a", str(backup), str(chroot) + addon],
                        check=False, capture=True)
                else:
                    run(SUDO + ["cp", "-a", str(backup), addon],
                        check=False, capture=True)
            elif installed is not None:
                if chroot:
                    chroot_run(chroot, f"rm -f {q(addon)}", check=False, capture=True)
                else:
                    run(SUDO + ["rm", "-f", addon], check=False, capture=True)
        finally:
            installed = None

    try:
        if chroot:
            assert chroot_tmp is not None
            chroot_run(chroot, f"rm -rf {q(chroot_tmp)}")
            chroot_run(chroot, f"mkdir -p {q(chroot_tmp / 'tools')}")
            tool_dst = chroot_tmp / "tools" / "run_one.py"
            run(SUDO + ["cp", str(THIS.parent / "compare_version_run.py"),
                        str(chroot) + str(tool_dst)])
        else:
            tool_dst = None

        print(f"[1/4] 构建 {args.ref_a} 与 {args.ref_b}（临时 worktree）", flush=True)
        build_labels = [("a", resolved["a"])]
        if not same_ref:
            build_labels.append(("b", resolved["b"]))
        for label, ref in build_labels:
            print(f"  - {label}: {ref}", flush=True)
            built[label] = build_one(label, ref, worktree_root, chroot, chroot_tmp)
        if same_ref:
            built["b"] = built["a"]

        if had_addon:
            src = Path(str(chroot) + addon) if chroot else Path(addon)
            run(SUDO + ["cp", "-a", str(src), str(backup)])

        print(f"[2/4] 逐 ref 安装 addon，跑 {runs} 个独立进程", flush=True)
        run_labels = [("a", args.ref_a)]
        if not same_ref:
            run_labels.append(("b", args.ref_b))
        for label, ref in run_labels:
            print(f"  - {label}: {ref}", flush=True)
            install_addon(chroot, built[label], addon)
            installed = Path(addon)
            label_runs = runs_root / label
            label_runs.mkdir()
            if chroot:
                assert chroot_tmp is not None and tool_dst is not None
                c_runs = chroot_tmp / "runs" / label
                chroot_run(chroot, f"rm -rf {q(c_runs)}")
                chroot_run(chroot, f"mkdir -p {q(c_runs)}")
                for i in range(runs):
                    out = c_runs / f"{i:03d}"
                    cmd = (
                        f"mkdir -p {q(out)} && "
                        f"dbus-run-session -- python3 {q(tool_dst)} --out {q(out)}"
                    )
                    chroot_run(chroot, cmd, check=False, capture=True, timeout=90)
                run(SUDO + ["cp", "-a", str(chroot) + str(c_runs), str(runs_root)])
                if os.geteuid() != 0:
                    run(SUDO + ["chown", "-R", f"{os.getuid()}:{os.getgid()}",
                                str(label_runs)])
            else:
                for i in range(runs):
                    out = label_runs / f"{i:03d}"
                    run(["dbus-run-session", "--", sys.executable,
                         str(THIS.parent / "compare_version_run.py"),
                         "--out", str(out)], check=False, capture=True, timeout=90)

        print("[3/4] 汇总", flush=True)
        for label in ("a", "b"):
            if same_ref and label == "b":
                results["b"] = results["a"]
                errors["b"] = []
                continue
            results[label], errors[label] = collect(runs_root / label)
            if errors[label]:
                print(f"  警告 {label}: {len(errors[label])} 个进程异常", file=sys.stderr)
                for err in errors[label][:5]:
                    print(f"    {err}", file=sys.stderr)

        a_stats = metric_stats(results["a"])
        b_stats = metric_stats(results["b"])
        delta = delta_stats(a_stats, b_stats)
        print_table(a_stats, b_stats, delta, args.ref_a, args.ref_b)
        ok = all(len(results[x]["ctx_type"]) == runs for x in ("a", "b"))

        gates: dict[str, dict] = {}
        gate_ok = True
        if baseline is not None:
            assert thresholds is not None
            for label, ref in (("a", args.ref_a), ("b", args.ref_b)):
                gates[label] = evaluate_baseline(
                    a_stats if label == "a" else b_stats, baseline, thresholds,
                    host_mismatch=host_mismatch)
                print_gate(ref, gates[label], baseline_path, thresholds)
            gate_ok = all(g["ok"] for g in gates.values())
            if host_mismatch:
                summary = "NOT_COMPARABLE_HOST"
            elif not gate_ok:
                summary = "REGRESSION"
            else:
                summary = "OK"
            print(f"基线门禁总结: {summary}"
                  f"（阈值来自: {threshold_source_label(thresholds)}）")
            if (summary == "REGRESSION" and baseline_path is not None
                    and baseline_path.stem == FALLBACK_BASELINE_STEM):
                print("疑似宿主漂移，可用 --baseline "
                      f"{OBSERVE_BASELINE_STEM} 对照（不改变默认红线）")

        update_result = None
        if args.update_baseline:
            if not ok:
                print("采样进程异常，跳过 --update-baseline 写档位", file=sys.stderr)
                return 1
            assert update_target is not None
            update_env = {**current_env, "addon": addon}
            rc = write_baseline(update_target, update_version, host_now, runs,
                                b_stats, update_env, args.ref_b, thresholds,
                                update_official,
                                recalibrate=args.recalibrate_host,
                                recalc_reason=recalc_reason)
            if rc:
                return rc
            update_result = {
                "path": str(update_target),
                "runs": runs,
                "host": host_now,
            }

        payload = {
            "version": (ROOT / "VERSION").read_text(encoding="utf-8").strip()
            if (ROOT / "VERSION").exists() else "",
            "refs": {"a": args.ref_a, "b": args.ref_b},
            "resolved": resolved,
            "runs_requested": runs,
            "all_ok": ok,
            "baseline_update": update_result,
            "environment": {
                **current_env,
                "addon": addon,
                "trace_helper": str(THIS.parent / "compare_version_run.py"),
                "timestamp": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            },
            "builds": {
                "a": {"sha256": sha256(built["a"]) if built["a"].exists() else None},
                "b": {"sha256": sha256(built["b"]) if built["b"].exists() else None},
            },
            "metrics": {
                "a": a_stats,
                "b": b_stats,
                "delta": delta,
            },
            "baseline": {
                "path": str(baseline_path),
                "host": baseline["_host"],
                "host_mismatch": host_mismatch,
                "allow_host_mismatch": bool(args.allow_host_mismatch),
                "thresholds": {
                    "source": thresholds["source"],
                    "path": thresholds["display_path"],
                    "unit": thresholds["unit"],
                    "stats": thresholds["stats"],
                    "default_pct": thresholds["default_pct"],
                    "metrics": thresholds["metrics"],
                } if thresholds is not None else None,
                "a": gates.get("a"),
                "b": gates.get("b"),
            } if baseline is not None else None,
            "errors": {k: v for k, v in errors.items() if v},
        }
        if args.json:
            out = args.json_out
            if out is None:
                safe_a = re.sub(r"[^A-Za-z0-9_.-]+", "_", args.ref_a)
                safe_b = re.sub(r"[^A-Za-z0-9_.-]+", "_", args.ref_b)
                out = ROOT / "bench" / "results" / f"compare-{safe_a}-{safe_b}.json"
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
                           encoding="utf-8")
            print(f"JSON: {out}", flush=True)
        return 0 if ok and gate_ok else 1
    finally:
        restore()
        if not args.keep:
            for wt in worktree_root.glob("src-*"):
                run(["git", "-C", str(ROOT), "worktree", "remove", "--force", str(wt)],
                    check=False, capture=True)
            run(["git", "-C", str(ROOT), "worktree", "prune"], check=False, capture=True)
            if chroot and chroot_tmp is not None:
                chroot_run(chroot, f"rm -rf {q(chroot_tmp)}", check=False, capture=True)
            shutil.rmtree(host_tmp, ignore_errors=True)
        else:
            print(f"保留临时目录: {host_tmp}", flush=True)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Abort as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
