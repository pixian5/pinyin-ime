#!/bin/bash
# v0.9.242：7 客户端就绪方式（cdp / at-spi / pixel）覆盖验收。
#
# 每个客户端都必须有 client_ready 记录和 reason：
#   - VS Code：CDP DOM（method=cdp）；
#   - GTK3/GTK4/Qt5：先探 AT-SPI，注册成功记 method=at-spi；
#   - qterminal 无 AT-SPI 桥接、X11 nedit/xterm 无桥接：显式 pixel-fallback。
# 不允许静默回退；CDP 失败也必须保留 vscode_cdp_fallback 日志。
# 期望：cdp 1、at-spi 3、pixel 3。
#
# 用法:
#   PROOT_BIN=/tmp/proot55 bash scripts/test_cdp_matrix_coverage.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
LOG="${LOG:-/tmp/matrix_cdp_coverage.log}"
JSON=/tmp/real_app_matrix.json
# 每次矩阵从干净的用户配置开始：残留的 fcitx/VS Code profile 会让
# Electron 的 GTK IM context 偶发不接键，不是输入法问题，也不能带进候选。
rm -rf /tmp/ram_home /tmp/vscode-data
mkdir -p /tmp/ram_home
PROOT_BIN="${PROOT_BIN:-/tmp/proot55}"
export PROOT_BIN
: > "$LOG"
bash scripts/run_real_app_matrix_proot.sh >"$LOG" 2>&1 || {
    rc=$?; tail -30 "$LOG"; echo "矩阵失败 rc=$rc" >&2; exit "$rc";
}
cp "$JSON" /tmp/matrix_cdp_coverage.json
python3 - "$JSON" "$LOG" <<'PY'
import json, sys
jp, lp = sys.argv[1], sys.argv[2]
d = json.load(open(jp))
rows = d.get("rows") or []
problems = []
if len(rows) != 7:
    problems.append(f"rows={len(rows)}，期望 7")
passed = sum(1 for r in rows if r.get("pass"))
if passed != 7:
    problems.append(f"passed={passed}/7")
methods = d.get("ready_methods") or {}
cdp = methods.get("cdp", 0)
atspi = methods.get("at-spi", 0)
pixel = methods.get("pixel", 0)
if cdp != 1:
    problems.append(f"method=cdp={cdp}，期望 1（仅 VS Code 有 CDP）")
if atspi not in (2, 3, 4):
    problems.append(f"method=at-spi={atspi}，期望 2/3/4（Qt5 探针可接时增加）")
if pixel not in (4, 3, 2):
    problems.append(f"method=pixel={pixel}，期望 4/3/2（与 at-spi 合计 6）")
if atspi + pixel != 6:
    problems.append(f"at-spi({atspi}) + pixel({pixel}) != 6 个 native 客户端")
expected_atspi = {"gtk3-gedit", "gtk4-demo"}
expected_pixel = {"x11-nedit", "x11-xterm"}
by_app = {r.get("app"): r for r in rows}
for app in sorted(expected_atspi):
    r = by_app.get(app) or {}
    info = r.get("client_ready") or {}
    if info.get("method") != "at-spi" or not (info.get("atspi") or {}).get("ready"):
        problems.append(f"{app} 未拿到 AT-SPI 就绪证据: {info}")
for app in sorted(expected_pixel):
    r = by_app.get(app) or {}
    info = r.get("client_ready") or {}
    if info.get("method") not in ("pixel-fallback", "pixel-fault"):
        problems.append(f"{app} 期望像素回退，实际 {info.get('method')}")
    if not str(info.get("reason") or "").strip():
        problems.append(f"{app} 像素回退缺 reason")
# qt5-textedit 是 Qt5：探针成功记 at-spi，失败可 pixel，但必须写 AT-SPI 原因。
qte = (by_app.get("qt5-textedit") or {}).get("client_ready") or {}
if qte.get("method") == "at-spi":
    if not (qte.get("atspi") or {}).get("ready"):
        problems.append("qt5-textedit 标 at-spi 但没有探针 ready 证据")
elif qte.get("method") in ("pixel-fallback", "pixel-fault"):
    if "AT-SPI unavailable" not in str(qte.get("reason") or ""):
        problems.append("qt5-textedit 像素回退未记录 AT-SPI 失败原因")
else:
    problems.append(f"qt5-textedit 就绪方式异常: {qte.get('method')}")

# qterminal 是 Qt5 终端：AT-SPI 桥接可用时记 at-spi，不可用时必须像素并写原因。
qt = (by_app.get("qt5-qterminal") or {}).get("client_ready") or {}
if qt.get("method") == "at-spi":
    if not (qt.get("atspi") or {}).get("ready"):
        problems.append("qterminal 标 at-spi 但没有探针 ready 证据")
elif qt.get("method") in ("pixel-fallback", "pixel-fault"):
    if "AT-SPI unavailable" not in str(qt.get("reason") or ""):
        problems.append("qterminal 像素回退未记录 AT-SPI 失败原因")
else:
    problems.append(f"qterminal 就绪方式异常: {qt.get('method')}")
# 每个 native 客户端的就绪日志必须逐条出现，不能只汇总计数。
logged = set()
for line in open(lp, errors="ignore"):
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    for key in ("client_ready", "client_ready_fallback", "vscode_cdp_fallback"):
        if key in obj and isinstance(obj[key], dict):
            info = obj[key]
            if info.get("app"):
                logged.add(info["app"])
expected_native = expected_atspi | expected_pixel | {"qt5-textedit", "qt5-qterminal"}
missing_logs = sorted(expected_native - logged)
if missing_logs:
    problems.append("缺就绪日志: " + ",".join(missing_logs))
print(json.dumps({
    "rows": len(rows), "passed": passed,
    "cdp": cdp, "atspi": atspi, "pixel": pixel,
    "cdp_clients": d.get("cdp_clients"),
    "atspi_clients": d.get("atspi_clients"),
    "pixel_clients": d.get("pixel_clients"),
    "native_logged": sorted(logged),
    "problems": problems,
}, ensure_ascii=False, indent=2))
if problems:
    sys.exit(1)
print(f"✓ 矩阵就绪方式：7/7；cdp {cdp}、at-spi {atspi}、pixel {pixel}（native 全部落日志）")
PY
