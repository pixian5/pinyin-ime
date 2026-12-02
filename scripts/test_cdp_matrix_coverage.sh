#!/bin/bash
# v0.9.241：CDP 就绪在 7 客户端矩阵中的覆盖验收。
#
# 每个客户端都必须有 client_ready 记录：
#   - VS Code：优先 CDP DOM（method=cdp）；
#   - 6 个原生 GTK/Qt/X11 客户端：无 CDP 端点，显式 pixel-fallback 并落日志。
# 不允许静默回退；CDP 失败也必须保留 vscode_cdp_fallback 日志。
#
# 用法:
#   PROOT_BIN=/tmp/proot55 bash scripts/test_cdp_matrix_coverage.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
LOG="${LOG:-/tmp/matrix_cdp_coverage.log}"
JSON=/tmp/real_app_matrix.json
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
fallback = methods.get("pixel-fallback", 0)
if cdp != 1:
    problems.append(f"method=cdp={cdp}，期望 1（仅 VS Code 有 CDP）")
if fallback != 6:
    problems.append(f"pixel-fallback={fallback}，期望 6（6 个原生客户端）")
# 回退日志必须逐客户端出现，不能只汇总计数。
logged = set()
for line in open(lp, errors="ignore"):
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    for key in ("client_ready_fallback", "vscode_cdp_fallback"):
        if key in obj and isinstance(obj[key], dict):
            app = obj[key].get("app")
            if app:
                logged.add(app)
    if "client_ready" in obj and isinstance(obj["client_ready"], dict):
        info = obj["client_ready"]
        if info.get("method") == "pixel-fallback":
            logged.add(info.get("app"))
expected_fallback = {
    "gtk3-gedit", "gtk4-demo", "qt5-textedit", "qt5-qterminal",
    "x11-nedit", "x11-xterm",
}
missing_logs = sorted(expected_fallback - logged)
if missing_logs:
    problems.append("缺回退日志: " + ",".join(missing_logs))
print(json.dumps({
    "rows": len(rows), "passed": passed,
    "cdp": cdp, "pixel_fallback": fallback,
    "cdp_clients": d.get("cdp_clients"),
    "fallback_clients": d.get("fallback_clients"),
    "fallback_logged": sorted(logged),
    "problems": problems,
}, ensure_ascii=False, indent=2))
if problems:
    sys.exit(1)
print("✓ CDP 矩阵覆盖：7/7 客户端有就绪方式；method=cdp 1，pixel-fallback 6（全部落日志）")
PY
